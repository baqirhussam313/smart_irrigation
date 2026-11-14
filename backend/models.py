"""Pydantic request/response schemas. Every inbound payload is strictly validated."""

from __future__ import annotations

from datetime import datetime
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, StrictBool, StrictFloat, model_validator

PumpName = Literal["water", "fertilizer"]
AlertType = Literal[
    "pipe_leak", "pump_failure", "sensor_offline", "low_battery", "sensor_out_of_range",
    "device_offline", "sensor_silent", "low_battery_voltage",
]
AlertSeverity = Literal["info", "warning", "critical"]
StatsRange = Literal["daily", "weekly"]
WeatherScenario = Literal["mild", "hot_summer", "freezing_winter", "cool_day", "rain", "windy"]
Scenario = Literal["none", "leak", "pump_failure", "offline", "out_of_range", "low_battery", "rain", "random"]
IrrigationType = Literal["drip", "sprinkler", "surface"]
SensorKind = Literal["moisture", "npk", "temperature", "water_level"]
# "generic" = the original kind of device (polls GET /api/device/commands). "relay_esp32" = an ESP32 with ONE relay that
# switches one pump and polls GET /api/device/pump-command instead (docs/ESP32_CONTRACT.md).
DeviceType = Literal["generic", "relay_esp32"]

# Physical limits of the sensors used in the project (capacitive moisture + RS485 NPK probe).
MOISTURE_MIN, MOISTURE_MAX = 0.0, 100.0
NPK_MIN, NPK_MAX = 0.0, 1999.0  # mg/kg, the measuring range of common soil NPK probes
SOIL_TEMP_MIN, SOIL_TEMP_MAX = -20.0, 70.0
AI_KC_NOTE = "اقتراح من الذكاء الاصطناعي، غير موثّق"  # kc_source_note written when an approved AI Kc is applied
KC_MIN, KC_MAX = 0.05, 1.5  # crop coefficient range (FAO-56 tables stay inside it)
MAX_AREA_M2 = 1_000_000.0


class StrictModel(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False, str_strip_whitespace=True)


# ---------------------------------------------------------------- inbound: device


class SensorReadingIn(StrictModel):
    # The device is identified by its token, never by this field (kept for older firmware).
    device_id: str | None = Field(default=None, min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_\-]+$")
    sensor_id: int | None = Field(default=None, ge=1, description="Defaults to the device's first sensor")
    moisture: float = Field(ge=MOISTURE_MIN, le=MOISTURE_MAX, description="Soil moisture %")
    nitrogen: float = Field(ge=NPK_MIN, le=NPK_MAX, description="mg/kg")
    phosphorus: float = Field(ge=NPK_MIN, le=NPK_MAX, description="mg/kg")
    potassium: float = Field(ge=NPK_MIN, le=NPK_MAX, description="mg/kg")
    soil_temperature: float | None = Field(default=None, ge=SOIL_TEMP_MIN, le=SOIL_TEMP_MAX)
    reservoir_level: float | None = Field(default=None, ge=0, le=100, description="Tank level %")
    battery: float | None = Field(default=None, ge=0, le=100, description="Battery %")
    battery_v: StrictFloat | None = Field(default=None, ge=0, le=30, description="Battery voltage (V)")
    wifi_rssi: int | None = Field(default=None, ge=-120, le=0, description="dBm")


# ---------------------------------------------------------------- inbound: app


class ModeRequest(StrictModel):
    auto: StrictBool
    zone_id: int | None = Field(default=None, ge=1)


class PumpRequest(StrictModel):
    pump: PumpName
    on: StrictBool
    zone_id: int | None = Field(default=None, ge=1)
    pump_id: int | None = Field(default=None, ge=1, description="Required when the zone has several pumps of one kind")


class ActivePlantRequest(StrictModel):
    plant_id: str = Field(min_length=1, max_length=32, pattern=r"^[a-z0-9_]+$")
    zone_id: int | None = Field(default=None, ge=1)


class ConfirmRequest(StrictModel):
    confirm: StrictBool


class RebootRequest(StrictModel):
    confirm: StrictBool
    device_id: str | None = Field(default=None, min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_\-]+$")


