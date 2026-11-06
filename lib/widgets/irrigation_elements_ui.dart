import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/geo.dart';
import '../core/validators.dart';
import '../models/field_map.dart';
import '../models/irrigation_elements.dart';
import '../providers/elements_provider.dart';
import '../providers/map_provider.dart';
import 'app_snackbar.dart';
import 'confirm_dialog.dart';
import 'glow_card.dart';

String num1(double? v, [int digits = 1]) {
  if (v == null) return '—';
  final text = v.toStringAsFixed(digits);
  return text.contains('.') ? text.replaceFirst(RegExp(r'\.?0+$'), '') : text;
}

/// The numbers of a zone's irrigation elements. Always labelled as an estimate from what the user entered; it never
/// changes a pump command, a run time, a safety limit or an AI decision.
class PlanCard extends StatelessWidget {
  const PlanCard({super.key, required this.plan});

  final IrrigationPlan plan;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final muted = text.bodySmall?.copyWith(color: AppColors.textSecondary);
    final coverage = plan.coverage;
    return GlowCard(
      key: ValueKey('plan-card-${plan.zoneId}'),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'عناصر الري — ${plan.zoneName}',
            style: text.titleSmall?.copyWith(fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 4),
          Text(
            plan.labelAr,
            key: const ValueKey('plan-label'),
            style: text.bodySmall?.copyWith(color: AppColors.accent),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 18,
            runSpacing: 4,
            children: [
              Text('المرشّات: ${plan.sprinklerCount}'),
              Text('خطوط التقطير: ${plan.dripLineCount}'),
              Text(
                'مجموع التدفق: ${num1(plan.totalFlowLpm, 2)} لتر/دقيقة',
                key: const ValueKey('plan-flow'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            plan.dailyLiters == null
                ? 'الاحتياج المائي اليومي: غير متاح'
                : 'الاحتياج المائي اليومي: ${num1(plan.dailyLiters)} لتر',
            key: const ValueKey('plan-daily'),
          ),
          Text(
            plan.estimatedMinutes == null
                ? 'الزمن المقدّر للري: غير متاح'
                : 'الزمن المقدّر للري: ${num1(plan.estimatedMinutes)} دقيقة',
            key: const ValueKey('plan-minutes'),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          if (plan.sessionNoteAr != null)
            _Note(
              key: const ValueKey('plan-sessions-note'),
              text: plan.sessionNoteAr!,
              color: AppColors.warning,
              icon: Icons.layers_rounded,
            ),
          if (plan.pumpFlowNoteAr != null)
            _Note(
              key: const ValueKey('plan-pump-note'),
              text: plan.pumpFlowNoteAr!,
              color: AppColors.water,
              icon: Icons.info_outline_rounded,
            ),
          if (coverage != null) ...[
            const SizedBox(height: 6),
            Text(
              'التغطية المقدّرة: ${num1(coverage.percent)}% من مساحة الأرض',
              key: const ValueKey('plan-coverage'),
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            Text(coverage.noteAr, style: muted),
          ],
          for (final w in plan.warnings)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                w,
                style: text.bodySmall?.copyWith(color: AppColors.warning),
              ),
            ),
        ],
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({
    super.key,
    required this.text,
    required this.color,
    required this.icon,
  });

  final String text;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.12),
      borderRadius: AppDecorations.radiusSmall,
      border: Border.all(color: color),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: Theme.of(context).textTheme.bodySmall),
        ),
      ],
    ),
  );
}

/// Asks for the radius and the flow of a sprinkler. Returns null when cancelled.
Future<ElementDraft?> askSprinkler(
  BuildContext context, {
  GeoPoint? center,
  IrrigationElement? current,
  ElementDraft? initial,
}) {
  final radius = TextEditingController(
    text: num1(initial?.radiusM ?? current?.radiusM ?? 5, 2),
  );
  final flow = TextEditingController(
    text: num1(initial?.flowLpm ?? current?.flowLpm ?? 10, 2),
  );
  return _ask(
    context,
    title: current == null ? 'مرشّة جديدة' : 'تعديل ${current.title}',
    fields: [
      _Field('el-radius', 'نصف القطر (م)', radius, ElementLimits.radiusM),
      _Field('el-flow', 'التدفق (لتر/دقيقة)', flow, ElementLimits.flowLpm),
    ],
    build: () => ElementDraft(
      kind: ElementKind.sprinkler,
      center: center,
      radiusM: parseNumber(radius.text),
      flowLpm: parseNumber(flow.text),
    ),
    validate: () => ElementLimits.sprinkler(
      radiusM: parseNumber(radius.text),
      flowLpm: parseNumber(flow.text),
    ),
  );
}

