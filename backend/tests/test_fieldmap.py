"""Phase C: the 2D field map. Layout is display-only and must never change a decision or a pump."""

from __future__ import annotations

import ast
import json
import sqlite3
from pathlib import Path

import pytest

import db as dbmodule
import rules
from conftest import ADMIN, DEVICE, send_reading
from db import Database
from fieldmap import MAX_BATCH_ZONES, Rect, first_free_slot, moisture_state
from test_multizone import api, make_zone

BACKEND = Path(__file__).resolve().parents[1]


def rect(x, y, w=0.3, h=0.3) -> dict:
    return {"x": x, "y": y, "width": w, "height": h}


def get_map(client) -> dict:
    response = client.get("/api/map", headers=ADMIN)
    assert response.status_code == 200, response.text
    return response.json()


def layouts(client) -> dict[int, dict | None]:
    return {z["zone_id"]: z["layout"] for z in get_map(client)["zones"]}


def zone_of(client, zone_id: int) -> dict:
    return next(z for z in get_map(client)["zones"] if z["zone_id"] == zone_id)


def assert_no_overlap(placed: list[dict]) -> None:
    rects = [Rect(p["x"], p["y"], p["width"], p["height"]) for p in placed]
    for i, a in enumerate(rects):
        assert a.inside_map(), a
        for b in rects[i + 1:]:
            assert not a.overlaps(b), (a, b)


_counter = iter(range(1000))


def make_zones(client, count: int) -> list[int]:
    return [make_zone(client, f"منطقة {next(_counter)}")["zone"]["zone_id"] for _ in range(count)]


# ------------------------------------------------------------------ migration


def test_v5_database_migrates_to_v6_and_keeps_its_data(tmp_path):
    path = tmp_path / "v5.db"
    conn = sqlite3.connect(path)
    conn.executescript(
        "BEGIN;" + dbmodule.SCHEMA_V1 + dbmodule.MIGRATION_V2 + dbmodule.MIGRATION_V3 + dbmodule.MIGRATION_V4
        + dbmodule.MIGRATION_V5 + "PRAGMA user_version = 5; COMMIT;"
    )
    conn.execute("INSERT INTO zones(name, created_at) VALUES('حديقة', 't')")
    conn.execute("INSERT INTO devices(id, name, token_hash, created_at) VALUES('d', 'd', 'h', 't')")
    conn.execute("INSERT INTO sensors(device_id, zone_id, name, created_at) VALUES('d', 1, 's', 't')")
    conn.execute("INSERT INTO pumps(device_id, zone_id, kind, name, created_at) VALUES('d', 1, 'water', 'p', 't')")
    conn.commit()
    conn.close()
    db = Database(path)
    try:
        assert dbmodule.SCHEMA_VERSION == 11
        assert db.query_one("PRAGMA user_version")["user_version"] == 11
        assert db.backup_path is not None and db.backup_path.exists()  # the old file was copied first
        zone = db.query_one("SELECT * FROM zones")
        assert zone["name"] == "حديقة" and zone["layout_x"] is None and zone["layout_w"] is None
        for table in ("sensors", "pumps"):
            row = db.query_one(f"SELECT * FROM {table}")
            assert row["pos_x"] is None and row["pos_y"] is None and row["pos_zone"] is None
        with pytest.raises(sqlite3.IntegrityError):  # the column checks hold even for direct writes
            db.execute("UPDATE zones SET layout_x = 1.5 WHERE id = 1")
        with pytest.raises(sqlite3.IntegrityError):
            db.execute("UPDATE sensors SET pos_y = -0.1 WHERE id = 1")
    finally:
        db.close()


# ------------------------------------------------------------------ authentication


MAP_CALLS = [
    ("get", "/api/map", None),
    ("put", "/api/map/layout", {"zones": []}),
    ("patch", "/api/zones/1/layout", rect(0, 0)),
    ("patch", "/api/sensors/1/position", {"x": 0.5, "y": 0.5}),
    ("patch", "/api/pumps/1/position", {"x": 0.5, "y": 0.5}),
]


@pytest.mark.parametrize("method,path,body", MAP_CALLS)
def test_map_endpoints_need_the_user_key(client, method, path, body):
    kwargs = {"json": body} if body is not None else {}
    assert getattr(client, method)(path, **kwargs).status_code == 401
    assert getattr(client, method)(path, headers={"X-API-Key": "x" * 30}, **kwargs).status_code == 401


@pytest.mark.parametrize("method,path,body", MAP_CALLS)
def test_device_token_is_refused_on_every_map_endpoint(client, method, path, body):
    kwargs = {"json": body} if body is not None else {}
    before = layouts(client)
    assert getattr(client, method)(path, headers=DEVICE, **kwargs).status_code == 401
    assert layouts(client) == before


