import 'dart:math';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/weekly_stats.dart';

/// Bar chart of water consumption (liters) per day or week, with the
/// fixed-schedule baseline drawn as a thin grey bar next to each value.
class WaterChart extends StatelessWidget {
  const WaterChart({super.key, required this.points});

  final List<StatsPoint> points;

  @override
  Widget build(BuildContext context) {
    if (points.isEmpty) {
      return const SizedBox(height: 220, child: Center(child: Text('لا توجد بيانات')));
    }
    final maxY = points.fold<double>(10, (m, p) => max(m, max(p.waterLiters, p.baselineLiters))) * 1.15;
    final labelStyle = Theme.of(context).textTheme.labelSmall?.copyWith(color: AppColors.textSecondary);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: SizedBox(
        height: 240,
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
                tooltipBorder: const BorderSide(color: AppColors.accent),
                getTooltipItem: (group, groupIndex, rod, rodIndex) {
                  final p = points[group.x];
                  final isWater = rodIndex == 0;
                  return BarTooltipItem(
                    isWater
                        ? '${p.label}\n${p.waterLiters.toStringAsFixed(0)} لتر'
                        : 'الجدول الثابت\n${p.baselineLiters.toStringAsFixed(0)} لتر',
                    TextStyle(
                      color: isWater ? AppColors.accent : AppColors.textSecondary,
                      fontWeight: FontWeight.w700,
                      fontFamily: Theme.of(context).textTheme.bodyMedium?.fontFamily,
                    ),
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
                  getTitlesWidget: (value, meta) => SideTitleWidget(
                    meta: meta,
                    child: Text(value >= 1000 ? '${(value / 1000).toStringAsFixed(1)}k' : value.toStringAsFixed(0),
                        style: labelStyle),
                  ),
                ),
              ),
              bottomTitles: AxisTitles(
                sideTitles: SideTitles(
                  showTitles: true,
                  reservedSize: 30,
                  getTitlesWidget: (value, meta) {
                    final i = value.toInt();
                    if (i < 0 || i >= points.length) return const SizedBox.shrink();
                    return SideTitleWidget(
                      meta: meta,
                      child: Text(points[i].label, style: labelStyle, textDirection: TextDirection.rtl),
                    );
                  },
                ),
              ),
            ),
            barGroups: [
              for (var i = 0; i < points.length; i++)
                BarChartGroupData(
                  x: i,
                  barsSpace: 3,
                  barRods: [
                    BarChartRodData(
                      toY: points[i].waterLiters,
                      width: points.length > 7 ? 12 : 16,
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(6)),
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [AppColors.accent.withValues(alpha: 0.45), AppColors.accent],
                      ),
                    ),
                    BarChartRodData(
                      toY: points[i].baselineLiters,
                      width: 5,
                      color: AppColors.textMuted.withValues(alpha: 0.6),
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(3)),
                    ),
                  ],
                ),
            ],
          ),
          duration: const Duration(milliseconds: 500),
        ),
      ),
    );
  }
}
