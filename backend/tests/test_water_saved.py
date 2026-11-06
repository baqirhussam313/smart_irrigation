"""Water saved: one weekly figure, honest about what it compares, never invented for zones that cannot save.

    saved = fixed schedule (2 x 10 min x 12 L/min = 240 L/day) - actual water, per day, never below zero,
    only on days with recorded data, and only for a zone that has a water pump.
"""

from __future__ import annotations

from datetime import date, timedelta

import pytest

from conftest import ADMIN
from stats import NO_DATA_NOTE_AR, NO_PUMP_NOTE_AR, SAVED_NOTE_AR, DayStats, summarize
from test_multizone import api, make_zone

TODAY = date(2026, 11, 6)


def _days(*offsets: int, water: float = 0.0) -> dict[date, DayStats]:
    return {TODAY - timedelta(days=o): DayStats(water_liters=water, samples=1) for o in offsets}


# ---------------------------------------------------------------- the formula (pure)


def test_reference_is_two_runs_of_ten_minutes_at_twelve_litres_a_minute():
    assert 2 * 10 * 12 == 240


def test_a_full_week_of_data_saves_schedule_minus_actual():
    days = _days(1, 2, 3, 4, 5, 6, water=100.0)
    s = summarize(days, 240, "weekly", TODAY, 0.5, None, has_water_pump=True)
    # six full past days counted; today has no data so it is not counted
    assert s["baseline_liters"] == pytest.approx(6 * 240)
    assert s["total_water_liters"] == pytest.approx(600)
    assert s["water_saved_liters"] == pytest.approx(6 * 140)
    assert s["saving_days"] == 6
    assert s["saving_excluded_reason_ar"] is None
    assert s["water_saved_note_ar"] == SAVED_NOTE_AR


def test_a_day_over_the_schedule_saves_nothing_and_never_goes_negative():
    s = summarize(_days(1, water=400.0), 240, "daily", TODAY, 0.0, None)
    assert s["water_saved_liters"] == 0.0


def test_today_counts_only_the_elapsed_share_of_the_schedule():
    s = summarize(_days(0, water=0.0), 240, "daily", TODAY, 0.25, None)
    assert s["water_saved_liters"] == pytest.approx(60.0)


def test_a_zone_without_a_water_pump_saves_nothing_whatever_its_data():
    s = summarize(_days(0, 1, 2, 3, 4, 5, 6), 240, "weekly", TODAY, 0.5, None, has_water_pump=False)
    assert s["water_saved_liters"] == 0.0
    assert s["baseline_liters"] == 0.0
    assert s["saving_days"] == 0
    assert s["saving_excluded_reason_ar"] == NO_PUMP_NOTE_AR
    assert all(p["baseline_liters"] == 0.0 for p in s["points"])


def test_a_new_zone_without_data_saves_nothing_instead_of_the_whole_schedule():
    s = summarize({}, 240, "weekly", TODAY, 0.9, None, has_water_pump=True)
    assert s["water_saved_liters"] == 0.0
    assert s["baseline_liters"] == 0.0
    assert s["saving_excluded_reason_ar"] == NO_DATA_NOTE_AR


def test_days_without_data_inside_the_week_are_not_counted():
    """Two days of data out of seven: the schedule counts twice, not seven times."""
    s = summarize(_days(2, 5, water=40.0), 240, "weekly", TODAY, 0.5, None)
    assert s["baseline_liters"] == pytest.approx(480)
    assert s["water_saved_liters"] == pytest.approx(400)
    assert s["saving_days"] == 2


# ---------------------------------------------------------------- the API: one figure everywhere


def _create_zone_without_pump(client, name: str) -> int:
    response = api(client, "post", "/api/zones", {"name": name})
    assert response.status_code == 201, response.text
    return response.json()["zone_id"]


def test_zone_without_pump_saves_zero_on_every_route(client):
    zone_id = _create_zone_without_pump(client, "بدون مضخة")
    stats = client.get(f"/api/zones/{zone_id}/stats?range=weekly", headers=ADMIN).json()
    status = client.get(f"/api/zones/{zone_id}/status", headers=ADMIN).json()
    summary = client.get("/api/summary?range=weekly", headers=ADMIN).json()
    item = next(z for z in summary["zones"] if z["zone_id"] == zone_id)
    assert stats["water_saved_liters"] == status["water_saved_liters"] == item["water_saved_liters"] == 0.0
    assert stats["saving_excluded_reason_ar"] == NO_PUMP_NOTE_AR
    assert status["saving_excluded_reason_ar"] == NO_PUMP_NOTE_AR
    assert item["saving_excluded_reason_ar"] == NO_PUMP_NOTE_AR


def test_new_zone_counts_only_the_days_it_has_data(client):
    made = make_zone(client, "جديدة")  # one reading today, nothing before
    stats = client.get(f"/api/zones/{made['zone']['zone_id']}/stats?range=weekly", headers=ADMIN).json()
    assert stats["saving_days"] == 1
    assert stats["baseline_liters"] <= 240


def test_the_weekly_figure_is_the_same_on_dashboard_statistics_summary_and_overview(client):
    make_zone(client, "ثانية")
    _create_zone_without_pump(client, "ثالثة")
    summary = client.get("/api/summary?range=weekly", headers=ADMIN).json()
    overview = client.get("/api/overview?range=weekly", headers=ADMIN).json()
    per_zone = 0.0
    for z in summary["zones"]:
        stats = client.get(f"/api/zones/{z['zone_id']}/stats?range=daily", headers=ADMIN).json()
        status = client.get(f"/api/zones/{z['zone_id']}/status", headers=ADMIN).json()
        assert stats["water_saved_liters"] == status["water_saved_liters"] == z["water_saved_liters"]
        per_zone += z["water_saved_liters"]
    assert summary["total_water_saved_liters"] == pytest.approx(per_zone, abs=0.05)
    assert overview["total_water_saved_liters"] == summary["total_water_saved_liters"]


def test_every_route_that_shows_the_figure_carries_the_estimate_note(client):
    assert client.get("/api/status", headers=ADMIN).json()["water_saved_note_ar"] == SAVED_NOTE_AR
    assert client.get("/api/stats", headers=ADMIN).json()["water_saved_note_ar"] == SAVED_NOTE_AR
    assert client.get("/api/summary", headers=ADMIN).json()["water_saved_note_ar"] == SAVED_NOTE_AR
    assert client.get("/api/overview", headers=ADMIN).json()["water_saved_note_ar"] == SAVED_NOTE_AR
    assert SAVED_NOTE_AR == "تقدير مقارنة بجدول ثابت، وليس قياساً"
