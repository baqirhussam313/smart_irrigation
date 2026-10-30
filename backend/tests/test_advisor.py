"""Gemini advisor: everything is mocked, no test touches the network."""

from __future__ import annotations

import ast
import json
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from advisor import DISABLED_MESSAGE_AR, collect_numbers, numbers_allowed, numbers_in, template_report_text
from conftest import ADMIN, make_settings
from main import create_app

BACKEND = Path(__file__).resolve().parents[1]
SECRET_KEY = "fake-gemini-key-do-not-leak-0123456789"


def good_advice(**overrides) -> dict:
    advice = {
        "summary_ar": "نبات يحب الشمس ويحتاج ريّاً منتظماً.",
        "watering_notes_ar": "اسقه عند جفاف الطبقة العلوية.",
        "fertilizer_notes_ar": "سماد متوازن كل شهر.",
        "warning_signs_ar": "اصفرار الأوراق علامة زيادة ماء.",
        "kc": 0.8,
        "moisture_min": 30.0,
        "moisture_target": 60.0,
        "nitrogen": 50.0,
        "phosphorus": 30.0,
        "potassium": 40.0,
        "confidence": "medium",
    }
    advice.update(overrides)
    return advice


class FakeGemini:
    """A transport that records prompts and returns canned JSON text (or raises)."""

    def __init__(self, reply=None, error: Exception | None = None) -> None:
        self.reply = reply if reply is not None else good_advice()
        self.error = error
        self.calls: list[dict] = []

    def __call__(self, model: str, prompt: str, schema: dict, timeout: float) -> str:
        self.calls.append({"model": model, "prompt": prompt, "schema": schema, "timeout": timeout})
        if self.error:
            raise self.error
        return self.reply if isinstance(self.reply, str) else json.dumps(self.reply, ensure_ascii=False)


@pytest.fixture
def make_ai_client(tmp_path, clock):
    clients: list[TestClient] = []

    def factory(transport=None, key: str = SECRET_KEY, **overrides) -> TestClient:
        app = create_app(make_settings(tmp_path, gemini_api_key=key, **overrides), clock=clock, gemini_transport=transport)
        client = TestClient(app, raise_server_exceptions=False)
        clients.append(client)
        return client

    yield factory
    for c in clients:
        c.app.state.audit.close()
        c.app.state.db.close()
        c.close()


def new_plant(client: TestClient, link: bool = True, **extra) -> dict:
    """A plant, by default chosen for the main zone (the advisor only advises plants some zone uses)."""
    body = {
        "name_ar": "نعناع", "kc": 0.9, "kc_source_note": "FAO-56", "moisture_min": 40, "moisture_target": 70,
        "nitrogen": 60, "phosphorus": 30, "potassium": 40, **extra,
    }
    response = client.post("/api/plants", json=body, headers=ADMIN)
    assert response.status_code == 201, response.text
    if link:
        linked = client.patch("/api/zones/1", json={"plant_id": response.json()["id"]}, headers=ADMIN)
        assert linked.status_code == 200, linked.text
    return response.json()


def generate(client: TestClient, plant_id: str):
    return client.post(f"/api/plants/{plant_id}/advice/generate", headers=ADMIN)


def plant_of(client: TestClient, plant_id: str) -> dict:
    return next(p for p in client.get("/api/plants", headers=ADMIN).json() if p["id"] == plant_id)


# ------------------------------------------------------------------ hard rule: no path to the pumps


def _imported_modules(path: Path) -> set[str]:
    names: set[str] = set()
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
        if isinstance(node, ast.Import):
            names |= {a.name.split(".")[0] for a in node.names}
        elif isinstance(node, ast.ImportFrom) and node.module:
            names.add(node.module.split(".")[0])
    return names


