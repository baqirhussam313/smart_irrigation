r"""Run: cd backend; .venv\Scripts\python.exe scripts\e2e_check.py

End-to-end check against a real server on 127.0.0.1:8765 with a throwaway database. Never reads or prints
backend/.env values: the server gets random keys through the environment, which win over the .env file, and an
empty GEMINI_API_KEY so no AI call leaves the machine. The user's database is only ever opened read-only."""
import json
import math
import os
import secrets
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import httpx

BACKEND = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
PY = BACKEND / ".venv" / "Scripts" / "python.exe"
work = Path(tempfile.mkdtemp(prefix="irrigation_e2e_"))
KEY, TOKEN = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
results: list[tuple[str, bool, str]] = []


def check(name: str, ok: bool, detail: str = "") -> None:
    results.append((name, bool(ok), detail))
    print(("PASS " if ok else "FAIL ") + name + (f" — {detail}" if detail else ""), flush=True)


env = dict(os.environ)
env.update(
    API_KEY=KEY, DEVICE_TOKEN=TOKEN, GEMINI_API_KEY="", DEVICE_MODE="real", WEATHER_SOURCE="mock",
    DB_FILE=str(work / "e2e.db"), LOG_FILE=str(work / "logs" / "control.log"), TICK_SECONDS="1",
    SENSOR_OFFLINE_MINUTES="0.25", GEO_SEARCH_ENABLED="false", ENABLE_DOCS="false",
    RATE_LIMIT="1000/minute", RATE_LIMIT_KEY="5000/minute", LOW_BATTERY_VOLTS="3.3",
)
server = subprocess.Popen(
    [str(PY), "-m", "uvicorn", "main:app", "--host", "127.0.0.1", "--port", "8765", "--no-server-header"],
    cwd=BACKEND, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
U = {"X-API-Key": KEY}
D = {"X-Device-Token": TOKEN}
c = httpx.Client(base_url="http://127.0.0.1:8765", timeout=15)
try:
    for _ in range(60):
        try:
            if c.get("/health").status_code == 200:
                break
        except httpx.HTTPError:
            time.sleep(0.5)
    check("server up on 8765 with a temporary database", c.get("/health").status_code == 200)
    check("API docs off by default", c.get("/docs").status_code == 404 and c.get("/openapi.json").status_code == 404)
    h = c.get("/health").headers
    check("security headers", h.get("x-content-type-options") == "nosniff" and "content-security-policy" in h)

    # ---- zone with a boundary, a device, a sensor and a pump
    dev = c.post("/api/devices", json={"name": "جهاز التجربة"}, headers=U).json()
    dtok = {"X-Device-Token": dev["token"]}
    zone = c.post("/api/zones", json={"name": "حديقة التجربة", "sensor_ids": dev["sensor_ids"]}, headers=U).json()
    zid = zone["zone_id"]
    pump = c.post("/api/pumps", json={"device_id": dev["device_id"], "kind": "water", "name": "مضخة التجربة",
                                       "zone_id": zid}, headers=U).json()
    lat0, lon0 = 33.30, 44.40
    dlat, dlon = 40 / 111_000, 40 / (111_000 * math.cos(math.radians(lat0)))
    ring = [{"latitude": lat0, "longitude": lon0}, {"latitude": lat0, "longitude": lon0 + dlon},
            {"latitude": lat0 + dlat, "longitude": lon0 + dlon}, {"latitude": lat0 + dlat, "longitude": lon0}]
    prev = c.post("/api/boundary/preview", json={"points": ring, "zone_id": zid}, headers=U).json()
    saved = c.put(f"/api/zones/{zid}/boundary", json={"points": ring, "land_type": "garden",
                  "accepted_area_m2": prev["area_m2"], "use_center_as_system_location": False}, headers=U)
    check("zone + boundary saved", saved.status_code == 200 and saved.json()["boundary_area_m2"] > 1000,
          f"area {prev['area_m2']} m²")
    c.post("/api/plants/active", json={"plant_id": "bermuda", "zone_id": zid}, headers=U)
    r = c.post("/api/device/readings", json={"moisture": 12, "nitrogen": 40, "phosphorus": 25, "potassium": 35,
                                              "battery": 90, "battery_v": 3.9}, headers=dtok)
    check("device reading accepted with its own token", r.status_code == 200)

    # ---- auth separation
    check("device token refused on a user route", c.get("/api/status", headers=dtok).status_code == 401)
    check("user key refused on a device route", c.get("/api/device/commands", headers=U).status_code == 401)
    check("no key refused", c.get("/api/zones").status_code == 401)

    # ---- a second zone with its own device for the automatic decision
    dev2 = c.post("/api/devices", json={"name": "جهاز الآلي"}, headers=U).json()
    zone2 = c.post("/api/zones", json={"name": "حديقة الري الآلي", "sensor_ids": dev2["sensor_ids"]}, headers=U).json()
    z2 = zone2["zone_id"]
    c.post("/api/pumps", json={"device_id": dev2["device_id"], "kind": "water", "zone_id": z2}, headers=U)
    c.post("/api/plants/active", json={"plant_id": "bermuda", "zone_id": z2}, headers=U)
    c.post("/api/device/readings", json={"moisture": 12, "nitrogen": 40, "phosphorus": 25, "potassium": 35},
           headers={"X-Device-Token": dev2["token"]})

    # ---- manual run, then the emergency stop
    on = c.post("/api/pump", json={"pump": "water", "on": True, "zone_id": zid, "pump_id": pump["pump_id"]}, headers=U)
    st = c.get(f"/api/zones/{zid}/status", headers=U).json()
    check("manual start", on.status_code == 200 and st["pump_list"][0]["running"], on.text[:120] if on.status_code != 200 else "")
    c.post("/api/mode", json={"auto": True, "zone_id": z2}, headers=U)
    time.sleep(4)
    st2 = c.get(f"/api/zones/{z2}/status", headers=U).json()
    check("auto mode produced a decision (second zone)", bool(st2["ai_decision"]["code"]),
          f"decision {st2['ai_decision']['code']}, pump running {st2['pump_list'][0]['running']}")
    stop = c.post("/api/pump/stop-all", headers=U)
    st = c.get(f"/api/zones/{zid}/status", headers=U).json()
    st2 = c.get(f"/api/zones/{z2}/status", headers=U).json()
    check("emergency stop: every pump in every zone stopped", stop.status_code == 200
          and not any(p["running"] for p in st["pump_list"] + st2["pump_list"]))
    check("emergency stop: auto mode switched off for the covered zones", st2["auto_mode"] is False and st["auto_mode"] is False)
    again = c.post("/api/pump", json={"pump": "water", "on": True, "zone_id": zid, "pump_id": pump["pump_id"]}, headers=U)
    check("no restart during the cooldown", again.status_code == 409 and again.json()["error"]["code"] == "cooldown_active",
          again.json().get("error", {}).get("code", "started"))
    c.post("/api/mode", json={"auto": True, "zone_id": zid}, headers=U)  # even the AI cannot restart it now
    time.sleep(3)
    st = c.get(f"/api/zones/{zid}/status", headers=U).json()
    check("auto re-enabled by the user still cannot run during the cooldown", not any(p["running"] for p in st["pump_list"]))
    c.post("/api/mode", json={"auto": False, "zone_id": zid}, headers=U)

    # ---- water saved: one weekly number everywhere, nothing for a zone without a pump
    empty = c.post("/api/zones", json={"name": "منطقة بلا مضخة"}, headers=U).json()
    summ = c.get("/api/summary?range=weekly", headers=U).json()
    over = c.get("/api/overview", headers=U).json()
    same = True
    for z in summ["zones"]:
        s1 = c.get(f"/api/zones/{z['zone_id']}/stats?range=daily", headers=U).json()["water_saved_liters"]
        s2 = c.get(f"/api/zones/{z['zone_id']}/status", headers=U).json()["water_saved_liters"]
        same &= s1 == s2 == z["water_saved_liters"]
    check("water saved identical on stats / status / summary per zone", same)
    check("total = overview total", summ["total_water_saved_liters"] == over["total_water_saved_liters"])
    nz = next(z for z in summ["zones"] if z["zone_id"] == empty["zone_id"])
    check("zone without a pump saves 0 with its reason", nz["water_saved_liters"] == 0 and nz["saving_excluded_reason_ar"])
    check("main test zone saves at most today's share (new zone, one day of data)",
          next(z for z in summ["zones"] if z["zone_id"] == zid)["baseline_liters"] <= 240)
    check("estimate note on summary", summ["water_saved_note_ar"] == "تقدير مقارنة بجدول ثابت، وليس قياساً")
    check("comparison data: total reference = sum of zones",
          abs(summ["total_baseline_liters"] - sum(z["baseline_liters"] for z in summ["zones"])) < 0.2)

    # ---- operations log
    ops = c.get("/api/operations?kind=pump", headers=U).json()["events"]
    actions = {e["action"] for e in ops}
    check("operations log has the start and the emergency stop", {"pump_stop_all"} <= actions, ",".join(sorted(actions)))
    text = json.dumps(c.get("/api/operations", headers=U).json(), ensure_ascii=False)
    check("operations log carries no IP, key or coordinate",
          "127.0.0.1" not in text and KEY not in text and dev["token"] not in text and f"{lat0}" not in text)

    # ---- device alerts
    c.post("/api/device/readings", json={"moisture": 40, "nitrogen": 40, "phosphorus": 25, "potassium": 35,
                                          "battery_v": 3.0}, headers=dtok)
    alerts = c.get("/api/alerts", headers=U).json()
    check("low battery voltage alert", any(a["type"] == "low_battery_voltage" and a["active"] for a in alerts))
    time.sleep(18)  # past SENSOR_OFFLINE_MINUTES = 15 s
    alerts = c.get("/api/alerts", headers=U).json()
    check("device offline alert", any(a["type"] == "device_offline" and a["active"] for a in alerts))
    c.post("/api/device/readings", json={"moisture": 40, "nitrogen": 40, "phosphorus": 25, "potassium": 35,
                                          "battery_v": 3.9}, headers=dtok)
    time.sleep(2.5)
    alerts = c.get("/api/alerts", headers=U).json()
    check("both resolve when the device is back", not any(a["type"] in ("device_offline", "low_battery_voltage") and a["active"]
                                                          and a["zone_id"] == zid for a in alerts))
    check("the second device, still silent, keeps its offline alert",
          any(a["type"] == "device_offline" and a["active"] and a["zone_id"] == z2 for a in alerts))
    check("sizes are limited (413)", c.post("/api/zones", content=b"x" * 3_000_000,
                                            headers={**U, "Content-Type": "application/json"}).status_code == 413)
finally:
    server.terminate()
    try:
        server.wait(timeout=10)
    except subprocess.TimeoutExpired:
        server.kill()
    c.close()

# ---- migrations on copies of the user's old databases (originals opened read-only)
sys.path.insert(0, str(BACKEND))
from db import SCHEMA_VERSION, Database  # noqa: E402

data = BACKEND / "data"
for name in sorted(p.name for p in data.glob("irrigation_backup_v*.db")):
    src = data / name
    if not src.exists():
        check(f"migrate {name}", False, "file missing")
        continue
    ro = sqlite3.connect(f"file:{src.as_posix()}?mode=ro", uri=True)
    version = ro.execute("PRAGMA user_version").fetchone()[0]
    tables = [r[0] for r in ro.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]
    before = {t: ro.execute(f'SELECT COUNT(*) FROM "{t}"').fetchone()[0] for t in tables}
    copy_path = work / f"copy_{name}"
    dst = sqlite3.connect(copy_path)
    ro.backup(dst)
    dst.close()
    ro.close()
    db = Database(copy_path)
    after = {t: db.query_one(f'SELECT COUNT(*) AS n FROM "{t}"')["n"] for t in tables}
    now_version = db.query_one("PRAGMA user_version")["user_version"]
    backup_made = db.backup_path is not None and db.backup_path.exists()
    db.close()
    check(f"migrate {name} v{version} -> v{now_version}, every row kept",
          now_version == SCHEMA_VERSION and before == after and backup_made,
          f"{sum(before.values())} rows in {len(tables)} tables; backup before migration: {backup_made}")

shutil.rmtree(work, ignore_errors=True)
failed = [r for r in results if not r[1]]
print(f"\n{len(results) - len(failed)} passed, {len(failed)} failed")
