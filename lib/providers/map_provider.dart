import 'dart:async';
import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/foundation.dart';

import '../app/env_config.dart';
import '../core/app_exception.dart';
import '../core/map_geometry.dart';
import '../core/result.dart';
import '../models/field_map.dart';
import '../services/map_background_store.dart';
import '../services/service_locator.dart';

/// State of the 2D field map: the live map, the edit-mode draft and the optional background photo.
/// The layout is display-only: nothing here sends a pump command.
class MapProvider extends ChangeNotifier {
  MapProvider(this._locator, {MapBackgroundStore? backgroundStore})
      : _store = backgroundStore ?? createMapBackgroundStore() {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;
  MapBackgroundStore _store;

  FieldMap? _map;
  AppException? _error;
  bool _loading = false;
  bool _refreshing = false;
  bool _disposed = false;
  Timer? _timer;

  bool _editing = false;
  bool _saving = false;
  final Map<int, Rect> _zoneDraft = {};
  final Map<int, Offset> _sensorDraft = {};
  final Map<int, Offset> _pumpDraft = {};

  Uint8List? _background;
  bool _backgroundLoaded = false;
  AppException? _backgroundError;

  FieldMap? get map => _map;
  AppException? get error => _error;
  bool get loading => _loading;
  bool get editing => _editing;
  bool get saving => _saving;
  Uint8List? get background => _background;
  AppException? get backgroundError => _backgroundError;

  /// False when the photo lives in memory only (the web): the screen then says it will not survive a restart.
  bool get backgroundIsTemporary => !_store.persistent;
  bool get hasChanges => _zoneDraft.isNotEmpty || _sensorDraft.isNotEmpty || _pumpDraft.isNotEmpty;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    stopPolling();
    _map = null;
    _error = null;
    _discardDraft();
    _editing = false;
    _notify();
  }

  // ---------------------------------------------------------------- loading and polling

  /// Polls while the map tab is on screen (and the app is in front), like the other screens.
  void startPolling() {
    _timer?.cancel();
    refresh();
    _timer = Timer.periodic(EnvConfig.pollInterval, (_) => refresh(silent: true));
    loadBackground();
  }

  void stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> refresh({bool silent = false}) async {
    if (_refreshing || _saving) return;
    _refreshing = true;
    if (!silent) {
      _loading = true;
      _notify();
    }
    final api = _locator.api;
    try {
      final result = await api.getFieldMap();
      if (_disposed || !identical(api, _locator.api)) return;
      switch (result) {
        case Success(:final value):
          // While editing, the draft is what the user sees; live status still updates underneath it.
          _map = value;
          _error = null;
        case Failure(:final error):
          _error = error;
      }
    } finally {
      _refreshing = false;
      _loading = false;
      _notify();
    }
  }

  // ---------------------------------------------------------------- the rectangle and positions being shown

  /// The zone's rectangle as shown: the draft while editing, else the saved one.
  Rect? rectOf(MapZoneItem zone) => _zoneDraft[zone.zoneId] ?? zone.layout;

  Offset sensorPos(MapZoneItem zone, MapSensorItem sensor) => _sensorDraft[sensor.id] ?? Offset(sensor.x, sensor.y);
  Offset pumpPos(MapZoneItem zone, MapPumpItem pump) => _pumpDraft[pump.id] ?? Offset(pump.x, pump.y);

  Iterable<Rect> _othersThan(int zoneId) {
    final zones = _map?.zones ?? const [];
    return [
      for (final z in zones)
        if (z.zoneId != zoneId && rectOf(z) != null) rectOf(z)!,
    ];
  }

  // ---------------------------------------------------------------- edit mode

  void beginEdit() {
    if (_editing || (_map?.zones.isEmpty ?? true)) return;
    _discardDraft();
    _editing = true;
    _notify();
  }

  void cancelEdit() {
    _discardDraft();
    _editing = false;
    _notify();
  }

  void _discardDraft() {
    _zoneDraft.clear();
    _sensorDraft.clear();
    _pumpDraft.clear();
  }

  /// Drag: [topLeft] is where the zone's top-left corner should go (map fractions).
  void moveZone(int zoneId, Offset topLeft) {
    final zone = _map?.zoneById(zoneId);
    final current = zone == null ? null : rectOf(zone);
    if (!_editing || current == null) return;
    final next = moveRect(current, topLeft, _othersThan(zoneId));
    if (next == current) return;
    _zoneDraft[zoneId] = next;
    _notify();
  }

  /// Resize by the corner: [size] is the wanted width and height (map fractions).
  void resizeZone(int zoneId, Size size) {
    final zone = _map?.zoneById(zoneId);
    final current = zone == null ? null : rectOf(zone);
    if (!_editing || current == null) return;
    final next = resizeRect(current, size, _othersThan(zoneId));
    if (next == current) return;
    _zoneDraft[zoneId] = next;
    _notify();
  }

  /// [relative] is the place inside the zone's rectangle, 0..1 each way.
  void moveSensor(int sensorId, Offset relative) {
    if (!_editing) return;
    _sensorDraft[sensorId] = Offset(relative.dx.clamp(0.0, 1.0), relative.dy.clamp(0.0, 1.0));
    _notify();
  }

  void movePump(int pumpId, Offset relative) {
    if (!_editing) return;
    _pumpDraft[pumpId] = Offset(relative.dx.clamp(0.0, 1.0), relative.dy.clamp(0.0, 1.0));
    _notify();
  }

  /// Saves the draft in one request. On a refusal (for example an overlap the server found) the edit mode stays open.
  Future<Result<bool>> save() async {
    if (!_editing) return const Result.success(true);
    if (!hasChanges) {
      cancelEdit();
      return const Result.success(true);
    }
    _saving = true;
    _notify();
    final edit = MapLayoutEdit(
      zones: Map.of(_zoneDraft),
      sensors: Map.of(_sensorDraft),
      pumps: Map.of(_pumpDraft),
    );
    final result = await _locator.api.saveMapLayout(edit);
    _saving = false;
    if (result.isSuccess) {
      _discardDraft();
      _editing = false;
    }
    _notify();
    if (result.isSuccess) await refresh(silent: true);
    return result;
  }

  // ---------------------------------------------------------------- background photo (this device only)

  Future<void> loadBackground() async {
    if (_backgroundLoaded) return;
    _backgroundLoaded = true;
    try {
      _background = await _store.load();
    } catch (_) {
      _store = MemoryMapBackgroundStore(); // the app folder is not reachable: keep it for this session
    }
    _notify();
  }

  Future<void> setBackground(Uint8List bytes) async {
    _background = bytes;
    _backgroundError = null;
    try {
      await _store.save(bytes);
    } catch (_) {
      // The photo still shows for this session; it just cannot be kept on this device.
      _store = MemoryMapBackgroundStore();
      await _store.save(bytes);
    }
    _notify();
  }

  Future<void> clearBackground() async {
    _background = null;
    try {
      await _store.clear();
    } catch (_) {}
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _locator.removeListener(_onApiChanged);
    super.dispose();
  }
}
