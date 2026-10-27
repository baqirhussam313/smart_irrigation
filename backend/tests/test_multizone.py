"""Phase A: SQLite persistence, zones, device registration, plants, water need, per-zone stats."""

from __future__ import annotations

import pytest
from fastapi.testclient import TestClient

from conftest import ADMIN, DEVICE, DEVICE_TOKEN, FakeClock, good_reading, make_settings, select_plant, send_reading
from main import create_app
from water import compute_water_need


# ---------------------------------------------------------------- helpers


def api(client: TestClient, method: str, path: str, body=None, headers=ADMIN):
    return getattr(client, method)(path, json=body, headers=headers) if body is not None else getattr(client, method)(
        path, headers=headers
    )


def register_device(client: TestClient, name: str = "جهاز") -> dict:
    response = api(client, "post", "/api/devices", {"name": name})
    assert response.status_code == 201, response.text
    return response.json()


def device_reading(client: TestClient, device: dict, **overrides):
    return client.post(
        "/api/device/readings", json=good_reading(**overrides), headers={"X-Device-Token": device["token"]}
    )


def make_zone(client: TestClient, name: str, plant: str | None = "bermuda", **zone_fields) -> dict:
    """A new device with one sensor and one water pump, wired into a new zone."""
    device = register_device(client, f"جهاز {name}")
    pump = api(client, "post", "/api/pumps", {"device_id": device["device_id"], "kind": "water"})
    assert pump.status_code == 201, pump.text
    body = {
        "name": name,
        "sensor_ids": device["sensor_ids"],
        "pump_ids": [pump.json()["pump_id"]],
        **({"plant_id": plant} if plant else {}),
        **zone_fields,
    }
    zone = api(client, "post", "/api/zones", body)
    assert zone.status_code == 201, zone.text
    assert device_reading(client, device).status_code == 200
    return {"device": device, "pump_id": pump.json()["pump_id"], "zone": zone.json()}


def zone_status(client: TestClient, zone_id: int) -> dict:
    return client.get(f"/api/zones/{zone_id}/status", headers=ADMIN).json()


# ---------------------------------------------------------------- 1. water saved


def test_dashboard_water_saved_matches_stats(client, clock):
    api(client, "post", "/api/pump", {"pump": "water", "on": True})
    clock.advance(60)
    send_reading(client)
    api(client, "post", "/api/pump", {"pump": "water", "on": False})

    for rng in ("daily", "weekly"):
        status = client.get(f"/api/status?range={rng}", headers=ADMIN).json()
        stats = client.get(f"/api/stats?range={rng}", headers=ADMIN).json()
        assert status["water_saved_liters"] == stats["water_saved_liters"]
        assert status["water_saved_range"] == rng
    # The dashboard default is the weekly figure.
    default = client.get("/api/status", headers=ADMIN).json()["water_saved_liters"]
    assert default == client.get("/api/stats?range=weekly", headers=ADMIN).json()["water_saved_liters"]


def test_water_saved_is_schedule_minus_actual(client, clock):
    """The zone was created today: only today's share of the schedule (09:00 local = 37.5 %) counts, no earlier days."""
    api(client, "post", "/api/pump", {"pump": "water", "on": True})
    clock.advance(60)  # 12 L/min assumed flow -> 12 L
    send_reading(client)
    api(client, "post", "/api/pump", {"pump": "water", "on": False})
    stats = client.get("/api/stats?range=daily", headers=ADMIN).json()
    assert stats["total_water_liters"] == 12.0
    # clock.advance(60) moved the day fraction from 09:00 to 09:01
    today_schedule = 240 * (9 * 3600 + 60) / 86400
    assert stats["water_saved_liters"] == pytest.approx(today_schedule - 12.0, abs=0.1)


def test_water_saved_matches_in_mock_mode_and_per_zone(make_client):
    c = make_client(device_mode="mock")
    for rng in ("daily", "weekly"):
        status = c.get(f"/api/status?range={rng}", headers=ADMIN).json()
        assert status["water_saved_liters"] == c.get(f"/api/stats?range={rng}", headers=ADMIN).json()["water_saved_liters"]
        zone_id = status["zone_id"]
        assert (
            zone_status(c, zone_id)["water_saved_liters"]
            == c.get(f"/api/zones/{zone_id}/stats?range=weekly", headers=ADMIN).json()["water_saved_liters"]
            or rng == "daily"
        )


