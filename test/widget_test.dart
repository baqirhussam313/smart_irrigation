import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

Future<SettingsProvider> _boot(WidgetTester tester) async {
  // Tall phone-like surface so the whole dashboard list is laid out.
  tester.view.physicalSize = const Size(1080, 6000);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = ServiceLocator(
    settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
    notifications: NoopNotificationService(),
    apiFactory: (settings, store) => MockApiService(latency: Duration.zero),
  );
  final settings = SettingsProvider(locator);
  await settings.load();
  await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  return settings;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  testWidgets('app starts in RTL Arabic with the four tabs', (tester) async {
    await _boot(tester);
    await _settle(tester);

    expect(find.text('الرئيسية'), findsOneWidget);
    expect(find.text('النباتات'), findsOneWidget);
    expect(find.text('الإحصائيات'), findsOneWidget);
    expect(find.text('الإعدادات'), findsOneWidget);

    final direction = Directionality.of(tester.element(find.text('الرئيسية')));
    expect(direction, TextDirection.rtl);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('dashboard shows live mock data and the low-battery demo alert', (tester) async {
    await _boot(tester);
    await _settle(tester);

    expect(find.text('رطوبة التربة'), findsOneWidget);
    expect(find.text('المياه الموفرة'), findsOneWidget);
    expect(find.text('بطارية منخفضة'), findsWidgets);
    expect(find.text('متصل (محاكاة)'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('manual pumps are locked while AI auto mode is on', (tester) async {
    await _boot(tester);
    await _settle(tester);

    final autoSwitch = find.byType(Switch).first;
    await tester.ensureVisible(autoSwitch);
    await tester.tap(autoSwitch);
    await _settle(tester);

    expect(find.textContaining('التحكم اليدوي معطّل'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('settings tab rejects an invalid base URL', (tester) async {
    await _boot(tester);
    await _settle(tester);

    await tester.tap(find.text('الإعدادات'));
    await _settle(tester);

    final urlField = find.byType(TextFormField).first;
    await tester.enterText(urlField, 'ftp://bad host');
    await tester.tap(find.text('حفظ العنوان'));
    await _settle(tester);

    expect(find.text('يُسمح فقط ببروتوكول http أو https.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