/// Asks for the spacing, the emitter flow and the wetted width of a drip line. Returns null when cancelled.
Future<ElementDraft?> askDrip(
  BuildContext context, {
  List<GeoPoint>? points,
  IrrigationElement? current,
  ElementDraft? initial,
}) {
  final spacing = TextEditingController(
    text: num1(initial?.spacingCm ?? current?.spacingCm ?? 30, 2),
  );
  final emitter = TextEditingController(
    text: num1(initial?.emitterLph ?? current?.emitterLph ?? 2, 2),
  );
  final width = TextEditingController(
    text: num1(initial?.wetWidthM ?? current?.wetWidthM ?? ElementLimits.defaultWetWidthM, 2),
  );
  return _ask(
    context,
    title: current == null ? 'خط تقطير جديد' : 'تعديل ${current.title}',
    fields: [
      _Field(
        'el-spacing',
        'المسافة بين النقاطات (سم)',
        spacing,
        ElementLimits.spacingCm,
      ),
      _Field(
        'el-emitter',
        'تدفق النقاطة (لتر/ساعة)',
        emitter,
        ElementLimits.emitterLph,
      ),
      _Field('el-width', 'عرض البلل (م)', width, ElementLimits.wetWidthM),
    ],
    build: () => ElementDraft(
      kind: ElementKind.dripLine,
      points: points,
      spacingCm: parseNumber(spacing.text),
      emitterLph: parseNumber(emitter.text),
      wetWidthM: parseNumber(width.text),
    ),
    validate: () => ElementLimits.dripLine(
      spacingCm: parseNumber(spacing.text),
      emitterLph: parseNumber(emitter.text),
      wetWidthM: parseNumber(width.text),
    ),
  );
}

/// The wizard's last step: the figures of the draft before anything is saved. True = save, false = go back.
Future<bool> previewElement(BuildContext context, ElementDraft draft) async {
  final preview = ElementPreview.of(draft);
  final ok = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      key: const ValueKey('el-preview'),
      title: const Text('الخطوة 4: المعاينة'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in preview.lines) Text(line),
          const SizedBox(height: 8),
          const Text(
            'تقدير من مواصفات أدخلها المستخدم، للعرض فقط: لا يغيّر أي أمر مضخة أو زمن تشغيل أو حد أمان.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
        ],
      ),
      actions: [
        TextButton(
          key: const ValueKey('el-preview-back'),
          onPressed: () => Navigator.of(dialog).pop(false),
          child: const Text('رجوع'),
        ),
        FilledButton(
          key: const ValueKey('el-preview-save'),
          onPressed: () => Navigator.of(dialog).pop(true),
          child: const Text('حفظ العنصر'),
        ),
      ],
    ),
  );
  return ok ?? false;
}

/// Where the user is in "add an element": 1 type, 2 location, 3 measurements, 4 preview.
class ElementWizardSteps extends StatelessWidget {
  const ElementWizardSteps({super.key, required this.step});

  final int step;

  static const _labels = ['النوع', 'الموقع', 'المقاييس', 'المعاينة'];

  @override
  Widget build(BuildContext context) => Row(
        key: const ValueKey('el-steps'),
        children: [
          for (var i = 0; i < _labels.length; i++)
            Expanded(
              child: Column(
                children: [
                  CircleAvatar(
                    radius: 11,
                    backgroundColor: i + 1 <= step ? AppColors.accent : AppColors.cardHigh,
                    child: Text(
                      '${i + 1}',
                      style: TextStyle(fontSize: 11, color: i + 1 <= step ? AppColors.onAccent : AppColors.textSecondary),
                    ),
                  ),
                  Text(
                    _labels[i],
                    style: TextStyle(
                      fontSize: 11,
                      color: i + 1 == step ? AppColors.accent : AppColors.textSecondary,
                      fontWeight: i + 1 == step ? FontWeight.w800 : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
        ],
      );
}

class _Field {
  const _Field(this.key, this.label, this.controller, this.range);

  final String key;
  final String label;
  final TextEditingController controller;
  final (double, double) range;
}

Future<ElementDraft?> _ask(
  BuildContext context, {
  required String title,
  required List<_Field> fields,
  required ElementDraft Function() build,
  required String? Function() validate,
}) => showDialog<ElementDraft>(
  context: context,
  builder: (dialog) => StatefulBuilder(
    builder: (dialog, setState) {
      final problem = validate();
      return AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final f in fields)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: TextField(
                  key: ValueKey(f.key),
                  controller: f.controller,
                  textDirection: TextDirection.ltr,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: f.label,
                    helperText:
                        'من ${num1(f.range.$1, 2)} إلى ${num1(f.range.$2, 2)}',
                  ),
                ),
              ),
            if (problem != null)
              Text(
                problem,
                key: const ValueKey('el-problem'),
                style: const TextStyle(color: AppColors.danger),
              ),
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey('el-sheet-cancel'),
            onPressed: () => Navigator.of(dialog).pop(),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            key: const ValueKey('el-sheet-ok'),
            onPressed: problem == null
                ? () => Navigator.of(dialog).pop(build())
                : null,
            child: const Text('حفظ'),
          ),
        ],
      );
    },
  ),
);

