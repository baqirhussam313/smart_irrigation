"""Phase A4: device/sensor/pump management with the user key only, and one definition of "the week" everywhere."""

from __future__ import annotations

import sqlite3

import pytest

from conftest import ADMIN, DEVICE, DEVICE_TOKEN
from db import Database
from test_multizone import api, device_reading, make_zone, register_device

DEVICE_ONLY = {"X-Device-Token": DEVICE_TOKEN}


# ---------------------------------------------------------------- devices


def test_device_can_be_renamed_and_the_token_is_never_listed_again(client):
    created = register_device(client, "حقل الشمال")
    assert created["token"]
    renamed = api(client, "patch", f"/api/devices/{created['device_id']}", {"name": "حقل الجنوب"})
    assert renamed.status_code == 200 and renamed.json()["name"] == "حقل الجنوب"
    assert "token" not in renamed.json()
    listed = api(client, "get", "/api/devices").json()
    assert all("token" not in d and "token_hash" not in d for d in listed)
    assert api(client, "patch", "/api/devices/dev_unknown", {"name": "x"}).status_code == 404
    assert api(client, "patch", f"/api/devices/{created['device_id']}", {"name": ""}).status_code == 422


def test_delete_device_stops_its_pump_first_and_removes_sensors_and_pumps(client):
    made = make_zone(client, "جهاز للحذف")
    zone_id, pump_id = made["zone"]["zone_id"], made["pump_id"]
    device_id = made["device"]["device_id"]
    assert api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id}).status_code == 200
    assert next(p for p in api(client, "get", "/api/pumps").json() if p["pump_id"] == pump_id)["running"] is True

    response = api(client, "delete", f"/api/devices/{device_id}")
    assert response.status_code == 200 and response.json()["pumps_stopped"] == 1

    assert pump_id not in [p["pump_id"] for p in api(client, "get", "/api/pumps").json()]
    assert made["device"]["sensor_ids"][0] not in [s["sensor_id"] for s in api(client, "get", "/api/sensors").json()]
    assert device_id not in [d["device_id"] for d in api(client, "get", "/api/devices").json()]
    # the zone lives on without that hardware
    zone = api(client, "get", f"/api/zones/{zone_id}").json()
    assert zone["pump_ids"] == [] and zone["sensor_ids"] == []
    # the deleted device's token no longer works
    assert device_reading(client, made["device"]).status_code == 401
    assert api(client, "delete", f"/api/devices/{device_id}").status_code == 404


def test_the_main_device_tied_to_the_env_token_cannot_be_deleted(client):
    main = next(d for d in api(client, "get", "/api/devices").json() if d["device_id"] == "dev_default")
    refused = api(client, "delete", f"/api/devices/{main['device_id']}")
    assert refused.status_code == 409 and refused.json()["error"]["code"] == "device_is_legacy"
    assert client.post("/api/device/readings", json={}, headers=DEVICE_ONLY).status_code != 401


# ---------------------------------------------------------------- sensors and pumps


@pytest.mark.parametrize("kind", ["moisture", "npk", "temperature", "water_level"])
def test_sensor_kinds(client, kind):
    device = register_device(client)
    created = api(client, "post", "/api/sensors", {"device_id": device["device_id"], "name": "حساس", "kind": kind})
    assert created.status_code == 201 and created.json()["kind"] == kind


def test_sensor_kind_is_validated_and_defaults_to_moisture(client):
    device = register_device(client)
    bad = api(client, "post", "/api/sensors", {"device_id": device["device_id"], "name": "x", "kind": "ph"})
    assert bad.status_code == 422
    default = api(client, "post", "/api/sensors", {"device_id": device["device_id"], "name": "x"})
    assert default.json()["kind"] == "moisture"
    first = next(s for s in api(client, "get", "/api/sensors").json() if s["sensor_id"] == device["sensor_ids"][0])
    assert first["kind"] == "moisture"


