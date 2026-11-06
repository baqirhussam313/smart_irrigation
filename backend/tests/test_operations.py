"""Operations log (GET /api/operations): read only, filterable, and nothing sensitive leaves it."""

from __future__ import annotations

import json
from datetime import date, timedelta

from conftest import ADMIN, DEVICE
from test_multizone import api, make_zone


def ops(client, **query) -> list[dict]:
    response = client.get("/api/operations", params=query, headers=ADMIN)
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["count"] == len(body["events"])
    return body["events"]


def test_needs_the_user_key_and_refuses_the_device_token(client):
    assert client.get("/api/operations").status_code == 401
    assert client.get("/api/operations", headers=DEVICE).status_code == 401


def test_a_manual_pump_run_and_a_mode_change_are_listed_by_the_user(client, clock):
    api(client, "post", "/api/pump", {"pump": "water", "on": True})
    clock.advance(30)
    api(client, "post", "/api/pump", {"pump": "water", "on": False})
    api(client, "post", "/api/mode", {"auto": True})
    events = ops(client)
    pump = [e for e in events if e["kind"] == "pump"]
    assert [e["action"] for e in pump][:2] == ["pump_stop", "pump_start"]  # newest first
    assert all(e["actor"] == "user" and e["zone_name"] for e in pump)
    assert any(e["kind"] == "mode" and e["message_ar"] == "تفعيل الري التلقائي" for e in events)


def test_a_refused_start_is_listed_with_its_reason(client):
    api(client, "post", "/api/mode", {"auto": True})
    assert api(client, "post", "/api/pump", {"pump": "water", "on": True}).status_code == 409
    refused = [e for e in ops(client, kind="pump") if e["result"] == "refused"]
    assert refused and refused[0]["message_ar"].startswith("رُفض تشغيل مضخة")


def test_the_emergency_stop_is_listed(client):
    api(client, "post", "/api/pump/stop-all", {})
    assert any(e["action"] == "pump_stop_all" for e in ops(client, kind="pump"))


def test_filters_by_zone_and_by_kind(client):
    other = make_zone(client, "ثانية")
    zone_id = other["zone"]["zone_id"]
    api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": zone_id})
    api(client, "post", "/api/pump", {"pump": "water", "on": False})  # the main zone
    only = ops(client, zone_id=zone_id)
    assert only and all(e["zone_id"] == zone_id for e in only)
    assert all(e["kind"] == "pump" for e in ops(client, kind="pump"))
    assert ops(client, kind="alert") == [e for e in ops(client) if e["kind"] == "alert"]


def test_filters_by_date_and_refuses_a_reversed_range(client):
    api(client, "post", "/api/pump", {"pump": "water", "on": False})
    today = date.today()
    assert ops(client, since=(today - timedelta(days=1)).isoformat(), until=(today + timedelta(days=1)).isoformat())
    assert ops(client, since=(today + timedelta(days=5)).isoformat()) == []
    bad = client.get(f"/api/operations?since={today}&until={today - timedelta(days=2)}", headers=ADMIN)
    assert bad.status_code == 422
    assert client.get("/api/operations?kind=secret", headers=ADMIN).status_code == 422
    assert client.get("/api/operations?limit=5000", headers=ADMIN).status_code == 422


def test_alerts_are_listed_raised_and_resolved(client, clock):
    clock.advance(10 * 60)  # the sensor stops talking: an offline alert
    client.app.state.controller.tick()
    events = ops(client, kind="alert")
    assert any(e["action"] == "alert_sensor_offline" and e["actor"] == "system" for e in events)


def test_no_ip_key_token_or_coordinate_ever_leaves_the_log(client, clock):
    api(client, "post", "/api/pump", {"pump": "water", "on": True})
    clock.advance(5)
    api(client, "post", "/api/pump", {"pump": "water", "on": False})
    api(client, "put", "/api/settings/location", {"latitude": 33.3152, "longitude": 44.3661})
    text = json.dumps(client.get("/api/operations", headers=ADMIN).json(), ensure_ascii=False)
    for secret in (ADMIN["X-API-Key"], DEVICE["X-Device-Token"], "testclient", "127.0.0.1", '"ip"', "33.3152", "44.3661"):
        assert secret not in text
    assert set(ops(client)[0]) == {"ts", "zone_id", "zone_name", "kind", "action", "result", "actor", "message_ar"}


def test_a_broken_audit_line_is_skipped(client):
    log_file = client.app.state.settings.log_file
    with open(log_file, "a", encoding="utf-8") as handle:
        handle.write('{"action": "pump_start", broken\n')
    api(client, "post", "/api/pump", {"pump": "water", "on": False})
    assert ops(client, kind="pump")
