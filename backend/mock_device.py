"""Simulated microcontroller with soil moisture, NPK, reservoir and battery sensors.

Used when DEVICE_MODE=mock. The simulation is driven by the controller tick:
moisture falls over time, rises while the water pump runs, NPK slowly depletes and
rises during fertigation. Anomaly scenarios make the alert system demonstrable.
"""

from __future__ import annotations

import random
from dataclasses import dataclass
from datetime import datetime, timedelta

TRANSIENT_SCENARIOS = ("leak", "pump_failure", "offline", "out_of_range", "low_battery")

DRY_RATE = 0.02  # moisture %/s lost to evaporation at 25 °C
DRY_RATE_PER_DEGREE = 0.002  # extra %/s per °C above 25
WATER_RISE_RATE = 0.30  # moisture %/s while water reaches the soil
RESERVOIR_DRAIN_RATE = 0.06  # %/s while pumping
LEAK_DRAIN_RATE = 0.15  # %/s while pumping into a leaking pipe
RESERVOIR_REFILL_RATE = 0.01  # %/s from the mains float valve
NPK_DECAY_RATE = 0.001  # mg/kg per second
FERTILIZER_RATES = {"nitrogen": 0.25, "phosphorus": 0.12, "potassium": 0.18}
BATTERY_DRAIN_RATE = 0.0005  # %/s
RANDOM_ANOMALY_PER_SECOND = 1 / 1800  # one random anomaly every ~30 minutes
RANDOM_ANOMALY_SECONDS = (60, 180)


@dataclass
class SimState:
    moisture: float = 52.0
    nitrogen: float = 38.0
    phosphorus: float = 24.0
    potassium: float = 33.0
    soil_temperature: float = 24.0
    reservoir_level: float = 85.0
    battery: float = 92.0
    wifi_rssi: int = -58


def _clamp(value: float, low: float, high: float) -> float:
    return max(low, min(high, value))


class MockDevice:
    def __init__(self, rng: random.Random, scenario: str = "none", device_id: str = "mock-esp32-01") -> None:
        self.rng = rng
        self.device_id = device_id
        self.state = SimState()
        self.scenario = scenario
        self._transient: str | None = None
        self._transient_until: datetime | None = None
        self._rebooting_until: datetime | None = None

    # ------------------------------------------------------------ control

    def set_scenario(self, scenario: str) -> None:
        self.scenario = scenario
        self._transient = None
        self._transient_until = None
        if scenario != "low_battery" and self.state.battery < 25:
            self.state.battery = 90.0

    def reboot(self, now: datetime, seconds: int = 8) -> None:
        self._rebooting_until = now + timedelta(seconds=seconds)

    def is_rebooting(self, now: datetime) -> bool:
        return self._rebooting_until is not None and now < self._rebooting_until

    def active_scenario(self, now: datetime) -> str:
        if self.scenario != "random":
            return self.scenario
        if self._transient and self._transient_until and now < self._transient_until:
            return self._transient
        return "none"

    # ------------------------------------------------------------ simulation

    def _maybe_trigger_random(self, now: datetime, dt: float) -> None:
        if self.scenario != "random":
            return
        if self._transient_until and now < self._transient_until:
            return
        self._transient = None
        if self.rng.random() < min(1.0, RANDOM_ANOMALY_PER_SECOND * dt):
            self._transient = self.rng.choice(TRANSIENT_SCENARIOS)
            self._transient_until = now + timedelta(seconds=self.rng.randint(*RANDOM_ANOMALY_SECONDS))

    def step(self, now: datetime, dt: float, water_seconds: float, fertilizer_seconds: float) -> dict | None:
        """Advance the physics by dt seconds and return a raw reading (or None if silent)."""
        dt = max(0.0, dt)
        self._maybe_trigger_random(now, dt)
        scenario = self.active_scenario(now)
        s = self.state

        dry = (DRY_RATE + max(0.0, s.soil_temperature - 25.0) * DRY_RATE_PER_DEGREE) * dt
        water_reaches_soil = scenario not in ("leak", "pump_failure")
        rise = WATER_RISE_RATE * water_seconds if water_reaches_soil else 0.0
        s.moisture = _clamp(s.moisture - dry + rise + self.rng.uniform(-0.25, 0.25), 5.0, 98.0)

        if scenario == "pump_failure":
            drain = 0.0
        elif scenario == "leak":
            drain = LEAK_DRAIN_RATE * water_seconds
        else:
            drain = RESERVOIR_DRAIN_RATE * water_seconds
        refill = RESERVOIR_REFILL_RATE * max(0.0, dt - water_seconds)
        s.reservoir_level = _clamp(s.reservoir_level - drain + refill, 0.0, 100.0)

        for name, rate in FERTILIZER_RATES.items():
            value = getattr(s, name) - NPK_DECAY_RATE * dt + rate * fertilizer_seconds
            setattr(s, name, _clamp(value + self.rng.uniform(-0.3, 0.3), 1.0, 400.0))

        s.soil_temperature = _clamp(s.soil_temperature + self.rng.uniform(-0.05, 0.05), 15.0, 42.0)
        s.battery = _clamp(s.battery - BATTERY_DRAIN_RATE * dt, 0.0, 100.0)
        if scenario == "low_battery":
            s.battery = min(s.battery, 12.0)
        s.wifi_rssi = int(_clamp(s.wifi_rssi + self.rng.randint(-2, 2), -85, -40))

        if scenario == "offline" or self.is_rebooting(now):
            return None

        reading = {
            "device_id": self.device_id,
            "moisture": round(s.moisture, 1),
            "nitrogen": round(s.nitrogen, 1),
            "phosphorus": round(s.phosphorus, 1),
            "potassium": round(s.potassium, 1),
            "soil_temperature": round(s.soil_temperature, 1),
            "reservoir_level": round(s.reservoir_level, 1),
            "battery": round(s.battery, 1),
            "battery_v": round(3.0 + 1.2 * s.battery / 100, 2),  # one Li-ion cell: about 3.0 V empty, 4.2 V full
            "wifi_rssi": s.wifi_rssi,
        }
        if scenario == "out_of_range":
            reading["moisture"] = self.rng.choice((-7.0, 137.5))
        return reading
