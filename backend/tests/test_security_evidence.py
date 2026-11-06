"""Evidence for docs/SECURITY.md: route inventory, IDOR, injection scans, SSRF, uploads, logs, limits, storage."""

from __future__ import annotations

import ast
import re
import sqlite3
from pathlib import Path

import httpx
import pytest
from fastapi.routing import APIRoute

import boundary
import weather
from conftest import ADMIN, API_KEY, DEVICE, DEVICE_TOKEN, good_reading, make_settings
from main import create_app
from security import find_device_by_token, hash_token, require_api_key, require_device_token
from test_geo_layout import drawn_zone, inside, put_layout
from test_irrigation_elements import add, sprinkler, zone_with_land
from test_multizone import api, device_reading, make_zone, register_device

BACKEND = Path(__file__).resolve().parents[1]
SOURCES = sorted(p for p in BACKEND.glob("*.py"))  # the server only: tests and .venv are not scanned
PNG = b"\x89PNG\r\n\x1a\n" + b"\0" * 64


# ---------------------------------------------------------------- 1. every route needs the right credential

PUBLIC = {("GET", "/health")}  # intended: liveness probe, no data
PAIRING = {("POST", "/api/devices/pair")}  # intended: the single-use code is the credential (rate limited and locked per IP)


def _calls(dependant) -> set:
    found = {dependant.call}
    for sub in dependant.dependencies:
        found |= _calls(sub)
    return found


def _routes(app):
    """Every (method, route-like with .dependant, full path). Current FastAPI keeps included routers lazy, so unfold them."""
    for top in app.routes:
        if isinstance(top, APIRoute):
            flat = [top]
        elif hasattr(top, "effective_route_contexts"):
            flat = list(top.effective_route_contexts())
        else:
            pytest.fail(f"unexpected route object {type(top).__name__}: the inventory must understand it")
        for route in flat:
            for method in sorted(route.methods - {"HEAD", "OPTIONS"}):
                yield method, route, route.path


def _kind(method: str, path: str) -> str:
    if (method, path) in PUBLIC:
        return "public"
    if (method, path) in PAIRING:
        return "pairing"
    if path.startswith("/api/device/"):
        return "device"
    if path.startswith("/api/"):
        return "user"
    pytest.fail(f"{method} {path} is outside /api and not a declared exception: classify it on purpose")


def _fill(path: str) -> str:
    path = re.sub(r"\{(plant_id)\}", "bermuda", path)
    path = re.sub(r"\{(advice_id|alert_id)\}", "abcdef012345", path)
    path = re.sub(r"\{device_id\}", "dev_unknown", path)
    return re.sub(r"\{[a-z_]+\}", "1", path)


def test_the_inventory_is_complete_and_every_protected_route_declares_its_dependency(client):
    seen = {"public": 0, "pairing": 0, "device": 0, "user": 0}
    for method, route, path in _routes(client.app):
        kind = _kind(method, path)
        seen[kind] += 1
        calls = _calls(route.dependant)
        if kind == "user":
            assert require_api_key in calls and require_device_token not in calls, (method, path)
        elif kind == "device":
            assert require_device_token in calls and require_api_key not in calls, (method, path)
        else:
            assert require_api_key not in calls and require_device_token not in calls, (method, path)
    assert seen["public"] == 1 and seen["pairing"] == 1 and seen["device"] == 2 and seen["user"] >= 60, seen


def test_every_route_answers_401_without_the_right_credential(client):
    """Behaviour, not just declaration: no header, a wrong key, the other kind of credential, a registered device's token."""
    registered = register_device(client, "جهاز اختبار الصلاحيات")["token"]
    wrong = "x" * len(API_KEY)
    checked = 0
    for method, _, path in _routes(client.app):
        kind = _kind(method, path)
        if kind in ("public", "pairing"):
            continue
        url = _fill(path)
        if kind == "user":
            attempts = [
                {}, {"X-API-Key": wrong}, {"X-Device-Token": API_KEY}, {"X-Device-Token": DEVICE_TOKEN},
                {"X-API-Key": DEVICE_TOKEN}, {"X-API-Key": registered}, {"X-Device-Token": registered},
            ]
        else:
            attempts = [{}, {"X-Device-Token": wrong}, {"X-API-Key": API_KEY}, {"X-API-Key": DEVICE_TOKEN},
                        {"X-Device-Token": API_KEY}, {"X-Device-Token": "a" * 300}]
        for headers in attempts:
            response = client.request(method, url, headers=headers)
            assert response.status_code == 401, (method, url, headers)
            assert response.json()["error"]["code"] == "unauthorized"
        checked += 1
    assert checked >= 60


