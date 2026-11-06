import 'dart:math';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/geo.dart';
import '../core/map_geometry.dart';
import '../models/field_map.dart';
import '../models/irrigation_elements.dart';
import '../providers/elements_provider.dart';
import '../providers/map_provider.dart';

/// Colour of a zone by its soil moisture. The same colours are in the legend.
Color moistureColor(MoistureState state) => switch (state) {
      MoistureState.dry => AppColors.warning,
      MoistureState.ok => AppColors.accent,
      MoistureState.wet => AppColors.water,
      MoistureState.unknown => AppColors.textMuted,
    };

/// Map fractions <-> pixels. In an RTL layout the map starts at the right edge, so the first zone sits at the top right.
class MapTransform {
  const MapTransform(this.size, {required this.rtl});

  final Size size;
  final bool rtl;

  Offset toPx(Offset f) => Offset((rtl ? 1 - f.dx : f.dx) * size.width, f.dy * size.height);
  Offset toFrac(Offset px) => Offset(rtl ? 1 - px.dx / size.width : px.dx / size.width, px.dy / size.height);
  Rect rectToPx(Rect f) => Rect.fromPoints(toPx(f.topLeft), toPx(f.bottomRight));
}

/// One zone ready to draw: its rectangle and the places of its sensors and pumps, in map fractions. A zone with a
/// real boundary also carries it, its irrigation elements and the real positions of its sensors and pumps, so the
/// plan draws the land's true shape instead of a plain rectangle.
class DrawZone {
  DrawZone({
    required this.zone,
    required this.rect,
    required this.sensorPoints,
    required this.pumpPoints,
    this.elements = const [],
    this.useGeo = false,
  });

  final MapZoneItem zone;
  final Rect rect;
  final Map<int, Offset> sensorPoints;
  final Map<int, Offset> pumpPoints;
  final List<IrrigationElement> elements;

  /// Draw sensors and pumps at their real positions inside the shape (not while the 2D positions are being edited).
  final bool useGeo;

  List<GeoPoint>? get ring => zone.hasBoundary ? zone.boundary : null;

  static Offset _inside(Rect r, Offset rel) => Offset(r.left + rel.dx * r.width, r.top + rel.dy * r.height);

  factory DrawZone.of(MapProvider provider, MapZoneItem zone, Rect rect, {List<IrrigationElement> elements = const []}) =>
      DrawZone(
        zone: zone,
        rect: rect,
        sensorPoints: {for (final s in zone.sensors) s.id: _inside(rect, provider.sensorPos(zone, s))},
        pumpPoints: {for (final p in zone.pumps) p.id: _inside(rect, provider.pumpPos(zone, p))},
        elements: elements,
        useGeo: !provider.editing,
      );
}

const double kItemRadius = 13;
const double kHandleRadius = 11;

/// Draws the field: a coloured rectangle per zone with its sensors, pumps and status marks.
class FieldMapPainter extends CustomPainter {
  FieldMapPainter({required this.zones, required this.rtl, required this.editing, this.selectedZoneId});

  final List<DrawZone> zones;
  final bool rtl;
  final bool editing;
  final int? selectedZoneId;

  @override
  void paint(Canvas canvas, Size size) {
    final t = MapTransform(size, rtl: rtl);
    _grid(canvas, size);
    for (final d in zones) {
      _zone(canvas, t, d);
    }
  }

  void _grid(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = AppColors.outline.withValues(alpha: 0.35)
      ..strokeWidth = 1;
    for (var i = 1; i < 10; i++) {
      canvas.drawLine(Offset(size.width * i / 10, 0), Offset(size.width * i / 10, size.height), paint);
      canvas.drawLine(Offset(0, size.height * i / 10), Offset(size.width, size.height * i / 10), paint);
    }
  }

