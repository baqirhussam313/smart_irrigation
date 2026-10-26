"""SystemController: the single owner of device, pump, alert and stats state.

All mutations happen under one lock. tick() advances time: pump accounting and
auto-stop, the mock simulation, anomaly detection and (in auto mode) the AI engine.
"""

from __future__ import annotations

import json
import logging
import random
import threading
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Callable

from pydantic import ValidationError

import rules
from config import Settings
from mock_device import MockDevice
from models import SensorReadingIn
from security import AuditLogger
from stats import StatsStore, day_fraction
from weather import WeatherService

logger = logging.getLogger("smart_irrigation.controller")

Clock = Callable[[], datetime]
REBOOT_SECONDS = 8
AI_MESSAGE_HOLD_SECONDS = 60
_PASSIVE_AI_CODES = {"moisture_ok", "irrigating"}


@dataclass
class AlertRecord:
    id: str
    type: str
    severity: str
    message_ar: str
    created_at: datetime
    updated_at: datetime
    active: bool = True
    acknowledged: bool = False
    resolved_at: datetime | None = None

    def to_dict(self) -> dict:
        return dict(self.__dict__)


@dataclass(frozen=True)
class CommandOutcome:
    ok: bool
    code: str
    message_ar: str
    retry_after_seconds: int | None = None


