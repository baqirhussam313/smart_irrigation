import '../core/json.dart';

/// Connectivity and housekeeping data of the field microcontroller.
class DeviceStatus {
  const DeviceStatus({
    required this.online,
    required this.rebooting,
    this.deviceId,
    this.lastSeen,
    this.wifiRssi,
    this.battery,
    this.reservoirLevel,
  });

  final String? deviceId;
  final bool online;
  final bool rebooting;
  final DateTime? lastSeen;
  final int? wifiRssi;
  final double? battery;
  final double? reservoirLevel;

  static const offline = DeviceStatus(online: false, rebooting: false);

  factory DeviceStatus.fromJson(Map<String, dynamic> json) => DeviceStatus(
        deviceId: json['device_id'] as String?,
        online: asBool(json['online']),
        rebooting: asBool(json['rebooting']),
        lastSeen: asDateOrNull(json['last_seen']),
        wifiRssi: asIntOrNull(json['wifi_rssi']),
        battery: asDoubleOrNull(json['battery']),
        reservoirLevel: asDoubleOrNull(json['reservoir_level']),
      );

  /// 0–4 signal bars from the Wi-Fi RSSI (dBm), or null when unknown.
  int? get signalBars {
    final rssi = wifiRssi;
    if (rssi == null) return null;
    if (rssi >= -55) return 4;
    if (rssi >= -65) return 3;
    if (rssi >= -75) return 2;
    if (rssi >= -85) return 1;
    return 0;
  }
}