def test_the_intended_exceptions_really_are_open(client):
    assert client.get("/health").status_code == 200
    assert client.post("/api/devices/pair", json={"code": "000000"}).status_code == 400  # reaches the handler, refuses the code


def test_docs_and_schema_are_off_unless_enabled(make_client):
    off = make_client()
    for path in ("/docs", "/redoc", "/openapi.json"):
        assert off.get(path).status_code == 404
    on = make_client(enable_docs=True)
    assert on.get("/openapi.json").status_code == 200  # a documented trade-off: see docs/SECURITY.md


# ---------------------------------------------------------------- 2. IDOR between devices and zones


def test_a_device_token_cannot_read_or_write_another_devices_data(client):
    a = make_zone(client, "حقل ألف")
    b = make_zone(client, "حقل باء")
    sensor_a, sensor_b = a["device"]["sensor_ids"][0], b["device"]["sensor_ids"][0]
    pump_b = b["pump_id"]
    headers_a = {"X-Device-Token": a["device"]["token"]}

    before = client.get(f"/api/zones/{b['zone']['zone_id']}/status", headers=ADMIN).json()
    # writing into B's sensor is refused, and the reading is not stored anywhere
    refused = client.post(
        "/api/device/readings", json=good_reading(sensor_id=sensor_b, moisture=1.0), headers=headers_a
    )
    assert refused.status_code == 403 and refused.json()["error"]["code"] == "sensor_not_owned"
    # claiming B's identity through the body changes nothing: identity comes from the token only
    claimed = client.post(
        "/api/device/readings", json=good_reading(device_id=b["device"]["device_id"], moisture=2.0), headers=headers_a
    )
    assert claimed.status_code == 200
    after = client.get(f"/api/zones/{b['zone']['zone_id']}/status", headers=ADMIN).json()
    assert after == before  # nothing moved in zone B

    latest_a = client.get(f"/api/sensors/latest?zone_id={a['zone']['zone_id']}", headers=ADMIN).json()
    assert latest_a["moisture"] == 2.0
    assert sensor_a != sensor_b

    # A's command channel lists only A's pumps and never carries B's
    commands = client.get("/api/device/commands", headers=headers_a).json()
    assert [p["pump_id"] for p in commands["pumps"]] == [a["pump_id"]]
    assert pump_b not in [p["pump_id"] for p in commands["pumps"]]


def test_a_device_token_cannot_start_stop_or_edit_any_pump(client):
    a = make_zone(client, "مضخة ألف")
    b = make_zone(client, "مضخة باء")
    headers_a = {"X-Device-Token": a["device"]["token"]}
    assert api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": b["zone"]["zone_id"]}).status_code == 200
    for method, path, body in (
        ("post", "/api/pump", {"pump": "water", "on": False, "zone_id": b["zone"]["zone_id"]}),
        ("post", "/api/pump/stop-all", None),
        ("patch", f"/api/pumps/{b['pump_id']}", {"name": "x"}),
        ("delete", f"/api/pumps/{b['pump_id']}", None),
        ("post", "/api/mode", {"auto": False, "zone_id": b["zone"]["zone_id"]}),
    ):
        assert api(client, method, path, body, headers=headers_a).status_code == 401, path
    still = next(p for p in api(client, "get", "/api/pumps").json() if p["pump_id"] == b["pump_id"])
    assert still["running"] is True  # B's pump was never touched


def test_a_stolen_token_dies_with_its_device_and_a_waiting_device_has_none(client):
    made = make_zone(client, "توكن")
    token = {"X-Device-Token": made["device"]["token"]}
    assert client.get("/api/device/commands", headers=token).status_code == 200
    assert api(client, "delete", f"/api/devices/{made['device']['device_id']}").status_code == 200
    assert client.get("/api/device/commands", headers=token).status_code == 401


# ---------------------------------------------------------------- 3. SQL injection, code execution, file paths (static + behavioural)

