"""Runtime configuration loaded from environment variables / backend/.env."""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal

from dotenv import load_dotenv

BASE_DIR = Path(__file__).resolve().parent

DeviceMode = Literal["mock", "real"]
WeatherSource = Literal["open-meteo", "mock"]

ANOMALY_SCENARIOS = (
    "none",
    "leak",
    "pump_failure",
    "offline",
    "out_of_range",
    "low_battery",
    "rain",
    "random",
)

# ---------------------------------------------------------------- irrigation timing heuristics
# Every value below is a HEURISTIC chosen from common irrigation guidance (early-morning watering in hot
# weather, no watering when frozen, no watering into rain or strong wind). None of them has been validated
# for a specific crop or climate: check them against FAO irrigation papers and local extension guidance
# before relying on them. Temperatures are degrees C, wind is km/h (Open-Meteo's default unit).
FROST_AIR_TEMP_C = 2.0  # forecast air temperature at or below this blocks irrigation
FROST_SOIL_TEMP_C = 2.0  # soil temperature at or below this blocks irrigation
FROST_LOOKAHEAD_HOURS = 6
RAIN_BLOCK_PROBABILITY = 60  # percent, within the lookahead below
RAIN_LOOKAHEAD_HOURS = 6
WIND_BLOCK_KMH = 16.0  # sprinkler zones only (about 10 mph); drip zones ignore wind
WIND_LOOKAHEAD_HOURS = 2
HOT_DAY_MAX_C = 30.0  # daily maximum at or above this: hot-day window
COOL_DAY_MAX_C = 15.0  # daily maximum below this: cool-day window
HOT_WINDOW_HOURS_BEFORE_SUNRISE = 2.0
HOT_WINDOW_HOURS_AFTER_SUNRISE = 1.0
HOT_EVENING_HOURS_AFTER_SUNSET = 2.0  # evening fallback, only when moisture is below the plant minimum
MILD_WINDOW_HOURS_BEFORE_SUNRISE = 1.0
MILD_WINDOW_HOURS_AFTER_SUNRISE = 3.0
COOL_WINDOW_START_HOUR = 10  # local time
COOL_WINDOW_END_HOUR = 14
CRITICAL_MOISTURE_MARGIN = 10.0  # points below the plant minimum that override the window (never frost)
DEFAULT_ESTIMATED_MAX_C = 25.0  # assumed daily maximum when no weather exists at all (mild window)
WEATHER_RETRY_SECONDS = 60  # after a failed fetch, wait this long before asking the provider again
WEATHER_LOG_INTERVAL_SECONDS = 60  # a weather failure is logged at most this often

# Gemini: one attempt may take this long (the hard deadline of a call). The app waits longer than this on AI routes.
GEMINI_TIMEOUT_SECONDS = 20.0
# Leaf scan: a result whose confidence is below this is refused, never shown as a diagnosis (a threshold to tune
# against real photos; 0.6 is a cautious starting value, not a validated one).
LEAF_MIN_CONFIDENCE = 0.6

# Field map colour: a zone is "wet" when its moisture is more than this many points above the plant's target.
# A display heuristic only (dry = below the plant's minimum); it never feeds an irrigation decision.
MAP_WET_MARGIN = 10.0

# The emergency stop is a one-shot command; these `meta` keys remember WHEN it was last pressed (for everything / for
# one zone) so the field map can show it. Recording the time changes no pump limit and no safety rule.
EMERGENCY_ALL_META_KEY = "emergency_stop_all_at"


def emergency_zone_meta_key(zone_id: int) -> str:
    return f"emergency_stop_zone_{zone_id}_at"


_PLACEHOLDER_SECRETS = {"", "change-me", "changeme", "your-api-key", "your-device-token"}
MIN_SECRET_LENGTH = 24


class ConfigError(RuntimeError):
    """Raised when the configuration is missing or unsafe."""


def _env_bool(name: str, default: bool) -> bool:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    value = raw.strip().lower()
    if value in {"1", "true", "yes", "on"}:
        return True
    if value in {"0", "false", "no", "off"}:
        return False
    raise ConfigError(f"{name} must be a boolean (true/false)")


