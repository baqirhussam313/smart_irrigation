"""Moisture heat map of a zone: an estimate between its sensors, drawn inside the zone's boundary.

HARD RULE: display only. The controller, the rules, the store, the pump safety code, the statistics and the Gemini
advisor never import this module (tests/test_moisture_heatmap.py checks the imports statically); nothing here starts,
stops or limits a pump or changes an irrigation decision; no geometry, coordinate or interpolated value is sent to
Gemini; and nothing interpolated is stored: the grid is computed on request from the sensors' latest readings.

Which sensors count: moisture sensors of the zone that have a real position inside the zone's boundary and a latest
reading no older than the system's own freshness limit (`sensor_offline_seconds`, the same limit that decides whether a
device is online and that colours the map). Every sensor left out is counted with its reason.

Privacy: the audit entry carries counts only, never a coordinate or a value, and is written when the picture changes or
at most every five minutes, so polling does not flood the log.
"""

from __future__ import annotations

import math
import time
from datetime import datetime, timezone
from typing import Any, Callable

import geo
from config import MAP_WET_MARGIN, Settings
from db import Database
from geo import LatLon
from security import ApiError, AuditLogger

LABEL_AR = "تقدير بين نقاط القياس وليس قياساً لكل نقطة"
METHOD_AR = "استيفاء بالمسافة العكسية (IDW) بالأس 2 من آخر قراءة رطوبة لكل حساس له موقع حقيقي داخل الحدود."
NOT_ENOUGH_AR = "تحتاج حساسين على الأقل بمواقع حقيقية."
MIN_SENSORS = 2
TIME_BUDGET_SECONDS = 3.0
AUDIT_EVERY_SECONDS = 300

REASONS_AR = {
    "no_position": "ليس له موقع حقيقي على الخريطة",
    "outside_boundary": "موقعه الحقيقي خارج حدود الأرض الحالية",
    "no_reading": "لا توجد له قراءة",
    "stale": "قراءته أقدم من حد الحداثة (الجهاز يُعدّ غير متصل)",
    "invalid_value": "قراءته ليست رقماً صالحاً",
}


def _parse(ts: str) -> datetime:
    value = datetime.fromisoformat(ts.replace("Z", "+00:00"))
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


class MoistureHeatmaps:
    def __init__(
        self,
        controller: Any,
        db: Database,
        audit: AuditLogger,
        settings: Settings,
        monotonic: Callable[[], float] = time.monotonic,
        budget_seconds: float = TIME_BUDGET_SECONDS,
    ) -> None:
        self._c = controller
        self._db = db
        self._audit = audit
        self._settings = settings
        self._monotonic = monotonic
        self._budget = budget_seconds
        self._last_audit: dict[int, tuple[tuple, float]] = {}

    def _ring(self, zone: dict) -> list[LatLon] | None:
        import json

        if not zone.get("boundary_json"):
            return None
        try:
            return [LatLon(float(p["lat"]), float(p["lon"])) for p in json.loads(zone["boundary_json"])]
        except (ValueError, KeyError, TypeError):
            return None

    def heatmap(self, zone_id: int, actor: str = "admin", ip: str = "") -> dict:
        with self._c.lock:
            zone = self._c.require_zone(zone_id)
            ring = self._ring(zone)
            if ring is None:
                raise ApiError(409, "zone_without_boundary", "لا تُحسب الخريطة الحرارية لمجموعة بلا حدود. ارسم حدود المجموعة أولاً.")
            now = self._c.clock()
            limit = self._c.settings.sensor_offline_seconds
            latest = {r["sensor_id"]: r for r in self._c.store.zone_latest_readings(zone_id)}
            used: list[dict] = []
            samples: list[tuple[LatLon, float]] = []
            excluded: list[dict] = []

            def leave_out(sensor: dict, reason: str) -> None:
                excluded.append({"sensor_id": sensor["id"], "name": sensor["name"], "reason": reason, "reason_ar": REASONS_AR[reason]})

            for sensor in self._c.store.list_sensors(zone_id=zone_id):
                if sensor["kind"] != "moisture":
                    continue  # only soil-moisture sensors say anything about moisture
                if sensor.get("geo_lat") is None or sensor.get("geo_lon") is None:
                    leave_out(sensor, "no_position")
                    continue
                position = LatLon(sensor["geo_lat"], sensor["geo_lon"])
                if not geo.contains(ring, position):
                    leave_out(sensor, "outside_boundary")
                    continue
                reading = latest.get(sensor["id"])
                if reading is None:
                    leave_out(sensor, "no_reading")
                    continue
                read_at = _parse(reading["ts"])
                if (now - read_at).total_seconds() > limit:
                    leave_out(sensor, "stale")
                    continue
                value = reading["moisture"]
                if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
                    leave_out(sensor, "invalid_value")
                    continue
                used.append({"sensor_id": sensor["id"], "name": sensor["name"], "moisture": float(value), "read_at": read_at})
                samples.append((position, float(value)))

            plant = self._c.store.get_plant(zone["plant_id"]) if zone["plant_id"] else None
            thresholds = None
            if plant is not None and plant.get("moisture_min") is not None and plant.get("moisture_target") is not None:
                thresholds = {
                    "moisture_min": plant["moisture_min"], "moisture_target": plant["moisture_target"],
                    "wet_above": plant["moisture_target"] + MAP_WET_MARGIN, "plant_name_ar": plant["name_ar"],
                }
            newest = max((u["read_at"] for u in used), default=None)
            result: dict[str, Any] = {
                "zone_id": zone_id, "label_ar": LABEL_AR, "method_ar": METHOD_AR, "available": False, "message_ar": NOT_ENOUGH_AR,
                "sensors_used": len(used), "sensors": used, "excluded_count": len(excluded), "excluded": excluded,
                "last_reading_at": newest, "last_reading_seconds_ago": None if newest is None else int((now - newest).total_seconds()),
                "freshness_seconds": limit, "far_distance_m": self._settings.heatmap_far_meters,
                "thresholds": thresholds, "grid": None, "generated_at": now,
            }
            if len(used) >= MIN_SENSORS:
                try:
                    grid = geo.idw_grid(ring, samples, self._settings.heatmap_far_meters, deadline=self._monotonic() + self._budget)
                except TimeoutError:
                    raise ApiError(503, "heatmap_timeout", "استغرق حساب الخريطة الحرارية وقتاً طويلاً. حاول لاحقاً.") from None
                result.update(available=True, message_ar=None, grid=grid)
            self._log(zone_id, len(used), len(excluded), result["available"], actor, ip)
            return result

    def _log(self, zone_id: int, used: int, excluded: int, available: bool, actor: str, ip: str) -> None:
        signature = (used, excluded, available)
        now = self._monotonic()
        previous = self._last_audit.get(zone_id)
        if previous is not None and previous[0] == signature and now - previous[1] < AUDIT_EVERY_SECONDS:
            return
        self._last_audit[zone_id] = (signature, now)
        self._audit.log(
            actor, "moisture_heatmap_view", "ok", ip=ip,
            params={"zone_id": zone_id, "sensors_used": used, "sensors_excluded": excluded, "available": available},
        )