# ------------------------------------------------------------------ the map and automatic placement


def test_map_without_zones_is_empty(client):
    assert client.delete("/api/zones/1", headers=ADMIN).status_code == 200
    body = get_map(client)
    assert body["zones"] == [] and body["critical_alert"] is False
    assert body["emergency_stop"] == {"active": False, "at": None}


def test_zones_without_layout_are_placed_automatically_without_overlap(client):
    make_zones(client, 6)
    first = layouts(client)
    assert len(first) == 7 and all(v is not None for v in first.values())
    assert_no_overlap(list(first.values()))
    assert layouts(client) == first  # stored: a second read changes nothing
    make_zones(client, 1)
    second = layouts(client)
    assert {k: v for k, v in second.items() if k in first} == first  # a new zone never moves the others
    assert_no_overlap(list(second.values()))


def test_first_free_slot_handles_a_full_map():
    taken = [Rect(0, 0, 1, 1)]
    assert first_free_slot(taken) is None
    assert first_free_slot([]) == Rect(0, 0, 0.3, 0.3)


def test_moisture_state_bands():
    assert moisture_state(None, 30, 60) == "unknown"
    assert moisture_state(40, None, None) == "unknown"
    assert moisture_state(29.9, 30, 60) == "dry"
    assert moisture_state(30, 30, 60) == "ok"
    assert moisture_state(70, 30, 60) == "ok"
    assert moisture_state(70.1, 30, 60) == "wet"


def test_map_zone_describes_state_sensors_pumps_and_alerts(client, clock):
    made = make_zone(client, "شمال")
    zone_id = made["zone"]["zone_id"]
    zone = zone_of(client, zone_id)
    assert zone["name"] == "شمال" and zone["plant_id"] == "bermuda" and zone["plant_name_ar"]
    assert zone["moisture_state"] == "ok" and zone["moisture"] == 45.0
    assert len(zone["sensors"]) == 1 and zone["sensors"][0]["online"] is True
    assert len(zone["pumps"]) == 1 and zone["pumps"][0]["running"] is False
    for item in zone["sensors"] + zone["pumps"]:
        assert 0 <= item["x"] <= 1 and 0 <= item["y"] <= 1
    # dry and wet follow the plant's own band
    device = made["device"]
    dry = zone["moisture_min"] - 5
    wet = zone["moisture_target"] + 20
    for value, expected in ((dry, "dry"), (wet, "wet")):
        clock.advance(1)
        assert client.post(
            "/api/device/readings", json={"moisture": value, "nitrogen": 40, "phosphorus": 25, "potassium": 35},
            headers={"X-Device-Token": device["token"]},
        ).status_code == 200
        assert zone_of(client, zone_id)["moisture_state"] == expected
    # a sensor that stopped talking is offline and the moisture is unknown
    clock.advance(500)
    stale = zone_of(client, zone_id)
    assert stale["sensors"][0]["online"] is False and stale["moisture_state"] == "unknown"


def test_running_pump_alerts_and_emergency_are_reported(client):
    made = make_zone(client, "شرق")
    zone_id = made["zone"]["zone_id"]
    api(client, "patch", f"/api/zones/{zone_id}", {"plant_id": "bermuda"})
    started = api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id})
    assert started.status_code == 200, started.text
    zone = zone_of(client, zone_id)
    assert zone["pumps"][0]["running"] is True
    assert zone["critical_alert"] is False and get_map(client)["critical_alert"] is False
    controller = client.app.state.controller
    controller._raise_alert(zone_id, rules.AlertSignal("sensor_offline", "warning", "حساس منقطع"), controller.clock())
    controller._raise_alert(zone_id, rules.AlertSignal("pipe_leak", "critical", "تسرب"), controller.clock())
    zone = zone_of(client, zone_id)
    assert zone["active_alerts"] == 2 and zone["critical_alert"] is True and get_map(client)["critical_alert"] is True
    assert zone["emergency_stop"]["active"] is False  # a critical alert is not the emergency-stop button
    assert {a["type"] for a in zone["alerts"]} == {"sensor_offline", "pipe_leak"}


# ------------------------------------------------------------------ zone layout validation


def test_patch_zone_layout_saves_and_shows_on_the_map(client):
    response = client.patch("/api/zones/1/layout", json=rect(0.1, 0.2, 0.4, 0.5), headers=ADMIN)
    assert response.status_code == 200, response.text
    assert response.json() == rect(0.1, 0.2, 0.4, 0.5)
    assert layouts(client)[1] == rect(0.1, 0.2, 0.4, 0.5)