SQL_METHODS = {"execute", "executemany", "executescript", "insert", "query", "query_one"}
# f-strings that build SQL, and the only expressions they may interpolate. Each is a table name chosen from a literal
# in this codebase or a column list taken from a whitelist; values always travel as `?` parameters.
APPROVED_DYNAMIC_SQL = {
    "boundary.py": {"table"},
    "fieldmap.py": {"table"},
    "irrigation_elements.py": {"', '.join(columns)", "', '.join('?' * len(columns))", "assignments"},
    "store.py": {"table", "assignments"},
}


def _sql_first_args():
    for path in SOURCES:
        tree = ast.parse(path.read_text(encoding="utf-8"))
        assigned: dict[str, list[ast.AST]] = {}
        for node in ast.walk(tree):
            if isinstance(node, ast.Assign):
                for target in node.targets:
                    if isinstance(target, ast.Name):
                        assigned.setdefault(target.id, []).append(node.value)
            elif isinstance(node, ast.AugAssign) and isinstance(node.target, ast.Name):
                assigned.setdefault(node.target.id, []).append(node.value)
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in SQL_METHODS and node.args:
                yield path.name, node, node.args[0], assigned


def _is_fixed_text(node: ast.AST, assigned: dict, depth: int = 0) -> bool:
    """True when the expression can only ever be made of string literals (so no request data can be in it)."""
    if depth > 6:
        return False
    if isinstance(node, ast.Constant):
        return isinstance(node.value, str)
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        return _is_fixed_text(node.left, assigned, depth + 1) and _is_fixed_text(node.right, assigned, depth + 1)
    if isinstance(node, ast.Name) and node.id in assigned:
        return all(_is_fixed_text(v, assigned, depth + 1) for v in assigned[node.id])
    return False


def test_sql_is_never_built_with_concatenation_percent_or_format():
    seen_dynamic: dict[str, set[str]] = {}
    for name, call, arg, assigned in _sql_first_args():
        if _is_fixed_text(arg, assigned):  # literals, or a variable that is only ever assembled from literals
            continue
        if isinstance(arg, ast.JoinedStr):
            exprs = {ast.unparse(v.value) for v in arg.values if isinstance(v, ast.FormattedValue)}
            seen_dynamic.setdefault(name, set()).update(exprs)
            continue
        if name == "db.py" and isinstance(arg, ast.Name) and arg.id == "sql":
            continue  # the Database wrapper methods pass their own `sql` parameter straight through
        pytest.fail(f"{name}:{call.lineno} builds SQL from {ast.unparse(arg)!r}")
    for name, exprs in seen_dynamic.items():
        assert name in APPROVED_DYNAMIC_SQL, f"{name}: a new dynamic SQL f-string needs review"
        assert exprs <= APPROVED_DYNAMIC_SQL[name], (name, exprs - APPROVED_DYNAMIC_SQL[name])


def test_no_dynamic_sql_receives_a_name_that_came_from_a_request():
    """Table names used in f-strings come from literal tuples at the call site, never from request data."""
    for filename in ("boundary.py", "fieldmap.py"):
        tree = ast.parse((BACKEND / filename).read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in {"_geo_row", "_item_row", "_write_position"}:
                first = node.args[0]
                assert isinstance(first, (ast.Constant, ast.Name)), (filename, node.lineno)
    from store import _UPDATABLE

    assert all(re.fullmatch(r"[a-z0-9_]+", column) for columns in _UPDATABLE.values() for column in columns)


INJECTION = "x'); DROP TABLE zones; -- \" OR 1=1"


def test_sql_metacharacters_in_text_fields_are_stored_as_plain_text(client):
    zone = api(client, "post", "/api/zones", {"name": INJECTION})
    assert zone.status_code == 201 and zone.json()["name"] == INJECTION
    device = api(client, "post", "/api/devices", {"name": INJECTION})
    assert device.status_code == 201
    plant = api(client, "post", "/api/plants", {"template_id": "bermuda", "name_ar": INJECTION})
    assert plant.status_code in (201, 422), plant.text
    for path in ("/api/plants/%27%20OR%201%3D1--", "/api/devices/x'%20OR%201=1", "/api/zones/1%20OR%201=1", "/api/alerts/%27--"):
        assert api(client, "get", path).status_code in (404, 405, 422), path
        assert api(client, "delete", path).status_code in (404, 405, 422), path
    assert len(api(client, "get", "/api/zones").json()) >= 2  # the table is intact
    db_path = client.app.state.settings.db_file
    with sqlite3.connect(db_path) as conn:
        names = {r[0] for r in conn.execute("SELECT name FROM zones")}
    assert INJECTION in names


FORBIDDEN_NAMES = {"eval", "exec", "compile", "__import__", "execfile", "input"}
FORBIDDEN_MODULES = {"subprocess", "pickle", "cPickle", "marshal", "shelve", "yaml", "ctypes", "pty", "commands", "os.system"}


def test_the_server_has_no_code_execution_deserialisation_or_shell_calls():
    for path in SOURCES:
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
                assert node.func.id not in FORBIDDEN_NAMES, (path.name, node.lineno, node.func.id)
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name):
                assert (node.func.value.id, node.func.attr) not in {("os", "system"), ("os", "popen"), ("os", "execv"), ("os", "spawnl")}, (
                    path.name, node.lineno)
            if isinstance(node, ast.Import):
                assert not {a.name.split(".")[0] for a in node.names} & FORBIDDEN_MODULES, (path.name, node.lineno)
            if isinstance(node, ast.ImportFrom):
                assert (node.module or "").split(".")[0] not in FORBIDDEN_MODULES, (path.name, node.lineno)


