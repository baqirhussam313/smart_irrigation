import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show Color, Matrix4;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../app/theme.dart';
import '../core/aerial.dart';
import '../core/geo.dart';
import '../models/field_map.dart';
import '../models/irrigation_elements.dart';
import '../models/moisture_heatmap.dart';

/// The land maps inside the sustainability PDF. Drawn from the user's own data only (the boundary, the sensors and pumps
/// that sit inside it, the sprinklers and drip lines, the moisture estimate and, only if the user uploaded one, their
/// own aerial photo) on a plain white background. No OpenStreetMap tile is fetched, copied or embedded, no raw
/// coordinate is printed, and nothing here reaches a pump, an irrigation decision or the AI advisor.

/// One zone with a boundary, as the PDF draws it.
class ReportZoneMap {
  const ReportZoneMap({required this.zone, this.plan, this.heat});

  final MapZoneItem zone;
  final IrrigationPlan? plan;

  /// Only drawn when it is [MoistureHeatmap.available] with a grid.
  final MoistureHeatmap? heat;
}

class ReportMapData {
  const ReportMapData({this.zones = const [], this.withoutBoundary = const [], this.aerial, this.unavailable = false});

  /// The map could not be loaded: the report says so instead of leaving the section out silently.
  const ReportMapData.unavailable() : this(unavailable: true);

  final List<ReportZoneMap> zones;

  /// Names of the zones that have no boundary and so get no drawing.
  final List<String> withoutBoundary;
  final AerialImage? aerial;
  final bool unavailable;

  bool get isEmpty => !unavailable && zones.isEmpty && withoutBoundary.isEmpty;
}

/// Metres to PDF points for one zone's drawing: the land's bounding box fitted into the frame, north up.
class ReportProjection {
  ReportProjection(List<GeoPoint> ring, {double maxWidth = 500, double maxHeight = 300, this.padding = 14})
      : plane = Geo.planeAround(GeoPoint(
          (ring.map((p) => p.latitude).reduce(math.min) + ring.map((p) => p.latitude).reduce(math.max)) / 2,
          (ring.map((p) => p.longitude).reduce(math.min) + ring.map((p) => p.longitude).reduce(math.max)) / 2,
        )) {
    final xy = [for (final p in ring) plane.toXy(p)];
    _minX = xy.map((p) => p.$1).reduce(math.min);
    _minY = xy.map((p) => p.$2).reduce(math.min);
    final landW = math.max(xy.map((p) => p.$1).reduce(math.max) - _minX, 1.0);
    final landH = math.max(xy.map((p) => p.$2).reduce(math.max) - _minY, 1.0);
    scale = math.min((maxWidth - 2 * padding) / landW, (maxHeight - 2 * padding) / landH);
    width = landW * scale + 2 * padding;
    height = landH * scale + 2 * padding;
  }

  final Plane plane;
  final double padding;
  late final double _minX;
  late final double _minY;

  /// PDF points per metre.
  late final double scale;
  late final double width;
  late final double height;

  double get metersPerPoint => 1 / scale;

  /// The point in the drawing (PDF space: the origin is the bottom-left corner, y grows northwards).
  PdfPoint at(GeoPoint p) {
    final xy = plane.toXy(p);
    return PdfPoint(padding + (xy.$1 - _minX) * scale, padding + (xy.$2 - _minY) * scale);
  }

  /// A round scale bar no wider than a quarter of the land: its length in metres and in points.
  ({double meters, double points}) scaleBar() {
    final target = (width - 2 * padding) * 0.25 * metersPerPoint;
    final magnitude = math.pow(10, (math.log(target) / math.ln10).floor()).toDouble();
    var meters = magnitude;
    for (final step in [1.0, 2.0, 5.0]) {
      if (step * magnitude <= target) meters = step * magnitude;
    }
    return (meters: meters, points: meters * scale);
  }
}

/// The words of the section, kept apart so a test can check them (and that none of them is a coordinate).
abstract final class ReportMapText {
  static const title = 'مخطط الأراضي';
  static const notSatellite = 'مخطط مرسوم من بيانات المستخدم، وليس صورة أقمار صناعية.';
  static const advisory = 'الرسم تقريبي للعرض والتقدير فقط، ولا يؤثر على أوامر المضخات ولا على قرارات الري.';
  static const unavailable = 'تعذّر تحميل بيانات الخريطة، فلم يُضمَّن المخطط في هذا التقرير.';
  static const scale = 'مقياس الرسم التقريبي';
  static const aerial = 'الصورة الجوية الظاهرة تحت المخطط رفعها المستخدم بنفسه، وهي محفوظة على جهازه.';
  static const aerialFailed = 'تعذّر إدراج الصورة الجوية، فرُسم المخطط بدونها.';
  static const estimateElements = 'تقدير من مواصفات أدخلها المستخدم';

