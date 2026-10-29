import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/result.dart';
import '../core/validators.dart';
import '../models/device.dart';
import '../models/irrigation_status.dart';
import '../providers/dashboard_provider.dart';
import '../providers/devices_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/confirm_dialog.dart';
import '../widgets/glow_card.dart';

/// إدارة الأجهزة — devices with their sensors and pumps. Works against the real server and the in-app mock.
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<DevicesProvider>().load();
    });
    // A waiting device turns "connected" as soon as its hardware pairs.
    _poll = Timer.periodic(const Duration(seconds: 4), (_) {
      if (mounted) context.read<DevicesProvider>().load(silent: true);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  /// Zones and the home page show the same hardware, so they reload after every change here.
  void _refreshOthers() {
    context.read<ZonesProvider>().load();
    context.read<DashboardProvider>().refresh(silent: true);
  }

  Future<void> _addDevice() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _TextDialog(
        title: 'إضافة جهاز',
        label: 'اسم الجهاز',
        confirm: 'إضافة',
      ),
    );
    if (name == null || !mounted) return;
    final result = await context.read<DevicesProvider>().createPairing(name);
    if (!mounted) return;
    switch (result) {
      case Success(:final value):
        _refreshOthers();
        await _showPairing(value);
      case Failure(:final error):
        AppSnackbar.error(context, error);
    }
  }

  Future<void> _showPairing(PairingCode pairing) => showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PairingDialog(initial: pairing),
  );

  /// The code is shown once; a device that is still waiting gets a new one on request.
  Future<void> _renewCode(DeviceInfo device) async {
    final result = await context.read<DevicesProvider>().renewPairing(
      device.id,
    );
    if (!mounted) return;
    switch (result) {
      case Success(:final value):
        await _showPairing(value);
      case Failure(:final error):
        AppSnackbar.error(context, error);
    }
  }

  Future<void> _renameDevice(DeviceInfo device) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _TextDialog(
        title: 'إعادة تسمية الجهاز',
        label: 'اسم الجهاز',
        confirm: 'حفظ',
        initial: device.name,
      ),
    );
    if (name == null || !mounted) return;
    final result = await context.read<DevicesProvider>().renameDevice(
      device.id,
      name,
    );
    if (mounted) {
      AppSnackbar.result(
        context,
        result,
        onSuccess: (d) => 'تمت إعادة تسمية الجهاز إلى "${d.name}".',
      );
    }
  }

  Future<void> _deleteDevice(DeviceInfo device) async {
    final provider = context.read<DevicesProvider>();
    final sensors = provider.sensorsOf(device.id).length;
    final pumps = provider.pumpsOf(device.id).length;
    final ok = await showConfirmDialog(
      context,
      title: 'حذف الجهاز',
      message:
          'سيتم حذف الجهاز "${device.name}" مع $sensors حساس و$pumps مضخة. '
          'تُوقف المضخات أولاً ثم تُحذف، ويتوقف الجهاز عن إرسال القراءات. لا يمكن التراجع عن ذلك.',
      confirmLabel: 'حذف',
      icon: Icons.delete_forever_rounded,
      destructive: true,
    );
    if (!ok || !mounted) return;
    final result = await provider.deleteDevice(device.id);
    if (!mounted) return;
    AppSnackbar.result(context, result, onSuccess: (m) => m);
    if (result.isSuccess) _refreshOthers();
  }

  Future<void> _addSensor(DeviceInfo device) async {
    final input = await showDialog<_SensorInput>(
      context: context,
      builder: (_) => const _SensorDialog(title: 'إضافة حساس'),
    );
    if (input == null || !mounted) return;
    final result = await context.read<DevicesProvider>().addSensor(
      device.id,
      input.name,
      input.kind,
    );
    if (!mounted) return;
    AppSnackbar.result(
      context,
      result,
      onSuccess: (s) => 'تمت إضافة الحساس "${s.name}".',
    );
  }

  Future<void> _editSensor(SensorInfo sensor) async {
    final input = await showDialog<_SensorInput>(
      context: context,
      builder: (_) => _SensorDialog(
        title: 'تعديل الحساس',
        initialName: sensor.name,
        initialKind: sensor.kind,
      ),
    );
    if (input == null || !mounted) return;
    final result = await context.read<DevicesProvider>().updateSensor(
      sensor.id,
      name: input.name,
      kind: input.kind,
    );
    if (mounted) {
      AppSnackbar.result(
        context,
        result,
        onSuccess: (s) => 'تم حفظ الحساس "${s.name}".',
      );
    }
  }

  Future<void> _deleteSensor(SensorInfo sensor) async {
    final ok = await showConfirmDialog(
      context,
      title: 'حذف الحساس',
      message: 'سيتم حذف الحساس "${sensor.name}" وقراءاته. هل تريد المتابعة؟',
      confirmLabel: 'حذف',
      icon: Icons.delete_forever_rounded,
      destructive: true,
    );
    if (!ok || !mounted) return;
    final result = await context.read<DevicesProvider>().deleteSensor(
      sensor.id,
    );
    if (!mounted) return;
    AppSnackbar.result(context, result, onSuccess: (_) => 'تم حذف الحساس.');
    if (result.isSuccess) _refreshOthers();
  }

  Future<void> _addPump(DeviceInfo device) async {
    final input = await showDialog<_PumpInput>(
      context: context,
      builder: (_) => const _PumpDialog(title: 'إضافة مضخة'),
    );
    if (input == null || !mounted) return;
    final result = await context.read<DevicesProvider>().addPump(
      device.id,
      input.name,
      input.kind,
      input.flowLpm,
    );
    if (!mounted) return;
    AppSnackbar.result(
      context,
      result,
      onSuccess: (p) => 'تمت إضافة المضخة "${p.name}".',
    );
  }

  Future<void> _editPump(PumpInfo pump) async {
    final input = await showDialog<_PumpInput>(
      context: context,
      builder: (_) => _PumpDialog(
        title: 'تعديل المضخة',
        initialName: pump.name,
        initialKind: pump.kind,
        initialFlow: pump.flowLpm,
        kindLocked: true,
      ),
    );
    if (input == null || !mounted) return;
    final result = await context.read<DevicesProvider>().updatePump(
      pump.id,
      name: input.name,
      flowLpm: input.flowLpm,
    );
    if (!mounted) return;
    AppSnackbar.result(
      context,
      result,
      onSuccess: (p) => 'تم حفظ المضخة "${p.name}".',
    );
    if (result.isSuccess) _refreshOthers();
  }

  Future<void> _deletePump(PumpInfo pump) async {
    final ok = await showConfirmDialog(
      context,
      title: 'حذف المضخة',
      message:
          'سيتم إيقاف المضخة "${pump.name}" أولاً ثم حذفها. هل تريد المتابعة؟',
      confirmLabel: 'إيقاف وحذف',
      icon: Icons.delete_forever_rounded,
      destructive: true,
    );
    if (!ok || !mounted) return;
    final result = await context.read<DevicesProvider>().deletePump(pump.id);
    if (!mounted) return;
    AppSnackbar.result(
      context,
      result,
      onSuccess: (_) => 'تم إيقاف المضخة وحذفها.',
    );
    if (result.isSuccess) _refreshOthers();
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<DevicesProvider>();
    final zones = context.watch<ZonesProvider>();
    final textTheme = Theme.of(context).textTheme;
    String? zoneName(int? id) => id == null ? null : zones.zoneById(id)?.name;

    return Scaffold(
      appBar: AppBar(title: const Text('إدارة الأجهزة')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _addDevice,
        icon: const Icon(Icons.add_rounded),
        label: const Text('إضافة جهاز'),
      ),
      body: SafeArea(
        child: RefreshIndicator(
          color: AppColors.accent,
          backgroundColor: AppColors.card,
          onRefresh: provider.load,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
            children: [
              Text(
                'كل جهاز له حساساته ومضخاته. أضفها هنا ثم اربطها بمجموعة من نموذج المجموعة.',
                style: textTheme.bodyMedium?.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
              if (provider.loading && !provider.loaded)
                const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (provider.devices.isEmpty)
                GlowCard(
                  child: Text(
                    provider.error?.message ??
                        'لا توجد أجهزة بعد. اضغط "إضافة جهاز".',
                    textAlign: TextAlign.center,
                  ),
                )
              else
                for (final device in provider.devices) ...[
                  _DeviceCard(
                    device: device,
                    sensors: provider.sensorsOf(device.id),
                    pumps: provider.pumpsOf(device.id),
                    zoneName: zoneName,
                    onRename: () => _renameDevice(device),
                    onRenewCode: () => _renewCode(device),
                    onDelete: () => _deleteDevice(device),
                    onAddSensor: () => _addSensor(device),
                    onEditSensor: _editSensor,
                    onDeleteSensor: _deleteSensor,
                    onAddPump: () => _addPump(device),
                    onEditPump: _editPump,
                    onDeletePump: _deletePump,
                  ),
                  const SizedBox(height: 12),
                ],
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    required this.device,
    required this.sensors,
    required this.pumps,
    required this.zoneName,
    required this.onRename,
    required this.onRenewCode,
    required this.onDelete,
    required this.onAddSensor,
    required this.onEditSensor,
    required this.onDeleteSensor,
    required this.onAddPump,
    required this.onEditPump,
    required this.onDeletePump,
  });

  final DeviceInfo device;
  final List<SensorInfo> sensors;
  final List<PumpInfo> pumps;
  final String? Function(int? zoneId) zoneName;
  final VoidCallback onRename;
  final VoidCallback onRenewCode;
  final VoidCallback onDelete;
  final VoidCallback onAddSensor;
  final void Function(SensorInfo) onEditSensor;
  final void Function(SensorInfo) onDeleteSensor;
  final VoidCallback onAddPump;
  final void Function(PumpInfo) onEditPump;
  final void Function(PumpInfo) onDeletePump;

  static IconData sensorIcon(SensorKind kind) => switch (kind) {
    SensorKind.moisture => Icons.water_drop_rounded,
    SensorKind.npk => Icons.science_rounded,
    SensorKind.temperature => Icons.thermostat_rounded,
    SensorKind.waterLevel => Icons.propane_tank_rounded,
  };

  String _flow(double? v) => v == null
      ? 'التدفق غير مضبوط'
      : '${v == v.roundToDouble() ? v.round() : v} لتر/دقيقة';

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final muted = textTheme.bodySmall?.copyWith(color: AppColors.textSecondary);
    return GlowCard(
      key: ValueKey('device-${device.id}'),
      active: device.paired && device.online,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.memory_rounded, color: AppColors.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      device.name,
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      !device.paired
                          ? 'في الانتظار — لم يقترن بعد'
                          : device.online
                          ? 'متصل'
                          : 'مقترن · غير متصل',
                      style: muted?.copyWith(
                        color: device.paired ? null : AppColors.warning,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'إعادة تسمية الجهاز',
                icon: const Icon(Icons.edit_rounded),
                onPressed: onRename,
              ),
              IconButton(
                tooltip: 'حذف الجهاز',
                icon: const Icon(
                  Icons.delete_outline_rounded,
                  color: AppColors.danger,
                ),
                onPressed: onDelete,
              ),
            ],
          ),
          if (!device.paired) ...[
            const Divider(height: 24),
            Text(
              'اكتب رمز الاقتران في صفحة إعداد الجهاز (WiFiManager). بعد أن يقترن الجهاز تضيف حساساته ومضخاته هنا.',
              style: muted,
            ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: onRenewCode,
                icon: const Icon(Icons.pin_rounded),
                label: const Text('رمز اقتران جديد'),
              ),
            ),
          ] else ...[
            const Divider(height: 24),
            Text(
              'الحساسات',
              style: textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            if (sensors.isEmpty) Text('لا توجد حساسات.', style: muted),
            for (final s in sensors)
              ListTile(
                key: ValueKey('sensor-${s.id}'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                leading: Icon(sensorIcon(s.kind), color: AppColors.accent),
                title: Text(s.name),
                subtitle: Text(
                  [s.kind.labelAr, ?zoneName(s.zoneId)].join(' · '),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'تعديل الحساس',
                      icon: const Icon(Icons.edit_rounded),
                      onPressed: () => onEditSensor(s),
                    ),
                    IconButton(
                      tooltip: 'حذف الحساس',
                      icon: const Icon(
                        Icons.delete_outline_rounded,
                        color: AppColors.danger,
                      ),
                      onPressed: () => onDeleteSensor(s),
                    ),
                  ],
                ),
              ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: onAddSensor,
                icon: const Icon(Icons.add_rounded),
                label: const Text('إضافة حساس'),
              ),
            ),
            const Divider(height: 16),
            Text(
              'المضخات',
              style: textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            if (pumps.isEmpty) Text('لا توجد مضخات.', style: muted),
            for (final p in pumps)
              ListTile(
                key: ValueKey('pump-${p.id}'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                leading: Icon(
                  p.kind == PumpType.water
                      ? Icons.water_rounded
                      : Icons.science_rounded,
                  color: AppColors.accent,
                ),
                title: Text(p.name),
                subtitle: Text(
                  [
                    p.kind.labelAr,
                    _flow(p.flowLpm),
                    ?zoneName(p.zoneId),
                  ].join(' · '),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'تعديل المضخة',
                      icon: const Icon(Icons.edit_rounded),
                      onPressed: () => onEditPump(p),
                    ),
                    IconButton(
                      tooltip: 'حذف المضخة',
                      icon: const Icon(
                        Icons.delete_outline_rounded,
                        color: AppColors.danger,
                      ),
                      onPressed: () => onDeletePump(p),
                    ),
                  ],
                ),
              ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: onAddPump,
                icon: const Icon(Icons.add_rounded),
                label: const Text('إضافة مضخة'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------ dialogs

class _TextDialog extends StatefulWidget {
  const _TextDialog({
    required this.title,
    required this.label,
    required this.confirm,
    this.initial = '',
  });

  final String title;
  final String label;
  final String confirm;
  final String initial;

  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );
  final _form = GlobalKey<FormState>();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Form(
      key: _form,
      child: TextFormField(
        controller: _controller,
        autofocus: true,
        maxLength: 80,
        decoration: InputDecoration(labelText: widget.label),
        validator: (v) =>
            (v == null || v.trim().isEmpty) ? 'أدخل الاسم.' : null,
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('إلغاء'),
      ),
      FilledButton(
        onPressed: () {
          if (_form.currentState!.validate()) {
            Navigator.of(context).pop(_controller.text.trim());
          }
        },
        child: Text(widget.confirm),
      ),
    ],
  );
}

class _SensorInput {
  const _SensorInput(this.name, this.kind);

  final String name;
  final SensorKind kind;
}

class _SensorDialog extends StatefulWidget {
  const _SensorDialog({
    required this.title,
    this.initialName = '',
    this.initialKind = SensorKind.moisture,
  });

  final String title;
  final String initialName;
  final SensorKind initialKind;

  @override
  State<_SensorDialog> createState() => _SensorDialogState();
}

class _SensorDialogState extends State<_SensorDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initialName,
  );
  late SensorKind _kind = widget.initialKind;
  final _form = GlobalKey<FormState>();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            controller: _name,
            autofocus: true,
            maxLength: 80,
            decoration: const InputDecoration(labelText: 'اسم الحساس'),
            validator: (v) =>
                (v == null || v.trim().isEmpty) ? 'أدخل اسم الحساس.' : null,
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<SensorKind>(
            initialValue: _kind,
            decoration: const InputDecoration(labelText: 'نوع الحساس'),
            items: [
              for (final k in SensorKind.values)
                DropdownMenuItem(value: k, child: Text(k.labelAr)),
            ],
            onChanged: (v) => setState(() => _kind = v ?? _kind),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('إلغاء'),
      ),
      FilledButton(
        onPressed: () {
          if (_form.currentState!.validate()) {
            Navigator.of(context).pop(_SensorInput(_name.text.trim(), _kind));
          }
        },
        child: const Text('حفظ'),
      ),
    ],
  );
}

