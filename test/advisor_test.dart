import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:smart_irrigation/app/env_config.dart';
import 'package:smart_irrigation/core/http_client.dart';
import 'package:smart_irrigation/services/api_service.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/core/app_exception.dart';
import 'package:smart_irrigation/core/result.dart';
import 'package:smart_irrigation/models/ai_advice.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/plant.dart';
import 'package:smart_irrigation/models/weekly_stats.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

/// A backend without a Gemini key: every advisor call is refused the way the server refuses it.
class _DisabledAdvisorMock extends MockApiService {
  _DisabledAdvisorMock() : super(latency: Duration.zero);

  static const _off = AppException(AppErrorType.server, aiDisabledAr, code: 'advisor_disabled', statusCode: 503);

  @override
  Future<Result<PlantAdvice>> generatePlantAdvice(String plantId) async => const Result.failure(_off);
  @override
  Future<Result<PlantAdvice?>> getPlantAdvice(String plantId) async => const Result.failure(_off);
  @override
  Future<Result<PlantAdvice>> suggestPlant({required String nameAr, String nameEn = ''}) async =>
      const Result.failure(_off);
  @override
  Future<Result<AiExplanation>> getZoneExplanation(int zoneId) async => const Result.failure(_off);
}

/// A server that refuses advice for a plant no zone uses, the way the real one does.
class _UnlinkedRefusalMock extends MockApiService {
  _UnlinkedRefusalMock() : super(latency: Duration.zero);

  @override
  Future<Result<PlantAdvice>> generatePlantAdvice(String plantId) async => const Result.failure(
        AppException(AppErrorType.refused, 'اربط هذه النبتة بمجموعة أولاً', code: 'plant_not_linked', statusCode: 409),
      );
}

late MockApiService _mock;

Future<void> _boot(WidgetTester tester, {MockApiService Function()? mock}) async {
  tester.view.physicalSize = const Size(1080, 6000);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = ServiceLocator(
    settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
    notifications: NoopNotificationService(),
    deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
    apiFactory: (settings, store) => _mock = (mock ?? () => MockApiService(latency: Duration.zero))(),
  );
  final settings = SettingsProvider(locator);
  await settings.load();
  await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await _settle(tester);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await _settle(tester);
}

Future<Plant> _bermuda() async => (await _mock.getPlants()).valueOrNull!.firstWhere((p) => p.id == 'bermuda');