@pytest.mark.parametrize(
    "body",
    [
        rect(-0.1, 0),
        rect(0, 1.1),
        rect(0.8, 0.0, 0.3, 0.3),  # x + width > 1
        rect(0.0, 0.8, 0.3, 0.3),  # y + height > 1
        rect(0, 0, 0.01, 0.3),  # too narrow
        rect(0, 0, 0.3, 0),
        {"x": 0, "y": 0, "width": 0.3},  # missing field
        {**rect(0, 0), "extra": 1},
        {**rect(0, 0), "x": "abc"},
        {**rect(0, 0), "x": None},
    ],
)
def test_layout_validation_refuses_bad_rectangles(client, body):
    before = layouts(client)
    response = client.patch("/api/zones/1/layout", json=body, headers=ADMIN)
    assert response.status_code == 422, response.text
    assert response.json()["error"]["code"] == "validation_error"
    assert layouts(client) == before


def test_layout_refuses_nan_and_infinity(client):
    for token in ("NaN", "Infinity"):
        raw = '{"x": %s, "y": 0, "width": 0.3, "height": 0.3}' % token
        response = client.patch(
            "/api/zones/1/layout", content=raw, headers={**ADMIN, "Content-Type": "application/json"}
        )
        assert response.status_code == 422


def test_overlap_is_refused_but_touching_edges_are_fine(client):
    second = make_zone(client, "ثانية")["zone"]["zone_id"]
    assert client.patch("/api/zones/1/layout", json=rect(0, 0, 0.5, 0.5), headers=ADMIN).status_code == 200
    clash = client.patch(f"/api/zones/{second}/layout", json=rect(0.4, 0.4, 0.3, 0.3), headers=ADMIN)
    assert clash.status_code == 409 and clash.json()["error"]["code"] == "layout_overlap"
    assert "تتداخلان" in clash.json()["error"]["message"]
    assert layouts(client)[second] != rect(0.4, 0.4, 0.3, 0.3)
    assert client.patch(f"/api/zones/{second}/layout", json=rect(0.5, 0, 0.3, 0.3), headers=ADMIN).status_code == 200


def test_resizing_a_zone_over_itself_is_not_an_overlap(client):
    assert client.patch("/api/zones/1/layout", json=rect(0.1, 0.1, 0.3, 0.3), headers=ADMIN).status_code == 200
    assert client.patch("/api/zones/1/layout", json=rect(0.1, 0.1, 0.5, 0.5), headers=ADMIN).status_code == 200


def test_unknown_zone_is_404(client):
    response = client.patch("/api/zones/99/layout", json=rect(0, 0), headers=ADMIN)
    assert response.status_code == 404 and response.json()["error"]["code"] == "zone_not_found"


# ------------------------------------------------------------------ sensor and pump positions


def test_positions_are_saved_inside_the_zone_and_validated(client):
    made = make_zone(client, "وسط")
    zone_id, pump_id = made["zone"]["zone_id"], made["pump_id"]
    sensor_id = made["device"]["sensor_ids"][0]
    sensor = client.patch(f"/api/sensors/{sensor_id}/position", json={"x": 0.2, "y": 0.8}, headers=ADMIN)
    assert sensor.status_code == 200 and sensor.json() == {"sensor_id": sensor_id, "zone_id": zone_id, "x": 0.2, "y": 0.8}
    pump = client.patch(f"/api/pumps/{pump_id}/position", json={"x": 0.9, "y": 0.1}, headers=ADMIN)
    assert pump.status_code == 200
    zone = zone_of(client, zone_id)
    assert (zone["sensors"][0]["x"], zone["sensors"][0]["y"]) == (0.2, 0.8)
    assert (zone["pumps"][0]["x"], zone["pumps"][0]["y"]) == (0.9, 0.1)
    for bad in ({"x": 1.2, "y": 0.5}, {"x": 0.5, "y": -0.1}, {"x": 0.5}, {"x": 0.5, "y": 0.5, "z": 1}):
        assert client.patch(f"/api/sensors/{sensor_id}/position", json=bad, headers=ADMIN).status_code == 422
        assert client.patch(f"/api/pumps/{pump_id}/position", json=bad, headers=ADMIN).status_code == 422
    assert client.patch("/api/sensors/999/position", json={"x": 0.5, "y": 0.5}, headers=ADMIN).status_code == 404
    assert client.patch("/api/pumps/999/position", json={"x": 0.5, "y": 0.5}, headers=ADMIN).status_code == 404


