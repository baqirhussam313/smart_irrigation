import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/irrigation_status.dart';
import '../models/overview.dart';
import '../providers/dashboard_provider.dart';
import 'app_snackbar.dart';
import 'confirm_dialog.dart';
import 'irrigation_advice_card.dart';
import 'pump_switch_tile.dart';

/// One zone's own controls: its AI auto toggle, one switch per pump and its emergency stop.
/// Every control sends the zone id, so it can only ever act on this zone's pumps.
class ZoneControls extends StatelessWidget {
  const ZoneControls({super.key, required this.overview});

  final ZoneOverview overview;

  Future<void> _togglePump(
    BuildContext context,
    PumpState pump,
    bool on,
  ) async {
    final zoneId = overview.zone.id;
    if (pump.pump == PumpType.fertilizer && on) {
      final ok = await showConfirmDialog(
        context,
        title: 'تشغيل مضخة السماد',
        message:
            'سيتم ضخ السماد في "${overview.zone.name}" لمدة أقصاها دقيقتان ضمن الحد اليومي (3 لتر). هل تريد المتابعة؟',
        confirmLabel: 'تشغيل',
        icon: Icons.science_rounded,
      );
      if (!ok || !context.mounted) return;
    }
    final result = await context.read<DashboardProvider>().setZonePump(
      zoneId,
      pump,
      on,
    );
    if (context.mounted) {
      AppSnackbar.result(context, result, onSuccess: (r) => r.message);
    }
  }

  Future<void> _toggleAuto(BuildContext context, bool auto) async {
    final result = await context.read<DashboardProvider>().setZoneAuto(
      overview.zone.id,
      auto,
    );
    if (context.mounted) {
      AppSnackbar.result(context, result, onSuccess: (r) => r.message);
    }
  }

  Future<void> _stop(BuildContext context) async {
    final result = await context.read<DashboardProvider>().stopZone(
      overview.zone.id,
    );
    if (context.mounted) {
      AppSnackbar.result(context, result, onSuccess: (r) => r.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final dashboard = context.watch<DashboardProvider>();
    final status = overview.status;
    final zoneId = overview.zone.id;
    final auto = status.autoMode;
    final online = status.device.online;
    final pumps = status.pumps;
    final textTheme = Theme.of(context).textTheme;

    String? lockReason;
    if (auto) {
      lockReason = 'التحكم اليدوي معطّل أثناء تفعيل الري التلقائي بالذكاء الاصطناعي. أوقف الوضع التلقائي للتحكم يدوياً.';
    } else if (!online) {
      lockReason = 'الجهاز غير متصل، تم قفل المضخات لأسباب أمان.';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.auto_awesome_rounded,
              color: auto ? AppColors.accent : AppColors.textSecondary,
              size: 24,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'الري التلقائي بالذكاء الاصطناعي',
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    status.aiDecision.text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            if (dashboard.isAutoPending(zoneId))
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 14),
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
              )
            else
              Switch(value: auto, onChanged: (v) => _toggleAuto(context, v)),
          ],
        ),
        const SizedBox(height: 12),
        if (!auto && pumps.isNotEmpty) ManualTimingWarning(advice: overview.advice),
        if (pumps.isEmpty)
          Text(
            'لا توجد مضخات في هذه المجموعة.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
            ),
          )
        else
          for (final pump in pumps) ...[
            PumpSwitchTile(
              pump: pump.pump,
              title: pump.name,
              state: pump,
              enabled: lockReason == null || pump.running,
              pending: dashboard.isPumpPending(zoneId, pump),
              disabledReason: lockReason,
              onChanged: (on) => _togglePump(context, pump, on),
            ),
            const SizedBox(height: 10),
          ],
        if (pumps.isNotEmpty)
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.danger,
                side: const BorderSide(color: AppColors.danger),
              ),
              onPressed: () => _stop(context),
              icon: const Icon(Icons.dangerous_rounded),
              label: const Text('إيقاف طوارئ لهذه المجموعة'),
            ),
          ),
      ],
    );
  }
}
