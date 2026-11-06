import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/core/csv.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/irrigation_status.dart';
import 'package:smart_irrigation/models/operation.dart';
import 'package:smart_irrigation/providers/operations_provider.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/screens/operations_screen.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

void main() {
  group('CSV is safe against formula injection', () {
    test('a cell starting with = + - @ (or a tab / CR) gets a leading quote; others are untouched', () {
      for (final bad in ['=1+2', '+SUM(A1)', '-2+3', '@cmd', '\t=1', '\r=1']) {
        expect(csvSafeCell(bad), "'$bad", reason: bad);
      }
      for (final ok in ['تشغيل مضخة', '12.5', '2026-11-06 10:00:00', '', 'a=b']) {
        expect(csvSafeCell(ok), ok);
      }
      expect(csvSafeCell(null), '');
    });

    test('quotes are doubled, every cell is quoted, CRLF lines, a UTF-8 BOM for Excel', () {
      final csv = toCsv(['a', 'b'], [
        ['say "hi"', '=HYPERLINK("http://x","y")'],
      ]);
      expect(csv.startsWith(csvBom), isTrue);
      expect(csv, '$csvBom"a","b"\r\n"say ""hi""","\'=HYPERLINK(""http://x"",""y"")"\r\n');
    });

    test('the operations export guards a zone name or message that looks like a formula', () {
      final csv = operationsCsv([
        OperationEvent(
          ts: DateTime.utc(2026, 11, 6, 7),
          zoneId: 1,
          zoneName: '=cmd|"/c calc"!A1',
          kind: OperationKind.pump,
          action: 'pump_start',
          result: 'ok',
          actor: 'user',
          messageAr: '@SUM(1)',
        ),
      ]);
      final lines = csv.substring(1).split('\r\n');
      expect(lines.first, '"الوقت","المجموعة","النوع","العملية","النتيجة","المنفّذ","الوصف"');
      expect(lines[1], contains('"\'=cmd|""/c calc""!A1"'));
      expect(lines[1], contains('"\'@SUM(1)"'));
      expect(lines[1], contains('"المستخدم"'));
    });
  });

  group('operations log in the in-app mock', () {
    test('manual pump commands, a refusal, a mode change and the emergency stop are listed, newest first', () async {
      final api = MockApiService(latency: Duration.zero);
      await api.setPump(PumpType.water, true);
      await api.setPump(PumpType.water, false);
      await api.setAutoMode(true);
      await api.setPump(PumpType.water, true); // refused: auto mode is on
      await api.stopAllPumps();
      final all = (await api.getOperations(const OperationFilter())).valueOrNull!;
      final pump = all.where((e) => e.kind == OperationKind.pump).map((e) => e.action).toList();
      expect(pump.take(4), ['pump_stop_all', 'pump_start', 'pump_stop', 'pump_start']);
      expect(all.firstWhere((e) => e.action == 'pump_start').result, 'refused');
      expect(all.any((e) => e.kind == OperationKind.mode), isTrue);
      expect(all.any((e) => e.kind == OperationKind.decision && e.actor == 'ai'), isTrue);
      final onlyPumps = (await api.getOperations(const OperationFilter(kind: OperationKind.pump))).valueOrNull!;
      expect(onlyPumps.every((e) => e.kind == OperationKind.pump), isTrue);
      final otherZone = (await api.getOperations(const OperationFilter(zoneId: 999))).valueOrNull!;
      expect(otherZone.where((e) => e.zoneId != null), isEmpty);
      final future = DateTime.now().add(const Duration(days: 30));
      expect((await api.getOperations(OperationFilter(since: future))).valueOrNull, isEmpty);
      api.dispose();
    });

    test('the server query carries only ids, a kind, local days and a limit', () {
      final q = OperationFilter(zoneId: 2, kind: OperationKind.alert, since: DateTime(2026, 11, 1), until: DateTime(2026, 11, 6)).toQuery();
      expect(q, {'zone_id': '2', 'kind': 'alert', 'since': '2026-11-01', 'until': '2026-11-06', 'limit': '200'});
    });
  });

  testWidgets('the screen filters by kind and exports what it shows as CSV', (tester) async {
    tester.view.physicalSize = const Size(1080, 4800);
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
    await tester.pump(const Duration(milliseconds: 200));
    await mock.setPump(PumpType.water, true);
    await mock.setPump(PumpType.water, false);
    String? savedName, savedContent;
    final provider = OperationsProvider(locator, saver: (name, content) async {
      savedName = name;
      savedContent = content;
      return 'تم';
    });
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.push(MaterialPageRoute<void>(builder: (_) => OperationsScreen(provider: provider)));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.text('سجل العمليات'), findsWidgets);
    expect(find.text('تشغيل مضخة'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ops-kind-alert')));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.text('تشغيل مضخة'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ops-kind-pump')));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.text('تشغيل مضخة'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ops-export')));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(savedName, endsWith('.csv'));
    expect(savedContent, contains('"تشغيل مضخة"'));
    expect(savedContent, isNot(contains('قرار'))); // only the filtered lines: pumps
    await tester.pumpWidget(const SizedBox());
    mock.dispose();
  });
}
