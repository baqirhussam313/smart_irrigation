import 'dart:math' as math;

import '../core/geo.dart';
import '../core/json.dart';

/// Sprinklers and drip lines drawn on a zone's land. Advisory estimates only: nothing here starts, stops or limits a
/// pump, changes a run time or reaches the AI advisor.
enum ElementKind {
  sprinkler('sprinkler', 'مرشّة'),
  dripLine('drip_line', 'خط تقطير');

  const ElementKind(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;

  static ElementKind fromApi(Object? value) =>
      ElementKind.values.firstWhere((k) => k.apiName == value, orElse: () => ElementKind.sprinkler);
}

/// The ranges the server enforces. The app checks them first for a quick Arabic message; the server stays the authority.
abstract final class ElementLimits {
  static const radiusM = (0.5, 50.0);
  static const flowLpm = (0.1, 200.0);
  static const spacingCm = (5.0, 200.0);
  static const emitterLph = (0.1, 20.0);
  static const wetWidthM = (0.1, 3.0);
  static const defaultWetWidthM = 0.4;
  static const linePoints = (2, 50);
  static const maxSprinklers = 30;
  static const maxDripLines = 10;

  static String? check(double? value, String label, (double, double) range, String unit) {
    if (value == null || !value.isFinite) return '$label: أدخل رقماً صحيحاً.';
    if (value < range.$1 || value > range.$2) {
      return '$label يجب أن يكون بين ${_g(range.$1)} و${_g(range.$2)} $unit.';
    }
    return null;
  }

  static String _g(double v) => v == v.roundToDouble() ? v.round().toString() : v.toString();

  static String? sprinkler({double? radiusM, double? flowLpm}) =>
      check(radiusM, 'نصف القطر', ElementLimits.radiusM, 'متر') ?? check(flowLpm, 'التدفق', ElementLimits.flowLpm, 'لتر/دقيقة');

  static String? dripLine({double? spacingCm, double? emitterLph, double? wetWidthM}) =>
      check(spacingCm, 'المسافة بين النقاطات', ElementLimits.spacingCm, 'سم') ??
      check(emitterLph, 'تدفق النقاطة', ElementLimits.emitterLph, 'لتر/ساعة') ??
      check(wetWidthM, 'عرض البلل', ElementLimits.wetWidthM, 'متر');
}

class IrrigationElement {
  const IrrigationElement({
    required this.id,
    required this.zoneId,
    required this.kind,
    required this.number,
    required this.outsideBoundary,
    this.center,
    this.radiusM,
    this.flowLpm,
    this.coverageAreaM2,
    this.rateMmPerH,
    this.points,
    this.spacingCm,
    this.emitterLph,
    this.wetWidthM,
    this.lengthM,
    this.emitters,
    this.lineFlowLph,
    this.wettedAreaM2,
  });

  final int id;
  final int zoneId;
  final ElementKind kind;

  /// 1.. within its kind, in the order they were added.
  final int number;

  /// No longer inside the zone's current boundary: left out of every figure.
  final bool outsideBoundary;

  final GeoPoint? center;
  final double? radiusM;
  final double? flowLpm;
  final double? coverageAreaM2;
  final double? rateMmPerH;
  final List<GeoPoint>? points;
  final double? spacingCm;
  final double? emitterLph;
  final double? wetWidthM;
  final double? lengthM;
  final int? emitters;
  final double? lineFlowLph;
  final double? wettedAreaM2;

  bool get isSprinkler => kind == ElementKind.sprinkler;

  /// "مرشّة 2" or "خط تقطير 1".
  String get title => '${kind.labelAr} $number';

