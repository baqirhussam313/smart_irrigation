"""Phase C2 / stage 2: real positions of sensors and pumps on the land. Display only, never a decision or a pump."""

from __future__ import annotations

import sqlite3

import pytest

import db as dbmodule
import geo
from conftest import ADMIN
from db import Database
from geo import LatLon
from test_advisor import make_ai_client  # noqa: F401 - the fixture is reused
from test_boundary import BAGHDAD, save_body, square
from test_fieldmap import get_map, start, zone_of
from test_multizone import api, make_zone


def inside(dx: float = 50, dy: float = 50, origin: LatLon = BAGHDAD) -> dict:
    p = geo.Plane(origin).to_latlon((dx, dy))
    return {"latitude": p.lat, "longitude": p.lon}


def drawn_zone(client, name: str = "حقل", side: float = 100, dx: float = 0):
    """A zone with its sensor and pump and a saved 100 m boundary."""
    made = make_zone(client, name)
    zid = made["zone"]["zone_id"]
    ring = square(side, dx=dx)
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(ring), headers=ADMIN).status_code == 200
    return zid, made["zone"]["sensor_ids"][0], made["zone"]["pump_ids"][0]


def put_layout(client, sensors=(), pumps=()):
    body = {
        "sensors": [{"sensor_id": i, **p} for i, p in sensors],
        "pumps": [{"pump_id": i, **p} for i, p in pumps],
    }
    return client.put("/api/map/geo-layout", json=body, headers=ADMIN)


def entry(client, zid: int, group: str, item_id: int) -> dict:
    key = "sensor_id" if group == "sensors" else "pump_id"
    return next(e for e in zone_of(client, zid)[group] if e[key] == item_id)


def test_v7_database_migrates_to_v8_with_null_position_columns(tmp_path):
    path = tmp_path / "v7.db"
    conn = sqlite3.connect(path)
    conn.executescript(
        "BEGIN;" + dbmodule.SCHEMA_V1 + dbmodule.MIGRATION_V2 + dbmodule.MIGRATION_V3 + dbmodule.MIGRATION_V4
        + dbmodule.MIGRATION_V5 + dbmodule.MIGRATION_V6 + dbmodule.MIGRATION_V7 + "PRAGMA user_version = 7; COMMIT;"
    )
    conn.execute("INSERT INTO zones(name, created_at) VALUES('حديقة', 't')")
    conn.execute("INSERT INTO devices(id, name, token_hash, created_at) VALUES('d', 'd', 'h', 't')")
    conn.execute("INSERT INTO sensors(device_id, zone_id, name, created_at) VALUES('d', 1, 's', 't')")
    conn.execute("INSERT INTO pumps(device_id, zone_id, kind, name, created_at) VALUES('d', 1, 'water', 'p', 't')")
    conn.commit()
    conn.close()
    db = Database(path)
    try:
        assert db.query_one("PRAGMA user_version")["user_version"] == 11  # the current SCHEMA_VERSION
        for table in ("sensors", "pumps"):
            row = db.query_one(f"SELECT * FROM {table}")
            assert row["geo_lat"] is None and row["geo_lon"] is None
        with pytest.raises(sqlite3.IntegrityError):
            db.execute("UPDATE sensors SET geo_lat = 91")
    finally:
        db.close()


def test_a_point_inside_the_boundary_is_stored_and_shown_on_the_map(client):
    zid, sensor, pump = drawn_zone(client)
    assert entry(client, zid, "sensors", sensor)["geo"] is None  # not placed yet
    point = inside(30, 70)
    response = put_layout(client, sensors=[(sensor, point)], pumps=[(pump, inside(80, 20))])
    assert response.status_code == 200 and response.json() == {"ok": True, "sensors": 1, "pumps": 1}
    shown = entry(client, zid, "sensors", sensor)["geo"]
    assert shown["latitude"] == pytest.approx(point["latitude"], abs=1e-9)
    assert shown["longitude"] == pytest.approx(point["longitude"], abs=1e-9)
    assert entry(client, zid, "pumps", pump)["geo"] is not None
    body = zone_of(client, zid)
    assert len(body["boundary"]) == 4 and body["land_type"] == "farmland" and body["center_latitude"] is not None


def test_a_point_on_the_edge_counts_as_inside(client):
    zid, sensor, _ = drawn_zone(client)
    corner = geo.Plane(BAGHDAD).to_latlon((0, 0))
    assert put_layout(client, sensors=[(sensor, {"latitude": corner.lat, "longitude": corner.lon})]).status_code == 200


def test_a_point_outside_is_refused_and_a_mixed_batch_writes_nothing(client):
    zid, sensor, pump = drawn_zone(client)
    outside = inside(500, 500)
    refused = put_layout(client, sensors=[(sensor, inside(10, 10))], pumps=[(pump, outside)])
    assert refused.status_code == 422 and refused.json()["error"]["code"] == "position_outside_boundary"
    assert any("؀" <= ch <= "ۿ" for ch in refused.json()["error"]["message"])
    assert entry(client, zid, "sensors", sensor)["geo"] is None  # the valid half was not written either