class _PumpInput {
  const _PumpInput(this.name, this.kind, this.flowLpm);

  final String name;
  final PumpType kind;
  final double flowLpm;
}

class _PumpDialog extends StatefulWidget {
  const _PumpDialog({
    required this.title,
    this.initialName = '',
    this.initialKind = PumpType.water,
    this.initialFlow,
    this.kindLocked = false,
  });

  final String title;
  final String initialName;
  final PumpType initialKind;
  final double? initialFlow;
  final bool kindLocked;

  @override
  State<_PumpDialog> createState() => _PumpDialogState();
}

class _PumpDialogState extends State<_PumpDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initialName,
  );
  late final TextEditingController _flow = TextEditingController(
    text: widget.initialFlow == null
        ? ''
        : (widget.initialFlow == widget.initialFlow!.roundToDouble()
              ? widget.initialFlow!.round().toString()
              : widget.initialFlow.toString()),
  );
  late PumpType _kind = widget.initialKind;
  final _form = GlobalKey<FormState>();

  @override
  void dispose() {
    _name.dispose();
    _flow.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            controller: _name,
            autofocus: true,
            maxLength: 80,
            decoration: const InputDecoration(labelText: 'اسم المضخة'),
            validator: (v) =>
                (v == null || v.trim().isEmpty) ? 'أدخل اسم المضخة.' : null,
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<PumpType>(
            initialValue: _kind,
            decoration: const InputDecoration(labelText: 'نوع المضخة'),
            items: [
              for (final k in PumpType.values)
                DropdownMenuItem(value: k, child: Text(k.labelAr)),
            ],
            onChanged: widget.kindLocked
                ? null
                : (v) => setState(() => _kind = v ?? _kind),
          ),
          const SizedBox(height: 8),
          TextFormField(
            controller: _flow,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'معدل التدفق (لتر/دقيقة)',
              helperText: 'القيمة المقاسة؛ تُحسب بها أحجام المياه والسماد.',
            ),
            validator: (v) =>
                validateRange(v, label: 'معدل التدفق', min: 0.1, max: 1000),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('إلغاء'),
      ),
      FilledButton(
        onPressed: () {
          if (_form.currentState!.validate()) {
            Navigator.of(context).pop(
              _PumpInput(_name.text.trim(), _kind, parseNumber(_flow.text)!),
            );
          }
        },
        child: const Text('حفظ'),
      ),
    ],
  );
}