  static String withoutBoundary(List<String> names) =>
      'مجموعات بلا حدود لم يُرسم لها مخطط (ارسم حدودها من تعديل المجموعة): ${names.join('، ')}.';

  static String zoneTitle(String name) => 'مخطط: $name';

  static String zoneFacts({
    required double areaM2,
    required int sensors,
    required int pumps,
    required int unplaced,
    int sprinklers = 0,
    int dripLines = 0,
  }) {
    final parts = [
      'المساحة التقريبية: ${areaM2.round()} م²',
      'حساسات: $sensors',
      'مضخات: $pumps',
      if (unplaced > 0) 'عناصر بلا موقع حقيقي (غير مرسومة): $unplaced',
      if (sprinklers > 0) 'مرشّات: $sprinklers',
      if (dripLines > 0) 'خطوط تقطير: $dripLines',
    ];
    return parts.join(' · ');
  }

  static String heatUsed(MoistureHeatmap heat) =>
      'حساسات الرطوبة المستخدمة: ${heat.sensorsUsed}. الخلايا الباهتة تبعد أكثر من ${heat.farDistanceM.round()} م عن أي حساس.';

  static String heatUnavailable(String? reason) => 'لم تُرسم طبقة الرطوبة: ${reason ?? 'لا تكفي القراءات'}';
}

/// Builds the section's widgets. [pdf] and [fontData] are only needed to draw the aerial photo and the little numbers on
/// the sensor and pump marks, and both are optional: without them those parts are simply left out.
class ReportMapBuilder {
  ReportMapBuilder({
    required this.sectionTitle,
    this.pdf,
    this.fontData,
    this.maxWidth = 500,
    this.maxHeight = 300,
  });

  final pw.Widget Function(String) sectionTitle;
  final PdfDocument? pdf;
  final ByteData? fontData;
  final double maxWidth;
  final double maxHeight;

  static const _ink = PdfColor.fromInt(0xFF1B7F12);
  static const _grey = PdfColor.fromInt(0xFF666666);

  static PdfColor _pdf(Color c) => PdfColor(c.r, c.g, c.b);

  PdfFont? _numbersFont;
  bool _aerialFailed = false;
  PdfImage? _aerialImage;
  bool _aerialTried = false;

  PdfFont? get _font {
    if (_numbersFont == null && pdf != null && fontData != null) {
      try {
        _numbersFont = PdfTtfFont(pdf!, fontData!);
      } catch (_) {
        _numbersFont = null;
      }
    }
    return _numbersFont;
  }

  PdfImage? _aerial(AerialImage? aerial) {
    if (aerial == null || pdf == null) return null;
    if (!_aerialTried) {
      _aerialTried = true;
      try {
        _aerialImage = PdfImage.file(pdf!, bytes: Uint8List.fromList(aerial.bytes));
      } catch (_) {
        _aerialFailed = true;
      }
    }
    return _aerialImage;
  }

