// pump_logic.h - the safety logic of the pump node, with no Arduino dependency.
//
// pump_node.ino owns the hardware (relay pin, Wi-Fi, HTTP, flash). Everything that decides
// WHEN THE RELAY MAY BE ON lives here, so it can be unit-tested on a PC (firmware/tests).
//
// The rules, in one place:
//   1. The relay starts OFF and only a command from the server can switch it on.
//   2. The relay is switched OFF when the server has been silent for more than FAILSAFE_MS.
//   3. The relay is switched OFF when the commanded time (remaining_sec) is over.
//   4. The relay is switched OFF after MAX_RUN_MS of one continuous run, whatever the server says.
//   5. One command_id switches the relay on at most once, ever (the id is kept in flash). So a
//      board that reboots or loses Wi-Fi in the middle of a run does NOT start the pump again
//      for the same command; it reports "failed" and the server stops the pump instead. This
//      keeps the server's cooldown meaningful even when the board is flaky.
#pragma once

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

namespace pump {

const uint32_t POLL_INTERVAL_MS = 3000;     // ask the server for the current command this often
const uint32_t FAILSAFE_MS = 15000;         // no successful poll for MORE than this -> relay OFF
const uint32_t MAX_RUN_MS = 10UL * 60UL * 1000UL;  // hard limit of one continuous run: 10 minutes
const uint32_t MAX_RUN_SEC = MAX_RUN_MS / 1000UL;
const size_t ID_LEN = 40;                   // command ids are 32 hex characters; 39 + NUL fits

// What the server said in GET /api/device/pump-command.
struct Command {
  char id[ID_LEN];       // empty when the server has no command for this device
  bool on;               // action == "on"
  uint32_t remainingSec; // what is left of an "on" command (0 for "off")
  bool acked;            // the server already holds our acknowledgement of this command
};

// ---------------------------------------------------------------------------------------------
// A tiny reader for the server's compact JSON. The server only sends slugs, hex ids and numbers
// in these fields, never quotes or escapes, so looking up `"key":` is enough and exact. Anything
// unexpected makes parseCommand() return false, and the caller treats that as a failed poll.

inline const char* findValue(const char* json, const char* key) {
  char needle[40];
  const int n = snprintf(needle, sizeof needle, "\"%s\":", key);
  if (n <= 0 || n >= (int)sizeof needle) return NULL;
  const char* p = strstr(json, needle);
  if (p == NULL) return NULL;
  p += n;
  while (*p == ' ') ++p;
  return p;
}

inline bool readUint(const char* json, const char* key, uint32_t* out) {
  const char* p = findValue(json, key);
  if (p == NULL || *p < '0' || *p > '9') return false;
  uint32_t value = 0;
  while (*p >= '0' && *p <= '9') {
    if (value > 100000000UL) return false;  // absurdly large: refuse instead of wrapping around
    value = value * 10 + (uint32_t)(*p - '0');
    ++p;
  }
  *out = value;
  return true;
}

inline bool readBool(const char* json, const char* key, bool* out) {
  const char* p = findValue(json, key);
  if (p == NULL) return false;
  if (strncmp(p, "true", 4) == 0) { *out = true; return true; }
  if (strncmp(p, "false", 5) == 0) { *out = false; return true; }
  return false;
}

// Reads a string value into out (cap bytes). `null` gives an empty string. false when absent or odd.
inline bool readString(const char* json, const char* key, char* out, size_t cap) {
  const char* p = findValue(json, key);
  if (p == NULL || cap == 0) return false;
  if (strncmp(p, "null", 4) == 0) { out[0] = 0; return true; }
  if (*p != '"') return false;
  ++p;
  size_t n = 0;
  while (*p != '"') {
    const char c = *p;
    const bool allowed = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '-';
    if (!allowed || n + 1 >= cap) return false;  // end of text, an escape, or too long
    out[n++] = c;
    ++p;
  }
  out[n] = 0;
  return true;
}

inline bool parseCommand(const char* json, Command* out) {
  if (json == NULL || out == NULL) return false;
  Command c;
  memset(&c, 0, sizeof c);
  char action[8];
  if (!readString(json, "command_id", c.id, sizeof c.id)) return false;
  if (!readString(json, "action", action, sizeof action)) return false;
  if (strcmp(action, "on") == 0) c.on = true;
  else if (strcmp(action, "off") == 0) c.on = false;
  else return false;
  if (!readUint(json, "remaining_sec", &c.remainingSec)) return false;
  if (!readBool(json, "acked", &c.acked)) return false;
  if (!c.on) c.remainingSec = 0;
  *out = c;
  return true;
}

// Body of POST /api/device/pump-command/ack. Returns the length, or -1 when it does not fit.
inline int buildAckJson(char* out, size_t cap, const char* id, bool failed, const char* detail) {
  int n;
  if (failed && detail != NULL && detail[0] != 0) {
    n = snprintf(out, cap, "{\"command_id\":\"%s\",\"state\":\"failed\",\"detail\":\"%s\"}", id, detail);
  } else {
    n = snprintf(out, cap, "{\"command_id\":\"%s\",\"state\":\"%s\"}", id, failed ? "failed" : "applied");
  }
  return (n > 0 && (size_t)n < cap) ? n : -1;
}

// ---------------------------------------------------------------------------------------------

class PumpLogic {
 public:
  enum EndReason : uint8_t { END_NONE, END_TIMER, END_SERVER_OFF, END_FAILSAFE, END_CAP };

