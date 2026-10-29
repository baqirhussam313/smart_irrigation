import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../providers/dashboard_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/anomaly_banner.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/connection_status_chip.dart';
import '../widgets/glow_card.dart';
import '../widgets/notifications_sheet.dart';
import '../widgets/water_saved_card.dart';
import '../widgets/weather_card.dart';
import '../widgets/zone_control_section.dart';

/// الرئيسية — one compact card per zone, the global emergency stop and the weather.
class DashboardScreen extends StatelessWidget {
  const DashboardScreen({super.key});

  Future<void> _stopAll(BuildContext context) async {
    final result = await context.read<DashboardProvider>().stopAll();
    if (context.mounted) AppSnackbar.result(context, result, onSuccess: (r) => r.message);
  }

  @override
  Widget build(BuildContext context) {
    final dashboard = context.watch<DashboardProvider>();
    final mock = context.select<SettingsProvider, bool>((s) => s.mockMode);
    final status = dashboard.status;
    final textTheme = Theme.of(context).textTheme;
    final zoneCount = dashboard.zones.length;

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
                      zoneCount == 0 ? 'المستدام' : 'المستدام · $zoneCount ${zoneCount == 1 ? 'مجموعة' : 'مجموعات'}',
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
          WaterSavedCard(
            liters: dashboard.zones.isEmpty ? null : dashboard.totalWaterSavedLiters,
            baselineDailyLiters: status?.baselineDailyLiters ?? 240,
            caption: 'آخر 7 أيام · كل المجموعات',
          ),
          const SizedBox(height: 20),
          const SectionTitle('حالة المجموعات', icon: Icons.grid_view_rounded),
          const ZoneControlSection(),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.danger,
                side: const BorderSide(color: AppColors.danger),
              ),
              onPressed: dashboard.zones.isEmpty ? null : () => _stopAll(context),
              icon: const Icon(Icons.dangerous_rounded),
              label: const Text('إيقاف طوارئ لجميع المضخات في كل المجموعات'),
            ),
          ),
          const SizedBox(height: 20),
          const SectionTitle('الطقس', icon: Icons.cloud_rounded),
          WeatherCard(weather: dashboard.weather, aiDecision: status?.aiDecision.text),
        ],
      ),
    );
  }
}