# ---------------------------------------------------------------- 2. SQLite


def test_all_entities_live_in_sqlite(client):
    tables = client.app.state.db.table_names()
    assert {"devices", "zones", "plants", "pumps", "sensors", "readings", "alerts", "decisions"} <= tables


def test_data_survives_restart_and_running_pump_is_stopped(make_client, clock):
    first = make_client()
    device = register_device(first, "جهاز دائم")
    assert device_reading(first, device).status_code == 200
    select_plant(first, "jasmine")
    api(first, "post", "/api/zones", {"name": "منطقة محفوظة", "sensor_ids": device["sensor_ids"], "area_m2": 25})
    send_reading(first)
    assert api(first, "post", "/api/pump", {"pump": "fertilizer", "on": True}).status_code == 200
    clock.advance(30)
    first.get("/api/status", headers=ADMIN)  # a tick accounts the 30 s of fertilizer flow

    second = make_client()  # a new process reading the same database file
    zones = {z["name"]: z for z in second.get("/api/zones", headers=ADMIN).json()}
    assert zones["منطقة محفوظة"]["area_m2"] == 25
    assert zones["منطقة محفوظة"]["sensor_ids"] == device["sensor_ids"]
    assert any(d["device_id"] == device["device_id"] for d in second.get("/api/devices", headers=ADMIN).json())
    status = second.get("/api/status", headers=ADMIN).json()
    assert status["active_plant_id"] == "jasmine"
    fertilizer = status["pumps"]["fertilizer"]
    assert fertilizer["running"] is False and fertilizer["last_stop_reason"] == "server_restart"
    assert fertilizer["daily_used_liters"] == 0.25  # 30 s at the assumed 0.5 L/min survived the restart
    # the registered device's token still works after the restart
    assert device_reading(second, device).status_code == 200


def test_decisions_and_readings_are_recorded(client):
    db = client.app.state.db
    assert db.query_one("SELECT COUNT(*) AS n FROM readings")["n"] >= 1
    api(client, "post", "/api/mode", {"auto": True})
    rows = db.query("SELECT code FROM decisions")
    assert rows and rows[-1]["code"] in {"moisture_ok", "auto_on"}


# ---------------------------------------------------------------- 3. zones


def test_default_zone_is_created_with_sensor_and_both_pumps(make_client):
    zones = make_client().get("/api/zones", headers=ADMIN).json()
    assert len(zones) == 1
    assert len(zones[0]["sensor_ids"]) == 1 and len(zones[0]["pump_ids"]) == 2
    assert zones[0]["plant_id"] is None  # plants start empty
    assert zones[0]["irrigation_efficiency"] == 0.9


def test_pump_and_sensor_belong_to_one_zone(client):
    other = make_zone(client, "منطقة أ")
    pump_id, sensor_id = other["pump_id"], other["device"]["sensor_ids"][0]
    response = api(client, "post", "/api/zones", {"name": "منطقة ب", "pump_ids": [pump_id]})
    assert response.status_code == 409 and response.json()["error"]["code"] == "pump_already_assigned"
    response = api(client, "post", "/api/zones", {"name": "منطقة ب", "sensor_ids": [sensor_id]})
    assert response.status_code == 409 and response.json()["error"]["code"] == "sensor_already_assigned"
    # moving a pump is explicit: the pump is reassigned and then belongs to the new zone only
    new = api(client, "post", "/api/zones", {"name": "منطقة ج"}).json()
    moved = api(client, "patch", f"/api/pumps/{pump_id}", {"zone_id": new["zone_id"]})
    assert moved.status_code == 200 and moved.json()["zone_id"] == new["zone_id"]
    zones = {z["zone_id"]: z for z in client.get("/api/zones", headers=ADMIN).json()}
    assert pump_id in zones[new["zone_id"]]["pump_ids"]
    assert pump_id not in zones[other["zone"]["zone_id"]]["pump_ids"]


def test_zone_validation(client):
    make_zone(client, "فريدة")
    assert api(client, "post", "/api/zones", {"name": "فريدة"}).status_code == 409
    assert api(client, "post", "/api/zones", {"name": "x", "plant_id": "cactus"}).status_code == 404
    assert api(client, "post", "/api/zones", {"name": "x", "area_m2": -5}).status_code == 422
    assert api(client, "post", "/api/zones", {"name": "x", "irrigation_efficiency": 1.5}).status_code == 422
    assert api(client, "post", "/api/zones", {"name": "x", "pump_ids": [9999]}).status_code == 404
    assert api(client, "post", "/api/zones", {"name": "x", "extra": 1}).status_code == 422
    assert api(client, "get", "/api/zones/9999").status_code == 404
    assert api(client, "get", "/api/status?zone_id=9999").status_code == 404


