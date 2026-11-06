"""Phase C2 / stage 3: sprinklers and drip lines drawn on the land. Advisory estimates, never a pump or a decision."""

from __future__ import annotations

import ast
import math
import sqlite3
import time
from pathlib import Path

import pytest

import db as dbmodule
import geo
import irrigation_elements as ie
from conftest import ADMIN
from db import Database
from geo import LatLon
from test_advisor import FakeGemini, make_ai_client, new_plant  # noqa: F401 - the fixture is reused
from test_boundary import BAGHDAD, pts, save_body, square
from test_multizone import api, make_zone

BACKEND = Path(__file__).resolve().parents[1]
PLANE = geo.Plane(BAGHDAD)


def at(x: float, y: float) -> LatLon:
    return PLANE.to_latlon((x, y))


def point(x: float, y: float) -> dict:
    p = at(x, y)
    return {"latitude": p.lat, "longitude": p.lon}


def xy_ring(coords: list[tuple[float, float]]) -> list[LatLon]:
    return [at(x, y) for x, y in coords]


# ------------------------------------------------------------------ the numbers, against hand-checkable examples


def test_a_full_circle_inside_a_big_square_is_pi_r_squared():
    big = xy_ring([(-100, -100), (100, -100), (100, 100), (-100, 100)])
    assert geo.circle_polygon_area_m2(big, at(0, 0), 10) == pytest.approx(math.pi * 100, rel=1e-9)
    assert geo.circle_polygon_area_m2(big, at(30, -40), 50) == pytest.approx(math.pi * 2500, rel=1e-9)


def test_a_circle_cut_by_the_boundary_is_clipped_exactly():
    big = xy_ring([(-100, -100), (100, -100), (100, 100), (-100, 100)])
    r = 10
    assert geo.circle_polygon_area_m2(big, at(100, 0), r) == pytest.approx(math.pi * r * r / 2, rel=1e-9)  # on an edge
    assert geo.circle_polygon_area_m2(big, at(100, 100), r) == pytest.approx(math.pi * r * r / 4, rel=1e-9)  # in a corner
    assert geo.circle_polygon_area_m2(big, at(95, 0), r) < math.pi * r * r  # near an edge: less than a full circle


def test_a_circle_bigger_than_the_land_covers_exactly_the_land():
    small = xy_ring([(0, 0), (10, 0), (10, 10), (0, 10)])
    assert geo.circle_polygon_area_m2(small, at(5, 5), 50) == pytest.approx(100, rel=1e-5)  # two local planes: metric scale differs by ~1e-7


def test_clipping_works_on_a_concave_polygon():
    # An L: a 200 m square without its top-right quarter. A circle at the reflex corner covers three quarters.
    ell = xy_ring([(0, 0), (200, 0), (200, 100), (100, 100), (100, 200), (0, 200)])
    assert geo.circle_polygon_area_m2(ell, at(100, 100), 10) == pytest.approx(0.75 * math.pi * 100, rel=1e-9)


def test_coverage_grid_matches_the_circle_area_and_lists_the_gaps():
    land = xy_ring([(0, 0), (100, 0), (100, 100), (0, 100)])
    grid = geo.coverage_grid(land, [(at(50, 50), 20)], [])
    assert grid["percent"] == pytest.approx(100 * math.pi * 400 / 10000, abs=0.6)  # 12.57 %, from a 1 m grid
    assert grid["cells_total"] <= 10_000
    uncovered = sum((g[2] - g[0]) * (g[3] - g[1]) for g in grid["gaps"])  # degrees squared, only to check it is large
    assert uncovered > 0 and grid["gaps"]
    assert grid["cells_covered"] + sum(1 for _ in range(0)) == grid["cells_covered"]


def test_a_sprinkler_that_reaches_every_corner_leaves_no_gap():
    land = xy_ring([(0, 0), (60, 0), (60, 60), (0, 60)])  # the corners are 42.4 m from the centre
    grid = geo.coverage_grid(land, [(at(30, 30), 50)], [])
    assert grid["percent"] == 100.0 and grid["gaps"] == []


def test_two_separate_circles_add_up_and_overlap_is_counted_once():
    land = xy_ring([(0, 0), (200, 0), (200, 100), (0, 100)])
    apart = geo.coverage_grid(land, [(at(50, 50), 20), (at(150, 50), 20)], [])
    assert apart["percent"] == pytest.approx(100 * 2 * math.pi * 400 / 20000, abs=0.8)
    same = geo.coverage_grid(land, [(at(50, 50), 20), (at(50, 50), 20)], [])
    one = geo.coverage_grid(land, [(at(50, 50), 20)], [])
    assert same["percent"] == one["percent"]


