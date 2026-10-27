import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../providers/dashboard_provider.dart';
import '../providers/plants_provider.dart';
import 'glow_card.dart';
import 'zone_card.dart' show formatLiters;
import 'zone_controls.dart';

/// الرئيسية: one card per zone with its summary, its own alert count and its own controls.
class ZoneControlSection extends StatelessWidget {
  const ZoneControlSection({super.key});

  @override
  Widget build(BuildContext context) {
    final dashboard = context.watch<DashboardProvider>();
    final plants = context.watch<PlantsProvider>().plants;
    final alerts = dashboard.activeAlerts;
    final textTheme = Theme.of(context).textTheme;
    if (dashboard.zones.isEmpty) return const SizedBox.shrink();

    String plantName(String? id) {
      for (final p in plants) {
        if (p.id == id) return p.nameAr;
      }
      return 'بدون نبات';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle('تحكم كل مجموعة', icon: Icons.grid_view_rounded),
        for (final overview in dashboard.zones) ...[
          GlowCard(
            active:
                overview.zone.autoMode ||
                overview.status.pumps.any((p) => p.running),
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        overview.zone.name,
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (alerts.any((a) => a.zoneId == overview.zone.id))
                      Chip(
                        avatar: const Icon(
                          Icons.notifications_active_rounded,
                          size: 16,
                          color: AppColors.warning,
                        ),
                        label: Text(
                          '${alerts.where((a) => a.zoneId == overview.zone.id).length} تنبيه',
                        ),
                        visualDensity: VisualDensity.compact,
                      )
                    else
                      const Icon(
                        Icons.check_circle_rounded,
                        size: 20,
                        color: AppColors.accent,
                      ),
                  ],
                ),
                Text(
                  '${plantName(overview.zone.plantId)} · ${overview.status.device.online ? 'متصل' : 'غير متصل'}',
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'ماء الأسبوع ${formatLiters(overview.summary.waterLiters)} لتر · '
                  'الموفَّر ${formatLiters(overview.summary.waterSavedLiters)} لتر',
                  style: textTheme.bodyMedium,
                ),
                const Divider(height: 24),
                ZoneControls(overview: overview),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
      ],
    );
  }
}
