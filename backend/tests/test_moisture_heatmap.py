"""Phase C2 / stage 4: the moisture heat map. An estimate between sensors, display only, computed on request."""

from __future__ import annotations

import ast
import math
import random
import time
from pathlib import Path

import pytest

import geo
from config import ConfigError, MAP_WET_MARGIN
from conftest import ADMIN, make_settings
from geo import LatLon
from test_advisor import FakeGemini, make_ai_client, new_plant  # noqa: F401 - the fixture is reused
from test_boundary import BAGHDAD, save_body, square
from test_multizone import api, device_reading, register_device

BACKEND = Path(__file__).resolve().parents[1]
PLANE = geo.Plane(BAGHDAD)


def at(x: float, y: float) -> LatLon:
    return PLANE.to_latlon((x, y))


def ring_of(coords: list[tuple[float, float]]) -> list[LatLon]:
    return [at(x, y) for x, y in coords]


def cell_center(grid: dict, i: int, j: int) -> LatLon:
    return LatLon(
        grid["south"] + (j + 0.5) * (grid["north"] - grid["south"]) / grid["ny"],
        grid["west"] + (i + 0.5) * (grid["east"] - grid["west"]) / grid["nx"],
    )


def xy(p: LatLon) -> tuple[float, float]:
    return PLANE.to_xy(p)


# ------------------------------------------------------------------ the interpolation itself (IDW, power 2)

SQUARE = ring_of([(0, 0), (100, 0), (100, 100), (0, 100)])


