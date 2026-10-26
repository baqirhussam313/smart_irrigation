import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../providers/plants_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';
import '../widgets/leaf_scan_card.dart';
import '../widgets/plant_card.dart';

/// إدارة النباتات — plant profiles, active plant and the leaf scanner.
class PlantsScreen extends StatelessWidget {
  const PlantsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<PlantsProvider>();
    final textTheme = Theme.of(context).textTheme;
    return RefreshIndicator(
      color: AppColors.accent,
      backgroundColor: AppColors.card,
      onRefresh: provider.load,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Text('إدارة النباتات', style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
          Text(
            'اختر النبات المزروع ليضبط الذكاء الاصطناعي الري والتسميد حسب احتياجه.',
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
                activating: provider.activating == plant.id,
                disabled: provider.activating != null,
                onActivate: () async {
                  final result = await context.read<PlantsProvider>().setActive(plant.id);
                  if (context.mounted) AppSnackbar.result(context, result, onSuccess: (r) => r.message);
                },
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