class SystemController:
    def __init__(self, settings: Settings, clock: Clock, weather: WeatherService, audit: AuditLogger) -> None:
        self.settings = settings
        self.clock = clock
        self.weather = weather
        self.audit = audit
        self.lock = threading.RLock()
        self.safety = rules.PumpSafetyController(settings.tz_offset_hours)
        self.stats = StatsStore()
        self.alerts: list[AlertRecord] = []
        self.rng = random.Random(settings.sim_seed)

        self.auto_mode = False
        self.active_plant_id = rules.DEFAULT_PLANT_ID
        self.weather_sync = True
        self._load_state()

        self.latest: dict | None = None
        self.last_seen: datetime | None = None
        self.ai_text = "الري التلقائي متوقف. يمكنك تفعيله من الشاشة الرئيسية."
        self.ai_code = "auto_off"
        self.ai_at: datetime | None = None
        self.pending_reboot = False
        self.pending_sync = False
        self.real_reboot_until: datetime | None = None
        self._run_baselines: dict[str, rules.RunBaseline] = {}

        now = self.clock()
        self._last_tick = now
        self.device: MockDevice | None = None
        if settings.device_mode == "mock":
            self.device = MockDevice(self.rng, settings.simulate_anomaly)
            self.stats.seed_history(self.safety.local_day(now), self.rng)
            self._apply_rain_override()
            raw = self.device.step(now, 0.0, 0.0, 0.0)
            if raw is not None:
                self._accept_raw(raw, now)

    # ------------------------------------------------------------ persistence

    def _load_state(self) -> None:
        path: Path = self.settings.state_file
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return
        except (OSError, ValueError):
            logger.warning("state file unreadable, using defaults")
            return
        if isinstance(data.get("auto_mode"), bool):
            self.auto_mode = data["auto_mode"]
        if data.get("active_plant_id") in rules.PLANTS:
            self.active_plant_id = data["active_plant_id"]
        if isinstance(data.get("weather_sync"), bool):
            self.weather_sync = data["weather_sync"]

    def _save_state(self) -> None:
        path: Path = self.settings.state_file
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_suffix(".tmp")
            tmp.write_text(
                json.dumps(
                    {
                        "auto_mode": self.auto_mode,
                        "active_plant_id": self.active_plant_id,
                        "weather_sync": self.weather_sync,
                    }
                ),
                encoding="utf-8",
            )
            tmp.replace(path)
        except OSError:
            logger.warning("could not persist state")

    # ------------------------------------------------------------ helpers

    @property
    def plant(self) -> rules.PlantProfile:
        return rules.PLANTS[self.active_plant_id]

    def is_rebooting(self, now: datetime) -> bool:
        if self.device is not None:
            return self.device.is_rebooting(now)
        return self.real_reboot_until is not None and now < self.real_reboot_until

    def device_online(self, now: datetime) -> bool:
        if self.last_seen is None or self.is_rebooting(now):
            return False
        return (now - self.last_seen).total_seconds() <= self.settings.sensor_offline_seconds

    def _reservoir(self) -> float | None:
        return None if self.latest is None else self.latest.get("reservoir_level")

    def _apply_rain_override(self) -> None:
        if self.device is None:
            self.weather.rain_override = None
            return
        self.weather.rain_override = 80 if self.device.scenario == "rain" else None

    # ------------------------------------------------------------ alerts

    def _raise_alert(self, signal: rules.AlertSignal, now: datetime) -> AlertRecord:
        for alert in self.alerts:
            if alert.active and alert.type == signal.type:
                alert.message_ar = signal.message_ar
                alert.updated_at = now
                return alert
        record = AlertRecord(
            id=uuid.uuid4().hex[:12],
            type=signal.type,
            severity=signal.severity,
            message_ar=signal.message_ar,
            created_at=now,
            updated_at=now,
        )
        self.alerts.append(record)
        self.alerts = self.alerts[-200:]
        self.audit.log("system", "alert_raised", "ok", params={"type": signal.type, "id": record.id})
        return record

    def _resolve_alert(self, alert_type: str, now: datetime) -> None:
        for alert in self.alerts:
            if alert.active and alert.type == alert_type:
                alert.active = False
                alert.resolved_at = now
                alert.updated_at = now
                self.audit.log("system", "alert_resolved", "ok", params={"type": alert_type, "id": alert.id})

    def acknowledge_alert(self, alert_id: str, actor: str, ip: str) -> bool:
        with self.lock:
            now = self.clock()
            for alert in self.alerts:
                if alert.id == alert_id:
                    alert.acknowledged = True
                    alert.active = False
                    alert.resolved_at = alert.resolved_at or now
                    alert.updated_at = now
                    self.audit.log(actor, "alert_ack", "ok", ip=ip, params={"id": alert_id})
                    return True
            return False

    def list_alerts(self) -> list[dict]:
        with self.lock:
            ordered = sorted(self.alerts, key=lambda a: (not a.active, -a.updated_at.timestamp()))
            return [a.to_dict() for a in ordered[:50]]

    # ------------------------------------------------------------ ingest

    def _accept_raw(self, raw: dict, now: datetime) -> bool:
        try:
            reading = SensorReadingIn.model_validate(raw)
        except ValidationError as exc:
            fields = [str(err["loc"][0]) for err in exc.errors() if err.get("loc")]
            self.record_out_of_range(fields, now)
            return False
        self._store_reading(reading.model_dump(), now)
        return True

    def record_out_of_range(self, fields: list[str], now: datetime | None = None) -> None:
        with self.lock:
            self._raise_alert(rules.out_of_range_signal(fields), now or self.clock())

    def _store_reading(self, data: dict, now: datetime) -> None:
        data["timestamp"] = now
        self.latest = data
        self.last_seen = now
        self.stats.add_reading(self.safety.local_day(now), data)
        self._resolve_alert("sensor_offline", now)
        battery_signal = rules.check_battery(data.get("battery"))
        if battery_signal:
            self._raise_alert(battery_signal, now)
        else:
            self._resolve_alert("low_battery", now)

    def ingest(self, reading: SensorReadingIn, ip: str) -> None:
        with self.lock:
            self.tick()
            now = self.clock()
            if self.real_reboot_until and now >= self.real_reboot_until:
                self.real_reboot_until = None
            self._store_reading(reading.model_dump(), now)
            self.audit.log("device", "sensor_ingest", "ok", ip=ip, params={"device_id": reading.device_id})
            self.tick()

    def device_commands(self, consume: bool = True) -> dict:
        with self.lock:
            now = self.clock()
            commands = {
                "water": self.safety.is_running("water"),
                "fertilizer": self.safety.is_running("fertilizer"),
                "water_remaining_seconds": int(self.safety.remaining_run_seconds("water", now)),
                "fertilizer_remaining_seconds": int(self.safety.remaining_run_seconds("fertilizer", now)),
                "reboot": self.pending_reboot,
                "sync": self.pending_sync,
                "server_time": now,
            }
            if consume:
                self.pending_reboot = False
                self.pending_sync = False
            return commands

    # ------------------------------------------------------------ tick

    def tick(self) -> None:
        with self.lock:
            now = self.clock()
            dt = max(0.0, (now - self._last_tick).total_seconds())
            self._last_tick = now

            update = self.safety.update(now)
            for pump, liters in update.liters.items():
                self.stats.add_liters(self.safety.local_day(now), pump, liters)
            for pump, reason in update.auto_stopped:
                self._run_baselines.pop(pump, None)
                self.audit.log("system", "pump_auto_stop", "ok", params={"pump": pump, "reason": reason})

            if self.device is not None:
                raw = self.device.step(
                    now,
                    dt,
                    update.run_seconds.get("water", 0.0),
                    update.run_seconds.get("fertilizer", 0.0),
                )
                if raw is not None:
                    self._accept_raw(raw, now)

            self._detect_anomalies(now)
            if self.auto_mode:
                self._run_ai(now)

    def _detect_anomalies(self, now: datetime) -> None:
        online = self.device_online(now)
        offline_signal = rules.check_sensor_offline(self.last_seen, now, self.settings.sensor_offline_seconds)
        if offline_signal and not self.is_rebooting(now):
            self._raise_alert(offline_signal, now)
        if not online:
            stopped = self.safety.stop_all(now, "device_offline")
            for pump in stopped:
                self._run_baselines.pop(pump, None)
                self.audit.log("system", "pump_stop", "ok", params={"pump": pump, "reason": "device_offline"})
            return

        if self.safety.is_running("water"):
            baseline = self._run_baselines.setdefault(
                "water", rules.RunBaseline(self.latest.get("moisture") if self.latest else None, self._reservoir())
            )
            signal = rules.check_water_flow(
                baseline,
                self.safety.run_elapsed("water", now),
                self.latest.get("moisture") if self.latest else None,
                self._reservoir(),
            )
            if signal:
                self._raise_alert(signal, now)
                self.safety.stop("water", now, signal.type)
                self._run_baselines.pop("water", None)
                self.audit.log("system", "pump_stop", "ok", params={"pump": "water", "reason": signal.type})
        else:
            self._run_baselines.pop("water", None)

    def _set_ai(self, code: str, text: str, now: datetime) -> None:
        # Keep an action message ("irrigation stopped", "postponed"...) visible for a
        # while instead of replacing it with a passive status on the very next tick.
        if (
            code in _PASSIVE_AI_CODES
            and self.ai_code not in _PASSIVE_AI_CODES
            and self.ai_at is not None
            and (now - self.ai_at).total_seconds() < AI_MESSAGE_HOLD_SECONDS
        ):
            return
        if code != self.ai_code or text != self.ai_text:
            self.ai_code = code
            self.ai_text = text
            self.ai_at = now

    def _run_ai(self, now: datetime) -> None:
        weather = self.weather.snapshot() if self.weather_sync else None
        online = self.device_online(now)
        decision = rules.decide_irrigation(
            self.latest,
            self.plant,
            weather,
            self.safety.is_running("water"),
            self.safety.is_running("fertilizer"),
            online,
        )
        text = decision.text_ar
        code = decision.code
        for pump, wanted in (("water", decision.water), ("fertilizer", decision.fertilizer)):
            if wanted is True and not self.safety.is_running(pump):
                check = self.safety.check_start(pump, now, online, self._reservoir())
                if check.allowed:
                    self._start_pump(pump, now, "ai")
                    self.audit.log("ai", "pump_start", "ok", params={"pump": pump, "reason": decision.code})
                else:
                    text = f"{decision.text_ar} لكن تم المنع: {check.message_ar}"
                    code = f"{decision.code}_blocked"
            elif wanted is False and self.safety.is_running(pump):
                self.safety.stop(pump, now, f"ai_{decision.code}")
                self._run_baselines.pop(pump, None)
                self.audit.log("ai", "pump_stop", "ok", params={"pump": pump, "reason": decision.code})
        if not self.weather_sync and code in ("irrigation_started", "moisture_ok"):
            text = f"{text} (مزامنة الطقس متوقفة)"
        self._set_ai(code, text, now)

    def _start_pump(self, pump: str, now: datetime, actor: str) -> None:
        self.safety.start(pump, now, actor)
        if pump == "water":
            self._run_baselines["water"] = rules.RunBaseline(
                self.latest.get("moisture") if self.latest else None, self._reservoir()
            )

    # ------------------------------------------------------------ commands

    def set_auto_mode(self, auto: bool, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            self.tick()
            now = self.clock()
            changed = self.auto_mode != auto
            self.auto_mode = auto
            if changed:
                stopped = self.safety.stop_all(now, "mode_change")
                for pump in stopped:
                    self._run_baselines.pop(pump, None)
            self._save_state()
            if auto:
                self._set_ai("auto_on", "تم تفعيل الري التلقائي بالذكاء الاصطناعي.", now)
                self._run_ai(now)
                message = "تم تفعيل الري التلقائي."
            else:
                self._set_ai("auto_off", "الري التلقائي متوقف. التحكم اليدوي متاح.", now)
                message = "تم إيقاف الري التلقائي، التحكم اليدوي متاح الآن."
            self.audit.log(actor, "set_mode", "ok", ip=ip, params={"auto": auto})
            return CommandOutcome(True, "ok", message)

    def command_pump(self, pump: str, on: bool, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            self.tick()
            now = self.clock()
            spec = rules.PUMP_SPECS[pump]
            params = {"pump": pump, "on": on}
            if not on:
                stopped = self.safety.stop(pump, now, "manual_stop")
                self._run_baselines.pop(pump, None)
                message = f"تم إيقاف {spec.name_ar}." if stopped else f"{spec.name_ar} متوقفة بالفعل."
                self.audit.log(actor, "pump_stop", "ok", ip=ip, params=params)
                return CommandOutcome(True, "ok", message)
            if self.auto_mode:
                outcome = CommandOutcome(
                    False,
                    "auto_mode_active",
                    "الري التلقائي مفعّل. أوقف الوضع التلقائي أولاً لاستخدام التحكم اليدوي.",
                )
            else:
                check = self.safety.check_start(pump, now, self.device_online(now), self._reservoir())
                outcome = CommandOutcome(check.allowed, check.code, check.message_ar, check.retry_after_seconds)
                if check.allowed and check.code == "ok":
                    self._start_pump(pump, now, actor)
            self.audit.log(
                actor,
                "pump_start",
                "ok" if outcome.ok else "refused",
                ip=ip,
                params=params,
                code=outcome.code,
                message=None if outcome.ok else outcome.message_ar,
            )
            return outcome

    def stop_all(self, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            now = self.clock()
            update = self.safety.update(now)
            for pump, liters in update.liters.items():
                self.stats.add_liters(self.safety.local_day(now), pump, liters)
            stopped = self.safety.stop_all(now, "emergency_stop")
            self._run_baselines.clear()
            self.audit.log(actor, "pump_stop_all", "ok", ip=ip, params={"stopped": stopped})
            return CommandOutcome(True, "ok", "تم إيقاف جميع المضخات فوراً (إيقاف طوارئ).")

    def set_active_plant(self, plant_id: str, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            self.tick()
            self.active_plant_id = plant_id
            self._save_state()
            self.audit.log(actor, "set_active_plant", "ok", ip=ip, params={"plant_id": plant_id})
            plant = rules.PLANTS[plant_id]
            return CommandOutcome(True, "ok", f"تم تعيين {plant.name_ar} كنبات نشط.")

    def set_weather_sync(self, enabled: bool, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            self.weather_sync = enabled
            self._save_state()
            self.audit.log(actor, "set_weather_sync", "ok", ip=ip, params={"enabled": enabled})
            return CommandOutcome(
                True, "ok", "تم تفعيل مزامنة الطقس." if enabled else "تم إيقاف مزامنة الطقس."
            )

    def set_scenario(self, scenario: str, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            if self.device is None:
                return CommandOutcome(False, "not_mock_mode", "سيناريوهات المحاكاة متاحة في وضع المحاكاة فقط.")
            self.device.set_scenario(scenario)
            self._apply_rain_override()
            self.audit.log(actor, "set_scenario", "ok", ip=ip, params={"scenario": scenario})
            return CommandOutcome(True, "ok", f"تم تفعيل سيناريو المحاكاة: {scenario}.")

    def mark_sync(self, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            self.tick()
            if self.device is None:
                self.pending_sync = True
            self.audit.log(actor, "system_sync", "ok", ip=ip)
            return CommandOutcome(True, "ok", "تمت مزامنة النظام بنجاح.")

    def reboot(self, actor: str, ip: str) -> CommandOutcome:
        with self.lock:
            self.tick()
            now = self.clock()
            self.safety.stop_all(now, "reboot")
            self._run_baselines.clear()
            if self.device is not None:
                self.device.reboot(now, REBOOT_SECONDS)
            else:
                self.pending_reboot = True
                self.real_reboot_until = now + timedelta(seconds=REBOOT_SECONDS)
            self.audit.log(actor, "system_reboot", "ok", ip=ip)
            return CommandOutcome(True, "ok", "تم إرسال أمر إعادة التشغيل. سيعود الجهاز خلال ثوانٍ.")

    # ------------------------------------------------------------ views

    def status(self) -> dict:
        with self.lock:
            now = self.clock()
            latest = self.latest or {}
            return {
                "mode": self.settings.device_mode,
                "auto_mode": self.auto_mode,
                "weather_sync": self.weather_sync,
                "active_plant_id": self.active_plant_id,
                "device": {
                    "device_id": latest.get("device_id"),
                    "online": self.device_online(now),
                    "last_seen": self.last_seen,
                    "wifi_rssi": latest.get("wifi_rssi"),
                    "battery": latest.get("battery"),
                    "reservoir_level": latest.get("reservoir_level"),
                    "rebooting": self.is_rebooting(now),
                },
                "pumps": {name: self.safety.status(name, now) for name in rules.PUMPS},
                "water_saved_liters": self.stats.water_saved(
                    self.safety.local_day(now), day_fraction(now, self.safety.tz)
                ),
                "baseline_daily_liters": self.stats.baseline,
                "ai_decision": {"text": self.ai_text, "code": self.ai_code, "at": self.ai_at},
                "active_alerts": sum(1 for a in self.alerts if a.active),
                "scenario": self.device.scenario if self.device else None,
                "server_time": now,
            }

    def latest_reading(self) -> dict | None:
        with self.lock:
            return dict(self.latest) if self.latest else None

    def plants(self) -> list[dict]:
        with self.lock:
            return [
                {**plant.__dict__, "active": plant.id == self.active_plant_id} for plant in rules.PLANTS.values()
            ]

    def stats_summary(self, range_: str) -> dict:
        with self.lock:
            now = self.clock()
            summary = self.stats.summary(
                range_, self.safety.local_day(now), day_fraction(now, self.safety.tz), self.plant
            )
            summary["active_plant_id"] = self.active_plant_id
            summary["generated_at"] = now
            return summary

    def weather_view(self) -> dict:
        with self.lock:
            data = self.weather.snapshot()
            now = self.clock()
            if not self.weather_sync:
                text = "مزامنة الطقس متوقفة، قرارات الري لا تعتمد على الطقس حالياً."
            elif not self.auto_mode:
                text = "الري التلقائي متوقف."
                rain = data.get("rain_probability")
                if rain is not None and rain >= rules.RAIN_POSTPONE_PROBABILITY:
                    text += f" احتمال مطر {rain}%، يُنصح بتأجيل الري اليدوي."
            else:
                text = self.ai_text
            if not self.device_online(now) and self.auto_mode:
                text = "الجهاز غير متصل، الري التلقائي متوقف مؤقتاً."
            data["ai_decision"] = text
            return data