class WeatherSettingsRequest(StrictModel):
    enabled: StrictBool


class LocationUpdate(StrictModel):
    latitude: float = Field(ge=-90, le=90)
    longitude: float = Field(ge=-180, le=180)
    name: str | None = Field(default=None, min_length=1, max_length=80)


class WeatherScenarioRequest(StrictModel):
    scenario: WeatherScenario


class ScenarioRequest(StrictModel):
    scenario: Scenario
    zone_id: int | None = Field(default=None, ge=1)


class DeviceCreate(StrictModel):
    name: str = Field(min_length=1, max_length=80)
    simulated: bool | None = Field(default=None, description="Mock mode only; defaults to true there")
    device_type: DeviceType = Field(default="generic", description="relay_esp32 for a board that switches one pump through a relay")


class DeviceUpdate(StrictModel):
    name: str = Field(min_length=1, max_length=80)


class PairingCodeRequest(StrictModel):
    name: str = Field(min_length=1, max_length=80)
    device_type: DeviceType = "generic"


class PairRequest(StrictModel):
    """Sent by the device. The code is exactly six digits; the hardware id (MAC, chip id) is optional."""

    code: str = Field(pattern=r"^[0-9]{6}$")
    hardware_id: str | None = Field(default=None, min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_\-:.]+$")


class SensorCreate(StrictModel):
    device_id: str = Field(min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_\-]+$")
    name: str = Field(min_length=1, max_length=80)
    kind: SensorKind = "moisture"
    zone_id: int | None = Field(default=None, ge=1)


class SensorUpdate(StrictModel):
    name: str | None = Field(default=None, min_length=1, max_length=80)
    kind: SensorKind | None = None


class PumpCreate(StrictModel):
    device_id: str = Field(min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_\-]+$")
    kind: PumpName
    name: str | None = Field(default=None, min_length=1, max_length=80)
    flow_lpm: float | None = Field(default=None, gt=0, le=1000, description="Measured flow in litres/minute")
    zone_id: int | None = Field(default=None, ge=1)


class PumpUpdate(StrictModel):
    name: str | None = Field(default=None, min_length=1, max_length=80)
    flow_lpm: float | None = Field(default=None, gt=0, le=1000)
    zone_id: int | None = Field(default=None, ge=1)


class ZoneCreate(StrictModel):
    name: str = Field(min_length=1, max_length=80)
    plant_id: str | None = Field(default=None, min_length=1, max_length=32, pattern=r"^[a-z0-9_]+$")
    sensor_ids: list[int] = Field(default_factory=list, max_length=50)
    pump_ids: list[int] = Field(default_factory=list, max_length=50)
    area_m2: float = Field(default=0.0, ge=0, le=MAX_AREA_M2)
    irrigation_type: IrrigationType = "drip"
    irrigation_efficiency: float | None = Field(default=None, ge=0.2, le=1.0, description="Defaults from irrigation_type")
    baseline_daily_liters: float = Field(default=240.0, ge=0, le=MAX_AREA_M2)
    latitude: float | None = Field(default=None, ge=-90, le=90, description="Optional override of the global location")
    longitude: float | None = Field(default=None, ge=-180, le=180)
    location_name: str | None = Field(default=None, min_length=1, max_length=80)
    notifications_enabled: StrictBool = True

    @model_validator(mode="after")
    def _both_coordinates(self) -> "ZoneCreate":
        if (self.latitude is None) != (self.longitude is None):
            raise ValueError("latitude and longitude must be given together")
        return self


