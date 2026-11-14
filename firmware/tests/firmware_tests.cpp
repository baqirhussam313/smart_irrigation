// Host tests for the hardware-free logic of both nodes (no board needed).
//
//   cd firmware/tests
//   g++ -std=c++11 -Wall -Wextra -I../pump_node -I../sensor_node -o firmware_tests firmware_tests.cpp
//   ./firmware_tests            (Windows: firmware_tests.exe)
//
// The JSON samples below have exactly the shape the real server produces (compact, no spaces);
// backend/tests/test_relay_commands.py pins that wire format from the server side.

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "pump_logic.h"
#include "sensor_logic.h"

static int failures = 0;
static int checks = 0;

#define CHECK(cond)                                                              \
  do {                                                                           \
    ++checks;                                                                    \
    if (!(cond)) {                                                               \
      ++failures;                                                                \
      printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #cond);                     \
    }                                                                            \
  } while (0)

using pump::Command;
using pump::PumpLogic;

static const char* ID_A = "3f2a9c1e7b4d4f0f9a6d2c1b8e7f5a40";
static const char* ID_B = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

static Command cmd(const char* id, bool on, uint32_t remaining, bool acked = false) {
  Command c;
  memset(&c, 0, sizeof c);
  strncpy(c.id, id, sizeof c.id - 1);
  c.on = on;
  c.remainingSec = on ? remaining : 0;
  c.acked = acked;
  return c;
}

// Polls like the real node does (every 3 s) from `from` to `to`, always saying "on" with `grantSec` remaining.
static void keepPolling(PumpLogic& p, uint32_t from, uint32_t to, const char* id, uint32_t grantSec) {
  for (uint32_t t = from; (int32_t)(to - t) >= 0; t += pump::POLL_INTERVAL_MS) {
    p.onPollOk(t, t, cmd(id, true, grantSec, true));
    p.tick(t);
  }
}

// ---------------------------------------------------------------- parsing

static void test_parse_real_server_answers() {
  Command c;
  const char* on =
      "{\"command_id\":\"3f2a9c1e7b4d4f0f9a6d2c1b8e7f5a40\",\"action\":\"on\",\"duration_sec\":540,"
      "\"remaining_sec\":537,\"pump_id\":3,\"acked\":false,\"reason\":null,\"server_time\":\"2026-05-10T06:00:00Z\"}";
  CHECK(pump::parseCommand(on, &c));
  CHECK(strcmp(c.id, ID_A) == 0 && c.on && c.remainingSec == 537 && !c.acked);

  const char* off =
      "{\"command_id\":\"3f2a9c1e7b4d4f0f9a6d2c1b8e7f5a40\",\"action\":\"off\",\"duration_sec\":0,"
      "\"remaining_sec\":0,\"pump_id\":3,\"acked\":true,\"reason\":\"emergency_stop\",\"server_time\":\"2026-05-10T06:00:05Z\"}";
  CHECK(pump::parseCommand(off, &c));
  CHECK(!c.on && c.remainingSec == 0 && c.acked);

  const char* nopump =
      "{\"command_id\":null,\"action\":\"off\",\"duration_sec\":0,\"remaining_sec\":0,\"pump_id\":null,"
      "\"acked\":false,\"reason\":\"no_pump\",\"server_time\":\"2026-05-10T06:00:00Z\"}";
  CHECK(pump::parseCommand(nopump, &c));
  CHECK(c.id[0] == 0 && !c.on);
}

static void test_parse_refuses_anything_odd() {
  Command c;
  CHECK(!pump::parseCommand("", &c));
  CHECK(!pump::parseCommand("not json", &c));
  CHECK(!pump::parseCommand("{\"action\":\"on\",\"remaining_sec\":5,\"acked\":false}", &c));  // no command_id
  CHECK(!pump::parseCommand("{\"command_id\":\"abc\",\"action\":\"maybe\",\"remaining_sec\":5,\"acked\":false}", &c));
  CHECK(!pump::parseCommand("{\"command_id\":\"abc\",\"action\":\"on\",\"remaining_sec\":-5,\"acked\":false}", &c));
  CHECK(!pump::parseCommand("{\"command_id\":\"abc\",\"action\":\"on\",\"remaining_sec\":99999999999,\"acked\":false}", &c));
  CHECK(!pump::parseCommand("{\"command_id\":\"ab\\\"c\",\"action\":\"on\",\"remaining_sec\":5,\"acked\":false}", &c));
  CHECK(!pump::parseCommand("{\"command_id\":\"abc\",\"action\":\"on\",\"remaining_sec\":5,\"acked\":maybe}", &c));
  // an id longer than the buffer is refused, not truncated into a different id
  char longId[80];
  memset(longId, 'a', sizeof longId);
  longId[79] = 0;
  char body[200];
  snprintf(body, sizeof body, "{\"command_id\":\"%s\",\"action\":\"on\",\"remaining_sec\":5,\"acked\":false}", longId);
  CHECK(!pump::parseCommand(body, &c));
  CHECK(!pump::parseCommand(NULL, &c));
}

