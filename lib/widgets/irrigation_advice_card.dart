import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/irrigation_advice.dart';

Color adviceColor(IrrigationAdvice advice) {
  if (advice.frostBlocked) return AppColors.danger;
  if (advice.allowedNow) return AppColors.accent;
  return AppColors.warning;
}

/// "تقديري": the advice comes from the sun's position alone because no forecast was available.
class EstimatedTag extends StatelessWidget {
  const EstimatedTag({super.key});

  @override
  Widget build(BuildContext context) => Container(
        key: const ValueKey('advice-estimated'),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.warning),
        ),
        child: Text('تقديري', style: Theme.of(context).textTheme.labelSmall?.copyWith(color: AppColors.warning)),
      );
}

/// The recommended watering time of a zone and why, for the zone detail screen.
class IrrigationAdviceCard extends StatelessWidget {
  const IrrigationAdviceCard({super.key, required this.advice});

  final IrrigationAdvice? advice;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final advice = this.advice;
    if (advice == null) {
      return Text('الطقس غير متاح', style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary));
    }
    final color = adviceColor(advice);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(advice.frostBlocked ? Icons.ac_unit_rounded : Icons.schedule_rounded, color: color),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                advice.recommendationAr,
                key: const ValueKey('advice-window'),
                style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: color),
              ),
            ),
            if (advice.estimated) const EstimatedTag(),
          ],
        ),
        const SizedBox(height: 8),
        Text(advice.reasonAr, key: const ValueKey('advice-reason'), style: textTheme.bodyMedium),
        const SizedBox(height: 6),
        Text(
          'الفصل: ${advice.seasonAr}',
          style: textTheme.labelMedium?.copyWith(color: AppColors.textSecondary),
        ),
        if (!advice.weatherAvailable)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                const Icon(Icons.cloud_off_rounded, size: 18, color: AppColors.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'الطقس غير متاح',
                    key: const ValueKey('advice-weather-unavailable'),
                    style: textTheme.bodySmall?.copyWith(color: AppColors.warning),
                  ),
                ),
              ],
            ),
          ),
        if (advice.weatherMessage != null)
          Text(advice.weatherMessage!, style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted)),
        const SizedBox(height: 6),
        Text(
          'التوصية قاعدة تقديرية مبنية على الموقع والفصل والطقس، وليست بديلاً عن خبرة المختص.',
          style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
        ),
      ],
    );
  }
}

/// One line for a zone card: "أفضل وقت للري: 5:30 - 7:00 ص" with the "estimated" tag.
class IrrigationAdviceLine extends StatelessWidget {
  const IrrigationAdviceLine({super.key, required this.advice});

  final IrrigationAdvice? advice;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final advice = this.advice;
    if (advice == null) {
      return Row(
        children: [
          const Icon(Icons.cloud_off_rounded, size: 16, color: AppColors.textSecondary),
          const SizedBox(width: 6),
          Text('الطقس غير متاح', style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
        ],
      );
    }
    final color = adviceColor(advice);
    return Row(
      children: [
        Icon(advice.frostBlocked ? Icons.ac_unit_rounded : Icons.schedule_rounded, size: 16, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            advice.recommendationAr,
            overflow: TextOverflow.ellipsis,
            style: textTheme.bodySmall?.copyWith(color: color),
          ),
        ),
        if (advice.estimated) ...[const SizedBox(width: 6), const EstimatedTag()],
        if (!advice.weatherAvailable) ...[
          const SizedBox(width: 6),
          Text('الطقس غير متاح', style: textTheme.labelSmall?.copyWith(color: AppColors.warning)),
        ],
      ],
    );
  }
}

/// Shown above a manual pump switch when the moment is outside the recommended window.
/// It never blocks the switch: manual control is the user's call (pump safety limits still apply).
class ManualTimingWarning extends StatelessWidget {
  const ManualTimingWarning({super.key, required this.advice});

  final IrrigationAdvice? advice;

  @override
  Widget build(BuildContext context) {
    final text = advice?.manualWarningAr;
    if (text == null) return const SizedBox.shrink();
    return Container(
      key: const ValueKey('manual-timing-warning'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.warning.withValues(alpha: 0.12),
        borderRadius: AppDecorations.radiusSmall,
        border: Border.all(color: AppColors.warning.withValues(alpha: 0.6)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.warning_amber_rounded, size: 20, color: AppColors.warning),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: Theme.of(context).textTheme.bodySmall)),
        ],
      ),
    );
  }
}
