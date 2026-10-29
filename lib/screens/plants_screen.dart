import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../providers/plants_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/ai_advice_widgets.dart';
import '../widgets/glow_card.dart';
import '../widgets/leaf_scan_card.dart';
import '../widgets/plant_card.dart';
import 'add_plant_screen.dart';

/// إدارة النباتات — plant profiles, the zones that use each one, and the leaf scanner.
class PlantsScreen extends StatelessWidget {
  const PlantsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<PlantsProvider>();
    final zones = context.watch<ZonesProvider>();
    final textTheme = Theme.of(context).textTheme;
    return RefreshIndicator(
      color: AppColors.accent,
      backgroundColor: AppColors.card,
      onRefresh: provider.load,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Row(
            children: [
              Expanded(
                child: Text('إدارة النباتات', style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
              ),
              FilledButton.icon(
                onPressed: () async {
                  await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const AddPlantScreen()));
                },
                icon: const Icon(Icons.add_rounded),
                label: const Text('نبات جديد'),
              ),
            ],
          ),
          Text(
            'لكل مجموعة نباتها، وتختاره من نموذج المجموعة. هنا ترى المجموعات التي تستخدم كل نبات.',
            style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary),
          ),
          const SizedBox(height: 16),
          if (provider.loading && provider.plants.isEmpty)
            const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (provider.plants.isEmpty)
            GlowCard(
              child: Column(
                children: [
                  const Icon(Icons.cloud_off_rounded, color: AppColors.textSecondary, size: 40),
                  const SizedBox(height: 8),
                  Text(provider.error?.message ?? 'لا توجد نباتات.', textAlign: TextAlign.center),
                  const SizedBox(height: 8),
                  TextButton(onPressed: provider.load, child: const Text('إعادة المحاولة')),
                ],
              ),
            )
          else
            for (final plant in provider.plants) ...[
              PlantCard(
                plant: plant,
                zoneNames: [for (final z in zones.zonesUsing(plant.id)) z.name],
              ),
              if (plant.kcAiUnverified)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'معامل Kc من اقتراح الذكاء الاصطناعي، غير موثّق',
                    key: ValueKey('kc-unverified-${plant.id}'),
                    style: textTheme.bodySmall?.copyWith(color: AppColors.warning),
                  ),
                ),
              const SizedBox(height: 8),
              GlowCard(
                child: PlantAdvicePanel(plantId: plant.id, linked: zones.zonesUsing(plant.id).isNotEmpty),
              ),
              const SizedBox(height: 12),
            ],
          const SizedBox(height: 8),
          const SectionTitle('الفحص الذكي', icon: Icons.biotech_rounded),
          const LeafScanCard(),
        ],
      ),
    );
  }
}