def test_item_without_a_zone_cannot_be_placed_and_moving_it_drops_its_position(client):
    first = make_zone(client, "أ")
    other = make_zone(client, "ب")
    sensor_id, pump_id = first["device"]["sensor_ids"][0], first["pump_id"]
    assert client.patch(f"/api/pumps/{pump_id}/position", json={"x": 0.9, "y": 0.9}, headers=ADMIN).status_code == 200
    # move the pump to the other zone: the old position was drawn for another rectangle, so it is forgotten
    assert api(client, "patch", f"/api/pumps/{pump_id}", {"zone_id": other["zone"]["zone_id"]}).status_code == 200
    moved = next(p for p in zone_of(client, other["zone"]["zone_id"])["pumps"] if p["pump_id"] == pump_id)
    assert (moved["x"], moved["y"]) != (0.9, 0.9)
    # an item in no zone cannot be placed
    assert api(client, "patch", f"/api/zones/{first['zone']['zone_id']}", {"sensor_ids": []}).status_code == 200
    refused = client.patch(f"/api/sensors/{sensor_id}/position", json={"x": 0.5, "y": 0.5}, headers=ADMIN)
    assert refused.status_code == 409 and refused.json()["error"]["code"] == "not_in_zone"


def test_deleting_a_zone_removes_it_from_the_map(client):
    zone_id = make_zone(client, "مؤقتة")["zone"]["zone_id"]
    layouts(client)
    assert client.delete(f"/api/zones/{zone_id}", headers=ADMIN).status_code == 200
    assert zone_id not in layouts(client)


# ------------------------------------------------------------------ the batch (PUT /api/map/layout)


def snapshot(client) -> str:
    return json.dumps(get_map(client)["zones"], sort_keys=True, default=str)


def test_batch_saves_zones_sensors_and_pumps_together(client):
    made = make_zone(client, "ج")
    zone_id = made["zone"]["zone_id"]
    sensor_id, pump_id = made["device"]["sensor_ids"][0], made["pump_id"]
    body = {
        "zones": [{"zone_id": 1, **rect(0, 0, 0.4, 0.4)}, {"zone_id": zone_id, **rect(0.5, 0.5, 0.4, 0.4)}],
        "sensors": [{"sensor_id": sensor_id, "x": 0.1, "y": 0.2}],
        "pumps": [{"pump_id": pump_id, "x": 0.3, "y": 0.4}],
    }
    response = client.put("/api/map/layout", json=body, headers=ADMIN)
    assert response.status_code == 200, response.text
    assert response.json() == {"ok": True, "zones": 2, "sensors": 1, "pumps": 1}
    assert layouts(client) == {1: rect(0, 0, 0.4, 0.4), zone_id: rect(0.5, 0.5, 0.4, 0.4)}
    zone = zone_of(client, zone_id)
    assert (zone["sensors"][0]["x"], zone["sensors"][0]["y"]) == (0.1, 0.2)
    assert (zone["pumps"][0]["x"], zone["pumps"][0]["y"]) == (0.3, 0.4)


def test_batch_can_swap_two_zones(client):
    other = make_zone(client, "د")["zone"]["zone_id"]
    layouts(client)
    assert client.put("/api/map/layout", json={"zones": [
        {"zone_id": 1, **rect(0, 0, 0.4, 0.4)}, {"zone_id": other, **rect(0.5, 0, 0.4, 0.4)}]}, headers=ADMIN).status_code == 200
    # the final state is valid even though moving one at a time would overlap
    swapped = {"zones": [{"zone_id": 1, **rect(0.5, 0, 0.4, 0.4)}, {"zone_id": other, **rect(0, 0, 0.4, 0.4)}]}
    assert client.put("/api/map/layout", json=swapped, headers=ADMIN).status_code == 200
    assert layouts(client)[1] == rect(0.5, 0, 0.4, 0.4) and layouts(client)[other] == rect(0, 0, 0.4, 0.4)


def test_batch_with_one_overlap_changes_nothing(client):
    other = make_zone(client, "هـ")["zone"]["zone_id"]
    layouts(client)
    before = snapshot(client)
    body = {"zones": [{"zone_id": 1, **rect(0, 0, 0.5, 0.5)}, {"zone_id": other, **rect(0.2, 0.2, 0.5, 0.5)}]}
    response = client.put("/api/map/layout", json=body, headers=ADMIN)
    assert response.status_code == 409 and response.json()["error"]["code"] == "layout_overlap"
    assert snapshot(client) == before


def test_batch_overlapping_an_unlisted_zone_changes_nothing(client):
    other = make_zone(client, "و")["zone"]["zone_id"]
    assert client.patch("/api/zones/1/layout", json=rect(0, 0, 0.5, 0.5), headers=ADMIN).status_code == 200
    before = snapshot(client)
    body = {"zones": [{"zone_id": other, **rect(0.4, 0.4, 0.3, 0.3)}]}
    assert client.put("/api/map/layout", json=body, headers=ADMIN).status_code == 409
    assert snapshot(client) == before


