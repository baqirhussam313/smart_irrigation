"""Phase C2 / stage 1: the land boundary drawn on a real map. Display and estimates only, never a decision or a pump."""

from __future__ import annotations

import ast
import json
import math
import sqlite3
from pathlib import Path

import pytest

import db as dbmodule
import geo
from conftest import ADMIN, make_settings
from db import Database
from fastapi.testclient import TestClient
from geo import LatLon
from main import create_app
from test_advisor import FakeGemini, make_ai_client, new_plant  # noqa: F401 - the fixture is reused
from test_fieldmap import start
from test_multizone import api, make_zone

BACKEND = Path(__file__).resolve().parents[1]
BAGHDAD = LatLon(33.3152, 44.3661)


def square(side_m: float = 100.0, origin: LatLon = BAGHDAD, dx: float = 0.0, dy: float = 0.0) -> list[LatLon]:
    plane = geo.Plane(origin)
    return [plane.to_latlon(p) for p in [(dx, dy), (dx + side_m, dy), (dx + side_m, dy + side_m), (dx, dy + side_m)]]


def pts(points: list[LatLon]) -> list[dict]:
    return [{"latitude": p.lat, "longitude": p.lon} for p in points]


def save_body(points: list[LatLon], **extra) -> dict:
    return {"points": pts(points), "land_type": "farmland", "accepted_area_m2": geo.measure(points).area_m2, **extra}


def preview(client, points: list[LatLon], **extra):
    return client.post("/api/boundary/preview", json={"points": pts(points), **extra}, headers=ADMIN)


def zone_info(client, zone_id: int = 1) -> dict:
    response = client.get(f"/api/zones/{zone_id}", headers=ADMIN)
    assert response.status_code == 200, response.text
    return response.json()


# ------------------------------------------------------------------ the area, against references known without our code


def _ellipsoid_box_area(lat1: float, lat2: float, dlon_deg: float) -> float:
    """Independent reference: integrate M * N * cos(phi) over latitude (Simpson), not the authalic formula in geo.py."""
    a, e2 = geo.WGS84_A, geo._E2
    steps = 2000

    def density(phi: float) -> float:
        w = 1 - e2 * math.sin(phi) ** 2
        return a * (1 - e2) / w**1.5 * a / math.sqrt(w) * math.cos(phi)

    p1, p2 = math.radians(lat1), math.radians(lat2)
    h = (p2 - p1) / steps
    total = density(p1) + density(p2)
    total += sum((4 if i % 2 else 2) * density(p1 + i * h) for i in range(1, steps))
    return total * h / 3 * math.radians(dlon_deg)


@pytest.mark.parametrize(
    "lat1,lat2,dlon",
    [(0.0, 1.0, 1.0), (33.30, 33.31, 0.01), (33.3152, 33.3153, 0.0005), (60.0, 60.2, 0.3), (-34.6, -34.59, 0.02)],
)
def test_geodesic_area_matches_an_independent_ellipsoid_integral(lat1, lat2, dlon):
    box = [LatLon(lat1, 10.0), LatLon(lat1, 10.0 + dlon), LatLon(lat2, 10.0 + dlon), LatLon(lat2, 10.0)]
    assert geo.geodesic_area_m2(box) == pytest.approx(_ellipsoid_box_area(lat1, lat2, dlon), rel=1e-9)


def test_a_square_of_known_side_has_the_known_area():
    result = geo.measure(square(100))
    assert result.area_m2 == pytest.approx(10_000, rel=1e-4)
    assert result.perimeter_m == pytest.approx(400, rel=1e-4)
    assert geo.measure(square(2)).area_m2 == pytest.approx(4, rel=1e-3)


def test_a_345_triangle_scaled_by_ten():
    plane = geo.Plane(BAGHDAD)
    triangle = [plane.to_latlon(p) for p in [(0, 0), (40, 0), (0, 30)]]
    assert geo.measure(triangle).area_m2 == pytest.approx(600, rel=1e-4)


def test_area_does_not_depend_on_the_direction_or_the_first_vertex():
    ring = square(80)
    base = geo.measure(ring).area_m2
    assert geo.measure(list(reversed(ring))).area_m2 == base
    assert geo.measure(ring[2:] + ring[:2]).area_m2 == base


