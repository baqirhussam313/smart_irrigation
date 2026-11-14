"""Relay boards (device_type = relay_esp32): the pump command channel, its confirmation (ack) and its safety.

The contract with the firmware is docs/ESP32_CONTRACT.md. The hard rules tested here:
* an `on` command exists only after the normal pump safety checks passed, and never outlasts the pump's deadline;
* every way a pump stops (user, emergency stop, deadline, alarm, restart, a failed ack) ends in an `off` command;
* the board cannot start a pump or extend a run; a `failed` confirmation can only stop it.
"""

from __future__ import annotations

import ast
import re
import sqlite3
from datetime import timedelta
from pathlib import Path

import pytest

import db as dbmodule
from conftest import API_KEY, DEVICE_TOKEN
from db import Database
from relay import device_type_of
from test_multizone import api, device_reading, make_zone, register_device

BACKEND = Path(__file__).resolve().parents[1]
HEX32 = re.compile(r"^[0-9a-f]{32}$")


# ---------------------------------------------------------------- helpers


def make_relay_zone(client, name: str = "حقل الريلاي", **zone_fields) -> dict:
    """A relay_esp32 device with its one water pump, wired into a new zone that has a fresh reading."""
    created = api(client, "post", "/api/devices", {"name": f"ريلاي {name}", "device_type": "relay_esp32", "simulated": False})
    assert created.status_code == 201, created.text
    device = created.json()
    pump = api(client, "post", "/api/pumps", {"device_id": device["device_id"], "kind": "water"})
    assert pump.status_code == 201, pump.text
    zone = api(
        client, "post", "/api/zones",
        {"name": name, "sensor_ids": device["sensor_ids"], "pump_ids": [pump.json()["pump_id"]], "plant_id": "bermuda", **zone_fields},
    )
    assert zone.status_code == 201, zone.text
    assert device_reading(client, device).status_code == 200
    return {
        "device": device, "headers": {"X-Device-Token": device["token"]}, "pump_id": pump.json()["pump_id"],
        "zone_id": zone.json()["zone_id"],
    }


def poll(client, relay: dict):
    return client.get("/api/device/pump-command", headers=relay["headers"])


def ack(client, relay: dict, command_id: str, state: str = "applied", **extra):
    return client.post(
        "/api/device/pump-command/ack", json={"command_id": command_id, "state": state, **extra}, headers=relay["headers"]
    )


def start(client, relay: dict):
    return api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": relay["zone_id"], "pump_id": relay["pump_id"]})


def stop(client, relay: dict):
    return api(client, "post", "/api/pump", {"pump": "water", "on": False, "zone_id": relay["zone_id"], "pump_id": relay["pump_id"]})


def pump_running(client, relay: dict) -> bool:
    pumps = api(client, "get", f"/api/zones/{relay['zone_id']}/status").json()["pump_list"]
    return next(p for p in pumps if p["pump_id"] == relay["pump_id"])["running"]


def wetter(client, relay: dict, moisture: float = 55.0) -> None:
    """The soil gets wetter while the pump runs, as it does for real. Without a rise the existing pump-failure alarm
    (LEAK_CHECK_SECONDS = 90) stops the run, which is correct but not what these tests are about."""
    assert device_reading(client, relay["device"], moisture=moisture).status_code == 200


def command_count(client, relay: dict) -> int:
    return client.app.state.db.query_one("SELECT COUNT(*) AS n FROM pump_commands WHERE pump_id = ?", (relay["pump_id"],))["n"]


# ---------------------------------------------------------------- device type


def test_device_type_defaults_to_generic_and_a_relay_board_is_reported_as_such(client):
    plain = register_device(client, "عادي")
    assert plain["device_type"] == "generic"
    relay = make_relay_zone(client)
    assert relay["device"]["device_type"] == "relay_esp32"
    listed = {d["device_id"]: d["device_type"] for d in api(client, "get", "/api/devices").json()}
    assert listed[plain["device_id"]] == "generic" and listed[relay["device"]["device_id"]] == "relay_esp32"
    assert listed["dev_default"] == "generic"  # the built-in device keeps working as before