/// The editing panel under the real map: which zone, which tool, the half-drawn line, and the list of elements
/// with their numbers (edit, delete).
class ElementsPanel extends StatelessWidget {
  const ElementsPanel({
    super.key,
    required this.zones,
    required this.onAddLine,
  });

  /// The zones that have a boundary; elements can only be drawn inside one.
  final List<MapZoneItem> zones;

  /// Called with the finished line points when "finish line" is pressed.
  final Future<void> Function(List<GeoPoint> points) onAddLine;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ElementsProvider>();
    final text = Theme.of(context).textTheme;
    final zoneId =
        provider.zoneId ?? (zones.isEmpty ? null : zones.first.zoneId);
    final plan = zoneId == null ? null : provider.planOf(zoneId);
    final elements = plan?.elements ?? const <IrrigationElement>[];
    // A Material (not a decorated Container) so the list tiles inside can paint their selection and ink.
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        key: const ValueKey('el-panel'),
        color: AppColors.accent.withValues(alpha: 0.08),
        shape: RoundedRectangleBorder(
          borderRadius: AppDecorations.radiusSmall,
          side: BorderSide(color: AppColors.accent.withValues(alpha: 0.5)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'عناصر الري (للعرض والتقدير فقط): اختر أداة ثم اضغط داخل الأرض. المرشّة بضغطة على مركزها، وخط التقطير بضغطات على نقاطه ثم «إنهاء الخط».',
                key: const ValueKey('el-hint'),
                style: text.bodySmall?.copyWith(
                  color: AppColors.accent,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              ElementWizardSteps(
                step: switch (provider.tool) {
                  ElementTool.none => 1,
                  ElementTool.sprinkler => 2,
                  ElementTool.dripLine => provider.draftLine.length >= ElementLimits.linePoints.$1 ? 3 : 2,
                },
              ),
              const SizedBox(height: 8),
              if (zones.length > 1)
                DropdownButton<int>(
                  key: const ValueKey('el-zone'),
                  value: zones.any((z) => z.zoneId == zoneId)
                      ? zoneId
                      : zones.first.zoneId,
                  isExpanded: true,
                  items: [
                    for (final z in zones)
                      DropdownMenuItem(value: z.zoneId, child: Text(z.name)),
                  ],
                  onChanged: (v) => provider.selectZone(v),
                ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    key: const ValueKey('el-add-sprinkler'),
                    avatar: const Icon(Icons.water_drop_outlined, size: 16),
                    label: const Text('إضافة مرشّة'),
                    selected: provider.tool == ElementTool.sprinkler,
                    onSelected: (_) {
                      provider.selectZone(zoneId);
                      provider.setTool(ElementTool.sprinkler);
                    },
                  ),
                  ChoiceChip(
                    key: const ValueKey('el-add-drip'),
                    avatar: const Icon(Icons.timeline_rounded, size: 16),
                    label: const Text('رسم خط تقطير'),
                    selected: provider.tool == ElementTool.dripLine,
                    onSelected: (_) {
                      provider.selectZone(zoneId);
                      provider.setTool(ElementTool.dripLine);
                    },
                  ),
                ],
              ),
              if (provider.tool == ElementTool.sprinkler)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'اضغط على الخريطة داخل الأرض لتحديد مركز المرشّة.',
                    key: const ValueKey('el-tool-sprinkler'),
                    style: text.bodySmall,
                  ),
                ),
              if (provider.tool == ElementTool.dripLine) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'نقاط الخط: ${provider.draftLine.length} (من ${ElementLimits.linePoints.$1} إلى ${ElementLimits.linePoints.$2}). اضغط على الخريطة لإضافة نقطة.',
                    key: const ValueKey('el-draft-count'),
                    style: text.bodySmall,
                  ),
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      key: const ValueKey('el-draft-undo'),
                      onPressed: provider.draftLine.isEmpty
                          ? null
                          : provider.undoDraftPoint,
                      child: const Text('تراجع عن نقطة'),
                    ),
                    FilledButton(
                      key: const ValueKey('el-draft-finish'),
                      onPressed:
                          provider.draftLine.length <
                              ElementLimits.linePoints.$1
                          ? null
                          : () => onAddLine(provider.draftLine),
                      child: const Text('إنهاء الخط'),
                    ),
                  ],
                ),
              ],
              const Divider(height: 20),
              Text(
                elements.isEmpty
                    ? 'لا توجد عناصر في هذه المجموعة بعد.'
                    : 'العناصر (${elements.length}):',
                key: const ValueKey('el-list-title'),
                style: text.labelLarge,
              ),
              for (final e in elements) _ElementTile(element: e),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton(
                  key: const ValueKey('el-done'),
                  onPressed: () {
                    provider.finishEditing();
                    context.read<MapProvider>().endElements();
                  },
                  child: const Text('تم'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ElementTile extends StatelessWidget {
  const _ElementTile({required this.element});

  final IrrigationElement element;

  Future<void> _edit(BuildContext context) async {
    final provider = context.read<ElementsProvider>();
    final draft = element.isSprinkler
        ? await askSprinkler(context, current: element)
        : await askDrip(context, current: element);
    if (draft == null || !context.mounted) return;
    final changes = element.isSprinkler
        ? ElementDraft(
            kind: element.kind,
            radiusM: draft.radiusM,
            flowLpm: draft.flowLpm,
          )
        : ElementDraft(
            kind: element.kind,
            spacingCm: draft.spacingCm,
            emitterLph: draft.emitterLph,
            wetWidthM: draft.wetWidthM,
          );
    final result = await provider.change(element.id, changes);
    if (context.mounted) {
      AppSnackbar.result(context, result, onSuccess: (_) => 'تم تعديل ${element.title}.');
    }
  }

  Future<void> _delete(BuildContext context) async {
    final provider = context.read<ElementsProvider>();
    final ok = await showConfirmDialog(
      context,
      title: 'حذف ${element.title}',
      message:
          'سيُحذف هذا العنصر من الخريطة والتقدير. لا يتأثر أي تشغيل للمضخات.',
      confirmLabel: 'حذف',
      destructive: true,
    );
    if (!ok || !context.mounted) return;
    final result = await provider.remove(element.id);
    if (context.mounted) {
      AppSnackbar.result(context, result, onSuccess: (_) => 'تم حذف ${element.title}.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ElementsProvider>();
    final e = element;
    final detail = e.isSprinkler
        ? 'نصف القطر ${num1(e.radiusM)} م · ${num1(e.flowLpm)} لتر/د · تغطية ${num1(e.coverageAreaM2)} م² · ${num1(e.rateMmPerH)} ملم/ساعة'
        : 'الطول ${num1(e.lengthM)} م · ${e.emitters} نقاطة · ${num1(e.lineFlowLph)} لتر/ساعة · ${num1(e.rateMmPerH)} ملم/ساعة';
    return ListTile(
      key: ValueKey('el-item-${e.id}'),
      dense: true,
      contentPadding: EdgeInsets.zero,
      selected: provider.selectedId == e.id,
      selectedColor: AppColors.accent,
      onTap: () => provider.select(e.id),
      leading: Icon(
        e.isSprinkler ? Icons.water_drop_outlined : Icons.timeline_rounded,
      ),
      title: Text(e.title),
      subtitle: Text(
        e.outsideBoundary ? 'خارج حدود الأرض الحالية فلا يُحسب' : detail,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            key: ValueKey('el-edit-${e.id}'),
            tooltip: 'تعديل القيم',
            onPressed: () => _edit(context),
            icon: const Icon(Icons.edit_rounded),
          ),
          IconButton(
            key: ValueKey('el-delete-${e.id}'),
            tooltip: 'حذف',
            onPressed: () => _delete(context),
            icon: const Icon(Icons.delete_outline_rounded),
          ),
        ],
      ),
    );
  }
}
