# نظام الري الذكي المستدام — Smart Irrigation System

IoT + AI irrigation for college gardens. Soil moisture and NPK sensors on a
microcontroller (Wi-Fi / SIM) report to a FastAPI backend. A rule engine decides
when to run the water and fertilizer pumps for the selected plant. A Flutter app
(Arabic, RTL, dark mode) is the monitoring and control interface.

No hardware is needed: the whole system runs on simulated data.

```
smart_irrigation/
├── lib/                 Flutter app (Clean Architecture)
│   ├── app/             app shell, theme, routes, env config
│   ├── core/            HTTP client, Result, AppException, validators
│   ├── models/          SensorReading, Plant, IrrigationStatus, WeeklyStats, Alert, ...
│   ├── services/        ApiService, MockApiService, ServiceLocator, notifications, PDF
│   ├── providers/       ChangeNotifier state (provider package)
│   ├── screens/         dashboard, plants, statistics, settings
│   └── widgets/         gauge, pump tiles, cards, banner, bottom nav ...
├── test/                Flutter unit + widget tests
├── assets/fonts/        Tajawal (SIL OFL) for offline Arabic UI and PDF
├── backend/             FastAPI server
│   ├── main.py          routes, middleware, error handling
│   ├── config.py        settings from .env
│   ├── models.py        pydantic schemas (strict validation)
│   ├── security.py      API key / device token, rate limit, headers, audit log
│   ├── rules.py         plant profiles, pump safety, AI rules, anomaly rules
│   ├── controller.py    zones, devices, pumps, alerts, AI decisions, control loop
│   ├── db.py, store.py  SQLite schema and data access (all state lives here)
│   ├── water.py         daily water need from ET0, Kc, area and efficiency
│   ├── mock_device.py   simulated sensors and anomaly scenarios
│   ├── weather.py       Open-Meteo client (weather + ET0) with 15 min cache
│   ├── scanner.py       leaf-disease classifier interface, Gemini classifier, test-only mock
│   ├── stats.py         statistics and the single water-saved calculation
│   ├── relay.py         pump commands for relay_esp32 boards (writes commands only; never moves a pump)
│   └── tests/           pytest suite
├── firmware/            ESP32 sketches: sensor_node (3 moisture sensors) and pump_node (relay), see firmware/README.md
└── docs/                this file, API.md, ESP32_CONTRACT.md (device contract)
```

---

## 1. Backend

Requirements: Python 3.11+ (tested on 3.14).

```bash
cd backend
python -m venv .venv
# Windows:  .venv\Scripts\activate
# Linux/macOS:  source .venv/bin/activate
pip install -r requirements.txt

python setup_env.py           # creates .env with random API_KEY and DEVICE_TOKEN
```

`setup_env.py` generates the secrets for you; do not type or copy keys from the documentation, and never commit `.env`. It refuses to overwrite an existing `.env` (use `--force` to rotate; old keys then stop working).

| Variable | Purpose |
|---|---|
| `API_KEY` | Key the app sends in `X-API-Key`. Enter it once in the app's Settings. |
| `DEVICE_TOKEN` | Generated. Token of the built-in main device only; do not put it on real hardware. Every real device gets its own token from `POST /api/devices` (see "Register your device" below). |
| `PAIR_RATE_LIMIT` | Per-IP limit on `POST /api/devices/pair` only (default `10/minute`). |
| `DB_FILE` | SQLite database (default `data/irrigation.db`). Back this file up. |
| `DEVICE_MODE` | `mock` (simulated sensors) or `real` (readings from the device). |
| `CORS_ORIGINS` | Allowed browser origins, comma-separated. `*` is refused. |
| `SIMULATE_ANOMALY` | Mock scenario at startup: `none`, `leak`, `pump_failure`, `offline`, `out_of_range`, `low_battery`, `rain`, `random`. |
| `WEATHER_SOURCE` | `open-meteo` (free, no key) or `mock` (offline). |

The server refuses to start with missing, short or equal secrets.

### Pair a device by a short code (the normal way)

The app never shows or handles a device token. A device gets its token by presenting a six-digit code:

1. In the app: Settings → Device management → **Add device** → type a name. The app shows a 6-digit pairing code with a 10-minute countdown and a copy button. The device appears as **waiting** (في الانتظار).
2. On the device (ESP32): a first-boot config page (WiFiManager) asks for **Wi-Fi name, Wi-Fi password, server address (for example `http://192.168.1.10:8000`) and the pairing code**.
3. After joining the Wi-Fi the firmware sends the pairing request below. The device then shows as **connected** in the app. Add its sensors and pumps from the app after that.

Pairing request (no key and no token; the code is the credential):

```http
POST /api/devices/pair
Content-Type: application/json

{"code": "482913", "hardware_id": "AA:BB:CC:DD:EE:FF"}
```

`code` is exactly six digits. `hardware_id` is optional (MAC address or chip id, letters, digits, `_ - : .`, at most 64 characters).

Success (`200`):

```json
{"device_id": "dev_a1b2c3d4e5f6", "name": "north field", "token": "...43 characters...", "server_time": "2026-05-10T06:00:00Z"}
```

The firmware must store `token` in flash (NVS) and send it from then on as the `X-Device-Token` header on `POST /api/device/readings` and `GET /api/device/commands`. It is returned **once**; the server keeps only a hash. The token works on `/api/device/*` only.

Errors (JSON `{"error": {"code", "message"}}`):

| Status | `error.code` | Meaning and what the firmware should do |
|---|---|---|
| 400 | `invalid_pairing_code` | Wrong, expired (10 minutes), or already used. The message is the same for all three. Ask the user to check the code or request a new one in the app, then retry. |
| 422 | `validation_error` | The code is not six digits, or `hardware_id` has forbidden characters. |
| 429 | `pairing_locked` | 5 wrong codes from this IP: locked for 15 minutes (`retry_after_seconds` tells how long). |
| 429 | `rate_limited` | More than `PAIR_RATE_LIMIT` (default `10/minute`) requests to this endpoint from this IP. Wait the `Retry-After` seconds. |

The code is single-use, expires after 10 minutes, and only hashes of codes and tokens are stored. Codes and tokens are never written to the log. A device that never paired can be given a new code from the app ("رمز اقتران جديد"); the old code stops working.

### Register a device with a ready-made token (advanced)

Each microcontroller has its own token, created through the API with the user key (`API_KEY` from `.env`). Start the server first (below), then:

```bash
curl -s -X POST http://localhost:8000/api/devices \n  -H "X-API-Key: <API_KEY from .env>" -H "Content-Type: application/json" \n  -d '{"name": "north field"}'
```

The response contains `device_id`, `sensor_ids` and `token`. **The token is shown only once**: put it in the device firmware as the `X-Device-Token` header and do not store it anywhere else. The server keeps only a hash, so a lost token cannot be recovered; register a new device instead. Then add the device's pumps and create a zone (section 2b). The device sends readings to `POST /api/device/readings` and polls `GET /api/device/commands` with that header; the user key does not work on these routes.

### ESP32 boards (sensor board and relay pump board)

`firmware/` holds the two sketches for the real boards: `sensor_node` sends the readings of three moisture sensors every 30 s, and `pump_node` follows the server's pump command (`device_type: "relay_esp32"`) with a relay, a 15 s fail-safe and a 10-minute hard limit. Step-by-step trial: [`firmware/README.md`](../firmware/README.md). The exact routes, JSON, errors and safety rules: [`ESP32_CONTRACT.md`](ESP32_CONTRACT.md). Wi-Fi password, server address and device token live in a git-ignored `secrets.h` (copy `secrets.example.h`).

Run, listening on every interface so a phone on the same Wi-Fi can reach it:

```bash
uvicorn main:app --host 0.0.0.0 --port 8000 --no-server-header
```

- Health check: `http://localhost:8000/health`
- Interactive docs: `http://localhost:8000/docs` (off by default; set `ENABLE_DOCS=true` only while developing)
- Control log: `backend/logs/control.log` (one JSON line per action: who, what, when, result; no secrets)
- Data: `backend/data/irrigation.db` (SQLite). Zones, devices, plants, pumps, sensors, readings, alerts, AI decisions and daily statistics survive restarts.

Tests:

```bash
cd backend
python -m pytest -q
```

## 2. Flutter app

Requirements: Flutter 3.47+ (Dart 3.13), Android SDK for Android builds.

```bash
flutter pub get
flutter run                  # pick an emulator or a connected phone
flutter run -d chrome --web-port 8080   # in Chrome: the port must be 8080, the only one CORS allows
flutter analyze
flutter test
```

The app starts in **mock mode**: it runs a full simulation inside the app, so it
works with no backend at all.

> **Windows:** building with plugins needs symlink support. Enable
> *Settings → System → For developers → Developer Mode* once
> (`start ms-settings:developers`).

## 2b. Zones, devices and plants (multi-zone)

A fresh database contains one **main zone** with a built-in device (simulated in mock mode), one sensor and a water and a fertilizer pump. For real hardware, register your own device as described above instead of using the built-in one. To add another irrigated area:

```bash
KEY=<API_KEY>; H="X-API-Key: $KEY"; J="Content-Type: application/json"

# 1. register the microcontroller: the response holds device_id, sensor_ids and a one-time token
curl -s -H "$H" -H "$J" -d '{"name":"north field"}' localhost:8000/api/devices

# 2. add its pump (flow_lpm is optional; leave it out until you have measured it)
curl -s -H "$H" -H "$J" -d '{"device_id":"dev_xxx","kind":"water"}' localhost:8000/api/pumps

# 3. create a plant: Kc is required, say where it comes from
curl -s -H "$H" -H "$J" -d '{"name_ar":"ثيل","kc":0.85,"kc_source_note":"FAO-56","template_id":"bermuda"}' localhost:8000/api/plants

# 4. create the zone from the sensor, the pump and the plant
curl -s -H "$H" -H "$J" -d '{"name":"north","plant_id":"p_xxx","sensor_ids":[2],"pump_ids":[3],"area_m2":120}' localhost:8000/api/zones

# 5. read the zone's daily water need, per-zone statistics and the overview
curl -s -H "$H" localhost:8000/api/zones/2/water-need
curl -s -H "$H" "localhost:8000/api/zones/2/stats?range=daily"
curl -s -H "$H" "localhost:8000/api/summary?range=weekly"
```

On the device, send readings with `X-Device-Token: <token>` to `POST /api/device/readings` and poll `GET /api/device/commands`. See [API.md](API.md).

- **Plants start empty.** `GET /api/plants/templates` lists three templates (ثيل، ياس، ورد جوري). Selecting a template for a zone creates the plant without a Kc; set it with `PATCH /api/plants/{id}` before relying on the water-need figure.
- **Water need** = `area_m2 × ET0 × Kc ÷ efficiency`. ET0 is Open-Meteo's `et0_fao_evapotranspiration`; efficiency is set per zone (drip 0.9, sprinkler 0.75, surface 0.6). If the area is 0 or Kc is missing the answer is `null` with an Arabic warning, never a guess.
- **Pump flow:** `flow_lpm` is empty by default. Until you set it (`PATCH /api/pumps/{id}`), volumes are marked *estimated* in statistics and summaries.
- Each zone runs its own AI decisions, statistics and alerts. The two-dimensional map and the 3D view are not part of this phase.

## 2c. When to irrigate: location, season and weather

In auto mode the AI decides **when** to irrigate as well as how much. The rules live in `backend/rules.py` (`irrigation_advice(zone, now, weather)`); every number is a named constant in `backend/config.py`.

> **These thresholds are heuristics.** They come from widely repeated irrigation advice (water early in hot weather, never onto frozen ground, not into rain or strong wind). They have **not been validated for a specific crop, soil or climate**. Before relying on them check them against FAO irrigation papers (for example FAO-56 and FAO Irrigation and Drainage Paper 24/33) and your local agricultural extension service, and change the constants accordingly.

