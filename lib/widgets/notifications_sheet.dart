import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/alert.dart';
import '../providers/dashboard_provider.dart';
import '../providers/zones_provider.dart';
import 'anomaly_banner.dart';
import 'app_snackbar.dart';

String formatTime(DateTime t) {
  final local = t.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}/${two(local.month)}/${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

/// Bottom sheet listing active and past alerts, with a dismiss action.
Future<void> showNotificationsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => ChangeNotifierProvider.value(
      value: context.read<DashboardProvider>(),
      child: const _NotificationsSheet(),
    ),
  );
}

class _NotificationsSheet extends StatelessWidget {
  const _NotificationsSheet();

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<DashboardProvider>();
    final alerts = provider.alerts;
    final textTheme = Theme.of(context).textTheme;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      minChildSize: 0.35,
      maxChildSize: 0.92,
      builder: (context, controller) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Row(
              children: [
                const Icon(Icons.notifications_rounded, color: AppColors.accent),
                const SizedBox(width: 8),
                Text('التنبيهات', style: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
                const Spacer(),
                Text('${provider.activeAlerts.length} نشطة',
                    style: textTheme.labelLarge?.copyWith(color: AppColors.textSecondary)),
              ],
            ),
          ),
          Expanded(
            child: alerts.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.verified_rounded, size: 56, color: AppColors.accent),
                        const SizedBox(height: 12),
                        Text('لا توجد تنبيهات. النظام يعمل بشكل طبيعي.', style: textTheme.bodyLarge),
                      ],
                    ),
                  )
                : ListView(
                    controller: controller,
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    children: _grouped(context, alerts),
                  ),
          ),
        ],
      ),
    );
  }
}

/// Alerts are listed per zone, each group under its zone name.
List<Widget> _grouped(BuildContext context, List<Alert> alerts) {
  final zones = context.watch<ZonesProvider>();
  final order = <int?>[];
  final byZone = <int?, List<Alert>>{};
  for (final alert in alerts) {
    if (!byZone.containsKey(alert.zoneId)) order.add(alert.zoneId);
    byZone.putIfAbsent(alert.zoneId, () => []).add(alert);
  }
  final textTheme = Theme.of(context).textTheme;
  return [
    for (final id in order) ...[
      Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 8),
        child: Row(
          children: [
            const Icon(Icons.grid_view_rounded, size: 18, color: AppColors.accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                id == null ? 'تنبيهات عامة' : (zones.zoneById(id)?.name ?? 'مجموعة $id'),
                style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (id != null && zones.zoneById(id)?.notificationsEnabled == false)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: Tooltip(
                  message: 'إشعارات هذه المجموعة متوقفة',
                  child: Icon(Icons.notifications_off_rounded, size: 16, color: AppColors.textMuted, key: ValueKey('muted-$id')),
                ),
              ),
            Text(
              '${byZone[id]!.where((a) => a.active).length} نشطة',
              style: textTheme.labelMedium?.copyWith(color: AppColors.textSecondary),
            ),
          ],
        ),
      ),
      for (final alert in byZone[id]!) ...[
        AlertTile(alert: alert),
        const SizedBox(height: 10),
      ],
    ],
  ];
}

class AlertTile extends StatelessWidget {
  const AlertTile({super.key, required this.alert});

  final Alert alert;

  @override
  Widget build(BuildContext context) {
    final color = alert.active ? alertColor(alert.severity) : AppColors.textMuted;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.cardHigh,
        borderRadius: AppDecorations.radiusSmall,
        border: Border.all(color: color.withValues(alpha: alert.active ? 0.7 : 0.3)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(alertIcon(alert.type), color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(alert.type.labelAr,
                    style: textTheme.titleSmall?.copyWith(color: color, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(alert.message, style: textTheme.bodySmall),
                const SizedBox(height: 6),
                Text(
                  alert.active
                      ? formatTime(alert.createdAt)
                      : 'تم الحل ${alert.resolvedAt == null ? '' : formatTime(alert.resolvedAt!)}',
                  style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
                ),
              ],
            ),
          ),
          if (alert.active)
            IconButton(
              tooltip: 'إغلاق التنبيه',
              icon: const Icon(Icons.done_rounded, color: AppColors.accent),
              onPressed: () async {
                final result = await context.read<DashboardProvider>().acknowledgeAlert(alert.id);
                if (context.mounted) AppSnackbar.result(context, result, onSuccess: (r) => r.message);
              },
            ),
        ],
      ),
    );
  }
}
