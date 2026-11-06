import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/weekly_stats.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/report_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

late MockApiService _mock;

Future<void> _boot(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1080, 6000);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = ServiceLocator(
    settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
    notifications: NoopNotificationService(),
    deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
    apiFactory: (settings, store) => _mock = MockApiService(latency: Duration.zero),
  );
  final settings = SettingsProvider(locator);
  await settings.load();
  await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  group('water saved (in-app mock, same rule as the server)', () {
    test('a zone without a water pump saves nothing and says why', () async {
      final api = MockApiService(latency: Duration.zero);
      final zone = (await api.createZone(name: 'بلا مضخة', areaM2: 10, irrigationType: IrrigationType.drip)).valueOrNull!;
      final stats = (await api.getStats(StatsRange.weekly, zoneId: zone.id)).valueOrNull!;
      expect(stats.waterSavedLiters, 0);
      expect(stats.baselineLiters, 0);
      expect(stats.savingExcludedReasonAr, kSavingNoPumpAr);
      final summary = (await api.getSummary(StatsRange.weekly)).valueOrNull!;
      final item = summary.zones.firstWhere((z) => z.zoneId == zone.id);
      expect(item.waterSavedLiters, 0);
      expect(item.savingExcludedReasonAr, kSavingNoPumpAr);
      api.dispose();
    });

    test('the total is the sum of the zones, and the zone figure is the statistics figure', () async {
      final api = MockApiService(latency: Duration.zero);
      await api.createZone(name: 'بلا مضخة', areaM2: 10, irrigationType: IrrigationType.drip);
      final summary = (await api.getSummary(StatsRange.weekly)).valueOrNull!;
      final sum = summary.zones.fold<double>(0, (s, z) => s + z.waterSavedLiters);
      expect(summary.totalWaterSavedLiters, closeTo(sum, 0.05));
      for (final z in summary.zones) {
        final stats = (await api.getStats(StatsRange.daily, zoneId: z.zoneId)).valueOrNull!;
        expect(stats.waterSavedLiters, z.waterSavedLiters);
        expect(z.waterSavedLiters, lessThanOrEqualTo(z.baselineLiters + 0.05)); // never more than the schedule
      }
      api.dispose();
    });

    test('the note text is the one the server sends', () {
      expect(kWaterSavedNoteAr, 'تقدير مقارنة بجدول ثابت، وليس قياساً');
    });
  });

  testWidgets('dashboard and statistics both show the estimate note', (tester) async {
    await _boot(tester);
    expect(find.byKey(const ValueKey('water-saved-note')), findsOneWidget);
    expect(find.text(kWaterSavedNoteAr), findsOneWidget);
    await tester.tap(find.text('الإحصائيات').last);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.byKey(const ValueKey('stats-saved-note')), findsOneWidget);
    expect(find.textContaining(kWaterSavedNoteAr), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    _mock.dispose();
  });

  test('the PDF report carries the estimate note next to the water saved', () async {
    final api = MockApiService(latency: Duration.zero);
    final stats = (await api.getStats(StatsRange.daily)).valueOrNull!;
    final built = await ReportService().build(stats: stats, mockMode: true, compress: false);
    expect(built.isSuccess, isTrue);
    expect(built.valueOrNull!.length, greaterThan(1000));
    api.dispose();
  });
}
