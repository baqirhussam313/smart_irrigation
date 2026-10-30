"""Land boundary of a zone: preview, confirmed save, delete, and place search for the editor.

HARD RULE: display and estimation only. The controller, the rules, the store, the pump safety code and the Gemini
advisor never import this module or geo.py, and nothing here starts, stops or limits a pump or changes a decision.
The only effects of a confirmed save are the stored polygon, the zone's area (which feeds the advisory water-need
estimate, shown to the user first) and, only when the user ticked it, the system location.

Privacy: audit entries carry counts and areas, never the coordinates of the land, and a place search is never logged.
"""

from __future__ import annotations

import json
import threading
import time
from collections import OrderedDict
from typing import Any, Callable

import httpx

import geo
from config import Settings
from db import Database
from geo import GeoError, LatLon
from models import LocationUpdate
from security import ApiError, AuditLogger
from water import DEFAULT_IRRIGATION_TYPE, IRRIGATION_EFFICIENCY_DEFAULTS, compute_water_need

ESTIMATE_NOTE_AR = "المساحة محسوبة من الحدود التي رسمتها، والاحتياج المائي تقدير استشاري ولا يغيّر أوامر المضخات."
SEARCH_MIN_INTERVAL = 1.0  # Nominatim policy: at most one request per second for the whole application
SEARCH_CACHE_SIZE = 100
MAX_RESULTS = 5

SearchTransport = Callable[[str], list[dict]]


def _to_points(raw: list) -> list[LatLon]:
    return [LatLon(float(p.latitude), float(p.longitude)) for p in raw]


def stored_points(zone: dict) -> list[LatLon] | None:
    if not zone.get("boundary_json"):
        return None
    try:
        return [LatLon(float(p["lat"]), float(p["lon"])) for p in json.loads(zone["boundary_json"])]
    except (ValueError, KeyError, TypeError):
        return None


def _nominatim(settings: Settings) -> Callable[[str], list[dict]]:
    def search(query: str) -> list[dict]:
        response = httpx.get(
            settings.geo_search_url,
            params={"q": query, "format": "jsonv2", "limit": MAX_RESULTS, "accept-language": "ar"},
            headers={"User-Agent": settings.geo_user_agent},
            timeout=settings.geo_search_timeout_seconds,
        )
        response.raise_for_status()
        return response.json()

    return search


