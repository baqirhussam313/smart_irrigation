"""Pydantic request/response schemas. Every inbound payload is strictly validated."""

from __future__ import annotations

from datetime import datetime
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, StrictBool

PumpName = Literal["water", "fertilizer"]
AlertType = Literal["pipe_leak", "pump_failure", "sensor_offline", "low_battery", "sensor_out_of_range"]
AlertSeverity = Literal["info", "warning", "critical"]
StatsRange = Literal["daily", "weekly"]
Scenario = Literal["none", "leak", "pump_failure", "offline", "out_of_range", "low_battery", "rain", "random"]

# Physical limits of the sensors used in the project (capacitive moisture + RS485 NPK probe).
MOISTURE_MIN, MOISTURE_MAX = 0.0, 100.0
NPK_MIN, NPK_MAX = 0.0, 1999.0  # mg/kg, the measuring range of common soil NPK probes
SOIL_TEMP_MIN, SOIL_TEMP_MAX = -20.0, 70.0


class StrictModel(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False, str_strip_whitespace=True)


# ---------------------------------------------------------------- inbound


class SensorReadingIn(StrictModel):
    device_id: str = Field(min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_\-]+$")
    moisture: float = Field(ge=MOISTURE_MIN, le=MOISTURE_MAX, description="Soil moisture %")
    nitrogen: float = Field(ge=NPK_MIN, le=NPK_MAX, description="mg/kg")
    phosphorus: float = Field(ge=NPK_MIN, le=NPK_MAX, description="mg/kg")
    potassium: float = Field(ge=NPK_MIN, le=NPK_MAX, description="mg/kg")
    soil_temperature: float | None = Field(default=None, ge=SOIL_TEMP_MIN, le=SOIL_TEMP_MAX)
    reservoir_level: float | None = Field(default=None, ge=0, le=100, description="Tank level %")
    battery: float | None = Field(default=None, ge=0, le=100, description="Battery %")
    wifi_rssi: int | None = Field(default=None, ge=-120, le=0, description="dBm")


class ModeRequest(StrictModel):
    auto: StrictBool


class PumpRequest(StrictModel):
    pump: PumpName
    on: StrictBool


class ActivePlantRequest(StrictModel):
    plant_id: str = Field(min_length=1, max_length=32, pattern=r"^[a-z0-9_]+$")


class ConfirmRequest(StrictModel):
    confirm: StrictBool


class WeatherSettingsRequest(StrictModel):
    enabled: StrictBool


class ScenarioRequest(StrictModel):
    scenario: Scenario


# ---------------------------------------------------------------- outbound


class SensorReading(BaseModel):
    device_id: str
    moisture: float
    nitrogen: float
    phosphorus: float
    potassium: float
    soil_temperature: float | None = None
    reservoir_level: float | None = None
    battery: float | None = None
    wifi_rssi: int | None = None
    timestamp: datetime


class PumpStatus(BaseModel):
    pump: PumpName
    running: bool
    started_at: datetime | None
    run_seconds: int
    remaining_seconds: int
    max_run_seconds: int
    cooldown_seconds: int
    cooldown_remaining_seconds: int
    daily_used_liters: float
    daily_cap_liters: float
    flow_liters_per_minute: float
    last_stop_reason: str | None


class AiDecision(BaseModel):
    text: str
    code: str
    at: datetime | None


class DeviceStatus(BaseModel):
    device_id: str | None
    online: bool
    last_seen: datetime | None
    wifi_rssi: int | None
    battery: float | None
    reservoir_level: float | None
    rebooting: bool


class StatusResponse(BaseModel):
    mode: Literal["mock", "real"]
    auto_mode: bool
    weather_sync: bool
    active_plant_id: str
    device: DeviceStatus
    pumps: dict[str, PumpStatus]
    water_saved_liters: float
    baseline_daily_liters: float
    ai_decision: AiDecision
    active_alerts: int
    scenario: str | None
    server_time: datetime


class Plant(BaseModel):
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
    active: bool


class StatsPoint(BaseModel):
    label: str
    start_date: str
    end_date: str
    water_liters: float
    fertilizer_liters: float
    baseline_liters: float


class FertilizerSummary(BaseModel):
    liters: float
    nitrogen_g: float
    phosphorus_g: float
    potassium_g: float


class SoilSummary(BaseModel):
    avg_moisture: float | None
    avg_nitrogen: float | None
    avg_phosphorus: float | None
    avg_potassium: float | None
    score: int | None
    label_ar: str


class StatsResponse(BaseModel):
    range: StatsRange
    unit: Literal["L"] = "L"
    points: list[StatsPoint]
    total_water_liters: float
    baseline_liters: float
    water_saved_liters: float
    fertilizer: FertilizerSummary
    soil: SoilSummary
    active_plant_id: str
    generated_at: datetime


class WeatherInfo(BaseModel):
    available: bool
    temperature: float | None
    humidity: float | None
    wind_speed: float | None
    weather_code: int | None
    condition_ar: str
    rain_probability: int | None
    source: str
    stale: bool
    fetched_at: datetime | None
    ai_decision: str


class Alert(BaseModel):
    id: str
    type: AlertType
    severity: AlertSeverity
    message_ar: str
    created_at: datetime
    updated_at: datetime
    active: bool
    acknowledged: bool
    resolved_at: datetime | None


class ScanResult(BaseModel):
    diagnosis_id: str
    label: str
    label_ar: str
    confidence: float
    severity: Literal["none", "low", "medium", "high"]
    healthy: bool
    recommendations_ar: list[str]
    plant_id: str | None
    model: str
    is_mock: bool
    analyzed_at: datetime


class CommandResult(BaseModel):
    ok: bool
    message_ar: str
    status: StatusResponse


class DeviceCommands(BaseModel):
    water: bool
    fertilizer: bool
    water_remaining_seconds: int
    fertilizer_remaining_seconds: int
    reboot: bool
    sync: bool
    server_time: datetime


class IngestResult(BaseModel):
    accepted: bool
    commands: DeviceCommands


class HealthResponse(BaseModel):
    status: Literal["ok"]
    mode: Literal["mock", "real"]
    time: datetime
