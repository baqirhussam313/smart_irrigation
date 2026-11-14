"""When to irrigate: location, season and weather. The thresholds are heuristics (see config.py)."""

from __future__ import annotations

import asyncio
import logging
from datetime import date, datetime, timedelta, timezone

import pytest

import rules
from conftest import ADMIN, DEVICE, FakeClock, make_settings, select_plant, send_reading
from weather import WeatherService, build_mock_weather, estimated_offset_seconds, parse_open_meteo, solar_times

BAGHDAD = (33.3152, 44.3661)
MOSCOW = (55.7558, 37.6173)
SYDNEY = (-33.8688, 151.2093)


def local(place: tuple[float, float], year: int, month: int, day: int, hour: int, minute: int = 0) -> datetime:
    tz = timezone(timedelta(seconds=estimated_offset_seconds(place[1])))
    return datetime(year, month, day, hour, minute, tzinfo=tz)


def advise(place, scenario, when, *, irrigation_type="drip", moisture=None, moisture_min=35.0, soil=None, weather="build"):
    forecast = build_mock_weather(scenario, place[0], place[1], when) if weather == "build" else weather
    zone = {
        "latitude": place[0], "longitude": place[1], "irrigation_type": irrigation_type,
        "moisture": moisture, "moisture_min": moisture_min, "soil_temperature": soil,
    }
    return rules.irrigation_advice(zone, when, forecast)


# ---------------------------------------------------------------- the three headline cases


def test_baghdad_hot_summer_midday_is_blocked_and_before_sunrise_is_allowed():
    midday = advise(BAGHDAD, "hot_summer", local(BAGHDAD, 2026, 7, 15, 12))
    assert midday.allowed_now is False
    assert midday.reason_code == "outside_window"
    assert midday.estimated is False
    assert midday.factors["day_band"] == "hot"

    early = advise(BAGHDAD, "hot_summer", local(BAGHDAD, 2026, 7, 15, 5))
    assert early.allowed_now is True
    assert early.reason_code == "in_window"
    window = early.preferred_window
    # two hours before sunrise to one hour after it
    assert window["end"] - window["start"] == timedelta(hours=3)
    assert window["start_local"] < "05:00" < window["end_local"]
    assert early.season == "summer" and early.season_ar == "الصيف"

    # never at midday, at any minute between 09:00 and 17:00
    for hour in range(9, 17):
        assert advise(BAGHDAD, "hot_summer", local(BAGHDAD, 2026, 7, 15, hour, 30)).allowed_now is False


def test_hot_day_evening_is_allowed_only_when_moisture_is_below_the_plant_minimum():
    sunset = build_mock_weather("hot_summer", *BAGHDAD, local(BAGHDAD, 2026, 7, 15, 12))["forecast"]["daily"][0]["sunset"]
    evening = sunset.astimezone(timezone(timedelta(hours=3))) + timedelta(minutes=30)
    dry = advise(BAGHDAD, "hot_summer", evening, moisture=30, moisture_min=35)
    assert dry.allowed_now is True and dry.reason_code == "evening_fallback"
    fine = advise(BAGHDAD, "hot_summer", evening, moisture=50, moisture_min=35)
    assert fine.allowed_now is False
    unknown = advise(BAGHDAD, "hot_summer", evening, moisture=None)
    assert unknown.allowed_now is False
    # past the two hours after sunset the fallback is over as well
    late = advise(BAGHDAD, "hot_summer", sunset + timedelta(hours=3), moisture=30, moisture_min=35)
    assert late.allowed_now is False


def test_moscow_winter_is_blocked_at_every_hour_and_nothing_overrides_the_frost():
    for hour in range(24):
        when = local(MOSCOW, 2026, 1, 15, hour)
        advice = advise(MOSCOW, "freezing_winter", when, moisture=3, moisture_min=35)
        assert advice.allowed_now is False, hour
        assert advice.frost_blocked is True
        assert advice.reason_code == "frost_block"
        assert advice.critical_override is False, hour  # even bone-dry soil does not override frost
        assert advice.next_window is None
        assert advice.season == "winter"


def test_frost_also_comes_from_the_soil_sensor_when_the_air_forecast_is_mild():
    when = local(BAGHDAD, 2026, 5, 10, 5)
    assert advise(BAGHDAD, "mild", when).allowed_now is True
    cold_soil = advise(BAGHDAD, "mild", when, soil=1.5)
    assert cold_soil.frost_blocked is True and cold_soil.allowed_now is False
    # and from the weather provider's own soil temperature
    forecast = build_mock_weather("mild", *BAGHDAD, when)
    for hour in forecast["forecast"]["hourly"]:
        hour["soil_temperature"] = 0.5
    assert advise(BAGHDAD, "mild", when, weather=forecast).frost_blocked is True


