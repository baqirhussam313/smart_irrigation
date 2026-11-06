"""Water / fertilizer statistics maths. Pure functions: no database access.

`summarize()` is the single place where "water saved" is calculated. Both
`/api/stats` (and the zone variant) and the dashboard's `/api/status` call it,
so the two numbers can never disagree:

    saved = fixed schedule volume - actual volume    (per day, never below zero)

The fixed schedule is 2 runs x 10 min x 12 L/min = 240 L per day per zone (`baseline_daily_liters`). A day counts
only when there is something to compare: the zone has a water pump and the day has recorded data. A zone with no
pump, or a new zone with no data yet, saves nothing instead of "saving" the whole schedule.

The totals cover the last 7 days (a week, today included) for both ranges. It is an estimate against a fixed
schedule, never a measurement, and every screen says so with SAVED_NOTE_AR.
"""

from __future__ import annotations

import random
from dataclasses import dataclass
from datetime import date, datetime, timedelta

from rules import FERTILIZER_NPK_G_PER_L, PlantProfile

WEEKDAYS_AR = ("الاثنين", "الثلاثاء", "الأربعاء", "الخميس", "الجمعة", "السبت", "الأحد")
DAILY_POINTS = 7
WEEKLY_POINTS = 8
WEEK_DAYS = 7  # the headline totals always cover the last 7 days
SOIL_NO_PLANT_LABEL = "اختر نباتاً للمنطقة لتقييم جودة التربة"
SAVED_NOTE_AR = "تقدير مقارنة بجدول ثابت، وليس قياساً"
NO_PUMP_NOTE_AR = "لا يُحسب توفير لهذه المجموعة: لا توجد فيها مضخة مياه."
NO_DATA_NOTE_AR = "لا يُحسب توفير لهذه المجموعة بعد: لا توجد بيانات مسجلة في آخر 7 أيام."


@dataclass
class DayStats:
    water_liters: float = 0.0
    fertilizer_liters: float = 0.0
    volume_estimated: bool = False
    moisture_sum: float = 0.0
    nitrogen_sum: float = 0.0
    phosphorus_sum: float = 0.0
    potassium_sum: float = 0.0
    samples: int = 0


def _soil_label(score: int | None) -> str:
    if score is None:
        return "لا توجد بيانات كافية"
    if score >= 80:
        return "ممتازة"
    if score >= 60:
        return "جيدة"
    if score >= 40:
        return "متوسطة"
    return "ضعيفة"


def buckets_for(range_: str, today: date) -> list[tuple[date, date]]:
    if range_ == "daily":
        return [(today - timedelta(days=i), today - timedelta(days=i)) for i in range(DAILY_POINTS - 1, -1, -1)]
    buckets = []
    for i in range(WEEKLY_POINTS - 1, -1, -1):
        end = today - timedelta(days=7 * i)
        buckets.append((end - timedelta(days=6), end))
    return buckets


def window_start(range_: str, today: date) -> date:
    return buckets_for(range_, today)[0][0]


def day_fraction(now: datetime, tz) -> float:
    local = now.astimezone(tz)
    return (local.hour * 3600 + local.minute * 60 + local.second) / 86400


def _baseline_for(day: date, today: date, fraction: float, baseline: float) -> float:
    if day > today:
        return 0.0
    if day == today:
        return baseline * fraction  # the fixed schedule has only run for part of today
    return baseline


def _day_baseline(d: date, today: date, fraction: float, baseline: float, recorded: bool, has_pump: bool) -> float:
    """The fixed schedule's volume for one day, or 0 when there is nothing to compare it with: no water pump in the
    zone, or no data recorded that day (before the zone existed, a new zone, a device that sent nothing)."""
    if not has_pump or not recorded:
        return 0.0
    return _baseline_for(d, today, fraction, baseline)


def generate_history(
    today: date,
    rng: random.Random,
    days: int = 7 * WEEKLY_POINTS,
    water_cap: float = 300.0,
    fertilizer_cap: float = 3.0,
) -> dict[date, DayStats]:
    """Plausible demo history for mock mode. Volumes are flagged as estimated and never exceed the daily pump caps."""
    history: dict[date, DayStats] = {}
    for offset in range(days, 0, -1):
        samples = 24
        history[today - timedelta(days=offset)] = DayStats(
            water_liters=min(round(rng.uniform(80, 210), 1), water_cap),
            fertilizer_liters=min(round(rng.uniform(0.5, 2.5), 2), fertilizer_cap) if rng.random() < 0.4 else 0.0,
            volume_estimated=True,
            moisture_sum=rng.uniform(40, 60) * samples,
            nitrogen_sum=rng.uniform(30, 50) * samples,
            phosphorus_sum=rng.uniform(18, 35) * samples,
            potassium_sum=rng.uniform(25, 45) * samples,
            samples=samples,
        )
    return history


