import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/app_exception.dart';
import '../core/geo.dart';
import '../core/result.dart';
import '../models/boundary.dart';
import '../models/zone.dart';
import '../providers/zones_provider.dart';
import '../services/api_service.dart';
import '../services/service_locator.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';
import '../widgets/osm_tile_provider.dart';

/// حدود الأرض — draw the polygon of a zone's land on a real map. The area and centre are computed from it and the user
/// confirms them (with the new water-need estimate) before anything is saved. Display and estimates only: nothing here
/// starts, stops or limits a pump.
///
/// Pops with the saved [Zone], or with null when nothing was saved.
class BoundaryEditorScreen extends StatefulWidget {
  const BoundaryEditorScreen({super.key, required this.zone, this.tileProvider, this.tileHealth});

  final Zone zone;

  /// Tests pass a provider that needs no internet. The app uses the standard OpenStreetMap one.
  final TileProvider? tileProvider;

  /// Shared with [tileProvider] so the screen can tell when the map cannot load. Created here when omitted.
  final TileHealth? tileHealth;

  @override
  State<BoundaryEditorScreen> createState() => _BoundaryEditorScreenState();
}

class _BoundaryEditorScreenState extends State<BoundaryEditorScreen> {
  static const _fallbackCenter = LatLng(33.3152, 44.3661);

  final MapController _map = MapController();
  final TextEditingController _search = TextEditingController();
  late final TileHealth _health;
  late final TileProvider _tiles;
  late final bool _ownsHealth;

  late List<GeoPoint> _points;
  late LandType _landType;
  int? _selected;
  LatLng? _initialCenter;
  List<Zone> _others = const [];
  List<PlaceResult> _results = const [];
  bool _searching = false;
  bool _saving = false;
  bool _leaving = false;
  bool _draggingVertex = false;

  @override
  void initState() {
    super.initState();
    _ownsHealth = widget.tileHealth == null;
    _health = widget.tileHealth ?? TileHealth();
    _tiles = widget.tileProvider ?? OsmTileProvider(health: _health);
    _health.addListener(_onTileHealth);
    final boundary = widget.zone.boundary;
    _points = [...?boundary?.points];
    _landType = boundary?.landType ?? LandType.farmland;
    _load();
  }

  @override
  void dispose() {
    _health.removeListener(_onTileHealth);
    if (_ownsHealth) _health.dispose();
    _search.dispose();
    _map.dispose();
    super.dispose();
  }

  IrrigationApi get _api => context.read<ServiceLocator>().api;

  Future<void> _load() async {
    final api = _api;
    final zones = await api.getZones();
    final location = await api.getLocation();
    if (!mounted) return;
    setState(() {
      _others = [
        if (zones case Success(:final value)) ...value.where((z) => z.id != widget.zone.id && z.boundary != null),
      ];
      final boundary = widget.zone.boundary;
      var start = _fallbackCenter;
      if (boundary != null) {
        start = LatLng(boundary.center.latitude, boundary.center.longitude);
      } else if (location case Success(:final value)) {
        start = LatLng(value.latitude, value.longitude);
      }
      _initialCenter = start;
    });
  }

  /// No tile has ever loaded: the map cannot be used. With nothing drawn yet, go back to the plan with a clear message.
  void _onTileHealth() {
    if (!mounted || _leaving) return;
    setState(() {});
    if (_health.unusable && _points.isEmpty) {
      _leaving = true;
      AppSnackbar.error(
        context,
        const AppException(
          AppErrorType.network,
          'تعذّر تحميل الخريطة (لا يوجد اتصال بالإنترنت أو الخدمة غير متاحة). عدنا إلى المخطط الحالي.',
        ),
      );
      Navigator.of(context).maybePop();
    }
  }

  LatLng _ll(GeoPoint p) => LatLng(p.latitude, p.longitude);

  // ---------------------------------------------------------------- editing

  void _add(LatLng at) {
    // A tap that lands on an existing vertex selects it; it must not add a second vertex on top of it.
    final camera = _map.camera;
    final tapped = camera.latLngToScreenOffset(at);
    for (var i = 0; i < _points.length; i++) {
      if ((camera.latLngToScreenOffset(_ll(_points[i])) - tapped).distance < 24) {
        setState(() => _selected = i);
        return;
      }
    }
    if (_points.length >= Geo.maxVertices) {
      AppSnackbar.error(context,
          const AppException(AppErrorType.validation, 'وصلت إلى الحد الأقصى من الرؤوس (50).', code: 'boundary_too_many_points'));
      return;
    }
    setState(() {
      _points = [..._points, GeoPoint(at.latitude, at.longitude)];
      _selected = _points.length - 1;
    });
  }

