# API contract — Smart Irrigation backend

Base URL: `http://<host>:8000`. All bodies are JSON (UTF-8) unless noted.
Timestamps are ISO-8601 UTC. Interactive docs: `/docs` (when `ENABLE_DOCS=true`).

## Concepts

| Concept | Meaning |
|---|---|
| **Device** | A microcontroller, registered with `POST /api/devices`. It authenticates with its own token and is identified by that token only, never by its IP address. |
| **Sensor** | A soil sensor (moisture + NPK) on a device. Belongs to at most one zone. |
| **Pump** | A `water` or `fertilizer` pump on a device. Belongs to one zone at a time; a pump without a zone cannot be started. |
| **Zone** | An irrigated area: `name`, `plant_id`, `sensor_ids`, `pump_ids`, `area_m2`, irrigation efficiency. Each zone has its own AI decisions, statistics and alerts. |
| **Plant** | A species profile with a crop coefficient (Kc). The plants table starts empty; three **templates** (ثيل، ياس، ورد جوري) are offered to copy from. |
| **Main zone** | The zone created on first start (id 1). Routes that take an optional `zone_id` act on it when it is omitted, so single-garden clients keep working. |

All state (devices, zones, plants, pumps, sensors, readings, alerts, decisions, daily statistics) is stored in SQLite (`DB_FILE`, default `backend/data/irrigation.db`).

## Authentication

| Header | Used by | Routes |
|---|---|---|
| `X-API-Key: <API_KEY>` | Mobile app / admin | every `/api/*` route except `/api/device/*` |
| `X-Device-Token: <token>` | Microcontroller | `/api/device/*` only |

* Admin key: compared with `secrets.compare_digest`. Missing or wrong returns `401`.
* Device tokens are returned **once** by `POST /api/devices`; the server stores only a SHA-256 hash. The token identifies the device and therefore its sensors and pumps; a `device_id` field in a payload is ignored for identification.
* `DEVICE_TOKEN` from `.env` is the token of the built-in main device (`dev_default`), so existing single-garden firmware keeps working.
* A key used on the wrong route group returns `401`.

Rate limit: `RATE_LIMIT` per client IP (default `60/minute`) on every route except `POST /api/pump/stop-all`. Exceeding it returns `429` with `Retry-After: 60`.

## Error envelope

```json
{ "error": { "code": "cooldown_active", "message": "مضخة المياه في فترة التبريد، يمكن التشغيل بعد 4 دقيقة و50 ثانية.", "retry_after_seconds": 291 } }
```

