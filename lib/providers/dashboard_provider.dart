import 'dart:async';

import 'package:flutter/foundation.dart';

import '../app/env_config.dart';
import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/alert.dart';
import '../models/irrigation_status.dart';
import '../models/sensor_reading.dart';
import '../models/weather_info.dart';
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
  AppException? _error;
  bool _loading = false;
  bool _refreshing = false;
  final Set<PumpType> _pendingPumps = {};
  bool _modePending = false;
  Timer? _timer;
  int _tick = 0;
  final Set<String> _notifiedAlertIds = {};
  bool _alertsPrimed = false;
  bool _disposed = false;

  /// Fires when a connection error first appears so the shell can show a snackbar once.
  final ValueNotifier<AppException?> errorEvents = ValueNotifier(null);

  IrrigationStatus? get status => _status;
  SensorReading? get reading => _reading;
  WeatherInfo? get weather => _weather;
  List<Alert> get alerts => _alerts;
  List<Alert> get activeAlerts => _alerts.where((a) => a.active).toList();
  AppException? get error => _error;
  bool get loading => _loading;
  bool get modePending => _modePending;
  bool isPumpPending(PumpType pump) => _pendingPumps.contains(pump);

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
    _error = null;
    _notifiedAlertIds.clear();
    _alertsPrimed = false;
    _notify();
    refresh();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh({bool silent = false}) async {
    if (_refreshing) return;
    _refreshing = true;
    if (!silent) {
      _loading = true;
      _notify();
    }
    final api = _locator.api;
    try {
      final includeWeather = _weather == null || _tick % 6 == 0 || !silent;
      _tick++;
      final results = await Future.wait<Result<Object>>([
        api.getStatus(),
        api.getLatestReading(),
        api.getAlerts(),
        if (includeWeather) api.getWeather(),
      ]);
      if (_disposed || !identical(api, _locator.api)) return;

      AppException? firstError;
      final statusResult = results[0] as Result<IrrigationStatus>;
      switch (statusResult) {
        case Success(:final value):
          _status = value;
        case Failure(:final error):
          firstError = error;
      }
      final readingResult = results[1] as Result<SensorReading>;
      if (readingResult case Success(:final value)) _reading = value;
      final alertsResult = results[2] as Result<List<Alert>>;
      if (alertsResult case Success(:final value)) _handleAlerts(value);
      if (includeWeather) {
        final weatherResult = results[3] as Result<WeatherInfo>;
        if (weatherResult case Success(:final value)) _weather = value;
      }

      final hadError = _error != null;
      _error = firstError;
      if (firstError != null && !hadError) errorEvents.value = firstError;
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
        _locator.notifications.showAlert(alert);
      }
    }
    _alertsPrimed = true;
  }

  Future<Result<CommandResult>> setAutoMode(bool auto) async {
    _modePending = true;
    _notify();
    final result = await _locator.api.setAutoMode(auto);
    _modePending = false;
    _apply(result);
    return result;
  }

  Future<Result<CommandResult>> setPump(PumpType pump, bool on) async {
    _pendingPumps.add(pump);
    _notify();
    final result = await _locator.api.setPump(pump, on);
    _pendingPumps.remove(pump);
    _apply(result);
    return result;
  }

  Future<Result<CommandResult>> stopAll() async {
    final result = await _locator.api.stopAllPumps();
    _apply(result);
    return result;
  }

  Future<Result<CommandResult>> acknowledgeAlert(String id) async {
    final result = await _locator.api.acknowledgeAlert(id);
    if (result.isSuccess) {
      final alerts = await _locator.api.getAlerts();
      if (alerts case Success(:final value)) _alerts = value;
    }
    _apply(result);
    return result;
  }

  void _apply(Result<CommandResult> result) {
    if (result case Success(:final value)) {
      _status = value.status;
      _error = null;
    }
    _notify();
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
