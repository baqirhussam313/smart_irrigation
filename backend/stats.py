"""Daily water/fertilizer accounting and soil quality summaries."""

from __future__ import annotations

import random
from dataclasses import dataclass
from datetime import date, datetime, timedelta

from rules import BASELINE_DAILY_LITERS, FERTILIZER_NPK_G_PER_L, PlantProfile

WEEKDAYS_AR = ("الاثنين", "الثلاثاء", "الأربعاء", "الخميس", "الجمعة", "السبت", "الأحد")
DAILY_POINTS = 7
WEEKLY_POINTS = 8


@dataclass
class DayStats:
    water_liters: float = 0.0
    fertilizer_liters: float = 0.0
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


class StatsStore:
    def __init__(self, baseline_daily_liters: float = BASELINE_DAILY_LITERS) -> None:
        self.baseline = baseline_daily_liters
        self.days: dict[date, DayStats] = {}

    def _day(self, day: date) -> DayStats:
        return self.days.setdefault(day, DayStats())

    def seed_history(self, today: date, rng: random.Random, days: int = 7 * WEEKLY_POINTS) -> None:
        """Fill past days with plausible demo history (mock mode only)."""
        for offset in range(days, 0, -1):
            d = today - timedelta(days=offset)
            stats = self._day(d)
            stats.water_liters = round(rng.uniform(80, 210), 1)
            stats.fertilizer_liters = round(rng.uniform(0.5, 2.5), 2) if rng.random() < 0.4 else 0.0
            samples = 24
            stats.samples = samples
            stats.moisture_sum = rng.uniform(40, 60) * samples
            stats.nitrogen_sum = rng.uniform(30, 50) * samples
            stats.phosphorus_sum = rng.uniform(18, 35) * samples
            stats.potassium_sum = rng.uniform(25, 45) * samples

    def add_liters(self, day: date, pump: str, liters: float) -> None:
        if liters <= 0:
            return
        stats = self._day(day)
        if pump == "water":
            stats.water_liters += liters
        else:
            stats.fertilizer_liters += liters

    def add_reading(self, day: date, reading: dict) -> None:
        stats = self._day(day)
        stats.moisture_sum += float(reading["moisture"])
        stats.nitrogen_sum += float(reading["nitrogen"])
        stats.phosphorus_sum += float(reading["phosphorus"])
        stats.potassium_sum += float(reading["potassium"])
        stats.samples += 1

    def _baseline_for(self, day: date, today: date, day_fraction: float) -> float:
        if day > today:
            return 0.0
        if day == today:
            return self.baseline * day_fraction
        return self.baseline

    def water_saved(self, today: date, day_fraction: float, since: date | None = None) -> float:
        total = 0.0
        for d, stats in self.days.items():
            if since is not None and d < since:
                continue
            if d > today:
                continue
            total += max(0.0, self._baseline_for(d, today, day_fraction) - stats.water_liters)
        return round(total, 1)

    def summary(self, range_: str, today: date, day_fraction: float, plant: PlantProfile) -> dict:
        if range_ == "daily":
            buckets = [(today - timedelta(days=i), today - timedelta(days=i)) for i in range(DAILY_POINTS - 1, -1, -1)]
        else:
            buckets = []
            for i in range(WEEKLY_POINTS - 1, -1, -1):
                end = today - timedelta(days=7 * i)
                buckets.append((end - timedelta(days=6), end))

        points = []
        total_water = total_fert = total_baseline = saved = 0.0
        agg = DayStats()
        for start, end in buckets:
            water = fert = baseline = 0.0
            d = start
            while d <= end:
                stats = self.days.get(d)
                day_baseline = self._baseline_for(d, today, day_fraction)
                baseline += day_baseline
                if stats:
                    water += stats.water_liters
                    fert += stats.fertilizer_liters
                    saved += max(0.0, day_baseline - stats.water_liters)
                    agg.moisture_sum += stats.moisture_sum
                    agg.nitrogen_sum += stats.nitrogen_sum
                    agg.phosphorus_sum += stats.phosphorus_sum
                    agg.potassium_sum += stats.potassium_sum
                    agg.samples += stats.samples
                else:
                    saved += day_baseline
                d += timedelta(days=1)
            if range_ == "daily":
                label = "اليوم" if start == today else WEEKDAYS_AR[start.weekday()]
            else:
                label = f"{start.day}/{start.month}"
            points.append(
                {
                    "label": label,
                    "start_date": start.isoformat(),
                    "end_date": end.isoformat(),
                    "water_liters": round(water, 1),
                    "fertilizer_liters": round(fert, 2),
                    "baseline_liters": round(baseline, 1),
                }
            )
            total_water += water
            total_fert += fert
            total_baseline += baseline

        n_g, p_g, k_g = (round(total_fert * c, 1) for c in FERTILIZER_NPK_G_PER_L)
        soil = self._soil(agg, plant)
        return {
            "range": range_,
            "points": points,
            "total_water_liters": round(total_water, 1),
            "baseline_liters": round(total_baseline, 1),
            "water_saved_liters": round(saved, 1),
            "fertilizer": {
                "liters": round(total_fert, 2),
                "nitrogen_g": n_g,
                "phosphorus_g": p_g,
                "potassium_g": k_g,
            },
            "soil": soil,
        }

    @staticmethod
    def _soil(agg: DayStats, plant: PlantProfile) -> dict:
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
        return {
            "avg_moisture": round(moisture, 1),
            "avg_nitrogen": round(nitrogen, 1),
            "avg_phosphorus": round(phosphorus, 1),
            "avg_potassium": round(potassium, 1),
            "score": score,
            "label_ar": _soil_label(score),
        }


def day_fraction(now: datetime, tz) -> float:
    local = now.astimezone(tz)
    seconds = local.hour * 3600 + local.minute * 60 + local.second
    return seconds / 86400