FILE_ACCESS = {"open", "read_text", "write_text", "read_bytes", "write_bytes", "FileResponse", "StaticFiles", "send_file", "unlink", "rmtree"}
ALLOWED_FILE_ACCESS = {
    "setup_env.py",  # one-off CLI: reads .env.example, writes .env next to it, no request data
    "operations.py",  # reads only the audit log named by settings.log_file (checked below), never a request value
}


def test_the_operations_log_reads_only_the_configured_audit_file():
    main = (BACKEND / "main.py").read_text(encoding="utf-8")
    assert "OperationsLog(db, settings.log_file, " in main
    source = (BACKEND / "operations.py").read_text(encoding="utf-8")
    assert "def list(self, f: Filters)" in source and "Filters" in source
    # the filters carry ids, a kind, dates and a limit: nothing that could name a file
    assert "path" not in source.split("class Filters", 1)[1].split("def _parse", 1)[0].lower()


def test_no_request_data_ever_reaches_a_file_path():
    for path in SOURCES:
        if path.name in ALLOWED_FILE_ACCESS:
            continue
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.Call):
                name = node.func.id if isinstance(node.func, ast.Name) else getattr(node.func, "attr", "")
                assert name not in FILE_ACCESS, (path.name, node.lineno, name)
    # the only paths the server touches come from Settings (environment), and are created by db.py/security.py
    assert not any(f.name in ("log_file", "db_file") for f in __import__("models").__dict__.values() if hasattr(f, "name"))


# ---------------------------------------------------------------- 4. SSRF: the hosts are fixed


def test_every_outbound_call_site_is_known():
    expected = {"boundary.py": 1, "weather.py": 1}
    found: dict[str, int] = {}
    for path in SOURCES:
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name):
                if node.func.value.id == "httpx" and node.func.attr in {"get", "post", "put", "request", "Client", "AsyncClient", "stream"}:
                    found[path.name] = found.get(path.name, 0) + 1
            if isinstance(node, (ast.Import, ast.ImportFrom)):
                modules = [a.name for a in node.names] if isinstance(node, ast.Import) else [node.module or ""]
                for m in modules:
                    assert m.split(".")[0] not in {"requests", "urllib", "urllib3", "aiohttp", "socket", "http"}, (path.name, m)
    assert found == expected, found
    # Gemini goes through the vendor SDK with only a key and a timeout: no base URL anywhere
    assert "base_url" not in (BACKEND / "advisor.py").read_text(encoding="utf-8")


def test_no_request_body_can_carry_a_url_host_or_endpoint():
    import models

    risky = re.compile(r"url|host|endpoint|uri|callback|webhook|proxy", re.I)
    for name, cls in vars(models).items():
        if isinstance(cls, type) and issubclass(cls, models.StrictModel):
            assert not [f for f in cls.model_fields if risky.search(f)], (name, [f for f in cls.model_fields if risky.search(f)])


