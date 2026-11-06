import 'dart:math' as math;

import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:smart_irrigation/core/geo.dart';
import 'package:smart_irrigation/core/map_geometry.dart';
import 'package:smart_irrigation/models/irrigation_elements.dart';
import 'package:smart_irrigation/widgets/osm_tile_provider.dart';

const _origin = GeoPoint(33.3152, 44.3661);
GeoPoint _at(double x, double y) => Geo.planeAround(_origin).toLatLon((x, y));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('real map tiles', () {
    testWidgets('a tile the server refuses is counted as a failure, not as a loaded (transparent) tile', (tester) async {
      final health = TileHealth();
      addTearDown(health.dispose);
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        return http.Response('', 503);
      });
      final tiles = OsmTileProvider(health: health, httpClient: client, cachingProvider: const DisabledMapCachingProvider());
      final layer = TileLayer(urlTemplate: osmTileUrl, tileProvider: tiles, userAgentPackageName: tileUserAgentPackageName);
      await tester.runAsync(() async {
        for (var x = 0; x < 3; x++) {
          tiles.getImageWithCancelLoadingSupport(TileCoordinates(x, 0, 3), layer, Future<void>.delayed(const Duration(days: 1)));
        }
        for (var i = 0; i < 50 && health.failed < 3; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pump();
      expect(requests, greaterThan(0));
      expect(health.loaded, 0);
      expect(health.failed, 3);
      expect(health.unusable, isTrue); // so the screen goes back to the 2D plan
      PaintingBinding.instance.imageCache.clear();
    });

    testWidgets('no tile at all within the patience time also makes the real map unusable; one tile is enough', (tester) async {
      final silent = TileHealth()..watch(const Duration(seconds: 12));
      await tester.pump(const Duration(seconds: 11));
      expect(silent.unusable, isFalse); // slow is not broken
      await tester.pump(const Duration(seconds: 2));
      expect(silent.timedOut, isTrue);
      expect(silent.unusable, isTrue);
      silent.dispose();

      final working = TileHealth()..watch(const Duration(seconds: 12));
      working.tileLoaded();
      await tester.pump(const Duration(seconds: 30));
      expect(working.timedOut, isFalse);
      expect(working.unusable, isFalse);
      working.dispose();
    });
  });

  group('2D plan: the land\'s true shape', () {
    test('a 100 m x 50 m field keeps its proportions, north up and east right, inside its box', () {
      final ring = [_at(0, 0), _at(100, 0), _at(100, 50), _at(0, 50)];
      const box = Rect.fromLTWH(0, 0, 200, 200);
      final fit = ShapeFit.fit(ring, box)!;
      final xs = fit.polygon.map((p) => p.dx), ys = fit.polygon.map((p) => p.dy);
      final w = xs.reduce(math.max) - xs.reduce(math.min), h = ys.reduce(math.max) - ys.reduce(math.min);
      expect(w / h, closeTo(2, 0.01)); // not stretched into the square box
      for (final p in fit.polygon) {
        expect(box.inflate(0.01).contains(p), isTrue);
      }
      expect(fit.at(_at(0, 50)).dy, lessThan(fit.at(_at(0, 0)).dy)); // north is up
      expect(fit.at(_at(100, 0)).dx, greaterThan(fit.at(_at(0, 0)).dx)); // east is right
      expect(fit.pxPerMeter * 100, closeTo(w, 0.01)); // a sprinkler radius in metres is drawn to the same scale
    });

    test('an L-shaped (concave) field keeps all six corners', () {
      final ring = [_at(0, 0), _at(60, 0), _at(60, 20), _at(20, 20), _at(20, 60), _at(0, 60)];
      expect(ShapeFit.fit(ring, const Rect.fromLTWH(0, 0, 300, 200))!.polygon, hasLength(6));
    });

    test('fewer than three points is not a shape', () {
      expect(ShapeFit.fit([_at(0, 0), _at(1, 1)], const Rect.fromLTWH(0, 0, 100, 100)), isNull);
    });
  });

  group('add-element wizard: the preview figures', () {
    test('sprinkler: circle area and application rate', () {
      final lines = ElementPreview.of(ElementDraft(kind: ElementKind.sprinkler, center: _origin, radiusM: 10, flowLpm: 12)).lines;
      expect(lines, contains('مساحة الدائرة: 314.2 م² (قبل قصّها بحدود الأرض)'));
      expect(lines, contains('معدل الإضافة: 2.3 ملم/ساعة')); // 12 * 60 / 314.16
    });

    test('drip line: length, emitters (floor(length / spacing) + 1), flow and wetted area', () {
      final draft = ElementDraft(
        kind: ElementKind.dripLine,
        points: [_at(0, 0), _at(80, 0)],
        spacingCm: 40,
        emitterLph: 2,
        wetWidthM: 0.4,
      );
      final lines = ElementPreview.of(draft).lines;
      expect(lines, contains('الطول: 80 م'));
      expect(lines, contains('عدد النقاطات: 201'));
      expect(lines, contains('تدفق الخط: 402 لتر/ساعة (6.7 لتر/دقيقة)'));
      expect(lines, contains('المساحة المبللة: 32 م²'));
    });
  });
}
