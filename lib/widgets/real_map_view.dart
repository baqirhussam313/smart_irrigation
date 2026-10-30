import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/aerial.dart';
import '../core/app_exception.dart';
import '../core/geo.dart';
import '../models/field_map.dart';
import '../providers/map_provider.dart';
import '../services/service_locator.dart';
import 'app_snackbar.dart';
import 'field_map_view.dart';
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
  _Item? _placing; // an unplaced item chosen from the tray, waiting for a tap inside its zone
  bool _noticed = false; // the "could not load" message is shown once per failure

  @override
  void initState() {
    super.initState();
    _health = TileHealth()..addListener(_onTileHealth);
    final locator = context.read<ServiceLocator>();
    _tiles = locator.tileProviderFactory?.call(_health) ?? OsmTileProvider(health: _health);
    context.read<MapProvider>().loadAerial();
  }

  @override
  void dispose() {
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

  void _onMapTap(LatLng at) {
    final item = _placing;
    if (item == null) return;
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
            child: FlutterMap(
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
                PolygonLayer(polygons: [for (final z in zones) _polygon(z)]),
                MarkerLayer(markers: [for (final z in zones) _label(z, provider)]),
                MarkerLayer(
                  markers: [
                    for (final z in zones)
                      for (final item in _itemsOf(z)) ?_marker(item, provider, editing),
                  ],
                ),
                if (provider.aerialEditing && aerial != null) MarkerLayer(markers: _aerialHandles(aerial.placement)),
                const OsmAttribution(),
              ],
            ),
          ),
        ),
        if (editing) _Tray(items: unplaced, selected: _placing, onPick: (i) => setState(() => _placing = i)),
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

  Polygon _polygon(MapZoneItem z) {
    final color = moistureColor(z.moistureState);
    final stopped = z.emergencyStop.active;
    return Polygon(
      points: [for (final p in z.boundary!) _ll(p)],
      color: (stopped ? AppColors.danger : color).withValues(alpha: 0.25),
      borderColor: stopped ? AppColors.danger : (z.criticalAlert ? AppColors.warning : color),
      borderStrokeWidth: stopped || z.criticalAlert ? 4 : 2.5,
    );
  }

  Marker _label(MapZoneItem z, MapProvider provider) {
    final centre = z.center ?? z.boundary!.first;
    final stopped = z.emergencyStop.active;
    return Marker(
      point: _ll(centre),
      width: 140,
      height: 30,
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
      // A raw Listener: the map's own gesture recognizers would win a drag that starts on a marker. While an item
      // is held the map's own gestures are switched off instead.
      glyph = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) => setState(() {
          _dragging = true;
          _dragPoint = point;
        }),
        onPointerMove: (e) => _dragItem(item, point, e.delta),
        onPointerUp: (_) => _dropItem(item),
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

/// Sensors and pumps that have no real position yet: pick one, then tap the map inside its zone's land.
class _Tray extends StatelessWidget {
  const _Tray({required this.items, required this.selected, required this.onPick});

  final List<_Item> items;
  final _Item? selected;
  final ValueChanged<_Item> onPick;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              items.isEmpty
                  ? 'كل الحساسات والمضخات موضوعة. اسحب أي رمز لتغيير موقعه داخل حدود مجموعته.'
                  : 'اختر عنصراً غير موضوع ثم اضغط على الخريطة داخل حدود مجموعته. اسحب الرموز الموضوعة لتحريكها.',
              key: const ValueKey('real-edit-hint'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.accent),
            ),
            if (items.isNotEmpty)
              Wrap(
                spacing: 8,
                children: [
                  for (final item in items)
                    ChoiceChip(
                      key: ValueKey('real-place-${item.key}'),
                      avatar: Icon(item.sensor != null ? Icons.sensors_rounded : Icons.water_drop_outlined, size: 16),
                      label: Text('${item.name} · ${item.zone.name}'),
                      selected: selected?.key == item.key,
                      onSelected: (_) => onPick(item),
                    ),
                ],
              ),
          ],
        ),
      );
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
