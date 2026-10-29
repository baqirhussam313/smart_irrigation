import '../core/json.dart';
import 'irrigation_status.dart';

/// What a sensor measures.
enum SensorKind {
  moisture('moisture', 'رطوبة التربة'),
  npk('npk', 'العناصر NPK'),
  temperature('temperature', 'حرارة التربة'),
  waterLevel('water_level', 'مستوى الماء');

  const SensorKind(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;

  static SensorKind fromApi(String value) =>
      SensorKind.values.firstWhere((k) => k.apiName == value, orElse: () => SensorKind.moisture);
}

/// A device (one microcontroller). It waits until its hardware pairs; its token never reaches the app.
class DeviceInfo {
  const DeviceInfo({
    required this.id,
    required this.name,
    required this.simulated,
    required this.online,
    required this.paired,
    required this.sensorIds,
    required this.pumpIds,
  });

  final String id;
  final String name;
  final bool simulated;
  final bool online;

  /// False while the device waits for its hardware to present the pairing code.
  final bool paired;
  final List<int> sensorIds;
  final List<int> pumpIds;

  factory DeviceInfo.fromJson(Map<String, dynamic> json) => DeviceInfo(
        id: asString(json['device_id']),
        name: asString(json['name']),
        simulated: asBool(json['simulated']),
        online: asBool(json['online']),
        paired: asBool(json['paired'], true),
        sensorIds: [for (final e in asList(json['sensor_ids'])) asInt(e)],
        pumpIds: [for (final e in asList(json['pump_ids'])) asInt(e)],
      );
}

/// A single-use six-digit code that pairs the device with the server. Shown once, valid [expiresInSeconds].
class PairingCode {
  const PairingCode({required this.device, required this.code, required this.expiresInSeconds});

  final DeviceInfo device;
  final String code;
  final int expiresInSeconds;

  factory PairingCode.fromJson(Map<String, dynamic> json) => PairingCode(
        device: DeviceInfo.fromJson(json),
        code: asString(json['code']),
        expiresInSeconds: asInt(json['expires_in_seconds'], 600),
      );
}

class SensorInfo {
  const SensorInfo({
    required this.id,
    required this.deviceId,
    required this.zoneId,
    required this.name,
    required this.kind,
  });

  final int id;
  final String deviceId;
  final int? zoneId;
  final String name;
  final SensorKind kind;

  bool get free => zoneId == null;

  factory SensorInfo.fromJson(Map<String, dynamic> json) => SensorInfo(
        id: asInt(json['sensor_id']),
        deviceId: asString(json['device_id']),
        zoneId: asIntOrNull(json['zone_id']),
        name: asString(json['name']),
        kind: SensorKind.fromApi(asString(json['kind'])),
      );
}

class PumpInfo {
  const PumpInfo({
    required this.id,
    required this.deviceId,
    required this.zoneId,
    required this.name,
    required this.kind,
    required this.flowLpm,
  });

  final int id;
  final String deviceId;
  final int? zoneId;
  final String name;
  final PumpType kind;

  /// Measured flow in litres per minute; null means "not measured" (volumes are then estimates).
  final double? flowLpm;

  bool get free => zoneId == null;

  factory PumpInfo.fromJson(Map<String, dynamic> json) => PumpInfo(
        id: asInt(json['pump_id']),
        deviceId: asString(json['device_id']),
        zoneId: asIntOrNull(json['zone_id']),
        name: asString(json['name']),
        kind: asString(json['kind']) == 'fertilizer' ? PumpType.fertilizer : PumpType.water,
        flowLpm: asDoubleOrNull(json['flow_lpm']),
      );
}