def test_an_unknown_device_type_is_refused(client):
    assert api(client, "post", "/api/devices", {"name": "x", "device_type": "esp8266"}).status_code == 422
    assert api(client, "post", "/api/devices/pairing-code", {"name": "x", "device_type": "relay"}).status_code == 422


def test_pairing_by_code_keeps_the_relay_type(client):
    code = api(client, "post", "/api/devices/pairing-code", {"name": "ريلاي بالرمز", "device_type": "relay_esp32"})
    assert code.status_code == 201 and code.json()["device_type"] == "relay_esp32"
    paired = client.post("/api/devices/pair", json={"code": code.json()["code"]})
    assert paired.status_code == 200
    token = paired.json()["token"]
    listed = {d["device_id"]: d for d in api(client, "get", "/api/devices").json()}
    assert listed[paired.json()["device_id"]]["device_type"] == "relay_esp32"
    assert client.get("/api/device/pump-command", headers={"X-Device-Token": token}).status_code == 200


def test_a_relay_board_has_one_pump_only_but_other_devices_are_unchanged(client):
    relay = make_relay_zone(client)
    second = api(client, "post", "/api/pumps", {"device_id": relay["device"]["device_id"], "kind": "fertilizer"})
    assert second.status_code == 409 and second.json()["error"]["code"] == "relay_single_pump"
    plain = register_device(client, "عادي")
    for kind in ("water", "fertilizer"):
        assert api(client, "post", "/api/pumps", {"device_id": plain["device_id"], "kind": kind}).status_code == 201


# ---------------------------------------------------------------- reading the current command


def test_a_board_that_was_never_started_is_told_off_and_counts_as_online(client):
    relay = make_relay_zone(client)
    first = poll(client, relay)
    assert first.status_code == 200, first.text
    body = first.json()
    assert body["action"] == "off" and body["remaining_sec"] == 0 and body["duration_sec"] == 0
    assert HEX32.match(body["command_id"]) and body["pump_id"] == relay["pump_id"] and body["acked"] is False
    assert poll(client, relay).json()["command_id"] == body["command_id"]  # asking again changes nothing
    device = next(d for d in api(client, "get", "/api/devices").json() if d["device_id"] == relay["device"]["device_id"])
    assert device["online"] is True


def test_a_relay_board_without_a_pump_is_off_with_nothing_to_confirm(client):
    created = api(client, "post", "/api/devices", {"name": "بلا مضخة", "device_type": "relay_esp32", "simulated": False}).json()
    body = client.get("/api/device/pump-command", headers={"X-Device-Token": created["token"]}).json()
    assert body["action"] == "off" and body["command_id"] is None and body["pump_id"] is None and body["reason"] == "no_pump"


def test_a_manual_start_becomes_an_on_command_as_long_as_the_pumps_own_deadline(client, clock):
    relay = make_relay_zone(client)
    off = poll(client, relay).json()
    assert start(client, relay).status_code == 200
    on = poll(client, relay).json()
    assert on["action"] == "on" and on["command_id"] != off["command_id"] and HEX32.match(on["command_id"])
    assert on["duration_sec"] == 600 and on["remaining_sec"] == 600  # the water pump's maximum continuous run
    clock.advance(60)
    wetter(client, relay)
    clock.advance(40)
    later = poll(client, relay).json()
    assert later["command_id"] == on["command_id"] and later["remaining_sec"] == 500 and later["duration_sec"] == 600


def test_a_short_daily_allowance_gives_a_short_command(client):
    relay = make_relay_zone(client)
    # 300 L per day at 100 L/min is only 180 s of pumping: the command must be that long, not 600 s
    assert api(client, "patch", f"/api/pumps/{relay['pump_id']}", {"flow_lpm": 100}).status_code == 200
    assert start(client, relay).status_code == 200
    on = poll(client, relay).json()
    assert on["action"] == "on" and on["duration_sec"] == 180


