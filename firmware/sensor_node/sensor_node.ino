/*
 * Smart Irrigation - SENSOR NODE
 * Board  : ESP32 NodeMCU-32S (Arduino IDE: Board = "ESP32 Dev Module")
 * Sensors: 3 capacitive soil moisture sensors v1.2 on GPIO34, GPIO36, GPIO39 (ADC1, 3.3 V)
 *          optional NPK probe through a TTL-to-RS485 board on UART2 (RX=GPIO16, TX=GPIO17), off by default
 *
 * Every 30 s it reads the sensors and sends one reading per sensor:
 *   POST /api/device/readings      (header X-Device-Token)
 * It reconnects to Wi-Fi by itself. Status LED: steady = a reading was accepted within the last 45 s,
 * blinking every 300 ms = Wi-Fi or server lost.
 *
 * Calibration (do this once per sensor):
 *   1. Set CALIBRATION_MODE to 1, upload, open the Serial Monitor (115200).
 *   2. Put the probe in water up to the line and write the steady "raw" number into WET_RAW below.
 *   3. DRY_RAW (probe in air) is 2645 on the sensors used in this project.
 *   4. Set CALIBRATION_MODE back to 0 and upload. A sensor whose WET_RAW is still 0 is not sent at all,
 *      because a made-up moisture value would make the server water (or not water) for nothing.
 *
 * Libraries: none besides the ESP32 Arduino core (WiFi, HTTPClient).
 * Setup    : copy secrets.example.h to secrets.h and fill it in. See firmware/README.md.
 *
 * Nothing secret is ever printed to Serial.
 */

#if !__has_include("secrets.h")
#error "Copy secrets.example.h to secrets.h in this folder and fill it in (see firmware/README.md)."
#endif
#include "secrets.h"

#include <HTTPClient.h>
#include <WiFi.h>

#include "sensor_logic.h"

// ------------------------------------------------------------------ settings you may change

#define CALIBRATION_MODE 0   // 1 = only print raw values, send nothing
#define ENABLE_NPK_RS485 0   // 1 = read an NPK probe over RS485 (Modbus RTU); see the constants below
#define STATUS_LED_PIN 25    // use 2 for the on-board LED while testing

static const int SENSOR_COUNT = 3;
static const int SOIL_PINS[SENSOR_COUNT] = {34, 36, 39};
static const float DRY_RAW = 2645.0f;                                // probe in air
static const float WET_RAW[SENSOR_COUNT] = {0.0f, 0.0f, 0.0f};       // probe in water, per sensor. 0 = not calibrated yet
static const int SENSOR_IDS[SENSOR_COUNT] = {SENSOR_ID_1, SENSOR_ID_2, SENSOR_ID_3};  // the server's ids, from secrets.h

static const int ADC_SAMPLES = 20;                 // readings averaged per measurement
static const uint32_t SEND_INTERVAL_MS = 30000;    // between measurements
static const uint32_t RETRY_INTERVAL_MS = 10000;   // after a failed send, try again sooner
static const uint32_t LINK_OK_WINDOW_MS = 45000;   // LED steady while the last accepted reading is this recent
static const uint32_t HTTP_TIMEOUT_MS = 5000;
static const uint32_t WIFI_RETRY_MS = 8000;
static const uint32_t LED_BLINK_MS = 300;

// Optional NPK probe. These are the usual values of the common 3-in-1 RS485 probe; check YOUR datasheet.
#if ENABLE_NPK_RS485
static const int NPK_RX_PIN = 16;
static const int NPK_TX_PIN = 17;
static const uint32_t NPK_BAUD = 4800;
static const uint8_t NPK_SLAVE = 1;
static const uint16_t NPK_FIRST_REGISTER = 0x001E;  // nitrogen, then phosphorus, then potassium (mg/kg)
static const uint32_t NPK_TIMEOUT_MS = 400;
static HardwareSerial NpkSerial(2);
#endif

// ------------------------------------------------------------------ state

static uint32_t nextSendMs = 0;
static uint32_t lastOkMs = 0;
static bool haveOk = false;
static uint32_t lastWifiTryMs = 0;
static bool wifiTried = false;

static const char* PLACEHOLDER_TOKEN = "paste-device-token-here";