def test_fixed_hosts_and_a_search_text_that_is_only_ever_a_query_parameter(make_client, monkeypatch):
    assert weather.OPEN_METEO_URL.startswith("https://api.open-meteo.com/")
    settings = make_settings(Path("."), api_key=API_KEY)
    assert settings.geo_search_url.startswith("https://nominatim.openstreetmap.org/")

    captured: dict = {}

    def fake_get(url, **kwargs):
        captured.update(url=url, **kwargs)
        return httpx.Response(200, json=[], request=httpx.Request("GET", url))

    monkeypatch.setattr(boundary.httpx, "get", fake_get)
    client = make_client()
    hostile = "http://169.254.169.254/latest/meta-data/ @evil.example\r\nHost: evil.example"
    response = client.post("/api/geo/search", json={"query": hostile}, headers=ADMIN)
    assert response.status_code in (200, 422), response.text
    if captured:
        assert captured["url"] == client.app.state.settings.geo_search_url
        assert captured["params"]["q"] == hostile.strip()  # data, sent encoded by httpx; the URL never changes


def test_weather_url_is_fixed_and_coordinates_are_bounded_numbers(make_client, monkeypatch):
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(500, request=request)

    real = httpx.AsyncClient
    monkeypatch.setattr(weather.httpx, "AsyncClient", lambda **kw: real(transport=httpx.MockTransport(handler), **kw))
    client = make_client(weather_source="open-meteo")
    assert client.put("/api/settings/location", json={"latitude": "33.3; evil", "longitude": 44.3}, headers=ADMIN).status_code == 422
    assert client.put("/api/settings/location", json={"latitude": 91, "longitude": 44.3}, headers=ADMIN).status_code == 422
    assert client.put("/api/settings/location", json={"latitude": 33.3, "longitude": 44.3}, headers=ADMIN).status_code == 200
    assert seen and all(r.url.host == "api.open-meteo.com" and r.url.scheme == "https" for r in seen)


# ---------------------------------------------------------------- 5. the leaf-photo upload


def _scan(client, data: bytes, content_type: str = "image/png", **headers):
    return client.post("/api/scan", files={"image": ("leaf.png", data, content_type)}, headers={**ADMIN, **headers})


def test_upload_size_limit_is_exact_and_checked_before_any_analysis(client):
    limit = client.app.state.settings.max_upload_bytes
    too_big = _scan(client, PNG + b"\0" * (limit - len(PNG) + 1))
    assert too_big.status_code == 413 and too_big.json()["error"]["code"] == "payload_too_large"
    assert _scan(client, b"").status_code in (400, 415)


@pytest.mark.parametrize(
    "data,declared",
    [
        (b"<html><script>alert(1)</script></html>", "image/png"),  # not an image at all
        (b"GIF89a" + b"\0" * 64, "image/png"),  # a real format, not an allowed one
        (b"\xff\xd8\xff" + b"\0" * 64, "image/png"),  # a JPEG declared as PNG
        (PNG, "image/jpeg"),  # a PNG declared as JPEG
        (PNG, "image/svg+xml"),  # SVG can carry script
        (b"MZ" + b"\0" * 64, "application/octet-stream"),
    ],
)
def test_the_real_file_type_must_match_the_declared_type(client, data, declared):
    response = _scan(client, data, declared)
    assert response.status_code == 415, (declared, response.text)


def test_an_upload_is_never_saved_by_the_server(make_client, tmp_path):
    from test_leaf_scan import FakeVision, analysis

    client = make_client()
    before = {p for p in tmp_path.rglob("*") if p.is_file()}
    _scan(client, PNG)
    after = {p for p in tmp_path.rglob("*") if p.is_file()}
    new = {p.name for p in after - before}
    assert new <= {"control.log", "irrigation.db", "irrigation.db-wal", "irrigation.db-shm"}, new


def test_the_scan_route_is_rate_limited_like_every_other(make_client):
    client = make_client(rate_limit_key="3/minute")
    codes = [_scan(client, PNG).status_code for _ in range(5)]
    assert codes[-1] == 429 and codes[0] != 429


# ---------------------------------------------------------------- 6. errors and logs carry no secrets or coordinates


