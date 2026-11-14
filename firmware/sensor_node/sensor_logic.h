// sensor_logic.h - the calculations of the sensor node, with no Arduino dependency (unit-tested on a PC).
#pragma once

#include <cmath>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

namespace sensor {

// Capacitive soil moisture sensor v1.2: the raw ADC value FALLS as the soil gets wetter.
//   dry = reading in air, wet = reading with the probe in water (set per sensor).
// pct = (dry - raw) / (dry - wet) * 100, limited to 0..100.
// Returns NAN when the calibration cannot be right (wet not set, or dry and wet too close together),
// so that a sensor that was never calibrated sends nothing instead of a made-up number.
inline float moisturePercent(float raw, float dry, float wet) {
  if (!(wet > 0.0f) || !(dry - wet >= 50.0f)) return NAN;
  float pct = (dry - raw) / (dry - wet) * 100.0f;
  if (pct < 0.0f) pct = 0.0f;
  if (pct > 100.0f) pct = 100.0f;
  return pct;
}

// Body of POST /api/device/readings. The server requires the four numbers moisture, nitrogen,
// phosphorus and potassium; without an NPK probe the caller passes 0 (see docs/ESP32_CONTRACT.md).
// Returns the length, or -1 when a value is not a finite number or the text does not fit.
inline int buildReadingJson(char* out, size_t cap, int sensorId, float moisture, float nitrogen,
                            float phosphorus, float potassium, int wifiRssi) {
  if (!std::isfinite(moisture) || !std::isfinite(nitrogen) || !std::isfinite(phosphorus) || !std::isfinite(potassium)) return -1;
  if (wifiRssi > 0) wifiRssi = 0;      // the server accepts -120..0
  if (wifiRssi < -120) wifiRssi = -120;
  const int n = snprintf(out, cap,
                         "{\"sensor_id\":%d,\"moisture\":%.1f,\"nitrogen\":%.0f,\"phosphorus\":%.0f,"
                         "\"potassium\":%.0f,\"wifi_rssi\":%d}",
                         sensorId, (double)moisture, (double)nitrogen, (double)phosphorus, (double)potassium, wifiRssi);
  return (n > 0 && (size_t)n < cap) ? n : -1;
}

// ------------------------------------------------------------------ Modbus RTU (optional NPK probe on RS485)

inline uint16_t modbusCrc16(const uint8_t* data, size_t len) {
  uint16_t crc = 0xFFFF;
  for (size_t i = 0; i < len; ++i) {
    crc ^= data[i];
    for (int bit = 0; bit < 8; ++bit) crc = (crc & 1) ? (uint16_t)((crc >> 1) ^ 0xA001) : (uint16_t)(crc >> 1);
  }
  return crc;
}

// "Read holding registers" request (function 0x03), 8 bytes into out.
inline void buildReadRequest(uint8_t slave, uint16_t firstRegister, uint16_t count, uint8_t out[8]) {
  out[0] = slave;
  out[1] = 0x03;
  out[2] = (uint8_t)(firstRegister >> 8);
  out[3] = (uint8_t)(firstRegister & 0xFF);
  out[4] = (uint8_t)(count >> 8);
  out[5] = (uint8_t)(count & 0xFF);
  const uint16_t crc = modbusCrc16(out, 6);
  out[6] = (uint8_t)(crc & 0xFF);  // CRC goes out low byte first
  out[7] = (uint8_t)(crc >> 8);
}

// Checks a response (slave, 0x03, byte count, data, CRC) and copies the register values out.
inline bool parseReadResponse(const uint8_t* buf, size_t len, uint8_t slave, uint16_t count, uint16_t* values) {
  const size_t expected = 5 + (size_t)count * 2;
  if (len != expected || count == 0) return false;
  if (buf[0] != slave || buf[1] != 0x03 || buf[2] != count * 2) return false;
  const uint16_t crc = modbusCrc16(buf, len - 2);
  if (buf[len - 2] != (uint8_t)(crc & 0xFF) || buf[len - 1] != (uint8_t)(crc >> 8)) return false;
  for (uint16_t i = 0; i < count; ++i) values[i] = (uint16_t)((buf[3 + 2 * i] << 8) | buf[4 + 2 * i]);
  return true;
}

}  // namespace sensor
