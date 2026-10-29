import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/overview.dart';
import '../providers/dashboard_provider.dart';
import '../providers/plants_provider.dart';
import '../screens/zone_detail_screen.dart';
import 'glow_card.dart';
import 'irrigation_advice_card.dart';

/// What a zone is doing right now, for its card.
({String label, Color color}) zoneStatusOf(ZoneOverview overview) {
  final status = overview.status;
  if (!status.device.online) return (label: 'غير متصل', color: AppColors.warning);
  if (status.pumps.any((p) => p.running)) return (label: 'يعمل الآن', color: AppColors.accent);
  if (status.autoMode) return (label: 'ري ذكي', color: AppColors.accent);
  return (label: 'جاهز', color: AppColors.textSecondary);
}

/// الرئيسية: a compact card per zone (name, plant, moisture, status, alert count).
/// Tapping a card opens that zone's detail screen, where its pumps, AI toggle and emergency stop live.
class ZoneControlSection extends StatelessWidget {
  const ZoneControlSection({super.key});

  @override
  Widget build(BuildContext context) {
    final dashboard = context.watch<DashboardProvider>();
    final plants = context.watch<PlantsProvider>();
    final alerts = dashboard.activeAlerts;
    final textTheme = Theme.of(context).textTheme;

    if (dashboard.zones.isEmpty) {
      return GlowCard(
        child: Text(
          'لا توجد مجموعات بعد. أضف مجموعة من تبويب المجموعات.',
          textAlign: TextAlign.center,
          style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final overview in dashboard.zones) ...[
          Builder(builder: (context) {
            final zone = overview.zone;
            final status = zoneStatusOf(overview);
            final alertCount = alerts.where((a) => a.zoneId == zone.id).length;
            final moisture = overview.reading?.moisture;
            final plantName = plants.plantById(zone.plantId)?.nameAr;
            return GlowCard(
              key: ValueKey('zone-tile-${zone.id}'),
              active: overview.status.pumps.any((p) => p.running),
              padding: const EdgeInsets.all(14),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => ZoneDetailScreen(zoneId: zone.id)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.grid_view_rounded, color: AppColors.accent),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(zone.name, style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                            Text(
                              plantName == null ? 'بدون نبات' : 'النبات: $plantName',
                              style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                            ),
                          ],
                        ),
                      ),
                      const Icon(Icons.chevron_left_rounded, color: AppColors.textSecondary),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 16,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      _fact(
                        context,
                        Icons.water_drop_rounded,
                        moisture == null ? 'الرطوبة --' : 'الرطوبة ${moisture.round()}%',
                        AppColors.water,
                      ),
                      _fact(context, Icons.circle, status.label, status.color, iconSize: 10),
                      alertCount > 0
                          ? _fact(context, Icons.notifications_active_rounded, '$alertCount تنبيه', AppColors.warning)
                          : _fact(context, Icons.check_circle_rounded, 'بلا تنبيهات', AppColors.accent),
                    ],
                  ),
                  const SizedBox(height: 8),
                  IrrigationAdviceLine(advice: overview.advice),
                ],
              ),
            );
          }),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  Widget _fact(BuildContext context, IconData icon, String text, Color color, {double iconSize = 18}) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: iconSize, color: color),
          const SizedBox(width: 6),
          Text(text, style: Theme.of(context).textTheme.bodyMedium),
        ],
      );
}
