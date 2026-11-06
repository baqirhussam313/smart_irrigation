import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/app_exception.dart';
import '../models/field_map.dart';
import '../providers/dashboard_provider.dart';
import '../providers/elements_provider.dart';
import '../providers/map_provider.dart';
import '../providers/zones_provider.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/confirm_dialog.dart';
import '../widgets/field_map_view.dart';
import '../widgets/glow_card.dart';
import '../widgets/real_map_view.dart';
import 'add_zone_screen.dart';
import 'zone_detail_screen.dart';

/// الخريطة — a 2D plan of the garden: one coloured rectangle per zone with its sensors and pumps.
/// The layout is only a drawing; it never starts, stops or limits a pump.
class MapScreen extends StatelessWidget {
  const MapScreen({super.key, this.picker});

  final ImagePicker? picker;

  Future<void> _pickBackground(BuildContext context) async {
    final provider = context.read<MapProvider>();
    try {
      final file = await (picker ?? ImagePicker()).pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 85,
      );
      if (file == null) return;
      await provider.setBackground(await file.readAsBytes());
    } catch (_) {
      if (context.mounted) {
        AppSnackbar.error(
          context,
          const AppException(AppErrorType.permissionDenied, 'تعذر فتح المعرض. تحقق من الأذونات.'),
        );
      }
    }
  }

  Future<void> _pickAerial(BuildContext context) async {
    final provider = context.read<MapProvider>();
    try {
      final file = await (picker ?? ImagePicker()).pickImage(
        source: ImageSource.gallery,
        maxWidth: 3000,
        maxHeight: 3000,
        imageQuality: 90,
      );
      if (file == null) return;
      final problem = await provider.setAerialImage(await file.readAsBytes());
      if (problem != null && context.mounted) AppSnackbar.error(context, problem);
    } catch (_) {
      if (context.mounted) {
        AppSnackbar.error(
          context,
          const AppException(AppErrorType.permissionDenied, 'تعذر فتح المعرض. تحقق من الأذونات.'),
        );
      }
    }
  }

  void _openAerial(BuildContext context) => showModalBottomSheet<void>(
        context: context,
        backgroundColor: AppColors.card,
        builder: (sheet) => Padding(
          padding: const EdgeInsets.all(16),
          child: _AerialTools(
            onPick: () async {
              Navigator.of(sheet).pop();
              await _pickAerial(context);
            },
          ),
        ),
      );

  /// Asks before a draft is written: how many items move, and that nothing reaches a pump.
  Future<bool> _confirmSave(BuildContext context, MapProvider provider) async {
    final n = provider.pendingChanges;
    if (n == 0) return true;
    return showConfirmDialog(
      context,
      title: 'حفظ المواقع',
      message: 'سيُحفظ نقل $n ${n == 1 ? 'عنصر' : 'عناصر'} على الخريطة. المواقع للعرض فقط ولا تشغّل أو توقف أي مضخة. '
          'يمكنك «تراجع» قبل الحفظ.',
      confirmLabel: 'حفظ',
      icon: Icons.check_rounded,
    );
  }

  Future<void> _saveGeo(BuildContext context) async {
    if (!await _confirmSave(context, context.read<MapProvider>()) || !context.mounted) return;
    final result = await context.read<MapProvider>().saveGeo();
    if (!context.mounted) return;
    // A refusal (a point outside the land) keeps the edit mode open with the draft, and says why.
    AppSnackbar.result(context, result, onSuccess: (_) => 'تم حفظ مواقع الحساسات والمضخات.');
  }

  Future<void> _save(BuildContext context) async {
    if (!await _confirmSave(context, context.read<MapProvider>()) || !context.mounted) return;
    final result = await context.read<MapProvider>().save();
    if (!context.mounted) return;
    // A refusal (for example two zones overlapping) keeps the edit mode open with the draft, and says why.
    AppSnackbar.result(context, result, onSuccess: (_) => 'تم حفظ تخطيط الخريطة.');
  }

  void _openBackground(BuildContext context) => showModalBottomSheet<void>(
        context: context,
        backgroundColor: AppColors.card,
        builder: (sheet) => Padding(
          padding: const EdgeInsets.all(16),
          child: _BackgroundTools(onPick: () => _pickBackground(sheet)),
        ),
      );

  void _open(BuildContext context, int zoneId) => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => ZoneDetailScreen(zoneId: zoneId)),
      );

  Future<void> _newZone(BuildContext context) async {
    final created = await Navigator.of(context).push<bool>(MaterialPageRoute(builder: (_) => const AddZoneScreen()));
    if (created == true && context.mounted) {
      context.read<ZonesProvider>().load();
      context.read<DashboardProvider>().refresh();
      context.read<MapProvider>().refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<MapProvider>();
    final map = provider.map;
    final textTheme = Theme.of(context).textTheme;
    final editing = provider.editing;
    final real = provider.view == MapView.real;
    final anyEditing = provider.anyEditing;
    final locked = provider.emergencyActive;
    final undo = IconButton(
      key: const ValueKey('map-undo'),
      tooltip: 'تراجع عن آخر نقل',
      onPressed: provider.canUndo ? provider.undo : null,
      icon: const Icon(Icons.undo_rounded),
    );
    return RefreshIndicator(
      color: AppColors.accent,
      backgroundColor: AppColors.card,
      onRefresh: () async {
        await provider.refresh();
        if (provider.view == MapView.real && context.mounted) await context.read<ElementsProvider>().load();
      },
      child: ListView(
        // A drag on the map must not scroll the page under the finger, so the page stays still while editing.
        physics: anyEditing ? const NeverScrollableScrollPhysics() : null,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Row(
            children: [
              Expanded(child: Text('الخريطة', style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800))),
              if (real) ...[
                if (provider.geoEditing) ...[
                  undo,
                  OutlinedButton(
                    key: const ValueKey('geo-cancel'),
                    onPressed: provider.geoSaving ? null : provider.cancelGeoEdit,
                    child: const Text('إلغاء'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    key: const ValueKey('geo-save'),
                    onPressed: provider.geoSaving || locked ? null : () => _saveGeo(context),
                    icon: provider.geoSaving
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.check_rounded),
                    label: const Text('حفظ'),
                  ),
                ],
              ] else if (editing) ...[
                undo,
                OutlinedButton(
                  key: const ValueKey('map-cancel'),
                  onPressed: provider.saving ? null : provider.cancelEdit,
                  child: const Text('إلغاء'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  key: const ValueKey('map-save'),
                  onPressed: provider.saving || locked ? null : () => _save(context),
                  icon: provider.saving
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.check_rounded),
                  label: const Text('حفظ'),
                ),
              ] else if (map != null && map.zones.isNotEmpty)
                FilledButton.tonalIcon(
                  key: const ValueKey('map-edit'),
                  onPressed: locked ? null : provider.beginEdit,
                  icon: const Icon(Icons.edit_location_alt_rounded),
                  label: const Text('تعديل'),
                ),
            ],
          ),
          Text(
            real
                ? 'الخريطة الحقيقية: حدود كل مجموعة بلون رطوبتها وحساساتها ومضخاتها في أماكنها. اضغط على اسم مجموعة لفتح تفاصيلها.'
                : 'مخطط الحديقة: كل مجموعة مستطيل بلون رطوبتها. اضغط على مجموعة لفتح تفاصيلها.',
            style: textTheme.bodyMedium?.copyWith(color: AppColors.textSecondary),
          ),
          if (map != null && map.zones.isNotEmpty) ...[
            const SizedBox(height: 8),
            _ViewToggle(provider: provider),
          ],
          if (map != null && map.zones.isNotEmpty && !real && provider.hasBoundaries && !anyEditing) ...[
            const SizedBox(height: 8),
            _ApproximateBanner(onSwitch: provider.showReal),
          ],
          if (map != null && map.zones.isNotEmpty && locked) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('map-emergency-lock'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.danger.withValues(alpha: 0.12),
                borderRadius: AppDecorations.radiusSmall,
                border: Border.all(color: AppColors.danger),
              ),
              child: Row(
                children: [
                  const Icon(Icons.lock_rounded, color: AppColors.danger),
                  const SizedBox(width: 8),
                  Expanded(child: Text(MapProvider.emergencyLockReasonAr, style: textTheme.bodySmall)),
                ],
              ),
            ),
          ],
          if (map != null && map.zones.isNotEmpty && real && !anyEditing) ...[
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('geo-edit'),
                onPressed: locked ? null : provider.beginGeoEdit,
                icon: const Icon(Icons.edit_location_alt_rounded),
                label: const Text('تعديل مواقع الحساسات والمضخات'),
              ),
            ),
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: const ValueKey('elements-edit'),
                onPressed: locked ? null : provider.beginElements,
                icon: const Icon(Icons.water_drop_outlined),
                label: const Text('عناصر الري: المرشّات وخطوط التقطير'),
              ),
            ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                key: const ValueKey('aerial-open'),
                onPressed: locked ? null : () => _openAerial(context),
                icon: const Icon(Icons.photo_library_outlined),
                label: const Text('صورة جوية للأرض'),
              ),
            ),
          ],
          const SizedBox(height: 12),
          if (map == null)
            _Loading(error: provider.error, loading: provider.loading)
          else if (map.zones.isEmpty)
            _EmptyMap(onCreate: () => _newZone(context))
          else ...[
            _StatusBanners(map: map),
            if (provider.error != null) _ConnectionNote(error: provider.error!),
            if (editing && !real) _EditHint(onBackground: () => _openBackground(context)),
            if (real)
              RealMapView(onOpenZone: (id) => _open(context, id))
            else
              FieldMapView(onOpenZone: (id) => _open(context, id)),
            const SizedBox(height: 10),
            const _Legend(),
            if (map.zones.any((z) => z.layout == null))
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'لا توجد مساحة كافية على الخريطة لبعض المجموعات (${map.zones.where((z) => z.layout == null).length}). كبّر الخريطة بتصغير مجموعات أخرى.',
                  style: textTheme.bodySmall?.copyWith(color: AppColors.warning),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading({required this.error, required this.loading});

  final AppException? error;
  final bool loading;

  @override
  Widget build(BuildContext context) => GlowCard(
        child: Column(
          children: [
            if (error == null)
              const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator())
            else ...[
              const Icon(Icons.cloud_off_rounded, color: AppColors.textSecondary, size: 40),
              const SizedBox(height: 8),
              Text(error!.message, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              OutlinedButton(onPressed: () => context.read<MapProvider>().refresh(), child: const Text('إعادة المحاولة')),
            ],
          ],
        ),
      );
}