class ZoneUpdate(StrictModel):
    name: str | None = Field(default=None, min_length=1, max_length=80)
    plant_id: str | None = Field(default=None, min_length=1, max_length=32, pattern=r"^[a-z0-9_]+$")
    sensor_ids: list[int] | None = Field(default=None, max_length=50)
    pump_ids: list[int] | None = Field(default=None, max_length=50)
    area_m2: float | None = Field(default=None, ge=0, le=MAX_AREA_M2)
    irrigation_type: IrrigationType | None = None
    irrigation_efficiency: float | None = Field(default=None, ge=0.2, le=1.0)
    baseline_daily_liters: float | None = Field(default=None, ge=0, le=MAX_AREA_M2)
    latitude: float | None = Field(default=None, ge=-90, le=90, description="null (with longitude) removes the override")
    longitude: float | None = Field(default=None, ge=-180, le=180)
    location_name: str | None = Field(default=None, min_length=1, max_length=80)
    notifications_enabled: StrictBool | None = None

    @model_validator(mode="after")
    def _both_coordinates(self) -> "ZoneUpdate":
        given = self.model_fields_set
        if ("latitude" in given) != ("longitude" in given) or (self.latitude is None) != (self.longitude is None):
            raise ValueError("latitude and longitude must be given together")
        return self


# ---------------------------------------------------------------- land boundary (display and estimation only)

LandType = Literal["farmland", "garden", "other"]


class BoundaryPoint(BaseModel):
    latitude: float
    longitude: float


class BoundaryPointIn(StrictModel):
    """Range checks happen in geo.py so the user gets a clear Arabic message instead of a generic validation error."""

    latitude: float
    longitude: float


class BoundaryPreviewRequest(StrictModel):
    points: list[BoundaryPointIn] = Field(max_length=200)
    zone_id: int | None = Field(default=None, ge=1, description="The zone being edited; excluded from the overlap check")
    plant_id: str | None = Field(default=None, min_length=1, max_length=32, pattern=r"^[a-z0-9_]+$")
    irrigation_type: IrrigationType | None = None


class BoundarySaveRequest(StrictModel):
    points: list[BoundaryPointIn] = Field(max_length=200)
    land_type: LandType
    accepted_area_m2: float = Field(gt=0, description="The area the user saw and confirmed; it must match the server's")
    use_center_as_system_location: StrictBool = Field(
        default=False, description="Only true when the user confirmed 'use the centre as the system location'"
    )


class PlaceSearchRequest(StrictModel):
    query: str = Field(min_length=2, max_length=100)


# ---------------------------------------------------------------- field map (display only)

MapMoistureState = Literal["dry", "ok", "wet", "unknown"]
_FRACTION = dict(ge=0, le=1)


class ZoneLayout(StrictModel):
    """A zone's rectangle in fractions (0..1) of the map. The server also refuses overlaps."""

    x: float = Field(**_FRACTION)
    y: float = Field(**_FRACTION)
    width: float = Field(ge=0.05, le=1)
    height: float = Field(ge=0.05, le=1)

    @model_validator(mode="after")
    def _inside(self) -> "ZoneLayout":
        if self.x + self.width > 1 + 1e-9 or self.y + self.height > 1 + 1e-9:
            raise ValueError("the rectangle must stay inside the map (x + width and y + height at most 1)")
        return self


class MapPosition(StrictModel):
    """A sensor's or pump's place inside its zone's rectangle, as fractions (0..1) of that rectangle."""

    x: float = Field(**_FRACTION)
    y: float = Field(**_FRACTION)


class ZoneLayoutItem(ZoneLayout):
    zone_id: int = Field(ge=1)


class SensorPositionItem(MapPosition):
    sensor_id: int = Field(ge=1)


class PumpPositionItem(MapPosition):
    pump_id: int = Field(ge=1)


class MapLayoutBatch(StrictModel):
    """Everything the edit mode saves, applied all together or not at all."""

    zones: list[ZoneLayoutItem] = Field(default_factory=list, max_length=50)
    sensors: list[SensorPositionItem] = Field(default_factory=list, max_length=200)
    pumps: list[PumpPositionItem] = Field(default_factory=list, max_length=200)


class MapLayoutView(BaseModel):
    x: float
    y: float
    width: float
    height: float


class MapAlert(BaseModel):
    id: str
    type: AlertType
    severity: AlertSeverity
    message_ar: str


class MapSensor(BaseModel):
    sensor_id: int
    name: str
    kind: SensorKind
    online: bool
    x: float
    y: float
    geo: BoundaryPoint | None = None  # real position, only when its zone has a boundary and the point is inside it


class MapPump(BaseModel):
    pump_id: int
    name: str
    kind: PumpName
    running: bool
    x: float
    y: float
    geo: BoundaryPoint | None = None


