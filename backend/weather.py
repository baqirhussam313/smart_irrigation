"""Weather from Open-Meteo (free, no API key), cached for WEATHER_CACHE_MINUTES per location.

The mobile app never calls the weather provider; it only calls the backend. One forecast is kept per
location (the global one plus any zone override). When the provider fails the last cached forecast is
kept and served as stale, and the provider is not asked again for WEATHER_RETRY_SECONDS.
"""

from __future__ import annotations

import asyncio
import logging
import math
from datetime import date, datetime, timedelta, timezone
from typing import Awaitable, Callable

import httpx

from config import (
    RAIN_LOOKAHEAD_HOURS,
    WEATHER_LOG_INTERVAL_SECONDS,
    WEATHER_RETRY_SECONDS,
    Settings,
)

logger = logging.getLogger("smart_irrigation.weather")

OPEN_METEO_URL = "https://api.open-meteo.com/v1/forecast"
FETCH_TIMEOUT_SECONDS = 6.0
FORECAST_DAYS = 3

Location = tuple[float, float]
Fetcher = Callable[[float, float], Awaitable[dict]]

_WMO_AR: dict[int, str] = {
    0: "صافٍ",
    1: "صافٍ غالباً",
    2: "غائم جزئياً",
    3: "غائم",
    45: "ضباب",
    48: "ضباب متجمد",
    51: "رذاذ خفيف",
    53: "رذاذ",
    55: "رذاذ كثيف",
    56: "رذاذ متجمد",
    57: "رذاذ متجمد كثيف",
    61: "مطر خفيف",
    63: "مطر",
    65: "مطر غزير",
    66: "مطر متجمد",
    67: "مطر متجمد غزير",
    71: "ثلج خفيف",
    73: "ثلج",
    75: "ثلج كثيف",
    77: "حبيبات ثلج",
    80: "زخات مطر خفيفة",
    81: "زخات مطر",
    82: "زخات مطر عنيفة",
    85: "زخات ثلج",
    86: "زخات ثلج كثيفة",
    95: "عاصفة رعدية",
    96: "عاصفة رعدية مع برد",
    99: "عاصفة رعدية قوية مع برد",
}


def condition_ar(code: int | None) -> str:
    if code is None:
        return "غير متوفر"
    return _WMO_AR.get(code, "غير معروف")


# ---------------------------------------------------------------- astronomy


def solar_times(day: date, latitude: float, longitude: float) -> tuple[datetime, datetime] | None:
    """Sunrise and sunset (aware UTC) for the local calendar `day`, from latitude and longitude alone.

    NOAA's low-precision solar position formulas, good to a few minutes away from the poles. Returns None
    during polar day or polar night, when the sun does not cross the horizon.
    """
    gamma = 2 * math.pi / 365 * (day.timetuple().tm_yday - 1)
    eq_time = 229.18 * (
        0.000075 + 0.001868 * math.cos(gamma) - 0.032077 * math.sin(gamma)
        - 0.014615 * math.cos(2 * gamma) - 0.040849 * math.sin(2 * gamma)
    )
    declination = (
        0.006918 - 0.399912 * math.cos(gamma) + 0.070257 * math.sin(gamma) - 0.006758 * math.cos(2 * gamma)
        + 0.000907 * math.sin(2 * gamma) - 0.002697 * math.cos(3 * gamma) + 0.00148 * math.sin(3 * gamma)
    )
    lat = math.radians(latitude)
    cos_hour_angle = math.cos(math.radians(90.833)) / (math.cos(lat) * math.cos(declination)) - math.tan(lat) * math.tan(
        declination
    )
    if not -1.0 <= cos_hour_angle <= 1.0:
        return None
    hour_angle = math.degrees(math.acos(cos_hour_angle))
    midnight = datetime(day.year, day.month, day.day, tzinfo=timezone.utc)
    sunrise = midnight + timedelta(minutes=720 - 4 * (longitude + hour_angle) - eq_time)
    sunset = midnight + timedelta(minutes=720 - 4 * (longitude - hour_angle) - eq_time)
    return sunrise, sunset