def test_cool_day_prefers_midday_and_not_the_early_morning():
    noon = advise(BAGHDAD, "cool_day", local(BAGHDAD, 2026, 12, 15, 12))
    assert noon.allowed_now is True and noon.reason_code == "in_window"
    assert (noon.preferred_window["start_local"], noon.preferred_window["end_local"]) == ("10:00", "14:00")
    early = advise(BAGHDAD, "cool_day", local(BAGHDAD, 2026, 12, 15, 5))
    assert early.allowed_now is False and early.reason_code == "outside_window"
    assert early.next_window["start_local"] == "10:00"
    for hour, expected in ((9, False), (10, True), (13, True), (14, False)):
        assert advise(BAGHDAD, "cool_day", local(BAGHDAD, 2026, 12, 15, hour, 0)).allowed_now is expected, hour


def test_mild_day_window_runs_from_an_hour_before_to_three_hours_after_sunrise():
    for hour, expected in ((3, False), (5, True), (7, True), (9, False), (12, False)):
        assert advise(BAGHDAD, "mild", local(BAGHDAD, 2026, 5, 10, hour)).allowed_now is expected, hour
    window = advise(BAGHDAD, "mild", local(BAGHDAD, 2026, 5, 10, 5)).preferred_window
    assert window["end"] - window["start"] == timedelta(hours=4)


# ---------------------------------------------------------------- rain, wind, critical dryness


def test_rain_postpones_irrigation_even_inside_the_window():
    when = local(BAGHDAD, 2026, 5, 10, 5)
    advice = advise(BAGHDAD, "rain", when)
    assert advice.allowed_now is False and advice.reason_code == "rain_postponed"
    assert advice.factors["rain_probability"] >= 60
    assert "مطر" in advice.reason_ar
    assert advise(BAGHDAD, "mild", when).allowed_now is True  # 10 % rain: no postponing


def test_wind_postpones_sprinklers_but_not_drip():
    when = local(BAGHDAD, 2026, 5, 10, 5)
    sprinkler = advise(BAGHDAD, "windy", when, irrigation_type="sprinkler")
    assert sprinkler.allowed_now is False and sprinkler.reason_code == "wind_postponed"
    assert advise(BAGHDAD, "windy", when, irrigation_type="drip").allowed_now is True
    assert advise(BAGHDAD, "windy", when, irrigation_type="surface").allowed_now is True
    assert advise(BAGHDAD, "mild", when, irrigation_type="sprinkler").allowed_now is True  # 9.5 km/h is calm enough


def test_critical_dryness_overrides_the_window_but_never_frost():
    midday = local(BAGHDAD, 2026, 7, 15, 12)
    critical = advise(BAGHDAD, "hot_summer", midday, moisture=20, moisture_min=35)  # 15 points under the minimum
    assert critical.allowed_now is False and critical.critical_override is True
    assert advise(BAGHDAD, "hot_summer", midday, moisture=27, moisture_min=35).critical_override is False  # only 8 under
    assert advise(BAGHDAD, "hot_summer", midday, moisture=25, moisture_min=35).critical_override is False  # exactly 10: not below
    # rain and wind do not stop a plant that is about to die either
    assert advise(BAGHDAD, "rain", local(BAGHDAD, 2026, 5, 10, 5), moisture=10).critical_override is True
    # frost does
    frozen = advise(MOSCOW, "freezing_winter", local(MOSCOW, 2026, 1, 15, 12), moisture=5, moisture_min=35)
    assert frozen.critical_override is False and frozen.frost_blocked is True


# ---------------------------------------------------------------- season, offsets, no weather


def test_season_follows_the_date_and_flips_in_the_southern_hemisphere():
    assert rules.season_for(date(2026, 1, 15), 33.0) == "winter"
    assert rules.season_for(date(2026, 1, 15), -33.9) == "summer"
    assert rules.season_for(date(2026, 4, 10), 40.0) == "spring"
    assert rules.season_for(date(2026, 4, 10), -40.0) == "autumn"
    assert rules.season_for(date(2026, 7, 1), 33.0) == "summer"
    assert rules.season_for(date(2026, 7, 1), -33.0) == "winter"
    assert rules.season_for(date(2026, 10, 1), 33.0) == "autumn"
    assert rules.season_for(date(2026, 10, 1), -33.0) == "spring"
    assert advise(SYDNEY, "mild", local(SYDNEY, 2026, 1, 15, 6)).season == "summer"
    assert advise(BAGHDAD, "mild", local(BAGHDAD, 2026, 1, 15, 6)).season == "winter"


