"""Data access for every table. No business rules here, only SQL."""

from __future__ import annotations

import json
from datetime import date, datetime
from typing import Any

from db import Database
from stats import DayStats


def iso(value: datetime | None) -> str | None:
    return value.isoformat() if value is not None else None


def parse_dt(value: str | None) -> datetime | None:
    return datetime.fromisoformat(value) if value else None


# Columns that update_row() may touch, per table. Column names never come from clients.
_UPDATABLE: dict[str, frozenset[str]] = {
    "devices": frozenset(
        {
            "name", "token_hash", "simulated", "last_seen", "wifi_rssi", "reboot_until", "pending_reboot",
            "pending_sync", "paired", "hardware_id", "device_type",
        }
    ),
    "plants": frozenset(
        {
            "name_ar", "name_en", "scientific_name", "kc", "kc_source_note", "moisture_min",
            "moisture_target", "nitrogen", "phosphorus", "potassium", "description_ar",
        }
    ),
    "zones": frozenset(
        {
            "name", "plant_id", "area_m2", "irrigation_type", "irrigation_efficiency", "baseline_daily_liters",
            "auto_mode", "latitude", "longitude", "location_name", "notifications_enabled",
            "boundary_json", "land_type", "boundary_area_m2", "center_lat", "center_lon",
        }
    ),
    "sensors": frozenset({"zone_id", "name", "kind", "last_reading_id", "last_seen"}),
    "pumps": frozenset({"zone_id", "name", "flow_lpm"}),
    "alerts": frozenset({"message_ar", "updated_at", "active", "acknowledged", "resolved_at"}),
}

_PUMP_RUNTIME_COLUMNS = (
    "running", "started_at", "deadline", "deadline_reason", "accounted_until",
    "last_stopped_at", "last_stop_reason", "daily_used_liters", "day", "started_by",
)


def _convert(value: Any) -> Any:
    if isinstance(value, datetime):
        return value.isoformat()
    if isinstance(value, bool):
        return int(value)
    return value


def boundary_view(zone: dict) -> dict:
    """A zone's stored land boundary as the API shows it (every field None when it has none or it is unreadable)."""
    empty = {"boundary": None, "land_type": None, "boundary_area_m2": None, "center_latitude": None, "center_longitude": None}
    if not zone.get("boundary_json"):
        return empty
    try:
        points = [{"latitude": float(p["lat"]), "longitude": float(p["lon"])} for p in json.loads(zone["boundary_json"])]
    except (ValueError, KeyError, TypeError):
        return empty
    return {
        "boundary": points, "land_type": zone.get("land_type"), "boundary_area_m2": zone.get("boundary_area_m2"),
        "center_latitude": zone.get("center_lat"), "center_longitude": zone.get("center_lon"),
    }


