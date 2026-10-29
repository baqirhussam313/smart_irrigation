import asyncio
import random
from datetime import datetime, timedelta, timezone

import pytest

import rules
from conftest import ADMIN, FakeClock, make_settings, select_plant
from mock_device import MockDevice
from weather import WeatherService, parse_open_meteo

PLANT = rules.PLANTS["bermuda"]


def reading(**overrides):
    base = {"moisture": 45.0, "nitrogen": 45.0, "phosphorus": 20.0, "potassium": 35.0}
    base.update(overrides)
    return base


def weather(rain, temperature=30.0):
    return {"available": True, "rain_probability": rain, "temperature": temperature}


def test_rain_postpones_irrigation():
    decision = rules.decide_irrigation(reading(moisture=30), PLANT, weather(80), False, False, True)
    assert decision.water is None
    assert decision.code == "rain_postponed"
    assert decision.text_ar == "تم تأجيل الري بسبب احتمال مطر 80%."


def test_critical_moisture_irrigates_despite_rain():
    decision = rules.decide_irrigation(reading(moisture=20), PLANT, weather(90), False, False, True)
    assert decision.water is True


def test_hot_weather_irrigates_earlier():
    decision = rules.decide_irrigation(reading(moisture=38), PLANT, weather(0, 41), False, False, True)
    assert decision.water is True
    normal = rules.decide_irrigation(reading(moisture=38), PLANT, weather(0, 30), False, False, True)
    assert normal.water is None


def test_fertilizer_on_deficit_and_postponed_by_rain():
    low_n = reading(nitrogen=10)
    assert rules.decide_irrigation(low_n, PLANT, weather(0), False, False, True).fertilizer is True
    assert rules.decide_irrigation(low_n, PLANT, weather(70), False, False, True).code == "fertilizer_postponed"


def test_offline_decision_stops_everything():
    decision = rules.decide_irrigation(reading(), PLANT, None, True, True, False)
    assert decision.water is False and decision.fertilizer is False


def test_mock_moisture_dynamics():
    device = MockDevice(random.Random(1))
    now = datetime(2026, 5, 10, tzinfo=timezone.utc)
    start = device.state.moisture
    for _ in range(60):
        device.step(now, 10, 0, 0)
    dried = device.state.moisture
    assert dried < start - 5
    for _ in range(10):
        device.step(now, 10, 10, 0)
    assert device.state.moisture > dried + 10


def test_mock_scenarios():
    device = MockDevice(random.Random(1), scenario="offline")
    now = datetime(2026, 5, 10, tzinfo=timezone.utc)
    assert device.step(now, 2, 0, 0) is None
    device.set_scenario("out_of_range")
    assert device.step(now, 2, 0, 0)["moisture"] in (-7.0, 137.5)
    device.set_scenario("low_battery")
    assert device.step(now, 2, 0, 0)["battery"] <= 12


def test_mock_mode_end_to_end(make_client, clock):
    c = make_client(device_mode="mock")
    select_plant(c, "bermuda")  # plants start empty, the soil score needs one
    status = c.get("/api/status", headers=ADMIN).json()
    assert status["mode"] == "mock" and status["device"]["online"] is True
    assert c.get("/api/sensors/latest", headers=ADMIN).status_code == 200
    stats = c.get("/api/stats?range=weekly", headers=ADMIN).json()
    assert stats["total_water_liters"] > 0
    assert stats["water_saved_liters"] > 0
    assert stats["soil"]["score"] is not None


def test_mock_leak_scenario_raises_alert(make_client, clock):
    c = make_client(device_mode="mock")
    c.post("/api/mock/scenario", json={"scenario": "leak"}, headers=ADMIN)
    assert c.post("/api/pump", json={"pump": "water", "on": True}, headers=ADMIN).status_code == 200
    for _ in range(50):
        clock.advance(2)
        c.get("/api/status", headers=ADMIN)
    alerts = c.get("/api/alerts", headers=ADMIN).json()
    assert any(a["type"] == "pipe_leak" for a in alerts)