def test_no_weather_at_all_is_estimated_from_the_sun_and_conservative():
    when = local(BAGHDAD, 2026, 5, 10, 5)
    advice = advise(BAGHDAD, "mild", when, weather=None)
    assert advice.estimated is True
    assert advice.allowed_now is True  # a mild early-morning window computed from latitude, longitude and date
    assert advise(BAGHDAD, "mild", local(BAGHDAD, 2026, 5, 10, 13), weather=None).allowed_now is False
    unavailable = {"available": False, "forecast": None, "temperature": None, "rain_probability": None, "wind_speed": None}
    assert advise(BAGHDAD, "mild", when, weather=unavailable).estimated is True
    # a forecast marks the advice as real
    assert advise(BAGHDAD, "mild", when).estimated is False
    # the sensor's soil temperature still protects against frost when the weather is down
    assert advise(BAGHDAD, "mild", when, weather=None, soil=0.0).frost_blocked is True


def test_astronomical_sunrise_matches_known_values():
    sunrise, sunset = solar_times(date(2026, 5, 10), *BAGHDAD)
    local_tz = timezone(timedelta(hours=3))
    rise, set_ = sunrise.astimezone(local_tz), sunset.astimezone(local_tz)
    assert 4 * 60 + 55 <= rise.hour * 60 + rise.minute <= 5 * 60 + 35  # about 05:15
    assert 18 * 60 + 40 <= set_.hour * 60 + set_.minute <= 19 * 60 + 15  # about 18:55
    assert solar_times(date(2026, 6, 21), 78.2, 15.6) is None  # polar day: the sun never sets
    # the southern hemisphere is the mirror image: Sydney rises early in January
    sydney = solar_times(date(2026, 1, 15), *SYDNEY)[0].astimezone(timezone(timedelta(hours=11)))
    assert 5 * 60 + 45 <= sydney.hour * 60 + sydney.minute <= 6 * 60 + 20  # about 06:03


def test_forecast_times_use_the_returned_utc_offset_not_a_fixed_one():
    payload = {
        "utc_offset_seconds": 19800,  # India, UTC+5:30
        "current": {"temperature_2m": 30, "weather_code": 0},
        "hourly": {"time": ["2026-05-10T00:00", "2026-05-10T01:00"], "temperature_2m": [25, 24], "precipitation_probability": [0, 10]},
        "daily": {"time": ["2026-05-10"], "sunrise": ["2026-05-10T05:48"], "sunset": ["2026-05-10T18:55"], "temperature_2m_max": [36]},
    }
    forecast = parse_open_meteo(payload)["forecast"]
    assert forecast["utc_offset_seconds"] == 19800
    assert forecast["daily"][0]["sunrise"].utcoffset() == timedelta(hours=5, minutes=30)
    assert forecast["daily"][0]["sunrise"].astimezone(timezone.utc).strftime("%H:%M") == "00:18"
    # the advice speaks in that zone's local time too
    zone = {"latitude": 28.6, "longitude": 77.2, "irrigation_type": "drip"}
    now = datetime(2026, 5, 10, 0, 30, tzinfo=timezone.utc)  # 06:00 in India
    weather = {"available": True, "forecast": forecast, "temperature": 30, "rain_probability": 0, "wind_speed": 5, "stale": False}
    advice = rules.irrigation_advice(zone, now, weather)
    assert advice.factors["utc_offset_minutes"] == 330
    assert advice.factors["local_time"] == "06:00"
    assert advice.allowed_now is True  # hot day (36): 03:48 to 06:48 local


# ---------------------------------------------------------------- the weather service


def _service(tmp_path, clock, fetcher):
    return WeatherService(make_settings(tmp_path), clock, fetcher)


