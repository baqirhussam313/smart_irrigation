import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/irrigation_status.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

/// The real Arabic font (Tajawal, bundled) under the default family name, so text is measured as on a phone and not
/// with the wide square test glyphs.
Future<void> _loadRealFont() async {
  final loader = FontLoader('Roboto');
  for (final w in ['Regular', 'Medium', 'Bold', 'ExtraBold']) {
    final bytes = File('assets/fonts/Tajawal-$w.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.view(bytes.buffer)));
  }
  await loader.load();
}

void main() {
  testWidgets('every screen fits a small phone (360 x 780) in RTL without overflow', (tester) async {
    await _loadRealFont();
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final overflows = <String>[];
    final previous = FlutterError.onError;
    var where = 'start';
    FlutterError.onError = (details) {
      final text = details.exceptionAsString();
      if (text.contains('overflowed')) {
        overflows.add('$where: ${text.split('\n').first}');
      } else {
        previous?.call(details);
      }
    };
    addTearDown(() => FlutterError.onError = previous);

    // The detector itself works: a row that cannot fit is caught.
    where = 'self-check';
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.rtl,
      child: Row(children: [SizedBox(width: 2000, height: 10)]),
    ));
    expect(overflows, hasLength(1));
    overflows.clear();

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
    Future<void> settle([int n = 8]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    await settle();
    await mock.setPump(PumpType.water, true); // a running pump makes the cards busier
    await settle();

    Future<void> scrollThrough() async {
      final lists = find.byType(Scrollable);
      if (lists.evaluate().isEmpty) return;
      for (var i = 0; i < 12; i++) {
        await tester.drag(lists.first, const Offset(0, -500), warnIfMissed: false);
        await tester.pump(const Duration(milliseconds: 100));
      }
      for (var i = 0; i < 12; i++) {
        await tester.drag(lists.first, const Offset(0, 500), warnIfMissed: false);
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    for (final tab in ['الرئيسية', 'المجموعات', 'الخريطة', 'النباتات', 'الإحصائيات', 'الإعدادات']) {
      where = tab;
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text(tab)));
      await settle();
      await scrollThrough();
    }

    Future<void> openFromSettings(String key, String name) async {
      where = name;
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('الإعدادات')));
      await settle(3);
      final target = find.byKey(ValueKey(key));
      await tester.scrollUntilVisible(target, 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(target);
      await settle();
      expect(find.text(name), findsWidgets, reason: 'the screen "$name" opened');
      await scrollThrough();
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await settle(3);
    }

    await openFromSettings('open-operations', 'سجل العمليات');
    await openFromSettings('open-location', 'الموقع');

    where = 'تفاصيل المجموعة';
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('الرئيسية')));
    await settle(3);
    await tester.tap(find.byKey(const ValueKey('zone-tile-1')));
    await settle();
    await scrollThrough();

    await mock.stopAllPumps();
    where = 'الخريطة أثناء الطوارئ';
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await settle(3);
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('الخريطة')));
    await settle(12);
    await scrollThrough();

    expect(overflows, isEmpty, reason: overflows.join('\n'));
    await tester.pumpWidget(const SizedBox());
    mock.dispose();
  });
}
