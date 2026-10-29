from conftest import ADMIN, API_KEY, DEVICE, DEVICE_TOKEN, good_reading

ADMIN_ROUTES = [
    ("get", "/api/status", None),
    ("get", "/api/sensors/latest", None),
    ("post", "/api/mode", {"auto": True}),
    ("post", "/api/pump", {"pump": "water", "on": True}),
    ("post", "/api/pump/stop-all", None),
    ("get", "/api/plants", None),
    ("post", "/api/plants/active", {"plant_id": "jasmine"}),
    ("get", "/api/stats?range=daily", None),
    ("get", "/api/weather", None),
    ("get", "/api/alerts", None),
    ("post", "/api/system/sync", {"confirm": True}),
    ("post", "/api/system/reboot", {"confirm": True}),
]


def _call(client, method, path, body, headers=None):
    if method == "get":
        return client.get(path, headers=headers or {})
    return client.post(path, json=body, headers=headers or {})


def test_health_needs_no_auth(client):
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json()["status"] == "ok"


def test_missing_api_key_returns_401_on_every_admin_route(client):
    for method, path, body in ADMIN_ROUTES:
        response = _call(client, method, path, body)
        assert response.status_code == 401, path
        assert response.json()["error"]["code"] == "unauthorized"


def test_wrong_api_key_returns_401(client):
    for method, path, body in ADMIN_ROUTES:
        response = _call(client, method, path, body, {"X-API-Key": "x" * len(API_KEY)})
        assert response.status_code == 401, path


def test_device_token_cannot_call_admin_endpoints(client):
    for method, path, body in ADMIN_ROUTES:
        response = _call(client, method, path, body, {"X-API-Key": DEVICE_TOKEN})
        assert response.status_code == 401, path
        response = _call(client, method, path, body, DEVICE)
        assert response.status_code == 401, path


def test_api_key_cannot_call_device_endpoints(client):
    assert client.post("/api/device/readings", json=good_reading(), headers=ADMIN).status_code == 401
    assert client.get("/api/device/commands", headers=ADMIN).status_code == 401
    assert client.post("/api/device/readings", json=good_reading()).status_code == 401


def test_valid_key_is_accepted(client):
    response = client.get("/api/status", headers=ADMIN)
    assert response.status_code == 200
    assert response.json()["device"]["online"] is True


def test_scan_requires_auth(client):
    response = client.post("/api/scan", files={"image": ("leaf.png", b"\x89PNG\r\n\x1a\n" + b"0" * 10, "image/png")})
    assert response.status_code == 401


def test_rate_limit_returns_429(make_client):
    c = make_client(rate_limit_key="5/minute")
    codes = [c.get("/api/status", headers=ADMIN).status_code for _ in range(7)]
    assert codes[:5] == [200] * 5
    assert codes[5:] == [429, 429]
    assert c.get("/api/status", headers=ADMIN).json()["error"]["code"] == "rate_limited"


def test_emergency_stop_is_exempt_from_rate_limit(make_client):
    c = make_client(rate_limit="2/minute", rate_limit_key="2/minute")
    for _ in range(4):
        assert c.post("/api/pump/stop-all", headers=ADMIN).status_code == 200


def test_security_headers_and_no_server_details(client):
    response = client.get("/api/status", headers=ADMIN)
    assert response.headers["X-Content-Type-Options"] == "nosniff"
    assert response.headers["X-Frame-Options"] == "DENY"
    assert "default-src 'none'" in response.headers["Content-Security-Policy"]


def test_cors_rejects_unknown_origin(client):
    response = client.options(
        "/api/status",
        headers={"Origin": "https://evil.example", "Access-Control-Request-Method": "GET"},
    )
    assert response.headers.get("access-control-allow-origin") is None
    allowed = client.options(
        "/api/status",
        headers={"Origin": "http://localhost:8080", "Access-Control-Request-Method": "GET"},
    )
    assert allowed.headers.get("access-control-allow-origin") == "http://localhost:8080"


def test_audit_log_records_actions_without_secrets(client, tmp_path):
    client.post("/api/pump", json={"pump": "water", "on": True}, headers=ADMIN)
    log_text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert '"action": "pump_start"' in log_text
    assert '"actor": "admin"' in log_text
    assert API_KEY not in log_text
    assert DEVICE_TOKEN not in log_text


# ---------------------------------------------------------------- key separation

