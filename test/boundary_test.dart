import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/core/geo.dart';
import 'package:smart_irrigation/core/result.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/boundary.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/screens/boundary_editor_screen.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';
import 'package:smart_irrigation/widgets/osm_tile_provider.dart';

const baghdad = GeoPoint(33.3152, 44.3661);

/// A square of [side] metres whose south-west corner is [origin] shifted by ([dx], [dy]) metres.
List<GeoPoint> square(double side, {GeoPoint origin = baghdad, double dx = 0, double dy = 0}) {
  final plane = Geo.planeAround(origin);
  return [for (final p in [(dx, dy), (dx + side, dy), (dx + side, dy + side), (dx, dy + side)]) plane.toLatLon(p)];
}

GeoError? problemOf(List<GeoPoint> points) {
  try {
    Geo.measure(points);
  } on GeoError catch (e) {
    return e;
  }
  return null;
}

/// Independent reference: integrate M * N * cos(phi) over latitude (Simpson). Not the authalic formula in geo.dart.
double ellipsoidBoxArea(double lat1, double lat2, double dlonDeg) {
  const a = Geo.wgs84A;
  const f = 1 / 298.257223563;
  const e2 = f * (2 - f);
  double density(double phi) {
    final w = 1 - e2 * math.pow(math.sin(phi), 2);
    return a * (1 - e2) / math.pow(w, 1.5) * a / math.sqrt(w) * math.cos(phi);
  }

  const steps = 2000;
  final p1 = lat1 * math.pi / 180, p2 = lat2 * math.pi / 180;
  final h = (p2 - p1) / steps;
  var total = density(p1) + density(p2);
  for (var i = 1; i < steps; i++) {
    total += (i.isOdd ? 4 : 2) * density(p1 + i * h);
  }
  return total * h / 3 * dlonDeg * math.pi / 180;
}

// A 1x1 transparent PNG, so the map has tiles without any internet.
final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');

enum Tiles { good, failing, pending }

class FakeTiles extends TileProvider {
  FakeTiles(this.health, this.kind);

  final TileHealth health;
  final Tiles kind;

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) => watchTile(
        switch (kind) {
          Tiles.good => MemoryImage(_png),
          Tiles.failing => _ScriptedImage(fail: true),
          Tiles.pending => _ScriptedImage(fail: false),
        },
        health,
      );
}

class _ScriptedImage extends ImageProvider<_ScriptedImage> {
  _ScriptedImage({required this.fail});

  final bool fail;

  @override
  Future<_ScriptedImage> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_ScriptedImage key, ImageDecoderCallback decode) => OneFrameImageStreamCompleter(
        fail ? Future<ImageInfo>.error(Exception('offline')) : Completer<ImageInfo>().future,
      );
}

class CountingMock extends MockApiService {
  CountingMock() : super(latency: Duration.zero);

  int searches = 0;

  @override
  Future<Result<List<PlaceResult>>> searchPlaces(String query) {
    searches++;
    return super.searchPlaces(query);
  }
}

late MockApiService _mock;

ServiceLocator _locator(MockApiService Function() make) => ServiceLocator(
      settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
      notifications: NoopNotificationService(),
      deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
      apiFactory: (settings, store) => _mock = make(),
    );