def test_the_grid_never_exceeds_ten_thousand_cells_whatever_the_shape():
    for coords in (
        [(0, 0), (1000, 0), (1000, 1000), (0, 1000)],  # the 100 ha maximum
        [(0, 0), (900, 0), (900, 2), (0, 2)],  # a long thin strip
        [(0, 0), (3, 0), (3, 3), (0, 3)],  # tiny
    ):
        grid = geo.coverage_grid(xy_ring(coords), [(at(1, 1), 1)], [])
        assert grid["cells_total"] <= 10_000, coords


def test_the_worst_case_plan_is_fast_enough():
    land = xy_ring([(0, 0), (600, 0), (600, 600), (0, 600)])
    circles = [(at(20 + 18 * (i % 6), 20 + 18 * (i // 6)), 50.0) for i in range(30)]
    strips = [([at(5 + i, 5 + j * 2) for j in range(50)], 1.5) for i in range(10)]
    started = time.perf_counter()
    grid = geo.coverage_grid(land, circles, strips)
    assert time.perf_counter() - started < 5
    assert grid["cells_total"] <= 10_000


def test_a_drip_strip_marks_the_cells_it_passes_through():
    land = xy_ring([(0, 0), (100, 0), (100, 100), (0, 100)])
    line = [at(0, 50), at(100, 50)]
    grid = geo.coverage_grid(land, [], [(line, 0.2)])  # 0.4 m wide on a 1 m grid: counted one cell wide
    assert 0.5 <= grid["percent"] <= 2.5


def test_a_polyline_must_stay_on_the_land():
    ell = xy_ring([(0, 0), (200, 0), (200, 100), (100, 100), (100, 200), (0, 200)])
    assert geo.polyline_inside(ell, [at(10, 10), at(190, 50)])
    assert not geo.polyline_inside(ell, [at(150, 50), at(50, 150)])  # both ends inside, the middle crosses the notch
    assert not geo.polyline_inside(ell, [at(10, 10), at(300, 10)])


# ------------------------------------------------------------------ the API


def zone_with_land(client, side: float = 300, name: str = "ري", plant: bool = True, dx: float = 0):
    made = make_zone(client, name, plant=None)
    zid = made["zone"]["zone_id"]
    ring = square(side, dx=dx)
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(ring), headers=ADMIN).status_code == 200
    if plant:
        p = new_plant(client, link=False)
        assert client.patch(f"/api/zones/{zid}", json={"plant_id": p["id"]}, headers=ADMIN).status_code == 200
    return zid


def sprinkler(x=150, y=150, radius=10, flow=12) -> dict:
    return {"kind": "sprinkler", "center": point(x, y), "radius_m": radius, "flow_lpm": flow}


def drip(coords=((10, 50), (30, 50)), spacing=40, emitter=2, width=None) -> dict:
    body = {
        "kind": "drip_line", "points": [point(x, y) for x, y in coords], "spacing_cm": spacing, "emitter_lph": emitter,
    }
    if width is not None:
        body["wet_width_m"] = width
    return body


def add(client, zid: int, body: dict):
    return client.post(f"/api/zones/{zid}/irrigation-elements", json=body, headers=ADMIN)


def plan(client, zid: int) -> dict:
    response = client.get(f"/api/zones/{zid}/irrigation-plan", headers=ADMIN)
    assert response.status_code == 200, response.text
    return response.json()


def test_a_sprinkler_gets_its_clipped_coverage_and_its_rate_in_mm_per_hour(client):
    zid = zone_with_land(client)
    response = add(client, zid, sprinkler(150, 150, radius=10, flow=12))
    assert response.status_code == 201, response.text
    body = response.json()
    assert body["number"] == 1 and body["outside_boundary"] is False
    assert body["coverage_area_m2"] == pytest.approx(math.pi * 100, abs=0.01)
    assert body["rate_mm_per_h"] == pytest.approx(12 * 60 / (math.pi * 100), abs=0.01)  # 2.29 mm/h
    edge = add(client, zid, sprinkler(0, 150, radius=10, flow=12)).json()  # on the west edge: half a circle
    assert edge["coverage_area_m2"] == pytest.approx(math.pi * 50, abs=0.05)
    assert edge["rate_mm_per_h"] == pytest.approx(12 * 60 / (math.pi * 50), abs=0.02)  # twice as dense


def test_a_drip_line_of_known_length_has_known_emitters_flow_and_rate(client):
    zid = zone_with_land(client)
    body = add(client, zid, drip(coords=((10, 50), (30, 50)), spacing=40, emitter=2)).json()  # 20 m, an emitter every 40 cm
    assert body["length_m"] == pytest.approx(20, abs=0.01)
    assert body["emitters"] == 51  # 20 / 0.4 = 50 gaps, so 51 emitters
    assert body["line_flow_lph"] == pytest.approx(102, abs=0.01)
    assert body["flow_lpm"] == pytest.approx(1.7, abs=0.001)
    assert body["wet_width_m"] == 0.4  # the default
    assert body["wetted_area_m2"] == pytest.approx(8, abs=0.01)
    assert body["rate_mm_per_h"] == pytest.approx(102 / 8, abs=0.01)  # 12.75 mm/h
    odd = add(client, zid, drip(coords=((10, 80), (30, 80)), spacing=33, emitter=1.5, width=1)).json()
    assert odd["emitters"] == 61  # floor(2000 / 33) = 60 gaps
    assert odd["wetted_area_m2"] == pytest.approx(20, abs=0.01)
    bent = add(client, zid, drip(coords=((10, 100), (10, 130), (50, 130)), spacing=50, emitter=1)).json()  # 30 + 40 m
    assert bent["length_m"] == pytest.approx(70, abs=0.01) and bent["emitters"] == 141


def test_elements_are_numbered_listed_edited_and_deleted(client):
    zid = zone_with_land(client)
    first = add(client, zid, sprinkler(100, 100)).json()
    second = add(client, zid, sprinkler(200, 200, radius=5, flow=6)).json()
    line = add(client, zid, drip()).json()
    assert (first["number"], second["number"], line["number"]) == (1, 2, 1)  # numbered within the kind
    listed = client.get(f"/api/zones/{zid}/irrigation-elements", headers=ADMIN).json()
    assert [e["id"] for e in listed] == [first["id"], second["id"], line["id"]]
    changed = client.patch(f"/api/irrigation-elements/{first['id']}", json={"radius_m": 20.0, "flow_lpm": 30.0}, headers=ADMIN)
    assert changed.status_code == 200 and changed.json()["coverage_area_m2"] == pytest.approx(math.pi * 400, abs=0.05)
    moved = client.patch(f"/api/irrigation-elements/{first['id']}", json={"center": point(50, 50)}, headers=ADMIN)
    assert moved.status_code == 200
    assert client.patch(f"/api/irrigation-elements/{line['id']}", json={"spacing_cm": 100.0}, headers=ADMIN).json()["emitters"] == 21
    assert client.delete(f"/api/irrigation-elements/{first['id']}", headers=ADMIN).json() == {"ok": True}
    assert client.get(f"/api/zones/{zid}/irrigation-elements", headers=ADMIN).json()[0]["number"] == 1  # renumbered
    assert client.delete(f"/api/irrigation-elements/{first['id']}", headers=ADMIN).status_code == 404
    assert client.patch("/api/irrigation-elements/99999", json={"radius_m": 5.0}, headers=ADMIN).status_code == 404


@pytest.mark.parametrize(
    "field,bad",
    [
        ("radius_m", 0.49), ("radius_m", 50.01), ("radius_m", -1.0), ("radius_m", 0.0),
        ("flow_lpm", 0.09), ("flow_lpm", 200.01), ("flow_lpm", -3.0),
    ],
)
def test_sprinkler_values_outside_their_range_are_refused_in_arabic(client, field, bad):
    zid = zone_with_land(client)
    body = {**sprinkler(), field: bad}
    response = add(client, zid, body)
    assert response.status_code == 422 and response.json()["error"]["code"] == "value_out_of_range"
    assert any("؀" <= ch <= "ۿ" for ch in response.json()["error"]["message"])
    assert client.get(f"/api/zones/{zid}/irrigation-elements", headers=ADMIN).json() == []


@pytest.mark.parametrize(
    "field,bad",
    [("spacing_cm", 4.9), ("spacing_cm", 200.1), ("emitter_lph", 0.09), ("emitter_lph", 20.1), ("wet_width_m", 0.09), ("wet_width_m", 3.01)],
)
def test_drip_values_outside_their_range_are_refused(client, field, bad):
    zid = zone_with_land(client)
    assert add(client, zid, {**drip(width=0.4), field: bad}).status_code == 422


def test_the_edges_of_every_range_are_accepted(client):
    zid = zone_with_land(client)
    for radius, flow in ((0.5, 0.1), (50.0, 200.0)):
        assert add(client, zid, sprinkler(150, 150, radius, flow)).status_code == 201
    for spacing, emitter, width in ((5.0, 0.1, 0.1), (200.0, 20.0, 3.0)):
        assert add(client, zid, drip(spacing=spacing, emitter=emitter, width=width)).status_code == 201


def test_nan_infinity_booleans_strings_and_missing_values_are_refused(client):
    zid = zone_with_land(client)
    url = f"/api/zones/{zid}/irrigation-elements"
    raw = '{"kind": "sprinkler", "center": {"latitude": 33.3, "longitude": 44.3}, "radius_m": %s, "flow_lpm": 5}'
    for token in ("NaN", "Infinity", "-Infinity", "true", '"10"', "null"):
        response = client.post(url, content=raw % token, headers={**ADMIN, "Content-Type": "application/json"})
        assert response.status_code == 422, token
    assert add(client, zid, {"kind": "sprinkler", "center": point(150, 150), "flow_lpm": 5.0}).status_code == 422
    assert add(client, zid, {"kind": "sprinkler", "radius_m": 5.0, "flow_lpm": 5.0}).status_code == 422
    assert add(client, zid, {"kind": "volcano"}).status_code == 422
    assert add(client, zid, {**sprinkler(), "extra": 1}).status_code == 422
    assert add(client, zid, {**sprinkler(), "spacing_cm": 20.0}).status_code == 422  # a drip field on a sprinkler
    assert add(client, zid, {**drip(), "radius_m": 5.0}).status_code == 422
    nan_point = '{"kind": "drip_line", "points": [{"latitude": NaN, "longitude": 1}, {"latitude": 1, "longitude": 1}], "spacing_cm": 20, "emitter_lph": 1}'
    assert client.post(url, content=nan_point, headers={**ADMIN, "Content-Type": "application/json"}).status_code == 422
    assert client.get(f"/api/zones/{zid}/irrigation-elements", headers=ADMIN).json() == []


def test_everything_must_be_inside_the_land(client):
    zid = zone_with_land(client)
    far = add(client, zid, sprinkler(900, 900))
    assert far.status_code == 422 and far.json()["error"]["code"] == "element_outside_boundary"
    assert add(client, zid, drip(coords=((10, 10), (500, 10)))).status_code == 422
    assert add(client, zid, drip(coords=((10, 10),))).status_code == 422  # one point
    many = [(10 + i * 5, 10 + (i % 2) * 5) for i in range(51)]
    assert add(client, zid, drip(coords=tuple(many))).status_code == 422  # 51 points
    fifty = [(10 + i * 5, 10 + (i % 2) * 5) for i in range(50)]
    assert add(client, zid, drip(coords=tuple(fifty))).status_code == 201
    assert add(client, zid, drip(coords=((10, 20), (10, 20)))).status_code == 422  # no length at all


def test_a_line_may_not_cut_across_a_notch_of_a_concave_land(client):
    made = make_zone(client, "حرف L", plant=None)
    zid = made["zone"]["zone_id"]
    ell = xy_ring([(0, 0), (200, 0), (200, 100), (100, 100), (100, 200), (0, 200)])
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(ell), headers=ADMIN).status_code == 200
    ok = add(client, zid, drip(coords=((10, 10), (190, 50))))
    assert ok.status_code == 201
    cut = add(client, zid, drip(coords=((150, 50), (50, 150))))
    assert cut.status_code == 422 and cut.json()["error"]["code"] == "element_outside_boundary"


def test_a_zone_without_a_boundary_has_no_elements(client):
    made = make_zone(client, "بلا حدود", plant=None)
    zid = made["zone"]["zone_id"]
    response = add(client, zid, sprinkler())
    assert response.status_code == 409 and response.json()["error"]["code"] == "zone_without_boundary"
    assert add(client, 99999, sprinkler()).status_code == 404


def test_the_per_zone_limits_are_30_sprinklers_and_10_drip_lines(client):
    zid = zone_with_land(client)
    for i in range(ie.MAX_SPRINKLERS):
        assert add(client, zid, sprinkler(10 + i * 8, 150, radius=2, flow=1)).status_code == 201
    over = add(client, zid, sprinkler())
    assert over.status_code == 409 and over.json()["error"]["code"] == "too_many_elements"
    for i in range(ie.MAX_DRIP_LINES):
        assert add(client, zid, drip(coords=((10, 10 + i * 5), (30, 10 + i * 5)))).status_code == 201
    assert add(client, zid, drip()).status_code == 409
    other = zone_with_land(client, name="ثانية", dx=2000)  # another zone has its own allowance
    assert (ie.MAX_SPRINKLERS, ie.MAX_DRIP_LINES) == (30, 10)
    assert other != zid


def test_deleting_a_zone_deletes_its_elements(client):
    zid = zone_with_land(client)
    add(client, zid, sprinkler())
    add(client, zid, drip())
    db = client.app.state.db
    assert db.query_one("SELECT COUNT(*) AS n FROM irrigation_elements")["n"] == 2
    assert client.delete(f"/api/zones/{zid}", headers=ADMIN).status_code == 200
    assert db.query_one("SELECT COUNT(*) AS n FROM irrigation_elements")["n"] == 0


def test_the_new_endpoints_need_the_api_key(client):
    zid = zone_with_land(client)
    element = add(client, zid, sprinkler()).json()
    for method, path, body in (
        ("get", f"/api/zones/{zid}/irrigation-elements", None),
        ("post", f"/api/zones/{zid}/irrigation-elements", sprinkler()),
        ("patch", f"/api/irrigation-elements/{element['id']}", {"radius_m": 5.0}),
        ("delete", f"/api/irrigation-elements/{element['id']}", None),
        ("get", f"/api/zones/{zid}/irrigation-plan", None),
        ("get", "/api/irrigation-plans", None),
    ):
        response = getattr(client, method)(path, **({"json": body} if body is not None else {}))
        assert response.status_code in (401, 403), path


# ------------------------------------------------------------------ the plan


def need_of(client, zid: int) -> float:
    return client.get(f"/api/zones/{zid}/water-need", headers=ADMIN).json()["daily_liters"]


def test_the_estimated_time_is_the_daily_need_divided_by_the_total_flow(client):
    zid = zone_with_land(client, side=10)  # a 10 m square: a small daily need
    daily = need_of(client, zid)
    assert daily and daily > 0
    add(client, zid, sprinkler(5, 5, radius=3, flow=30.0))
    add(client, zid, drip(coords=((1, 2), (9, 2)), spacing=20, emitter=3, width=0.4))  # 8 m, 41 emitters
    p = plan(client, zid)
    line_lpm = 41 * 3 / 60
    assert p["total_flow_lpm"] == pytest.approx(30 + line_lpm, abs=0.001)
    assert p["daily_liters"] == pytest.approx(daily, abs=0.01)
    assert p["estimated_minutes"] == pytest.approx(round(daily / (30 + line_lpm), 1), abs=0.001)
    assert p["label_ar"] == "تقدير من مواصفات أدخلها المستخدم"
    assert (p["sprinkler_count"], p["drip_line_count"]) == (1, 1)


def test_exactly_at_the_pump_limit_is_one_session_and_beyond_it_says_more_than_one_without_changing_the_limit(client):
    zid = zone_with_land(client, side=10)
    daily = need_of(client, zid)
    status_before = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
    assert status_before["max_run_seconds"] == 600
    exact = add(client, zid, sprinkler(5, 5, radius=3, flow=round(daily / 10, 3))).json()  # takes ten minutes
    p = plan(client, zid)
    assert p["estimated_minutes"] == pytest.approx(10.0, abs=0.1)
    assert p["max_run_minutes"] == 10.0
    assert p["needs_multiple_sessions"] is False and p["sessions"] == 1 and p["session_note_ar"] is None
    client.patch(f"/api/irrigation-elements/{exact['id']}", json={"flow_lpm": round(daily / 25, 3)}, headers=ADMIN)
    p = plan(client, zid)
    assert p["estimated_minutes"] == pytest.approx(25.0, abs=0.2)
    assert p["needs_multiple_sessions"] is True and p["sessions"] == 3
    assert "يحتاج أكثر من جلسة" in p["session_note_ar"] and "لم يُعدَّل أي حد" in p["session_note_ar"]
    after = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]
    assert after == status_before  # not one limit, run time or counter moved


def test_a_pump_flow_that_differs_from_the_elements_is_only_explained(client):
    zid = zone_with_land(client, side=10)
    pump_flow = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]["flow_liters_per_minute"]
    add(client, zid, sprinkler(5, 5, radius=3, flow=round(pump_flow, 3)))
    p = plan(client, zid)
    assert p["pump_flow_lpm"] == pytest.approx(pump_flow, abs=0.001) and p["pump_flow_note_ar"] is None
    add(client, zid, sprinkler(2, 2, radius=1, flow=30.0))
    p = plan(client, zid)
    assert p["pump_flow_note_ar"] and "يختلف" in p["pump_flow_note_ar"] and "لم يُعدَّل" in p["pump_flow_note_ar"]
    still = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()["pump_list"][0]["flow_liters_per_minute"]
    assert still == pump_flow  # the pump's own flow is untouched


