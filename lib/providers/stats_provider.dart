import 'package:flutter/foundation.dart';

import '../core/aerial.dart';
import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/irrigation_elements.dart';
import '../models/plant.dart';
import '../models/savings_comparison.dart';
import '../models/weekly_stats.dart';
import '../services/report_map.dart';
import '../services/service_locator.dart';

/// Statistics screen state and the sustainability PDF export.
class StatsProvider extends ChangeNotifier {
  StatsProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  StatsRange _range = StatsRange.daily;
  int? _zoneId; // null: the main (first) zone
  final Map<String, WeeklyStats> _cache = {};
  bool _loading = false;
  bool _exporting = false;
  AppException? _error;
  bool _disposed = false;

  SavingsComparison? _comparison;

  StatsRange get range => _range;
  int? get zoneId => _zoneId;
  WeeklyStats? get stats => _cache[_key];

  /// The weekly "actual vs fixed schedule" of every zone and in total (from /api/summary, the same calculation).
  SavingsComparison? get comparison => _comparison;
  bool get loading => _loading;
  bool get exporting => _exporting;
  AppException? get error => _error;

  String get _key => '${_zoneId ?? 'main'}/${_range.apiName}';

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _cache.clear();
    load();
  }

  Future<void> setRange(StatsRange range) async {
    if (_range == range) return;
    _range = range;
    _notify();
    await load();
  }

  /// Shows the statistics of one zone (null: the main zone).
  Future<void> setZone(int? zoneId) async {
    if (_zoneId == zoneId) return;
    _zoneId = zoneId;
    _notify();
    await load();
  }

  Future<void> load() async {
    _loading = true;
    _notify();
    var key = _key;
    var result = await _locator.api.getStats(_range, zoneId: _zoneId);
    if (result.errorOrNull?.type == AppErrorType.notFound && _zoneId != null) {
      // The selected zone was deleted: fall back to the main zone.
      _zoneId = null;
      key = _key;
      result = await _locator.api.getStats(_range);
    }
    switch (result) {
      case Success(:final value):
        _cache[key] = value;
        _error = null;
      case Failure(:final error):
        _error = error;
    }
    final summary = (await _locator.api.getSummary(StatsRange.weekly)).valueOrNull;
    if (summary != null) _comparison = SavingsComparison.of(summary);
    _loading = false;
    _notify();
  }

  /// What the report's land maps are drawn from: every zone with a boundary, its irrigation plan and, when there are
  /// enough sensors, its moisture estimate. Read-only calls; a failure leaves a clear line in the report instead of
  /// failing it. Nothing from here is ever sent to the AI advisor.
  Future<ReportMapData> _loadMaps(AerialImage? aerial) async {
    final api = _locator.api;
    final field = (await api.getFieldMap()).valueOrNull;
    if (field == null) return const ReportMapData.unavailable();
    final plans = {for (final p in (await api.getIrrigationPlans()).valueOrNull ?? const <IrrigationPlan>[]) p.zoneId: p};
    final zones = <ReportZoneMap>[];
    final without = <String>[];
    for (final zone in field.zones) {
      if (!zone.hasBoundary) {
        without.add(zone.name);
        continue;
      }
      zones.add(ReportZoneMap(
        zone: zone,
        plan: plans[zone.zoneId],
        heat: (await api.getMoistureHeatmap(zone.zoneId)).valueOrNull,
      ));
    }
    return ReportMapData(zones: zones, withoutBoundary: without, aerial: aerial);
  }

  /// Builds the PDF, then shares it (share = true) or opens the print / save-as dialog. [aerial] is the user's own
  /// photo from this device, if they uploaded one: it is drawn under the land map and goes nowhere else.
  Future<Result<String>> exportReport({required bool share, Plant? plant, AerialImage? aerial}) async {
    final data = stats;
    if (data == null) {
      return Result.failure(const AppException(AppErrorType.unknown, 'لا توجد بيانات لتصديرها بعد.'));
    }
    _exporting = true;
    _notify();
    try {
      final reports = _locator.reports;
      // The AI paragraph is optional: when the advisor is off or the server is slow the PDF simply omits it.
      final summary = (await _locator.api.getReportSummary(data.range)).valueOrNull;
      final maps = await _loadMaps(aerial);
      final built = await reports.build(
        stats: data,
        plant: plant,
        mockMode: _locator.settings.mockMode,
        summary: summary,
        maps: maps,
      );
      switch (built) {
        case Failure(:final error):
          return Result.failure(error);
        case Success(:final value):
          final name = reports.fileName(DateTime.now());
          final sent = share ? await reports.share(value, name) : await reports.printOrSave(value, name);
          return sent.map((_) => 'تم إنشاء تقرير الاستدامة ($name).');
      }
    } finally {
      _exporting = false;
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _locator.removeListener(_onApiChanged);
    super.dispose();
  }
}