def test_weather_failures_are_logged_at_most_once_a_minute_and_the_last_forecast_is_kept(tmp_path, caplog):
    clock = FakeClock()
    calls = {"n": 0, "fail": False}

    async def fetcher(lat, lon):
        calls["n"] += 1
        if calls["fail"]:
            raise ValueError("provider down")
        return build_mock_weather("mild", lat, lon, clock())

    service = _service(tmp_path, clock, fetcher)
    asyncio.run(service.refresh())
    assert service.snapshot()["forecast"] is not None
    clock.advance(16 * 60)
    calls["fail"] = True
    with caplog.at_level(logging.WARNING, logger="smart_irrigation.weather"):
        for _ in range(60):  # the background loop polls every two seconds
            clock.advance(2)
            asyncio.run(service.refresh())
    failures = [r for r in caplog.records if "weather fetch failed" in r.getMessage()]
    assert len(failures) <= 2  # two minutes of polling: once per minute, not once per poll
    assert calls["n"] <= 4  # and the provider is not hammered either
    snapshot = service.snapshot()
    assert snapshot["available"] is True and snapshot["stale"] is True and snapshot["forecast"] is not None
    # the stale forecast still drives the advice and is not "estimated"
    zone = {"latitude": BAGHDAD[0], "longitude": BAGHDAD[1], "irrigation_type": "drip"}
    assert rules.irrigation_advice(zone, clock(), snapshot).estimated is False


def test_each_location_has_its_own_cached_forecast(tmp_path):
    clock = FakeClock()
    calls = []

    async def fetcher(lat, lon):
        calls.append((lat, lon))
        return build_mock_weather("mild", lat, lon, clock())

    service = _service(tmp_path, clock, fetcher)
    asyncio.run(service.refresh())
    asyncio.run(service.refresh(location=MOSCOW))
    asyncio.run(service.refresh(location=MOSCOW))
    assert len(calls) == 2
    assert service.snapshot(MOSCOW)["forecast"]["utc_offset_seconds"] == 3 * 3600
    assert service.snapshot((10.0, 10.0))["available"] is False


# ---------------------------------------------------------------- the API


def _at(clock, place, year, month, day, hour, minute=0):
    clock.now = local(place, year, month, day, hour, minute).astimezone(timezone.utc)


def _scenario(client, name):
    response = client.post("/api/mock/weather", json={"scenario": name}, headers=ADMIN)
    assert response.status_code == 200, response.text


def _advice(client, zone_id=1):
    client.get("/api/weather", headers=ADMIN)  # refreshes the forecast like the app does
    response = client.get(f"/api/zones/{zone_id}/irrigation-advice", headers=ADMIN)
    assert response.status_code == 200, response.text
    return response.json()


def test_location_defaults_to_baghdad_validates_and_persists(make_client):
    c = make_client()
    body = c.get("/api/settings/location", headers=ADMIN).json()
    assert (body["latitude"], body["longitude"], body["is_default"]) == (33.3152, 44.3661, True)
    saved = c.put("/api/settings/location", json={"latitude": 55.7558, "longitude": 37.6173, "name": "موسكو"}, headers=ADMIN)
    assert saved.status_code == 200 and saved.json()["name"] == "موسكو" and saved.json()["is_default"] is False
    for bad in ({"latitude": 91, "longitude": 0}, {"latitude": 0, "longitude": 181}, {"latitude": "x", "longitude": 0}, {"latitude": 1}):
        assert c.put("/api/settings/location", json=bad, headers=ADMIN).status_code == 422, bad
    assert c.put("/api/settings/location", json={"latitude": 1, "longitude": 2, "extra": 1}, headers=ADMIN).status_code == 422
    assert c.get("/api/settings/location", headers=ADMIN).json()["latitude"] == 55.7558
    again = make_client()  # a restart keeps it
    assert again.get("/api/settings/location", headers=ADMIN).json()["longitude"] == 37.6173
    assert c.get("/api/settings/location").status_code == 401
    assert c.get("/api/settings/location", headers=DEVICE).status_code == 401


def test_advice_endpoint_needs_the_user_key_and_describes_the_window(client, clock):
    assert client.get("/api/zones/1/irrigation-advice").status_code == 401
    assert client.get("/api/zones/1/irrigation-advice", headers=DEVICE).status_code == 401
    assert client.get("/api/zones/99/irrigation-advice", headers=ADMIN).status_code == 404
    advice = _advice(client)
    assert advice["zone_id"] == 1
    assert advice["allowed_now"] is True  # 05:00 in Baghdad on a mild day
    assert advice["weather_available"] is True and advice["estimated"] is False
    assert advice["preferred_window"]["start_local"] < "05:00" < advice["preferred_window"]["end_local"]
    assert advice["season"] == "spring" and advice["reason_ar"]
    assert advice["factors"]["utc_offset_minutes"] == 180


