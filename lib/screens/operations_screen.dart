import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../models/operation.dart';
import '../providers/operations_provider.dart';
import '../providers/zones_provider.dart';
import '../services/service_locator.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/glow_card.dart';

/// سجل العمليات — pump and mode commands, decisions and alerts, filtered by zone, kind and date, with a CSV export.
/// Read only: nothing here sends a command.
class OperationsScreen extends StatelessWidget {
  const OperationsScreen({super.key, this.provider});

  /// Tests pass their own (for example with a fake file saver).
  final OperationsProvider? provider;

  @override
  Widget build(BuildContext context) => ChangeNotifierProvider<OperationsProvider>(
        create: (_) => (provider ?? OperationsProvider(context.read<ServiceLocator>()))..load(),
        child: const _OperationsView(),
      );
}

class _OperationsView extends StatelessWidget {
  const _OperationsView();

  Future<void> _export(BuildContext context) async {
    final result = await context.read<OperationsProvider>().exportCsv();
    if (context.mounted) AppSnackbar.result(context, result, onSuccess: (m) => m);
  }

  Future<void> _pickDates(BuildContext context, OperationsProvider ops) async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 2),
      lastDate: DateTime(now.year, now.month, now.day),
      initialDateRange: ops.filter.since != null && ops.filter.until != null
          ? DateTimeRange(start: ops.filter.since!, end: ops.filter.until!)
          : null,
      helpText: 'اختر الفترة',
    );
    if (picked == null) return;
    await ops.setFilter(ops.filter.copyWith(since: () => picked.start, until: () => picked.end));
  }

  @override
  Widget build(BuildContext context) {
    final ops = context.watch<OperationsProvider>();
    final zones = context.watch<ZonesProvider>().zones;
    final textTheme = Theme.of(context).textTheme;
    final f = ops.filter;
    String day(DateTime d) => '${d.year}/${d.month}/${d.day}';
    return Scaffold(
      appBar: AppBar(
        title: const Text('سجل العمليات'),
        actions: [
          IconButton(
            key: const ValueKey('ops-export'),
            tooltip: 'تصدير CSV',
            onPressed: ops.exporting || ops.events.isEmpty ? null : () => _export(context),
            icon: const Icon(Icons.file_download_rounded),
          ),
        ],
      ),
      body: RefreshIndicator(
        color: AppColors.accent,
        onRefresh: ops.load,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            DropdownButtonFormField<int?>(
              key: ValueKey('ops-zone-${f.zoneId}-${zones.length}'),
              initialValue: zones.any((z) => z.id == f.zoneId) ? f.zoneId : null,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'المجموعة'),
              items: [
                const DropdownMenuItem<int?>(value: null, child: Text('كل المجموعات')),
                for (final z in zones) DropdownMenuItem<int?>(value: z.id, child: Text(z.name)),
              ],
              onChanged: (v) => ops.setFilter(f.copyWith(zoneId: () => v)),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                ChoiceChip(
                  key: const ValueKey('ops-kind-all'),
                  label: const Text('الكل'),
                  selected: f.kind == null,
                  onSelected: (_) => ops.setFilter(f.copyWith(kind: () => null)),
                ),
                for (final k in OperationKind.values)
                  ChoiceChip(
                    key: ValueKey('ops-kind-${k.apiName}'),
                    label: Text(k.labelAr),
                    selected: f.kind == k,
                    onSelected: (_) => ops.setFilter(f.copyWith(kind: () => k)),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('ops-dates'),
                  onPressed: () => _pickDates(context, ops),
                  icon: const Icon(Icons.date_range_rounded),
                  label: Text(f.since == null ? 'كل التواريخ' : '${day(f.since!)} — ${day(f.until ?? f.since!)}'),
                ),
                if (f.since != null)
                  TextButton(
                    key: const ValueKey('ops-dates-clear'),
                    onPressed: () => ops.setFilter(f.copyWith(since: () => null, until: () => null)),
                    child: const Text('مسح التاريخ'),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'التصدير يحفظ ما يظهر هنا بصيغة CSV (بدون عناوين IP أو مفاتيح أو إحداثيات).',
              style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
            ),
            const SizedBox(height: 12),
            if (ops.loading && ops.events.isEmpty)
              const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
            else if (ops.error != null && ops.events.isEmpty)
              Text(ops.error!.message, style: const TextStyle(color: AppColors.warning))
            else if (ops.events.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text('لا توجد عمليات بهذه الفلاتر.', key: ValueKey('ops-empty'), textAlign: TextAlign.center),
              )
            else ...[
              Text('${ops.events.length} عملية', key: const ValueKey('ops-count'), style: textTheme.labelLarge),
              const SizedBox(height: 6),
              for (final e in ops.events) _OperationTile(event: e),
            ],
          ],
        ),
      ),
    );
  }
}

class _OperationTile extends StatelessWidget {
  const _OperationTile({required this.event});

  final OperationEvent event;

  @override
  Widget build(BuildContext context) {
    final e = event;
    final refused = e.result == 'refused';
    final (IconData icon, Color color) = switch (e.kind) {
      OperationKind.pump => (Icons.water_drop_rounded, refused ? AppColors.warning : AppColors.accent),
      OperationKind.mode => (Icons.tune_rounded, AppColors.water),
      OperationKind.decision => (Icons.auto_awesome_rounded, AppColors.textSecondary),
      OperationKind.alert => (Icons.warning_amber_rounded, AppColors.warning),
    };
    return GlowCard(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(icon, color: color),
        title: Text(e.messageAr),
        subtitle: Text(
          '${operationTime(e.ts)} · ${e.zoneName ?? 'كل المجموعات'} · ${e.kind.labelAr} · ${e.actorAr}',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
        ),
      ),
    );
  }
}
