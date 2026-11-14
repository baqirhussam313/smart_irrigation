# نظام الري الذكي المستدام — Smart Irrigation System

Graduation project: IoT + AI irrigation for college gardens.
Flutter app (Arabic, RTL, dark) + FastAPI backend. Runs fully on simulated data.

- Setup, run, mock/real switch, phone connection: [docs/README.md](docs/README.md)
- API contract: [docs/API.md](docs/API.md)
- ESP32 boards (sensor board and relay pump board): trial steps in [firmware/README.md](firmware/README.md), device contract in [docs/ESP32_CONTRACT.md](docs/ESP32_CONTRACT.md)
- Project rules: [CLAUDE.md](CLAUDE.md)

Quick start:

```bash
# backend
cd backend && python -m venv .venv && .venv/Scripts/pip install -r requirements.txt
python setup_env.py   # writes .env with random API_KEY and DEVICE_TOKEN
.venv/Scripts/uvicorn main:app --host 0.0.0.0 --port 8000 --no-server-header

# app (starts in in-app mock mode)
flutter pub get && flutter run
```