static void test_ack_json() {
  char out[160];
  CHECK(pump::buildAckJson(out, sizeof out, ID_A, false, NULL) > 0);
  CHECK(strcmp(out, "{\"command_id\":\"3f2a9c1e7b4d4f0f9a6d2c1b8e7f5a40\",\"state\":\"applied\"}") == 0);
  CHECK(pump::buildAckJson(out, sizeof out, ID_A, true, "failsafe") > 0);
  CHECK(strcmp(out, "{\"command_id\":\"3f2a9c1e7b4d4f0f9a6d2c1b8e7f5a40\",\"state\":\"failed\",\"detail\":\"failsafe\"}") == 0);
  char tiny[10];
  CHECK(pump::buildAckJson(tiny, sizeof tiny, ID_A, false, NULL) == -1);
}

// ---------------------------------------------------------------- the relay rules

static void test_starts_off_and_stays_off_without_a_command() {
  PumpLogic p;
  CHECK(!p.relayOn());
  p.tick(0);
  p.tick(1000000);
  CHECK(!p.relayOn());
  CHECK(!p.linkOk(1000));  // never heard from the server
  p.onPollOk(5000, 5000, cmd("", false, 0));  // no pump registered yet
  CHECK(!p.relayOn() && !p.hasPendingAck());
  CHECK(p.linkOk(5000 + pump::FAILSAFE_MS));
  CHECK(!p.linkOk(5000 + pump::FAILSAFE_MS + 1));
}

static void test_an_off_command_is_acknowledged_once_the_server_has_no_ack() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, false, 0, false));
  CHECK(!p.relayOn() && p.hasPendingAck() && !p.pendingAck().failed && strcmp(p.pendingAck().id, ID_A) == 0);
  p.ackSent();
  p.onPollOk(4000, 4000, cmd(ID_A, false, 0, true));  // the server holds our ack now
  CHECK(!p.hasPendingAck());
}

static void test_on_command_switches_on_and_acknowledges() {
  PumpLogic p;
  p.onPollOk(10000, 9990, cmd(ID_A, true, 120));
  CHECK(p.relayOn());
  CHECK(p.hasPendingAck() && !p.pendingAck().failed);
  char saved[pump::ID_LEN];
  CHECK(p.takeStartedIdToPersist(saved, sizeof saved) && strcmp(saved, ID_A) == 0);
  CHECK(!p.takeStartedIdToPersist(saved, sizeof saved));  // once only
}

static void test_the_commanded_time_ends_the_run_and_it_is_not_restarted() {
  PumpLogic p;
  const uint32_t t0 = 10000;
  p.onPollOk(t0, t0, cmd(ID_A, true, 60));
  // keep polling every 3 s with the shrinking remaining time
  uint32_t now = t0;
  for (int i = 1; i <= 19; ++i) {
    now = t0 + 3000u * i;
    p.onPollOk(now, now, cmd(ID_A, true, 60 - 3 * i, true));
    p.tick(now);
    CHECK(p.relayOn());
  }
  p.tick(t0 + 59999);
  CHECK(p.relayOn());
  p.tick(t0 + 60000);
  CHECK(!p.relayOn() && p.lastEndReason() == PumpLogic::END_TIMER);
  // the server may still show it for a moment: the relay must not come back, and no failure is reported
  p.ackSent();
  p.onPollOk(t0 + 60500, t0 + 60500, cmd(ID_A, true, 1, true));
  CHECK(!p.relayOn() && !p.hasPendingAck());
}

static void test_the_end_is_anchored_at_the_request_start_not_at_the_answer() {
  PumpLogic p;
  p.onPollOk(10800, 10000, cmd(ID_A, true, 10));  // the answer took 800 ms
  p.tick(19999);
  CHECK(p.relayOn());
  p.tick(20000);
  CHECK(!p.relayOn());  // 10 s after the REQUEST started, never later than the server's own deadline
}

static void test_a_later_poll_can_only_shorten_the_run() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, true, 100));
  p.onPollOk(4000, 4000, cmd(ID_A, true, 50, true));  // the server cut it to 50 s from now: ends at 54000
  uint32_t t = 4000;
  for (t = 7000; t <= 52000; t += 3000) p.onPollOk(t, t, cmd(ID_A, true, (54000 - t) / 1000, true));
  p.tick(53999);
  CHECK(p.relayOn());
  p.tick(54000);
  CHECK(!p.relayOn());
  PumpLogic q;
  q.onPollOk(1000, 1000, cmd(ID_A, true, 10));
  q.onPollOk(2000, 2000, cmd(ID_A, true, 500, true));  // an answer that would extend it is ignored
  q.tick(10999);
  CHECK(q.relayOn());
  q.tick(11000);
  CHECK(!q.relayOn());
}

