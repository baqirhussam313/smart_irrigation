import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/device.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

late MockApiService _mock;

Future<SettingsProvider> _boot(WidgetTester tester) async {
  // Tall phone-like surface so the whole list is laid out.
  tester.view.physicalSize = const Size(1080, 6000);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = ServiceLocator(
    settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
    notifications: NoopNotificationService(),
    apiFactory: (settings, store) => _mock = MockApiService(latency: Duration.zero),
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

Future<void> _openMainZone(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('zone-tile-1')));
  await _settle(tester);
}

Future<void> _tapText(WidgetTester tester, String text) async {
  await tester.ensureVisible(find.text(text));
  await tester.tap(find.text(text));
  await _settle(tester);
}

void main() {
  testWidgets('app starts in RTL Arabic with the five tabs', (tester) async {
    await _boot(tester);
    await _settle(tester);

    expect(find.text('الرئيسية'), findsOneWidget);
    expect(find.text('المجموعات'), findsOneWidget);
    expect(find.text('النباتات'), findsOneWidget);
    expect(find.text('الإحصائيات'), findsOneWidget);
    expect(find.text('الإعدادات'), findsOneWidget);

    final direction = Directionality.of(tester.element(find.text('الرئيسية')));
    expect(direction, TextDirection.rtl);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('home page: a compact card per zone, each zone with its own plant, and no global active plant', (tester) async {
    await _boot(tester);
    await _settle(tester);

    expect(find.text('حالة المجموعات'), findsOneWidget);
    expect(find.byKey(const ValueKey('zone-tile-1')), findsOneWidget);
    expect(find.text('الحديقة الرئيسية'), findsOneWidget);
    expect(find.text('النبات: ثيل'), findsOneWidget); // the zone's own plant
    expect(find.textContaining('الرطوبة'), findsOneWidget);
    expect(find.text('1 تنبيه'), findsOneWidget);
    expect(find.text('المياه الموفرة'), findsOneWidget);
    expect(find.text('بطارية منخفضة'), findsWidgets);
    expect(find.text('متصل (محاكاة)'), findsOneWidget);
    expect(find.textContaining('النبات النشط'), findsNothing);
    // the pump switches moved into the zone detail screen
    expect(find.text('مضخة المياه'), findsNothing);
    expect(find.byType(Switch), findsNothing);
    expect(find.text('إيقاف طوارئ لجميع المضخات في كل المجموعات'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tapping a zone card opens its detail: pumps, AI toggle, emergency stop, stats and alerts', (tester) async {
    await _boot(tester);
    await _settle(tester);
    await _openMainZone(tester);

    expect(find.text('رطوبة التربة'), findsOneWidget);
    expect(find.text('مضخة المياه'), findsOneWidget);
    expect(find.text('مضخة السماد'), findsOneWidget);
    expect(find.text('الري التلقائي بالذكاء الاصطناعي'), findsOneWidget);
    expect(find.text('إحصائيات آخر 7 أيام'), findsOneWidget);
    expect(find.text('تنبيهات المجموعة'), findsOneWidget);
    expect(find.text('بطارية منخفضة'), findsWidgets); // this zone's alert
    expect(find.text('إيقاف طوارئ لهذه المجموعة'), findsOneWidget);

    await _tapText(tester, 'إيقاف طوارئ لهذه المجموعة');
    expect(find.textContaining('تم إيقاف مضخات المجموعة'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the global emergency stop stays on the home page', (tester) async {
    await _boot(tester);
    await _settle(tester);

    await _tapText(tester, 'إيقاف طوارئ لجميع المضخات في كل المجموعات');
    expect(find.textContaining('تم إيقاف جميع المضخات'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('manual pumps are locked while AI auto mode is on', (tester) async {
    await _boot(tester);
    await _settle(tester);
    await _openMainZone(tester);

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

  testWidgets('zones tab: delete asks for confirmation first and removes the zone only after confirming', (tester) async {
    await _boot(tester);
    await _settle(tester);

    await tester.tap(find.text('المجموعات'));
    await _settle(tester);
    expect(find.text('الحديقة الرئيسية'), findsWidgets);

    await tester.tap(find.byTooltip('حذف المجموعة'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('حذف المجموعة'), findsOneWidget); // dialog title
    expect(find.textContaining('سجلّها وإحصائياتها'), findsOneWidget); // says history and stats are deleted
    expect(find.textContaining('لا يمكن التراجع'), findsOneWidget);
    await tester.tap(find.text('إلغاء'));
    await _settle(tester);
    expect(find.byTooltip('حذف المجموعة'), findsOneWidget); // cancelled: still there

    await tester.tap(find.byTooltip('حذف المجموعة'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(FilledButton, 'حذف'));
    await _settle(tester);
    expect(find.byTooltip('حذف المجموعة'), findsNothing);
    expect(find.textContaining('لا توجد مجموعات'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('alerts are listed under their own zone and the home summary counts them per zone', (tester) async {
    await _boot(tester);
    await _settle(tester);

    expect(find.text('1 تنبيه'), findsOneWidget); // the zone card of the main zone

    await tester.tap(find.byTooltip('التنبيهات'));
    await _settle(tester);
    expect(find.text('الحديقة الرئيسية'), findsWidgets);
    expect(find.text('1 نشطة'), findsNWidgets(2)); // sheet total + the group header under the zone name
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the plants tab shows which zones use each plant', (tester) async {
    await _boot(tester);
    await _settle(tester);

    await tester.tap(find.text('النباتات'));
    await _settle(tester);

    expect(find.text('المجموعات: الحديقة الرئيسية'), findsOneWidget); // ثيل is used by the main zone
    expect(find.text('غير مستخدم في أي مجموعة'), findsNWidgets(2)); // ياس and ورد جوري
    expect(find.text('تعيين كنبات نشط'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the zone form has a plant picker; "add new plant" returns with the new plant selected', (tester) async {
    await _boot(tester);
    await _settle(tester);

    await tester.tap(find.text('المجموعات'));
    await _settle(tester);
    await _tapText(tester, 'مجموعة جديدة');
    expect(find.widgetWithText(DropdownButtonFormField<String>, 'النبات'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextFormField, 'اسم المجموعة'), 'بستان النخيل');
    await _tapText(tester, 'إضافة نبات جديد');
    expect(find.text('نبات جديد'), findsWidgets);
    await tester.enterText(find.widgetWithText(TextFormField, 'اسم النبات'), 'نخيل');
    await tester.enterText(find.widgetWithText(TextFormField, 'معامل المحصول Kc'), '0.9');
    await _tapText(tester, 'حفظ النبات');

    // back in the zone form with the new plant selected
    expect(find.text('مجموعة جديدة'), findsWidgets);
    expect(find.widgetWithText(DropdownButtonFormField<String>, 'النبات'), findsOneWidget);
    expect(find.text('نخيل'), findsOneWidget);

    await _tapText(tester, 'إنشاء المجموعة');
    expect(find.text('بستان النخيل'), findsWidgets);
    expect(find.text('النبات: نخيل'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('devices: pairing code with a 10-minute countdown and a copy button; waiting, then connected', (tester) async {
    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await _boot(tester);
    await _settle(tester);

    await tester.tap(find.text('الإعدادات'));
    await _settle(tester);
    await _tapText(tester, 'إدارة الأجهزة');

    await _tapText(tester, 'إضافة جهاز');
    await tester.enterText(find.widgetWithText(TextFormField, 'اسم الجهاز'), 'جهاز المزرعة');
    await tester.tap(find.widgetWithText(FilledButton, 'إضافة'));
    await _settle(tester);

    // a six-digit code, a countdown from 10:00 and a copy button
    final codeFinder = find.textContaining(RegExp(r'^[0-9]{6}$'));
    expect(codeFinder, findsOneWidget);
    final code = tester.widget<Text>(codeFinder).data!;
    expect(find.textContaining('ينتهي خلال 09:5'), findsOneWidget); // the countdown already ticked during _settle
    await _tapText(tester, 'نسخ الرمز');
    expect(copied, code);
    await tester.pump(const Duration(seconds: 5));
    expect(find.textContaining('ينتهي خلال 09:'), findsOneWidget);
    expect(find.textContaining('مرة واحدة فقط'), findsOneWidget);

    // it expires after 10 minutes and a new code can be asked for
    await tester.pump(const Duration(minutes: 10));
    expect(find.text('انتهت صلاحية الرمز'), findsOneWidget);
    await _tapText(tester, 'رمز جديد');
    expect(find.textContaining('ينتهي خلال 09:5'), findsOneWidget);
    final newCode = tester.widget<Text>(codeFinder).data!;
    expect(newCode, matches(RegExp(r'^[0-9]{6}$')));

    // the device is "waiting" behind the dialog until its hardware pairs
    _mock.simulatePairing('dev_0001');
    await tester.pump(const Duration(seconds: 5)); // the screen polls every few seconds
    await _settle(tester);
    expect(find.text('تم اقتران "جهاز المزرعة"'), findsOneWidget);
    await _tapText(tester, 'تم');
    expect(find.descendant(of: find.byKey(const ValueKey('device-dev_0001')), matching: find.text('متصل')), findsOneWidget);
    expect(find.textContaining('في الانتظار'), findsNothing);

    // after pairing: add a sensor and a pump
    await tester.ensureVisible(find.byKey(const ValueKey('device-dev_0001')));
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('device-dev_0001')), matching: find.text('إضافة حساس')));
    await _settle(tester);
    await tester.enterText(find.widgetWithText(TextFormField, 'اسم الحساس'), 'حساس العناصر');
    await tester.tap(find.byType(DropdownButtonFormField<SensorKind>));
    await _settle(tester);
    await tester.tap(find.text('العناصر NPK').last);
    await _settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'حفظ'));
    await _settle(tester);
    expect(find.text('حساس العناصر'), findsOneWidget);
    expect(find.textContaining('العناصر NPK'), findsWidgets);

    await tester.tap(find.descendant(of: find.byKey(const ValueKey('device-dev_0001')), matching: find.text('إضافة مضخة')));
    await _settle(tester);
    await tester.enterText(find.widgetWithText(TextFormField, 'اسم المضخة'), 'مضخة البئر');
    await tester.enterText(find.widgetWithText(TextFormField, 'معدل التدفق (لتر/دقيقة)'), '8');
    await tester.tap(find.widgetWithText(FilledButton, 'حفظ'));
    await _settle(tester);
    expect(find.text('مضخة البئر'), findsOneWidget);
    expect(find.textContaining('8 لتر/دقيقة'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('devices: a waiting device shows "waiting" and offers no sensors or pumps until it pairs', (tester) async {
    await _boot(tester);
    await _settle(tester);
    await tester.tap(find.text('الإعدادات'));
    await _settle(tester);
    await _tapText(tester, 'إدارة الأجهزة');

    await _tapText(tester, 'إضافة جهاز');
    await tester.enterText(find.widgetWithText(TextFormField, 'اسم الجهاز'), 'جهاز ينتظر');
    await tester.tap(find.widgetWithText(FilledButton, 'إضافة'));
    await _settle(tester);
    await _tapText(tester, 'إغلاق');

    final card = find.byKey(const ValueKey('device-dev_0001'));
    expect(find.descendant(of: card, matching: find.textContaining('في الانتظار')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('إضافة حساس')), findsNothing);
    expect(find.descendant(of: card, matching: find.text('إضافة مضخة')), findsNothing);
    expect(find.descendant(of: card, matching: find.text('رمز اقتران جديد')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('devices: deleting a pump asks first and stops it before it is removed', (tester) async {
    await _boot(tester);
    await _settle(tester);

    await tester.tap(find.text('الإعدادات'));
    await _settle(tester);
    await _tapText(tester, 'إدارة الأجهزة');

    final pumpTile = find.byKey(const ValueKey('pump-2'));
    await tester.ensureVisible(pumpTile);
    await tester.tap(find.descendant(of: pumpTile, matching: find.byTooltip('حذف المضخة')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('أولاً ثم حذفها'), findsOneWidget);
    await tester.tap(find.text('إلغاء'));
    await _settle(tester);
    expect(find.byKey(const ValueKey('pump-2')), findsOneWidget);

    await tester.tap(find.descendant(of: find.byKey(const ValueKey('pump-2')), matching: find.byTooltip('حذف المضخة')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(FilledButton, 'إيقاف وحذف'));
    await _settle(tester);
    expect(find.byKey(const ValueKey('pump-2')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
