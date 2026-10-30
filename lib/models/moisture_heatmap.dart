import 'package:flutter/painting.dart' show Color;

import '../core/geo.dart';
import '../core/json.dart';
import '../app/theme.dart';

/// A moisture estimate between a zone's sensors. Display only: nothing here reaches a pump, a decision or the AI
/// advisor, and nothing interpolated is ever stored.
class HeatmapSensor {
  const HeatmapSensor({required this.sensorId, required this.name, required this.moisture, this.readAt});

  final int sensorId;
  final String name;
  final double moisture;
  final DateTime? readAt;

  factory HeatmapSensor.fromJson(Map<String, dynamic> json) => HeatmapSensor(
        sensorId: asInt(json['sensor_id']),
        name: asString(json['name']),
        moisture: asDouble(json['moisture']),
        readAt: asDateOrNull(json['read_at']),
      );
}

class HeatmapExcluded {
  const HeatmapExcluded({required this.sensorId, required this.name, required this.reason, required this.reasonAr});

  final int sensorId;
  final String name;
  final String reason;
  final String reasonAr;

  factory HeatmapExcluded.fromJson(Map<String, dynamic> json) => HeatmapExcluded(
        sensorId: asInt(json['sensor_id']),
        name: asString(json['name']),
        reason: asString(json['reason']),
        reasonAr: asString(json['reason_ar']),
      );
}

/// The same limits as the map colours: dry below [moistureMin], wet above [wetAbove], good in between.
class HeatmapThresholds {
  const HeatmapThresholds({
    required this.moistureMin,
    required this.moistureTarget,
    required this.wetAbove,
    required this.plantNameAr,
  });

  final double moistureMin;
  final double moistureTarget;
  final double wetAbove;
  final String plantNameAr;

  factory HeatmapThresholds.fromJson(Map<String, dynamic> json) => HeatmapThresholds(
        moistureMin: asDouble(json['moisture_min']),
        moistureTarget: asDouble(json['moisture_target']),
        wetAbove: asDouble(json['wet_above']),
        plantNameAr: asString(json['plant_name_ar']),
      );
}

class MoistureHeatmap {
  const MoistureHeatmap({
    required this.zoneId,
    required this.labelAr,
    required this.methodAr,
    required this.available,
    required this.sensors,
    required this.excluded,
    required this.freshnessSeconds,
    required this.farDistanceM,
    this.messageAr,
    this.lastReadingAt,
    this.lastReadingSecondsAgo,
    this.thresholds,
    this.grid,
  });

  final int zoneId;

  /// "تقدير بين نقاط القياس وليس قياساً لكل نقطة": always shown with the map.
  final String labelAr;
  final String methodAr;
  final bool available;
  final String? messageAr;
  final List<HeatmapSensor> sensors;
  final List<HeatmapExcluded> excluded;
  final DateTime? lastReadingAt;
  final int? lastReadingSecondsAgo;
  final int freshnessSeconds;
  final double farDistanceM;
  final HeatmapThresholds? thresholds;
  final IdwGrid? grid;

  int get sensorsUsed => sensors.length;

  factory MoistureHeatmap.fromJson(Map<String, dynamic> json) {
    IdwGrid? grid;
    if (json['grid'] is Map) {
      final g = asMap(json['grid']);
      grid = IdwGrid(
        south: asDouble(g['south']),
        west: asDouble(g['west']),
        north: asDouble(g['north']),
        east: asDouble(g['east']),
        nx: asInt(g['nx']),
        ny: asInt(g['ny']),
        cellSizeM: asDouble(g['cell_size_m']),
        cellsInside: asInt(g['cells_inside']),
        values: [
          for (final row in asList(g['values'])) [for (final v in asList(row)) asDoubleOrNull(v)],
        ],
        far: [
          for (final row in asList(g['far'])) [for (final v in asList(row)) asInt(v)],
        ],
        minValue: asDoubleOrNull(g['min_value']),
        maxValue: asDoubleOrNull(g['max_value']),
      );
    }
    return MoistureHeatmap(
      zoneId: asInt(json['zone_id']),
      labelAr: asString(json['label_ar'], 'تقدير بين نقاط القياس وليس قياساً لكل نقطة'),
      methodAr: asString(json['method_ar']),
      available: asBool(json['available']),
      messageAr: json['message_ar'] is String ? json['message_ar'] as String : null,
      sensors: [for (final s in asList(json['sensors'])) HeatmapSensor.fromJson(asMap(s))],
      excluded: [for (final e in asList(json['excluded'])) HeatmapExcluded.fromJson(asMap(e))],
      lastReadingAt: asDateOrNull(json['last_reading_at']),
      lastReadingSecondsAgo: asIntOrNull(json['last_reading_seconds_ago']),
      freshnessSeconds: asInt(json['freshness_seconds'], 120),
      farDistanceM: asDouble(json['far_distance_m'], 30),
      thresholds: json['thresholds'] is Map ? HeatmapThresholds.fromJson(asMap(json['thresholds'])) : null,
      grid: grid,
    );
  }
}

/// Row runs of equal colour, so a 100×100 grid is a few hundred rectangles on the map instead of 10 000.
class HeatRun {
  const HeatRun({required this.row, required this.from, required this.to, required this.bucket, required this.far});

  final int row;
  final int from; // first column
  final int to; // one past the last column
  final int bucket;
  final bool far;
}

abstract final class HeatPalette {
  /// Moisture is grouped into steps of this many points, so neighbouring cells of a smooth field merge into runs.
  static const double step = 2.5;

  /// How see-through the layer is: the map underneath must stay readable. A cell far from any sensor is fainter.
  static const double alpha = 0.5;
  static const double farAlpha = 0.14;

  static int bucketOf(double value) => (value / step).floor();

  static List<HeatRun> runs(IdwGrid grid) {
    final out = <HeatRun>[];
    for (var j = 0; j < grid.ny; j++) {
      int? start;
      int? bucket;
      bool? far;
      void close(int end) {
        if (start != null) out.add(HeatRun(row: j, from: start!, to: end, bucket: bucket!, far: far!));
        start = null;
      }

      for (var i = 0; i < grid.nx; i++) {
        final v = grid.values[j][i];
        if (v == null) {
          close(i);
          continue;
        }
        final b = bucketOf(v);
        final f = grid.far[j][i] == 1;
        if (start != null && (b != bucket || f != far)) close(i);
        if (start == null) {
          start = i;
          bucket = b;
          far = f;
        }
      }
      close(grid.nx);
    }
    return out;
  }

  /// The colour of a moisture value: the dry, good and wet colours of the map at the plant's own limits (dry below
  /// the minimum, wet above the wet limit), blended in between. Without a plant, a plain 0–100 scale.
  static Color colorOf(double value, HeatmapThresholds? t) {
    Color lerp(Color a, Color b, double x) => Color.lerp(a, b, x.clamp(0.0, 1.0))!;
    if (t == null) {
      return value <= 50
          ? lerp(AppColors.warning, AppColors.accent, value / 50)
          : lerp(AppColors.accent, AppColors.water, (value - 50) / 50);
    }
    if (value <= t.moistureMin) return AppColors.warning;
    if (value >= t.wetAbove) return AppColors.water;
    final mid = (t.moistureTarget).clamp(t.moistureMin, t.wetAbove);
    return value <= mid
        ? lerp(AppColors.warning, AppColors.accent, (value - t.moistureMin) / (mid - t.moistureMin))
        : lerp(AppColors.accent, AppColors.water, (value - mid) / (t.wetAbove - mid));
  }
}
