import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/moisture_heatmap.dart';
import '../services/service_locator.dart';

/// State of the moisture heat map layer on the real map. Display only: it never reaches a pump or a decision, and
/// nothing interpolated is kept anywhere but here in memory.
class HeatmapProvider extends ChangeNotifier {
  HeatmapProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  bool _enabled = false;
  bool _loading = false;
  bool _disposed = false;
  Map<int, MoistureHeatmap> _maps = const {};
  Map<int, AppException> _errors = const {};

  bool get enabled => _enabled;
  bool get loading => _loading;
  MoistureHeatmap? mapOf(int zoneId) => _maps[zoneId];
  AppException? errorOf(int zoneId) => _errors[zoneId];

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _maps = const {};
    _errors = const {};
    _notify();
  }

  void setEnabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    if (!value) {
      _maps = const {};
      _errors = const {};
    }
    _notify();
  }

  /// Fetches the heat map of every given zone (each is computed on the server on request, nothing is stored).
  Future<void> refresh(Iterable<int> zoneIds) async {
    if (!_enabled || _loading) return;
    _loading = true;
    final api = _locator.api;
    final maps = <int, MoistureHeatmap>{};
    final errors = <int, AppException>{};
    for (final id in zoneIds.toList()) {
      switch (await api.getMoistureHeatmap(id)) {
        case Success(:final value):
          maps[id] = value;
        case Failure(:final error):
          errors[id] = error;
      }
    }
    _loading = false;
    if (_disposed || !identical(api, _locator.api) || !_enabled) return;
    _maps = maps;
    _errors = errors;
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _locator.removeListener(_onApiChanged);
    super.dispose();
  }
}
