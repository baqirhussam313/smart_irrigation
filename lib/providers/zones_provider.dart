import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/irrigation_advice.dart';
import '../models/weekly_stats.dart';
import '../models/zone.dart';
import '../services/service_locator.dart';

/// Zones with their per-zone summary, plus create, edit and delete.
class ZonesProvider extends ChangeNotifier {
  ZonesProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  List<Zone> _zones = const [];
  Map<int, ZoneSummary> _summaries = const {};
  bool _loading = false;
  bool _loaded = false;
  AppException? _error;
  final Set<int> _deleting = {};
  bool _disposed = false;

  List<Zone> get zones => _zones;
  bool get loading => _loading;
  bool get loaded => _loaded;
  AppException? get error => _error;
  ZoneSummary? summaryOf(int zoneId) => _summaries[zoneId];
  Zone? zoneById(int? id) {
    for (final z in _zones) {
      if (z.id == id) return z;
    }
    return null;
  }

  /// The zones that use [plantId], for the plants screen.
  List<Zone> zonesUsing(String plantId) => _zones.where((z) => z.plantId == plantId).toList();

  bool isDeleting(int zoneId) => _deleting.contains(zoneId);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _zones = const [];
    _summaries = const {};
    _loaded = false;
    load();
  }

  Future<void> load() async {
    _loading = true;
    _notify();
    final api = _locator.api;
    final zones = await api.getZones();
    final summary = await api.getSummary(StatsRange.weekly);
    if (_disposed || !identical(api, _locator.api)) return;
    switch (zones) {
      case Success(:final value):
        _zones = value;
        _error = null;
        _loaded = true;
      case Failure(:final error):
        _error = error;
    }
    if (summary case Success(:final value)) {
      _summaries = {for (final z in value.zones) z.zoneId: z};
    }
    _loading = false;
    _notify();
  }

  Future<Result<Zone>> create({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    String? plantId,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
    ZoneLocation? location,
    bool notificationsEnabled = true,
  }) async {
    final result = await _locator.api.createZone(
      name: name,
      areaM2: areaM2,
      irrigationType: irrigationType,
      plantId: plantId,
      sensorIds: sensorIds,
      pumpIds: pumpIds,
      location: location,
      notificationsEnabled: notificationsEnabled,
    );
    if (result.isSuccess) await load();
    return result;
  }

  Future<Result<Zone>> update(
    int zoneId, {
    String? name,
    double? areaM2,
    IrrigationType? irrigationType,
    String? plantId,
    List<int>? sensorIds,
    List<int>? pumpIds,
    ZoneLocation? location,
    bool clearLocation = false,
    bool? notificationsEnabled,
  }) async {
    final result = await _locator.api.updateZone(
      zoneId,
      name: name,
      areaM2: areaM2,
      irrigationType: irrigationType,
      plantId: plantId,
      sensorIds: sensorIds,
      pumpIds: pumpIds,
      location: location,
      clearLocation: clearLocation,
      notificationsEnabled: notificationsEnabled,
    );
    if (result.isSuccess) await load();
    return result;
  }

  /// Switches the notifications of one zone only.
  Future<Result<Zone>> setNotifications(int zoneId, bool enabled) => update(zoneId, notificationsEnabled: enabled);

  Future<Result<String>> delete(int zoneId) async {
    _deleting.add(zoneId);
    _notify();
    final result = await _locator.api.deleteZone(zoneId);
    _deleting.remove(zoneId);
    if (result.isSuccess) {
      await load();
    } else {
      _notify();
    }
    return result;
  }

  @override
  void dispose() {
    _disposed = true;
    _locator.removeListener(_onApiChanged);
    super.dispose();
  }
}