void main() {
  testWidgets('plant advice: banner, suggestions are not applied until approved, approval marks Kc unverified', (tester) async {
    await _boot(tester);
    await tester.tap(find.text('النباتات'));
    await _settle(tester);

    expect(find.byKey(const ValueKey('ai-advice-bermuda')), findsOneWidget);
    expect((await _bermuda()).kc, isNull);

    await _tap(tester, find.byKey(const ValueKey('ai-advice-button-bermuda')));
    expect(find.text(aiBannerAr), findsWidgets);
    expect(find.byKey(const ValueKey('ai-suggestions')), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-kc-note')), findsOneWidget);
    expect(find.text('اقتراح من الذكاء الاصطناعي، غير موثّق'), findsOneWidget);
    expect(find.textContaining('AI suggestion'), findsNothing);
    expect(find.textContaining('not verified'), findsNothing);
    // Suggested, but the plant itself is untouched.
    expect((await _bermuda()).kc, isNull);
    expect(find.byKey(const ValueKey('kc-unverified-bermuda')), findsNothing);

    await _tap(tester, find.byKey(const ValueKey('ai-approve')));
    final bermuda = await _bermuda();
    expect(bermuda.kc, 0.8);
    expect(bermuda.kcAiUnverified, isTrue);
    expect(find.byKey(const ValueKey('kc-unverified-bermuda')), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-approve')), findsNothing); // decided: no second approval
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('rejecting a suggestion leaves the plant unchanged', (tester) async {
    await _boot(tester);
    await tester.tap(find.text('النباتات'));
    await _settle(tester);
    await _tap(tester, find.byKey(const ValueKey('ai-advice-button-bermuda')));
    await _tap(tester, find.byKey(const ValueKey('ai-reject')));
    expect((await _bermuda()).kc, isNull);
    expect(find.byKey(const ValueKey('ai-approve')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('zone detail: "اشرح لي" shows the explanation with the AI banner', (tester) async {
    await _boot(tester);
    await _tap(tester, find.byKey(const ValueKey('zone-tile-1')));
    expect(find.byKey(const ValueKey('ai-explain-1')), findsOneWidget);
    await _tap(tester, find.byKey(const ValueKey('ai-explain-button-1')));
    expect(find.byKey(const ValueKey('ai-explanation')), findsOneWidget);
    expect(find.text(aiBannerAr), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('add plant: "اقترح قيماً" fills the form but saves nothing', (tester) async {
    await _boot(tester);
    final before = (await _mock.getPlants()).valueOrNull!.length;
    await tester.tap(find.text('النباتات'));
    await _settle(tester);
    await _tap(tester, find.text('نبات جديد').first);

    await tester.enterText(find.widgetWithText(TextFormField, 'اسم النبات'), 'نعناع');
    await _tap(tester, find.byKey(const ValueKey('ai-suggest-button')));
    expect(find.byKey(const ValueKey('ai-suggestion-summary')), findsOneWidget);
    expect(find.text(aiBannerAr), findsOneWidget);
    expect(find.widgetWithText(TextFormField, '0.8'), findsOneWidget); // Kc filled, still editable
    expect((await _mock.getPlants()).valueOrNull!.length, before); // nothing saved
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('without a Gemini key the advisor says "المستشار غير مفعّل"', (tester) async {
    await _boot(tester, mock: _DisabledAdvisorMock.new);
    await tester.tap(find.text('النباتات'));
    await _settle(tester);
    await _tap(tester, find.byKey(const ValueKey('ai-advice-button-bermuda')));
    expect(find.text(aiDisabledAr), findsWidgets);
    expect(find.byKey(const ValueKey('ai-suggestions')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an unlinked plant says "اربط هذه النبتة بمجموعة أولاً" and never "استجابة غير متوقعة"', (tester) async {
    await _boot(tester);
    await tester.tap(find.text('النباتات'));
    await _settle(tester);
    // jasmine is a template no zone uses.
    await _tap(tester, find.byKey(const ValueKey('ai-advice-button-jasmine')));
    expect(find.byKey(const ValueKey('ai-not-linked')), findsOneWidget);
    expect(find.text('اربط هذه النبتة بمجموعة أولاً'), findsOneWidget);
    expect(find.textContaining('استجابة غير متوقعة'), findsNothing);
    expect(find.byKey(const ValueKey('ai-suggestions')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the server refusal plant_not_linked is shown in Arabic, not as an unexpected response', (tester) async {
    await _boot(tester, mock: _UnlinkedRefusalMock.new);
    await tester.tap(find.text('النباتات'));
    await _settle(tester);
    await _tap(tester, find.byKey(const ValueKey('ai-advice-button-bermuda')));
    expect(find.byKey(const ValueKey('ai-error')), findsOneWidget);
    expect(find.text('اربط هذه النبتة بمجموعة أولاً'), findsOneWidget);
    expect(find.textContaining('استجابة غير متوقعة'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  group('ApiService over HTTP', () {
    ApiService build(MockClient client) => ApiService(
          ApiHttpClient(baseUrl: () => 'http://10.0.2.2:8000', apiKey: () async => 'k' * 30, client: client),
        );

    test('advice 404 (none generated yet) is "no advice", not an unexpected response', () async {
      final api = build(MockClient((request) async => http.Response(
            jsonEncode({'error': {'code': 'advice_not_found', 'message': 'لا توجد نصيحة لهذه النبتة بعد.'}}),
            404,
            headers: {'content-type': 'application/json; charset=utf-8'},
          )));
      final result = await api.getPlantAdvice('p_1');
      expect(result.isSuccess, isTrue);
      expect(result.valueOrNull, isNull);
    });

    test('generate on an unlinked plant fails with the Arabic server message and code', () async {
      final api = build(MockClient((request) async => http.Response(
            jsonEncode({'error': {'code': 'plant_not_linked', 'message': 'اربط هذه النبتة بمجموعة أولاً'}}),
            409,
            headers: {'content-type': 'application/json; charset=utf-8'},
          )));
      final error = (await api.generatePlantAdvice('p_1')).errorOrNull!;
      expect(error.code, 'plant_not_linked');
      expect(error.message, 'اربط هذه النبتة بمجموعة أولاً');
      expect(error.type, isNot(AppErrorType.invalidResponse));
    });
  });

  test('the mock report summary is canned Arabic text for the requested range', () async {
    final api = MockApiService(latency: Duration.zero);
    final text = (await api.getReportSummary(StatsRange.weekly)).valueOrNull!;
    expect(text.textAr, isNotEmpty);
    expect(text.range, StatsRange.weekly);
  });

  group('AI waiting and the leaf scan', () {
    test('AI routes wait longer than the 20 s server attempt, ordinary routes keep 8 s', () {
      expect(EnvConfig.requestTimeout, const Duration(seconds: 8));
      expect(EnvConfig.aiAttemptSeconds, 20);
      expect(EnvConfig.aiRequestTimeout.inSeconds, greaterThan(EnvConfig.aiAttemptSeconds));
    });

    test('a per-call timeout overrides the default, and the timeout message names the real limit', () async {
      final client = MockClient((request) async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return http.Response('{"ok": true}', 200);
      });
      final http0 = ApiHttpClient(
        baseUrl: () => 'http://10.0.2.2:8000',
        apiKey: () async => 'k' * 30,
        client: client,
        timeout: const Duration(milliseconds: 50),
      );
      expect((await http0.post('/api/x')).errorOrNull?.type, AppErrorType.timeout);
      expect((await http0.post('/api/x', timeout: const Duration(seconds: 2))).isSuccess, isTrue);
      expect(AppException.timeout(30).message, contains('30'));
      expect(AppException.timeout(30).message, isNot(contains('(8 ثانية)'))); // the port 8000 may appear, 8 s may not
    });

    test('a photo with no clear leaf is a validation failure carrying the server message, never a diagnosis', () async {
      const message = 'الصورة لا تحتوي ورقة نبات واضحة، صوّر الورقة عن قرب';
      final client = MockClient((request) async => http.Response(
            jsonEncode({'error': {'code': 'not_a_leaf', 'message': message}}),
            422,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));
      final api = ApiService(ApiHttpClient(baseUrl: () => 'http://10.0.2.2:8000', apiKey: () async => 'k' * 30, client: client));
      final result = await api.scanLeaf(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0]), filename: 'leaf.jpg', contentType: 'image/jpeg');
      expect(result.isSuccess, isFalse);
      expect(result.errorOrNull!.code, 'not_a_leaf');
      expect(result.errorOrNull!.message, message);
    });

    test('mock mode refuses to diagnose instead of calling any photo a healthy leaf', () async {
      final api = MockApiService(latency: Duration.zero);
      final result = await api.scanLeaf(Uint8List.fromList([0xFF, 0xD8, 0xFF, 1, 2, 3]), filename: 'a.jpg', contentType: 'image/jpeg');
      expect(result.isSuccess, isFalse);
      expect(result.errorOrNull!.code, 'scan_unavailable');
    });
  });
}