def test_a_cell_midway_between_two_sensors_gets_their_mean():
    first = geo.idw_grid(SQUARE, [(at(25, 50), 20.0), (at(75, 50), 60.0)], 30)
    centre = cell_center(first, first["nx"] // 2, first["ny"] // 2)
    cx, cy = xy(centre)
    grid = geo.idw_grid(SQUARE, [(at(cx - 20, cy), 20.0), (at(cx + 20, cy), 60.0)], 30)
    assert grid["values"][first["ny"] // 2][first["nx"] // 2] == 40.0


def test_a_cell_on_a_sensor_gets_that_sensors_value():
    first = geo.idw_grid(SQUARE, [(at(25, 50), 20.0), (at(75, 50), 60.0)], 30)
    i, j = 20, 40
    here = cell_center(first, i, j)
    grid = geo.idw_grid(SQUARE, [(here, 31.5), (at(80, 80), 70.0)], 30)
    assert grid["values"][j][i] == 31.5


def test_swapping_the_two_values_gives_the_complement_everywhere():
    a = geo.idw_grid(SQUARE, [(at(20, 30), 20.0), (at(80, 70), 60.0)], 30)
    b = geo.idw_grid(SQUARE, [(at(20, 30), 60.0), (at(80, 70), 20.0)], 30)
    for row_a, row_b in zip(a["values"], b["values"]):
        for va, vb in zip(row_a, row_b):
            assert (va is None) == (vb is None)
            if va is not None:
                assert va + vb == pytest.approx(80.0, abs=0.11)  # the weights of the two sensors always add up to one


def test_the_result_does_not_depend_on_the_order_of_the_sensors():
    samples = [(at(10, 10), 25.0), (at(90, 20), 55.0), (at(50, 90), 40.0), (at(30, 60), 70.0), (at(70, 50), 35.0)]
    reference = geo.idw_grid(SQUARE, samples, 30)
    for seed in range(5):
        shuffled = samples[:]
        random.Random(seed).shuffle(shuffled)
        again = geo.idw_grid(SQUARE, shuffled, 30)
        assert again["values"] == reference["values"] and again["far"] == reference["far"]


def test_every_cell_follows_the_inverse_distance_squared_law():
    samples = [(at(15, 25), 22.0), (at(85, 40), 64.0), (at(45, 90), 48.0)]
    grid = geo.idw_grid(SQUARE, samples, 30)
    rng = random.Random(3)
    for _ in range(40):
        j, i = rng.randrange(grid["ny"]), rng.randrange(grid["nx"])
        value = grid["values"][j][i]
        if value is None:
            continue
        cx, cy = xy(cell_center(grid, i, j))
        weights = []
        for p, v in samples:
            sx, sy = xy(p)
            weights.append((1 / ((cx - sx) ** 2 + (cy - sy) ** 2), v))
        expected = sum(w * v for w, v in weights) / sum(w for w, _ in weights)
        assert value == pytest.approx(expected, abs=0.15)


def test_an_estimate_never_leaves_the_range_of_the_readings():
    grid = geo.idw_grid(SQUARE, [(at(15, 25), 22.0), (at(85, 40), 64.0), (at(45, 90), 48.0)], 30)
    assert 22.0 <= grid["min_value"] <= grid["max_value"] <= 64.0


def test_far_cells_are_flagged_by_distance_to_the_nearest_sensor():
    land = ring_of([(0, 0), (200, 0), (200, 200), (0, 200)])
    samples = [(at(10, 10), 30.0), (at(30, 10), 50.0)]
    grid = geo.idw_grid(land, samples, 30)
    rng = random.Random(5)
    flagged = clear = 0
    for _ in range(80):
        j, i = rng.randrange(grid["ny"]), rng.randrange(grid["nx"])
        if grid["values"][j][i] is None:
            continue
        cx, cy = xy(cell_center(grid, i, j))
        nearest = min(math.hypot(cx - xy(p)[0], cy - xy(p)[1]) for p, _ in samples)
        if abs(nearest - 30) < 1.5:
            continue  # right on the limit: the cell-centre rounding could go either way
        assert grid["far"][j][i] == (1 if nearest > 30 else 0)
        flagged += grid["far"][j][i]
        clear += 1 - grid["far"][j][i]
    assert flagged > 0 and clear > 0  # both kinds were really checked
    assert geo.idw_grid(land, samples, 500)["far"] == [[0] * grid["nx"] for _ in range(grid["ny"])]


def test_cells_outside_a_concave_land_are_empty():
    ell = ring_of([(0, 0), (200, 0), (200, 100), (100, 100), (100, 200), (0, 200)])
    grid = geo.idw_grid(ell, [(at(20, 20), 30.0), (at(180, 50), 50.0)], 30)
    inside = sum(1 for row in grid["values"] for v in row if v is not None)
    assert inside == grid["cells_inside"]
    j, i = grid["ny"] - 2, grid["nx"] - 2  # the notch corner is outside the L
    assert grid["values"][j][i] is None
    assert inside / grid["cells_total"] == pytest.approx(0.75, abs=0.05) or inside < grid["cells_total"]


@pytest.mark.parametrize(
    "coords",
    [
        [(0, 0), (1000, 0), (1000, 1000), (0, 1000)],  # the 100 ha maximum
        [(0, 0), (900, 0), (900, 2), (0, 2)],  # a long narrow strip
        [(0, 0), (3, 0), (3, 3), (0, 3)],  # tiny
    ],
)
def test_the_grid_never_exceeds_ten_thousand_cells(coords):
    land = ring_of(coords)
    started = time.perf_counter()
    grid = geo.idw_grid(land, [(at(1, 1), 30.0), (at(coords[2][0] - 1, coords[2][1] - 1), 50.0)], 30)
    assert grid["cells_total"] <= 10_000
    assert grid["nx"] * grid["ny"] == grid["cells_total"] and len(grid["values"]) == grid["ny"]
    assert time.perf_counter() - started < 5


def test_many_sensors_on_a_big_land_stay_within_the_time_budget():
    land = ring_of([(0, 0), (1000, 0), (1000, 1000), (0, 1000)])
    samples = [(at(20 + 19 * (i % 7), 20 + 19 * (i // 7)), 30.0 + i) for i in range(40)]
    started = time.perf_counter()
    geo.idw_grid(land, samples, 30)
    assert time.perf_counter() - started < 5


def test_a_deadline_in_the_past_stops_the_computation():
    with pytest.raises(TimeoutError):
        geo.idw_grid(SQUARE, [(at(20, 20), 30.0), (at(80, 80), 50.0)], 30, deadline=time.monotonic() - 1)


# ------------------------------------------------------------------ the API


def heat_zone(client, positions, moistures, side: float = 100.0, name: str = "حرارة", plant: bool = True):
    """A zone with one moisture sensor per position, a boundary, real positions and a fresh reading each."""
    devices = [register_device(client, f"{name} {i}") for i in range(len(positions))]
    zone = api(client, "post", "/api/zones", {"name": name, "sensor_ids": [d["sensor_ids"][0] for d in devices]})
    assert zone.status_code == 201, zone.text
    zid = zone.json()["zone_id"]
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(square(side)), headers=ADMIN).status_code == 200
    if plant:
        p = new_plant(client, link=False)
        assert client.patch(f"/api/zones/{zid}", json={"plant_id": p["id"]}, headers=ADMIN).status_code == 200
    sensors = [
        {"sensor_id": d["sensor_ids"][0], "latitude": at(x, y).lat, "longitude": at(x, y).lon}
        for d, (x, y) in zip(devices, positions)
        if x is not None
    ]
    if sensors:
        assert client.put("/api/map/geo-layout", json={"sensors": sensors}, headers=ADMIN).status_code == 200
    for d, value in zip(devices, moistures):
        if value is not None:
            assert device_reading(client, d, moisture=value).status_code == 200
    return zid, devices


def heat(client, zid: int):
    response = client.get(f"/api/zones/{zid}/moisture-heatmap", headers=ADMIN)
    assert response.status_code == 200, response.text
    return response.json()


def test_two_sensors_give_a_map_with_everything_the_user_must_see(client, clock):
    zid, _ = heat_zone(client, [(25, 50), (75, 50)], [30.0, 60.0])
    body = heat(client, zid)
    assert body["available"] is True and body["message_ar"] is None
    assert body["label_ar"] == "تقدير بين نقاط القياس وليس قياساً لكل نقطة"
    assert "IDW" in body["method_ar"]
    assert body["sensors_used"] == 2 and {s["moisture"] for s in body["sensors"]} == {30.0, 60.0}
    assert body["excluded_count"] == 0 and body["excluded"] == []
    assert body["last_reading_at"] is not None and body["last_reading_seconds_ago"] == 0
    assert body["freshness_seconds"] == 120  # the system's own "device online" limit
    assert body["far_distance_m"] == 30.0
    grid = body["grid"]
    assert grid["cells_total"] <= 10_000 and 30.0 <= grid["min_value"] <= grid["max_value"] <= 60.0
    plant = new_plant(client, link=False)  # moisture_min 40, target 70
    client.patch(f"/api/zones/{zid}", json={"plant_id": plant["id"]}, headers=ADMIN)
    thresholds = heat(client, zid)["thresholds"]
    assert thresholds["moisture_min"] == 40 and thresholds["moisture_target"] == 70
    assert thresholds["wet_above"] == 70 + MAP_WET_MARGIN  # the same limits as the colours of the map
    clock.advance(30)
    assert heat(client, zid)["last_reading_seconds_ago"] == 30


def test_one_usable_sensor_gives_no_map_and_the_arabic_reason(client):
    zid, _ = heat_zone(client, [(25, 50), (None, None)], [30.0, 60.0])
    body = heat(client, zid)
    assert body["available"] is False and body["grid"] is None
    assert body["message_ar"] == "تحتاج حساسين على الأقل بمواقع حقيقية."
    assert body["sensors_used"] == 1 and body["excluded_count"] == 1
    assert body["excluded"][0]["reason"] == "no_position" and "موقع حقيقي" in body["excluded"][0]["reason_ar"]


def test_each_kind_of_excluded_sensor_is_counted_with_its_reason(client, clock):
    zid, devices = heat_zone(client, [(20, 20), (80, 80), (50, 50), (30, 70), (None, None)], [30.0, 60.0, None, 45.0, 50.0])
    old_sensor = devices[3]["sensor_ids"][0]
    clock.advance(200)  # past the 120 s freshness limit: everyone is now stale...
    for d, v in zip(devices[:2], (31.0, 61.0)):
        assert device_reading(client, d, moisture=v).status_code == 200  # ...except the two that just reported
    body = heat(client, zid)
    reasons = {e["sensor_id"]: e["reason"] for e in body["excluded"]}
    assert reasons == {
        devices[2]["sensor_ids"][0]: "no_reading", old_sensor: "stale", devices[4]["sensor_ids"][0]: "no_position",
    }
    assert body["sensors_used"] == 2 and body["excluded_count"] == 3 and body["available"] is True
    assert {s["moisture"] for s in body["sensors"]} == {31.0, 61.0}


def test_a_sensor_whose_position_left_the_boundary_is_excluded(client):
    zid, devices = heat_zone(client, [(10, 10), (90, 90), (95, 95)], [30.0, 50.0, 40.0])
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(square(50)), headers=ADMIN).status_code == 200
    body = heat(client, zid)
    assert body["sensors_used"] == 1 and body["available"] is False
    assert {e["reason"] for e in body["excluded"]} == {"outside_boundary"} and body["excluded_count"] == 2


def test_only_moisture_sensors_count(client):
    zid, devices = heat_zone(client, [(20, 20), (80, 80), (50, 50)], [30.0, 60.0, 90.0])
    other = devices[2]["sensor_ids"][0]
    assert client.patch(f"/api/sensors/{other}", json={"kind": "temperature"}, headers=ADMIN).status_code == 200
    body = heat(client, zid)
    assert body["sensors_used"] == 2 and body["excluded_count"] == 0  # the temperature sensor is simply not part of it
    assert {s["moisture"] for s in body["sensors"]} == {30.0, 60.0}


def test_a_zone_without_a_boundary_gets_nothing_computed(client):
    made = api(client, "post", "/api/zones", {"name": "بلا حدود"}).json()
    response = client.get(f"/api/zones/{made['zone_id']}/moisture-heatmap", headers=ADMIN)
    assert response.status_code == 409 and response.json()["error"]["code"] == "zone_without_boundary"
    assert any("؀" <= ch <= "ۿ" for ch in response.json()["error"]["message"])
    assert client.get("/api/zones/99999/moisture-heatmap", headers=ADMIN).status_code == 404
    assert client.get("/api/zones/1/moisture-heatmap").status_code in (401, 403)


def test_nothing_is_stored_and_nothing_else_changes(client):
    zid, _ = heat_zone(client, [(25, 50), (75, 50)], [30.0, 60.0])
    db = client.app.state.db
    tables = db.table_names()
    before = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()
    counts = {t: db.query_one(f"SELECT COUNT(*) AS n FROM {t}")["n"] for t in tables}  # noqa: S608
    first = heat(client, zid)
    second = heat(client, zid)
    assert first["grid"] == second["grid"]
    assert db.table_names() == tables and "heatmap" not in " ".join(tables)
    assert {t: db.query_one(f"SELECT COUNT(*) AS n FROM {t}")["n"] for t in tables} == counts  # noqa: S608
    after = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()
    assert after["pump_list"] == before["pump_list"]
    assert after["ai_decision"] == before["ai_decision"] and after["auto_mode"] == before["auto_mode"]


def test_the_audit_log_has_counts_only_and_does_not_fill_up_when_polled(client, tmp_path, clock):
    zid, devices = heat_zone(client, [(25.123456, 50.654321), (75.5, 50.5)], [33.3, 66.6])
    for _ in range(6):
        heat(client, zid)
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert text.count("moisture_heatmap_view") == 1  # six polls, one entry
    p = at(25.123456, 50.654321)
    assert f"{p.lat:.5f}" not in text and f"{p.lon:.5f}" not in text and "33.3" not in text and "66.6" not in text


def test_a_change_in_the_picture_is_logged_again(client, tmp_path):
    zid, devices = heat_zone(client, [(25, 50), (75, 50), (50, 20)], [30.0, 60.0, 45.0])
    heat(client, zid)
    heat(client, zid)
    client.put("/api/map/geo-layout", json={"sensors": []}, headers=ADMIN)
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(square(60)), headers=ADMIN).status_code == 200  # two fall out
    heat(client, zid)
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert text.count("moisture_heatmap_view") == 2


def test_the_far_distance_is_a_setting_and_is_validated(make_client, tmp_path):
    client = make_client(heatmap_far_meters=55.0)
    zid, _ = heat_zone(client, [(25, 50), (75, 50)], [30.0, 60.0])
    assert heat(client, zid)["far_distance_m"] == 55.0
    for bad in (4.9, 500.1, 0.0, -5.0):
        with pytest.raises(ConfigError):
            make_settings(tmp_path, heatmap_far_meters=bad)


def test_a_computation_that_runs_out_of_time_answers_503_in_arabic(client):
    zid, _ = heat_zone(client, [(25, 50), (75, 50)], [30.0, 60.0])
    client.app.state.heatmaps._budget = -1.0
    response = client.get(f"/api/zones/{zid}/moisture-heatmap", headers=ADMIN)
    assert response.status_code == 503 and response.json()["error"]["code"] == "heatmap_timeout"


def test_gemini_never_sees_the_heat_map_its_values_or_any_position(make_ai_client):
    fake = FakeGemini()
    client = make_ai_client(fake)
    assert client.put("/api/zones/1/boundary", json=save_body(square(100)), headers=ADMIN).status_code == 200
    sensor = client.get("/api/zones/1", headers=ADMIN).json()["sensor_ids"][0]
    spot = at(37.77, 61.61)
    client.put("/api/map/geo-layout", json={"sensors": [{"sensor_id": sensor, "latitude": spot.lat, "longitude": spot.lon}]}, headers=ADMIN)
    assert client.get("/api/zones/1/moisture-heatmap", headers=ADMIN).status_code == 200
    plant = new_plant(client)
    client.post(f"/api/plants/{plant['id']}/advice/generate", headers=ADMIN)
    client.get("/api/zones/1/ai-explanation", headers=ADMIN)
    client.get("/api/summary/ai-text", headers=ADMIN)
    assert fake.calls
    for call in fake.calls:
        prompt = call["prompt"].lower()
        assert f"{spot.lat:.4f}" not in prompt and f"{spot.lon:.4f}" not in prompt
        for word in ("heatmap", "heat_map", "idw", "interpolat", "grid", "far_distance", "excluded"):
            assert word not in prompt, word


def _imported(path: Path) -> set[str]:
    names: set[str] = set()
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
        if isinstance(node, ast.Import):
            names |= {a.name.split(".")[0] for a in node.names}
        elif isinstance(node, ast.ImportFrom) and node.module:
            names.add(node.module.split(".")[0])
    return names


@pytest.mark.parametrize(
    "module",
    [
        "controller.py", "rules.py", "store.py", "mock_device.py", "water.py", "stats.py", "db.py", "advisor.py",
        "fieldmap.py", "scanner.py", "boundary.py", "irrigation_elements.py", "geo.py", "weather.py", "security.py",
    ],
)
def test_nothing_that_decides_or_advises_imports_the_heat_map_module(module):
    assert "moisture_heatmap" not in _imported(BACKEND / module), module


def test_the_heat_map_module_imports_no_pump_decision_or_advisor_code():
    banned = {"controller", "rules", "mock_device", "advisor", "fieldmap", "store", "water", "stats", "scanner", "boundary", "irrigation_elements"}
    assert not banned & _imported(BACKEND / "moisture_heatmap.py")


def test_no_schema_change_was_needed():
    import db as dbmodule

    # the heat map is computed on request and stores nothing: v10 only added readings.battery_v (device alerts)
    assert dbmodule.SCHEMA_VERSION == 10
    assert "moisture" not in dbmodule.MIGRATION_V10 and "heat" not in dbmodule.MIGRATION_V10.lower()