def summarize(
    days: dict[date, DayStats],
    baseline_daily_liters: float,
    range_: str,
    today: date,
    fraction: float,
    plant: PlantProfile | None,
    has_water_pump: bool = True,
) -> dict:
    """`points` are the chart bars of the range (7 days or 8 weeks).

    The totals (water, schedule, saved, fertilizer) are always the last 7 days, today included, whatever the
    range: that is "the week" shown on zone cards, in /api/status and on the statistics screen, so they agree.
    The schedule only counts on days with recorded data, and never for a zone without a water pump.
    """
    points = []
    agg = DayStats()
    for start, end in buckets_for(range_, today):
        water = fert = baseline = 0.0
        estimated = False
        d = start
        while d <= end:
            stats = days.get(d)
            baseline += _day_baseline(d, today, fraction, baseline_daily_liters, stats is not None, has_water_pump)
            if stats:
                water += stats.water_liters
                fert += stats.fertilizer_liters
                estimated = estimated or (stats.volume_estimated and (stats.water_liters > 0 or stats.fertilizer_liters > 0))
                agg.moisture_sum += stats.moisture_sum
                agg.nitrogen_sum += stats.nitrogen_sum
                agg.phosphorus_sum += stats.phosphorus_sum
                agg.potassium_sum += stats.potassium_sum
                agg.samples += stats.samples
            d += timedelta(days=1)
        label = (
            ("اليوم" if start == today else WEEKDAYS_AR[start.weekday()])
            if range_ == "daily"
            else f"{start.day}/{start.month}"
        )
        points.append(
            {
                "label": label,
                "start_date": start.isoformat(),
                "end_date": end.isoformat(),
                "water_liters": round(water, 1),
                "fertilizer_liters": round(fert, 2),
                "baseline_liters": round(baseline, 1),
                "estimated": estimated,
            }
        )

    total_water = total_fert = total_baseline = saved = 0.0
    any_estimated = False
    counted_days = 0
    for offset in range(WEEK_DAYS):
        d = today - timedelta(days=offset)
        stats = days.get(d)
        day_baseline = _day_baseline(d, today, fraction, baseline_daily_liters, stats is not None, has_water_pump)
        if has_water_pump and stats is not None:
            counted_days += 1
        total_baseline += day_baseline
        used = stats.water_liters if stats else 0.0
        saved += max(0.0, day_baseline - used)
        if stats:
            total_water += stats.water_liters
            total_fert += stats.fertilizer_liters
            any_estimated = any_estimated or (
                stats.volume_estimated and (stats.water_liters > 0 or stats.fertilizer_liters > 0)
            )

    n_g, p_g, k_g = (round(total_fert * c, 1) for c in FERTILIZER_NPK_G_PER_L)
    return {
        "range": range_,
        "points": points,
        "total_water_liters": round(total_water, 1),
        "baseline_liters": round(total_baseline, 1),
        "water_saved_liters": round(saved, 1),
        "water_saved_note_ar": SAVED_NOTE_AR,
        "saving_days": counted_days,
        "saving_excluded_reason_ar": (
            NO_PUMP_NOTE_AR if not has_water_pump else (NO_DATA_NOTE_AR if counted_days == 0 else None)
        ),
        "volumes_estimated": any_estimated,
        "fertilizer": {
            "liters": round(total_fert, 2),
            "nitrogen_g": n_g,
            "phosphorus_g": p_g,
            "potassium_g": k_g,
        },
        "soil": _soil(agg, plant),
    }


def _soil(agg: DayStats, plant: PlantProfile | None) -> dict:
    if agg.samples == 0:
        return {
            "avg_moisture": None,
            "avg_nitrogen": None,
            "avg_phosphorus": None,
            "avg_potassium": None,
            "score": None,
            "label_ar": _soil_label(None),
        }
    n = agg.samples
    moisture = agg.moisture_sum / n
    nitrogen = agg.nitrogen_sum / n
    phosphorus = agg.phosphorus_sum / n
    potassium = agg.potassium_sum / n
    result = {
        "avg_moisture": round(moisture, 1),
        "avg_nitrogen": round(nitrogen, 1),
        "avg_phosphorus": round(phosphorus, 1),
        "avg_potassium": round(potassium, 1),
    }
    if plant is None:
        return {**result, "score": None, "label_ar": SOIL_NO_PLANT_LABEL}
    nutrient_score = (
        min(1.0, nitrogen / plant.nitrogen)
        + min(1.0, phosphorus / plant.phosphorus)
        + min(1.0, potassium / plant.potassium)
    ) / 3
    if plant.moisture_min <= moisture <= plant.moisture_target + 10:
        moisture_score = 1.0
    elif moisture < plant.moisture_min:
        moisture_score = max(0.0, moisture / plant.moisture_min)
    else:
        moisture_score = max(0.0, 1 - (moisture - plant.moisture_target - 10) / 30)
    score = int(round((0.6 * nutrient_score + 0.4 * moisture_score) * 100))
    return {**result, "score": score, "label_ar": _soil_label(score)}