def test_the_centre_of_a_square_is_its_middle():
    result = geo.measure(square(100))
    middle = geo.Plane(BAGHDAD).to_latlon((50, 50))
    assert result.center.lat == pytest.approx(middle.lat, abs=1e-6)
    assert result.center.lon == pytest.approx(middle.lon, abs=1e-6)


# ------------------------------------------------------------------ strict validation


def _error(points: list[LatLon]) -> str:
    with pytest.raises(geo.GeoError) as caught:
        geo.measure(points)
    return caught.value.code


def test_vertex_count_limits():
    assert _error(square()[:2]) == "boundary_too_few_points"
    ring = [BAGHDAD] * 0
    plane = geo.Plane(BAGHDAD)
    big = [plane.to_latlon((200 * math.cos(2 * math.pi * i / 51), 200 * math.sin(2 * math.pi * i / 51))) for i in range(51)]
    assert _error(big) == "boundary_too_many_points"
    fifty = [plane.to_latlon((200 * math.cos(2 * math.pi * i / 50), 200 * math.sin(2 * math.pi * i / 50))) for i in range(50)]
    assert geo.measure(fifty).area_m2 > 0
    assert ring == []


def test_coordinate_range():
    assert _error([LatLon(91, 10), LatLon(91.1, 10), LatLon(91, 10.1)]) == "boundary_out_of_range"
    assert _error([LatLon(10, 181), LatLon(10, 181.1), LatLon(10.1, 181)]) == "boundary_out_of_range"
    assert _error([LatLon(float("inf"), 10), LatLon(1, 10), LatLon(1, 11)]) == "boundary_out_of_range"


def test_a_bowtie_and_other_self_intersections_are_refused():
    plane = geo.Plane(BAGHDAD)
    bowtie = [plane.to_latlon(p) for p in [(0, 0), (100, 100), (100, 0), (0, 100)]]
    assert _error(bowtie) == "boundary_self_intersect"
    star = [plane.to_latlon(p) for p in [(0, 0), (100, 0), (0, 50), (100, 50), (0, 100), (50, 120)]]
    assert _error(star) == "boundary_self_intersect"
    touching = [plane.to_latlon(p) for p in [(0, 0), (100, 0), (100, 100), (50, 0), (0, 100)]]  # a vertex rests on an edge
    assert _error(touching) == "boundary_self_intersect"


def test_a_polygon_that_doubles_back_on_itself_is_refused():
    plane = geo.Plane(BAGHDAD)
    fold = [plane.to_latlon(p) for p in [(0, 0), (100, 0), (50, 0), (50, 80)]]
    assert _error(fold) == "boundary_self_intersect"


def test_duplicate_vertices_are_refused():
    ring = square()
    assert _error([ring[0], ring[0], ring[1], ring[2], ring[3]]) == "boundary_duplicate_vertex"


def test_area_limits_are_one_square_metre_and_one_hundred_hectares():
    plane = geo.Plane(BAGHDAD)
    tiny = [plane.to_latlon(p) for p in [(0, 0), (1, 0), (0, 0.5)]]  # 0.25 m2
    assert _error(tiny) == "boundary_area_too_small"
    assert geo.measure(square(999)).area_m2 <= geo.MAX_AREA_M2
    assert _error(square(1010)) == "boundary_area_too_large"


def test_a_polygon_spanning_more_than_the_allowed_distance_is_refused():
    assert _error([LatLon(10, 10), LatLon(10, 11), LatLon(10.001, 10.5)]) == "boundary_too_wide"


def test_overlap_rules():
    a = square(100)
    assert geo.polygons_overlap(a, square(100, dx=50, dy=50))  # corners cross
    assert geo.polygons_overlap(a, square(40, dx=30, dy=30))  # one inside the other
    assert geo.polygons_overlap(square(40, dx=30, dy=30), a)
    assert geo.polygons_overlap(a, square(100))  # the very same land
    assert not geo.polygons_overlap(a, square(100, dx=100))  # neighbours sharing an edge
    assert not geo.polygons_overlap(a, square(100, dx=300))  # apart


# ------------------------------------------------------------------ preview and confirmed save (API)


