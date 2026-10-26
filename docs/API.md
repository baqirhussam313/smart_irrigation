# API contract — Smart Irrigation backend

Base URL: `http://<host>:8000`. All bodies are JSON (UTF-8) unless noted.
Timestamps are ISO-8601 UTC.

## Authentication

| Header | Used by | Routes |
|---|---|---|
| `X-API-Key: <API_KEY>` | Mobile app / admin | every `/api/*` route except `/api/device/*` |
| `X-Device-Token: <DEVICE_TOKEN>` | Microcontroller | `/api/device/*` only |

Keys are compared with `secrets.compare_digest`. A missing or wrong key, or a
key used on the wrong route group, returns `401`.

Rate limit: `RATE_LIMIT` per client IP (default `60/minute`) on every route
except `POST /api/pump/stop-all`. Exceeding it returns `429` with `Retry-After: 60`.

## Error envelope

```json
{ "error": { "code": "cooldown_active", "message": "مضخة المياه في فترة التبريد، يمكن التشغيل بعد 4 دقيقة و50 ثانية.", "retry_after_seconds": 291 } }
```

| Status | Typical codes |
|---|---|
| 400 | `confirmation_required`, `empty_file` |
| 401 | `unauthorized` |
| 404 | `plant_not_found`, `alert_not_found`, `no_readings`, `http_error` |
| 409 | safety refusal: `device_offline`, `cooldown_active`, `daily_cap_reached`, `reservoir_low`, `auto_mode_active`, `not_mock_mode` |
| 413 | `payload_too_large` |
| 415 | `unsupported_media_type` |
| 422 | `validation_error` (with `fields: [{field, type, message}]`; input values are never echoed) |
| 429 | `rate_limited` |
| 500 | `internal_error` (with `incident` id; no stack trace) |

## Public

### `GET /health`
`{"status": "ok", "mode": "mock", "time": "..."}`

## App endpoints (`X-API-Key`)

### `GET /api/status`
```json
{
  "mode": "mock", "auto_mode": false, "weather_sync": true, "active_plant_id": "bermuda",
  "device": {"device_id": "mock-esp32-01", "online": true, "last_seen": "...", "wifi_rssi": -58,
             "battery": 92.0, "reservoir_level": 85.0, "rebooting": false},
  "pumps": {
    "water": {"pump": "water", "running": false, "started_at": null, "run_seconds": 0,
              "remaining_seconds": 0, "max_run_seconds": 600, "cooldown_seconds": 300,
              "cooldown_remaining_seconds": 0, "daily_used_liters": 0.0, "daily_cap_liters": 300.0,
              "flow_liters_per_minute": 12.0, "last_stop_reason": null},
    "fertilizer": { "...": "same shape" }
  },
  "water_saved_liters": 6120.4, "baseline_daily_liters": 240.0,
  "ai_decision": {"text": "تم تأجيل الري بسبب احتمال مطر 80%.", "code": "rain_postponed", "at": "..."},
  "active_alerts": 1, "scenario": "none", "server_time": "..."
}
```

### `GET /api/sensors/latest`
`{"device_id", "moisture", "nitrogen", "phosphorus", "potassium", "soil_temperature", "reservoir_level", "battery", "wifi_rssi", "timestamp"}`.
Returns `404 no_readings` before the first reading.

### `POST /api/mode`
Body `{"auto": true}` (strict boolean). Changing the mode stops any running pump.

### `POST /api/pump`
Body `{"pump": "water" | "fertilizer", "on": true | false}`.
`on: true` goes through every safety check and returns `409` with the reason
when refused. `on: false` is always allowed.

### `POST /api/pump/stop-all`
No body, no confirmation, never rate limited. Stops both pumps.

### `GET /api/plants`
List of `{"id", "name_ar", "name_en", "scientific_name", "moisture_min", "moisture_target", "nitrogen", "phosphorus", "potassium", "description_ar", "active"}`.
Ids: `bermuda` (ثيل), `jasmine` (ياس), `damask_rose` (ورد جوري).

### `POST /api/plants/active`
Body `{"plant_id": "jasmine"}`. Unknown id returns `404 plant_not_found`.