def test_the_command_ends_by_itself_when_its_time_is_over(client, clock):
    relay = make_relay_zone(client)
    start(client, relay)
    on = poll(client, relay).json()
    for i in range(9):  # the board keeps polling, so the server never sees it as offline
        clock.advance(60)
        if i == 0:
            wetter(client, relay)
        current = poll(client, relay).json()
        assert current["command_id"] == on["command_id"] and current["action"] == "on"
    assert current["remaining_sec"] == 60
    clock.advance(60)
    over = poll(client, relay).json()
    assert over["action"] == "off" and over["command_id"] != on["command_id"] and over["reason"] == "max_runtime"
    assert pump_running(client, relay) is False


def test_an_on_command_is_never_shown_with_less_than_a_whole_second_left(client, clock):
    relay = make_relay_zone(client)
    start(client, relay)
    on = poll(client, relay).json()
    for i in range(9):  # the board keeps polling (a silent board would be stopped as offline after 120 s)
        clock.advance(60)
        if i == 0:
            wetter(client, relay)
        poll(client, relay)
    clock.advance(58.9)  # 1.1 s left: still on, 1 s to run
    assert poll(client, relay).json()["remaining_sec"] == 1
    clock.advance(0.5)  # 0.6 s left: over, the board must not switch the relay for a fraction of a second
    over = poll(client, relay).json()
    assert over["action"] == "off" and over["remaining_sec"] == 0 and over["reason"] == "expired"
    assert over["command_id"] != on["command_id"]


# ---------------------------------------------------------------- every stop ends in an off command


def newest(client, relay: dict) -> dict:
    return client.app.state.store.latest_pump_command(relay["pump_id"])


def test_every_stop_writes_the_off_command_at_once_without_waiting_for_the_board(client):
    """Layer one: the stop itself writes the `off` (checked before the board polls)."""
    relay = make_relay_zone(client)
    start(client, relay)
    assert newest(client, relay)["action"] == "on"
    stop(client, relay)
    assert newest(client, relay)["action"] == "off" and newest(client, relay)["reason"] == "manual_stop"
    other = make_relay_zone(client, "حقل الطوارئ")
    start(client, other)
    api(client, "post", "/api/pump/stop-all")
    assert newest(client, other)["action"] == "off" and newest(client, other)["reason"] == "emergency_stop"


def test_a_stale_on_command_is_never_served_even_if_a_stop_path_forgot_to_write_the_off(client):
    """Layer two: asking for the command repairs it. Simulates a pump stopped inside the safety engine only."""
    relay = make_relay_zone(client)
    start(client, relay)
    on = poll(client, relay).json()
    controller = client.app.state.controller
    controller.safety.stop(relay["pump_id"], controller.clock(), "lost_write")
    assert newest(client, relay)["action"] == "on"  # nobody wrote the off
    served = poll(client, relay).json()
    assert served["action"] == "off" and served["reason"] == "lost_write" and served["command_id"] != on["command_id"]
    assert newest(client, relay)["action"] == "off"


def test_a_manual_stop_is_an_off_command(client):
    relay = make_relay_zone(client)
    start(client, relay)
    on = poll(client, relay).json()
    assert stop(client, relay).status_code == 200
    off = poll(client, relay).json()
    assert off["action"] == "off" and off["command_id"] != on["command_id"] and off["reason"] == "manual_stop"


def test_the_emergency_stop_reaches_the_relay_through_the_same_command(client):
    relay = make_relay_zone(client)
    other = make_relay_zone(client, "حقل ثان")
    start(client, relay)
    start(client, other)
    assert poll(client, relay).json()["action"] == "on"
    stopped = api(client, "post", "/api/pump/stop-all", {"zone_id": relay["zone_id"]})  # one zone ...
    assert stopped.status_code == 200
    off = poll(client, relay).json()
    assert off["action"] == "off" and off["reason"] == "emergency_stop"
    assert poll(client, other).json()["action"] == "on"  # ... and only that zone
    assert api(client, "post", "/api/pump/stop-all").status_code == 200  # everything
    assert poll(client, other).json()["reason"] == "emergency_stop"


