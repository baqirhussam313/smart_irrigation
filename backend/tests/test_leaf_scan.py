"""Leaf scan through Gemini: a fake vision transport stands in for the network, no test touches it."""

from __future__ import annotations

import json
import time

import pytest
from fastapi.testclient import TestClient

from config import LEAF_MIN_CONFIDENCE
from conftest import ADMIN, make_settings
from main import create_app
from scanner import NOT_A_LEAF_MESSAGE_AR, LeafAnalysis, diagnosis_from_analysis

SECRET_KEY = "fake-gemini-key-do-not-leak-0123456789"
MARKER = b"UNIQUE-PHOTO-MARKER-7f3a9c"
PNG = b"\x89PNG\r\n\x1a\n" + MARKER + b"\x00" * 64


def analysis(**overrides) -> dict:
    value = {"is_plant_leaf": True, "confidence": 0.91, "label": "healthy", "severity": "none"}
    value.update(overrides)
    return value


class FakeVision:
    def __init__(self, reply=None, error: Exception | None = None) -> None:
        self.reply = reply if reply is not None else analysis()
        self.error = error
        self.calls: list[dict] = []

    def __call__(self, model: str, prompt: str, schema: dict, timeout: float, image: bytes, mime: str) -> str:
        self.calls.append({"model": model, "prompt": prompt, "schema": schema, "timeout": timeout, "image": image, "mime": mime})
        if self.error:
            raise self.error
        return self.reply if isinstance(self.reply, str) else json.dumps(self.reply)


@pytest.fixture
def make_scan_client(tmp_path, clock):
    clients: list[TestClient] = []

    def factory(vision=None, key: str = SECRET_KEY, transport=None, **overrides) -> TestClient:
        app = create_app(
            make_settings(tmp_path, gemini_api_key=key, **overrides), clock=clock,
            gemini_transport=transport, gemini_vision_transport=vision,
        )
        client = TestClient(app, raise_server_exceptions=False)
        clients.append(client)
        return client

    yield factory
    for c in clients:
        c.app.state.audit.close()
        c.app.state.db.close()
        c.close()


def scan(client: TestClient, data: bytes = PNG, **form):
    return client.post("/api/scan", files={"image": ("leaf.png", data, "image/png")}, data=form, headers=ADMIN)


def assert_not_a_leaf(response) -> None:
    assert response.status_code == 422, response.text
    error = response.json()["error"]
    assert error["code"] == "not_a_leaf" and error["message"] == NOT_A_LEAF_MESSAGE_AR
    assert "سليمة" not in response.text  # a rejected photo is never described as a healthy leaf


# ------------------------------------------------------------------ the four cases


def test_healthy_leaf(make_scan_client):
    fake = FakeVision(analysis(confidence=0.91))
    c = make_scan_client(fake)
    response = scan(c)
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["healthy"] is True and body["label_ar"] == "ورقة سليمة" and body["severity"] == "none"
    assert body["confidence"] == 0.91 and body["is_mock"] is False
    assert fake.calls[0]["mime"] == "image/png" and fake.calls[0]["timeout"] == 20.0


def test_diseased_leaf(make_scan_client):
    c = make_scan_client(FakeVision(analysis(label="powdery_mildew", severity="high", confidence=0.8)))
    body = scan(c).json()
    assert body["healthy"] is False and body["label"] == "powdery_mildew" and body["label_ar"] == "البياض الدقيقي"
    assert body["severity"] == "high" and body["recommendations_ar"]


def test_photo_of_a_person_is_refused(make_scan_client):
    c = make_scan_client(FakeVision(analysis(is_plant_leaf=False, label="not_a_leaf", severity="none", confidence=0.97)))
    assert_not_a_leaf(scan(c))


def test_not_a_leaf_is_refused_even_when_the_model_says_healthy(make_scan_client):
    # The reported bug: a person photo came back "healthy leaf, 91 %". is_plant_leaf=false must win over everything.
    c = make_scan_client(FakeVision(analysis(is_plant_leaf=False, label="healthy", severity="none", confidence=0.91)))
    assert_not_a_leaf(scan(c))


def test_low_confidence_is_refused(make_scan_client):
    c = make_scan_client(FakeVision(analysis(confidence=round(LEAF_MIN_CONFIDENCE - 0.01, 2))))
    assert_not_a_leaf(scan(c))


def test_confidence_at_the_threshold_is_accepted(make_scan_client):
    c = make_scan_client(FakeVision(analysis(confidence=LEAF_MIN_CONFIDENCE)))
    assert scan(c).status_code == 200


def test_threshold_is_a_config_constant():
    leaf = LeafAnalysis(is_plant_leaf=True, confidence=0.5, label="healthy", severity="none")
    with pytest.raises(Exception):
        diagnosis_from_analysis(leaf)
    assert diagnosis_from_analysis(leaf, min_confidence=0.4).healthy


# ------------------------------------------------------------------ bad answers and failures


