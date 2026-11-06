"""seed_demo: a clean demo database, built through the API, that never touches the real one."""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

import pytest

from db import Database

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "seed_demo.py"


def _load():
    spec = importlib.util.spec_from_file_location("seed_demo", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_it_refuses_the_real_database_and_paths_outside_data():
    seed = _load()
    with pytest.raises(SystemExit):
        seed.target_path("data/irrigation.db")
    with pytest.raises(SystemExit):
        seed.target_path("../demo.db")
    with pytest.raises(SystemExit):
        seed.target_path("data/demo.txt")
    assert seed.target_path("data/demo.db").name == "demo.db"


def test_it_builds_three_zones_with_boundaries_devices_and_elements_and_never_overwrites(tmp_path, monkeypatch):
    seed = _load()
    data = tmp_path / "data"
    data.mkdir()
    monkeypatch.setattr(seed, "DATA", data)
    monkeypatch.setattr(seed, "BACKEND", tmp_path)
    monkeypatch.setattr(sys, "argv", ["seed_demo.py"])
    seed.main()
    db = Database(data / "demo.db")
    try:
        zones = db.query("SELECT name, boundary_json, plant_id FROM zones ORDER BY id")
        assert [z["name"] for z in zones] == ["الحديقة الأمامية", "ممر الورد", "سياج الياسمين"]
        assert all(z["boundary_json"] and z["plant_id"] for z in zones)
        assert db.query_one("SELECT COUNT(*) AS n FROM sensors WHERE geo_lat IS NOT NULL")["n"] == 4
        assert db.query_one("SELECT COUNT(*) AS n FROM pumps WHERE geo_lat IS NOT NULL")["n"] == 4
        assert db.query_one("SELECT COUNT(*) AS n FROM irrigation_elements")["n"] == 8  # 4 sprinklers, 4 drip lines
        assert db.query_one("SELECT COUNT(DISTINCT zone_id) AS n FROM daily_stats")["n"] == 3
    finally:
        db.close()
    before = (data / "demo.db").stat().st_size
    with pytest.raises(SystemExit):  # an existing file stops it; nothing is changed
        seed.main()
    assert (data / "demo.db").stat().st_size == before
