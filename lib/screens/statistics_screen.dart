import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/plant.dart';
import '../models/weekly_stats.dart';
import '../providers/map_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/stats_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';
import '../widgets/savings_comparison_card.dart';
import '../widgets/water_chart.dart';

/// الإحصائيات — water consumption chart, soil/fertilizer summaries and the PDF report.
class StatisticsScreen extends StatelessWidget {
  const StatisticsScreen({super.key});

  Future<void> _export(BuildContext context) async {
    final share = await showModalBottomSheet<bool>(
      context: context,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('تصدير تقرير الاستدامة',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 12),
              ListTile(
                leading: const Icon(Icons.share_rounded, color: AppColors.accent),
                title: const Text('مشاركة ملف PDF'),
                subtitle: const Text('واتساب، البريد، Google Drive...'),
                onTap: () => Navigator.of(context).pop(true),
              ),
              ListTile(
                leading: const Icon(Icons.save_alt_rounded, color: AppColors.accent),
                title: const Text('حفظ أو طباعة'),
                subtitle: const Text('حفظ كملف PDF على الجهاز أو طباعته'),
                onTap: () => Navigator.of(context).pop(false),
              ),
            ],
          ),
        ),
      ),
    );
    if (share == null || !context.mounted) return;
    final stats = context.read<StatsProvider>().stats;
    final Plant? plant = context.read<PlantsProvider>().plantById(stats?.activePlantId);
    // The user's own aerial photo lives on this device: it is read here (if there is one) for the report's land map.
    final map = context.read<MapProvider>();
    await map.loadAerial();
    if (!context.mounted) return;
    final result = await context.read<StatsProvider>().exportReport(share: share, plant: plant, aerial: map.aerial);
    if (context.mounted) AppSnackbar.result(context, result, onSuccess: (m) => m);
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<StatsProvider>();
    final zones = context.watch<ZonesProvider>().zones;
    final selectedZone = zones.any((z) => z.id == provider.zoneId) ? provider.zoneId : zones.firstOrNull?.id;
    final stats = provider.stats;
    final textTheme = Theme.of(context).textTheme;
    return RefreshIndicator(
      color: AppColors.accent,
      backgroundColor: AppColors.card,
      onRefresh: provider.load,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Text('الإحصائيات', style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
          if (zones.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final z in zones)
                  ChoiceChip(
                    label: Text(z.name),
                    selected: z.id == selectedZone,
                    onSelected: (_) => provider.setZone(z.id),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          SegmentedButton<StatsRange>(
            segments: const [
              ButtonSegment(value: StatsRange.daily, label: Text('يومي'), icon: Icon(Icons.today_rounded)),
              ButtonSegment(value: StatsRange.weekly, label: Text('أسبوعي'), icon: Icon(Icons.date_range_rounded)),
            ],
            selected: {provider.range},
            showSelectedIcon: false,
            onSelectionChanged: (s) => provider.setRange(s.first),
          ),
          const SizedBox(height: 16),
          GlowCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        provider.range == StatsRange.daily ? 'استهلاك المياه — آخر 7 أيام' : 'استهلاك المياه — آخر 8 أسابيع',
                        style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    if (provider.loading)
                      const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 16,
                  runSpacing: 4,
                  children: [
                    _legend(AppColors.accent, 'الاستهلاك الفعلي (لتر)'),
                    _legend(AppColors.textMuted, 'الجدول الثابت'),
                  ],
                ),
                const SizedBox(height: 16),
                if (stats == null)
                  SizedBox(
                    height: 220,
                    child: Center(
                      child: provider.loading
                          ? const CircularProgressIndicator()
                          : Text(provider.error?.message ?? 'لا توجد بيانات', textAlign: TextAlign.center),
                    ),
                  )
                else
                  WaterChart(points: stats.points),
              ],
            ),
          ),
          if (stats != null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _metric(context, 'إجمالي المياه', '${stats.totalWaterLiters.round()}', 'لتر · آخر 7 أيام', AppColors.water),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _metric(
                    context,
                    'المياه الموفرة',
                    '${stats.waterSavedLiters.round()}',
                    'لتر (${stats.savedPercent.round()}%) · آخر 7 أيام',
                    AppColors.accent,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '$kWaterSavedNoteAr: الجدول الثابت مرتان يومياً × 10 دقائق × 12 لتر/دقيقة = 240 لتر/يوم، مطروحاً منه التشغيل الفعلي.',
              key: const ValueKey('stats-saved-note'),
              style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
            ),
            if (stats.savingExcludedReasonAr != null)
              Text(
                stats.savingExcludedReasonAr!,
                key: const ValueKey('stats-saving-excluded'),
                style: textTheme.bodySmall?.copyWith(color: AppColors.warning),
              ),
            if (provider.comparison != null) ...[
              const SizedBox(height: 16),
              SavingsComparisonCard(comparison: provider.comparison!),
            ],
            const SizedBox(height: 20),
            const SectionTitle('جودة التربة', icon: Icons.landscape_rounded),
            _SoilCard(soil: stats.soil),
            const SizedBox(height: 20),
            const SectionTitle('استهلاك السماد', icon: Icons.science_rounded),
            _FertilizerCard(fertilizer: stats.fertilizer),
          ],
          const SizedBox(height: 24),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: stats == null || provider.exporting ? null : () => _export(context),
              icon: provider.exporting
                  ? const SizedBox(
                      width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.onAccent))
                  : const Icon(Icons.picture_as_pdf_rounded),
              label: const Text('تصدير تقرير الاستدامة (PDF)'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _legend(Color color, String text) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 10, height: 10, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3))),
          const SizedBox(width: 6),
          Text(text, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
        ],
      );

  Widget _metric(BuildContext context, String label, String value, String unit, Color color) {
    final textTheme = Theme.of(context).textTheme;
    return GlowCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
          const SizedBox(height: 4),
          Text(value, style: textTheme.headlineSmall?.copyWith(color: color, fontWeight: FontWeight.w800)),
          Text(unit, style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted)),
        ],
      ),
    );
  }
}