class Boundaries:
    def __init__(
        self,
        controller: Any,
        db: Database,
        audit: AuditLogger,
        settings: Settings,
        search_transport: SearchTransport | None = None,
        monotonic: Callable[[], float] = time.monotonic,
    ) -> None:
        self._c = controller
        self._db = db
        self._audit = audit
        self._settings = settings
        self._search = search_transport or _nominatim(settings)
        self._monotonic = monotonic
        self._search_lock = threading.Lock()
        self._last_search: float | None = None
        self._cache: OrderedDict[str, list[dict]] = OrderedDict()

    # ------------------------------------------------------------ checks

    def _measure(self, raw_points: list) -> tuple[list[LatLon], geo.BoundaryResult]:
        points = _to_points(raw_points)
        try:
            return points, geo.measure(points)
        except GeoError as error:
            raise ApiError(422, error.code, error.message_ar) from None

    def _check_no_overlap(self, points: list[LatLon], zone_id: int | None) -> None:
        for other in self._c.store.list_zones():
            if other["id"] == zone_id:
                continue
            theirs = stored_points(other)
            if theirs is not None and geo.polygons_overlap(points, theirs):
                raise ApiError(409, "boundary_overlap", f"حدود الأرض تتداخل مع حدود المجموعة «{other['name']}».")

    # ------------------------------------------------------------ preview

    @staticmethod
    def _numbers(area_m2: float, et0: float | None, plant: dict | None, efficiency: float) -> dict:
        need = compute_water_need(area_m2, et0, plant["kc"] if plant else None, efficiency, has_plant=plant is not None)
        return {"area_m2": area_m2, "daily_liters": need["daily_liters"], "warnings": need["warnings"]}

    def preview(self, raw_points: list, zone_id: int | None, plant_id: str | None, irrigation_type: str | None) -> dict:
        """Everything the user must see before saving. Writes nothing."""
        points, result = self._measure(raw_points)
        with self._c.lock:
            zone = self._c.require_zone(zone_id) if zone_id is not None else None
            self._check_no_overlap(points, zone_id)
            if zone is not None:
                plant = self._c.store.get_plant(zone["plant_id"]) if zone["plant_id"] else None
                efficiency, place = zone["irrigation_efficiency"], self._c.zone_location(zone)
            else:
                plant = self._c.store.get_plant(plant_id) if plant_id else None
                efficiency = IRRIGATION_EFFICIENCY_DEFAULTS[irrigation_type or DEFAULT_IRRIGATION_TYPE]
                place = self._c.weather.location
            et0 = self._c.weather.snapshot(place).get("et0_mm")
            location = self._c.get_location()
            current_point = LatLon(location["latitude"], location["longitude"])
            distance = geo.distance_km(result.center, current_point)
            return {
                "area_m2": result.area_m2,
                "perimeter_m": result.perimeter_m,
                "vertices": len(points),
                "center": {"latitude": result.center.lat, "longitude": result.center.lon},
                "current": self._numbers(zone["area_m2"], et0, plant, efficiency) if zone is not None else None,
                "projected": self._numbers(result.area_m2, et0, plant, efficiency),
                "location_suggestion": {
                    "latitude": result.center.lat, "longitude": result.center.lon,
                    "current_latitude": current_point.lat, "current_longitude": current_point.lon,
                    "current_name": location["name"], "distance_km": round(distance, 2), "differs": distance >= 0.5,
                },
                "estimate_note_ar": ESTIMATE_NOTE_AR,
            }

    # ------------------------------------------------------------ writes

    def save(self, zone_id: int, body: Any, actor: str, ip: str) -> dict:
        points, result = self._measure(body.points)
        with self._c.lock, self._db.transaction():
            zone = self._c.require_zone(zone_id)
            if abs(body.accepted_area_m2 - result.area_m2) > 0.1:
                raise ApiError(
                    409, "area_not_confirmed",
                    f"المساحة المحسوبة {result.area_m2} م² تختلف عن التي أكّدتها. راجع الأرقام وأكّد من جديد.",
                )
            self._check_no_overlap(points, zone_id)
            stored = json.dumps([{"lat": p.lat, "lon": p.lon} for p in points])
            self._c.store.update_zone(
                zone_id, boundary_json=stored, land_type=body.land_type, boundary_area_m2=result.area_m2,
                center_lat=result.center.lat, center_lon=result.center.lon, area_m2=result.area_m2,
            )
            self._audit.log(
                actor, "zone_boundary_set", "ok", ip=ip,
                params={
                    "zone_id": zone_id, "vertices": len(points), "area_m2": result.area_m2,
                    "previous_area_m2": zone["area_m2"], "land_type": body.land_type,
                    "system_location_changed": body.use_center_as_system_location,
                },
            )
            if body.use_center_as_system_location:
                self._c.set_location(LocationUpdate(latitude=result.center.lat, longitude=result.center.lon), actor, ip)
            return self._c.zone_view(self._c.store.get_zone(zone_id))

    def clear(self, zone_id: int, actor: str, ip: str) -> dict:
        """Forget the drawn boundary. The zone keeps its area, so no estimate changes."""
        with self._c.lock, self._db.transaction():
            self._c.require_zone(zone_id)
            self._c.store.update_zone(
                zone_id, boundary_json=None, land_type=None, boundary_area_m2=None, center_lat=None, center_lon=None
            )
            self._audit.log(actor, "zone_boundary_clear", "ok", ip=ip, params={"zone_id": zone_id})
            return self._c.zone_view(self._c.store.get_zone(zone_id))

    # ------------------------------------------------------------ real positions of sensors and pumps

    def _geo_row(self, table: str, item_id: int) -> dict:
        row = self._db.query_one(f"SELECT id, name, zone_id FROM {table} WHERE id = ?", (item_id,))  # noqa: S608
        if row is None:
            sensor = table == "sensors"
            raise ApiError(
                404, "sensor_not_found" if sensor else "pump_not_found", "الحساس غير موجود." if sensor else "المضخة غير موجودة."
            )
        if row["zone_id"] is None:
            raise ApiError(409, "not_in_zone", "ضع العنصر في مجموعة أولاً ثم حدّد موقعه على الخريطة.")
        return row

    def set_geo_layout(self, sensors: list, pumps: list, actor: str, ip: str) -> dict:
        """All or nothing: every point must be inside the boundary of the item's own zone (its edge counts)."""
        for label, items, key in (("حساس", sensors, "sensor_id"), ("مضخة", pumps, "pump_id")):
            ids = [getattr(i, key) for i in items]
            if len(set(ids)) != len(ids):
                raise ApiError(422, "duplicate_ids", f"{label} مكرر في الدفعة.")
        with self._c.lock, self._db.transaction():
            checked: list[tuple[str, int, float, float]] = []
            for table, items, key in (("sensors", sensors, "sensor_id"), ("pumps", pumps, "pump_id")):
                for item in items:
                    row = self._geo_row(table, getattr(item, key))
                    ring = stored_points(self._c.store.get_zone(row["zone_id"]) or {})
                    if ring is None:
                        raise ApiError(409, "zone_without_boundary", "ارسم حدود المجموعة أولاً ثم ضع عناصرها على الخريطة الحقيقية.")
                    point = LatLon(float(item.latitude), float(item.longitude))
                    if not (-90 <= point.lat <= 90 and -180 <= point.lon <= 180) or not geo.contains(ring, point):
                        raise ApiError(
                            422, "position_outside_boundary", f"موقع «{row['name']}» خارج حدود أرض مجموعته. ضعه داخل الحدود."
                        )
                    checked.append((table, row["id"], point.lat, point.lon))
            for table, item_id, lat, lon in checked:  # writes start only after every point passed
                self._db.execute(f"UPDATE {table} SET geo_lat = ?, geo_lon = ? WHERE id = ?", (lat, lon, item_id))  # noqa: S608
            self._audit.log(actor, "map_geo_layout", "ok", ip=ip, params={"sensors": len(sensors), "pumps": len(pumps)})
        return {"ok": True, "sensors": len(sensors), "pumps": len(pumps)}

    def decorate_map(self, field_map: dict) -> dict:
        """Adds the real-map data to a built 2D map: boundaries, and the real position of items still inside them."""
        zones = {z["id"]: z for z in self._c.store.list_zones()}
        sensors = {s["id"]: s for s in self._db.query("SELECT id, geo_lat, geo_lon FROM sensors")}
        pumps = {p["id"]: p for p in self._db.query("SELECT id, geo_lat, geo_lon FROM pumps")}
        for item in field_map["zones"]:
            zone = zones.get(item["zone_id"])
            ring = stored_points(zone) if zone else None
            if ring is None:
                item.update(boundary=None, land_type=None, center_latitude=None, center_longitude=None)
            else:
                item.update(
                    boundary=[{"latitude": p.lat, "longitude": p.lon} for p in ring], land_type=zone["land_type"],
                    center_latitude=zone["center_lat"], center_longitude=zone["center_lon"],
                )
            for group, rows in (("sensors", sensors), ("pumps", pumps)):
                id_key = "sensor_id" if group == "sensors" else "pump_id"
                for entry in item[group]:
                    row = rows.get(entry[id_key])
                    entry["geo"] = None
                    if ring is not None and row and row["geo_lat"] is not None and row["geo_lon"] is not None:
                        point = LatLon(row["geo_lat"], row["geo_lon"])
                        if geo.contains(ring, point):
                            entry["geo"] = {"latitude": point.lat, "longitude": point.lon}
        return field_map

    # ------------------------------------------------------------ place search

    def search_places(self, query: str) -> dict:
        """One lookup per button press. The text is neither logged nor stored beyond a small in-memory cache."""
        if not self._settings.geo_search_enabled:
            raise ApiError(503, "geo_search_disabled", "البحث عن الأماكن متوقف. حرّك الخريطة يدوياً إلى موقع أرضك.")
        key = " ".join(query.lower().split())
        with self._search_lock:
            if key in self._cache:
                self._cache.move_to_end(key)
                return {"results": self._cache[key]}
            now = self._monotonic()
            if self._last_search is not None and now - self._last_search < SEARCH_MIN_INTERVAL:
                raise ApiError(429, "geo_search_rate_limited", "انتظر ثانية ثم أعد البحث.", retry_after_seconds=1)
            self._last_search = now
        try:
            raw = self._search(query)
        except Exception:  # noqa: BLE001 - offline, blocked or malformed: the editor works without search
            raise ApiError(502, "geo_search_failed", "تعذّر البحث الآن. حرّك الخريطة يدوياً إلى موقع أرضك.") from None
        results = []
        for item in raw[:MAX_RESULTS] if isinstance(raw, list) else []:
            try:
                lat, lon = float(item["lat"]), float(item["lon"])
                name = str(item.get("display_name") or item.get("name") or "").strip()[:200]
            except (KeyError, TypeError, ValueError, AttributeError):
                continue
            if name and -90 <= lat <= 90 and -180 <= lon <= 180:
                results.append({"name": name, "latitude": lat, "longitude": lon})
        with self._search_lock:
            self._cache[key] = results
            while len(self._cache) > SEARCH_CACHE_SIZE:
                self._cache.popitem(last=False)
        return {"results": results}