class MapEmergencyStop(BaseModel):
    """The emergency-stop button: when it was last pressed, and whether it still holds (no pump ran since)."""

    active: bool
    at: datetime | None


class MapZone(BaseModel):
    zone_id: int
    name: str
    plant_id: str | None
    plant_name_ar: str | None
    layout: MapLayoutView | None
    moisture: float | None
    moisture_state: MapMoistureState
    moisture_min: float | None
    moisture_target: float | None
    auto_mode: bool
    active_alerts: int
    alerts: list[MapAlert]
    critical_alert: bool
    emergency_stop: MapEmergencyStop
    sensors: list[MapSensor]
    pumps: list[MapPump]
    # The land boundary on the real map, when the zone has one (the 2D layout above is unaffected).
    boundary: list[BoundaryPoint] | None = None
    land_type: LandType | None = None
    center_latitude: float | None = None
    center_longitude: float | None = None


class MapResponse(BaseModel):
    zones: list[MapZone]
    critical_alert: bool
    emergency_stop: MapEmergencyStop
    generated_at: datetime


class SensorPositionResult(BaseModel):
    sensor_id: int
    zone_id: int
    x: float
    y: float


class PumpPositionResult(BaseModel):
    pump_id: int
    zone_id: int
    x: float
    y: float


class MapBatchResult(BaseModel):
    ok: bool
    zones: int
    sensors: int
    pumps: int


class PlantCreate(StrictModel):
    """Create a plant from a template and/or explicit values. Kc is always required."""

    name_ar: str = Field(min_length=1, max_length=80)
    name_en: str = Field(default="", max_length=80)
    scientific_name: str = Field(default="", max_length=120)
    kc: float = Field(ge=KC_MIN, le=KC_MAX, description="Crop coefficient (required)")
    kc_source_note: str | None = Field(default=None, max_length=300, description="Where the Kc value comes from")
    template_id: str | None = Field(default=None, min_length=1, max_length=32, pattern=r"^[a-z0-9_]+$")
    description_ar: str | None = Field(default=None, max_length=500)
    moisture_min: float | None = Field(default=None, ge=0, le=100)
    moisture_target: float | None = Field(default=None, ge=0, le=100)
    nitrogen: float | None = Field(default=None, ge=NPK_MIN, le=NPK_MAX)
    phosphorus: float | None = Field(default=None, ge=NPK_MIN, le=NPK_MAX)
    potassium: float | None = Field(default=None, ge=NPK_MIN, le=NPK_MAX)

    @model_validator(mode="after")
    def _values_or_template(self) -> "PlantCreate":
        if self.template_id is None:
            missing = [
                name
                for name in ("moisture_min", "moisture_target", "nitrogen", "phosphorus", "potassium")
                if getattr(self, name) is None
            ]
            if missing:
                raise ValueError(f"choose a template_id or provide: {', '.join(missing)}")
        if (
            self.moisture_min is not None
            and self.moisture_target is not None
            and self.moisture_min >= self.moisture_target
        ):
            raise ValueError("moisture_min must be lower than moisture_target")
        return self


class PlantUpdate(StrictModel):
    kc: float | None = Field(default=None, ge=KC_MIN, le=KC_MAX)
    kc_source_note: str | None = Field(default=None, max_length=300)
    name_ar: str | None = Field(default=None, min_length=1, max_length=80)
    moisture_min: float | None = Field(default=None, ge=0, le=100)
    moisture_target: float | None = Field(default=None, ge=0, le=100)
    nitrogen: float | None = Field(default=None, ge=NPK_MIN, le=NPK_MAX)
    phosphorus: float | None = Field(default=None, ge=NPK_MIN, le=NPK_MAX)
    potassium: float | None = Field(default=None, ge=NPK_MIN, le=NPK_MAX)


# ---------------------------------------------------------------- outbound