@pytest.mark.parametrize("module", ["controller.py", "rules.py", "store.py", "mock_device.py", "water.py", "stats.py", "db.py"])
def test_advisor_is_not_imported_by_pump_or_decision_code(module):
    imported = _imported_modules(BACKEND / module)
    assert "advisor" not in imported
    assert not {"google", "genai"} & imported
    names = {n.id for n in ast.walk(ast.parse((BACKEND / module).read_text(encoding="utf-8"))) if isinstance(n, ast.Name)}
    assert not {"Advisor", "advisor"} & names  # not even a variable that could carry advisor output into a decision


def test_advisor_itself_imports_no_pump_code():
    imported = _imported_modules(BACKEND / "advisor.py")
    assert not {"controller", "rules", "store", "mock_device"} & imported


# ------------------------------------------------------------------ disabled without a key


def test_missing_key_disables_every_feature(make_ai_client):
    c = make_ai_client(key="")
    assert c.get("/api/ai/status", headers=ADMIN).json() == {"enabled": False, "message_ar": DISABLED_MESSAGE_AR}
    plant = new_plant(c)
    for response in (
        generate(c, plant["id"]),
        c.post("/api/plants/suggest", json={"name_ar": "ورد"}, headers=ADMIN),
        c.get("/api/zones/1/ai-explanation", headers=ADMIN),
    ):
        assert response.status_code == 503
        assert response.json()["error"]["code"] == "advisor_disabled"
        assert DISABLED_MESSAGE_AR in response.text
    # The app still works and the report paragraph falls back to the template, without any network.
    report = c.get("/api/summary/ai-text", headers=ADMIN)
    assert report.status_code == 200 and report.json()["source"] == "template"


def test_settings_treat_placeholder_key_as_missing(monkeypatch, tmp_path):
    from config import Settings

    monkeypatch.setenv("API_KEY", "a" * 30)
    monkeypatch.setenv("DEVICE_TOKEN", "b" * 30)
    monkeypatch.setenv("GEMINI_API_KEY", "change-me")
    assert Settings.from_env(tmp_path / "none.env").gemini_api_key == ""
    assert "change-me" not in repr(Settings.from_env(tmp_path / "none.env"))
    monkeypatch.setenv("GEMINI_API_KEY", SECRET_KEY)
    settings = Settings.from_env(tmp_path / "none.env")
    assert settings.gemini_api_key == SECRET_KEY
    assert SECRET_KEY not in repr(settings)  # the key never shows up in a log line that prints the settings


# ------------------------------------------------------------------ plant advice, approval, audit


def test_generate_stores_pending_and_changes_nothing(make_ai_client):
    fake = FakeGemini()
    c = make_ai_client(fake)
    plant = new_plant(c)
    before = plant_of(c, plant["id"])
    response = generate(c, plant["id"])
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["status"] == "pending" and body["source"] == "ai" and body["confidence"] == "medium"
    assert body["suggested"]["kc"] == 0.8 and len(body["summary_ar"]) <= 300
    assert body["kc_note_ar"] == "اقتراح من الذكاء الاصطناعي، غير موثّق" and "AI suggestion" not in body["kc_note_ar"]
    assert plant_of(c, plant["id"]) == before  # a suggestion alone never changes plant data
    assert fake.calls[0]["timeout"] == 20.0  # GEMINI_TIMEOUT_SECONDS default
    assert c.get(f"/api/plants/{plant['id']}/advice", headers=ADMIN).json()["id"] == body["id"]


def test_prompt_sends_minimal_data_only(make_ai_client):
    fake = FakeGemini()
    c = make_ai_client(fake, latitude=33.3152, longitude=44.3661)
    plant = new_plant(c)
    c.patch("/api/zones/1", json={"plant_id": plant["id"], "latitude": 33.31523, "longitude": 44.36612}, headers=ADMIN)
    assert generate(c, plant["id"]).status_code == 200
    prompt = fake.calls[0]["prompt"]
    assert "نعناع" in prompt
    for secret in (SECRET_KEY, "test-api-key", "test-device-token", "33.31523", "44.36612"):
        assert secret not in prompt
    assert "33.3" not in prompt and "44.4" not in prompt  # not even rounded: Gemini never receives coordinates


