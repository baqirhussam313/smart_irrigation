import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/env_config.dart';
import '../app/theme.dart';
import '../core/app_exception.dart';
import '../models/ai_advice.dart';
import '../providers/advisor_provider.dart';
import '../providers/plants_provider.dart';
import 'app_snackbar.dart';

/// The banner every AI text and suggestion carries.
class AiBanner extends StatelessWidget {
  const AiBanner({super.key, this.text = aiBannerAr});

  final String text;

  @override
  Widget build(BuildContext context) => Container(
        key: const ValueKey('ai-banner'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: AppColors.warning.withValues(alpha: 0.12),
          borderRadius: AppDecorations.radiusSmall,
          border: Border.all(color: AppColors.warning.withValues(alpha: 0.5)),
        ),
        child: Row(
          children: [
            const Icon(Icons.auto_awesome_rounded, size: 16, color: AppColors.warning),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: AppColors.warning)),
            ),
          ],
        ),
      );
}

/// Shown while an AI call is running (it may take up to [EnvConfig.aiAttemptSeconds] seconds).
class AiWaitIndicator extends StatelessWidget {
  const AiWaitIndicator({super.key, this.text = 'الذكاء الاصطناعي يعمل على طلبك'});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        key: const ValueKey('ai-wait'),
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const LinearProgressIndicator(),
            const SizedBox(height: 6),
            Text(
              '$text… قد يستغرق حتى ${EnvConfig.aiAttemptSeconds} ثانية',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
            ),
          ],
        ),
      );
}

/// Arabic message for an advisor failure; "المستشار غير مفعّل" when the backend has no key.
String advisorErrorText(AppException error) => switch (error.code) {
      'advisor_disabled' => aiDisabledAr,
      'plant_not_linked' || 'plant_not_found' => 'اربط هذه النبتة بمجموعة أولاً',
      _ => error.message,
    };

class _AdvisorError extends StatelessWidget {
  const _AdvisorError(this.error);

  final AppException error;

  @override
  Widget build(BuildContext context) {
    final disabled = error.code == 'advisor_disabled';
    return Row(
      children: [
        Icon(disabled ? Icons.block_rounded : Icons.info_outline_rounded, size: 18, color: AppColors.textSecondary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            advisorErrorText(error),
            key: const ValueKey('ai-error'),
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary),
          ),
        ),
      ],
    );
  }
}

String _fmt(double v) => v == v.roundToDouble() ? v.round().toString() : v.toString();

/// "نصائح الذكاء الاصطناعي" for one plant: advice text, and suggested values the user approves or rejects.
class PlantAdvicePanel extends StatefulWidget {
  const PlantAdvicePanel({super.key, required this.plantId, this.linked = true});

  final String plantId;

  /// False when no zone uses this plant: the button then explains what to do instead of calling the server.
  final bool linked;

  @override
  State<PlantAdvicePanel> createState() => _PlantAdvicePanelState();
}

class _PlantAdvicePanelState extends State<PlantAdvicePanel> {
  String get plantId => widget.plantId;
  bool _showNotLinked = false;

