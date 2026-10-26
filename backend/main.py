"""FastAPI entry point for the Smart Irrigation System backend.

Run:  uvicorn main:app --host 0.0.0.0 --port 8000 --no-server-header
"""

from __future__ import annotations

import asyncio
import logging
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from typing import Any, Callable

from fastapi import APIRouter, Depends, FastAPI, File, Form, Path, Query, Request, UploadFile
from fastapi.concurrency import run_in_threadpool
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.middleware.base import BaseHTTPMiddleware

import rules
from config import Settings
from controller import CommandOutcome, SystemController
from models import (
    ActivePlantRequest,
    Alert,
    CommandResult,
    ConfirmRequest,
    DeviceCommands,
    HealthResponse,
    IngestResult,
    ModeRequest,
    Plant,
    PumpRequest,
    ScanResult,
    ScenarioRequest,
    SensorReading,
    SensorReadingIn,
    StatsRange,
    StatsResponse,
    StatusResponse,
    WeatherInfo,
    WeatherSettingsRequest,
)
from scanner import ALLOWED_CONTENT_TYPES, LeafDiseaseClassifier, MockLeafClassifier, detect_image_type
from security import (
    API_KEY_HEADER,
    DEVICE_TOKEN_HEADER,
    ApiError,
    AuditLogger,
    IpRateLimiter,
    _matches,
    apply_security_headers,
    client_ip,
    require_api_key,
    require_device_token,
)
from weather import Fetcher, WeatherService

logger = logging.getLogger("smart_irrigation")

MULTIPART_OVERHEAD_BYTES = 256 * 1024
_RANGE_ERROR_TYPES = {"greater_than_equal", "less_than_equal", "greater_than", "less_than", "finite_number"}


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


def _error(status: int, code: str, message: str, **details: Any) -> JSONResponse:
    return JSONResponse(status_code=status, content=ApiError(status, code, message, **details).body())


