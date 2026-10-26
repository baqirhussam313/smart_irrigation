import '../core/json.dart';

/// One reading from the field device (soil moisture, NPK and housekeeping).
class SensorReading {
  const SensorReading({
    required this.deviceId,
    required this.moisture,
    required this.nitrogen,
    required this.phosphorus,
    required this.potassium,
    required this.timestamp,
    this.soilTemperature,
    this.reservoirLevel,
    this.battery,
    this.wifiRssi,
  });

  final String deviceId;
  final double moisture;
  final double nitrogen;
  final double phosphorus;
  final double potassium;
  final double? soilTemperature;
  final double? reservoirLevel;
  final double? battery;
  final int? wifiRssi;
  final DateTime timestamp;

  factory SensorReading.fromJson(Map<String, dynamic> json) => SensorReading(
        deviceId: asString(json['device_id']),
        moisture: asDouble(json['moisture']),
        nitrogen: asDouble(json['nitrogen']),
        phosphorus: asDouble(json['phosphorus']),
        potassium: asDouble(json['potassium']),
        soilTemperature: asDoubleOrNull(json['soil_temperature']),
        reservoirLevel: asDoubleOrNull(json['reservoir_level']),
        battery: asDoubleOrNull(json['battery']),
        wifiRssi: asIntOrNull(json['wifi_rssi']),
        timestamp: asDateOrNull(json['timestamp']) ?? DateTime.now(),
      );
}