def test_preview_returns_the_numbers_and_writes_nothing(client):
    before = zone_info(client)
    response = preview(client, square(100))
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["area_m2"] == pytest.approx(10_000, rel=1e-4) and body["vertices"] == 4
    assert body["center"]["latitude"] == pytest.approx(BAGHDAD.lat, abs=0.001)
    assert "تقدير" in body["estimate_note_ar"] or "استشاري" in body["estimate_note_ar"]
    assert zone_info(client) == before  # preview is read only


def test_preview_shows_current_and_new_water_need_computed_from_the_same_formula(client):
    new_plant(client)  # a plant with a Kc the user entered: the built-in templates leave Kc empty on purpose
    assert client.patch("/api/zones/1", json={"area_m2": 500}, headers=ADMIN).status_code == 200
    need = client.get("/api/zones/1/water-need", headers=ADMIN).json()
    assert need["daily_liters"] is not None
    body = preview(client, square(100), zone_id=1).json()
    expected = body["area_m2"] * need["et0_mm"] * need["kc"] / need["irrigation_efficiency"]
    assert body["projected"]["daily_liters"] == pytest.approx(expected, abs=0.1)
    assert body["current"]["daily_liters"] == need["daily_liters"]
    assert body["current"]["area_m2"] == need["area_m2"]


def test_preview_without_a_zone_uses_the_given_plant_and_has_no_current_figure(client):
    plant = new_plant(client, link=False)
    body = preview(client, square(100), plant_id=plant["id"], irrigation_type="sprinkler").json()
    assert body["current"] is None and body["projected"]["daily_liters"] is not None


def test_saving_needs_the_exact_area_the_user_confirmed(client):
    ring = square(100)
    stale = save_body(ring, accepted_area_m2=geo.measure(ring).area_m2 + 5)
    response = client.put("/api/zones/1/boundary", json=stale, headers=ADMIN)
    assert response.status_code == 409 and response.json()["error"]["code"] == "area_not_confirmed"
    after = zone_info(client)
    assert after["boundary"] is None and after["area_m2"] == 0.0  # nothing changed, silently or otherwise


def test_a_confirmed_save_stores_the_boundary_and_sets_the_area(client):
    ring = square(100)
    response = client.put("/api/zones/1/boundary", json=save_body(ring, land_type="garden"), headers=ADMIN)
    assert response.status_code == 200, response.text
    zone = response.json()
    assert zone["land_type"] == "garden" and len(zone["boundary"]) == 4
    assert zone["area_m2"] == zone["boundary_area_m2"] == pytest.approx(10_000, rel=1e-4)
    assert zone["center_latitude"] == pytest.approx(BAGHDAD.lat, abs=0.001)
    assert zone_info(client) == zone
    assert client.get("/api/zones", headers=ADMIN).json()[0] == zone  # the editor sees every zone's polygon
    new_plant(client)
    need = client.get("/api/zones/1/water-need", headers=ADMIN).json()
    shown = preview(client, ring, zone_id=1).json()["projected"]["daily_liters"]
    assert need["daily_liters"] == pytest.approx(shown, abs=0.1)


def test_the_centre_never_changes_the_system_location_unless_the_user_asks(client):
    ring = square(100, origin=LatLon(30.5, 47.8))  # far from the default location
    location_before = client.get("/api/settings/location", headers=ADMIN).json()
    suggestion = preview(client, ring).json()["location_suggestion"]
    assert suggestion["differs"] is True and suggestion["distance_km"] > 100
    assert suggestion["current_latitude"] == location_before["latitude"]
    assert client.put("/api/zones/1/boundary", json=save_body(ring), headers=ADMIN).status_code == 200
    assert client.get("/api/settings/location", headers=ADMIN).json() == location_before  # saved, location untouched
    again = client.put("/api/zones/1/boundary", json=save_body(ring, use_center_as_system_location=True), headers=ADMIN)
    assert again.status_code == 200
    moved = client.get("/api/settings/location", headers=ADMIN).json()
    assert moved["latitude"] == pytest.approx(30.5, abs=0.01) and moved["is_default"] is False


def test_a_zones_own_weather_location_is_never_touched_by_its_boundary(client):
    made = make_zone(client, "طقس", latitude=36.2, longitude=43.9)
    zid = made["zone"]["zone_id"]
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(square(60), use_center_as_system_location=True), headers=ADMIN).status_code == 200
    zone = zone_info(client, zid)
    assert (zone["latitude"], zone["longitude"]) == (36.2, 43.9)


