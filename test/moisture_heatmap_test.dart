import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/app/theme.dart';
import 'package:smart_irrigation/core/geo.dart';
import 'package:smart_irrigation/core/result.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/boundary.dart';
import 'package:smart_irrigation/models/device.dart';
import 'package:smart_irrigation/models/field_map.dart';
import 'package:smart_irrigation/models/moisture_heatmap.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

import 'boundary_test.dart' show FakeTiles, Tiles, baghdad, square;

late MockApiService _mock;

GeoPoint at(double x, double y) => Geo.planeAround(baghdad).toLatLon((x, y));

List<GeoPoint> ringOf(List<(double, double)> coords) => [for (final (x, y) in coords) at(x, y)];

(double, double) xy(GeoPoint p) => Geo.planeAround(baghdad).toXy(p);

void main() {
  final land = ringOf([(0, 0), (100, 0), (100, 100), (0, 100)]);

  group('IDW maths (same numbers as backend/geo.py)', () {
    test('a three-sensor example gives the values the Python code gives', () {
      final g = Geo.idwGrid(land, [(at(25, 50), 20.0), (at(75, 50), 60.0), (at(50, 90), 45.0)], 30);
      expect([g.nx, g.ny], [99, 99]);
      expect(g.cellsInside, 9604);
      expect(g.minValue, 20.0);
      expect(g.maxValue, 60.0);
      void check(int i, int j, double? value, int far) {
        if (value == null) {
          expect(g.values[j][i], isNull);
        } else {
          expect(g.values[j][i]!, closeTo(value, 0.11), reason: '$i,$j');
        }
        expect(g.far[j][i], far, reason: '$i,$j');
      }

      check(0, 0, 33.5, 1);
      check(98, 98, null, 0);
      check(10, 20, 29.1, 1);
      check(49, 49, 41.5, 0);
      check(70, 30, 54.2, 0);
      check(5, 90, 36.7, 1);
      expect(g.far.fold<int>(0, (a, row) => a + row.fold(0, (b, v) => b + v)), closeTo(3289, 40));
    });

    test('a cell midway between two sensors gets their mean', () {
      final first = Geo.idwGrid(land, [(at(25, 50), 20.0), (at(75, 50), 60.0)], 30);
      final i = first.nx ~/ 2, j = first.ny ~/ 2;
      final (cx, cy) = xy(first.cellCentre(i, j));
      final g = Geo.idwGrid(land, [(at(cx - 20, cy), 20.0), (at(cx + 20, cy), 60.0)], 30);
      expect(g.values[j][i], 40.0);
    });

    test('a cell on a sensor gets that sensors value', () {
      final first = Geo.idwGrid(land, [(at(25, 50), 20.0), (at(75, 50), 60.0)], 30);
      final g = Geo.idwGrid(land, [(first.cellCentre(20, 40), 31.5), (at(80, 80), 70.0)], 30);
      expect(g.values[40][20], 31.5);
    });

    test('swapping the two values gives the complement everywhere', () {
      final a = Geo.idwGrid(land, [(at(20, 30), 20.0), (at(80, 70), 60.0)], 30);
      final b = Geo.idwGrid(land, [(at(20, 30), 60.0), (at(80, 70), 20.0)], 30);
      for (var j = 0; j < a.ny; j++) {
        for (var i = 0; i < a.nx; i++) {
          expect(a.values[j][i] == null, b.values[j][i] == null);
          if (a.values[j][i] != null) expect(a.values[j][i]! + b.values[j][i]!, closeTo(80, 0.11));
        }
      }
    });

    test('the order of the sensors changes nothing', () {
      final samples = [(at(10, 10), 25.0), (at(90, 20), 55.0), (at(50, 90), 40.0), (at(30, 60), 70.0), (at(70, 50), 35.0)];
      final reference = Geo.idwGrid(land, samples, 30);
      for (var seed = 0; seed < 5; seed++) {
        final shuffled = [...samples]..shuffle(math.Random(seed));
        final again = Geo.idwGrid(land, shuffled, 30);
        expect(again.values, reference.values);
        expect(again.far, reference.far);
      }
    });

    test('every cell follows the inverse-distance-squared law and stays within the readings', () {
      final samples = [(at(15, 25), 22.0), (at(85, 40), 64.0), (at(45, 90), 48.0)];
      final g = Geo.idwGrid(land, samples, 30);
      final rng = math.Random(3);
      for (var n = 0; n < 40; n++) {
        final j = rng.nextInt(g.ny), i = rng.nextInt(g.nx);
        final v = g.values[j][i];
        if (v == null) continue;
        final (cx, cy) = xy(g.cellCentre(i, j));
        var num = 0.0, den = 0.0;
        for (final (p, value) in samples) {
          final (sx, sy) = xy(p);
          final w = 1 / ((cx - sx) * (cx - sx) + (cy - sy) * (cy - sy));
          num += w * value;
          den += w;
        }
        expect(v, closeTo(num / den, 0.15));
      }
      expect(g.minValue!, greaterThanOrEqualTo(22.0));
      expect(g.maxValue!, lessThanOrEqualTo(64.0));
    });

    test('far cells are flagged by distance to the nearest sensor', () {
      final big = ringOf([(0, 0), (200, 0), (200, 200), (0, 200)]);
      final samples = [(at(10, 10), 30.0), (at(30, 10), 50.0)];
      final g = Geo.idwGrid(big, samples, 30);
      final rng = math.Random(5);
      var flagged = 0, clear = 0;
      for (var n = 0; n < 80; n++) {
        final j = rng.nextInt(g.ny), i = rng.nextInt(g.nx);
        if (g.values[j][i] == null) continue;
        final (cx, cy) = xy(g.cellCentre(i, j));
        final nearest = samples.map((s) => math.sqrt(math.pow(cx - xy(s.$1).$1, 2) + math.pow(cy - xy(s.$1).$2, 2))).reduce(math.min);
        if ((nearest - 30).abs() < 1.5) continue;
        expect(g.far[j][i], nearest > 30 ? 1 : 0);
        flagged += g.far[j][i];
        clear += 1 - g.far[j][i];
      }
      expect(flagged, greaterThan(0));
      expect(clear, greaterThan(0));
    });

    test('cells outside a concave land are empty', () {
      final ell = ringOf([(0, 0), (200, 0), (200, 100), (100, 100), (100, 200), (0, 200)]);
      final g = Geo.idwGrid(ell, [(at(20, 20), 30.0), (at(180, 50), 50.0)], 30);
      expect(g.values.last[g.nx - 2], isNull);
      expect(g.values.expand((r) => r).where((v) => v != null).length, g.cellsInside);
    });

    test('the grid never exceeds 10 000 cells: 100 hectares, a narrow strip, a tiny plot', () {
      for (final coords in [
        [(0.0, 0.0), (1000.0, 0.0), (1000.0, 1000.0), (0.0, 1000.0)],
        [(0.0, 0.0), (900.0, 0.0), (900.0, 2.0), (0.0, 2.0)],
        [(0.0, 0.0), (3.0, 0.0), (3.0, 3.0), (0.0, 3.0)],
      ]) {
        final g = Geo.idwGrid(ringOf(coords), [(at(1, 1), 30.0), (at(coords[2].$1 - 1, coords[2].$2 - 1), 50.0)], 30);
        expect(g.cellsTotal, lessThanOrEqualTo(10000), reason: '$coords');
        expect(g.values, hasLength(g.ny));
      }
    });
  });

  group('colours and runs', () {
    const t = HeatmapThresholds(moistureMin: 40, moistureTarget: 70, wetAbove: 80, plantNameAr: 'نعناع');

    test('the colour limits are the dry, good and wet limits of the map', () {
      expect(HeatPalette.colorOf(10, t), AppColors.warning);
      expect(HeatPalette.colorOf(40, t), AppColors.warning);
      expect(HeatPalette.colorOf(70, t), AppColors.accent);
      expect(HeatPalette.colorOf(80, t), AppColors.water);
      expect(HeatPalette.colorOf(95, t), AppColors.water);
      expect(HeatPalette.colorOf(0, null), AppColors.warning); // no plant: a plain 0-100 scale
      expect(HeatPalette.colorOf(50, null), AppColors.accent);
      expect(HeatPalette.colorOf(100, null), AppColors.water);
    });

    test('the layer is see-through and a far cell is much fainter', () {
      expect(HeatPalette.alpha, lessThanOrEqualTo(0.6));
      expect(HeatPalette.farAlpha, lessThan(HeatPalette.alpha / 2));
    });

    test('runs cover exactly the cells inside the land, split at a colour change and at a far cell', () {
      final g = Geo.idwGrid(land, [(at(25, 50), 20.0), (at(75, 50), 60.0)], 30);
      final runs = HeatPalette.runs(g);
      expect(runs.fold<int>(0, (a, r) => a + r.to - r.from), g.cellsInside);
      expect(runs.length, lessThan(g.cellsInside ~/ 3)); // far fewer rectangles than cells
      for (final r in runs) {
        for (var i = r.from; i < r.to; i++) {
          expect(HeatPalette.bucketOf(g.values[r.row][i]!), r.bucket);
          expect(g.far[r.row][i] == 1, r.far);
        }
      }
    });
  });

  group('mock API', () {
    Future<(MockApiService, Zone)> prepared({int sensors = 3, bool plant = true}) async {
      final api = MockApiService(latency: Duration.zero);
      final zone = (await api.getZones()).valueOrNull!.first;
      final ring = square(200, dx: -100, dy: -100);
      await api.saveBoundary(zone.id, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
      final ids = [...zone.sensorIds];
      while (ids.length < sensors) {
        final s = (await api.createSensor(deviceId: 'dev_default', name: 'حساس ${ids.length + 1}', kind: SensorKind.moisture)).valueOrNull!;
        ids.add(s.id);
      }
      await api.updateZone(zone.id, sensorIds: ids);
      if (plant) {
        final p = (await api.createPlant(const NewPlant(
          nameAr: 'نعناع', kc: 0.9, moistureMin: 40, moistureTarget: 70, nitrogen: 60, phosphorus: 30, potassium: 40,
        ))).valueOrNull!;
        await api.updateZone(zone.id, plantId: p.id);
      }
      return (api, (await api.getZones()).valueOrNull!.first);
    }

    Future<void> place(MockApiService api, Zone zone, List<(double, double)> spots) async {
      final sensors = {for (var i = 0; i < spots.length; i++) zone.sensorIds[i]: at(spots[i].$1, spots[i].$2)};
      expect((await api.saveGeoLayout(GeoLayoutEdit(sensors: sensors))).isSuccess, isTrue);
    }

    test('two or more positioned sensors give a map with its label, thresholds, counts and time', () async {
      final (api, zone) = await prepared();
      await place(api, zone, [(-50, 0), (50, 0), (0, 60)]);
      final h = (await api.getMoistureHeatmap(zone.id)).valueOrNull!;
      expect(h.available, isTrue);
      expect(h.messageAr, isNull);
      expect(h.labelAr, 'تقدير بين نقاط القياس وليس قياساً لكل نقطة');
      expect(h.sensorsUsed, 3);
      expect(h.excluded, isEmpty);
      expect(h.lastReadingSecondsAgo, 0);
      expect(h.freshnessSeconds, 120);
      expect(h.farDistanceM, 30);
      expect(h.thresholds!.moistureMin, 40);
      expect(h.thresholds!.wetAbove, 80); // target 70 + the map's wet margin 10
      expect(h.grid!.cellsTotal, lessThanOrEqualTo(10000));
    });

    test('one usable sensor gives no map and the Arabic reason; the others are counted with why', () async {
      final (api, zone) = await prepared();
      await place(api, zone, [(-50, 0)]);
      final h = (await api.getMoistureHeatmap(zone.id)).valueOrNull!;
      expect(h.available, isFalse);
      expect(h.grid, isNull);
      expect(h.messageAr, 'تحتاج حساسين على الأقل بمواقع حقيقية.');
      expect(h.sensorsUsed, 1);
      expect(h.excluded.map((e) => e.reason), everyElement('no_position'));
      expect(h.excluded, hasLength(2));
    });

    test('a position that left the boundary is excluded; a temperature sensor is simply not part of it', () async {
      final (api, zone) = await prepared(sensors: 4);
      await place(api, zone, [(-50, 0), (50, 0), (0, 60), (0, -60)]);
      final small = square(40, dx: -20, dy: -20);
      await api.saveBoundary(zone.id, points: small, landType: LandType.farmland, acceptedAreaM2: Geo.measure(small).areaM2);
      var h = (await api.getMoistureHeatmap(zone.id)).valueOrNull!;
      expect(h.excluded.map((e) => e.reason).toSet(), {'outside_boundary'});
      expect(h.available, isFalse);
      await api.saveBoundary(zone.id, points: square(200, dx: -100, dy: -100), landType: LandType.farmland, acceptedAreaM2: Geo.measure(square(200, dx: -100, dy: -100)).areaM2);
      await api.updateSensor(zone.sensorIds[3], kind: SensorKind.temperature);
      h = (await api.getMoistureHeatmap(zone.id)).valueOrNull!;
      expect(h.sensorsUsed, 3);
      expect(h.excluded, isEmpty);
    });

    test('while the device is offline every reading is stale and no map is made', () async {
      final (api, zone) = await prepared();
      await place(api, zone, [(-50, 0), (50, 0), (0, 60)]);
      await api.rebootHardware();
      final h = (await api.getMoistureHeatmap(zone.id)).valueOrNull!;
      expect(h.available, isFalse);
      expect(h.sensorsUsed, 0);
      expect(h.excluded.map((e) => e.reason).toSet(), {'stale'});
    });

    test('a zone without a boundary gets nothing, and the heat map changes no pump or decision', () async {
      final (api, zone) = await prepared();
      final other = (await api.createZone(name: 'بلا حدود', areaM2: 5, irrigationType: IrrigationType.drip)).valueOrNull!;
      expect((await api.getMoistureHeatmap(other.id)).errorOrNull?.code, 'zone_without_boundary');
      expect((await api.getMoistureHeatmap(99999)).isSuccess, isFalse);
      await place(api, zone, [(-50, 0), (50, 0), (0, 60)]);
      final before = (await api.getStatus()).valueOrNull!;
      await api.getMoistureHeatmap(zone.id);
      final after = (await api.getStatus()).valueOrNull!;
      expect(after.water.running, before.water.running);
      expect(after.water.maxRunSeconds, before.water.maxRunSeconds);
      expect(after.autoMode, before.autoMode);
      expect(after.aiDecision.code, before.aiDecision.code);
    });
  });

  group('on the real map', () {
    Future<CountingHeatMock> boot(WidgetTester tester, {int placed = 3}) async {
      tester.view.physicalSize = const Size(1080, 6000);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
        apiFactory: (settings, store) => _mock = CountingHeatMock(),
        tileProviderFactory: (health) => FakeTiles(health, Tiles.good),
      );
      final settings = SettingsProvider(locator);
      await settings.load();
      await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      final zone = (await _mock.getZones()).valueOrNull!.first;
      final ring = square(400, dx: -200, dy: -200);
      await _mock.saveBoundary(zone.id, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
      final ids = [...zone.sensorIds];
      while (ids.length < 3) {
        ids.add((await _mock.createSensor(deviceId: 'dev_default', name: 'حساس ${ids.length + 1}', kind: SensorKind.moisture)).valueOrNull!.id);
      }
      await _mock.updateZone(zone.id, sensorIds: ids);
      final plant = (await _mock.createPlant(const NewPlant(
        nameAr: 'نعناع', kc: 0.9, moistureMin: 40, moistureTarget: 70, nitrogen: 60, phosphorus: 30, potassium: 40,
      ))).valueOrNull!;
      await _mock.updateZone(zone.id, plantId: plant.id);
      // Three sensors in the same corner of a 400 m plot: the far corner is more than 30 m from all of them.
      final spots = [(-180.0, -180.0), (-150.0, -170.0), (-170.0, -140.0)];
      await _mock.saveGeoLayout(GeoLayoutEdit(sensors: {for (var i = 0; i < placed; i++) ids[i]: at(spots[i].$1, spots[i].$2)}));
      await tester.tap(find.text('الخريطة').last);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.pump(const Duration(seconds: 6));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      return _mock as CountingHeatMock;
    }

    Future<void> settle(WidgetTester tester, [int n = 6]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    testWidgets('the layer starts off; the switch shows the estimate text, the key, the counts and the time', (tester) async {
      await boot(tester);
      expect(find.byKey(const ValueKey('heat-switch')), findsOneWidget);
      expect(find.byKey(const ValueKey('heat-layer')), findsNothing);
      expect(find.byKey(const ValueKey('heat-label')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('heat-switch')));
      await settle(tester, 4);
      expect(find.byKey(const ValueKey('heat-label')), findsOneWidget);
      expect(find.text('تقدير بين نقاط القياس وليس قياساً لكل نقطة'), findsOneWidget);
      expect(find.byKey(const ValueKey('heat-legend')), findsOneWidget);
      expect(find.textContaining('جاف: أقل من 40%'), findsOneWidget);
      expect(find.textContaining('جيد: 40% إلى 80%'), findsOneWidget); // the same limits as the map colours
      expect(find.textContaining('رطب: أكثر من 80%'), findsOneWidget);
      expect(find.textContaining('بعيدة عن أي حساس'), findsOneWidget);
      final zone = (await _mock.getZones()).valueOrNull!.first;
      expect(find.text('الحساسات المستخدمة: 3'), findsOneWidget);
      expect(find.byKey(ValueKey('heat-last-${zone.id}')), findsOneWidget);
      expect(find.textContaining('قبل 0 ثانية'), findsOneWidget);
    });

    testWidgets('the layer is see-through, far cells are fainter, and the land outline gets out of its way', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('heat-switch')));
      await settle(tester, 4);
      final heat = tester.widget<PolygonLayer>(find.byKey(const ValueKey('heat-layer')));
      expect(heat.polygons, isNotEmpty);
      expect(heat.polygons.length, lessThan(10000)); // runs of cells, not one rectangle per cell
      final alphas = heat.polygons.map((p) => p.color!.a).toSet();
      expect(alphas.every((a) => a <= 0.6), isTrue); // the map underneath stays readable
      expect(alphas.any((a) => (a - HeatPalette.farAlpha).abs() < 0.01), isTrue); // "far from any sensor"
      expect(alphas.any((a) => (a - HeatPalette.alpha).abs() < 0.01), isTrue);
      final land = tester.widgetList<PolygonLayer>(find.byType(PolygonLayer)).firstWhere((l) => l.key == null);
      expect(land.polygons.first.color!.a, closeTo(0.05, 0.01));
    });

    testWidgets('with fewer than two positioned sensors there is no layer, only the Arabic reason and what was left out', (tester) async {
      await boot(tester, placed: 1);
      await tester.tap(find.byKey(const ValueKey('heat-switch')));
      await settle(tester, 4);
      final zone = (await _mock.getZones()).valueOrNull!.first;
      expect(find.byKey(ValueKey('heat-unavailable-${zone.id}')), findsOneWidget);
      expect(find.text('تحتاج حساسين على الأقل بمواقع حقيقية.'), findsOneWidget);
      expect(find.text('حساسات مستبعدة: 2'), findsOneWidget);
      expect(find.textContaining('ليس له موقع حقيقي'), findsWidgets);
      expect(tester.widget<PolygonLayer>(find.byKey(const ValueKey('heat-layer'))).polygons, isEmpty);
      expect(find.byKey(const ValueKey('heat-legend')), findsNothing);
    });

    testWidgets('it refreshes lightly while on, stops when switched off, and the switch removes the layer', (tester) async {
      final mock = await boot(tester);
      await tester.tap(find.byKey(const ValueKey('heat-switch')));
      await settle(tester, 4);
      final first = mock.calls;
      expect(first, greaterThanOrEqualTo(1));
      await tester.pump(const Duration(seconds: 11));
      await settle(tester, 2);
      expect(mock.calls, greaterThanOrEqualTo(first + 2)); // one request per zone per poll, every 5 s
      await tester.tap(find.byKey(const ValueKey('heat-switch')));
      await settle(tester, 2);
      final stopped = mock.calls;
      await tester.pump(const Duration(seconds: 12));
      expect(mock.calls, stopped); // nothing is requested while it is off
      expect(find.byKey(const ValueKey('heat-layer')), findsNothing);
      expect(find.byKey(const ValueKey('heat-label')), findsNothing);
    });
  });
}

class CountingHeatMock extends MockApiService {
  CountingHeatMock() : super(latency: Duration.zero);

  int calls = 0;

  @override
  Future<Result<MoistureHeatmap>> getMoistureHeatmap(int zoneId) {
    calls++;
    return super.getMoistureHeatmap(zoneId);
  }
}