class SensorReading(BaseModel):
    device_id: str
    zone_id: int | None = None
    sensor_ids: list[int] = []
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
    pump_id: int | None = None
    name: str | None = None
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
    flow_lpm: float | None = None
    flow_estimated: bool = False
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
    zone_id: int | None = None
    zone_name: str | None = None
    auto_mode: bool
    weather_sync: bool
    active_plant_id: str | None
    device: DeviceStatus
    pumps: dict[str, PumpStatus]
    pump_list: list[PumpStatus] = []
    water_saved_liters: float
    water_saved_note_ar: str = ""
    saving_excluded_reason_ar: str | None = None
    water_saved_range: StatsRange = "weekly"
    volumes_estimated: bool = False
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
    kc: float | None = None
    kc_source_note: str | None = None
    kc_ai_unverified: bool = False  # True when the Kc came from an approved AI suggestion nobody verified
    template_id: str | None = None
    moisture_min: float
    moisture_target: float
    nitrogen: float
    phosphorus: float
    potassium: float
    description_ar: str
    active: bool


class PlantTemplate(BaseModel):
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
    template: Literal[True] = True
    instantiated: bool
    active: bool = False


class StatsPoint(BaseModel):
    label: str
    start_date: str
    end_date: str
    water_liters: float
    fertilizer_liters: float
    baseline_liters: float
    estimated: bool = False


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
    zone_id: int | None = None
    unit: Literal["L"] = "L"
    points: list[StatsPoint]
    total_water_liters: float
    baseline_liters: float
    water_saved_liters: float
    water_saved_note_ar: str = ""
    saving_days: int = 0
    saving_excluded_reason_ar: str | None = None
    volumes_estimated: bool = False
    estimated_note_ar: str | None = None
    fertilizer: FertilizerSummary
    soil: SoilSummary
    active_plant_id: str | None
    generated_at: datetime


class ZoneSummaryItem(BaseModel):
    zone_id: int
    name: str
    plant_id: str | None
    water_liters: float
    fertilizer_liters: float
    nitrogen_g: float
    phosphorus_g: float
    potassium_g: float
    baseline_liters: float
    water_saved_liters: float
    volumes_estimated: bool
    saving_excluded_reason_ar: str | None = None


class SummaryResponse(BaseModel):
    range: StatsRange
    zones: list[ZoneSummaryItem]
    total_water_liters: float
    total_fertilizer_liters: float
    total_baseline_liters: float = 0.0
    total_water_saved_liters: float
    water_saved_note_ar: str = ""
    volumes_estimated: bool
    estimated_note_ar: str | None = None
    generated_at: datetime


OperationKind = Literal["pump", "mode", "decision", "alert"]


class OperationEvent(BaseModel):
    """One line of the operations log. Never an IP address, a key, a token or a coordinate."""

    ts: datetime
    zone_id: int | None = None
    zone_name: str | None = None
    kind: OperationKind
    action: str
    result: str
    actor: Literal["user", "system", "ai", "device"]
    message_ar: str


class OperationsResponse(BaseModel):
    events: list[OperationEvent]
    count: int
    generated_at: datetime


class StopRequest(StrictModel):
    zone_id: int | None = Field(default=None, ge=1, description="Stop only this zone's pumps; omit to stop all")


class WeatherInfo(BaseModel):
    available: bool
    temperature: float | None
    humidity: float | None
    wind_speed: float | None
    weather_code: int | None
    condition_ar: str
    rain_probability: int | None
    et0_mm: float | None = None
    source: str
    stale: bool
    fetched_at: datetime | None
    ai_decision: str


class WaterWarning(BaseModel):
    code: str
    message_ar: str


class WaterNeed(BaseModel):
    zone_id: int
    zone_name: str
    plant_id: str | None
    area_m2: float
    et0_mm: float | None
    kc: float | None
    kc_source_note: str | None
    irrigation_efficiency: float
    irrigation_type: str
    daily_liters: float | None
    formula: str = "daily_liters = area_m2 * ET0 * Kc / irrigation_efficiency"
    warnings: list[WaterWarning]
    generated_at: datetime


class Alert(BaseModel):
    id: str
    zone_id: int | None = None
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


class DeviceInfo(BaseModel):
    device_id: str
    name: str
    simulated: bool
    device_type: DeviceType = "generic"
    paired: bool = True
    pairing_expires_at: datetime | None = None
    online: bool
    last_seen: datetime | None
    created_at: datetime
    sensor_ids: list[int]
    pump_ids: list[int]