def test_zones_decide_independently(client, clock):
    dry = make_zone(client, "جافة")
    wet = make_zone(client, "رطبة")
    device_reading(client, dry["device"], moisture=15)
    device_reading(client, wet["device"], moisture=60)
    assert api(client, "post", "/api/mode", {"auto": True, "zone_id": dry["zone"]["zone_id"]}).status_code == 200

    dry_status = zone_status(client, dry["zone"]["zone_id"])
    assert dry_status["auto_mode"] is True and dry_status["pumps"]["water"]["running"] is True
    assert dry_status["ai_decision"]["code"] == "irrigation_started"
    wet_status = zone_status(client, wet["zone"]["zone_id"])
    assert wet_status["auto_mode"] is False and wet_status["pumps"]["water"]["running"] is False
    main_status = client.get("/api/status", headers=ADMIN).json()  # the main zone is untouched
    assert main_status["auto_mode"] is False and main_status["pumps"]["water"]["running"] is False

    # the dry zone's pump reaches its target while the others stay idle; the decision is logged per zone
    clock.advance(30)
    device_reading(client, dry["device"], moisture=70)
    device_reading(client, wet["device"], moisture=60)
    assert zone_status(client, dry["zone"]["zone_id"])["pumps"]["water"]["running"] is False
    rows = client.app.state.db.query(
        "SELECT DISTINCT zone_id FROM decisions WHERE code IN ('irrigation_started', 'target_reached')"
    )
    assert [r["zone_id"] for r in rows] == [dry["zone"]["zone_id"]]


def test_alerts_and_offline_state_are_per_zone(client, clock):
    a = make_zone(client, "أ")
    b = make_zone(client, "ب")
    zone_a, zone_b = a["zone"]["zone_id"], b["zone"]["zone_id"]

    assert device_reading(client, b["device"], moisture=500).status_code == 422  # impossible value
    alerts_b = client.get(f"/api/alerts?zone_id={zone_b}", headers=ADMIN).json()
    alerts_a = client.get(f"/api/alerts?zone_id={zone_a}", headers=ADMIN).json()
    assert any(x["type"] == "sensor_out_of_range" and x["zone_id"] == zone_b for x in alerts_b)
    assert alerts_a == []

    clock.advance(121)  # only zone B's device keeps reporting
    assert device_reading(client, b["device"]).status_code == 200
    alerts_a = client.get(f"/api/alerts?zone_id={zone_a}", headers=ADMIN).json()
    assert any(x["type"] == "sensor_offline" and x["active"] for x in alerts_a)
    # zone B reported again, so any offline alert it had is resolved; zone A's stays active
    assert not any(
        x["type"] == "sensor_offline" and x["active"]
        for x in client.get(f"/api/alerts?zone_id={zone_b}", headers=ADMIN).json()
    )
    blocked = api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_a})
    assert blocked.status_code == 409 and blocked.json()["error"]["code"] == "device_offline"
    assert api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_b}).status_code == 200


def test_leak_in_one_zone_does_not_stop_another(client, clock):
    leaky = make_zone(client, "متسربة")
    fine = make_zone(client, "سليمة")
    for z in (leaky, fine):
        api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": z["zone"]["zone_id"]})
    for step in range(1, 5):
        clock.advance(30)
        device_reading(client, leaky["device"], moisture=40, reservoir_level=80 - step * 2)  # no moisture rise
        device_reading(client, fine["device"], moisture=40 + step * 3, reservoir_level=80 - step * 2)
    assert any(
        a["type"] == "pipe_leak" for a in client.get(f"/api/alerts?zone_id={leaky['zone']['zone_id']}", headers=ADMIN).json()
    )
    assert zone_status(client, leaky["zone"]["zone_id"])["pumps"]["water"]["running"] is False
    assert client.get(f"/api/alerts?zone_id={fine['zone']['zone_id']}", headers=ADMIN).json() == []
    assert zone_status(client, fine["zone"]["zone_id"])["pumps"]["water"]["running"] is True


