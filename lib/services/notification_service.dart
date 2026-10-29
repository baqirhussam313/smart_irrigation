import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../models/alert.dart';

/// What a notification says and where it is grouped: always under the zone it belongs to.
class ZoneNotification {
  const ZoneNotification({required this.alert, required this.zoneName, required this.title, required this.groupKey});

  /// Builds the notification of [alert] for the zone [zoneId] named [zoneName] (null id: a general alert).
  factory ZoneNotification.of(Alert alert, {required int? zoneId, required String zoneName}) => ZoneNotification(
        alert: alert,
        zoneName: zoneName,
        title: '$zoneName — ${alert.type.labelAr}',
        groupKey: zoneId == null ? 'zone_general' : 'zone_$zoneId',
      );

  final Alert alert;
  final String zoneName;
  final String title;
  final String groupKey;
}

/// Local notifications for anomaly alerts (gated by the Settings toggle and by each zone's own switch).
abstract interface class NotificationService {
  Future<void> init();

  /// Asks the OS for permission (POST_NOTIFICATIONS on Android 13+).
  Future<bool> requestPermission();

  Future<void> showAlert(ZoneNotification notification);
}

class LocalNotificationService implements NotificationService {
  final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  static const _channelId = 'irrigation_alerts';
  static const _channelName = 'تنبيهات نظام الري';
  static const _channelDescription = 'تنبيهات التسرب وأعطال المضخات وانقطاع الحساسات';

  bool get _supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  @override
  Future<void> init() async {
    if (!_supported || _ready) return;
    const settings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
      macOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    );
    try {
      await _plugin.initialize(settings: settings);
      _ready = true;
    } catch (e) {
      debugPrint('notifications init failed: ${e.runtimeType}');
    }
  }

  @override
  Future<bool> requestPermission() async {
    if (!_supported) return false;
    await init();
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        final android =
            _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
        return await android?.requestNotificationsPermission() ?? false;
      }
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final ios = _plugin.resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>();
        return await ios?.requestPermissions(alert: true, badge: true, sound: true) ?? false;
      }
      final mac = _plugin.resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>();
      return await mac?.requestPermissions(alert: true, badge: true, sound: true) ?? false;
    } catch (e) {
      debugPrint('notification permission failed: ${e.runtimeType}');
      return false;
    }
  }

  @override
  Future<void> showAlert(ZoneNotification notification) async {
    if (!_ready) return;
    final alert = notification.alert;
    final critical = alert.severity == AlertSeverity.critical;
    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        _channelId,
        _channelName,
        channelDescription: _channelDescription,
        importance: critical ? Importance.max : Importance.high,
        priority: critical ? Priority.max : Priority.high,
        groupKey: notification.groupKey,
        styleInformation: BigTextStyleInformation(alert.message),
      ),
      iOS: DarwinNotificationDetails(threadIdentifier: notification.groupKey),
      macOS: DarwinNotificationDetails(threadIdentifier: notification.groupKey),
    );
    try {
      await _plugin.show(
        id: alert.id.hashCode & 0x7fffffff,
        title: notification.title,
        body: alert.message,
        notificationDetails: details,
      );
    } catch (e) {
      debugPrint('notification show failed: ${e.runtimeType}');
    }
  }
}

/// Used in tests and on platforms without notification support.
class NoopNotificationService implements NotificationService {
  final List<ZoneNotification> shown = [];

  @override
  Future<void> init() async {}

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> showAlert(ZoneNotification notification) async => shown.add(notification);
}