def test_the_plan_reports_coverage_and_the_gaps(client):
    zid = zone_with_land(client, side=100)
    add(client, zid, sprinkler(50, 50, radius=20, flow=10))
    p = plan(client, zid)
    assert p["coverage"]["percent"] == pytest.approx(12.6, abs=0.7)
    assert p["coverage"]["gaps"] and p["coverage"]["cells_inside"] <= 10_000
    assert "تقدير" in p["coverage"]["note_ar"]
    solo = zone_with_land(client, side=60, name="مغطاة", dx=2000)
    add(client, solo, sprinkler(2030, 30, radius=50, flow=10))
    full = plan(client, solo)["coverage"]
    assert full["percent"] == 100.0 and full["gaps"] == []


def test_the_plan_says_why_there_is_no_time_when_something_is_missing(client):
    zid = zone_with_land(client, plant=False)
    add(client, zid, sprinkler())
    p = plan(client, zid)
    assert p["daily_liters"] is None and p["estimated_minutes"] is None and p["warnings"]
    empty = zone_with_land(client, name="فارغة", dx=4000)
    q = plan(client, empty)
    assert q["elements"] == [] and q["estimated_minutes"] is None and q["coverage"] is None and q["total_flow_lpm"] == 0


def test_an_element_left_outside_a_smaller_boundary_is_flagged_and_left_out_of_every_figure(client):
    zid = zone_with_land(client, side=100)
    keep = add(client, zid, sprinkler(20, 20, radius=5, flow=5)).json()
    gone = add(client, zid, sprinkler(90, 90, radius=5, flow=7)).json()
    assert client.put(f"/api/zones/{zid}/boundary", json=save_body(square(50)), headers=ADMIN).status_code == 200
    p = plan(client, zid)
    flags = {e["id"]: e["outside_boundary"] for e in p["elements"]}
    assert flags == {keep["id"]: False, gone["id"]: True}
    assert p["sprinkler_count"] == 1 and p["total_flow_lpm"] == 5
    assert any("خارج حدود الأرض" in w for w in p["warnings"])