def test_a_point_inside_another_zones_land_is_still_outside_its_own(client):
    zid, sensor, _ = drawn_zone(client, "أولى", dx=0)
    other, _, _ = drawn_zone(client, "ثانية", dx=300)
    near_other = inside(350, 50)
    assert put_layout(client, sensors=[(sensor, near_other)]).status_code == 422
    assert entry(client, other, "sensors", zone_of(client, other)["sensors"][0]["sensor_id"])["geo"] is None


def test_a_zone_without_a_boundary_cannot_hold_real_positions(client):
    made = make_zone(client, "بلا حدود")
    response = put_layout(client, sensors=[(made["zone"]["sensor_ids"][0], inside())])
    assert response.status_code == 409 and response.json()["error"]["code"] == "zone_without_boundary"


def test_bad_batches(client):
    zid, sensor, pump = drawn_zone(client)
    assert put_layout(client, sensors=[(sensor, inside()), (sensor, inside(20, 20))]).status_code == 422
    assert put_layout(client, sensors=[(99999, inside())]).status_code == 404
    assert put_layout(client, pumps=[(99999, inside())]).status_code == 404
    bad = client.put("/api/map/geo-layout", json={"sensors": [{"sensor_id": sensor, "latitude": 95, "longitude": 1}]}, headers=ADMIN)
    assert bad.status_code == 409 or bad.status_code == 422
    assert client.put("/api/map/geo-layout", json={"sensors": [], "extra": 1}, headers=ADMIN).status_code == 422
    free = api(client, "post", "/api/devices", {"name": "حر"}).json()
    assert put_layout(client, sensors=[(free["sensor_ids"][0], inside())]).status_code == 409  # not in any zone
    assert client.put("/api/map/geo-layout", json={"sensors": [], "pumps": []}).status_code in (401, 403)


def test_a_position_that_falls_outside_after_the_boundary_changes_is_not_shown(client):
    zid, sensor, _ = drawn_zone(client)
    assert put_layout(client, sensors=[(sensor, inside(90, 90))]).status_code == 200
    smaller = square(50)
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(smaller), headers=ADMIN).status_code == 200
    assert entry(client, zid, "sensors", sensor)["geo"] is None
    assert client.delete(f"/api/zones/{zid}/boundary", headers=ADMIN).status_code == 200
    body = zone_of(client, zid)
    assert body["boundary"] is None and entry(client, zid, "sensors", sensor)["geo"] is None


def test_real_positions_leave_the_2d_layout_alone(client):
    zid, sensor, pump = drawn_zone(client)
    before = get_map(client)
    flat = lambda m: [(z["zone_id"], z["layout"], [(s["x"], s["y"]) for s in z["sensors"]], [(p["x"], p["y"]) for p in z["pumps"]]) for z in m["zones"]]  # noqa: E731
    assert put_layout(client, sensors=[(sensor, inside(10, 10))], pumps=[(pump, inside(90, 90))]).status_code == 200
    assert flat(get_map(client)) == flat(before)


def test_real_positions_change_no_pump_state_or_limit_and_the_audit_has_no_coordinates(client, tmp_path):
    zid, sensor, pump = drawn_zone(client, "مضخة")
    assert start(client, zid).status_code == 200
    before = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
    point = inside(33.123456, 66.654321)
    assert put_layout(client, sensors=[(sensor, point)], pumps=[(pump, inside(12.5, 12.5))]).status_code == 200
    after = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
    assert after["running"] is True and before["running"] is True
    for limit in ("max_run_seconds", "cooldown_seconds", "daily_cap_liters", "flow_liters_per_minute"):
        assert after[limit] == before[limit], limit
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert "map_geo_layout" in text
    assert f"{point['latitude']:.5f}" not in text and f"{point['longitude']:.5f}" not in text


def test_gemini_never_sees_real_positions(make_ai_client):
    from test_advisor import FakeGemini, new_plant

    fake = FakeGemini()
    client = make_ai_client(fake)
    ring = square(100)
    assert client.put("/api/zones/1/boundary", json=save_body(ring), headers=ADMIN).status_code == 200
    sensor = client.get("/api/zones/1", headers=ADMIN).json()["sensor_ids"][0]
    point = inside(40, 40)
    assert client.put("/api/map/geo-layout", json={"sensors": [{"sensor_id": sensor, **point}]}, headers=ADMIN).status_code == 200
    plant = new_plant(client)
    client.post(f"/api/plants/{plant['id']}/advice/generate", headers=ADMIN)
    client.get("/api/zones/1/ai-explanation", headers=ADMIN)
    client.get("/api/summary/ai-text", headers=ADMIN)
    assert fake.calls
    for call in fake.calls:
        assert f"{point['latitude']:.4f}" not in call["prompt"] and f"{point['longitude']:.4f}" not in call["prompt"]
        assert "geo" not in call["prompt"].lower()
