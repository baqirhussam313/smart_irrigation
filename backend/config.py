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
    enable_docs: bool = True
    max_upload_bytes: int = 5 * 1024 * 1024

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
            enable_docs=_env_bool("ENABLE_DOCS", True),
        )