class Store:
    def __init__(self, db: Database) -> None:
        self.db = db

    # ------------------------------------------------------------ generic

    def _update_row(self, table: str, row_id: Any, fields: dict[str, Any]) -> None:
        if not fields:
            return
        unknown = set(fields) - _UPDATABLE[table]
        if unknown:
            raise ValueError(f"cannot update {table}.{sorted(unknown)[0]}")
        assignments = ", ".join(f"{column} = ?" for column in fields)
        self.db.execute(
            f"UPDATE {table} SET {assignments} WHERE id = ?",  # noqa: S608 - column names are whitelisted
            (*[_convert(v) for v in fields.values()], row_id),
        )

    # ------------------------------------------------------------ meta

    def meta_get(self, key: str, default: str | None = None) -> str | None:
        row = self.db.query_one("SELECT value FROM meta WHERE key = ?", (key,))
        return row["value"] if row else default

    def meta_set(self, key: str, value: Any) -> None:
        self.db.execute(
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (key, str(value)),
        )

    # ------------------------------------------------------------ devices

    def create_device(
        self, device_id: str, name: str, token_hash: str, simulated: bool, is_legacy: bool, now: datetime,
        paired: bool = True, device_type: str = "generic",
    ) -> None:
        self.db.execute(
            "INSERT INTO devices(id, name, token_hash, simulated, is_legacy, created_at, paired, device_type)"
            " VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            (device_id, name, token_hash, int(simulated), int(is_legacy), now.isoformat(), int(paired), device_type),
        )

    # ------------------------------------------------------------ pairing codes (hashes only)

    def add_pairing_code(self, code_hash: str, device_id: str, now: datetime, expires_at: datetime) -> None:
        self.db.execute(
            "INSERT INTO pairing_codes(code_hash, device_id, created_at, expires_at) VALUES(?, ?, ?, ?)",
            (code_hash, device_id, now.isoformat(), expires_at.isoformat()),
        )

    def find_open_code(self, code_hash: str) -> dict | None:
        """The code row for this hash that has not been used yet (it may still be expired)."""
        return self.db.query_one(
            "SELECT * FROM pairing_codes WHERE code_hash = ? AND used_at IS NULL ORDER BY id DESC LIMIT 1",
            (code_hash,),
        )

    def use_code(self, code_id: int, now: datetime) -> None:
        self.db.execute("UPDATE pairing_codes SET used_at = ? WHERE id = ?", (now.isoformat(), code_id))

    def drop_codes(self, device_id: str) -> None:
        self.db.execute("DELETE FROM pairing_codes WHERE device_id = ?", (device_id,))

    def last_code_expiry(self, device_id: str) -> str | None:
        row = self.db.query_one(
            "SELECT expires_at FROM pairing_codes WHERE device_id = ? AND used_at IS NULL ORDER BY id DESC LIMIT 1",
            (device_id,),
        )
        return row["expires_at"] if row else None

    def get_device(self, device_id: str) -> dict | None:
        return self.db.query_one("SELECT * FROM devices WHERE id = ?", (device_id,))

    def get_device_by_token_hash(self, token_hash: str) -> dict | None:
        return self.db.query_one("SELECT * FROM devices WHERE token_hash = ?", (token_hash,))

    def get_legacy_device(self) -> dict | None:
        return self.db.query_one("SELECT * FROM devices WHERE is_legacy = 1 ORDER BY created_at LIMIT 1")

    def list_devices(self) -> list[dict]:
        return self.db.query("SELECT * FROM devices ORDER BY created_at, id")

    def update_device(self, device_id: str, **fields: Any) -> None:
        self._update_row("devices", device_id, fields)

    def delete_device(self, device_id: str) -> None:
        """Remove the device row. Its sensors and pumps must already be gone."""
        self.db.execute("DELETE FROM pairing_codes WHERE device_id = ?", (device_id,))
        self.db.execute("DELETE FROM devices WHERE id = ?", (device_id,))

    def mark_device_seen(self, device_id: str, now: datetime, wifi_rssi: int | None = None) -> None:
        self.db.execute(
            "UPDATE devices SET last_seen = ?, wifi_rssi = COALESCE(?, wifi_rssi) WHERE id = ?",
            (now.isoformat(), wifi_rssi, device_id),
        )

    # ------------------------------------------------------------ plants

    def create_plant(self, plant: dict, now: datetime) -> None:
        self.db.execute(
            "INSERT INTO plants(id, name_ar, name_en, scientific_name, kc, kc_source_note, moisture_min,"
            " moisture_target, nitrogen, phosphorus, potassium, description_ar, template_id, created_at)"
            " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                plant["id"], plant["name_ar"], plant.get("name_en", ""), plant.get("scientific_name", ""),
                plant.get("kc"), plant.get("kc_source_note"), plant["moisture_min"], plant["moisture_target"],
                plant["nitrogen"], plant["phosphorus"], plant["potassium"], plant.get("description_ar", ""),
                plant.get("template_id"), now.isoformat(),
            ),
        )

    def get_plant(self, plant_id: str) -> dict | None:
        return self.db.query_one("SELECT * FROM plants WHERE id = ?", (plant_id,))

    def list_plants(self) -> list[dict]:
        return self.db.query("SELECT * FROM plants ORDER BY created_at, id")

    def update_plant(self, plant_id: str, **fields: Any) -> None:
        self._update_row("plants", plant_id, fields)

    # ------------------------------------------------------------ zones

    def create_zone(self, zone: dict, now: datetime) -> int:
        return self.db.insert(
            "INSERT INTO zones(name, plant_id, area_m2, irrigation_type, irrigation_efficiency,"
            " baseline_daily_liters, auto_mode, created_at, latitude, longitude, location_name, notifications_enabled)"
            " VALUES(?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)",
            (
                zone["name"], zone.get("plant_id"), zone.get("area_m2", 0.0), zone.get("irrigation_type", "drip"),
                zone.get("irrigation_efficiency", 0.9), zone.get("baseline_daily_liters", 240.0), now.isoformat(),
                zone.get("latitude"), zone.get("longitude"), zone.get("location_name"),
                int(zone.get("notifications_enabled", True)),
            ),
        )

    @staticmethod
    def _zone(row: dict | None) -> dict | None:
        if row is not None:
            row["auto_mode"] = bool(row["auto_mode"])
            row["notifications_enabled"] = bool(row["notifications_enabled"])
        return row

    def get_zone(self, zone_id: int) -> dict | None:
        return self._zone(self.db.query_one("SELECT * FROM zones WHERE id = ?", (zone_id,)))

    def get_zone_by_name(self, name: str) -> dict | None:
        return self._zone(self.db.query_one("SELECT * FROM zones WHERE name = ?", (name,)))

    def list_zones(self) -> list[dict]:
        return [self._zone(row) for row in self.db.query("SELECT * FROM zones ORDER BY id")]  # type: ignore[misc]

    def first_zone(self) -> dict | None:
        return self._zone(self.db.query_one("SELECT * FROM zones ORDER BY id LIMIT 1"))

    def update_zone(self, zone_id: int, **fields: Any) -> None:
        self._update_row("zones", zone_id, fields)

    def delete_zone(self, zone_id: int) -> None:
        """Remove the zone and its history. Sensors and pumps are kept but released (zone_id NULL)."""
        self.db.execute("UPDATE sensors SET zone_id = NULL WHERE zone_id = ?", (zone_id,))
        self.db.execute("UPDATE pumps SET zone_id = NULL WHERE zone_id = ?", (zone_id,))
        self.db.execute("UPDATE readings SET zone_id = NULL WHERE zone_id = ?", (zone_id,))
        self.db.execute("DELETE FROM alerts WHERE zone_id = ?", (zone_id,))
        self.db.execute("DELETE FROM decisions WHERE zone_id = ?", (zone_id,))
        self.db.execute("DELETE FROM daily_stats WHERE zone_id = ?", (zone_id,))
        self.db.execute("DELETE FROM zones WHERE id = ?", (zone_id,))

    # ------------------------------------------------------------ sensors

    def create_sensor(
        self, device_id: str, name: str, zone_id: int | None, now: datetime, kind: str = "moisture"
    ) -> int:
        return self.db.insert(
            "INSERT INTO sensors(device_id, zone_id, name, kind, created_at) VALUES(?, ?, ?, ?, ?)",
            (device_id, zone_id, name, kind, now.isoformat()),
        )

    def get_sensor(self, sensor_id: int) -> dict | None:
        return self.db.query_one("SELECT * FROM sensors WHERE id = ?", (sensor_id,))

    def list_sensors(
        self, zone_id: int | None = None, device_id: str | None = None, simulated_only: bool = False
    ) -> list[dict]:
        sql = "SELECT s.* FROM sensors s JOIN devices d ON d.id = s.device_id WHERE 1 = 1"
        params: list[Any] = []
        if zone_id is not None:
            sql += " AND s.zone_id = ?"
            params.append(zone_id)
        if device_id is not None:
            sql += " AND s.device_id = ?"
            params.append(device_id)
        if simulated_only:
            sql += " AND d.simulated = 1"
        return self.db.query(sql + " ORDER BY s.id", params)

    def update_sensor(self, sensor_id: int, **fields: Any) -> None:
        self._update_row("sensors", sensor_id, fields)

    def delete_sensor(self, sensor_id: int) -> None:
        self.db.execute("DELETE FROM readings WHERE sensor_id = ?", (sensor_id,))
        self.db.execute("DELETE FROM sensors WHERE id = ?", (sensor_id,))

    # ------------------------------------------------------------ pumps

    def create_pump(
        self, device_id: str, kind: str, name: str, flow_lpm: float | None, zone_id: int | None, now: datetime
    ) -> int:
        return self.db.insert(
            "INSERT INTO pumps(device_id, zone_id, kind, name, flow_lpm, created_at) VALUES(?, ?, ?, ?, ?, ?)",
            (device_id, zone_id, kind, name, flow_lpm, now.isoformat()),
        )

    @staticmethod
    def _pump(row: dict | None) -> dict | None:
        if row is not None:
            row["running"] = bool(row["running"])
        return row

    def get_pump(self, pump_id: int) -> dict | None:
        return self._pump(self.db.query_one("SELECT * FROM pumps WHERE id = ?", (pump_id,)))

    def list_pumps(self, zone_id: int | None = None, device_id: str | None = None, kind: str | None = None) -> list[dict]:
        sql = "SELECT * FROM pumps WHERE 1 = 1"
        params: list[Any] = []
        if zone_id is not None:
            sql += " AND zone_id = ?"
            params.append(zone_id)
        if device_id is not None:
            sql += " AND device_id = ?"
            params.append(device_id)
        if kind is not None:
            sql += " AND kind = ?"
            params.append(kind)
        return [self._pump(row) for row in self.db.query(sql + " ORDER BY id", params)]  # type: ignore[misc]

    def update_pump(self, pump_id: int, **fields: Any) -> None:
        self._update_row("pumps", pump_id, fields)

    def delete_pump(self, pump_id: int) -> None:
        self.db.execute("DELETE FROM pump_commands WHERE pump_id = ?", (pump_id,))
        self.db.execute("DELETE FROM pumps WHERE id = ?", (pump_id,))

    # ------------------------------------------------------------ relay pump commands

    def pump_device_type(self, pump_id: int) -> str | None:
        """The type of the device that owns this pump ('generic' when never set); None when the pump does not exist."""
        row = self.db.query_one(
            "SELECT d.device_type FROM pumps p JOIN devices d ON d.id = p.device_id WHERE p.id = ?", (pump_id,)
        )
        return None if row is None else (row["device_type"] or "generic")

    def add_pump_command(self, command: dict) -> None:
        self.db.execute(
            "INSERT INTO pump_commands(command_id, pump_id, action, duration_sec, reason, created_at, expires_at)"
            " VALUES(?, ?, ?, ?, ?, ?, ?)",
            (
                command["command_id"], command["pump_id"], command["action"], command["duration_sec"],
                command.get("reason"), command["created_at"].isoformat(), command["expires_at"].isoformat(),
            ),
        )

    def latest_pump_command(self, pump_id: int) -> dict | None:
        return self.db.query_one("SELECT * FROM pump_commands WHERE pump_id = ? ORDER BY id DESC LIMIT 1", (pump_id,))

    def get_pump_command(self, command_id: str) -> dict | None:
        return self.db.query_one("SELECT * FROM pump_commands WHERE command_id = ?", (command_id,))

    def ack_pump_command(self, command_id: str, now: datetime, state: str, detail: str | None) -> None:
        self.db.execute(
            "UPDATE pump_commands SET acked_at = ?, ack_state = ?, ack_detail = ? WHERE command_id = ?",
            (now.isoformat(), state, detail, command_id),
        )

    def prune_pump_commands(self, before: datetime) -> None:
        """Old commands go, but the newest one of every pump stays (it is the pump's current command)."""
        self.db.execute(
            "DELETE FROM pump_commands WHERE created_at < ? AND id NOT IN (SELECT MAX(id) FROM pump_commands GROUP BY pump_id)",
            (before.isoformat(),),
        )

    def save_pump_runtime(self, pump_id: int, runtime: dict[str, Any]) -> None:
        assignments = ", ".join(f"{column} = ?" for column in _PUMP_RUNTIME_COLUMNS)
        self.db.execute(
            f"UPDATE pumps SET {assignments} WHERE id = ?",  # noqa: S608 - fixed column list
            (*[_convert(runtime[c]) for c in _PUMP_RUNTIME_COLUMNS], pump_id),
        )

    # ------------------------------------------------------------ readings

    def insert_reading(self, sensor_id: int, device_id: str, zone_id: int | None, now: datetime, data: dict) -> int:
        return self.db.insert(
            "INSERT INTO readings(sensor_id, device_id, zone_id, ts, moisture, nitrogen, phosphorus, potassium,"
            " soil_temperature, reservoir_level, battery, wifi_rssi, battery_v) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                sensor_id, device_id, zone_id, now.isoformat(), data["moisture"], data["nitrogen"],
                data["phosphorus"], data["potassium"], data.get("soil_temperature"), data.get("reservoir_level"),
                data.get("battery"), data.get("wifi_rssi"), data.get("battery_v"),
            ),
        )

    def zone_latest_readings(self, zone_id: int) -> list[dict]:
        """Newest reading of every sensor currently assigned to the zone."""
        return self.db.query(
            "SELECT r.* FROM sensors s JOIN readings r ON r.id = s.last_reading_id"
            " WHERE s.zone_id = ? ORDER BY s.id",
            (zone_id,),
        )

    def count_readings(self) -> int:
        return int(self.db.query_one("SELECT COUNT(*) AS n FROM readings")["n"])  # type: ignore[index]

    def prune_readings(self, before: datetime) -> int:
        return self.db.execute(
            "DELETE FROM readings WHERE ts < ? AND id NOT IN (SELECT last_reading_id FROM sensors"
            " WHERE last_reading_id IS NOT NULL)",
            (before.isoformat(),),
        )

    def prune_history(self, before: datetime) -> None:
        """Drop old resolved alerts and old decision log rows."""
        self.db.execute("DELETE FROM alerts WHERE active = 0 AND updated_at < ?", (before.isoformat(),))
        self.db.execute("DELETE FROM decisions WHERE ts < ?", (before.isoformat(),))
        self.prune_pump_commands(before)

    # ------------------------------------------------------------ alerts

    def find_active_alert(self, zone_id: int | None, alert_type: str) -> dict | None:
        return self.db.query_one(
            "SELECT * FROM alerts WHERE zone_id IS ? AND type = ? AND active = 1 LIMIT 1", (zone_id, alert_type)
        )

    def insert_alert(self, alert: dict) -> None:
        self.db.execute(
            "INSERT INTO alerts(id, zone_id, type, severity, message_ar, created_at, updated_at, active, acknowledged)"
            " VALUES(?, ?, ?, ?, ?, ?, ?, 1, 0)",
            (
                alert["id"], alert["zone_id"], alert["type"], alert["severity"], alert["message_ar"],
                alert["created_at"].isoformat(), alert["updated_at"].isoformat(),
            ),
        )

    def update_alert(self, alert_id: str, **fields: Any) -> None:
        self._update_row("alerts", alert_id, fields)

    def get_alert(self, alert_id: str) -> dict | None:
        return self.db.query_one("SELECT * FROM alerts WHERE id = ?", (alert_id,))

    def list_alerts(self, zone_id: int | None = None, limit: int = 50) -> list[dict]:
        sql = "SELECT * FROM alerts"
        params: list[Any] = []
        if zone_id is not None:
            sql += " WHERE zone_id = ?"
            params.append(zone_id)
        sql += " ORDER BY active DESC, updated_at DESC LIMIT ?"
        params.append(limit)
        return self.db.query(sql, params)

    def count_active_alerts(self, zone_id: int | None = None) -> int:
        sql = "SELECT COUNT(*) AS n FROM alerts WHERE active = 1"
        params: list[Any] = []
        if zone_id is not None:
            sql += " AND zone_id = ?"
            params.append(zone_id)
        return int(self.db.query_one(sql, params)["n"])  # type: ignore[index]

    # ------------------------------------------------------------ decisions

    def insert_decision(
        self, zone_id: int, now: datetime, code: str, text_ar: str, water: bool | None, fertilizer: bool | None,
        timing_code: str | None = None,
    ) -> None:
        self.db.execute(
            "INSERT INTO decisions(zone_id, ts, code, text_ar, water_action, fertilizer_action, timing_code)"
            " VALUES(?, ?, ?, ?, ?, ?, ?)",
            (
                zone_id, now.isoformat(), code, text_ar,
                None if water is None else int(water), None if fertilizer is None else int(fertilizer), timing_code,
            ),
        )

    def latest_decision(self, zone_id: int) -> dict | None:
        return self.db.query_one("SELECT * FROM decisions WHERE zone_id = ? ORDER BY id DESC LIMIT 1", (zone_id,))

    def list_decisions(self, zone_id: int, limit: int = 50) -> list[dict]:
        return self.db.query("SELECT * FROM decisions WHERE zone_id = ? ORDER BY id DESC LIMIT ?", (zone_id, limit))

    # ------------------------------------------------------------ daily statistics

    def add_liters(self, zone_id: int, day: date, pump_kind: str, liters: float, estimated: bool) -> None:
        if liters <= 0:
            return
        water = liters if pump_kind == "water" else 0.0
        fertilizer = liters if pump_kind == "fertilizer" else 0.0
        self.db.execute(
            "INSERT INTO daily_stats(zone_id, day, water_liters, fertilizer_liters, volume_estimated)"
            " VALUES(?, ?, ?, ?, ?) ON CONFLICT(zone_id, day) DO UPDATE SET"
            " water_liters = water_liters + excluded.water_liters,"
            " fertilizer_liters = fertilizer_liters + excluded.fertilizer_liters,"
            " volume_estimated = MAX(volume_estimated, excluded.volume_estimated)",
            (zone_id, day.isoformat(), water, fertilizer, int(estimated)),
        )

    def add_reading_stats(self, zone_id: int, day: date, reading: dict) -> None:
        self.db.execute(
            "INSERT INTO daily_stats(zone_id, day, moisture_sum, nitrogen_sum, phosphorus_sum, potassium_sum, samples)"
            " VALUES(?, ?, ?, ?, ?, ?, 1) ON CONFLICT(zone_id, day) DO UPDATE SET"
            " moisture_sum = moisture_sum + excluded.moisture_sum,"
            " nitrogen_sum = nitrogen_sum + excluded.nitrogen_sum,"
            " phosphorus_sum = phosphorus_sum + excluded.phosphorus_sum,"
            " potassium_sum = potassium_sum + excluded.potassium_sum,"
            " samples = samples + 1",
            (zone_id, day.isoformat(), reading["moisture"], reading["nitrogen"], reading["phosphorus"], reading["potassium"]),
        )

    def load_days(self, zone_id: int, start: date, end: date) -> dict[date, DayStats]:
        rows = self.db.query(
            "SELECT * FROM daily_stats WHERE zone_id = ? AND day >= ? AND day <= ?",
            (zone_id, start.isoformat(), end.isoformat()),
        )
        return {
            date.fromisoformat(row["day"]): DayStats(
                water_liters=row["water_liters"],
                fertilizer_liters=row["fertilizer_liters"],
                volume_estimated=bool(row["volume_estimated"]),
                moisture_sum=row["moisture_sum"],
                nitrogen_sum=row["nitrogen_sum"],
                phosphorus_sum=row["phosphorus_sum"],
                potassium_sum=row["potassium_sum"],
                samples=row["samples"],
            )
            for row in rows
        }

    def has_stats(self, zone_id: int) -> bool:
        return self.db.query_one("SELECT 1 AS x FROM daily_stats WHERE zone_id = ? LIMIT 1", (zone_id,)) is not None

    def save_days(self, zone_id: int, days: dict[date, DayStats]) -> None:
        for day, s in days.items():
            self.db.execute(
                "INSERT OR REPLACE INTO daily_stats(zone_id, day, water_liters, fertilizer_liters, volume_estimated,"
                " moisture_sum, nitrogen_sum, phosphorus_sum, potassium_sum, samples) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    zone_id, day.isoformat(), s.water_liters, s.fertilizer_liters, int(s.volume_estimated),
                    s.moisture_sum, s.nitrogen_sum, s.phosphorus_sum, s.potassium_sum, s.samples,
                ),
            )