// ------------------------------------------------------------------ measuring

static float readRawAverage(int pin) {
  uint32_t sum = 0;
  for (int i = 0; i < ADC_SAMPLES; ++i) {
    sum += analogRead(pin);
    delayMicroseconds(500);
  }
  return (float)sum / (float)ADC_SAMPLES;
}

#if ENABLE_NPK_RS485
// true when the probe answered with a valid frame. Values are mg/kg.
static bool readNpk(float* nitrogen, float* phosphorus, float* potassium) {
  uint8_t request[8];
  sensor::buildReadRequest(NPK_SLAVE, NPK_FIRST_REGISTER, 3, request);
  while (NpkSerial.available()) NpkSerial.read();  // drop stale bytes
  NpkSerial.write(request, sizeof request);
  NpkSerial.flush();

  uint8_t response[16];
  size_t got = 0;
  const uint32_t started = millis();
  while ((millis() - started) < NPK_TIMEOUT_MS && got < sizeof response) {
    if (NpkSerial.available()) response[got++] = (uint8_t)NpkSerial.read();
    else delay(1);
    if (got == 11) break;  // slave, function, byte count, 3 x 2 data bytes, 2 CRC bytes
  }
  uint16_t values[3];
  if (!sensor::parseReadResponse(response, got, NPK_SLAVE, 3, values)) return false;
  *nitrogen = values[0];
  *phosphorus = values[1];
  *potassium = values[2];
  return true;
}
#endif

// ------------------------------------------------------------------ network

static void maintainWifi(uint32_t now) {
  if (WiFi.status() == WL_CONNECTED) return;
  if (wifiTried && (now - lastWifiTryMs) < WIFI_RETRY_MS) return;
  wifiTried = true;
  lastWifiTryMs = now;
  Serial.println(F("connecting to Wi-Fi..."));
  WiFi.disconnect();
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
}

// true only when the server answered 200 (the reading was accepted)
static bool postReading(int sensorId, float moisture, float nitrogen, float phosphorus, float potassium) {
  char body[200];
  if (sensor::buildReadingJson(body, sizeof body, sensorId, moisture, nitrogen, phosphorus, potassium, WiFi.RSSI()) < 0) {
    Serial.println(F("reading skipped: not a valid number"));
    return false;
  }
  WiFiClient client;
  HTTPClient http;
  const String url = String(SERVER_BASE_URL) + "/api/device/readings";
  if (!http.begin(client, url)) return false;
  http.setConnectTimeout(HTTP_TIMEOUT_MS);
  http.setTimeout(HTTP_TIMEOUT_MS);
  http.addHeader("X-Device-Token", DEVICE_TOKEN);
  http.addHeader("Content-Type", "application/json");
  const int status = http.POST(String(body));
  http.end();
  if (status == 200) return true;
  switch (status) {
    case 401: Serial.println(F("server rejected the device token (401). Check secrets.h.")); break;
    case 403: Serial.println(F("this sensor id does not belong to this device (403). Check SENSOR_ID_x in secrets.h.")); break;
    case 422: Serial.println(F("server refused the values (422).")); break;
    case 429: Serial.println(F("too many requests (429).")); break;
    default:
      Serial.print(F("send failed, status "));
      Serial.println(status);
  }
  return false;
}

// One measurement round. Returns true when at least one reading was accepted.
static bool measureAndSend() {
  float nitrogen = 0, phosphorus = 0, potassium = 0;  // 0 = "no NPK probe": the server insists on the three numbers
#if ENABLE_NPK_RS485
  if (!readNpk(&nitrogen, &phosphorus, &potassium)) {
    // Do not invent NPK values. No reading at all makes the server mark the sensors silent, which is the safe direction.
    Serial.println(F("NPK probe did not answer: nothing sent this round"));
    return false;
  }
#endif
  bool anyAccepted = false;
  for (int i = 0; i < SENSOR_COUNT; ++i) {
    if (SENSOR_IDS[i] <= 0) {
      Serial.print(F("sensor "));
      Serial.print(i + 1);
      Serial.println(F(": SENSOR_ID not set in secrets.h"));
      continue;
    }
    const float raw = readRawAverage(SOIL_PINS[i]);
    const float pct = sensor::moisturePercent(raw, DRY_RAW, WET_RAW[i]);
    if (std::isnan(pct)) {
      Serial.print(F("sensor "));
      Serial.print(i + 1);
      Serial.println(F(": not calibrated (set WET_RAW), not sent"));
      continue;
    }
    if (postReading(SENSOR_IDS[i], pct, nitrogen, phosphorus, potassium)) {
      anyAccepted = true;
      Serial.print(F("sensor "));
      Serial.print(i + 1);
      Serial.print(F(": raw "));
      Serial.print((int)raw);
      Serial.print(F(" -> "));
      Serial.print(pct, 1);
      Serial.println(F(" %  sent"));
    }
  }
  return anyAccepted;
}

