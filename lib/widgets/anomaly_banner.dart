import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/alert.dart';

IconData alertIcon(AlertType type) => switch (type) {
      AlertType.pipeLeak => Icons.plumbing_rounded,
      AlertType.pumpFailure => Icons.build_circle_rounded,
      AlertType.sensorOffline => Icons.sensors_off_rounded,
      AlertType.lowBattery => Icons.battery_alert_rounded,
      AlertType.sensorOutOfRange => Icons.report_problem_rounded,
      AlertType.deviceOffline => Icons.wifi_off_rounded,
      AlertType.sensorSilent => Icons.sensors_off_outlined,
      AlertType.lowBatteryVoltage => Icons.battery_alert_rounded,
      AlertType.unknown => Icons.notifications_active_rounded,
    };

Color alertColor(AlertSeverity severity) => switch (severity) {
      AlertSeverity.critical => AppColors.danger,
      AlertSeverity.warning => AppColors.warning,
      AlertSeverity.info => AppColors.accent,
    };

/// Banner at the top of the dashboard while at least one alert is active.
class AnomalyBanner extends StatelessWidget {
  const AnomalyBanner({super.key, required this.alerts, required this.onTap});

  final List<Alert> alerts;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    if (alerts.isEmpty) return const SizedBox.shrink();
    final sorted = [...alerts]..sort((a, b) => b.severity.index.compareTo(a.severity.index));
    final top = sorted.first;
    final color = alertColor(top.severity);
    final textTheme = Theme.of(context).textTheme;
    return Semantics(
      liveRegion: true,
      child: Material(
        color: color.withValues(alpha: 0.12),
        borderRadius: AppDecorations.radiusSmall,
        child: InkWell(
          onTap: onTap,
          borderRadius: AppDecorations.radiusSmall,
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: AppDecorations.radiusSmall,
              border: Border.all(color: color.withValues(alpha: 0.8)),
              boxShadow: AppDecorations.glow(color, 0.6),
            ),
            child: Row(
              children: [
                Icon(alertIcon(top.type), color: color, size: 28),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        alerts.length > 1 ? '${top.type.labelAr} (+${alerts.length - 1} تنبيهات أخرى)' : top.type.labelAr,
                        style: textTheme.titleSmall?.copyWith(color: color, fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Text(top.message, style: textTheme.bodySmall, maxLines: 3, overflow: TextOverflow.ellipsis),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_left_rounded, color: AppColors.textSecondary),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
