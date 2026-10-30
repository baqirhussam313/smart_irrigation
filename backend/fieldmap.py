"""2D field map: where each zone, sensor and pump is drawn.

HARD RULE: the layout is display-only. This module reads the controller's state to describe it; the controller, the
rules, the store and the pump safety code never import this module, and nothing here starts, stops or limits a pump
or changes an irrigation decision (tests/test_fieldmap.py checks the imports statically and the behaviour).

Geometry: a zone is a rectangle in fractions (0..1) of the map. A sensor's or pump's position is a fraction (0..1) of
its own zone's rectangle, so moving or resizing a zone carries its sensors and pumps along.
"""

from __future__ import annotations

import threading
from dataclasses import dataclass
from datetime import datetime
from typing import Any, Callable, Iterable

from config import EMERGENCY_ALL_META_KEY, MAP_WET_MARGIN, emergency_zone_meta_key
from db import Database
from security import ApiError, AuditLogger
from store import parse_dt

EPS = 1e-9
MIN_SIDE = 0.05  # a zone rectangle is at least 5 % of the map wide and tall
MAX_BATCH_ZONES = 50
MAX_BATCH_ITEMS = 200  # sensors, and separately pumps, in one PUT /api/map/layout
_AUTO_SIZES = (0.3, 0.2, 0.12, 0.08, MIN_SIDE)
_AUTO_STEP = 0.01


@dataclass(frozen=True)
class Rect:
    x: float
    y: float
    w: float
    h: float

    def inside_map(self) -> bool:
        return (
            self.x >= -EPS and self.y >= -EPS and self.w >= MIN_SIDE - EPS and self.h >= MIN_SIDE - EPS
            and self.x + self.w <= 1 + EPS and self.y + self.h <= 1 + EPS
        )

    def overlaps(self, other: "Rect") -> bool:
        """Touching edges is fine; sharing any area is not."""
        return (
            self.x < other.x + other.w - EPS and other.x < self.x + self.w - EPS
            and self.y < other.y + other.h - EPS and other.y < self.y + self.h - EPS
        )


def first_free_slot(taken: Iterable[Rect]) -> Rect | None:
    """The first rectangle (scanning left to right, top to bottom, biggest size first) that overlaps nothing."""
    taken = list(taken)
    for size in _AUTO_SIZES:
        steps = int(round((1 - size) / _AUTO_STEP))
        for row in range(steps + 1):
            for col in range(steps + 1):
                candidate = Rect(round(col * _AUTO_STEP, 6), round(row * _AUTO_STEP, 6), size, size)
                if not any(candidate.overlaps(t) for t in taken):
                    return candidate
    return None


def moisture_state(moisture: float | None, moisture_min: float | None, moisture_target: float | None) -> str:
    """dry below the plant's minimum, wet well above its target, ok between; unknown without data or a plant."""
    if moisture is None or moisture_min is None or moisture_target is None:
        return "unknown"
    if moisture < moisture_min:
        return "dry"
    if moisture > moisture_target + MAP_WET_MARGIN:
        return "wet"
    return "ok"


def _default_slots(count: int, row_y: float) -> list[tuple[float, float]]:
    return [(round((i + 1) / (count + 1), 4), row_y) for i in range(count)]


