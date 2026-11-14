/*
 * Smart Irrigation - PUMP NODE
 * Board : ESP32 NodeMCU-32S (Arduino IDE: Board = "ESP32 Dev Module")
 * Output: 1-channel 5 V relay module on GPIO26, status LED on GPIO25
 *
 * What it does
 *   - Starts with the relay OFF, always.
 *   - Every 3 s asks the server: GET /api/device/pump-command   (header X-Device-Token)
 *   - Runs the relay for the time the server grants, then switches it off.
 *   - Confirms every command: POST /api/device/pump-command/ack
 *   - Switches the relay OFF when the server has been silent for more than 15 s, or after 10 minutes
 *     of one continuous run, whatever the server says.
 *   The rules themselves are in pump_logic.h (unit-tested on a PC); this file only drives the hardware.
 *
 * The pump limits (maximum run, cooldown between runs, daily total) are enforced by the SERVER before
 * it ever issues an "on" command. The board never decides to run on its own.
 *
 * Libraries: none besides the ESP32 Arduino core (WiFi, HTTPClient, Preferences).
 * Setup    : copy secrets.example.h to secrets.h and fill it in. See firmware/README.md.
 *
 * Nothing secret is ever printed to Serial.
 */

#if !__has_include("secrets.h")
#error "Copy secrets.example.h to secrets.h in this folder and fill it in (see firmware/README.md)."
#endif
#include "secrets.h"

#include <HTTPClient.h>
#include <Preferences.h>
#include <WiFi.h>

#include "pump_logic.h"

// ------------------------------------------------------------------ settings you may change

#define RELAY_PIN 26         // relay module IN pin
#define RELAY_ACTIVE_HIGH 0  // 1 = HIGH switches the relay ON; 0 = LOW switches it ON.
                             // Not sure? Upload with NOTHING wired to the relay contacts. If the relay
                             // clicks ON right after boot, flip this value and upload again.
#define STATUS_LED_PIN 25    // steady = last poll succeeded within 15 s; blinking every 300 ms = Wi-Fi or server lost.
                             // Use 2 for the on-board LED while testing.

static const uint32_t HTTP_TIMEOUT_MS = 2000;     // connect and read timeout; keeps a stalled network from freezing the loop
static const uint32_t WIFI_RETRY_MS = 8000;       // between Wi-Fi reconnect attempts
static const uint32_t LED_BLINK_MS = 300;
static const uint32_t RELAY_REASSERT_MS = 1000;   // re-write the relay pin this often (cheap protection against glitches)

// ------------------------------------------------------------------ state

static pump::PumpLogic logic;
static Preferences prefs;
static bool relayState = false;      // what the pin is set to
static uint32_t lastPollMs = 0;
static uint32_t lastWifiTryMs = 0;
static uint32_t lastReassertMs = 0;
static bool wifiTried = false;

static const char* PLACEHOLDER_TOKEN = "paste-device-token-here";

// ------------------------------------------------------------------ relay

static void relayWrite(bool on) {
  // on == ACTIVE_HIGH -> HIGH, otherwise LOW. (on, active high) -> HIGH; (off, active low) -> HIGH; the other two -> LOW.
  const uint8_t level = (on == (RELAY_ACTIVE_HIGH != 0)) ? HIGH : LOW;
  digitalWrite(RELAY_PIN, level);
}

static void applyRelay(uint32_t now) {
  const bool want = logic.relayOn();
  if (want != relayState) {
    relayWrite(want);
    relayState = want;
    lastReassertMs = now;
    Serial.println(want ? F("relay ON") : F("relay OFF"));
    if (!want) {
      switch (logic.lastEndReason()) {
        case pump::PumpLogic::END_TIMER: Serial.println(F("  reason: commanded time is over")); break;
        case pump::PumpLogic::END_SERVER_OFF: Serial.println(F("  reason: server sent off")); break;
        case pump::PumpLogic::END_FAILSAFE: Serial.println(F("  reason: server silent for more than 15 s")); break;
        case pump::PumpLogic::END_CAP: Serial.println(F("  reason: 10 minute hard limit")); break;
        default: break;
      }
    }
  } else if (now - lastReassertMs >= RELAY_REASSERT_MS) {
    relayWrite(relayState);
    lastReassertMs = now;
  }
}

// The command id is written to flash BEFORE the relay is switched on, so a reboot in the middle of a
// run can never start the same command twice.
static void persistStartedId() {
  char id[pump::ID_LEN];
  if (!logic.takeStartedIdToPersist(id, sizeof id)) return;
  if (!prefs.begin("pump", false)) {
    Serial.println(F("warning: flash not available, reboot protection is off"));
    return;
  }
  if (prefs.putString("startedId", id) == 0) Serial.println(F("warning: could not save the command id"));
  prefs.end();
}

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

