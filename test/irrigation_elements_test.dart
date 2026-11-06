import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/app/theme.dart';
import 'package:smart_irrigation/core/geo.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/boundary.dart';
import 'package:smart_irrigation/models/irrigation_elements.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/elements_provider.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

import 'boundary_test.dart' show FakeTiles, Tiles, baghdad, square;

late MockApiService _mock;

GeoPoint at(double x, double y) => Geo.planeAround(baghdad).toLatLon((x, y));

List<GeoPoint> xyRing(List<(double, double)> coords) => [for (final (x, y) in coords) at(x, y)];

/// A mock whose main zone has a boundary of [side] metres, a plant with a Kc, and drip irrigation (efficiency 0.9).
Future<(MockApiService, Zone)> prepared({double side = 10, bool plant = true}) async {
  final api = MockApiService(latency: Duration.zero);
  final zone = (await api.getZones()).valueOrNull!.first;
  final ring = square(side);
  await api.saveBoundary(zone.id, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
  if (plant) {
    final p = (await api.createPlant(const NewPlant(
      nameAr: 'اختبار', kc: 0.9, moistureMin: 40, moistureTarget: 70, nitrogen: 60, phosphorus: 30, potassium: 40,
    ))).valueOrNull!;
    await api.updateZone(zone.id, plantId: p.id, irrigationType: IrrigationType.drip);
  }
  return (api, (await api.getZones()).valueOrNull!.first);
}

ElementDraft sprinkler(double x, double y, {double radius = 10, double flow = 12}) =>
    ElementDraft(kind: ElementKind.sprinkler, center: at(x, y), radiusM: radius, flowLpm: flow);

ElementDraft drip(List<(double, double)> coords, {double spacing = 40, double emitter = 2, double? width}) => ElementDraft(
      kind: ElementKind.dripLine,
      points: [for (final (x, y) in coords) at(x, y)],
      spacingCm: spacing,
      emitterLph: emitter,
      wetWidthM: width,
    );

void main() {
  group('the numbers, against hand-checkable examples (same as the server tests)', () {
    final big = xyRing([(-100, -100), (100, -100), (100, 100), (-100, 100)]);

    test('a full circle inside a big square is π r²', () {
      expect(Geo.circlePolygonAreaM2(big, at(0, 0), 10), closeTo(math.pi * 100, 1e-6));
      expect(Geo.circlePolygonAreaM2(big, at(30, -40), 50), closeTo(math.pi * 2500, 1e-5));
    });

    test('a circle cut by the boundary is clipped exactly: half on an edge, a quarter in a corner', () {
      expect(Geo.circlePolygonAreaM2(big, at(100, 0), 10), closeTo(math.pi * 50, 1e-6));
      expect(Geo.circlePolygonAreaM2(big, at(100, 100), 10), closeTo(math.pi * 25, 1e-6));
      expect(Geo.circlePolygonAreaM2(big, at(95, 0), 10), lessThan(math.pi * 100));
    });

    test('a circle bigger than the land covers exactly the land, and clipping works on a concave L', () {
      final small = xyRing([(0, 0), (10, 0), (10, 10), (0, 10)]);
      expect(Geo.circlePolygonAreaM2(small, at(5, 5), 50), closeTo(100, 1e-3));
      final ell = xyRing([(0, 0), (200, 0), (200, 100), (100, 100), (100, 200), (0, 200)]);
      expect(Geo.circlePolygonAreaM2(ell, at(100, 100), 10), closeTo(0.75 * math.pi * 100, 1e-6));
    });

    test('the sampling grid: a 20 m circle in 100 m is 12.57 %, a wide one leaves no gap, never above 10 000 cells', () {
      final land = xyRing([(0, 0), (100, 0), (100, 100), (0, 100)]);
      final grid = Geo.coverageGrid(land, [(at(50, 50), 20)], const []);
      expect(grid.percent, closeTo(100 * math.pi * 400 / 10000, 0.6));
      expect(grid.gaps, isNotEmpty);
      final tiny = xyRing([(0, 0), (60, 0), (60, 60), (0, 60)]);
      final full = Geo.coverageGrid(tiny, [(at(30, 30), 50)], const []);
      expect(full.percent, 100.0);
      expect(full.gaps, isEmpty);
      for (final coords in [
        [(0.0, 0.0), (1000.0, 0.0), (1000.0, 1000.0), (0.0, 1000.0)],
        [(0.0, 0.0), (900.0, 0.0), (900.0, 2.0), (0.0, 2.0)],
        [(0.0, 0.0), (3.0, 0.0), (3.0, 3.0), (0.0, 3.0)],
      ]) {
        expect(Geo.coverageGrid(xyRing(coords), [(at(1, 1), 1)], const []).cellsTotal, lessThanOrEqualTo(10000));
      }
    });

    test('a drip strip marks the cells it passes through and a line must stay on a concave land', () {
      final land = xyRing([(0, 0), (100, 0), (100, 100), (0, 100)]);
      final strip = Geo.coverageGrid(land, const [], [([at(0, 50), at(100, 50)], 0.2)]);
      expect(strip.percent, inInclusiveRange(0.5, 2.5));
      final ell = xyRing([(0, 0), (200, 0), (200, 100), (100, 100), (100, 200), (0, 200)]);
      expect(Geo.polylineInside(ell, [at(10, 10), at(190, 50)]), isTrue);
      expect(Geo.polylineInside(ell, [at(150, 50), at(50, 150)]), isFalse);
    });
  });

  group('mock API', () {
    test('a sprinkler gets its clipped coverage and its rate; a drip line its emitters, flow and rate', () async {
      final (api, zone) = await prepared(side: 300);
      final s = (await api.createElement(zone.id, sprinkler(150, 150))).valueOrNull!;
      expect(s.number, 1);
      expect(s.coverageAreaM2, closeTo(math.pi * 100, 0.01));
      expect(s.rateMmPerH, closeTo(12 * 60 / (math.pi * 100), 0.01)); // 2.29 mm/h
      final edge = (await api.createElement(zone.id, sprinkler(0, 150))).valueOrNull!;
      expect(edge.coverageAreaM2, closeTo(math.pi * 50, 0.05));
      final d = (await api.createElement(zone.id, drip([(10, 50), (30, 50)]))).valueOrNull!;
      expect(d.lengthM, closeTo(20, 0.01));
      expect(d.emitters, 51);
      expect(d.lineFlowLph, closeTo(102, 0.01));
      expect(d.flowLpm, closeTo(1.7, 0.001));
      expect(d.wetWidthM, 0.4);
      expect(d.wettedAreaM2, closeTo(8, 0.01));
      expect(d.rateMmPerH, closeTo(12.75, 0.01));
      final odd = (await api.createElement(zone.id, drip([(10, 80), (30, 80)], spacing: 33, emitter: 1.5, width: 1))).valueOrNull!;
      expect(odd.emitters, 61);
    });

    test('numbering, editing, deleting', () async {
      final (api, zone) = await prepared(side: 300);
      final a = (await api.createElement(zone.id, sprinkler(100, 100))).valueOrNull!;
      final b = (await api.createElement(zone.id, sprinkler(200, 200, radius: 5, flow: 6))).valueOrNull!;
      final line = (await api.createElement(zone.id, drip([(10, 50), (30, 50)]))).valueOrNull!;
      expect([a.number, b.number, line.number], [1, 2, 1]);
      final changed = (await api.updateElement(a.id, const ElementDraft(kind: ElementKind.sprinkler, radiusM: 20, flowLpm: 30))).valueOrNull!;
      expect(changed.coverageAreaM2, closeTo(math.pi * 400, 0.05));
      expect((await api.updateElement(line.id, const ElementDraft(kind: ElementKind.dripLine, spacingCm: 100))).valueOrNull!.emitters, 21);
      expect((await api.deleteElement(a.id)).isSuccess, isTrue);
      final plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect(plan.elements.where((e) => e.isSprinkler).single.number, 1); // renumbered
      expect((await api.deleteElement(a.id)).errorOrNull?.code, 'element_not_found');
      expect((await api.updateElement(99999, sprinkler(1, 1))).errorOrNull?.code, 'element_not_found');
    });

    test('every range edge is accepted and just past it is refused, with an Arabic message', () async {
      final (api, zone) = await prepared(side: 300);
      for (final (radius, flow) in [(0.5, 0.1), (50.0, 200.0)]) {
        expect((await api.createElement(zone.id, sprinkler(150, 150, radius: radius, flow: flow))).isSuccess, isTrue);
      }
      for (final (spacing, emitter, width) in [(5.0, 0.1, 0.1), (200.0, 20.0, 3.0)]) {
        expect((await api.createElement(zone.id, drip([(10, 50), (30, 50)], spacing: spacing, emitter: emitter, width: width))).isSuccess, isTrue);
      }
      for (final bad in [
        sprinkler(150, 150, radius: 0.49),
        sprinkler(150, 150, radius: 50.01),
        sprinkler(150, 150, flow: 0.09),
        sprinkler(150, 150, flow: 200.01),
        sprinkler(150, 150, radius: double.nan),
        sprinkler(150, 150, flow: double.infinity),
        drip([(10, 50), (30, 50)], spacing: 4.9),
        drip([(10, 50), (30, 50)], spacing: 200.1),
        drip([(10, 50), (30, 50)], emitter: 0.09),
        drip([(10, 50), (30, 50)], emitter: 20.1),
        drip([(10, 50), (30, 50)], width: 0.09),
        drip([(10, 50), (30, 50)], width: 3.01),
        drip([(10, 50), (30, 50)], spacing: double.nan),
      ]) {
        final error = (await api.createElement(zone.id, bad)).errorOrNull;
        expect(error?.code, 'value_out_of_range');
        expect(error!.message, matches(RegExp('[؀-ۿ]')));
      }
    });

    test('everything must be inside the land; a zone without a boundary has no elements; the per-zone limits hold', () async {
      final (api, zone) = await prepared(side: 300);
      expect((await api.createElement(zone.id, sprinkler(900, 900))).errorOrNull?.code, 'element_outside_boundary');
      expect((await api.createElement(zone.id, drip([(10, 10), (500, 10)]))).errorOrNull?.code, 'element_outside_boundary');
      expect((await api.createElement(zone.id, drip([(10, 10)]))).errorOrNull?.code, 'invalid_element');
      expect((await api.createElement(zone.id, drip([for (var i = 0; i < 51; i++) (10 + i * 5.0, 10 + (i % 2) * 5.0)]))).errorOrNull?.code,
          'invalid_element');
      expect((await api.createElement(zone.id, drip([(10, 20), (10, 20)]))).errorOrNull?.code, 'invalid_element');
      for (var i = 0; i < ElementLimits.maxSprinklers; i++) {
        expect((await api.createElement(zone.id, sprinkler(10 + i * 8, 150, radius: 2, flow: 1))).isSuccess, isTrue);
      }
      expect((await api.createElement(zone.id, sprinkler(150, 100))).errorOrNull?.code, 'too_many_elements');
      for (var i = 0; i < ElementLimits.maxDripLines; i++) {
        expect((await api.createElement(zone.id, drip([(10, 10 + i * 5.0), (30, 10 + i * 5.0)]))).isSuccess, isTrue);
      }
      expect((await api.createElement(zone.id, drip([(10, 280), (30, 280)]))).errorOrNull?.code, 'too_many_elements');
      final other = (await api.createZone(name: 'بلا حدود', areaM2: 5, irrigationType: IrrigationType.drip)).valueOrNull!;
      expect((await api.createElement(other.id, sprinkler(1, 1))).errorOrNull?.code, 'zone_without_boundary');
    });

    test('deleting a zone deletes its elements', () async {
      final (api, zone) = await prepared(side: 300);
      await api.createElement(zone.id, sprinkler(150, 150));
      await api.deleteZone(zone.id);
      expect((await api.getIrrigationPlans()).valueOrNull, isEmpty);
    });

    test('estimated time = daily need ÷ total flow, labelled as an estimate from what the user entered', () async {
      final (api, zone) = await prepared(); // 10 m square: 100 m² × ET0 6 × Kc 0.9 ÷ 0.9 = 600 L/day
      await api.createElement(zone.id, sprinkler(5, 5, radius: 3, flow: 30));
      await api.createElement(zone.id, drip([(1, 2), (9, 2)], spacing: 20, emitter: 3)); // 8 m, 41 emitters
      final plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect(plan.dailyLiters, 600);
      final lineLpm = 41 * 3 / 60;
      expect(plan.totalFlowLpm, closeTo(30 + lineLpm, 0.001));
      expect(plan.estimatedMinutes, closeTo((600 / (30 + lineLpm) * 10).round() / 10, 0.001));
      expect(plan.labelAr, 'تقدير من مواصفات أدخلها المستخدم');
      expect([plan.sprinklerCount, plan.dripLineCount], [1, 1]);
    });

    test('at the pump limit it is one session; beyond it says more than one, with the number, and no limit moves', () async {
      final (api, zone) = await prepared();
      final before = (await api.getStatus()).valueOrNull!.water;
      final s = (await api.createElement(zone.id, sprinkler(5, 5, radius: 3, flow: 60))).valueOrNull!; // 600 / 60 = 10 min
      var plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect(plan.estimatedMinutes, 10.0);
      expect(plan.maxRunMinutes, 10.0);
      expect([plan.needsMultipleSessions, plan.sessions, plan.sessionNoteAr], [false, 1, null]);
      await api.updateElement(s.id, const ElementDraft(kind: ElementKind.sprinkler, flowLpm: 24)); // 25 minutes
      plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect(plan.estimatedMinutes, 25.0);
      expect([plan.needsMultipleSessions, plan.sessions], [true, 3]);
      expect(plan.sessionNoteAr, contains('يحتاج أكثر من جلسة'));
      expect(plan.sessionNoteAr, contains('لم يُعدَّل أي حد'));
      final after = (await api.getStatus()).valueOrNull!.water;
      expect(after.maxRunSeconds, before.maxRunSeconds);
      expect(after.cooldownSeconds, before.cooldownSeconds);
      expect(after.running, before.running);
    });

    test('a pump flow that differs from the elements is only explained', () async {
      final (api, zone) = await prepared();
      await api.createElement(zone.id, sprinkler(5, 5, radius: 3, flow: 12)); // the mock pump delivers 12 L/min
      var plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect(plan.pumpFlowLpm, 12);
      expect(plan.pumpFlowNoteAr, isNull);
      await api.createElement(zone.id, sprinkler(2, 2, radius: 1, flow: 30));
      plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect(plan.pumpFlowNoteAr, allOf(contains('يختلف'), contains('لم يُعدَّل')));
      expect((await api.getStatus()).valueOrNull!.water.flowLitersPerMinute, 12);
    });

    test('coverage, no time when something is missing, and an element left outside a smaller boundary', () async {
      final (api, zone) = await prepared(side: 100);
      final keep = (await api.createElement(zone.id, sprinkler(20, 20, radius: 5, flow: 5))).valueOrNull!;
      final gone = (await api.createElement(zone.id, sprinkler(90, 90, radius: 5, flow: 7))).valueOrNull!;
      var plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect(plan.coverage!.percent, closeTo(100 * 2 * math.pi * 25 / 10000, 0.6));
      expect(plan.coverage!.gaps, isNotEmpty);
      final small = square(50);
      await api.saveBoundary(zone.id, points: small, landType: LandType.farmland, acceptedAreaM2: Geo.measure(small).areaM2);
      plan = (await api.getIrrigationPlan(zone.id)).valueOrNull!;
      expect({for (final e in plan.elements) e.id: e.outsideBoundary}, {keep.id: false, gone.id: true});
      expect(plan.sprinklerCount, 1);
      expect(plan.totalFlowLpm, 5);
      expect(plan.warnings.any((w) => w.contains('خارج حدود الأرض')), isTrue);
      final (noPlantApi, noPlantZone) = await prepared(plant: false);
      await noPlantApi.createElement(noPlantZone.id, sprinkler(5, 5, radius: 3));
      final empty = (await noPlantApi.getIrrigationPlan(noPlantZone.id)).valueOrNull!;
      expect(empty.dailyLiters, isNull);
      expect(empty.estimatedMinutes, isNull);
      expect(empty.warnings, isNotEmpty);
    });

    test('adding elements changes no pump state and no pump limit', () async {
      final (api, zone) = await prepared();
      final before = (await api.getStatus()).valueOrNull!;
      await api.createElement(zone.id, sprinkler(5, 5, radius: 3, flow: 200));
      await api.createElement(zone.id, drip([(1, 1), (9, 1)]));
      await api.getIrrigationPlan(zone.id);
      final after = (await api.getStatus()).valueOrNull!;
      expect(after.water.running, before.water.running);
      expect(after.water.maxRunSeconds, before.water.maxRunSeconds);
      expect(after.water.cooldownSeconds, before.water.cooldownSeconds);
      expect(after.water.dailyCapLiters, before.water.dailyCapLiters);
      expect(after.autoMode, before.autoMode);
      expect(after.aiDecision.code, before.aiDecision.code);
    });
  });

  group('on the real map', () {
    Future<void> boot(WidgetTester tester, {double side = 200}) async {
      tester.view.physicalSize = const Size(1080, 6000);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
        apiFactory: (settings, store) => _mock = MockApiService(latency: Duration.zero),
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
      final ring = square(side, dx: -side / 2, dy: -side / 2);
      await _mock.saveBoundary(zone.id, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
      final plant = (await _mock.createPlant(const NewPlant(
        nameAr: 'اختبار', kc: 0.9, moistureMin: 40, moistureTarget: 70, nitrogen: 60, phosphorus: 30, potassium: 40,
      ))).valueOrNull!;
      await _mock.updateZone(zone.id, plantId: plant.id, irrigationType: IrrigationType.drip);
      await tester.tap(find.text('الخريطة').last);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.pump(const Duration(seconds: 6));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> settle(WidgetTester tester, [int n = 6]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> tapMap(WidgetTester tester, Offset fromCenter) async {
      await tester.tapAt(tester.getCenter(find.byKey(const ValueKey('real-map'))) + fromCenter);
      await tester.pump(const Duration(milliseconds: 400));
    }

    Future<void> openElements(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('elements-edit')));
      await settle(tester, 4);
    }

    testWidgets('the entry button is clearly labelled and opens the panel with its fixed instructions', (tester) async {
      await boot(tester);
      final button = find.byKey(const ValueKey('elements-edit'));
      expect(find.descendant(of: button, matching: find.text('عناصر الري: المرشّات وخطوط التقطير')), findsOneWidget);
      await openElements(tester);
      expect(find.byKey(const ValueKey('el-panel')), findsOneWidget);
      expect(find.textContaining('للعرض والتقدير فقط'), findsOneWidget);
      expect(find.byKey(const ValueKey('elements-edit')), findsNothing); // one kind of edit at a time
    });

    testWidgets('a sprinkler: tap its centre, enter radius and flow, see the true circle, the numbers and the label', (tester) async {
      await boot(tester);
      await openElements(tester);
      await tester.tap(find.byKey(const ValueKey('el-add-sprinkler')));
      await tester.pump();
      await tapMap(tester, Offset.zero);
      expect(find.byKey(const ValueKey('el-radius')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('el-radius')), '51');
      await tester.pump();
      expect(find.byKey(const ValueKey('el-problem')), findsOneWidget); // out of range: explained, and cannot be saved
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('el-sheet-ok'))).onPressed, isNull);
      await tester.enterText(find.byKey(const ValueKey('el-radius')), '10');
      await tester.enterText(find.byKey(const ValueKey('el-flow')), '12');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('el-sheet-ok')));
      await settle(tester, 3);
      // step 4, the preview: the figures before anything is saved; "back" returns to the measurements
      expect(find.byKey(const ValueKey('el-preview')), findsOneWidget);
      expect(find.textContaining('نصف قطر التغطية: 10 م'), findsOneWidget);
      expect((await _mock.getIrrigationPlans()).valueOrNull!.single.elements, isEmpty);
      await tester.tap(find.byKey(const ValueKey('el-preview-back')));
      await settle(tester, 3);
      expect(find.byKey(const ValueKey('el-radius')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('el-sheet-ok')));
      await settle(tester, 3);
      await tester.tap(find.byKey(const ValueKey('el-preview-save')));
      await settle(tester);
      final circles = tester.widget<CircleLayer>(find.byType(CircleLayer)).circles;
      expect(circles, hasLength(1));
      expect(circles.single.radius, 10);
      expect(circles.single.useRadiusInMeter, isTrue); // the real radius on the ground, not pixels
      expect(find.text('تقدير من مواصفات أدخلها المستخدم'), findsOneWidget);
      expect(find.byKey(const ValueKey('plan-coverage')), findsOneWidget);
      expect(find.byKey(const ValueKey('el-mark-1')), findsOneWidget);
      final plan = (await _mock.getIrrigationPlans()).valueOrNull!.single;
      expect(plan.elements.single.coverageAreaM2, closeTo(math.pi * 100, 0.01));
    });

    testWidgets('a tap outside the land is refused with the reason and nothing is asked or added', (tester) async {
      await boot(tester);
      await openElements(tester);
      await tester.tap(find.byKey(const ValueKey('el-add-sprinkler')));
      await tester.pump();
      final rect = tester.getRect(find.byKey(const ValueKey('real-map')));
      await tester.tapAt(Offset(rect.left + 4, rect.top + 4));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.textContaining('خارج حدود الأرض'), findsWidgets);
      expect(find.byKey(const ValueKey('el-radius')), findsNothing);
      expect((await _mock.getIrrigationPlans()).valueOrNull!.single.elements, isEmpty);
    });

    testWidgets('a drip line: taps add points, finish asks for the values, the line and its numbers appear, it can be deleted', (tester) async {
      await boot(tester);
      await openElements(tester);
      await tester.tap(find.byKey(const ValueKey('el-add-drip')));
      await tester.pump();
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('el-draft-finish'))).onPressed, isNull); // needs 2 points
      await tapMap(tester, const Offset(-60, -60));
      await tapMap(tester, const Offset(60, -60));
      await tapMap(tester, const Offset(0, 60));
      expect(find.textContaining('نقاط الخط: 3'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('el-draft-undo')));
      await tester.pump();
      expect(find.textContaining('نقاط الخط: 2'), findsOneWidget);
      await tapMap(tester, const Offset(0, 60));
      await tester.tap(find.byKey(const ValueKey('el-draft-finish')));
      await settle(tester, 3);
      await tester.enterText(find.byKey(const ValueKey('el-spacing')), '40');
      await tester.enterText(find.byKey(const ValueKey('el-emitter')), '2');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('el-sheet-ok')));
      await settle(tester, 3);
      expect(find.textContaining('عدد النقاطات'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('el-preview-save')));
      await settle(tester);
      final lines = tester.widget<PolylineLayer>(find.byType(PolylineLayer)).polylines;
      expect(lines.single.points, hasLength(3));
      final element = (await _mock.getIrrigationPlans()).valueOrNull!.single.elements.single;
      expect(element.title, 'خط تقطير 1');
      expect(element.wetWidthM, 0.4);
      await tester.tap(find.byKey(ValueKey('el-delete-${element.id}')));
      await settle(tester, 3);
      await tester.tap(find.text('حذف').last);
      await settle(tester);
      expect((await _mock.getIrrigationPlans()).valueOrNull!.single.elements, isEmpty);
    });

    testWidgets('the list shows numbers and details, and editing the values recomputes them', (tester) async {
      await boot(tester);
      final zone = (await _mock.getZones()).valueOrNull!.first;
      final s = (await _mock.createElement(zone.id, sprinkler(0, 0, radius: 10, flow: 12))).valueOrNull!;
      await openElements(tester);
      await tester.pump(const Duration(seconds: 1));
      await _provider(tester).load();
      await settle(tester, 3);
      expect(find.byKey(ValueKey('el-item-${s.id}')), findsOneWidget);
      expect(find.text('مرشّة 1'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('el-edit-${s.id}')));
      await settle(tester, 3);
      await tester.enterText(find.byKey(const ValueKey('el-radius')), '20');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('el-sheet-ok')));
      await settle(tester);
      final updated = (await _mock.getIrrigationPlans()).valueOrNull!.single.elements.single;
      expect(updated.radiusM, 20);
      expect(updated.coverageAreaM2, closeTo(math.pi * 400, 0.05));
    });

    testWidgets('a long irrigation time says it needs more than one session, and the gaps show in their own colour', (tester) async {
      await boot(tester);
      final zone = (await _mock.getZones()).valueOrNull!.first;
      await _mock.createElement(zone.id, sprinkler(0, 0, radius: 20, flow: 200)); // 40 000 m² need 24 000 L a day
      await openElements(tester);
      await tester.pump(const Duration(seconds: 1));
      await _provider(tester).load();
      await settle(tester, 3);
      await tester.tap(find.byKey(const ValueKey('el-done')));
      await settle(tester, 3);
      expect(find.byKey(const ValueKey('plan-sessions-note')), findsOneWidget);
      expect(find.textContaining('يحتاج أكثر من جلسة'), findsOneWidget);
      final layers = tester.widgetList<PolygonLayer>(find.byType(PolygonLayer)).toList();
      expect(layers, hasLength(2)); // the land, and the gaps on top of it
      expect(layers.last.polygons.first.color, AppColors.gap.withValues(alpha: 0.38));
      expect(find.byKey(const ValueKey('gap-legend')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('show-gaps')));
      await settle(tester, 3);
      expect(find.byType(PolygonLayer), findsOneWidget); // switched off
      final status = (await _mock.getStatus()).valueOrNull!.water;
      expect(status.maxRunSeconds, 600); // the limit is exactly what it was
    });

    testWidgets('a selected element can be dragged; dragging it out of the land is refused and it stays', (tester) async {
      await boot(tester);
      final zone = (await _mock.getZones()).valueOrNull!.first;
      final s = (await _mock.createElement(zone.id, sprinkler(0, 0, radius: 10, flow: 12))).valueOrNull!;
      await openElements(tester);
      await tester.pump(const Duration(seconds: 1));
      await _provider(tester).load();
      await settle(tester, 3);
      await tester.tap(find.byKey(ValueKey('el-item-${s.id}')));
      await settle(tester, 2);
      final handle = find.byKey(ValueKey('el-handle-${s.id}-center'));
      expect(handle, findsOneWidget);
      Future<void> drag(Offset total) async {
        final g = await tester.startGesture(tester.getCenter(handle));
        for (var i = 0; i < 5; i++) {
          await g.moveBy(total / 5);
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await settle(tester, 3);
      }

      final before = (await _mock.getIrrigationPlans()).valueOrNull!.single.elements.single.center!;
      await drag(const Offset(30, 20));
      final moved = (await _mock.getIrrigationPlans()).valueOrNull!.single.elements.single.center!;
      expect(moved, isNot(before));
      await drag(const Offset(0, 900));
      expect(find.textContaining('خارج حدود الأرض'), findsWidgets);
      expect((await _mock.getIrrigationPlans()).valueOrNull!.single.elements.single.center, moved);
    });
  });
}

ElementsProvider _provider(WidgetTester tester) =>
    Provider.of<ElementsProvider>(tester.element(find.byType(Scaffold).first), listen: false);