def test_no_prompt_ever_carries_a_coordinate_not_even_a_rounded_one(make_ai_client):
    fake = FakeGemini()
    c = make_ai_client(fake, latitude=33.3152, longitude=44.3661)
    plant = new_plant(c)
    c.patch("/api/zones/1", json={"latitude": 36.2371, "longitude": 43.9512, "location_name": "الموصل"}, headers=ADMIN)
    c.post("/api/settings/location", json={"latitude": 30.5085, "longitude": 47.7835}, headers=ADMIN)
    assert generate(c, plant["id"]).status_code == 200
    c.post("/api/plants/suggest", json={"name_ar": "ورد"}, headers=ADMIN)
    c.get("/api/zones/1/ai-explanation", headers=ADMIN)
    c.get("/api/summary/ai-text", headers=ADMIN)
    assert len(fake.calls) >= 3
    for call in fake.calls:
        prompt = call["prompt"]
        for token in ("36.2", "43.9", "33.3", "44.3", "44.4", "30.5", "47.7", "47.8", "الموصل"):
            assert token not in prompt, token
        for key in ("latitude", "longitude", "location", "lat", "lon", "coordinates"):
            assert f'"{key}"' not in prompt.lower(), key


def test_approve_writes_override_and_audit(make_ai_client):
    c = make_ai_client(FakeGemini())
    plant = new_plant(c, kc=None) if False else new_plant(c)
    advice = generate(c, plant["id"]).json()
    response = c.post(f"/api/plants/{plant['id']}/advice/{advice['id']}/approve", headers=ADMIN)
    assert response.status_code == 200, response.text
    out = response.json()
    assert out["advice"]["status"] == "approved"
    # The user's own verified Kc (0.9 with a source note) stays; the other values are applied.
    assert out["skipped"] == ["kc"]
    assert set(out["applied"]) == {"moisture_min", "moisture_target", "nitrogen", "phosphorus", "potassium"}
    after = plant_of(c, plant["id"])
    assert after["kc"] == 0.9 and after["kc_ai_unverified"] is False
    assert after["moisture_min"] == 30.0 and after["nitrogen"] == 50.0
    db = c.app.state.db
    overrides = {r["field"]: r["value"] for r in db.query("SELECT * FROM plant_overrides WHERE plant_id = ?", (plant["id"],))}
    assert overrides["moisture_min"] == 30.0 and "kc" not in overrides
    audit = {r["field"]: r for r in db.query("SELECT * FROM plant_audit WHERE plant_id = ?", (plant["id"],))}
    assert audit["moisture_min"]["old_value"] == 40 and audit["moisture_min"]["new_value"] == 30.0
    assert audit["moisture_min"]["actor"] == "admin" and audit["moisture_min"]["advice_id"] == advice["id"]
    # A decided suggestion cannot be decided twice.
    again = c.post(f"/api/plants/{plant['id']}/advice/{advice['id']}/approve", headers=ADMIN)
    assert again.status_code == 409


def test_approved_kc_is_marked_unverified_when_user_had_none(make_ai_client):
    c = make_ai_client(FakeGemini())
    c.post("/api/plants/active", json={"plant_id": "bermuda"}, headers=ADMIN)  # template plant, Kc empty
    advice = generate(c, "bermuda").json()
    out = c.post(f"/api/plants/bermuda/advice/{advice['id']}/approve", headers=ADMIN).json()
    assert "kc" in out["applied"] and out["plant"]["kc"] == 0.8
    assert out["plant"]["kc_ai_unverified"] is True


def test_reject_discards_without_change(make_ai_client):
    c = make_ai_client(FakeGemini())
    plant = new_plant(c)
    before = plant_of(c, plant["id"])
    advice = generate(c, plant["id"]).json()
    response = c.post(f"/api/plants/{plant['id']}/advice/{advice['id']}/reject", headers=ADMIN)
    assert response.status_code == 200 and response.json()["advice"]["status"] == "rejected"
    assert plant_of(c, plant["id"]) == before
    assert c.app.state.db.query("SELECT * FROM plant_overrides") == []
    assert c.app.state.db.query("SELECT * FROM plant_audit") == []


