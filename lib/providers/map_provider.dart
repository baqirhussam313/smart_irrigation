import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show decodeImageFromList;

import '../app/env_config.dart';
import '../core/aerial.dart';
import '../core/app_exception.dart';
import '../core/geo.dart';
import '../core/map_geometry.dart';
import '../core/result.dart';
import '../models/field_map.dart';
import '../services/aerial_store.dart';
import '../services/map_background_store.dart';
import '../services/service_locator.dart';

/// Which drawing of the garden is on screen: the 2D plan (fractions) or the real map (coordinates).
enum MapView { plan, real }

/// State of the field map: the live map, the edit-mode drafts and the optional photos. Both views are display-only:
/// nothing here sends a pump command.
class MapProvider extends ChangeNotifier {
  MapProvider(this._locator, {MapBackgroundStore? backgroundStore, AerialStore? aerialStore})
      : _store = backgroundStore ?? createMapBackgroundStore(),
        _aerialStore = aerialStore ?? createAerialStore() {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;
  MapBackgroundStore _store;
  AerialStore _aerialStore;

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
    _geoEditing = false;
    _geoSensorDraft.clear();
    _geoPumpDraft.clear();
    _aerialEditing = false;
    _elementsEditing = false;
    _manualView = null;
    _realFailed = false;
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
    if (_editing || emergencyActive || (_map?.zones.isEmpty ?? true)) return;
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
    _history.clear();
  }

  // ---------------------------------------------------------------- undo (both edit modes)

  final List<
      ({
        Map<int, Rect> zones,
        Map<int, Offset> sensors,
        Map<int, Offset> pumps,
        Map<int, GeoPoint> geoSensors,
        Map<int, GeoPoint> geoPumps,
      })> _history = [];

  static const int _maxHistory = 50;

  bool get canUndo => _history.isNotEmpty;

  /// Remembers the draft as it is now, so one [undo] brings it back. Called once per drag or placement.
  void checkpoint() {
    if (!_editing && !_geoEditing) return;
    _history.add((
      zones: Map.of(_zoneDraft),
      sensors: Map.of(_sensorDraft),
      pumps: Map.of(_pumpDraft),
      geoSensors: Map.of(_geoSensorDraft),
      geoPumps: Map.of(_geoPumpDraft),
    ));
    if (_history.length > _maxHistory) _history.removeAt(0);
  }

  /// Takes back the last move or placement of the open draft. Nothing is sent to the server.
  void undo() {
    if (_history.isEmpty) return;
    final last = _history.removeLast();
    _zoneDraft
      ..clear()
      ..addAll(last.zones);
    _sensorDraft
      ..clear()
      ..addAll(last.sensors);
    _pumpDraft
      ..clear()
      ..addAll(last.pumps);
    _geoSensorDraft
      ..clear()
      ..addAll(last.geoSensors);
    _geoPumpDraft
      ..clear()
      ..addAll(last.geoPumps);
    _notify();
  }

  /// How many sensors and pumps (and zones, on the plan) the open draft moves.
  int get pendingChanges => _editing
      ? _zoneDraft.length + _sensorDraft.length + _pumpDraft.length
      : _geoSensorDraft.length + _geoPumpDraft.length;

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
    if (emergencyActive) return Result.failure(_emergencyLocked);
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

  // ---------------------------------------------------------------- which view: the 2D plan or the real map

  MapView? _manualView;
  bool _realFailed = false;

  /// At least one zone has a boundary, so it can be drawn on the real map.
  bool get hasBoundaries => _map?.zones.any((z) => z.hasBoundary) ?? false;

  /// A zone with a boundary is drawn on the real map while it can load; everything else is the 2D plan. The user's
  /// own choice wins over the automatic one.
  MapView get view {
    if (!hasBoundaries) return MapView.plan;
    return _manualView ?? (_realFailed ? MapView.plan : MapView.real);
  }

  /// A view switch is refused while a draft is open, so no edit is lost.
  bool get anyEditing => _editing || _geoEditing || _aerialEditing || _elementsEditing;

  /// An emergency stop holds (global or in any zone). Map edits are locked meanwhile so nothing changes on screen
  /// while the user handles the emergency; cancelling an open draft stays possible.
  bool get emergencyActive {
    final map = _map;
    if (map == null) return false;
    return map.emergencyStop.active || map.zones.any((z) => z.emergencyStop.active);
  }

  static const String emergencyLockReasonAr =
      'إيقاف الطوارئ فعّال: التعديل على الخريطة معطّل حتى تنتهي حالة الطوارئ (تنتهي عند تشغيل مضخة من جديد يدوياً). '
      'يمكنك إلغاء أي تعديل مفتوح.';