def test_invalid_boundaries_get_clear_arabic_errors_and_nothing_is_saved(client):
    plane = geo.Plane(BAGHDAD)
    bowtie = [plane.to_latlon(p) for p in [(0, 0), (100, 100), (100, 0), (0, 100)]]
    cases = [(square()[:2], "boundary_too_few_points"), (bowtie, "boundary_self_intersect"), (square(1010), "boundary_area_too_large")]
    for ring, code in cases:
        body = {"points": pts(ring), "land_type": "farmland", "accepted_area_m2": 100}
        response = client.put("/api/zones/1/boundary", json=body, headers=ADMIN)
        assert response.status_code == 422 and response.json()["error"]["code"] == code, response.text
        assert any("؀" <= ch <= "ۿ" for ch in response.json()["error"]["message"])
        assert preview(client, ring).status_code == 422
    assert zone_info(client)["boundary"] is None


def test_malformed_input_is_refused(client):
    ring = square()
    bad_type = {**save_body(ring), "land_type": "volcano"}
    assert client.put("/api/zones/1/boundary", json=bad_type, headers=ADMIN).status_code == 422
    assert client.put("/api/zones/1/boundary", json={**save_body(ring), "extra": 1}, headers=ADMIN).status_code == 422
    assert client.put("/api/zones/1/boundary", json={**save_body(ring), "accepted_area_m2": 0}, headers=ADMIN).status_code == 422
    raw = '{"points": [{"latitude": NaN, "longitude": 1}], "land_type": "other", "accepted_area_m2": 5}'
    nan = client.put("/api/zones/1/boundary", content=raw, headers={**ADMIN, "Content-Type": "application/json"})
    assert nan.status_code == 422
    assert client.put("/api/zones/999/boundary", json=save_body(ring), headers=ADMIN).status_code == 404


def test_boundaries_of_two_zones_may_not_overlap_but_neighbours_may_touch(client):
    other = make_zone(client, "جارة")["zone"]["zone_id"]
    assert client.put("/api/zones/1/boundary", json=save_body(square(100)), headers=ADMIN).status_code == 200
    clash = client.put(f"/api/zones/{other}/boundary", json=save_body(square(100, dx=50, dy=50)), headers=ADMIN)
    assert clash.status_code == 409 and clash.json()["error"]["code"] == "boundary_overlap"
    assert preview(client, square(100, dx=50, dy=50), zone_id=other).status_code == 409
    assert zone_info(client, other)["boundary"] is None
    assert client.put(f"/api/zones/{other}/boundary", json=save_body(square(100, dx=100)), headers=ADMIN).status_code == 200
    # Editing a zone's own boundary is not an overlap with itself.
    assert client.put("/api/zones/1/boundary", json=save_body(square(90)), headers=ADMIN).status_code == 200


def test_clearing_the_boundary_keeps_the_area_so_no_estimate_changes(client):
    client.put("/api/zones/1/boundary", json=save_body(square(100)), headers=ADMIN)
    area = zone_info(client)["area_m2"]
    response = client.delete("/api/zones/1/boundary", headers=ADMIN)
    assert response.status_code == 200
    zone = response.json()
    assert zone["boundary"] is None and zone["land_type"] is None and zone["center_latitude"] is None
    assert zone["area_m2"] == area


def test_the_new_endpoints_need_the_api_key(client):
    ring = square()
    for method, path, body in (
        ("post", "/api/boundary/preview", {"points": pts(ring)}),
        ("put", "/api/zones/1/boundary", save_body(ring)),
        ("delete", "/api/zones/1/boundary", None),
        ("post", "/api/geo/search", {"query": "بغداد"}),
    ):
        response = getattr(client, method)(path, **({"json": body} if body is not None else {}))
        assert response.status_code in (401, 403), (path, response.status_code)


def test_the_audit_log_records_the_save_without_the_coordinates_of_the_land(client, tmp_path):
    ring = square(100)
    client.put("/api/zones/1/boundary", json=save_body(ring, use_center_as_system_location=False), headers=ADMIN)
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert "zone_boundary_set" in text and "area_m2" in text
    for p in ring:
        assert f"{p.lat:.5f}" not in text and f"{p.lon:.5f}" not in text