def test_sensor_rename_and_change_kind(client):
    device = register_device(client)
    sensor_id = device["sensor_ids"][0]
    done = api(client, "patch", f"/api/sensors/{sensor_id}", {"name": "جديد", "kind": "npk"})
    assert done.status_code == 200 and done.json()["name"] == "جديد" and done.json()["kind"] == "npk"
    assert api(client, "patch", f"/api/sensors/{sensor_id}", {"kind": "bogus"}).status_code == 422
    assert api(client, "patch", "/api/sensors/99999", {"name": "x"}).status_code == 404


def test_pump_with_flow_rate_rename_and_delete_stops_it(client):
    made = make_zone(client, "مضخة")
    pump_id, zone_id = made["pump_id"], made["zone"]["zone_id"]
    api(client, "patch", f"/api/pumps/{pump_id}", {"name": "مضخة الحديقة", "flow_lpm": 9.5})
    pump = next(p for p in api(client, "get", "/api/pumps").json() if p["pump_id"] == pump_id)
    assert pump["name"] == "مضخة الحديقة" and pump["flow_lpm"] == 9.5

    assert api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id}).status_code == 200
    assert api(client, "delete", f"/api/pumps/{pump_id}").status_code == 204
    assert pump_id not in [p["pump_id"] for p in api(client, "get", "/api/pumps").json()]
    status = api(client, "get", f"/api/zones/{zone_id}/status").json()
    assert status["pump_list"] == []


def test_every_management_endpoint_needs_the_user_key_and_rejects_the_device_token(client):
    made = make_zone(client, "مفتاح")
    device_id, sensor_id, pump_id = made["device"]["device_id"], made["device"]["sensor_ids"][0], made["pump_id"]
    calls = (
        ("post", "/api/devices", {"name": "x"}),
        ("get", "/api/devices", None),
        ("patch", f"/api/devices/{device_id}", {"name": "x"}),
        ("delete", f"/api/devices/{device_id}", None),
        ("post", "/api/sensors", {"device_id": device_id, "name": "x", "kind": "npk"}),
        ("patch", f"/api/sensors/{sensor_id}", {"name": "x"}),
        ("delete", f"/api/sensors/{sensor_id}", None),
        ("post", "/api/pumps", {"device_id": device_id, "kind": "water", "flow_lpm": 5}),
        ("patch", f"/api/pumps/{pump_id}", {"name": "x"}),
        ("delete", f"/api/pumps/{pump_id}", None),
    )
    for method, path, body in calls:
        for headers in ({}, DEVICE_ONLY, {"X-API-Key": DEVICE_TOKEN}):
            response = getattr(client, method)(path, json=body, headers=headers) if body is not None else getattr(
                client, method
            )(path, headers=headers)
            assert response.status_code == 401, (method, path, headers)
    # nothing above changed anything
    assert device_id in [d["device_id"] for d in api(client, "get", "/api/devices").json()]
    assert pump_id in [p["pump_id"] for p in api(client, "get", "/api/pumps").json()]


def test_a_v1_database_gets_the_sensor_kind_column(tmp_path):
    path = tmp_path / "old.db"
    from db import SCHEMA_V1

    conn = sqlite3.connect(path)
    conn.executescript("BEGIN;" + SCHEMA_V1 + "PRAGMA user_version = 1; COMMIT;")
    conn.execute("INSERT INTO devices(id, name, token_hash, created_at) VALUES('d', 'd', 'h', 't')")
    conn.execute("INSERT INTO sensors(device_id, name, created_at) VALUES('d', 's', 't')")
    conn.commit()
    conn.close()
    db = Database(path)
    try:
        assert db.query_one("PRAGMA user_version")["user_version"] == 10  # the current SCHEMA_VERSION
        assert db.query_one("SELECT kind FROM sensors")["kind"] == "moisture"
    finally:
        db.close()


# ---------------------------------------------------------------- one definition of "the week"


def _headline(payload: dict) -> tuple[float, float]:
    return payload["total_water_liters"], payload["water_saved_liters"]


