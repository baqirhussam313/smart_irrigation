import 'dart:math';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/savings_comparison.dart';
import '../models/weekly_stats.dart';
import 'glow_card.dart';

/// مقارنة التوفير — per zone and in total, the water really used this week next to the fixed schedule
/// (2 x 10 min x 12 L/min = 240 L/day), with the saved litres. An estimate, and it says so.
class SavingsComparisonCard extends StatelessWidget {
  const SavingsComparisonCard({super.key, required this.comparison});

  final SavingsComparison comparison;

  static String _l(double v) => v >= 10000 ? '${(v / 1000).toStringAsFixed(1)} ألف' : v.toStringAsFixed(0);

  @override
  Widget build(BuildContext context) {
    final rows = comparison.all;
    final textTheme = Theme.of(context).textTheme;
    final maxY = rows.fold<double>(10, (m, r) => max(m, max(r.actualLiters, r.referenceLiters))) * 1.15;
    final labelStyle = textTheme.labelSmall?.copyWith(color: AppColors.textSecondary);
    return GlowCard(
      key: const ValueKey('savings-comparison'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('مقارنة التوفير — آخر 7 أيام', style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Wrap(
            spacing: 16,
            runSpacing: 4,
            children: [
              _legend(AppColors.accent, 'التشغيل الفعلي'),
              _legend(AppColors.textMuted, 'المرجع الثابت (240 لتر/يوم)'),
            ],
          ),
          const SizedBox(height: 12),
          Directionality(
            textDirection: TextDirection.ltr,
            child: SizedBox(
              height: 220,
              child: BarChart(
                BarChartData(
                  maxY: maxY,
                  alignment: BarChartAlignment.spaceAround,
                  gridData: FlGridData(
                    drawVerticalLine: false,
                    horizontalInterval: maxY / 4,
                    getDrawingHorizontalLine: (_) => const FlLine(color: AppColors.outline, strokeWidth: 0.5),
                  ),
                  borderData: FlBorderData(show: false),
                  barTouchData: BarTouchData(
                    touchTooltipData: BarTouchTooltipData(
                      getTooltipColor: (_) => AppColors.cardHigh,
                      getTooltipItem: (group, _, rod, rodIndex) {
                        final r = rows[group.x];
                        return BarTooltipItem(
                          rodIndex == 0 ? '${r.label}\nفعلي ${_l(r.actualLiters)} لتر' : 'المرجع ${_l(r.referenceLiters)} لتر',
                          TextStyle(color: rodIndex == 0 ? AppColors.accent : AppColors.textSecondary, fontWeight: FontWeight.w700),
                          textDirection: TextDirection.rtl,
                        );
                      },
                    ),
                  ),
                  titlesData: FlTitlesData(
                    topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                    rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                    leftTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 40,
                        interval: maxY / 4,
                        getTitlesWidget: (value, meta) =>
                            SideTitleWidget(meta: meta, child: Text(_l(value), style: labelStyle)),
                      ),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 30,
                        getTitlesWidget: (value, meta) {
                          final i = value.toInt();
                          if (i < 0 || i >= rows.length) return const SizedBox.shrink();
                          return SideTitleWidget(
                            meta: meta,
                            child: SizedBox(
                              width: 64,
                              child: Text(rows[i].label,
                                  style: labelStyle?.copyWith(fontWeight: rows[i].isTotal ? FontWeight.w800 : null),
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textDirection: TextDirection.rtl),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  barGroups: [
                    for (var i = 0; i < rows.length; i++)
                      BarChartGroupData(
                        x: i,
                        barsSpace: 4,
                        barRods: [
                          BarChartRodData(
                            toY: rows[i].actualLiters,
                            width: 14,
                            color: rows[i].isTotal ? AppColors.accent : AppColors.accent.withValues(alpha: 0.75),
                            borderRadius: const BorderRadius.vertical(top: Radius.circular(5)),
                          ),
                          BarChartRodData(
                            toY: rows[i].referenceLiters,
                            width: 14,
                            color: AppColors.textMuted.withValues(alpha: 0.7),
                            borderRadius: const BorderRadius.vertical(top: Radius.circular(5)),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          for (final r in rows)
            Padding(
              key: ValueKey('savings-row-${r.zoneId ?? 'total'}'),
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                r.excludedReasonAr != null
                    ? '${r.label}: ${r.excludedReasonAr}'
                    : '${r.label}: فعلي ${_l(r.actualLiters)} · مرجع ${_l(r.referenceLiters)} · موفَّر ${_l(r.savedLiters)} لتر (${r.savedPercent.round()}%)',
                style: textTheme.bodySmall?.copyWith(
                  fontWeight: r.isTotal ? FontWeight.w800 : null,
                  color: r.excludedReasonAr != null ? AppColors.warning : null,
                ),
              ),
            ),
          const SizedBox(height: 6),
          Text(
            '$kWaterSavedNoteAr. يُحسب فقط للأيام التي فيها بيانات وللمجموعات التي فيها مضخة مياه.',
            key: const ValueKey('savings-note'),
            style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _legend(Color color, String text) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 10, height: 10, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3))),
          const SizedBox(width: 6),
          Text(text, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
        ],
      );
}