def test_turning_auto_mode_on_and_off_follows_the_same_channel(client):
    relay = make_relay_zone(client)
    device_reading(client, relay["device"], moisture=15)  # far below the plant's minimum
    assert api(client, "post", "/api/mode", {"auto": True, "zone_id": relay["zone_id"]}).status_code == 200
    assert pump_running(client, relay) is True
    on = poll(client, relay).json()
    assert on["action"] == "on" and on["duration_sec"] == 600
    latest = client.app.state.store.latest_pump_command(relay["pump_id"])
    assert latest["reason"] == "ai"  # the automatic logic is recorded as the one who started it
    assert api(client, "post", "/api/mode", {"auto": False, "zone_id": relay["zone_id"]}).status_code == 200
    off = poll(client, relay).json()
    assert off["action"] == "off" and off["reason"] == "mode_change"


def test_silence_from_the_board_stops_the_pump_on_the_server_too(client, clock):
    relay = make_relay_zone(client)
    start(client, relay)
    assert poll(client, relay).json()["action"] == "on"
    clock.advance(130)  # longer than SENSOR_OFFLINE: nobody asked for the command meanwhile
    off = poll(client, relay).json()
    assert off["action"] == "off" and off["reason"] == "device_offline"
    assert pump_running(client, relay) is False


def test_a_server_restart_stops_the_relay(make_client, clock):
    first = make_client()
    relay = make_relay_zone(first)
    start(first, relay)
    assert poll(first, relay).json()["action"] == "on"
    second = make_client()  # a new process on the same database
    off = poll(second, relay).json()
    assert off["action"] == "off" and off["reason"] == "server_restart"


def test_deleting_the_pump_or_the_device_removes_its_commands_and_stops_it_first(client):
    relay = make_relay_zone(client)
    start(client, relay)
    poll(client, relay)
    assert command_count(client, relay) >= 1
    assert api(client, "delete", f"/api/pumps/{relay['pump_id']}").status_code == 204
    assert command_count(client, relay) == 0
    again = make_relay_zone(client, "حقل آخر")
    start(client, again)
    assert api(client, "delete", f"/api/devices/{again['device']['device_id']}").status_code == 200
    assert command_count(client, again) == 0
    assert poll(client, again).status_code == 401  # the token died with the device


# ---------------------------------------------------------------- the safety rules still decide, before any command exists


def test_a_refused_start_writes_no_command(client):
    relay = make_relay_zone(client)
    start(client, relay)
    stop(client, relay)
    poll(client, relay)
    before = command_count(client, relay)
    refused = start(client, relay)  # cooldown
    assert refused.status_code == 409 and refused.json()["error"]["code"] == "cooldown_active"
    assert command_count(client, relay) == before
    assert poll(client, relay).json()["action"] == "off"


def test_other_refusals_write_no_command_either(client, clock):
    relay = make_relay_zone(client)
    poll(client, relay)
    before = command_count(client, relay)
    api(client, "post", "/api/mode", {"auto": True, "zone_id": relay["zone_id"]})
    assert start(client, relay).json()["error"]["code"] == "auto_mode_active"
    api(client, "post", "/api/mode", {"auto": False, "zone_id": relay["zone_id"]})
    clock.advance(600)  # the board went silent: the device is offline
    assert start(client, relay).json()["error"]["code"] == "device_offline"
    assert command_count(client, relay) == before  # no `on` was ever written for a refused start
    assert client.app.state.store.latest_pump_command(relay["pump_id"])["action"] == "off"


