"""FastAPI entry point for the Smart Irrigation System backend.

Run:  uvicorn main:app --host 0.0.0.0 --port 8000 --no-server-header
"""

from __future__ import annotations

import asyncio
import logging
import uuid
from contextlib import asynccontextmanager
from datetime import date, datetime, timezone
from typing import Any, Callable

from fastapi import APIRouter, Depends, FastAPI, File, Form, Path, Query, Request, UploadFile
from fastapi.concurrency import run_in_threadpool
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse, Response
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.middleware.base import BaseHTTPMiddleware

from advisor import DISABLED_MESSAGE_AR, Advisor, Transport, VisionTransport
from config import Settings
from controller import CommandOutcome, SystemController
from db import Database
from models import (
    AdviceDecision,
    AiExplanation,
    AiReportSummary,
    AiStatus,
    PlantAdviceInfo,
    PlantSuggestRequest,
    ActivePlantRequest,
    Alert,
    BoundaryPreview,
    ElementCreate,
    ElementUpdate,
    ElementView,
    IrrigationPlan,
    MoistureHeatmap,
    BoundaryPreviewRequest,
    BoundarySaveRequest,
    CommandResult,
    ConfirmRequest,
    GeoLayoutBatch,
    GeoLayoutResult,
    DeviceCommands,
    DeviceCreate,
    DeviceCreated,
    DeviceInfo,
    DeviceUpdate,
    HealthResponse,
    IngestResult,
    IrrigationAdviceInfo,
    LocationInfo,
    LocationUpdate,
    MapBatchResult,
    MapLayoutBatch,
    MapPosition,
    MapResponse,
    ModeRequest,
    OperationKind,
    OperationsResponse,
    OverviewResponse,
    PairingCode,
    PairingCodeRequest,
    PairRequest,
    PairResult,
    Plant,
    PlantCreate,
    PlantTemplate,
    PlaceSearchRequest,
    PlaceSearchResponse,
    PlantUpdate,
    PumpCommandAckIn,
    PumpCommandAckOut,
    PumpCommandOut,
    PumpCreate,
    PumpInfo,
    PumpPositionResult,
    PumpRequest,
    PumpUpdate,
    RebootRequest,
    ScanResult,
    ScenarioRequest,
    SensorCreate,
    SensorInfo,
    SensorPositionResult,
    SensorReading,
    SensorReadingIn,
    SensorUpdate,
    StatsRange,
    StopRequest,
    StatsResponse,
    StatusResponse,
    SummaryResponse,
    WaterNeed,
    WeatherInfo,
    WeatherScenarioRequest,
    WeatherSettingsRequest,
    ZoneCreate,
    ZoneInfo,
    ZoneLayout,
    ZoneUpdate,
)
from boundary import Boundaries, SearchTransport
from irrigation_elements import IrrigationElements
from moisture_heatmap import MoistureHeatmaps
from operations import MAX_LIMIT as MAX_OPERATIONS
from operations import Filters as OperationFilters
from operations import OperationsLog
from fieldmap import FieldMap, Rect
from scanner import ALLOWED_CONTENT_TYPES, GeminiLeafClassifier, LeafDiseaseClassifier, detect_image_type
from security import (
    API_KEY_HEADER,
    DEVICE_TOKEN_HEADER,
    ApiError,
    AuditLogger,
    ApiKeyRateLimiter,
    GuardMiddleware,
    IpRateLimiter,
    JSON_BODY_MAX_BYTES,
    apply_security_headers,
    client_ip,
    find_device_by_token,
    require_api_key,
    require_device_token,
)
from weather import Fetcher, WeatherService

logger = logging.getLogger("smart_irrigation")

MULTIPART_OVERHEAD_BYTES = 256 * 1024
_RANGE_ERROR_TYPES = {"greater_than_equal", "less_than_equal", "greater_than", "less_than", "finite_number"}
ZoneQuery = Query(default=None, ge=1, description="Defaults to the first (main) zone")


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


def _error(status: int, code: str, message: str, **details: Any) -> JSONResponse:
    return JSONResponse(status_code=status, content=ApiError(status, code, message, **details).body())


