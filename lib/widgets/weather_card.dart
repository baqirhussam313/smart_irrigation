import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../models/weather_info.dart';
import 'glow_card.dart';

/// Current weather plus the AI decision text that depends on it.
class WeatherCard extends StatelessWidget {
  const WeatherCard({super.key, required this.weather, this.aiDecision});

  final WeatherInfo? weather;
  final String? aiDecision;

  static IconData iconFor(int? code) {
    if (code == null) return Icons.cloud_off_rounded;
    if (code == 0 || code == 1) return Icons.wb_sunny_rounded;
    if (code == 2) return Icons.wb_cloudy_rounded;
    if (code == 3 || code == 45 || code == 48) return Icons.cloud_rounded;
    if (code >= 95) return Icons.thunderstorm_rounded;
    if (code >= 71 && code <= 86 && code != 80 && code != 81 && code != 82) return Icons.ac_unit_rounded;
    return Icons.umbrella_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final w = weather;
    final textTheme = Theme.of(context).textTheme;
    final rain = w?.rainProbability;
    final rainy = rain != null && rain >= 60;
    final decision = (w?.aiDecision.isNotEmpty ?? false) ? w!.aiDecision : aiDecision;
    return GlowCard(
      active: rainy,
      glowColor: AppColors.water,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(iconFor(w?.weatherCode), size: 40, color: rainy ? AppColors.water : AppColors.warning),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      w?.temperature == null ? '--°' : '${w!.temperature!.round()}°',
                      style: textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    Text(
                      w?.conditionAr ?? 'جاري تحميل الطقس...',
                      style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary),
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.grain_rounded, size: 18, color: AppColors.water),
                      const SizedBox(width: 4),
                      Text(
                        rain == null ? '--' : '$rain%',
                        style: textTheme.titleMedium?.copyWith(
                          color: AppColors.water,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  Text('احتمال المطر', style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted)),
                ],
              ),
            ],
          ),
          if (w != null && (w.humidity != null || w.windSpeed != null)) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 16,
              children: [
                if (w.humidity != null) _meta(context, Icons.water_drop_outlined, 'رطوبة الجو ${w.humidity!.round()}%'),
                if (w.windSpeed != null) _meta(context, Icons.air_rounded, 'الرياح ${w.windSpeed!.round()} كم/س'),
                if (w.stale) _meta(context, Icons.history_rounded, 'بيانات غير محدثة'),
              ],
            ),
          ],
          if (decision != null && decision.isNotEmpty) ...[
            const Divider(height: 24),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.auto_awesome_rounded, color: AppColors.accent, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('قرار الذكاء الاصطناعي',
                          style: textTheme.labelMedium?.copyWith(color: AppColors.accent)),
                      const SizedBox(height: 2),
                      Text(decision, style: textTheme.bodyMedium),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _meta(BuildContext context, IconData icon, String text) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: AppColors.textMuted),
          const SizedBox(width: 4),
          Text(text, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: AppColors.textSecondary)),
        ],
      );
}
