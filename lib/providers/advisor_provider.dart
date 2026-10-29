import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/ai_advice.dart';
import '../services/service_locator.dart';

/// State of the Gemini advisor: plant advice, zone explanations and the add-plant suggestion.
/// It only reads and shows text. Approving a suggestion is an explicit user action on the server.
class AdvisorProvider extends ChangeNotifier {
  AdvisorProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  final Map<String, PlantAdvice> _advice = {};
  final Map<String, AppException> _adviceErrors = {};
  final Set<String> _busyPlants = {};
  final Map<int, AiExplanation> _explanations = {};
  final Map<int, AppException> _explanationErrors = {};
  final Set<int> _busyZones = {};
  bool _disposed = false;

  PlantAdvice? adviceFor(String plantId) => _advice[plantId];
  AppException? adviceError(String plantId) => _adviceErrors[plantId];
  bool plantBusy(String plantId) => _busyPlants.contains(plantId);

  AiExplanation? explanationFor(int zoneId) => _explanations[zoneId];
  AppException? explanationError(int zoneId) => _explanationErrors[zoneId];
  bool zoneBusy(int zoneId) => _busyZones.contains(zoneId);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _advice.clear();
    _adviceErrors.clear();
    _explanations.clear();
    _explanationErrors.clear();
    _notify();
  }

  /// Loads the latest stored advice of a plant (no Gemini call).
  Future<void> loadAdvice(String plantId) async {
    if (_busyPlants.contains(plantId)) return;
    final result = await _locator.api.getPlantAdvice(plantId);
    switch (result) {
      case Success(:final value):
        if (value == null) {
          _advice.remove(plantId);
        } else {
          _advice[plantId] = value;
        }
        _adviceErrors.remove(plantId);
      case Failure(:final error):
        // A template that no zone uses yet is not stored on the server: nothing to show, not an error.
        if (error.type == AppErrorType.notFound) {
          _adviceErrors.remove(plantId);
        } else {
          _adviceErrors[plantId] = error;
        }
    }
    _notify();
  }

  Future<void> generate(String plantId) async {
    _busyPlants.add(plantId);
    _adviceErrors.remove(plantId);
    _notify();
    final result = await _locator.api.generatePlantAdvice(plantId);
    switch (result) {
      case Success(:final value):
        _advice[plantId] = value;
      case Failure(:final error):
        _adviceErrors[plantId] = error;
    }
    _busyPlants.remove(plantId);
    _notify();
  }

  /// Applies the pending suggestion on the server. The caller reloads the plants afterwards.
  Future<Result<AdviceDecision>> approve(String plantId, String adviceId) async {
    _busyPlants.add(plantId);
    _notify();
    final result = await _locator.api.approvePlantAdvice(plantId, adviceId);
    if (result case Success(:final value)) _advice[plantId] = value.advice;
    _busyPlants.remove(plantId);
    _notify();
    return result;
  }

  Future<Result<AdviceDecision>> reject(String plantId, String adviceId) async {
    _busyPlants.add(plantId);
    _notify();
    final result = await _locator.api.rejectPlantAdvice(plantId, adviceId);
    if (result case Success(:final value)) _advice[plantId] = value.advice;
    _busyPlants.remove(plantId);
    _notify();
    return result;
  }

  Future<void> explain(int zoneId) async {
    _busyZones.add(zoneId);
    _explanationErrors.remove(zoneId);
    _notify();
    final result = await _locator.api.getZoneExplanation(zoneId);
    switch (result) {
      case Success(:final value):
        _explanations[zoneId] = value;
      case Failure(:final error):
        _explanationErrors[zoneId] = error;
    }
    _busyZones.remove(zoneId);
    _notify();
  }

  /// Suggestions for the add-plant form. Nothing is stored; the form stays editable.
  Future<Result<PlantAdvice>> suggest(String nameAr) => _locator.api.suggestPlant(nameAr: nameAr);

  @override
  void dispose() {
    _disposed = true;
    _locator.removeListener(_onApiChanged);
    super.dispose();
  }
}
