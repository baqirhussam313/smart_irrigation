"""Phase A5: pairing a device by a short code. The code is the only credential of POST /api/devices/pair."""

from __future__ import annotations

import pytest

from conftest import ADMIN, DEVICE, good_reading
from test_multizone import api

NO_KEY = {}


def request_code(client, name: str = "جهاز جديد") -> dict:
    response = api(client, "post", "/api/devices/pairing-code", {"name": name})
    assert response.status_code == 201, response.text
    return response.json()


def pair(client, code: str, hardware_id: str | None = None):
    body = {"code": code} if hardware_id is None else {"code": code, "hardware_id": hardware_id}
    return client.post("/api/devices/pair", json=body)


# ---------------------------------------------------------------- creating a code


def test_pairing_code_needs_the_user_key(client):
    for headers in ({}, DEVICE, {"X-API-Key": "wrong-key-wrong-key-wrong-key-1"}):
        response = client.post("/api/devices/pairing-code", json={"name": "x"}, headers=headers)
        assert response.status_code == 401, headers
    assert api(client, "post", "/api/devices/pairing-code", {"name": ""}).status_code == 422


def test_code_is_six_digits_and_the_device_waits(client):
    made = request_code(client)
    assert len(made["code"]) == 6 and made["code"].isdigit()
    assert made["expires_in_seconds"] == 600 and made["paired"] is False and made["pairing_expires_at"]
    assert "token" not in made
    listed = next(d for d in api(client, "get", "/api/devices").json() if d["device_id"] == made["device_id"])
    assert listed["paired"] is False and listed["online"] is False
    assert "code" not in listed and "token" not in listed


def test_sensors_and_pumps_are_added_after_pairing(client):
    made = request_code(client)
    body = {"device_id": made["device_id"], "name": "x"}
    refused = api(client, "post", "/api/sensors", body)
    assert refused.status_code == 409 and refused.json()["error"]["code"] == "device_not_paired"
    assert api(client, "post", "/api/pumps", {**body, "kind": "water"}).status_code == 409
    assert pair(client, made["code"]).status_code == 200
    assert api(client, "post", "/api/sensors", body).status_code == 201
    assert api(client, "post", "/api/pumps", {**body, "kind": "water", "flow_lpm": 5}).status_code == 201


# ---------------------------------------------------------------- pairing


def test_successful_pair_returns_the_device_and_a_token_that_works_on_device_routes_only(client):
    made = request_code(client)
    response = pair(client, made["code"], "AA:BB:CC:DD:EE:FF")
    assert response.status_code == 200, response.text
    data = response.json()
    assert data["device_id"] == made["device_id"] and data["name"] == "جهاز جديد" and len(data["token"]) >= 32

    device = {"X-Device-Token": data["token"]}
    assert client.post("/api/device/readings", json=good_reading(), headers=device).status_code == 200
    assert client.get("/api/device/commands", headers=device).status_code == 200
    # never on the app routes, and the app key never on the device routes
    for path in ("/api/devices", "/api/zones", "/api/status"):
        assert client.get(path, headers=device).status_code == 401, path
        assert client.get(path, headers={"X-API-Key": data["token"]}).status_code == 401, path
    assert client.get("/api/device/commands", headers=ADMIN).status_code == 401

    listed = next(d for d in api(client, "get", "/api/devices").json() if d["device_id"] == made["device_id"])
    assert listed["paired"] is True and listed["online"] is True
    assert "token" not in listed


def test_the_waiting_device_has_no_usable_token(client):
    made = request_code(client)
    assert client.get("/api/device/commands", headers={"X-Device-Token": made["code"]}).status_code == 401


def test_a_used_code_is_rejected(client):
    made = request_code(client)
    assert pair(client, made["code"]).status_code == 200
    again = pair(client, made["code"])
    assert again.status_code == 400 and again.json()["error"]["code"] == "invalid_pairing_code"


def test_an_expired_code_is_rejected(client, clock):
    made = request_code(client)
    clock.advance(599)
    # still valid just before the end ... so use a second device to test the edge
    other = request_code(client, "ثان")
    clock.advance(2)  # the first code is now 601 s old
    expired = pair(client, made["code"])
    assert expired.status_code == 400 and expired.json()["error"]["code"] == "invalid_pairing_code"
    assert pair(client, other["code"]).status_code == 200  # the newer code still works
    device = next(d for d in api(client, "get", "/api/devices").json() if d["device_id"] == made["device_id"])
    assert device["paired"] is False


