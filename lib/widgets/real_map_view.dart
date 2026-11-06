import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import '../app/env_config.dart';
import '../app/theme.dart';
import '../core/aerial.dart';
import '../core/app_exception.dart';
import '../core/geo.dart';
import '../models/field_map.dart';
import '../models/irrigation_elements.dart';
import '../models/moisture_heatmap.dart';
import '../providers/heatmap_provider.dart';
import '../providers/elements_provider.dart';
import '../providers/map_provider.dart';
import '../services/service_locator.dart';
import 'app_snackbar.dart';
import 'irrigation_elements_ui.dart';
import 'field_map_view.dart';
import 'heatmap_panel.dart';
import 'osm_attribution.dart';
import 'osm_tile_provider.dart';

/// The garden on a real map: each zone with a boundary as a coloured polygon, its sensors and pumps at their real
/// positions, and the user's own aerial photo pinned underneath. Display only: nothing here starts, stops or limits a
/// pump. If no tile ever loads, the screen goes back to the 2D plan with a clear message.
class RealMapView extends StatefulWidget {
  const RealMapView({super.key, required this.onOpenZone, this.height = 460});

  final ValueChanged<int> onOpenZone;
  final double height;

  @override
  State<RealMapView> createState() => _RealMapViewState();
}

class _Item {
  const _Item({required this.zone, required this.sensor, required this.pump});

  final MapZoneItem zone;
  final MapSensorItem? sensor;
  final MapPumpItem? pump;

  String get key => sensor != null ? 'sensor-${sensor!.id}' : 'pump-${pump!.id}';
  String get name => sensor?.name ?? pump!.name;
}

class _RealMapViewState extends State<RealMapView> {
  final MapController _map = MapController();
  late final TileHealth _health;
  late final TileProvider _tiles;

  bool _dragging = false;
  String? _dragKey; // the sensor or pump being dragged, and where it is now
  GeoPoint? _dragPoint;
  _Item? _placing; // an item picked (tray or a tap on its marker), waiting for a tap inside its zone
  double _travel = 0; // how far the pointer moved since it went down on a marker
  static const double _tapSlop = 6;
  bool _noticed = false; // the "could not load" message is shown once per failure
  String? _elDragKey; // 'center' or 'p<i>': the handle of the selected irrigation element being dragged
  GeoPoint? _elDragPoint;
  Timer? _heatTimer; // light periodic refresh of the moisture heat map while its layer is on
  GeoPoint? _me; // where this device is, shown as a dot; kept in memory only and never saved, logged or sent
  bool _locating = false;

