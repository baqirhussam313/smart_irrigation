import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/weekly_stats.dart';
import 'glow_card.dart';

/// Counter of water saved compared with a fixed daily irrigation schedule.
class WaterSavedCard extends StatelessWidget {
  const WaterSavedCard({super.key, required this.liters, required this.baselineDailyLiters, this.caption});

  final double? liters;
  final String? caption;
  final double baselineDailyLiters;

  String _format(double v) {
    if (v >= 10000) return '${(v / 1000).toStringAsFixed(1)} ألف';
    return v.toStringAsFixed(v >= 100 ? 0 : 1);
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final tooltip = 'تُحسب المياه الموفرة بمقارنة الاستهلاك الفعلي بجدول ري ثابت: '
        'مرتان يومياً × 10 دقائق × 12 لتر/دقيقة = ${baselineDailyLiters.round()} لتر يومياً. '
        'الفرق هو ما وفره الري الذكي، ويُحسب فقط للأيام التي فيها بيانات وللمجموعات التي فيها مضخة مياه.';
    return GlowCard(
      child: Row(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AppColors.water.withValues(alpha: 0.12),
              border: Border.all(color: AppColors.water.withValues(alpha: 0.6)),
            ),
            child: const Icon(Icons.water_drop_rounded, color: AppColors.water, size: 28),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('المياه الموفرة', style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary)),
                if (caption != null)
                  Text(caption!, style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted)),
                const SizedBox(height: 4),
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: liters ?? 0),
                  duration: const Duration(milliseconds: 1200),
                  curve: Curves.easeOutCubic,
                  builder: (context, value, _) => Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: liters == null ? '--' : _format(value),
                          style: textTheme.headlineMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: AppColors.accent,
                          ),
                        ),
                        TextSpan(text: '  لتر', style: textTheme.bodyMedium),
                      ],
                    ),
                  ),
                ),
                Text(
                  kWaterSavedNoteAr,
                  key: const ValueKey('water-saved-note'),
                  style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
                ),
              ],
            ),
          ),
          Tooltip(
            message: tooltip,
            triggerMode: TooltipTriggerMode.tap,
            showDuration: const Duration(seconds: 6),
            child: const Padding(
              padding: EdgeInsets.all(8),
              child: Icon(Icons.info_outline_rounded, color: AppColors.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}
