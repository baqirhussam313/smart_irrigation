"""Security audit checks (see docs/SECURITY.md): each test is the evidence for one row of that table."""

from __future__ import annotations

from conftest import ADMIN


# ---------------------------------------------------------------- CWE-532: no coordinates in the audit log


def test_system_location_change_is_audited_without_coordinates(client, tmp_path):
    lat, lon = 30.508517, 47.783511
    response = client.put("/api/settings/location", json={"latitude": lat, "longitude": lon, "name": "x"}, headers=ADMIN)
    assert response.status_code == 200, response.text
    log_text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert '"action": "set_location"' in log_text
    assert "30.5085" not in log_text and "47.7835" not in log_text


# ---------------------------------------------------------------- CWE-400: body size without Content-Length


def _chunks(count: int, size: int = 256 * 1024):
    for _ in range(count):
        yield b" " * size


def test_chunked_json_body_over_the_limit_is_cut_off_before_it_is_parsed(client):
    """No Content-Length header: the middleware counts the bytes it actually receives."""
    for path in ("/api/plants", "/api/devices/pair"):  # authenticated and unauthenticated routes alike
        response = client.post(path, content=_chunks(8), headers={**ADMIN, "Content-Type": "application/json"})
        assert response.status_code == 413, path
        assert response.json()["error"]["code"] == "payload_too_large"
        assert response.headers["X-Content-Type-Options"] == "nosniff"


def test_chunked_upload_over_five_megabytes_is_cut_off_on_the_scan_route(client):
    response = client.post(
        "/api/scan", content=_chunks(30), headers={**ADMIN, "Content-Type": "multipart/form-data; boundary=xyz"}
    )
    assert response.status_code == 413


def test_small_chunked_json_still_works(client):
    body = b'{"auto": true}'
    response = client.post(
        "/api/mode", content=iter([body[:5], body[5:]]), headers={**ADMIN, "Content-Type": "application/json"}
    )
    assert response.status_code == 200, response.text


# ---------------------------------------------------------------- CWE-209: a 500 hides internals but keeps the headers


def test_unhandled_error_hides_details_and_still_carries_security_headers(client, caplog):
    @client.app.get("/boom")
    def boom():
        raise RuntimeError("secret internal detail")

    response = client.get("/boom")
    assert response.status_code == 500
    assert "secret internal detail" not in response.text and "Traceback" not in response.text
    assert response.json()["error"]["code"] == "internal_error" and response.json()["error"]["incident"]
    assert response.headers["X-Content-Type-Options"] == "nosniff"
    assert response.headers["Cache-Control"] == "no-store"
    assert "default-src 'none'" in response.headers["Content-Security-Policy"]
    assert "secret internal detail" not in caplog.text  # only the exception class is logged
