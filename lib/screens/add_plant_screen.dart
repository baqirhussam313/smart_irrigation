import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/app_exception.dart';
import '../core/dropdown_utils.dart';
import '../core/result.dart';
import '../core/validators.dart';
import '../models/ai_advice.dart';
import '../models/plant.dart';
import '../models/zone.dart';
import '../providers/advisor_provider.dart';
import '../providers/plants_provider.dart';
import '../widgets/ai_advice_widgets.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';

/// نبات جديد — a plant with its Kc (required) and soil needs. Pops with the created [Plant]
/// so the screen that opened it (the zone form) can select it.
class AddPlantScreen extends StatefulWidget {
  const AddPlantScreen({super.key});

  @override
  State<AddPlantScreen> createState() => _AddPlantScreenState();
}

class _AddPlantScreenState extends State<AddPlantScreen> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _kc = TextEditingController();
  final _kcNote = TextEditingController();
  final _moistureMin = TextEditingController(text: '30');
  final _moistureTarget = TextEditingController(text: '60');
  final _n = TextEditingController(text: '40');
  final _p = TextEditingController(text: '25');
  final _k = TextEditingController(text: '35');
  bool _saving = false;
  bool _suggesting = false;
  String? _startFromId; // the "start from a plant" choice; an id, because the plant objects are replaced on every reload
  PlantAdvice? _suggestion; // shown with its banner; the fields below stay editable and unsaved

  @override
  void dispose() {
    for (final c in [_name, _kc, _kcNote, _moistureMin, _moistureTarget, _n, _p, _k]) {
      c.dispose();
    }
    super.dispose();
  }

  /// Copies the soil needs of an existing plant. Kc is never copied: the user must enter it.
  void _prefill(Plant plant) {
    setState(() {
      _startFromId = plant.id;
      _moistureMin.text = plant.moistureMin.toString();
      _moistureTarget.text = plant.moistureTarget.toString();
      _n.text = plant.nitrogen.toString();
      _p.text = plant.phosphorus.toString();
      _k.text = plant.potassium.toString();
    });
  }

  /// Asks the advisor for values and puts them in the form. Nothing is saved until the user presses save.
  Future<void> _suggest() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      AppSnackbar.error(context, const AppException(AppErrorType.validation, 'أدخل اسم النبات أولاً.'));
      return;
    }
    setState(() => _suggesting = true);
    final result = await context.read<AdvisorProvider>().suggest(name);
    if (!mounted) return;
    setState(() => _suggesting = false);
    switch (result) {
      case Failure(:final error):
        AppSnackbar.error(context, AppException(error.type, advisorErrorText(error), code: error.code));
      case Success(:final value):
        final v = value.suggested;
        setState(() {
          _suggestion = value;
          if (v != null) {
            if (v.kc != null) _kc.text = v.kc.toString();
            if (v.kc != null) _kcNote.text = 'اقتراح من الذكاء الاصطناعي، غير موثّق';
            if (v.moistureMin != null) _moistureMin.text = v.moistureMin.toString();
            if (v.moistureTarget != null) _moistureTarget.text = v.moistureTarget.toString();
            if (v.nitrogen != null) _n.text = v.nitrogen.toString();
            if (v.phosphorus != null) _p.text = v.phosphorus.toString();
            if (v.potassium != null) _k.text = v.potassium.toString();
          }
        });
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    final min = parseNumber(_moistureMin.text)!;
    final target = parseNumber(_moistureTarget.text)!;
    if (min >= target) {
      AppSnackbar.error(
        context,
        const AppException(AppErrorType.validation, 'الرطوبة الدنيا يجب أن تكون أقل من المستهدفة.'),
      );
      return;
    }
    setState(() => _saving = true);
    final result = await context.read<PlantsProvider>().create(
          NewPlant(
            nameAr: _name.text.trim(),
            kc: parseNumber(_kc.text)!,
            kcSourceNote: _kcNote.text.trim(),
            moistureMin: min,
            moistureTarget: target,
            nitrogen: parseNumber(_n.text)!,
            phosphorus: parseNumber(_p.text)!,
            potassium: parseNumber(_k.text)!,
          ),
        );
    if (!mounted) return;
    setState(() => _saving = false);
    AppSnackbar.result(context, result, onSuccess: (plant) => 'تمت إضافة النبات "${plant.nameAr}".');
    if (result case Success(:final value)) Navigator.of(context).pop(value);
  }

  Widget _number(TextEditingController c, String label, double min, double max, {String? helper}) => TextFormField(
        controller: c,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(labelText: label, helperText: helper),
        validator: (v) => validateRange(v, label: label, min: min, max: max),
      );

  @override
  Widget build(BuildContext context) {
    final existing = uniqueBy(context.watch<PlantsProvider>().plants, (p) => p.id);
    final startFrom = validDropdownValue(_startFromId, [for (final p in existing) p.id]);
    return Scaffold(
      appBar: AppBar(title: const Text('نبات جديد')),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (existing.isNotEmpty) ...[
                DropdownButtonFormField<String>(
                  // New key whenever the choices change, so a plant that disappeared can no longer stay selected.
                  key: ValueKey('start-from-${existing.map((p) => p.id).join(',')}-$startFrom'),
                  initialValue: startFrom,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'ابدأ من نبات جاهز (اختياري)',
                    helperText: 'يملأ احتياج الرطوبة والمغذيات فقط. معامل Kc تدخله أنت.',
                  ),
                  items: [for (final p in existing) DropdownMenuItem(value: p.id, child: Text(p.nameAr))],
                  onChanged: (id) {
                    final plant = existing.where((p) => p.id == id).firstOrNull;
                    if (plant != null) _prefill(plant);
                  },
                ),
                const SizedBox(height: 16),
              ],
              TextFormField(
                controller: _name,
                maxLength: 80,
                decoration: const InputDecoration(labelText: 'اسم النبات'),
                validator: (v) => (v == null || v.trim().isEmpty) ? 'أدخل اسم النبات.' : null,
              ),
              OutlinedButton.icon(
                key: const ValueKey('ai-suggest-button'),
                onPressed: _suggesting ? null : _suggest,
                icon: _suggesting
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.auto_awesome_rounded),
                label: const Text('اقترح قيماً'),
              ),
              if (_suggesting) const AiWaitIndicator(text: 'جاري إعداد الاقتراح'),
              if (_suggestion != null) ...[
                const SizedBox(height: 8),
                const AiBanner(),
                const SizedBox(height: 6),
                Text(
                  _suggestion!.isTemplate
                      ? 'تعذّر الوصول إلى المستشار الآن. أدخل القيم يدوياً.'
                      : '${_suggestion!.summaryAr}${_suggestion!.confidence == null ? '' : ' (الثقة: ${_suggestion!.confidence!.labelAr})'}',
                  key: const ValueKey('ai-suggestion-summary'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                ),
                if (_suggestion!.kcNoteAr != null)
                  Text(
                    _suggestion!.kcNoteAr!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.warning),
                  ),
              ],
              const SizedBox(height: 12),
              _number(_kc, 'معامل المحصول Kc', 0.05, 1.5, helper: 'مطلوب. لا توجد قيمة افتراضية.'),
              const SizedBox(height: 8),
              TextFormField(
                controller: _kcNote,
                maxLength: 300,
                decoration: const InputDecoration(labelText: 'مصدر قيمة Kc (اختياري)', helperText: 'مثال: FAO-56'),
              ),
              const SectionTitle('احتياج التربة', icon: Icons.opacity_rounded),
              Row(
                children: [
                  Expanded(child: _number(_moistureMin, 'رطوبة دنيا %', 0, 100)),
                  const SizedBox(width: 12),
                  Expanded(child: _number(_moistureTarget, 'رطوبة مستهدفة %', 0, 100)),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(child: _number(_n, 'N', 0, 1999)),
                  const SizedBox(width: 8),
                  Expanded(child: _number(_p, 'P', 0, 1999)),
                  const SizedBox(width: 8),
                  Expanded(child: _number(_k, 'K', 0, 1999)),
                ],
              ),
              const SizedBox(height: 4),
              Text('N وP وK بوحدة mg/kg.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.check_rounded),
                label: const Text('حفظ النبات'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