def test_several_pumps_of_one_kind_need_a_pump_id(client):
    z = make_zone(client, "مضختان")
    second = api(client, "post", "/api/pumps", {"device_id": z["device"]["device_id"], "kind": "water", "zone_id": z["zone"]["zone_id"]})
    assert second.status_code == 201
    body = {"pump": "water", "on": True, "zone_id": z["zone"]["zone_id"]}
    refused = api(client, "post", "/api/pump", body)
    assert refused.status_code == 422 and refused.json()["error"]["code"] == "pump_id_required"
    assert api(client, "post", "/api/pump", {**body, "pump_id": second.json()["pump_id"]}).status_code == 200
    assert api(client, "post", "/api/pump", {**body, "pump_id": 99999}).status_code == 404
    status = zone_status(client, z["zone"]["zone_id"])
    assert len(status["pump_list"]) == 2 and sum(p["running"] for p in status["pump_list"]) == 1


def test_zone_without_plant_has_no_ai_decision(client):
    z = make_zone(client, "بلا نبات", plant=None)
    zid = z["zone"]["zone_id"]
    assert api(client, "post", "/api/mode", {"auto": True, "zone_id": zid}).status_code == 200
    status = zone_status(client, zid)
    assert status["ai_decision"]["code"] == "no_plant" and status["pumps"]["water"]["running"] is False


def test_mock_mode_zones_run_their_own_simulation(make_client, clock):
    c = make_client(device_mode="mock")
    device = register_device(c, "محاكى")
    assert device["simulated"] is True
    pump = api(c, "post", "/api/pumps", {"device_id": device["device_id"], "kind": "water"}).json()
    zone = api(
        c, "post", "/api/zones",
        {"name": "محاكاة 2", "sensor_ids": device["sensor_ids"], "pump_ids": [pump["pump_id"]], "plant_id": "jasmine"},
    ).json()
    clock.advance(2)
    c.get("/api/status", headers=ADMIN)
    status = zone_status(c, zone["zone_id"])
    assert status["device"]["online"] is True
    c.app.state.controller.sims[device["sensor_ids"][0]].state.moisture = 10
    clock.advance(2)
    assert api(c, "post", "/api/mode", {"auto": True, "zone_id": zone["zone_id"]}).status_code == 200
    assert zone_status(c, zone["zone_id"])["pumps"]["water"]["running"] is True
    assert c.get("/api/status", headers=ADMIN).json()["pumps"]["water"]["running"] is False  # main zone idle


# ---------------------------------------------------------------- 4. device registration


def test_register_device_needs_admin_key(client):
    body = {"name": "x"}
    assert client.post("/api/devices", json=body).status_code == 401
    assert client.post("/api/devices", json=body, headers=DEVICE).status_code == 401
    assert client.post("/api/devices", json=body, headers={"X-API-Key": DEVICE_TOKEN}).status_code == 401
    assert client.get("/api/devices").status_code == 401


def test_register_device_returns_id_and_token_once(client):
    device = register_device(client, "حقل الشمال")
    assert device["device_id"].startswith("dev_") and len(device["token"]) >= 32
    assert device["simulated"] is False and len(device["sensor_ids"]) == 1
    listed = client.get("/api/devices", headers=ADMIN).json()
    assert any(d["device_id"] == device["device_id"] for d in listed)
    assert all("token" not in d for d in listed)
    stored = client.app.state.db.query_one("SELECT token_hash FROM devices WHERE id = ?", (device["device_id"],))
    assert stored["token_hash"] != device["token"] and device["token"] not in str(stored)


def test_cannot_register_simulated_device_in_real_mode(client):
    assert api(client, "post", "/api/devices", {"name": "x", "simulated": True}).status_code == 422


