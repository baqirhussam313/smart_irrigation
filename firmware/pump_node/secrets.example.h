// Copy this file to  secrets.h  (same folder) and fill in your own values.
// secrets.h is listed in .gitignore and must never be committed or pasted anywhere.
#pragma once

#define WIFI_SSID "your-wifi-name"          // 2.4 GHz network (the ESP32 has no 5 GHz)
#define WIFI_PASSWORD "your-wifi-password"

// Address of the computer that runs the server, as the board sees it. No trailing slash.
// Find it with ipconfig (Windows). "localhost" does NOT work: it would mean the board itself.
#define SERVER_BASE_URL "http://192.168.1.10:8000"

// The token of THIS pump board: the "token" field returned once by
//   POST /api/devices   {"name": "...", "device_type": "relay_esp32", "simulated": false}
// Every board has its own token. Do not reuse the sensor board's token here.
#define DEVICE_TOKEN "paste-device-token-here"