  void _zone(Canvas canvas, MapTransform t, DrawZone d) {
    final zone = d.zone;
    final px = t.rectToPx(d.rect);
    final color = moistureColor(zone.moistureState);
    final rrect = RRect.fromRectAndRadius(px, const Radius.circular(10));
    final stopped = zone.emergencyStop.active;
    final selected = editing && d.zone.zoneId == selectedZoneId;
    final outline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stopped || selected ? 3 : 1.6
      ..color = stopped ? AppColors.danger : (selected ? AppColors.textPrimary : color);
    final ring = d.ring;
    final fit = ring == null ? null : ShapeFit.fit(ring, px);
    if (fit == null) {
      canvas.drawRRect(rrect, Paint()..color = color.withValues(alpha: 0.22));
      canvas.drawRRect(rrect, outline);
    } else {
      // The rectangle stays as a faint frame (it is what moves and resizes in edit mode); the land is the polygon.
      canvas.drawRRect(rrect, Paint()..color = color.withValues(alpha: 0.05));
      canvas.drawRRect(
        rrect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = selected ? 2 : 1
          ..color = (selected ? AppColors.textPrimary : AppColors.outline).withValues(alpha: 0.6),
      );
      final shape = Path()..addPolygon(fit.polygon, true);
      canvas.drawPath(shape, Paint()..color = (stopped ? AppColors.danger : color).withValues(alpha: 0.25));
      canvas.drawPath(shape, outline..strokeWidth = stopped ? 3 : 2.2);
      canvas.save();
      canvas.clipPath(shape);
      _elements(canvas, fit, d.elements);
      canvas.restore();
    }

    // Marks along the top edge, from the reading side: emergency stop, critical alert, alert count.
    var markX = rtl ? px.right - 6 : px.left + 6;
    final step = rtl ? -1.0 : 1.0;
    final markY = px.top + 6;
    double advance(double w) => markX += step * (w + 4);
    Offset at(double w) => Offset(rtl ? markX - w : markX, markY);

    if (stopped) {
      final label = px.width > 130 ? 'إيقاف طوارئ' : null;
      final w = _chip(canvas, at(label == null ? 22 : 92), Icons.stop_circle_rounded, AppColors.danger, label, filled: true);
      advance(w);
    }
    if (zone.criticalAlert) {
      final w = _chip(canvas, at(22), Icons.warning_amber_rounded, AppColors.warning, null, filled: false);
      advance(w);
    }
    if (zone.activeAlerts > 0) {
      final w = _chip(canvas, at(30), Icons.notifications_active_rounded, AppColors.textSecondary, '${zone.activeAlerts}', filled: false);
      advance(w);
    }

    // Name and moisture in the middle.
    final moisture = zone.moisture == null ? '—' : '${zone.moisture!.round()}%';
    _text(canvas, zone.name, Offset(px.left + 6, px.center.dy - 16), px.width - 12, 12.5, AppColors.textPrimary, bold: true);
    _text(canvas, '${zone.moistureState.labelAr} · $moisture', Offset(px.left + 6, px.center.dy + 2), px.width - 12, 11, color);

    Offset place(GeoPoint? geo, Offset fraction) =>
        fit != null && d.useGeo && geo != null ? fit.at(geo) : t.toPx(fraction);
    for (final s in zone.sensors) {
      _sensor(canvas, place(s.geo, d.sensorPoints[s.id]!), s);
    }
    for (final p in zone.pumps) {
      _pump(canvas, place(p.geo, d.pumpPoints[p.id]!), p);
    }
    if (editing) {
      final handle = t.toPx(d.rect.bottomRight);
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromCenter(center: handle, width: kHandleRadius * 2, height: kHandleRadius * 2), const Radius.circular(4)),
        Paint()..color = AppColors.accent,
      );
      _icon(canvas, Icons.open_in_full_rounded, handle, 14, AppColors.onAccent);
    }
  }

  /// Sprinklers as their coverage circle (radius to scale) and drip lines as lines, clipped to the land.
  void _elements(Canvas canvas, ShapeFit fit, List<IrrigationElement> elements) {
    final fill = Paint()..color = AppColors.water.withValues(alpha: 0.18);
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = AppColors.water;
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round
      ..color = AppColors.water;
    for (final e in elements) {
      if (e.outsideBoundary) continue;
      if (e.isSprinkler && e.center != null && e.radiusM != null) {
        final c = fit.at(e.center!);
        final r = e.radiusM! * fit.pxPerMeter;
        canvas.drawCircle(c, r, fill);
        canvas.drawCircle(c, r, ring);
        canvas.drawCircle(c, 2.5, Paint()..color = AppColors.water);
      } else if (!e.isSprinkler && (e.points?.length ?? 0) >= 2) {
        canvas.drawPath(Path()..addPolygon([for (final p in e.points!) fit.at(p)], false), line);
      }
    }
  }

  void _sensor(Canvas canvas, Offset c, MapSensorItem s) {
    final color = s.online ? AppColors.textPrimary : AppColors.textMuted;
    canvas.drawCircle(c, kItemRadius, Paint()..color = AppColors.card);
    canvas.drawCircle(c, kItemRadius, Paint()..style = PaintingStyle.stroke..strokeWidth = 1.5..color = s.online ? AppColors.water : AppColors.danger);
    _icon(canvas, s.online ? Icons.sensors_rounded : Icons.sensors_off_rounded, c, 16, color);
  }

  void _pump(Canvas canvas, Offset c, MapPumpItem p) {
    final icon = p.kind == 'fertilizer' ? Icons.science_rounded : Icons.water_drop_rounded;
    if (p.running) {
      canvas.drawCircle(c, kItemRadius + 5, Paint()..color = AppColors.accent.withValues(alpha: 0.25));
      canvas.drawCircle(c, kItemRadius, Paint()..color = AppColors.accent);
      _icon(canvas, icon, c, 16, AppColors.onAccent);
    } else {
      canvas.drawCircle(c, kItemRadius, Paint()..color = AppColors.card);
      canvas.drawCircle(c, kItemRadius, Paint()..style = PaintingStyle.stroke..strokeWidth = 1.5..color = AppColors.textMuted);
      _icon(canvas, icon, c, 16, AppColors.textSecondary);
    }
  }

  /// A small status mark; returns its width.
  double _chip(Canvas canvas, Offset topLeft, IconData icon, Color color, String? label, {required bool filled}) {
    final tp = label == null ? null : _painter(label, 11, filled ? Colors.white : color, bold: true);
    final double width = 22.0 + (tp == null ? 0.0 : tp.width + 6);
    final rect = Rect.fromLTWH(topLeft.dx, topLeft.dy, width, 22);
    final rr = RRect.fromRectAndRadius(rect, const Radius.circular(11));
    canvas.drawRRect(rr, Paint()..color = filled ? color : AppColors.card);
    if (!filled) canvas.drawRRect(rr, Paint()..style = PaintingStyle.stroke..strokeWidth = 1.4..color = color);
    final iconCenter = Offset(rtl ? rect.right - 11 : rect.left + 11, rect.center.dy);
    _icon(canvas, icon, iconCenter, 16, filled ? Colors.white : color);
    if (tp != null) {
      final x = rtl ? rect.right - 22 - tp.width : rect.left + 22;
      tp.paint(canvas, Offset(x, rect.center.dy - tp.height / 2));
    }
    return width;
  }

  TextPainter _painter(String text, double size, Color color, {bool bold = false, double maxWidth = double.infinity}) {
    return TextPainter(
      text: TextSpan(text: text, style: TextStyle(fontSize: size, color: color, fontWeight: bold ? FontWeight.w700 : FontWeight.w500)),
      textDirection: TextDirection.rtl,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: max(0, maxWidth));
  }

  void _text(Canvas canvas, String text, Offset topLeft, double maxWidth, double size, Color color, {bool bold = false}) {
    final tp = _painter(text, size, color, bold: bold, maxWidth: maxWidth);
    // Centred in the available width, whichever way the text runs.
    tp.paint(canvas, Offset(topLeft.dx + (maxWidth - tp.width) / 2, topLeft.dy));
  }

  void _icon(Canvas canvas, IconData icon, Offset center, double size, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(icon.codePoint),
        style: TextStyle(fontSize: size, fontFamily: icon.fontFamily, package: icon.fontPackage, color: color),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant FieldMapPainter old) => true;
}