# ------------------------------------------------------------------ the boundary never reaches a pump


def test_saving_a_boundary_changes_no_pump_limit_and_does_not_stop_or_start_a_pump(client):
    made = make_zone(client, "مضخة")
    zid = made["zone"]["zone_id"]
    assert start(client, zid).status_code == 200
    before = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(square(70)), headers=ADMIN).status_code == 200
    after = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
    assert before["running"] is True and after["running"] is True
    for limit in ("max_run_seconds", "cooldown_seconds", "daily_cap_liters", "flow_liters_per_minute"):
        assert after[limit] == before[limit], limit


@pytest.mark.parametrize(
    "module",
    ["controller.py", "rules.py", "store.py", "mock_device.py", "water.py", "stats.py", "db.py", "advisor.py", "fieldmap.py", "scanner.py"],
)
def test_pump_decision_and_advisor_code_never_import_the_boundary_modules(module):
    imported = _imported(BACKEND / module)
    assert not {"geo", "boundary"} & imported, module


def test_boundary_modules_import_no_pump_or_decision_code():
    assert not {"controller", "rules", "mock_device", "advisor", "fieldmap", "store"} & _imported(BACKEND / "geo.py")
    assert not {"controller", "rules", "mock_device", "advisor", "fieldmap", "store"} & _imported(BACKEND / "boundary.py")


def _imported(path: Path) -> set[str]:
    names: set[str] = set()
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
        if isinstance(node, ast.Import):
            names |= {a.name.split(".")[0] for a in node.names}
        elif isinstance(node, ast.ImportFrom) and node.module:
            names.add(node.module.split(".")[0])
    return names


# ------------------------------------------------------------------ Gemini never sees coordinates or polygons


def test_gemini_never_receives_the_boundary_its_centre_or_any_coordinate(make_ai_client):
    transport = FakeGemini()
    client = make_ai_client(transport)
    ring = square(100, origin=LatLon(33.31234567, 44.36123456))
    assert client.put("/api/zones/1/boundary", json=save_body(ring, use_center_as_system_location=True), headers=ADMIN).status_code == 200
    plant = new_plant(client)
    assert client.post(f"/api/plants/{plant['id']}/advice/generate", headers=ADMIN).status_code == 200
    client.get("/api/zones/1/ai-explanation", headers=ADMIN)
    client.get("/api/summary/ai-text?range=weekly", headers=ADMIN)
    assert transport.calls, "the fake advisor was never called"
    forbidden = [f"{p.lat:.3f}" for p in ring] + [f"{p.lon:.3f}" for p in ring] + ["33.31", "44.36"]
    for call in transport.calls:
        prompt = call["prompt"]
        for token in forbidden:
            assert token not in prompt, token
        lowered = prompt.lower()
        assert "boundary" not in lowered and "polygon" not in lowered and "center_lat" not in lowered and "latitude" not in lowered


# ------------------------------------------------------------------ place search


def _search(client, query="بغداد"):
    return client.post("/api/geo/search", json={"query": query}, headers=ADMIN)


@pytest.fixture
def make_geo_client(tmp_path, clock):
    clients: list[TestClient] = []

    def factory(geo_search_transport=None, **overrides) -> TestClient:
        app = create_app(make_settings(tmp_path, **overrides), clock=clock, geo_search_transport=geo_search_transport)
        client = TestClient(app, raise_server_exceptions=False)
        clients.append(client)
        return client

    yield factory
    for c in clients:
        c.app.state.audit.close()
        c.app.state.db.close()
        c.close()


@pytest.fixture
def search_client(make_geo_client):
    seen: list[str] = []

    def fake(query: str) -> list[dict]:
        seen.append(query)
        return [{"display_name": f"نتيجة {query}", "lat": "33.3", "lon": "44.4", "importance": 0.9}, {"display_name": "", "lat": "x", "lon": "1"}]

    client = make_geo_client(geo_search_transport=fake)
    client.seen = seen  # type: ignore[attr-defined]
    return client


def test_search_returns_places_and_attribution_and_skips_malformed_rows(search_client):
    response = _search(search_client)
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["results"] == [{"name": "نتيجة بغداد", "latitude": 33.3, "longitude": 44.4}]
    assert "OpenStreetMap" in body["attribution"]