  void _drag(int index, Offset delta) {
    final camera = _map.camera;
    final screen = camera.latLngToScreenOffset(_ll(_points[index])) + delta;
    final moved = camera.screenOffsetToLatLng(screen);
    setState(() {
      _points = [..._points]..[index] = GeoPoint(moved.latitude, moved.longitude);
      _selected = index;
    });
  }

  void _deleteSelected() {
    final i = _selected;
    if (i == null) return;
    setState(() {
      _points = [..._points]..removeAt(i);
      _selected = _points.isEmpty ? null : (i - 1).clamp(0, _points.length - 1);
    });
  }

  void _clear() => setState(() {
        _points = [];
        _selected = null;
      });

  Future<void> _runSearch() async {
    final query = _search.text.trim();
    if (query.length < 2 || _searching) return;
    setState(() => _searching = true);
    final result = await _api.searchPlaces(query);
    if (!mounted) return;
    setState(() => _searching = false);
    switch (result) {
      case Success(:final value):
        if (value.isEmpty) {
          AppSnackbar.error(context, const AppException(AppErrorType.refused, 'لا توجد نتائج لهذا البحث.'));
        }
        setState(() => _results = value);
      case Failure(:final error):
        AppSnackbar.error(context, error);
    }
  }

  void _goTo(PlaceResult place) {
    _map.move(_ll(place.point), 17);
    setState(() => _results = const []);
  }

  // ---------------------------------------------------------------- validation and saving

  /// The live status of the drawing: the measures, or the first rule it breaks.
  ({BoundaryMeasure? measure, String? problem}) _status() {
    if (_points.length < Geo.minVertices) {
      return (measure: null, problem: 'أضف ${Geo.minVertices} نقاط على الأقل بالضغط على الخريطة.');
    }
    try {
      final measure = Geo.measure(_points);
      for (final other in _others) {
        if (Geo.overlap(_points, other.boundary!.points)) {
          return (measure: null, problem: 'الحدود تتداخل مع حدود المجموعة «${other.name}».');
        }
      }
      return (measure: measure, problem: null);
    } on GeoError catch (e) {
      return (measure: null, problem: e.messageAr);
    }
  }

  Future<void> _review() async {
    if (_saving) return;
    setState(() => _saving = true);
    final api = _api;
    final preview = await api.previewBoundary(_points, zoneId: widget.zone.id);
    if (!mounted) return;
    setState(() => _saving = false);
    switch (preview) {
      case Failure(:final error):
        AppSnackbar.error(context, error);
      case Success(:final value):
        final choice = await showModalBottomSheet<_Confirmation>(
          context: context,
          isScrollControlled: true,
          backgroundColor: AppColors.card,
          builder: (_) => _ConfirmSheet(zone: widget.zone, preview: value, landType: _landType),
        );
        if (choice == null || !mounted) return;
        setState(() => _saving = true);
        final saved = await api.saveBoundary(
          widget.zone.id,
          points: _points,
          landType: _landType,
          acceptedAreaM2: value.areaM2,
          useCenterAsSystemLocation: choice.useCenter,
        );
        if (!mounted) return;
        setState(() => _saving = false);
        AppSnackbar.result(context, saved, onSuccess: (_) => 'تم حفظ حدود الأرض.');
        if (saved case Success(:final value)) {
          unawaited(context.read<ZonesProvider>().load());
          Navigator.of(context).pop(value);
        }
    }
  }