### `GET /api/stats?range=daily|weekly`
`daily` returns 7 points (one per day), `weekly` returns 8 points (7-day buckets).
```json
{
  "range": "daily", "unit": "L",
  "points": [{"label": "الأحد", "start_date": "2026-05-04", "end_date": "2026-05-04",
              "water_liters": 132.4, "fertilizer_liters": 1.2, "baseline_liters": 240.0}],
  "total_water_liters": 900.1, "baseline_liters": 1600.0, "water_saved_liters": 699.9,
  "fertilizer": {"liters": 4.1, "nitrogen_g": 82.0, "phosphorus_g": 41.0, "potassium_g": 61.5},
  "soil": {"avg_moisture": 49.8, "avg_nitrogen": 40.2, "avg_phosphorus": 26.1,
           "avg_potassium": 35.0, "score": 86, "label_ar": "ممتازة"},
  "active_plant_id": "bermuda", "generated_at": "..."
}
```

### `GET /api/weather`
Open-Meteo data cached for 15 minutes. The app never calls the provider directly.
```json
{"available": true, "temperature": 29.5, "humidity": 33.0, "wind_speed": 2.1, "weather_code": 2,
 "condition_ar": "غائم جزئياً", "rain_probability": 0, "source": "open-meteo", "stale": false,
 "fetched_at": "...", "ai_decision": "الرطوبة ضمن المجال المناسب (48%)، لا حاجة للري حالياً."}
```
`rain_probability` is the maximum over the next 6 hours.

### `POST /api/settings/weather`
Body `{"enabled": false}`. When off, the backend stops fetching weather and
the AI ignores rain probability.

### `GET /api/alerts`
Active alerts first, newest first, at most 50:
`{"id": "a1b2c3d4e5f6", "type": "pipe_leak|pump_failure|sensor_offline|low_battery|sensor_out_of_range", "severity": "info|warning|critical", "message_ar", "created_at", "updated_at", "active", "acknowledged", "resolved_at"}`.

### `POST /api/alerts/{id}/ack`
Dismisses an alert (`id` = 12 hex chars).

### `POST /api/scan`
`multipart/form-data`: `image` (JPEG or PNG, ≤ 5 MB; checked by content type
**and** magic bytes) and optional `plant_id`.
```json
{"diagnosis_id": "...", "label": "powdery_mildew", "label_ar": "البياض الدقيقي", "confidence": 0.84,
 "severity": "none|low|medium|high", "healthy": false, "recommendations_ar": ["..."],
 "plant_id": "damask_rose", "model": "mock-leaf-v1", "is_mock": true, "analyzed_at": "..."}
```

### `POST /api/system/sync` · `POST /api/system/reboot`
Body `{"confirm": true}` is required; `false` returns `400 confirmation_required`.
Reboot stops both pumps first.

### `POST /api/mock/scenario`
Body `{"scenario": "none|leak|pump_failure|offline|out_of_range|low_battery|rain|random"}`.
Only when `DEVICE_MODE=mock`.

Every command (`/mode`, `/pump*`, `/plants/active`, `/settings/weather`,
`/alerts/*/ack`, `/scan`, `/system/*`, `/mock/scenario`) and every AI or safety
action is written to the audit log.

## Device endpoints (`X-Device-Token`)

### `POST /api/device/readings`
```json
{"device_id": "esp32-garden-01", "moisture": 41.5, "nitrogen": 38, "phosphorus": 22, "potassium": 31,
 "soil_temperature": 24.1, "reservoir_level": 76, "battery": 88, "wifi_rssi": -61}
```

| Field | Range |
|---|---|
| `device_id` | 1–64 chars `[A-Za-z0-9_-]` |
| `moisture` | 0–100 % |
| `nitrogen`, `phosphorus`, `potassium` | 0–1999 mg/kg |
| `soil_temperature` | −20–70 °C (optional) |
| `reservoir_level`, `battery` | 0–100 % (optional) |
| `wifi_rssi` | −120–0 dBm (optional) |

Unknown fields, NaN/Infinity and strings are rejected. An out-of-range value
returns `422` and raises a `sensor_out_of_range` alert. The response carries
the current commands (same shape as below), so the device can use a single
request per cycle.

### `GET /api/device/commands`
```json
{"water": true, "fertilizer": false, "water_remaining_seconds": 412,
 "fertilizer_remaining_seconds": 0, "reboot": false, "sync": false, "server_time": "..."}
```
The device must switch the relays to match and stop a pump locally when its
`*_remaining_seconds` runs out, even if the server becomes unreachable.
`reboot` / `sync` are one-shot flags, cleared once delivered.
