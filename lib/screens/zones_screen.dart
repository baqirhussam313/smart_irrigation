import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/zone.dart';
import '../providers/dashboard_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/confirm_dialog.dart';
import '../widgets/glow_card.dart';
import '../widgets/zone_card.dart';
import 'add_zone_screen.dart';
import 'zone_detail_screen.dart';

/// المجموعات — every zone with its plant and weekly statistics.
class ZonesScreen extends StatelessWidget {
  const ZonesScreen({super.key});

  Future<void> _delete(BuildContext context, Zone zone) async {
    final confirmed = await showConfirmDialog(
      context,
      title: 'حذف المجموعة',
      message: 'سيتم حذف مجموعة "${zone.name}" نهائياً مع كل سجلّها وإحصائياتها: '
          'استهلاك المياه والسماد، قراءات التربة المجمّعة، وقرارات الذكاء الاصطناعي والتنبيهات. '
          'لا يمكن التراجع عن ذلك.\n\n'
          'سيتم إيقاف مضخات المجموعة أولاً، وتبقى الحساسات والمضخات محفوظة بدون مجموعة. '
          'هل تريد المتابعة؟',
      confirmLabel: 'حذف',
      icon: Icons.delete_forever_rounded,
      destructive: true,
    );
    if (!confirmed || !context.mounted) return;
    final result = await context.read<ZonesProvider>().delete(zone.id);
    if (!context.mounted) return;
    AppSnackbar.result(context, result, onSuccess: (message) => message);
    if (result.isSuccess) context.read<DashboardProvider>().refresh();
  }

  Future<void> _edit(BuildContext context, Zone zone) async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => AddZoneScreen(zone: zone)),
    );
    if (saved == true && context.mounted) {
      context.read<ZonesProvider>().load();
      context.read<DashboardProvider>().refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ZonesProvider>();
    final plants = context.watch<PlantsProvider>().plants;
    final textTheme = Theme.of(context).textTheme;
    String? plantName(String? id) {
      for (final p in plants) {
        if (p.id == id) return p.nameAr;
      }
      return null;
    }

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
                child: Text('المجموعات', style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
              ),
              FilledButton.icon(
                onPressed: () async {
                  final created = await Navigator.of(context).push<bool>(
                    MaterialPageRoute(builder: (_) => const AddZoneScreen()),
                  );
                  if (created == true && context.mounted) {
                    provider.load();
                    context.read<DashboardProvider>().refresh();
                  }
                },
                icon: const Icon(Icons.add_rounded),
                label: const Text('مجموعة جديدة'),
              ),
            ],
          ),
          Text(
            'كل مجموعة لها نباتها وحساساتها ومضخاتها وإحصائياتها وتنبيهاتها. اضغط على مجموعة لعرض تفاصيلها.',
            style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary),
          ),
          const SizedBox(height: 16),
          if (provider.loading && !provider.loaded)
            const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator()))
          else if (provider.zones.isEmpty)
            GlowCard(
              child: Column(
                children: [
                  Icon(
                    provider.error == null ? Icons.grid_view_rounded : Icons.cloud_off_rounded,
                    color: AppColors.textSecondary,
                    size: 40,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    provider.error?.message ?? 'لا توجد مجموعات بعد. أضف مجموعة جديدة للبدء.',
                    textAlign: TextAlign.center,
                  ),
                  if (provider.error != null)
                    TextButton(onPressed: provider.load, child: const Text('إعادة المحاولة')),
                ],
              ),
            )
          else
            for (final zone in provider.zones) ...[
              ZoneCard(
                zone: zone,
                plantName: plantName(zone.plantId),
                summary: provider.summaryOf(zone.id),
                deleting: provider.isDeleting(zone.id),
                advice: context.watch<DashboardProvider>().zoneOverview(zone.id)?.advice,
                onOpen: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => ZoneDetailScreen(zoneId: zone.id)),
                ),
                onEdit: () => _edit(context, zone),
                onDelete: () => _delete(context, zone),
              ),
              const SizedBox(height: 12),
            ],
        ],
      ),
    );
  }
}