  factory IrrigationElement.fromJson(Map<String, dynamic> json) {
    GeoPoint? point(Object? v) {
      final m = asMap(v);
      return m['latitude'] is num && m['longitude'] is num
          ? GeoPoint(asDouble(m['latitude']), asDouble(m['longitude']))
          : null;
    }

    return IrrigationElement(
      id: asInt(json['id']),
      zoneId: asInt(json['zone_id']),
      kind: ElementKind.fromApi(json['kind']),
      number: asInt(json['number'], 1),
      outsideBoundary: asBool(json['outside_boundary']),
      center: point(json['center']),
      radiusM: asDoubleOrNull(json['radius_m']),
      flowLpm: asDoubleOrNull(json['flow_lpm']),
      coverageAreaM2: asDoubleOrNull(json['coverage_area_m2']),
      rateMmPerH: asDoubleOrNull(json['rate_mm_per_h']),
      points: json['points'] is List ? [for (final p in asList(json['points'])) ?point(p)] : null,
      spacingCm: asDoubleOrNull(json['spacing_cm']),
      emitterLph: asDoubleOrNull(json['emitter_lph']),
      wetWidthM: asDoubleOrNull(json['wet_width_m']),
      lengthM: asDoubleOrNull(json['length_m']),
      emitters: asIntOrNull(json['emitters']),
      lineFlowLph: asDoubleOrNull(json['line_flow_lph']),
      wettedAreaM2: asDoubleOrNull(json['wetted_area_m2']),
    );
  }
}

/// What the user entered for a new element, or the changed fields of an existing one (null = unchanged).
class ElementDraft {
  const ElementDraft({
    required this.kind,
    this.center,
    this.radiusM,
    this.flowLpm,
    this.points,
    this.spacingCm,
    this.emitterLph,
    this.wetWidthM,
  });

  final ElementKind kind;
  final GeoPoint? center;
  final double? radiusM;
  final double? flowLpm;
  final List<GeoPoint>? points;
  final double? spacingCm;
  final double? emitterLph;
  final double? wetWidthM;

  static Map<String, double> _pt(GeoPoint p) => {'latitude': p.latitude, 'longitude': p.longitude};

  Map<String, dynamic> toJson({bool includeKind = true}) => {
        if (includeKind) 'kind': kind.apiName,
        if (center != null) 'center': _pt(center!),
        'radius_m': ?radiusM,
        'flow_lpm': ?flowLpm,
        if (points != null) 'points': [for (final p in points!) _pt(p)],
        'spacing_cm': ?spacingCm,
        'emitter_lph': ?emitterLph,
        'wet_width_m': ?wetWidthM,
      };
}

/// The figures of a draft element before it is saved: the wizard's preview step. Same formulas as the server, except
/// that a sprinkler's circle is not clipped to the land here (the server clips it after saving).
class ElementPreview {
  const ElementPreview({required this.lines});

  /// Arabic lines, in display order.
  final List<String> lines;

  static String _n(double v, [int digits = 1]) {
    final text = v.toStringAsFixed(digits);
    return text.contains('.') ? text.replaceFirst(RegExp(r'\.?0+$'), '') : text;
  }

  static ElementPreview of(ElementDraft d) {
    if (d.kind == ElementKind.sprinkler) {
      final r = d.radiusM ?? 0, flow = d.flowLpm ?? 0;
      final area = math.pi * r * r;
      return ElementPreview(lines: [
        'النوع: مرشّة',
        'نصف قطر التغطية: ${_n(r)} م',
        'مساحة الدائرة: ${_n(area)} م² (قبل قصّها بحدود الأرض)',
        'التدفق: ${_n(flow, 2)} لتر/دقيقة',
        if (area > 0) 'معدل الإضافة: ${_n(flow * 60 / area)} ملم/ساعة',
      ]);
    }
    final pts = d.points ?? const <GeoPoint>[];
    var length = 0.0;
    if (pts.length >= 2) {
      final plane = Geo.planeAround(pts.first);
      for (var i = 1; i < pts.length; i++) {
        final (x1, y1) = plane.toXy(pts[i - 1]);
        final (x2, y2) = plane.toXy(pts[i]);
        length += math.sqrt((x2 - x1) * (x2 - x1) + (y2 - y1) * (y2 - y1));
      }
    }
    final spacingM = (d.spacingCm ?? 0) / 100;
    final emitters = spacingM > 0 ? (length / spacingM).floor() + 1 : 0;
    final lph = emitters.toDouble() * (d.emitterLph ?? 0);
    final wetted = length * (d.wetWidthM ?? 0);
    return ElementPreview(lines: [
      'النوع: خط تقطير',
      'عدد النقاط المرسومة: ${pts.length}',
      'الطول: ${_n(length)} م',
      'عدد النقاطات: $emitters',
      'تدفق الخط: ${_n(lph)} لتر/ساعة (${_n(lph / 60, 2)} لتر/دقيقة)',
      'المساحة المبللة: ${_n(wetted)} م²',
      if (wetted > 0) 'معدل الإضافة: ${_n(lph / wetted)} ملم/ساعة',
    ]);
  }
}

class PlanCoverage {
  const PlanCoverage({
    required this.percent,
    required this.cellSizeM,
    required this.cellsInside,
    required this.gaps,
    required this.noteAr,
  });

