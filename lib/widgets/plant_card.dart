import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/plant.dart';
import 'glow_card.dart';
import 'npk_badge.dart';

/// Plant profile card: moisture band, NPK needs and the "set active" action.
class PlantCard extends StatelessWidget {
  const PlantCard({
    super.key,
    required this.plant,
    required this.onActivate,
    this.activating = false,
    this.disabled = false,
  });

  final Plant plant;
  final VoidCallback onActivate;
  final bool activating;
  final bool disabled;

  static IconData iconFor(String id) => switch (id) {
        'bermuda' => Icons.grass_rounded,
        'jasmine' => Icons.local_florist_rounded,
        'damask_rose' => Icons.filter_vintage_rounded,
        _ => Icons.eco_rounded,
      };

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return GlowCard(
      active: plant.active,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.accent.withValues(alpha: plant.active ? 0.18 : 0.08),
                ),
                child: Icon(iconFor(plant.id), color: AppColors.accent, size: 28),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(plant.nameAr, style: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
                    Text(
                      '${plant.nameEn} · ${plant.scientificName}',
                      style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                    ),
                  ],
                ),
              ),
              if (plant.active)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: AppColors.accent,
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: AppDecorations.glow(),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.check_rounded, size: 14, color: AppColors.onAccent),
                      SizedBox(width: 4),
                      Text('النبات النشط',
                          style: TextStyle(color: AppColors.onAccent, fontWeight: FontWeight.w700, fontSize: 12)),
                    ],
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Text(plant.descriptionAr, style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary)),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(child: _stat(context, 'الحد الأدنى للرطوبة', '${plant.moistureMin.round()}%', AppColors.warning)),
              const SizedBox(width: 10),
              Expanded(child: _stat(context, 'الرطوبة المستهدفة', '${plant.moistureTarget.round()}%', AppColors.accent)),
            ],
          ),
          const SizedBox(height: 12),
          Text('احتياج العناصر (mg/kg)', style: textTheme.labelMedium?.copyWith(color: AppColors.textSecondary)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              NpkBadge(symbol: 'N', labelAr: 'نيتروجين', value: null, need: plant.nitrogen),
              NpkBadge(symbol: 'P', labelAr: 'فسفور', value: null, need: plant.phosphorus),
              NpkBadge(symbol: 'K', labelAr: 'بوتاسيوم', value: null, need: plant.potassium),
            ],
          ),
          if (!plant.active) ...[
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: activating || disabled ? null : onActivate,
                icon: activating
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.task_alt_rounded),
                label: const Text('تعيين كنبات نشط'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _stat(BuildContext context, String label, String value, Color color) => Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(color: AppColors.cardHigh, borderRadius: AppDecorations.radiusSmall),
        child: Column(
          children: [
            Text(value, style: TextStyle(color: color, fontSize: 20, fontWeight: FontWeight.w800)),
            Text(label, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: AppColors.textSecondary)),
          ],
        ),
      );
}
