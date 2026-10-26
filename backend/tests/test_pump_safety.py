from datetime import datetime, timezone

import rules
from conftest import ADMIN, send_reading


def pump(client, name, on):
    return client.post("/api/pump", json={"pump": name, "on": on}, headers=ADMIN)


def status(client):
    return client.get("/api/status", headers=ADMIN).json()


def test_manual_start_and_stop(client):
    response = pump(client, "water", True)
    assert response.status_code == 200, response.text
    assert response.json()["status"]["pumps"]["water"]["running"] is True
    response = pump(client, "water", False)
    assert response.status_code == 200
    assert response.json()["status"]["pumps"]["water"]["running"] is False


def test_run_time_cap_auto_stops_pump(client, clock):
    assert pump(client, "water", True).status_code == 200
    max_run = rules.PUMP_SPECS["water"].max_run_seconds
    # The device reports every 60 s with rising moisture, so it stays online and no leak is flagged.
    for minute in range(1, max_run // 60):
        clock.advance(60)
        send_reading(client, moisture=min(54, 45 + minute))
    assert status(client)["pumps"]["water"]["running"] is True
    clock.advance(90)
    send_reading(client, moisture=54)
    water = status(client)["pumps"]["water"]
    assert water["running"] is False
    assert water["last_stop_reason"] == "max_runtime"
    # exactly max_run_seconds of flow was accounted, not the 30 s overshoot
    expected = rules.PUMP_SPECS["water"].flow_liters_per_minute * rules.PUMP_SPECS["water"].max_run_seconds / 60
    assert water["daily_used_liters"] == round(expected, 2)


def test_fertilizer_run_time_cap(client, clock):
    assert pump(client, "fertilizer", True).status_code == 200
    clock.advance(rules.PUMP_SPECS["fertilizer"].max_run_seconds + 1)
    assert status(client)["pumps"]["fertilizer"]["running"] is False


def test_cooldown_blocks_restart_and_explains_why(client, clock):
    assert pump(client, "water", True).status_code == 200
    clock.advance(30)
    assert pump(client, "water", False).status_code == 200
    clock.advance(10)
    response = pump(client, "water", True)
    assert response.status_code == 409
    error = response.json()["error"]
    assert error["code"] == "cooldown_active"
    assert "التبريد" in error["message"]
    assert 0 < error["retry_after_seconds"] <= rules.PUMP_SPECS["water"].cooldown_seconds
    clock.advance(rules.PUMP_SPECS["water"].cooldown_seconds)
    send_reading(client)
    assert pump(client, "water", True).status_code == 200


def test_daily_cap_refuses_start(client, clock):
    spec = rules.PUMP_SPECS["fertilizer"]
    runs_to_cap = int(spec.daily_cap_liters / (spec.flow_liters_per_minute * spec.max_run_seconds / 60))
    for _ in range(runs_to_cap):
        assert pump(client, "fertilizer", True).status_code == 200
        clock.advance(spec.max_run_seconds)
        assert status(client)["pumps"]["fertilizer"]["running"] is False
        clock.advance(spec.cooldown_seconds)
        send_reading(client)
    response = pump(client, "fertilizer", True)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "daily_cap_reached"
    assert status(client)["pumps"]["fertilizer"]["daily_used_liters"] == spec.daily_cap_liters


def test_run_is_shortened_to_fit_remaining_daily_cap(tmp_path):
    controller = rules.PumpSafetyController()
    now = datetime(2026, 5, 10, 6, 0, tzinfo=timezone.utc)
    controller.pumps["water"].day = controller.local_day(now)
    controller.pumps["water"].daily_used_liters = 300.0 - 24.0  # 2 minutes of flow left
    decision = controller.check_start("water", now, True, 80)
    assert decision.allowed
    controller.start("water", now, "test")
    assert controller.remaining_run_seconds("water", now) == 120
    controller.update(now.replace(minute=5))
    assert controller.pumps["water"].running is False
    assert controller.pumps["water"].last_stop_reason == "daily_cap"
    assert controller.pumps["water"].daily_used_liters == 300.0


def test_daily_cap_resets_next_day():
    controller = rules.PumpSafetyController(tz_offset_hours=3)
    now = datetime(2026, 5, 10, 6, 0, tzinfo=timezone.utc)
    controller.pumps["fertilizer"].day = controller.local_day(now)
    controller.pumps["fertilizer"].daily_used_liters = 3.0
    assert controller.check_start("fertilizer", now, True, None).code == "daily_cap_reached"
    tomorrow = datetime(2026, 5, 10, 21, 1, tzinfo=timezone.utc)  # 00:01 local
    assert controller.check_start("fertilizer", tomorrow, True, None).allowed


def test_offline_device_blocks_pumps(client, clock):
    clock.advance(121)
    response = pump(client, "water", True)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "device_offline"
    alerts = client.get("/api/alerts", headers=ADMIN).json()
    assert any(a["type"] == "sensor_offline" and a["active"] for a in alerts)


def test_running_pump_is_stopped_when_device_goes_offline(client, clock):
    assert pump(client, "water", True).status_code == 200
    clock.advance(130)
    water = status(client)["pumps"]["water"]
    assert water["running"] is False
    assert water["last_stop_reason"] == "device_offline"


def test_dry_run_protection(client):
    send_reading(client, reservoir_level=8)
    response = pump(client, "water", True)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "reservoir_low"
    # fertilizer has its own tank, not blocked by the water reservoir
    assert pump(client, "fertilizer", True).status_code == 200


def test_manual_start_blocked_in_auto_mode(client):
    assert client.post("/api/mode", json={"auto": True}, headers=ADMIN).status_code == 200
    response = pump(client, "fertilizer", True)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "auto_mode_active"


def test_stop_all_always_allowed(client, clock):
    assert pump(client, "water", True).status_code == 200
    assert pump(client, "fertilizer", True).status_code == 200
    response = client.post("/api/pump/stop-all", headers=ADMIN)
    assert response.status_code == 200
    pumps = response.json()["status"]["pumps"]
    assert not pumps["water"]["running"] and not pumps["fertilizer"]["running"]
    clock.advance(500)  # works even while the device is offline
    assert client.post("/api/pump/stop-all", headers=ADMIN).status_code == 200


def test_manual_stop_allowed_while_auto_mode(client):
    assert client.post("/api/mode", json={"auto": True}, headers=ADMIN).status_code == 200
    assert pump(client, "water", False).status_code == 200


def test_ai_starts_and_stops_water_by_moisture(client, clock):
    send_reading(client, moisture=20)
    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    st = status(client)
    assert st["pumps"]["water"]["running"] is True
    assert st["ai_decision"]["code"] in ("irrigation_started", "irrigating")
    clock.advance(30)
    send_reading(client, moisture=rules.PLANTS["bermuda"].moisture_target + 1)
    st = status(client)
    assert st["pumps"]["water"]["running"] is False
    assert st["ai_decision"]["code"] == "target_reached"


def test_ai_respects_cooldown(client, clock):
    send_reading(client, moisture=20)
    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    clock.advance(10)
    send_reading(client, moisture=60)
    assert status(client)["pumps"]["water"]["running"] is False
    clock.advance(10)
    send_reading(client, moisture=20)
    st = status(client)
    assert st["pumps"]["water"]["running"] is False
    assert st["ai_decision"]["code"] == "irrigation_started_blocked"


def test_leak_detected_when_moisture_does_not_rise(client, clock):
    send_reading(client, moisture=40, reservoir_level=80)
    assert pump(client, "water", True).status_code == 200
    for step in range(1, 5):
        clock.advance(30)
        send_reading(client, moisture=40, reservoir_level=80 - step * 2)
    alerts = client.get("/api/alerts", headers=ADMIN).json()
    assert any(a["type"] == "pipe_leak" and a["active"] for a in alerts)
    assert status(client)["pumps"]["water"]["running"] is False


def test_pump_failure_detected_when_no_flow(client, clock):
    send_reading(client, moisture=40, reservoir_level=80)
    assert pump(client, "water", True).status_code == 200
    for _ in range(4):
        clock.advance(30)
        send_reading(client, moisture=40, reservoir_level=80)
    alerts = client.get("/api/alerts", headers=ADMIN).json()
    assert any(a["type"] == "pump_failure" for a in alerts)


def test_reboot_stops_pumps_and_queues_command(client):
    assert pump(client, "water", True).status_code == 200
    response = client.post("/api/system/reboot", json={"confirm": True}, headers=ADMIN)
    assert response.status_code == 200
    assert response.json()["status"]["pumps"]["water"]["running"] is False
    from conftest import DEVICE

    commands = client.get("/api/device/commands", headers=DEVICE).json()
    assert commands["reboot"] is True