Future<void> _settle(WidgetTester tester, [int times = 10]) async {
  for (var i = 0; i < times; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _boot(WidgetTester tester, {MockApiService Function()? mock}) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = _locator(mock ?? () => MockApiService(latency: Duration.zero));
  final settings = SettingsProvider(locator);
  await settings.load();
  await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
  await tester.pump();
  await _settle(tester);
}

/// Opens the editor over the running app and returns what it pops with.
Future<Future<Zone?>> _openEditor(WidgetTester tester, Zone zone, TileHealth health, Tiles tiles) async {
  final context = tester.element(find.byType(Scaffold).first);
  final result = Navigator.of(context).push<Zone>(MaterialPageRoute(
    builder: (_) => BoundaryEditorScreen(zone: zone, tileProvider: FakeTiles(health, tiles), tileHealth: health),
  ));
  await _settle(tester, 5);
  return result;
}

Future<Zone> _mainZone() async => (await _mock.getZones()).valueOrNull!.first;

Future<void> _tapMap(WidgetTester tester, Offset fromCenter) async {
  final center = tester.getCenter(find.byKey(const ValueKey('boundary-map')));
  await tester.tapAt(center + fromCenter);
  await tester.pump(const Duration(milliseconds: 400)); // the map waits to tell a tap from a double tap
}

Future<void> _drawTriangle(WidgetTester tester) async {
  await _tapMap(tester, const Offset(-70, -70));
  await _tapMap(tester, const Offset(70, -70));
  await _tapMap(tester, const Offset(0, 70));
}

double _shownArea(WidgetTester tester) {
  final text = tester.widget<Text>(find.byKey(const ValueKey('boundary-area'))).data!;
  return double.parse(RegExp(r'المساحة: ([\d.]+)').firstMatch(text)!.group(1)!);
}

void main() {
  group('geometry matches the server (same numbers as backend/geo.py)', () {
    test('three reference polygons give the area, centre and perimeter the Python code gives', () {
      final a = Geo.measure(const [
        GeoPoint(33.3152, 44.3661), GeoPoint(33.3152, 44.3671), GeoPoint(33.3162, 44.3671), GeoPoint(33.3162, 44.3661),
      ]);
      expect(a.areaM2, 10327.8);
      expect(a.center.latitude, closeTo(33.3157, 1e-7));
      expect(a.center.longitude, closeTo(44.3666, 1e-7));
      expect(a.perimeterM, 408.1);
      final b = Geo.measure(const [
        GeoPoint(30.5, 47.8), GeoPoint(30.5004, 47.8011), GeoPoint(30.5013, 47.8016), GeoPoint(30.5019, 47.8003),
        GeoPoint(30.5009, 47.7996),
      ]);
      expect(b.areaM2, 23785.8);
      expect(b.center.latitude, closeTo(30.5009476, 1e-7));
      expect(b.center.longitude, closeTo(47.8005268, 1e-7));
      expect(b.perimeterM, 603.2);
      final c = Geo.measure(const [GeoPoint(-34.6, -58.4), GeoPoint(-34.6, -58.399), GeoPoint(-34.599, -58.3995)]);
      expect(c.areaM2, 5088.0);
      expect(c.center.latitude, closeTo(-34.5996667, 1e-7));
    });

    test('the area agrees with an independent ellipsoid integral', () {
      for (final (lat1, lat2, dlon) in [(0.0, 1.0, 1.0), (33.30, 33.31, 0.01), (60.0, 60.2, 0.3), (-34.6, -34.59, 0.02)]) {
        final box = [GeoPoint(lat1, 10), GeoPoint(lat1, 10 + dlon), GeoPoint(lat2, 10 + dlon), GeoPoint(lat2, 10)];
        expect(Geo.geodesicAreaM2(box), closeTo(ellipsoidBoxArea(lat1, lat2, dlon), ellipsoidBoxArea(lat1, lat2, dlon) * 1e-9));
      }
    });

    test('a 100 m square is about 10 000 m² and does not depend on direction or first vertex', () {
      final ring = square(100);
      expect(Geo.measure(ring).areaM2, closeTo(10000, 1));
      expect(Geo.measure(ring.reversed.toList()).areaM2, Geo.measure(ring).areaM2);
      expect(Geo.measure([...ring.sublist(2), ...ring.sublist(0, 2)]).areaM2, Geo.measure(ring).areaM2);
    });
  });

  group('strict validation', () {
    test('vertex count, range, duplicates and size limits', () {
      expect(problemOf(square(100).sublist(0, 2))?.code, 'boundary_too_few_points');
      final plane = Geo.planeAround(baghdad);
      List<GeoPoint> circle(int n) => [
            for (var i = 0; i < n; i++)
              plane.toLatLon((200 * math.cos(2 * math.pi * i / n), 200 * math.sin(2 * math.pi * i / n))),
          ];
      expect(problemOf(circle(51))?.code, 'boundary_too_many_points');
      expect(problemOf(circle(50)), isNull);
      expect(problemOf(const [GeoPoint(91, 10), GeoPoint(91.1, 10), GeoPoint(91, 10.1)])?.code, 'boundary_out_of_range');
      expect(problemOf(const [GeoPoint(10, 181), GeoPoint(10, 181.1), GeoPoint(10.1, 181)])?.code, 'boundary_out_of_range');
      final ring = square(100);
      expect(problemOf([ring[0], ring[0], ring[1], ring[2], ring[3]])?.code, 'boundary_duplicate_vertex');
      expect(problemOf([plane.toLatLon((0, 0)), plane.toLatLon((1, 0)), plane.toLatLon((0, 0.5))])?.code, 'boundary_area_too_small');
      expect(problemOf(square(999)), isNull);
      expect(problemOf(square(1010))?.code, 'boundary_area_too_large');
      expect(problemOf(const [GeoPoint(10, 10), GeoPoint(10, 11), GeoPoint(10.001, 10.5)])?.code, 'boundary_too_wide');
    });

    test('a bowtie, a touching vertex and a fold back are self-intersections', () {
      final plane = Geo.planeAround(baghdad);
      List<GeoPoint> xy(List<(double, double)> pts) => [for (final p in pts) plane.toLatLon(p)];
      expect(problemOf(xy([(0, 0), (100, 100), (100, 0), (0, 100)]))?.code, 'boundary_self_intersect');
      expect(problemOf(xy([(0, 0), (100, 0), (100, 100), (50, 0), (0, 100)]))?.code, 'boundary_self_intersect');
      expect(problemOf(xy([(0, 0), (100, 0), (50, 0), (50, 80)]))?.code, 'boundary_self_intersect');
    });

    test('overlap: crossing, containing and identical land overlap; neighbours and distant land do not', () {
      final a = square(100);
      expect(Geo.overlap(a, square(100, dx: 50, dy: 50)), isTrue);
      expect(Geo.overlap(a, square(40, dx: 30, dy: 30)), isTrue);
      expect(Geo.overlap(square(40, dx: 30, dy: 30), a), isTrue);
      expect(Geo.overlap(a, square(100)), isTrue);
      expect(Geo.overlap(a, square(100, dx: 100)), isFalse);
      expect(Geo.overlap(a, square(100, dx: 300)), isFalse);
    });
  });

  group('mock API', () {
    late MockApiService api;
    late Zone zone;

    setUp(() async {
      api = MockApiService(latency: Duration.zero);
      zone = (await api.getZones()).valueOrNull!.first;
    });

    test('preview writes nothing and shows the current and the new figures', () async {
      final before = (await api.getZones()).valueOrNull!.first;
      final preview = (await api.previewBoundary(square(100), zoneId: zone.id)).valueOrNull!;
      expect(preview.areaM2, closeTo(10000, 1));
      expect(preview.current, isNotNull);
      expect(preview.projected.areaM2, preview.areaM2);
      final after = (await api.getZones()).valueOrNull!.first;
      expect(after.boundary, isNull);
      expect(after.areaM2, before.areaM2);
    });

    test('saving needs the exact area the user confirmed, then sets the area', () async {
      final ring = square(100);
      final area = Geo.measure(ring).areaM2;
      final stale = await api.saveBoundary(zone.id, points: ring, landType: LandType.garden, acceptedAreaM2: area + 5);
      expect(stale.errorOrNull?.code, 'area_not_confirmed');
      expect((await api.getZones()).valueOrNull!.first.boundary, isNull);
      final saved = (await api.saveBoundary(zone.id, points: ring, landType: LandType.garden, acceptedAreaM2: area)).valueOrNull!;
      expect(saved.areaM2, area);
      expect(saved.boundary!.landType, LandType.garden);
      expect(saved.boundary!.points, hasLength(4));
    });

    test('the centre never changes the system location unless the user asks', () async {
      final far = square(100, origin: const GeoPoint(30.5, 47.8));
      final location = (await api.getLocation()).valueOrNull!;
      final suggestion = (await api.previewBoundary(far, zoneId: zone.id)).valueOrNull!.locationSuggestion;
      expect(suggestion.differs, isTrue);
      final area = Geo.measure(far).areaM2;
      await api.saveBoundary(zone.id, points: far, landType: LandType.farmland, acceptedAreaM2: area);
      expect((await api.getLocation()).valueOrNull!.latitude, location.latitude);
      await api.saveBoundary(zone.id,
          points: far, landType: LandType.farmland, acceptedAreaM2: area, useCenterAsSystemLocation: true);
      expect((await api.getLocation()).valueOrNull!.latitude, closeTo(30.5, 0.01));
    });

    test('a boundary may not overlap another zone, but neighbours may touch', () async {
      final other = (await api.createZone(name: 'جارة', areaM2: 5, irrigationType: IrrigationType.drip)).valueOrNull!;
      final first = square(100);
      await api.saveBoundary(zone.id, points: first, landType: LandType.farmland, acceptedAreaM2: Geo.measure(first).areaM2);
      final clash = square(100, dx: 50, dy: 50);
      final refused = await api.saveBoundary(other.id,
          points: clash, landType: LandType.farmland, acceptedAreaM2: Geo.measure(clash).areaM2);
      expect(refused.errorOrNull?.code, 'boundary_overlap');
      final next = square(100, dx: 100);
      final ok = await api.saveBoundary(other.id,
          points: next, landType: LandType.farmland, acceptedAreaM2: Geo.measure(next).areaM2);
      expect(ok.isSuccess, isTrue);
    });

    test('invalid drawings are refused with an Arabic message and clearing keeps the area', () async {
      final bad = await api.previewBoundary(square(100).sublist(0, 2), zoneId: zone.id);
      expect(bad.errorOrNull?.code, 'boundary_too_few_points');
      expect(bad.errorOrNull!.message, contains('رؤوس'));
      final ring = square(100);
      final saved =
          (await api.saveBoundary(zone.id, points: ring, landType: LandType.other, acceptedAreaM2: Geo.measure(ring).areaM2)).valueOrNull!;
      final cleared = (await api.clearBoundary(zone.id)).valueOrNull!;
      expect(cleared.boundary, isNull);
      expect(cleared.areaM2, saved.areaM2);
    });

    test('saving a boundary leaves every pump limit and every pump state alone', () async {
      final before = (await api.getStatus()).valueOrNull!;
      final ring = square(100);
      await api.saveBoundary(zone.id, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
      final after = (await api.getStatus()).valueOrNull!;
      expect(after.water.running, before.water.running);
      expect(after.water.maxRunSeconds, before.water.maxRunSeconds);
      expect(after.water.cooldownSeconds, before.water.cooldownSeconds);
    });
  });

  group('boundary editor', () {
    testWidgets('tapping the map draws the land and shows the area; review shows old and new figures', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      final health = TileHealth();
      await _openEditor(tester, zone, health, Tiles.good);
      expect(find.byKey(const ValueKey('boundary-error')), findsOneWidget); // not enough points yet
      expect(find.text(osmAttribution), findsOneWidget); // attribution is always visible
      await _drawTriangle(tester);
      expect(find.byKey(const ValueKey('boundary-area')), findsOneWidget);
      expect(_shownArea(tester), greaterThan(1000));
      await tester.tap(find.byKey(const ValueKey('boundary-review')));
      await _settle(tester, 4);
      expect(find.byKey(const ValueKey('confirm-area')), findsOneWidget);
      expect(find.byKey(const ValueKey('confirm-water-old')), findsOneWidget);
      expect(find.byKey(const ValueKey('confirm-water-new')), findsOneWidget);
      expect(find.textContaining('استشاري'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('boundary-back')));
      await _settle(tester, 4);
      expect((await _mainZone()).boundary, isNull); // nothing is saved before the confirmation
      expect((await _mainZone()).areaM2, zone.areaM2);
    });

    testWidgets('confirming saves the boundary and pops with the zone', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      final result = await _openEditor(tester, zone, TileHealth(), Tiles.good);
      await _drawTriangle(tester);
      final shown = _shownArea(tester);
      await tester.tap(find.byKey(const ValueKey('land-garden')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('boundary-review')));
      await _settle(tester, 4);
      await tester.tap(find.byKey(const ValueKey('boundary-confirm')));
      await _settle(tester);
      final saved = await result;
      expect(saved!.boundary!.landType, LandType.garden);
      expect(saved.areaM2, closeTo(shown, 0.1));
      expect(find.byType(BoundaryEditorScreen), findsNothing);
      expect((await _mainZone()).boundary, isNotNull);
    });

    testWidgets('a self-crossing drawing shows the Arabic reason and cannot be reviewed', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      await _openEditor(tester, zone, TileHealth(), Tiles.good);
      await _tapMap(tester, const Offset(-70, -70));
      await _tapMap(tester, const Offset(70, 70));
      await _tapMap(tester, const Offset(70, -70));
      await _tapMap(tester, const Offset(-70, 70));
      expect(find.textContaining('تتقاطع'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('boundary-review'))).onPressed, isNull);
    });

    testWidgets('a vertex can be dragged, deleted, and everything can be cleared', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      await _openEditor(tester, zone, TileHealth(), Tiles.good);
      await _drawTriangle(tester);
      final before = _shownArea(tester);
      final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('boundary-vertex-2'))));
      for (var i = 0; i < 5; i++) {
        await gesture.moveBy(const Offset(0, 12));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(_shownArea(tester), isNot(before));
      await tester.tap(find.byKey(const ValueKey('boundary-delete-vertex')));
      await tester.pump();
      expect(find.byKey(const ValueKey('boundary-error')), findsOneWidget); // two vertices left
      await tester.tap(find.byKey(const ValueKey('boundary-clear')));
      await tester.pump();
      expect(find.byKey(const ValueKey('boundary-vertex-0')), findsNothing);
    });

    testWidgets('tapping an existing vertex selects it and does not add another on top of it', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      await _openEditor(tester, zone, TileHealth(), Tiles.good);
      await _drawTriangle(tester);
      await tester.tap(find.byKey(const ValueKey('boundary-vertex-0')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('boundary-vertex-3')), findsNothing);
      expect(find.byKey(const ValueKey('boundary-error')), findsNothing);
      expect(find.byKey(const ValueKey('boundary-area')), findsOneWidget);
    });

    testWidgets('search runs only when the button is pressed, never while typing', (tester) async {
      await _boot(tester, mock: CountingMock.new);
      final zone = await _mainZone();
      await _openEditor(tester, zone, TileHealth(), Tiles.good);
      await tester.enterText(find.byKey(const ValueKey('boundary-search-field')), 'البصرة');
      await _settle(tester, 4);
      expect((_mock as CountingMock).searches, 0);
      await tester.tap(find.byKey(const ValueKey('boundary-search-button')));
      await _settle(tester, 4);
      expect((_mock as CountingMock).searches, 1);
      expect(find.textContaining('البصرة، العراق'), findsOneWidget);
    });

    testWidgets('the centre is only a suggestion: the location switch starts off and nothing changes by default', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      final locationBefore = (await _mock.getLocation()).valueOrNull!;
      await _openEditor(tester, zone, TileHealth(), Tiles.good);
      await tester.enterText(find.byKey(const ValueKey('boundary-search-field')), 'البصرة');
      await tester.tap(find.byKey(const ValueKey('boundary-search-button')));
      await _settle(tester, 4);
      await tester.tap(find.textContaining('البصرة، العراق'));
      await _settle(tester, 6);
      await _drawTriangle(tester);
      await tester.tap(find.byKey(const ValueKey('boundary-review')));
      await _settle(tester, 4);
      final toggle = find.byKey(const ValueKey('boundary-use-center'));
      expect(toggle, findsOneWidget);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.tap(find.byKey(const ValueKey('boundary-confirm')));
      await _settle(tester);
      expect((await _mock.getLocation()).valueOrNull!.latitude, locationBefore.latitude);
      expect((await _mainZone()).boundary, isNotNull);
    });

    testWidgets('if no tile ever loads and nothing is drawn, it returns to the plan with a clear message', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      await _openEditor(tester, zone, TileHealth(), Tiles.failing);
      await _settle(tester, 6);
      expect(find.byType(BoundaryEditorScreen), findsNothing);
      expect(find.textContaining('عدنا إلى المخطط'), findsOneWidget);
    });

    testWidgets('with a drawing in progress it stays and shows the offline banner instead of losing the work', (tester) async {
      await _boot(tester);
      final zone = await _mainZone();
      final health = TileHealth();
      await _openEditor(tester, zone, health, Tiles.pending);
      await _drawTriangle(tester);
      health
        ..tileFailed()
        ..tileFailed()
        ..tileFailed();
      await tester.pump();
      expect(find.byType(BoundaryEditorScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('boundary-offline-banner')), findsOneWidget);
      expect(find.byKey(const ValueKey('boundary-area')), findsOneWidget);
    });
  });

  group('zone form', () {
    testWidgets('editing a zone shows the boundary card; a new zone offers to draw its land after creation', (tester) async {
      await _boot(tester);
      await tester.tap(find.text('المجموعات'));
      await _settle(tester);
      await tester.tap(find.text('مجموعة جديدة'));
      await _settle(tester);
      expect(find.byKey(const ValueKey('zone-boundary-card')), findsNothing); // the zone must exist first
      await tester.enterText(find.widgetWithText(TextFormField, 'اسم المجموعة'), 'قطعة الشمال');
      await tester.tap(find.text('إنشاء المجموعة'));
      await _settle(tester);
      expect(find.text('ارسم الآن'), findsOneWidget);
      await tester.tap(find.text('إلغاء'));
      await _settle(tester);
      expect((await _mock.getZones()).valueOrNull!.any((z) => z.name == 'قطعة الشمال'), isTrue);
    });
  });
}