static void test_silent_server_switches_off_after_more_than_15_seconds() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, true, 300));
  p.tick(1000 + pump::FAILSAFE_MS);
  CHECK(p.relayOn());  // exactly 15 s is not "more than 15 s"
  p.tick(1000 + pump::FAILSAFE_MS + 1);
  CHECK(!p.relayOn() && p.lastEndReason() == PumpLogic::END_FAILSAFE);
}

static void test_after_a_failsafe_the_same_command_is_not_restarted_and_is_reported() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, true, 300));
  p.ackSent();
  p.tick(20000);
  CHECK(!p.relayOn());
  p.onPollOk(30000, 30000, cmd(ID_A, true, 270, true));  // Wi-Fi is back; the server still shows the run
  CHECK(!p.relayOn());
  CHECK(p.hasPendingAck() && p.pendingAck().failed && strcmp(p.pendingAck().detail, "failsafe") == 0);
  p.ackSent();
  // the server stops the pump (new off command), then a new on command with a new id may run
  p.onPollOk(33000, 33000, cmd(ID_B, false, 0, false));
  CHECK(!p.relayOn());
  p.ackSent();
  p.onPollOk(36000, 36000, cmd("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", true, 120));
  CHECK(p.relayOn());
}

static void test_a_reboot_in_the_middle_of_a_run_does_not_start_the_pump_again() {
  PumpLogic p;  // fresh boot: the id of the last started command comes from flash
  p.restoreStartedId(ID_A);
  p.onPollOk(2000, 2000, cmd(ID_A, true, 400));
  CHECK(!p.relayOn());
  CHECK(p.hasPendingAck() && p.pendingAck().failed && strcmp(p.pendingAck().detail, "already_used") == 0);
}

static void test_the_server_can_stop_a_run_at_any_time() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, true, 300));
  p.ackSent();
  p.onPollOk(4000, 4000, cmd(ID_B, false, 0, false));  // emergency stop: a new off command
  CHECK(!p.relayOn() && p.lastEndReason() == PumpLogic::END_SERVER_OFF);
  CHECK(p.hasPendingAck() && !p.pendingAck().failed && strcmp(p.pendingAck().id, ID_B) == 0);
}

static void test_a_different_on_command_while_running_cuts_the_relay_first() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, true, 300));
  p.onPollOk(4000, 4000, cmd(ID_B, true, 300));
  CHECK(!p.relayOn());  // never switched straight from one run to the next
  p.onPollOk(7000, 7000, cmd(ID_B, true, 297));
  CHECK(p.relayOn());
}

static void test_a_huge_grant_is_limited_to_ten_minutes() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, true, 99999));
  keepPolling(p, 4000, 1000 + pump::MAX_RUN_MS - 3000, ID_A, 99999);  // the link stays healthy the whole time
  CHECK(p.relayOn());
  p.tick(1000 + pump::MAX_RUN_MS - 1);
  CHECK(p.relayOn());
  p.tick(1000 + pump::MAX_RUN_MS);
  CHECK(!p.relayOn());  // ten minutes after it started, however much the server offered
}

static void test_zero_remaining_never_starts() {
  PumpLogic p;
  p.onPollOk(1000, 1000, cmd(ID_A, true, 0));
  CHECK(!p.relayOn());
}

static void test_the_millis_counter_wrapping_around_changes_nothing() {
  PumpLogic p;
  const uint32_t t0 = 0xFFFFFFFFu - 5000u;  // 5 s before millis() wraps
  p.onPollOk(t0, t0, cmd(ID_A, true, 30));  // ends at t0 + 30000, which is after the wrap
  for (uint32_t k = 1; k <= 8; ++k) {
    const uint32_t t = t0 + 3000u * k;      // 3 s .. 24 s, crossing zero on the way
    p.onPollOk(t, t, cmd(ID_A, true, 30 - 3 * k, true));
    p.tick(t);
    CHECK(p.relayOn());
  }
  p.tick(t0 + 29999u);
  CHECK(p.relayOn());
  p.tick(t0 + 30000u);
  CHECK(!p.relayOn());
}

// ---------------------------------------------------------------- sensor node

static bool near(float a, float b) { return fabsf(a - b) < 0.05f; }

