import '../core/json.dart';

enum AlertType {
  pipeLeak('pipe_leak', 'تسرب في الأنابيب'),
  pumpFailure('pump_failure', 'عطل في المضخة'),
  sensorOffline('sensor_offline', 'الحساس غير متصل'),
  lowBattery('low_battery', 'بطارية منخفضة'),
  sensorOutOfRange('sensor_out_of_range', 'قراءة خارج المدى'),
  deviceOffline('device_offline', 'جهاز غير متصل'),
  sensorSilent('sensor_silent', 'حساس لا يرسل قراءات'),
  lowBatteryVoltage('low_battery_voltage', 'جهد البطارية منخفض'),
  unknown('unknown', 'تنبيه');

  const AlertType(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;

  static AlertType fromApi(String value) =>
      AlertType.values.firstWhere((t) => t.apiName == value, orElse: () => AlertType.unknown);
}

enum AlertSeverity {
  info,
  warning,
  critical;

  static AlertSeverity fromApi(String value) =>
      AlertSeverity.values.firstWhere((s) => s.name == value, orElse: () => AlertSeverity.warning);
}

/// Anomaly alert produced by the backend rules.
class Alert {
  const Alert({
    required this.id,
    required this.type,
    required this.severity,
    required this.message,
    required this.createdAt,
    required this.updatedAt,
    required this.active,
    required this.acknowledged,
    this.resolvedAt,
    this.zoneId,
  });

  final String id;
  final AlertType type;
  final AlertSeverity severity;
  final String message;
  final DateTime createdAt;
  final DateTime updatedAt;
  final bool active;
  final bool acknowledged;
  final DateTime? resolvedAt;
  final int? zoneId;

  factory Alert.fromJson(Map<String, dynamic> json) => Alert(
        id: asString(json['id']),
        type: AlertType.fromApi(asString(json['type'])),
        severity: AlertSeverity.fromApi(asString(json['severity'])),
        message: asString(json['message_ar']),
        createdAt: asDateOrNull(json['created_at']) ?? DateTime.now(),
        updatedAt: asDateOrNull(json['updated_at']) ?? DateTime.now(),
        active: asBool(json['active']),
        acknowledged: asBool(json['acknowledged']),
        resolvedAt: asDateOrNull(json['resolved_at']),
        zoneId: asIntOrNull(json['zone_id']),
      );
}
