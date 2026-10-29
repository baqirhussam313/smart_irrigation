import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../providers/dashboard_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/glow_card.dart';
import '../widgets/moisture_gauge.dart';
import '../widgets/notifications_sheet.dart';
import '../widgets/npk_badge.dart';
import '../widgets/zone_card.dart' show formatLiters;
import '../widgets/zone_controls.dart';
import 'add_zone_screen.dart';

/// تفاصيل المجموعة — its pumps, AI toggle, emergency stop, weekly statistics and alerts.
class ZoneDetailScreen extends StatelessWidget {
  const ZoneDetailScreen({super.key, required this.zoneId});

  final int zoneId;

  @override
  Widget build(BuildContext context) {
    final dashboard = context.watch<DashboardProvider>();
    final plants = context.watch<PlantsProvider>();
    final overview = dashboard.zoneOverview(zoneId);
    final textTheme = Theme.of(context).textTheme;

    if (overview == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('المجموعة')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  dashboard.loading ? 'جاري التحميل...' : 'هذه المجموعة غير موجودة (ربما حُذفت).',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                FilledButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('رجوع')),
              ],
            ),
          ),
        ),
      );
    }

    final zone = overview.zone;
    final plant = plants.plantById(zone.plantId);
    final reading = overview.reading;
    final summary = overview.summary;
    final alerts = dashboard.alerts.where((a) => a.zoneId == zoneId).toList();
    final muted = textTheme.bodySmall?.copyWith(color: AppColors.textSecondary);

    return Scaffold(
      appBar: AppBar(
        title: Text(zone.name),
        actions: [
          IconButton(
            tooltip: 'تعديل المجموعة',
            icon: const Icon(Icons.edit_rounded),
            onPressed: () async {
              final saved = await Navigator.of(context).push<bool>(
                MaterialPageRoute(builder: (_) => AddZoneScreen(zone: context.read<ZonesProvider>().zoneById(zoneId))),
              );
              if (saved == true && context.mounted) {
                context.read<ZonesProvider>().load();
                context.read<DashboardProvider>().refresh();
              }
            },
          ),
        ],
      ),
      body: SafeArea(
        child: RefreshIndicator(
          color: AppColors.accent,
          backgroundColor: AppColors.card,
          onRefresh: () => dashboard.refresh(),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              GlowCard(
                active: overview.status.pumps.any((p) => p.running),
                child: Column(
                  children: [
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(
                        '${plant == null ? 'بدون نبات' : 'النبات: ${plant.nameAr}'} · '
                        '${formatLiters(zone.areaM2)} م² · ${zone.irrigationType.labelAr}',
                        style: muted,
                      ),
                    ),
                    const SizedBox(height: 12),
                    MoistureGauge(
                      moisture: reading?.moisture,
                      minimum: plant?.moistureMin,
                      target: plant?.moistureTarget,
                    ),
                    const SizedBox(height: 12),
                    NpkRow(
                      n: reading?.nitrogen,
                      p: reading?.phosphorus,
                      k: reading?.potassium,
                      needN: plant?.nitrogen,
                      needP: plant?.phosphorus,
                      needK: plant?.potassium,
                    ),
                  ],
                ),
              ),
              const SectionTitle('التحكم', icon: Icons.tune_rounded),
              GlowCard(child: ZoneControls(overview: overview)),
              const SectionTitle('إحصائيات آخر 7 أيام', icon: Icons.bar_chart_rounded),
              GlowCard(
                child: Column(
                  children: [
                    Row(
                      children: [
                        _stat(context, Icons.water_drop_rounded, 'ماء الأسبوع', '${formatLiters(summary.waterLiters)} لتر'),
                        _stat(context, Icons.savings_rounded, 'الموفَّر', '${formatLiters(summary.waterSavedLiters)} لتر'),
                        _stat(context, Icons.science_rounded, 'سماد', '${formatLiters(summary.fertilizerLiters)} لتر'),
                      ],
                    ),
                    if (summary.volumesEstimated)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          'الأحجام تقديرية حتى تُضبط سرعة تدفق المضخة.',
                          style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
                        ),
                      ),
                  ],
                ),
              ),
              SectionTitle(
                'تنبيهات المجموعة',
                icon: Icons.notifications_rounded,
                trailing: Text(
                  '${alerts.where((a) => a.active).length} نشطة',
                  style: textTheme.labelMedium?.copyWith(color: AppColors.textSecondary),
                ),
              ),
              if (alerts.isEmpty)
                GlowCard(
                  child: Row(
                    children: [
                      const Icon(Icons.verified_rounded, color: AppColors.accent),
                      const SizedBox(width: 10),
                      Text('لا توجد تنبيهات لهذه المجموعة.', style: textTheme.bodyMedium),
                    ],
                  ),
                )
              else
                for (final alert in alerts) ...[
                  AlertTile(alert: alert),
                  const SizedBox(height: 10),
                ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _stat(BuildContext context, IconData icon, String label, String value) {
    final textTheme = Theme.of(context).textTheme;
    return Expanded(
      child: Column(
        children: [
          Icon(icon, size: 20, color: AppColors.accent),
          const SizedBox(height: 4),
          Text(value, style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
          Text(label, style: textTheme.labelSmall?.copyWith(color: AppColors.textSecondary)),
        ],
      ),
    );
  }
}