def test_mock_offline_scenario(make_client, clock):
    c = make_client(device_mode="mock")
    c.post("/api/mock/scenario", json={"scenario": "offline"}, headers=ADMIN)
    for _ in range(70):
        clock.advance(2)
        c.get("/api/status", headers=ADMIN)
    status = c.get("/api/status", headers=ADMIN).json()
    assert status["device"]["online"] is False
    assert any(a["type"] == "sensor_offline" for a in c.get("/api/alerts", headers=ADMIN).json())
    c.post("/api/mock/scenario", json={"scenario": "none"}, headers=ADMIN)
    clock.advance(2)
    assert c.get("/api/status", headers=ADMIN).json()["device"]["online"] is True


def test_mock_rain_scenario_postpones(make_client, clock):
    c = make_client(device_mode="mock")
    select_plant(c, "bermuda")
    c.app.state.controller.device.state.moisture = 30
    c.post("/api/mock/scenario", json={"scenario": "rain"}, headers=ADMIN)
    c.post("/api/mode", json={"auto": True}, headers=ADMIN)
    w = c.get("/api/weather", headers=ADMIN).json()
    assert w["rain_probability"] == 80
    assert "تأجيل" in w["ai_decision"]


def test_alert_acknowledge(make_client, clock):
    c = make_client(device_mode="mock")
    c.post("/api/mock/scenario", json={"scenario": "low_battery"}, headers=ADMIN)
    clock.advance(2)
    alerts = c.get("/api/alerts", headers=ADMIN).json()
    battery = next(a for a in alerts if a["type"] == "low_battery")
    assert c.post(f"/api/alerts/{battery['id']}/ack", headers=ADMIN).status_code == 200
    assert c.post("/api/alerts/ffffffffffff/ack", headers=ADMIN).status_code == 404


def test_weather_cache_and_fallback(tmp_path):
    calls = {"n": 0}
    clock = FakeClock()

    async def fetcher(lat, lon):
        calls["n"] += 1
        if calls["n"] == 3:
            raise ValueError("boom")
        return {
            "available": True, "temperature": 30.0, "humidity": 20.0, "wind_speed": 5.0,
            "weather_code": 0, "condition_ar": "صافٍ", "rain_probability": 5,
        }

    service = WeatherService(make_settings(tmp_path), clock, fetcher)
    asyncio.run(service.refresh())
    asyncio.run(service.refresh())
    assert calls["n"] == 1  # cached
    clock.advance(16 * 60)
    asyncio.run(service.refresh())
    assert calls["n"] == 2
    clock.advance(16 * 60)
    asyncio.run(service.refresh())  # provider fails -> keep stale data
    snap = service.snapshot()
    assert snap["available"] is True and snap["stale"] is True


def test_parse_open_meteo_payload():
    data = parse_open_meteo(
        {
            "current": {"temperature_2m": 33.4, "relative_humidity_2m": 18, "weather_code": 61, "wind_speed_10m": 12},
            "hourly": {"precipitation_probability": [10, 40, 80, 20, None, 0]},
        }
    )
    assert data["rain_probability"] == 80
    assert data["condition_ar"] == "مطر خفيف"


def test_settings_reject_weak_or_shared_secrets(tmp_path):
    from config import ConfigError

    with pytest.raises(ConfigError):
        make_settings(tmp_path, api_key="short")
    with pytest.raises(ConfigError):
        make_settings(tmp_path, device_token="test-api-key-0123456789abcdef")
    with pytest.raises(ConfigError):
        make_settings(tmp_path, cors_origins=("*",))


def test_state_persists_across_restart(make_client):
    c = make_client()
    c.post("/api/plants/active", json={"plant_id": "jasmine"}, headers=ADMIN)
    c2 = make_client()
    assert c2.get("/api/status", headers=ADMIN).json()["active_plant_id"] == "jasmine"


def test_day_fraction_baseline_counter(make_client, clock):
    c = make_client(device_mode="mock")
    first = c.get("/api/status", headers=ADMIN).json()["water_saved_liters"]
    clock.advance(timedelta(hours=1).total_seconds())
    later = c.get("/api/status", headers=ADMIN).json()["water_saved_liters"]
    assert later > first
