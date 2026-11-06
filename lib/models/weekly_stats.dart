import '../core/json.dart';

/// Shown next to every "water saved" figure (dashboard, statistics, zone cards, report). The same text as the server.
const String kWaterSavedNoteAr = 'تقدير مقارنة بجدول ثابت، وليس قياساً';
const String kSavingNoPumpAr = 'لا يُحسب توفير لهذه المجموعة: لا توجد فيها مضخة مياه.';
const String kSavingNoDataAr = 'لا يُحسب توفير لهذه المجموعة بعد: لا توجد بيانات مسجلة في آخر 7 أيام.';

enum StatsRange {
  daily('daily', 'يومي'),
  weekly('weekly', 'أسبوعي');

  const StatsRange(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;
}

class StatsPoint {
  const StatsPoint({
    required this.label,
    required this.startDate,
    required this.endDate,
    required this.waterLiters,
    required this.fertilizerLiters,
    required this.baselineLiters,
  });

  final String label;
  final String startDate;
  final String endDate;
  final double waterLiters;
  final double fertilizerLiters;
  final double baselineLiters;

  factory StatsPoint.fromJson(Map<String, dynamic> json) => StatsPoint(
        label: asString(json['label']),
        startDate: asString(json['start_date']),
        endDate: asString(json['end_date']),
        waterLiters: asDouble(json['water_liters']),
        fertilizerLiters: asDouble(json['fertilizer_liters']),
        baselineLiters: asDouble(json['baseline_liters']),
      );
}

class FertilizerSummary {
  const FertilizerSummary({
    required this.liters,
    required this.nitrogenGrams,
    required this.phosphorusGrams,
    required this.potassiumGrams,
  });

  final double liters;
  final double nitrogenGrams;
  final double phosphorusGrams;
  final double potassiumGrams;

  factory FertilizerSummary.fromJson(Map<String, dynamic> json) => FertilizerSummary(
        liters: asDouble(json['liters']),
        nitrogenGrams: asDouble(json['nitrogen_g']),
        phosphorusGrams: asDouble(json['phosphorus_g']),
        potassiumGrams: asDouble(json['potassium_g']),
      );
}

class SoilSummary {
  const SoilSummary({
    required this.labelAr,
    this.avgMoisture,
    this.avgNitrogen,
    this.avgPhosphorus,
    this.avgPotassium,
    this.score,
  });

  final double? avgMoisture;
  final double? avgNitrogen;
  final double? avgPhosphorus;
  final double? avgPotassium;
  final int? score;
  final String labelAr;

  factory SoilSummary.fromJson(Map<String, dynamic> json) => SoilSummary(
        avgMoisture: asDoubleOrNull(json['avg_moisture']),
        avgNitrogen: asDoubleOrNull(json['avg_nitrogen']),
        avgPhosphorus: asDoubleOrNull(json['avg_phosphorus']),
        avgPotassium: asDoubleOrNull(json['avg_potassium']),
        score: asIntOrNull(json['score']),
        labelAr: asString(json['label_ar']),
      );
}

/// Water/fertilizer statistics for the daily (7 days) or weekly (8 weeks) range.
class WeeklyStats {
  const WeeklyStats({
    required this.range,
    required this.points,
    required this.totalWaterLiters,
    required this.baselineLiters,
    required this.waterSavedLiters,
    required this.fertilizer,
    required this.soil,
    required this.activePlantId,
    required this.generatedAt,
    this.savingExcludedReasonAr,
  });

  /// Why this zone saves nothing (no water pump, or no data yet); null when it is counted.
  final String? savingExcludedReasonAr;

  final StatsRange range;
  final List<StatsPoint> points;
  final double totalWaterLiters;
  final double baselineLiters;
  final double waterSavedLiters;
  final FertilizerSummary fertilizer;
  final SoilSummary soil;
  final String activePlantId;
  final DateTime generatedAt;

  double get savedPercent =>
      baselineLiters <= 0 ? 0 : (waterSavedLiters / baselineLiters * 100).clamp(0, 100).toDouble();

  factory WeeklyStats.fromJson(Map<String, dynamic> json) => WeeklyStats(
        range: asString(json['range']) == 'weekly' ? StatsRange.weekly : StatsRange.daily,
        points: asList(json['points']).map((p) => StatsPoint.fromJson(asMap(p))).toList(),
        totalWaterLiters: asDouble(json['total_water_liters']),
        baselineLiters: asDouble(json['baseline_liters']),
        waterSavedLiters: asDouble(json['water_saved_liters']),
        fertilizer: FertilizerSummary.fromJson(asMap(json['fertilizer'])),
        soil: SoilSummary.fromJson(asMap(json['soil'])),
        activePlantId: asString(json['active_plant_id']),
        generatedAt: asDateOrNull(json['generated_at']) ?? DateTime.now(),
        savingExcludedReasonAr: json['saving_excluded_reason_ar'] is String ? json['saving_excluded_reason_ar'] as String : null,
      );
}
