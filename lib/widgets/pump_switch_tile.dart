import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/irrigation_status.dart';
import 'glow_card.dart';

/// Manual switch for one pump with its live safety counters.
class PumpSwitchTile extends StatelessWidget {
  const PumpSwitchTile({
    super.key,
    required this.pump,
    required this.state,
    required this.enabled,
    required this.pending,
    required this.onChanged,
    this.disabledReason,
    this.title,
  });

  final PumpType pump;
  final PumpState? state;
  final bool enabled;
  final bool pending;
  final ValueChanged<bool> onChanged;
  final String? disabledReason;

  /// The pump's own name when the zone has several pumps of one kind.
  final String? title;

  static String _duration(int seconds) {
    final m = seconds ~/ 60;
    final s = seconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _subtitle(PumpState s) {
    if (s.running) return 'تعمل — متبقي ${_duration(s.remainingSeconds)} (الحد ${s.maxRunSeconds ~/ 60} دقيقة)';
    if (s.inCooldown) return 'فترة تبريد — ${_duration(s.cooldownRemainingSeconds)}';
    if (s.capReached) return 'تم بلوغ الحد اليومي';
    return 'متوقفة — أقصى تشغيل ${s.maxRunSeconds ~/ 60} دقيقة';
  }

  @override
  Widget build(BuildContext context) {
    final s = state;
    final running = s?.running ?? false;
    final color = pump == PumpType.water ? AppColors.water : AppColors.accent;
    final textTheme = Theme.of(context).textTheme;
    return GlowCard(
      active: running,
      glowColor: color,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                pump == PumpType.water ? Icons.water_rounded : Icons.science_rounded,
                color: running ? color : AppColors.textSecondary,
                size: 28,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title ?? pump.labelAr, style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                    if (s != null)
                      Text(
                        _subtitle(s),
                        style: textTheme.bodySmall?.copyWith(
                          color: s.inCooldown || s.capReached ? AppColors.warning : AppColors.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              if (pending)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 14),
                  child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
                )
              else
                Switch(
                  value: running,
                  onChanged: enabled && s != null ? onChanged : null,
                ),
            ],
          ),
          if (s != null) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                value: s.dailyUsageRatio,
                minHeight: 6,
                color: s.capReached ? AppColors.warning : color,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'الاستهلاك اليومي: ${s.dailyUsedLiters.toStringAsFixed(1)} من ${s.dailyCapLiters.toStringAsFixed(s.dailyCapLiters < 10 ? 1 : 0)} لتر',
              style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted),
            ),
          ],
          if (!enabled && disabledReason != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                const Icon(Icons.lock_rounded, size: 14, color: AppColors.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    disabledReason!,
                    style: textTheme.labelSmall?.copyWith(color: AppColors.warning),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