class DeviceCreated(DeviceInfo):
    token: str = Field(description="Shown once. Store it on the device; the server keeps only a hash.")


class PairingCode(DeviceInfo):
    code: str = Field(description="Six digits, shown once. The server keeps only a hash.")
    expires_in_seconds: int


class PairResult(BaseModel):
    device_id: str
    name: str
    token: str = Field(description="Shown once. Store it on the device; the server keeps only a hash.")
    server_time: datetime


class SensorInfo(BaseModel):
    sensor_id: int
    device_id: str
    zone_id: int | None
    name: str
    kind: SensorKind = "moisture"
    last_seen: datetime | None


class PumpInfo(BaseModel):
    pump_id: int
    device_id: str
    zone_id: int | None
    kind: PumpName
    name: str
    flow_lpm: float | None
    flow_estimated: bool
    running: bool


class ZoneInfo(BaseModel):
    zone_id: int
    name: str
    plant_id: str | None
    sensor_ids: list[int]
    pump_ids: list[int]
    area_m2: float
    irrigation_type: str
    irrigation_efficiency: float
    baseline_daily_liters: float
    auto_mode: bool
    created_at: datetime
    latitude: float | None = None
    longitude: float | None = None
    location_name: str | None = None
    notifications_enabled: StrictBool = True
    # The land boundary drawn on the real map (display and estimation only). All null for zones without one.
    boundary: list["BoundaryPoint"] | None = None
    land_type: LandType | None = None
    boundary_area_m2: float | None = None
    center_latitude: float | None = None
    center_longitude: float | None = None


class LocationInfo(BaseModel):
    latitude: float
    longitude: float
    name: str | None
    is_default: bool


class AdviceWindow(BaseModel):
    start: datetime
    end: datetime
    start_local: str
    end_local: str


class IrrigationAdviceInfo(BaseModel):
    zone_id: int
    allowed_now: bool
    reason_code: str
    reason_ar: str
    preferred_window: AdviceWindow | None
    next_window: AdviceWindow | None
    season: str
    season_ar: str
    estimated: bool
    critical_override: bool
    frost_blocked: bool
    weather_available: bool
    weather_message_ar: str | None = None
    factors: dict
    generated_at: datetime


class PumpCommand(BaseModel):
    pump_id: int
    kind: PumpName
    on: bool
    remaining_seconds: int


class DeviceCommands(BaseModel):
    water: bool
    fertilizer: bool
    water_remaining_seconds: int
    fertilizer_remaining_seconds: int
    pumps: list[PumpCommand] = []
    reboot: bool
    sync: bool
    server_time: datetime


class PumpCommandAckIn(StrictModel):
    """The board confirms a command. `failed` means it could not (or would not) carry the command out."""

    command_id: str = Field(min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_\-]+$")
    state: Literal["applied", "failed"]
    detail: str | None = Field(default=None, min_length=1, max_length=32, pattern=r"^[a-z0-9_]+$")


class PumpCommandOut(BaseModel):
    """The one command a relay board should be following right now (GET /api/device/pump-command)."""

    command_id: str | None = Field(description="Null while the device has no pump registered")
    action: Literal["on", "off"]
    duration_sec: int = Field(description="How long an `on` command was granted in total (0 for `off`)")
    remaining_sec: int = Field(description="What is left of an `on` command right now; the board runs at most this long")
    pump_id: int | None
    acked: bool = Field(description="The server already holds the board's confirmation of this command")
    reason: str | None = Field(default=None, description="Why an `off` was issued (emergency_stop, max_runtime, ...)")
    server_time: datetime


class PumpCommandAckOut(BaseModel):
    ok: bool
    command_id: str
    acked: bool
    pump_stopped: bool = Field(description="True when a `failed` confirmation made the server stop the pump")


class IngestResult(BaseModel):
    accepted: bool
    sensor_id: int
    commands: DeviceCommands


class HealthResponse(BaseModel):
    status: Literal["ok"]
    mode: Literal["mock", "real"]
    time: datetime