| Rule | Constant (config.py) | Default | Effect |
|---|---|---|---|
| Frost, air | `FROST_AIR_TEMP_C`, `FROST_LOOKAHEAD_HOURS` | 2 C, 6 h | Forecast air temperature at or below it in the next 6 h blocks irrigation. **Never overridden.** |
| Frost, soil | `FROST_SOIL_TEMP_C` | 2 C | Soil temperature (zone sensor or forecast) at or below it blocks irrigation. Never overridden. |
| Rain | `RAIN_BLOCK_PROBABILITY`, `RAIN_LOOKAHEAD_HOURS` | 60 %, 6 h | Postpones irrigation. |
| Wind | `WIND_BLOCK_KMH`, `WIND_LOOKAHEAD_HOURS` | 16 km/h, 2 h | Postpones **sprinkler** zones only. Drip and surface zones ignore wind. |
| Hot day | `HOT_DAY_MAX_C` | daily max >= 30 C | Window: 2 h before sunrise to 1 h after. Evening fallback (sunset to 2 h after) only if moisture is below the plant minimum. |
| Mild day | `COOL_DAY_MAX_C` | 15 C to 30 C | Window: 1 h before sunrise to 3 h after. |
| Cool day | `COOL_WINDOW_START_HOUR`, `COOL_WINDOW_END_HOUR` | daily max < 15 C | Window: 10:00 to 14:00 local, so water does not sit on the plant overnight. |
| Critical dryness | `CRITICAL_MOISTURE_MARGIN` | 10 points | Moisture below the plant minimum minus 10 lets auto mode irrigate outside the window and through rain or wind, **but never during frost**. |
| Season | (date + hemisphere) | | Meteorological seasons; the southern hemisphere (latitude < 0) is shifted six months. Used for display and explanations. |

Local times come from the UTC offset Open-Meteo returns with `timezone=auto`, not from a fixed offset. Sunrise and sunset come from the forecast.

**Location.** `GET`/`PUT /api/settings/location` (default Baghdad 33.3152, 44.3661; latitude -90..90, longitude -180..180, optional name). A zone may override it (`latitude`, `longitude`, `location_name` on `POST`/`PATCH /api/zones`; send `latitude: null, longitude: null` to remove). In the app: Settings -> الموقع (manual entry, and "استخدم موقعي" on phones).

**Weather** is fetched by the backend only (hourly temperature, rain probability, wind, soil temperature; daily ET0, max temperature, sunrise, sunset), cached 15 minutes per location. If the provider fails the last forecast is kept (marked stale), the provider is not asked again for 60 s, and the failure is logged at most once a minute. With no forecast at all, sunrise and sunset are computed astronomically from latitude, longitude and date, the daily maximum falls back to the current temperature or a mild 25 C, and the advice is marked `estimated`. A cold soil sensor still blocks irrigation then.

**Applying it.** Auto mode starts irrigation only when `allowed_now` is true (or the critical override applies); frost also stops a running automatic cycle. **Manual control is never blocked by timing**: the app shows a warning when the time is outside the recommended window. Every pump safety rule (maximum run, cooldown, daily cap) still applies on top. Each decision-log row stores its timing reason (`decisions.timing_code`).

**API.** `GET /api/zones/{id}/irrigation-advice` (user key) returns `allowed_now`, `reason_code` (`frost_block`, `rain_postponed`, `wind_postponed`, `in_window`, `evening_fallback`, `outside_window`), `reason_ar`, `preferred_window`, `next_window` (each with `start`, `end` and local `start_local`/`end_local`), `season`, `estimated`, `critical_override`, `frost_blocked`, `weather_available`, `factors`. `GET /api/overview` carries the same object as `advice` on every zone.

**Demo weather.** With `WEATHER_SOURCE=mock`, `POST /api/mock/weather {"scenario": "hot_summer"}` switches the simulated forecast (`mild`, `hot_summer`, `freezing_winter`, `cool_day`, `rain`, `windy`). In the app's own mock mode, Settings has the same switches plus a simulated hour of the day.

**Notifications per zone.** Every zone has `notifications_enabled`. A local notification is titled "zone name - alert type" and grouped under that zone; an alert only ever notifies for its own zone.

## 2d. Gemini advisor (optional)