| Status | Typical codes |
|---|---|
| 400 | `confirmation_required`, `empty_file` |
| 401 | `unauthorized` |
| 403 | `sensor_not_owned` (a device wrote to another device's sensor) |
| 404 | `zone_not_found`, `plant_not_found`, `template_not_found`, `pump_not_found`, `sensor_not_found`, `device_not_found`, `alert_not_found`, `no_readings` |
| 409 | safety refusal: `device_offline`, `cooldown_active`, `daily_cap_reached`, `reservoir_low`, `auto_mode_active`; conflicts: `zone_name_taken`, `pump_already_assigned`, `sensor_already_assigned`, `not_mock_mode` |
| 413 | `payload_too_large` |
| 415 | `unsupported_media_type` |
| 422 | `validation_error` (with `fields: [{field, type, message}]`), `pump_id_required`, `simulation_unavailable` |
| 429 | `rate_limited` |
| 500 | `internal_error` (with `incident` id; no stack trace) |

## Public

### `GET /health`
`{"status": "ok", "mode": "mock", "time": "..."}`

## Water saved

Water saved is calculated once, by the same function for `GET /api/status` and `GET /api/stats`, as `saved = fixed schedule volume − actual volume` (per day, never below zero, summed over the range).

The fixed schedule is the zone's `baseline_daily_liters` (default 240 L = 2 runs × 10 min × 12 L/min). Today counts only the share of the schedule that has already elapsed. `GET /api/status?range=weekly|daily` returns the value for that range (default `weekly`) in `water_saved_liters`, equal to `water_saved_liters` of `GET /api/stats?range=…` for the same zone.

## Status and control (`X-API-Key`)

Routes in this section take an optional `zone_id` (query for GET, body for POST). Default: the main zone.

### `GET /api/status?zone_id=&range=weekly|daily`
```json
{
  "mode": "mock", "zone_id": 1, "zone_name": "الحديقة الرئيسية", "auto_mode": false,
  "weather_sync": true, "active_plant_id": "bermuda",
  "device": {"device_id": "dev_default", "online": true, "last_seen": "...", "wifi_rssi": -58,
             "battery": 92.0, "reservoir_level": 85.0, "rebooting": false},
  "pumps": {"water": { "...": "first water pump of the zone" }, "fertilizer": { "...": "first fertilizer pump" }},
  "pump_list": [
    {"pump": "water", "pump_id": 1, "name": "مضخة المياه", "running": false, "started_at": null,
     "run_seconds": 0, "remaining_seconds": 0, "max_run_seconds": 600, "cooldown_seconds": 300,
     "cooldown_remaining_seconds": 0, "daily_used_liters": 0.0, "daily_cap_liters": 300.0,
     "flow_liters_per_minute": 12.0, "flow_lpm": null, "flow_estimated": true, "last_stop_reason": null}
  ],
  "water_saved_liters": 6120.4, "water_saved_range": "weekly", "volumes_estimated": true,
  "baseline_daily_liters": 240.0,
  "ai_decision": {"text": "تم تأجيل الري بسبب احتمال مطر 80%.", "code": "rain_postponed", "at": "..."},
  "active_alerts": 1, "scenario": "none", "server_time": "..."
}
```
`active_plant_id` is `null` until a plant is selected; the AI then reports `no_plant`.

### `GET /api/sensors/latest?zone_id=`
The zone's latest reading (newest value per sensor, averaged when the zone has several sensors):
`{"device_id", "zone_id", "sensor_ids", "moisture", "nitrogen", "phosphorus", "potassium", "soil_temperature", "reservoir_level", "battery", "wifi_rssi", "timestamp"}`.
Returns `404 no_readings` before the first reading.

### `POST /api/mode`
Body `{"auto": true, "zone_id": 2}` (`auto` is a strict boolean, `zone_id` optional). Changing the mode stops that zone's pumps.

### `POST /api/pump`
Body `{"pump": "water" | "fertilizer", "on": true | false, "zone_id": 2, "pump_id": 7}`.
`zone_id` and `pump_id` are optional. If the zone has several pumps of that kind, `on: true` needs `pump_id` (`422 pump_id_required`); `on: false` without `pump_id` stops all of them.
`on: true` goes through every safety check and returns `409` with the reason when refused. `on: false` is always allowed.

### `POST /api/pump/stop-all`
No body, no confirmation, never rate limited. Stops every pump in every zone.

### `POST /api/system/sync` · `POST /api/system/reboot`
Body `{"confirm": true}` is required; `false` returns `400 confirmation_required`.
Reboot also accepts `"device_id"`; without it every device reboots. Reboot stops the pumps of the rebooted devices first.

### `POST /api/mock/scenario`
Body `{"scenario": "none|leak|pump_failure|offline|out_of_range|low_battery|rain|random", "zone_id": 2}`. Mock mode only.

## Plants (`X-API-Key`)

Plants start empty. A plant needs a crop coefficient (Kc) to compute water need; **no Kc values are shipped**, the user enters them and records the source.

### `GET /api/plants?zone_id=`
The user's plants: `{"id", "name_ar", "name_en", "scientific_name", "kc", "kc_source_note", "template_id", "moisture_min", "moisture_target", "nitrogen", "phosphorus", "potassium", "description_ar", "active"}`. `active` = plant of the zone.

### `GET /api/plants/templates`
`bermuda` (ثيل), `jasmine` (ياس), `damask_rose` (ورد جوري) with moisture band and NPK needs, `"template": true` and `"instantiated"` (already turned into a plant). No Kc.

### `POST /api/plants`
Creates a plant (201). Choose a template **or** enter the values; explicit values override the template.
```json
{"name_ar": "ثيل الملعب", "kc": 0.85, "kc_source_note": "FAO-56، جدول 12",
 "template_id": "bermuda"}
```
| Field | Rule |
|---|---|
| `name_ar` | required, 1–80 chars |
| `kc` | **required**, 0.05–1.5 |
| `kc_source_note` | optional, ≤ 300 chars (where the value comes from) |
| `template_id` | optional; copies moisture, NPK, names and description from the template |
| `moisture_min`, `moisture_target`, `nitrogen`, `phosphorus`, `potassium` | required when no `template_id`; `moisture_min < moisture_target` |

The new plant id is `p_<8 hex>`.

### `PATCH /api/plants/{plant_id}`
Updates `kc`, `kc_source_note`, `name_ar` or any profile value.

### `POST /api/plants/active`
Body `{"plant_id": "jasmine", "zone_id": 2}`. Accepts a plant id or a template id; a template is turned into a plant (id = template id, `kc` empty) and the response tells the user to set Kc.

## Zones (`X-API-Key`)

### `POST /api/zones` (201) · `PATCH /api/zones/{id}` · `GET /api/zones` · `GET /api/zones/{id}`
```json
{"name": "حديقة الكلية", "plant_id": "p_1a2b3c4d", "sensor_ids": [2], "pump_ids": [3, 4],
 "area_m2": 120, "irrigation_type": "drip", "irrigation_efficiency": 0.9,
 "baseline_daily_liters": 240}
```
* `name` unique; `area_m2` ≥ 0 (default 0); `irrigation_type` `drip` (0.9), `sprinkler` (0.75) or `surface` (0.6); `irrigation_efficiency` 0.2–1.0 defaults from the type.
* `sensor_ids` / `pump_ids` on PATCH replace the zone's set. A sensor or pump already in another zone is refused (`409`); move a pump with `PATCH /api/pumps/{id}` and `zone_id`.
* `plant_id: null` on PATCH clears the plant.
* Response: `{"zone_id", "name", "plant_id", "sensor_ids", "pump_ids", "area_m2", "irrigation_type", "irrigation_efficiency", "baseline_daily_liters", "auto_mode", "created_at"}`.

### `GET /api/zones/{id}/status?range=`
Same as `GET /api/status?zone_id={id}`.

### `GET /api/zones/{id}/stats?range=daily|weekly`
Water, fertilizer and soil statistics of one zone (shape below).

### `GET /api/zones/{id}/water-need`
Daily water requirement of the zone:

`daily_liters = area_m2 × ET0 × Kc ÷ irrigation_efficiency`

ET0 is today's `et0_fao_evapotranspiration` (mm/day) from Open-Meteo, cached 15 minutes on the server; 1 mm over 1 m² is 1 L.
```json
{"zone_id": 2, "zone_name": "حديقة الكلية", "plant_id": "p_1a2b3c4d", "area_m2": 120.0, "et0_mm": 3.46,
 "kc": 0.85, "kc_source_note": "FAO-56", "irrigation_efficiency": 0.9, "irrigation_type": "drip",
 "daily_liters": 392.1, "formula": "daily_liters = area_m2 * ET0 * Kc / irrigation_efficiency",
 "warnings": [], "generated_at": "..."}
```
When an input is missing `daily_liters` is `null` and `warnings` lists every problem with an Arabic message:

| `code` | Cause |
|---|---|
| `area_zero` | `area_m2` is 0 or missing: "مساحة المنطقة صفر…" |
| `kc_missing` | the zone's plant has no Kc: "معامل المحصول (Kc) غير محدد…" |
| `no_plant` | the zone has no plant |
| `et0_unavailable` | the weather provider returned no ET0 |

## Statistics (`X-API-Key`)

### `GET /api/stats?zone_id=&range=daily|weekly`
`daily` returns 7 points (one per day), `weekly` returns 8 points (7-day buckets).
```json
{
  "range": "daily", "zone_id": 1, "unit": "L",
  "points": [{"label": "الأحد", "start_date": "2026-05-04", "end_date": "2026-05-04",
              "water_liters": 132.4, "fertilizer_liters": 1.2, "baseline_liters": 240.0, "estimated": true}],
  "total_water_liters": 900.1, "baseline_liters": 1600.0, "water_saved_liters": 699.9,
  "volumes_estimated": true,
  "estimated_note_ar": "الأحجام تقديرية لأن معدل تدفق المضخة (flow_lpm) غير مضبوط…",
  "fertilizer": {"liters": 4.1, "nitrogen_g": 82.0, "phosphorus_g": 41.0, "potassium_g": 61.5},
  "soil": {"avg_moisture": 49.8, "avg_nitrogen": 40.2, "avg_phosphorus": 26.1,
           "avg_potassium": 35.0, "score": 86, "label_ar": "ممتازة"},
  "active_plant_id": "bermuda", "generated_at": "..."
}
```
`soil.score` is `null` while the zone has no plant.

### `GET /api/summary?range=daily|weekly`
Water and fertilizer used per zone, plus totals:
```json
{"range": "daily",
 "zones": [{"zone_id": 1, "name": "الحديقة الرئيسية", "plant_id": "bermuda",
            "water_liters": 132.4, "fertilizer_liters": 1.2,
            "nitrogen_g": 24.0, "phosphorus_g": 12.0, "potassium_g": 18.0,
            "baseline_liters": 1500.0, "water_saved_liters": 1367.6, "volumes_estimated": true}],
 "total_water_liters": 132.4, "total_fertilizer_liters": 1.2, "total_water_saved_liters": 1367.6,
 "volumes_estimated": true, "estimated_note_ar": "…", "generated_at": "..."}
```

### Pump flow rate and "estimated" volumes
Volumes are `flow × run time`. Each pump has `flow_lpm`, **null by default**. While it is null the server assumes 12 L/min (water) or 0.5 L/min (fertilizer) for safety limits and every volume it produces is marked estimated (`estimated` per point, `volumes_estimated` per range, `flow_estimated` per pump). Days that were recorded with an unknown flow stay estimated after the flow is set.

## Devices, sensors, pumps (`X-API-Key`)

### `POST /api/devices` (201)
Body `{"name": "حقل الشمال", "simulated": false}`. `simulated` is only allowed in mock mode, where it defaults to `true`.
```json
{"device_id": "dev_a1b2c3d4e5f6", "name": "حقل الشمال", "simulated": false, "online": false,
 "last_seen": null, "created_at": "...", "sensor_ids": [2], "pump_ids": [],
 "token": "…shown once…"}
```
A default sensor is created with the device. Store `token` on the device; it cannot be retrieved again.

### `GET /api/devices`
Same fields without `token`.

### `POST /api/sensors` (201) · `GET /api/sensors`
Body `{"device_id", "name", "zone_id"}` (`zone_id` optional). Returns `{"sensor_id", "device_id", "zone_id", "name", "last_seen"}`.

### `POST /api/pumps` (201) · `GET /api/pumps` · `PATCH /api/pumps/{id}`
Create: `{"device_id", "kind": "water"|"fertilizer", "name", "flow_lpm", "zone_id"}`.
Update: any of `name`, `flow_lpm` (0 < value ≤ 1000, `null` clears it back to *estimated*), `zone_id` (moving a pump stops it first).
Returns `{"pump_id", "device_id", "zone_id", "kind", "name", "flow_lpm", "flow_estimated", "running"}`.

## Weather, alerts, scanner (`X-API-Key`)

### `GET /api/weather?zone_id=`
Open-Meteo data cached for 15 minutes. The app never calls the provider directly.
```json
{"available": true, "temperature": 29.5, "humidity": 33.0, "wind_speed": 2.1, "weather_code": 2,
 "condition_ar": "غائم جزئياً", "rain_probability": 0, "et0_mm": 3.46, "source": "open-meteo",
 "stale": false, "fetched_at": "...", "ai_decision": "الرطوبة ضمن المجال المناسب (48%)، لا حاجة للري حالياً."}
```
`rain_probability` is the maximum over the next 6 hours. `ai_decision` is the zone's.

### `POST /api/settings/weather`
Body `{"enabled": false}`. When off, the background loop stops fetching weather and the AI ignores rain probability.

### `GET /api/alerts?zone_id=`
Active alerts first, newest first, at most 50:
`{"id": "a1b2c3d4e5f6", "zone_id": 2, "type": "pipe_leak|pump_failure|sensor_offline|low_battery|sensor_out_of_range", "severity": "info|warning|critical", "message_ar", "created_at", "updated_at", "active", "acknowledged", "resolved_at"}`.
Alerts are raised and resolved per zone.

### `POST /api/alerts/{id}/ack`
Dismisses an alert (`id` = 12 hex chars).

### `POST /api/scan`
`multipart/form-data`: `image` (JPEG or PNG, ≤ 5 MB; checked by content type **and** magic bytes) and optional `plant_id` (a plant or template id).
```json
{"diagnosis_id": "...", "label": "powdery_mildew", "label_ar": "البياض الدقيقي", "confidence": 0.84,
 "severity": "none|low|medium|high", "healthy": false, "recommendations_ar": ["..."],
 "plant_id": "damask_rose", "model": "mock-leaf-v1", "is_mock": true, "analyzed_at": "..."}
```

Every command (`/mode`, `/pump*`, `/plants*`, `/zones*`, `/devices`, `/sensors`, `/pumps*`, `/settings/weather`, `/alerts/*/ack`, `/scan`, `/system/*`, `/mock/scenario`) and every AI or safety action is written to the audit log. Tokens are never logged.

## Device endpoints (`X-Device-Token`)

### `POST /api/device/readings`
```json
{"sensor_id": 2, "moisture": 41.5, "nitrogen": 38, "phosphorus": 22, "potassium": 31,
 "soil_temperature": 24.1, "reservoir_level": 76, "battery": 88, "wifi_rssi": -61}
```

| Field | Range |
|---|---|
| `sensor_id` | optional; must belong to the calling device (else `403`); defaults to the device's first sensor |
| `device_id` | optional, ignored (kept for older firmware); 1–64 chars `[A-Za-z0-9_-]` |
| `moisture` | 0–100 % |
| `nitrogen`, `phosphorus`, `potassium` | 0–1999 mg/kg |
| `soil_temperature` | −20–70 °C (optional) |
| `reservoir_level`, `battery` | 0–100 % (optional) |
| `wifi_rssi` | −120–0 dBm (optional) |

Unknown fields, NaN/Infinity and strings are rejected. An out-of-range value returns `422` and raises a `sensor_out_of_range` alert in the sensor's zone. Response: `{"accepted": true, "sensor_id": 2, "commands": {…}}` so the device needs one request per cycle.

### `GET /api/device/commands`
```json
{"water": true, "fertilizer": false, "water_remaining_seconds": 412, "fertilizer_remaining_seconds": 0,
 "pumps": [{"pump_id": 3, "kind": "water", "on": true, "remaining_seconds": 412}],
 "reboot": false, "sync": false, "server_time": "..."}
```
Only the calling device's pumps are listed. `water` / `fertilizer` are true when any pump of that kind on the device should run. The device must switch its relays to match and stop a pump locally when `remaining_seconds` runs out, even if the server becomes unreachable. Polling this route also counts as a heartbeat. `reboot` / `sync` are one-shot flags, cleared once delivered.