enum _DragKind { zone, resize, sensor, pump }

class _Drag {
  _Drag(this.kind, this.zoneId, {this.itemId, this.grab = Offset.zero});

  final _DragKind kind;
  final int zoneId;
  final int? itemId;
  final Offset grab;
}

/// The interactive map: draws the field and, in edit mode, drags and resizes zones and drags sensors and pumps.
class FieldMapView extends StatefulWidget {
  const FieldMapView({super.key, required this.onOpenZone});

  final void Function(int zoneId) onOpenZone;

  @override
  State<FieldMapView> createState() => _FieldMapViewState();
}

class _FieldMapViewState extends State<FieldMapView> {
  _Drag? _drag;

  @override
  void initState() {
    super.initState();
    // The plan draws sprinklers and drip lines too, so it needs them even if the real map was never opened.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final elements = context.read<ElementsProvider>();
      if (context.read<MapProvider>().hasBoundaries && elements.plans.isEmpty) elements.load();
    });
  }

  List<DrawZone> _draw(MapProvider provider, [ElementsProvider? elements]) => [
        for (final z in provider.map?.zones ?? const <MapZoneItem>[])
          if (provider.rectOf(z) != null)
            DrawZone.of(provider, z, provider.rectOf(z)!,
                elements: elements?.planOf(z.zoneId)?.elements ?? const <IrrigationElement>[]),
      ];

  _Drag? _hit(List<DrawZone> zones, MapTransform t, Offset px) {
    // Sensors and pumps first (they sit on top), then a resize corner, then a zone body.
    for (final d in zones.reversed) {
      for (final s in d.zone.sensors) {
        if ((t.toPx(d.sensorPoints[s.id]!) - px).distance <= kItemRadius + 6) {
          return _Drag(_DragKind.sensor, d.zone.zoneId, itemId: s.id);
        }
      }
      for (final p in d.zone.pumps) {
        if ((t.toPx(d.pumpPoints[p.id]!) - px).distance <= kItemRadius + 6) {
          return _Drag(_DragKind.pump, d.zone.zoneId, itemId: p.id);
        }
      }
    }
    for (final d in zones.reversed) {
      if ((t.toPx(d.rect.bottomRight) - px).distance <= kHandleRadius + 8) return _Drag(_DragKind.resize, d.zone.zoneId);
    }
    for (final d in zones.reversed) {
      if (t.rectToPx(d.rect).contains(px)) {
        return _Drag(_DragKind.zone, d.zone.zoneId, grab: t.toFrac(px) - d.rect.topLeft);
      }
    }
    return null;
  }

  void _update(MapProvider provider, List<DrawZone> zones, MapTransform t, Offset px) {
    final drag = _drag;
    if (drag == null) return;
    final frac = t.toFrac(px);
    final zone = zones.where((d) => d.zone.zoneId == drag.zoneId).firstOrNull;
    if (zone == null) return;
    switch (drag.kind) {
      case _DragKind.zone:
        provider.moveZone(drag.zoneId, frac - drag.grab);
      case _DragKind.resize:
        provider.resizeZone(drag.zoneId, Size(frac.dx - zone.rect.left, frac.dy - zone.rect.top));
      case _DragKind.sensor:
        provider.moveSensor(drag.itemId!, relativeIn(zone.rect, frac));
      case _DragKind.pump:
        provider.movePump(drag.itemId!, relativeIn(zone.rect, frac));
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<MapProvider>();
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final zones = _draw(provider, context.watch<ElementsProvider>());
    final editing = provider.editing;
    final photo = provider.background;
    return AspectRatio(
      aspectRatio: 1.3,
      child: LayoutBuilder(
        builder: (context, box) {
          final size = Size(box.maxWidth, box.maxHeight);
          final t = MapTransform(size, rtl: rtl);
          return ClipRRect(
            borderRadius: AppDecorations.radiusSmall,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: editing
                  ? null
                  : (details) {
                      for (final d in zones.reversed) {
                        if (t.rectToPx(d.rect).contains(details.localPosition)) {
                          widget.onOpenZone(d.zone.zoneId);
                          return;
                        }
                      }
                    },
              onPanStart: editing
                  ? (details) {
                      _drag = _hit(zones, t, details.localPosition);
                      if (_drag != null) provider.checkpoint();
                    }
                  : null,
              onPanUpdate: editing ? (details) => _update(provider, _draw(provider), t, details.localPosition) : null,
              onPanEnd: editing ? (_) => setState(() => _drag = null) : null,
              onPanCancel: editing ? () => setState(() => _drag = null) : null,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  const ColoredBox(color: AppColors.card),
                  if (photo != null) Opacity(opacity: 0.55, child: Image.memory(photo, fit: BoxFit.cover, gaplessPlayback: true)),
                  CustomPaint(
                    key: const ValueKey('field-map-canvas'),
                    painter: FieldMapPainter(zones: zones, rtl: rtl, editing: editing, selectedZoneId: _drag?.zoneId),
                    size: size,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