def _env_float(name: str, default: float) -> float:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    try:
        return float(raw)
    except ValueError as exc:
        raise ConfigError(f"{name} must be a number") from exc


def _env_int(name: str, default: int) -> int:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    try:
        return int(raw)
    except ValueError as exc:
        raise ConfigError(f"{name} must be an integer") from exc


def _clean_optional_key(raw: str | None) -> str:
    """The optional Gemini key: blank or a placeholder means 'not configured'."""
    value = (raw or "").strip()
    return "" if value.lower() in _PLACEHOLDER_SECRETS else value


def _resolve_path(raw: str | None, default: Path) -> Path:
    if raw is None or raw.strip() == "":
        return default
    path = Path(raw.strip())
    return path if path.is_absolute() else BASE_DIR / path


@dataclass(frozen=True)
class Settings:
    api_key: str
    device_token: str
    device_mode: DeviceMode = "mock"
    cors_origins: tuple[str, ...] = ("http://localhost:8080", "http://127.0.0.1:8080")
    rate_limit: str = "60/minute"  # per IP, for requests without a valid API key
    rate_limit_key: str = "300/minute"  # per API key, for requests with a valid key
    pair_rate_limit: str = "10/minute"  # per IP, on POST /api/devices/pair only
    log_file: Path = field(default_factory=lambda: BASE_DIR / "logs" / "control.log")
    db_file: Path = field(default_factory=lambda: BASE_DIR / "data" / "irrigation.db")
    latitude: float = 33.3152
    longitude: float = 44.3661
    weather_source: WeatherSource = "open-meteo"
    weather_cache_seconds: int = 900
    sensor_offline_seconds: int = 120
    simulate_anomaly: str = "none"
    sim_seed: int | None = None
    tick_seconds: float = 2.0
    background_loop: bool = True
    tz_offset_hours: float = 3.0
    enable_docs: bool = False  # secure by default: the schema is public when on
    max_upload_bytes: int = 5 * 1024 * 1024
    # Optional Gemini advisor (text and suggestions only). Empty key = every advisor feature is disabled.
    gemini_api_key: str = field(default="", repr=False)
    gemini_model: str = "gemini-3.5-flash-lite"
    gemini_timeout_seconds: float = GEMINI_TIMEOUT_SECONDS
    # Place search for the boundary editor (Nominatim, one button, never as-you-type). Off = the endpoint answers 503.
    geo_search_enabled: bool = True
    geo_search_url: str = "https://nominatim.openstreetmap.org/search"
    geo_user_agent: str = "smart-irrigation-graduation-project/1.0"
    geo_search_timeout_seconds: float = 8.0
    # Moisture heat map: a cell farther than this from every sensor is shown as "far from any sensor" (a guess).
    heatmap_far_meters: float = 30.0
    # Device alert: a reported battery_v below this raises "low battery voltage". 3.3 V suits one Li-ion cell (an
    # ESP32 board on an 18650); set it for your own battery. Alerts only, no pump reads it.
    low_battery_volts: float = 3.3

    def __post_init__(self) -> None:
        self.validate()

    def validate(self) -> None:
        for label, secret in (("API_KEY", self.api_key), ("DEVICE_TOKEN", self.device_token)):
            if secret.strip().lower() in _PLACEHOLDER_SECRETS:
                raise ConfigError(f"{label} is not set. Run 'python setup_env.py' to generate backend/.env with random secrets.")
            if len(secret) < MIN_SECRET_LENGTH:
                raise ConfigError(f"{label} must be at least {MIN_SECRET_LENGTH} characters long.")
            if not secret.isascii():
                raise ConfigError(f"{label} must contain ASCII characters only.")
        if self.api_key == self.device_token:
            raise ConfigError("API_KEY and DEVICE_TOKEN must be different values.")
        if self.device_mode not in ("mock", "real"):
            raise ConfigError("DEVICE_MODE must be 'mock' or 'real'.")
        if self.weather_source not in ("open-meteo", "mock"):
            raise ConfigError("WEATHER_SOURCE must be 'open-meteo' or 'mock'.")
        if any(origin.strip() == "*" for origin in self.cors_origins):
            raise ConfigError("CORS_ORIGINS must list explicit origins; '*' is not allowed.")
        if self.simulate_anomaly not in ANOMALY_SCENARIOS:
            raise ConfigError(f"SIMULATE_ANOMALY must be one of: {', '.join(ANOMALY_SCENARIOS)}")
        if not -90 <= self.latitude <= 90 or not -180 <= self.longitude <= 180:
            raise ConfigError("LATITUDE/LONGITUDE are out of range.")
        if self.sensor_offline_seconds < 10:
            raise ConfigError("SENSOR_OFFLINE_MINUTES is too small.")
        if self.tick_seconds <= 0:
            raise ConfigError("TICK_SECONDS must be positive.")
        if not 5 <= self.heatmap_far_meters <= 500:
            raise ConfigError("HEATMAP_FAR_METERS must be between 5 and 500.")
        if self.gemini_timeout_seconds <= 0:
            raise ConfigError("GEMINI_TIMEOUT_SECONDS must be positive.")
        if not 0.5 <= self.low_battery_volts <= 30:
            raise ConfigError("LOW_BATTERY_VOLTS must be between 0.5 and 30.")

    @classmethod
    def from_env(cls, env_file: Path | None = None) -> "Settings":
        load_dotenv(env_file or BASE_DIR / ".env", override=False)
        origins_raw = os.getenv("CORS_ORIGINS", "http://localhost:8080,http://127.0.0.1:8080")
        origins = tuple(o.strip() for o in origins_raw.split(",") if o.strip())
        seed_raw = os.getenv("SIM_SEED", "").strip()
        return cls(
            api_key=os.getenv("API_KEY", "").strip(),
            device_token=os.getenv("DEVICE_TOKEN", "").strip(),
            device_mode=os.getenv("DEVICE_MODE", "mock").strip().lower(),  # type: ignore[arg-type]
            cors_origins=origins,
            rate_limit=os.getenv("RATE_LIMIT", "60/minute").strip(),
            rate_limit_key=os.getenv("RATE_LIMIT_KEY", "300/minute").strip(),
            pair_rate_limit=os.getenv("PAIR_RATE_LIMIT", "10/minute").strip(),
            log_file=_resolve_path(os.getenv("LOG_FILE"), BASE_DIR / "logs" / "control.log"),
            db_file=_resolve_path(os.getenv("DB_FILE"), BASE_DIR / "data" / "irrigation.db"),
            latitude=_env_float("LATITUDE", 33.3152),
            longitude=_env_float("LONGITUDE", 44.3661),
            weather_source=os.getenv("WEATHER_SOURCE", "open-meteo").strip().lower(),  # type: ignore[arg-type]
            weather_cache_seconds=_env_int("WEATHER_CACHE_MINUTES", 15) * 60,
            sensor_offline_seconds=int(_env_float("SENSOR_OFFLINE_MINUTES", 2) * 60),
            simulate_anomaly=os.getenv("SIMULATE_ANOMALY", "none").strip().lower(),
            sim_seed=int(seed_raw) if seed_raw else None,
            tick_seconds=_env_float("TICK_SECONDS", 2.0),
            background_loop=_env_bool("BACKGROUND_LOOP", True),
            tz_offset_hours=_env_float("TZ_OFFSET_HOURS", 3.0),
            enable_docs=_env_bool("ENABLE_DOCS", False),
            gemini_api_key=_clean_optional_key(os.getenv("GEMINI_API_KEY")),
            gemini_model=os.getenv("GEMINI_MODEL", "gemini-3.5-flash-lite").strip() or "gemini-3.5-flash-lite",
            gemini_timeout_seconds=_env_float("GEMINI_TIMEOUT_SECONDS", GEMINI_TIMEOUT_SECONDS),
            heatmap_far_meters=_env_float("HEATMAP_FAR_METERS", 30.0),
            low_battery_volts=_env_float("LOW_BATTERY_VOLTS", 3.3),
            geo_search_enabled=_env_bool("GEO_SEARCH_ENABLED", True),
            geo_user_agent=os.getenv("GEO_USER_AGENT", "smart-irrigation-graduation-project/1.0").strip()
            or "smart-irrigation-graduation-project/1.0",
        )
