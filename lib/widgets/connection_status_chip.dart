import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/device_status.dart';
import '../providers/dashboard_provider.dart';

/// Shows whether the device is online and its Wi-Fi signal strength.
class ConnectionStatusChip extends StatelessWidget {
  const ConnectionStatusChip({super.key, required this.state, this.device, this.mock = false});

  final LinkState state;
  final DeviceStatus? device;
  final bool mock;

  @override
  Widget build(BuildContext context) {
    final (label, color, icon) = switch (state) {
      LinkState.connecting => ('جاري الاتصال', AppColors.textSecondary, Icons.sync_rounded),
      LinkState.connected => (mock ? 'متصل (محاكاة)' : 'الجهاز متصل', AppColors.accent, _wifiIcon(device?.signalBars)),
      LinkState.deviceOffline => (
          device?.rebooting == true ? 'إعادة تشغيل...' : 'الجهاز غير متصل',
          AppColors.warning,
          Icons.portable_wifi_off_rounded
        ),
      LinkState.unreachable => ('الخادم غير متاح', AppColors.danger, Icons.cloud_off_rounded),
    };
    final rssi = device?.wifiRssi;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(30),
        border: Border.all(color: color.withValues(alpha: 0.7)),
        boxShadow: state == LinkState.connected ? AppDecorations.glow(color, 0.5) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 12)),
          if (state == LinkState.connected && rssi != null) ...[
            const SizedBox(width: 6),
            Text(
              '$rssi dBm',
              textDirection: TextDirection.ltr,
              style: const TextStyle(color: AppColors.textSecondary, fontSize: 11),
            ),
          ],
        ],
      ),
    );
  }

  static IconData _wifiIcon(int? bars) => switch (bars) {
        null => Icons.wifi_rounded,
        >= 3 => Icons.wifi_rounded,
        2 => Icons.wifi_2_bar_rounded,
        _ => Icons.wifi_1_bar_rounded,
      };
}
