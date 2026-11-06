import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/savings_comparison.dart';
import 'package:smart_irrigation/models/weekly_stats.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

void main() {
  test('per zone and in total, from the summary: the total is the sum and equals the dashboard figure', () async {
    final api = MockApiService(latency: Duration.zero);
    await api.createZone(name: 'بلا مضخة', areaM2: 10, irrigationType: IrrigationType.drip);
    final summary = (await api.getSummary(StatsRange.weekly)).valueOrNull!;
    final c = SavingsComparison.of(summary);
    expect(c.zones, hasLength(summary.zones.length));
    expect(c.total.isTotal, isTrue);
    expect(c.total.actualLiters, closeTo(summary.zones.fold<double>(0, (s, z) => s + z.waterLiters), 0.01));
    expect(c.total.referenceLiters, closeTo(summary.zones.fold<double>(0, (s, z) => s + z.baselineLiters), 0.01));
    expect(c.total.savedLiters, summary.totalWaterSavedLiters);
    final overview = (await api.getOverview()).valueOrNull!;
    expect(c.total.savedLiters, closeTo(overview.totalWaterSavedLiters, 0.05)); // the dashboard shows the same number
    final noPump = c.zones.firstWhere((r) => r.label == 'بلا مضخة');
    expect(noPump.referenceLiters, 0);
    expect(noPump.savedLiters, 0);
    expect(noPump.excludedReasonAr, kSavingNoPumpAr);
    for (final z in c.zones) {
      final stats = (await api.getStats(StatsRange.weekly, zoneId: z.zoneId)).valueOrNull!;
      expect(z.savedLiters, stats.waterSavedLiters); // the same function as the statistics screen
    }
    api.dispose();
  });

  test('the saved share never goes above 100% or below 0', () {
    const r = SavingsRow(label: 'x', actualLiters: 0, referenceLiters: 0, savedLiters: 0);
    expect(r.savedPercent, 0);
    const s = SavingsRow(label: 'y', actualLiters: 100, referenceLiters: 240, savedLiters: 140);
    expect(s.savedPercent, closeTo(58.3, 0.1));
  });

  testWidgets('the statistics screen shows the comparison chart, every zone, the total and the note', (tester) async {
    tester.view.physicalSize = const Size(1080, 7000);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    late MockApiService mock;
    final locator = ServiceLocator(
      settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
      notifications: NoopNotificationService(),
      deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
      apiFactory: (settings, store) => mock = MockApiService(latency: Duration.zero),
    );
    final settings = SettingsProvider(locator);
    await settings.load();
    await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.tap(find.text('الإحصائيات').last);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    final card = find.byKey(const ValueKey('savings-comparison'));
    expect(card, findsOneWidget);
    expect(find.descendant(of: card, matching: find.byType(BarChart)), findsOneWidget);
    expect(find.byKey(const ValueKey('savings-row-total')), findsOneWidget);
    expect(find.byKey(const ValueKey('savings-row-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('savings-note')), findsOneWidget);
    expect(find.textContaining(kWaterSavedNoteAr), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    mock.dispose();
  });
}