def test_errors_never_echo_keys_tokens_or_submitted_secrets(client):
    secret = "S3CRET-" + "q" * 30
    texts = [
        client.get("/api/status", headers={"X-API-Key": secret}).text,
        client.post("/api/device/readings", json=good_reading(), headers={"X-Device-Token": secret}).text,
        client.post("/api/mode", json={"auto": secret}, headers=ADMIN).text,
        client.post("/api/devices/pair", json={"code": secret}).text,
        client.post("/api/pump", content=secret, headers={**ADMIN, "Content-Type": "application/json"}).text,
    ]
    for text in texts:
        assert secret not in text and API_KEY not in text and DEVICE_TOKEN not in text
        assert "Traceback" not in text and ".py" not in text


def test_the_audit_log_has_no_keys_codes_or_coordinates_after_every_map_feature(client, tmp_path):
    zid, sensor, pump = drawn_zone(client, "سجل")
    probe = inside(30, 40)
    assert put_layout(client, sensors=[(sensor, probe)], pumps=[(pump, inside(60, 20))]).status_code == 200
    zone_with_land(client, name="عناصر", dx=500)
    assert add(client, zid, sprinkler(50, 50, 8, 10)).status_code in (201, 409, 422)
    client.get(f"/api/zones/{zid}/moisture-heatmap", headers=ADMIN)
    client.put("/api/settings/location", json={"latitude": 30.123457, "longitude": 47.654321}, headers=ADMIN)
    pairing = client.post("/api/devices/pairing-code", json={"name": "سجل"}, headers=ADMIN).json()
    client.post("/api/devices/pair", json={"code": pairing["code"]})
    log_text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert log_text.count("\n") > 5
    import json

    entries = [json.loads(line) for line in log_text.splitlines()]
    for entry in entries:
        entry.pop("ts")  # timestamps have microseconds; everything else must carry no coordinate-like number
    digits = re.findall(r"-?\d+\.\d{4,}", json.dumps(entries))  # a coordinate-like number with 4+ decimals
    assert not digits, digits[:5]
    for secret in (API_KEY, DEVICE_TOKEN, pairing["code"], str(probe["latitude"])[:8]):
        assert secret not in log_text


def test_user_text_cannot_forge_audit_log_lines(client, tmp_path):
    forged = 'ok"}\n{"actor": "admin", "action": "pump_start", "result": "ok"}'
    api(client, "post", "/api/zones", {"name": forged[:80]})
    api(client, "post", "/api/devices", {"name": forged[:60]})
    for line in (tmp_path / "logs" / "control.log").read_text(encoding="utf-8").splitlines():
        import json

        json.loads(line)  # every physical line is exactly one JSON document: a newline in user text is escaped


# ---------------------------------------------------------------- 7. XSS: what the server sends, and where it is rendered


def test_every_answer_is_json_with_nosniff_and_a_closed_csp_so_a_name_cannot_run_as_script(client):
    payload = '<script>alert(1)</script><img src=x onerror=alert(1)>'
    assert api(client, "post", "/api/zones", {"name": payload}).status_code == 201
    for path in ("/api/zones", "/api/zones/1", "/api/overview", "/api/alerts", "/health", "/nope"):
        response = client.get(path, headers=ADMIN)
        assert response.headers["content-type"].startswith("application/json"), path
        assert response.headers["X-Content-Type-Options"] == "nosniff"
        assert "default-src 'none'" in response.headers["Content-Security-Policy"]
    zones = client.get("/api/zones", headers=ADMIN)
    assert payload in zones.text.replace("\\u003c", "<") or "<script>" in zones.text  # stored as data, never rewritten


def test_the_app_never_renders_server_text_as_html():
    """Flutter draws text on a canvas and the PDF package has no HTML parser; this guards against adding either."""
    lib = BACKEND.parent / "lib"
    banned = re.compile(r"dart:html|dart:js|package:web|HtmlElementView|innerHtml|WebView|flutter_html|flutter_widget_from_html|\bMarkdown\(|launchUrl")
    # The one reviewed exception: the browser download of the CSV export (a Blob and a download link, nothing shown).
    download = lib / "services" / "file_saver_web.dart"
    hits = [
        str(p.relative_to(lib)) for p in lib.rglob("*.dart")
        if p != download and banned.search(p.read_text(encoding="utf-8"))
    ]
    assert not hits, hits
    source = download.read_text(encoding="utf-8")
    assert not re.search(r"innerHTML|innerHtml|outerHTML|insertAdjacentHTML|HtmlElementView|document\.write|createElement\(", source)
    assert re.findall(r"web\.HTML\w+Element", source) == ["web.HTMLAnchorElement"]  # only a download link
    assert ".download = fileName" in source and "revokeObjectURL" in source


