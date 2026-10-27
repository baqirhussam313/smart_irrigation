import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/irrigation_status.dart';
import '../models/plant.dart';
import '../providers/dashboard_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/anomaly_banner.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/confirm_dialog.dart';
import '../widgets/connection_status_chip.dart';
import '../widgets/glow_card.dart';
import '../widgets/moisture_gauge.dart';
import '../widgets/notifications_sheet.dart';
import '../widgets/npk_badge.dart';
import '../widgets/pump_switch_tile.dart';
import '../widgets/water_saved_card.dart';
import '../widgets/weather_card.dart';
import '../widgets/zone_summary_section.dart';

/// الرئيسية — live monitoring and control.
class DashboardScreen extends StatelessWidget {
  const DashboardScreen({super.key});

  Future<void> _togglePump(BuildContext context, PumpType pump, bool on) async {
    final dashboard = context.read<DashboardProvider>();
    if (pump == PumpType.fertilizer && on) {
      final ok = await showConfirmDialog(
        context,
        title: 'تشغيل مضخة السماد',
        message: 'سيتم ضخ السماد لمدة أقصاها دقيقتان ضمن الحد اليومي (3 لتر). هل تريد المتابعة؟',
        confirmLabel: 'تشغيل',
        icon: Icons.science_rounded,
      );
      if (!ok) return;
    }
    final result = await dashboard.setPump(pump, on);
    if (context.mounted) AppSnackbar.result(context, result, onSuccess: (r) => r.message);
  }

  Future<void> _toggleAuto(BuildContext context, bool auto) async {
    final result = await context.read<DashboardProvider>().setAutoMode(auto);
    if (context.mounted) AppSnackbar.result(context, result, onSuccess: (r) => r.message);
  }

  Future<void> _stopAll(BuildContext context) async {
    final result = await context.read<DashboardProvider>().stopAll();
    if (context.mounted) AppSnackbar.result(context, result, onSuccess: (r) => r.message);
  }

  @override
  Widget build(BuildContext context) {
    final dashboard = context.watch<DashboardProvider>();
    final mock = context.select<SettingsProvider, bool>((s) => s.mockMode);
    final plants = context.watch<PlantsProvider>().plants;
    final mainZoneName = context.select<ZonesProvider, String?>((z) => z.zones.isEmpty ? null : z.zones.first.name);
    final status = dashboard.status;
    final reading = dashboard.reading;
    Plant? plant;
    for (final p in plants) {
      if (p.id == status?.activePlantId) plant = p;
    }
    final textTheme = Theme.of(context).textTheme;
    final auto = status?.autoMode ?? false;
    final online = status?.device.online ?? false;
    final anyRunning = (status?.water.running ?? false) || (status?.fertilizer.running ?? false);

    String? lockReason;
    if (status == null) {
      lockReason = 'بانتظار الاتصال بالنظام...';
    } else if (auto) {
      lockReason = 'التحكم اليدوي معطّل أثناء تفعيل الري التلقائي بالذكاء الاصطناعي. أوقف الوضع التلقائي للتحكم يدوياً.';
    } else if (!online) {
      lockReason = 'الجهاز غير متصل، تم قفل المضخات لأسباب أمان.';
    }

    return RefreshIndicator(
      color: AppColors.accent,
      backgroundColor: AppColors.card,
      onRefresh: () async {
        await Future.wait([dashboard.refresh(), context.read<ZonesProvider>().load()]);
      },
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('نظام الري الذكي', style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
                    Text(
                      [
                        ?mainZoneName,
                        plant == null ? 'المستدام' : 'النبات النشط: ${plant.nameAr}',
                      ].join(' · '),
                      style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'التنبيهات',
                onPressed: () => showNotificationsSheet(context),
                icon: Badge(
                  isLabelVisible: dashboard.activeAlerts.isNotEmpty,
                  label: Text('${dashboard.activeAlerts.length}'),
                  child: const Icon(Icons.notifications_rounded),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: ConnectionStatusChip(state: dashboard.connection, device: status?.device, mock: mock),
          ),
          if (dashboard.activeAlerts.isNotEmpty) ...[
            const SizedBox(height: 12),
            AnomalyBanner(alerts: dashboard.activeAlerts, onTap: () => showNotificationsSheet(context)),
          ],
          const SizedBox(height: 16),
          GlowCard(
            active: anyRunning,
            child: Column(
              children: [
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
                if (reading != null) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 16,
                    runSpacing: 6,
                    alignment: WrapAlignment.center,
                    children: [
                      if (reading.soilTemperature != null)
                        _miniStat(context, Icons.thermostat_rounded, 'حرارة التربة ${reading.soilTemperature!.toStringAsFixed(1)}°'),
                      if (reading.reservoirLevel != null)
                        _miniStat(context, Icons.propane_tank_rounded, 'الخزان ${reading.reservoirLevel!.round()}%'),
                      if (reading.battery != null)
                        _miniStat(context, Icons.battery_std_rounded, 'البطارية ${reading.battery!.round()}%'),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          WaterSavedCard(
            liters: status?.waterSavedLiters,
            baselineDailyLiters: status?.baselineDailyLiters ?? 240,
          ),
          const SizedBox(height: 20),
          const ZoneSummarySection(),
          const SizedBox(height: 20),
          const SectionTitle('التحكم', icon: Icons.tune_rounded),
          GlowCard(
            active: auto,
            child: Row(
              children: [
                Icon(Icons.auto_awesome_rounded, color: auto ? AppColors.accent : AppColors.textSecondary, size: 28),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('الري التلقائي بالذكاء الاصطناعي',
                          style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                      Text(
                        status?.aiDecision.text ?? 'يقرر النظام وقت الري والتسميد حسب النبات والطقس.',
                        style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                      ),
                    ],
                  ),
                ),
                if (dashboard.modePending)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 14),
                    child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
                  )
                else
                  Switch(value: auto, onChanged: status == null ? null : (v) => _toggleAuto(context, v)),
              ],
            ),
          ),
          const SizedBox(height: 12),
          for (final pump in PumpType.values) ...[
            PumpSwitchTile(
              pump: pump,
              state: status?.pump(pump),
              enabled: lockReason == null || (status?.pump(pump).running ?? false),
              pending: dashboard.isPumpPending(pump),
              disabledReason: lockReason,
              onChanged: (on) => _togglePump(context, pump, on),
            ),
            const SizedBox(height: 12),
          ],
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.danger,
                side: const BorderSide(color: AppColors.danger),
              ),
              onPressed: status == null ? null : () => _stopAll(context),
              icon: const Icon(Icons.dangerous_rounded),
              label: const Text('إيقاف طوارئ لجميع المضخات'),
            ),
          ),
          const SizedBox(height: 20),
          const SectionTitle('الطقس', icon: Icons.cloud_rounded),
          WeatherCard(weather: dashboard.weather, aiDecision: status?.aiDecision.text),
        ],
      ),
    );
  }

  Widget _miniStat(BuildContext context, IconData icon, String text) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: AppColors.textMuted),
          const SizedBox(width: 4),
          Text(text, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: AppColors.textSecondary)),
        ],
      );
}
