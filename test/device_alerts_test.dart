import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/models/alert.dart';
import 'package:smart_irrigation/widgets/anomaly_banner.dart';

void main() {
  test('the three device alerts are read with their Arabic names and their own icons', () {
    final cases = {
      'device_offline': ('جهاز غير متصل', Icons.wifi_off_rounded),
      'sensor_silent': ('حساس لا يرسل قراءات', Icons.sensors_off_outlined),
      'low_battery_voltage': ('جهد البطارية منخفض', Icons.battery_alert_rounded),
    };
    cases.forEach((api, expected) {
      final alert = Alert.fromJson({
        'id': 'a1b2c3d4e5f6',
        'type': api,
        'severity': 'warning',
        'message_ar': 'x',
        'created_at': '2026-11-06T10:00:00Z',
        'updated_at': '2026-11-06T10:00:00Z',
        'active': true,
        'acknowledged': false,
        'zone_id': 1,
      });
      expect(alert.type.apiName, api);
      expect(alert.type.labelAr, expected.$1);
      expect(alertIcon(alert.type), expected.$2);
    });
  });
}
