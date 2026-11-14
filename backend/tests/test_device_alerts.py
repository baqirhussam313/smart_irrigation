"""Device alerts: offline device, silent sensor, low battery voltage (configurable), and the v10 migration."""

from __future__ import annotations

import ast
import sqlite3
from pathlib import Path

import db as dbmodule
import device_health
from conftest import ADMIN, DEVICE, send_reading
from db import Database
from test_multizone import api

BACKEND = Path(__file__).resolve().parents[1]


def active(client, alert_type: str) -> list[dict]:
    return [a for a in client.get("/api/alerts", headers=ADMIN).json() if a["type"] == alert_type and a["active"]]


def tick(client) -> None:
    client.app.state.controller.tick()


# ---------------------------------------------------------------- battery voltage


def test_low_battery_voltage_raises_an_alert_and_a_good_value_resolves_it(client):
    assert send_reading(client, battery_v=3.1).status_code == 200
    [alert] = active(client, "low_battery_voltage")
    assert "3.10 فولت" in alert["message_ar"] and "3.30" in alert["message_ar"]
    assert send_reading(client, battery_v=3.9).status_code == 200
    assert active(client, "low_battery_voltage") == []


def test_the_voltage_threshold_is_configurable(make_client):
    c = make_client(low_battery_volts=3.7)
    assert c.post("/api/device/readings", json={"moisture": 40, "nitrogen": 1, "phosphorus": 1, "potassium": 1,
                                                 "battery_v": 3.6}, headers=DEVICE).status_code == 200
    assert active(c, "low_battery_voltage")


def test_a_reading_without_voltage_leaves_the_alert_as_it_was(client):
    send_reading(client, battery_v=3.0)
    send_reading(client)  # older firmware: no battery_v
    assert active(client, "low_battery_voltage")


def test_impossible_voltages_are_refused(client):
    for bad in (-1, 31, "3.3", True):
        assert send_reading(client, battery_v=bad).status_code == 422, bad


def test_the_voltage_is_stored_with_the_reading(client):
    send_reading(client, battery_v=3.95)
    row = client.app.state.db.query_one("SELECT battery_v FROM readings ORDER BY id DESC LIMIT 1")
    assert row["battery_v"] == 3.95


# ---------------------------------------------------------------- offline device, silent sensor


def test_a_device_that_stops_talking_raises_device_offline_and_coming_back_resolves_it(client, clock):
    tick(client)
    assert active(client, "device_offline") == []
    clock.advance(121)  # past sensor_offline_seconds
    tick(client)
    [alert] = active(client, "device_offline")
    assert "جهاز غير متصل" in alert["message_ar"] and "دقيقة" in alert["message_ar"]
    send_reading(client)
    tick(client)
    assert active(client, "device_offline") == []


def test_a_sensor_that_sends_nothing_while_its_device_is_online_raises_sensor_silent(client, clock):
    zone = api(client, "get", "/api/zones").json()[0]
    device_id = client.get("/api/sensors", headers=ADMIN).json()[0]["device_id"]
    quiet = api(client, "post", "/api/sensors", {"device_id": device_id, "name": "حساس صامت", "zone_id": zone["zone_id"]})
    assert quiet.status_code == 201, quiet.text
    for _ in range(3):  # the first sensor keeps reporting, so the device is online
        clock.advance(60)
        send_reading(client)
        tick(client)
    [alert] = active(client, "sensor_silent")
    assert "حساس صامت" in alert["message_ar"]
    assert active(client, "device_offline") == []
    send_reading(client, sensor_id=quiet.json()["sensor_id"])
    tick(client)
    assert active(client, "sensor_silent") == []


def test_a_failing_health_check_never_breaks_the_tick(client, monkeypatch):
    def boom(*_args, **_kwargs):
        raise RuntimeError("x")

    monkeypatch.setattr(device_health, "offline_devices", boom)
    tick(client)  # no exception: the control loop goes on
    assert client.get("/api/status", headers=ADMIN).status_code == 200


def test_mock_low_battery_scenario_also_reports_the_voltage(make_client):
    c = make_client(device_mode="mock")
    c.post("/api/mock/scenario", json={"scenario": "low_battery"}, headers=ADMIN)
    for _ in range(3):
        c.app.state.controller.tick()
    assert active(c, "low_battery_voltage")


# ---------------------------------------------------------------- migration v9 -> v10


def _v9_database(path: Path) -> None:
    conn = sqlite3.connect(path)
    script = dbmodule.SCHEMA_V1 + "".join(
        getattr(dbmodule, f"MIGRATION_V{v}") for v in range(2, 10)
    )
    conn.executescript("BEGIN;" + script + "PRAGMA user_version = 9; COMMIT;")
    conn.execute("INSERT INTO zones(name, created_at) VALUES('حديقة', 't')")
    conn.execute("INSERT INTO devices(id, name, token_hash, created_at) VALUES('d', 'd', 'h', 't')")
    conn.execute("INSERT INTO sensors(device_id, zone_id, name, created_at) VALUES('d', 1, 's', 't')")
    conn.execute(
        "INSERT INTO readings(sensor_id, device_id, zone_id, ts, moisture, nitrogen, phosphorus, potassium, battery)"
        " VALUES(1, 'd', 1, 't', 40, 1, 2, 3, 88)"
    )
    conn.commit()
    conn.close()


def test_v9_migrates_to_v10_after_a_backup_and_keeps_every_reading(tmp_path):
    path = tmp_path / "irrigation.db"
    _v9_database(path)
    db = Database(path)
    try:
        assert db.query_one("PRAGMA user_version")["user_version"] == 11
        row = db.query_one("SELECT * FROM readings")
        assert row["moisture"] == 40 and row["battery"] == 88 and row["battery_v"] is None
        backup = db.backup_path
        assert backup is not None and backup.name == "irrigation_backup_v9_before_v11.db"
        old = sqlite3.connect(backup)
        assert old.execute("PRAGMA user_version").fetchone()[0] == 9
        assert old.execute("SELECT COUNT(*) FROM readings").fetchone()[0] == 1
        old.close()
    finally:
        db.close()
    again = Database(path)  # already v10: no second backup
    try:
        assert again.backup_path is None
    finally:
        again.close()


def test_a_fresh_database_needs_no_backup(tmp_path):
    db = Database(tmp_path / "new.db")
    try:
        assert db.backup_path is None
        assert db.query_one("PRAGMA user_version")["user_version"] == 11
    finally:
        db.close()


def test_device_health_is_alerts_only():
    """Nothing that decides or advises imports it, and it imports nothing that moves a pump."""
    for name in ("rules.py", "advisor.py", "store.py", "water.py", "stats.py"):
        tree = ast.parse((BACKEND / name).read_text(encoding="utf-8"))
        imported = {a.name for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
        imported |= {n.module for n in ast.walk(tree) if isinstance(n, ast.ImportFrom) and n.module}
        assert "device_health" not in imported, name
    source = (BACKEND / "device_health.py").read_text(encoding="utf-8")
    assert "_stop_pump" not in source and "safety" not in source.split('"""', 2)[2]