@pytest.mark.parametrize(
    "extra,status,code",
    [
        ({"sensors": [{"sensor_id": 999, "x": 0.5, "y": 0.5}]}, 404, "sensor_not_found"),
        ({"pumps": [{"pump_id": 999, "x": 0.5, "y": 0.5}]}, 404, "pump_not_found"),
        ({"zones": [{"zone_id": 99, **rect(0.6, 0.6)}]}, 404, "zone_not_found"),
    ],
)
def test_batch_with_a_missing_item_changes_nothing(client, extra, status, code):
    made = make_zone(client, "ز")
    zone_id = made["zone"]["zone_id"]
    layouts(client)
    before = snapshot(client)
    good_zone = {"zone_id": zone_id, **rect(0.6, 0.6, 0.3, 0.3)}
    body = {"zones": [good_zone, *extra.get("zones", [])], **{k: v for k, v in extra.items() if k != "zones"}}
    response = client.put("/api/map/layout", json=body, headers=ADMIN)
    assert response.status_code == status and response.json()["error"]["code"] == code
    assert snapshot(client) == before  # the valid zone in the same batch was not applied either


def test_batch_with_an_unplaceable_sensor_changes_nothing(client):
    made = make_zone(client, "ح")
    zone_id, sensor_id = made["zone"]["zone_id"], made["device"]["sensor_ids"][0]
    layouts(client)
    assert api(client, "patch", f"/api/zones/{zone_id}", {"sensor_ids": []}).status_code == 200
    before = snapshot(client)
    body = {"zones": [{"zone_id": zone_id, **rect(0.6, 0.6)}], "sensors": [{"sensor_id": sensor_id, "x": 0.5, "y": 0.5}]}
    response = client.put("/api/map/layout", json=body, headers=ADMIN)
    assert response.status_code == 409 and response.json()["error"]["code"] == "not_in_zone"
    assert snapshot(client) == before


def test_batch_size_is_capped_and_ids_must_be_unique(client):
    too_many = [{"zone_id": i + 1, **rect(0, 0, 0.05, 0.05)} for i in range(MAX_BATCH_ZONES + 1)]
    response = client.put("/api/map/layout", json={"zones": too_many}, headers=ADMIN)
    assert response.status_code == 422 and response.json()["error"]["code"] == "validation_error"
    twice = {"zones": [{"zone_id": 1, **rect(0, 0)}, {"zone_id": 1, **rect(0.5, 0.5)}]}
    dup = client.put("/api/map/layout", json=twice, headers=ADMIN)
    assert dup.status_code == 422 and dup.json()["error"]["code"] == "duplicate_ids"
    too_many_sensors = {"sensors": [{"sensor_id": 1, "x": 0, "y": 0}] * 201}
    assert client.put("/api/map/layout", json=too_many_sensors, headers=ADMIN).status_code == 422