def test_approval_that_breaks_a_rule_is_refused_and_changes_nothing(make_ai_client):
    c = make_ai_client(FakeGemini(good_advice(moisture_min=None, moisture_target=35.0)))
    plant = new_plant(c, moisture_min=40, moisture_target=70)  # target 35 would fall below the stored minimum 40
    advice = generate(c, plant["id"]).json()
    response = c.post(f"/api/plants/{plant['id']}/advice/{advice['id']}/approve", headers=ADMIN)
    assert response.status_code == 422
    assert plant_of(c, plant["id"])["moisture_target"] == 70
    assert c.app.state.db.query("SELECT * FROM plant_audit") == []
    assert c.get(f"/api/plants/{plant['id']}/advice", headers=ADMIN).json()["status"] == "pending"


# ------------------------------------------------------------------ plants no zone uses


def test_unlinked_plant_gets_a_clear_arabic_refusal_not_a_generic_error(make_ai_client):
    fake = FakeGemini()
    c = make_ai_client(fake)
    stored = new_plant(c, link=False)  # a plant of the user that no zone uses
    for plant_id in (stored["id"], "jasmine"):  # ... and a built-in template nobody has chosen yet
        response = generate(c, plant_id)
        assert response.status_code == 409
        assert response.json()["error"] == {"code": "plant_not_linked", "message": "اربط هذه النبتة بمجموعة أولاً"}
    assert fake.calls == []  # nothing was sent to Gemini
    assert c.app.state.db.query("SELECT * FROM plant_advice") == []
    # Looking up stored advice for such a plant is a clean 404 with a JSON error body.
    lookup = c.get(f"/api/plants/{stored['id']}/advice", headers=ADMIN)
    assert lookup.status_code == 404 and lookup.json()["error"]["code"] == "advice_not_found"
    # Once a zone uses the plant, advice works.
    c.patch("/api/zones/1", json={"plant_id": stored["id"]}, headers=ADMIN)
    assert generate(c, stored["id"]).status_code == 200


def test_unknown_plant_is_still_not_found(make_ai_client):
    c = make_ai_client(FakeGemini())
    assert generate(c, "no_such_plant").status_code == 404


def test_advice_text_shown_to_the_user_has_no_english_labels(make_ai_client):
    c = make_ai_client(FakeGemini())
    plant = new_plant(c)
    body = generate(c, plant["id"]).json()
    shown = " ".join(str(body[k]) for k in ("kc_note_ar", "disclaimer_ar", "summary_ar"))
    assert not any("a" <= ch.lower() <= "z" for ch in body["kc_note_ar"] + body["disclaimer_ar"]), shown


# ------------------------------------------------------------------ invalid output


@pytest.mark.parametrize(
    "reply",
    [
        "not json at all",
        "{}",
        json.dumps(good_advice(summary_ar="ن" * 301)),
        json.dumps(good_advice(kc=9.0)),
        json.dumps(good_advice(moisture_min=80.0, moisture_target=50.0)),
        json.dumps(good_advice(confidence=None)),
        json.dumps(good_advice(confidence="certain")),
        json.dumps({**good_advice(), "nitrogen": "lots"}),
    ],
)
def test_invalid_output_is_rejected_and_nothing_is_stored(make_ai_client, reply):
    c = make_ai_client(FakeGemini(reply))
    plant = new_plant(c)
    before = plant_of(c, plant["id"])
    response = generate(c, plant["id"])
    assert response.status_code == 200
    body = response.json()
    assert body["status"] == "fallback" and body["source"] == "template" and body["id"] is None and body["suggested"] is None
    assert c.app.state.db.query("SELECT * FROM plant_advice") == []
    missing = c.get(f"/api/plants/{plant['id']}/advice", headers=ADMIN)
    assert missing.status_code == 404 and missing.json()["error"]["code"] == "advice_not_found"  # JSON error, never a bare null
    assert plant_of(c, plant["id"]) == before
    status = c.app.state.db.query("SELECT status FROM ai_calls")[-1]["status"]
    assert status in {"invalid_output"}