  @override
  void initState() {
    super.initState();
    _health = TileHealth()
      ..addListener(_onTileHealth)
      ..watch();
    final locator = context.read<ServiceLocator>();
    _tiles = locator.tileProviderFactory?.call(_health) ?? OsmTileProvider(health: _health);
    context.read<MapProvider>().loadAerial();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<ElementsProvider>().load();
      if (context.read<HeatmapProvider>().enabled) _startHeat();
    });
  }

  // ---------------------------------------------------------------- moisture heat map (display only)

  List<int> _heatZoneIds() => [
        for (final z in context.read<MapProvider>().map?.zones ?? const <MapZoneItem>[])
          if (z.hasBoundary) z.zoneId,
      ];

  void _startHeat() {
    _heatTimer?.cancel();
    context.read<HeatmapProvider>().refresh(_heatZoneIds());
    _heatTimer = Timer.periodic(EnvConfig.pollInterval, (_) {
      if (mounted) context.read<HeatmapProvider>().refresh(_heatZoneIds());
    });
  }

  void _setHeat(bool on) {
    context.read<HeatmapProvider>().setEnabled(on);
    if (on) {
      _startHeat();
    } else {
      _heatTimer?.cancel();
      _heatTimer = null;
    }
  }

  /// One rectangle per run of equal colour. Cells far from every sensor are drawn much fainter: they are a guess.
  List<Polygon> _heatPolygons(HeatmapProvider heat, List<MapZoneItem> zones) {
    final out = <Polygon>[];
    for (final z in zones) {
      final map = heat.mapOf(z.zoneId);
      final grid = map?.grid;
      if (map == null || grid == null) continue;
      final dLat = (grid.north - grid.south) / grid.ny, dLon = (grid.east - grid.west) / grid.nx;
      for (final run in HeatPalette.runs(grid)) {
        final south = grid.south + run.row * dLat, north = south + dLat;
        final west = grid.west + run.from * dLon, east = grid.west + run.to * dLon;
        final base = HeatPalette.colorOf((run.bucket + 0.5) * HeatPalette.step, map.thresholds);
        out.add(Polygon(
          points: [LatLng(south, west), LatLng(south, east), LatLng(north, east), LatLng(north, west)],
          color: base.withValues(alpha: run.far ? HeatPalette.farAlpha : HeatPalette.alpha),
          borderStrokeWidth: 0,
        ));
      }
    }
    return out;
  }

  // ---------------------------------------------------------------- "my location" (this device only)

  /// Asked only when the button is pressed. The fix is drawn as a dot and the camera moves to it; nothing is stored,
  /// logged or sent, and the system location is never changed by it.
  Future<void> _locateMe() async {
    if (_locating) return;
    setState(() => _locating = true);
    final result = await context.read<ServiceLocator>().deviceLocation.locate();
    if (!mounted) return;
    setState(() => _locating = false);
    final fix = result.valueOrNull;
    if (fix == null) {
      AppSnackbar.error(context, result.errorOrNull!);
      return;
    }
    final here = GeoPoint(fix.latitude, fix.longitude);
    setState(() => _me = here);
    _map.move(_ll(here), math.max(_map.camera.zoom, 17));
  }

  @override
  void dispose() {
    _heatTimer?.cancel();
    _health.removeListener(_onTileHealth);
    _health.dispose();
    _map.dispose();
    super.dispose();
  }

  /// No tile ever loaded: back to the 2D plan with a clear message, unless an edit is open (then a banner keeps the
  /// work and the plan is one tap away).
  void _onTileHealth() {
    if (!mounted) return;
    setState(() {});
    if (!_health.unusable || _noticed) return;
    final provider = context.read<MapProvider>();
    if (provider.realMapFailed()) {
      _noticed = true;
      AppSnackbar.error(
        context,
        const AppException(
          AppErrorType.network,
          'تعذّر تحميل الخريطة الحقيقية (لا يوجد اتصال بالإنترنت أو الخدمة غير متاحة). عدنا إلى المخطط 2D.',
        ),
      );
    }
  }

  LatLng _ll(GeoPoint p) => LatLng(p.latitude, p.longitude);
  GeoPoint _gp(LatLng p) => GeoPoint(p.latitude, p.longitude);

  // ---------------------------------------------------------------- dragging items and aerial handles

  GeoPoint _movedBy(GeoPoint from, Offset delta) {
    final camera = _map.camera;
    return _gp(camera.screenOffsetToLatLng(camera.latLngToScreenOffset(_ll(from)) + delta));
  }

  void _dragItem(_Item item, GeoPoint current, Offset delta) {
    setState(() {
      _dragKey = item.key;
      _dragPoint = _movedBy(_dragPoint ?? current, delta);
    });
  }

  void _dropItem(_Item item) {
    final point = _dragPoint;
    setState(() {
      _dragging = false;
      _dragKey = null;
      _dragPoint = null;
    });
    if (point == null) return;
    _place(item, point);
  }

  void _place(_Item item, GeoPoint point) {
    final provider = context.read<MapProvider>();
    final problem = item.sensor != null
        ? provider.placeSensor(item.zone, item.sensor!, point)
        : provider.placePump(item.zone, item.pump!, point);
    if (problem != null) {
      AppSnackbar.error(context, AppException(AppErrorType.validation, problem, code: 'position_outside_boundary'));
    }
  }

  // ---------------------------------------------------------------- irrigation elements

  List<GeoPoint>? _ringOf(int? zoneId) {
    for (final z in context.read<MapProvider>().map?.zones ?? const <MapZoneItem>[]) {
      if (z.zoneId == zoneId && z.hasBoundary) return z.boundary;
    }
    return null;
  }

  void _elementProblem(String message, [String code = 'element_outside_boundary']) =>
      AppSnackbar.error(context, AppException(AppErrorType.validation, message, code: code));

  Future<void> _onElementTap(GeoPoint at) async {
    final elements = context.read<ElementsProvider>();
    final zoneId = elements.zoneId ?? context.read<MapProvider>().map?.zones.where((z) => z.hasBoundary).firstOrNull?.zoneId;
    final ring = _ringOf(zoneId);
    if (zoneId == null || ring == null || elements.tool == ElementTool.none) return;
    if (context.read<MapProvider>().emergencyActive) {
      _elementProblem(MapProvider.emergencyLockReasonAr, 'emergency_active');
      return;
    }
    if (!Geo.contains(ring, at)) {
      _elementProblem(elements.tool == ElementTool.sprinkler
          ? 'مركز المرشّة خارج حدود الأرض. ضعه داخل الحدود.'
          : 'نقطة الخط خارج حدود الأرض. ضعها داخل الحدود.');
      return;
    }
    if (elements.tool == ElementTool.dripLine) {
      elements.addDraftPoint(at);
      return;
    }
    final draft = await _measureAndPreview((p) => askSprinkler(context, center: at, initial: p));
    if (draft == null || !mounted) return;
    final result = await elements.add(zoneId, draft);
    if (mounted) AppSnackbar.result(context, result, onSuccess: (e) => 'تمت إضافة ${e.title}.');
  }

  /// Steps 3 and 4 of the wizard: the measurements, then the preview. "Back" on the preview returns to the
  /// measurements; cancelling the measurements gives null and nothing is saved.
  Future<ElementDraft?> _measureAndPreview(Future<ElementDraft?> Function(ElementDraft? previous) ask) async {
    ElementDraft? previous;
    while (mounted) {
      final draft = await ask(previous);
      if (draft == null || !mounted) return null;
      if (await previewElement(context, draft)) return draft;
      previous = draft; // "back" keeps what was typed
    }
    return null;
  }

  Future<void> _finishLine(List<GeoPoint> points) async {
    final elements = context.read<ElementsProvider>();
    final zoneId = elements.zoneId ?? context.read<MapProvider>().map?.zones.where((z) => z.hasBoundary).firstOrNull?.zoneId;
    if (zoneId == null) return;
    final draft = await _measureAndPreview((p) => askDrip(context, points: points, initial: p));
    if (draft == null || !mounted) return;
    final result = await elements.add(zoneId, draft);
    if (mounted) AppSnackbar.result(context, result, onSuccess: (e) => 'تمت إضافة ${e.title}.');
  }

  Future<void> _dropElementHandle(IrrigationElement e) async {
    final key = _elDragKey, point = _elDragPoint;
    setState(() {
      _dragging = false;
      _elDragKey = null;
      _elDragPoint = null;
    });
    if (key == null || point == null) return;
    final ring = _ringOf(e.zoneId);
    if (ring == null || !Geo.contains(ring, point)) {
      _elementProblem('الموقع خارج حدود الأرض. أُعيد العنصر إلى مكانه.');
      return;
    }
    final ElementDraft changes;
    if (e.isSprinkler) {
      changes = ElementDraft(kind: e.kind, center: point);
    } else {
      final i = int.parse(key.substring(1));
      changes = ElementDraft(kind: e.kind, points: [...e.points!]..[i] = point);
    }
    final result = await context.read<ElementsProvider>().change(e.id, changes);
    if (mounted && !result.isSuccess) AppSnackbar.result(context, result);
  }

  List<Marker> _elementHandles(IrrigationElement e) {
    Marker handle(String key, GeoPoint at) => Marker(
          point: _ll(_elDragKey == key ? _elDragPoint ?? at : at),
          width: 30,
          height: 30,
          child: Listener(
            key: ValueKey('el-handle-${e.id}-$key'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => setState(() {
              _dragging = true;
              _elDragKey = key;
              _elDragPoint = at;
            }),
            onPointerMove: (ev) => setState(() => _elDragPoint = _movedBy(_elDragPoint ?? at, ev.delta)),
            onPointerUp: (_) => _dropElementHandle(e),
            onPointerCancel: (_) => setState(() {
              _dragging = false;
              _elDragKey = null;
              _elDragPoint = null;
            }),
            child: Container(
              decoration: BoxDecoration(
                color: AppColors.accent.withValues(alpha: 0.9),
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.onAccent, width: 2),
              ),
              child: const Icon(Icons.open_with_rounded, size: 14, color: AppColors.onAccent),
            ),
          ),
        );
    if (e.isSprinkler) return [handle('center', e.center!)];
    return [for (var i = 0; i < e.points!.length; i++) handle('p$i', e.points![i])];
  }

  void _onMapTap(LatLng at) {
    if (context.read<MapProvider>().elementsEditing) {
      _onElementTap(_gp(at));
      return;
    }
    final item = _placing;
    if (item == null) return;
    if (!item.zone.hasBoundary || !Geo.contains(item.zone.boundary!, _gp(at))) {
      // Keep the pick so the user can tap again inside the land.
      _place(item, _gp(at));
      return;
    }
    setState(() => _placing = null);
    _place(item, _gp(at));
  }

  void _showAerialProblem(String? problem) {
    if (problem == null || !mounted) return;
    AppSnackbar.error(context, AppException(AppErrorType.validation, problem, code: 'aerial_invalid'));
  }

  // ---------------------------------------------------------------- build

  List<_Item> _itemsOf(MapZoneItem zone) => [
        for (final s in zone.sensors) _Item(zone: zone, sensor: s, pump: null),
        for (final p in zone.pumps) _Item(zone: zone, sensor: null, pump: p),
      ];

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<MapProvider>();
    final zones = [for (final z in provider.map?.zones ?? const <MapZoneItem>[]) if (z.hasBoundary) z];
    final without = (provider.map?.zones.length ?? 0) - zones.length;
    final all = [for (final z in zones) ...z.boundary!.map(_ll)];
    final editing = provider.geoEditing;
    final elementsEditing = provider.elementsEditing;
    final elements = context.watch<ElementsProvider>();
    final heat = context.watch<HeatmapProvider>();
    final plans = [for (final z in zones) ?elements.planOf(z.zoneId)];
    final shown = [for (final p in plans) ...p.elements.where((e) => !e.outsideBoundary)];
    final selected = elements.selectedId == null ? null : elements.elementById(elements.selectedId!);
    final aerial = provider.aerial;
    final unplaced = [
      for (final z in zones)
        for (final item in _itemsOf(z))
          if ((item.sensor != null ? provider.sensorGeo(item.sensor!) : provider.pumpGeo(item.pump!)) == null) item,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_health.unusable && provider.anyEditing)
          Container(
            key: const ValueKey('real-offline-banner'),
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(10),
            color: AppColors.warning.withValues(alpha: 0.18),
            child: const Text(
              'تعذّر تحميل الخريطة (لا يوجد اتصال بالإنترنت). تابع التعديل أو احفظ، ويمكنك الرجوع إلى المخطط 2D بعد ذلك.',
              style: TextStyle(color: AppColors.warning),
            ),
          ),
        if (without > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'المجموعات بلا حدود ($without) لا تظهر هنا. ارسم حدودها من تعديل المجموعة، أو شاهدها في المخطط 2D.',
              key: const ValueKey('real-without-boundary'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
            ),
          ),
        ClipRRect(
          borderRadius: AppDecorations.radiusSmall,
          child: SizedBox(
            height: widget.height,
            child: Stack(children: [
            FlutterMap(
              key: const ValueKey('real-map'),
              mapController: _map,
              options: MapOptions(
                initialCenter: all.isEmpty ? const LatLng(33.3152, 44.3661) : all.first,
                initialZoom: 17,
                initialCameraFit: all.length >= 2
                    ? CameraFit.bounds(bounds: LatLngBounds.fromPoints(all), padding: const EdgeInsets.all(36), maxZoom: 19)
                    : null,
                minZoom: 3,
                maxZoom: 19,
                backgroundColor: AppColors.background,
                onTap: (_, p) => _onMapTap(p),
                interactionOptions: InteractionOptions(
                  flags: _dragging ? InteractiveFlag.none : InteractiveFlag.all & ~InteractiveFlag.rotate,
                ),
              ),
              children: [
                TileLayer(
                  urlTemplate: osmTileUrl,
                  userAgentPackageName: tileUserAgentPackageName,
                  tileProvider: _tiles,
                  maxNativeZoom: 19,
                ),
                if (aerial != null) _aerialLayer(aerial),
                if (heat.enabled) PolygonLayer(key: const ValueKey('heat-layer'), polygons: _heatPolygons(heat, zones)),
                PolygonLayer(polygons: [for (final z in zones) _polygon(z, editing || elementsEditing, heat.enabled)]),
                if (elements.showGaps && plans.any((p) => p.coverage?.gaps.isNotEmpty ?? false))
                  PolygonLayer(
                    polygons: [
                      for (final p in plans)
                        for (final g in p.coverage?.gaps ?? const <List<double>>[])
                          Polygon(
                            points: [LatLng(g[0], g[1]), LatLng(g[0], g[3]), LatLng(g[2], g[3]), LatLng(g[2], g[1])],
                            color: AppColors.gap.withValues(alpha: 0.38),
                            borderStrokeWidth: 0,
                          ),
                    ],
                  ),
                CircleLayer(
                  circles: [
                    for (final e in shown)
                      if (e.isSprinkler)
                        CircleMarker(
                          point: _ll(e.center!),
                          radius: e.radiusM!,
                          useRadiusInMeter: true,
                          color: AppColors.water.withValues(alpha: 0.2),
                          borderColor: AppColors.water,
                          borderStrokeWidth: elements.selectedId == e.id ? 3.5 : 1.5,
                        ),
                  ],
                ),
                PolylineLayer(
                  polylines: [
                    for (final e in shown)
                      if (!e.isSprinkler)
                        Polyline(
                          points: [for (final p in e.points!) _ll(p)],
                          strokeWidth: elements.selectedId == e.id ? 6 : 3.5,
                          color: AppColors.water,
                        ),
                    if (elementsEditing && elements.draftLine.length >= 2)
                      Polyline(points: [for (final p in elements.draftLine) _ll(p)], strokeWidth: 3, color: AppColors.accent),
                  ],
                ),
                MarkerLayer(
                  markers: [
                    for (final e in shown)
                      Marker(
                        point: _ll(e.isSprinkler ? e.center! : e.points![e.points!.length ~/ 2]),
                        width: 34,
                        height: 22,
                        child: IgnorePointer(
                          child: Container(
                            key: ValueKey('el-mark-${e.id}'),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: AppColors.card.withValues(alpha: 0.9),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text('${e.isSprinkler ? 'م' : 'ت'}${e.number}', style: const TextStyle(fontSize: 11)),
                          ),
                        ),
                      ),
                    if (elementsEditing)
                      for (var i = 0; i < elements.draftLine.length; i++)
                        Marker(
                          point: _ll(elements.draftLine[i]),
                          width: 16,
                          height: 16,
                          child: Container(
                            key: ValueKey('el-draft-$i'),
                            decoration: BoxDecoration(
                              color: AppColors.card,
                              shape: BoxShape.circle,
                              border: Border.all(color: AppColors.accent, width: 2),
                            ),
                          ),
                        ),
                  ],
                ),
                MarkerLayer(markers: [for (final z in zones) _label(z, provider, editing)]),
                MarkerLayer(
                  markers: [
                    for (final z in zones)
                      for (final item in _itemsOf(z)) ?_marker(item, provider, editing),
                  ],
                ),
                if (provider.aerialEditing && aerial != null) MarkerLayer(markers: _aerialHandles(aerial.placement)),
                if (elementsEditing && selected != null && !selected.outsideBoundary) MarkerLayer(markers: _elementHandles(selected)),
                if (_me != null)
                  MarkerLayer(
                    markers: [
                      Marker(
                        point: _ll(_me!),
                        width: 24,
                        height: 24,
                        child: Container(
                          key: const ValueKey('my-location-dot'),
                          decoration: BoxDecoration(
                            color: AppColors.water,
                            shape: BoxShape.circle,
                            border: Border.all(color: AppColors.textPrimary, width: 3),
                            boxShadow: AppDecorations.glow(AppColors.water, 0.6),
                          ),
                        ),
                      ),
                    ],
                  ),
                const OsmAttribution(),
              ],
            ),
            PositionedDirectional(
              top: 8,
              start: 8,
              child: FilledButton.icon(
                key: const ValueKey('my-location'),
                onPressed: _locating ? null : _locateMe,
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.card.withValues(alpha: 0.92),
                  foregroundColor: AppColors.accent,
                  visualDensity: VisualDensity.compact,
                ),
                icon: _locating
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.my_location_rounded, size: 18),
                label: const Text('موقعي الحالي'),
              ),
            ),
            ]),
          ),
        ),
        if (_me != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'النقطة الفيروزية هي موقعك الآن. تبقى على هذا الجهاز فقط: لا تُحفظ ولا تُسجَّل ولا تُرسل، ولا تغيّر موقع النظام.',
                    key: const ValueKey('my-location-note'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                  ),
                ),
                TextButton(
                  key: const ValueKey('my-location-hide'),
                  onPressed: () => setState(() => _me = null),
                  child: const Text('إخفاء'),
                ),
              ],
            ),
          ),
        HeatmapPanel(zones: zones, onToggle: _setHeat),
        if (editing)
          _Tray(
            all: [for (final z in zones) ..._itemsOf(z)],
            unplaced: {for (final i in unplaced) i.key},
            selected: _placing,
            onPick: (i) => setState(() => _placing = _placing?.key == i.key ? null : i),
          ),
        if (!editing && unplaced.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '${unplaced.length} من الحساسات والمضخات لم تُوضع بعد على الخريطة الحقيقية. استخدم «تعديل المواقع» لوضعها داخل الحدود.',
              key: const ValueKey('real-unplaced-note'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
            ),
          ),
        if (provider.aerialEditing) _AerialPanel(onProblem: _showAerialProblem),
        if (elementsEditing) ElementsPanel(zones: zones, onAddLine: _finishLine),
        if (plans.any((p) => p.coverage != null))
          SwitchListTile(
            key: const ValueKey('show-gaps'),
            contentPadding: EdgeInsets.zero,
            value: elements.showGaps,
            onChanged: elements.setShowGaps,
            title: const Text('إظهار فجوات التغطية'),
            subtitle: const Text('المناطق البنفسجية داخل الأرض لا تصلها مرشّة ولا خط تقطير. تقدير بشبكة عيّنات وليس قياساً.', key: ValueKey('gap-legend')),
          ),
        for (final p in plans)
          if (p.elements.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: PlanCard(plan: p)),
      ],
    );
  }

  Widget _aerialLayer(AerialImage aerial) {
    final p = aerial.placement;
    final bytes = aerial.bytes is Uint8List ? aerial.bytes as Uint8List : Uint8List.fromList(aerial.bytes);
    return OverlayImageLayer(
      overlayImages: [
        RotatedOverlayImage(
          key: const ValueKey('aerial-overlay'),
          imageProvider: MemoryImage(bytes),
          topLeftCorner: _ll(p.topLeft),
          bottomLeftCorner: _ll(p.bottomLeft),
          bottomRightCorner: _ll(p.bottomRight),
          opacity: aerial.opacity,
        ),
      ],
    );
  }

  /// The zone's real land. While editing the outline is bold and the fill light, so the shape you must stay inside
  /// is always clear and the map underneath stays readable.
  Polygon _polygon(MapZoneItem z, bool editing, bool heatOn) {
    final color = moistureColor(z.moistureState);
    final stopped = z.emergencyStop.active;
    return Polygon(
      points: [for (final p in z.boundary!) _ll(p)],
      // under the heat map the fill gets out of the way, so the estimate is read from its own colours
      color: (stopped ? AppColors.danger : color).withValues(alpha: heatOn ? 0.05 : (editing ? 0.14 : 0.25)),
      borderColor: stopped ? AppColors.danger : (editing ? AppColors.accent : (z.criticalAlert ? AppColors.warning : color)),
      borderStrokeWidth: editing ? 4 : (stopped || z.criticalAlert ? 4 : 2.5),
    );
  }

  Marker _label(MapZoneItem z, MapProvider provider, bool editing) {
    final centre = z.center ?? z.boundary!.first;
    final stopped = z.emergencyStop.active;
    return Marker(
      point: _ll(centre),
      width: editing ? 100 : 140,
      height: 30,
      child: IgnorePointer(
        ignoring: editing, // while editing, a tap in the middle of the land places an item; it never opens the zone
        child: GestureDetector(
        key: ValueKey('real-zone-${z.zoneId}'),
        onTap: provider.anyEditing ? null : () => widget.onOpenZone(z.zoneId),
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            color: (stopped ? AppColors.danger : AppColors.card).withValues(alpha: 0.9),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (stopped) const Icon(Icons.stop_circle_rounded, size: 14, color: Colors.white),
              Flexible(child: Text(z.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
            ],
          ),
        ),
        ),
      ),
    );
  }

  Marker? _marker(_Item item, MapProvider provider, bool editing) {
    final saved = item.sensor != null ? provider.sensorGeo(item.sensor!) : provider.pumpGeo(item.pump!);
    final point = _dragKey == item.key ? _dragPoint ?? saved : saved;
    if (point == null) return null;
    final sensor = item.sensor;
    final pump = item.pump;
    final IconData icon;
    final Color color;
    if (sensor != null) {
      icon = sensor.online ? Icons.sensors_rounded : Icons.sensors_off_rounded;
      color = sensor.online ? AppColors.water : AppColors.danger;
    } else {
      icon = pump!.running ? Icons.water_drop_rounded : Icons.water_drop_outlined;
      color = pump.running ? AppColors.accent : AppColors.textMuted;
    }
    Widget glyph = Container(
      decoration: BoxDecoration(
        color: AppColors.card,
        shape: BoxShape.circle,
        border: Border.all(color: editing ? AppColors.accent : color, width: 2),
      ),
      child: Icon(icon, size: 16, color: color),
    );
    if (editing) {
      final picked = _placing?.key == item.key;
      if (picked) {
        glyph = DecoratedBox(
          decoration: BoxDecoration(shape: BoxShape.circle, boxShadow: AppDecorations.glow(AppColors.accent, 0.9)),
          child: glyph,
        );
      }
      // A raw Listener: the map's own gesture recognizers would win a drag that starts on a marker. While an item
      // is held the map's own gestures are switched off instead. A press that does not move picks the item, and the
      // next tap on the land moves it there.
      glyph = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) => setState(() {
          _dragging = true;
          _dragPoint = point;
          _travel = 0;
        }),
        onPointerMove: (e) {
          _travel += e.delta.distance;
          _dragItem(item, point, e.delta);
        },
        onPointerUp: (_) {
          if (_travel < _tapSlop) {
            setState(() {
              _dragging = false;
              _dragKey = null;
              _dragPoint = null;
              _placing = picked ? null : item;
            });
            return;
          }
          _dropItem(item);
        },
        onPointerCancel: (_) => setState(() {
          _dragging = false;
          _dragKey = null;
          _dragPoint = null;
        }),
        child: glyph,
      );
    }
    return Marker(
      point: _ll(point),
      width: 30,
      height: 30,
      child: KeyedSubtree(key: ValueKey('real-${item.key}'), child: glyph),
    );
  }

  List<Marker> _aerialHandles(AerialPlacement placement) {
    Marker handle(Key key, GeoPoint at, IconData icon, void Function(Offset delta) onMove) => Marker(
          point: _ll(at),
          width: 34,
          height: 34,
          child: Listener(
            key: key,
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => setState(() => _dragging = true),
            onPointerMove: (e) => onMove(e.delta),
            onPointerUp: (_) => setState(() => _dragging = false),
            onPointerCancel: (_) => setState(() => _dragging = false),
            child: Container(
              decoration: BoxDecoration(
                color: AppColors.accent.withValues(alpha: 0.9),
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.onAccent, width: 2),
              ),
              child: Icon(icon, size: 16, color: AppColors.onAccent),
            ),
          ),
        );
    final provider = context.read<MapProvider>();
    return [
      for (var i = 0; i < AerialPlacement.cornerCount; i++)
        handle(ValueKey('aerial-corner-$i'), placement.corner(i), Icons.open_in_full_rounded,
            (d) => _showAerialProblem(provider.moveAerialCorner(i, _movedBy(provider.aerial!.placement.corner(i), d)))),
      handle(ValueKey('aerial-center'), placement.center, Icons.open_with_rounded,
          (d) => _showAerialProblem(provider.moveAerialCenter(_movedBy(provider.aerial!.placement.center, d)))),
    ];
  }
}

