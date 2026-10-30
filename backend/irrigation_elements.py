"""Irrigation elements drawn on a zone's land (sprinklers and drip lines) and the advisory plan computed from them.

HARD RULE: advisory estimates only. The controller, the rules, the store, the pump safety code, the statistics and
the Gemini advisor never import this module (tests/test_irrigation_elements.py checks the imports statically), nothing
here starts, stops or limits a pump, changes a run time, a safety limit or an AI decision, and no geometry or
coordinate is ever sent to Gemini. The plan only READS the zone's daily water need and the pump limits to show the
user what the numbers they entered would mean; it never writes any of them back.

Privacy: audit entries carry counts and ids, never coordinates.
"""

from __future__ import annotations

import json
import math
from datetime import datetime, timezone
from typing import Any

import geo
from db import Database
from geo import LatLon
from security import ApiError, AuditLogger

# Ranges (inclusive) and per-zone limits.
RADIUS_M = (0.5, 50.0)
FLOW_LPM = (0.1, 200.0)
SPACING_CM = (5.0, 200.0)
EMITTER_LPH = (0.1, 20.0)
WET_WIDTH_M = (0.1, 3.0)
DEFAULT_WET_WIDTH_M = 0.4
LINE_POINTS = (2, 50)
MAX_SPRINKLERS = 30
MAX_DRIP_LINES = 10
FLOW_MISMATCH_RATIO = 0.10

LABEL_AR = "تقدير من مواصفات أدخلها المستخدم"
COVERAGE_NOTE_AR = (
    "نسبة التغطية والفجوات تقدير بشبكة عيّنات، وليست قياساً. خطوط التقطير تُحسب بعرض لا يقل عن عرض خلية الشبكة."
)

_FIELDS = {
    "sprinkler": ("center", "radius_m", "flow_lpm"),
    "drip_line": ("points", "spacing_cm", "emitter_lph", "wet_width_m"),
}


def _bad(code: str, message: str, status: int = 422) -> ApiError:
    return ApiError(status, code, message)