def test_devices_are_identified_by_token_not_by_address(client):
    a = register_device(client, "A")
    b = register_device(client, "B")  # every request below comes from the same test client / address
    assert device_reading(client, a, moisture=11).status_code == 200
    assert device_reading(client, b, moisture=77).status_code == 200
    readings = client.app.state.db.query("SELECT device_id, sensor_id, moisture FROM readings WHERE moisture IN (11, 77)")
    by_moisture = {r["moisture"]: r for r in readings}
    assert by_moisture[11]["device_id"] == a["device_id"] and by_moisture[11]["sensor_id"] == a["sensor_ids"][0]
    assert by_moisture[77]["device_id"] == b["device_id"] and by_moisture[77]["sensor_id"] == b["sensor_ids"][0]
    # a device cannot write into another device's sensor, and the payload device_id does not change who it is
    stolen = client.post(
        "/api/device/readings",
        json=good_reading(sensor_id=b["sensor_ids"][0]),
        headers={"X-Device-Token": a["token"]},
    )
    assert stolen.status_code == 403
    spoofed = client.post(
        "/api/device/readings",
        json=good_reading(device_id=b["device_id"], moisture=12),
        headers={"X-Device-Token": a["token"]},
    )
    assert spoofed.status_code == 200
    row = client.app.state.db.query_one("SELECT device_id FROM readings WHERE moisture = 12")
    assert row["device_id"] == a["device_id"]
    assert client.post("/api/device/readings", json=good_reading(), headers={"X-Device-Token": "x" * 40}).status_code == 401


def test_registered_device_commands_only_cover_its_pumps(client):
    z = make_zone(client, "أوامر")
    api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": z["zone"]["zone_id"]})
    mine = client.get("/api/device/commands", headers={"X-Device-Token": z["device"]["token"]}).json()
    assert mine["water"] is True and [p["pump_id"] for p in mine["pumps"]] == [z["pump_id"]]
    main = client.get("/api/device/commands", headers=DEVICE).json()
    assert main["water"] is False


# ---------------------------------------------------------------- 5. plants


def test_plants_start_empty_with_three_templates(make_client):
    c = make_client()
    assert c.get("/api/plants", headers=ADMIN).json() == []
    templates = c.get("/api/plants/templates", headers=ADMIN).json()
    assert [t["id"] for t in templates] == ["bermuda", "jasmine", "damask_rose"]
    assert all(t["template"] is True and t["instantiated"] is False for t in templates)
    assert all("kc" not in t for t in templates)  # no invented Kc values


def test_create_plant_requires_kc(make_client):
    c = make_client()
    base = {"name_ar": "نخيل", "template_id": "bermuda"}
    assert api(c, "post", "/api/plants", base).status_code == 422
    for bad in (0, -1, 2.5, "high"):
        assert api(c, "post", "/api/plants", {**base, "kc": bad}).status_code == 422
    response = api(c, "post", "/api/plants", {**base, "kc": 0.85, "kc_source_note": "FAO-56 جدول 12"})
    assert response.status_code == 201
    plant = response.json()
    assert plant["kc"] == 0.85 and plant["kc_source_note"] == "FAO-56 جدول 12"
    assert plant["id"].startswith("p_") and plant["template_id"] == "bermuda"
    assert plant["moisture_target"] == 55 and plant["nitrogen"] == 45  # copied from the template


def test_create_plant_from_values_or_template_with_overrides(make_client):
    c = make_client()
    values = {"moisture_min": 30, "moisture_target": 50, "nitrogen": 20, "phosphorus": 10, "potassium": 15}
    custom = api(c, "post", "/api/plants", {"name_ar": "نبتة خاصة", "kc": 0.6, **values})
    assert custom.status_code == 201 and custom.json()["template_id"] is None
    assert custom.json()["moisture_min"] == 30
    assert api(c, "post", "/api/plants", {"name_ar": "ناقصة", "kc": 0.6, "moisture_min": 30}).status_code == 422
    mixed = api(c, "post", "/api/plants", {"name_ar": "معدلة", "kc": 0.7, "template_id": "jasmine", "moisture_min": 20})
    assert mixed.status_code == 201
    assert mixed.json()["moisture_min"] == 20 and mixed.json()["moisture_target"] == 60
    assert api(c, "post", "/api/plants", {"name_ar": "x", "kc": 0.7, "template_id": "palm"}).status_code == 404
    inverted = {**values, "moisture_min": 70}
    assert api(c, "post", "/api/plants", {"name_ar": "x", "kc": 0.7, **inverted}).status_code == 422
    assert len(c.get("/api/plants", headers=ADMIN).json()) == 2  # rejected requests created nothing


