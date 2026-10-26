import io

import pytest

from conftest import ADMIN, DEVICE, good_reading, send_reading

PNG_BYTES = b"\x89PNG\r\n\x1a\n" + b"\x00" * 64
JPEG_BYTES = b"\xff\xd8\xff\xe0" + b"\x00" * 64


@pytest.mark.parametrize(
    "field,value",
    [
        ("moisture", 120),
        ("moisture", -1),
        ("nitrogen", -5),
        ("phosphorus", 5000),
        ("potassium", 2500),
        ("soil_temperature", 95),
        ("reservoir_level", 101),
        ("battery", -3),
        ("wifi_rssi", 10),
    ],
)
def test_out_of_range_sensor_values_rejected(client, field, value):
    response = send_reading(client, **{field: value})
    assert response.status_code == 422
    body = response.json()["error"]
    assert body["code"] == "validation_error"
    assert any(f["field"] == field for f in body["fields"])


def test_out_of_range_reading_raises_alert_and_is_not_stored(client):
    before = client.get("/api/sensors/latest", headers=ADMIN).json()
    assert send_reading(client, moisture=150).status_code == 422
    after = client.get("/api/sensors/latest", headers=ADMIN).json()
    assert after["moisture"] == before["moisture"]
    alerts = client.get("/api/alerts", headers=ADMIN).json()
    assert any(a["type"] == "sensor_out_of_range" and a["active"] for a in alerts)


def test_nan_and_strings_rejected(client):
    raw = '{"device_id":"esp32","moisture":NaN,"nitrogen":1,"phosphorus":1,"potassium":1}'
    response = client.post(
        "/api/device/readings", content=raw, headers={**DEVICE, "Content-Type": "application/json"}
    )
    assert response.status_code == 422
    assert send_reading(client, moisture="wet").status_code == 422


def test_unknown_fields_rejected(client):
    response = client.post("/api/device/readings", json={**good_reading(), "pump": "on"}, headers=DEVICE)
    assert response.status_code == 422


def test_bad_device_id_rejected(client):
    assert send_reading(client, device_id="../../etc").status_code == 422


def test_invalid_pump_name_rejected(client):
    response = client.post("/api/pump", json={"pump": "pesticide", "on": True}, headers=ADMIN)
    assert response.status_code == 422


def test_pump_on_must_be_boolean(client):
    response = client.post("/api/pump", json={"pump": "water", "on": "yes"}, headers=ADMIN)
    assert response.status_code == 422
    response = client.post("/api/mode", json={"auto": 1}, headers=ADMIN)
    assert response.status_code == 422


def test_unknown_plant_rejected(client):
    response = client.post("/api/plants/active", json={"plant_id": "cactus"}, headers=ADMIN)
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "plant_not_found"
    response = client.post("/api/plants/active", json={"plant_id": "DROP TABLE"}, headers=ADMIN)
    assert response.status_code == 422


def test_set_active_plant(client):
    response = client.post("/api/plants/active", json={"plant_id": "damask_rose"}, headers=ADMIN)
    assert response.status_code == 200
    plants = client.get("/api/plants", headers=ADMIN).json()
    assert [p["id"] for p in plants if p["active"]] == ["damask_rose"]


def test_stats_range_validated(client):
    assert client.get("/api/stats?range=yearly", headers=ADMIN).status_code == 422
    daily = client.get("/api/stats?range=daily", headers=ADMIN).json()
    weekly = client.get("/api/stats?range=weekly", headers=ADMIN).json()
    assert len(daily["points"]) == 7
    assert len(weekly["points"]) == 8


def test_reboot_and_sync_require_confirmation(client):
    for path in ("/api/system/reboot", "/api/system/sync"):
        assert client.post(path, json={}, headers=ADMIN).status_code == 422
        response = client.post(path, json={"confirm": False}, headers=ADMIN)
        assert response.status_code == 400
        assert response.json()["error"]["code"] == "confirmation_required"
    assert client.post("/api/system/sync", json={"confirm": True}, headers=ADMIN).status_code == 200


def test_scan_accepts_png_and_jpeg(client):
    for name, data, mime in (("leaf.png", PNG_BYTES, "image/png"), ("leaf.jpg", JPEG_BYTES, "image/jpeg")):
        response = client.post(
            "/api/scan", files={"image": (name, io.BytesIO(data), mime)}, data={"plant_id": "jasmine"}, headers=ADMIN
        )
        assert response.status_code == 200, response.text
        body = response.json()
        assert body["is_mock"] is True
        assert body["plant_id"] == "jasmine"
        assert 0 < body["confidence"] <= 1


def test_scan_is_deterministic(client):
    first = client.post("/api/scan", files={"image": ("a.png", PNG_BYTES, "image/png")}, headers=ADMIN).json()
    second = client.post("/api/scan", files={"image": ("b.png", PNG_BYTES, "image/png")}, headers=ADMIN).json()
    assert first["label"] == second["label"]


def test_scan_rejects_wrong_content_type(client):
    response = client.post("/api/scan", files={"image": ("x.gif", b"GIF89a....", "image/gif")}, headers=ADMIN)
    assert response.status_code == 415


def test_scan_rejects_spoofed_content(client):
    response = client.post(
        "/api/scan", files={"image": ("x.png", b"<?php echo 'hi'; ?>", "image/png")}, headers=ADMIN
    )
    assert response.status_code == 415


def test_scan_rejects_oversized_image(client):
    big = PNG_BYTES + b"\x00" * (5 * 1024 * 1024)
    response = client.post("/api/scan", files={"image": ("big.png", big, "image/png")}, headers=ADMIN)
    assert response.status_code == 413


def test_scan_rejects_huge_request_body_early(client):
    big = PNG_BYTES + b"\x00" * (6 * 1024 * 1024)
    response = client.post("/api/scan", files={"image": ("big.png", big, "image/png")}, headers=ADMIN)
    assert response.status_code == 413
    assert response.json()["error"]["code"] == "payload_too_large"


def test_scan_rejects_unknown_plant(client):
    response = client.post(
        "/api/scan", files={"image": ("a.png", PNG_BYTES, "image/png")}, data={"plant_id": "cactus"}, headers=ADMIN
    )
    assert response.status_code == 404


def test_errors_do_not_leak_internals(client):
    response = client.get("/api/does-not-exist", headers=ADMIN)
    assert response.status_code == 404
    assert "Traceback" not in response.text
    response = send_reading(client, moisture=999)
    assert "input" not in response.json()["error"]["fields"][0]