@pytest.mark.parametrize("error", [TimeoutError("slow"), ConnectionError("offline"), RuntimeError("boom")])
def test_network_failure_falls_back_to_template(make_ai_client, error):
    c = make_ai_client(FakeGemini(error=error))
    plant = new_plant(c)
    body = generate(c, plant["id"]).json()
    assert body["status"] == "fallback" and body["source"] == "template"
    # A failed call does not use up the daily quota.
    assert c.app.state.db.query("SELECT * FROM ai_calls WHERE status = 'ok'") == []


def test_slow_transport_hits_the_hard_deadline(make_ai_client):
    import time

    def slow(model, prompt, schema, timeout):
        time.sleep(1.5)
        return json.dumps(good_advice())

    c = make_ai_client(slow, gemini_timeout_seconds=0.2)
    plant = new_plant(c)
    started = time.monotonic()
    body = generate(c, plant["id"]).json()
    assert time.monotonic() - started < 1.0  # did not wait for the slow call
    assert body["status"] == "fallback"
    assert c.app.state.db.query("SELECT status FROM ai_calls")[-1]["status"] == "error:Timeout"


# ------------------------------------------------------------------ rate limits


def test_plant_advice_once_per_plant_per_24_hours(make_ai_client, clock):
    fake = FakeGemini()
    c = make_ai_client(fake)
    one, two = new_plant(c), new_plant(c, name_ar="ريحان", link=False)
    assert generate(c, one["id"]).status_code == 200
    again = generate(c, one["id"])
    assert again.status_code == 429 and again.json()["error"]["code"] == "ai_rate_limited"
    c.patch("/api/zones/1", json={"plant_id": two["id"]}, headers=ADMIN)
    assert generate(c, two["id"]).status_code == 200  # another plant is independent
    assert len(fake.calls) == 2
    c.patch("/api/zones/1", json={"plant_id": one["id"]}, headers=ADMIN)
    clock.advance(24 * 3600 + 1)
    assert generate(c, one["id"]).status_code == 200
    assert len(fake.calls) == 3


def test_explanation_cached_for_ten_minutes_per_zone(make_ai_client, clock):
    fake = FakeGemini({"text_ar": "انتظر النظام لأن التربة رطبة."})
    c = make_ai_client(fake)
    first = c.get("/api/zones/1/ai-explanation", headers=ADMIN)
    assert first.status_code == 200, first.text
    assert first.json()["source"] == "ai" and first.json()["cached"] is False
    second = c.get("/api/zones/1/ai-explanation", headers=ADMIN)
    assert second.json()["cached"] is True and len(fake.calls) == 1
    clock.advance(601)
    assert c.get("/api/zones/1/ai-explanation", headers=ADMIN).json()["cached"] is False
    assert len(fake.calls) == 2


def test_explanation_failure_returns_template_text(make_ai_client):
    c = make_ai_client(FakeGemini(error=ConnectionError("offline")))
    body = c.get("/api/zones/1/ai-explanation", headers=ADMIN).json()
    assert body["source"] == "template" and body["text_ar"]


def test_suggest_for_new_plant_stores_nothing(make_ai_client):
    c = make_ai_client(FakeGemini())
    response = c.post("/api/plants/suggest", json={"name_ar": "بابونج"}, headers=ADMIN)
    assert response.status_code == 200 and response.json()["suggested"]["moisture_min"] == 30.0
    assert c.get("/api/plants", headers=ADMIN).json() == []
    assert c.app.state.db.query("SELECT * FROM plant_advice") == []
    assert c.post("/api/plants/suggest", json={"name_ar": "بابونج"}, headers=ADMIN).status_code == 429


# ------------------------------------------------------------------ report summary: numbers must come from the data


