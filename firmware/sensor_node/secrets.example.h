// Copy this file to  secrets.h  (same folder) and fill in your own values.
// secrets.h is listed in .gitignore and must never be committed or pasted anywhere.
#pragma once

#define WIFI_SSID "your-wifi-name"          // 2.4 GHz network (the ESP32 has no 5 GHz)
#define WIFI_PASSWORD "your-wifi-password"

// Address of the computer that runs the server, as the board sees it. No trailing slash.
// Find it with ipconfig (Windows). "localhost" does NOT work: it would mean the board itself.
#define SERVER_BASE_URL "http://192.168.1.10:8000"

// The token of THIS sensor board: the "token" field returned once by
//   POST /api/devices   {"name": "...", "simulated": false}
// Every board has its own token. Do not reuse the pump board's token here.
#define DEVICE_TOKEN "paste-device-token-here"

// The server's ids of this board's three sensors, in the order GPIO34, GPIO36, GPIO39.
// POST /api/devices returns the first one in "sensor_ids"; create the other two with POST /api/sensors.
#define SENSOR_ID_1 0
#define SENSOR_ID_2 0
#define SENSOR_ID_3 0