  List<pw.Widget> build(ReportMapData data) {
    if (data.isEmpty) return const [];
    final out = <pw.Widget>[
      sectionTitle(ReportMapText.title),
      pw.SizedBox(height: 4),
      pw.Text(ReportMapText.notSatellite, style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
      pw.Text(ReportMapText.advisory, style: const pw.TextStyle(fontSize: 9, color: _grey)),
      pw.SizedBox(height: 8),
    ];
    if (data.unavailable) {
      out.add(pw.Text(ReportMapText.unavailable, style: const pw.TextStyle(color: _grey)));
      return out;
    }
    for (final z in data.zones) {
      out.add(_zoneBlock(z, data.aerial));
      out.add(pw.SizedBox(height: 16));
    }
    if (data.withoutBoundary.isNotEmpty) {
      out.add(pw.Text(ReportMapText.withoutBoundary(data.withoutBoundary), style: const pw.TextStyle(color: _grey)));
    }
    if (_aerialFailed) {
      out.add(pw.SizedBox(height: 4));
      out.add(pw.Text(ReportMapText.aerialFailed, style: const pw.TextStyle(fontSize: 9, color: _grey)));
    }
    return out;
  }

  // ---------------------------------------------------------------- one zone

  bool _placed(GeoPoint? p, List<GeoPoint> ring) => p != null && Geo.contains(ring, p);

  pw.Widget _zoneBlock(ReportZoneMap z, AerialImage? aerial) {
    final zone = z.zone;
    final ring = zone.boundary!;
    final proj = ReportProjection(ring, maxWidth: maxWidth, maxHeight: maxHeight);
    final sensors = [for (final s in zone.sensors) if (_placed(s.geo, ring)) s];
    final pumps = [for (final p in zone.pumps) if (_placed(p.geo, ring)) p];
    final unplaced = zone.sensors.length - sensors.length + zone.pumps.length - pumps.length;
    final elements = [...?z.plan?.elements.where((e) => !e.outsideBoundary)];
    final sprinklers = [for (final e in elements) if (e.isSprinkler && e.center != null) e];
    final lines = [for (final e in elements) if (!e.isSprinkler && (e.points?.length ?? 0) >= 2) e];
    final heat = z.heat != null && z.heat!.available && z.heat!.grid != null ? z.heat : null;

    // The aerial photo is drawn only where it overlaps this land's frame.
    // (the photo is put into the PDF only then, so a photo far from every zone adds nothing to the file)
    final image = aerial != null && pdf != null && _overlaps(proj, aerial.placement) ? _aerial(aerial) : null;
    final aerialShown = image != null;

    final font = _font;
    final marks = <({PdfPoint at, String label, Color fill, bool square, bool darkText})>[
      for (var i = 0; i < sensors.length; i++)
        (
          at: proj.at(sensors[i].geo!),
          label: '${i + 1}',
          fill: sensors[i].online ? AppColors.water : AppColors.danger,
          square: false,
          darkText: true,
        ),
      for (var i = 0; i < pumps.length; i++)
        (
          at: proj.at(pumps[i].geo!),
          label: '${i + 1}',
          fill: pumps[i].running ? AppColors.accent : AppColors.textMuted,
          square: true,
          darkText: pumps[i].running,
        ),
    ];

    void paint(PdfGraphics g, PdfPoint size) {
      g.saveContext();
      g.drawRect(0, 0, size.x, size.y);
      g.clipPath();
      g.setFillColor(PdfColors.white);
      g.drawRect(0, 0, size.x, size.y);
      g.fillPath();

      if (aerialShown) _paintAerial(g, image, proj, aerial!);
      if (heat != null) _paintHeat(g, proj, heat);

      void outline() {
        for (var i = 0; i < ring.length; i++) {
          final p = proj.at(ring[i]);
          i == 0 ? g.moveTo(p.x, p.y) : g.lineTo(p.x, p.y);
        }
        g.closePath();
      }

      g.saveContext();
      g.setGraphicState(const PdfGraphicState(opacity: 0.1));
      g.setFillColor(_ink);
      outline();
      g.fillPath();
      g.restoreContext();

      final water = _pdf(AppColors.water);
      for (final e in sprinklers) {
        final c = proj.at(e.center!);
        final r = (e.radiusM ?? 1) * proj.scale;
        g.saveContext();
        g.setGraphicState(const PdfGraphicState(opacity: 0.22));
        g.setFillColor(water);
        g.drawEllipse(c.x, c.y, r, r);
        g.fillPath();
        g.restoreContext();
        g.setStrokeColor(water);
        g.setLineWidth(1.2);
        g.drawEllipse(c.x, c.y, r, r);
        g.strokePath();
      }
      g.setStrokeColor(water);
      g.setLineWidth(2.4);
      for (final e in lines) {
        for (var i = 0; i < e.points!.length; i++) {
          final p = proj.at(e.points![i]);
          i == 0 ? g.moveTo(p.x, p.y) : g.lineTo(p.x, p.y);
        }
        g.strokePath();
      }

      g.setStrokeColor(_ink);
      g.setLineWidth(2);
      outline();
      g.strokePath();

      for (final m in marks) {
        const r = 6.0;
        g.setFillColor(_pdf(m.fill));
        g.setStrokeColor(PdfColors.white);
        g.setLineWidth(1);
        m.square ? g.drawRect(m.at.x - r, m.at.y - r, 2 * r, 2 * r) : g.drawEllipse(m.at.x, m.at.y, r, r);
        g.fillAndStrokePath();
        if (font != null) {
          g.setFillColor(m.darkText ? _pdf(AppColors.onAccent) : PdfColors.white);
          g.drawString(font, 7.5, m.label, m.at.x - 2.1 * m.label.length, m.at.y - 2.7);
        }
      }
      g.restoreContext();
    }

    final bar = proj.scaleBar();
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Text(ReportMapText.zoneTitle(zone.name), style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold)),
        pw.Text(
          ReportMapText.zoneFacts(
            areaM2: Geo.geodesicAreaM2(ring),
            sensors: sensors.length,
            pumps: pumps.length,
            unplaced: unplaced,
            sprinklers: sprinklers.length,
            dripLines: lines.length,
          ),
          style: const pw.TextStyle(fontSize: 9, color: _grey),
        ),
        pw.SizedBox(height: 6),
        pw.Container(
          width: proj.width,
          height: proj.height,
          decoration: pw.BoxDecoration(border: pw.Border.all(color: PdfColors.grey500, width: 0.7)),
          child: pw.CustomPaint(size: PdfPoint(proj.width, proj.height), painter: paint),
        ),
        pw.SizedBox(height: 6),
        pw.Row(
          children: [
            pw.Text(ReportMapText.scale, style: const pw.TextStyle(fontSize: 9)),
            pw.SizedBox(width: 6),
            pw.Container(width: bar.points, height: 4, color: PdfColors.black),
            pw.SizedBox(width: 4),
            pw.Text('${bar.meters >= 1 ? bar.meters.round() : bar.meters} م', style: const pw.TextStyle(fontSize: 9)),
          ],
        ),
        pw.SizedBox(height: 6),
        _legend(
          hasSensors: sensors.isNotEmpty,
          hasOffline: sensors.any((s) => !s.online),
          hasPumps: pumps.isNotEmpty,
          hasSprinklers: sprinklers.isNotEmpty,
          hasLines: lines.isNotEmpty,
          heat: heat,
        ),
        if (sensors.isNotEmpty)
          pw.Text('الحساسات (دوائر مرقّمة): ${_numbered([for (final s in sensors) s.name])}', style: const pw.TextStyle(fontSize: 9)),
        if (pumps.isNotEmpty)
          pw.Text('المضخات (مربعات مرقّمة): ${_numbered([for (final p in pumps) p.name])}', style: const pw.TextStyle(fontSize: 9)),
        if (elements.isNotEmpty)
          pw.Text(
            '${z.plan?.labelAr ?? ReportMapText.estimateElements}${z.plan?.needsMultipleSessions == true ? ' — يحتاج أكثر من جلسة' : ''}',
            style: const pw.TextStyle(fontSize: 9, color: _grey),
          ),
        if (heat != null) ...[
          pw.Text(heat.labelAr, style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold)),
          pw.Text(ReportMapText.heatUsed(heat), style: const pw.TextStyle(fontSize: 9, color: _grey)),
        ] else if (z.heat != null && !z.heat!.available)
          pw.Text(ReportMapText.heatUnavailable(z.heat!.messageAr), style: const pw.TextStyle(fontSize: 9, color: _grey)),
        if (aerialShown) pw.Text(ReportMapText.aerial, style: const pw.TextStyle(fontSize: 9, color: _grey)),
      ],
    );
  }

  static String _numbered(List<String> names) => [for (var i = 0; i < names.length; i++) '${i + 1}) ${names[i]}'].join('، ');

  /// True when the photo's frame and this drawing's frame share some area (compared in metres).
  bool _overlaps(ReportProjection proj, AerialPlacement placement) {
    final pts = [for (final c in placement.corners) proj.at(c)];
    final minX = pts.map((p) => p.x).reduce(math.min), maxX = pts.map((p) => p.x).reduce(math.max);
    final minY = pts.map((p) => p.y).reduce(math.min), maxY = pts.map((p) => p.y).reduce(math.max);
    return maxX > 0 && minX < proj.width && maxY > 0 && minY < proj.height;
  }

  void _paintAerial(PdfGraphics g, PdfImage image, ReportProjection proj, AerialImage aerial) {
    // The photo's unit square (bottom-left to top-right) mapped onto its three pinned corners.
    final bl = proj.at(aerial.placement.bottomLeft);
    final br = proj.at(aerial.placement.bottomRight);
    final tl = proj.at(aerial.placement.topLeft);
    g.saveContext();
    g.setGraphicState(PdfGraphicState(opacity: aerial.opacity));
    g.setTransform(Matrix4(br.x - bl.x, br.y - bl.y, 0, 0, tl.x - bl.x, tl.y - bl.y, 0, 0, 0, 0, 1, 0, bl.x, bl.y, 0, 1));
    g.drawImage(image, 0, 0, 1, 1);
    g.restoreContext();
  }

  void _paintHeat(PdfGraphics g, ReportProjection proj, MoistureHeatmap heat) {
    final grid = heat.grid!;
    final dLat = (grid.north - grid.south) / grid.ny, dLon = (grid.east - grid.west) / grid.nx;
    for (final far in [false, true]) {
      g.saveContext();
      g.setGraphicState(PdfGraphicState(opacity: far ? HeatPalette.farAlpha : HeatPalette.alpha));
      for (final run in HeatPalette.runs(grid)) {
        if (run.far != far) continue;
        final south = grid.south + run.row * dLat;
        final sw = proj.at(GeoPoint(south, grid.west + run.from * dLon));
        final ne = proj.at(GeoPoint(south + dLat, grid.west + run.to * dLon));
        g.setFillColor(_pdf(HeatPalette.colorOf((run.bucket + 0.5) * HeatPalette.step, heat.thresholds)));
        g.drawRect(sw.x, sw.y, ne.x - sw.x + 0.3, ne.y - sw.y + 0.3); // a hair of overlap: no white seams between runs
        g.fillPath();
      }
      g.restoreContext();
    }
  }

  // ---------------------------------------------------------------- the colour key

  pw.Widget _swatch({
    PdfColor? fill,
    PdfColor? border,
    bool round = false,
    double w = 9,
    double h = 9,
  }) =>
      pw.Container(
        width: w,
        height: h,
        decoration: pw.BoxDecoration(
          color: fill,
          border: border == null ? null : pw.Border.all(color: border, width: 1.2),
          shape: round ? pw.BoxShape.circle : pw.BoxShape.rectangle,
        ),
      );

  pw.Widget _item(pw.Widget swatch, String text) => pw.Row(
        mainAxisSize: pw.MainAxisSize.min,
        children: [swatch, pw.SizedBox(width: 4), pw.Text(text, style: const pw.TextStyle(fontSize: 9))],
      );

  pw.Widget _legend({
    required bool hasSensors,
    required bool hasOffline,
    required bool hasPumps,
    required bool hasSprinklers,
    required bool hasLines,
    required MoistureHeatmap? heat,
  }) {
    final water = _pdf(AppColors.water);
    final t = heat?.thresholds;
    String pct(double v) => v == v.roundToDouble() ? '${v.round()}' : '$v';
    return pw.Wrap(
      spacing: 14,
      runSpacing: 4,
      children: [
        _item(_swatch(border: _ink, w: 14, h: 9), 'حدود الأرض'),
        if (hasSensors) _item(_swatch(fill: water, round: true), 'حساس متصل'),
        if (hasOffline) _item(_swatch(fill: _pdf(AppColors.danger), round: true), 'حساس غير متصل'),
        if (hasPumps) _item(_swatch(fill: _pdf(AppColors.accent)), 'مضخة تعمل'),
        if (hasPumps) _item(_swatch(fill: _pdf(AppColors.textMuted)), 'مضخة متوقفة'),
        if (hasSprinklers) _item(_swatch(fill: PdfColor(water.red, water.green, water.blue, 0.25), border: water, round: true, w: 11, h: 11), 'مدى المرشّة'),
        if (hasLines) _item(pw.Container(width: 16, height: 2.4, color: water), 'خط تقطير'),
        if (heat != null) ...[
          _item(_swatch(fill: _pdf(HeatPalette.colorOf(0, t))), t == null ? 'رطوبة منخفضة' : 'جاف (أقل من ${pct(t.moistureMin)}%)'),
          _item(
            _swatch(fill: _pdf(HeatPalette.colorOf(t?.moistureTarget ?? 50, t))),
            t == null ? 'رطوبة متوسطة' : 'جيد (${pct(t.moistureMin)}% إلى ${pct(t.wetAbove)}%)',
          ),
          _item(_swatch(fill: _pdf(HeatPalette.colorOf(100, t))), t == null ? 'رطوبة عالية' : 'رطب (أكثر من ${pct(t.wetAbove)}%)'),
        ],
      ],
    );
  }
}