# ---------------------------------------------------------------- 8. DoS: counts, sizes and time


def test_every_text_and_list_field_of_every_request_model_has_a_maximum():
    import models
    import typing
    from pydantic import BaseModel

    def has(ann, target) -> bool:
        origin = typing.get_origin(ann)
        if ann is target or origin is target:
            return True
        return any(has(a, target) for a in typing.get_args(ann))

    checked = 0
    for name, cls in vars(models).items():
        if not (isinstance(cls, type) and issubclass(cls, models.StrictModel) and cls is not models.StrictModel):
            continue
        checked += 1
        for field_name, field in cls.model_fields.items():
            meta = " ".join(repr(m) for m in field.metadata)
            literal = has(field.annotation, typing.Literal)
            if has(field.annotation, str) and not literal:
                assert "max_length" in meta or "pattern" in meta, f"{name}.{field_name}: text without a maximum"
            if has(field.annotation, list):
                assert "max_length" in meta, f"{name}.{field_name}: list without a maximum"
            assert not has(field.annotation, dict), f"{name}.{field_name}: free-form object"
    assert checked >= 35


def test_heavy_routes_are_bounded_by_cell_counts_vertex_counts_and_element_counts():
    import geo
    import irrigation_elements
    import moisture_heatmap

    assert geo.MAX_GRID_CELLS == 10_000 and geo.MAX_VERTICES <= 50 and geo.MAX_AREA_M2 <= 1_000_000.0
    assert irrigation_elements.MAX_SPRINKLERS <= 30 and irrigation_elements.MAX_DRIP_LINES <= 10 and irrigation_elements.LINE_POINTS[1] <= 50
    assert moisture_heatmap.TIME_BUDGET_SECONDS <= 3


def test_place_search_allows_one_request_per_second_and_can_be_disabled(make_client):
    import boundary as b

    assert b.SEARCH_MIN_INTERVAL >= 1.0
    off = make_client(geo_search_enabled=False)
    assert off.post("/api/geo/search", json={"query": "بغداد"}, headers=ADMIN).status_code == 503


def test_a_boundary_with_thousands_of_points_is_refused_cheaply(client):
    points = [{"latitude": 33.0 + i * 1e-6, "longitude": 44.0} for i in range(5000)]
    response = client.post("/api/boundary/preview", json={"points": points}, headers=ADMIN)
    assert response.status_code == 422


# ---------------------------------------------------------------- 9. CORS, headers, hashed storage


