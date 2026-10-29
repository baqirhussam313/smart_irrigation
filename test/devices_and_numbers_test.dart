import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:smart_irrigation/core/http_client.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/device.dart';
import 'package:smart_irrigation/models/irrigation_status.dart';
import 'package:smart_irrigation/models/weekly_stats.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/devices_provider.dart';
import 'package:smart_irrigation/services/api_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

class _Clock {
  DateTime now = DateTime(2026, 5, 10, 9);
  DateTime call() => now;
  void advance(int seconds) => now = now.add(Duration(seconds: seconds));
}

/// A paired device with a moisture sensor and one water pump, wired into a new zone.
Future<({int zoneId, int pumpId})> _makeZone(MockApiService api, String name, {double flow = 6}) async {
  final device = await _pairedDevice(api, 'جهاز $name');
  final sensor = (await api.createSensor(deviceId: device.id, name: 'حساس $name', kind: SensorKind.moisture)).valueOrNull!;
  final pump = (await api.createPump(
    deviceId: device.id,
    name: 'مضخة $name',
    kind: PumpType.water,
    flowLpm: flow,
  ))
      .valueOrNull!;
  final zone = (await api.createZone(
    name: name,
    areaM2: 10,
    irrigationType: IrrigationType.drip,
    sensorIds: [sensor.id],
    pumpIds: [pump.id],
  ))
      .valueOrNull!;
  return (zoneId: zone.id, pumpId: pump.id);
}

Future<DeviceInfo> _pairedDevice(MockApiService api, String name) async {
  final pairing = (await api.createPairing(name)).valueOrNull!;
  api.simulatePairing(pairing.device.id);
  return (await api.getDevices()).valueOrNull!.firstWhere((d) => d.id == pairing.device.id);
}

