"""Build a clean demo database for presentations: three named zones with plants, land boundaries, devices, sensors
and pumps placed inside their land, sprinklers and drip lines, and a week of history.

    cd backend
    .venv\\Scripts\\python.exe scripts\\seed_demo.py                 # writes data/demo.db
    .venv\\Scripts\\python.exe scripts\\seed_demo.py --out data/demo2.db

Then run the server on it (simulated sensors keep the numbers moving):

    PowerShell:  $env:DB_FILE='data/demo.db'; $env:DEVICE_MODE='mock'; .venv\\Scripts\\python.exe -m uvicorn main:app --port 8000
    cmd:         set DB_FILE=data/demo.db& set DEVICE_MODE=mock& .venv\\Scripts\\python.exe -m uvicorn main:app --port 8000

Safety:
- It only ever writes the --out file. It refuses the real database (irrigation.db) and any file that is not inside
  backend/data.
- An existing --out file is never deleted: the script stops, and with --replace it renames the old file to
  <name>_before_<time>.db first.
- It never reads backend/.env: the in-process server gets random keys that are thrown away. The built-in device
  takes your real DEVICE_TOKEN the first time the real server opens the demo database (as on every start).
- Everything goes through the public API in-process, so every validation (boundaries, positions inside the
  land, element ranges) applies exactly as in the app.
"""

from __future__ import annotations

import argparse
import math
import secrets
import sys
from datetime import datetime, timezone
from pathlib import Path

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))

from fastapi.testclient import TestClient  # noqa: E402

from config import Settings  # noqa: E402
from main import create_app  # noqa: E402
from stats import generate_history  # noqa: E402

DATA = BACKEND / "data"
CENTER = (33.3152, 44.3661)  # the default system location (University of Baghdad)
KC_NOTE = "قيمة توضيحية لبيانات العرض فقط؛ تحقق منها من جداول FAO-56 قبل الاستخدام الحقيقي."


def target_path(raw: str) -> Path:
    out = (BACKEND / raw).resolve() if not Path(raw).is_absolute() else Path(raw).resolve()
    if out.parent != DATA.resolve():
        raise SystemExit(f"refused: the demo database must be inside {DATA}")
    if out.name.lower() in ("irrigation.db", "irrigation.db-wal", "irrigation.db-shm") or out.suffix != ".db":
        raise SystemExit("refused: choose a separate .db file, never the real irrigation.db")
    return out


def make_room(out: Path, replace: bool) -> None:
    if not out.exists():
        return
    if not replace:
        raise SystemExit(f"{out.name} already exists; nothing was changed. Use --replace to keep it under a new name.")
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    for suffix in ("", "-wal", "-shm"):
        old = Path(f"{out}{suffix}")
        if old.exists():
            old.rename(old.with_name(f"{out.stem}_before_{stamp}{out.suffix}{suffix}"))
    print(f"the old {out.name} was kept as {out.stem}_before_{stamp}{out.suffix}")