class FieldMap:
    def __init__(self, controller: Any, db: Database, audit: AuditLogger, clock: Callable[[], datetime]) -> None:
        self._c = controller
        self._db = db
        self._audit = audit
        self._clock = clock
        self._lock = threading.RLock()

    # ------------------------------------------------------------ layout rows

    @staticmethod
    def _rect_of(zone: dict) -> Rect | None:
        if zone.get("layout_x") is None:
            return None
        return Rect(zone["layout_x"], zone["layout_y"], zone["layout_w"], zone["layout_h"])

    def _zones(self) -> list[dict]:
        return self._c.store.list_zones()

    def _write_rect(self, zone_id: int, rect: Rect) -> None:
        self._db.execute(
            "UPDATE zones SET layout_x = ?, layout_y = ?, layout_w = ?, layout_h = ? WHERE id = ?",
            (rect.x, rect.y, rect.w, rect.h, zone_id),
        )

    def _check_no_overlap(self, final: dict[int, Rect | None]) -> None:
        names = {z["id"]: z["name"] for z in self._zones()}
        placed = [(zid, rect) for zid, rect in sorted(final.items()) if rect is not None]
        for i, (zid, rect) in enumerate(placed):
            if not rect.inside_map():
                raise ApiError(422, "layout_out_of_bounds", f"مستطيل «{names[zid]}» يخرج عن حدود الخريطة أو أصغر من الحد الأدنى.")
            for other_id, other in placed[i + 1:]:
                if rect.overlaps(other):
                    raise ApiError(409, "layout_overlap", f"المجموعتان «{names[zid]}» و«{names[other_id]}» تتداخلان على الخريطة.")

    def _final_rects(self, changes: dict[int, Rect]) -> dict[int, Rect | None]:
        final = {z["id"]: self._rect_of(z) for z in self._zones()}
        final.update(changes)
        return final

    # ------------------------------------------------------------ writes

    def set_zone_layout(self, zone_id: int, rect: Rect, actor: str, ip: str) -> dict:
        with self._lock, self._db.transaction():
            self._c.require_zone(zone_id)
            self._check_no_overlap(self._final_rects({zone_id: rect}))
            self._write_rect(zone_id, rect)
            self._audit.log(
                actor, "map_zone_layout", "ok", ip=ip,
                params={"zone_id": zone_id, "x": rect.x, "y": rect.y, "width": rect.w, "height": rect.h},
            )
        return self._layout_view(rect)

    def _item_row(self, table: str, item_id: int) -> dict:
        row = self._db.query_one(f"SELECT id, zone_id FROM {table} WHERE id = ?", (item_id,))
        if row is None:
            code = "sensor_not_found" if table == "sensors" else "pump_not_found"
            raise ApiError(404, code, "الحساس غير موجود." if table == "sensors" else "المضخة غير موجودة.")
        if row["zone_id"] is None:
            raise ApiError(409, "not_in_zone", "ضع العنصر في مجموعة أولاً ثم حدّد موقعه على الخريطة.")
        return row

    def _write_position(self, table: str, row: dict, x: float, y: float) -> None:
        self._db.execute(
            f"UPDATE {table} SET pos_x = ?, pos_y = ?, pos_zone = ? WHERE id = ?", (x, y, row["zone_id"], row["id"])
        )

    def set_position(self, kind: str, item_id: int, x: float, y: float, actor: str, ip: str) -> dict:
        table = "sensors" if kind == "sensor" else "pumps"
        with self._lock, self._db.transaction():
            row = self._item_row(table, item_id)
            self._write_position(table, row, x, y)
            self._audit.log(actor, f"map_position_{kind}", "ok", ip=ip, params={f"{kind}_id": item_id, "x": x, "y": y})
        return {f"{kind}_id": item_id, "zone_id": row["zone_id"], "x": x, "y": y}

    def set_batch(self, zones: list[dict], sensors: list[dict], pumps: list[dict], actor: str, ip: str) -> dict:
        """All or nothing: everything is validated against the final state first, then written in one transaction."""
        ids = [z["zone_id"] for z in zones]
        if len(set(ids)) != len(ids):
            raise ApiError(422, "duplicate_ids", "مجموعة مكررة في الدفعة.")
        for label, items, key in (("حساس", sensors, "sensor_id"), ("مضخة", pumps, "pump_id")):
            keys = [i[key] for i in items]
            if len(set(keys)) != len(keys):
                raise ApiError(422, "duplicate_ids", f"{label} مكرر في الدفعة.")
        with self._lock, self._db.transaction():
            for zone_id in ids:
                self._c.require_zone(zone_id)
            changes = {z["zone_id"]: Rect(z["x"], z["y"], z["width"], z["height"]) for z in zones}
            self._check_no_overlap(self._final_rects(changes))
            rows_s = [(self._item_row("sensors", s["sensor_id"]), s) for s in sensors]
            rows_p = [(self._item_row("pumps", p["pump_id"]), p) for p in pumps]
            # Writes start only now: any refusal above leaves the database untouched.
            for zone_id, rect in changes.items():
                self._write_rect(zone_id, rect)
            for row, s in rows_s:
                self._write_position("sensors", row, s["x"], s["y"])
            for row, p in rows_p:
                self._write_position("pumps", row, p["x"], p["y"])
            self._audit.log(
                actor, "map_layout_batch", "ok", ip=ip,
                params={"zones": len(zones), "sensors": len(sensors), "pumps": len(pumps)},
            )
        return {"ok": True, "zones": len(zones), "sensors": len(sensors), "pumps": len(pumps)}

    # ------------------------------------------------------------ the map

    @staticmethod
    def _layout_view(rect: Rect | None) -> dict | None:
        return None if rect is None else {"x": rect.x, "y": rect.y, "width": rect.w, "height": rect.h}

    def _auto_place(self, zones: list[dict]) -> None:
        """Give every zone without a rectangle the first free slot. Stored, so the map stays stable afterwards."""
        missing = [z for z in zones if self._rect_of(z) is None]
        if not missing:
            return
        with self._db.transaction():
            taken = [r for r in (self._rect_of(z) for z in self._zones()) if r is not None]
            for zone in missing:
                slot = first_free_slot(taken)
                if slot is None:
                    continue  # the map is full: the zone stays unplaced (layout: null) and nothing overlaps
                self._write_rect(zone["id"], slot)
                taken.append(slot)
                zone["layout_x"], zone["layout_y"], zone["layout_w"], zone["layout_h"] = slot.x, slot.y, slot.w, slot.h
                self._audit.log("system", "map_autolayout", "ok", params={"zone_id": zone["id"]})

    def _placed_items(self, items: list[dict], zone_id: int, row_y: float, view: Callable[[dict], dict]) -> list[dict]:
        defaults = _default_slots(len(items), row_y)
        out = []
        for item, (dx, dy) in zip(items, defaults):
            has_pos = item.get("pos_x") is not None and item.get("pos_zone") == zone_id
            out.append({**view(item), "x": item["pos_x"] if has_pos else dx, "y": item["pos_y"] if has_pos else dy})
        return out

    def _stop_state(self, pump_ids: list[int], pressed: list[datetime | None]) -> dict:
        """The emergency stop of this scope: active from the last press until one of its pumps runs again."""
        times = [t for t in pressed if t is not None]
        at = max(times) if times else None
        active = False
        if at is not None and pump_ids:
            runtimes = [self._c.safety.pumps[p] for p in pump_ids]
            resumed = any(r.running or (r.last_stopped_at is not None and r.last_stopped_at > at) for r in runtimes)
            active = not resumed
        return {"active": active, "at": at}

    def build(self) -> dict:
        c = self._c
        with c.lock, self._lock:
            zones = self._zones()
            self._auto_place(zones)
            now = self._clock()
            offline_after = c.settings.sensor_offline_seconds
            all_pressed = parse_dt(c.store.meta_get(EMERGENCY_ALL_META_KEY))
            out_zones = []
            for zone in zones:
                zid = zone["id"]
                plant = c.store.get_plant(zone["plant_id"]) if zone["plant_id"] else None
                reading = c.zone_reading(zid, now, fresh_only=True)
                moisture = reading["moisture"] if reading else None
                m_min = plant["moisture_min"] if plant else None
                m_target = plant["moisture_target"] if plant else None
                alerts = [a for a in c.list_alerts(zid) if a["active"]]
                zone_pumps = c.store.list_pumps(zone_id=zid)

                def sensor_view(s: dict) -> dict:
                    seen_at = parse_dt(s["last_seen"])
                    online = seen_at is not None and (now - seen_at).total_seconds() <= offline_after
                    return {"sensor_id": s["id"], "name": s["name"], "kind": s["kind"], "online": online}

                def pump_view(p: dict) -> dict:
                    return {
                        "pump_id": p["id"], "name": p["name"], "kind": p["kind"],
                        "running": c.safety.is_running(p["id"]),
                    }

                out_zones.append({
                    "zone_id": zid,
                    "name": zone["name"],
                    "plant_id": zone["plant_id"],
                    "plant_name_ar": plant["name_ar"] if plant else None,
                    "layout": self._layout_view(self._rect_of(zone)),
                    "moisture": moisture,
                    "moisture_state": moisture_state(moisture, m_min, m_target),
                    "moisture_min": m_min,
                    "moisture_target": m_target,
                    "auto_mode": zone["auto_mode"],
                    "active_alerts": len(alerts),
                    "alerts": [
                        {"id": a["id"], "type": a["type"], "severity": a["severity"], "message_ar": a["message_ar"]}
                        for a in alerts
                    ],
                    "critical_alert": any(a["severity"] == "critical" for a in alerts),
                    "emergency_stop": self._stop_state(
                        [p["id"] for p in zone_pumps],
                        [all_pressed, parse_dt(c.store.meta_get(emergency_zone_meta_key(zid)))],
                    ),
                    "sensors": self._placed_items(c.store.list_sensors(zone_id=zid), zid, 0.3, sensor_view),
                    "pumps": self._placed_items(zone_pumps, zid, 0.7, pump_view),
                })
            return {
                "zones": out_zones,
                "critical_alert": any(z["critical_alert"] for z in out_zones),
                "emergency_stop": self._stop_state([p["id"] for p in c.store.list_pumps()], [all_pressed]),
                "generated_at": now,
            }