static void test_moisture_percent() {
  CHECK(near(sensor::moisturePercent(2645, 2645, 1200), 0.0f));
  CHECK(near(sensor::moisturePercent(1200, 2645, 1200), 100.0f));
  CHECK(near(sensor::moisturePercent(1922.5f, 2645, 1200), 50.0f));
  CHECK(near(sensor::moisturePercent(3000, 2645, 1200), 0.0f));    // drier than air: limited to 0
  CHECK(near(sensor::moisturePercent(900, 2645, 1200), 100.0f));   // wetter than the water mark: limited to 100
  CHECK(std::isnan(sensor::moisturePercent(2000, 2645, 0)));       // never calibrated: nothing to send
  CHECK(std::isnan(sensor::moisturePercent(2000, 2645, 2640)));    // dry and wet too close: not a real calibration
  CHECK(std::isnan(sensor::moisturePercent(2000, 1200, 2645)));    // swapped
}

static void test_reading_json() {
  char out[200];
  CHECK(sensor::buildReadingJson(out, sizeof out, 7, 41.46f, 0, 0, 0, -61) > 0);
  CHECK(strcmp(out, "{\"sensor_id\":7,\"moisture\":41.5,\"nitrogen\":0,\"phosphorus\":0,\"potassium\":0,\"wifi_rssi\":-61}") == 0);
  CHECK(sensor::buildReadingJson(out, sizeof out, 7, 55.0f, 40, 25, 35, 5) > 0);
  CHECK(strstr(out, "\"wifi_rssi\":0}") != NULL);                   // a positive RSSI is clamped into the server's range
  CHECK(sensor::buildReadingJson(out, sizeof out, 7, NAN, 0, 0, 0, -60) == -1);
  CHECK(sensor::buildReadingJson(out, sizeof out, 7, INFINITY, 0, 0, 0, -60) == -1);
  char tiny[20];
  CHECK(sensor::buildReadingJson(tiny, sizeof tiny, 7, 50, 0, 0, 0, -60) == -1);
}

static void test_modbus_crc_and_frames() {
  // CRC values computed independently (a separate Python implementation of CRC-16/MODBUS)
  uint8_t req[8];
  sensor::buildReadRequest(1, 0x001E, 3, req);  // read 3 registers from 0x001E: N, P, K
  const uint8_t expected[8] = {0x01, 0x03, 0x00, 0x1E, 0x00, 0x03, 0x65, 0xCD};
  CHECK(memcmp(req, expected, 8) == 0);
  CHECK(sensor::modbusCrc16(expected, 6) == 0xCD65);
  const uint8_t single[6] = {0x01, 0x03, 0x00, 0x1F, 0x00, 0x01};  // phosphorus alone
  CHECK(sensor::modbusCrc16(single, 6) == 0xCCB5);

  // a valid answer: N=12, P=34, K=56
  uint8_t resp[11] = {0x01, 0x03, 0x06, 0x00, 0x0C, 0x00, 0x22, 0x00, 0x38, 0, 0};
  const uint16_t crc = sensor::modbusCrc16(resp, 9);
  resp[9] = (uint8_t)(crc & 0xFF);
  resp[10] = (uint8_t)(crc >> 8);
  uint16_t values[3] = {0, 0, 0};
  CHECK(sensor::parseReadResponse(resp, 11, 1, 3, values));
  CHECK(values[0] == 12 && values[1] == 34 && values[2] == 56);

  uint8_t bad[11];
  memcpy(bad, resp, 11);
  bad[4] ^= 0x01;  // a flipped data bit
  CHECK(!sensor::parseReadResponse(bad, 11, 1, 3, values));
  CHECK(!sensor::parseReadResponse(resp, 10, 1, 3, values));   // short frame
  CHECK(!sensor::parseReadResponse(resp, 11, 2, 3, values));   // another slave
  uint8_t error[5] = {0x01, 0x83, 0x02, 0, 0};                 // Modbus exception answer
  CHECK(!sensor::parseReadResponse(error, 5, 1, 3, values));
}

int main() {
  test_parse_real_server_answers();
  test_parse_refuses_anything_odd();
  test_ack_json();
  test_starts_off_and_stays_off_without_a_command();
  test_an_off_command_is_acknowledged_once_the_server_has_no_ack();
  test_on_command_switches_on_and_acknowledges();
  test_the_commanded_time_ends_the_run_and_it_is_not_restarted();
  test_the_end_is_anchored_at_the_request_start_not_at_the_answer();
  test_a_later_poll_can_only_shorten_the_run();
  test_silent_server_switches_off_after_more_than_15_seconds();
  test_after_a_failsafe_the_same_command_is_not_restarted_and_is_reported();
  test_a_reboot_in_the_middle_of_a_run_does_not_start_the_pump_again();
  test_the_server_can_stop_a_run_at_any_time();
  test_a_different_on_command_while_running_cuts_the_relay_first();
  test_a_huge_grant_is_limited_to_ten_minutes();
  test_zero_remaining_never_starts();
  test_the_millis_counter_wrapping_around_changes_nothing();
  test_moisture_percent();
  test_reading_json();
  test_modbus_crc_and_frames();
  printf("%d checks, %d failed\n", checks, failures);
  return failures == 0 ? 0 : 1;
}