def create_app(
    settings: Settings | None = None,
    clock: Callable[[], datetime] | None = None,
    weather_fetcher: Fetcher | None = None,
    classifier: LeafDiseaseClassifier | None = None,
    gemini_transport: Transport | None = None,
    gemini_vision_transport: VisionTransport | None = None,
    geo_search_transport: SearchTransport | None = None,
) -> FastAPI:
    settings = settings or Settings.from_env()
    clock = clock or _utcnow
    audit = AuditLogger(settings.log_file)
    db = Database(settings.db_file)
    weather = WeatherService(settings, clock, weather_fetcher)
    controller = SystemController(settings, clock, weather, audit, db)
    advisor = Advisor(settings, db, clock, audit, gemini_transport, gemini_vision_transport)
    field_map = FieldMap(controller, db, audit, clock)  # display-only layout; the controller never imports it
    boundaries = Boundaries(controller, db, audit, settings, geo_search_transport)  # display and estimates only
    elements = IrrigationElements(controller, db, audit)  # advisory estimates only; nothing imports it
    heatmaps = MoistureHeatmaps(controller, db, audit, settings)  # display only; computed on request, never stored
    operations_log = OperationsLog(db, settings.log_file, controller.safety.tz)  # read only
    leaf_classifier: LeafDiseaseClassifier = classifier or GeminiLeafClassifier(advisor.analyze_leaf, settings.gemini_model)
    # The emergency stop must never be refused, not even by the rate limiter.
    exempt = frozenset({"/api/pump/stop-all"})
    limiter = IpRateLimiter(settings.rate_limit, exempt_paths=exempt)
    pair_limiter = IpRateLimiter(settings.pair_rate_limit)  # strict, for POST /api/devices/pair only
    key_limiter = ApiKeyRateLimiter(settings.rate_limit_key, settings.api_key, exempt_paths=exempt)

    async def refresh_weather(force: bool = False) -> None:
        """Keep the forecast of the global location and of every zone with its own location fresh."""
        for place in await run_in_threadpool(controller.weather_locations):
            await weather.refresh(force=force, location=place)

    @asynccontextmanager
    async def lifespan(_: FastAPI):
        task: asyncio.Task | None = None

        async def loop() -> None:
            while True:
                try:
                    await run_in_threadpool(controller.tick)
                    if controller.weather_sync:
                        await refresh_weather()
                except Exception:  # keep the control loop alive no matter what
                    logger.exception("background tick failed")
                await asyncio.sleep(settings.tick_seconds)

        if settings.background_loop:
            task = asyncio.create_task(loop())
        try:
            yield
        finally:
            if task:
                task.cancel()
            audit.close()
            db.close()

    app = FastAPI(
        title="Smart Irrigation System API",
        description="نظام الري الذكي المستدام — واجهة التحكم والمراقبة",
        version="2.0.0",
        docs_url="/docs" if settings.enable_docs else None,
        redoc_url=None,
        openapi_url="/openapi.json" if settings.enable_docs else None,
        lifespan=lifespan,
    )
    app.state.settings = settings
    app.state.controller = controller
    app.state.store = controller.store
    app.state.db = db
    app.state.weather = weather
    app.state.limiter = limiter
    app.state.pair_limiter = pair_limiter
    app.state.key_limiter = key_limiter
    app.state.audit = audit
    app.state.advisor = advisor
    app.state.boundaries = boundaries
    app.state.elements = elements
    app.state.heatmaps = heatmaps

    # ------------------------------------------------------------ middleware

    async def guard(request: Request, call_next):
        length = request.headers.get("content-length")
        if length is not None:
            try:
                too_big = int(length) > settings.max_upload_bytes + MULTIPART_OVERHEAD_BYTES
            except ValueError:
                return _error(400, "bad_request", "ترويسة Content-Length غير صالحة.")
            if too_big:
                response = _error(413, "payload_too_large", "حجم الطلب أكبر من المسموح (5 ميغابايت).")
                apply_security_headers(request.url.path, response.headers)
                return response
        if request.url.path == "/api/devices/pair" and not pair_limiter.allow(request):
            response = _error(429, "rate_limited", "عدد محاولات الاقتران كبير جداً، حاول بعد دقيقة.")
            response.headers["Retry-After"] = "60"
            apply_security_headers(request.url.path, response.headers)
            return response
        # A valid key gets its own bigger budget; no key or a wrong key stays on the strict per-IP budget.
        allowed = key_limiter.allow(request) if key_limiter.has_valid_key(request) else limiter.allow(request)
        if not allowed:
            response = _error(429, "rate_limited", "عدد الطلبات كبير جداً، حاول بعد دقيقة.")
            response.headers["Retry-After"] = "60"
            apply_security_headers(request.url.path, response.headers)
            return response
        response = await call_next(request)
        apply_security_headers(request.url.path, response.headers)
        return response

    app.add_middleware(
        CORSMiddleware,
        allow_origins=list(settings.cors_origins),
        allow_credentials=False,
        allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE"],
        allow_headers=[API_KEY_HEADER, "Content-Type"],
        max_age=600,
    )
    # Added last so it is the outermost layer: headers also land on 429 and CORS responses.
    app.add_middleware(BaseHTTPMiddleware, dispatch=guard)

    def body_limit(path: str) -> int:
        return settings.max_upload_bytes + MULTIPART_OVERHEAD_BYTES if path == "/api/scan" else JSON_BODY_MAX_BYTES

    def unhandled(path: str, exc: Exception) -> ApiError:
        incident = uuid.uuid4().hex[:8]
        logger.error("unhandled error %s on %s: %s", incident, path, type(exc).__name__)
        return ApiError(500, "internal_error", "حدث خطأ داخلي في الخادم.", incident=incident)

    # Outermost of all: counts real body bytes (chunked uploads have no Content-Length) and owns the 500 answer.
    app.add_middleware(
        GuardMiddleware,
        limit_for=body_limit,
        too_large=lambda: ApiError(413, "payload_too_large", "حجم الطلب أكبر من المسموح."),
        on_error=unhandled,
    )

    # ------------------------------------------------------------ error handlers

    @app.exception_handler(ApiError)
    async def api_error_handler(_: Request, exc: ApiError) -> JSONResponse:
        return JSONResponse(status_code=exc.status_code, content=exc.body())

    @app.exception_handler(RequestValidationError)
    async def validation_handler(request: Request, exc: RequestValidationError) -> JSONResponse:
        fields = []
        range_fields = []
        for err in exc.errors():
            loc = [str(part) for part in err.get("loc", ()) if part not in ("body",)]
            fields.append({"field": ".".join(loc), "type": err.get("type"), "message": err.get("msg")})
            if err.get("type") in _RANGE_ERROR_TYPES and loc:
                range_fields.append(loc[-1])
        if request.url.path == "/api/device/readings" and range_fields:
            device = find_device_by_token(controller.store, request.headers.get(DEVICE_TOKEN_HEADER))
            if device is not None:
                await run_in_threadpool(controller.record_out_of_range, device["id"], range_fields)
        return _error(422, "validation_error", "البيانات المرسلة غير صالحة.", fields=fields)

    @app.exception_handler(StarletteHTTPException)
    async def http_error_handler(_: Request, exc: StarletteHTTPException) -> JSONResponse:
        messages = {404: "المسار غير موجود.", 405: "الطريقة غير مسموحة."}
        return _error(exc.status_code, "http_error", messages.get(exc.status_code, "طلب غير صالح."))

    @app.exception_handler(Exception)
    async def unhandled_handler(request: Request, exc: Exception) -> JSONResponse:
        error = unhandled(request.url.path, exc)  # normally unreachable: GuardMiddleware answers first
        return JSONResponse(status_code=error.status_code, content=error.body())

    # ------------------------------------------------------------ helpers

    def tick(_: str = Depends(require_api_key)) -> None:
        controller.tick()

    def result(outcome: CommandOutcome, zone_id: int | None = None) -> CommandResult:
        if not outcome.ok:
            raise ApiError(
                outcome.status, outcome.code, outcome.message_ar, retry_after_seconds=outcome.retry_after_seconds
            )
        return CommandResult(
            ok=True, message_ar=outcome.message_ar, status=StatusResponse(**controller.status(zone_id))
        )

    def require_confirm(body: ConfirmRequest | RebootRequest) -> None:
        if body.confirm is not True:
            raise ApiError(400, "confirmation_required", "هذا الإجراء يتطلب تأكيداً صريحاً (confirm: true).")

    # ------------------------------------------------------------ public

    @app.get("/health", response_model=HealthResponse, tags=["public"])
    def health() -> HealthResponse:
        return HealthResponse(status="ok", mode=settings.device_mode, time=clock())

    # ------------------------------------------------------------ app / admin API

    api = APIRouter(prefix="/api", dependencies=[Depends(tick)], tags=["app"])

    # --- status, control (the legacy routes act on the main zone unless zone_id is given)

    @api.get("/status", response_model=StatusResponse)
    def get_status(zone_id: int | None = ZoneQuery, range: StatsRange = Query("weekly")) -> dict:  # noqa: A002
        return controller.status(zone_id, range)

    @api.get("/sensors/latest", response_model=SensorReading)
    def get_latest(zone_id: int | None = ZoneQuery) -> dict:
        reading = controller.latest_reading(zone_id)
        if reading is None:
            raise ApiError(404, "no_readings", "لا توجد قراءات من الحساسات بعد.")
        return reading

    @api.post("/mode", response_model=CommandResult)
    def set_mode(body: ModeRequest, request: Request) -> CommandResult:
        zone = controller.require_zone(body.zone_id)
        return result(controller.set_auto_mode(zone["id"], body.auto, "admin", client_ip(request)), zone["id"])

    @api.post("/pump/stop-all", response_model=CommandResult)
    def stop_all(request: Request, body: StopRequest | None = None) -> CommandResult:
        zone_id = body.zone_id if body else None
        return result(controller.stop_all("admin", client_ip(request), zone_id), zone_id)

    @api.post("/pump", response_model=CommandResult)
    def pump(body: PumpRequest, request: Request) -> CommandResult:
        zone = controller.require_zone(body.zone_id)
        outcome = controller.command_pump(zone["id"], body.pump, body.pump_id, body.on, "admin", client_ip(request))
        return result(outcome, zone["id"])

    # --- plants

    @api.get("/plants", response_model=list[Plant])
    def plants(zone_id: int | None = ZoneQuery) -> list[dict]:
        return controller.plants_view(zone_id)

    @api.get("/plants/templates", response_model=list[PlantTemplate])
    def plant_templates() -> list[dict]:
        return controller.templates_view()

    @api.post("/plants", response_model=Plant, status_code=201)
    def create_plant(body: PlantCreate, request: Request) -> dict:
        return controller.create_plant(body, "admin", client_ip(request))

    @api.patch("/plants/{plant_id}", response_model=Plant)
    def update_plant(
        body: PlantUpdate, request: Request, plant_id: str = Path(pattern=r"^[a-z0-9_]{1,32}$")
    ) -> dict:
        return controller.update_plant(plant_id, body, "admin", client_ip(request))

    @api.post("/plants/active", response_model=CommandResult)
    def set_active_plant(body: ActivePlantRequest, request: Request) -> CommandResult:
        zone = controller.require_zone(body.zone_id)
        outcome = controller.set_active_plant(zone["id"], body.plant_id, "admin", client_ip(request))
        return result(outcome, zone["id"])

    # --- AI advisor: text and pending suggestions only. Nothing here starts, stops or limits a pump.

    @api.get("/ai/status", response_model=AiStatus)
    def ai_status() -> AiStatus:
        return AiStatus(enabled=advisor.enabled, message_ar=None if advisor.enabled else DISABLED_MESSAGE_AR)

    @api.post("/plants/suggest", response_model=PlantAdviceInfo)
    async def suggest_plant(body: PlantSuggestRequest) -> dict:
        advisor.require_enabled()
        return await run_in_threadpool(advisor.suggest_for_new_plant, body.name_ar, body.name_en, body.scientific_name)

    @api.get("/plants/{plant_id}/advice", response_model=PlantAdviceInfo)
    def latest_plant_advice(plant_id: str = Path(pattern=r"^[a-z0-9_]{1,32}$")) -> dict:
        if not controller.plant_exists(plant_id):
            raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
        advisor.require_enabled()
        advice = advisor.latest_plant_advice(plant_id)
        if advice is None:  # a 404 with a JSON error, never a bare `null` body
            raise ApiError(404, "advice_not_found", "لا توجد نصيحة لهذه النبتة بعد.")
        return advice

    @api.post("/plants/{plant_id}/advice/generate", response_model=PlantAdviceInfo)
    async def generate_plant_advice(plant_id: str = Path(pattern=r"^[a-z0-9_]{1,32}$")) -> dict:
        advisor.require_enabled()
        plant, zones = controller.plant_for_advice(plant_id)
        return await run_in_threadpool(advisor.generate_plant_advice, plant, zones)

    @api.post("/plants/{plant_id}/advice/{advice_id}/approve", response_model=AdviceDecision)
    def approve_plant_advice(
        request: Request,
        plant_id: str = Path(pattern=r"^[a-z0-9_]{1,32}$"),
        advice_id: str = Path(pattern=r"^[a-f0-9]{12}$"),
    ) -> dict:
        plant = next((p for p in controller.plants_view() if p["id"] == plant_id), None)
        if plant is None:
            raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")

        def apply(changes: dict) -> None:
            controller.update_plant(plant_id, PlantUpdate(**changes), "admin", client_ip(request))

        advice, applied, skipped = advisor.approve(plant_id, advice_id, plant, apply)
        fresh = next((p for p in controller.plants_view() if p["id"] == plant_id), None)
        return {"advice": advice, "plant": fresh, "applied": applied, "skipped": skipped}

    @api.post("/plants/{plant_id}/advice/{advice_id}/reject", response_model=AdviceDecision)
    def reject_plant_advice(
        plant_id: str = Path(pattern=r"^[a-z0-9_]{1,32}$"), advice_id: str = Path(pattern=r"^[a-f0-9]{12}$")
    ) -> dict:
        return {"advice": advisor.reject(plant_id, advice_id), "plant": None, "applied": [], "skipped": []}

    @api.get("/zones/{zone_id}/ai-explanation", response_model=AiExplanation)
    async def zone_ai_explanation(zone_id: int = Path(ge=1)) -> dict:
        controller.require_zone(zone_id)
        advisor.require_enabled()
        if controller.weather_sync:
            await weather.refresh(location=controller.zone_location(controller.require_zone(zone_id)))
        return await run_in_threadpool(advisor.explain_zone, zone_id, lambda: controller.decision_context(zone_id))

    @api.get("/summary/ai-text", response_model=AiReportSummary)
    async def summary_ai_text(range: StatsRange = Query("daily")) -> dict:  # noqa: A002
        data = await run_in_threadpool(controller.summary, range)
        return await run_in_threadpool(advisor.report_summary, data)

    # --- statistics, weather, alerts

    @api.get("/stats", response_model=StatsResponse)
    def stats(zone_id: int | None = ZoneQuery, range: StatsRange = Query("daily")) -> dict:  # noqa: A002
        return controller.zone_stats(controller.require_zone(zone_id)["id"], range)

    @api.get("/summary", response_model=SummaryResponse)
    def summary(range: StatsRange = Query("daily")) -> dict:  # noqa: A002
        return controller.summary(range)

    @api.get("/overview", response_model=OverviewResponse)
    async def overview(range: StatsRange = Query("weekly")) -> dict:  # noqa: A002
        if controller.weather_sync:
            await refresh_weather()
        return await run_in_threadpool(controller.overview, range)

    @api.get("/weather", response_model=WeatherInfo)
    async def get_weather(zone_id: int | None = ZoneQuery) -> dict:
        if controller.weather_sync:
            await refresh_weather()
        return await run_in_threadpool(controller.weather_view, zone_id)

    @api.post("/settings/weather", response_model=CommandResult)
    async def weather_settings(body: WeatherSettingsRequest, request: Request) -> CommandResult:
        outcome = await run_in_threadpool(controller.set_weather_sync, body.enabled, "admin", client_ip(request))
        if body.enabled:
            await refresh_weather(force=True)
        return result(outcome)

    @api.get("/settings/location", response_model=LocationInfo)
    def get_location() -> dict:
        return controller.get_location()

    @api.put("/settings/location", response_model=LocationInfo)
    async def put_location(body: LocationUpdate, request: Request) -> dict:
        location = await run_in_threadpool(controller.set_location, body, "admin", client_ip(request))
        await refresh_weather(force=True)
        return location

    @api.post("/mock/weather", response_model=CommandResult)
    async def mock_weather(body: WeatherScenarioRequest, request: Request) -> CommandResult:
        if settings.weather_source != "mock":
            raise ApiError(409, "not_mock_weather", "سيناريوهات الطقس متاحة عندما يكون مصدر الطقس محاكاة فقط.")
        weather.set_mock_scenario(body.scenario)
        audit.log("admin", "set_weather_scenario", "ok", ip=client_ip(request), params={"scenario": body.scenario})
        await refresh_weather(force=True)
        return result(CommandOutcome(True, "ok", f"تم تفعيل سيناريو الطقس: {body.scenario}."))

    @api.get("/alerts", response_model=list[Alert])
    def alerts(zone_id: int | None = Query(default=None, ge=1)) -> list[dict]:
        return controller.list_alerts(zone_id)

    @api.get("/operations", response_model=OperationsResponse)
    def list_operations(
        zone_id: int | None = Query(default=None, ge=1),
        kind: OperationKind | None = Query(default=None),
        since: date | None = Query(default=None),
        until: date | None = Query(default=None),
        limit: int = Query(default=200, ge=1, le=MAX_OPERATIONS),
    ) -> dict:
        if since and until and since > until:
            raise ApiError(422, "invalid_range", "تاريخ البداية بعد تاريخ النهاية.")
        events = operations_log.list(OperationFilters(zone_id=zone_id, kind=kind, since=since, until=until, limit=limit))
        return {"events": events, "count": len(events), "generated_at": clock()}

    @api.post("/alerts/{alert_id}/ack", response_model=CommandResult)
    def ack_alert(request: Request, alert_id: str = Path(pattern=r"^[a-f0-9]{12}$")) -> CommandResult:
        if not controller.acknowledge_alert(alert_id, "admin", client_ip(request)):
            raise ApiError(404, "alert_not_found", "التنبيه غير موجود.")
        return result(CommandOutcome(True, "ok", "تم إغلاق التنبيه."))

    @api.post("/scan", response_model=ScanResult)
    async def scan(
        request: Request,
        image: UploadFile = File(...),
        plant_id: str | None = Form(default=None, max_length=32),
    ) -> ScanResult:
        if image.content_type not in ALLOWED_CONTENT_TYPES:
            raise ApiError(415, "unsupported_media_type", "يُسمح فقط بصور JPEG أو PNG.")
        data = await image.read(settings.max_upload_bytes + 1)
        if len(data) > settings.max_upload_bytes:
            raise ApiError(413, "payload_too_large", "حجم الصورة أكبر من 5 ميغابايت.")
        if len(data) == 0:
            raise ApiError(400, "empty_file", "الملف المرسل فارغ.")
        detected = detect_image_type(data)
        if detected is None or detected != image.content_type:
            raise ApiError(415, "unsupported_media_type", "محتوى الملف ليس صورة JPEG أو PNG صالحة.")
        if plant_id is not None and not await run_in_threadpool(controller.plant_exists, plant_id):
            raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
        if classifier is None:
            advisor.require_enabled()  # without a key there is no real classifier: say so, never guess
        try:
            diagnosis = await run_in_threadpool(leaf_classifier.predict, data, plant_id)
        except ApiError as exc:
            audit.log("admin", "leaf_scan", exc.code, ip=client_ip(request), params={"bytes": len(data), "type": detected})
            raise
        audit.log(
            "admin", "leaf_scan", "ok", ip=client_ip(request),
            params={"bytes": len(data), "type": detected, "label": diagnosis.label},
        )
        return ScanResult(
            diagnosis_id=uuid.uuid4().hex[:12],
            label=diagnosis.label,
            label_ar=diagnosis.label_ar,
            confidence=diagnosis.confidence,
            severity=diagnosis.severity,  # type: ignore[arg-type]
            healthy=diagnosis.healthy,
            recommendations_ar=list(diagnosis.recommendations_ar),
            plant_id=plant_id,
            model=leaf_classifier.model_name,
            is_mock=leaf_classifier.is_mock,
            analyzed_at=clock(),
        )

    # --- system

    @api.post("/system/sync", response_model=CommandResult)
    async def system_sync(body: ConfirmRequest, request: Request) -> CommandResult:
        require_confirm(body)
        if controller.weather_sync:
            await refresh_weather(force=True)
        return result(await run_in_threadpool(controller.mark_sync, "admin", client_ip(request)))

    @api.post("/system/reboot", response_model=CommandResult)
    def system_reboot(body: RebootRequest, request: Request) -> CommandResult:
        require_confirm(body)
        return result(controller.reboot(body.device_id, "admin", client_ip(request)))

    @api.post("/mock/scenario", response_model=CommandResult)
    def mock_scenario(body: ScenarioRequest, request: Request) -> CommandResult:
        zone_id = controller.require_zone(body.zone_id)["id"] if body.zone_id is not None else None
        return result(controller.set_scenario(body.scenario, zone_id, "admin", client_ip(request)), zone_id)

    # --- devices, sensors, pumps

    @api.post("/devices", response_model=DeviceCreated, status_code=201)
    def register_device(body: DeviceCreate, request: Request) -> dict:
        return controller.register_device(body.name, body.simulated, "admin", client_ip(request), body.device_type)

    @api.get("/devices", response_model=list[DeviceInfo])
    def list_devices() -> list[dict]:
        return controller.list_devices()

    @api.post("/devices/pairing-code", response_model=PairingCode, status_code=201)
    def create_pairing_code(body: PairingCodeRequest, request: Request) -> dict:
        return controller.create_pairing(body.name, "admin", client_ip(request), body.device_type)

    @api.post("/devices/{device_id}/pairing-code", response_model=PairingCode)
    def renew_pairing_code(request: Request, device_id: str = Path(pattern=r"^[A-Za-z0-9_\-]{1,64}$")) -> dict:
        return controller.renew_pairing(device_id, "admin", client_ip(request))

    @api.patch("/devices/{device_id}", response_model=DeviceInfo)
    def rename_device(
        body: DeviceUpdate, request: Request, device_id: str = Path(pattern=r"^[A-Za-z0-9_\-]{1,64}$")
    ) -> dict:
        return controller.update_device(device_id, body.name, "admin", client_ip(request))

    @api.delete("/devices/{device_id}")
    def delete_device(request: Request, device_id: str = Path(pattern=r"^[A-Za-z0-9_\-]{1,64}$")) -> dict:
        return controller.delete_device(device_id, "admin", client_ip(request))

    @api.patch("/sensors/{sensor_id}", response_model=SensorInfo)
    def update_sensor(body: SensorUpdate, request: Request, sensor_id: int = Path(ge=1)) -> dict:
        return controller.update_sensor(sensor_id, body, "admin", client_ip(request))

    @api.post("/sensors", response_model=SensorInfo, status_code=201)
    def create_sensor(body: SensorCreate, request: Request) -> dict:
        return controller.create_sensor(body, "admin", client_ip(request))

    @api.get("/sensors", response_model=list[SensorInfo])
    def list_sensors() -> list[dict]:
        return controller.list_sensors()

    @api.post("/pumps", response_model=PumpInfo, status_code=201)
    def create_pump(body: PumpCreate, request: Request) -> dict:
        return controller.create_pump(body, "admin", client_ip(request))

    @api.delete("/sensors/{sensor_id}", status_code=204)
    def delete_sensor(request: Request, sensor_id: int = Path(ge=1)) -> Response:
        controller.delete_sensor(sensor_id, "admin", client_ip(request))
        return Response(status_code=204)

    @api.delete("/pumps/{pump_id}", status_code=204)
    def delete_pump(request: Request, pump_id: int = Path(ge=1)) -> Response:
        controller.delete_pump(pump_id, "admin", client_ip(request))
        return Response(status_code=204)

    @api.get("/pumps", response_model=list[PumpInfo])
    def list_pumps() -> list[dict]:
        return controller.list_pumps()

    @api.patch("/pumps/{pump_id}", response_model=PumpInfo)
    def update_pump(body: PumpUpdate, request: Request, pump_id: int = Path(ge=1)) -> dict:
        return controller.update_pump(pump_id, body, "admin", client_ip(request))

    # --- field map (layout is display-only: it never reaches a decision or a pump)

    @api.get("/map", response_model=MapResponse)
    def get_map() -> dict:
        return boundaries.decorate_map(field_map.build())  # the real-map data is added here, not inside FieldMap

    @api.put("/map/layout", response_model=MapBatchResult)
    def put_map_layout(body: MapLayoutBatch, request: Request) -> dict:
        return field_map.set_batch(
            [z.model_dump() for z in body.zones], [s.model_dump() for s in body.sensors],
            [p.model_dump() for p in body.pumps], "admin", client_ip(request),
        )

    @api.patch("/zones/{zone_id}/layout", response_model=ZoneLayout)
    def patch_zone_layout(body: ZoneLayout, request: Request, zone_id: int = Path(ge=1)) -> dict:
        return field_map.set_zone_layout(zone_id, Rect(body.x, body.y, body.width, body.height), "admin", client_ip(request))

    @api.patch("/sensors/{sensor_id}/position", response_model=SensorPositionResult)
    def patch_sensor_position(body: MapPosition, request: Request, sensor_id: int = Path(ge=1)) -> dict:
        return field_map.set_position("sensor", sensor_id, body.x, body.y, "admin", client_ip(request))

    @api.patch("/pumps/{pump_id}/position", response_model=PumpPositionResult)
    def patch_pump_position(body: MapPosition, request: Request, pump_id: int = Path(ge=1)) -> dict:
        return field_map.set_position("pump", pump_id, body.x, body.y, "admin", client_ip(request))

    # --- land boundary on a real map (display and estimates only: never reaches a decision or a pump)

    @api.post("/boundary/preview", response_model=BoundaryPreview)
    async def preview_boundary(body: BoundaryPreviewRequest) -> dict:
        await refresh_weather()  # ET0 for the water-need figure
        return await run_in_threadpool(
            boundaries.preview, body.points, body.zone_id, body.plant_id, body.irrigation_type
        )

    @api.put("/zones/{zone_id}/boundary", response_model=ZoneInfo)
    def put_zone_boundary(body: BoundarySaveRequest, request: Request, zone_id: int = Path(ge=1)) -> dict:
        return boundaries.save(zone_id, body, "admin", client_ip(request))

    @api.delete("/zones/{zone_id}/boundary", response_model=ZoneInfo)
    def delete_zone_boundary(request: Request, zone_id: int = Path(ge=1)) -> dict:
        return boundaries.clear(zone_id, "admin", client_ip(request))

    @api.put("/map/geo-layout", response_model=GeoLayoutResult)
    def put_geo_layout(body: GeoLayoutBatch, request: Request) -> dict:
        return boundaries.set_geo_layout(body.sensors, body.pumps, "admin", client_ip(request))

    # --- irrigation elements: sprinklers and drip lines drawn on the land (advisory estimates, never a pump command)

    @api.get("/zones/{zone_id}/irrigation-elements", response_model=list[ElementView])
    def list_elements(zone_id: int = Path(ge=1)) -> list[dict]:
        return elements.list(zone_id)

    @api.post("/zones/{zone_id}/irrigation-elements", response_model=ElementView, status_code=201)
    def create_element(body: ElementCreate, request: Request, zone_id: int = Path(ge=1)) -> dict:
        return elements.create(zone_id, body, "admin", client_ip(request))

    @api.patch("/irrigation-elements/{element_id}", response_model=ElementView)
    def update_element(body: ElementUpdate, request: Request, element_id: int = Path(ge=1)) -> dict:
        return elements.update(element_id, body, "admin", client_ip(request))

    @api.delete("/irrigation-elements/{element_id}")
    def delete_element(request: Request, element_id: int = Path(ge=1)) -> dict:
        return elements.delete(element_id, "admin", client_ip(request))

    @api.get("/zones/{zone_id}/irrigation-plan", response_model=IrrigationPlan)
    async def zone_irrigation_plan(zone_id: int = Path(ge=1)) -> dict:
        controller.require_zone(zone_id)
        await refresh_weather()  # ET0 for the daily water need
        return await run_in_threadpool(elements.plan, zone_id)

    @api.get("/irrigation-plans", response_model=list[IrrigationPlan])
    async def irrigation_plans() -> list[dict]:
        await refresh_weather()
        return await run_in_threadpool(elements.plans)

    # --- moisture heat map: an estimate between the sensors, read only (never a decision, never stored)

    @api.get("/zones/{zone_id}/moisture-heatmap", response_model=MoistureHeatmap)
    def zone_moisture_heatmap(request: Request, zone_id: int = Path(ge=1)) -> dict:
        return heatmaps.heatmap(zone_id, "admin", client_ip(request))

    @api.post("/geo/search", response_model=PlaceSearchResponse)
    def search_places(body: PlaceSearchRequest) -> dict:
        return boundaries.search_places(body.query)

    # --- zones

    @api.post("/zones", response_model=ZoneInfo, status_code=201)
    def create_zone(body: ZoneCreate, request: Request) -> dict:
        return controller.create_zone(body, "admin", client_ip(request))

    @api.get("/zones", response_model=list[ZoneInfo])
    def list_zones() -> list[dict]:
        return controller.list_zones()

    @api.get("/zones/{zone_id}", response_model=ZoneInfo)
    def get_zone(zone_id: int = Path(ge=1)) -> dict:
        return controller.get_zone_view(zone_id)

    @api.patch("/zones/{zone_id}", response_model=ZoneInfo)
    def update_zone(body: ZoneUpdate, request: Request, zone_id: int = Path(ge=1)) -> dict:
        return controller.update_zone(zone_id, body, "admin", client_ip(request))

    @api.delete("/zones/{zone_id}")
    def delete_zone(request: Request, zone_id: int = Path(ge=1)) -> dict:
        return controller.delete_zone(zone_id, "admin", client_ip(request))

    @api.get("/zones/{zone_id}/status", response_model=StatusResponse)
    def zone_status(zone_id: int = Path(ge=1), range: StatsRange = Query("weekly")) -> dict:  # noqa: A002
        return controller.status(zone_id, range)

    @api.get("/zones/{zone_id}/stats", response_model=StatsResponse)
    def zone_stats(zone_id: int = Path(ge=1), range: StatsRange = Query("daily")) -> dict:  # noqa: A002
        return controller.zone_stats(controller.require_zone(zone_id)["id"], range)

    @api.get("/zones/{zone_id}/irrigation-advice", response_model=IrrigationAdviceInfo)
    async def zone_irrigation_advice(zone_id: int = Path(ge=1)) -> dict:
        zone = controller.require_zone(zone_id)
        if controller.weather_sync:
            await weather.refresh(location=controller.zone_location(zone))
        return await run_in_threadpool(controller.irrigation_advice, zone_id)

    @api.get("/zones/{zone_id}/water-need", response_model=WaterNeed)
    async def zone_water_need(zone_id: int = Path(ge=1)) -> dict:
        controller.require_zone(zone_id)
        await refresh_weather()  # ET0 is needed even when weather sync for the AI is off
        return await run_in_threadpool(controller.water_need, zone_id)

    # ------------------------------------------------------------ microcontroller API

    # No API key and no device token: the code itself is the credential. Strictly rate limited and locked per IP.
    pair_api = APIRouter(prefix="/api/devices", tags=["device"])

    @pair_api.post("/pair", response_model=PairResult)
    def pair_device(body: PairRequest, request: Request) -> dict:
        return controller.pair(body.code, body.hardware_id, client_ip(request))

    device_api = APIRouter(prefix="/api/device", dependencies=[Depends(require_device_token)], tags=["device"])

    @device_api.post("/readings", response_model=IngestResult)
    def ingest(body: SensorReadingIn, request: Request, device: dict = Depends(require_device_token)) -> IngestResult:
        sensor_id = controller.ingest(device, body.sensor_id, body, client_ip(request))
        return IngestResult(
            accepted=True, sensor_id=sensor_id, commands=DeviceCommands(**controller.device_commands(device["id"]))
        )

    @device_api.get("/commands", response_model=DeviceCommands)
    def commands(device: dict = Depends(require_device_token)) -> dict:
        controller.tick()
        controller.heartbeat(device["id"])
        return controller.device_commands(device["id"])

    # --- relay boards (device_type = relay_esp32): the board follows ONE command and confirms it. Both routes answer
    # 409 wrong_device_type to every other kind of device. Details: docs/ESP32_CONTRACT.md
    @device_api.get("/pump-command", response_model=PumpCommandOut)
    def pump_command(device: dict = Depends(require_device_token)) -> dict:
        return controller.relay_command(device)

    @device_api.post("/pump-command/ack", response_model=PumpCommandAckOut)
    def pump_command_ack(
        body: PumpCommandAckIn, request: Request, device: dict = Depends(require_device_token)
    ) -> dict:
        return controller.relay_ack(device, body.command_id, body.state, body.detail, client_ip(request))

    app.include_router(pair_api)
    app.include_router(api)
    app.include_router(device_api)
    return app


_app: FastAPI | None = None


def __getattr__(name: str) -> FastAPI:
    """Create the app lazily so importing create_app (tests) does not require a .env file."""
    global _app
    if name == "app":
        if _app is None:
            _app = create_app()
        return _app
    raise AttributeError(name)


if __name__ == "__main__":
    import uvicorn

    logging.basicConfig(level=logging.INFO)
    uvicorn.run(create_app(), host="0.0.0.0", port=8000, server_header=False)