def test_zone_card_status_stats_and_overview_agree_on_water_and_saved(client, clock):
    made = make_zone(client, "أرقام")
    zid = made["zone"]["zone_id"]
    for _ in range(2):
        api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zid})
        clock.advance(120)
        device_reading(client, made["device"])
        api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": zid})
        clock.advance(400)
        device_reading(client, made["device"])

    weekly = api(client, "get", f"/api/zones/{zid}/stats?range=weekly").json()
    daily = api(client, "get", f"/api/zones/{zid}/stats?range=daily").json()
    assert _headline(weekly) == _headline(daily)  # a week is a week, whichever chart is shown
    assert weekly["total_water_liters"] == 48.0

    card = next(z for z in api(client, "get", "/api/summary?range=weekly").json()["zones"] if z["zone_id"] == zid)
    assert (card["water_liters"], card["water_saved_liters"]) == _headline(weekly)

    overview = next(z for z in api(client, "get", "/api/overview").json()["zones"] if z["zone"]["zone_id"] == zid)
    assert (overview["summary"]["water_liters"], overview["summary"]["water_saved_liters"]) == _headline(weekly)
    assert overview["status"]["water_saved_liters"] == weekly["water_saved_liters"]
    assert api(client, "get", f"/api/zones/{zid}/status").json()["water_saved_liters"] == weekly["water_saved_liters"]


def test_main_zone_matches_api_stats(client):
    main = api(client, "get", "/api/zones").json()[0]["zone_id"]
    for rng in ("daily", "weekly"):
        assert _headline(api(client, "get", f"/api/stats?range={rng}").json()) == _headline(
            api(client, "get", f"/api/zones/{main}/stats?range={rng}").json()
        )


def test_only_the_last_seven_days_count_as_the_week(client, clock):
    made = make_zone(client, "أسبوع")
    zid = made["zone"]["zone_id"]
    for _ in range(9):  # nine days of 12 L each
        api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zid})
        clock.advance(60)
        device_reading(client, made["device"])
        api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": zid})
        clock.advance(86400 - 60)
        device_reading(client, made["device"])
    weekly = api(client, "get", f"/api/zones/{zid}/stats?range=weekly").json()
    assert weekly["total_water_liters"] == 6 * 12.0  # today has not run yet, so six days of the seven


def test_weekly_water_never_exceeds_the_pump_daily_caps_times_seven(client, clock):
    made = make_zone(client, "سقف")
    zid = made["zone"]["zone_id"]
    second = api(client, "post", "/api/pumps", {"device_id": made["device"]["device_id"], "kind": "water", "zone_id": zid})
    assert second.status_code == 201
    pump_ids = [made["pump_id"], second.json()["pump_id"]]
    cap_per_day = 300.0 * len(pump_ids)
    for _ in range(9):
        for pump_id in pump_ids:
            for _ in range(4):  # try to run far beyond the 300 L daily cap of each pump
                api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zid, "pump_id": pump_id})
                clock.advance(600)
                device_reading(client, made["device"])
                api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": zid, "pump_id": pump_id})
                clock.advance(310)  # cooldown
                device_reading(client, made["device"])
        clock.advance(86400 - 4 * 2 * 910)
        device_reading(client, made["device"])
    weekly = api(client, "get", f"/api/zones/{zid}/stats?range=weekly").json()
    assert 0 < weekly["total_water_liters"] <= cap_per_day * 7
    card = next(z for z in api(client, "get", "/api/summary?range=weekly").json()["zones"] if z["zone_id"] == zid)
    assert card["water_liters"] <= cap_per_day * 7


def test_seeded_mock_history_respects_the_daily_caps(make_client):
    c = make_client(device_mode="mock")
    for zone in api(c, "get", "/api/summary?range=weekly").json()["zones"]:
        assert zone["water_liters"] <= 300.0 * 7
        assert zone["fertilizer_liters"] <= 3.0 * 7