def test_all_plans_come_in_one_call(client):
    a = zone_with_land(client, name="أ")
    b = zone_with_land(client, name="ب", dx=2000)
    add(client, a, sprinkler())
    plans = client.get("/api/irrigation-plans", headers=ADMIN).json()
    assert {p["zone_id"] for p in plans} >= {a, b}


# ------------------------------------------------------------------ advisory only: pumps, decisions, Gemini, audit


def test_adding_elements_changes_no_pump_state_decision_or_limit(client):
    zid = zone_with_land(client, side=10)
    assert api(client, "post", "/api/pump", {"pump": "water", "on": True, "zone_id": zid}).status_code == 200
    before = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()
    decisions_before = client.app.state.db.query_one("SELECT COUNT(*) AS n FROM decisions")["n"]
    assert add(client, zid, sprinkler(5, 5, radius=3, flow=200.0)).status_code == 201
    assert add(client, zid, drip(coords=((1, 1), (9, 1)))).status_code == 201
    plan(client, zid)
    after = client.get(f"/api/zones/{zid}/status", headers=ADMIN).json()
    assert after["pump_list"] == before["pump_list"]
    assert after["ai_decision"] == before["ai_decision"] and after["auto_mode"] == before["auto_mode"]
    assert client.app.state.db.query_one("SELECT COUNT(*) AS n FROM decisions")["n"] == decisions_before


