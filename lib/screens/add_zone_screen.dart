import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/validators.dart';
import '../models/zone.dart';
import '../providers/zones_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';

/// مجموعة جديدة — name, area, irrigation type and the free sensors and pumps to put in it.
class AddZoneScreen extends StatefulWidget {
  const AddZoneScreen({super.key});

  @override
  State<AddZoneScreen> createState() => _AddZoneScreenState();
}

class _AddZoneScreenState extends State<AddZoneScreen> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _area = TextEditingController(text: '0');
  IrrigationType _type = IrrigationType.drip;
  final Set<int> _sensors = {};
  final Set<int> _pumps = {};
  bool _saving = false;

  @override
  void dispose() {
    _name.dispose();
    _area.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);
    final result = await context.read<ZonesProvider>().create(
          name: _name.text.trim(),
          areaM2: parseNumber(_area.text)!,
          irrigationType: _type,
          sensorIds: _sensors.toList(),
          pumpIds: _pumps.toList(),
        );
    if (!mounted) return;
    setState(() => _saving = false);
    AppSnackbar.result(context, result, onSuccess: (zone) => 'تمت إضافة المجموعة "${zone.name}".');
    if (result.isSuccess) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final free = context.watch<ZonesProvider>().freeHardware;
    final sensors = free.where((h) => !h.isPump).toList();
    final pumps = free.where((h) => h.isPump).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('مجموعة جديدة')),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              TextFormField(
                controller: _name,
                maxLength: 60,
                decoration: const InputDecoration(labelText: 'اسم المجموعة'),
                validator: (v) => (v == null || v.trim().isEmpty) ? 'أدخل اسم المجموعة.' : null,
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _area,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'المساحة (م²)', helperText: 'يمكن تركها 0 وتحديدها لاحقاً'),
                validator: (v) => validateRange(v, label: 'المساحة', min: 0, max: 100000),
              ),
              const SizedBox(height: 16),
              DropdownButtonFormField<IrrigationType>(
                initialValue: _type,
                decoration: const InputDecoration(labelText: 'نوع الري'),
                items: [
                  for (final t in IrrigationType.values) DropdownMenuItem(value: t, child: Text(t.labelAr)),
                ],
                onChanged: (v) => setState(() => _type = v ?? _type),
              ),
              const SectionTitle('الحساسات الحرة', icon: Icons.sensors_rounded),
              if (sensors.isEmpty)
                const _EmptyHint('لا توجد حساسات حرة. سجّل جهازاً من الخادم (POST /api/devices) ثم ارجع هنا.'),
              for (final h in sensors) _check(h, _sensors),
              const SectionTitle('المضخات الحرة', icon: Icons.water_rounded),
              if (pumps.isEmpty) const _EmptyHint('لا توجد مضخات حرة.'),
              for (final h in pumps) _check(h, _pumps),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.check_rounded),
                label: const Text('إنشاء المجموعة'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _check(HardwareItem item, Set<int> selected) => CheckboxListTile(
        value: selected.contains(item.id),
        onChanged: (on) => setState(() => on == true ? selected.add(item.id) : selected.remove(item.id)),
        title: Text(item.name),
        subtitle: Text('رقم ${item.id}'),
        controlAffinity: ListTileControlAffinity.leading,
        activeColor: AppColors.accent,
      );
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
      );
}