def create_app(
    settings: Settings | None = None,
    clock: Callable[[], datetime] | None = None,
    weather_fetcher: Fetcher | None = None,
    classifier: LeafDiseaseClassifier | None = None,
) -> FastAPI:
    settings = settings or Settings.from_env()
    clock = clock or _utcnow
    audit = AuditLogger(settings.log_file)
    weather = WeatherService(settings, clock, weather_fetcher)
    controller = SystemController(settings, clock, weather, audit)
    leaf_classifier: LeafDiseaseClassifier = classifier or MockLeafClassifier()
    # The emergency stop must never be refused, not even by the rate limiter.
    limiter = IpRateLimiter(settings.rate_limit, exempt_paths=frozenset({"/api/pump/stop-all"}))

    @asynccontextmanager
    async def lifespan(_: FastAPI):
        task: asyncio.Task | None = None

        async def loop() -> None:
            while True:
                try:
                    controller.tick()
                    if controller.weather_sync:
                        await weather.refresh()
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

    app = FastAPI(
        title="Smart Irrigation System API",
        description="نظام الري الذكي المستدام — واجهة التحكم والمراقبة",
        version="1.0.0",
        docs_url="/docs" if settings.enable_docs else None,
        redoc_url=None,
        openapi_url="/openapi.json" if settings.enable_docs else None,
        lifespan=lifespan,
    )
    app.state.settings = settings
    app.state.controller = controller
    app.state.weather = weather
    app.state.limiter = limiter
    app.state.audit = audit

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
        if not limiter.allow(request):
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
        allow_methods=["GET", "POST"],
        allow_headers=[API_KEY_HEADER, "Content-Type"],
        max_age=600,
    )
    # Added last so it is the outermost layer: headers also land on 429 and CORS responses.
    app.add_middleware(BaseHTTPMiddleware, dispatch=guard)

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
        if (
            request.url.path == "/api/device/readings"
            and range_fields
            and _matches(request.headers.get(DEVICE_TOKEN_HEADER), settings.device_token)
        ):
            controller.record_out_of_range(range_fields)
            audit.log("device", "sensor_ingest", "refused", ip=client_ip(request), params={"fields": range_fields})
        return _error(422, "validation_error", "البيانات المرسلة غير صالحة.", fields=fields)

    @app.exception_handler(StarletteHTTPException)
    async def http_error_handler(_: Request, exc: StarletteHTTPException) -> JSONResponse:
        messages = {404: "المسار غير موجود.", 405: "الطريقة غير مسموحة."}
        return _error(exc.status_code, "http_error", messages.get(exc.status_code, "طلب غير صالح."))

    @app.exception_handler(Exception)
    async def unhandled_handler(request: Request, exc: Exception) -> JSONResponse:
        incident = uuid.uuid4().hex[:8]
        logger.error("unhandled error %s on %s: %s", incident, request.url.path, type(exc).__name__)
        return _error(500, "internal_error", "حدث خطأ داخلي في الخادم.", incident=incident)

    # ------------------------------------------------------------ helpers

    def tick(_: str = Depends(require_api_key)) -> None:
        controller.tick()

    def result(outcome: CommandOutcome) -> CommandResult:
        if not outcome.ok:
            raise ApiError(
                409, outcome.code, outcome.message_ar, retry_after_seconds=outcome.retry_after_seconds
            )
        return CommandResult(ok=True, message_ar=outcome.message_ar, status=StatusResponse(**controller.status()))

    def require_confirm(body: ConfirmRequest) -> None:
        if body.confirm is not True:
            raise ApiError(400, "confirmation_required", "هذا الإجراء يتطلب تأكيداً صريحاً (confirm: true).")

    # ------------------------------------------------------------ public

    @app.get("/health", response_model=HealthResponse, tags=["public"])
    def health() -> HealthResponse:
        return HealthResponse(status="ok", mode=settings.device_mode, time=clock())

    # ------------------------------------------------------------ app / admin API

    api = APIRouter(prefix="/api", dependencies=[Depends(tick)], tags=["app"])

    @api.get("/status", response_model=StatusResponse)
    def get_status() -> dict:
        return controller.status()

    @api.get("/sensors/latest", response_model=SensorReading)
    def get_latest() -> dict:
        reading = controller.latest_reading()
        if reading is None:
            raise ApiError(404, "no_readings", "لا توجد قراءات من الحساسات بعد.")
        return reading

    @api.post("/mode", response_model=CommandResult)
    def set_mode(body: ModeRequest, request: Request) -> CommandResult:
        return result(controller.set_auto_mode(body.auto, "admin", client_ip(request)))

    @api.post("/pump/stop-all", response_model=CommandResult)
    def stop_all(request: Request) -> CommandResult:
        return result(controller.stop_all("admin", client_ip(request)))

    @api.post("/pump", response_model=CommandResult)
    def pump(body: PumpRequest, request: Request) -> CommandResult:
        return result(controller.command_pump(body.pump, body.on, "admin", client_ip(request)))

    @api.get("/plants", response_model=list[Plant])
    def plants() -> list[dict]:
        return controller.plants()

    @api.post("/plants/active", response_model=CommandResult)
    def set_active_plant(body: ActivePlantRequest, request: Request) -> CommandResult:
        if body.plant_id not in rules.PLANTS:
            raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
        return result(controller.set_active_plant(body.plant_id, "admin", client_ip(request)))

    @api.get("/stats", response_model=StatsResponse)
    def stats(range: StatsRange = Query("daily")) -> dict:  # noqa: A002 - matches the API contract
        return controller.stats_summary(range)

    @api.get("/weather", response_model=WeatherInfo)
    async def get_weather() -> dict:
        if controller.weather_sync:
            await weather.refresh()
        return await run_in_threadpool(controller.weather_view)

    @api.post("/settings/weather", response_model=CommandResult)
    async def weather_settings(body: WeatherSettingsRequest, request: Request) -> CommandResult:
        outcome = await run_in_threadpool(controller.set_weather_sync, body.enabled, "admin", client_ip(request))
        if body.enabled:
            await weather.refresh(force=True)
        return result(outcome)

    @api.get("/alerts", response_model=list[Alert])
    def alerts() -> list[dict]:
        return controller.list_alerts()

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
        if plant_id is not None and plant_id not in rules.PLANTS:
            raise ApiError(404, "plant_not_found", "النبات المطلوب غير موجود.")
        diagnosis = await run_in_threadpool(leaf_classifier.predict, data, plant_id)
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

    @api.post("/system/sync", response_model=CommandResult)
    async def system_sync(body: ConfirmRequest, request: Request) -> CommandResult:
        require_confirm(body)
        if controller.weather_sync:
            await weather.refresh(force=True)
        return result(await run_in_threadpool(controller.mark_sync, "admin", client_ip(request)))

    @api.post("/system/reboot", response_model=CommandResult)
    def system_reboot(body: ConfirmRequest, request: Request) -> CommandResult:
        require_confirm(body)
        return result(controller.reboot("admin", client_ip(request)))

    @api.post("/mock/scenario", response_model=CommandResult)
    def mock_scenario(body: ScenarioRequest, request: Request) -> CommandResult:
        return result(controller.set_scenario(body.scenario, "admin", client_ip(request)))

    # ------------------------------------------------------------ microcontroller API

    device_api = APIRouter(prefix="/api/device", dependencies=[Depends(require_device_token)], tags=["device"])

    @device_api.post("/readings", response_model=IngestResult)
    def ingest(body: SensorReadingIn, request: Request) -> IngestResult:
        controller.ingest(body, client_ip(request))
        return IngestResult(accepted=True, commands=DeviceCommands(**controller.device_commands()))

    @device_api.get("/commands", response_model=DeviceCommands)
    def commands() -> dict:
        controller.tick()
        return controller.device_commands()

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