@pytest.mark.parametrize(
    "reply",
    [
        "not json",
        {"confidence": 0.9, "label": "healthy", "severity": "none"},  # is_plant_leaf missing
        analysis(confidence=1.5),
        analysis(label="healthy", severity="high"),  # healthy yet severe
        analysis(label="black_spot", severity="none"),  # diseased yet no severity
        analysis(label="made_up"),
    ],
)
def test_invalid_output_is_never_a_diagnosis(make_scan_client, reply):
    c = make_scan_client(FakeVision(reply))
    response = scan(c)
    assert response.status_code == 503 and response.json()["error"]["code"] == "scan_unavailable"
    assert c.app.state.db.query("SELECT status FROM ai_calls")[-1]["status"] == "invalid_output"


def test_without_a_key_the_scan_says_so_and_calls_nothing(make_scan_client):
    fake = FakeVision()
    c = make_scan_client(fake, key="")
    response = scan(c)
    assert response.status_code == 503 and response.json()["error"]["code"] == "advisor_disabled"
    assert fake.calls == []


def test_validation_still_comes_first(make_scan_client):
    fake = FakeVision()
    c = make_scan_client(fake)
    assert c.post("/api/scan", files={"image": ("x.png", b"<?php ?>", "image/png")}, headers=ADMIN).status_code == 415
    assert scan(c, plant_id="cactus").status_code == 404
    assert fake.calls == []


@pytest.mark.parametrize("error", [TimeoutError("slow"), ConnectionError("offline"), RuntimeError(f"bad key {SECRET_KEY}")])
def test_failed_call_is_503_and_uses_no_quota(make_scan_client, error):
    c = make_scan_client(FakeVision(error=error))
    response = scan(c)
    assert response.status_code == 503 and response.json()["error"]["code"] == "scan_unavailable"
    assert SECRET_KEY not in response.text
    assert c.app.state.db.query("SELECT * FROM ai_calls WHERE status = 'ok'") == []


def test_slow_call_hits_the_hard_deadline(make_scan_client):
    def slow(model, prompt, schema, timeout, image, mime):
        time.sleep(1.5)
        return json.dumps(analysis())

    c = make_scan_client(slow, gemini_timeout_seconds=0.2)
    started = time.monotonic()
    response = scan(c)
    assert time.monotonic() - started < 1.0
    assert response.status_code == 503
    assert c.app.state.db.query("SELECT status FROM ai_calls")[-1]["status"] == "error:Timeout"


# ------------------------------------------------------------------ the 24 hour quota (timeouts must not use it)


def advice_reply() -> dict:
    return {
        "summary_ar": "نبات يحب الشمس.", "watering_notes_ar": "اسقه عند الجفاف.",
        "fertilizer_notes_ar": "سماد متوازن.", "warning_signs_ar": "اصفرار الأوراق.",
    }


class FlakyText:
    """Times out the first call, then answers."""

    def __init__(self) -> None:
        self.calls = 0

    def __call__(self, model, prompt, schema, timeout):
        self.calls += 1
        if self.calls == 1:
            raise TimeoutError("slow")
        return json.dumps(advice_reply())


def test_a_timeout_does_not_use_the_24_hour_plant_advice_quota(make_scan_client):
    c = make_scan_client(transport=FlakyText())
    plant = c.post(
        "/api/plants", headers=ADMIN,
        json={"name_ar": "نعناع", "kc": 0.9, "moisture_min": 40, "moisture_target": 70, "nitrogen": 60, "phosphorus": 30, "potassium": 40},
    ).json()
    assert c.patch("/api/zones/1", json={"plant_id": plant["id"]}, headers=ADMIN).status_code == 200
    first = c.post(f"/api/plants/{plant['id']}/advice/generate", headers=ADMIN)
    assert first.status_code == 200 and first.json()["status"] == "fallback"
    second = c.post(f"/api/plants/{plant['id']}/advice/generate", headers=ADMIN)  # immediately: not rate limited
    assert second.status_code == 200 and second.json()["status"] == "pending"
    third = c.post(f"/api/plants/{plant['id']}/advice/generate", headers=ADMIN)  # the success does use the quota
    assert third.status_code == 429


# ------------------------------------------------------------------ privacy


def test_photo_is_not_stored_and_key_is_not_logged(make_scan_client, tmp_path):
    fake = FakeVision(error=None)
    c = make_scan_client(fake)
    assert scan(c).status_code == 200
    failing = make_scan_client(FakeVision(error=RuntimeError(f"rejected key {SECRET_KEY}")))
    assert scan(failing).status_code == 503
    assert fake.calls[0]["image"] == PNG  # the photo did reach the (fake) model, in memory

    for client in (c, failing):
        client.app.state.audit.close()
        client.app.state.db.close()
    for path in tmp_path.rglob("*"):
        if path.is_file():
            data = path.read_bytes()
            assert MARKER not in data, f"photo bytes found in {path.name}"
            assert SECRET_KEY.encode() not in data, f"key found in {path.name}"
