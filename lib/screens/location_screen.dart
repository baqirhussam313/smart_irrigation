import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/result.dart';
import '../core/validators.dart';
import '../models/irrigation_advice.dart';
import '../providers/dashboard_provider.dart';
import '../services/service_locator.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';

/// الموقع — the place the weather and the irrigation timing (sunrise, season, hemisphere) are computed for.
class LocationScreen extends StatefulWidget {
  const LocationScreen({super.key});

  @override
  State<LocationScreen> createState() => _LocationScreenState();
}

class _LocationScreenState extends State<LocationScreen> {
  final _formKey = GlobalKey<FormState>();
  final _lat = TextEditingController();
  final _lon = TextEditingController();
  final _name = TextEditingController();
  AppLocation? _current;
  bool _loading = true;
  bool _saving = false;
  bool _locating = false;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _lat.dispose();
    _lon.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final result = await context.read<ServiceLocator>().api.getLocation();
    if (!mounted) return;
    setState(() {
      _loading = false;
      switch (result) {
        case Success(:final value):
          _current = value;
          _lat.text = _fmt(value.latitude);
          _lon.text = _fmt(value.longitude);
          _name.text = value.name ?? '';
        case Failure(:final error):
          _loadError = error.message;
      }
    });
  }

  static String _fmt(double v) => v.toStringAsFixed(4);

  Future<void> _useMyLocation() async {
    setState(() => _locating = true);
    final result = await context.read<ServiceLocator>().deviceLocation.current();
    if (!mounted) return;
    setState(() => _locating = false);
    switch (result) {
      case Success(:final value):
        setState(() {
          _lat.text = _fmt(value.latitude);
          _lon.text = _fmt(value.longitude);
        });
        AppSnackbar.success(context, 'تم تحديد موقعك. اضغط حفظ لاعتماده.');
      case Failure(:final error):
        AppSnackbar.error(context, error);
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);
    final name = _name.text.trim();
    final result = await context.read<ServiceLocator>().api.setLocation(
          latitude: parseNumber(_lat.text)!,
          longitude: parseNumber(_lon.text)!,
          name: name.isEmpty ? null : name,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    AppSnackbar.result(context, result, onSuccess: (_) => 'تم حفظ الموقع. سيُحسب توقيت الري وفق هذا المكان.');
    if (result case Success(:final value)) {
      setState(() => _current = value);
      context.read<DashboardProvider>().refresh(silent: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final muted = textTheme.bodySmall?.copyWith(color: AppColors.textSecondary);
    final canLocate = context.read<ServiceLocator>().deviceLocation.supported;
    return Scaffold(
      appBar: AppBar(title: const Text('الموقع')),
      body: SafeArea(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_loadError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(_loadError!, style: textTheme.bodyMedium?.copyWith(color: AppColors.danger)),
                    ),
                  GlowCard(
                    child: Row(
                      children: [
                        const Icon(Icons.place_rounded, color: AppColors.accent),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _current == null
                                ? 'الموقع غير معروف'
                                : '${_current!.name ?? 'الموقع الحالي'}'
                                    '${_current!.isDefault ? ' (الافتراضي: بغداد)' : ''}\n'
                                    '${_fmt(_current!.latitude)}, ${_fmt(_current!.longitude)}',
                            key: const ValueKey('location-current'),
                            style: textTheme.bodyMedium,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'يُستخدم الموقع لجلب الطقس ولحساب وقت الشروق والفصل (يتبدل بين نصفي الكرة)، فيقرر الذكاء '
                    'الاصطناعي متى يروي لا كم فقط. يمكن لكل مجموعة موقع خاص من شاشة تعديل المجموعة.',
                    style: muted,
                  ),
                  const SizedBox(height: 16),
                  Form(
                    key: _formKey,
                    child: Column(
                      children: [
                        TextFormField(
                          key: const ValueKey('location-lat'),
                          controller: _lat,
                          textDirection: TextDirection.ltr,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                          decoration: const InputDecoration(labelText: 'خط العرض (Latitude)', helperText: 'من -90 إلى 90'),
                          validator: (v) => validateRange(v, label: 'خط العرض', min: -90, max: 90),
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          key: const ValueKey('location-lon'),
                          controller: _lon,
                          textDirection: TextDirection.ltr,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                          decoration: const InputDecoration(labelText: 'خط الطول (Longitude)', helperText: 'من -180 إلى 180'),
                          validator: (v) => validateRange(v, label: 'خط الطول', min: -180, max: 180),
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          key: const ValueKey('location-name'),
                          controller: _name,
                          maxLength: 80,
                          decoration: const InputDecoration(labelText: 'اسم المكان (اختياري)'),
                        ),
                      ],
                    ),
                  ),
                  if (canLocate) ...[
                    OutlinedButton.icon(
                      key: const ValueKey('use-my-location'),
                      onPressed: _locating ? null : _useMyLocation,
                      icon: _locating
                          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.my_location_rounded),
                      label: const Text('استخدم موقعي'),
                    ),
                    const SizedBox(height: 10),
                  ],
                  FilledButton.icon(
                    key: const ValueKey('save-location'),
                    onPressed: _saving ? null : _save,
                    icon: _saving
                        ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.save_rounded),
                    label: const Text('حفظ الموقع'),
                  ),
                ],
              ),
      ),
    );
  }
}