def test_a_code_works_until_ten_minutes(client, clock):
    made = request_code(client)
    clock.advance(599)
    assert pair(client, made["code"]).status_code == 200


def test_renewing_replaces_the_old_code(client):
    made = request_code(client)
    renewed = api(client, "post", f"/api/devices/{made['device_id']}/pairing-code")
    assert renewed.status_code == 200
    new_code = renewed.json()["code"]
    if new_code != made["code"]:  # (one in a million the same digits come up again)
        assert pair(client, made["code"]).status_code == 400
    assert pair(client, new_code).status_code == 200
    assert api(client, "post", f"/api/devices/{made['device_id']}/pairing-code").status_code == 409  # already paired
    assert api(client, "post", "/api/devices/dev_nope/pairing-code").status_code == 404


def test_malformed_codes_are_rejected_by_validation(client):
    for body in ({"code": "12345"}, {"code": "abcdef"}, {"code": "1234567"}, {}, {"code": "123456", "x": 1},
                 {"code": "123456", "hardware_id": "bad id!"}):
        assert client.post("/api/devices/pair", json=body).status_code == 422, body


# ---------------------------------------------------------------- protection


def wrong_code(real: str) -> str:
    return f"{(int(real) + 1) % 1_000_000:06d}"


def test_five_wrong_codes_lock_the_ip_even_for_the_right_code(client, clock):
    made = request_code(client)
    bad = wrong_code(made["code"])
    for _ in range(5):
        response = pair(client, bad)
        assert response.status_code == 400
    locked = pair(client, made["code"])  # the correct code, but the IP is locked
    assert locked.status_code == 429 and locked.json()["error"]["code"] == "pairing_locked"
    assert locked.json()["error"]["retry_after_seconds"] > 0
    clock.advance(901)  # the lock ends (the old code has expired by now, so ask for a new one)
    assert pair(client, made["code"]).status_code == 400
    assert pair(client, request_code(client, "بعد القفل")["code"]).status_code == 200


def test_four_wrong_codes_do_not_lock(client):
    made = request_code(client)
    for _ in range(4):
        assert pair(client, wrong_code(made["code"])).status_code == 400
    assert pair(client, made["code"]).status_code == 200


def test_a_good_pair_resets_the_failure_count(client):
    first, second = request_code(client, "أ"), request_code(client, "ب")
    for _ in range(4):
        pair(client, wrong_code(first["code"]))
    assert pair(client, first["code"]).status_code == 200
    for _ in range(4):
        pair(client, wrong_code(second["code"]))
    assert pair(client, second["code"]).status_code == 200


def test_the_pair_endpoint_has_its_own_strict_rate_limit(make_client):
    c = make_client(pair_rate_limit="3/minute")
    codes = [c.post("/api/devices/pair", json={"code": "abc"}).status_code for _ in range(5)]
    assert codes[:3] == [422, 422, 422] and codes[3:] == [429, 429]
    # the rest of the API is not affected
    assert c.get("/health").status_code == 200


# ---------------------------------------------------------------- secrets are never stored or logged in clear


def test_only_hashes_are_stored_and_nothing_secret_is_logged(client, tmp_path):
    made = request_code(client)
    pair(client, wrong_code(made["code"]))
    data = pair(client, made["code"], "AA:BB").json()
    token, code = data["token"], made["code"]

    db = client.app.state.db
    stored = str(db.query("SELECT * FROM pairing_codes")) + str(db.query("SELECT * FROM devices"))
    assert token not in stored and code not in stored
    assert all(len(row["code_hash"]) == 64 for row in db.query("SELECT code_hash FROM pairing_codes"))

    client.app.state.audit.close()
    log = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert token not in log and code not in log
    assert "device_pair" in log


def test_deleting_a_waiting_device_removes_its_codes(client):
    made = request_code(client)
    assert api(client, "delete", f"/api/devices/{made['device_id']}").status_code == 200
    assert pair(client, made["code"]).status_code == 400
    assert client.app.state.db.query("SELECT * FROM pairing_codes") == []


def test_pairing_does_not_touch_the_main_device_token(client):
    made = request_code(client)
    pair(client, made["code"])
    assert client.post("/api/device/readings", json=good_reading(), headers=DEVICE).status_code == 200