def test_the_daily_allowance_is_shared_by_manual_and_relay_runs(client, clock):
    relay = make_relay_zone(client)
    api(client, "patch", f"/api/pumps/{relay['pump_id']}", {"flow_lpm": 100})  # 300 L/day = 180 s of pumping
    start(client, relay)
    assert poll(client, relay).json()["duration_sec"] == 180
    clock.advance(180)
    poll(client, relay)
    clock.advance(301)  # past the cooldown
    device_reading(client, relay["device"])
    refused = start(client, relay)
    assert refused.status_code == 409 and refused.json()["error"]["code"] == "daily_cap_reached"
    assert poll(client, relay).json()["action"] == "off"


# ---------------------------------------------------------------- confirmation (ack)


def test_an_ack_is_recorded_and_can_be_repeated(client):
    relay = make_relay_zone(client)
    start(client, relay)
    on = poll(client, relay).json()
    assert on["acked"] is False
    first = ack(client, relay, on["command_id"])
    assert first.status_code == 200 and first.json() == {
        "ok": True, "command_id": on["command_id"], "acked": True, "pump_stopped": False,
    }
    assert poll(client, relay).json()["acked"] is True
    assert ack(client, relay, on["command_id"]).status_code == 200  # a lost answer may be retried
    assert pump_running(client, relay) is True
    row = client.app.state.store.get_pump_command(on["command_id"])
    assert row["ack_state"] == "applied" and row["acked_at"] is not None


def test_an_off_command_can_be_confirmed_too(client):
    relay = make_relay_zone(client)
    off = poll(client, relay).json()
    assert ack(client, relay, off["command_id"]).status_code == 200
    assert poll(client, relay).json()["acked"] is True


def test_a_failed_ack_for_the_current_run_stops_the_pump(client):
    relay = make_relay_zone(client)
    start(client, relay)
    on = poll(client, relay).json()
    result = ack(client, relay, on["command_id"], "failed", detail="failsafe")
    assert result.status_code == 200 and result.json()["pump_stopped"] is True
    assert pump_running(client, relay) is False  # the app no longer shows water that never flowed
    off = poll(client, relay).json()
    assert off["action"] == "off" and off["reason"] == "device_failed" and off["command_id"] != on["command_id"]
    assert client.app.state.store.get_pump_command(on["command_id"])["ack_detail"] == "failsafe"
    again = start(client, relay)  # the stop counts as a run: the cooldown protects the pump
    assert again.status_code == 409 and again.json()["error"]["code"] == "cooldown_active"


def test_a_failed_ack_for_an_old_command_does_not_touch_the_new_run(client, clock):
    relay = make_relay_zone(client)
    start(client, relay)
    old = poll(client, relay).json()
    stop(client, relay)
    clock.advance(301)
    device_reading(client, relay["device"])
    assert start(client, relay).status_code == 200
    new = poll(client, relay).json()
    assert new["command_id"] != old["command_id"]
    result = ack(client, relay, old["command_id"], "failed", detail="already_used")
    assert result.status_code == 200 and result.json()["pump_stopped"] is False
    assert pump_running(client, relay) is True


def test_a_board_cannot_confirm_a_command_that_is_not_its_own(client):
    a, b = make_relay_zone(client, "أ"), make_relay_zone(client, "ب")
    start(client, a)
    command = poll(client, a).json()["command_id"]
    stolen = ack(client, b, command, "failed")
    assert stolen.status_code == 404 and stolen.json()["error"]["code"] == "command_not_found"
    assert pump_running(client, a) is True
    unknown = ack(client, a, "0" * 32)
    assert unknown.status_code == 404 and unknown.json()["error"]["code"] == "command_not_found"