  static const AppException _emergencyLocked =
      AppException(AppErrorType.refused, emergencyLockReasonAr, code: 'emergency_active');

  void showPlan() {
    if (anyEditing) return;
    _manualView = MapView.plan;
    _notify();
  }

  void showReal() {
    if (anyEditing || !hasBoundaries) return;
    _manualView = MapView.real;
    _realFailed = false;
    _notify();
  }

  /// No tile ever loaded: back to the plan until the user asks for the real map again. False when nothing changed
  /// (an edit is open, so the screen warns instead and keeps the work).
  bool realMapFailed() {
    if (view != MapView.real || anyEditing) return false;
    _realFailed = true;
    _manualView = MapView.plan;
    _notify();
    return true;
  }

  // ---------------------------------------------------------------- irrigation elements (advisory estimates only)

  bool _elementsEditing = false;

  /// The sprinklers and drip lines are being edited on the real map (the state itself is in ElementsProvider).
  bool get elementsEditing => _elementsEditing;

  void beginElements() {
    if (anyEditing || emergencyActive || view != MapView.real) return;
    _elementsEditing = true;
    _notify();
  }

  void endElements() {
    _elementsEditing = false;
    _notify();
  }

  // ---------------------------------------------------------------- real positions of sensors and pumps

  bool _geoEditing = false;
  bool _geoSaving = false;
  final Map<int, GeoPoint> _geoSensorDraft = {};
  final Map<int, GeoPoint> _geoPumpDraft = {};

  bool get geoEditing => _geoEditing;
  bool get geoSaving => _geoSaving;
  bool get hasGeoChanges => _geoSensorDraft.isNotEmpty || _geoPumpDraft.isNotEmpty;

  GeoPoint? sensorGeo(MapSensorItem sensor) => _geoSensorDraft[sensor.id] ?? sensor.geo;
  GeoPoint? pumpGeo(MapPumpItem pump) => _geoPumpDraft[pump.id] ?? pump.geo;

  void beginGeoEdit() {
    if (anyEditing || emergencyActive || view != MapView.real) return;
    _geoEditing = true;
    _notify();
  }

  void cancelGeoEdit() {
    _geoSensorDraft.clear();
    _geoPumpDraft.clear();
    _history.clear();
    _geoEditing = false;
    _notify();
  }

  String? _checkInside(MapZoneItem zone, GeoPoint point) {
    if (!_geoEditing) return 'وضع تعديل المواقع غير مفعّل.';
    if (emergencyActive) return emergencyLockReasonAr;
    if (!zone.hasBoundary || !Geo.contains(zone.boundary!, point)) {
      return 'الموقع خارج حدود أرض المجموعة. ضعه داخل الحدود.';
    }
    return null;
  }

  /// Puts a sensor at [point] in the draft. Returns the Arabic reason when the point is outside the zone's land.
  String? placeSensor(MapZoneItem zone, MapSensorItem sensor, GeoPoint point) {
    final problem = _checkInside(zone, point);
    if (problem == null) {
      checkpoint();
      _geoSensorDraft[sensor.id] = point;
      _notify();
    }
    return problem;
  }

  String? placePump(MapZoneItem zone, MapPumpItem pump, GeoPoint point) {
    final problem = _checkInside(zone, point);
    if (problem == null) {
      checkpoint();
      _geoPumpDraft[pump.id] = point;
      _notify();
    }
    return problem;
  }

  /// Saves the draft in one request. A refusal keeps the edit mode open with the draft.
  Future<Result<bool>> saveGeo() async {
    if (!_geoEditing) return const Result.success(true);
    if (!hasGeoChanges) {
      cancelGeoEdit();
      return const Result.success(true);
    }
    if (emergencyActive) return Result.failure(_emergencyLocked);
    _geoSaving = true;
    _notify();
    final result = await _locator.api.saveGeoLayout(
      GeoLayoutEdit(sensors: Map.of(_geoSensorDraft), pumps: Map.of(_geoPumpDraft)),
    );
    _geoSaving = false;
    if (result.isSuccess) {
      _geoSensorDraft.clear();
      _geoPumpDraft.clear();
      _history.clear();
      _geoEditing = false;
    }
    _notify();
    if (result.isSuccess) await refresh(silent: true);
    return result;
  }

  // ---------------------------------------------------------------- the user's own aerial photo (this device only)

  AerialImage? _aerial;
  AerialImage? _aerialBefore;
  bool _aerialLoaded = false;
  bool _aerialEditing = false;

  AerialImage? get aerial => _aerial;
  bool get aerialEditing => _aerialEditing;

  /// False when the photo lives in memory only (the web): the screen then says it will not survive a restart.
  bool get aerialIsTemporary => !_aerialStore.persistent;