/// Shows the six-digit pairing code with a 10-minute countdown and a copy button. It turns into
/// "paired" as soon as the device appears as paired in the list; an expired code can be renewed.
class _PairingDialog extends StatefulWidget {
  const _PairingDialog({required this.initial});

  final PairingCode initial;

  @override
  State<_PairingDialog> createState() => _PairingDialogState();
}

class _PairingDialogState extends State<_PairingDialog> {
  late String _code = widget.initial.code;
  late int _left = widget.initial.expiresInSeconds;
  Timer? _timer;
  bool _copied = false;
  bool _renewing = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_left > 0) setState(() => _left--);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String get _clock {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(_left ~/ 60)}:${two(_left % 60)}';
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _code));
    if (mounted) setState(() => _copied = true);
  }

  Future<void> _renew() async {
    setState(() => _renewing = true);
    final result = await context.read<DevicesProvider>().renewPairing(
      widget.initial.device.id,
    );
    if (!mounted) return;
    switch (result) {
      case Success(:final value):
        setState(() {
          _code = value.code;
          _left = value.expiresInSeconds;
          _copied = false;
          _renewing = false;
        });
      case Failure(:final error):
        setState(() => _renewing = false);
        AppSnackbar.error(context, error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final device = context
        .watch<DevicesProvider>()
        .devices
        .where((d) => d.id == widget.initial.device.id)
        .firstOrNull;
    final paired = device?.paired ?? false;
    final expired = _left <= 0 && !paired;
    return AlertDialog(
      icon: Icon(
        paired ? Icons.check_circle_rounded : Icons.pin_rounded,
        color: AppColors.accent,
        size: 36,
      ),
      title: Text(
        paired
            ? 'تم اقتران "${widget.initial.device.name}"'
            : 'اقتران "${widget.initial.device.name}"',
        textAlign: TextAlign.center,
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (paired)
            Text(
              'الجهاز متصل الآن. أضف حساساته ومضخاته من بطاقة الجهاز.',
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium,
            )
          else ...[
            Text(
              'اكتب هذا الرمز في صفحة إعداد الجهاز (WiFiManager):',
              style: textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 14),
              decoration: BoxDecoration(
                color: AppColors.cardHigh,
                borderRadius: AppDecorations.radiusSmall,
              ),
              child: Text(
                _code,
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                style: textTheme.headlineMedium?.copyWith(
                  letterSpacing: 8,
                  fontWeight: FontWeight.w800,
                  color: expired ? AppColors.textMuted : AppColors.accent,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              expired ? 'انتهت صلاحية الرمز' : 'ينتهي خلال $_clock',
              textAlign: TextAlign.center,
              style: textTheme.titleSmall?.copyWith(
                color: expired ? AppColors.danger : AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            if (expired)
              FilledButton.icon(
                onPressed: _renewing ? null : _renew,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('رمز جديد'),
              )
            else
              OutlinedButton.icon(
                onPressed: _copy,
                icon: Icon(_copied ? Icons.check_rounded : Icons.copy_rounded),
                label: Text(_copied ? 'تم النسخ' : 'نسخ الرمز'),
              ),
            const SizedBox(height: 12),
            Text(
              'الرمز يعمل مرة واحدة فقط لمدة 10 دقائق. الجهاز يظهر "في الانتظار" حتى يقترن.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(paired ? 'تم' : 'إغلاق'),
        ),
      ],
    );
  }
}