class _EmptyMap extends StatelessWidget {
  const _EmptyMap({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) => GlowCard(
        key: const ValueKey('map-empty'),
        child: Column(
          children: [
            const Icon(Icons.map_outlined, color: AppColors.textSecondary, size: 44),
            const SizedBox(height: 8),
            const Text(
              'لا توجد مجموعات بعد، فالخريطة فارغة. أنشئ مجموعة لتظهر هنا مع حساساتها ومضخاتها.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              key: const ValueKey('map-create-zone'),
              onPressed: onCreate,
              icon: const Icon(Icons.add_rounded),
              label: const Text('إنشاء مجموعة'),
            ),
          ],
        ),
      );
}

/// The global emergency stop and critical alerts, as two different banners.
class _StatusBanners extends StatelessWidget {
  const _StatusBanners({required this.map});

  final FieldMap map;

  @override
  Widget build(BuildContext context) {
    final stoppedZones = map.zones.where((z) => z.emergencyStop.active).length;
    final critical = map.zones.where((z) => z.criticalAlert).map((z) => z.name).toList();
    return Column(
      children: [
        if (map.emergencyStop.active)
          _Banner(
            key: const ValueKey('map-emergency-all'),
            icon: Icons.stop_circle_rounded,
            color: AppColors.danger,
            filled: true,
            text: 'إيقاف الطوارئ العام فعّال: أُوقفت جميع المضخات في كل المجموعات.',
          )
        else if (stoppedZones > 0)
          _Banner(
            key: const ValueKey('map-emergency-zones'),
            icon: Icons.stop_circle_rounded,
            color: AppColors.danger,
            filled: true,
            text: stoppedZones == 1
                ? 'إيقاف طوارئ فعّال في مجموعة واحدة.'
                : 'إيقاف طوارئ فعّال في $stoppedZones مجموعات.',
          ),
        if (map.criticalAlert)
          _Banner(
            key: const ValueKey('map-critical-alert'),
            icon: Icons.warning_amber_rounded,
            color: AppColors.warning,
            filled: false,
            text: 'تنبيه حرج في: ${critical.join('، ')}.',
          ),
      ],
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner({super.key, required this.icon, required this.color, required this.filled, required this.text});

  final IconData icon;
  final Color color;
  final bool filled;
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: filled ? color : color.withValues(alpha: 0.12),
          borderRadius: AppDecorations.radiusSmall,
          border: Border.all(color: color),
        ),
        child: Row(
          children: [
            Icon(icon, color: filled ? Colors.white : color),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: filled ? Colors.white : AppColors.textPrimary,
                      fontWeight: FontWeight.w700,
                    ),
              ),
            ),
          ],
        ),
      );
}