  Future<void> loadAerial() async {
    if (_aerialLoaded) return;
    _aerialLoaded = true;
    try {
      _aerial = await _aerialStore.load();
    } catch (_) {
      _aerialStore = MemoryAerialStore(); // the app folder is not reachable: keep it for this session
    }
    _notify();
  }

  /// A new photo, placed over the zones' land with its true proportions, ready to be pinned. Nothing is kept until
  /// [saveAerial]; [cancelAerialEdit] brings back the photo that was there before.
  Future<AppException?> setAerialImage(Uint8List bytes) async {
    int width, height;
    try {
      final image = await decodeImageFromList(bytes);
      width = image.width;
      height = image.height;
      image.dispose();
    } catch (_) {
      return const AppException(AppErrorType.validation, 'تعذّر قراءة الصورة. اختر صورة JPG أو PNG سليمة.');
    }
    if (width < 1 || height < 1) {
      return const AppException(AppErrorType.validation, 'تعذّر قراءة الصورة. اختر صورة JPG أو PNG سليمة.');
    }
    final ring = [for (final z in _map?.zones ?? const <MapZoneItem>[]) ...?z.boundary];
    final centre = ring.isEmpty
        ? const GeoPoint(33.3152, 44.3661)
        : GeoPoint(
            (ring.map((p) => p.latitude).reduce(math.min) + ring.map((p) => p.latitude).reduce(math.max)) / 2,
            (ring.map((p) => p.longitude).reduce(math.min) + ring.map((p) => p.longitude).reduce(math.max)) / 2,
          );
    var span = 100.0;
    if (ring.isNotEmpty) {
      final plane = Geo.planeAround(centre);
      final xy = [for (final p in ring) plane.toXy(p)];
      final w = xy.map((p) => p.$1).reduce(math.max) - xy.map((p) => p.$1).reduce(math.min);
      final h = xy.map((p) => p.$2).reduce(math.max) - xy.map((p) => p.$2).reduce(math.min);
      span = math.max(w, h).clamp(30.0, 2000.0); // as wide as the land, so every corner starts inside the view
    }
    final long = span, short = span * math.min(width, height) / math.max(width, height);
    final placement = AerialPlacement.fromCenter(
      center: centre,
      widthM: width >= height ? long : short,
      heightM: width >= height ? short : long,
    );
    _aerialBefore = _aerial;
    _aerial = AerialImage(bytes: bytes, placement: placement);
    _aerialEditing = true;
    _notify();
    return null;
  }

  void beginAerialEdit() {
    if (_aerial == null || anyEditing || emergencyActive) return;
    _aerialBefore = _aerial;
    _aerialEditing = true;
    _notify();
  }

  /// Drags corner [index] (0 top-left, 1 top-right, 2 bottom-right, 3 bottom-left). Returns the Arabic reason when the
  /// result would be unusable (mirrored, too small or too large); the photo then stays where it was.
  String? moveAerialCorner(int index, GeoPoint to) => _changeAerial((p) => p.withCorner(index, to));

  String? moveAerialCenter(GeoPoint to) => _changeAerial((p) => p.withCenter(to));

  String? rotateAerial(double degrees) => _changeAerial((p) => p.rotatedBy(degrees));

  String? _changeAerial(AerialPlacement Function(AerialPlacement) change) {
    final current = _aerial;
    if (!_aerialEditing || current == null) return 'وضع تثبيت الصورة غير مفعّل.';
    final next = change(current.placement);
    try {
      next.validate();
    } on GeoError catch (e) {
      return e.messageAr;
    }
    _aerial = current.copyWith(placement: next);
    _notify();
    return null;
  }

  void setAerialOpacity(double value) {
    final current = _aerial;
    if (current == null) return;
    _aerial = current.copyWith(opacity: value.clamp(0.1, 1.0));
    _notify();
  }

  Future<void> saveAerial() async {
    final current = _aerial;
    if (!_aerialEditing || current == null) return;
    try {
      await _aerialStore.save(current);
    } catch (_) {
      // The photo still shows for this session; it just cannot be kept on this device.
      _aerialStore = MemoryAerialStore();
      await _aerialStore.save(current);
    }
    _aerialEditing = false;
    _aerialBefore = null;
    _notify();
  }

  void cancelAerialEdit() {
    if (!_aerialEditing) return;
    _aerial = _aerialBefore;
    _aerialBefore = null;
    _aerialEditing = false;
    _notify();
  }

  Future<void> clearAerial() async {
    _aerial = null;
    _aerialBefore = null;
    _aerialEditing = false;
    try {
      await _aerialStore.clear();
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