def at(x: float, y: float) -> dict:
    """A point x metres east and y metres north of CENTER."""
    lat0, lon0 = CENTER
    return {
        "latitude": round(lat0 + y / 111_320, 7),
        "longitude": round(lon0 + x / (111_320 * math.cos(math.radians(lat0))), 7),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", default="data/demo.db")
    parser.add_argument("--replace", action="store_true", help="keep an existing --out file under a new name first")
    args = parser.parse_args()
    out = target_path(args.out)
    make_room(out, args.replace)

    settings = Settings(
        api_key=secrets.token_urlsafe(32), device_token=secrets.token_urlsafe(32), device_mode="mock",
        db_file=out, log_file=DATA.parent / "logs" / "seed_demo.log", weather_source="mock",
        background_loop=False, geo_search_enabled=False, sim_seed=7, rate_limit="10000/minute",
        rate_limit_key="10000/minute",
    )
    app = create_app(settings)
    user = {"X-API-Key": settings.api_key}
    with TestClient(app) as c:

        def call(method: str, path: str, body=None, expect=(200, 201)):
            r = c.request(method, path, json=body, headers=user)
            if r.status_code not in expect:
                raise SystemExit(f"{method} {path} -> {r.status_code}: {r.text[:300]}")
            return r.json() if r.content else {}

        call("PUT", "/api/settings/location", {"latitude": CENTER[0], "longitude": CENTER[1], "name": "جامعة بغداد"})

        def plant(template: str, name: str, kc: float) -> str:
            return call("POST", "/api/plants", {"name_ar": name, "kc": kc, "kc_source_note": KC_NOTE,
                                                "template_id": template})["id"]

        grass = plant("bermuda", "ثيل الحديقة الأمامية", 0.85)
        rose = plant("damask_rose", "ورد جوري", 0.9)
        jasmine = plant("jasmine", "ياسمين السياج", 0.7)

        # Zone 1: the bootstrapped main zone, renamed. Its built-in device keeps the .env DEVICE_TOKEN.
        z1 = call("GET", "/api/zones")[0]["zone_id"]
        call("PATCH", f"/api/zones/{z1}", {"name": "الحديقة الأمامية", "plant_id": grass, "irrigation_type": "sprinkler"})

        zones = {
            z1: [at(-60, -40), at(0, -40), at(0, 20), at(-60, 20)],  # 60 x 60 m lawn
        }
        z2 = call("POST", "/api/zones", {"name": "ممر الورد", "plant_id": rose, "irrigation_type": "drip"})["zone_id"]
        zones[z2] = [at(5, -40), at(25, -40), at(25, 20), at(5, 20)]  # a 20 x 60 m strip
        z3 = call("POST", "/api/zones", {"name": "سياج الياسمين", "plant_id": jasmine, "irrigation_type": "drip"})["zone_id"]
        zones[z3] = [at(-60, 25), at(25, 25), at(25, 35), at(-30, 35), at(-30, 45), at(-60, 45)]  # an L-shaped hedge

        for zid, ring in zones.items():
            area = call("POST", "/api/boundary/preview", {"points": ring, "zone_id": zid})["area_m2"]
            call("PUT", f"/api/zones/{zid}/boundary", {"points": ring, "land_type": "garden",
                                                        "accepted_area_m2": area, "use_center_as_system_location": False})

        # Devices: zone 1 uses the built-in device (and gets a second sensor for the moisture estimate);
        # zones 2 and 3 get their own simulated device, sensor and water pump.
        sensors = {s["sensor_id"]: s for s in call("GET", "/api/sensors")}
        main_sensor = next(s for s in sensors.values() if s["zone_id"] == z1)
        call("PATCH", f"/api/sensors/{main_sensor['sensor_id']}", {"name": "حساس العشب الشمالي"})
        extra = call("POST", "/api/sensors", {"device_id": main_sensor["device_id"], "name": "حساس العشب الجنوبي",
                                              "kind": "moisture", "zone_id": z1})
        positions = {"sensors": [
            {"sensor_id": main_sensor["sensor_id"], **at(-30, 5)},
            {"sensor_id": extra["sensor_id"], **at(-30, -30)},
        ], "pumps": []}
        for pump in call("GET", "/api/pumps"):
            if pump["zone_id"] == z1:
                positions["pumps"].append({"pump_id": pump["pump_id"], **(at(-5, -35) if pump["kind"] == "water" else at(-5, -30))})

        for zid, name, sensor_at, pump_at in (
            (z2, "وحدة ممر الورد", at(15, -10), at(15, -35)),
            (z3, "وحدة سياج الياسمين", at(-45, 35), at(-55, 28)),
        ):
            device = call("POST", "/api/devices", {"name": name})
            sid = device["sensor_ids"][0]
            call("PATCH", f"/api/sensors/{sid}", {"name": f"حساس {name.removeprefix('وحدة ')}"})
            pump = call("POST", "/api/pumps", {"device_id": device["device_id"], "kind": "water",
                                               "name": f"مضخة {name.removeprefix('وحدة ')}", "flow_lpm": 10, "zone_id": zid})
            call("PATCH", f"/api/zones/{zid}", {"sensor_ids": [sid]})
            positions["sensors"].append({"sensor_id": sid, **sensor_at})
            positions["pumps"].append({"pump_id": pump["pump_id"], **pump_at})
        call("PUT", "/api/map/geo-layout", positions)

        # Irrigation elements (advisory estimates only).
        for x, y in ((-45, -25), (-15, -25), (-45, 5), (-15, 5)):
            call("POST", f"/api/zones/{z1}/irrigation-elements",
                 {"kind": "sprinkler", "center": at(x, y), "radius_m": 12, "flow_lpm": 9})
        for x in (10, 20):
            call("POST", f"/api/zones/{z2}/irrigation-elements",
                 {"kind": "drip_line", "points": [at(x, -38), at(x, 18)], "spacing_cm": 30, "emitter_lph": 2,
                  "wet_width_m": 0.4})
        call("POST", f"/api/zones/{z3}/irrigation-elements",
             {"kind": "drip_line", "points": [at(-55, 30), at(20, 30)], "spacing_cm": 40, "emitter_lph": 2,
              "wet_width_m": 0.4})
        call("POST", f"/api/zones/{z3}/irrigation-elements",
             {"kind": "drip_line", "points": [at(-55, 32), at(-55, 42)], "spacing_cm": 40, "emitter_lph": 2,
              "wet_width_m": 0.4})

        # A week of plausible history for the zones the bootstrap did not fill (flagged as estimated volumes),
        # then a few control ticks so every simulated sensor has a fresh reading.
        controller = app.state.controller
        today = controller.safety.local_day(datetime.now(timezone.utc))
        for zid in (z2, z3):
            if not controller.store.has_stats(zid):
                controller.store.save_days(zid, generate_history(today, controller.rng, days=14, water_cap=150.0))
        for _ in range(3):
            controller.tick()

        summary = call("GET", "/api/summary?range=weekly")
        field = call("GET", "/api/map")
        print(f"demo database: {out}")
        for z in field["zones"]:
            placed = sum(1 for s in z["sensors"] if s["geo"]) + sum(1 for p in z["pumps"] if p["geo"])
            print(f"  {z['name']}: {len(z['sensors'])} sensors, {len(z['pumps'])} pumps, {placed} placed on the land")
        print(f"  water saved this week (estimate): {summary['total_water_saved_liters']} L")
    app.state.audit.close()
    app.state.db.close()


if __name__ == "__main__":
    main()
