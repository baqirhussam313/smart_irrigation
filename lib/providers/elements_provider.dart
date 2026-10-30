import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/geo.dart';
import '../core/result.dart';
import '../models/irrigation_elements.dart';
import '../services/service_locator.dart';

/// What a tap on the map does while the irrigation elements are being edited.
enum ElementTool { none, sprinkler, dripLine }

/// State of the sprinklers and drip lines on the real map, and of the advisory plan computed from them. Estimates
/// only: nothing here sends a pump command, and the plan never changes a limit, a run time or an AI decision.
class ElementsProvider extends ChangeNotifier {
  ElementsProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  Map<int, IrrigationPlan> _plans = const {};
  AppException? _error;
  bool _loading = false;
  bool _disposed = false;

  int? _zoneId;
  ElementTool _tool = ElementTool.none;
  final List<GeoPoint> _draftLine = [];
  int? _selectedId;
  bool _showGaps = true;

  Map<int, IrrigationPlan> get plans => _plans;
  AppException? get error => _error;
  bool get loading => _loading;
  int? get zoneId => _zoneId;
  ElementTool get tool => _tool;
  List<GeoPoint> get draftLine => List.unmodifiable(_draftLine);
  int? get selectedId => _selectedId;
  bool get showGaps => _showGaps;

  IrrigationPlan? planOf(int zoneId) => _plans[zoneId];

  IrrigationElement? elementById(int id) {
    for (final plan in _plans.values) {
      for (final e in plan.elements) {
        if (e.id == id) return e;
      }
    }
    return null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _plans = const {};
    _error = null;
    _reset();
    _notify();
  }

  void _reset() {
    _tool = ElementTool.none;
    _draftLine.clear();
    _selectedId = null;
  }

  Future<void> load() async {
    if (_loading) return;
    _loading = true;
    _notify();
    final api = _locator.api;
    final result = await api.getIrrigationPlans();
    if (_disposed || !identical(api, _locator.api)) return;
    switch (result) {
      case Success(:final value):
        _plans = {for (final p in value) p.zoneId: p};
        _error = null;
      case Failure(:final error):
        _error = error;
    }
    _loading = false;
    _notify();
  }

  // ---------------------------------------------------------------- what is being edited

  void selectZone(int? id) {
    _zoneId = id;
    _draftLine.clear();
    _selectedId = null;
    _notify();
  }

  void setTool(ElementTool tool) {
    _tool = _tool == tool ? ElementTool.none : tool;
    _draftLine.clear();
    _notify();
  }

  void select(int? id) {
    _selectedId = _selectedId == id ? null : id;
    _notify();
  }

  void setShowGaps(bool value) {
    _showGaps = value;
    _notify();
  }

  void addDraftPoint(GeoPoint point) {
    if (_draftLine.length >= ElementLimits.linePoints.$2) return;
    _draftLine.add(point);
    _notify();
  }

  void undoDraftPoint() {
    if (_draftLine.isEmpty) return;
    _draftLine.removeLast();
    _notify();
  }

  void clearDraft() {
    _draftLine.clear();
    _notify();
  }

  /// Leaves the editing: the tool, the half-drawn line and the selection are forgotten.
  void finishEditing() {
    _reset();
    _notify();
  }

  // ---------------------------------------------------------------- changes (each one reloads the plan)

  Future<Result<IrrigationElement>> add(int zoneId, ElementDraft draft) async {
    final result = await _locator.api.createElement(zoneId, draft);
    if (result.isSuccess) {
      _draftLine.clear();
      _tool = ElementTool.none;
      await load();
    }
    return result;
  }

  Future<Result<IrrigationElement>> change(int elementId, ElementDraft changes) async {
    final result = await _locator.api.updateElement(elementId, changes);
    if (result.isSuccess) await load();
    return result;
  }

  Future<Result<bool>> remove(int elementId) async {
    final result = await _locator.api.deleteElement(elementId);
    if (result.isSuccess) {
      if (_selectedId == elementId) _selectedId = null;
      await load();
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