// One GET of the current command. true only for HTTP 200 with a body we fully understand.
static bool fetchCommand(pump::Command* out, uint32_t* requestStartMs) {
  *requestStartMs = millis();
  WiFiClient client;
  HTTPClient http;
  const String url = String(SERVER_BASE_URL) + "/api/device/pump-command";
  if (!http.begin(client, url)) return false;
  http.setConnectTimeout(HTTP_TIMEOUT_MS);
  http.setTimeout(HTTP_TIMEOUT_MS);
  http.addHeader("X-Device-Token", DEVICE_TOKEN);
  const int status = http.GET();
  bool ok = false;
  if (status == 200) {
    const String body = http.getString();
    ok = pump::parseCommand(body.c_str(), out);
    if (!ok) Serial.println(F("poll: unexpected answer from the server"));
  } else if (status == 401) {
    Serial.println(F("poll: the server rejected the device token (401). Check secrets.h."));
  } else if (status == 409) {
    Serial.println(F("poll: this device is not of type relay_esp32 (409). Register it with device_type=relay_esp32."));
  } else {
    Serial.print(F("poll failed, status "));
    Serial.println(status);
  }
  http.end();
  return ok;
}

static bool postAck() {
  const pump::PumpLogic::Ack& ack = logic.pendingAck();
  char body[160];
  if (pump::buildAckJson(body, sizeof body, ack.id, ack.failed, ack.detail) < 0) return false;
  WiFiClient client;
  HTTPClient http;
  const String url = String(SERVER_BASE_URL) + "/api/device/pump-command/ack";
  if (!http.begin(client, url)) return false;
  http.setConnectTimeout(HTTP_TIMEOUT_MS);
  http.setTimeout(HTTP_TIMEOUT_MS);
  http.addHeader("X-Device-Token", DEVICE_TOKEN);
  http.addHeader("Content-Type", "application/json");
  const int status = http.POST(String(body));
  http.end();
  return status == 200;
}

static void pollOnce() {
  pump::Command command;
  uint32_t requestStart = 0;
  if (!fetchCommand(&command, &requestStart)) return;  // no news is not good news: tick() will run the failsafe
  const bool wasOn = logic.relayOn();
  logic.onPollOk(millis(), requestStart, command);
  if (logic.relayOn() && !wasOn) {
    Serial.print(F("command "));
    char shortId[9];
    strncpy(shortId, command.id, 8);
    shortId[8] = 0;
    Serial.print(shortId);
    Serial.print(F(": run for at most "));
    Serial.print((unsigned)command.remainingSec);
    Serial.println(F(" s"));
  }
  persistStartedId();                 // flash first ...
  applyRelay(millis());               // ... then the pin
  if (logic.hasPendingAck()) {
    if (postAck()) logic.ackSent();   // otherwise the next poll reports acked=false and we try again
  }
}

// ------------------------------------------------------------------ status LED

static void updateLed(uint32_t now) {
  const bool on = logic.linkOk(now) ? true : ((now / LED_BLINK_MS) % 2) == 0;
  digitalWrite(STATUS_LED_PIN, on ? HIGH : LOW);
}

// ------------------------------------------------------------------ Arduino entry points

void setup() {
  // Very first thing: make sure the pump cannot run.
  pinMode(RELAY_PIN, OUTPUT);
  relayWrite(false);
  pinMode(STATUS_LED_PIN, OUTPUT);
  digitalWrite(STATUS_LED_PIN, LOW);

  Serial.begin(115200);
  delay(200);
  Serial.println();
  Serial.println(F("Smart Irrigation pump node - relay is OFF"));

  if (prefs.begin("pump", true)) {
    const String lastId = prefs.getString("startedId", "");
    prefs.end();
    logic.restoreStartedId(lastId.c_str());
  }

  WiFi.mode(WIFI_STA);
  WiFi.persistent(false);       // do not write the Wi-Fi password to flash
  WiFi.setAutoReconnect(true);
  WiFi.setSleep(false);         // lower latency for the 3 s polling
  lastPollMs = millis() - pump::POLL_INTERVAL_MS;  // poll as soon as Wi-Fi is up
}

void loop() {
  const uint32_t now = millis();

  if (strcmp(DEVICE_TOKEN, PLACEHOLDER_TOKEN) == 0) {  // secrets.h was not filled in: stay safe and say why
    relayWrite(false);
    digitalWrite(STATUS_LED_PIN, ((now / 100) % 2) == 0 ? HIGH : LOW);
    static uint32_t lastNag = 0;
    if (now - lastNag > 5000) {
      lastNag = now;
      Serial.println(F("Edit secrets.h (device token, Wi-Fi, server address) and upload again."));
    }
    delay(10);
    return;
  }

  maintainWifi(now);

  if (now - lastPollMs >= pump::POLL_INTERVAL_MS) {
    lastPollMs = now;
    if (WiFi.status() == WL_CONNECTED) pollOnce();
  }

  logic.tick(millis());   // failsafe, commanded time and the 10 minute cap
  applyRelay(millis());
  updateLed(millis());
  delay(10);
}
