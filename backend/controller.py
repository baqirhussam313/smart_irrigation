"""SystemController: zones, devices, pumps, alerts and decisions, persisted in SQLite.

SQLite is the source of truth. The only things kept in memory are the pump safety
engine (loaded from, and written back to, the pumps table on every change), the
mock simulations and short-lived leak-detection baselines.

All mutations happen under one lock. tick() advances time for every zone:
pump accounting and auto-stop, the mock simulation, anomaly detection and, in
auto mode, each zone's own AI decision.
"""

from __future__ import annotations

import logging
import random
import secrets
import threading
import uuid
from dataclasses import dataclass, replace
from datetime import date, datetime, timedelta
from typing import Callable

from pydantic import ValidationError

import device_health
import rules
from config import EMERGENCY_ALL_META_KEY, Settings, emergency_zone_meta_key
from db import Database
from mock_device import MockDevice
from relay import RELAY_DEVICE_TYPE, RelayCommands, device_type_of
from models import (
    AI_KC_NOTE,
    LocationUpdate,
    PlantCreate,
    PlantUpdate,
    PumpCreate,
    PumpUpdate,
    SensorCreate,
    SensorReadingIn,
    SensorUpdate,
    ZoneCreate,
    ZoneUpdate,
)
from security import ApiError, AuditLogger, hash_token
from stats import SAVED_NOTE_AR, day_fraction, generate_history, summarize, window_start
from store import Store, boundary_view, iso, parse_dt
from water import DEFAULT_IRRIGATION_TYPE, IRRIGATION_EFFICIENCY_DEFAULTS, compute_water_need
from weather import WeatherService

logger = logging.getLogger("smart_irrigation.controller")

# Shown as the zone's AI status after an emergency stop switched its auto mode off.
EMERGENCY_AUTO_OFF_TEXT_AR = "تم إيقاف الطوارئ وتعطيل الري التلقائي لهذه المجموعة. فعّله من جديد عندما تريد."

Clock = Callable[[], datetime]

REBOOT_SECONDS = 8
PAIRING_CODE_SECONDS = 600  # a pairing code lives 10 minutes and works once
PAIR_MAX_FAILURES = 5  # wrong codes from one IP before it is locked out
PAIR_LOCK_SECONDS = 900
AI_MESSAGE_HOLD_SECONDS = 60
DECISION_LOG_INTERVAL_SECONDS = 60
READING_RETENTION_DAYS = 14
HISTORY_RETENTION_DAYS = 30
PRUNE_INTERVAL_SECONDS = 3600
LEGACY_DEVICE_ID = "dev_default"
DEFAULT_ZONE_NAME = "الحديقة الرئيسية"
_PASSIVE_AI_CODES = {"moisture_ok", "irrigating"}
_KIND_AR = {"water": "مضخة المياه", "fertilizer": "مضخة السماد"}
ESTIMATED_NOTE_AR = (
    "الأحجام تقديرية لأن معدل تدفق المضخة (flow_lpm) غير مضبوط. أدخل التدفق المقاس في إعدادات المضخة."
)
NO_AI_YET_TEXT = "الري التلقائي متوقف. يمكنك تفعيله من تفاصيل المجموعة."


PLANT_NOT_LINKED_AR = "اربط هذه النبتة بمجموعة أولاً"


@dataclass(frozen=True)
class CommandOutcome:
    ok: bool
    code: str
    message_ar: str
    retry_after_seconds: int | None = None
    status: int = 409  # HTTP status used when ok is False