Put `GEMINI_API_KEY=` in `backend/.env` (the key is never sent to the app or logged). Without it the app shows
"المستشار غير مفعّل" and everything else works as before, with no internet needed. The advisor only writes text and
pending suggestions: the plant values change only when the user presses "اعتماد القيم", and it has no path to the pumps.
The app has "اقترح قيماً" on the new-plant form, "نصائح الذكاء الاصطناعي" on the plants screen and zone detail,
"اشرح لي" on zone detail, and an AI paragraph in the PDF report. Mock mode answers with canned Arabic text.
Endpoints: see `docs/API.md`.

## 3. Switching mock / real

There are two independent switches:

| Switch | Where | `mock` | `real` |
|---|---|---|---|
| App data source | App → الإعدادات → "وضع المحاكاة" (default on) | `MockApiService` inside the app, no server needed | Calls the FastAPI backend at the base URL |
| Device source | `backend/.env` → `DEVICE_MODE` | `mock_device.py` simulates the sensors | Readings come from the microcontroller via `POST /api/device/readings` |

A typical demo: app in *real* mode, backend in `DEVICE_MODE=mock`. When the
hardware is ready, change `DEVICE_MODE=real` and restart the backend. Nothing
in the app changes.

To demo alerts while the backend runs in mock mode:

```bash
curl -X POST http://localhost:8000/api/mock/scenario \
  -H "X-API-Key: <API_KEY>" -H "Content-Type: application/json" \
  -d '{"scenario": "leak"}'
```

Then start the water pump from the app. After about 90 s the backend raises a
`pipe_leak` alert and stops the pump. `{"scenario": "rain"}` forces an 80 % rain
probability so the AI shows "تم تأجيل الري بسبب احتمال مطر 80%".

### 3b. بيانات العرض (demo database)

`backend/scripts/seed_demo.py` builds a **separate** database for presentations: three named zones (الحديقة الأمامية، ممر الورد، سياج الياسمين — one L-shaped) with plants, land boundaries near the default location, simulated devices, sensors and pumps placed inside their land, sprinklers and drip lines, and a week of history.

```bash
cd backend
.venv\Scripts\python.exe scripts\seed_demo.py              # writes data/demo.db
# run the server on it (your real data/irrigation.db is not touched):
#   PowerShell (the VS Code terminal):
$env:DB_FILE='data/demo.db'; $env:DEVICE_MODE='mock'; .venv\Scripts\python.exe -m uvicorn main:app --port 8000
#   cmd:
set DB_FILE=data/demo.db& set DEVICE_MODE=mock& .venv\Scripts\python.exe -m uvicorn main:app --port 8000
# back to your own data: close the server and start it again without DB_FILE (or with DB_FILE=data/irrigation.db).
# In PowerShell the variables stay for that terminal: run  Remove-Item Env:DB_FILE, Env:DEVICE_MODE  or open a new terminal.
```

* It only writes the `--out` file (default `data/demo.db`), refuses `irrigation.db` and any path outside `backend/data`, and never deletes: an existing file stops it, and `--replace` first renames the old one to `<name>_before_<time>.db`.
* It does not read `backend/.env` (an in-process server with throwaway keys fills it through the public API, so every validation applies). Your real `API_KEY` and `DEVICE_TOKEN` work with the demo database; the built-in device takes `DEVICE_TOKEN` on start.
* The Kc values are illustrative and say so in their source note. Volumes of the generated history are marked as estimated.

## 4. Connecting the app to the backend

1. Start the backend with `--host 0.0.0.0`.
2. In the app open **الإعدادات**:
   - Turn **وضع المحاكاة** off.
   - **Base URL**:
     - Android emulator: `http://10.0.2.2:8000` (default)
     - Physical phone: `http://<computer LAN IP>:8000`, for example `http://192.168.1.10:8000`.
       Find the IP with `ipconfig` (Windows) or `ip addr` (Linux). Phone and computer must be on the same Wi-Fi, and the firewall must allow port 8000.
   - Paste the `API_KEY` from `backend/.env` into **مفتاح API** and save it. It is stored in `flutter_secure_storage`, never in code.
   - Tap **اختبار الاتصال**.

You can also set the default URL at build time:
`flutter run --dart-define=API_BASE_URL=http://192.168.1.10:8000`.

