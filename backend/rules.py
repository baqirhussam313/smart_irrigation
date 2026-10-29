"""Plant profiles, pump safety limits, the AI irrigation rule engine and anomaly rules.

Safety is enforced here and nowhere else: every start request (manual or AI) goes
through PumpSafetyController.check_start(), and running pumps are stopped by
PumpSafetyController.update() as soon as a limit is reached.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from typing import Iterable

import config
from weather import estimated_offset_seconds, solar_times

PUMPS = ("water", "fertilizer")


# ---------------------------------------------------------------- plants


@dataclass(frozen=True)
class PlantProfile:
    id: str
    name_ar: str
    name_en: str
    scientific_name: str
    moisture_min: float
    moisture_target: float
    nitrogen: float
    phosphorus: float
    potassium: float
    description_ar: str
    kc: float | None = None
    kc_source_note: str | None = None
    template_id: str | None = None


# Built-in templates. The plants table starts empty; a user picks a template (or
# enters their own values) and must supply Kc, which is deliberately not shipped here.
PLANTS: dict[str, PlantProfile] = {
    "bermuda": PlantProfile(
        id="bermuda",
        name_ar="ثيل",
        name_en="Bermuda Grass",
        scientific_name="Cynodon dactylon",
        moisture_min=35,
        moisture_target=55,
        nitrogen=45,
        phosphorus=20,
        potassium=35,
        description_ar="عشب متحمل للحرارة والجفاف، يحتاج نيتروجين عالياً للحفاظ على اللون الأخضر.",
    ),
    "jasmine": PlantProfile(
        id="jasmine",
        name_ar="ياس",
        name_en="Jasmine",
        scientific_name="Jasminum sambac",
        moisture_min=40,
        moisture_target=60,
        nitrogen=35,
        phosphorus=30,
        potassium=40,
        description_ar="شجيرة عطرية تفضل تربة رطبة جيدة التصريف، ويحتاج الإزهار إلى البوتاسيوم.",
    ),
    "damask_rose": PlantProfile(
        id="damask_rose",
        name_ar="ورد جوري",
        name_en="Damask Rose",
        scientific_name="Rosa × damascena",
        moisture_min=45,
        moisture_target=65,
        nitrogen=40,
        phosphorus=45,
        potassium=50,
        description_ar="ورد عطري يحتاج رطوبة منتظمة وفسفوراً وبوتاسيوم عاليين لتكوين الأزهار.",
    ),
}
PLANT_TEMPLATES = PLANTS


# ---------------------------------------------------------------- pump safety


@dataclass(frozen=True)
class PumpSpec:
    name: str
    name_ar: str
    max_run_seconds: int
    cooldown_seconds: int
    flow_liters_per_minute: float
    daily_cap_liters: float
    flow_estimated: bool = False  # True when flow_lpm was never measured (assumed default flow)


PUMP_SPECS: dict[str, PumpSpec] = {
    "water": PumpSpec("water", "مضخة المياه", 600, 300, 12.0, 300.0),
    "fertilizer": PumpSpec("fertilizer", "مضخة السماد", 120, 1800, 0.5, 3.0),
}

RESERVOIR_MIN_LEVEL = 15.0  # % — below this the water pump would run dry
BASELINE_DAILY_LITERS = 240.0  # fixed schedule: 2 runs x 10 min x 12 L/min
FERTILIZER_NPK_G_PER_L = (20.0, 10.0, 15.0)  # 20-10-15 liquid fertilizer
_MIN_REMAINING_LITERS = 0.05


@dataclass(frozen=True)
class SafetyDecision:
    allowed: bool
    code: str
    message_ar: str
    retry_after_seconds: int | None = None


@dataclass
class PumpRuntime:
    running: bool = False
    started_at: datetime | None = None
    deadline: datetime | None = None
    deadline_reason: str = "max_runtime"
    accounted_until: datetime | None = None
    last_stopped_at: datetime | None = None
    last_stop_reason: str | None = None
    daily_used_liters: float = 0.0
    day: date | None = None
    started_by: str | None = None


@dataclass
class SafetyUpdate:
    run_seconds: dict[str, float] = field(default_factory=dict)
    liters: dict[str, float] = field(default_factory=dict)
    auto_stopped: list[tuple[str, str]] = field(default_factory=list)


def _fmt_duration_ar(seconds: float) -> str:
    seconds = max(0, int(round(seconds)))
    minutes, secs = divmod(seconds, 60)
    if minutes and secs:
        return f"{minutes} دقيقة و{secs} ثانية"
    if minutes:
        return f"{minutes} دقيقة"
    return f"{secs} ثانية"


class PumpSafetyController:
    """Tracks pump runtime and refuses any start that would break a limit.

    Pumps are identified by any hashable key: the backend uses database pump ids,
    the default (no arguments) registers the two kinds "water" and "fertilizer".
    """

    def __init__(self, tz_offset_hours: float = 3.0, specs: dict | None = None) -> None:
        self.specs: dict = dict(PUMP_SPECS) if specs is None else dict(specs)
        self.tz = timezone(timedelta(hours=tz_offset_hours))
        self.pumps: dict = {key: PumpRuntime() for key in self.specs}

    def add_pump(self, key, spec: PumpSpec, runtime: PumpRuntime | None = None) -> None:
        self.specs[key] = spec
        if runtime is not None:
            self.pumps[key] = runtime
        else:
            self.pumps.setdefault(key, PumpRuntime())

    def set_spec(self, key, spec: PumpSpec) -> None:
        self.specs[key] = spec

    def remove_pump(self, key) -> None:
        """Forget a pump. Callers stop it first so no running pump is dropped silently."""
        self.specs.pop(key, None)
        self.pumps.pop(key, None)

    def local_day(self, now: datetime) -> date:
        return now.astimezone(self.tz).date()

    def _roll_day(self, rt: PumpRuntime, now: datetime) -> None:
        today = self.local_day(now)
        if rt.day != today:
            rt.day = today
            rt.daily_used_liters = 0.0

    def remaining_liters(self, pump: str, now: datetime) -> float:
        rt = self.pumps[pump]
        self._roll_day(rt, now)
        return max(0.0, self.specs[pump].daily_cap_liters - rt.daily_used_liters)

    def cooldown_remaining(self, pump: str, now: datetime) -> float:
        rt = self.pumps[pump]
        if rt.running or rt.last_stopped_at is None:
            return 0.0
        elapsed = (now - rt.last_stopped_at).total_seconds()
        return max(0.0, self.specs[pump].cooldown_seconds - elapsed)

    def update(self, now: datetime) -> SafetyUpdate:
        """Account for water used since the last call and auto-stop pumps at their limit."""
        result = SafetyUpdate()
        for name, rt in self.pumps.items():
            spec = self.specs[name]
            if not rt.running:
                self._roll_day(rt, now)
                continue
            assert rt.accounted_until is not None and rt.deadline is not None
            end = min(now, rt.deadline)
            dt = max(0.0, (end - rt.accounted_until).total_seconds())
            if self.local_day(end) != rt.day:
                self._roll_day(rt, end)
            liters = spec.flow_liters_per_minute * dt / 60.0
            rt.daily_used_liters = min(spec.daily_cap_liters, rt.daily_used_liters + liters)
            rt.accounted_until = end
            result.run_seconds[name] = dt
            result.liters[name] = liters
            if now >= rt.deadline:
                self._stop(rt, rt.deadline, rt.deadline_reason)
                result.auto_stopped.append((name, rt.deadline_reason))
        return result

    def check_start(
        self,
        pump: str,
        now: datetime,
        device_online: bool,
        reservoir_level: float | None,
    ) -> SafetyDecision:
        spec = self.specs[pump]
        rt = self.pumps[pump]
        if not device_online:
            return SafetyDecision(False, "device_offline", "الجهاز غير متصل، لا يمكن تشغيل المضخات حتى يعود الاتصال.")
        if rt.running:
            return SafetyDecision(True, "already_running", f"{spec.name_ar} تعمل بالفعل.")
        cooldown = self.cooldown_remaining(pump, now)
        if cooldown > 0:
            return SafetyDecision(
                False,
                "cooldown_active",
                f"{spec.name_ar} في فترة التبريد، يمكن التشغيل بعد {_fmt_duration_ar(cooldown)}.",
                retry_after_seconds=int(cooldown) + 1,
            )
        if self.remaining_liters(pump, now) <= _MIN_REMAINING_LITERS:
            return SafetyDecision(
                False,
                "daily_cap_reached",
                f"تم بلوغ الحد اليومي لـ{spec.name_ar} ({spec.daily_cap_liters:g} لتر). يُعاد ضبط الحد في منتصف الليل.",
            )
        if spec.name == "water" and reservoir_level is not None and reservoir_level < RESERVOIR_MIN_LEVEL:
            return SafetyDecision(
                False,
                "reservoir_low",
                f"مستوى الخزان منخفض ({reservoir_level:.0f}%). تم منع التشغيل لحماية المضخة من العمل على الجاف.",
            )
        return SafetyDecision(True, "ok", f"تم تشغيل {spec.name_ar}.")

    def start(self, pump: str, now: datetime, actor: str) -> None:
        """Start a pump. Callers must call check_start() first."""
        spec = self.specs[pump]
        rt = self.pumps[pump]
        if rt.running:
            return
        self._roll_day(rt, now)
        remaining = self.remaining_liters(pump, now)
        cap_seconds = remaining / spec.flow_liters_per_minute * 60.0
        if cap_seconds < spec.max_run_seconds:
            run_seconds, reason = cap_seconds, "daily_cap"
        else:
            run_seconds, reason = float(spec.max_run_seconds), "max_runtime"
        rt.running = True
        rt.started_at = now
        rt.accounted_until = now
        rt.deadline = now + timedelta(seconds=run_seconds)
        rt.deadline_reason = reason
        rt.started_by = actor

    def stop(self, pump: str, now: datetime, reason: str) -> bool:
        rt = self.pumps[pump]
        if not rt.running:
            return False
        self.update(now)
        if rt.running:
            self._stop(rt, now, reason)
        return True

    def stop_all(self, now: datetime, reason: str) -> list[str]:
        return [name for name in self.pumps if self.stop(name, now, reason)]

    @staticmethod
    def _stop(rt: PumpRuntime, at: datetime, reason: str) -> None:
        rt.running = False
        rt.last_stopped_at = at
        rt.last_stop_reason = reason
        rt.started_at = None
        rt.deadline = None
        rt.accounted_until = None
        rt.started_by = None

    def is_running(self, pump: str) -> bool:
        return self.pumps[pump].running

    def run_elapsed(self, pump: str, now: datetime) -> float:
        rt = self.pumps[pump]
        if not rt.running or rt.started_at is None:
            return 0.0
        return max(0.0, (now - rt.started_at).total_seconds())

    def remaining_run_seconds(self, pump: str, now: datetime) -> float:
        rt = self.pumps[pump]
        if not rt.running or rt.deadline is None:
            return 0.0
        return max(0.0, (rt.deadline - now).total_seconds())

    def status(self, pump: str, now: datetime) -> dict:
        spec = self.specs[pump]
        rt = self.pumps[pump]
        self._roll_day(rt, now)
        return {
            "pump": pump,
            "running": rt.running,
            "started_at": rt.started_at,
            "run_seconds": int(self.run_elapsed(pump, now)),
            "remaining_seconds": int(round(self.remaining_run_seconds(pump, now))),
            "max_run_seconds": spec.max_run_seconds,
            "cooldown_seconds": spec.cooldown_seconds,
            "cooldown_remaining_seconds": int(round(self.cooldown_remaining(pump, now))),
            "daily_used_liters": round(rt.daily_used_liters, 2),
            "daily_cap_liters": spec.daily_cap_liters,
            "flow_liters_per_minute": spec.flow_liters_per_minute,
            "last_stop_reason": rt.last_stop_reason,
            "flow_estimated": spec.flow_estimated,
        }


# ---------------------------------------------------------------- AI rule engine

RAIN_POSTPONE_PROBABILITY = config.RAIN_BLOCK_PROBABILITY
CRITICAL_MOISTURE_MARGIN = config.CRITICAL_MOISTURE_MARGIN
HOT_TEMPERATURE = 38.0
HOT_MOISTURE_BOOST = 5.0
NUTRIENT_DEFICIT_RATIO = 0.8

_NUTRIENT_NAMES_AR = {"nitrogen": "النيتروجين", "phosphorus": "الفسفور", "potassium": "البوتاسيوم"}


@dataclass(frozen=True)
class IrrigationDecision:
    water: bool | None  # True = start, False = stop, None = leave as is
    fertilizer: bool | None
    code: str
    text_ar: str


def nutrient_deficits(reading: dict, plant: PlantProfile) -> list[str]:
    needs = {"nitrogen": plant.nitrogen, "phosphorus": plant.phosphorus, "potassium": plant.potassium}
    return [name for name, need in needs.items() if reading[name] < need * NUTRIENT_DEFICIT_RATIO]


def decide_irrigation(
    reading: dict | None,
    plant: PlantProfile,
    weather: dict | None,
    water_running: bool,
    fertilizer_running: bool,
    device_online: bool,
) -> IrrigationDecision:
    """Pure function: decide what the pumps should do for the active plant."""
    if reading is None or not device_online:
        return IrrigationDecision(False, False, "device_offline", "الجهاز غير متصل، تم إيقاف الري التلقائي مؤقتاً.")

    moisture = float(reading["moisture"])
    rain = None
    temperature = None
    if weather and weather.get("available"):
        rain = weather.get("rain_probability")
        temperature = weather.get("temperature")

    moisture_min = plant.moisture_min
    hot = temperature is not None and temperature >= HOT_TEMPERATURE
    if hot:
        moisture_min += HOT_MOISTURE_BOOST

    if water_running:
        if moisture >= plant.moisture_target:
            return IrrigationDecision(
                False, None, "target_reached",
                f"تم الوصول إلى الرطوبة المستهدفة ({moisture:.0f}%)، تم إيقاف الري.",
            )
        return IrrigationDecision(
            None, None, "irrigating",
            f"جاري الري حتى تصل الرطوبة إلى {plant.moisture_target:.0f}% (الحالية {moisture:.0f}%).",
        )

    if moisture < moisture_min:
        critical = moisture < plant.moisture_min - CRITICAL_MOISTURE_MARGIN
        if rain is not None and rain >= RAIN_POSTPONE_PROBABILITY and not critical:
            return IrrigationDecision(
                None, False, "rain_postponed",
                f"تم تأجيل الري بسبب احتمال مطر {rain}%.",
            )
        if critical and rain is not None and rain >= RAIN_POSTPONE_PROBABILITY:
            text = f"الرطوبة حرجة ({moisture:.0f}%) رغم احتمال مطر {rain}%، تم بدء الري."
        elif hot:
            text = f"درجة الحرارة مرتفعة ({temperature:.0f}°)، الرطوبة {moisture:.0f}%، تم بدء الري مبكراً."
        else:
            text = f"رطوبة التربة {moisture:.0f}% أقل من الحد الأدنى {plant.moisture_min:.0f}%، تم بدء الري."
        return IrrigationDecision(True, False, "irrigation_started", text)

    deficits = nutrient_deficits(reading, plant)
    if deficits and not fertilizer_running:
        names = "، ".join(_NUTRIENT_NAMES_AR[d] for d in deficits)
        if rain is not None and rain >= RAIN_POSTPONE_PROBABILITY:
            return IrrigationDecision(
                None, None, "fertilizer_postponed",
                f"نقص في {names}، تم تأجيل التسميد بسبب احتمال مطر {rain}% حتى لا يُغسل السماد.",
            )
        return IrrigationDecision(None, True, "fertilizer_started", f"نقص في {names}، تم تشغيل مضخة السماد.")

    return IrrigationDecision(
        None, None, "moisture_ok",
        f"الرطوبة ضمن المجال المناسب ({moisture:.0f}%)، لا حاجة للري حالياً.",
    )


# ---------------------------------------------------------------- irrigation timing (when to irrigate)
#
# HEURISTICS. Every threshold lives in config.py with a note; none is validated for a particular crop or
# climate. Check them against FAO irrigation guidance and local extension services before relying on them.

SEASONS_AR = {"winter": "الشتاء", "spring": "الربيع", "summer": "الصيف", "autumn": "الخريف"}
_NORTHERN_SEASON = {
    12: "winter", 1: "winter", 2: "winter", 3: "spring", 4: "spring", 5: "spring",
    6: "summer", 7: "summer", 8: "summer", 9: "autumn", 10: "autumn", 11: "autumn",
}
_OPPOSITE_SEASON = {"winter": "summer", "summer": "winter", "spring": "autumn", "autumn": "spring"}


def season_for(day: date, latitude: float) -> str:
    """Meteorological season from the date; the southern hemisphere is six months apart."""
    season = _NORTHERN_SEASON[day.month]
    return _OPPOSITE_SEASON[season] if latitude < 0 else season


@dataclass
class IrrigationAdvice:
    allowed_now: bool
    reason_code: str
    reason_ar: str
    preferred_window: dict | None
    next_window: dict | None
    season: str
    season_ar: str
    estimated: bool
    critical_override: bool  # moisture is critically low and there is no frost: the window may be ignored
    frost_blocked: bool
    factors: dict = field(default_factory=dict)

    def as_dict(self) -> dict:
        return {
            "allowed_now": self.allowed_now,
            "reason_code": self.reason_code,
            "reason_ar": self.reason_ar,
            "preferred_window": self.preferred_window,
            "next_window": self.next_window,
            "season": self.season,
            "season_ar": self.season_ar,
            "estimated": self.estimated,
            "critical_override": self.critical_override,
            "frost_blocked": self.frost_blocked,
            "factors": self.factors,
        }


def _clock_ar(moment: datetime) -> tuple[str, str]:
    hour12 = moment.hour % 12 or 12
    return f"{hour12}:{moment.minute:02d}", "ص" if moment.hour < 12 else "م"


def window_text_ar(window: dict | None) -> str:
    """'5:30 - 7:00 ص' (or '11:00 ص - 1:00 م' when the two ends fall on different sides of noon)."""
    if window is None:
        return ""
    (a, a_sfx), (b, b_sfx) = _clock_ar(window["start"]), _clock_ar(window["end"])
    return f"{a} - {b} {b_sfx}" if a_sfx == b_sfx else f"{a} {a_sfx} - {b} {b_sfx}"


def _window(start: datetime, end: datetime) -> dict:
    return {"start": start, "end": end, "start_local": start.strftime("%H:%M"), "end_local": end.strftime("%H:%M")}


def _hours(value: float) -> timedelta:
    return timedelta(hours=value)


def _sun_for(day: date, tz: timezone, forecast: dict | None, latitude: float, longitude: float) -> tuple[datetime, datetime, bool]:
    """Sunrise and sunset (local) for a day: from the forecast, else computed astronomically, else 06:00/18:00.

    The last value is True when the times are an estimate rather than the provider's.
    """
    if forecast:
        for entry in forecast["daily"]:
            if entry["date"] == day:
                return entry["sunrise"].astimezone(tz), entry["sunset"].astimezone(tz), False
    sun = solar_times(day, latitude, longitude)
    if sun is not None:
        return sun[0].astimezone(tz), sun[1].astimezone(tz), True
    midnight = datetime(day.year, day.month, day.day, tzinfo=tz)
    return midnight + _hours(6), midnight + _hours(18), True


def _main_window(day: date, band: str, sunrise: datetime, tz: timezone) -> dict:
    if band == "hot":
        return _window(sunrise - _hours(config.HOT_WINDOW_HOURS_BEFORE_SUNRISE), sunrise + _hours(config.HOT_WINDOW_HOURS_AFTER_SUNRISE))
    if band == "mild":
        return _window(sunrise - _hours(config.MILD_WINDOW_HOURS_BEFORE_SUNRISE), sunrise + _hours(config.MILD_WINDOW_HOURS_AFTER_SUNRISE))
    midnight = datetime(day.year, day.month, day.day, tzinfo=tz)
    return _window(midnight + _hours(config.COOL_WINDOW_START_HOUR), midnight + _hours(config.COOL_WINDOW_END_HOUR))


def _hours_between(forecast: dict | None, start: datetime, end: datetime) -> list[dict]:
    if not forecast:
        return []
    return [h for h in forecast["hourly"] if start <= h["time"] <= end]


def irrigation_advice(zone: dict, now: datetime, weather: dict | None) -> IrrigationAdvice:
    """Is now a good moment to irrigate this zone, and when is the next good window?

    `zone` keys: latitude, longitude, irrigation_type ("drip", "sprinkler", "surface"), and optionally
    moisture, moisture_min (the plant's minimum) and soil_temperature from the zone's own sensors.
    `weather` is WeatherService.snapshot() or None. Without a forecast the advice is computed from the
    sun's position alone and marked `estimated`.
    """
    latitude, longitude = float(zone["latitude"]), float(zone["longitude"])
    irrigation_type = zone.get("irrigation_type") or "drip"
    moisture, moisture_min = zone.get("moisture"), zone.get("moisture_min")
    sensor_soil = zone.get("soil_temperature")

    forecast = weather.get("forecast") if weather and weather.get("available") else None
    offset = forecast["utc_offset_seconds"] if forecast else estimated_offset_seconds(longitude)
    tz = timezone(timedelta(seconds=offset))
    local_now = now.astimezone(tz)
    today = local_now.date()

    sunrise, sunset, sun_estimated = _sun_for(today, tz, forecast, latitude, longitude)
    estimated = forecast is None or sun_estimated

    # --- daily maximum: the forecast's, else today's hourly peak, else the current reading, else a mild default
    tmax = None
    if forecast:
        day_entry = next((d for d in forecast["daily"] if d["date"] == today), None)
        tmax = day_entry["tmax"] if day_entry else None
        if tmax is None:
            todays = [h["temperature"] for h in forecast["hourly"] if h["time"].astimezone(tz).date() == today and h["temperature"] is not None]
            tmax = max(todays) if todays else None
    if tmax is None:
        current = weather.get("temperature") if weather and weather.get("available") else None
        tmax = current if current is not None else config.DEFAULT_ESTIMATED_MAX_C
        estimated = True

    # --- frost: forecast air temperature in the next hours, or the soil (sensor or forecast)
    ahead = _hours_between(forecast, local_now - _hours(1), local_now + _hours(config.FROST_LOOKAHEAD_HOURS))
    air_temps = [h["temperature"] for h in ahead if h["temperature"] is not None]
    current_temp = weather.get("temperature") if weather and weather.get("available") else None
    if current_temp is not None:
        air_temps.append(current_temp)
    air_min = min(air_temps) if air_temps else None
    soil_candidates = [t for t in (sensor_soil,) if t is not None]
    here = [h for h in (forecast["hourly"] if forecast else []) if h["time"] <= local_now and h["soil_temperature"] is not None]
    if here:
        soil_candidates.append(here[-1]["soil_temperature"])
    soil_min = min(soil_candidates) if soil_candidates else None
    frost = (air_min is not None and air_min <= config.FROST_AIR_TEMP_C) or (
        soil_min is not None and soil_min <= config.FROST_SOIL_TEMP_C
    )

    # --- rain and wind in the next hours
    rain_values = [h["rain_probability"] for h in _hours_between(forecast, local_now - _hours(1), local_now + _hours(config.RAIN_LOOKAHEAD_HOURS)) if h["rain_probability"] is not None]
    if weather and weather.get("available") and weather.get("rain_probability") is not None:
        rain_values.append(weather["rain_probability"])  # includes the demo rain override
    rain = max(rain_values) if rain_values else None
    wind_values = [h["wind_speed"] for h in _hours_between(forecast, local_now - _hours(1), local_now + _hours(config.WIND_LOOKAHEAD_HOURS)) if h["wind_speed"] is not None]
    if not wind_values and weather and weather.get("available") and weather.get("wind_speed") is not None:
        wind_values.append(weather["wind_speed"])
    wind = max(wind_values) if wind_values else None
    wind_matters = irrigation_type == "sprinkler"

    # --- the preferred window
    band = "hot" if tmax >= config.HOT_DAY_MAX_C else ("cool" if tmax < config.COOL_DAY_MAX_C else "mild")
    window_today = _main_window(today, band, sunrise, tz)
    next_window = None
    if local_now < window_today["start"]:
        next_window = window_today
    else:
        tomorrow = today + timedelta(days=1)
        tomorrow_sunrise = _sun_for(tomorrow, tz, forecast, latitude, longitude)[0]
        next_window = _main_window(tomorrow, band, tomorrow_sunrise, tz)
    in_window = window_today["start"] <= local_now < window_today["end"]
    below_minimum = moisture is not None and moisture_min is not None and moisture < moisture_min
    evening = _window(sunset, sunset + _hours(config.HOT_EVENING_HOURS_AFTER_SUNSET))
    in_evening = band == "hot" and evening["start"] <= local_now < evening["end"]
    critical = (
        moisture is not None and moisture_min is not None and moisture < moisture_min - config.CRITICAL_MOISTURE_MARGIN
    )

    season = season_for(today, latitude)
    factors = {
        "daily_max_c": round(tmax, 1),
        "day_band": band,
        "air_min_next_hours_c": None if air_min is None else round(air_min, 1),
        "soil_temperature_c": None if soil_min is None else round(soil_min, 1),
        "rain_probability": rain,
        "wind_kmh": None if wind is None else round(wind, 1),
        "wind_applies": wind_matters,
        "moisture": moisture,
        "moisture_min": moisture_min,
        "irrigation_type": irrigation_type,
        "sunrise_local": sunrise.strftime("%H:%M"),
        "sunset_local": sunset.strftime("%H:%M"),
        "utc_offset_minutes": offset // 60,
        "local_time": local_now.strftime("%H:%M"),
        "forecast_stale": bool(weather and weather.get("stale") and forecast),
        "latitude": latitude,
        "longitude": longitude,
    }

    def build(allowed: bool, code: str, text: str, *, frost_blocked: bool = False) -> IrrigationAdvice:
        return IrrigationAdvice(
            allowed_now=allowed, reason_code=code, reason_ar=text,
            preferred_window=window_today, next_window=None if frost_blocked else next_window,
            season=season, season_ar=SEASONS_AR[season], estimated=estimated,
            critical_override=critical and not frost, frost_blocked=frost_blocked, factors=factors,
        )

    if frost:
        what = (
            f"حرارة الهواء المتوقعة {air_min:.0f}°" if air_min is not None and air_min <= config.FROST_AIR_TEMP_C
            else f"حرارة التربة {soil_min:.0f}°"
        )
        return build(False, "frost_block", f"خطر تجمّد ({what})، الري ممنوع حتى تزول البرودة.", frost_blocked=True)
    if rain is not None and rain >= config.RAIN_BLOCK_PROBABILITY:
        return build(False, "rain_postponed", f"احتمال مطر {rain}% خلال الساعات القادمة، تم تأجيل الري.")
    if wind_matters and wind is not None and wind > config.WIND_BLOCK_KMH:
        return build(False, "wind_postponed", f"الرياح قوية ({wind:.0f} كم/س) وتبعثر رذاذ الرشاشات، تم تأجيل الري.")

    if in_window:
        reasons = {
            "hot": f"الجو حار ({tmax:.0f}°)، وقت مناسب للري قبل الشروق وبعده بقليل.",
            "mild": "وقت مناسب للري في الصباح الباكر قبل ارتفاع الحرارة.",
            "cool": f"الجو بارد ({tmax:.0f}°)، منتصف النهار أنسب وقت حتى لا يبقى الماء على النبات ليلاً.",
        }
        return build(True, "in_window", reasons[band])
    if in_evening and below_minimum:
        return build(True, "evening_fallback", "الرطوبة أقل من الحد الأدنى، يُسمح بالري المسائي بعد الغروب.")
    after = next_window if next_window is not None else window_today
    outside = {
        "hot": f"الجو حار ({tmax:.0f}°)، الري الآن يضيع بالتبخر. الأنسب {window_text_ar(after)}.",
        "mild": f"ليس الوقت المناسب، الأنسب {window_text_ar(after)}.",
        "cool": f"الجو بارد ({tmax:.0f}°)، الأنسب منتصف النهار {window_text_ar(after)} حتى لا يبقى الماء على النبات ليلاً.",
    }
    return build(False, "outside_window", outside[band])


# ---------------------------------------------------------------- anomaly rules

LEAK_CHECK_SECONDS = 90
MIN_MOISTURE_RISE = 1.0
MIN_RESERVOIR_DROP = 0.3
LOW_BATTERY_LEVEL = 20.0


@dataclass(frozen=True)
class AlertSignal:
    type: str
    severity: str
    message_ar: str


@dataclass
class RunBaseline:
    moisture: float | None
    reservoir: float | None
    checked: bool = False


def check_water_flow(
    baseline: RunBaseline,
    run_elapsed: float,
    moisture: float | None,
    reservoir: float | None,
) -> AlertSignal | None:
    """Detect a pump that runs without raising soil moisture: a leak or a failed pump."""
    if baseline.checked or run_elapsed < LEAK_CHECK_SECONDS:
        return None
    baseline.checked = True
    if moisture is None or baseline.moisture is None:
        return None
    if moisture - baseline.moisture >= MIN_MOISTURE_RISE:
        return None
    elapsed = int(run_elapsed)
    if reservoir is not None and baseline.reservoir is not None:
        if baseline.reservoir - reservoir >= MIN_RESERVOIR_DROP:
            return AlertSignal(
                "pipe_leak", "critical",
                f"اشتباه بتسرب في الأنابيب: الماء يُسحب من الخزان منذ {elapsed} ثانية دون ارتفاع رطوبة التربة. تم إيقاف المضخة.",
            )
        return AlertSignal(
            "pump_failure", "critical",
            f"عطل محتمل في مضخة المياه: لا يوجد تدفق ماء منذ {elapsed} ثانية رغم التشغيل. تم إيقاف المضخة.",
        )
    return AlertSignal(
        "pipe_leak", "critical",
        f"المضخة تعمل منذ {elapsed} ثانية دون تغير في رطوبة التربة (تسرب أو عطل في المضخة). تم إيقاف المضخة.",
    )


def check_sensor_offline(last_seen: datetime | None, now: datetime, offline_seconds: int) -> AlertSignal | None:
    if last_seen is None:
        return None
    silent = (now - last_seen).total_seconds()
    if silent <= offline_seconds:
        return None
    minutes = max(1, int(silent // 60))
    return AlertSignal("sensor_offline", "warning", f"الحساس لا يرسل بيانات منذ {minutes} دقيقة.")


def check_battery(battery: float | None) -> AlertSignal | None:
    if battery is None or battery >= LOW_BATTERY_LEVEL:
        return None
    return AlertSignal("low_battery", "warning", f"بطارية الجهاز منخفضة ({battery:.0f}%). يرجى الشحن أو الاستبدال.")


def out_of_range_signal(fields: Iterable[str]) -> AlertSignal:
    names = "، ".join(sorted(set(fields))) or "unknown"
    return AlertSignal(
        "sensor_out_of_range", "warning",
        f"قراءة خارج المدى الفيزيائي من الحساس وتم رفضها ({names}). تحقق من توصيل الحساس.",
    )