class ZoneOverview(BaseModel):
    zone: ZoneInfo
    status: StatusResponse
    reading: SensorReading | None = None
    summary: ZoneSummaryItem
    advice: IrrigationAdviceInfo | None = None


class OverviewResponse(BaseModel):
    """One call for the home page. `status` and `sensors` are the main zone's (the first zone)."""

    range: StatsRange
    status: StatusResponse | None = None
    sensors: SensorReading | None = None
    weather: WeatherInfo | None = None
    alerts: list[Alert]
    zones: list[ZoneOverview]
    total_water_saved_liters: float
    water_saved_note_ar: str = ""
    volumes_estimated: bool
    estimated_note_ar: str | None = None
    generated_at: datetime


# ---------------------------------------------------------------- AI advisor (text and pending suggestions only)


class SuggestedValues(BaseModel):
    kc: float | None = None
    moisture_min: float | None = None
    moisture_target: float | None = None
    nitrogen: float | None = None
    phosphorus: float | None = None
    potassium: float | None = None


class PlantAdviceInfo(BaseModel):
    id: str | None = None  # None for a template fallback, which is never stored
    plant_id: str | None = None
    status: Literal["pending", "approved", "rejected", "superseded", "fallback"]
    summary_ar: str
    watering_notes_ar: str
    fertilizer_notes_ar: str
    warning_signs_ar: str
    suggested: SuggestedValues | None = None
    confidence: Literal["low", "medium", "high"] | None = None
    kc_note_ar: str | None = None  # shown next to a suggested Kc
    source: Literal["ai", "template"]
    disclaimer_ar: str
    created_at: datetime


class PlantSuggestRequest(StrictModel):
    name_ar: str = Field(min_length=1, max_length=80)
    name_en: str = Field(default="", max_length=80)
    scientific_name: str = Field(default="", max_length=120)


class AdviceDecision(BaseModel):
    advice: PlantAdviceInfo
    plant: Plant | None = None
    applied: list[str] = []
    skipped: list[str] = []


class AiStatus(BaseModel):
    enabled: bool
    message_ar: str | None = None


class AiExplanation(BaseModel):
    zone_id: int
    text_ar: str
    source: Literal["ai", "template"]
    cached: bool
    disclaimer_ar: str
    generated_at: datetime


class AiReportSummary(BaseModel):
    range: StatsRange
    text_ar: str
    source: Literal["ai", "template"]
    generated_at: datetime


# ---------------------------------------------------------------- land boundary: responses


class BoundaryCenter(BaseModel):
    latitude: float
    longitude: float


class BoundaryNumbers(BaseModel):
    area_m2: float
    daily_liters: float | None
    warnings: list[WaterWarning]


class LocationSuggestion(BaseModel):
    """The boundary's centre offered as the system location. Nothing changes until the user confirms it."""

    latitude: float
    longitude: float
    current_latitude: float
    current_longitude: float
    current_name: str | None
    distance_km: float
    differs: bool


class BoundaryPreview(BaseModel):
    area_m2: float
    perimeter_m: float
    vertices: int
    center: BoundaryCenter
    current: BoundaryNumbers | None
    projected: BoundaryNumbers
    location_suggestion: LocationSuggestion
    estimate_note_ar: str


class PlaceResult(BaseModel):
    name: str
    latitude: float
    longitude: float


class PlaceSearchResponse(BaseModel):
    results: list[PlaceResult]
    attribution: str = "© OpenStreetMap contributors"


class GeoPositionItem(StrictModel):
    latitude: float
    longitude: float


class SensorGeoItem(GeoPositionItem):
    sensor_id: int = Field(ge=1)


class PumpGeoItem(GeoPositionItem):
    pump_id: int = Field(ge=1)


class GeoLayoutBatch(StrictModel):
    """Real positions of sensors and pumps, applied all together or not at all."""

    sensors: list[SensorGeoItem] = Field(default_factory=list, max_length=200)
    pumps: list[PumpGeoItem] = Field(default_factory=list, max_length=200)


class GeoLayoutResult(BaseModel):
    ok: bool = True
    sensors: int
    pumps: int