def _number(value: Any, label: str, bounds: tuple[float, float], unit: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise _bad("invalid_value", f"{label}: أدخل رقماً صحيحاً.")
    if not bounds[0] <= value <= bounds[1]:
        raise _bad("value_out_of_range", f"{label} يجب أن يكون بين {bounds[0]:g} و{bounds[1]:g} {unit}.")
    return float(value)


def _latlon(raw: Any) -> LatLon:
    lat, lon = float(raw.latitude), float(raw.longitude)
    if not (math.isfinite(lat) and math.isfinite(lon)) or not (-90 <= lat <= 90 and -180 <= lon <= 180):
        raise _bad("invalid_value", "إحداثيات خارج النطاق.")
    return LatLon(lat, lon)


class IrrigationElements:
    def __init__(self, controller: Any, db: Database, audit: AuditLogger) -> None:
        self._c = controller
        self._db = db
        self._audit = audit

    # ------------------------------------------------------------ rows

    @staticmethod
    def _geometry(row: dict) -> Any:
        return json.loads(row["geometry_json"])

    def _rows(self, zone_id: int) -> list[dict]:
        return self._db.query("SELECT * FROM irrigation_elements WHERE zone_id = ? ORDER BY id", (zone_id,))

    def _row(self, element_id: int) -> dict:
        row = self._db.query_one("SELECT * FROM irrigation_elements WHERE id = ?", (element_id,))
        if row is None:
            raise ApiError(404, "element_not_found", "عنصر الري غير موجود.")
        return row

    def _ring(self, zone_id: int) -> list[LatLon] | None:
        zone = self._c.store.get_zone(zone_id) or {}
        if not zone.get("boundary_json"):
            return None
        try:
            return [LatLon(float(p["lat"]), float(p["lon"])) for p in json.loads(zone["boundary_json"])]
        except (ValueError, KeyError, TypeError):
            return None

    # ------------------------------------------------------------ validation

    def _validated(self, kind: str, fields: dict, ring: list[LatLon]) -> dict:
        """The clean column values for an element, or an ApiError with an Arabic message. Writes nothing."""
        out: dict[str, Any] = {}
        if kind == "sprinkler":
            if fields.get("center") is None:
                raise _bad("invalid_element", "حدّد مركز المرشّة بالضغط على الخريطة داخل الأرض.")
            centre = _latlon(fields["center"])
            if not geo.contains(ring, centre):
                raise _bad("element_outside_boundary", "مركز المرشّة خارج حدود الأرض. ضعه داخل الحدود.")
            out["geometry_json"] = json.dumps({"center": {"lat": centre.lat, "lon": centre.lon}})
            out["radius_m"] = _number(fields.get("radius_m"), "نصف القطر", RADIUS_M, "متر")
            out["flow_lpm"] = _number(fields.get("flow_lpm"), "التدفق", FLOW_LPM, "لتر/دقيقة")
        else:
            raw = fields.get("points")
            if raw is None or not LINE_POINTS[0] <= len(raw) <= LINE_POINTS[1]:
                raise _bad("invalid_element", f"خط التقطير يحتاج من {LINE_POINTS[0]} إلى {LINE_POINTS[1]} نقطة.")
            line = [_latlon(p) for p in raw]
            if not geo.polyline_inside(ring, line):
                raise _bad("element_outside_boundary", "جزء من خط التقطير خارج حدود الأرض. اجعل كل نقاطه وأجزائه داخل الحدود.")
            if geo.polyline_length_m(line) < 0.05:
                raise _bad("invalid_element", "خط التقطير قصير جداً. باعد بين نقاطه.")
            out["geometry_json"] = json.dumps({"points": [{"lat": p.lat, "lon": p.lon} for p in line]})
            out["spacing_cm"] = _number(fields.get("spacing_cm"), "المسافة بين النقاطات", SPACING_CM, "سم")
            out["emitter_lph"] = _number(fields.get("emitter_lph"), "تدفق النقاطة", EMITTER_LPH, "لتر/ساعة")
            width = fields.get("wet_width_m")
            out["wet_width_m"] = _number(DEFAULT_WET_WIDTH_M if width is None else width, "عرض البلل", WET_WIDTH_M, "متر")
        return out

    def _check_room(self, zone_id: int, kind: str) -> None:
        count = self._db.query_one(
            "SELECT COUNT(*) AS n FROM irrigation_elements WHERE zone_id = ? AND kind = ?", (zone_id, kind)
        )["n"]
        limit = MAX_SPRINKLERS if kind == "sprinkler" else MAX_DRIP_LINES
        if count >= limit:
            label = "مرشّة" if kind == "sprinkler" else "خط تقطير"
            raise ApiError(409, "too_many_elements", f"وصلت إلى الحد الأقصى لعدد العناصر في المجموعة ({limit} {label}).")

    # ------------------------------------------------------------ writes

    def create(self, zone_id: int, body: Any, actor: str, ip: str) -> dict:
        with self._c.lock, self._db.transaction():
            self._c.require_zone(zone_id)
            ring = self._ring(zone_id)
            if ring is None:
                raise ApiError(409, "zone_without_boundary", "ارسم حدود المجموعة أولاً ثم أضف عناصر الري داخلها.")
            for name in set(_FIELDS["drip_line" if body.kind == "sprinkler" else "sprinkler"]):
                if getattr(body, name) is not None:
                    raise _bad("invalid_element", "حقول لا تخص هذا النوع من العناصر.")
            self._check_room(zone_id, body.kind)
            values = self._validated(body.kind, {n: getattr(body, n) for n in _FIELDS[body.kind]}, ring)
            columns = ["zone_id", "kind", "created_at", *values]
            element_id = self._db.insert(
                f"INSERT INTO irrigation_elements({', '.join(columns)}) VALUES({', '.join('?' * len(columns))})",  # noqa: S608
                (zone_id, body.kind, datetime.now(timezone.utc).isoformat(), *values.values()),
            )
            self._audit.log(actor, "irrigation_element_add", "ok", ip=ip,
                            params={"zone_id": zone_id, "element_id": element_id, "kind": body.kind})
            return self._view_of(element_id, ring)

    def update(self, element_id: int, body: Any, actor: str, ip: str) -> dict:
        with self._c.lock, self._db.transaction():
            row = self._row(element_id)
            zone_id, kind = row["zone_id"], row["kind"]
            ring = self._ring(zone_id)
            if ring is None:
                raise ApiError(409, "zone_without_boundary", "ارسم حدود المجموعة أولاً.")
            given = body.model_fields_set
            foreign = set(_FIELDS["drip_line" if kind == "sprinkler" else "sprinkler"])
            if given & foreign:
                raise _bad("invalid_element", "حقول لا تخص هذا النوع من العناصر.")
            current = self._current_fields(row)
            for name in given & set(_FIELDS[kind]):
                value = getattr(body, name)
                if value is None and name != "wet_width_m":
                    raise _bad("invalid_value", "لا يمكن ترك قيمة فارغة.")
                current[name] = value
            values = self._validated(kind, current, ring)
            assignments = ", ".join(f"{c} = ?" for c in values)
            self._db.execute(f"UPDATE irrigation_elements SET {assignments} WHERE id = ?", (*values.values(), element_id))  # noqa: S608
            self._audit.log(actor, "irrigation_element_update", "ok", ip=ip,
                            params={"zone_id": zone_id, "element_id": element_id, "kind": kind})
            return self._view_of(element_id, ring)

    def delete(self, element_id: int, actor: str, ip: str) -> dict:
        with self._c.lock, self._db.transaction():
            row = self._row(element_id)
            self._db.execute("DELETE FROM irrigation_elements WHERE id = ?", (element_id,))
            self._audit.log(actor, "irrigation_element_delete", "ok", ip=ip,
                            params={"zone_id": row["zone_id"], "element_id": element_id, "kind": row["kind"]})
        return {"ok": True}

    def _current_fields(self, row: dict) -> dict:
        geometry = self._geometry(row)
        if row["kind"] == "sprinkler":
            c = geometry["center"]
            return {"center": _Point(c["lat"], c["lon"]), "radius_m": row["radius_m"], "flow_lpm": row["flow_lpm"]}
        return {
            "points": [_Point(p["lat"], p["lon"]) for p in geometry["points"]],
            "spacing_cm": row["spacing_cm"], "emitter_lph": row["emitter_lph"], "wet_width_m": row["wet_width_m"],
        }

    # ------------------------------------------------------------ views

    def _view_of(self, element_id: int, ring: list[LatLon] | None) -> dict:
        row = self._row(element_id)
        return self._build_view(row, ring, self._number_of(row))

    def _number_of(self, row: dict) -> int:
        n = self._db.query_one(
            "SELECT COUNT(*) AS n FROM irrigation_elements WHERE zone_id = ? AND kind = ? AND id <= ?",
            (row["zone_id"], row["kind"], row["id"]),
        )["n"]
        return int(n)

    def _build_view(self, row: dict, ring: list[LatLon] | None, number: int) -> dict:
        geometry = self._geometry(row)
        view: dict[str, Any] = {"id": row["id"], "zone_id": row["zone_id"], "kind": row["kind"], "number": number}
        if row["kind"] == "sprinkler":
            centre = LatLon(geometry["center"]["lat"], geometry["center"]["lon"])
            outside = ring is None or not geo.contains(ring, centre)
            area = None if outside else round(geo.circle_polygon_area_m2(ring, centre, row["radius_m"]), 2)
            view.update(
                outside_boundary=outside, center={"latitude": centre.lat, "longitude": centre.lon},
                radius_m=row["radius_m"], flow_lpm=row["flow_lpm"], coverage_area_m2=area,
                rate_mm_per_h=None if not area else round(row["flow_lpm"] * 60 / area, 2),
            )
        else:
            line = [LatLon(p["lat"], p["lon"]) for p in geometry["points"]]
            outside = ring is None or not geo.polyline_inside(ring, line)
            length = geo.polyline_length_m(line)
            # lengths come from a local metric plane, good to about 5e-6: 20.0 m must still give 50 gaps of 40 cm
            emitters = int(math.floor(length * 100 / row["spacing_cm"] * (1 + 2e-5) + 1e-3)) + 1
            line_lph = emitters * row["emitter_lph"]
            wetted = length * row["wet_width_m"]
            view.update(
                outside_boundary=outside, points=[{"latitude": p.lat, "longitude": p.lon} for p in line],
                spacing_cm=row["spacing_cm"], emitter_lph=row["emitter_lph"], wet_width_m=row["wet_width_m"],
                length_m=round(length, 2), emitters=emitters, line_flow_lph=round(line_lph, 2),
                wetted_area_m2=round(wetted, 2),
                rate_mm_per_h=None if wetted <= 0 else round(line_lph / wetted, 2),
            )
            view["flow_lpm"] = round(line_lph / 60, 3)
        return view

    def list(self, zone_id: int) -> list[dict]:
        with self._c.lock:
            self._c.require_zone(zone_id)
            return self._views(zone_id, self._ring(zone_id))

    def _views(self, zone_id: int, ring: list[LatLon] | None) -> list[dict]:
        seen = {"sprinkler": 0, "drip_line": 0}
        out = []
        for row in self._rows(zone_id):
            seen[row["kind"]] += 1
            out.append(self._build_view(row, ring, seen[row["kind"]]))
        return out

    # ------------------------------------------------------------ the plan

    def plans(self) -> list[dict]:
        with self._c.lock:
            return [self._plan(z) for z in self._c.store.list_zones() if z.get("boundary_json") or self._rows(z["id"])]

    def plan(self, zone_id: int) -> dict:
        with self._c.lock:
            return self._plan(self._c.require_zone(zone_id))

    def _plan(self, zone: dict) -> dict:
        zone_id = zone["id"]
        ring = self._ring(zone_id)
        views = self._views(zone_id, ring)
        warnings: list[str] = []
        usable = [v for v in views if not v["outside_boundary"]]
        for v in views:
            if v["outside_boundary"]:
                what = "المرشّة" if v["kind"] == "sprinkler" else "خط التقطير"
                warnings.append(f"{what} رقم {v['number']} خارج حدود الأرض الحالية فلا تُحسب في الأرقام.")
        sprinklers = [v for v in usable if v["kind"] == "sprinkler"]
        lines = [v for v in usable if v["kind"] == "drip_line"]
        total_flow = round(sum(v["flow_lpm"] for v in usable), 3)

        daily: float | None = None
        need = self._c.water_need(zone_id)
        if need["daily_liters"] is not None:
            daily = float(need["daily_liters"])
        else:
            warnings.extend(w["message_ar"] for w in need["warnings"])

        minutes = None if daily is None or total_flow <= 0 else round(daily / total_flow, 1)
        pumps = self._c.store.list_pumps(zone_id=zone_id, kind="water")
        specs = [self._c.safety.specs[p["id"]] for p in pumps if p["id"] in self._c.safety.specs]
        max_run_min = round(min(s.max_run_seconds for s in specs) / 60, 1) if specs else None
        multiple, sessions, session_note = False, None, None
        if minutes is not None and max_run_min:
            sessions = max(1, math.ceil(minutes / max_run_min - 1e-9))
            multiple = sessions > 1
            if multiple:
                cooldown = round(min(s.cooldown_seconds for s in specs) / 60, 1)
                session_note = (
                    f"يحتاج أكثر من جلسة: الزمن المقدّر {minutes:g} دقيقة والحد الأقصى لتشغيل المضخة المتواصل "
                    f"{max_run_min:g} دقيقة، أي نحو {sessions} جلسات بينها فترة تبريد إلزامية ({cooldown:g} دقيقة). "
                    "لم يُعدَّل أي حد."
                )
            cap = min(s.daily_cap_liters for s in specs)
            if daily is not None and daily > cap:
                warnings.append(f"الاحتياج اليومي ({daily:g} لتر) يتجاوز الحد اليومي للمضخة ({cap:g} لتر). لم يُعدَّل أي حد.")
        elif minutes is not None:
            warnings.append("لا توجد مضخة مياه في المجموعة، فلا يمكن مقارنة الزمن المقدّر بحد التشغيل.")

        pump_flow, pump_note = None, None
        if specs:
            pump_flow = round(sum(s.flow_liters_per_minute for s in specs), 3)
            if total_flow > 0 and abs(total_flow - pump_flow) > FLOW_MISMATCH_RATIO * pump_flow:
                estimated = " (تدفق المضخة تقديري وغير مقاس)" if any(s.flow_estimated for s in specs) else ""
                pump_note = (
                    f"مجموع تدفق العناصر ({total_flow:g} لتر/دقيقة) يختلف عن تدفق مضخة المجموعة "
                    f"({pump_flow:g} لتر/دقيقة){estimated}. هذا للتوضيح فقط ولم يُعدَّل أي شيء."
                )

        coverage = None
        if ring is not None:
            circles = [
                (LatLon(v["center"]["latitude"], v["center"]["longitude"]), v["radius_m"]) for v in sprinklers
            ]
            strips = [
                ([LatLon(p["latitude"], p["longitude"]) for p in v["points"]], v["wet_width_m"] / 2) for v in lines
            ]
            if circles or strips:
                grid = geo.coverage_grid(ring, circles, strips)
                coverage = {
                    "percent": grid["percent"], "cell_size_m": grid["cell_size_m"], "cells_inside": grid["cells_inside"],
                    "gaps": grid["gaps"], "note_ar": COVERAGE_NOTE_AR,
                }
        if ring is None:
            warnings.append("لا توجد حدود للمجموعة، فلا يمكن حساب التغطية.")
        return {
            "zone_id": zone_id, "zone_name": zone["name"], "label_ar": LABEL_AR, "has_boundary": ring is not None,
            "elements": views, "sprinkler_count": len(sprinklers), "drip_line_count": len(lines),
            "total_flow_lpm": total_flow, "daily_liters": daily, "estimated_minutes": minutes,
            "max_run_minutes": max_run_min, "needs_multiple_sessions": multiple, "sessions": sessions,
            "session_note_ar": session_note, "pump_flow_lpm": pump_flow, "pump_flow_note_ar": pump_note,
            "coverage": coverage, "warnings": warnings,
        }


class _Point:
    """A stored point shaped like the request model, so stored and requested values go through the same checks."""

    def __init__(self, lat: float, lon: float) -> None:
        self.latitude = lat
        self.longitude = lon
