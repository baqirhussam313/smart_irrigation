import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../providers/dashboard_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/zones_provider.dart';
import 'glow_card.dart';
import 'zone_card.dart' show formatLiters;

/// الرئيسية: one summary card per zone, each with its own active alert count.
class ZoneSummarySection extends StatelessWidget {
  const ZoneSummarySection({super.key});

  @override
  Widget build(BuildContext context) {
    final zones = context.watch<ZonesProvider>();
    final plants = context.watch<PlantsProvider>().plants;
    final alerts = context.select<DashboardProvider, List>((d) => d.activeAlerts);
    final textTheme = Theme.of(context).textTheme;
    if (zones.zones.isEmpty) return const SizedBox.shrink();

    String plantName(String? id) {
      for (final p in plants) {
        if (p.id == id) return p.nameAr;
      }
      return 'بدون نبات';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle('ملخص المجموعات', icon: Icons.grid_view_rounded),
        for (final zone in zones.zones) ...[
          Builder(builder: (context) {
            final summary = zones.summaryOf(zone.id);
            final zoneAlerts = alerts.where((a) => a.zoneId == zone.id).length;
            return GlowCard(
              active: zone.autoMode,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(zone.name, style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                      ),
                      if (zoneAlerts > 0)
                        Chip(
                          avatar: const Icon(Icons.notifications_active_rounded, size: 16, color: AppColors.warning),
                          label: Text('$zoneAlerts تنبيه'),
                          visualDensity: VisualDensity.compact,
                        )
                      else
                        const Icon(Icons.check_circle_rounded, size: 20, color: AppColors.accent),
                    ],
                  ),
                  Text(
                    '${plantName(zone.plantId)} · ${zone.autoMode ? 'ري تلقائي' : 'ري يدوي'}',
                    style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                  ),
                  if (summary != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      'ماء الأسبوع ${formatLiters(summary.waterLiters)} لتر · '
                      'الموفَّر ${formatLiters(summary.waterSavedLiters)} لتر',
                      style: textTheme.bodyMedium,
                    ),
                  ],
                ],
              ),
            );
          }),
          const SizedBox(height: 10),
        ],
      ],
    );
  }
}