class _ConnectionNote extends StatelessWidget {
  const _ConnectionNote({required this.error});

  final AppException error;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text('تعذّر تحديث الخريطة: ${error.message}',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.warning)),
      );
}

class _EditHint extends StatelessWidget {
  const _EditHint({required this.onBackground});

  final VoidCallback onBackground;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                'وضع التعديل: اسحب المجموعة لتحريكها والزاوية لتغيير حجمها، واسحب رمز الحساس أو المضخة داخل مجموعته. '
                'لا يُسمح بالتداخل ولا يتغير شيء قبل حفظ.',
                key: const ValueKey('map-edit-hint'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.accent),
              ),
            ),
            IconButton(
              key: const ValueKey('map-background-open'),
              tooltip: 'صورة الخلفية',
              onPressed: onBackground,
              icon: const Icon(Icons.image_outlined),
            ),
          ],
        ),
      );
}

/// Shown on the 2D plan when a zone already has a real boundary: the plan is only a sketch, so say so and offer the
/// real map in one tap.
class _ApproximateBanner extends StatelessWidget {
  const _ApproximateBanner({required this.onSwitch});

  final VoidCallback onSwitch;

  @override
  Widget build(BuildContext context) => Container(
        key: const ValueKey('plan-approx-banner'),
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.warning.withValues(alpha: 0.12),
          borderRadius: AppDecorations.radiusSmall,
          border: Border.all(color: AppColors.warning),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'هذا مخطط تقريبي. بدّل إلى الخريطة الحقيقية لوضع الحساسات والمضخات بدقة على أرضك.',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('plan-switch-real'),
              onPressed: onSwitch,
              icon: const Icon(Icons.public_rounded),
              label: const Text('الخريطة الحقيقية'),
            ),
          ],
        ),
      );
}