def test_cors_allows_only_the_listed_origins_without_credentials_and_never_the_device_header(client):
    for origin in ("https://evil.example", "null", "http://localhost:8081", "http://localhost:8080.evil.example"):
        r = client.options("/api/status", headers={"Origin": origin, "Access-Control-Request-Method": "GET"})
        assert r.headers.get("access-control-allow-origin") is None, origin
    good = client.get("/api/status", headers={**ADMIN, "Origin": "http://localhost:8080"})
    assert good.headers["access-control-allow-origin"] == "http://localhost:8080"
    assert "access-control-allow-credentials" not in good.headers
    pre = client.options(
        "/api/device/readings",
        headers={"Origin": "http://localhost:8080", "Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "x-device-token"},
    )
    assert pre.status_code == 400  # a browser page can never present a device token


def test_every_answer_carries_the_security_headers_including_errors_and_limits(make_client):
    c = make_client(rate_limit="2/minute")
    answers = [c.get("/health"), c.get("/nope"), c.get("/api/status"), c.get("/api/status"), c.get("/api/status")]
    assert 429 in [a.status_code for a in answers]
    for a in answers:
        assert a.headers["X-Content-Type-Options"] == "nosniff" and a.headers["X-Frame-Options"] == "DENY"
        assert a.headers["Referrer-Policy"] == "no-referrer" and a.headers["Cache-Control"] == "no-store"
        assert "server" not in a.headers


def test_tokens_and_pairing_codes_are_stored_only_as_hashes(client, tmp_path):
    made = make_zone(client, "تجزئة")
    token = made["device"]["token"]
    pairing = client.post("/api/devices/pairing-code", json={"name": "ينتظر"}, headers=ADMIN).json()
    paired = client.post("/api/devices/pair", json={"code": pairing["code"]}).json()
    client.app.state.db.close()  # release the file for a raw read
    raw = b"".join(p.read_bytes() for p in (tmp_path / "data").glob("irrigation.db*"))
    for secret in (token, paired["token"], pairing["code"], API_KEY, DEVICE_TOKEN):
        assert secret.encode() not in raw
    assert hash_token(token).encode() in raw
    assert len(hash_token(token)) == 64


def test_token_lookup_is_by_hash_with_bounded_input(client):
    store = client.app.state.store
    assert find_device_by_token(store, None) is None and find_device_by_token(store, "") is None
    assert find_device_by_token(store, "a" * 257) is None
    assert find_device_by_token(store, "\udcff") is None  # un-encodable text must not crash the lookup
    assert find_device_by_token(store, DEVICE_TOKEN)["is_legacy"]


def test_settings_refuse_weak_or_placeholder_secrets_and_the_env_file_is_ignored_by_git():
    from config import ConfigError, Settings

    for key, token in (("change-me", "t" * 30), ("short", "t" * 30), ("k" * 30, "k" * 30), ("é" * 30, "t" * 30)):
        with pytest.raises(ConfigError):
            Settings(api_key=key, device_token=token)
    ignore = (BACKEND / ".gitignore").read_text(encoding="utf-8") + (BACKEND.parent / ".gitignore").read_text(encoding="utf-8")
    assert re.search(r"^\.env$", ignore, re.M)


def test_the_sql_scanner_itself_catches_the_unsafe_shapes():
    """Negative controls: a scanner that approves everything would prove nothing."""
    def verdict(code: str) -> bool:
        tree = ast.parse(code)
        assigned: dict[str, list[ast.AST]] = {}
        for node in ast.walk(tree):
            if isinstance(node, ast.Assign):
                for target in node.targets:
                    assigned.setdefault(target.id, []).append(node.value)
            elif isinstance(node, ast.AugAssign):
                assigned.setdefault(node.target.id, []).append(node.value)
        call = next(n for n in ast.walk(tree) if isinstance(n, ast.Call))
        return _is_fixed_text(call.args[0], assigned)

    assert verdict('sql = "SELECT 1"\nsql += " AND a = ?"\ndb.execute(sql)')
    assert not verdict('db.execute("SELECT * FROM t WHERE a = " + name)')
    assert not verdict('sql = "SELECT 1"\nsql += " AND a = " + name\ndb.execute(sql)')
    assert not verdict('db.execute("SELECT %s" % name)')
    assert not verdict('db.execute("SELECT {}".format(name))')
    assert not verdict('db.execute(query)')


def test_api_docs_are_off_by_default_in_code_and_in_the_env_template(monkeypatch):
    from config import Settings

    assert Settings(api_key="a" * 30, device_token="b" * 30).enable_docs is False
    monkeypatch.delenv("ENABLE_DOCS", raising=False)
    monkeypatch.setenv("API_KEY", "a" * 30)
    monkeypatch.setenv("DEVICE_TOKEN", "b" * 30)
    assert Settings.from_env(env_file=BACKEND / "no-such.env").enable_docs is False
    assert re.search(r"^ENABLE_DOCS=false$", (BACKEND / ".env.example").read_text(encoding="utf-8"), re.M)


def test_there_are_no_cookies_or_server_side_sessions_so_nothing_can_be_fixated(client):
    made = make_zone(client, "كوكيز")
    answers = [
        client.get("/health"),
        client.get("/api/status", headers=ADMIN),
        client.get("/api/device/commands", headers={"X-Device-Token": made["device"]["token"]}),
        client.post("/api/devices/pair", json={"code": "000000"}),
        client.get("/api/status", headers={**ADMIN, "Cookie": "session=abc; api_key=" + API_KEY}),
    ]
    assert all("set-cookie" not in a.headers for a in answers)
    assert answers[-1].status_code == 200  # a cookie is neither needed nor read
    assert client.get("/api/status", headers={"Cookie": "X-API-Key=" + API_KEY}).status_code == 401
    for path in SOURCES:
        assert "SessionMiddleware" not in path.read_text(encoding="utf-8"), path.name