def test_activating_a_template_creates_a_plant_without_kc_and_kc_can_be_set_later(make_client):
    c = make_client()
    response = select_plant(c, "damask_rose")
    assert "Kc" in response.json()["message_ar"]
    plants = c.get("/api/plants", headers=ADMIN).json()
    assert [(p["id"], p["kc"], p["active"]) for p in plants] == [("damask_rose", None, True)]
    assert c.get("/api/plants/templates", headers=ADMIN).json()[2]["instantiated"] is True
    patched = api(c, "patch", "/api/plants/damask_rose", {"kc": 0.9, "kc_source_note": "مرجع محلي"})
    assert patched.status_code == 200 and patched.json()["kc"] == 0.9
    assert api(c, "patch", "/api/plants/damask_rose", {"kc": 9}).status_code == 422
    assert api(c, "patch", "/api/plants/nothing", {"kc": 0.9}).status_code == 404


def test_zone_uses_a_user_created_plant_for_decisions(client):
    plant = api(
        client, "post", "/api/plants",
        {"name_ar": "عشب مخصص", "kc": 0.7, "moisture_min": 50, "moisture_target": 60, "nitrogen": 10, "phosphorus": 5, "potassium": 5},
    ).json()
    assert select_plant(client, plant["id"]).json()["status"]["active_plant_id"] == plant["id"]
    send_reading(client, moisture=45)  # below this plant's 50 % minimum but above Bermuda's 35 %
    api(client, "post", "/api/mode", {"auto": True})
    assert client.get("/api/status", headers=ADMIN).json()["pumps"]["water"]["running"] is True


# ---------------------------------------------------------------- 6. water need


def need(client: TestClient, zone_id: int) -> dict:
    response = client.get(f"/api/zones/{zone_id}/water-need", headers=ADMIN)
    assert response.status_code == 200, response.text
    return response.json()


def zone_with_kc(client: TestClient, name: str = "ري", kc: float = 0.8, **zone_fields) -> int:
    plant = api(
        client, "post", "/api/plants",
        {"name_ar": f"نبات {name}", "kc": kc, "kc_source_note": "اختبار", "template_id": "bermuda"},
    ).json()
    zone = api(client, "post", "/api/zones", {"name": name, "plant_id": plant["id"], **zone_fields}).json()
    return zone["zone_id"]


def test_water_need_formula(make_client):
    c = make_client()
    zid = zone_with_kc(c, area_m2=100)  # drip: efficiency 0.9, mock ET0 = 6.0 mm/day
    result = need(c, zid)
    assert result["daily_liters"] == pytest.approx(100 * 6.0 * 0.8 / 0.9, abs=0.05) == pytest.approx(533.3, abs=0.05)
    assert result["warnings"] == [] and result["et0_mm"] == 6.0 and result["kc"] == 0.8
    assert result["irrigation_efficiency"] == 0.9 and result["kc_source_note"] == "اختبار"


def test_water_need_uses_the_zone_efficiency(make_client):
    c = make_client()
    sprinkler = zone_with_kc(c, "رذاذ", area_m2=100, irrigation_type="sprinkler")
    assert need(c, sprinkler)["irrigation_efficiency"] == 0.75
    assert need(c, sprinkler)["daily_liters"] == pytest.approx(640.0, abs=0.05)
    patched = api(c, "patch", f"/api/zones/{sprinkler}", {"irrigation_efficiency": 0.5})
    assert patched.status_code == 200
    assert need(c, sprinkler)["daily_liters"] == pytest.approx(960.0, abs=0.05)


def test_water_need_warns_when_area_is_zero(make_client):
    c = make_client()
    zid = zone_with_kc(c, "بلا مساحة", area_m2=0)
    result = need(c, zid)
    assert result["daily_liters"] is None
    warning = next(w for w in result["warnings"] if w["code"] == "area_zero")
    assert "مساحة المنطقة صفر" in warning["message_ar"]
    # the default zone also starts with area 0
    default = c.get("/api/zones", headers=ADMIN).json()[0]["zone_id"]
    assert default != zid and need(c, default)["daily_liters"] is None


def test_water_need_warns_when_kc_is_missing(make_client):
    c = make_client()
    select_plant(c, "bermuda")  # a template-based plant has no Kc until the user sets it
    default = c.get("/api/zones", headers=ADMIN).json()[0]["zone_id"]
    api(c, "patch", f"/api/zones/{default}", {"area_m2": 50})
    result = need(c, default)
    assert result["daily_liters"] is None and result["kc"] is None
    warning = next(w for w in result["warnings"] if w["code"] == "kc_missing")
    assert "Kc" in warning["message_ar"] and "معامل المحصول" in warning["message_ar"]
    assert not any(w["code"] == "area_zero" for w in result["warnings"])
    api(c, "patch", "/api/plants/bermuda", {"kc": 0.85})
    assert need(c, default)["daily_liters"] == pytest.approx(50 * 6.0 * 0.85 / 0.9, abs=0.05)