// ------------------------------------------------------------------ status LED

static void updateLed(uint32_t now) {
  const bool linkOk = haveOk && (now - lastOkMs) <= LINK_OK_WINDOW_MS;
  const bool on = linkOk ? true : ((now / LED_BLINK_MS) % 2) == 0;
  digitalWrite(STATUS_LED_PIN, on ? HIGH : LOW);
}

// ------------------------------------------------------------------ Arduino entry points

void setup() {
  pinMode(STATUS_LED_PIN, OUTPUT);
  digitalWrite(STATUS_LED_PIN, LOW);
  Serial.begin(115200);
  delay(200);
  Serial.println();
  Serial.println(F("Smart Irrigation sensor node"));

  analogReadResolution(12);
  for (int i = 0; i < SENSOR_COUNT; ++i) {
    pinMode(SOIL_PINS[i], INPUT);
    analogSetPinAttenuation(SOIL_PINS[i], ADC_11db);
  }
#if ENABLE_NPK_RS485
  NpkSerial.begin(NPK_BAUD, SERIAL_8N1, NPK_RX_PIN, NPK_TX_PIN);
#endif

#if CALIBRATION_MODE
  Serial.println(F("CALIBRATION MODE: printing raw values, sending nothing"));
#else
  WiFi.mode(WIFI_STA);
  WiFi.persistent(false);  // do not write the Wi-Fi password to flash
  WiFi.setAutoReconnect(true);
#endif
}

void loop() {
  const uint32_t now = millis();

#if CALIBRATION_MODE
  static uint32_t lastPrint = 0;
  if (now - lastPrint >= 1000) {
    lastPrint = now;
    for (int i = 0; i < SENSOR_COUNT; ++i) {
      const float raw = readRawAverage(SOIL_PINS[i]);
      Serial.print(F("sensor "));
      Serial.print(i + 1);
      Serial.print(F(" (GPIO"));
      Serial.print(SOIL_PINS[i]);
      Serial.print(F("): raw "));
      Serial.print((int)raw);
      const float pct = sensor::moisturePercent(raw, DRY_RAW, WET_RAW[i]);
      if (!std::isnan(pct)) {
        Serial.print(F("  = "));
        Serial.print(pct, 1);
        Serial.print(F(" %"));
      }
      Serial.println();
    }
    Serial.println();
  }
  digitalWrite(STATUS_LED_PIN, ((now / 1000) % 2) == 0 ? HIGH : LOW);
  delay(10);
#else
  if (strcmp(DEVICE_TOKEN, PLACEHOLDER_TOKEN) == 0) {  // secrets.h was not filled in
    digitalWrite(STATUS_LED_PIN, ((now / 100) % 2) == 0 ? HIGH : LOW);
    static uint32_t lastNag = 0;
    if (now - lastNag > 5000) {
      lastNag = now;
      Serial.println(F("Edit secrets.h (device token, Wi-Fi, server address, sensor ids) and upload again."));
    }
    delay(10);
    return;
  }

  maintainWifi(now);

  if ((int32_t)(now - nextSendMs) >= 0 && WiFi.status() == WL_CONNECTED) {
    const bool ok = measureAndSend();
    const uint32_t after = millis();
    if (ok) {
      lastOkMs = after;
      haveOk = true;
    }
    nextSendMs = after + (ok ? SEND_INTERVAL_MS : RETRY_INTERVAL_MS);
  }

  updateLed(millis());
  delay(10);
#endif
}