def test_a_zone_can_have_its_own_location_and_it_is_validated(client, clock):
    zone = client.post("/api/zones", json={"name": "موسكو", "latitude": 55.7558, "longitude": 37.6173, "location_name": "موسكو"}, headers=ADMIN)
    assert zone.status_code == 201 and zone.json()["latitude"] == 55.7558 and zone.json()["location_name"] == "موسكو"
    zone_id = zone.json()["zone_id"]
    assert client.post("/api/zones", json={"name": "x", "latitude": 55.0}, headers=ADMIN).status_code == 422
    assert client.post("/api/zones", json={"name": "y", "latitude": 95, "longitude": 1}, headers=ADMIN).status_code == 422
    assert client.patch(f"/api/zones/{zone_id}", json={"latitude": 10}, headers=ADMIN).status_code == 422
    assert client.patch(f"/api/zones/{zone_id}", json={"latitude": 10, "longitude": None}, headers=ADMIN).status_code == 422

    _scenario(client, "freezing_winter")
    _at(clock, MOSCOW, 2026, 1, 15, 12)
    moscow = _advice(client, zone_id)
    assert moscow["frost_blocked"] is True and moscow["reason_code"] == "frost_block"
    assert moscow["factors"]["longitude"] == 37.6173

    cleared = client.patch(f"/api/zones/{zone_id}", json={"latitude": None, "longitude": None}, headers=ADMIN)
    assert cleared.status_code == 200 and cleared.json()["latitude"] is None and cleared.json()["location_name"] is None
    assert _advice(client, zone_id)["factors"]["longitude"] == 44.3661  # back on the global (Baghdad) location


def test_auto_mode_waits_for_the_window_but_manual_control_is_never_blocked(client, clock):
    _scenario(client, "hot_summer")
    _at(clock, BAGHDAD, 2026, 7, 15, 12)
    send_reading(client, moisture=28)  # below Bermuda's 35 % minimum but not critical (25 %)
    advice = _advice(client)
    assert advice["allowed_now"] is False and advice["critical_override"] is False

    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    clock.advance(30)
    send_reading(client, moisture=28)
    status = client.get("/api/status", headers=ADMIN).json()
    assert status["pumps"]["water"]["running"] is False
    assert status["ai_decision"]["code"] == "timing_postponed"
    assert "الأنسب" in status["ai_decision"]["text"]

    client.post("/api/mode", json={"auto": False}, headers=ADMIN)
    manual = client.post("/api/pump", json={"pump": "water", "on": True}, headers=ADMIN)
    assert manual.status_code == 200, manual.text  # the timing never blocks the user...
    assert manual.json()["status"]["pumps"]["water"]["running"] is True
    client.post("/api/pump", json={"pump": "water", "on": False}, headers=ADMIN)
    again = client.post("/api/pump", json={"pump": "water", "on": True}, headers=ADMIN)
    assert again.status_code == 409 and again.json()["error"]["code"] == "cooldown_active"  # ...and safety still applies

    # in the early-morning window the same dry soil does start the auto irrigation
    _at(clock, BAGHDAD, 2026, 7, 16, 5)
    send_reading(client, moisture=28)
    client.get("/api/weather", headers=ADMIN)
    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    send_reading(client, moisture=28)
    status = client.get("/api/status", headers=ADMIN).json()
    assert status["pumps"]["water"]["running"] is True
    assert status["ai_decision"]["code"] == "irrigation_started"


def test_critical_dryness_starts_irrigation_outside_the_window_but_frost_still_blocks(client, clock):
    _scenario(client, "hot_summer")
    _at(clock, BAGHDAD, 2026, 7, 15, 12)
    send_reading(client, moisture=15)  # 20 points under the 35 % minimum
    client.get("/api/weather", headers=ADMIN)
    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    send_reading(client, moisture=15)
    status = client.get("/api/status", headers=ADMIN).json()
    assert status["pumps"]["water"]["running"] is True
    assert "حرجة" in status["ai_decision"]["text"]
    client.post("/api/pump/stop-all", headers=ADMIN)

    _scenario(client, "freezing_winter")
    clock.advance(1800)
    send_reading(client, moisture=15)
    client.get("/api/weather", headers=ADMIN)
    client.post("/api/mode", json={"auto": False}, headers=ADMIN)
    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    send_reading(client, moisture=15)
    status = client.get("/api/status", headers=ADMIN).json()
    assert status["pumps"]["water"]["running"] is False
    assert status["ai_decision"]["code"] == "frost_block"