@pytest.mark.parametrize(
    "body",
    [
        {}, {"command_id": "abc"}, {"state": "applied"},
        {"command_id": "abc", "state": "done"}, {"command_id": "abc", "state": "applied", "extra": 1},
        {"command_id": "ab c", "state": "applied"}, {"command_id": "a" * 65, "state": "applied"},
        {"command_id": "abc", "state": "failed", "detail": "Bad Detail!"}, {"command_id": "abc", "state": "failed", "detail": "x" * 33},
    ],
)
def test_ack_bodies_are_validated(client, body):
    relay = make_relay_zone(client)
    response = client.post("/api/device/pump-command/ack", json=body, headers=relay["headers"])
    assert response.status_code == 422 and response.json()["error"]["code"] == "validation_error"


# ---------------------------------------------------------------- who may use the routes


def test_other_kinds_of_device_get_a_clear_409(client):
    plain = make_zone(client, "عادية")
    headers = {"X-Device-Token": plain["device"]["token"]}
    for token in (headers, {"X-Device-Token": DEVICE_TOKEN}):  # a registered device and the built-in one
        refused = client.get("/api/device/pump-command", headers=token)
        assert refused.status_code == 409 and refused.json()["error"]["code"] == "wrong_device_type"
        posted = client.post("/api/device/pump-command/ack", json={"command_id": "abc", "state": "applied"}, headers=token)
        assert posted.status_code == 409 and posted.json()["error"]["code"] == "wrong_device_type"


def test_the_user_key_does_not_work_on_the_board_routes_and_the_board_token_not_on_the_app_routes(client):
    relay = make_relay_zone(client)
    assert client.get("/api/device/pump-command", headers={"X-API-Key": API_KEY}).status_code == 401
    assert client.get("/api/device/pump-command").status_code == 401
    assert client.post("/api/pump", json={"pump": "water", "on": True}, headers=relay["headers"]).status_code == 401
    assert client.post("/api/pump/stop-all", headers=relay["headers"]).status_code == 401


def test_a_board_cannot_start_a_pump_by_any_route(client):
    """The board's only writes are readings and confirmations. A confirmation can stop a run, never start or extend one."""
    relay = make_relay_zone(client)
    off = poll(client, relay).json()
    assert ack(client, relay, off["command_id"], "applied").status_code == 200
    assert ack(client, relay, off["command_id"], "failed", detail="x").status_code == 200
    assert pump_running(client, relay) is False
    assert poll(client, relay).json()["action"] == "off"
    for path in ("/api/pump", "/api/mode"):
        assert client.post(path, json={"pump": "water", "on": True}, headers=relay["headers"]).status_code == 401


# ---------------------------------------------------------------- wire format, audit log, structure


def test_the_wire_format_is_the_compact_json_the_firmware_parser_reads(client):
    relay = make_relay_zone(client)
    start(client, relay)
    text = poll(client, relay).text
    assert " " not in text and "\n" not in text  # the firmware looks for  "key":value  without spaces
    on = re.fullmatch(
        r'\{"command_id":"[0-9a-f]{32}","action":"on","duration_sec":600,"remaining_sec":600,"pump_id":\d+,'
        r'"acked":false,"reason":null,"server_time":"[^" ]+"\}',
        text,
    )
    assert on, text
    stop(client, relay)
    off = poll(client, relay).text
    assert re.fullmatch(
        r'\{"command_id":"[0-9a-f]{32}","action":"off","duration_sec":0,"remaining_sec":0,"pump_id":\d+,'
        r'"acked":false,"reason":"manual_stop","server_time":"[^" ]+"\}',
        off,
    ), off


def test_commands_and_acks_are_logged_without_any_token(client, tmp_path):
    relay = make_relay_zone(client)
    start(client, relay)
    on = poll(client, relay).json()
    ack(client, relay, on["command_id"], "failed", detail="failsafe")
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert '"action": "pump_command"' in text
    assert "pump_command_ack" in text and on["command_id"] in text and "device_failed" in text
    assert relay["device"]["token"] not in text and API_KEY not in text