def test_water_need_warns_without_plant_and_reports_all_problems(make_client):
    c = make_client()
    zid = api(c, "post", "/api/zones", {"name": "فارغة"}).json()["zone_id"]
    codes = {w["code"] for w in need(c, zid)["warnings"]}
    assert codes == {"no_plant", "area_zero"}
    assert api(c, "get", "/api/zones/9999/water-need").status_code == 404


def test_water_need_warns_when_et0_is_unavailable(tmp_path):
    async def no_et0():
        return {
            "available": True, "temperature": 30.0, "humidity": 20.0, "wind_speed": 3.0, "weather_code": 0,
            "condition_ar": "صافٍ", "rain_probability": 0, "et0_mm": None,
        }

    app = create_app(make_settings(tmp_path), clock=FakeClock(), weather_fetcher=no_et0)
    c = TestClient(app)
    try:
        zid = zone_with_kc(c, area_m2=10)
        result = need(c, zid)
        assert result["daily_liters"] is None
        assert [w["code"] for w in result["warnings"]] == ["et0_unavailable"]
    finally:
        app.state.audit.close()
        app.state.db.close()


def test_compute_water_need_pure_function():
    assert compute_water_need(200, 5.0, 0.5, 0.9)["daily_liters"] == pytest.approx(555.6, abs=0.05)
    for kwargs, code in (
        (dict(area_m2=0, et0_mm=5, kc=0.5, efficiency=0.9), "area_zero"),
        (dict(area_m2=None, et0_mm=5, kc=0.5, efficiency=0.9), "area_zero"),
        (dict(area_m2=10, et0_mm=5, kc=None, efficiency=0.9), "kc_missing"),
        (dict(area_m2=10, et0_mm=None, kc=0.5, efficiency=0.9), "et0_unavailable"),
        (dict(area_m2=10, et0_mm=5, kc=0.5, efficiency=0), "efficiency_invalid"),
    ):
        result = compute_water_need(**kwargs)
        assert result["daily_liters"] is None and code in {w["code"] for w in result["warnings"]}


# ---------------------------------------------------------------- 7. per-zone statistics and summary


def run_pump(client: TestClient, zone: dict, seconds: int, clock: FakeClock) -> None:
    zid = zone["zone"]["zone_id"]
    assert api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zid}).status_code == 200
    clock.advance(seconds)
    device_reading(client, zone["device"])
    api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": zid})


def test_zone_stats_and_summary_are_per_zone(client, clock):
    a = make_zone(client, "إحصاء أ")
    b = make_zone(client, "إحصاء ب")
    run_pump(client, a, 60, clock)  # 12 L at the assumed 12 L/min
    stats_a = client.get(f"/api/zones/{a['zone']['zone_id']}/stats?range=daily", headers=ADMIN).json()
    stats_b = client.get(f"/api/zones/{b['zone']['zone_id']}/stats?range=daily", headers=ADMIN).json()
    assert stats_a["zone_id"] == a["zone"]["zone_id"] and stats_a["total_water_liters"] == 12.0
    assert stats_b["total_water_liters"] == 0.0

    summary = client.get("/api/summary?range=daily", headers=ADMIN)
    assert summary.status_code == 200
    data = summary.json()
    by_zone = {z["zone_id"]: z for z in data["zones"]}
    assert len(by_zone) == 3  # the main zone plus the two new ones
    assert by_zone[a["zone"]["zone_id"]]["water_liters"] == 12.0
    assert by_zone[b["zone"]["zone_id"]]["water_liters"] == 0.0
    assert by_zone[a["zone"]["zone_id"]]["name"] == "إحصاء أ"
    assert data["total_water_liters"] == pytest.approx(sum(z["water_liters"] for z in data["zones"]))
    assert set(by_zone[a["zone"]["zone_id"]]) >= {"fertilizer_liters", "nitrogen_g", "phosphorus_g", "potassium_g"}
    assert client.get("/api/summary?range=yearly", headers=ADMIN).status_code == 422
    assert client.get("/api/summary").status_code == 401