  // ---------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final status = _status();
    final center = _initialCenter;
    return Scaffold(
      appBar: AppBar(title: Text('حدود الأرض — ${widget.zone.name}')),
      body: center == null
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                _SearchBar(
                  controller: _search,
                  busy: _searching,
                  onSearch: _runSearch,
                  results: _results,
                  onPick: _goTo,
                ),
                if (_health.unusable) const _OfflineBanner(),
                Expanded(child: _mapView(center)),
                _BottomPanel(
                  points: _points.length,
                  measure: status.measure,
                  problem: status.problem,
                  landType: _landType,
                  onLandType: (t) => setState(() => _landType = t),
                  canDeleteVertex: _selected != null,
                  onDeleteVertex: _deleteSelected,
                  onClear: _points.isEmpty ? null : _clear,
                  onReview: status.measure == null || _saving ? null : _review,
                  saving: _saving,
                ),
              ],
            ),
    );
  }

  Widget _mapView(LatLng center) {
    final draft = [for (final p in _points) _ll(p)];
    return FlutterMap(
      key: const ValueKey('boundary-map'),
      mapController: _map,
      options: MapOptions(
        initialCenter: center,
        initialZoom: widget.zone.boundary == null ? 16 : 18,
        minZoom: 3,
        maxZoom: 19,
        backgroundColor: AppColors.background,
        onTap: (_, point) => _add(point),
        interactionOptions: InteractionOptions(
          flags: _draggingVertex ? InteractiveFlag.none : InteractiveFlag.all & ~InteractiveFlag.rotate,
        ),
      ),
      children: [
        TileLayer(
          urlTemplate: osmTileUrl,
          userAgentPackageName: tileUserAgentPackageName,
          tileProvider: _tiles,
          maxNativeZoom: 19,
        ),
        PolygonLayer(
          polygons: [
            for (final other in _others)
              Polygon(
                points: [for (final p in other.boundary!.points) _ll(p)],
                color: AppColors.textSecondary.withValues(alpha: 0.18),
                borderColor: AppColors.textSecondary,
                borderStrokeWidth: 1.5,
              ),
            if (draft.length >= 3)
              Polygon(
                points: draft,
                color: AppColors.accent.withValues(alpha: 0.22),
                borderColor: AppColors.accent,
                borderStrokeWidth: 2.5,
              ),
          ],
        ),
        if (draft.length == 2)
          PolylineLayer(polylines: [Polyline(points: draft, color: AppColors.accent, strokeWidth: 2.5)]),
        MarkerLayer(
          markers: [
            for (var i = 0; i < _points.length; i++)
              Marker(
                point: draft[i],
                width: 36,
                height: 36,
                // A raw Listener, not a gesture recognizer: the map's own scale/pan recognizers would win a drag that
                // starts on a marker. While a vertex is held the map's own gestures are switched off instead.
                child: Listener(
                  key: ValueKey('boundary-vertex-$i'),
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (_) => setState(() {
                    _selected = i;
                    _draggingVertex = true;
                  }),
                  onPointerMove: (e) => _drag(i, e.delta),
                  onPointerUp: (_) => setState(() => _draggingVertex = false),
                  onPointerCancel: (_) => setState(() => _draggingVertex = false),
                  child: Center(
                    child: Container(
                      width: _selected == i ? 22 : 16,
                      height: _selected == i ? 22 : 16,
                      decoration: BoxDecoration(
                        color: _selected == i ? AppColors.accent : AppColors.card,
                        shape: BoxShape.circle,
                        border: Border.all(color: AppColors.accent, width: 2.5),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const _Attribution(),
      ],
    );
  }
}

/// The OpenStreetMap licence attribution the tile policy requires: always visible, bottom corner, never behind a toggle.
class _Attribution extends StatelessWidget {
  const _Attribution();

  @override
  Widget build(BuildContext context) => const SafeArea(
        child: Align(
          alignment: Alignment.bottomRight,
          child: DecoratedBox(
            decoration: BoxDecoration(color: Color(0xCC121212)),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text(
                osmAttribution,
                textDirection: TextDirection.ltr,
                style: TextStyle(fontSize: 11, color: AppColors.textPrimary),
              ),
            ),
          ),
        ),
      );
}

class _Confirmation {
  const _Confirmation({required this.useCenter});

  final bool useCenter;
}

class _SearchBar extends StatelessWidget {
  const _SearchBar({
    required this.controller,
    required this.busy,
    required this.onSearch,
    required this.results,
    required this.onPick,
  });

  final TextEditingController controller;
  final bool busy;
  final VoidCallback onSearch;
  final List<PlaceResult> results;
  final ValueChanged<PlaceResult> onPick;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('boundary-search-field'),
                  controller: controller,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => onSearch(),
                  decoration: const InputDecoration(hintText: 'ابحث عن مكان (اضغط زر البحث)', isDense: true),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                key: const ValueKey('boundary-search-button'),
                onPressed: busy ? null : onSearch,
                icon: busy
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.search_rounded),
                label: const Text('بحث'),
              ),
            ],
          ),
          if (results.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: Card(
                color: AppColors.cardHigh,
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final r in results)
                      ListTile(
                        dense: true,
                        title: Text(r.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                        onTap: () => onPick(r),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('boundary-offline-banner'),
      width: double.infinity,
      color: AppColors.warning.withValues(alpha: 0.18),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: const Text(
        'تعذّر تحميل الخريطة (لا يوجد اتصال بالإنترنت أو الخدمة غير متاحة). يمكنك متابعة الرسم، أو الرجوع إلى المخطط.',
        style: TextStyle(color: AppColors.warning),
      ),
    );
  }
}

class _BottomPanel extends StatelessWidget {
  const _BottomPanel({
    required this.points,
    required this.measure,
    required this.problem,
    required this.landType,
    required this.onLandType,
    required this.canDeleteVertex,
    required this.onDeleteVertex,
    required this.onClear,
    required this.onReview,
    required this.saving,
  });

  final int points;
  final BoundaryMeasure? measure;
  final String? problem;
  final LandType landType;
  final ValueChanged<LandType> onLandType;
  final bool canDeleteVertex;
  final VoidCallback onDeleteVertex;
  final VoidCallback? onClear;
  final VoidCallback? onReview;
  final bool saving;

  @override
  Widget build(BuildContext context) {
    final m = measure;
    return Container(
      color: AppColors.card,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (m != null)
              Text(
                'المساحة: ${areaText(m.areaM2)} · الرؤوس: $points',
                key: const ValueKey('boundary-area'),
                style: const TextStyle(color: AppColors.accent, fontWeight: FontWeight.w700),
              )
            else
              Text(
                problem ?? '',
                key: const ValueKey('boundary-error'),
                style: TextStyle(color: points < Geo.minVertices ? AppColors.textSecondary : AppColors.danger),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final t in LandType.values)
                  ChoiceChip(
                    key: ValueKey('land-${t.apiName}'),
                    label: Text(t.labelAr),
                    selected: landType == t,
                    onSelected: (_) => onLandType(t),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('boundary-delete-vertex'),
                  onPressed: canDeleteVertex ? onDeleteVertex : null,
                  icon: const Icon(Icons.remove_circle_outline_rounded),
                  label: const Text('حذف الرأس'),
                ),
                OutlinedButton(
                  key: const ValueKey('boundary-clear'),
                  onPressed: onClear,
                  child: const Text('مسح الكل'),
                ),
                FilledButton(
                  key: const ValueKey('boundary-review'),
                  onPressed: onReview,
                  child: saving
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('مراجعة وحفظ'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

String areaText(double m2) {
  final hectares = m2 / 10000;
  final m = m2 == m2.roundToDouble() ? m2.round().toString() : m2.toStringAsFixed(1);
  return '$m م² (${hectares.toStringAsFixed(hectares < 1 ? 3 : 2)} هكتار)';
}

/// The numbers the user must see and confirm before the boundary is saved.
class _ConfirmSheet extends StatefulWidget {
  const _ConfirmSheet({required this.zone, required this.preview, required this.landType});

  final Zone zone;
  final BoundaryPreview preview;
  final LandType landType;

  @override
  State<_ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends State<_ConfirmSheet> {
  bool _useCenter = false; // never on by default: the system location changes only when the user says so

  String _liters(double? v) => v == null ? 'غير متاح' : '${v.toStringAsFixed(1)} لتر/يوم';

  @override
  Widget build(BuildContext context) {
    final p = widget.preview;
    final suggestion = p.locationSuggestion;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('تأكيد الحدود', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 12),
            GlowCard(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('نوع الأرض: ${widget.landType.labelAr}'),
                  const SizedBox(height: 6),
                  Text('المساحة المحسوبة: ${areaText(p.areaM2)}',
                      key: const ValueKey('confirm-area'), style: const TextStyle(fontWeight: FontWeight.w700)),
                  Text('المحيط: ${p.perimeterM.toStringAsFixed(1)} م'),
                  Text('المساحة الحالية للمجموعة: ${areaText(widget.zone.areaM2)}'),
                  const Divider(height: 20),
                  Text('الاحتياج المائي اليومي (تقدير)', style: const TextStyle(fontWeight: FontWeight.w700)),
                  if (p.current != null) Text('الآن: ${_liters(p.current!.dailyLiters)}', key: const ValueKey('confirm-water-old')),
                  Text('بعد الحفظ: ${_liters(p.projected.dailyLiters)}',
                      key: const ValueKey('confirm-water-new'), style: const TextStyle(color: AppColors.accent)),
                  for (final w in p.projected.warnings)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(w, style: const TextStyle(color: AppColors.warning, fontSize: 12)),
                    ),
                  const SizedBox(height: 6),
                  Text(p.noteAr, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
                ],
              ),
            ),
            if (suggestion.differs) ...[
              const SizedBox(height: 10),
              GlowCard(
                padding: const EdgeInsets.all(12),
                child: SwitchListTile(
                  key: const ValueKey('boundary-use-center'),
                  contentPadding: EdgeInsets.zero,
                  value: _useCenter,
                  onChanged: (v) => setState(() => _useCenter = v),
                  title: const Text('استخدمه كموقع النظام؟'),
                  subtitle: Text(
                    'مركز الأرض يبعد ${suggestion.distanceKm.toStringAsFixed(1)} كم عن موقع النظام الحالي'
                    '${suggestion.currentName == null ? '' : ' (${suggestion.currentName})'}. '
                    'الموقع يحدد توقعات الطقس. لن يتغير إلا إذا فعّلت هذا الخيار.',
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('boundary-back'),
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('رجوع'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('boundary-confirm'),
                    onPressed: () => Navigator.of(context).pop(_Confirmation(useCenter: _useCenter)),
                    child: const Text('تأكيد وحفظ'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