# ---------------------------------------------------------------- irrigation elements (advisory estimates only)

ElementKind = Literal["sprinkler", "drip_line"]


class ElementCreate(StrictModel):
    """Ranges are checked in irrigation_elements.py so every refusal has a clear Arabic message."""

    kind: ElementKind
    center: GeoPositionItem | None = None
    radius_m: StrictFloat | None = None
    flow_lpm: StrictFloat | None = None
    points: list[GeoPositionItem] | None = Field(default=None, max_length=200)
    spacing_cm: StrictFloat | None = None
    emitter_lph: StrictFloat | None = None
    wet_width_m: StrictFloat | None = None


class ElementUpdate(StrictModel):
    center: GeoPositionItem | None = None
    radius_m: StrictFloat | None = None
    flow_lpm: StrictFloat | None = None
    points: list[GeoPositionItem] | None = Field(default=None, max_length=200)
    spacing_cm: StrictFloat | None = None
    emitter_lph: StrictFloat | None = None
    wet_width_m: StrictFloat | None = None


class ElementView(BaseModel):
    id: int
    zone_id: int
    kind: ElementKind
    number: int  # 1.. within its kind, in the order they were added
    outside_boundary: bool  # no longer inside the zone's current boundary: left out of every figure
    center: BoundaryPoint | None = None
    radius_m: float | None = None
    flow_lpm: float | None = None
    coverage_area_m2: float | None = None
    rate_mm_per_h: float | None = None
    points: list[BoundaryPoint] | None = None
    spacing_cm: float | None = None
    emitter_lph: float | None = None
    wet_width_m: float | None = None
    length_m: float | None = None
    emitters: int | None = None
    line_flow_lph: float | None = None
    wetted_area_m2: float | None = None


class PlanCoverage(BaseModel):
    percent: float | None
    cell_size_m: float | None
    cells_inside: int
    gaps: list[list[float]]  # [south, west, north, east] in degrees
    note_ar: str


class IrrigationPlan(BaseModel):
    zone_id: int
    zone_name: str
    label_ar: str
    has_boundary: bool
    elements: list[ElementView]
    sprinkler_count: int
    drip_line_count: int
    total_flow_lpm: float
    daily_liters: float | None
    estimated_minutes: float | None
    max_run_minutes: float | None
    needs_multiple_sessions: bool
    sessions: int | None
    session_note_ar: str | None
    pump_flow_lpm: float | None
    pump_flow_note_ar: str | None
    coverage: PlanCoverage | None
    warnings: list[str]


# ---------------------------------------------------------------- moisture heat map (display only)


class HeatmapSensor(BaseModel):
    sensor_id: int
    name: str
    moisture: float
    read_at: datetime


class HeatmapExcluded(BaseModel):
    sensor_id: int
    name: str
    reason: Literal["no_position", "outside_boundary", "no_reading", "stale", "invalid_value"]
    reason_ar: str


class HeatmapThresholds(BaseModel):
    """The same state limits as the map colours: dry below `moisture_min`, wet above `wet_above`, good between."""

    moisture_min: float
    moisture_target: float
    wet_above: float
    plant_name_ar: str


class HeatmapGrid(BaseModel):
    """Cells run south to north, west to east, each `cell_size_m` square; `null` is outside the land."""

    south: float
    west: float
    north: float
    east: float
    nx: int
    ny: int
    cell_size_m: float
    cells_total: int
    cells_inside: int
    values: list[list[float | None]]
    far: list[list[int]]  # 1 = farther than `far_distance_m` from every sensor: a guess
    min_value: float | None
    max_value: float | None


class MoistureHeatmap(BaseModel):
    zone_id: int
    label_ar: str
    method_ar: str
    available: bool
    message_ar: str | None
    sensors_used: int
    sensors: list[HeatmapSensor]
    excluded_count: int
    excluded: list[HeatmapExcluded]
    last_reading_at: datetime | None
    last_reading_seconds_ago: int | None
    freshness_seconds: int
    far_distance_m: float
    thresholds: HeatmapThresholds | None
    grid: HeatmapGrid | None
    generated_at: datetime