def test_summary_lists_fertilizer_per_zone(client, clock):
    assert api(client, "post", "/api/pump", {"pump": "fertilizer", "on": True}).status_code == 200
    clock.advance(120)
    send_reading(client)
    main = next(z for z in client.get("/api/summary?range=daily", headers=ADMIN).json()["zones"] if z["name"] == "الحديقة الرئيسية")
    assert main["fertilizer_liters"] == 1.0  # 2 min at the assumed 0.5 L/min
    assert main["nitrogen_g"] == 20.0 and main["phosphorus_g"] == 10.0 and main["potassium_g"] == 15.0


# ---------------------------------------------------------------- 8. pump flow rate


def test_volumes_are_estimated_until_flow_lpm_is_set(client, clock):
    z = make_zone(client, "تدفق")
    zid = z["zone"]["zone_id"]
    assert client.get("/api/pumps", headers=ADMIN).json()[-1]["flow_lpm"] is None

    run_pump(client, z, 60, clock)
    estimated = client.get(f"/api/zones/{zid}/stats?range=daily", headers=ADMIN).json()
    assert estimated["volumes_estimated"] is True and estimated["estimated_note_ar"]
    assert estimated["points"][-1]["estimated"] is True
    status = zone_status(client, zid)
    assert status["volumes_estimated"] is True
    assert status["pumps"]["water"]["flow_lpm"] is None and status["pumps"]["water"]["flow_estimated"] is True

    # a measured flow: new volumes use it and are no longer estimates
    fresh = make_zone(client, "مقاسة")
    patched = api(client, "patch", f"/api/pumps/{fresh['pump_id']}", {"flow_lpm": 6.0})
    assert patched.status_code == 200 and patched.json()["flow_lpm"] == 6.0 and patched.json()["flow_estimated"] is False
    clock.advance(400)  # let the cooldown of nothing pass; readings below keep the device online
    device_reading(client, fresh["device"])
    run_pump(client, fresh, 60, clock)
    measured = client.get(f"/api/zones/{fresh['zone']['zone_id']}/stats?range=daily", headers=ADMIN).json()
    assert measured["total_water_liters"] == 6.0
    assert measured["volumes_estimated"] is False and measured["estimated_note_ar"] is None
    summary = {z["zone_id"]: z for z in client.get("/api/summary?range=daily", headers=ADMIN).json()["zones"]}
    assert summary[fresh["zone"]["zone_id"]]["volumes_estimated"] is False
    assert summary[zid]["volumes_estimated"] is True
    assert client.get("/api/summary?range=daily", headers=ADMIN).json()["volumes_estimated"] is True


def test_flow_lpm_can_be_cleared_and_is_validated(client):
    z = make_zone(client, "مسح")
    pump_id = z["pump_id"]
    assert api(client, "patch", f"/api/pumps/{pump_id}", {"flow_lpm": 0}).status_code == 422
    assert api(client, "patch", f"/api/pumps/{pump_id}", {"flow_lpm": -3}).status_code == 422
    assert api(client, "patch", f"/api/pumps/{pump_id}", {"flow_lpm": 8.5}).json()["flow_lpm"] == 8.5
    cleared = api(client, "patch", f"/api/pumps/{pump_id}", {"flow_lpm": None})
    assert cleared.json()["flow_lpm"] is None and cleared.json()["flow_estimated"] is True
    assert api(client, "patch", "/api/pumps/99999", {"flow_lpm": 5}).status_code == 404


def test_new_endpoints_require_the_admin_key(client):
    for method, path, body in (
        ("get", "/api/zones", None),
        ("post", "/api/zones", {"name": "x"}),
        ("get", "/api/zones/1/stats", None),
        ("get", "/api/zones/1/water-need", None),
        ("get", "/api/summary", None),
        ("get", "/api/plants/templates", None),
        ("post", "/api/plants", {"name_ar": "x", "kc": 0.5, "template_id": "bermuda"}),
        ("post", "/api/pumps", {"device_id": "x", "kind": "water"}),
        ("patch", "/api/pumps/1", {"flow_lpm": 3}),
        ("post", "/api/sensors", {"device_id": "x", "name": "x"}),
        ("get", "/api/sensors", None),
        ("get", "/api/pumps", None),
    ):
        response = getattr(client, method)(path, json=body) if body is not None else getattr(client, method)(path)
        assert response.status_code == 401, path
