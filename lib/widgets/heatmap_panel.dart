import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/field_map.dart';
import '../models/moisture_heatmap.dart';
import '../providers/heatmap_provider.dart';
import 'glow_card.dart';

const String heatmapLabelAr = 'تقدير بين نقاط القياس وليس قياساً لكل نقطة';

String agoText(int? seconds) {
  if (seconds == null) return '—';
  if (seconds < 60) return 'قبل $seconds ثانية';
  if (seconds < 3600) return 'قبل ${seconds ~/ 60} دقيقة';
  return 'قبل ${seconds ~/ 3600} ساعة';
}

String _pct(double v) => v == v.roundToDouble() ? '${v.round()}%' : '${v.toStringAsFixed(1)}%';

/// The switch, the fixed "this is an estimate" text and, per zone, the colour key, the sensors used, the time of the
/// last reading and the sensors left out with their reason. Display only.
class HeatmapPanel extends StatelessWidget {
  const HeatmapPanel({super.key, required this.zones, required this.onToggle});

  final List<MapZoneItem> zones;
  final ValueChanged<bool> onToggle;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<HeatmapProvider>();
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          key: const ValueKey('heat-switch'),
          contentPadding: EdgeInsets.zero,
          value: provider.enabled,
          onChanged: onToggle,
          title: const Text('الخريطة الحرارية للرطوبة'),
          subtitle: const Text('طبقة شفافة تقدّر الرطوبة بين الحساسات داخل حدود الأرض.'),
        ),
        if (provider.enabled) ...[
          Text(
            heatmapLabelAr,
            key: const ValueKey('heat-label'),
            style: text.bodyMedium?.copyWith(color: AppColors.warning, fontWeight: FontWeight.w800),
          ),
          for (final z in zones) Padding(padding: const EdgeInsets.only(top: 8), child: _ZoneHeat(zone: z, provider: provider)),
        ],
      ],
    );
  }
}

class _ZoneHeat extends StatelessWidget {
  const _ZoneHeat({required this.zone, required this.provider});

  final MapZoneItem zone;
  final HeatmapProvider provider;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final muted = text.bodySmall?.copyWith(color: AppColors.textSecondary);
    final map = provider.mapOf(zone.zoneId);
    final error = provider.errorOf(zone.zoneId);
    return GlowCard(
      key: ValueKey('heat-info-${zone.zoneId}'),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(zone.name, style: text.titleSmall?.copyWith(fontWeight: FontWeight.w800)),
          if (map == null && error == null) Text('جارٍ حساب التقدير…', style: muted),
          if (error != null) Text(error.message, key: ValueKey('heat-error-${zone.zoneId}'), style: text.bodySmall?.copyWith(color: AppColors.warning)),
          if (map != null) ...[
            if (!map.available)
              Container(
                key: ValueKey('heat-unavailable-${zone.zoneId}'),
                margin: const EdgeInsets.only(top: 6),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppColors.warning.withValues(alpha: 0.12),
                  borderRadius: AppDecorations.radiusSmall,
                  border: Border.all(color: AppColors.warning),
                ),
                child: Text(map.messageAr ?? '', style: text.bodyMedium),
              )
            else ...[
              const SizedBox(height: 6),
              HeatLegend(thresholds: map.thresholds, farDistanceM: map.farDistanceM),
            ],
            const SizedBox(height: 6),
            Text('الحساسات المستخدمة: ${map.sensorsUsed}', key: ValueKey('heat-used-${zone.zoneId}')),
            Text('آخر قراءة: ${agoText(map.lastReadingSecondsAgo)}', key: ValueKey('heat-last-${zone.zoneId}')),
            if (map.excluded.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text('حساسات مستبعدة: ${map.excluded.length}', key: ValueKey('heat-excluded-${zone.zoneId}'), style: const TextStyle(fontWeight: FontWeight.w700)),
              for (final e in map.excluded) Text('• ${e.name}: ${e.reasonAr}', style: muted),
            ],
            Text('تُعدّ القراءة حديثة حتى ${map.freshnessSeconds} ثانية، وهو حد اتصال الجهاز في النظام.', style: muted),
          ],
        ],
      ),
    );
  }
}

/// The colour key: a gradient over 0–100 % with the plant's own limits (dry / good / wet), and the faint "far from any
/// sensor" swatch.
class HeatLegend extends StatelessWidget {
  const HeatLegend({super.key, required this.thresholds, required this.farDistanceM});

  final HeatmapThresholds? thresholds;
  final double farDistanceM;

  @override
  Widget build(BuildContext context) {
    final t = thresholds;
    final text = Theme.of(context).textTheme.bodySmall;
    final colors = [for (var v = 0; v <= 100; v += 5) HeatPalette.colorOf(v.toDouble(), t).withValues(alpha: HeatPalette.alpha + 0.3)];
    Widget swatch(Color c, String label) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 14, height: 14, decoration: BoxDecoration(color: c.withValues(alpha: HeatPalette.alpha + 0.3), borderRadius: BorderRadius.circular(3), border: Border.all(color: c))),
            const SizedBox(width: 6),
            Flexible(child: Text(label, style: text)),
          ],
        );
    return Column(
      key: const ValueKey('heat-legend'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          height: 12,
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(6), gradient: LinearGradient(colors: colors)),
        ),
        const SizedBox(height: 4),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [Text('0%', style: text), Text('رطوبة التربة', style: text), Text('100%', style: text)],
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 14,
          runSpacing: 4,
          children: t == null
              ? [Text('لا يوجد نبات للمجموعة، فالتدرج عام من 0 إلى 100% بلا حدود للحالات.', style: text)]
              : [
                  swatch(AppColors.warning, 'جاف: أقل من ${_pct(t.moistureMin)}'),
                  swatch(AppColors.accent, 'جيد: ${_pct(t.moistureMin)} إلى ${_pct(t.wetAbove)}'),
                  swatch(AppColors.water, 'رطب: أكثر من ${_pct(t.wetAbove)}'),
                ],
        ),
        const SizedBox(height: 4),
        swatch(AppColors.textMuted.withValues(alpha: 0.4), 'بعيدة عن أي حساس (أكثر من ${farDistanceM.round()} م): باهتة وتخمين'),
      ],
    );
  }
}