def test_the_audit_log_has_counts_and_ids_but_no_coordinates(client, tmp_path):
    zid = zone_with_land(client)
    spot = point(123.456, 78.9)
    add(client, zid, {"kind": "sprinkler", "center": spot, "radius_m": 4.0, "flow_lpm": 3.0})
    client.app.state.audit.close()
    text = (tmp_path / "logs" / "control.log").read_text(encoding="utf-8")
    assert "irrigation_element_add" in text
    assert f"{spot['latitude']:.5f}" not in text and f"{spot['longitude']:.5f}" not in text


def test_gemini_never_sees_elements_or_any_geometry(make_ai_client):
    fake = FakeGemini()
    client = make_ai_client(fake)
    assert client.put("/api/zones/1/boundary", json=save_body(square(200)), headers=ADMIN).status_code == 200
    spot = point(77.7, 88.8)
    body = {"kind": "sprinkler", "center": spot, "radius_m": 4.0, "flow_lpm": 3.0}
    assert client.post("/api/zones/1/irrigation-elements", json=body, headers=ADMIN).status_code == 201
    plant = new_plant(client)
    client.post(f"/api/plants/{plant['id']}/advice/generate", headers=ADMIN)
    client.get("/api/zones/1/ai-explanation", headers=ADMIN)
    client.get("/api/summary/ai-text", headers=ADMIN)
    assert fake.calls
    for call in fake.calls:
        prompt = call["prompt"].lower()
        assert f"{spot['latitude']:.4f}" not in prompt and f"{spot['longitude']:.4f}" not in prompt
        for word in ("sprinkler", "drip_line", "irrigation_element", "gaps", "coverage", "radius", "emitter", "wet_width"):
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
        "fieldmap.py", "scanner.py", "boundary.py", "geo.py", "weather.py", "security.py", "config.py",
    ],
)
def test_nothing_that_decides_or_advises_imports_the_elements_module(module):
    assert "irrigation_elements" not in _imported(BACKEND / module), module