  struct Ack {
    bool pending;
    bool failed;
    char id[ID_LEN];
    char detail[24];
  };

  PumpLogic() { reset(); }

  // The id of the last command the relay was ever started for (read from flash at boot).
  void restoreStartedId(const char* id) {
    strncpy(startedId_, id, ID_LEN - 1);
    startedId_[ID_LEN - 1] = 0;
  }

  bool relayOn() const { return relay_; }
  EndReason lastEndReason() const { return endReason_; }

  // True while the last successful poll is recent enough to call the link healthy (LED steady).
  bool linkOk(uint32_t now) const { return haveOk_ && (uint32_t)(now - lastOk_) <= FAILSAFE_MS; }

  // Call after every successful, parsed poll. reqStartMs is millis() taken BEFORE the request was
  // sent: anchoring the end time there means the relay can never outlast the server's own deadline.
  void onPollOk(uint32_t now, uint32_t reqStartMs, const Command& c) {
    lastOk_ = now;
    haveOk_ = true;

    if (c.id[0] == 0) {  // no pump registered for this device yet: nothing to run, nothing to ack
      if (relay_) stop(END_SERVER_OFF);
      return;
    }
    if (!c.on) {
      if (relay_) stop(END_SERVER_OFF);
      if (!c.acked) queueAck(c.id, false, NULL);
      return;
    }

    // The server says ON.
    if (relay_) {
      if (strcmp(runId_, c.id) == 0) {
        const uint32_t end = reqStartMs + clampSec(c.remainingSec) * 1000UL;
        if (c.remainingSec == 0 || (int32_t)(end - endMs_) < 0) endMs_ = end;  // only ever shorten
        if (!c.acked) queueAck(c.id, false, NULL);
      } else {
        stop(END_SERVER_OFF);  // a different "on" while running: cut now, the next poll may start it
      }
      return;
    }
    if (c.remainingSec == 0) return;  // nothing left of it
    if (strcmp(startedId_, c.id) == 0) {
      // This command already ran (and ended by a timer, the failsafe, the cap, or a reboot).
      if (endReason_ == END_TIMER && strcmp(runId_, c.id) == 0) return;  // just finished; the server expires it
      const char* why = endReason_ == END_FAILSAFE ? "failsafe" : endReason_ == END_CAP ? "cap" : "already_used";
      queueAck(c.id, true, why);
      return;
    }
    start(now, reqStartMs, c);
  }

  // Call very often (every loop). Enforces rules 2, 3 and 4.
  void tick(uint32_t now) {
    if (!relay_) return;
    if (!haveOk_ || (uint32_t)(now - lastOk_) > FAILSAFE_MS) { stop(END_FAILSAFE); return; }
    if ((int32_t)(now - endMs_) >= 0) { stop(END_TIMER); return; }
    if ((uint32_t)(now - onSince_) >= MAX_RUN_MS) { stop(END_CAP); return; }
  }

  // The id to write to flash BEFORE the relay is switched on. true exactly once per start.
  bool takeStartedIdToPersist(char* out, size_t cap) {
    if (!persist_) return false;
    persist_ = false;
    strncpy(out, startedId_, cap - 1);
    out[cap - 1] = 0;
    return true;
  }

  bool hasPendingAck() const { return ack_.pending; }
  const Ack& pendingAck() const { return ack_; }
  void ackSent() { ack_.pending = false; }

 private:
  static uint32_t clampSec(uint32_t sec) { return sec > MAX_RUN_SEC ? MAX_RUN_SEC : sec; }

  void reset() {
    relay_ = false;
    haveOk_ = false;
    persist_ = false;
    lastOk_ = onSince_ = endMs_ = 0;
    endReason_ = END_NONE;
    startedId_[0] = runId_[0] = 0;
    ack_.pending = false;
    ack_.failed = false;
    ack_.id[0] = ack_.detail[0] = 0;
  }

  void start(uint32_t now, uint32_t reqStartMs, const Command& c) {
    strncpy(startedId_, c.id, ID_LEN - 1);
    startedId_[ID_LEN - 1] = 0;
    strcpy(runId_, startedId_);
    persist_ = true;
    relay_ = true;
    onSince_ = now;
    endMs_ = reqStartMs + clampSec(c.remainingSec) * 1000UL;
    endReason_ = END_NONE;
    queueAck(c.id, false, NULL);
  }

  void stop(EndReason why) {
    relay_ = false;
    endReason_ = why;
  }

  void queueAck(const char* id, bool failed, const char* detail) {
    ack_.pending = true;
    ack_.failed = failed;
    strncpy(ack_.id, id, ID_LEN - 1);
    ack_.id[ID_LEN - 1] = 0;
    ack_.detail[0] = 0;
    if (detail != NULL) {
      strncpy(ack_.detail, detail, sizeof ack_.detail - 1);
      ack_.detail[sizeof ack_.detail - 1] = 0;
    }
  }

  bool relay_;
  bool haveOk_;
  bool persist_;
  uint32_t lastOk_;
  uint32_t onSince_;
  uint32_t endMs_;
  EndReason endReason_;
  char startedId_[ID_LEN];
  char runId_[ID_LEN];
  Ack ack_;
};

}  // namespace pump