class SystemController:
    def __init__(
        self, settings: Settings, clock: Clock, weather: WeatherService, audit: AuditLogger, db: Database
    ) -> None:
        self.settings = settings
        self.clock = clock
        self.weather = weather
        self.audit = audit
        self.db = db
        self.store = Store(db)
        self.relay = RelayCommands(self.store, audit)  # writes commands for relay_esp32 boards; never starts a pump itself
        self.lock = threading.RLock()
        self.mock = settings.device_mode == "mock"
        self.rng = random.Random(settings.sim_seed)
        self.safety = rules.PumpSafetyController(settings.tz_offset_hours, specs={})
        self.sims: dict[int, MockDevice] = {}
        self.scenario = settings.simulate_anomaly
        self._run_baselines: dict[int, rules.RunBaseline] = {}
        self._ai_state: dict[int, dict] = {}
        self._last_tick = clock()
        self._last_prune = self._last_tick
        self._pair_failures: dict[str, dict] = {}  # ip -> {count, first, locked_until}

        with self.lock, self.db.transaction():
            self._bootstrap()
            self.weather_sync = self.store.meta_get("weather_sync", "1") == "1"
            self._load_location()
            self._load_pumps()
            if self.mock:
                self._step_simulations(self._last_tick, 0.0, rules.SafetyUpdate())
            self._apply_rain_override()

    # ------------------------------------------------------------ startup

    def _bootstrap(self) -> None:
        """First run: one default zone with the legacy device, one sensor and both pumps.

        The legacy device authenticates with DEVICE_TOKEN from .env, so single-garden
        setups and older firmware keep working without registering anything.
        """
        now = self.clock()
        token_hash = hash_token(self.settings.device_token)
        legacy = self.store.get_legacy_device()
        if legacy is None:
            self.store.create_device(LEGACY_DEVICE_ID, "الجهاز الرئيسي", token_hash, self.mock, True, now)
        else:
            self.store.update_device(legacy["id"], token_hash=token_hash, simulated=self.mock)
        if self.store.meta_get("bootstrapped") is None:
            device_id = legacy["id"] if legacy else LEGACY_DEVICE_ID
            zone_id = self.store.create_zone({"name": DEFAULT_ZONE_NAME}, now)
            self.store.create_sensor(device_id, "حساس التربة الرئيسي", zone_id, now)
            for kind in ("water", "fertilizer"):
                self.store.create_pump(device_id, kind, _KIND_AR[kind], None, zone_id, now)
            self.store.meta_set("bootstrapped", "1")
        if self.mock and self.store.meta_get("history_seeded") is None:
            zone = self.store.first_zone()
            if zone is not None and not self.store.has_stats(zone["id"]):
                history = generate_history(
                    self.safety.local_day(now), self.rng,
                    water_cap=rules.PUMP_SPECS["water"].daily_cap_liters,
                    fertilizer_cap=rules.PUMP_SPECS["fertilizer"].daily_cap_liters,
                )
                self.store.save_days(zone["id"], history)
            self.store.meta_set("history_seeded", "1")

    def _load_pumps(self) -> None:
        """Restore pump counters. A pump that was running when the server stopped is stopped."""
        now = self.clock()
        for pump in self.store.list_pumps():
            runtime = rules.PumpRuntime(
                running=pump["running"],
                started_at=parse_dt(pump["started_at"]),
                deadline=parse_dt(pump["deadline"]),
                deadline_reason=pump["deadline_reason"],
                accounted_until=parse_dt(pump["accounted_until"]),
                last_stopped_at=parse_dt(pump["last_stopped_at"]),
                last_stop_reason=pump["last_stop_reason"],
                daily_used_liters=pump["daily_used_liters"],
                day=date.fromisoformat(pump["day"]) if pump["day"] else None,
                started_by=pump["started_by"],
            )
            was_running = runtime.running
            if runtime.running:
                runtime.running = False
                runtime.started_at = runtime.deadline = runtime.accounted_until = runtime.started_by = None
                runtime.last_stopped_at = now
                runtime.last_stop_reason = "server_restart"
            self.safety.add_pump(pump["id"], self._spec_for(pump), runtime)
            self._persist_pump(pump["id"])
            if was_running:
                self.relay.ensure_off(pump["id"], now, "server_restart")

    @staticmethod
    def _spec_for(pump: dict) -> rules.PumpSpec:
        base = rules.PUMP_SPECS[pump["kind"]]
        flow = pump["flow_lpm"]
        return replace(
            base,
            name_ar=pump["name"],
            flow_liters_per_minute=flow if flow else base.flow_liters_per_minute,
            flow_estimated=flow is None,
        )

    def _persist_pump(self, pump_id: int) -> None:
        rt = self.safety.pumps[pump_id]
        self.store.save_pump_runtime(
            pump_id,
            {
                "running": rt.running,
                "started_at": rt.started_at,
                "deadline": rt.deadline,
                "deadline_reason": rt.deadline_reason,
                "accounted_until": rt.accounted_until,
                "last_stopped_at": rt.last_stopped_at,
                "last_stop_reason": rt.last_stop_reason,
                "daily_used_liters": rt.daily_used_liters,
                "day": rt.day.isoformat() if rt.day else None,
                "started_by": rt.started_by,
            },
        )

    # ------------------------------------------------------------ lookups

    def default_zone_id(self) -> int | None:
        zone = self.store.first_zone()
        return zone["id"] if zone else None

    def require_zone(self, zone_id: int | None) -> dict:
        zone = self.store.first_zone() if zone_id is None else self.store.get_zone(zone_id)
        if zone is None:
            raise ApiError(404, "zone_not_found", "المنطقة غير موجودة.")
        return zone

    def _plant_profile(self, plant_id: str | None) -> rules.PlantProfile | None:
        row = self.store.get_plant(plant_id) if plant_id else None
        if row is None:
            return None
        return rules.PlantProfile(
            id=row["id"], name_ar=row["name_ar"], name_en=row["name_en"], scientific_name=row["scientific_name"],
            moisture_min=row["moisture_min"], moisture_target=row["moisture_target"], nitrogen=row["nitrogen"],
            phosphorus=row["phosphorus"], potassium=row["potassium"], description_ar=row["description_ar"],
            kc=row["kc"], kc_source_note=row["kc_source_note"], template_id=row["template_id"],
        )

    @property
    def device(self) -> MockDevice | None:
        """Simulation of the default zone's first simulated sensor (mock mode only)."""
        if not self.mock:
            return None
        zone_id = self.default_zone_id()
        if zone_id is None:
            return None
        sensors = self.store.list_sensors(zone_id=zone_id, simulated_only=True)
        return self._sim_for(sensors[0]) if sensors else None

    # ------------------------------------------------------------ device state

    @staticmethod
    def _rebooting(device: dict | None, now: datetime) -> bool:
        until = parse_dt(device["reboot_until"]) if device else None
        return until is not None and now < until

    def _device_online(self, device: dict | None, now: datetime) -> bool:
        if device is None or self._rebooting(device, now):
            return False
        seen = parse_dt(device["last_seen"])
        return seen is not None and (now - seen).total_seconds() <= self.settings.sensor_offline_seconds

    def _zone_devices(self, zone_id: int) -> list[dict]:
        ids = {s["device_id"] for s in self.store.list_sensors(zone_id=zone_id)}
        return [d for d in (self.store.get_device(i) for i in sorted(ids)) if d is not None]

    def zone_reading(self, zone_id: int, now: datetime | None = None, fresh_only: bool = False) -> dict | None:
        """Latest reading of the zone: the newest value per sensor, averaged across sensors."""
        rows = self.store.zone_latest_readings(zone_id)
        if fresh_only:
            now = now or self.clock()
            limit = self.settings.sensor_offline_seconds
            rows = [r for r in rows if (now - parse_dt(r["ts"])).total_seconds() <= limit]  # type: ignore[operator]
        if not rows:
            return None

        def mean(key: str) -> float | None:
            values = [r[key] for r in rows if r[key] is not None]
            if not values:
                return None
            return values[0] if len(values) == 1 else round(sum(values) / len(values), 1)

        def lowest(key: str):
            values = [r[key] for r in rows if r[key] is not None]
            return min(values) if values else None

        newest = max(rows, key=lambda r: r["ts"])
        return {
            "device_id": newest["device_id"],
            "zone_id": zone_id,
            "sensor_ids": [r["sensor_id"] for r in rows],
            "moisture": mean("moisture"),
            "nitrogen": mean("nitrogen"),
            "phosphorus": mean("phosphorus"),
            "potassium": mean("potassium"),
            "soil_temperature": mean("soil_temperature"),
            "reservoir_level": lowest("reservoir_level"),
            "battery": lowest("battery"),
            "wifi_rssi": lowest("wifi_rssi"),
            "timestamp": parse_dt(newest["ts"]),
        }

    # ------------------------------------------------------------ alerts

    def _raise_alert(self, zone_id: int | None, signal: rules.AlertSignal, now: datetime) -> None:
        existing = self.store.find_active_alert(zone_id, signal.type)
        if existing:
            self.store.update_alert(existing["id"], message_ar=signal.message_ar, updated_at=now)
            return
        alert_id = uuid.uuid4().hex[:12]
        self.store.insert_alert(
            {
                "id": alert_id, "zone_id": zone_id, "type": signal.type, "severity": signal.severity,
                "message_ar": signal.message_ar, "created_at": now, "updated_at": now,
            }
        )
        self.audit.log("system", "alert_raised", "ok", params={"type": signal.type, "id": alert_id, "zone_id": zone_id})

    def _resolve_alert(self, zone_id: int | None, alert_type: str, now: datetime) -> None:
        existing = self.store.find_active_alert(zone_id, alert_type)
        if existing:
            self.store.update_alert(existing["id"], active=False, resolved_at=now, updated_at=now)
            self.audit.log(
                "system", "alert_resolved", "ok", params={"type": alert_type, "id": existing["id"], "zone_id": zone_id}
            )

    def acknowledge_alert(self, alert_id: str, actor: str, ip: str) -> bool:
        with self.lock, self.db.transaction():
            if self.store.get_alert(alert_id) is None:
                return False
            now = self.clock()
            self.store.update_alert(alert_id, active=False, acknowledged=True, resolved_at=now, updated_at=now)
            self.audit.log(actor, "alert_ack", "ok", ip=ip, params={"id": alert_id})
            return True

    @staticmethod
    def _alert_view(row: dict) -> dict:
        return {
            **row,
            "active": bool(row["active"]),
            "acknowledged": bool(row["acknowledged"]),
            "created_at": parse_dt(row["created_at"]),
            "updated_at": parse_dt(row["updated_at"]),
            "resolved_at": parse_dt(row["resolved_at"]),
        }

    def list_alerts(self, zone_id: int | None = None) -> list[dict]:
        with self.lock:
            return [self._alert_view(r) for r in self.store.list_alerts(zone_id)]

    def record_out_of_range(self, device_id: str, fields: list[str]) -> None:
        """A device sent a physically impossible value: reject it and raise an alert for its zone."""
        with self.lock, self.db.transaction():
            sensors = self.store.list_sensors(device_id=device_id)
            zone_id = sensors[0]["zone_id"] if sensors else None
            self._raise_alert(zone_id, rules.out_of_range_signal(fields), self.clock())
            self.audit.log(f"device:{device_id}", "sensor_ingest", "refused", params={"fields": fields})

    # ------------------------------------------------------------ ingest

    def _store_reading(self, sensor: dict, device: dict, data: dict, now: datetime) -> None:
        zone_id = sensor["zone_id"]
        reading_id = self.store.insert_reading(sensor["id"], device["id"], zone_id, now, data)
        self.store.update_sensor(sensor["id"], last_reading_id=reading_id, last_seen=now)
        self.store.mark_device_seen(device["id"], now, data.get("wifi_rssi"))
        if zone_id is not None:
            self.store.add_reading_stats(zone_id, self.safety.local_day(now), data)
        self._resolve_alert(zone_id, "sensor_offline", now)
        battery_signal = rules.check_battery(data.get("battery"))
        if battery_signal:
            self._raise_alert(zone_id, battery_signal, now)
        else:
            self._resolve_alert(zone_id, "low_battery", now)
        if data.get("battery_v") is not None:
            volts_signal = device_health.battery_voltage_signal(data["battery_v"], self.settings.low_battery_volts)
            if volts_signal:
                self._raise_alert(zone_id, volts_signal, now)
            else:
                self._resolve_alert(zone_id, device_health.LOW_BATTERY_VOLTAGE, now)

    def _accept_raw(self, sensor: dict, device: dict, raw: dict, now: datetime) -> bool:
        try:
            reading = SensorReadingIn.model_validate(raw)
        except ValidationError as exc:
            fields = [str(err["loc"][0]) for err in exc.errors() if err.get("loc")]
            self._raise_alert(sensor["zone_id"], rules.out_of_range_signal(fields), now)
            return False
        self._store_reading(sensor, device, reading.model_dump(exclude={"device_id", "sensor_id"}), now)
        return True

    def resolve_ingest_sensor(self, device: dict, sensor_id: int | None) -> dict:
        with self.lock, self.db.transaction():
            sensors = self.store.list_sensors(device_id=device["id"])
            if sensor_id is None:
                if sensors:
                    return sensors[0]
                new_id = self.store.create_sensor(device["id"], "حساس التربة", None, self.clock())
                return self.store.get_sensor(new_id)  # type: ignore[return-value]
            sensor = self.store.get_sensor(sensor_id)
            if sensor is None or sensor["device_id"] != device["id"]:
                raise ApiError(403, "sensor_not_owned", "هذا الحساس غير مسجل لهذا الجهاز.")
            return sensor

    def ingest(self, device: dict, sensor_id: int | None, reading: SensorReadingIn, ip: str) -> int:
        """Store a reading sent by an authenticated device. Returns the sensor id used."""
        with self.lock:
            sensor = self.resolve_ingest_sensor(device, sensor_id)
            with self.db.transaction():
                self.tick()
                now = self.clock()
                fresh_device = self.store.get_device(device["id"]) or device
                if fresh_device["reboot_until"] and not self._rebooting(fresh_device, now):
                    self.store.update_device(device["id"], reboot_until=None)
                    fresh_device = self.store.get_device(device["id"]) or fresh_device
                sensor = self.store.get_sensor(sensor["id"]) or sensor
                data = reading.model_dump(exclude={"device_id", "sensor_id"})
                self._store_reading(sensor, fresh_device, data, now)
                self.audit.log(
                    f"device:{device['id']}", "sensor_ingest", "ok", ip=ip, params={"sensor_id": sensor["id"]}
                )
                self.tick()
            return sensor["id"]

    def heartbeat(self, device_id: str) -> None:
        """A device polling for commands is alive even when it has no new sensor data."""
        with self.lock, self.db.transaction():
            self.store.mark_device_seen(device_id, self.clock())

    def device_commands(self, device_id: str, consume: bool = True) -> dict:
        with self.lock, self.db.transaction():
            now = self.clock()
            device = self.store.get_device(device_id)
            entries = []
            for pump in self.store.list_pumps(device_id=device_id):
                entries.append(
                    {
                        "pump_id": pump["id"],
                        "kind": pump["kind"],
                        "on": self.safety.is_running(pump["id"]),
                        "remaining_seconds": int(self.safety.remaining_run_seconds(pump["id"], now)),
                    }
                )

            def by_kind(kind: str) -> tuple[bool, int]:
                chosen = [e for e in entries if e["kind"] == kind and e["on"]]
                return bool(chosen), max((e["remaining_seconds"] for e in chosen), default=0)

            water, water_left = by_kind("water")
            fertilizer, fertilizer_left = by_kind("fertilizer")
            commands = {
                "water": water,
                "fertilizer": fertilizer,
                "water_remaining_seconds": water_left,
                "fertilizer_remaining_seconds": fertilizer_left,
                "pumps": entries,
                "reboot": bool(device and device["pending_reboot"]),
                "sync": bool(device and device["pending_sync"]),
                "server_time": now,
            }
            if consume and device:
                self.store.update_device(device_id, pending_reboot=0, pending_sync=0)
            return commands

    # ------------------------------------------------------------ relay boards (device_type = relay_esp32)

    @staticmethod
    def _require_relay(device: dict) -> None:
        if device_type_of(device) != RELAY_DEVICE_TYPE:
            raise ApiError(409, "wrong_device_type", "هذا المسار لأجهزة الريلاي (relay_esp32) فقط.")

    def relay_command(self, device: dict) -> dict:
        """What a relay board should do now. Asking is also its heartbeat: a board that polls is alive."""
        with self.lock, self.db.transaction():
            self._require_relay(device)
            self.tick()  # accounts time, applies deadlines and alarms first, so the answer is never stale
            now = self.clock()
            self.store.mark_device_seen(device["id"], now)
            pumps = self.store.list_pumps(device_id=device["id"])
            if not pumps:
                return self.relay.no_pump_view(now)
            pump_id = pumps[0]["id"]  # one relay, one pump (enforced when the pump is created)
            running = self.safety.is_running(pump_id)
            stop_reason = None if running else self.safety.pumps[pump_id].last_stop_reason
            return self.relay.view(self.relay.current(pump_id, now, running, stop_reason), now)

    def relay_ack(self, device: dict, command_id: str, state: str, detail: str | None, ip: str) -> dict:
        """The board's confirmation. A `failed` one for the pump's current run stops the pump: the server must not
        keep counting water (or keep the pump 'running' in the app) that the board refused to pump."""
        with self.lock, self.db.transaction():
            self._require_relay(device)
            self.tick()
            now = self.clock()
            self.store.mark_device_seen(device["id"], now)
            command = self.store.get_pump_command(command_id)
            pump = self.store.get_pump(command["pump_id"]) if command else None
            if command is None or pump is None or pump["device_id"] != device["id"]:  # same answer for "not yours"
                raise ApiError(404, "command_not_found", "الأمر غير موجود لهذا الجهاز.")
            self.store.ack_pump_command(command_id, now, state, detail)
            latest = self.store.latest_pump_command(pump["id"])
            stopped = bool(
                state == "failed" and command["action"] == "on" and latest is not None and latest["id"] == command["id"]
                and self.safety.is_running(pump["id"])
            )
            if stopped:
                self._stop_pump(pump["id"], now, "device_failed")
            self.audit.log(
                f"device:{device['id']}", "pump_command_ack", "ok", ip=ip,
                params={
                    "pump_id": pump["id"], "command_id": command_id, "state": state, "detail": detail,
                    "pump_stopped": stopped,
                },
            )
            return {"ok": True, "command_id": command_id, "acked": True, "pump_stopped": stopped}

    # ------------------------------------------------------------ tick

    def tick(self) -> None:
        with self.lock, self.db.transaction():
            now = self.clock()
            dt = max(0.0, (now - self._last_tick).total_seconds())
            self._last_tick = now

            update = self.safety.update(now)
            self._account(update, now)
            if self.mock:
                self._step_simulations(now, dt, update)
            self._enforce_device_online(now)
            for zone in self.store.list_zones():
                self._detect_anomalies(zone, now)
                if zone["auto_mode"]:
                    self._run_ai(zone, now)
            self._detect_device_health(now)
            self._maybe_prune(now)

    def _detect_device_health(self, now: datetime) -> None:
        """Device alerts (alerts only, no pump action): an offline device and a silent sensor, per zone. Anything
        unexpected here is logged and skipped; it must never stop the control loop above."""
        try:
            limit = self.settings.sensor_offline_seconds
            devices = {d["id"]: d for d in self.store.list_devices()}
            online = {i: self._device_online(d, now) for i, d in devices.items()}
            for zone in self.store.list_zones():
                zid = zone["id"]
                sensors = self.store.list_sensors(zone_id=zid)
                ids = {s["device_id"] for s in sensors} | {p["device_id"] for p in self.store.list_pumps(zone_id=zid)}
                offline = device_health.offline_devices([devices[i] for i in sorted(ids) if i in devices], now, limit, parse_dt)
                signal = device_health.device_offline_signal(offline)
                if signal:
                    self._raise_alert(zid, signal, now)
                else:
                    self._resolve_alert(zid, device_health.DEVICE_OFFLINE, now)
                silent = device_health.silent_sensors(sensors, online, now, limit, parse_dt)
                signal = device_health.sensor_silent_signal(silent)
                if signal:
                    self._raise_alert(zid, signal, now)
                else:
                    self._resolve_alert(zid, device_health.SENSOR_SILENT, now)
        except Exception as exc:  # noqa: BLE001 - an alert check may never break the tick
            logger.warning("device health check skipped (%s)", type(exc).__name__)

    def _account(self, update: rules.SafetyUpdate, now: datetime) -> None:
        """Record the water/fertilizer a pump moved since the last tick."""
        pumps = {p["id"]: p for p in self.store.list_pumps()}
        for pump_id, liters in update.liters.items():
            pump = pumps.get(pump_id)
            if pump and pump["zone_id"] is not None:
                self.store.add_liters(
                    pump["zone_id"], self.safety.local_day(now), pump["kind"], liters, pump["flow_lpm"] is None
                )
        stopped = {pump_id for pump_id, _ in update.auto_stopped}
        for pump_id in set(update.run_seconds) | stopped:
            if pump_id in self.safety.pumps:
                self._persist_pump(pump_id)
        for pump_id, reason in update.auto_stopped:
            self._run_baselines.pop(pump_id, None)
            self.relay.ensure_off(pump_id, now, reason)
            self.audit.log("system", "pump_auto_stop", "ok", params={"pump_id": pump_id, "reason": reason})

    def _stop_pump(self, pump_id: int, now: datetime, reason: str) -> bool:
        self._account(self.safety.update(now), now)
        stopped = self.safety.stop(pump_id, now, reason)
        self._run_baselines.pop(pump_id, None)
        self._persist_pump(pump_id)
        self.relay.ensure_off(pump_id, now, reason)  # a relay board is told too (emergency stop included)
        return stopped

    def _start_pump(self, pump: dict, now: datetime, actor: str) -> None:
        self.safety.start(pump["id"], now, actor)
        self._persist_pump(pump["id"])
        deadline = self.safety.pumps[pump["id"]].deadline
        if deadline is not None:  # the relay command lasts at most until the pump's own safety deadline
            self.relay.issue_on(pump["id"], now, deadline, actor)
        if pump["kind"] == "water" and pump["zone_id"] is not None:
            reading = self.zone_reading(pump["zone_id"], now)
            self._run_baselines[pump["id"]] = rules.RunBaseline(
                reading["moisture"] if reading else None, reading["reservoir_level"] if reading else None
            )

    def _sim_for(self, sensor: dict) -> MockDevice:
        sim = self.sims.get(sensor["id"])
        if sim is None:
            sim = MockDevice(self.rng, self.scenario, device_id=sensor["device_id"])
            self.sims[sensor["id"]] = sim
        return sim

    def _step_simulations(self, now: datetime, dt: float, update: rules.SafetyUpdate) -> None:
        for sensor in self.store.list_sensors(simulated_only=True):
            water_seconds = fertilizer_seconds = 0.0
            if sensor["zone_id"] is not None:
                for pump in self.store.list_pumps(zone_id=sensor["zone_id"]):
                    seconds = update.run_seconds.get(pump["id"], 0.0)
                    if pump["kind"] == "water":
                        water_seconds += seconds
                    else:
                        fertilizer_seconds += seconds
            raw = self._sim_for(sensor).step(now, dt, water_seconds, fertilizer_seconds)
            if raw is not None:
                device = self.store.get_device(sensor["device_id"])
                if device is not None:
                    self._accept_raw(sensor, device, raw, now)

    def _apply_rain_override(self) -> None:
        raining = self.mock and (self.scenario == "rain" or any(s.scenario == "rain" for s in self.sims.values()))
        self.weather.rain_override = 80 if raining else None

    def _enforce_device_online(self, now: datetime) -> None:
        devices = {d["id"]: d for d in self.store.list_devices()}
        for pump in self.store.list_pumps():
            if self.safety.is_running(pump["id"]) and not self._device_online(devices.get(pump["device_id"]), now):
                self._stop_pump(pump["id"], now, "device_offline")
                self.audit.log("system", "pump_stop", "ok", params={"pump_id": pump["id"], "reason": "device_offline"})

    def _detect_anomalies(self, zone: dict, now: datetime) -> None:
        zone_id = zone["id"]
        sensors = self.store.list_sensors(zone_id=zone_id)
        seen = [parse_dt(s["last_seen"]) for s in sensors if s["last_seen"]]
        last_seen = max(seen) if seen else None  # type: ignore[type-var]
        rebooting = any(self._rebooting(d, now) for d in self._zone_devices(zone_id))
        offline_signal = rules.check_sensor_offline(last_seen, now, self.settings.sensor_offline_seconds)
        if offline_signal and not rebooting:
            self._raise_alert(zone_id, offline_signal, now)

        for pump in self.store.list_pumps(zone_id=zone_id, kind="water"):
            pump_id = pump["id"]
            if not self.safety.is_running(pump_id):
                self._run_baselines.pop(pump_id, None)
                continue
            reading = self.zone_reading(zone_id, now)
            moisture = reading["moisture"] if reading else None
            reservoir = reading["reservoir_level"] if reading else None
            baseline = self._run_baselines.setdefault(pump_id, rules.RunBaseline(moisture, reservoir))
            signal = rules.check_water_flow(baseline, self.safety.run_elapsed(pump_id, now), moisture, reservoir)
            if signal:
                self._raise_alert(zone_id, signal, now)
                self._stop_pump(pump_id, now, signal.type)
                self.audit.log("system", "pump_stop", "ok", params={"pump_id": pump_id, "reason": signal.type})

    def _maybe_prune(self, now: datetime) -> None:
        if (now - self._last_prune).total_seconds() < PRUNE_INTERVAL_SECONDS:
            return
        self._last_prune = now
        self.store.prune_readings(now - timedelta(days=READING_RETENTION_DAYS))
        self.store.prune_history(now - timedelta(days=HISTORY_RETENTION_DAYS))

    # ------------------------------------------------------------ location and irrigation timing

    def _load_location(self) -> None:
        lat, lon = self.store.meta_get("location_lat"), self.store.meta_get("location_lon")
        if lat is not None and lon is not None:
            self.weather.location = (float(lat), float(lon))

    def get_location(self) -> dict:
        with self.lock:
            lat, lon = self.weather.location
            return {
                "latitude": lat,
                "longitude": lon,
                "name": self.store.meta_get("location_name") or None,
                "is_default": self.store.meta_get("location_lat") is None,
            }

    def set_location(self, data: LocationUpdate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            self.store.meta_set("location_lat", repr(float(data.latitude)))
            self.store.meta_set("location_lon", repr(float(data.longitude)))
            self.store.meta_set("location_name", data.name or "")
            self.weather.location = (float(data.latitude), float(data.longitude))
            self.audit.log(actor, "set_location", "ok", ip=ip, params={"named": bool(data.name)})  # never the coordinates
            return self.get_location()

    def zone_location(self, zone: dict) -> tuple[float, float]:
        if zone.get("latitude") is not None and zone.get("longitude") is not None:
            return float(zone["latitude"]), float(zone["longitude"])
        return self.weather.location

    def weather_locations(self) -> list[tuple[float, float]]:
        """The global location plus every distinct zone override: the places whose forecast is worth keeping fresh."""
        with self.lock:
            places = [self.weather.location]
            for zone in self.store.list_zones():
                place = self.zone_location(zone)
                if place not in places:
                    places.append(place)
            return places

    def _advice_for(self, zone: dict, now: datetime) -> rules.IrrigationAdvice:
        lat, lon = self.zone_location(zone)
        plant = self._plant_profile(zone["plant_id"])
        reading = self.zone_reading(zone["id"], now, fresh_only=True)
        weather = self.weather.snapshot((lat, lon)) if self.weather_sync else None
        return rules.irrigation_advice(
            {
                "latitude": lat,
                "longitude": lon,
                "irrigation_type": zone["irrigation_type"],
                "moisture": reading["moisture"] if reading else None,
                "moisture_min": plant.moisture_min if plant else None,
                "soil_temperature": reading.get("soil_temperature") if reading else None,
            },
            now,
            weather,
        )

    def irrigation_advice(self, zone_id: int) -> dict:
        with self.lock:
            zone = self.require_zone(zone_id)
            now = self.clock()
            advice = self._advice_for(zone, now)
            lat, lon = self.zone_location(zone)
            available = bool(self.weather_sync and self.weather.snapshot((lat, lon)).get("forecast"))
            if not self.weather_sync:
                message = "مزامنة الطقس متوقفة، التوقيت تقديري من موقع الشمس."
            elif not available:
                message = "الطقس غير متاح، التوقيت تقديري من موقع الشمس."
            else:
                message = None
            view = advice.as_dict()
            view.update(zone_id=zone["id"], weather_available=available, weather_message_ar=message, generated_at=now)
            return view

    def decision_context(self, zone_id: int) -> dict:
        """Read-only minimal facts about a zone's recent decisions, for explanations. Changes nothing."""
        with self.lock:
            zone = self.require_zone(zone_id)
            plant = self.store.get_plant(zone["plant_id"]) if zone["plant_id"] else None
            reading = self.zone_reading(zone_id)
            advice = self.irrigation_advice(zone_id)
            decisions = self.store.list_decisions(zone_id, 5)
            latest = decisions[0]["text_ar"] if decisions else "لم يتخذ النظام قراراً بعد."
            return {
                "zone": {"irrigation_type": zone["irrigation_type"], "auto_mode": zone["auto_mode"], "area_m2": zone["area_m2"]},
                "plant": None if plant is None else {
                    "name_ar": plant["name_ar"], "moisture_min": plant["moisture_min"],
                    "moisture_target": plant["moisture_target"],
                },
                "latest_reading": None if reading is None else {
                    k: reading.get(k) for k in ("moisture", "nitrogen", "phosphorus", "potassium", "soil_temperature")
                },
                "timing": {
                    "allowed_now": advice["allowed_now"], "reason_ar": advice["reason_ar"], "season_ar": advice["season_ar"],
                    "critical_override": advice["critical_override"], "frost_blocked": advice["frost_blocked"],
                },
                "recent_decisions": [
                    {"text_ar": d["text_ar"], "code": d["code"], "timing_code": d.get("timing_code")} for d in decisions
                ],
                "fallback_text_ar": f"{latest} (التوقيت: {advice['reason_ar']})",
            }

    # ------------------------------------------------------------ AI decisions (one per zone)

    def _ai(self, zone_id: int) -> dict:
        state = self._ai_state.get(zone_id)
        if state is None:
            row = self.store.latest_decision(zone_id)
            if row:
                at = parse_dt(row["ts"])
                state = {"code": row["code"], "text": row["text_ar"], "at": at, "logged_at": at}
            else:
                state = {"code": "auto_off", "text": NO_AI_YET_TEXT, "at": None, "logged_at": None}
            self._ai_state[zone_id] = state
        return state

    def _set_ai(
        self, zone_id: int, code: str, text: str, now: datetime, water: bool | None = None, fertilizer: bool | None = None,
        timing_code: str | None = None,
    ) -> None:
        state = self._ai(zone_id)
        # Keep an action message visible for a while instead of replacing it with a passive status.
        if (
            code in _PASSIVE_AI_CODES
            and state["code"] not in _PASSIVE_AI_CODES
            and state["at"] is not None
            and (now - state["at"]).total_seconds() < AI_MESSAGE_HOLD_SECONDS
        ):
            return
        if code == state["code"] and text == state["text"]:
            return
        code_changed = code != state["code"]
        state.update(code=code, text=text, at=now)
        logged_at = state["logged_at"]
        if code_changed or logged_at is None or (now - logged_at).total_seconds() >= DECISION_LOG_INTERVAL_SECONDS:
            if timing_code is None:
                zone = self.store.get_zone(zone_id)
                timing_code = self._advice_for(zone, now).reason_code if zone else None
            self.store.insert_decision(zone_id, now, code, text, water, fertilizer, timing_code)
            state["logged_at"] = now

    def _run_ai(self, zone: dict, now: datetime) -> None:
        zone_id = zone["id"]
        plant = self._plant_profile(zone["plant_id"])
        if plant is None:
            self._set_ai(zone_id, "no_plant", "اختر نباتاً لهذه المنطقة ليعمل الري التلقائي.", now)
            return
        reading = self.zone_reading(zone_id, now, fresh_only=True)
        any_reading = reading or self.zone_reading(zone_id, now)
        reservoir = any_reading["reservoir_level"] if any_reading else None
        weather = self.weather.snapshot(self.zone_location(zone)) if self.weather_sync else None
        pumps = {kind: self.store.list_pumps(zone_id=zone_id, kind=kind) for kind in rules.PUMPS}
        running = {kind: any(self.safety.is_running(p["id"]) for p in ps) for kind, ps in pumps.items()}
        decision = rules.decide_irrigation(
            reading, plant, weather, running["water"], running["fertilizer"], reading is not None
        )
        advice = self._advice_for(zone, now)
        decision = self._apply_timing(decision, advice, running)
        text, code = decision.text_ar, decision.code
        devices = {d["id"]: d for d in self.store.list_devices()}

        for kind, wanted in (("water", decision.water), ("fertilizer", decision.fertilizer)):
            if wanted is True:
                if not pumps[kind]:
                    text, code = f"{text} (لا توجد {_KIND_AR[kind]} في هذه المنطقة)", f"{decision.code}_no_pump"
                    continue
                started, refusal = False, None
                for pump in pumps[kind]:
                    if self.safety.is_running(pump["id"]):
                        started = True
                        continue
                    online = self._device_online(devices.get(pump["device_id"]), now)
                    check = self.safety.check_start(pump["id"], now, online, reservoir)
                    if check.allowed:
                        self._start_pump(pump, now, "ai")
                        self.audit.log(
                            "ai", "pump_start", "ok",
                            params={
                                "pump": kind, "pump_id": pump["id"], "zone_id": zone_id, "reason": decision.code,
                                "timing": advice.reason_code,
                            },
                        )
                        started = True
                    elif refusal is None:
                        refusal = check
                if not started and refusal is not None:
                    text, code = f"{decision.text_ar} لكن تم المنع: {refusal.message_ar}", f"{decision.code}_blocked"
            elif wanted is False:
                for pump in pumps[kind]:
                    if self.safety.is_running(pump["id"]):
                        self._stop_pump(pump["id"], now, f"ai_{decision.code}")
                        self.audit.log(
                            "ai", "pump_stop", "ok",
                            params={"pump": kind, "pump_id": pump["id"], "zone_id": zone_id, "reason": decision.code},
                        )
        if not self.weather_sync and code in ("irrigation_started", "moisture_ok"):
            text = f"{text} (مزامنة الطقس متوقفة)"
        self._set_ai(zone_id, code, text, now, decision.water, decision.fertilizer, advice.reason_code)

    @staticmethod
    def _apply_timing(
        decision: rules.IrrigationDecision, advice: rules.IrrigationAdvice, running: dict[str, bool]
    ) -> rules.IrrigationDecision:
        """Hold back a start the timing rules do not allow. Frost is never overridden; critical dryness can override the rest."""
        if advice.frost_blocked:
            if running["water"] or running["fertilizer"]:
                return rules.IrrigationDecision(
                    False if running["water"] else None, False if running["fertilizer"] else None,
                    "frost_block", f"تم إيقاف الري: {advice.reason_ar}",
                )
            if decision.water is True or decision.fertilizer is True:
                return rules.IrrigationDecision(None, None, "frost_block", f"تم منع الري: {advice.reason_ar}")
            return decision
        if advice.allowed_now:
            return decision
        code = {"rain_postponed": "rain_postponed", "wind_postponed": "wind_postponed"}.get(advice.reason_code, "timing_postponed")
        if decision.water is True:
            if advice.critical_override:
                return rules.IrrigationDecision(
                    True, decision.fertilizer, decision.code,
                    f"{decision.text_ar} الرطوبة حرجة فتم تجاوز وقت الري المفضل.",
                )
            return rules.IrrigationDecision(None, False, code, f"تم تأجيل الري: {advice.reason_ar}")
        if decision.fertilizer is True:
            return rules.IrrigationDecision(None, None, "fertilizer_postponed", f"تم تأجيل التسميد: {advice.reason_ar}")
        return decision

    # ------------------------------------------------------------ control commands

    def set_auto_mode(self, zone_id: int, auto: bool, actor: str, ip: str) -> CommandOutcome:
        with self.lock, self.db.transaction():
            self.tick()
            now = self.clock()
            zone = self.store.get_zone(zone_id) or {}
            if zone.get("auto_mode") != auto:
                for pump in self.store.list_pumps(zone_id=zone_id):
                    self._stop_pump(pump["id"], now, "mode_change")
            self.store.update_zone(zone_id, auto_mode=auto)
            if auto:
                self._set_ai(zone_id, "auto_on", "تم تفعيل الري التلقائي بالذكاء الاصطناعي.", now)
                fresh = self.store.get_zone(zone_id)
                if fresh:
                    self._run_ai(fresh, now)
                message = "تم تفعيل الري التلقائي."
            else:
                self._set_ai(zone_id, "auto_off", "الري التلقائي متوقف. التحكم اليدوي متاح.", now)
                message = "تم إيقاف الري التلقائي، التحكم اليدوي متاح الآن."
            self.audit.log(actor, "set_mode", "ok", ip=ip, params={"auto": auto, "zone_id": zone_id})
            return CommandOutcome(True, "ok", message)

    def command_pump(
        self, zone_id: int, kind: str, pump_id: int | None, on: bool, actor: str, ip: str
    ) -> CommandOutcome:
        with self.lock, self.db.transaction():
            self.tick()
            now = self.clock()
            params = {"pump": kind, "on": on, "zone_id": zone_id, "pump_id": pump_id}
            candidates = self.store.list_pumps(zone_id=zone_id, kind=kind)
            if pump_id is not None:
                chosen = [p for p in candidates if p["id"] == pump_id]
                if not chosen:
                    return CommandOutcome(False, "pump_not_found", "المضخة المطلوبة غير موجودة في هذه المنطقة.", status=404)
            elif not candidates:
                return CommandOutcome(False, "pump_not_found", f"لا توجد {_KIND_AR[kind]} في هذه المنطقة.", status=404)
            elif len(candidates) > 1 and on:
                return CommandOutcome(
                    False, "pump_id_required",
                    f"في هذه المنطقة أكثر من {_KIND_AR[kind]}. حدد المضخة المطلوبة بالمعرّف pump_id.", status=422,
                )
            else:
                chosen = candidates

            if not on:
                stopped = [p for p in chosen if self._stop_pump(p["id"], now, "manual_stop")]
                self.audit.log(actor, "pump_stop", "ok", ip=ip, params=params)
                name = chosen[0]["name"] if len(chosen) == 1 else _KIND_AR[kind]
                return CommandOutcome(True, "ok", f"تم إيقاف {name}." if stopped else f"{name} متوقفة بالفعل.")

            pump = chosen[0]
            zone = self.store.get_zone(zone_id) or {}
            if zone.get("auto_mode"):
                outcome = CommandOutcome(
                    False, "auto_mode_active",
                    "الري التلقائي مفعّل. أوقف الوضع التلقائي أولاً لاستخدام التحكم اليدوي.",
                )
            else:
                reading = self.zone_reading(zone_id, now)
                online = self._device_online(self.store.get_device(pump["device_id"]), now)
                check = self.safety.check_start(pump["id"], now, online, reading["reservoir_level"] if reading else None)
                outcome = CommandOutcome(check.allowed, check.code, check.message_ar, check.retry_after_seconds)
                if check.allowed and check.code == "ok":
                    self._start_pump(pump, now, actor)
            self.audit.log(
                actor, "pump_start", "ok" if outcome.ok else "refused", ip=ip, params=params,
                code=outcome.code, message=None if outcome.ok else outcome.message_ar,
            )
            return outcome

    def _disable_auto_after_emergency(self, zone_id: int | None, actor: str, ip: str, now: datetime) -> list[int]:
        """The AI must not restart what the user just stopped: switch auto mode off for the zones the stop covered.

        Runs after the pumps are stopped and persisted, so a failure here is logged (class name only) and never
        undoes or fails the stop. Auto mode comes back only when the user turns it on again (`set_auto_mode`).
        Returns the zones whose auto mode was on.
        """
        disabled: list[int] = []
        try:
            zones = [self.store.get_zone(zone_id)] if zone_id is not None else self.store.list_zones()
            for zone in zones:
                if zone is None or not zone["auto_mode"]:
                    continue
                self.store.update_zone(zone["id"], auto_mode=False)
                disabled.append(zone["id"])
                self._set_ai(zone["id"], "emergency_stop", EMERGENCY_AUTO_OFF_TEXT_AR, now)
                self.audit.log(
                    actor, "set_mode", "ok", ip=ip, params={"auto": False, "zone_id": zone["id"], "reason": "emergency_stop"}
                )
        except Exception as exc:  # noqa: BLE001 - nothing here may stop the stop
            logger.warning("auto mode not disabled after an emergency stop (%s)", type(exc).__name__)
        return disabled

    def _remember_emergency_press(self, zone_id: int | None, now: datetime) -> None:
        """Records WHEN the emergency button was pressed, only so the field map can show it.

        Best effort by design: the pumps are already stopped and persisted when this runs, so a failed write is
        logged (class name only) and swallowed. It must never turn a successful emergency stop into an error.
        """
        key = EMERGENCY_ALL_META_KEY if zone_id is None else emergency_zone_meta_key(zone_id)
        try:
            self.store.meta_set(key, iso(now))
        except Exception as exc:  # noqa: BLE001 - nothing here may stop the stop
            logger.warning("emergency press time not recorded (%s)", type(exc).__name__)

    def stop_all(self, actor: str, ip: str, zone_id: int | None = None) -> CommandOutcome:
        """Emergency stop: every pump, or only the pumps of one zone. Always allowed."""
        with self.lock, self.db.transaction():
            if zone_id is not None:
                self.require_zone(zone_id)
            now = self.clock()
            pumps = self.store.list_pumps(zone_id=zone_id)
            stopped = [p["id"] for p in pumps if self._stop_pump(p["id"], now, "emergency_stop")]
            if zone_id is None:
                self._run_baselines.clear()
            disabled = self._disable_auto_after_emergency(zone_id, actor, ip, now)
            self.audit.log(
                actor, "pump_stop_all", "ok", ip=ip,
                params={"stopped": stopped, "zone_id": zone_id, "auto_disabled": disabled},
            )
            self._remember_emergency_press(zone_id, now)  # last, and it can never undo or fail the stop above
            message = (
                "تم إيقاف مضخات المجموعة فوراً (إيقاف طوارئ)."
                if zone_id is not None
                else "تم إيقاف جميع المضخات فوراً (إيقاف طوارئ)."
            )
            if disabled:
                message += " وتم تعطيل الري التلقائي، فعّله من جديد عندما تريد."
            return CommandOutcome(True, "ok", message)

    def set_weather_sync(self, enabled: bool, actor: str, ip: str) -> CommandOutcome:
        with self.lock, self.db.transaction():
            self.weather_sync = enabled
            self.store.meta_set("weather_sync", "1" if enabled else "0")
            self.audit.log(actor, "set_weather_sync", "ok", ip=ip, params={"enabled": enabled})
            return CommandOutcome(True, "ok", "تم تفعيل مزامنة الطقس." if enabled else "تم إيقاف مزامنة الطقس.")

    def set_scenario(self, scenario: str, zone_id: int | None, actor: str, ip: str) -> CommandOutcome:
        with self.lock, self.db.transaction():
            if not self.mock:
                return CommandOutcome(False, "not_mock_mode", "سيناريوهات المحاكاة متاحة في وضع المحاكاة فقط.")
            if zone_id is None:
                self.scenario = scenario
            for sensor in self.store.list_sensors(zone_id=zone_id, simulated_only=True):
                self._sim_for(sensor).set_scenario(scenario)
            self._apply_rain_override()
            self.audit.log(actor, "set_scenario", "ok", ip=ip, params={"scenario": scenario, "zone_id": zone_id})
            return CommandOutcome(True, "ok", f"تم تفعيل سيناريو المحاكاة: {scenario}.")

    def mark_sync(self, actor: str, ip: str) -> CommandOutcome:
        with self.lock, self.db.transaction():
            self.tick()
            for device in self.store.list_devices():
                if not device["simulated"]:
                    self.store.update_device(device["id"], pending_sync=1)
            self.audit.log(actor, "system_sync", "ok", ip=ip)
            return CommandOutcome(True, "ok", "تمت مزامنة النظام بنجاح.")

    def reboot(self, device_id: str | None, actor: str, ip: str) -> CommandOutcome:
        with self.lock, self.db.transaction():
            self.tick()
            now = self.clock()
            if device_id is not None:
                device = self.store.get_device(device_id)
                if device is None:
                    return CommandOutcome(False, "device_not_found", "الجهاز غير موجود.", status=404)
                devices = [device]
            else:
                devices = self.store.list_devices()
            for device in devices:
                for pump in self.store.list_pumps(device_id=device["id"]):
                    self._stop_pump(pump["id"], now, "reboot")
                fields: dict = {"reboot_until": now + timedelta(seconds=REBOOT_SECONDS)}
                if not device["simulated"]:
                    fields["pending_reboot"] = 1
                self.store.update_device(device["id"], **fields)
                for sensor in self.store.list_sensors(device_id=device["id"]):
                    sim = self.sims.get(sensor["id"])
                    if sim is not None:
                        sim.reboot(now, REBOOT_SECONDS)
            self.audit.log(actor, "system_reboot", "ok", ip=ip, params={"device_id": device_id})
            return CommandOutcome(True, "ok", "تم إرسال أمر إعادة التشغيل. سيعود الجهاز خلال ثوانٍ.")

    # ------------------------------------------------------------ plants

    @staticmethod
    def _plant_api(row: dict, active: bool = False) -> dict:
        return {
            "id": row["id"], "name_ar": row["name_ar"], "name_en": row["name_en"],
            "scientific_name": row["scientific_name"], "kc": row["kc"], "kc_source_note": row["kc_source_note"],
            "kc_ai_unverified": row["kc_source_note"] == AI_KC_NOTE, "template_id": row["template_id"], "moisture_min": row["moisture_min"],
            "moisture_target": row["moisture_target"], "nitrogen": row["nitrogen"],
            "phosphorus": row["phosphorus"], "potassium": row["potassium"],
            "description_ar": row["description_ar"], "active": active,
        }

    def plants_view(self, zone_id: int | None = None) -> list[dict]:
        """The user's plants. The table starts empty; templates are listed separately."""
        with self.lock:
            zone = self.require_zone(zone_id)
            return [self._plant_api(r, r["id"] == zone["plant_id"]) for r in self.store.list_plants()]

    def templates_view(self) -> list[dict]:
        with self.lock:
            return [
                {
                    "id": t.id, "name_ar": t.name_ar, "name_en": t.name_en, "scientific_name": t.scientific_name,
                    "moisture_min": t.moisture_min, "moisture_target": t.moisture_target, "nitrogen": t.nitrogen,
                    "phosphorus": t.phosphorus, "potassium": t.potassium, "description_ar": t.description_ar,
                    "template": True, "instantiated": self.store.get_plant(t.id) is not None, "active": False,
                }
                for t in rules.PLANT_TEMPLATES.values()
            ]

    def _ensure_plant(self, plant_id: str) -> dict | None:
        """An existing plant, or a template turned into a plant (its Kc stays empty until the user sets it)."""
        row = self.store.get_plant(plant_id)
        if row is not None:
            return row
        template = rules.PLANT_TEMPLATES.get(plant_id)
        if template is None:
            return None
        self.store.create_plant(
            {
                "id": template.id, "name_ar": template.name_ar, "name_en": template.name_en,
                "scientific_name": template.scientific_name, "kc": None, "kc_source_note": None,
                "moisture_min": template.moisture_min, "moisture_target": template.moisture_target,
                "nitrogen": template.nitrogen, "phosphorus": template.phosphorus, "potassium": template.potassium,
                "description_ar": template.description_ar, "template_id": template.id,
            },
            self.clock(),
        )
        return self.store.get_plant(plant_id)

    def create_plant(self, data: PlantCreate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            values: dict = {}
            if data.template_id is not None:
                template = rules.PLANT_TEMPLATES.get(data.template_id)
                if template is None:
                    raise ApiError(404, "template_not_found", "قالب النبات المطلوب غير موجود.")
                values = {
                    "moisture_min": template.moisture_min, "moisture_target": template.moisture_target,
                    "nitrogen": template.nitrogen, "phosphorus": template.phosphorus,
                    "potassium": template.potassium, "description_ar": template.description_ar,
                    "scientific_name": template.scientific_name, "name_en": template.name_en,
                }
            for key in (
                "moisture_min", "moisture_target", "nitrogen", "phosphorus", "potassium",
                "description_ar", "scientific_name", "name_en",
            ):
                given = getattr(data, key)
                if given not in (None, ""):
                    values[key] = given
            if values["moisture_min"] >= values["moisture_target"]:
                raise ApiError(422, "validation_error", "الحد الأدنى للرطوبة يجب أن يكون أقل من الرطوبة المستهدفة.")
            plant_id = f"p_{uuid.uuid4().hex[:8]}"
            self.store.create_plant(
                {
                    "id": plant_id, "name_ar": data.name_ar, "kc": data.kc, "kc_source_note": data.kc_source_note,
                    "template_id": data.template_id, **values,
                },
                self.clock(),
            )
            self.audit.log(actor, "plant_create", "ok", ip=ip, params={"plant_id": plant_id, "template": data.template_id})
            return self._plant_api(self.store.get_plant(plant_id))  # type: ignore[arg-type]

    def update_plant(self, plant_id: str, data: PlantUpdate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            row = self.store.get_plant(plant_id)
            if row is None:
                raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
            changes = {k: getattr(data, k) for k in data.model_fields_set if getattr(data, k) is not None}
            minimum = changes.get("moisture_min", row["moisture_min"])
            target = changes.get("moisture_target", row["moisture_target"])
            if minimum >= target:
                raise ApiError(422, "validation_error", "الحد الأدنى للرطوبة يجب أن يكون أقل من الرطوبة المستهدفة.")
            self.store.update_plant(plant_id, **changes)
            self.audit.log(actor, "plant_update", "ok", ip=ip, params={"plant_id": plant_id, "fields": sorted(changes)})
            return self._plant_api(self.store.get_plant(plant_id))  # type: ignore[arg-type]

    def plant_for_advice(self, plant_id: str) -> tuple[dict, list[dict]]:
        """A stored plant and the zones that use it, for the advisor (read only)."""
        with self.lock:
            row = self.store.get_plant(plant_id)
            if row is None:
                if plant_id in rules.PLANT_TEMPLATES:  # a template no zone has used yet is not stored
                    raise ApiError(409, "plant_not_linked", PLANT_NOT_LINKED_AR)
                raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
            zones = [z for z in self.store.list_zones() if z["plant_id"] == plant_id]
            if not zones:
                raise ApiError(409, "plant_not_linked", PLANT_NOT_LINKED_AR)
            return self._plant_api(row), zones

    def plant_exists(self, plant_id: str) -> bool:
        with self.lock:
            return self.store.get_plant(plant_id) is not None or plant_id in rules.PLANT_TEMPLATES

    def set_active_plant(self, zone_id: int, plant_id: str, actor: str, ip: str) -> CommandOutcome:
        with self.lock, self.db.transaction():
            self.tick()
            plant = self._ensure_plant(plant_id)
            if plant is None:
                return CommandOutcome(False, "plant_not_found", "النبات المطلوب غير موجود.", status=404)
            self.store.update_zone(zone_id, plant_id=plant["id"])
            self.audit.log(actor, "set_active_plant", "ok", ip=ip, params={"plant_id": plant["id"], "zone_id": zone_id})
            message = f"تم تعيين {plant['name_ar']} كنبات نشط."
            if plant["kc"] is None:
                message += " تنبيه: لم يُحدد معامل Kc لهذا النبات، لذلك لا يمكن حساب الاحتياج المائي بعد."
            return CommandOutcome(True, "ok", message)

    # ------------------------------------------------------------ devices, sensors, pumps

    def _device_view(self, device: dict, now: datetime) -> dict:
        return {
            "device_id": device["id"],
            "name": device["name"],
            "simulated": bool(device["simulated"]),
            "device_type": device_type_of(device),
            "paired": bool(device["paired"]),
            "pairing_expires_at": None if device["paired"] else parse_dt(self.store.last_code_expiry(device["id"])),
            "online": self._device_online(device, now),
            "last_seen": parse_dt(device["last_seen"]),
            "created_at": parse_dt(device["created_at"]),
            "sensor_ids": [s["id"] for s in self.store.list_sensors(device_id=device["id"])],
            "pump_ids": [p["id"] for p in self.store.list_pumps(device_id=device["id"])],
        }

    def register_device(
        self, name: str, simulated: bool | None, actor: str, ip: str, device_type: str = "generic"
    ) -> dict:
        """Register a device and return its one-time token. Devices are identified by this token only."""
        with self.lock, self.db.transaction():
            if simulated is None:
                simulated = self.mock
            if simulated and not self.mock:
                raise ApiError(422, "simulation_unavailable", "الأجهزة المحاكاة متاحة في وضع المحاكاة فقط.")
            now = self.clock()
            device_id = f"dev_{uuid.uuid4().hex[:12]}"
            token = secrets.token_urlsafe(32)
            self.store.create_device(device_id, name, hash_token(token), simulated, False, now, device_type=device_type)
            self.store.create_sensor(device_id, "حساس التربة", None, now)
            self.audit.log(
                actor, "device_register", "ok", ip=ip,
                params={"device_id": device_id, "name": name, "device_type": device_type},
            )
            view = self._device_view(self.store.get_device(device_id), now)  # type: ignore[arg-type]
            view["token"] = token
            return view

    # ------------------------------------------------------------ pairing by short code

    def _new_code(self, device_id: str, now: datetime) -> tuple[str, datetime]:
        """A fresh six-digit code for a waiting device. Only its hash is stored."""
        while True:
            code = f"{secrets.randbelow(1_000_000):06d}"
            open_row = self.store.find_open_code(hash_token(f"pair:{code}"))
            if open_row is None:
                break
        expires = now + timedelta(seconds=PAIRING_CODE_SECONDS)
        self.store.add_pairing_code(hash_token(f"pair:{code}"), device_id, now, expires)
        return code, expires

    def _pairing_view(self, device_id: str, code: str, now: datetime) -> dict:
        view = self._device_view(self.store.get_device(device_id), now)  # type: ignore[arg-type]
        view.update(code=code, expires_in_seconds=PAIRING_CODE_SECONDS)
        return view

    def create_pairing(self, name: str, actor: str, ip: str, device_type: str = "generic") -> dict:
        """A new device that waits for its hardware: returns the single-use code to type into the device."""
        with self.lock, self.db.transaction():
            now = self.clock()
            device_id = f"dev_{uuid.uuid4().hex[:12]}"
            # The placeholder token hash belongs to a random value nobody knows, so the waiting device cannot log in.
            self.store.create_device(
                device_id, name, hash_token(secrets.token_urlsafe(32)), False, False, now, paired=False,
                device_type=device_type,
            )
            code, _ = self._new_code(device_id, now)
            self.audit.log(
                actor, "device_pairing_requested", "ok", ip=ip,
                params={"device_id": device_id, "name": name, "device_type": device_type},
            )
            return self._pairing_view(device_id, code, now)

    def renew_pairing(self, device_id: str, actor: str, ip: str) -> dict:
        """A new code for a device that has not paired yet; the earlier code stops working."""
        with self.lock, self.db.transaction():
            device = self.store.get_device(device_id)
            if device is None:
                raise ApiError(404, "device_not_found", "الجهاز غير موجود.")
            if device["paired"]:
                raise ApiError(409, "device_already_paired", "هذا الجهاز مقترن بالفعل.")
            now = self.clock()
            self.store.drop_codes(device_id)
            code, _ = self._new_code(device_id, now)
            self.audit.log(actor, "device_pairing_renewed", "ok", ip=ip, params={"device_id": device_id})
            return self._pairing_view(device_id, code, now)

    def _pair_refuse(self, ip: str, now: datetime) -> ApiError:
        entry = self._pair_failures.setdefault(ip, {"count": 0, "first": now, "locked_until": None})
        if (now - entry["first"]).total_seconds() > PAIR_LOCK_SECONDS and entry["locked_until"] is None:
            entry.update(count=0, first=now)
        entry["count"] += 1
        if entry["count"] >= PAIR_MAX_FAILURES:
            entry["locked_until"] = now + timedelta(seconds=PAIR_LOCK_SECONDS)
        self.audit.log(f"ip:{ip}", "device_pair", "refused", ip=ip, code="invalid_pairing_code")
        return ApiError(400, "invalid_pairing_code", "رمز الاقتران غير صحيح أو منتهي الصلاحية أو مستخدم من قبل.")

    def pair(self, code: str, hardware_id: str | None, ip: str) -> dict:
        """Exchange a valid code for the device id and a new token (returned exactly once)."""
        with self.lock, self.db.transaction():
            now = self.clock()
            entry = self._pair_failures.get(ip)
            if entry and entry["locked_until"] is not None:
                if now < entry["locked_until"]:
                    left = int((entry["locked_until"] - now).total_seconds()) + 1
                    self.audit.log(f"ip:{ip}", "device_pair", "refused", ip=ip, code="pairing_locked")
                    raise ApiError(
                        429, "pairing_locked", "تم قفل الاقتران مؤقتاً بسبب محاولات خاطئة كثيرة. حاول لاحقاً.",
                        retry_after_seconds=left,
                    )
                del self._pair_failures[ip]
            row = self.store.find_open_code(hash_token(f"pair:{code}"))
            expires = parse_dt(row["expires_at"]) if row else None
            device = self.store.get_device(row["device_id"]) if row else None
            if row is None or expires is None or now >= expires or device is None or device["paired"]:
                raise self._pair_refuse(ip, now)
            token = secrets.token_urlsafe(32)
            self.store.use_code(row["id"], now)
            self.store.update_device(device["id"], token_hash=hash_token(token), paired=True, hardware_id=hardware_id)
            self.store.mark_device_seen(device["id"], now)  # paired and talking: it shows as connected at once
            self._pair_failures.pop(ip, None)
            self.audit.log(f"device:{device['id']}", "device_pair", "ok", ip=ip, params={"device_id": device["id"]})
            return {"device_id": device["id"], "name": device["name"], "token": token, "server_time": now}

    def list_devices(self) -> list[dict]:
        with self.lock:
            now = self.clock()
            return [self._device_view(d, now) for d in self.store.list_devices()]

    def update_device(self, device_id: str, name: str, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            if self.store.get_device(device_id) is None:
                raise ApiError(404, "device_not_found", "الجهاز غير موجود.")
            self.store.update_device(device_id, name=name)
            self.audit.log(actor, "device_rename", "ok", ip=ip, params={"device_id": device_id})
            return self._device_view(self.store.get_device(device_id), self.clock())  # type: ignore[arg-type]

    def delete_device(self, device_id: str, actor: str, ip: str) -> dict:
        """Stop and remove the device's pumps, then its sensors (with their readings), then the device itself."""
        with self.lock, self.db.transaction():
            device = self.store.get_device(device_id)
            if device is None:
                raise ApiError(404, "device_not_found", "الجهاز غير موجود.")
            if device["is_legacy"]:
                raise ApiError(
                    409, "device_is_legacy",
                    "هذا هو الجهاز الرئيسي المرتبط برمز DEVICE_TOKEN في إعدادات الخادم، ولا يمكن حذفه من التطبيق.",
                )
            now = self.clock()
            pumps = self.store.list_pumps(device_id=device_id)
            for pump in pumps:
                self._delete_pump_locked(pump["id"], now)
            for sensor in self.store.list_sensors(device_id=device_id):
                self.store.delete_sensor(sensor["id"])
                self.sims.pop(sensor["id"], None)
            self.store.delete_device(device_id)
            self.audit.log(actor, "device_delete", "ok", ip=ip, params={"device_id": device_id, "pumps": len(pumps)})
            return {"ok": True, "message_ar": "تم حذف الجهاز وإيقاف مضخاته.", "pumps_stopped": len(pumps)}

    @staticmethod
    def _sensor_view(sensor: dict) -> dict:
        return {
            "sensor_id": sensor["id"], "device_id": sensor["device_id"], "zone_id": sensor["zone_id"],
            "name": sensor["name"], "kind": sensor["kind"], "last_seen": parse_dt(sensor["last_seen"]),
        }

    def _require_paired(self, device_id: str) -> None:
        device = self.store.get_device(device_id)
        if device is None:
            raise ApiError(404, "device_not_found", "الجهاز غير موجود.")
        if not device["paired"]:
            raise ApiError(409, "device_not_paired", "الجهاز لم يقترن بعد. أضف حساساته ومضخاته بعد الاقتران.")

    def create_sensor(self, data: SensorCreate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            self._require_paired(data.device_id)
            if data.zone_id is not None and self.store.get_zone(data.zone_id) is None:
                raise ApiError(404, "zone_not_found", "المنطقة غير موجودة.")
            sensor_id = self.store.create_sensor(data.device_id, data.name, data.zone_id, self.clock(), data.kind)
            self.audit.log(actor, "sensor_create", "ok", ip=ip, params={"sensor_id": sensor_id, "device_id": data.device_id})
            return self._sensor_view(self.store.get_sensor(sensor_id))  # type: ignore[arg-type]

    def update_sensor(self, sensor_id: int, data: SensorUpdate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            if self.store.get_sensor(sensor_id) is None:
                raise ApiError(404, "sensor_not_found", "الحساس غير موجود.")
            changes = {k: getattr(data, k) for k in data.model_fields_set if getattr(data, k) is not None}
            self.store.update_sensor(sensor_id, **changes)
            self.audit.log(actor, "sensor_update", "ok", ip=ip, params={"sensor_id": sensor_id, **changes})
            return self._sensor_view(self.store.get_sensor(sensor_id))  # type: ignore[arg-type]

    def delete_sensor(self, sensor_id: int, actor: str, ip: str) -> None:
        with self.lock, self.db.transaction():
            if self.store.get_sensor(sensor_id) is None:
                raise ApiError(404, "sensor_not_found", "الحساس غير موجود.")
            self.store.delete_sensor(sensor_id)
            self.sims.pop(sensor_id, None)
            self.audit.log(actor, "sensor_delete", "ok", ip=ip, params={"sensor_id": sensor_id})

    def list_sensors(self) -> list[dict]:
        with self.lock:
            return [self._sensor_view(s) for s in self.store.list_sensors()]

    def _pump_view(self, pump: dict) -> dict:
        return {
            "pump_id": pump["id"], "device_id": pump["device_id"], "zone_id": pump["zone_id"], "kind": pump["kind"],
            "name": pump["name"], "flow_lpm": pump["flow_lpm"], "flow_estimated": pump["flow_lpm"] is None,
            "running": self.safety.is_running(pump["id"]),
        }

    def create_pump(self, data: PumpCreate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            self._require_paired(data.device_id)
            if device_type_of(self.store.get_device(data.device_id)) == RELAY_DEVICE_TYPE and self.store.list_pumps(
                device_id=data.device_id
            ):
                raise ApiError(409, "relay_single_pump", "جهاز الريلاي يتحكم بمضخة واحدة فقط (ريلاي واحد).")
            if data.zone_id is not None and self.store.get_zone(data.zone_id) is None:
                raise ApiError(404, "zone_not_found", "المنطقة غير موجودة.")
            name = data.name or _KIND_AR[data.kind]
            pump_id = self.store.create_pump(data.device_id, data.kind, name, data.flow_lpm, data.zone_id, self.clock())
            pump = self.store.get_pump(pump_id)
            assert pump is not None
            self.safety.add_pump(pump_id, self._spec_for(pump))
            self._persist_pump(pump_id)
            self.audit.log(actor, "pump_create", "ok", ip=ip, params={"pump_id": pump_id, "kind": data.kind})
            return self._pump_view(pump)

    def update_pump(self, pump_id: int, data: PumpUpdate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            pump = self.store.get_pump(pump_id)
            if pump is None:
                raise ApiError(404, "pump_not_found", "المضخة غير موجودة.")
            fields = data.model_fields_set
            changes: dict = {}
            if "name" in fields and data.name is not None:
                changes["name"] = data.name
            if "flow_lpm" in fields:
                changes["flow_lpm"] = data.flow_lpm  # explicit null clears the measured flow
            if "zone_id" in fields:
                if data.zone_id is not None and self.store.get_zone(data.zone_id) is None:
                    raise ApiError(404, "zone_not_found", "المنطقة غير موجودة.")
                changes["zone_id"] = data.zone_id
            now = self.clock()
            if "zone_id" in changes and changes["zone_id"] != pump["zone_id"]:
                self._stop_pump(pump_id, now, "zone_change")
            self.store.update_pump(pump_id, **changes)
            fresh = self.store.get_pump(pump_id)
            assert fresh is not None
            self.safety.set_spec(pump_id, self._spec_for(fresh))
            self.audit.log(actor, "pump_update", "ok", ip=ip, params={"pump_id": pump_id, **changes})
            return self._pump_view(fresh)

    def _delete_pump_locked(self, pump_id: int, now: datetime) -> None:
        self._stop_pump(pump_id, now, "pump_deleted")  # always stop before the row disappears
        self.store.delete_pump(pump_id)
        self.safety.remove_pump(pump_id)
        self._run_baselines.pop(pump_id, None)

    def delete_pump(self, pump_id: int, actor: str, ip: str) -> None:
        with self.lock, self.db.transaction():
            if self.store.get_pump(pump_id) is None:
                raise ApiError(404, "pump_not_found", "المضخة غير موجودة.")
            self._delete_pump_locked(pump_id, self.clock())
            self.audit.log(actor, "pump_delete", "ok", ip=ip, params={"pump_id": pump_id})

    def list_pumps(self) -> list[dict]:
        with self.lock:
            return [self._pump_view(p) for p in self.store.list_pumps()]

    # ------------------------------------------------------------ zones

    def zone_view(self, zone: dict) -> dict:
        return {
            "zone_id": zone["id"],
            "name": zone["name"],
            "plant_id": zone["plant_id"],
            "sensor_ids": [s["id"] for s in self.store.list_sensors(zone_id=zone["id"])],
            "pump_ids": [p["id"] for p in self.store.list_pumps(zone_id=zone["id"])],
            "area_m2": zone["area_m2"],
            "irrigation_type": zone["irrigation_type"],
            "irrigation_efficiency": zone["irrigation_efficiency"],
            "baseline_daily_liters": zone["baseline_daily_liters"],
            "auto_mode": zone["auto_mode"],
            "created_at": parse_dt(zone["created_at"]),
            "latitude": zone["latitude"],
            "longitude": zone["longitude"],
            "location_name": zone["location_name"],
            "notifications_enabled": zone["notifications_enabled"],
            **boundary_view(zone),
        }

    def list_zones(self) -> list[dict]:
        with self.lock:
            return [self.zone_view(z) for z in self.store.list_zones()]

    def get_zone_view(self, zone_id: int) -> dict:
        with self.lock:
            return self.zone_view(self.require_zone(zone_id))

    def _check_assignable(self, sensor_ids: list[int], pump_ids: list[int], zone_id: int | None) -> None:
        """A sensor or pump belongs to one zone only; moving one means releasing it from its old zone first."""
        if len(set(sensor_ids)) != len(sensor_ids) or len(set(pump_ids)) != len(pump_ids):
            raise ApiError(422, "validation_error", "قوائم الحساسات والمضخات تحتوي على معرّفات مكررة.")
        for sensor_id in sensor_ids:
            sensor = self.store.get_sensor(sensor_id)
            if sensor is None:
                raise ApiError(404, "sensor_not_found", f"الحساس {sensor_id} غير موجود.")
            if sensor["zone_id"] not in (None, zone_id):
                raise ApiError(409, "sensor_already_assigned", f"الحساس {sensor_id} يتبع منطقة أخرى بالفعل.")
        for pump_id in pump_ids:
            pump = self.store.get_pump(pump_id)
            if pump is None:
                raise ApiError(404, "pump_not_found", f"المضخة {pump_id} غير موجودة.")
            if pump["zone_id"] not in (None, zone_id):
                raise ApiError(
                    409, "pump_already_assigned",
                    f"المضخة {pump_id} تتبع منطقة أخرى بالفعل. انقلها بتعديل zone_id للمضخة نفسها.",
                )

    def create_zone(self, data: ZoneCreate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            if self.store.get_zone_by_name(data.name):
                raise ApiError(409, "zone_name_taken", "اسم المنطقة مستخدم بالفعل.")
            plant_id = None
            if data.plant_id:
                plant = self._ensure_plant(data.plant_id)
                if plant is None:
                    raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
                plant_id = plant["id"]
            self._check_assignable(data.sensor_ids, data.pump_ids, None)
            efficiency = data.irrigation_efficiency or IRRIGATION_EFFICIENCY_DEFAULTS[data.irrigation_type]
            zone_id = self.store.create_zone(
                {
                    "name": data.name, "plant_id": plant_id, "area_m2": data.area_m2,
                    "irrigation_type": data.irrigation_type, "irrigation_efficiency": efficiency,
                    "baseline_daily_liters": data.baseline_daily_liters,
                    "latitude": data.latitude, "longitude": data.longitude,
                    "location_name": data.location_name if data.latitude is not None else None,
                    "notifications_enabled": data.notifications_enabled,
                },
                self.clock(),
            )
            for sensor_id in data.sensor_ids:
                self.store.update_sensor(sensor_id, zone_id=zone_id)
            for pump_id in data.pump_ids:
                self.store.update_pump(pump_id, zone_id=zone_id)
            self.audit.log(actor, "zone_create", "ok", ip=ip, params={"zone_id": zone_id, "name": data.name})
            return self.zone_view(self.store.get_zone(zone_id))  # type: ignore[arg-type]

    def update_zone(self, zone_id: int, data: ZoneUpdate, actor: str, ip: str) -> dict:
        with self.lock, self.db.transaction():
            zone = self.require_zone(zone_id)
            fields = data.model_fields_set
            changes: dict = {}
            if "name" in fields and data.name is not None and data.name != zone["name"]:
                if self.store.get_zone_by_name(data.name):
                    raise ApiError(409, "zone_name_taken", "اسم المنطقة مستخدم بالفعل.")
                changes["name"] = data.name
            if "plant_id" in fields:
                if data.plant_id is None:
                    changes["plant_id"] = None
                else:
                    plant = self._ensure_plant(data.plant_id)
                    if plant is None:
                        raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
                    changes["plant_id"] = plant["id"]
            for key in ("area_m2", "baseline_daily_liters"):
                if key in fields and getattr(data, key) is not None:
                    changes[key] = getattr(data, key)
            if "irrigation_type" in fields and data.irrigation_type is not None:
                changes["irrigation_type"] = data.irrigation_type
                if "irrigation_efficiency" not in fields:
                    changes["irrigation_efficiency"] = IRRIGATION_EFFICIENCY_DEFAULTS[data.irrigation_type]
            if "irrigation_efficiency" in fields and data.irrigation_efficiency is not None:
                changes["irrigation_efficiency"] = data.irrigation_efficiency
            if "latitude" in fields:  # validated together with longitude; null removes the override
                changes["latitude"], changes["longitude"] = data.latitude, data.longitude
                if data.latitude is None:
                    changes["location_name"] = None
            if "location_name" in fields and changes.get("latitude", zone["latitude"]) is not None:
                changes["location_name"] = data.location_name
            if "notifications_enabled" in fields and data.notifications_enabled is not None:
                changes["notifications_enabled"] = data.notifications_enabled
            sensor_ids = data.sensor_ids if "sensor_ids" in fields else None
            pump_ids = data.pump_ids if "pump_ids" in fields else None
            self._check_assignable(sensor_ids or [], pump_ids or [], zone_id)

            now = self.clock()
            self.store.update_zone(zone_id, **changes)
            if sensor_ids is not None:
                for sensor in self.store.list_sensors(zone_id=zone_id):
                    if sensor["id"] not in sensor_ids:
                        self.store.update_sensor(sensor["id"], zone_id=None)
                for sensor_id in sensor_ids:
                    self.store.update_sensor(sensor_id, zone_id=zone_id)
            if pump_ids is not None:
                for pump in self.store.list_pumps(zone_id=zone_id):
                    if pump["id"] not in pump_ids:
                        self._stop_pump(pump["id"], now, "zone_change")
                        self.store.update_pump(pump["id"], zone_id=None)
                for pump_id in pump_ids:
                    self.store.update_pump(pump_id, zone_id=zone_id)
            self.audit.log(actor, "zone_update", "ok", ip=ip, params={"zone_id": zone_id, "fields": sorted(fields)})
            return self.zone_view(self.store.get_zone(zone_id))  # type: ignore[arg-type]

    def delete_zone(self, zone_id: int, actor: str, ip: str) -> dict:
        """Stop the zone's pumps first, then remove the zone. Its sensors and pumps stay, unassigned."""
        with self.lock, self.db.transaction():
            self.require_zone(zone_id)
            now = self.clock()
            stopped = 0
            for pump in self.store.list_pumps(zone_id=zone_id):
                if self._stop_pump(pump["id"], now, "zone_deleted"):
                    stopped += 1
            self.store.delete_zone(zone_id)
            self._ai_state.pop(zone_id, None)
            self.audit.log(actor, "zone_delete", "ok", ip=ip, params={"zone_id": zone_id, "pumps_stopped": stopped})
            return {"ok": True, "message_ar": "تم حذف المجموعة وإيقاف مضخاتها.", "pumps_stopped": stopped}

    # ------------------------------------------------------------ views

    def _pump_status(self, pump: dict, now: datetime) -> dict:
        status = self.safety.status(pump["id"], now)
        status.update(pump=pump["kind"], pump_id=pump["id"], name=pump["name"], flow_lpm=pump["flow_lpm"])
        return status

    def _scenario_for(self, zone_id: int) -> str | None:
        if not self.mock:
            return None
        sensors = self.store.list_sensors(zone_id=zone_id, simulated_only=True)
        return self._sim_for(sensors[0]).scenario if sensors else self.scenario

    def status(self, zone_id: int | None = None, range_: str = "weekly") -> dict:
        with self.lock:
            zone = self.require_zone(zone_id)
            zid = zone["id"]
            now = self.clock()
            reading = self.zone_reading(zid, now) or {}
            sensors = self.store.list_sensors(zone_id=zid)
            pumps = self.store.list_pumps(zone_id=zid)
            device_id = sensors[0]["device_id"] if sensors else (pumps[0]["device_id"] if pumps else None)
            device = self.store.get_device(device_id) if device_id else None
            pump_list = [self._pump_status(p, now) for p in pumps]
            by_kind: dict[str, dict] = {}
            for entry in pump_list:
                by_kind.setdefault(entry["pump"], entry)
            stats = self.zone_stats(zid, range_)  # the same calculation as GET /api/stats
            ai = self._ai(zid)
            return {
                "mode": self.settings.device_mode,
                "zone_id": zid,
                "zone_name": zone["name"],
                "auto_mode": zone["auto_mode"],
                "weather_sync": self.weather_sync,
                "active_plant_id": zone["plant_id"],
                "device": {
                    "device_id": device["id"] if device else None,
                    "online": self._device_online(device, now),
                    "last_seen": parse_dt(device["last_seen"]) if device else None,
                    "wifi_rssi": device["wifi_rssi"] if device else None,
                    "battery": reading.get("battery"),
                    "reservoir_level": reading.get("reservoir_level"),
                    "rebooting": self._rebooting(device, now),
                },
                "pumps": by_kind,
                "pump_list": pump_list,
                "water_saved_liters": stats["water_saved_liters"],
                "water_saved_note_ar": stats["water_saved_note_ar"],
                "saving_excluded_reason_ar": stats["saving_excluded_reason_ar"],
                "water_saved_range": range_,
                "volumes_estimated": stats["volumes_estimated"],
                "baseline_daily_liters": zone["baseline_daily_liters"],
                "ai_decision": {"text": ai["text"], "code": ai["code"], "at": ai["at"]},
                "active_alerts": self.store.count_active_alerts(zid),
                "scenario": self._scenario_for(zid),
                "server_time": now,
            }

    def latest_reading(self, zone_id: int | None = None) -> dict | None:
        with self.lock:
            return self.zone_reading(self.require_zone(zone_id)["id"])

    def zone_stats(self, zone_id: int, range_: str) -> dict:
        """The one statistics calculation. /api/stats, the zone stats and /api/status all use it."""
        with self.lock:
            zone = self.require_zone(zone_id)
            now = self.clock()
            today = self.safety.local_day(now)
            days = self.store.load_days(zone_id, window_start(range_, today), today)
            summary = summarize(
                days, zone["baseline_daily_liters"], range_, today, day_fraction(now, self.safety.tz),
                self._plant_profile(zone["plant_id"]),
                has_water_pump=bool(self.store.list_pumps(zone_id=zone_id, kind="water")),
            )
            summary.update(
                zone_id=zone_id,
                active_plant_id=zone["plant_id"],
                generated_at=now,
                estimated_note_ar=ESTIMATED_NOTE_AR if summary["volumes_estimated"] else None,
            )
            return summary

    def summary(self, range_: str) -> dict:
        with self.lock:
            now = self.clock()
            items = []
            for zone in self.store.list_zones():
                s = self.zone_stats(zone["id"], range_)
                items.append(
                    {
                        "zone_id": zone["id"], "name": zone["name"], "plant_id": zone["plant_id"],
                        "water_liters": s["total_water_liters"], "fertilizer_liters": s["fertilizer"]["liters"],
                        "nitrogen_g": s["fertilizer"]["nitrogen_g"], "phosphorus_g": s["fertilizer"]["phosphorus_g"],
                        "potassium_g": s["fertilizer"]["potassium_g"], "baseline_liters": s["baseline_liters"],
                        "water_saved_liters": s["water_saved_liters"], "volumes_estimated": s["volumes_estimated"],
                        "saving_excluded_reason_ar": s["saving_excluded_reason_ar"],
                    }
                )
            estimated = any(i["volumes_estimated"] for i in items)
            return {
                "range": range_,
                "zones": items,
                "total_water_liters": round(sum(i["water_liters"] for i in items), 1),
                "total_fertilizer_liters": round(sum(i["fertilizer_liters"] for i in items), 2),
                "total_baseline_liters": round(sum(i["baseline_liters"] for i in items), 1),
                "total_water_saved_liters": round(sum(i["water_saved_liters"] for i in items), 1),
                "water_saved_note_ar": SAVED_NOTE_AR,
                "volumes_estimated": estimated,
                "estimated_note_ar": ESTIMATED_NOTE_AR if estimated else None,
                "generated_at": now,
            }

    def overview(self, range_: str) -> dict:
        """Everything the home page needs in one call: per-zone status, reading and summary, plus weather and alerts."""
        with self.lock:
            now = self.clock()
            summary = self.summary(range_)
            by_zone = {item["zone_id"]: item for item in summary["zones"]}
            zones = [
                {
                    "zone": self.zone_view(zone),
                    "status": self.status(zone["id"], range_),
                    "reading": self.zone_reading(zone["id"], now),
                    "summary": by_zone[zone["id"]],
                    "advice": self.irrigation_advice(zone["id"]),
                }
                for zone in self.store.list_zones()
            ]
            main = zones[0] if zones else None
            return {
                "range": range_,
                "status": main["status"] if main else None,
                "sensors": main["reading"] if main else None,
                "weather": self.weather_view(main["zone"]["zone_id"]) if main else None,
                "alerts": self.list_alerts(),
                "zones": zones,
                "total_water_saved_liters": summary["total_water_saved_liters"],
                "water_saved_note_ar": SAVED_NOTE_AR,
                "volumes_estimated": summary["volumes_estimated"],
                "estimated_note_ar": summary["estimated_note_ar"],
                "generated_at": now,
            }

    def water_need(self, zone_id: int) -> dict:
        """daily_liters = area_m2 * ET0 * Kc / irrigation_efficiency, with Arabic warnings for missing inputs."""
        with self.lock:
            zone = self.require_zone(zone_id)
            plant = self.store.get_plant(zone["plant_id"]) if zone["plant_id"] else None
            et0 = self.weather.snapshot(self.zone_location(zone)).get("et0_mm")
            result = compute_water_need(
                zone["area_m2"], et0, plant["kc"] if plant else None, zone["irrigation_efficiency"],
                has_plant=plant is not None,
            )
            return {
                "zone_id": zone["id"],
                "zone_name": zone["name"],
                "plant_id": zone["plant_id"],
                "area_m2": zone["area_m2"],
                "et0_mm": et0,
                "kc": plant["kc"] if plant else None,
                "kc_source_note": plant["kc_source_note"] if plant else None,
                "irrigation_efficiency": zone["irrigation_efficiency"],
                "irrigation_type": zone["irrigation_type"] or DEFAULT_IRRIGATION_TYPE,
                "daily_liters": result["daily_liters"],
                "warnings": result["warnings"],
                "generated_at": self.clock(),
            }

    def weather_view(self, zone_id: int | None = None) -> dict:
        with self.lock:
            zone = self.require_zone(zone_id)
            now = self.clock()
            data = self.weather.snapshot(self.zone_location(zone))
            online = any(self._device_online(d, now) for d in self._zone_devices(zone["id"]))
            if not self.weather_sync:
                text = "مزامنة الطقس متوقفة، قرارات الري لا تعتمد على الطقس حالياً."
            elif not zone["auto_mode"]:
                text = "الري التلقائي متوقف."
                rain = data.get("rain_probability")
                if rain is not None and rain >= rules.RAIN_POSTPONE_PROBABILITY:
                    text += f" احتمال مطر {rain}%، يُنصح بتأجيل الري اليدوي."
            else:
                text = self._ai(zone["id"])["text"]
            if not online and zone["auto_mode"]:
                text = "الجهاز غير متصل، الري التلقائي متوقف مؤقتاً."
            data["ai_decision"] = text
            return data
