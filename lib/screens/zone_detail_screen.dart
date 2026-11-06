import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/weekly_stats.dart';
import '../providers/dashboard_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/ai_advice_widgets.dart';
import '../widgets/glow_card.dart';
import '../widgets/irrigation_advice_card.dart';
import '../widgets/moisture_gauge.dart';
import '../widgets/notifications_sheet.dart';
import '../widgets/npk_badge.dart';
import '../widgets/app_snackbar.dart';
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
              const SectionTitle('وقت الري المناسب', icon: Icons.schedule_rounded),
              GlowCard(child: IrrigationAdviceCard(advice: overview.advice)),
              const SectionTitle('شرح الذكاء الاصطناعي', icon: Icons.auto_awesome_rounded),
              GlowCard(child: ZoneExplanationPanel(zoneId: zoneId)),
              if (zone.plantId != null) ...[
                const SectionTitle('نصائح الذكاء الاصطناعي', icon: Icons.eco_rounded),
                GlowCard(child: PlantAdvicePanel(plantId: zone.plantId!)),
              ],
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
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        'الموفَّر: ${summary.savingExcludedReasonAr ?? kWaterSavedNoteAr}',
                        style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
                      ),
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
              GlowCard(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: SwitchListTile(
                  key: const ValueKey('zone-notifications'),
                  contentPadding: EdgeInsets.zero,
                  value: zone.notificationsEnabled,
                  secondary: Icon(
                    zone.notificationsEnabled ? Icons.notifications_active_rounded : Icons.notifications_off_rounded,
                    color: zone.notificationsEnabled ? AppColors.accent : AppColors.textSecondary,
                  ),
                  title: const Text('إشعارات هذه المجموعة'),
                  subtitle: Text(
                    'تظهر باسم "${zone.name}" فقط ولا تختلط بإشعارات مجموعة أخرى.',
                    style: muted,
                  ),
                  onChanged: (v) async {
                    final result = await context.read<ZonesProvider>().setNotifications(zone.id, v);
                    if (!context.mounted) return;
                    AppSnackbar.result(
                      context,
                      result,
                      onSuccess: (_) => v ? 'تم تفعيل إشعارات "${zone.name}".' : 'تم إيقاف إشعارات "${zone.name}".',
                    );
                    if (result.isSuccess) context.read<DashboardProvider>().refresh(silent: true);
                  },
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
