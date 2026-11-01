"""Authentication, error envelope, security headers, rate limiting and the audit log."""

from __future__ import annotations

import hashlib
import json
import logging
import secrets
from datetime import datetime, timezone
from logging.handlers import RotatingFileHandler
from pathlib import Path
from typing import Any, Callable

from fastapi import Request, Security
from fastapi.security import APIKeyHeader
from limits import parse as parse_limit
from limits.storage import MemoryStorage
from limits.strategies import MovingWindowRateLimiter
from slowapi.util import get_remote_address
from starlette.responses import JSONResponse
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from config import Settings

API_KEY_HEADER = "X-API-Key"
DEVICE_TOKEN_HEADER = "X-Device-Token"

api_key_scheme = APIKeyHeader(name=API_KEY_HEADER, auto_error=False, description="Admin/app API key")
device_token_scheme = APIKeyHeader(name=DEVICE_TOKEN_HEADER, auto_error=False, description="Microcontroller token")

# Paths that render HTML (Swagger/ReDoc) need a relaxed CSP; everything else is JSON only.
DOCS_PATHS = ("/docs", "/redoc", "/openapi.json")

SECURITY_HEADERS = {
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
    "Cross-Origin-Opener-Policy": "same-origin",
    "Cross-Origin-Resource-Policy": "same-origin",
    "Cache-Control": "no-store",
}
API_CSP = "default-src 'none'; frame-ancestors 'none'"


class ApiError(Exception):
    """Error returned to clients as {"error": {"code", "message", ...}} without internals."""

    def __init__(self, status_code: int, code: str, message: str, **details: Any) -> None:
        super().__init__(code)
        self.status_code = status_code
        self.code = code
        self.message = message
        self.details = {k: v for k, v in details.items() if v is not None}

    def body(self) -> dict:
        error: dict[str, Any] = {"code": self.code, "message": self.message}
        error.update(self.details)
        return {"error": error}


def _matches(provided: str | None, expected: str) -> bool:
    if not provided:
        return False
    try:
        return secrets.compare_digest(provided.encode("utf-8"), expected.encode("utf-8"))
    except (UnicodeEncodeError, TypeError):
        return False


def require_api_key(request: Request, api_key: str | None = Security(api_key_scheme)) -> str:
    settings: Settings = request.app.state.settings
    if not _matches(api_key, settings.api_key):
        raise ApiError(401, "unauthorized", "مفتاح API مفقود أو غير صحيح.")
    request.state.actor = "admin"
    return "admin"


def hash_token(token: str) -> str:
    """Device tokens are stored only as SHA-256 hashes (they are long random strings)."""
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def find_device_by_token(store: Any, token: str | None) -> dict | None:
    """Return the device row that owns this token, or None. Identity comes from the token only."""
    if not token or len(token) > 256:
        return None
    try:
        token_hash = hash_token(token)
    except UnicodeEncodeError:
        return None
    device = store.get_device_by_token_hash(token_hash)
    if device is None or not secrets.compare_digest(device["token_hash"], token_hash):
        return None
    if not device.get("paired", 1):
        return None  # a device still waiting for its pairing code has no usable token
    return device


def require_device_token(request: Request, token: str | None = Security(device_token_scheme)) -> dict:
    device = find_device_by_token(request.app.state.store, token)
    if device is None:
        raise ApiError(401, "unauthorized", "رمز الجهاز مفقود أو غير صحيح.")
    request.state.actor = f"device:{device['id']}"
    request.state.device = device
    return device


def client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"


class IpRateLimiter:
    """Per-IP moving-window limit applied to every request in one middleware.

    slowapi's own middleware cannot resolve routes registered through APIRouter in
    current FastAPI versions (it silently skips them), so the limit is enforced here
    using the same `limits` engine and slowapi's address helper.
    """

    def __init__(self, rate: str, exempt_paths: frozenset[str] = frozenset()) -> None:
        self.item = parse_limit(rate)
        self.strategy = MovingWindowRateLimiter(MemoryStorage())
        self.exempt_paths = exempt_paths

    def allow(self, request: Request) -> bool:
        if request.url.path in self.exempt_paths:
            return True
        return self.strategy.hit(self.item, get_remote_address(request))


class ApiKeyRateLimiter:
    """Moving-window limit per API key (keyed by the key's hash, never the key itself).

    Only requests that carry the configured key reach it; everything else stays on the strict per-IP limit.
    """

    def __init__(self, rate: str, expected_key: str, exempt_paths: frozenset[str] = frozenset()) -> None:
        self.item = parse_limit(rate)
        self.strategy = MovingWindowRateLimiter(MemoryStorage())
        self.expected_key = expected_key
        self.exempt_paths = exempt_paths

    def has_valid_key(self, request: Request) -> bool:
        return _matches(request.headers.get(API_KEY_HEADER), self.expected_key)

    def allow(self, request: Request) -> bool:
        if request.url.path in self.exempt_paths:
            return True
        return self.strategy.hit(self.item, hash_token(self.expected_key))