  @override
  void initState() {
    super.initState();
    // Show advice that was generated earlier. This reads stored data and never calls Gemini.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<AdvisorProvider>().loadAdvice(plantId);
    });
  }

  Future<void> _approve(BuildContext context, PlantAdvice advice) async {
    final advisor = context.read<AdvisorProvider>();
    final plants = context.read<PlantsProvider>();
    final result = await advisor.approve(plantId, advice.id!);
    if (!context.mounted) return;
    AppSnackbar.result(
      context,
      result,
      onSuccess: (d) => d.skipped.isEmpty
          ? 'تم تطبيق القيم المقترحة.'
          : 'تم تطبيق القيم المقترحة، وبقي معامل Kc الذي أدخلته كما هو.',
    );
    if (result.isSuccess) await plants.load();
  }

  Future<void> _reject(BuildContext context, PlantAdvice advice) async {
    final result = await context.read<AdvisorProvider>().reject(plantId, advice.id!);
    if (!context.mounted) return;
    AppSnackbar.result(context, result, onSuccess: (_) => 'تم تجاهل الاقتراح.');
  }

  @override
  Widget build(BuildContext context) {
    final advisor = context.watch<AdvisorProvider>();
    final advice = advisor.adviceFor(plantId);
    final error = advisor.adviceError(plantId);
    final busy = advisor.plantBusy(plantId);
    final textTheme = Theme.of(context).textTheme;
    return Column(
      key: ValueKey('ai-advice-$plantId'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.auto_awesome_rounded, color: AppColors.accent, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text('نصائح الذكاء الاصطناعي', style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700))),
            if (busy)
              const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            else
              TextButton(
                key: ValueKey('ai-advice-button-$plantId'),
                onPressed: widget.linked ? () => advisor.generate(plantId) : () => setState(() => _showNotLinked = true),
                child: Text(advice == null ? 'احصل على نصيحة' : 'نصيحة جديدة'),
              ),
          ],
        ),
        if (busy) const AiWaitIndicator(text: 'جاري إعداد النصيحة'),
        if (_showNotLinked && !widget.linked)
          Text(
            'اربط هذه النبتة بمجموعة أولاً',
            key: const ValueKey('ai-not-linked'),
            style: textTheme.bodyMedium?.copyWith(color: AppColors.warning),
          ),
        if (error != null) _AdvisorError(error),
        if (advice != null) ...[
          const SizedBox(height: 8),
          const AiBanner(),
          const SizedBox(height: 8),
          if (advice.isTemplate) Text('رسالة ثابتة: تعذّر الوصول إلى المستشار الآن.', style: textTheme.bodySmall?.copyWith(color: AppColors.warning)),
          Text(advice.summaryAr, key: const ValueKey('ai-summary'), style: textTheme.bodyMedium),
          if (!advice.isTemplate) ...[
            const SizedBox(height: 8),
            _note(context, Icons.water_drop_rounded, 'الري', advice.wateringNotesAr),
            _note(context, Icons.science_rounded, 'التسميد', advice.fertilizerNotesAr),
            _note(context, Icons.warning_amber_rounded, 'علامات تحذيرية', advice.warningSignsAr),
          ],
          if (advice.hasSuggestions) ...[
            const SizedBox(height: 10),
            _suggestions(context, advice),
            if (advice.isPending) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('ai-approve'),
                      onPressed: busy ? null : () => _approve(context, advice),
                      child: const Text('اعتماد القيم'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('ai-reject'),
                      onPressed: busy ? null : () => _reject(context, advice),
                      child: const Text('تجاهل'),
                    ),
                  ),
                ],
              ),
            ] else
              Text(
                advice.status == 'approved' ? 'تم اعتماد هذه القيم.' : 'تم تجاهل هذه القيم.',
                style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
              ),
          ],
        ],
      ],
    );
  }

  Widget _note(BuildContext context, IconData icon, String title, String text) => Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 16, color: AppColors.textSecondary),
            const SizedBox(width: 8),
            Expanded(
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(text: '$title: ', style: const TextStyle(fontWeight: FontWeight.w700)),
                  TextSpan(text: text),
                ]),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        ),
      );

  Widget _suggestions(BuildContext context, PlantAdvice advice) {
    final v = advice.suggested!;
    final rows = <String>[
      if (v.kc != null) 'Kc: ${_fmt(v.kc!)}',
      if (v.moistureMin != null) 'رطوبة دنيا: ${_fmt(v.moistureMin!)}%',
      if (v.moistureTarget != null) 'رطوبة مستهدفة: ${_fmt(v.moistureTarget!)}%',
      if (v.nitrogen != null) 'N: ${_fmt(v.nitrogen!)}',
      if (v.phosphorus != null) 'P: ${_fmt(v.phosphorus!)}',
      if (v.potassium != null) 'K: ${_fmt(v.potassium!)}',
    ];
    final textTheme = Theme.of(context).textTheme;
    return Container(
      key: const ValueKey('ai-suggestions'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: AppColors.cardHigh, borderRadius: AppDecorations.radiusSmall),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'قيم مقترحة${advice.confidence == null ? '' : ' (الثقة: ${advice.confidence!.labelAr})'}',
            style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Wrap(spacing: 12, runSpacing: 4, children: [for (final r in rows) Text(r, style: textTheme.bodyMedium)]),
          if (advice.kcNoteAr != null) ...[
            const SizedBox(height: 6),
            Text(advice.kcNoteAr!, key: const ValueKey('ai-kc-note'), style: textTheme.bodySmall?.copyWith(color: AppColors.warning)),
          ],
        ],
      ),
    );
  }
}

/// "اشرح لي": why the system acted or waited in a zone.
class ZoneExplanationPanel extends StatelessWidget {
  const ZoneExplanationPanel({super.key, required this.zoneId});

  final int zoneId;

  @override
  Widget build(BuildContext context) {
    final advisor = context.watch<AdvisorProvider>();
    final explanation = advisor.explanationFor(zoneId);
    final error = advisor.explanationError(zoneId);
    final busy = advisor.zoneBusy(zoneId);
    final textTheme = Theme.of(context).textTheme;
    return Column(
      key: ValueKey('ai-explain-$zoneId'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.lightbulb_outline_rounded, color: AppColors.accent, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text('اشرح لي', style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700))),
            if (busy)
              const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            else
              TextButton(
                key: ValueKey('ai-explain-button-$zoneId'),
                onPressed: () => advisor.explain(zoneId),
                child: Text(explanation == null ? 'اشرح قرار النظام' : 'تحديث'),
              ),
          ],
        ),
        if (busy) const AiWaitIndicator(text: 'جاري إعداد الشرح'),
        if (error != null) _AdvisorError(error),
        if (explanation != null) ...[
          const SizedBox(height: 8),
          const AiBanner(),
          const SizedBox(height: 8),
          if (explanation.isTemplate)
            Text('رسالة ثابتة: تعذّر الوصول إلى المستشار الآن.', style: textTheme.bodySmall?.copyWith(color: AppColors.warning)),
          Text(explanation.textAr, key: const ValueKey('ai-explanation'), style: textTheme.bodyMedium),
        ],
      ],
    );
  }
}