def test_batch_exactly_at_the_cap_is_accepted(client):
    make_zones(client, 3)
    boxes = [{"zone_id": i + 1, **rect((i % 20) * 0.05, (i // 20) * 0.05, 0.05, 0.05)} for i in range(4)]
    assert client.put("/api/map/layout", json={"zones": boxes}, headers=ADMIN).status_code == 200


# ------------------------------------------------------------------ emergency-stop state (separate from critical alerts)


def fresh(client, *made) -> None:
    """A new reading from each zone's device, so it is not offline after the clock jumped ahead."""
    for m in made:
        client.post("/api/device/readings", json={"moisture": 45, "nitrogen": 40, "phosphorus": 25, "potassium": 35},
                    headers={"X-Device-Token": m["device"]["token"]})


def start(client, zone_id: int):
    return api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id})


def test_zone_emergency_stop_shows_until_a_pump_of_the_zone_runs_again(client, clock):
    ma, mb = make_zone(client, "طوارئ أ"), make_zone(client, "طوارئ ب")
    a, b = ma["zone"]["zone_id"], mb["zone"]["zone_id"]
    assert get_map(client)["emergency_stop"] == {"active": False, "at": None}
    assert start(client, a).status_code == 200 and start(client, b).status_code == 200
    assert client.post("/api/pump/stop-all", json={"zone_id": a}, headers=ADMIN).status_code == 200
    stopped = zone_of(client, a)["emergency_stop"]
    assert stopped["active"] is True and stopped["at"] is not None
    assert zone_of(client, b)["emergency_stop"]["active"] is False  # only zone a was stopped
    assert zone_of(client, b)["pumps"][0]["running"] is True
    assert get_map(client)["emergency_stop"]["active"] is False  # not the global button
    assert zone_of(client, a)["critical_alert"] is False and zone_of(client, a)["active_alerts"] == 0
    clock.advance(400)  # past the cooldown
    fresh(client, ma, mb)
    assert start(client, a).status_code == 200
    assert zone_of(client, a)["emergency_stop"]["active"] is False  # it ran again


def test_global_emergency_stop_marks_every_zone_and_the_map(client, clock):
    ma, mb = make_zone(client, "عام أ"), make_zone(client, "عام ب")
    a, b = ma["zone"]["zone_id"], mb["zone"]["zone_id"]
    assert start(client, a).status_code == 200
    assert client.post("/api/pump/stop-all", headers=ADMIN).status_code == 200
    body = get_map(client)
    assert body["emergency_stop"]["active"] is True and body["critical_alert"] is False
    assert all(z["emergency_stop"]["active"] for z in body["zones"] if z["pumps"])
    assert zone_of(client, b)["emergency_stop"]["at"] == body["emergency_stop"]["at"]
    clock.advance(400)
    fresh(client, ma, mb)
    assert start(client, a).status_code == 200  # one pump runs again: the global hold ends, zone b still shows its stop
    after = get_map(client)
    assert after["emergency_stop"]["active"] is False
    assert zone_of(client, a)["emergency_stop"]["active"] is False
    assert zone_of(client, b)["emergency_stop"]["active"] is True


def test_emergency_stop_state_survives_a_restart(client, tmp_path, clock):
    from fastapi.testclient import TestClient

    from conftest import make_settings
    from main import create_app

    a = make_zone(client, "إعادة")["zone"]["zone_id"]
    assert client.post("/api/pump/stop-all", headers=ADMIN).status_code == 200
    assert get_map(client)["emergency_stop"]["active"] is True
    client.app.state.audit.close()
    client.app.state.db.close()
    again = TestClient(create_app(make_settings(tmp_path), clock=clock), raise_server_exceptions=False)
    try:
        zones = again.get("/api/map", headers=ADMIN).json()["zones"]
        assert next(z for z in zones if z["zone_id"] == a)["emergency_stop"]["active"]
    finally:
        again.app.state.audit.close()
        again.app.state.db.close()
        again.close()


@pytest.mark.parametrize("zone_scoped", [False, True])
def test_a_failing_meta_write_never_fails_or_undoes_the_emergency_stop(client, monkeypatch, zone_scoped):
    zone_id = make_zone(client, "فشل الكتابة")["zone"]["zone_id"]
    other = make_zone(client, "أخرى")["zone"]["zone_id"]
    assert start(client, zone_id).status_code == 200 and start(client, other).status_code == 200
    controller = client.app.state.controller

    def broken(key, value):
        raise sqlite3.OperationalError("disk I/O error")

    monkeypatch.setattr(controller.store, "meta_set", broken)
    body = {"zone_id": zone_id} if zone_scoped else None
    response = client.post("/api/pump/stop-all", json=body, headers=ADMIN) if body else client.post("/api/pump/stop-all", headers=ADMIN)
    assert response.status_code == 200, response.text
    assert response.json()["ok"] is True
    stopped = [zone_id] if zone_scoped else [zone_id, other]
    for zid in stopped:
        pump = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
        assert pump["running"] is False and pump["last_stop_reason"] == "emergency_stop"
        row = client.app.state.db.query_one("SELECT running, last_stop_reason FROM pumps WHERE id = ?", (pump["pump_id"],))
        assert row["running"] == 0 and row["last_stop_reason"] == "emergency_stop"  # the stop was committed, not rolled back
    if zone_scoped:
        still = client.get(f"/api/zones/{other}/status", headers=ADMIN).json()["pump_list"][0]
        assert still["running"] is True  # a zone stop still touches only that zone
    client.app.state.audit.close()
    assert "pump_stop_all" in (Path(client.app.state.settings.log_file)).read_text(encoding="utf-8")


def test_emergency_stop_still_stops_the_pump_and_keeps_its_reason(client):
    zone_id = make_zone(client, "سجل")["zone"]["zone_id"]
    assert start(client, zone_id).status_code == 200
    assert client.post("/api/pump/stop-all", json={"zone_id": zone_id}, headers=ADMIN).status_code == 200
    pump = client.get(f"/api/zones/{zone_id}/status", headers=ADMIN).json()["pump_list"][0]
    assert pump["running"] is False and pump["last_stop_reason"] == "emergency_stop"


# ------------------------------------------------------------------ emergency stop in AI auto mode


def dry(client, *made) -> None:
    """A fresh, very dry reading from each zone's device, so the AI wants to irrigate."""
    for m in made:
        assert client.post(
            "/api/device/readings", json={"moisture": 10, "nitrogen": 40, "phosphorus": 25, "potassium": 35},
            headers={"X-Device-Token": m["device"]["token"]},
        ).status_code == 200


def go_auto(client, *made) -> list[int]:
    """Two dry zones in AI auto mode with their pumps running."""
    dry(client, *made)
    ids = []
    for m in made:
        zid = m["zone"]["zone_id"]
        assert client.post("/api/mode", json={"auto": True, "zone_id": zid}, headers=ADMIN).status_code == 200
        pump = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
        assert pump["running"] is True, "the AI should have started irrigation"
        ids.append(zid)
    return ids


def zone_state(client, zid: int) -> dict:
    status = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()
    return {"auto": status["auto_mode"], "pump": status["pump_list"][0], "ai": status["ai_decision"]["code"]}


def let_time_pass(client, clock, seconds: int, *made) -> None:
    """Moves the clock in steps (keeping the devices online and the soil dry) and lets the server tick."""
    for _ in range(seconds // 60):
        clock.advance(60)
        dry(client, *made)
        client.get("/api/status", headers=ADMIN)


def test_zone_emergency_stop_in_auto_mode_stops_disables_auto_and_nothing_restarts(client, clock, tmp_path):
    ma, mb = make_zone(client, "تلقائي أ"), make_zone(client, "تلقائي ب")
    a, b = go_auto(client, ma, mb)
    response = client.post("/api/pump/stop-all", json={"zone_id": a}, headers=ADMIN)
    assert response.status_code == 200
    assert "تعطيل الري التلقائي" in response.json()["message_ar"]
    stopped = zone_state(client, a)
    assert stopped["pump"]["running"] is False and stopped["pump"]["last_stop_reason"] == "emergency_stop"
    assert stopped["auto"] is False and stopped["ai"] == "emergency_stop"
    other = zone_state(client, b)
    assert other["auto"] is True and other["pump"]["running"] is True  # a zone stop touches only that zone
    # Well past the 5 minute cooldown the AI must not bring the pump back (before this fix it did, at +300 s).
    let_time_pass(client, clock, 600, ma, mb)
    after = zone_state(client, a)
    assert after["pump"]["running"] is False and after["auto"] is False
    # Only an explicit action turns auto mode on again.
    assert client.post("/api/mode", json={"auto": True, "zone_id": a}, headers=ADMIN).json()["ok"] is True
    assert zone_state(client, a)["auto"] is True
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert "emergency_stop" in text and "auto_disabled" in text


def test_global_emergency_stop_in_auto_mode_disables_auto_everywhere(client, clock):
    ma, mb = make_zone(client, "كل أ"), make_zone(client, "كل ب")
    a, b = go_auto(client, ma, mb)
    assert client.post("/api/pump/stop-all", headers=ADMIN).status_code == 200
    for zid in (a, b):
        state = zone_state(client, zid)
        assert state["auto"] is False and state["pump"]["running"] is False and state["ai"] == "emergency_stop"
    let_time_pass(client, clock, 600, ma, mb)
    for zid in (a, b):
        assert zone_state(client, zid)["pump"]["running"] is False


def test_the_map_shows_the_red_state_for_both_kinds_of_stop_in_auto_mode(client, clock):
    ma, mb = make_zone(client, "خريطة أ"), make_zone(client, "خريطة ب")
    a, b = go_auto(client, ma, mb)
    client.post("/api/pump/stop-all", json={"zone_id": a}, headers=ADMIN)
    body = get_map(client)
    assert zone_of(client, a)["emergency_stop"]["active"] is True
    assert zone_of(client, b)["emergency_stop"]["active"] is False
    assert body["emergency_stop"]["active"] is False
    let_time_pass(client, clock, 600, ma, mb)
    assert zone_of(client, a)["emergency_stop"]["active"] is True  # still shown: nothing restarted it
    client.post("/api/pump/stop-all", headers=ADMIN)
    body = get_map(client)
    assert body["emergency_stop"]["active"] is True
    assert all(z["emergency_stop"]["active"] for z in body["zones"] if z["pumps"])
    let_time_pass(client, clock, 600, ma, mb)
    assert get_map(client)["emergency_stop"]["active"] is True


def test_emergency_stop_changes_no_pump_limit(client, clock):
    ma = make_zone(client, "حدود")
    (a,) = go_auto(client, ma)
    before = zone_state(client, a)["pump"]
    client.post("/api/pump/stop-all", json={"zone_id": a}, headers=ADMIN)
    after = zone_state(client, a)["pump"]
    for limit in ("max_run_seconds", "cooldown_seconds", "daily_cap_liters", "flow_liters_per_minute"):
        assert after[limit] == before[limit], limit
    assert after["cooldown_remaining_seconds"] == after["cooldown_seconds"]  # the mandatory cooldown still applies
    manual = api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": a})
    assert manual.status_code == 409 and manual.json()["error"]["code"] == "cooldown_active"


def test_emergency_stop_in_manual_mode_is_unchanged(client, tmp_path):
    made = make_zone(client, "يدوي")
    zid = made["zone"]["zone_id"]
    assert start(client, zid).status_code == 200
    response = client.post("/api/pump/stop-all", json={"zone_id": zid}, headers=ADMIN)
    assert response.status_code == 200 and "تعطيل" not in response.json()["message_ar"]
    state = zone_state(client, zid)
    assert state["auto"] is False and state["pump"]["running"] is False and state["ai"] != "emergency_stop"


def test_a_failure_to_disable_auto_never_fails_or_undoes_the_stop(client, monkeypatch):
    ma = make_zone(client, "فشل التعطيل")
    (a,) = go_auto(client, ma)
    controller = client.app.state.controller

    def broken(zone_id, **fields):
        raise sqlite3.OperationalError("disk I/O error")

    monkeypatch.setattr(controller.store, "update_zone", broken)
    response = client.post("/api/pump/stop-all", json={"zone_id": a}, headers=ADMIN)
    assert response.status_code == 200, response.text
    monkeypatch.undo()
    pump = zone_state(client, a)["pump"]
    assert pump["running"] is False and pump["last_stop_reason"] == "emergency_stop"
    row = client.app.state.db.query_one("SELECT running FROM pumps WHERE id = ?", (pump["pump_id"],))
    assert row["running"] == 0  # the stop was committed


# ------------------------------------------------------------------ the layout never touches irrigation


def test_layout_changes_leave_decisions_and_pump_limits_alone(client):
    made = make_zone(client, "ط")
    zone_id, pump_id = made["zone"]["zone_id"], made["pump_id"]

    def control_state() -> dict:
        status = client.get(f"/api/zones/{zone_id}/status", headers=ADMIN).json()
        status.pop("server_time", None)
        return status

    before = control_state()
    sensor_id = made["device"]["sensor_ids"][0]
    client.patch(f"/api/zones/{zone_id}/layout", json=rect(0.1, 0.1, 0.4, 0.4), headers=ADMIN)
    client.patch(f"/api/sensors/{sensor_id}/position", json={"x": 0.9, "y": 0.9}, headers=ADMIN)
    client.patch(f"/api/pumps/{pump_id}/position", json={"x": 0.1, "y": 0.1}, headers=ADMIN)
    client.put("/api/map/layout", json={"zones": [{"zone_id": zone_id, **rect(0.5, 0.5, 0.4, 0.4)}]}, headers=ADMIN)
    get_map(client)
    assert control_state() == before  # same pumps, limits, decision, alerts
    first = api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id})
    assert first.status_code == 200
    api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": zone_id})
    again = api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zone_id})
    assert again.status_code == 409 and again.json()["error"]["code"] == "cooldown_active"  # the safety rules still hold