def _summary(range_="daily") -> dict:
    return {
        "range": range_, "total_water_liters": 120.5, "total_fertilizer_liters": 2.0, "total_water_saved_liters": 80.0,
        "volumes_estimated": False,
        "zones": [{"zone_id": 1, "name": "الحديقة", "water_liters": 120.5, "water_saved_liters": 80.0}],
    }


def test_number_helpers():
    assert numbers_in("استهلكنا ١٢٠٫٥ لتر و 80 لتر") == [120.5, 80.0]
    assert numbers_allowed("وفّرنا 80 لتراً من 120.5", collect_numbers(_summary()))
    assert not numbers_allowed("وفّرنا 95 لتراً", collect_numbers(_summary()))
    assert not numbers_allowed("وفّرنا ٩٥ لتراً", collect_numbers(_summary()))  # Arabic-Indic digits are checked too
    assert "120.5" in template_report_text(_summary())


def test_report_text_with_numbers_absent_from_the_real_totals_is_rejected(make_ai_client):
    fake = FakeGemini({"text_ar": "استهلكت المنظومة 120.5 لتراً ووفّرت 80 لتراً."})
    c = make_ai_client(fake)
    body = c.get("/api/summary/ai-text", headers=ADMIN).json()
    assert body["source"] == "template"  # real totals are 0 here, so 120.5 is not in the input data


def test_report_rejects_numbers_not_in_the_input(make_ai_client):
    c = make_ai_client(FakeGemini({"text_ar": "استهلكت المنظومة 9999 لتراً وهذا رقم مختلق."}))
    body = c.get("/api/summary/ai-text", headers=ADMIN).json()
    assert body["source"] == "template" and "9999" not in body["text_ar"]
    assert c.app.state.db.query("SELECT status FROM ai_calls ORDER BY id DESC LIMIT 1")[0]["status"] == "numbers_rejected"


def test_report_accepts_text_whose_numbers_are_in_the_data(make_ai_client):
    # With no usage the totals are 0.0; "0" is in the input, so a text that only uses it is accepted.
    c = make_ai_client(FakeGemini({"text_ar": "لم تستهلك المنظومة أي مياه بعد (0 لتر)، وهذا بداية جيدة."}))
    body = c.get("/api/summary/ai-text", headers=ADMIN).json()
    assert body["source"] == "ai"


# ------------------------------------------------------------------ the key never leaks


def test_key_never_appears_in_responses_or_logs(make_ai_client, tmp_path):
    failing = FakeGemini(error=RuntimeError(f"request failed with key {SECRET_KEY}"))
    c = make_ai_client(failing)
    plant = new_plant(c)
    bodies = [
        c.get("/api/ai/status", headers=ADMIN).text,
        generate(c, plant["id"]).text,
        c.get("/api/zones/1/ai-explanation", headers=ADMIN).text,
        c.get("/api/summary/ai-text", headers=ADMIN).text,
        c.get("/api/plants", headers=ADMIN).text,
        c.get("/health").text,
    ]
    for text in bodies:
        assert SECRET_KEY not in text
    c.app.state.audit.close()
    logged = "\n".join(p.read_text(encoding="utf-8") for p in (tmp_path / "logs").glob("*"))
    assert logged and SECRET_KEY not in logged
    rows = json.dumps(c.app.state.db.query("SELECT * FROM ai_calls"), ensure_ascii=False)
    assert SECRET_KEY not in rows and "RuntimeError" in rows


def test_every_call_is_logged_with_feature_input_and_status(make_ai_client):
    c = make_ai_client(FakeGemini())
    plant = new_plant(c)
    generate(c, plant["id"])
    row = c.app.state.db.query("SELECT * FROM ai_calls")[0]
    assert row["feature"] == "plant_advice" and row["status"] == "ok" and "نعناع" in row["input_summary"]


def test_advisor_endpoints_need_the_api_key(make_ai_client):
    c = make_ai_client(FakeGemini())
    assert c.get("/api/ai/status").status_code == 401
    assert c.post("/api/plants/suggest", json={"name_ar": "x"}).status_code == 401