def estimated_offset_seconds(longitude: float) -> int:
    """Time zone offset guessed from the longitude alone (whole hours). Used only when no forecast exists."""
    return int(round(longitude / 15.0)) * 3600


# ---------------------------------------------------------------- parsing


def _local(text: str, offset_seconds: int) -> datetime:
    """Open-Meteo with timezone=auto returns local wall-clock strings; attach the returned UTC offset."""
    return datetime.fromisoformat(text).replace(tzinfo=timezone(timedelta(seconds=offset_seconds)))


def _forecast(payload: dict) -> dict | None:
    hourly = payload.get("hourly") or {}
    times = hourly.get("time")
    if not times or payload.get("utc_offset_seconds") is None:
        return None
    offset = int(payload["utc_offset_seconds"])

    def column(name: str) -> list:
        values = list(hourly.get(name) or [])
        return values + [None] * (len(times) - len(values))

    temps, rain, wind, soil = (
        column("temperature_2m"), column("precipitation_probability"), column("wind_speed_10m"),
        column("soil_temperature_0cm"),
    )
    hours = [
        {
            "time": _local(t, offset),
            "temperature": temps[i],
            "rain_probability": None if rain[i] is None else int(rain[i]),
            "wind_speed": wind[i],
            "soil_temperature": soil[i],
        }
        for i, t in enumerate(times)
    ]
    daily = payload.get("daily") or {}
    days = []
    for i, day in enumerate(daily.get("time") or []):
        try:
            sunrise = _local(daily["sunrise"][i], offset)
            sunset = _local(daily["sunset"][i], offset)
        except (KeyError, IndexError, TypeError, ValueError):
            continue
        tmax = (daily.get("temperature_2m_max") or [None] * (i + 1))[i]
        days.append({"date": date.fromisoformat(day), "tmax": tmax, "sunrise": sunrise, "sunset": sunset})
    return {"utc_offset_seconds": offset, "hourly": hours, "daily": days}


def parse_open_meteo(payload: dict, now: datetime | None = None) -> dict:
    """Normalise an Open-Meteo response: the legacy flat fields plus a `forecast` with local times."""
    current = payload.get("current") or {}
    hourly = payload.get("hourly") or {}
    forecast = _forecast(payload)
    if forecast is not None and now is not None:
        window_end = now + timedelta(hours=RAIN_LOOKAHEAD_HOURS)
        probabilities = [
            h["rain_probability"] for h in forecast["hourly"]
            if h["rain_probability"] is not None and now - timedelta(hours=1) < h["time"] <= window_end
        ]
    else:
        probabilities = [p for p in (hourly.get("precipitation_probability") or [])[:RAIN_LOOKAHEAD_HOURS] if p is not None]
    code = current.get("weather_code")
    et0_values = (payload.get("daily") or {}).get("et0_fao_evapotranspiration") or []
    et0 = et0_values[0] if et0_values and et0_values[0] is not None else None
    return {
        "available": True,
        "temperature": current.get("temperature_2m"),
        "humidity": current.get("relative_humidity_2m"),
        "wind_speed": current.get("wind_speed_10m"),
        "weather_code": int(code) if code is not None else None,
        "condition_ar": condition_ar(int(code) if code is not None else None),
        "rain_probability": int(max(probabilities)) if probabilities else 0,
        "et0_mm": float(et0) if et0 is not None else None,
        "forecast": forecast,
    }


# ---------------------------------------------------------------- the demo / test forecast

