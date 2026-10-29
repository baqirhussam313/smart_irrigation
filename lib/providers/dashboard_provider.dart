import 'dart:async';

import 'package:flutter/foundation.dart';

import '../app/env_config.dart';
import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/alert.dart';
import '../models/irrigation_status.dart';
import '../models/overview.dart';
import '../models/sensor_reading.dart';
import '../models/weather_info.dart';
import '../services/notification_service.dart';
import '../services/service_locator.dart';

enum LinkState { connecting, connected, deviceOffline, unreachable }

/// Live dashboard data with 5 s polling, pump/mode commands and alert notifications.
class DashboardProvider extends ChangeNotifier {
  DashboardProvider(this._locator, {required this._notificationsEnabled}) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;
  final bool Function() _notificationsEnabled;

  IrrigationStatus? _status;
  SensorReading? _reading;
  WeatherInfo? _weather;
  List<Alert> _alerts = const [];
  List<ZoneOverview> _zones = const [];
  double _totalSaved = 0;
  AppException? _error;
  bool _loading = false;
  bool _refreshing = false;
  final Set<String> _pending = {};
  Timer? _timer;
  final Set<String> _notifiedAlertIds = {};
  bool _alertsPrimed = false;
  bool _disposed = false;

  /// Fires when a connection error first appears so the shell can show a snackbar once.
  final ValueNotifier<AppException?> errorEvents = ValueNotifier(null);

  /// The main (first) zone: it feeds the big gauge card at the top of the home page.
  IrrigationStatus? get status => _status;
  SensorReading? get reading => _reading;
  WeatherInfo? get weather => _weather;
  List<Alert> get alerts => _alerts;
  List<Alert> get activeAlerts => _alerts.where((a) => a.active).toList();
  List<ZoneOverview> get zones => _zones;

  /// Water saved by every zone over the last 7 days.
  double get totalWaterSavedLiters => _totalSaved;
  ZoneOverview? zoneOverview(int zoneId) {
    for (final z in _zones) {
      if (z.zone.id == zoneId) return z;
    }
    return null;
  }

  AppException? get error => _error;
  bool get loading => _loading;

  static String _autoKey(int zoneId) => 'auto:$zoneId';
  static String _pumpKey(int zoneId, PumpState pump) => 'pump:$zoneId:${pump.pumpId ?? pump.pump.apiName}';
  bool isAutoPending(int zoneId) => _pending.contains(_autoKey(zoneId));
  bool isPumpPending(int zoneId, PumpState pump) => _pending.contains(_pumpKey(zoneId, pump));

  LinkState get connection {
    if (_error != null && _error!.isConnectivity) return LinkState.unreachable;
    if (_status == null) return _error == null ? LinkState.connecting : LinkState.unreachable;
    return _status!.device.online ? LinkState.connected : LinkState.deviceOffline;
  }

  void startPolling() {
    _timer?.cancel();
    refresh();
    _timer = Timer.periodic(EnvConfig.pollInterval, (_) => refresh(silent: true));
  }

  void stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  void _onApiChanged() {
    _status = null;
    _reading = null;
    _weather = null;
    _alerts = const [];
    _zones = const [];
    _totalSaved = 0;
    _error = null;
    _notifiedAlertIds.clear();
    _alertsPrimed = false;
    _notify();
    refresh();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// One request (`GET /api/overview`) refreshes the whole home page.
  Future<void> refresh({bool silent = false}) async {
    if (_refreshing) return;
    _refreshing = true;
    if (!silent) {
      _loading = true;
      _notify();
    }
    final api = _locator.api;
    try {
      final result = await api.getOverview();
      if (_disposed || !identical(api, _locator.api)) return;
      final hadError = _error != null;
      switch (result) {
        case Success(:final value):
          _status = value.status;
          _reading = value.reading;
          _weather = value.weather;
          _zones = value.zones;
          _totalSaved = value.totalWaterSavedLiters;
          _handleAlerts(value.alerts);
          _error = null;
        case Failure(:final error):
          _error = error;
          if (!hadError) errorEvents.value = error;
      }
    } finally {
      _refreshing = false;
      _loading = false;
      _notify();
    }
  }

  void _handleAlerts(List<Alert> alerts) {
    _alerts = alerts;
    final fresh = alerts.where((a) => a.active && !_notifiedAlertIds.contains(a.id)).toList();
    _notifiedAlertIds.addAll(fresh.map((a) => a.id));
    // The first load only records existing alerts; later ones trigger notifications.
    if (_alertsPrimed && _notificationsEnabled()) {
      for (final alert in fresh) {
        final notification = notificationFor(alert);
        if (notification != null) _locator.notifications.showAlert(notification);
      }
    }
    _alertsPrimed = true;
  }

  /// The notification of [alert], titled with its own zone's name and grouped under that zone.
  /// Null when that zone has notifications switched off or no longer exists: an alert never
  /// notifies under another zone.
  ZoneNotification? notificationFor(Alert alert) {
    final id = alert.zoneId;
    if (id == null) return ZoneNotification.of(alert, zoneId: null, zoneName: 'تنبيه عام');
    final zone = zoneOverview(id)?.zone;
    if (zone == null || !zone.notificationsEnabled) return null;
    return ZoneNotification.of(alert, zoneId: id, zoneName: zone.name);
  }

  Future<Result<CommandResult>> setZoneAuto(int zoneId, bool auto) =>
      _command(_autoKey(zoneId), zoneId, () => _locator.api.setAutoMode(auto, zoneId: zoneId));

  Future<Result<CommandResult>> setZonePump(int zoneId, PumpState pump, bool on) => _command(
        _pumpKey(zoneId, pump),
        zoneId,
        () => _locator.api.setPump(pump.pump, on, zoneId: zoneId, pumpId: pump.pumpId),
      );

  /// Emergency stop of one zone's pumps.
  Future<Result<CommandResult>> stopZone(int zoneId) =>
      _command('stop:$zoneId', zoneId, () => _locator.api.stopAllPumps(zoneId: zoneId));

  /// Global emergency stop: every pump in every zone.
  Future<Result<CommandResult>> stopAll() async {
    final result = await _locator.api.stopAllPumps();
    if (result.isSuccess) refresh(silent: true);
    _notify();
    return result;
  }

  Future<Result<CommandResult>> _command(
    String key,
    int zoneId,
    Future<Result<CommandResult>> Function() send,
  ) async {
    _pending.add(key);
    _notify();
    final result = await send();
    _pending.remove(key);
    if (result case Success(:final value)) {
      _applyZoneStatus(zoneId, value.status);
      _error = null;
      refresh(silent: true);
    }
    _notify();
    return result;
  }

  /// Shows the command's new zone status at once; the next overview confirms it.
  void _applyZoneStatus(int zoneId, IrrigationStatus status) {
    _zones = [
      for (final z in _zones)
        if (z.zone.id == zoneId)
          z.withStatus(status.copyWith(zoneId: zoneId, zoneName: z.zone.name))
        else
          z,
    ];
    if (_zones.isNotEmpty && _zones.first.zone.id == zoneId) _status = _zones.first.status;
  }

  Future<Result<CommandResult>> acknowledgeAlert(String id) async {
    final result = await _locator.api.acknowledgeAlert(id);
    if (result.isSuccess) await refresh(silent: true);
    return result;
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _locator.removeListener(_onApiChanged);
    errorEvents.dispose();
    super.dispose();
  }
}
