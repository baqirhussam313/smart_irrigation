import 'package:flutter/foundation.dart';

import '../app/env_config.dart';
import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/irrigation_status.dart';
import '../models/plant.dart';
import '../models/scan_result.dart';
import '../services/service_locator.dart';

/// Plant profiles, the active plant and the leaf disease scanner.
class PlantsProvider extends ChangeNotifier {
  PlantsProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  List<Plant> _plants = const [];
  bool _loading = false;
  AppException? _error;
  String? _activating;
  bool _scanning = false;
  ScanResult? _lastScan;
  Uint8List? _lastImage;
  bool _disposed = false;

  List<Plant> get plants => _plants;
  bool get loading => _loading;
  AppException? get error => _error;
  String? get activating => _activating;
  bool get scanning => _scanning;
  ScanResult? get lastScan => _lastScan;
  Uint8List? get lastImage => _lastImage;

  Plant? get activePlant {
    for (final p in _plants) {
      if (p.active) return p;
    }
    return null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _plants = const [];
    _lastScan = null;
    _lastImage = null;
    load();
  }

  Future<void> load() async {
    _loading = true;
    _notify();
    final result = await _locator.api.getPlants();
    switch (result) {
      case Success(:final value):
        _plants = value;
        _error = null;
      case Failure(:final error):
        _error = error;
    }
    _loading = false;
    _notify();
  }

  Future<Result<CommandResult>> setActive(String plantId) async {
    _activating = plantId;
    _notify();
    final result = await _locator.api.setActivePlant(plantId);
    if (result case Success(:final value)) {
      _plants = [for (final p in _plants) p.copyWith(active: p.id == value.status.activePlantId)];
    }
    _activating = null;
    _notify();
    return result;
  }

  /// Detects JPEG/PNG from magic bytes; returns null for anything else.
  static String? detectImageType(Uint8List bytes) {
    if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    const png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    if (bytes.length >= png.length) {
      var match = true;
      for (var i = 0; i < png.length; i++) {
        if (bytes[i] != png[i]) {
          match = false;
          break;
        }
      }
      if (match) return 'image/png';
    }
    return null;
  }

  Future<Result<ScanResult>> scan(Uint8List bytes) async {
    if (bytes.length > EnvConfig.maxUploadBytes) {
      return Result.failure(const AppException(AppErrorType.validation, 'حجم الصورة أكبر من 5 ميغابايت.'));
    }
    final type = detectImageType(bytes);
    if (type == null) {
      return Result.failure(const AppException(AppErrorType.validation, 'يُسمح فقط بصور JPEG أو PNG.'));
    }
    _scanning = true;
    _lastImage = bytes;
    _lastScan = null;
    _notify();
    final result = await _locator.api.scanLeaf(
      bytes,
      filename: type == 'image/png' ? 'leaf.png' : 'leaf.jpg',
      contentType: type,
      plantId: activePlant?.id,
    );
    if (result case Success(:final value)) _lastScan = value;
    _scanning = false;
    _notify();
    return result;
  }

  @override
  void dispose() {
    _disposed = true;
    _locator.removeListener(_onApiChanged);
    super.dispose();
  }
}