# Daily maximum, minimum, rain probability, wind (km/h), soil temperature, ET0 for the simulated weather.
MOCK_SCENARIOS: dict[str, dict] = {
    "mild": {"tmax": 27.0, "tmin": 16.0, "rain": 10, "wind": 9.5, "soil": 22.0, "et0": 6.0, "code": 1},
    "hot_summer": {"tmax": 41.0, "tmin": 27.0, "rain": 0, "wind": 8.0, "soil": 34.0, "et0": 9.5, "code": 0},
    "freezing_winter": {"tmax": -4.0, "tmin": -12.0, "rain": 20, "wind": 10.0, "soil": -3.0, "et0": 0.2, "code": 71},
    "cool_day": {"tmax": 12.0, "tmin": 6.0, "rain": 10, "wind": 9.0, "soil": 9.0, "et0": 1.5, "code": 3},
    "rain": {"tmax": 22.0, "tmin": 15.0, "rain": 85, "wind": 12.0, "soil": 17.0, "et0": 2.0, "code": 63},
    "windy": {"tmax": 26.0, "tmin": 15.0, "rain": 5, "wind": 32.0, "soil": 21.0, "et0": 7.0, "code": 1},
}


def build_mock_weather(scenario: str, latitude: float, longitude: float, now: datetime) -> dict:
    """A deterministic forecast for `scenario` around `now`, shaped exactly like a parsed Open-Meteo response."""
    profile = MOCK_SCENARIOS.get(scenario, MOCK_SCENARIOS["mild"])
    offset = estimated_offset_seconds(longitude)
    tz = timezone(timedelta(seconds=offset))
    today = now.astimezone(tz).date()
    start = datetime(today.year, today.month, today.day, tzinfo=tz)

    def iso_local(moment: datetime) -> str:
        return moment.astimezone(tz).replace(tzinfo=None).isoformat(timespec="minutes")

    times, temps, rain, wind, soil = [], [], [], [], []
    for hour in range(24 * FORECAST_DAYS):
        moment = start + timedelta(hours=hour)
        # coolest at 05:00, warmest at 15:00
        phase = math.cos((moment.hour - 15) / 24 * 2 * math.pi)
        mid, amp = (profile["tmax"] + profile["tmin"]) / 2, (profile["tmax"] - profile["tmin"]) / 2
        times.append(iso_local(moment))
        temps.append(round(mid + amp * phase, 1))
        rain.append(profile["rain"])
        wind.append(profile["wind"])
        soil.append(profile["soil"])
    sunrises, sunsets, dates = [], [], []
    for index in range(FORECAST_DAYS):
        day = today + timedelta(days=index)
        sun = solar_times(day, latitude, longitude)
        sunrise, sunset = sun if sun else (
            datetime(day.year, day.month, day.day, 6, tzinfo=tz), datetime(day.year, day.month, day.day, 18, tzinfo=tz)
        )
        dates.append(day.isoformat())
        sunrises.append(iso_local(sunrise))
        sunsets.append(iso_local(sunset))
    local_now = now.astimezone(tz)
    hour_index = min(len(temps) - 1, int((local_now - start).total_seconds() // 3600))
    return parse_open_meteo(
        {
            "utc_offset_seconds": offset,
            "current": {
                "temperature_2m": temps[hour_index], "relative_humidity_2m": 28, "weather_code": profile["code"],
                "wind_speed_10m": profile["wind"],
            },
            "hourly": {
                "time": times, "temperature_2m": temps, "precipitation_probability": rain,
                "wind_speed_10m": wind, "soil_temperature_0cm": soil,
            },
            "daily": {
                "time": dates, "sunrise": sunrises, "sunset": sunsets,
                "temperature_2m_max": [profile["tmax"]] * FORECAST_DAYS,
                "et0_fao_evapotranspiration": [profile["et0"]] * FORECAST_DAYS,
            },
        },
        now,
    )


# ---------------------------------------------------------------- the service


def _key(location: Location) -> Location:
    return round(location[0], 2), round(location[1], 2)


class WeatherService:
    def __init__(self, settings: Settings, clock: Callable[[], datetime], fetcher: Fetcher | None = None) -> None:
        self.settings = settings
        self.clock = clock
        self._fetcher = fetcher or (self._fetch_mock if settings.weather_source == "mock" else self._fetch_open_meteo)
        self._cache: dict[Location, dict] = {}
        self._fetched_at: dict[Location, datetime] = {}
        self._retry_at: dict[Location, datetime] = {}
        self._last_failure_log: datetime | None = None
        self._lock = asyncio.Lock()
        self.rain_override: int | None = None
        self.mock_scenario = "mild"
        self.location: Location = (settings.latitude, settings.longitude)  # the global location

    async def _fetch_open_meteo(self, latitude: float, longitude: float) -> dict:
        params = {
            "latitude": latitude,
            "longitude": longitude,
            "current": "temperature_2m,relative_humidity_2m,weather_code,wind_speed_10m",
            "hourly": "temperature_2m,precipitation_probability,wind_speed_10m,soil_temperature_0cm",
            "daily": "et0_fao_evapotranspiration,sunrise,sunset,temperature_2m_max",
            "forecast_days": FORECAST_DAYS,
            "timezone": "auto",
        }
        async with httpx.AsyncClient(timeout=FETCH_TIMEOUT_SECONDS) as client:
            response = await client.get(OPEN_METEO_URL, params=params)
            response.raise_for_status()
            return parse_open_meteo(response.json(), self.clock())

    async def _fetch_mock(self, latitude: float, longitude: float) -> dict:
        return build_mock_weather(self.mock_scenario, latitude, longitude, self.clock())

    def set_mock_scenario(self, scenario: str) -> None:
        """Switch the simulated weather and drop what was cached, so the next read already shows it."""
        self.mock_scenario = scenario
        self._cache.clear()
        self._fetched_at.clear()
        self._retry_at.clear()

    def _is_fresh(self, key: Location, now: datetime) -> bool:
        fetched = self._fetched_at.get(key)
        return key in self._cache and fetched is not None and (now - fetched).total_seconds() < self.settings.weather_cache_seconds

    async def refresh(self, force: bool = False, location: Location | None = None) -> None:
        key = _key(location or self.location)
        async with self._lock:
            now = self.clock()
            if not force and self._is_fresh(key, now):
                return
            if not force and key in self._retry_at and now < self._retry_at[key]:
                return
            try:
                data = await self._fetcher(*(location or self.location))
            except (httpx.HTTPError, ValueError, KeyError, TypeError) as exc:
                self._retry_at[key] = now + timedelta(seconds=WEATHER_RETRY_SECONDS)
                if self._last_failure_log is None or (now - self._last_failure_log).total_seconds() >= WEATHER_LOG_INTERVAL_SECONDS:
                    self._last_failure_log = now
                    logger.warning("weather fetch failed: %s", type(exc).__name__)
                return
            self._cache[key] = data
            self._fetched_at[key] = now
            self._retry_at.pop(key, None)

    def snapshot(self, location: Location | None = None) -> dict:
        """Last known weather for a location (never blocks). Applies the demo rain override if set."""
        now = self.clock()
        key = _key(location or self.location)
        if key not in self._cache:
            data = {
                "available": False,
                "temperature": None,
                "humidity": None,
                "wind_speed": None,
                "weather_code": None,
                "condition_ar": condition_ar(None),
                "rain_probability": None,
                "et0_mm": None,
                "forecast": None,
            }
            source, stale = "unavailable", True
        else:
            data = dict(self._cache[key])
            source = self.settings.weather_source
            stale = not self._is_fresh(key, now)
        if self.rain_override is not None:
            data.update(
                available=True,
                rain_probability=self.rain_override,
                weather_code=data.get("weather_code") if data.get("weather_code") is not None else 3,
            )
            data["condition_ar"] = condition_ar(data["weather_code"])
            if data.get("temperature") is None:
                data["temperature"] = 24.0
            source = f"{source}+demo-rain"
        data["source"] = source
        data["stale"] = stale
        data["fetched_at"] = self._fetched_at.get(key)
        return data