def apply_security_headers(path: str, headers: Any) -> None:
    for name, value in SECURITY_HEADERS.items():
        headers.setdefault(name, value)
    if not path.startswith(DOCS_PATHS):
        headers.setdefault("Content-Security-Policy", API_CSP)
    if "server" in headers:
        del headers["server"]


# ---------------------------------------------------------------- body size and last-resort errors

JSON_BODY_MAX_BYTES = 1024 * 1024  # every JSON route; only the leaf scan upload may be bigger


class GuardMiddleware:
    """Outermost layer: counts the bytes actually received and turns any escaped exception into a safe 500.

    Content-Length can be omitted (chunked uploads), so the header alone is no limit. Both answers get the
    security headers, which Starlette's own 500 handler (it sits outside every user middleware) would skip.
    """

    def __init__(
        self,
        app: ASGIApp,
        limit_for: Callable[[str], int],
        too_large: Callable[[], ApiError],
        on_error: Callable[[str, Exception], ApiError],
    ) -> None:
        self.app = app
        self.limit_for = limit_for
        self.too_large = too_large
        self.on_error = on_error

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        path = scope["path"]
        limit = self.limit_for(path)
        state = {"received": 0, "exceeded": False, "started": False}

        async def respond(error: ApiError) -> None:
            response = JSONResponse(status_code=error.status_code, content=error.body())
            apply_security_headers(path, response.headers)
            await response(scope, receive, send)

        async def counting_receive() -> Message:
            if state["exceeded"]:
                return {"type": "http.disconnect"}
            message = await receive()
            if message["type"] == "http.request":
                state["received"] += len(message.get("body", b""))
                if state["received"] > limit:
                    state["exceeded"] = True
                    return {"type": "http.disconnect"}  # the app stops reading; the 413 below replaces its answer
            return message

        async def guarded_send(message: Message) -> None:
            if state["exceeded"]:
                return  # whatever the app answers to a cut-off body is dropped
            if message["type"] == "http.response.start":
                state["started"] = True
            await send(message)

        try:
            await self.app(scope, counting_receive, guarded_send)
        except Exception as exc:  # noqa: BLE001 - last resort: never leak internals
            if state["started"] and not state["exceeded"]:
                raise
            if not state["exceeded"]:
                await respond(self.on_error(path, exc))
                return
        if state["exceeded"] and not state["started"]:
            await respond(self.too_large())


# ---------------------------------------------------------------- audit log

_SENSITIVE_KEYS = {
    "api_key", "gemini_api_key", "x-api-key", "token", "device_token", "x-device-token", "password", "secret", "code", "pairing_code",
}


class _JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        payload = getattr(record, "audit", None) or {"message": record.getMessage()}
        return json.dumps(payload, ensure_ascii=False, default=str)


def _scrub(value: Any) -> Any:
    if isinstance(value, dict):
        return {k: ("***" if str(k).lower() in _SENSITIVE_KEYS else _scrub(v)) for k, v in value.items()}
    if isinstance(value, list):
        return [_scrub(v) for v in value]
    return value


class AuditLogger:
    """Writes one JSON line per control action: who, from where, what, when, and the outcome."""

    def __init__(self, log_file: Path) -> None:
        log_file.parent.mkdir(parents=True, exist_ok=True)
        self.logger = logging.getLogger(f"smart_irrigation.audit.{log_file.resolve()}")
        self.logger.setLevel(logging.INFO)
        self.logger.propagate = False
        if not self.logger.handlers:
            handler = RotatingFileHandler(log_file, maxBytes=2_000_000, backupCount=5, encoding="utf-8")
            handler.setFormatter(_JsonFormatter())
            self.logger.addHandler(handler)

    def log(
        self,
        actor: str,
        action: str,
        result: str,
        ip: str = "local",
        params: dict | None = None,
        code: str | None = None,
        message: str | None = None,
    ) -> None:
        entry = {
            "ts": datetime.now(timezone.utc).isoformat(),
            "actor": actor,
            "ip": ip,
            "action": action,
            "params": _scrub(params or {}),
            "result": result,
        }
        if code:
            entry["code"] = code
        if message:
            entry["message"] = message
        self.logger.info(action, extra={"audit": entry})

    def close(self) -> None:
        for handler in list(self.logger.handlers):
            handler.close()
            self.logger.removeHandler(handler)