void main() {
  group('the week: one number on the zone card, the status and the statistics (in-app mock)', () {
    late _Clock clock;
    late MockApiService api;

    setUp(() {
      clock = _Clock();
      api = MockApiService(clock: clock.call, latency: Duration.zero);
    });

    Future<void> run(int zoneId, int pumpId, int seconds) async {
      expect((await api.setPump(PumpType.water, true, zoneId: zoneId, pumpId: pumpId)).isSuccess, isTrue);
      clock.advance(seconds);
      await api.setPump(PumpType.water, false, zoneId: zoneId, pumpId: pumpId);
    }

    test('card summary == /api/stats == statistics screen == status, for the main zone', () async {
      await api.setPump(PumpType.water, true);
      clock.advance(120);
      await api.setPump(PumpType.water, false);

      final summary = (await api.getSummary(StatsRange.weekly)).valueOrNull!.zones.single;
      final weekly = (await api.getStats(StatsRange.weekly)).valueOrNull!;
      final daily = (await api.getStats(StatsRange.daily)).valueOrNull!;
      final status = (await api.getStatus()).valueOrNull!;
      final overview = (await api.getOverview()).valueOrNull!.zones.single;

      expect(summary.waterLiters, weekly.totalWaterLiters);
      expect(summary.waterSavedLiters, weekly.waterSavedLiters);
      expect(daily.totalWaterLiters, weekly.totalWaterLiters); // a week is a week whichever chart is shown
      expect(daily.waterSavedLiters, weekly.waterSavedLiters);
      expect(status.waterSavedLiters, weekly.waterSavedLiters);
      expect(overview.summary.waterLiters, weekly.totalWaterLiters);
      expect(overview.status.waterSavedLiters, weekly.waterSavedLiters);
      expect(summary.fertilizerLiters, weekly.fertilizer.liters);
    });

    test('every zone has its own numbers: a new zone starts at zero and the main zone is not touched', () async {
      final before = (await api.getStats(StatsRange.weekly)).valueOrNull!;
      final z = await _makeZone(api, 'حقل ب');
      await run(z.zoneId, z.pumpId, 60); // 6 L/min for 60 s

      final stats = (await api.getStats(StatsRange.weekly, zoneId: z.zoneId)).valueOrNull!;
      expect(stats.totalWaterLiters, 6.0);
      final summary = (await api.getSummary(StatsRange.weekly)).valueOrNull!.zones.firstWhere((s) => s.zoneId == z.zoneId);
      expect(summary.waterLiters, stats.totalWaterLiters);
      expect(summary.waterSavedLiters, stats.waterSavedLiters);
      expect(summary.volumesEstimated, isFalse); // the flow rate was measured

      final main = (await api.getStats(StatsRange.weekly)).valueOrNull!;
      expect(main.totalWaterLiters, before.totalWaterLiters);
    });

    test('a zone created today only has today\'s share of the fixed schedule to save against', () async {
      final z = await _makeZone(api, 'جديدة');
      final stats = (await api.getStats(StatsRange.weekly, zoneId: z.zoneId)).valueOrNull!;
      final todaySchedule = 240 * 9 / 24; // 09:00 -> 37.5 % of the day
      expect(stats.baselineLiters, closeTo(todaySchedule, 0.2));
      expect(stats.waterSavedLiters, closeTo(todaySchedule, 0.2));
    });

    test('a zone\'s weekly water never exceeds its pumps\' daily caps x 7', () async {
      // A 1000 L/min pump would move 10 000 L in a run; the 300 L daily cap must stop it every day.
      final z = await _makeZone(api, 'سقف', flow: 1000);
      const waterCap = 300.0;
      for (var day = 0; day < 9; day++) {
        for (var attempt = 0; attempt < 4; attempt++) {
          await api.setPump(PumpType.water, true, zoneId: z.zoneId, pumpId: z.pumpId);
          clock.advance(600);
          await api.getStatus();
          await api.setPump(PumpType.water, false, zoneId: z.zoneId, pumpId: z.pumpId);
          clock.advance(310); // cooldown
        }
        clock.advance(86400 - 4 * 910);
      }
      final stats = (await api.getStats(StatsRange.weekly, zoneId: z.zoneId)).valueOrNull!;
      expect(stats.totalWaterLiters, greaterThan(0));
      expect(stats.totalWaterLiters, lessThanOrEqualTo(waterCap * 1 * 7));
      final card = (await api.getSummary(StatsRange.weekly)).valueOrNull!.zones.firstWhere((s) => s.zoneId == z.zoneId);
      expect(card.waterLiters, lessThanOrEqualTo(waterCap * 7));

      // the seeded history of the main zone respects the same cap
      final main = (await api.getSummary(StatsRange.weekly)).valueOrNull!.zones.first;
      expect(main.waterLiters, lessThanOrEqualTo(waterCap * 7));
    });
  });

  group('device management (in-app mock)', () {
    late _Clock clock;
    late MockApiService api;

    setUp(() {
      clock = _Clock();
      api = MockApiService(clock: clock.call, latency: Duration.zero);
    });

    test('pairing: a new device waits with a six-digit code; hardware can be added only after it pairs', () async {
      final a = (await api.createPairing('أ')).valueOrNull!;
      final b = (await api.createPairing('ب')).valueOrNull!;
      expect(a.code, matches(RegExp(r'^[0-9]{6}$')));
      expect(a.expiresInSeconds, 600);
      expect(a.device.paired, isFalse);
      expect(a.device.online, isFalse);
      expect(b.device.id, isNot(a.device.id));

      final refusedSensor = await api.createSensor(deviceId: a.device.id, name: 'ح', kind: SensorKind.npk);
      expect(refusedSensor.errorOrNull?.code, 'device_not_paired');
      expect((await api.createPump(deviceId: a.device.id, name: 'م', kind: PumpType.water, flowLpm: 5)).errorOrNull?.code,
          'device_not_paired');

      api.simulatePairing(a.device.id);
      final listed = (await api.getDevices()).valueOrNull!;
      expect(listed.firstWhere((d) => d.id == a.device.id).paired, isTrue);
      expect(listed.firstWhere((d) => d.id == a.device.id).online, isTrue);
      expect(listed.firstWhere((d) => d.id == b.device.id).paired, isFalse); // the other one still waits
      expect((await api.createSensor(deviceId: a.device.id, name: 'ح', kind: SensorKind.npk)).isSuccess, isTrue);
      expect(listed.map((d) => d.toString()).join(), isNot(contains(a.code)));
    });

    test('a waiting device can get a new code, a paired one cannot, and the simulated hardware pairs by itself', () async {
      final a = (await api.createPairing('أ')).valueOrNull!;
      final renewed = (await api.renewPairing(a.device.id)).valueOrNull!;
      expect(renewed.code, matches(RegExp(r'^[0-9]{6}$')));
      clock.advance(25); // the simulated hardware types the code in after about 20 s
      expect((await api.getDevices()).valueOrNull!.firstWhere((d) => d.id == a.device.id).paired, isTrue);
      expect((await api.renewPairing(a.device.id)).errorOrNull?.code, 'device_already_paired');
    });

    test('sensors take a type; pumps take a type and a flow rate; all can be renamed', () async {
      final d = await _pairedDevice(api, 'جهاز');
      for (final kind in SensorKind.values) {
        final s = (await api.createSensor(deviceId: d.id, name: 'ح ${kind.apiName}', kind: kind)).valueOrNull!;
        expect(s.kind, kind);
      }
      final fertilizer = (await api.createPump(deviceId: d.id, name: 'سماد', kind: PumpType.fertilizer, flowLpm: 0.4)).valueOrNull!;
      expect(fertilizer.kind, PumpType.fertilizer);
      expect(fertilizer.flowLpm, 0.4);
      expect((await api.createPump(deviceId: d.id, name: 'x', kind: PumpType.water, flowLpm: 0)).errorOrNull, isNotNull);

      expect((await api.renameDevice(d.id, 'جديد')).valueOrNull?.name, 'جديد');
      final pump = (await api.updatePump(fertilizer.id, name: 'سماد 2', flowLpm: 0.6)).valueOrNull!;
      expect((pump.name, pump.flowLpm), ('سماد 2', 0.6));
      final sensor = (await api.updateSensor((await api.getSensors()).valueOrNull!.last.id, name: 'اسم', kind: SensorKind.npk)).valueOrNull!;
      expect((sensor.name, sensor.kind), ('اسم', SensorKind.npk));
    });

    test('deleting a running pump stops it first, then removes it', () async {
      final z = await _makeZone(api, 'تشغيل');
      await api.setPump(PumpType.water, true, zoneId: z.zoneId, pumpId: z.pumpId);
      clock.advance(30);
      var status = (await api.getStatus()).valueOrNull!;
      expect(status.zoneId, isNot(z.zoneId)); // the main zone; read the new zone through the overview
      final running = (await api.getOverview()).valueOrNull!.zones.firstWhere((o) => o.zone.id == z.zoneId);
      expect(running.status.pumps.single.running, isTrue);

      expect((await api.deletePump(z.pumpId)).isSuccess, isTrue);
      final after = (await api.getOverview()).valueOrNull!.zones.firstWhere((o) => o.zone.id == z.zoneId);
      expect(after.status.pumps, isEmpty);
      expect((await api.getPumps()).valueOrNull!.any((p) => p.id == z.pumpId), isFalse);
      // the 30 s it ran were booked before it disappeared
      final stats = (await api.getStats(StatsRange.weekly, zoneId: z.zoneId)).valueOrNull!;
      expect(stats.totalWaterLiters, 3.0); // 6 L/min x 30 s
      status = (await api.getStatus()).valueOrNull!;
    });

    test('deleting a device stops its pumps and removes its sensors; the main device cannot be deleted', () async {
      final z = await _makeZone(api, 'للحذف');
      await api.setPump(PumpType.water, true, zoneId: z.zoneId, pumpId: z.pumpId);
      final device = (await api.getDevices()).valueOrNull!.last;
      expect((await api.deleteDevice(device.id)).isSuccess, isTrue);
      expect((await api.getDevices()).valueOrNull!.any((d) => d.id == device.id), isFalse);
      expect((await api.getPumps()).valueOrNull!.any((p) => p.id == z.pumpId), isFalse);
      expect((await api.getSensors()).valueOrNull!.any((s) => s.deviceId == device.id), isFalse);
      final zone = (await api.getZones()).valueOrNull!.firstWhere((x) => x.id == z.zoneId);
      expect(zone.pumpIds, isEmpty);
      expect(zone.sensorIds, isEmpty);

      final main = (await api.getDevices()).valueOrNull!.first;
      expect((await api.deleteDevice(main.id)).errorOrNull?.code, 'device_is_legacy');
    });

    test('a zone takes only free hardware, can swap its plant and hardware, and releases hardware when deleted', () async {
      final z = await _makeZone(api, 'أ');
      final other = await _makeZone(api, 'ب');
      final taken = await api.updateZone(other.zoneId, pumpIds: [z.pumpId]);
      expect(taken.errorOrNull?.code, 'pump_already_assigned');

      final plant = (await api.createPlant(const NewPlant(
        nameAr: 'نخيل', kc: 0.9, moistureMin: 30, moistureTarget: 60, nitrogen: 40, phosphorus: 25, potassium: 35,
      )))
          .valueOrNull!;
      final updated = (await api.updateZone(z.zoneId, plantId: plant.id, areaM2: 50, pumpIds: [])).valueOrNull!;
      expect(updated.plantId, plant.id);
      expect(updated.areaM2, 50);
      expect(updated.pumpIds, isEmpty);
      // released, so the other zone can take it now
      expect((await api.updateZone(other.zoneId, pumpIds: [z.pumpId, other.pumpId])).isSuccess, isTrue);
      expect((await api.deleteZone(other.zoneId)).isSuccess, isTrue);
      final pumps = (await api.getPumps()).valueOrNull!;
      expect(pumps.firstWhere((p) => p.id == z.pumpId).zoneId, isNull);
    });

    test('plants: templates and the user\'s plants are listed together; a used template is not listed twice', () async {
      final created = (await api.createPlant(const NewPlant(
        nameAr: 'نخيل', kc: 0.9, moistureMin: 30, moistureTarget: 60, nitrogen: 40, phosphorus: 25, potassium: 35,
      )))
          .valueOrNull!;
      final plants = (await api.getPlants()).valueOrNull!;
      expect(plants.map((p) => p.id).toSet().length, plants.length);
      expect(plants.map((p) => p.id), containsAll(['bermuda', 'jasmine', 'damask_rose', created.id]));
      expect(plants.firstWhere((p) => p.id == created.id).kc, 0.9);
      expect(plants.firstWhere((p) => p.id == 'jasmine').kc, isNull);
    });
  });

  group('DevicesProvider', () {
    test('keeps no code: it only hands the one-time pairing code back to the caller', () async {
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        apiFactory: (settings, store) => MockApiService(latency: Duration.zero),
      );
      final provider = DevicesProvider(locator);
      await provider.load();
      final result = await provider.createPairing('جديد');
      final code = result.valueOrNull!.code;
      expect(code, hasLength(6));
      expect(provider.devices.map((d) => d.name), contains('جديد'));
      expect(provider.devices.firstWhere((d) => d.name == 'جديد').paired, isFalse);
      await provider.load();
      expect(provider.devices.map((d) => '${d.id}${d.name}${d.sensorIds}${d.pumpIds}${d.paired}').join(), isNot(contains(code)));
      provider.dispose();
      locator.dispose();
    });
  });

  group('device endpoints over HTTP', () {
    late List<http.Request> requests;
    late ApiService api;

    setUp(() {
      requests = [];
      final client = MockClient((request) async {
        requests.add(request);
        final key = '${request.method} ${request.url.path}';
        Map<String, dynamic> device({String name = 'د'}) => {
              'device_id': 'dev_1',
              'name': name,
              'simulated': false,
              'online': false,
              'sensor_ids': [4],
              'pump_ids': [],
            };
        Map<String, dynamic> sensor(String kind) =>
            {'sensor_id': 5, 'device_id': 'dev_1', 'zone_id': null, 'name': 'ح', 'kind': kind};
        final (status, body) = switch (key) {
          'POST /api/devices/pairing-code' => (201, {...device(), 'paired': false, 'code': '482913', 'expires_in_seconds': 600}),
          'POST /api/devices/dev_1/pairing-code' => (200, {...device(), 'paired': false, 'code': '771204', 'expires_in_seconds': 600}),
          'PATCH /api/devices/dev_1' => (200, device(name: 'جديد')),
          'DELETE /api/devices/dev_1' => (200, {'ok': true, 'message_ar': 'تم حذف الجهاز وإيقاف مضخاته.', 'pumps_stopped': 1}),
          'POST /api/sensors' => (201, sensor('npk')),
          'PATCH /api/sensors/5' => (200, sensor('temperature')),
          'DELETE /api/sensors/5' => (204, null),
          'POST /api/pumps' => (201, {
              'pump_id': 9, 'device_id': 'dev_1', 'zone_id': null, 'kind': 'fertilizer', 'name': 'س',
              'flow_lpm': 0.5, 'flow_estimated': false, 'running': false,
            }),
          'PATCH /api/pumps/9' => (200, {
              'pump_id': 9, 'device_id': 'dev_1', 'zone_id': null, 'kind': 'fertilizer', 'name': 'س2',
              'flow_lpm': 0.7, 'flow_estimated': false, 'running': false,
            }),
          'DELETE /api/pumps/9' => (204, null),
          _ => (404, {'error': {'code': 'x', 'message': 'x'}}),
        };
        return http.Response.bytes(body == null ? const [] : utf8.encode(jsonEncode(body)), status,
            headers: {'content-type': 'application/json'});
      });
      api = ApiService(ApiHttpClient(baseUrl: () => 'http://10.0.2.2:8000', apiKey: () async => 'k' * 30, client: client));
    });

    Object? bodyOf(int i) => requests[i].body.isEmpty ? null : jsonDecode(requests[i].body);

    test('pair (code) / renew / rename / delete a device, with the user key only', () async {
      final created = (await api.createPairing('د')).valueOrNull!;
      expect(created.code, '482913');
      expect(created.expiresInSeconds, 600);
      expect(created.device.id, 'dev_1');
      expect(created.device.paired, isFalse);
      expect((await api.renewPairing('dev_1')).valueOrNull?.code, '771204');
      expect((await api.renameDevice('dev_1', 'جديد')).valueOrNull?.name, 'جديد');
      expect((await api.deleteDevice('dev_1')).valueOrNull, contains('حذف'));
      expect(requests.map((r) => '${r.method} ${r.url.path}'), [
        'POST /api/devices/pairing-code',
        'POST /api/devices/dev_1/pairing-code',
        'PATCH /api/devices/dev_1',
        'DELETE /api/devices/dev_1',
      ]);
      expect(bodyOf(0), {'name': 'د'});
      expect(bodyOf(2), {'name': 'جديد'});
      for (final r in requests) {
        expect(r.headers['X-API-Key'], 'k' * 30);
        expect(r.headers.keys.map((k) => k.toLowerCase()), isNot(contains('x-device-token')));
      }
    });

    test('sensors: type in the body; a 204 delete is a success', () async {
      final sensor = (await api.createSensor(deviceId: 'dev_1', name: 'ح', kind: SensorKind.npk)).valueOrNull!;
      expect(sensor.kind, SensorKind.npk);
      expect(bodyOf(0), {'device_id': 'dev_1', 'name': 'ح', 'kind': 'npk'});
      expect((await api.updateSensor(5, kind: SensorKind.temperature)).valueOrNull?.kind, SensorKind.temperature);
      expect(bodyOf(1), {'kind': 'temperature'});
      expect((await api.deleteSensor(5)).isSuccess, isTrue);
    });

    test('pumps: type and flow rate in the body; a 204 delete is a success', () async {
      final pump = (await api.createPump(deviceId: 'dev_1', name: 'س', kind: PumpType.fertilizer, flowLpm: 0.5)).valueOrNull!;
      expect(pump.flowLpm, 0.5);
      expect(bodyOf(0), {'device_id': 'dev_1', 'name': 'س', 'kind': 'fertilizer', 'flow_lpm': 0.5});
      expect((await api.updatePump(9, name: 'س2', flowLpm: 0.7)).valueOrNull?.flowLpm, 0.7);
      expect(bodyOf(1), {'name': 'س2', 'flow_lpm': 0.7});
      expect((await api.deletePump(9)).isSuccess, isTrue);
    });

    test('statistics of a zone ask for that zone', () async {
      await api.getStats(StatsRange.weekly, zoneId: 3);
      expect(requests.single.url.queryParameters, {'range': 'weekly', 'zone_id': '3'});
    });
  });
}
