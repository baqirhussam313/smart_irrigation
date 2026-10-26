"""Weather from Open-Meteo (free, no API key), cached for WEATHER_CACHE_MINUTES.

The mobile app never calls the weather provider; it only calls GET /api/weather.
"""

from __future__ import annotations

import asyncio
import logging
from datetime import datetime
from typing import Awaitable, Callable

import httpx

from config import Settings

logger = logging.getLogger("smart_irrigation.weather")

OPEN_METEO_URL = "https://api.open-meteo.com/v1/forecast"
FETCH_TIMEOUT_SECONDS = 6.0
RAIN_LOOKAHEAD_HOURS = 6

Fetcher = Callable[[], Awaitable[dict]]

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


def parse_open_meteo(payload: dict) -> dict:
    current = payload.get("current") or {}
    hourly = payload.get("hourly") or {}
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
    }


class WeatherService:
    def __init__(self, settings: Settings, clock: Callable[[], datetime], fetcher: Fetcher | None = None) -> None:
        self.settings = settings
        self.clock = clock
        self._fetcher = fetcher or (self._fetch_mock if settings.weather_source == "mock" else self._fetch_open_meteo)
        self._cache: dict | None = None
        self._fetched_at: datetime | None = None
        self._lock = asyncio.Lock()
        self.rain_override: int | None = None

    async def _fetch_open_meteo(self) -> dict:
        params = {
            "latitude": self.settings.latitude,
            "longitude": self.settings.longitude,
            "current": "temperature_2m,relative_humidity_2m,weather_code,wind_speed_10m",
            "hourly": "precipitation_probability",
            "daily": "et0_fao_evapotranspiration",
            "forecast_hours": RAIN_LOOKAHEAD_HOURS,
            "timezone": "auto",
        }
        async with httpx.AsyncClient(timeout=FETCH_TIMEOUT_SECONDS) as client:
            response = await client.get(OPEN_METEO_URL, params=params)
            response.raise_for_status()
            return parse_open_meteo(response.json())

    async def _fetch_mock(self) -> dict:
        return {
            "available": True,
            "temperature": 31.0,
            "humidity": 28.0,
            "wind_speed": 9.5,
            "weather_code": 1,
            "condition_ar": condition_ar(1),
            "rain_probability": 10,
            "et0_mm": 6.0,
        }

    def _is_fresh(self, now: datetime) -> bool:
        return (
            self._cache is not None
            and self._fetched_at is not None
            and (now - self._fetched_at).total_seconds() < self.settings.weather_cache_seconds
        )

    async def refresh(self, force: bool = False) -> None:
        async with self._lock:
            now = self.clock()
            if not force and self._is_fresh(now):
                return
            try:
                data = await self._fetcher()
            except (httpx.HTTPError, ValueError, KeyError, TypeError) as exc:
                logger.warning("weather fetch failed: %s", type(exc).__name__)
                return
            self._cache = data
            self._fetched_at = now

    def snapshot(self) -> dict:
        """Last known weather (never blocks). Applies the demo rain override if set."""
        now = self.clock()
        if self._cache is None:
            data = {
                "available": False,
                "temperature": None,
                "humidity": None,
                "wind_speed": None,
                "weather_code": None,
                "condition_ar": condition_ar(None),
                "rain_probability": None,
                "et0_mm": None,
            }
            source, stale = "unavailable", True
        else:
            data = dict(self._cache)
            source = self.settings.weather_source
            stale = not self._is_fresh(now)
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
        data["fetched_at"] = self._fetched_at
        return data