def _imports(path: Path) -> set[str]:
    names: set[str] = set()
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
        if isinstance(node, ast.Import):
            names |= {a.name.split(".")[0] for a in node.names}
        elif isinstance(node, ast.ImportFrom) and node.module:
            names.add(node.module.split(".")[0])
    return names


@pytest.mark.parametrize("module", ["controller.py", "rules.py", "store.py", "mock_device.py", "water.py", "stats.py", "db.py", "advisor.py"])
def test_pump_and_decision_code_never_imports_the_map(module):
    assert "fieldmap" not in _imports(BACKEND / module)


def test_the_map_module_imports_no_pump_code():
    assert not {"controller", "rules", "mock_device"} & _imports(BACKEND / "fieldmap.py")


# ------------------------------------------------------------------ audit


def test_every_map_write_is_in_the_audit_log(client, tmp_path):
    made = make_zone(client, "ي")
    zone_id = made["zone"]["zone_id"]
    client.patch(f"/api/zones/{zone_id}/layout", json=rect(0.6, 0.6), headers=ADMIN)
    client.patch(f"/api/sensors/{made['device']['sensor_ids'][0]}/position", json={"x": 0.5, "y": 0.5}, headers=ADMIN)
    client.patch(f"/api/pumps/{made['pump_id']}/position", json={"x": 0.5, "y": 0.5}, headers=ADMIN)
    client.put("/api/map/layout", json={"zones": [{"zone_id": zone_id, **rect(0.6, 0.6)}]}, headers=ADMIN)
    get_map(client)
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    for action in ("map_zone_layout", "map_position_sensor", "map_position_pump", "map_layout_batch", "map_autolayout"):
        assert action in text, action
    assert ADMIN["X-API-Key"] not in text
