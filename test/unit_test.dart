import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:smart_irrigation/core/app_exception.dart';
import 'package:smart_irrigation/core/http_client.dart';
import 'package:smart_irrigation/core/result.dart';
import 'package:smart_irrigation/core/validators.dart';
import 'package:smart_irrigation/models/irrigation_status.dart';
import 'package:smart_irrigation/models/weekly_stats.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/plants_provider.dart';
import 'package:smart_irrigation/services/api_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';

const String _testKey = 'kkkkkkkkkkkkkkkkkkkkkkkkkkkkkk';

class _Clock {
  DateTime now = DateTime(2026, 5, 10, 9);
  DateTime call() => now;
  void advance(int seconds) => now = now.add(Duration(seconds: seconds));
}

void main() {
  group('validateBaseUrl', () {
    test('accepts emulator, laptop-on-LAN and https addresses (in every build mode)', () {
      for (final url in [
        'http://10.0.2.2:8000',
        'http://192.168.1.20:8000/',
        'http://10.1.2.3:8000',
        'http://172.16.0.5:8000',
        'http://172.31.255.1:8000',
        'http://127.0.0.1:8000',
        'http://localhost:8000',
        'https://garden.example.edu',
        'https://8.8.8.8',
      ]) {
        expect(validateBaseUrl(url), isNull, reason: url);
      }
    });

    test('rejects malformed or unsafe URLs', () {
      expect(validateBaseUrl(''), isNotNull);
      expect(validateBaseUrl('10.0.2.2:8000'), isNotNull);
      expect(validateBaseUrl('ftp://host'), isNotNull);
      expect(validateBaseUrl('http://user:pw@host:8000'), isNotNull);
      expect(validateBaseUrl('http://host:8000/api'), isNotNull);
      expect(validateBaseUrl('http://host:8000?x=1'), isNotNull);
      expect(validateBaseUrl('http://300.1.1.1:8000'), isNotNull);
    });

    test('http:// only to the local network: public hosts and addresses need https', () {
      for (final url in [
        'http://host:8000',
        'http://garden.example.edu',
        'http://8.8.8.8:8000',
        'http://172.15.0.1:8000',
        'http://172.32.0.1:8000',
        'http://192.169.1.1:8000',
        'http://11.0.0.1:8000',
      ]) {
        expect(validateBaseUrl(url), contains('https://'), reason: url);
      }
    });

    test('the HTTP client refuses a public http:// address before sending anything', () async {
      var sent = 0;
      final client = ApiHttpClient(
        baseUrl: () => 'http://example.com:8000',
        apiKey: () async => _testKey,
        client: MockClient((_) async {
          sent++;
          return http.Response('{}', 200);
        }),
      );
      final result = await client.get('/api/status');
      expect(result.isSuccess, isFalse);
      expect(result.errorOrNull?.message, contains('الشبكة المحلية'));
      expect(sent, 0);
      final local = ApiHttpClient(
        baseUrl: () => 'http://192.168.1.20:8000',
        apiKey: () async => _testKey,
        client: MockClient((_) async {
          sent++;
          return http.Response('{}', 200);
        }),
      );
      expect((await local.get('/api/status')).isSuccess, isTrue);
      expect(sent, 1);
    });

    test('normalizes trailing slashes', () {
      expect(normalizeBaseUrl(' http://h:8000// '), 'http://h:8000');
    });
  });

  test('validateApiKey enforces length and charset', () {
    expect(validateApiKey('short'), isNotNull);
    expect(validateApiKey('a' * 24), isNull);
    expect(validateApiKey('${'a' * 24} spaces'), isNotNull);
    expect(validateApiKey('مفتاح' * 10), isNotNull);
  });

  test('AppException parses the backend error envelope', () {
    final e = AppException.fromResponse(409, {
      'error': {'code': 'cooldown_active', 'message': 'فترة تبريد', 'retry_after_seconds': 120},
    });
    expect(e.type, AppErrorType.refused);
    expect(e.code, 'cooldown_active');
    expect(e.message, 'فترة تبريد');
    expect(e.retryAfterSeconds, 120);
    expect(AppException.fromResponse(401, null).type, AppErrorType.unauthorized);
  });

  test('PlantsProvider detects image type from magic bytes', () {
    expect(PlantsProvider.detectImageType(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])), 'image/jpeg');
    expect(
      PlantsProvider.detectImageType(Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0])),
      'image/png',
    );
    expect(PlantsProvider.detectImageType(Uint8List.fromList(utf8.encode('GIF89a'))), isNull);
  });

  group('ApiService over HTTP', () {
    ApiService build(MockClient client, {String? key = _testKey}) => ApiService(
          ApiHttpClient(baseUrl: () => 'http://10.0.2.2:8000', apiKey: () async => key, client: client),
        );

    test('zones: create, edit with a plant, delete use the right routes and bodies', () async {
      final calls = <String>[];
      final bodies = <String, Object?>{};
      final api = build(MockClient((request) async {
        final key = '${request.method} ${request.url.path}';
        calls.add(key);
        if (request.body.isNotEmpty) bodies[key] = jsonDecode(request.body);
        Map<String, dynamic> zone(Object? plant, num area) => {
              'zone_id': 7,
              'name': 'ب',
              'plant_id': plant,
              'sensor_ids': [1],
              'pump_ids': [2, 3],
              'area_m2': area,
              'irrigation_type': 'drip',
              'auto_mode': false,
            };
        final body = switch (key) {
          'POST /api/zones' => zone(null, 0),
          'POST /api/plants' => {
              'id': 'p_abc',
              'name_ar': 'نخيل',
              'moisture_min': 30,
              'moisture_target': 60,
              'nitrogen': 40,
              'phosphorus': 25,
              'potassium': 35,
              'kc': 0.9,
            },
          'PATCH /api/zones/7' => zone('p_abc', 120),
          'DELETE /api/zones/7' => {'ok': true, 'message_ar': 'تم حذف المجموعة وإيقاف مضخاتها.'},
          _ => <String, dynamic>{},
        };
        return http.Response.bytes(utf8.encode(jsonEncode(body)), key.startsWith('POST') ? 201 : 200,
            headers: {'content-type': 'application/json'});
      }));

      final created = await api.createZone(
          name: 'ب', areaM2: 0, irrigationType: IrrigationType.drip, sensorIds: [1], pumpIds: [2, 3]);
      expect(created.valueOrNull?.pumpCount, 2);
      expect(bodies['POST /api/zones'], {
        'name': 'ب',
        'area_m2': 0,
        'irrigation_type': 'drip',
        'sensor_ids': [1],
        'pump_ids': [2, 3],
      });
      final plant = const NewPlant(
          nameAr: 'نخيل', kc: 0.9, moistureMin: 30, moistureTarget: 60, nitrogen: 40, phosphorus: 25, potassium: 35);
      final madePlant = await api.createPlant(plant);
      expect(madePlant.valueOrNull?.id, 'p_abc');
      final updated = await api.updateZone(7, areaM2: 120, plantId: 'p_abc', sensorIds: [1]);
      expect(updated.valueOrNull?.areaM2, 120);
      expect(updated.valueOrNull?.plantId, 'p_abc');
      expect((bodies['POST /api/plants'] as Map)['kc'], 0.9);
      expect(bodies['PATCH /api/zones/7'], {'area_m2': 120, 'plant_id': 'p_abc', 'sensor_ids': [1]});
      final deleted = await api.deleteZone(7);
      expect(deleted.valueOrNull, contains('حذف'));
      expect(calls, ['POST /api/zones', 'POST /api/plants', 'PATCH /api/zones/7', 'DELETE /api/zones/7']);
    });

    test('sends the API key header and parses status', () async {
      late http.Request captured;
      final api = build(MockClient((request) async {
        captured = request;
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'mode': 'mock',
            'auto_mode': true,
            'active_plant_id': 'jasmine',
            'device': {'online': true, 'rebooting': false, 'wifi_rssi': -60},
            'pumps': {
              'water': {'running': true, 'remaining_seconds': 300, 'daily_cap_liters': 300},
              'fertilizer': {'running': false},
            },
            'water_saved_liters': 1234.5,
            'ai_decision': {'text': 'تم تأجيل الري بسبب احتمال مطر 80%.', 'code': 'rain_postponed'},
            'active_alerts': 1,
            'server_time': '2026-05-10T06:00:00Z',
          })),
          200,
          headers: {'content-type': 'application/json'},
        );
      }));
      final result = await api.getStatus();
      expect(captured.headers['X-API-Key'], 'k' * 30);
      expect(captured.url.path, '/api/status');
      final status = result.valueOrNull!;
      expect(status.autoMode, isTrue);
      expect(status.water.running, isTrue);
      expect(status.device.signalBars, 3);
      expect(status.aiDecision.code, 'rain_postponed');
    });

    test('lists the user plants first, then templates that are not used yet', () async {
      Map<String, Object?> plant(String id, String name, {double? kc}) => {
            'id': id,
            'name_ar': name,
            'name_en': '',
            'scientific_name': '',
            'moisture_min': 35,
            'moisture_target': 55,
            'nitrogen': 40,
            'phosphorus': 20,
            'potassium': 30,
            'description_ar': '',
            'kc': kc,
          };
      final api = build(MockClient((request) async {
        final body = request.url.path == '/api/plants'
            ? [plant('bermuda', 'ثيل', kc: 0.8)]
            : [plant('bermuda', 'ثيل'), plant('jasmine', 'ياس'), plant('damask_rose', 'ورد جوري')];
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      }));
      final plants = (await api.getPlants()).valueOrNull!;
      expect(plants.map((p) => p.id), ['bermuda', 'jasmine', 'damask_rose']);
      expect(plants.first.kc, 0.8);
      expect(plants.skip(1).every((p) => p.kc == null), isTrue);
    });

    test('returns a refusal with the Arabic reason on 409', () async {
      final api = build(MockClient((_) async => http.Response.bytes(
            utf8.encode(jsonEncode({
              'error': {'code': 'daily_cap_reached', 'message': 'تم بلوغ الحد اليومي'},
            })),
            409,
          )));
      final result = await api.setPump(PumpType.fertilizer, true);
      expect(result.errorOrNull?.type, AppErrorType.refused);
      expect(result.errorOrNull?.message, 'تم بلوغ الحد اليومي');
    });

    test('network errors become failures, never exceptions', () async {
      final api = build(MockClient((_) async => throw http.ClientException('down')));
      final result = await api.getPlants();
      expect(result, isA<Failure<dynamic>>());
      expect(result.errorOrNull?.type, AppErrorType.network);
    });

    test('only the user API key is ever sent, never a device token', () async {
      late http.Request captured;
      final api = build(MockClient((request) async {
        captured = request;
        return http.Response('{"status":"ok"}', 200);
      }));
      await api.getStatus();
      await api.setPump(PumpType.water, false);
      expect(captured.headers.keys.map((k) => k.toLowerCase()), isNot(contains('x-device-token')));
      expect(captured.headers['X-API-Key'], _testKey);
    });

    test('missing API key fails before any request', () async {
      var called = false;
      final api = build(MockClient((_) async {
        called = true;
        return http.Response('{}', 200);
      }), key: null);
      final result = await api.getStatus();
      expect(called, isFalse);
      expect(result.errorOrNull?.type, AppErrorType.missingApiKey);
    });

    test('times out after the configured duration', () async {
      final api = ApiService(ApiHttpClient(
        baseUrl: () => 'http://10.0.2.2:8000',
        apiKey: () async => 'k' * 30,
        timeout: const Duration(milliseconds: 50),
        client: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          return http.Response('{}', 200);
        }),
      ));
      final result = await api.getStatus();
      expect(result.errorOrNull?.type, AppErrorType.timeout);
    });
  });

  group('MockApiService safety rules', () {
    late _Clock clock;
    late MockApiService api;

    setUp(() {
      clock = _Clock();
      api = MockApiService(clock: clock.call, latency: Duration.zero);
    });

    test('pump auto-stops at the maximum run time', () async {
      expect((await api.setPump(PumpType.water, true)).isSuccess, isTrue);
      clock.advance(mockPumpSpecs[PumpType.water]!.maxRunSeconds + 5);
      final status = (await api.getStatus()).valueOrNull!;
      expect(status.water.running, isFalse);
      expect(status.water.lastStopReason, 'max_runtime');
      expect(status.water.dailyUsedLiters, 120);
    });

    test('cooldown blocks an immediate restart', () async {
      await api.setPump(PumpType.water, true);
      clock.advance(20);
      await api.setPump(PumpType.water, false);
      final result = await api.setPump(PumpType.water, true);
      expect(result.errorOrNull?.code, 'cooldown_active');
      clock.advance(mockPumpSpecs[PumpType.water]!.cooldownSeconds);
      expect((await api.setPump(PumpType.water, true)).isSuccess, isTrue);
    });

    test('daily fertilizer cap is enforced', () async {
      final spec = mockPumpSpecs[PumpType.fertilizer]!;
      for (var i = 0; i < 3; i++) {
        expect((await api.setPump(PumpType.fertilizer, true)).isSuccess, isTrue);
        clock.advance(spec.maxRunSeconds + spec.cooldownSeconds);
      }
      final result = await api.setPump(PumpType.fertilizer, true);
      expect(result.errorOrNull?.code, 'daily_cap_reached');
    });

    test('manual start is refused in auto mode, stop is always allowed', () async {
      await api.setAutoMode(true);
      expect((await api.setPump(PumpType.fertilizer, true)).errorOrNull?.code, 'auto_mode_active');
      expect((await api.setPump(PumpType.water, false)).isSuccess, isTrue);
      expect((await api.stopAllPumps()).isSuccess, isTrue);
    });

    test('pumps are blocked while the device reboots', () async {
      await api.rebootHardware();
      expect((await api.setPump(PumpType.water, true)).errorOrNull?.code, 'device_offline');
      clock.advance(10);
      expect((await api.setPump(PumpType.water, true)).isSuccess, isTrue);
    });

    test('dashboard water saved uses the same calculation as the statistics', () async {
      await api.setPump(PumpType.water, true);
      clock.advance(120);
      await api.setPump(PumpType.water, false);
      final status = (await api.getStatus()).valueOrNull!;
      final weekly = (await api.getStats(StatsRange.weekly)).valueOrNull!;
      expect(status.waterSavedLiters, weekly.waterSavedLiters);
      expect(status.waterSavedLiters, greaterThan(0));
    });

    test('stats return 7 daily and 8 weekly points', () async {
      final daily = (await api.getStats(StatsRange.daily)).valueOrNull!;
      final weekly = (await api.getStats(StatsRange.weekly)).valueOrNull!;
      expect(daily.points.length, 7);
      expect(weekly.points.length, 8);
      expect(weekly.waterSavedLiters, greaterThan(0));
      expect(daily.points.last.label, 'اليوم');
    });
  });

  test('the app source never references a device token', () {
    final offenders = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final text = entity.readAsStringSync().toLowerCase();
      if (text.contains('device_token') || text.contains('x-device-token') || text.contains('devicetoken')) {
        offenders.add(entity.path);
      }
    }
    expect(offenders, isEmpty);
  });
}
