import 'dart:math';

import 'package:flutter/material.dart';

import '../app/theme.dart';

/// Circular soil-moisture gauge with the plant's min/target band and a neon glow.
class MoistureGauge extends StatelessWidget {
  const MoistureGauge({
    super.key,
    required this.moisture,
    this.minimum,
    this.target,
    this.size = 200,
  });

  final double? moisture;
  final double? minimum;
  final double? target;
  final double size;

  Color get _color {
    final m = moisture;
    if (m == null) return AppColors.textMuted;
    if (minimum != null && m < minimum!) return AppColors.warning;
    return AppColors.accent;
  }

  String get _statusText {
    final m = moisture;
    if (m == null) return 'لا توجد قراءة';
    if (minimum != null && m < minimum!) return 'التربة جافة';
    if (target != null && m > target! + 10) return 'رطوبة عالية';
    return 'رطوبة مناسبة';
  }

  @override
  Widget build(BuildContext context) {
    final value = (moisture ?? 0).clamp(0, 100).toDouble();
    final textTheme = Theme.of(context).textTheme;
    return Semantics(
      label: 'رطوبة التربة ${moisture?.round() ?? 'غير معروفة'} بالمئة',
      child: SizedBox(
        width: size,
        height: size,
        child: TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: value),
          duration: const Duration(milliseconds: 900),
          curve: Curves.easeOutCubic,
          builder: (context, animated, _) => CustomPaint(
            painter: _GaugePainter(
              value: animated,
              color: _color,
              minimum: minimum,
              target: target,
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    moisture == null ? '--' : '${animated.round()}%',
                    style: textTheme.displaySmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: _color,
                      shadows: [Shadow(color: _color.withValues(alpha: 0.6), blurRadius: 16)],
                    ),
                  ),
                  Text('رطوبة التربة', style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
                  const SizedBox(height: 2),
                  Text(_statusText, style: textTheme.labelMedium?.copyWith(color: _color)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GaugePainter extends CustomPainter {
  _GaugePainter({required this.value, required this.color, this.minimum, this.target});

  final double value;
  final Color color;
  final double? minimum;
  final double? target;

  static const double _start = 0.75 * pi;
  static const double _sweep = 1.5 * pi;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.075;
    final rect = Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: size.width / 2 - stroke,
    );

    final track = Paint()
      ..color = AppColors.cardHigh
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, _start, _sweep, false, track);

    if (minimum != null && target != null) {
      final band = Paint()
        ..color = AppColors.accent.withValues(alpha: 0.14)
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke * 1.6;
      canvas.drawArc(rect, _start + _sweep * minimum! / 100, _sweep * (target! - minimum!) / 100, false, band);
    }

    final sweep = _sweep * value / 100;
    if (sweep > 0) {
      final glow = Paint()
        ..color = color.withValues(alpha: 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10);
      canvas.drawArc(rect, _start, sweep, false, glow);
      final arc = Paint()
        ..shader = SweepGradient(
          startAngle: _start,
          endAngle: _start + _sweep,
          colors: [color.withValues(alpha: 0.55), color],
          transform: const GradientRotation(0),
        ).createShader(rect)
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(rect, _start, sweep, false, arc);
    }

    if (minimum != null) _tick(canvas, rect, minimum!, AppColors.warning);
    if (target != null) _tick(canvas, rect, target!, AppColors.accent);
  }

  void _tick(Canvas canvas, Rect rect, double percent, Color tickColor) {
    final angle = _start + _sweep * percent / 100;
    final r = rect.width / 2;
    final c = rect.center;
    final inner = c + Offset(cos(angle), sin(angle)) * (r - 14);
    final outer = c + Offset(cos(angle), sin(angle)) * (r + 14);
    canvas.drawLine(
      inner,
      outer,
      Paint()
        ..color = tickColor
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _GaugePainter old) =>
      old.value != value || old.color != color || old.minimum != minimum || old.target != target;
}