class _SoilCard extends StatelessWidget {
  const _SoilCard({required this.soil});

  final SoilSummary soil;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final score = soil.score;
    final color = score == null
        ? AppColors.textMuted
        : score >= 60
            ? AppColors.accent
            : score >= 40
                ? AppColors.warning
                : AppColors.danger;
    String v(double? x, [String unit = '']) => x == null ? '--' : '${x.toStringAsFixed(1)}$unit';
    return GlowCard(
      child: Row(
        children: [
          SizedBox(
            width: 84,
            height: 84,
            child: Stack(
              alignment: Alignment.center,
              children: [
                SizedBox.expand(
                  child: CircularProgressIndicator(
                    value: (score ?? 0) / 100,
                    strokeWidth: 8,
                    color: color,
                    strokeCap: StrokeCap.round,
                  ),
                ),
                Text(score == null ? '--' : '$score',
                    style: textTheme.titleLarge?.copyWith(color: color, fontWeight: FontWeight.w800)),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('الحالة: ${soil.labelAr}',
                    style: textTheme.titleMedium?.copyWith(color: color, fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                Text('متوسط الرطوبة: ${v(soil.avgMoisture, '%')}', style: textTheme.bodySmall),
                Text('N: ${v(soil.avgNitrogen)}  ·  P: ${v(soil.avgPhosphorus)}  ·  K: ${v(soil.avgPotassium)}',
                    style: textTheme.bodySmall, textDirection: TextDirection.ltr),
                Text('mg/kg', style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _FertilizerCard extends StatelessWidget {
  const _FertilizerCard({required this.fertilizer});

  final FertilizerSummary fertilizer;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    Widget cell(String symbol, String name, double grams) => Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 12),
            decoration: BoxDecoration(color: AppColors.cardHigh, borderRadius: AppDecorations.radiusSmall),
            child: Column(
              children: [
                Text(symbol, style: const TextStyle(color: AppColors.accent, fontWeight: FontWeight.w800, fontSize: 18)),
                Text(grams.toStringAsFixed(0), style: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
                Text('غرام $name', style: textTheme.labelSmall?.copyWith(color: AppColors.textSecondary)),
              ],
            ),
          ),
        );
    return GlowCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('إجمالي محلول السماد: ${fertilizer.liters.toStringAsFixed(2)} لتر (تركيبة 20-10-15)',
              style: textTheme.bodyMedium),
          const SizedBox(height: 12),
          Row(
            children: [
              cell('N', 'نيتروجين', fertilizer.nitrogenGrams),
              const SizedBox(width: 8),
              cell('P', 'فسفور', fertilizer.phosphorusGrams),
              const SizedBox(width: 8),
              cell('K', 'بوتاسيوم', fertilizer.potassiumGrams),
            ],
          ),
        ],
      ),
    );
  }
}
