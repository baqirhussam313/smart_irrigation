import 'zone.dart';

/// One bar pair of the weekly comparison: what a zone really used against the fixed schedule, over the last 7 days.
class SavingsRow {
  const SavingsRow({
    required this.label,
    required this.actualLiters,
    required this.referenceLiters,
    required this.savedLiters,
    this.zoneId,
    this.excludedReasonAr,
  });

  final int? zoneId; // null: the total
  final String label;
  final double actualLiters;
  final double referenceLiters;
  final double savedLiters;
  final String? excludedReasonAr;

  bool get isTotal => zoneId == null;
  double get savedPercent => referenceLiters <= 0 ? 0 : (savedLiters / referenceLiters * 100).clamp(0, 100).toDouble();
}

/// The weekly comparison "actual vs fixed schedule", per zone and in total. Every number comes from
/// `/api/summary` (the server's one `zone_stats` calculation), so it equals the dashboard, the statistics screen and
/// the report. Nothing is recomputed here except the sums.
class SavingsComparison {
  const SavingsComparison(this.zones, this.total);

  final List<SavingsRow> zones;
  final SavingsRow total;

  factory SavingsComparison.of(ZonesSummary summary) {
    final rows = [
      for (final z in summary.zones)
        SavingsRow(
          zoneId: z.zoneId,
          label: z.name,
          actualLiters: z.waterLiters,
          referenceLiters: z.baselineLiters,
          savedLiters: z.waterSavedLiters,
          excludedReasonAr: z.savingExcludedReasonAr,
        ),
    ];
    double sum(double Function(SavingsRow r) f) => rows.fold(0.0, (s, r) => s + f(r));
    return SavingsComparison(
      rows,
      SavingsRow(
        label: 'الإجمالي',
        actualLiters: sum((r) => r.actualLiters),
        referenceLiters: sum((r) => r.referenceLiters),
        savedLiters: summary.totalWaterSavedLiters,
      ),
    );
  }

  List<SavingsRow> get all => [...zones, total];
}
