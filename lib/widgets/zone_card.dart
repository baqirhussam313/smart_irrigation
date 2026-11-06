import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/weekly_stats.dart';
import '../models/zone.dart';
import '../models/irrigation_advice.dart';
import 'glow_card.dart';
import 'irrigation_advice_card.dart';

String formatLiters(double v) =>
    v == v.roundToDouble() ? v.round().toString() : v.toStringAsFixed(1);

/// One zone in the zones list: plant, area, hardware counts and the totals of the last 7 days.
class ZoneCard extends StatelessWidget {
  const ZoneCard({
    super.key,
    required this.zone,
    required this.plantName,
    required this.summary,
    required this.onOpen,
    required this.onEdit,
    required this.onDelete,
    this.deleting = false,
    this.advice,
  });

  final Zone zone;
  final String? plantName;
  final ZoneSummary? summary;
  final VoidCallback onOpen;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final bool deleting;
  final IrrigationAdvice? advice;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final muted = textTheme.bodySmall?.copyWith(color: AppColors.textSecondary);
    return GlowCard(
      active: zone.autoMode,
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.grid_view_rounded, color: AppColors.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  zone.name,
                  style: textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              if (deleting)
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                )
              else
                IconButton(
                  tooltip: 'حذف المجموعة',
                  onPressed: onDelete,
                  icon: const Icon(
                    Icons.delete_outline_rounded,
                    color: AppColors.danger,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              const Icon(
                Icons.eco_rounded,
                size: 18,
                color: AppColors.textSecondary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  plantName == null
                      ? 'لم يُضَف نبات بعد'
                      : 'النبات: $plantName',
                  style: textTheme.bodyMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'المساحة ${formatLiters(zone.areaM2)} م² · ${zone.irrigationType.labelAr} · '
            '${zone.sensorCount} حساس · ${zone.pumpCount} مضخة',
            style: muted,
          ),
          const SizedBox(height: 8),
          IrrigationAdviceLine(advice: advice),
          if (summary != null) ...[
            const Divider(height: 24),
            Row(
              children: [
                _stat(
                  context,
                  Icons.water_drop_rounded,
                  'ماء الأسبوع',
                  '${formatLiters(summary!.waterLiters)} لتر',
                ),
                _stat(
                  context,
                  Icons.savings_rounded,
                  'الموفَّر',
                  '${formatLiters(summary!.waterSavedLiters)} لتر',
                ),
                _stat(
                  context,
                  Icons.science_rounded,
                  'سماد',
                  '${formatLiters(summary!.fertilizerLiters)} لتر',
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'الموفَّر: ${summary!.savingExcludedReasonAr ?? kWaterSavedNoteAr}',
                style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
              ),
            ),
            if (summary!.volumesEstimated)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'الأحجام تقديرية حتى تُضبط سرعة تدفق المضخة.',
                  style: textTheme.labelSmall?.copyWith(
                    color: AppColors.textMuted,
                  ),
                ),
              ),
          ],
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: deleting ? null : onEdit,
            icon: const Icon(Icons.edit_rounded),
            label: const Text('تعديل المجموعة'),
          ),
        ],
      ),
    );
  }

  Widget _stat(
    BuildContext context,
    IconData icon,
    String label,
    String value,
  ) {
    final textTheme = Theme.of(context).textTheme;
    return Expanded(
      child: Column(
        children: [
          Icon(icon, size: 20, color: AppColors.accent),
          const SizedBox(height: 4),
          Text(
            value,
            style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          Text(
            label,
            style: textTheme.labelSmall?.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
