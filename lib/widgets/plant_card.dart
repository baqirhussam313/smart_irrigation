import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/plant.dart';
import 'glow_card.dart';
import 'npk_badge.dart';

/// Plant profile card: moisture band, NPK needs, Kc and the zones that use the plant.
class PlantCard extends StatelessWidget {
  const PlantCard({
    super.key,
    required this.plant,
    this.zoneNames = const [],
  });

  final Plant plant;

  /// Names of the zones that use this plant.
  final List<String> zoneNames;

  bool get inUse => zoneNames.isNotEmpty;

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
      active: inUse,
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
                  color: AppColors.accent.withValues(alpha: inUse ? 0.18 : 0.08),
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
          const SizedBox(height: 10),
          Text(
            plant.kc == null ? 'معامل Kc: غير محدد' : 'معامل Kc: ${plant.kc}',
            style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.grid_view_rounded,
                size: 18,
                color: inUse ? AppColors.accent : AppColors.textMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  inUse ? 'المجموعات: ${zoneNames.join('، ')}' : 'غير مستخدم في أي مجموعة',
                  style: textTheme.bodyMedium,
                ),
              ),
            ],
          ),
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
