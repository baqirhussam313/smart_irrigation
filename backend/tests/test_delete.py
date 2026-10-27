"""DELETE for zones, pumps and sensors. Deleting a zone stops its pumps first."""

from __future__ import annotations

from conftest import ADMIN, good_reading
from test_multizone import api, device_reading, make_zone


def api_get(client, path):
    return client.get(path, headers=ADMIN).json()


def test_delete_zone_stops_running_pump_then_releases_hardware(client):
    made = make_zone(client, "للحذف")
    zone_id, pump_id = made["zone"]["zone_id"], made["pump_id"]
    started = api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id, "pump_id": pump_id})
    assert started.status_code == 200, started.text
    assert client.get(f"/api/zones/{zone_id}/status", headers=ADMIN).json()["pumps"]["water"]["running"] is True

    response = api(client, "delete", f"/api/zones/{zone_id}")
    assert response.status_code == 200 and response.json()["pumps_stopped"] == 1

    assert api(client, "get", f"/api/zones/{zone_id}").status_code == 404
    pump = next(p for p in api(client, "get", "/api/pumps").json() if p["pump_id"] == pump_id)
    assert pump["running"] is False and pump["zone_id"] is None
    sensor = next(s for s in api(client, "get", "/api/sensors").json() if s["sensor_id"] == made["device"]["sensor_ids"][0])
    assert sensor["zone_id"] is None
    # The hardware can be wired into a new zone afterwards.
    again = api(client, "post", "/api/zones", {"name": "جديدة", "pump_ids": [pump_id]})
    assert again.status_code == 201


def test_delete_zone_removes_only_its_own_alerts_and_stats(client):
    a = make_zone(client, "أ")
    b = make_zone(client, "ب")
    assert api(client, "delete", f"/api/zones/{a['zone']['zone_id']}").status_code == 200
    assert api(client, "get", f"/api/zones/{b['zone']['zone_id']}/stats?range=daily").status_code == 200
    assert api(client, "get", "/api/summary").status_code == 200


def test_delete_unknown_zone_is_404(client):
    response = api(client, "delete", "/api/zones/9999")
    assert response.status_code == 404 and response.json()["error"]["code"] == "zone_not_found"


def test_delete_requires_user_key_and_rejects_device_token(client):
    made = make_zone(client, "محمية")
    path = f"/api/zones/{made['zone']['zone_id']}"
    assert client.delete(path).status_code == 401
    assert client.delete(path, headers={"X-Device-Token": made["device"]["token"]}).status_code == 401
    assert api(client, "get", path).status_code == 200


def test_delete_pump_stops_it_and_it_cannot_be_started_again(client):
    made = make_zone(client, "مضخة")
    zone_id, pump_id = made["zone"]["zone_id"], made["pump_id"]
    assert api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id, "pump_id": pump_id}).status_code == 200
    assert client.delete(f"/api/pumps/{pump_id}", headers=ADMIN).status_code == 204
    assert all(p["pump_id"] != pump_id for p in api(client, "get", "/api/pumps").json())
    assert api(client, "get", f"/api/zones/{zone_id}").json()["pump_ids"] == []
    assert client.delete(f"/api/pumps/{pump_id}", headers=ADMIN).status_code == 404


def test_delete_sensor_and_its_readings(client):
    made = make_zone(client, "حساس")
    sensor_id = made["device"]["sensor_ids"][0]
    assert client.delete(f"/api/sensors/{sensor_id}", headers=ADMIN).status_code == 204
    assert api(client, "get", f"/api/zones/{made['zone']['zone_id']}").json()["sensor_ids"] == []
    assert client.delete(f"/api/sensors/{sensor_id}", headers=ADMIN).status_code == 404
    # A reading that names the deleted sensor is refused; one without a sensor id gets a new, unassigned sensor.
    bad = made["device"]["token"]
    named = client.post(
        "/api/device/readings", json={**good_reading(), "sensor_id": sensor_id}, headers={"X-Device-Token": bad}
    )
    assert named.status_code == 403
    assert device_reading(client, made["device"]).status_code == 200
    fresh = [s for s in api(client, "get", "/api/sensors").json() if s["device_id"] == made["device"]["device_id"]]
    assert len(fresh) == 1 and fresh[0]["zone_id"] is None


def test_deleting_the_main_zone_moves_legacy_routes_to_next_zone(client):
    other = make_zone(client, "ثانية")
    main_id = api(client, "get", "/api/zones").json()[0]["zone_id"]
    assert main_id != other["zone"]["zone_id"]
    assert api(client, "delete", f"/api/zones/{main_id}").status_code == 200
    assert api(client, "get", "/api/status").json()["zone_id"] == other["zone"]["zone_id"]


def test_water_saved_does_not_count_days_before_the_zone_existed(client):
    """A brand-new zone has saved at most today's schedule so far, never weeks of baseline."""
    made = make_zone(client, "جديدة", baseline_daily_liters=240)
    zone_id = made["zone"]["zone_id"]
    weekly = api_get(client, f"/api/zones/{zone_id}/stats?range=weekly")
    assert weekly["water_saved_liters"] <= 240
    assert weekly["baseline_liters"] <= 240


def test_cors_preflight_allows_delete_from_the_allowed_origin_only(client):
    ask = {"Access-Control-Request-Method": "DELETE", "Access-Control-Request-Headers": "x-api-key"}
    ok = client.options("/api/zones/1", headers={"Origin": "http://localhost:8080", **ask})
    assert ok.status_code == 200 and "DELETE" in ok.headers["access-control-allow-methods"]
    other = client.options("/api/zones/1", headers={"Origin": "http://evil.example", **ask})
    assert other.status_code == 400
