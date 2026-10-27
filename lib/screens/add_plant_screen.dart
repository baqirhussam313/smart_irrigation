import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/app_exception.dart';
import '../core/validators.dart';
import '../models/plant.dart';
import '../models/zone.dart';
import '../providers/plants_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';

/// إضافة نبات بالمساحة — a new plant (Kc is required) and the zone area it covers.
class AddPlantScreen extends StatefulWidget {
  const AddPlantScreen({super.key, required this.zone});

  final Zone zone;

  @override
  State<AddPlantScreen> createState() => _AddPlantScreenState();
}

class _AddPlantScreenState extends State<AddPlantScreen> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _kc = TextEditingController();
  final _kcNote = TextEditingController();
  late final TextEditingController _area;
  final _moistureMin = TextEditingController(text: '30');
  final _moistureTarget = TextEditingController(text: '60');
  final _n = TextEditingController(text: '40');
  final _p = TextEditingController(text: '25');
  final _k = TextEditingController(text: '35');
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final area = widget.zone.areaM2;
    _area = TextEditingController(text: area > 0 ? area.toString() : '');
  }

  @override
  void dispose() {
    for (final c in [_name, _kc, _kcNote, _area, _moistureMin, _moistureTarget, _n, _p, _k]) {
      c.dispose();
    }
    super.dispose();
  }

  /// Copies the soil needs of an existing plant. Kc is never copied: the user must enter it.
  void _prefill(Plant plant) {
    setState(() {
      _moistureMin.text = plant.moistureMin.toString();
      _moistureTarget.text = plant.moistureTarget.toString();
      _n.text = plant.nitrogen.toString();
      _p.text = plant.phosphorus.toString();
      _k.text = plant.potassium.toString();
    });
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
    final result = await context.read<ZonesProvider>().addPlant(
          widget.zone.id,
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
          areaM2: parseNumber(_area.text)!,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    AppSnackbar.result(context, result, onSuccess: (zone) => 'تمت إضافة النبات إلى "${zone.name}".');
    if (result.isSuccess) Navigator.of(context).pop(true);
  }

  Widget _number(TextEditingController c, String label, double min, double max, {String? helper}) => TextFormField(
        controller: c,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(labelText: label, helperText: helper),
        validator: (v) => validateRange(v, label: label, min: min, max: max),
      );

  @override
  Widget build(BuildContext context) {
    final existing = context.watch<PlantsProvider>().plants;
    return Scaffold(
      appBar: AppBar(title: Text('نبات جديد لـ ${widget.zone.name}')),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (existing.isNotEmpty) ...[
                DropdownButtonFormField<Plant>(
                  decoration: const InputDecoration(
                    labelText: 'ابدأ من نبات جاهز (اختياري)',
                    helperText: 'يملأ احتياج الرطوبة والمغذيات فقط. معامل Kc تدخله أنت.',
                  ),
                  items: [for (final p in existing) DropdownMenuItem(value: p, child: Text(p.nameAr))],
                  onChanged: (p) {
                    if (p != null) _prefill(p);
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
              _number(_area, 'المساحة (م²)', 0.1, 100000, helper: 'مساحة المنطقة المزروعة، تُستخدم لحساب الاحتياج المائي.'),
              const SizedBox(height: 8),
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