/// The fixed instructions of "edit positions" and the sensors and pumps that have no real position yet: pick one,
/// then tap the map inside its zone's land.
class _Tray extends StatelessWidget {
  const _Tray({required this.all, required this.unplaced, required this.selected, required this.onPick});

  final List<_Item> all;
  final Set<String> unplaced;
  final _Item? selected;
  final ValueChanged<_Item> onPick;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final total = all.length;
    final items = [for (final i in all) if (unplaced.contains(i.key)) i];
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.accent.withValues(alpha: 0.08),
        borderRadius: AppDecorations.radiusSmall,
        border: Border.all(color: AppColors.accent.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'تعديل المواقع: اختر عنصراً (من الشريط أو بلمس رمزه) ثم اضغط داخل الأرض، أو اسحب الرمز مباشرة. '
            'زر «تراجع» يلغي آخر نقل، ولا يُقبل موقع خارج الحدود، ولا يُحفظ شيء قبل التأكيد.',
            key: const ValueKey('real-edit-hint'),
            style: textTheme.bodySmall?.copyWith(color: AppColors.accent, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            items.isEmpty ? 'كل العناصر موضوعة ($total من $total).' : 'غير موضوعة: ${items.length} من $total',
            key: const ValueKey('real-unplaced-count'),
            style: textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w800,
              color: items.isEmpty ? AppColors.accent : AppColors.warning,
            ),
          ),
          if (selected != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'المختار: ${selected!.name}. اضغط داخل أرض «${selected!.zone.name}» لنقله إلى هناك.',
                key: const ValueKey('real-picked'),
                style: textTheme.bodySmall?.copyWith(color: AppColors.accent),
              ),
            ),
          Wrap(
            spacing: 8,
            children: [
              for (final item in all)
                ChoiceChip(
                  key: ValueKey('real-place-${item.key}'),
                  avatar: Icon(item.sensor != null ? Icons.sensors_rounded : Icons.water_drop_outlined, size: 16),
                  label: Text('${item.name} · ${item.zone.name}${unplaced.contains(item.key) ? ' (غير موضوع)' : ''}'),
                  selected: selected?.key == item.key,
                  onSelected: (_) => onPick(item),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Opacity, quarter-turn buttons, save and cancel while the aerial photo's corners are being pinned.
class _AerialPanel extends StatelessWidget {
  const _AerialPanel({required this.onProblem});

  final ValueChanged<String?> onProblem;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<MapProvider>();
    final aerial = provider.aerial;
    if (aerial == null) return const SizedBox.shrink();
    return Padding(
      key: const ValueKey('aerial-panel'),
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'اسحب الزوايا الأربع لتثبيت الصورة على الخريطة (الزاوية تحرّك الزاوية المقابلة لها عبر المركز)، '
            'واسحب نقطة المركز لتحريكها كلها.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.accent),
          ),
          Row(
            children: [
              const Text('الشفافية'),
              Expanded(
                child: Slider(
                  key: const ValueKey('aerial-opacity'),
                  value: aerial.opacity,
                  min: 0.1,
                  max: 1,
                  onChanged: provider.setAerialOpacity,
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('aerial-rotate-left'),
                onPressed: () => onProblem(provider.rotateAerial(-5)),
                icon: const Icon(Icons.rotate_left_rounded),
                label: const Text('تدوير 5°'),
              ),
              OutlinedButton.icon(
                key: const ValueKey('aerial-rotate-right'),
                onPressed: () => onProblem(provider.rotateAerial(5)),
                icon: const Icon(Icons.rotate_right_rounded),
                label: const Text('تدوير 5°'),
              ),
              OutlinedButton(
                key: const ValueKey('aerial-cancel'),
                onPressed: provider.cancelAerialEdit,
                child: const Text('إلغاء'),
              ),
              FilledButton(
                key: const ValueKey('aerial-save'),
                onPressed: provider.saveAerial,
                child: const Text('تثبيت الصورة'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