  /// The share of the land reached by a sprinkler or a drip line. A sampled estimate.
  final double? percent;
  final double? cellSizeM;
  final int cellsInside;

  /// Row runs `[south, west, north, east]` in degrees of the land nothing reaches.
  final List<List<double>> gaps;
  final String noteAr;

  factory PlanCoverage.fromJson(Map<String, dynamic> json) => PlanCoverage(
        percent: asDoubleOrNull(json['percent']),
        cellSizeM: asDoubleOrNull(json['cell_size_m']),
        cellsInside: asInt(json['cells_inside']),
        gaps: [
          for (final g in asList(json['gaps']))
            if (g is List && g.length == 4) [for (final v in g) asDouble(v)],
        ],
        noteAr: asString(json['note_ar']),
      );
}

/// What the numbers the user entered would mean for a zone. "تقدير من مواصفات أدخلها المستخدم": it never changes a
/// pump command, a run time, a safety limit or an AI decision.
class IrrigationPlan {
  const IrrigationPlan({
    required this.zoneId,
    required this.zoneName,
    required this.labelAr,
    required this.hasBoundary,
    required this.elements,
    required this.sprinklerCount,
    required this.dripLineCount,
    required this.totalFlowLpm,
    required this.needsMultipleSessions,
    required this.warnings,
    this.dailyLiters,
    this.estimatedMinutes,
    this.maxRunMinutes,
    this.sessions,
    this.sessionNoteAr,
    this.pumpFlowLpm,
    this.pumpFlowNoteAr,
    this.coverage,
  });

  final int zoneId;
  final String zoneName;
  final String labelAr;
  final bool hasBoundary;
  final List<IrrigationElement> elements;
  final int sprinklerCount;
  final int dripLineCount;
  final double totalFlowLpm;
  final double? dailyLiters;
  final double? estimatedMinutes;
  final double? maxRunMinutes;
  final bool needsMultipleSessions;
  final int? sessions;
  final String? sessionNoteAr;
  final double? pumpFlowLpm;
  final String? pumpFlowNoteAr;
  final PlanCoverage? coverage;
  final List<String> warnings;

  factory IrrigationPlan.fromJson(Map<String, dynamic> json) => IrrigationPlan(
        zoneId: asInt(json['zone_id']),
        zoneName: asString(json['zone_name']),
        labelAr: asString(json['label_ar'], 'تقدير من مواصفات أدخلها المستخدم'),
        hasBoundary: asBool(json['has_boundary']),
        elements: [for (final e in asList(json['elements'])) IrrigationElement.fromJson(asMap(e))],
        sprinklerCount: asInt(json['sprinkler_count']),
        dripLineCount: asInt(json['drip_line_count']),
        totalFlowLpm: asDouble(json['total_flow_lpm']),
        dailyLiters: asDoubleOrNull(json['daily_liters']),
        estimatedMinutes: asDoubleOrNull(json['estimated_minutes']),
        maxRunMinutes: asDoubleOrNull(json['max_run_minutes']),
        needsMultipleSessions: asBool(json['needs_multiple_sessions']),
        sessions: asIntOrNull(json['sessions']),
        sessionNoteAr: json['session_note_ar'] is String ? json['session_note_ar'] as String : null,
        pumpFlowLpm: asDoubleOrNull(json['pump_flow_lpm']),
        pumpFlowNoteAr: json['pump_flow_note_ar'] is String ? json['pump_flow_note_ar'] as String : null,
        coverage: json['coverage'] is Map ? PlanCoverage.fromJson(asMap(json['coverage'])) : null,
        warnings: [for (final w in asList(json['warnings'])) asString(w)],
      );
}
