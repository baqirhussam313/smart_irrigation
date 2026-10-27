import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/weekly_stats.dart';
import '../models/zone.dart';
import '../services/service_locator.dart';

/// Zones with their per-zone summary, plus create/delete and "add plant" actions.
class ZonesProvider extends ChangeNotifier {
  ZonesProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  List<Zone> _zones = const [];
  Map<int, ZoneSummary> _summaries = const {};
  List<HardwareItem> _hardware = const [];
  bool _loading = false;
  bool _loaded = false;
  AppException? _error;
  final Set<int> _deleting = {};
  bool _disposed = false;

  List<Zone> get zones => _zones;
  bool get loading => _loading;
  bool get loaded => _loaded;
  AppException? get error => _error;
  List<HardwareItem> get freeHardware => _hardware.where((h) => h.free).toList();
  ZoneSummary? summaryOf(int zoneId) => _summaries[zoneId];
  Zone? zoneById(int? id) {
    for (final z in _zones) {
      if (z.id == id) return z;
    }
    return null;
  }

  bool isDeleting(int zoneId) => _deleting.contains(zoneId);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _zones = const [];
    _summaries = const {};
    _hardware = const [];
    _loaded = false;
    load();
  }

  Future<void> load() async {
    _loading = true;
    _notify();
    final api = _locator.api;
    final zones = await api.getZones();
    final summary = await api.getSummary(StatsRange.weekly);
    final hardware = await api.getHardware();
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
    if (hardware case Success(:final value)) _hardware = value;
    _loading = false;
    _notify();
  }

  Future<Result<Zone>> create({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
  }) async {
    final result = await _locator.api.createZone(
      name: name,
      areaM2: areaM2,
      irrigationType: irrigationType,
      sensorIds: sensorIds,
      pumpIds: pumpIds,
    );
    if (result.isSuccess) await load();
    return result;
  }

  Future<Result<Zone>> addPlant(int zoneId, NewPlant plant, {required double areaM2}) async {
    final result = await _locator.api.addPlantToZone(zoneId, plant, areaM2: areaM2);
    if (result.isSuccess) await load();
    return result;
  }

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
