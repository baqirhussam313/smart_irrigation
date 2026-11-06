import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/core/aerial.dart';
import 'package:smart_irrigation/core/geo.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/boundary.dart';
import 'package:smart_irrigation/models/field_map.dart';
import 'package:smart_irrigation/models/irrigation_elements.dart';
import 'package:smart_irrigation/widgets/field_map_view.dart' show FieldMapPainter;
import 'package:smart_irrigation/providers/map_provider.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/aerial_store.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/map_background_store.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';
import 'package:smart_irrigation/widgets/osm_tile_provider.dart' show TileHealth;

import 'boundary_test.dart' show FakeTiles, Tiles, baghdad, square;

late MockApiService _mock;
TileHealth? _lastHealth; // the real map's tile counter, so a test can make tiles fail on purpose

ServiceLocator _locator({Tiles tiles = Tiles.good}) => ServiceLocator(
      settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
      notifications: NoopNotificationService(),
      deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
      apiFactory: (settings, store) => _mock = MockApiService(latency: Duration.zero),
      tileProviderFactory: (health) {
        _lastHealth = health;
        return FakeTiles(health, tiles);
      },
    );

Future<void> _settle(WidgetTester tester, [int times = 10]) async {
  for (var i = 0; i < times; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<ServiceLocator> _boot(WidgetTester tester, {Tiles tiles = Tiles.good}) async {
  tester.view.physicalSize = const Size(1080, 4800);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = _locator(tiles: tiles);
  final settings = SettingsProvider(locator);
  await settings.load();
  await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
  await tester.pump();
  await _settle(tester);
  return locator;
}

Future<void> _openMap(WidgetTester tester) async {
  await tester.tap(find.text('الخريطة').last);
  await _settle(tester);
  await tester.pump(const Duration(seconds: 6));
  await _settle(tester, 4);
}

/// Gives the main zone a 200 m boundary, so the real map has something to draw.
Future<void> _drawMainZone() async {
  final ring = square(200, dx: -100, dy: -100);
  final zone = (await _mock.getZones()).valueOrNull!.first;
  final result = await _mock.saveBoundary(zone.id,
      points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
  expect(result.isSuccess, isTrue);
}

Future<MapZoneItem> _mainZone() async => (await _mock.getFieldMap()).valueOrNull!.zones.first;

MapProvider _provider(WidgetTester tester) =>
    Provider.of<MapProvider>(tester.element(find.byType(Scaffold).first), listen: false);

Future<Uint8List> _png(int w, int h) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), ui.Paint()..color = const Color(0xFF3366CC));
  final image = await recorder.endRecording().toImage(w, h);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  image.dispose();
  return bytes;
}