def test_the_relay_module_only_writes_commands_and_nothing_that_decides_imports_it():
    def imported(path: Path) -> set[str]:
        names: set[str] = set()
        for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
            if isinstance(node, ast.Import):
                names |= {a.name.split(".")[0] for a in node.names}
            elif isinstance(node, ast.ImportFrom) and node.module:
                names.add(node.module.split(".")[0])
        return names

    assert not {"controller", "rules", "advisor", "mock_device", "boundary", "geo"} & imported(BACKEND / "relay.py")
    for name in ("rules.py", "advisor.py", "store.py", "water.py", "stats.py", "boundary.py", "irrigation_elements.py"):
        assert "relay" not in imported(BACKEND / name), name
    source = (BACKEND / "relay.py").read_text(encoding="utf-8")
    assert ".stop(" not in source and ".start(" not in source and "_stop_pump" not in source  # it never moves a pump


def test_the_gemini_advisor_is_told_nothing_about_relay_commands():
    assert "relay" not in (BACKEND / "advisor.py").read_text(encoding="utf-8").lower()


# ---------------------------------------------------------------- migration v10 -> v11


def _v10_database(path: Path) -> None:
    conn = sqlite3.connect(path)
    script = dbmodule.SCHEMA_V1 + "".join(getattr(dbmodule, f"MIGRATION_V{v}") for v in range(2, 11))
    conn.executescript("BEGIN;" + script + "PRAGMA user_version = 10; COMMIT;")
    conn.execute("INSERT INTO devices(id, name, token_hash, created_at) VALUES('old', 'قديم', 'h', 't')")
    conn.execute("INSERT INTO pumps(device_id, kind, name, created_at) VALUES('old', 'water', 'مضخة', 't')")
    conn.commit()
    conn.close()


def test_v10_migrates_after_a_backup_and_old_devices_stay_generic(tmp_path):
    path = tmp_path / "irrigation.db"
    _v10_database(path)
    db = Database(path)
    try:
        assert db.query_one("PRAGMA user_version")["user_version"] == 11
        assert "pump_commands" in db.table_names()
        old = db.query_one("SELECT * FROM devices WHERE id = 'old'")
        assert old["device_type"] is None and device_type_of(old) == "generic"
        backup = db.backup_path
        assert backup is not None and backup.name == "irrigation_backup_v10_before_v11.db"
        saved = sqlite3.connect(backup)
        assert saved.execute("PRAGMA user_version").fetchone()[0] == 10
        assert saved.execute("SELECT COUNT(*) FROM pumps").fetchone()[0] == 1
        saved.close()
        with pytest.raises(sqlite3.IntegrityError):  # the CHECK on the new column rejects a made-up type
            db.execute("UPDATE devices SET device_type = 'toaster' WHERE id = 'old'")
    finally:
        db.close()


def test_a_pump_command_row_is_removed_with_its_pump_even_without_the_store_helper(tmp_path):
    db = Database(tmp_path / "x.db")
    try:
        db.execute("INSERT INTO devices(id, name, token_hash, created_at) VALUES('d', 'd', 'h', 't')")
        db.execute("INSERT INTO pumps(device_id, kind, name, created_at) VALUES('d', 'water', 'p', 't')")
        db.execute(
            "INSERT INTO pump_commands(command_id, pump_id, action, duration_sec, created_at, expires_at)"
            " VALUES('c1', 1, 'off', 0, 't', 't')"
        )
        db.execute("DELETE FROM pumps WHERE id = 1")  # ON DELETE CASCADE
        assert db.query_one("SELECT COUNT(*) AS n FROM pump_commands")["n"] == 0
    finally:
        db.close()


def test_old_commands_are_pruned_but_the_newest_of_each_pump_stays(client, clock):
    relay = make_relay_zone(client)
    start(client, relay)
    first = poll(client, relay).json()
    stop(client, relay)
    last = poll(client, relay).json()
    client.app.state.store.prune_pump_commands(clock() + timedelta(days=60))
    store = client.app.state.store
    assert store.get_pump_command(first["command_id"]) is None
    assert store.get_pump_command(last["command_id"]) is not None