/// Switch between the 2D plan and the real map. The real map needs at least one zone with a boundary; a switch is
/// refused while an edit is open so no draft is lost.
class _ViewToggle extends StatelessWidget {
  const _ViewToggle({required this.provider});

  final MapProvider provider;

  @override
  Widget build(BuildContext context) {
    final locked = provider.anyEditing;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<MapView>(
          key: const ValueKey('map-view-toggle'),
          showSelectedIcon: false,
          segments: [
            const ButtonSegment(value: MapView.plan, label: Text('المخطط'), icon: Icon(Icons.grid_view_rounded)),
            ButtonSegment(
              value: MapView.real,
              label: const Text('الخريطة الحقيقية'),
              icon: const Icon(Icons.public_rounded),
              enabled: provider.hasBoundaries,
            ),
          ],
          selected: {provider.view},
          onSelectionChanged: locked
              ? null
              : (picked) => picked.first == MapView.real ? provider.showReal() : provider.showPlan(),
        ),
        if (!provider.hasBoundaries)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'ارسم حدود أرض مجموعة (من تعديل المجموعة) لتظهر على الخريطة الحقيقية.',
              key: const ValueKey('map-no-boundary-hint'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
            ),
          ),
      ],
    );
  }
}

/// The user's own aerial photo (a drone shot, for example), pinned by its four corners on the real map. It stays
/// on this device and is never sent to the server.
class _AerialTools extends StatelessWidget {
  const _AerialTools({required this.onPick});

  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<MapProvider>();
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('صورة جوية للأرض (اختيارية)', style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text(
          'استخدم صورة تملكها أو التقطتها بنفسك (مثل صورة درون) ولا تنسخ لقطات من خرائط أخرى. '
          '${provider.aerialIsTemporary ? 'تُحفظ الصورة على الجهاز فقط ولا تبقى بعد إغلاق المتصفح.' : 'تُحفظ الصورة على هذا الجهاز فقط ولا تُرسل إلى الخادم.'}',
          key: const ValueKey('aerial-note'),
          style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('aerial-pick'),
              onPressed: onPick,
              icon: const Icon(Icons.image_rounded),
              label: Text(provider.aerial == null ? 'اختيار صورة' : 'تغيير الصورة'),
            ),
            if (provider.aerial != null) ...[
              OutlinedButton(
                key: const ValueKey('aerial-edit'),
                onPressed: () {
                  Navigator.of(context).pop();
                  provider.beginAerialEdit();
                },
                child: const Text('إعادة التثبيت'),
              ),
              TextButton(
                key: const ValueKey('aerial-clear'),
                onPressed: () {
                  provider.clearAerial();
                  Navigator.of(context).pop();
                },
                child: const Text('إزالة'),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// The optional garden photo behind the map. It stays on this device and is never sent to the server.
class _BackgroundTools extends StatelessWidget {
  const _BackgroundTools({required this.onPick});

  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<MapProvider>();
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('صورة خلفية للحديقة (اختيارية)', style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text(
          provider.backgroundIsTemporary
              ? 'تُحفظ الصورة على الجهاز فقط ولا تبقى بعد إغلاق المتصفح'
              : 'تُحفظ الصورة على هذا الجهاز فقط ولا تُرسل إلى الخادم.',
          key: const ValueKey('map-background-note'),
          style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            OutlinedButton.icon(
              key: const ValueKey('map-background-pick'),
              onPressed: onPick,
              icon: const Icon(Icons.image_rounded),
              label: Text(provider.background == null ? 'اختيار صورة' : 'تغيير الصورة'),
            ),
            if (provider.background != null) ...[
              const SizedBox(width: 8),
              TextButton(
                key: const ValueKey('map-background-clear'),
                onPressed: provider.clearBackground,
                child: const Text('إزالة'),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// مفتاح الألوان and the meaning of each mark.
class _Legend extends StatelessWidget {
  const _Legend();

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.labelMedium?.copyWith(color: AppColors.textSecondary);
    Widget swatch(MoistureState s) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                color: moistureColor(s).withValues(alpha: 0.35),
                border: Border.all(color: moistureColor(s)),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            const SizedBox(width: 6),
            Text(s.labelAr, style: style),
          ],
        );
    Widget mark(IconData icon, Color color, String label) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [Icon(icon, size: 16, color: color), const SizedBox(width: 4), Text(label, style: style)],
        );
    return Column(
      key: const ValueKey('map-legend'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('مفتاح الألوان', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 6),
        Wrap(spacing: 14, runSpacing: 6, children: [for (final s in MoistureState.values) swatch(s)]),
        const SizedBox(height: 8),
        Wrap(
          spacing: 14,
          runSpacing: 6,
          children: [
            mark(Icons.water_drop_rounded, AppColors.accent, 'مضخة تعمل'),
            mark(Icons.water_drop_outlined, AppColors.textMuted, 'مضخة متوقفة'),
            mark(Icons.sensors_rounded, AppColors.water, 'حساس متصل'),
            mark(Icons.sensors_off_rounded, AppColors.danger, 'حساس منقطع'),
            mark(Icons.stop_circle_rounded, AppColors.danger, 'إيقاف طوارئ'),
            mark(Icons.warning_amber_rounded, AppColors.warning, 'تنبيه حرج'),
            mark(Icons.notifications_active_rounded, AppColors.textSecondary, 'عدد التنبيهات'),
          ],
        ),
      ],
    );
  }
}
