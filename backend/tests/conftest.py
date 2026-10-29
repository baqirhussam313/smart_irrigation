from __future__ import annotations

import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from config import Settings  # noqa: E402
from main import create_app  # noqa: E402

API_KEY = "test-api-key-0123456789abcdef"
DEVICE_TOKEN = "test-device-token-0123456789abc"
ADMIN = {"X-API-Key": API_KEY}
DEVICE = {"X-Device-Token": DEVICE_TOKEN}


class FakeClock:
    def __init__(self) -> None:
        # 05:00 local time (UTC+3): inside the mild-day irrigation window in Baghdad, and far from midnight so daily caps never roll over.
        self.now = datetime(2026, 5, 10, 2, 0, tzinfo=timezone.utc)

    def __call__(self) -> datetime:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += timedelta(seconds=seconds)


def make_settings(tmp_path: Path, **overrides) -> Settings:
    values = dict(
        api_key=API_KEY,
        device_token=DEVICE_TOKEN,
        device_mode="real",
        cors_origins=("http://localhost:8080", "http://127.0.0.1:8080"),
        rate_limit="1000/minute",
        log_file=tmp_path / "logs" / "control.log",
        db_file=tmp_path / "data" / "irrigation.db",
        weather_source="mock",
        sensor_offline_seconds=120,
        sim_seed=42,
        background_loop=False,
        enable_docs=False,
    )
    values.update(overrides)
    return Settings(**values)


def good_reading(**overrides) -> dict:
    reading = {
        "device_id": "esp32-garden-01",
        "moisture": 45.0,
        "nitrogen": 40.0,
        "phosphorus": 25.0,
        "potassium": 35.0,
        "soil_temperature": 24.0,
        "reservoir_level": 80.0,
        "battery": 90.0,
        "wifi_rssi": -60,
    }
    reading.update(overrides)
    return reading


@pytest.fixture
def clock() -> FakeClock:
    return FakeClock()


@pytest.fixture
def make_client(tmp_path, clock):
    clients: list[TestClient] = []

    def factory(**overrides) -> TestClient:
        app = create_app(make_settings(tmp_path, **overrides), clock=clock)
        client = TestClient(app, raise_server_exceptions=False)
        clients.append(client)
        return client

    yield factory
    for client in clients:
        client.app.state.audit.close()
        client.app.state.db.close()
        client.close()


@pytest.fixture
def client(make_client) -> TestClient:
    """Real-device mode, one fresh sensor reading, and Bermuda grass selected for the main zone."""
    c = make_client()
    response = c.post("/api/device/readings", json=good_reading(), headers=DEVICE)
    assert response.status_code == 200, response.text
    select_plant(c, "bermuda")
    return c


def select_plant(client: TestClient, plant_id: str = "bermuda", **extra):
    """Plants start empty: pick a built-in template for the main zone."""
    response = client.post("/api/plants/active", json={"plant_id": plant_id, **extra}, headers=ADMIN)
    assert response.status_code == 200, response.text
    return response


def send_reading(client: TestClient, **overrides):
    return client.post("/api/device/readings", json=good_reading(**overrides), headers=DEVICE)