**HTTP vs HTTPS (every build, debug and release):** `http://` is accepted only for a local
address: `localhost`, `127.x.x.x`, `10.x.x.x` (includes the emulator's `10.0.2.2`),
`172.16–31.x.x` and `192.168.x.x`. Any other host needs `https://`. The Settings validator
and the HTTP client (before every request) both enforce it (`lib/core/validators.dart`).
The Android network security config can only list exact hosts, so it allows cleartext to
`localhost`, `127.0.0.1` and `10.0.2.2` and nothing else. For use outside your own network,
put the backend behind HTTPS (reverse proxy). Android demo steps: [DEMO_ANDROID.md](DEMO_ANDROID.md).

## 5. What is mocked vs real

| Part | Status | Notes |
|---|---|---|
| Soil moisture / NPK / temperature / reservoir / battery sensors | **Mocked** | `backend/mock_device.py`; real device posts to `/api/device/readings` |
| Pump hardware | **Mocked** | Real device polls `/api/device/commands` for on/off and remaining seconds |
| Pump safety (max run, cooldown, daily caps, dry-run, offline block, emergency stop) | **Real** | `backend/rules.py`, enforced on every command |
| AI irrigation rules per plant (moisture band, NPK deficit, rain postponement, heat) | **Real** | Rule engine, not a trained model |
| Anomaly detection (leak, pump failure, offline, out of range, low battery) | **Real** | Rules on live data; scenarios are simulated |
| Irrigation timing | **Real rules, heuristic thresholds** (see 2c) | Same logic in the backend and in the app's mock |
| Weather | **Real** | Open-Meteo through the backend, cached 15 min (`WEATHER_SOURCE=mock` for offline) |
| Leaf disease diagnosis | **Mocked** | `MockLeafClassifier`, deterministic per image; swap in a CV model implementing `LeafDiseaseClassifier` |
| Historical statistics before the server started | **Mocked** | 8 weeks of seeded history for the main zone in mock mode (marked estimated); live usage is real |
| Zones, device registration, plants, water need (ET0 × Kc), per-zone statistics | **Real** | Stored in SQLite; ET0 comes from Open-Meteo |
| Pump flow volumes | **Estimated** until `flow_lpm` is set | Assumed 12 L/min (water) and 0.5 L/min (fertilizer) |
| Authentication, rate limit, validation, audit log | **Real** | |
| Local notifications, PDF report, image picker | **Real** | |
| App "mock mode" | **Mocked** | Full in-app simulation using the same safety numbers |

## 6. Pump safety limits

| Pump | Max single run | Cooldown | Flow | Daily cap |
|---|---|---|---|---|
| Water | 10 min | 5 min | 12 L/min | 300 L |
| Fertilizer | 2 min | 30 min | 0.5 L/min | 3 L |

- The water pump is refused when the reservoir is below 15 % (dry-run protection).
- All starts are refused while the device is offline. Running pumps stop when it goes offline.
- Manual starts are refused while AI auto mode is on. Stopping is always allowed.
- `POST /api/pump/stop-all` (all zones, or one with `zone_id`) is always allowed and is never rate limited.
- Rate limit: 300 requests per minute per valid API key, 60 per minute per IP for requests without a valid key.
- A run is shortened automatically so it never exceeds the remaining daily cap.
- Every refusal returns HTTP 409 with an Arabic reason, for example the cooldown time left.

The "water saved" counter compares actual use with a fixed schedule of
2 runs × 10 min × 12 L/min = 240 L per day.

## 7. Known limitations

- A pump that was running when the server stopped is stopped on restart (`server_restart`) rather than resumed. The mock simulation itself restarts from its default values.
- Zones, devices, pumps and sensors can be created and edited but not deleted through the API yet.
- The rate limiter and the pump safety engine are per process: run uvicorn with one worker.
- The leaf scanner needs the Gemini key (`GEMINI_API_KEY`). The hash-based mock cannot tell a leaf from anything else, so it is used only by tests that inject it; without a key `POST /api/scan` answers `503 advisor_disabled`.
- The device must enforce `*_remaining_seconds` locally as a hard stop in case it loses contact with the server.
- Upload size is checked from `Content-Length` and while reading the file. A reverse proxy should also cap request bodies.
- Arabic font: Tajawal is bundled. google_fonts loads it from assets, so no network is needed.