def test_search_is_limited_to_one_request_per_second_and_repeats_come_from_the_cache(search_client):
    clock = iter([100.0, 100.2, 101.5])
    boundaries = search_client.app.state.boundaries
    boundaries._monotonic = lambda: next(clock)
    assert _search(search_client, "الموصل").status_code == 200
    limited = _search(search_client, "البصرة")
    assert limited.status_code == 429 and limited.json()["error"]["code"] == "geo_search_rate_limited"
    assert _search(search_client, "الموصل").status_code == 200  # cached: no new upstream request
    assert _search(search_client, "البصرة").status_code == 200  # a second later
    assert search_client.seen == ["الموصل", "البصرة"]


def test_search_can_be_switched_off_by_a_setting(make_geo_client):
    client = make_geo_client(geo_search_enabled=False, geo_search_transport=lambda q: pytest.fail("must not be called"))
    response = _search(client)
    assert response.status_code == 503 and response.json()["error"]["code"] == "geo_search_disabled"


def test_a_failing_search_never_breaks_the_editor(make_geo_client):
    def broken(query: str):
        raise OSError("offline")

    client = make_geo_client(geo_search_transport=broken)
    response = _search(client)
    assert response.status_code == 502 and response.json()["error"]["code"] == "geo_search_failed"
    assert "offline" not in response.text


def test_search_text_is_never_logged(search_client, tmp_path):
    secret = "مزرعة-سرية-9876"
    assert _search(search_client, secret).status_code == 200
    search_client.app.state.audit.close()
    log = tmp_path / "logs" / "control.log"
    assert secret not in (log.read_text(encoding="utf-8") if log.exists() else "")


def test_search_and_validation_reject_bad_queries(search_client):
    assert search_client.post("/api/geo/search", json={"query": "ب"}, headers=ADMIN).status_code == 422
    assert search_client.post("/api/geo/search", json={"query": "x" * 101}, headers=ADMIN).status_code == 422


def test_the_default_search_identifies_the_app_and_uses_the_documented_endpoint(make_geo_client, monkeypatch):
    import httpx

    captured: dict = {}

    class Reply:
        def raise_for_status(self) -> None:
            return None

        def json(self) -> list:
            return []

    def fake_get(url, params=None, headers=None, timeout=None):
        captured.update(url=url, params=params, headers=headers, timeout=timeout)
        return Reply()

    monkeypatch.setattr(httpx, "get", fake_get)
    client = make_geo_client(geo_user_agent="my-app/1.0 (me@example.org)")
    assert _search(client).status_code == 200
    assert captured["url"] == "https://nominatim.openstreetmap.org/search"
    assert captured["headers"]["User-Agent"] == "my-app/1.0 (me@example.org)"
    assert captured["params"]["limit"] == 5 and captured["timeout"] > 0


# ------------------------------------------------------------------ the migration


def test_v6_database_migrates_to_v7_with_null_boundary_columns(tmp_path):
    path = tmp_path / "v6.db"
    conn = sqlite3.connect(path)
    conn.executescript(
        "BEGIN;" + dbmodule.SCHEMA_V1 + dbmodule.MIGRATION_V2 + dbmodule.MIGRATION_V3 + dbmodule.MIGRATION_V4
        + dbmodule.MIGRATION_V5 + dbmodule.MIGRATION_V6 + "PRAGMA user_version = 6; COMMIT;"
    )
    conn.execute("INSERT INTO zones(name, area_m2, created_at) VALUES('حديقة', 120, 't')")
    conn.commit()
    conn.close()
    db = Database(path)
    try:
        assert db.query_one("PRAGMA user_version")["user_version"] == 10  # the current SCHEMA_VERSION
        zone = db.query_one("SELECT * FROM zones")
        assert zone["name"] == "حديقة" and zone["area_m2"] == 120
        for column in ("boundary_json", "land_type", "boundary_area_m2", "center_lat", "center_lon"):
            assert zone[column] is None, column
        with pytest.raises(sqlite3.IntegrityError):
            db.execute("UPDATE zones SET land_type = 'volcano'")
    finally:
        db.close()


def test_existing_zones_without_a_boundary_report_none(client):
    zone = zone_info(client)
    assert zone["boundary"] is None and zone["land_type"] is None and zone["boundary_area_m2"] is None
    assert json.dumps(zone)  # serialisable