Future<void> _dragBy(WidgetTester tester, Finder target, Offset total, {int steps = 6}) async {
  final gesture = await tester.startGesture(tester.getCenter(target));
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(total / steps.toDouble());
    await tester.pump(const Duration(milliseconds: 16));
  }
  await gesture.up();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  group('aerial photo placement (corners, rotation, mirroring)', () {
    final centre = baghdad;

    test('size and rotation come back exactly as they were set', () {
      for (final rotation in [0.0, 30.0, 90.0, -45.0, 170.0]) {
        final p = AerialPlacement.fromCenter(center: centre, widthM: 120, heightM: 80, rotationDeg: rotation);
        expect(p.widthM, closeTo(120, 1e-3), reason: '$rotation');
        expect(p.heightM, closeTo(80, 1e-3), reason: '$rotation');
        final back = p.rotationDeg;
        expect(((back - rotation + 540) % 360) - 180, closeTo(0, 1e-6), reason: '$rotation');
        expect(p.center.latitude, closeTo(centre.latitude, 1e-9));
        expect(p.center.longitude, closeTo(centre.longitude, 1e-9));
        expect(p.isMirrored, isFalse);
        p.validate();
      }
    });

    test('unrotated: the top of the photo faces north and its right side faces east', () {
      final p = AerialPlacement.fromCenter(center: centre, widthM: 100, heightM: 60);
      expect(p.topLeft.latitude, greaterThan(p.bottomLeft.latitude));
      expect(p.topLeft.longitude, closeTo(p.bottomLeft.longitude, 1e-9));
      expect(p.bottomRight.longitude, greaterThan(p.bottomLeft.longitude));
      expect(p.bottomRight.latitude, closeTo(p.bottomLeft.latitude, 1e-9));
    });

    test('turned 90° clockwise: the top of the photo faces east and its right side faces south', () {
      final p = AerialPlacement.fromCenter(center: centre, widthM: 100, heightM: 60, rotationDeg: 90);
      expect(p.topLeft.longitude, greaterThan(p.bottomLeft.longitude)); // the top points east
      expect(p.bottomRight.latitude, lessThan(p.bottomLeft.latitude)); // the right side points south
    });

    test('the four corners form a parallelogram around the centre and the ground size is kept', () {
      final p = AerialPlacement.fromCenter(center: centre, widthM: 90, heightM: 50, rotationDeg: 33);
      final plane = Geo.planeAround(p.center);
      final tl = plane.toXy(p.topLeft), tr = plane.toXy(p.topRight), br = plane.toXy(p.bottomRight), bl = plane.toXy(p.bottomLeft);
      expect(tl.$1 + br.$1, closeTo(0, 1e-3)); // opposite corners mirror through the centre
      expect(tl.$2 + br.$2, closeTo(0, 1e-3));
      expect(tr.$1 + bl.$1, closeTo(0, 1e-3));
      expect(tr.$2 + bl.$2, closeTo(0, 1e-3));
      double dist((double, double) a, (double, double) b) => math.sqrt(math.pow(a.$1 - b.$1, 2) + math.pow(a.$2 - b.$2, 2));
      expect(dist(tl, tr), closeTo(90, 1e-2));
      expect(dist(tl, bl), closeTo(50, 1e-2));
      expect(dist(bl, br), closeTo(90, 1e-2));
    });

    test('rotating keeps the centre and the size', () {
      final p = AerialPlacement.fromCenter(center: centre, widthM: 100, heightM: 60);
      final turned = p.rotatedBy(37);
      expect(turned.rotationDeg, closeTo(37, 1e-6));
      expect(turned.widthM, closeTo(100, 1e-3));
      expect(turned.heightM, closeTo(60, 1e-3));
      expect(turned.center.latitude, closeTo(p.center.latitude, 1e-9));
    });

    test('dragging a corner moves the opposite one through the centre and leaves the other two alone', () {
      final p = AerialPlacement.fromCenter(center: centre, widthM: 100, heightM: 60, rotationDeg: 10);
      final target = Geo.planeAround(p.center).toLatLon((70, 40));
      final q = p.withCorner(0, target);
      expect(q.topLeft.latitude, closeTo(target.latitude, 1e-9));
      expect(q.center.latitude, closeTo(p.center.latitude, 1e-9));
      expect(q.center.longitude, closeTo(p.center.longitude, 1e-9));
      expect(q.bottomLeft.latitude, closeTo(p.bottomLeft.latitude, 1e-9)); // untouched
      expect(q.topRight.latitude, closeTo(p.topRight.latitude, 1e-9)); // untouched
      final opposite = Geo.planeAround(p.center).toXy(q.bottomRight);
      expect(opposite.$1, closeTo(-70, 1e-3));
      expect(opposite.$2, closeTo(-40, 1e-3));
    });

    test('a corner dragged past the centre mirrors the photo and is refused with an Arabic reason', () {
      final p = AerialPlacement.fromCenter(center: centre, widthM: 100, heightM: 60);
      final across = p.withCorner(0, Geo.planeAround(p.center).toLatLon((60, -40)));
      expect(across.isMirrored, isTrue);
      expect(() => across.validate(), throwsA(isA<GeoError>().having((e) => e.code, 'code', 'aerial_mirrored')));
    });

    test('absurd sizes and out-of-range corners are refused', () {
      expect(() => AerialPlacement.fromCenter(center: centre, widthM: 0.5, heightM: 5).validate(),
          throwsA(isA<GeoError>().having((e) => e.code, 'code', 'aerial_too_small')));
      expect(() => AerialPlacement.fromCenter(center: centre, widthM: 6000, heightM: 100).validate(),
          throwsA(isA<GeoError>().having((e) => e.code, 'code', 'aerial_too_large')));
      expect(() => AerialPlacement.fromCenter(center: const GeoPoint(89.99999, 0), widthM: 4000, heightM: 4000).validate(),
          throwsA(isA<GeoError>()));
    });

    test('it survives being saved as JSON, and a damaged record is ignored', () {
      final p = AerialPlacement.fromCenter(center: centre, widthM: 100, heightM: 60, rotationDeg: 21);
      final back = AerialPlacement.fromJson(p.toJson())!;
      expect(back.topLeft, p.topLeft);
      expect(back.bottomRight, p.bottomRight);
      expect(AerialPlacement.fromJson({'top_left': [1, 2]}), isNull);
      expect(AerialPlacement.fromJson('nope'), isNull);
      final mirrored = AerialPlacement(topLeft: p.bottomLeft, bottomLeft: p.topLeft, bottomRight: p.topRight);
      expect(AerialPlacement.fromJson(mirrored.toJson()), isNull);
    });
  });

  group('aerial store (stays on this device)', () {
    final image = AerialImage(
      bytes: [1, 2, 3, 4],
      placement: AerialPlacement.fromCenter(center: baghdad, widthM: 100, heightM: 60, rotationDeg: 15),
      opacity: 0.5,
    );

    test('memory: save, load, clear', () async {
      final store = MemoryAerialStore();
      expect(store.persistent, isFalse);
      expect(await store.load(), isNull);
      await store.save(image);
      expect((await store.load())!.bytes, [1, 2, 3, 4]);
      await store.clear();
      expect(await store.load(), isNull);
    });

    test('files: the photo and its four corners come back, a damaged record does not crash', () async {
      final dir = await Directory.systemTemp.createTemp('aerial_test');
      addTearDown(() => dir.delete(recursive: true));
      final store = FileAerialStore(directory: () async => dir);
      expect(store.persistent, isTrue);
      await store.save(image);
      final loaded = (await store.load())!;
      expect(loaded.bytes, [1, 2, 3, 4]);
      expect(loaded.opacity, 0.5);
      expect(loaded.placement.topLeft, image.placement.topLeft);
      expect(loaded.placement.bottomRight, image.placement.bottomRight);
      await File('${dir.path}/field_aerial_placement.json').writeAsString('{"placement": 5}');
      expect(await store.load(), isNull);
      await store.clear();
      expect(await File('${dir.path}/field_aerial_image.img').exists(), isFalse);
    });
  });

  group('mock API: real positions', () {
    late MockApiService api;

    setUp(() => api = MockApiService(latency: Duration.zero));

    test('a zone without a boundary cannot hold real positions; inside works; outside is refused; all or nothing', () async {
      final map0 = (await api.getFieldMap()).valueOrNull!.zones.first;
      final sensor = map0.sensors.first.id, pump = map0.pumps.first.id;
      final none = await api.saveGeoLayout(GeoLayoutEdit(sensors: {sensor: baghdad}));
      expect(none.errorOrNull?.code, 'zone_without_boundary');
      final ring = square(200, dx: -100, dy: -100);
      await api.saveBoundary(map0.zoneId, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
      final inside = Geo.planeAround(baghdad).toLatLon((10, 10));
      final outside = Geo.planeAround(baghdad).toLatLon((900, 900));
      final mixed = await api.saveGeoLayout(GeoLayoutEdit(sensors: {sensor: inside}, pumps: {pump: outside}));
      expect(mixed.errorOrNull?.code, 'position_outside_boundary');
      expect((await api.getFieldMap()).valueOrNull!.zones.first.sensors.first.geo, isNull); // nothing was written
      expect((await api.saveGeoLayout(GeoLayoutEdit(sensors: {sensor: inside}, pumps: {pump: baghdad}))).isSuccess, isTrue);
      final zone = (await api.getFieldMap()).valueOrNull!.zones.first;
      expect(zone.sensors.first.geo, inside);
      expect(zone.pumps.first.geo, baghdad);
      expect(zone.boundary, hasLength(4));
    });

    test('a position that falls outside after the boundary shrinks is not shown, and the 2D plan is untouched', () async {
      final zone0 = (await api.getFieldMap()).valueOrNull!.zones.first;
      final big = square(200, dx: -100, dy: -100);
      await api.saveBoundary(zone0.zoneId, points: big, landType: LandType.farmland, acceptedAreaM2: Geo.measure(big).areaM2);
      final corner = Geo.planeAround(baghdad).toLatLon((90, 90));
      await api.saveGeoLayout(GeoLayoutEdit(sensors: {zone0.sensors.first.id: corner}));
      final planBefore = (await api.getFieldMap()).valueOrNull!.zones.first;
      final small = square(50, dx: -25, dy: -25);
      await api.saveBoundary(zone0.zoneId, points: small, landType: LandType.farmland, acceptedAreaM2: Geo.measure(small).areaM2);
      final after = (await api.getFieldMap()).valueOrNull!.zones.first;
      expect(after.sensors.first.geo, isNull);
      expect(after.sensors.first.x, planBefore.sensors.first.x);
      expect(after.layout, planBefore.layout);
    });

    test('saving real positions changes no pump state and no pump limit', () async {
      final zone0 = (await api.getFieldMap()).valueOrNull!.zones.first;
      final ring = square(200, dx: -100, dy: -100);
      await api.saveBoundary(zone0.zoneId, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
      final before = (await api.getStatus()).valueOrNull!;
      await api.saveGeoLayout(GeoLayoutEdit(pumps: {zone0.pumps.first.id: baghdad}));
      final after = (await api.getStatus()).valueOrNull!;
      expect(after.water.running, before.water.running);
      expect(after.water.maxRunSeconds, before.water.maxRunSeconds);
      expect(after.water.cooldownSeconds, before.water.cooldownSeconds);
    });
  });

  group('which view is shown', () {
    late MapProvider provider;

    Future<MapProvider> ready({bool withBoundary = true}) async {
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
        apiFactory: (settings, store) => _mock = MockApiService(latency: Duration.zero),
      );
      locator.api;
      if (withBoundary) await _drawMainZone();
      final p = MapProvider(locator, backgroundStore: MemoryMapBackgroundStore(), aerialStore: MemoryAerialStore());
      addTearDown(p.dispose);
      await p.refresh();
      return p;
    }

    test('without any boundary only the 2D plan is possible', () async {
      provider = await ready(withBoundary: false);
      expect(provider.hasBoundaries, isFalse);
      expect(provider.view, MapView.plan);
      provider.showReal();
      expect(provider.view, MapView.plan);
    });

    test('with a boundary the real map is shown, the user can switch both ways, and a failure goes back to the plan', () async {
      provider = await ready();
      expect(provider.view, MapView.real);
      provider.showPlan();
      expect(provider.view, MapView.plan);
      provider.showReal();
      expect(provider.view, MapView.real);
      expect(provider.realMapFailed(), isTrue);
      expect(provider.view, MapView.plan);
      provider.showReal(); // the user asks again
      expect(provider.view, MapView.real);
    });

    test('while an edit is open the view cannot be switched and a failure does not throw the work away', () async {
      provider = await ready();
      provider.beginGeoEdit();
      expect(provider.geoEditing, isTrue);
      provider.showPlan();
      expect(provider.view, MapView.real);
      expect(provider.realMapFailed(), isFalse);
      expect(provider.view, MapView.real);
      provider.cancelGeoEdit();
      provider.showPlan();
      provider.beginGeoEdit(); // only possible on the real map
      expect(provider.geoEditing, isFalse);
    });

    test('a point outside the land is refused with the reason and leaves the draft alone; inside is saved once', () async {
      provider = await ready();
      final zone = provider.map!.zones.first;
      final sensor = zone.sensors.first;
      provider.beginGeoEdit();
      final outside = Geo.planeAround(baghdad).toLatLon((800, 0));
      expect(provider.placeSensor(zone, sensor, outside), contains('خارج'));
      expect(provider.hasGeoChanges, isFalse);
      final inside = Geo.planeAround(baghdad).toLatLon((20, -30));
      expect(provider.placeSensor(zone, sensor, inside), isNull);
      expect(provider.sensorGeo(sensor), inside);
      expect((await provider.saveGeo()).isSuccess, isTrue);
      expect(provider.geoEditing, isFalse);
      expect(provider.map!.zones.first.sensors.first.geo, inside);
    });

    test('cancelling forgets the draft', () async {
      provider = await ready();
      final zone = provider.map!.zones.first;
      provider.beginGeoEdit();
      provider.placePump(zone, zone.pumps.first, baghdad);
      provider.cancelGeoEdit();
      expect(provider.pumpGeo(zone.pumps.first), isNull);
      expect((await _mock.getFieldMap()).valueOrNull!.zones.first.pumps.first.geo, isNull);
    });

    test('an aerial photo gets its true proportions, can be pinned, cancelled back, saved and removed', () async {
      provider = await ready();
      final bytes = await _png(8, 4);
      expect(await provider.setAerialImage(bytes), isNull);
      final first = provider.aerial!.placement;
      expect(provider.aerialEditing, isTrue);
      expect(first.widthM / first.heightM, closeTo(2, 1e-3)); // the photo is twice as wide as it is tall
      expect(first.widthM, closeTo(200, 2)); // as wide as the 200 m field
      expect(provider.moveAerialCorner(0, first.corner(0)), isNull);
      final across = Geo.planeAround(first.center).toLatLon((first.widthM, -first.heightM));
      expect(provider.moveAerialCorner(0, across), contains('انقلبت'));
      expect(provider.aerial!.placement.topLeft, first.topLeft); // refused: it stays where it was
      expect(provider.rotateAerial(10), isNull);
      expect(provider.aerial!.placement.rotationDeg, closeTo(first.rotationDeg + 10, 1e-6));
      provider.setAerialOpacity(0.4);
      await provider.saveAerial();
      expect(provider.aerialEditing, isFalse);
      expect(provider.aerial!.opacity, 0.4);
      provider.beginAerialEdit();
      provider.moveAerialCenter(Geo.planeAround(first.center).toLatLon((50, 50)));
      provider.cancelAerialEdit();
      expect(provider.aerial!.placement.center.latitude, closeTo(first.center.latitude, 1e-6)); // back to the saved one
      await provider.clearAerial();
      expect(provider.aerial, isNull);
    });

    test('a file that is not an image is refused in Arabic', () async {
      provider = await ready();
      final problem = await provider.setAerialImage(Uint8List.fromList([1, 2, 3]));
      expect(problem, isNotNull);
      expect(problem!.message, contains('الصورة'));
      expect(provider.aerial, isNull);
    });
  });

  group('real map screen', () {
    testWidgets('with a boundary the real map is the default, the toggle goes both ways, 2D stays available', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      await _openMap(tester);
      expect(find.byKey(const ValueKey('real-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('field-map-canvas')), findsNothing);
      expect(find.text('© OpenStreetMap contributors'), findsOneWidget);
      expect(find.byKey(const ValueKey('map-emergency-all')), findsNothing);
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('map-view-toggle')), matching: find.text('المخطط')));
      await _settle(tester, 4);
      expect(find.byKey(const ValueKey('field-map-canvas')), findsOneWidget);
      expect(find.byKey(const ValueKey('real-map')), findsNothing);
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('map-view-toggle')), matching: find.text('الخريطة الحقيقية')));
      await _settle(tester, 4);
      expect(find.byKey(const ValueKey('real-map')), findsOneWidget);
    });

    testWidgets('without any boundary only the plan shows and the real map is explained', (tester) async {
      await _boot(tester);
      await _openMap(tester);
      expect(find.byKey(const ValueKey('field-map-canvas')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-no-boundary-hint')), findsOneWidget);
      expect(find.byKey(const ValueKey('real-map')), findsNothing);
    });

    testWidgets('the red emergency strip shows on the real map for a zone stop and for the global stop', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      final zone = await _mainZone();
      await _mock.setAutoMode(true, zoneId: zone.zoneId);
      await _mock.stopAllPumps(zoneId: zone.zoneId);
      await _openMap(tester);
      expect(find.byKey(const ValueKey('real-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('map-emergency-zones')), findsOneWidget);
      await _mock.setAutoMode(true, zoneId: zone.zoneId);
      await _mock.stopAllPumps();
      await tester.pump(const Duration(seconds: 6));
      await _settle(tester);
      expect(find.byKey(const ValueKey('map-emergency-all')), findsOneWidget);
      expect(find.byKey(const ValueKey('real-map')), findsOneWidget);
    });

    testWidgets('during an emergency stop every map edit is disabled with the reason, and the provider refuses it too', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      await _mock.stopAllPumps();
      await _openMap(tester);
      final provider = _provider(tester);
      expect(provider.emergencyActive, isTrue);
      expect(find.byKey(const ValueKey('map-emergency-lock')), findsOneWidget);
      expect(find.textContaining('التعديل على الخريطة معطّل'), findsOneWidget);
      for (final key in ['geo-edit', 'elements-edit']) {
        final finder = find.byKey(ValueKey(key));
        expect(finder, findsOneWidget, reason: key);
        final button = tester.widget<ButtonStyleButton>(finder);
        expect(button.onPressed, isNull, reason: key);
      }
      expect(tester.widget<TextButton>(find.byKey(const ValueKey('aerial-open'))).onPressed, isNull);
      provider.beginGeoEdit();
      provider.beginElements();
      provider.showPlan();
      provider.beginEdit();
      expect(provider.anyEditing, isFalse);
      await _settle(tester, 2);
      expect(tester.widget<ButtonStyleButton>(find.byKey(const ValueKey('map-edit'))).onPressed, isNull);
    });

    testWidgets('an emergency that starts while positions are being edited blocks the save but keeps cancel', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      await _openMap(tester);
      final provider = _provider(tester);
      provider.beginGeoEdit();
      final zone = provider.map!.zones.first;
      expect(provider.placeSensor(zone, zone.sensors.first, baghdad), isNull);
      await _mock.stopAllPumps();
      await provider.refresh();
      await _settle(tester, 2);
      expect(provider.emergencyActive, isTrue);
      expect(provider.placeSensor(zone, zone.sensors.first, baghdad), contains('إيقاف الطوارئ'));
      final result = await provider.saveGeo();
      expect(result.errorOrNull?.code, 'emergency_active');
      expect((await _mainZone()).sensors.first.geo, isNull);
      expect(tester.widget<ButtonStyleButton>(find.byKey(const ValueKey('geo-save'))).onPressed, isNull);
      expect(tester.widget<ButtonStyleButton>(find.byKey(const ValueKey('geo-cancel'))).onPressed, isNotNull);
    });

    testWidgets('the 2D plan draws the zone\'s real polygon, its positioned sensors and its sprinkler circle', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      final zone = await _mainZone();
      await _mock.saveGeoLayout(GeoLayoutEdit(sensors: {zone.sensors.first.id: baghdad}));
      final plane = Geo.planeAround(baghdad);
      await _mock.createElement(
        zone.zoneId,
        ElementDraft(kind: ElementKind.sprinkler, center: plane.toLatLon((20, 20)), radiusM: 15, flowLpm: 10),
      );
      await _openMap(tester);
      _provider(tester).showPlan();
      await _settle(tester, 4);
      final painter = tester.widget<CustomPaint>(find.byKey(const ValueKey('field-map-canvas'))).painter! as FieldMapPainter;
      final drawn = painter.zones.firstWhere((d) => d.zone.zoneId == zone.zoneId);
      expect(drawn.ring, hasLength(4)); // the land's outline, not only the rectangle
      expect(drawn.useGeo, isTrue);
      expect(drawn.elements.single.radiusM, 15);
      expect(drawn.zone.sensors.first.geo, isNotNull);
    });

    testWidgets('a sensor is placed by choosing it and tapping inside the land; outside is refused; save keeps it', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      final sensor = (await _mainZone()).sensors.first;
      await _openMap(tester);
      expect(find.byKey(const ValueKey('real-unplaced-note')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('geo-edit')));
      await _settle(tester, 4);
      await tester.tap(find.byKey(ValueKey('real-place-sensor-${sensor.id}')));
      await tester.pump();
      final rect = tester.getRect(find.byKey(const ValueKey('real-map')));
      await tester.tapAt(Offset(rect.left + 4, rect.top + 4)); // the far corner of the map: outside the land
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.textContaining('خارج حدود'), findsWidgets);
      expect(find.byKey(ValueKey('real-sensor-${sensor.id}')), findsNothing);
      expect(find.byKey(const ValueKey('real-picked')), findsOneWidget); // the pick is kept: just tap again inside
      await tester.tapAt(rect.center);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(ValueKey('real-sensor-${sensor.id}')), findsOneWidget);
      expect(find.byKey(const ValueKey('real-picked')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('map-undo'))); // undo takes the placement back
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(ValueKey('real-sensor-${sensor.id}')), findsNothing);
      await tester.tap(find.byKey(ValueKey('real-place-sensor-${sensor.id}')));
      await tester.pump();
      await tester.tapAt(rect.center);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(ValueKey('real-sensor-${sensor.id}')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('geo-save')));
      await _settle(tester, 3);
      expect((await _mainZone()).sensors.first.geo, isNull); // nothing is written before the confirmation
      expect(find.textContaining('سيُحفظ نقل 1 عنصر'), findsOneWidget);
      await tester.tap(find.text('حفظ').last);
      await _settle(tester);
      expect((await _mainZone()).sensors.first.geo, isNotNull);
      expect(find.byKey(const ValueKey('geo-edit')), findsOneWidget);
    });

    testWidgets('dragging a placed sensor out of the land snaps it back with a message; inside moves it', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      final sensor = (await _mainZone()).sensors.first;
      await _openMap(tester);
      final provider = _provider(tester);
      provider.beginGeoEdit();
      provider.placeSensor(provider.map!.zones.first, provider.map!.zones.first.sensors.first, baghdad);
      await _settle(tester, 4);
      final marker = find.byKey(ValueKey('real-sensor-${sensor.id}'));
      expect(marker, findsOneWidget);
      final start = provider.sensorGeo(provider.map!.zones.first.sensors.first)!;
      await _dragBy(tester, marker, const Offset(30, 20));
      final moved = provider.sensorGeo(provider.map!.zones.first.sensors.first)!;
      expect(moved, isNot(start));
      await _dragBy(tester, find.byKey(ValueKey('real-sensor-${sensor.id}')), const Offset(0, 600));
      expect(find.textContaining('خارج حدود'), findsWidgets);
      expect(provider.sensorGeo(provider.map!.zones.first.sensors.first), moved); // snapped back to the last good spot
    });

    testWidgets('if no tile ever loads, it goes back to the 2D plan with an Arabic message; the toggle brings it back', (tester) async {
      await _boot(tester, tiles: Tiles.failing);
      await _drawMainZone();
      await tester.tap(find.text('الخريطة').last);
      await _settle(tester, 6);
      expect(find.byKey(const ValueKey('field-map-canvas')), findsOneWidget);
      expect(find.byKey(const ValueKey('real-map')), findsNothing);
      expect(find.textContaining('عدنا إلى المخطط 2D'), findsOneWidget);
      expect(_provider(tester).view, MapView.plan);
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('map-view-toggle')), matching: find.text('الخريطة الحقيقية'))); // a manual switch is always possible: it tries again
      await tester.pump();
      expect(find.byKey(const ValueKey('real-map')), findsOneWidget);
      await _settle(tester, 6); // the tiles still cannot load, so it goes back again
      expect(_provider(tester).view, MapView.plan);
      expect(find.byKey(const ValueKey('field-map-canvas')), findsOneWidget);
    });

    testWidgets('with an edit open and no tiles, it stays and shows the offline banner so no work is lost', (tester) async {
      await _boot(tester, tiles: Tiles.pending);
      await _drawMainZone();
      await _openMap(tester);
      await tester.tap(find.byKey(const ValueKey('geo-edit')));
      await _settle(tester, 2);
      expect(_provider(tester).geoEditing, isTrue);
      _lastHealth!
        ..tileFailed()
        ..tileFailed()
        ..tileFailed();
      await _settle(tester, 2);
      expect(find.byKey(const ValueKey('real-offline-banner')), findsOneWidget);
      expect(_provider(tester).view, MapView.real); // the work is kept
      expect(_provider(tester).geoEditing, isTrue);
      expect(find.byKey(const ValueKey('geo-save')), findsOneWidget);
    });

    testWidgets('the 2D plan of a zone that has a boundary says it is approximate and switches in one tap', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      await _openMap(tester);
      expect(find.byKey(const ValueKey('plan-approx-banner')), findsNothing); // the real map is already shown
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('map-view-toggle')), matching: find.text('المخطط')));
      await _settle(tester, 4);
      expect(find.byKey(const ValueKey('field-map-canvas')), findsOneWidget);
      expect(find.text('هذا مخطط تقريبي. بدّل إلى الخريطة الحقيقية لوضع الحساسات والمضخات بدقة على أرضك.'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('plan-switch-real')));
      await _settle(tester, 4);
      expect(find.byKey(const ValueKey('real-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('plan-approx-banner')), findsNothing);
    });

    testWidgets('the approximate-plan banner does not show without a boundary or while the plan is being edited', (tester) async {
      await _boot(tester);
      await _openMap(tester);
      expect(find.byKey(const ValueKey('plan-approx-banner')), findsNothing); // no zone has a boundary
      await _drawMainZone();
      _provider(tester).showPlan();
      await _provider(tester).refresh();
      await _settle(tester, 4);
      expect(find.byKey(const ValueKey('plan-approx-banner')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('map-edit')));
      await _settle(tester, 2);
      expect(find.byKey(const ValueKey('plan-approx-banner')), findsNothing);
    });

    testWidgets('the real map has a clearly labelled button for editing positions; the plan does not', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      await _openMap(tester);
      final button = find.byKey(const ValueKey('geo-edit'));
      expect(button, findsOneWidget);
      expect(find.descendant(of: button, matching: find.text('تعديل مواقع الحساسات والمضخات')), findsOneWidget);
      expect(find.byKey(const ValueKey('aerial-open')), findsOneWidget);
      _provider(tester).showPlan();
      await _settle(tester, 2);
      expect(find.byKey(const ValueKey('geo-edit')), findsNothing);
    });

    testWidgets('edit positions: fixed instructions, a clear unplaced counter and the true polygon stay visible', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      final zone = await _mainZone();
      final total = zone.sensors.length + zone.pumps.length;
      await _openMap(tester);
      await tester.tap(find.byKey(const ValueKey('geo-edit')));
      await _settle(tester, 4);
      expect(find.textContaining('اختر عنصراً (من الشريط أو بلمس رمزه) ثم اضغط داخل الأرض'), findsOneWidget);
      expect(find.text('غير موضوعة: $total من $total'), findsOneWidget);
      final layer = tester.widget<PolygonLayer>(find.byType(PolygonLayer));
      expect(layer.polygons, hasLength(1));
      expect(layer.polygons.single.points, hasLength(4)); // the real shape of the land, not a box
      expect(layer.polygons.single.borderStrokeWidth, 4);
      final provider = _provider(tester);
      provider.placeSensor(provider.map!.zones.first, provider.map!.zones.first.sensors.first, baghdad);
      await _settle(tester, 2);
      expect(find.text('غير موضوعة: ${total - 1} من $total'), findsOneWidget);
      expect(find.byType(PolygonLayer), findsOneWidget); // still drawn after placing
      for (final item in [...provider.map!.zones.first.sensors.skip(1), ...provider.map!.zones.first.pumps]) {
        if (item is MapSensorItem) {
          provider.placeSensor(provider.map!.zones.first, item, baghdad);
        } else if (item is MapPumpItem) {
          provider.placePump(provider.map!.zones.first, item, baghdad);
        }
      }
      await _settle(tester, 2);
      expect(find.text('كل العناصر موضوعة ($total من $total).'), findsOneWidget);
    });

    testWidgets('the aerial photo is pinned by four corners: overlay, handles, drag, rotate, save', (tester) async {
      await _boot(tester);
      await _drawMainZone();
      await _openMap(tester);
      final bytes = (await tester.runAsync(() => _png(8, 4)))!;
      final problem = (await tester.runAsync(() => _provider(tester).setAerialImage(bytes)));
      expect(problem, isNull);
      await _settle(tester, 4);
      expect(find.byKey(const ValueKey('aerial-overlay')), findsOneWidget);
      for (var i = 0; i < 4; i++) {
        expect(find.byKey(ValueKey('aerial-corner-$i')), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('aerial-center')), findsOneWidget);
      expect(find.byKey(const ValueKey('geo-edit')), findsNothing); // one kind of edit at a time
      final overlay = tester.widget<RotatedOverlayImage>(find.byKey(const ValueKey('aerial-overlay')));
      final placement = _provider(tester).aerial!.placement;
      expect(overlay.topLeftCorner.latitude, placement.topLeft.latitude);
      expect(overlay.bottomRightCorner.longitude, placement.bottomRight.longitude);
      await _dragBy(tester, find.byKey(const ValueKey('aerial-corner-2')), const Offset(25, 25));
      final after = _provider(tester).aerial!.placement;
      expect(after.bottomRight, isNot(placement.bottomRight));
      expect(after.center.latitude, closeTo(placement.center.latitude, 1e-7)); // the photo turned around its centre
      expect(after.topLeft, isNot(placement.topLeft)); // the opposite corner followed through the centre
      await tester.tap(find.byKey(const ValueKey('aerial-rotate-right')));
      await tester.pump();
      expect(_provider(tester).aerial!.placement.rotationDeg, closeTo(after.rotationDeg + 5, 1e-6));
      await tester.tap(find.byKey(const ValueKey('aerial-save')));
      await _settle(tester, 4);
      expect(_provider(tester).aerialEditing, isFalse);
      expect(find.byKey(const ValueKey('aerial-overlay')), findsOneWidget); // stays on the map
      expect(find.byKey(const ValueKey('aerial-corner-0')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('aerial-open')));
      await _settle(tester, 4);
      expect(find.textContaining('لا تنسخ لقطات'), findsOneWidget);
      expect(find.byKey(const ValueKey('aerial-note')), findsOneWidget);
    });
  });
}