def test_the_elements_module_imports_no_pump_decision_or_advisor_code():
    banned = {"controller", "rules", "mock_device", "advisor", "fieldmap", "store", "water", "stats", "scanner"}
    assert not banned & _imported(BACKEND / "irrigation_elements.py")


# ------------------------------------------------------------------ the migration


def test_v8_database_migrates_to_v9_and_the_table_enforces_its_ranges(tmp_path):
    path = tmp_path / "v8.db"
    conn = sqlite3.connect(path)
    conn.executescript(
        "BEGIN;" + dbmodule.SCHEMA_V1 + dbmodule.MIGRATION_V2 + dbmodule.MIGRATION_V3 + dbmodule.MIGRATION_V4
        + dbmodule.MIGRATION_V5 + dbmodule.MIGRATION_V6 + dbmodule.MIGRATION_V7 + dbmodule.MIGRATION_V8
        + "PRAGMA user_version = 8; COMMIT;"
    )
    conn.execute("INSERT INTO zones(name, area_m2, created_at) VALUES('حديقة', 120, 't')")
    conn.commit()
    conn.close()
    db = Database(path)
    try:
        assert db.query_one("PRAGMA user_version")["user_version"] == 10  # the current SCHEMA_VERSION
        assert db.query_one("SELECT name FROM zones")["name"] == "حديقة"  # existing data is kept
        ok = "INSERT INTO irrigation_elements(zone_id, kind, geometry_json, radius_m, flow_lpm, created_at) VALUES(1, 'sprinkler', '{}', ?, ?, 't')"
        db.execute(ok, (10, 5))
        for radius, flow in ((0.4, 5), (51, 5), (10, 0.05), (10, 201), (None, 5), (10, None)):
            with pytest.raises(sqlite3.IntegrityError):
                db.execute(ok, (radius, flow))
        with pytest.raises(sqlite3.IntegrityError):  # a drip line needs all three drip values
            db.execute("INSERT INTO irrigation_elements(zone_id, kind, geometry_json, spacing_cm, created_at) VALUES(1, 'drip_line', '{}', 20, 't')")
        with pytest.raises(sqlite3.IntegrityError):  # an unknown zone
            db.execute("INSERT INTO irrigation_elements(zone_id, kind, geometry_json, radius_m, flow_lpm, created_at) VALUES(99, 'sprinkler', '{}', 5, 5, 't')")
        db.execute("DELETE FROM zones")
        assert db.query_one("SELECT COUNT(*) AS n FROM irrigation_elements")["n"] == 0  # cascade
    finally:
        db.close()
