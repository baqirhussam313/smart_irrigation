"""Phase A3: per-zone pump control, per-zone emergency stop, and the one-call overview."""

from __future__ import annotations

from conftest import ADMIN
from test_multizone import api, make_zone, register_device, device_reading


def start(client, zone, pump_id, kind="water"):
    return api(client, "post", "/api/pump", {"pump": kind, "on": True, "zone_id": zone["zone"]["zone_id"], "pump_id": pump_id})


def running(client, zone_id):
    return {p["pump_id"]: p["running"] for p in api(client, "get", f"/api/zones/{zone_id}/status").json()["pump_list"]}


def test_a_switch_acts_only_on_its_own_zone(client):
    a, b = make_zone(client, "أ"), make_zone(client, "ب")
    assert start(client, a, a["pump_id"]).status_code == 200
    assert running(client, a["zone"]["zone_id"])[a["pump_id"]] is True
    assert running(client, b["zone"]["zone_id"])[b["pump_id"]] is False
    # a pump id of another zone is refused, not silently started
    wrong = api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": a["zone"]["zone_id"], "pump_id": b["pump_id"]})
    assert wrong.status_code == 404 and running(client, b["zone"]["zone_id"])[b["pump_id"]] is False


def test_auto_toggle_is_per_zone_and_blocks_only_that_zones_manual_start(client):
    a, b = make_zone(client, "أ"), make_zone(client, "ب")
    assert api(client, "post", "/api/mode", {"auto": True, "zone_id": a["zone"]["zone_id"]}).status_code == 200
    refused = start(client, a, a["pump_id"])
    assert refused.status_code == 409 and refused.json()["error"]["code"] == "auto_mode_active"
    assert start(client, b, b["pump_id"]).status_code == 200
    zones = {z["zone_id"]: z["auto_mode"] for z in api(client, "get", "/api/zones").json()}
    assert zones[a["zone"]["zone_id"]] is True and zones[b["zone"]["zone_id"]] is False


def test_safety_rules_apply_per_pump(client, clock):
    a, b = make_zone(client, "أ"), make_zone(client, "ب")
    assert start(client, a, a["pump_id"]).status_code == 200
    api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": a["zone"]["zone_id"], "pump_id": a["pump_id"]})
    again = start(client, a, a["pump_id"])  # cooldown of pump A only
    assert again.status_code == 409 and again.json()["error"]["code"] == "cooldown_active"
    assert start(client, b, b["pump_id"]).status_code == 200  # pump B has its own cooldown state


def test_offline_device_blocks_only_its_own_zone(client, clock):
    a, b = make_zone(client, "أ"), make_zone(client, "ب")
    clock.advance(600)  # nobody reported for 10 minutes
    device_reading(client, b["device"])
    blocked = start(client, a, a["pump_id"])
    assert blocked.status_code == 409 and blocked.json()["error"]["code"] == "device_offline"
    assert start(client, b, b["pump_id"]).status_code == 200


def test_zone_emergency_stop_stops_only_that_zone_and_global_stops_all(client):
    a, b = make_zone(client, "أ"), make_zone(client, "ب")
    start(client, a, a["pump_id"])
    start(client, b, b["pump_id"])
    stopped = api(client, "post", "/api/pump/stop-all", {"zone_id": a["zone"]["zone_id"]})
    assert stopped.status_code == 200
    assert running(client, a["zone"]["zone_id"])[a["pump_id"]] is False
    assert running(client, b["zone"]["zone_id"])[b["pump_id"]] is True
    assert api(client, "post", "/api/pump/stop-all").status_code == 200  # no body: global
    assert running(client, b["zone"]["zone_id"])[b["pump_id"]] is False
    assert api(client, "post", "/api/pump/stop-all", {"zone_id": 9999}).status_code == 404


def test_zone_emergency_stop_is_exempt_from_the_rate_limit(make_client):
    c = make_client(rate_limit="2/minute", rate_limit_key="2/minute")
    for _ in range(4):
        assert c.post("/api/pump/stop-all", json={"zone_id": 1}, headers=ADMIN).status_code == 200


def test_overview_returns_everything_in_one_call(client):
    a = make_zone(client, "أ")
    start(client, a, a["pump_id"])
    data = api(client, "get", "/api/overview?range=weekly").json()
    assert {"status", "sensors", "weather", "alerts", "zones", "total_water_saved_liters"} <= set(data)
    assert len(data["zones"]) == 2
    item = next(z for z in data["zones"] if z["zone"]["zone_id"] == a["zone"]["zone_id"])
    assert item["status"]["zone_id"] == item["zone"]["zone_id"] == item["summary"]["zone_id"]
    assert item["reading"]["moisture"] > 0
    assert any(p["running"] for p in item["status"]["pump_list"])
    assert data["status"]["zone_id"] == data["zones"][0]["zone"]["zone_id"]  # main zone = first
    assert data["weather"]["available"] in (True, False)
    # same numbers as the individual endpoints
    assert data["status"] == api(client, "get", "/api/status?range=weekly").json() | {"server_time": data["status"]["server_time"]}
    assert data["total_water_saved_liters"] == api(client, "get", "/api/summary?range=weekly").json()["total_water_saved_liters"]


def test_overview_needs_the_user_key_and_rejects_device_token(client):
    assert client.get("/api/overview").status_code == 401
    made = make_zone(client, "ج")
    assert client.get("/api/overview", headers={"X-Device-Token": made["device"]["token"]}).status_code == 401


def test_overview_with_no_zones_is_empty_not_an_error(client):
    for zone in api(client, "get", "/api/zones").json():
        assert api(client, "delete", f"/api/zones/{zone['zone_id']}").status_code == 200
    data = api(client, "get", "/api/overview").json()
    assert data["zones"] == [] and data["status"] is None and data["sensors"] is None