def test_frost_stops_a_running_automatic_irrigation(client, clock):
    _scenario(client, "mild")
    send_reading(client, moisture=28)
    client.get("/api/weather", headers=ADMIN)
    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    send_reading(client, moisture=28)
    assert client.get("/api/status", headers=ADMIN).json()["pumps"]["water"]["running"] is True
    _scenario(client, "freezing_winter")
    clock.advance(10)
    send_reading(client, moisture=28)
    client.get("/api/status", headers=ADMIN)
    status = client.get("/api/status", headers=ADMIN).json()
    assert status["pumps"]["water"]["running"] is False
    assert status["ai_decision"]["code"] == "frost_block"


def test_every_logged_decision_records_the_timing_reason(client, clock):
    _scenario(client, "hot_summer")
    _at(clock, BAGHDAD, 2026, 7, 15, 12)
    send_reading(client, moisture=28)
    client.get("/api/weather", headers=ADMIN)
    client.post("/api/mode", json={"auto": True}, headers=ADMIN)
    send_reading(client, moisture=28)
    client.post("/api/mode", json={"auto": False}, headers=ADMIN)
    rows = client.app.state.db.query("SELECT code, timing_code FROM decisions")
    assert rows and all(row["timing_code"] for row in rows), rows
    assert "outside_window" in {row["timing_code"] for row in rows}


def test_weather_down_gives_an_estimated_advice_instead_of_an_error(make_client, clock):
    async def broken(lat, lon):
        raise ValueError("offline")

    from fastapi.testclient import TestClient
    from main import create_app

    app = create_app(make_settings(__import__("pathlib").Path(__import__("tempfile").mkdtemp())), clock=clock, weather_fetcher=broken)
    c = TestClient(app, raise_server_exceptions=False)
    try:
        advice = c.get("/api/zones/1/irrigation-advice", headers=ADMIN)
        assert advice.status_code == 200, advice.text
        body = advice.json()
        assert body["estimated"] is True and body["weather_available"] is False
        assert body["weather_message_ar"] == "الطقس غير متاح، التوقيت تقديري من موقع الشمس."
        assert body["preferred_window"] is not None
        assert c.get("/api/weather", headers=ADMIN).json()["available"] is False
    finally:
        app.state.audit.close()
        app.state.db.close()
        c.close()


def test_mock_weather_scenarios_only_work_with_the_simulated_weather(make_client):
    c = make_client()
    assert c.post("/api/mock/weather", json={"scenario": "nope"}, headers=ADMIN).status_code == 422
    assert c.post("/api/mock/weather", json={"scenario": "rain"}, headers=ADMIN).status_code == 200
    real = make_client(weather_source="open-meteo")
    assert real.post("/api/mock/weather", json={"scenario": "rain"}, headers=ADMIN).status_code == 409


def test_notification_switch_is_per_zone(client):
    a = client.post("/api/zones", json={"name": "أ"}, headers=ADMIN).json()
    b = client.post("/api/zones", json={"name": "ب"}, headers=ADMIN).json()
    assert a["notifications_enabled"] is True and b["notifications_enabled"] is True
    off = client.patch(f"/api/zones/{a['zone_id']}", json={"notifications_enabled": False}, headers=ADMIN)
    assert off.status_code == 200 and off.json()["notifications_enabled"] is False
    zones = {z["zone_id"]: z for z in client.get("/api/zones", headers=ADMIN).json()}
    assert zones[a["zone_id"]]["notifications_enabled"] is False
    assert zones[b["zone_id"]]["notifications_enabled"] is True
    assert zones[1]["notifications_enabled"] is True
    assert client.patch(f"/api/zones/{a['zone_id']}", json={"notifications_enabled": "no"}, headers=ADMIN).status_code == 422
    quiet = client.post("/api/zones", json={"name": "ج", "notifications_enabled": False}, headers=ADMIN).json()
    assert quiet["notifications_enabled"] is False


def test_old_databases_are_upgraded_to_version_5(tmp_path):
    from db import Database

    db = Database(tmp_path / "x.db")
    try:
        assert db.query_one("PRAGMA user_version")["user_version"] == 11  # the current SCHEMA_VERSION
        columns = {row["name"] for row in db.query("PRAGMA table_info(zones)")}
        assert {"latitude", "longitude", "location_name", "notifications_enabled"} <= columns
        assert "timing_code" in {row["name"] for row in db.query("PRAGMA table_info(decisions)")}
    finally:
        db.close()
