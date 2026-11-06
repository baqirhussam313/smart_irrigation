import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/core/app_exception.dart';
import 'package:smart_irrigation/core/http_client.dart';
import 'package:smart_irrigation/core/map_geometry.dart';
import 'package:smart_irrigation/core/result.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/field_map.dart';
import 'package:smart_irrigation/models/irrigation_status.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/map_provider.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/screens/zone_detail_screen.dart';
import 'package:smart_irrigation/services/api_service.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/map_background_store.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';
import 'package:smart_irrigation/widgets/field_map_view.dart';

late MockApiService _mock;
void Function(Duration) _advanceClock = (_) {};

void expectRect(Rect actual, Rect expected) {
  expect(actual.left, closeTo(expected.left, 1e-9));
  expect(actual.top, closeTo(expected.top, 1e-9));
  expect(actual.width, closeTo(expected.width, 1e-9));
  expect(actual.height, closeTo(expected.height, 1e-9));
}

ServiceLocator _locator({MockApiService Function()? mock}) => ServiceLocator(
      settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
      notifications: NoopNotificationService(),
      deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
      apiFactory: (settings, store) => _mock = (mock ?? () => MockApiService(latency: Duration.zero))(),
    );

Future<ServiceLocator> _boot(WidgetTester tester, {MockApiService Function()? mock}) async {
  tester.view.physicalSize = const Size(1080, 6000);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = _locator(mock: mock);
  final settings = SettingsProvider(locator);
  await settings.load();
  await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await _settle(tester);
  return locator;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _openMap(WidgetTester tester) async {
  await tester.tap(find.text('الخريطة').last);
  await _settle(tester);
}

Future<Zone> _newZone(String name) async => (await _mock.createZone(name: name, areaM2: 10, irrigationType: IrrigationType.drip)).valueOrNull!;

/// Where a map point (fractions) is on screen, in the RTL layout the app uses.
Offset _screenPoint(WidgetTester tester, Offset frac) {
  final box = tester.getRect(find.byKey(const ValueKey('field-map-canvas')));
  return Offset(box.right - frac.dx * box.width, box.top + frac.dy * box.height);
}

void main() {
  group('map geometry', () {
    test('touching edges are fine, sharing area is an overlap', () {
      const a = Rect.fromLTWH(0, 0, 0.5, 0.5);
      expect(rectsOverlap(a, const Rect.fromLTWH(0.5, 0, 0.3, 0.3)), isFalse);
      expect(rectsOverlap(a, const Rect.fromLTWH(0.49, 0, 0.3, 0.3)), isTrue);
    });

    test('a rectangle must stay inside the map and keep the minimum side', () {
      expect(insideMap(const Rect.fromLTWH(0.7, 0.7, 0.3, 0.3)), isTrue);
      expect(insideMap(const Rect.fromLTWH(0.8, 0.7, 0.3, 0.3)), isFalse);
      expect(insideMap(const Rect.fromLTWH(-0.01, 0, 0.3, 0.3)), isFalse);
      expect(insideMap(const Rect.fromLTWH(0, 0, 0.04, 0.3)), isFalse);
    });

    test('dragging past the border stops at the border', () {
      const zone = Rect.fromLTWH(0.1, 0.1, 0.3, 0.3);
      expectRect(moveRect(zone, const Offset(2, -1), const []), const Rect.fromLTWH(0.7, 0, 0.3, 0.3));
    });

    test('dragging into a neighbour slides along the free axis, or stays', () {
      const zone = Rect.fromLTWH(0, 0, 0.3, 0.3);
      const neighbour = Rect.fromLTWH(0.5, 0, 0.3, 0.3);
      // moving right and down: right is blocked, so it only goes down
      final slid = moveRect(zone, const Offset(0.4, 0.2), [neighbour]);
      expect(rectsOverlap(slid, neighbour), isFalse);
      expect(slid.top, closeTo(0.2, 1e-9));
      // boxed in on every side: it stays
      const boxed = [Rect.fromLTWH(0.3, 0, 0.3, 0.3), Rect.fromLTWH(0, 0.3, 0.3, 0.3)];
      expect(moveRect(zone, const Offset(0.1, 0.1), boxed), zone);
    });

    test('resizing keeps the minimum, the border and never overlaps', () {
      const zone = Rect.fromLTWH(0.1, 0.1, 0.3, 0.3);
      expect(resizeRect(zone, const Size(0.01, 0.01), const []).width, greaterThanOrEqualTo(kMinSide - 1e-12));
      expect(insideMap(resizeRect(zone, const Size(0.01, 0.01), const [])), isTrue);
      expect(resizeRect(zone, const Size(5, 5), const []).right, closeTo(1, 1e-9));
      const neighbour = Rect.fromLTWH(0.5, 0.1, 0.3, 0.3);
      final grown = resizeRect(zone, const Size(0.6, 0.5), [neighbour]);
      expect(rectsOverlap(grown, neighbour), isFalse);
    });

    test('automatic placement finds free squares and reports a full map', () {
      final taken = <Rect>[];
      for (var i = 0; i < 12; i++) {
        final slot = firstFreeSlot(taken)!;
        expect(overlapsAny(slot, taken), isFalse);
        expect(insideMap(slot), isTrue);
        taken.add(slot);
      }
      expect(firstFreeSlot(const [Rect.fromLTWH(0, 0, 1, 1)]), isNull);
    });

    test('a point is turned into a place inside its zone', () {
      const zone = Rect.fromLTWH(0.2, 0.2, 0.4, 0.4);
      expect(relativeIn(zone, const Offset(0.4, 0.4)).dx, closeTo(0.5, 1e-9));
      expect(relativeIn(zone, const Offset(0.0, 0.9)), const Offset(0, 1)); // clamped inside the zone
    });
  });

  group('map model and API', () {
    test('the emergency stop and the critical alert are separate fields', () {
      final map = FieldMap.fromJson({
        'critical_alert': true,
        'emergency_stop': {'active': false, 'at': null},
        'zones': [
          {
            'zone_id': 1,
            'name': 'أ',
            'layout': {'x': 0.1, 'y': 0.2, 'width': 0.3, 'height': 0.4},
            'moisture_state': 'dry',
            'critical_alert': true,
            'emergency_stop': {'active': true, 'at': '2026-05-10T02:00:00Z'},
            'sensors': [
              {'sensor_id': 1, 'name': 's', 'kind': 'moisture', 'online': false, 'x': 0.5, 'y': 0.3},
            ],
            'pumps': [
              {'pump_id': 1, 'name': 'p', 'kind': 'water', 'running': true, 'x': 0.5, 'y': 0.7},
            ],
          },
          {'zone_id': 2, 'name': 'ب', 'layout': null, 'moisture_state': 'weird'},
        ],
      });
      expect(map.criticalAlert, isTrue);
      expect(map.emergencyStop.active, isFalse);
      final zone = map.zones.first;
      expect(zone.layout, const Rect.fromLTWH(0.1, 0.2, 0.3, 0.4));
      expect(zone.moistureState, MoistureState.dry);
      expect(zone.emergencyStop.active, isTrue);
      expect(zone.hasRunningPump && zone.hasOfflineSensor, isTrue);
      expect(map.zones.last.layout, isNull);
      expect(map.zones.last.moistureState, MoistureState.unknown);
    });

    test('the real service reads /api/map and saves one PUT with only what changed', () async {
      late http.Request seen;
      final client = MockClient((request) async {
        if (request.method == 'PUT') {
          seen = request;
          return http.Response('{"ok": true, "zones": 1, "sensors": 0, "pumps": 0}', 200, headers: {'content-type': 'application/json'});
        }
        return http.Response(
          jsonEncode({'zones': [], 'critical_alert': false, 'emergency_stop': {'active': true, 'at': null}}),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final api = ApiService(ApiHttpClient(baseUrl: () => 'http://10.0.2.2:8000', apiKey: () async => 'k' * 30, client: client));
      expect((await api.getFieldMap()).valueOrNull!.emergencyStop.active, isTrue);
      final saved = await api.saveMapLayout(const MapLayoutEdit(zones: {3: Rect.fromLTWH(0.1, 0.2, 0.3, 0.4)}));
      expect(saved.isSuccess, isTrue);
      expect(seen.url.path, '/api/map/layout');
      expect(jsonDecode(seen.body), {
        'zones': [
          {'zone_id': 3, 'x': 0.1, 'y': 0.2, 'width': 0.3, 'height': 0.4},
        ],
        'sensors': [],
        'pumps': [],
      });
    });

    test('a refused save carries the server message', () async {
      final client = MockClient((request) async => http.Response(
            jsonEncode({'error': {'code': 'layout_overlap', 'message': 'المجموعتان «أ» و«ب» تتداخلان على الخريطة.'}}),
            409,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));
      final api = ApiService(ApiHttpClient(baseUrl: () => 'http://10.0.2.2:8000', apiKey: () async => 'k' * 30, client: client));
      final error = (await api.saveMapLayout(const MapLayoutEdit(zones: {1: Rect.fromLTWH(0, 0, 0.3, 0.3)}))).errorOrNull!;
      expect(error.code, 'layout_overlap');
      expect(error.type, AppErrorType.refused);
    });
  });

  group('the simulation behaves like the server', () {
    test('zones without a rectangle are placed without overlap and keep their place', () async {
      final api = MockApiService(latency: Duration.zero);
      for (var i = 0; i < 5; i++) {
        await api.createZone(name: 'منطقة $i', areaM2: 5, irrigationType: IrrigationType.drip);
      }
      final first = (await api.getFieldMap()).valueOrNull!;
      final rects = first.zones.map((z) => z.layout!).toList();
      expect(rects.length, greaterThanOrEqualTo(6));
      expect(firstOverlap({for (var i = 0; i < rects.length; i++) i: rects[i]}), isNull);
      final again = (await api.getFieldMap()).valueOrNull!;
      expect(again.zones.map((z) => z.layout).toList(), rects);
    });

    test('a save with one overlap changes nothing (all or nothing)', () async {
      final api = MockApiService(latency: Duration.zero);
      await api.createZone(name: 'ثانية', areaM2: 5, irrigationType: IrrigationType.drip);
      final before = (await api.getFieldMap()).valueOrNull!.zones.map((z) => z.layout).toList();
      final ids = (await api.getFieldMap()).valueOrNull!.zones.map((z) => z.zoneId).toList();
      final result = await api.saveMapLayout(MapLayoutEdit(zones: {
        ids[0]: const Rect.fromLTWH(0, 0, 0.5, 0.5),
        ids[1]: const Rect.fromLTWH(0.2, 0.2, 0.5, 0.5),
      }));
      expect(result.errorOrNull?.code, 'layout_overlap');
      expect((await api.getFieldMap()).valueOrNull!.zones.map((z) => z.layout).toList(), before);
      final bad = await api.saveMapLayout(MapLayoutEdit(zones: {ids[0]: const Rect.fromLTWH(0.9, 0.9, 0.3, 0.3)}));
      expect(bad.errorOrNull?.code, 'layout_out_of_bounds');
    });

    test('the emergency stop is its own state, per zone and global, and ends when a pump runs again', () async {
      var now = DateTime(2026, 5, 10, 5);
      final api = MockApiService(latency: Duration.zero, clock: () => now);
      final map0 = (await api.getFieldMap()).valueOrNull!;
      expect(map0.emergencyStop.active, isFalse);
      expect(map0.zones.single.criticalAlert, isFalse);
      await api.stopAllPumps(zoneId: map0.zones.single.zoneId);
      final map1 = (await api.getFieldMap()).valueOrNull!;
      expect(map1.zones.single.emergencyStop.active, isTrue);
      expect(map1.emergencyStop.active, isFalse); // only the zone's button was pressed
      await api.stopAllPumps();
      final map2 = (await api.getFieldMap()).valueOrNull!;
      expect(map2.emergencyStop.active, isTrue);
      expect(map2.criticalAlert, isFalse); // an emergency stop is not a critical alert
      now = now.add(const Duration(minutes: 10));
      await api.setPump(PumpType.water, true);
      final map3 = (await api.getFieldMap()).valueOrNull!;
      expect(map3.emergencyStop.active, isFalse);
      expect(map3.zones.single.emergencyStop.active, isFalse);
    });
  });

  group('emergency stop while the zone is in AI auto mode', () {
    /// Runs the simulation until the AI starts the main zone's water pump on its own.
    Future<(MockApiService, DateTime Function())> irrigating() async {
      var now = DateTime(2026, 7, 1, 5);
      final api = MockApiService(latency: Duration.zero, clock: () => now);
      await api.setAutoMode(true);
      var steps = 0;
      Future<bool> running() async => (await api.getStatus()).valueOrNull!.water.running;
      while (!await running() && steps++ < 400) {
        now = now.add(const Duration(seconds: 20));
      }
      expect(await running(), isTrue, reason: 'the AI should have started irrigation');
      _advanceClock = (d) => now = now.add(d);
      return (api, () => now);
    }

    test('a global stop switches auto mode off and nothing restarts after the cooldown', () async {
      final (api, _) = await irrigating();
      final stop = await api.stopAllPumps();
      expect(stop.isSuccess, isTrue);
      expect(stop.valueOrNull!.message, contains('تعطيل الري التلقائي'));
      expect(stop.valueOrNull!.status.autoMode, isFalse);
      expect(stop.valueOrNull!.status.aiDecision.code, 'emergency_stop');
      for (var i = 0; i < 40; i++) {
        // 20 minutes: well past the 5 minute cooldown, when the AI used to bring the pump back
        _advanceClock(const Duration(seconds: 30));
        final status = (await api.getStatus()).valueOrNull!;
        expect(status.water.running, isFalse);
        expect(status.autoMode, isFalse);
      }
      final map = (await api.getFieldMap()).valueOrNull!;
      expect(map.emergencyStop.active, isTrue);
      expect(map.zones.single.emergencyStop.active, isTrue);
      // Only an explicit action turns it on again.
      expect((await api.setAutoMode(true)).valueOrNull!.status.autoMode, isTrue);
    });

    test('a zone stop switches off that zone only', () async {
      final (api, _) = await irrigating();
      final other = (await api.createZone(name: 'ثانية', areaM2: 5, irrigationType: IrrigationType.drip)).valueOrNull!;
      await api.setAutoMode(true, zoneId: other.id);
      final mainId = (await api.getFieldMap()).valueOrNull!.zones.first.zoneId;
      final stop = await api.stopAllPumps(zoneId: mainId);
      expect(stop.valueOrNull!.status.autoMode, isFalse);
      final zones = (await api.getOverview()).valueOrNull!.zones;
      expect(zones.firstWhere((z) => z.zone.id == mainId).status.autoMode, isFalse);
      expect(zones.firstWhere((z) => z.zone.id == other.id).status.autoMode, isTrue);
      final map = (await api.getFieldMap()).valueOrNull!;
      expect(map.emergencyStop.active, isFalse); // not the global button
      expect(map.zoneById(mainId)!.emergencyStop.active, isTrue);
    });

    test('the mandatory cooldown after the stop is unchanged', () async {
      final (api, _) = await irrigating();
      final stop = await api.stopAllPumps();
      final pump = stop.valueOrNull!.status.water;
      expect(pump.cooldownRemainingSeconds, greaterThan(0));
      expect((await api.setPump(PumpType.water, true)).errorOrNull?.code, anyOf('cooldown_active', 'auto_mode_active'));
    });
  });

  group('map provider', () {
    Future<(MapProvider, MockApiService)> ready({int extraZones = 1}) async {
      final locator = _locator();
      locator.api; // builds the simulation
      final provider = MapProvider(locator, backgroundStore: MemoryMapBackgroundStore());
      addTearDown(provider.dispose);
      for (var i = 0; i < extraZones; i++) {
        await _mock.createZone(name: 'ثانية $i', areaM2: 5, irrigationType: IrrigationType.drip);
      }
      await provider.refresh();
      return (provider, _mock);
    }

    test('edits are a draft: cancel puts everything back, nothing is saved before save', () async {
      final (provider, api) = await ready();
      final zone = provider.map!.zones.first;
      final saved = provider.rectOf(zone)!;
      provider.beginEdit();
      provider.moveZone(zone.zoneId, const Offset(0.5, 0.6));
      expect(provider.rectOf(zone), isNot(saved));
      expect(provider.hasChanges, isTrue);
      expect((await api.getFieldMap()).valueOrNull!.zones.first.layout, saved);
      provider.cancelEdit();
      expect(provider.editing, isFalse);
      expect(provider.rectOf(zone), saved);
    });

    test('moving and resizing never create an overlap or leave the map', () async {
      final (provider, _) = await ready();
      final a = provider.map!.zones[0], b = provider.map!.zones[1];
      provider.beginEdit();
      provider.moveZone(a.zoneId, provider.rectOf(b)!.topLeft); // dropped right on top of b
      expect(rectsOverlap(provider.rectOf(a)!, provider.rectOf(b)!), isFalse);
      provider.moveZone(a.zoneId, const Offset(-3, -3));
      expect(insideMap(provider.rectOf(a)!), isTrue);
      provider.resizeZone(a.zoneId, const Size(4, 4));
      expect(insideMap(provider.rectOf(a)!), isTrue);
      expect(rectsOverlap(provider.rectOf(a)!, provider.rectOf(b)!), isFalse);
      provider.resizeZone(a.zoneId, const Size(0.001, 0.001));
      expect(provider.rectOf(a)!.width, greaterThanOrEqualTo(kMinSide));
    });

    test('save sends the draft, then the saved layout is what the map shows', () async {
      final (provider, api) = await ready();
      final zone = provider.map!.zones.last;
      provider.beginEdit();
      provider.moveZone(zone.zoneId, const Offset(0.6, 0.6));
      final wanted = provider.rectOf(zone)!;
      final sensor = zone.sensors.isEmpty ? null : zone.sensors.first;
      if (sensor != null) provider.moveSensor(sensor.id, const Offset(0.9, 0.1));
      expect((await provider.save()).isSuccess, isTrue);
      expect(provider.editing, isFalse);
      expect((await api.getFieldMap()).valueOrNull!.zoneById(zone.zoneId)!.layout, wanted);
      if (sensor != null) {
        final placed = provider.map!.zoneById(zone.zoneId)!.sensors.firstWhere((s) => s.id == sensor.id);
        expect(Offset(placed.x, placed.y), const Offset(0.9, 0.1));
      }
    });

    test('a refused save keeps the draft open', () async {
      final (provider, _) = await ready();
      provider.beginEdit();
      provider.moveZone(provider.map!.zones.first.zoneId, const Offset(0.5, 0.5));
      // Two zones end up on the same place on the server side (as if another phone saved first).
      final other = provider.map!.zones.last;
      await _mock.saveMapLayout(MapLayoutEdit(zones: {other.zoneId: provider.rectOf(provider.map!.zones.first)!}));
      final result = await provider.save();
      expect(result.isSuccess, isFalse);
      expect(provider.editing, isTrue);
      expect(provider.hasChanges, isTrue);
    });

    test('the background photo stays in memory and is dropped on removal', () async {
      final (provider, _) = await ready();
      expect(provider.backgroundIsTemporary, isTrue);
      await provider.setBackground(Uint8List.fromList([1, 2, 3]));
      expect(provider.background, isNotNull);
      await provider.clearBackground();
      expect(provider.background, isNull);
    });

    test('a store that fails does not crash: the photo is kept for this session', () async {
      final locator = _locator();
      final provider = MapProvider(locator, backgroundStore: _BrokenStore());
      addTearDown(provider.dispose);
      await provider.setBackground(Uint8List.fromList([9]));
      expect(provider.background, isNotNull);
      expect(provider.backgroundIsTemporary, isTrue);
      await provider.loadBackground(); // must not throw
    });
  });

  group('map screen', () {
    testWidgets('an empty field shows the Arabic invitation to create a zone', (tester) async {
      await _boot(tester);
      await _mock.deleteZone((await _mock.getZones()).valueOrNull!.first.id);
      await _openMap(tester);
      expect(find.byKey(const ValueKey('map-empty')), findsOneWidget);
      expect(find.textContaining('أنشئ مجموعة'), findsWidgets);
      expect(find.byKey(const ValueKey('map-edit')), findsNothing);
    });

    testWidgets('draws one canvas with the colour key, and tapping a zone opens its details', (tester) async {
      await _boot(tester);
      await _newZone('الشرقية');
      await _openMap(tester);
      await tester.pump(const Duration(seconds: 6)); // the map polls while its tab is showing
      expect(find.byKey(const ValueKey('field-map-canvas')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-legend')), findsOneWidget);
      for (final label in ['جافة', 'مناسبة', 'رطبة', 'غير معروفة', 'مضخة تعمل', 'حساس منقطع']) {
        expect(find.text(label), findsWidgets, reason: label);
      }
      final canvas = tester.renderObject(find.byKey(const ValueKey('field-map-canvas')));
      expect(canvas, paints..rrect()..rrect());
      final provider = Provider.of<MapProvider>(tester.element(find.byKey(const ValueKey('field-map-canvas'))), listen: false);
      final target = provider.map!.zones.first;
      await tester.tapAt(_screenPoint(tester, provider.rectOf(target)!.center - const Offset(0, 0.12)));
      await _settle(tester);
      expect(find.byType(ZoneDetailScreen), findsOneWidget);
    });

    testWidgets('the global emergency stop and a critical alert are two different banners', (tester) async {
      await _boot(tester);
      await _openMap(tester);
      expect(find.byKey(const ValueKey('map-emergency-all')), findsNothing);
      await _mock.stopAllPumps();
      await tester.pump(const Duration(seconds: 6));
      await _settle(tester);
      expect(find.byKey(const ValueKey('map-emergency-all')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-critical-alert')), findsNothing);
      expect(find.textContaining('إيقاف الطوارئ العام'), findsOneWidget);
    });

    testWidgets('a critical alert and a zone emergency stop show as two different banners', (tester) async {
      await _boot(tester, mock: _CriticalAlertMock.new);
      await _mock.stopAllPumps(zoneId: (await _mock.getZones()).valueOrNull!.first.id);
      await _openMap(tester);
      await tester.pump(const Duration(seconds: 6));
      await _settle(tester);
      expect(find.byKey(const ValueKey('map-critical-alert')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-emergency-zones')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-emergency-all')), findsNothing); // the global button was not pressed
      expect(find.textContaining('تنبيه حرج في'), findsOneWidget);
      expect(find.textContaining('إيقاف طوارئ فعّال في مجموعة واحدة'), findsOneWidget);
    });

    testWidgets('both kinds of emergency stop show the red banner for zones in auto mode', (tester) async {
      await _boot(tester);
      final zoneId = (await _mock.getZones()).valueOrNull!.first.id;
      await _mock.setAutoMode(true, zoneId: zoneId);
      await _mock.stopAllPumps(zoneId: zoneId);
      await _openMap(tester);
      await tester.pump(const Duration(seconds: 6));
      await _settle(tester);
      expect(find.byKey(const ValueKey('map-emergency-zones')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-emergency-all')), findsNothing);
      await _mock.setAutoMode(true, zoneId: zoneId);
      await _mock.stopAllPumps();
      await tester.pump(const Duration(seconds: 6));
      await _settle(tester);
      expect(find.byKey(const ValueKey('map-emergency-all')), findsOneWidget);
    });

    testWidgets('edit mode: drag a zone, save, and the new place is kept; cancel drops it', (tester) async {
      await _boot(tester);
      await _openMap(tester);
      final provider = Provider.of<MapProvider>(tester.element(find.byKey(const ValueKey('field-map-canvas'))), listen: false);
      final zone = provider.map!.zones.first;
      final before = provider.rectOf(zone)!;

      await tester.tap(find.byKey(const ValueKey('map-edit')));
      await _settle(tester);
      expect(find.byKey(const ValueKey('map-save')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-edit-hint')), findsOneWidget);

      // Grab the zone by a spot with no sensor or pump on it and drag it to the lower left of its place.
      final from = _screenPoint(tester, before.topLeft + Offset(before.width * 0.9, before.height * 0.5));
      final gesture = await tester.startGesture(from);
      await gesture.moveBy(const Offset(-60, 90));
      await gesture.up();
      await _settle(tester);
      final moved = provider.rectOf(zone)!;
      expect(moved, isNot(before));
      expect(insideMap(moved), isTrue);

      await tester.tap(find.byKey(const ValueKey('map-cancel')));
      await _settle(tester);
      expect(provider.rectOf(zone), before);
      expect(provider.editing, isFalse);

      await tester.tap(find.byKey(const ValueKey('map-edit')));
      await _settle(tester);
      final gesture2 = await tester.startGesture(from);
      await gesture2.moveBy(const Offset(-60, 90));
      await gesture2.up();
      await _settle(tester);
      final draft = provider.rectOf(zone)!;
      await tester.tap(find.byKey(const ValueKey('map-save')));
      await _settle(tester);
      await tester.tap(find.text('حفظ').last); // the confirmation
      await _settle(tester);
      expect(provider.editing, isFalse);
      expect((await _mock.getFieldMap()).valueOrNull!.zoneById(zone.zoneId)!.layout, draft);
    });

    testWidgets('edit mode: the background note says the photo is kept on this device only', (tester) async {
      await _boot(tester);
      await _openMap(tester);
      await tester.tap(find.byKey(const ValueKey('map-edit')));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('map-background-open')));
      await _settle(tester);
      expect(find.byKey(const ValueKey('map-background-pick')), findsOneWidget);
      final note = tester.widget<Text>(find.byKey(const ValueKey('map-background-note'))).data!;
      expect(note, anyOf(contains('على الجهاز فقط'), contains('على هذا الجهاز فقط')));
    });
  });

  test('the transform mirrors the map in a right-to-left layout', () {
    const t = MapTransform(Size(200, 100), rtl: true);
    expect(t.toPx(const Offset(0, 0)), const Offset(200, 0));
    expect(t.toPx(const Offset(0.25, 0.5)), const Offset(150, 50));
    expect(t.toFrac(t.toPx(const Offset(0.3, 0.7))).dx, closeTo(0.3, 1e-9));
    const ltr = MapTransform(Size(200, 100), rtl: false);
    expect(ltr.toPx(const Offset(0.25, 0.5)), const Offset(50, 50));
  });
}

class _BrokenStore implements MapBackgroundStore {
  @override
  bool get persistent => true;

  @override
  Future<Uint8List?> load() async => throw StateError('no folder');

  @override
  Future<void> save(Uint8List bytes) async => throw StateError('no folder');

  @override
  Future<void> clear() async => throw StateError('no folder');
}

/// A simulation that also reports a critical alert (the plain simulation only raises a warning).
class _CriticalAlertMock extends MockApiService {
  _CriticalAlertMock() : super(latency: Duration.zero);

  @override
  Future<Result<FieldMap>> getFieldMap() async {
    final map = (await super.getFieldMap()).valueOrNull!;
    final first = map.zones.first;
    final changed = MapZoneItem(
      zoneId: first.zoneId,
      name: first.name,
      layout: first.layout,
      moistureState: first.moistureState,
      alerts: const [MapAlertInfo(id: 'a', type: 'pipe_leak', severity: 'critical', messageAr: 'تسرب')],
      criticalAlert: true,
      activeAlerts: 1,
      emergencyStop: first.emergencyStop,
      sensors: first.sensors,
      pumps: first.pumps,
    );
    return Result.success(FieldMap(
      zones: [changed, ...map.zones.skip(1)],
      criticalAlert: true,
      emergencyStop: map.emergencyStop,
    ));
  }
}
