import 'package:flutter/material.dart';

import '../app/theme.dart';

/// Small badge showing one nutrient (N, P or K), optionally against the plant need.
class NpkBadge extends StatelessWidget {
  const NpkBadge({
    super.key,
    required this.symbol,
    required this.labelAr,
    required this.value,
    this.need,
    this.unit = 'mg/kg',
  });

  final String symbol;
  final String labelAr;
  final double? value;
  final double? need;
  final String unit;

  bool get _low => value != null && need != null && value! < need! * 0.8;

  @override
  Widget build(BuildContext context) {
    final color = value == null ? AppColors.textMuted : (_low ? AppColors.warning : AppColors.accent);
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.cardHigh,
        borderRadius: AppDecorations.radiusSmall,
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withValues(alpha: 0.15),
              border: Border.all(color: color),
            ),
            child: Text(symbol, style: TextStyle(color: color, fontWeight: FontWeight.w800)),
          ),
          const SizedBox(width: 8),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(labelAr, style: textTheme.labelSmall?.copyWith(color: AppColors.textSecondary)),
              Text(
                value == null
                    ? (need == null ? '--' : 'المطلوب ${need!.round()}')
                    : need == null
                        ? value!.toStringAsFixed(0)
                        : '${value!.toStringAsFixed(0)} / ${need!.round()}',
                style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                textDirection: TextDirection.ltr,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Row of N, P, K badges.
class NpkRow extends StatelessWidget {
  const NpkRow({super.key, this.n, this.p, this.k, this.needN, this.needP, this.needK});

  final double? n;
  final double? p;
  final double? k;
  final double? needN;
  final double? needP;
  final double? needK;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.center,
      children: [
        NpkBadge(symbol: 'N', labelAr: 'نيتروجين', value: n, need: needN),
        NpkBadge(symbol: 'P', labelAr: 'فسفور', value: p, need: needP),
        NpkBadge(symbol: 'K', labelAr: 'بوتاسيوم', value: k, need: needK),
      ],
    );
  }
}
