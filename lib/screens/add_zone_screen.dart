import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/dropdown_utils.dart';
import '../core/result.dart';
import '../core/validators.dart';
import '../models/irrigation_advice.dart';
import '../models/plant.dart';
import '../models/zone.dart';
import '../providers/devices_provider.dart';
import '../providers/map_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/confirm_dialog.dart';
import '../widgets/glow_card.dart';
import 'add_plant_screen.dart';
import 'boundary_editor_screen.dart';
import 'devices_screen.dart';

/// مجموعة جديدة / تعديل المجموعة — name, plant, area, irrigation type and the sensors and pumps of the zone.
/// Pass [zone] to edit an existing zone; leave it null to create one.
class AddZoneScreen extends StatefulWidget {
  const AddZoneScreen({super.key, this.zone});

  final Zone? zone;

  @override
  State<AddZoneScreen> createState() => _AddZoneScreenState();
}

class _AddZoneScreenState extends State<AddZoneScreen> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _name;
  late final TextEditingController _area;
  late final TextEditingController _lat;
  late final TextEditingController _lon;
  late bool _ownLocation;
  late bool _notifications;
  late IrrigationType _type;
  String? _plantId;
  late final Set<int> _sensors;
  late final Set<int> _pumps;
  bool _saving = false;

  /// The zone being edited, refreshed after the boundary editor saved (it changes the area).
  Zone? _zone;

  bool get _editing => widget.zone != null;

  @override
  void initState() {
    super.initState();
    final zone = widget.zone;
    _zone = zone;
    _name = TextEditingController(text: zone?.name ?? '');
    _area = TextEditingController(text: zone == null ? '0' : formatNumber(zone.areaM2));
    _type = zone?.irrigationType ?? IrrigationType.drip;
    _ownLocation = zone?.location != null;
    _lat = TextEditingController(text: zone?.location?.latitude.toString() ?? '');
    _lon = TextEditingController(text: zone?.location?.longitude.toString() ?? '');
    _notifications = zone?.notificationsEnabled ?? true;
    _plantId = zone?.plantId;
    _sensors = {...?zone?.sensorIds};
    _pumps = {...?zone?.pumpIds};
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<DevicesProvider>().load();
      context.read<PlantsProvider>().load();
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _area.dispose();
    _lat.dispose();
    _lon.dispose();
    super.dispose();
  }

  static String formatNumber(double v) => v == v.roundToDouble() ? v.round().toString() : v.toString();

  Future<void> _addPlant() async {
    final plant = await Navigator.of(context).push<Plant>(MaterialPageRoute(builder: (_) => const AddPlantScreen()));
    if (plant != null && mounted) setState(() => _plantId = plant.id);
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);
    final zones = context.read<ZonesProvider>();
    final area = parseNumber(_area.text)!;
    // Never send a plant that is no longer in the list (it was deleted while the form was open).
    final known = context.read<PlantsProvider>().plants.map((p) => p.id).toList();
    final plantId = known.isEmpty ? _plantId : validDropdownValue(_plantId, known);
    final location = _ownLocation
        ? ZoneLocation(latitude: parseNumber(_lat.text)!, longitude: parseNumber(_lon.text)!)
        : null;
    final result = _editing
        ? await zones.update(
            widget.zone!.id,
            name: _name.text.trim(),
            areaM2: area,
            irrigationType: _type,
            plantId: plantId,
            sensorIds: _sensors.toList(),
            pumpIds: _pumps.toList(),
            location: location,
            clearLocation: !_ownLocation && widget.zone!.location != null,
            notificationsEnabled: _notifications,
          )
        : await zones.create(
            name: _name.text.trim(),
            areaM2: area,
            irrigationType: _type,
            plantId: plantId,
            sensorIds: _sensors.toList(),
            pumpIds: _pumps.toList(),
            location: location,
            notificationsEnabled: _notifications,
          );
    if (!mounted) return;
    setState(() => _saving = false);
    AppSnackbar.result(
      context,
      result,
      onSuccess: (zone) => _editing ? 'تم حفظ تعديلات "${zone.name}".' : 'تمت إضافة المجموعة "${zone.name}".',
    );
    if (result case Success(:final value) when !_editing) {
      // A new zone can have its land drawn right away; skipping it is fine and it can be done later.
      final draw = await showConfirmDialog(
        context,
        title: 'حدود الأرض',
        message: 'هل تريد رسم حدود أرض المجموعة على الخريطة الآن؟ ستُحسب المساحة تلقائياً وتؤكدها قبل الحفظ.',
        confirmLabel: 'ارسم الآن',
        icon: Icons.map_rounded,
      );
      if (draw && mounted) await _openBoundary(value);
    }
    if (result.isSuccess && mounted) Navigator.of(context).pop(true);
  }

  Future<Zone?> _openBoundary(Zone zone) => Navigator.of(context).push<Zone>(
        MaterialPageRoute(builder: (_) => BoundaryEditorScreen(zone: zone)),
      );

  Future<void> _editBoundary() async {
    final zone = _zone;
    if (zone == null) return;
    final saved = await _openBoundary(zone);
    if (saved == null || !mounted) return;
    // The confirmed area is now the zone's area: show it in the form so saving the form cannot undo it.
    setState(() {
      _zone = saved;
      _area.text = formatNumber(saved.areaM2);
    });
  }

  @override
  Widget build(BuildContext context) {
    final devices = context.watch<DevicesProvider>();
    final plants = uniqueBy(context.watch<PlantsProvider>().plants, (p) => p.id);
    final plantValue = validDropdownValue(_plantId, [for (final p in plants) p.id]);
    final zoneId = widget.zone?.id;
    // Free hardware, plus what already belongs to this zone when editing.
    final sensors = devices.sensors.where((s) => s.zoneId == null || s.zoneId == zoneId).toList();
    final pumps = devices.pumps.where((p) => p.zoneId == null || p.zoneId == zoneId).toList();
    return Scaffold(
      appBar: AppBar(title: Text(_editing ? 'تعديل المجموعة' : 'مجموعة جديدة')),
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
              DropdownButtonFormField<String>(
                // New key whenever the choices or the selection change: a plant that vanished or was replaced
                // by another one cannot stay selected.
                key: ValueKey('plant-$plantValue-${plants.map((p) => p.id).join(',')}'),
                initialValue: plantValue,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'النبات',
                  helperText: 'نباتات جاهزة ونباتاتك المضافة. يمكن تغييره لاحقاً.',
                ),
                items: [
                  for (final p in plants)
                    DropdownMenuItem(
                      value: p.id,
                      child: Text(p.kc == null ? '${p.nameAr} — بدون Kc' : p.nameAr),
                    ),
                ],
                onChanged: (v) => setState(() => _plantId = v),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: _saving ? null : _addPlant,
                  icon: const Icon(Icons.add_circle_outline_rounded),
                  label: const Text('إضافة نبات جديد'),
                ),
              ),
              const SizedBox(height: 8),
              if (_editing) _boundaryCard(),
              TextFormField(
                controller: _area,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'المساحة (م²)', helperText: 'تُستخدم لحساب الاحتياج المائي'),
                validator: (v) => validateRange(v, label: 'المساحة', min: 0, max: 1000000),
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
              SwitchListTile(
                key: const ValueKey('zone-own-location'),
                contentPadding: EdgeInsets.zero,
                value: _ownLocation,
                onChanged: (v) => setState(() => _ownLocation = v),
                title: const Text('موقع خاص بهذه المجموعة'),
                subtitle: const Text('اتركه متوقفاً لاستخدام الموقع العام من الإعدادات.'),
              ),
              if (_ownLocation) ...[
                TextFormField(
                  key: const ValueKey('zone-lat'),
                  controller: _lat,
                  textDirection: TextDirection.ltr,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  decoration: const InputDecoration(labelText: 'خط العرض'),
                  validator: (v) => validateRange(v, label: 'خط العرض', min: -90, max: 90),
                ),
                const SizedBox(height: 8),
                TextFormField(
                  key: const ValueKey('zone-lon'),
                  controller: _lon,
                  textDirection: TextDirection.ltr,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  decoration: const InputDecoration(labelText: 'خط الطول'),
                  validator: (v) => validateRange(v, label: 'خط الطول', min: -180, max: 180),
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _notifications,
                onChanged: (v) => setState(() => _notifications = v),
                title: const Text('إشعارات هذه المجموعة'),
              ),
              const SectionTitle('الحساسات', icon: Icons.sensors_rounded),
              if (sensors.isEmpty) _EmptyHint('لا توجد حساسات حرة.', onManage: _manageDevices),
              for (final s in sensors)
                _check(
                  id: s.id,
                  selected: _sensors,
                  title: s.name,
                  subtitle: '${devices.deviceName(s.deviceId)} · ${s.kind.labelAr}',
                ),
              const SectionTitle('المضخات', icon: Icons.water_rounded),
              if (pumps.isEmpty) _EmptyHint('لا توجد مضخات حرة.', onManage: _manageDevices),
              for (final p in pumps)
                _check(
                  id: p.id,
                  selected: _pumps,
                  title: p.name,
                  subtitle: '${devices.deviceName(p.deviceId)} · ${p.kind.labelAr} · '
                      '${p.flowLpm == null ? 'التدفق غير مضبوط' : '${formatNumber(p.flowLpm!)} لتر/دقيقة'}',
                ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.check_rounded),
                label: Text(_editing ? 'حفظ التعديلات' : 'إنشاء المجموعة'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _boundaryCard() {
    final boundary = _zone?.boundary;
    final emergency = context.select<MapProvider, bool>((m) => m.emergencyActive);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: GlowCard(
        key: const ValueKey('zone-boundary-card'),
        active: boundary != null,
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('حدود الأرض على الخريطة', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(
              boundary == null
                  ? 'لم تُرسم حدود لهذه المجموعة. ارسمها لتُحسب المساحة والموقع تلقائياً.'
                  : '${boundary.landType.labelAr} · ${areaText(boundary.areaM2)}',
              style: const TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const ValueKey('zone-draw-boundary'),
              onPressed: _saving || emergency ? null : _editBoundary,
              icon: const Icon(Icons.map_rounded),
              label: Text(boundary == null ? 'ارسم حدود الأرض' : 'عدّل الحدود'),
            ),
            if (emergency)
              Text(
                MapProvider.emergencyLockReasonAr,
                key: const ValueKey('zone-boundary-locked'),
                style: const TextStyle(color: AppColors.danger),
              ),
          ],
        ),
      ),
    );
  }

  void _manageDevices() =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const DevicesScreen()));

  Widget _check({
    required int id,
    required Set<int> selected,
    required String title,
    required String subtitle,
  }) =>
      CheckboxListTile(
        value: selected.contains(id),
        onChanged: (on) => setState(() => on == true ? selected.add(id) : selected.remove(id)),
        title: Text(title),
        subtitle: Text(subtitle),
        controlAffinity: ListTileControlAffinity.leading,
        activeColor: AppColors.accent,
      );
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint(this.text, {required this.onManage});

  final String text;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            Expanded(
              child: Text(text, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary)),
            ),
            TextButton(onPressed: onManage, child: const Text('إدارة الأجهزة')),
          ],
        ),
      );
}