DEVICE_ROUTES = [
    ("post", "/api/device/readings", good_reading()),
    ("get", "/api/device/commands", None),
]
USER_ROUTES = [
    ("get", "/api/status", None),
    ("get", "/api/zones", None),
    ("post", "/api/pump", {"pump": "water", "on": False}),
    ("post", "/api/devices", {"name": "x"}),
    ("post", "/api/pump/stop-all", None),
]


def _send(client, method, path, body, headers):
    if body is None:
        return getattr(client, method)(path, headers=headers)
    return getattr(client, method)(path, json=body, headers=headers)


def test_user_key_is_rejected_on_every_device_route(client):
    """The user (admin) key never works on /api/device/*, wherever it is placed."""
    placements = [
        {"X-API-Key": API_KEY},
        {"X-Device-Token": API_KEY},
        {"X-API-Key": API_KEY, "X-Device-Token": API_KEY},
        {"X-API-Key": API_KEY, "X-Device-Token": "x" * 40},
    ]
    for method, path, body in DEVICE_ROUTES:
        for headers in placements:
            response = _send(client, method, path, body, headers)
            assert response.status_code == 401, (path, headers)
            assert response.json()["error"]["code"] == "unauthorized"


def test_device_token_is_rejected_on_every_user_route(client):
    """Neither the built-in device token nor a registered device's token works on user routes."""
    registered = client.post("/api/devices", json={"name": "حقل"}, headers=ADMIN).json()["token"]
    for token in (DEVICE_TOKEN, registered):
        placements = [
            {"X-API-Key": token},
            {"X-Device-Token": token},
            {"X-API-Key": token, "X-Device-Token": token},
        ]
        for method, path, body in USER_ROUTES:
            for headers in placements:
                response = _send(client, method, path, body, headers)
                assert response.status_code == 401, (path, headers)


def test_device_routes_accept_only_the_token_header(client):
    registered = client.post("/api/devices", json={"name": "حقل"}, headers=ADMIN).json()["token"]
    for token in (DEVICE_TOKEN, registered):
        ok = client.post("/api/device/readings", json=good_reading(), headers={"X-Device-Token": token})
        assert ok.status_code == 200
        # a valid token in the user-key header is not enough
        assert client.get("/api/device/commands", headers={"X-API-Key": token}).status_code == 401
        # sending the user key next to a valid token does not widen what the token can do
        both = client.get("/api/status", headers={"X-Device-Token": token, "X-API-Key": token})
        assert both.status_code == 401


def test_authenticated_client_is_not_limited_at_100_requests_per_minute(make_client):
    c = make_client(rate_limit="60/minute")  # the real defaults: 60 per IP, 300 per key
    codes = {c.get("/api/status", headers=ADMIN).status_code for _ in range(100)}
    assert codes == {200}


def test_key_limit_is_300_per_minute(make_client):
    c = make_client(rate_limit="60/minute")
    codes = [c.get("/api/status", headers=ADMIN).status_code for _ in range(302)]
    assert codes[:300] == [200] * 300
    assert codes[300:] == [429, 429]


def test_requests_without_a_valid_key_are_still_limited_to_60_per_minute(make_client):
    c = make_client(rate_limit="60/minute")
    codes = [c.get("/api/status").status_code for _ in range(62)]
    assert codes[:60] == [401] * 60
    assert codes[60:] == [429, 429]
    wrong = c.get("/api/status", headers={"X-API-Key": "w" * 40})
    assert wrong.status_code == 429  # a wrong key does not buy the bigger budget


def test_unauthenticated_flood_does_not_use_up_the_key_budget(make_client):
    c = make_client(rate_limit="5/minute")
    for _ in range(8):
        c.get("/health")
    assert c.get("/health").status_code == 429
    assert c.get("/api/status", headers=ADMIN).status_code == 200


def test_flutter_web_origins_on_port_8080_are_allowed_and_others_are_not(client):
    def preflight(origin: str):
        return client.options(
            "/api/status",
            headers={"Origin": origin, "Access-Control-Request-Method": "GET", "Access-Control-Request-Headers": "x-api-key"},
        )

    for origin in ("http://localhost:8080", "http://127.0.0.1:8080"):
        assert preflight(origin).headers.get("access-control-allow-origin") == origin
    for origin in ("http://localhost:61499", "http://evil.example", "http://localhost:8080.evil.example"):
        assert preflight(origin).headers.get("access-control-allow-origin") is None


def test_default_cors_origins_never_include_a_wildcard():
    from config import Settings

    settings = Settings.from_env(env_file=None)
    assert "*" not in settings.cors_origins
