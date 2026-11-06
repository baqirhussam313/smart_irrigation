import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/core/aerial.dart';
import 'package:smart_irrigation/core/app_exception.dart';
import 'package:smart_irrigation/core/geo.dart';
import 'package:smart_irrigation/core/result.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/boundary.dart';
import 'package:smart_irrigation/models/device.dart';
import 'package:smart_irrigation/models/field_map.dart';
import 'package:smart_irrigation/models/irrigation_elements.dart';
import 'package:smart_irrigation/models/plant.dart';
import 'package:smart_irrigation/models/weekly_stats.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/providers/stats_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/report_map.dart';
import 'package:smart_irrigation/services/report_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

import 'boundary_test.dart' show FakeTiles, Tiles, baghdad, square;

GeoPoint at(double x, double y) => Geo.planeAround(baghdad).toLatLon((x, y));

Future<Uint8List> _png(int w, int h) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), ui.Paint()..color = const Color(0xFF3366CC));
  final image = await recorder.endRecording().toImage(w, h);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  image.dispose();
  return bytes;
}

/// A mock with one 200 m zone, three positioned moisture sensors, one positioned pump, a sprinkler and a drip line, and a
/// second zone that has no boundary.
Future<MockApiService> _garden() async {
  final api = MockApiService(latency: Duration.zero);
  final zone = (await api.getZones()).valueOrNull!.first;
  final ring = square(200, dx: -100, dy: -100);
  await api.saveBoundary(zone.id, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
  final ids = [...zone.sensorIds];
  while (ids.length < 3) {
    ids.add((await api.createSensor(deviceId: 'dev_default', name: 'حساس ${ids.length + 1}', kind: SensorKind.moisture)).valueOrNull!.id);
  }
  await api.updateZone(zone.id, sensorIds: ids);
  final plant = (await api.createPlant(const NewPlant(
    nameAr: 'نعناع', kc: 0.9, moistureMin: 40, moistureTarget: 70, nitrogen: 60, phosphorus: 30, potassium: 40,
  ))).valueOrNull!;
  await api.updateZone(zone.id, plantId: plant.id);
  final spots = [(-50.0, 0.0), (50.0, 0.0), (0.0, 60.0)];
  final pump = zone.pumpIds.first;
  await api.saveGeoLayout(GeoLayoutEdit(
    sensors: {for (var i = 0; i < 3; i++) ids[i]: at(spots[i].$1, spots[i].$2)},
    pumps: {pump: at(0, -70)},
  ));
  expect(
    (await api.createElement(zone.id, ElementDraft(kind: ElementKind.sprinkler, center: at(-30, 30), radiusM: 12, flowLpm: 10))).isSuccess,
    isTrue,
  );
  expect(
    (await api.createElement(
      zone.id,
      ElementDraft(
        kind: ElementKind.dripLine,
        points: [at(-80, -40), at(0, -40), at(80, -40)],
        spacingCm: 30,
        emitterLph: 2,
        wetWidthM: 0.4,
      ),
    )).isSuccess,
    isTrue,
  );
  await api.createZone(name: 'مجموعة بلا حدود', areaM2: 5, irrigationType: IrrigationType.drip);
  return api;
}

Future<ReportMapData> _data(MockApiService api, {AerialImage? aerial}) async {
  final field = (await api.getFieldMap()).valueOrNull!;
  final plans = {for (final p in (await api.getIrrigationPlans()).valueOrNull!) p.zoneId: p};
  return ReportMapData(
    zones: [
      for (final z in field.zones)
        if (z.hasBoundary)
          ReportZoneMap(zone: z, plan: plans[z.zoneId], heat: (await api.getMoistureHeatmap(z.zoneId)).valueOrNull),
    ],
    withoutBoundary: [for (final z in field.zones) if (!z.hasBoundary) z.name],
    aerial: aerial,
  );
}

Future<Uint8List> _pdf(MockApiService api, ReportMapData? maps) async {
  final stats = (await api.getStats(StatsRange.daily)).valueOrNull!;
  final built = await ReportService().build(stats: stats, mockMode: true, maps: maps, compress: false);
  return built.valueOrNull!;
}

/// What the PDF would show: every text string of every page, decoded through the font's own ToUnicode table. Works on
/// an uncompressed file (`compress: false`).
String _pdfText(Uint8List bytes) {
  final src = latin1.decode(bytes);
  final objects = <int, String>{
    for (final m in RegExp(r'(\d+) 0 obj(.*?)endobj', dotAll: true).allMatches(src)) int.parse(m.group(1)!): m.group(2)!,
  };
  // glyph id -> text, per font object
  final cmaps = <int, Map<int, String>>{};
  for (final e in objects.entries) {
    final to = RegExp(r'/ToUnicode (\d+) 0 R').firstMatch(e.value);
    if (to == null || !e.value.contains('/Type0')) continue;
    final cmap = objects[int.parse(to.group(1)!)] ?? '';
    final table = <int, String>{};
    String uni(String hex) => String.fromCharCodes([for (var i = 0; i + 4 <= hex.length; i += 4) int.parse(hex.substring(i, i + 4), radix: 16)]);
    for (final block in RegExp(r'beginbfchar(.*?)endbfchar', dotAll: true).allMatches(cmap)) {
      for (final m in RegExp(r'<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>').allMatches(block.group(1)!)) {
        table[int.parse(m.group(1)!, radix: 16)] = uni(m.group(2)!);
      }
    }
    for (final block in RegExp(r'beginbfrange(.*?)endbfrange', dotAll: true).allMatches(cmap)) {
      for (final m in RegExp(r'<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>').allMatches(block.group(1)!)) {
        final lo = int.parse(m.group(1)!, radix: 16), hi = int.parse(m.group(2)!, radix: 16);
        final first = uni(m.group(3)!).runes.first;
        for (var g = lo; g <= hi; g++) {
          table[g] = String.fromCharCode(first + g - lo);
        }
      }
    }
    cmaps[e.key] = table;
  }
  final out = StringBuffer();
  for (final body in objects.values) {
    if (!body.contains(' Tf')) continue;
    int? font;
    for (final m in RegExp(r'/F(\d+) [\d.]+ Tf|\[(.*?)\]\s*TJ|<([0-9A-Fa-f]+)>\s*Tj', dotAll: true).allMatches(body)) {
      if (m.group(1) != null) {
        font = int.parse(m.group(1)!);
        continue;
      }
      final table = cmaps[font];
      if (table == null) continue;
      final hexes = m.group(2) != null
          ? [for (final h in RegExp(r'<([0-9A-Fa-f]+)>').allMatches(m.group(2)!)) h.group(1)!]
          : [m.group(3)!];
      for (final hex in hexes) {
        for (var i = 0; i + 4 <= hex.length; i += 4) {
          out.write(table[int.parse(hex.substring(i, i + 4), radix: 16)] ?? '');
        }
      }
      out.write('\n');
    }
  }
  return out.toString();
}

int _pages(Uint8List bytes) => RegExp(r'/Type\s*/Page(?![a-z])').allMatches(latin1.decode(bytes)).length;

int _images(Uint8List bytes) => RegExp(r'/Subtype\s*/Image').allMatches(latin1.decode(bytes)).length;

bool _arabic(int rune) => (rune >= 0x0600 && rune <= 0x06FF) || (rune >= 0xFB50 && rune <= 0xFDFF) || (rune >= 0xFE70 && rune <= 0xFEFF);

/// The PDF writer prints Arabic as shaped presentation forms, letters reversed inside each word. This folds a printed
/// run back to the plain letters in reading order, so a test can look for real words.
String _plain(String run) {
  const ranges = <(int, int, String)>[
    (0xFE80, 0xFE80, 'ء'), (0xFE81, 0xFE82, 'آ'), (0xFE83, 0xFE84, 'أ'), (0xFE85, 0xFE86, 'ؤ'), (0xFE87, 0xFE88, 'إ'),
    (0xFE89, 0xFE8C, 'ئ'), (0xFE8D, 0xFE8E, 'ا'), (0xFE8F, 0xFE92, 'ب'), (0xFE93, 0xFE94, 'ة'), (0xFE95, 0xFE98, 'ت'),
    (0xFE99, 0xFE9C, 'ث'), (0xFE9D, 0xFEA0, 'ج'), (0xFEA1, 0xFEA4, 'ح'), (0xFEA5, 0xFEA8, 'خ'), (0xFEA9, 0xFEAA, 'د'),
    (0xFEAB, 0xFEAC, 'ذ'), (0xFEAD, 0xFEAE, 'ر'), (0xFEAF, 0xFEB0, 'ز'), (0xFEB1, 0xFEB4, 'س'), (0xFEB5, 0xFEB8, 'ش'),
    (0xFEB9, 0xFEBC, 'ص'), (0xFEBD, 0xFEC0, 'ض'), (0xFEC1, 0xFEC4, 'ط'), (0xFEC5, 0xFEC8, 'ظ'), (0xFEC9, 0xFECC, 'ع'),
    (0xFECD, 0xFED0, 'غ'), (0xFED1, 0xFED4, 'ف'), (0xFED5, 0xFED8, 'ق'), (0xFED9, 0xFEDC, 'ك'), (0xFEDD, 0xFEE0, 'ل'),
    (0xFEE1, 0xFEE4, 'م'), (0xFEE5, 0xFEE8, 'ن'), (0xFEE9, 0xFEEC, 'ه'), (0xFEED, 0xFEEE, 'و'), (0xFEEF, 0xFEF0, 'ى'),
    (0xFEF1, 0xFEF4, 'ي'), (0xFEF5, 0xFEF6, 'لآ'), (0xFEF7, 0xFEF8, 'لأ'), (0xFEF9, 0xFEFA, 'لإ'), (0xFEFB, 0xFEFC, 'لا'),
  ];
  final printed = run.runes.any((r) => r >= 0xFE70 && r <= 0xFEFC);
  final out = StringBuffer();
  for (final r in printed ? run.runes.toList().reversed : run.runes) {
    var done = false;
    for (final (lo, hi, letter) in ranges) {
      if (r >= lo && r <= hi) {
        out.write(letter);
        done = true;
        break;
      }
    }
    if (!done) out.writeCharCode(r);
  }
  return out.toString();
}

/// The words the PDF prints, in order, with punctuation and diacritics stripped.
List<String> _words(String printed) => [
      for (final run in printed.split('\n'))
        if (_plain(run).replaceAll(RegExp('[\u064B-\u0652:،.()%·]'), '').trim().isNotEmpty)
          _plain(run).replaceAll(RegExp('[\u064B-\u0652:،.()%·]'), '').trim(),
    ];

/// True when the words of [phrase] appear one after the other in what the PDF prints.
bool _has(List<String> printed, String phrase) {
  final wanted = [
    for (final w in phrase.split(RegExp(r'\s+')))
      if (w.replaceAll(RegExp('[\u064B-\u0652:،.()%·]'), '').isNotEmpty) w.replaceAll(RegExp('[\u064B-\u0652:،.()%·]'), ''),
  ];
  for (var i = 0; i + wanted.length <= printed.length; i++) {
    var ok = true;
    for (var j = 0; j < wanted.length && ok; j++) {
      ok = printed[i + j] == wanted[j];
    }
    if (ok) return true;
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('projection', () {
    final ring = square(200, dx: -100, dy: -100);

    test('the land fits its frame, north is up, and the scale is one number', () {
      final p = ReportProjection(ring, maxWidth: 500, maxHeight: 300);
      expect(p.width, lessThanOrEqualTo(500 + 1e-6));
      expect(p.height, lessThanOrEqualTo(300 + 1e-6));
      final sw = p.at(ring[0]), se = p.at(ring[1]), nw = p.at(ring[3]);
      expect(se.x - sw.x, closeTo(200 * p.scale, 0.01)); // 200 m east
      expect(nw.y - sw.y, closeTo(200 * p.scale, 0.01)); // 200 m north is up in PDF space
      expect(sw.x, closeTo(p.padding, 0.01));
      expect(sw.y, closeTo(p.padding, 0.01));
      expect(p.metersPerPoint, closeTo(1 / p.scale, 1e-12));
    });

    test('a long thin land still fits, and a tiny plot does too', () {
      final strip = ReportProjection([at(0, 0), at(900, 0), at(900, 4), at(0, 4)]);
      expect(strip.width, lessThanOrEqualTo(500 + 1e-6));
      expect(strip.height, lessThanOrEqualTo(300 + 1e-6));
      final tiny = ReportProjection([at(0, 0), at(2, 0), at(2, 2), at(0, 2)]);
      expect(tiny.width, lessThanOrEqualTo(500 + 1e-6));
      expect(tiny.height, lessThanOrEqualTo(300 + 1e-6));
    });

    test('the scale bar is a round number of metres and no wider than a quarter of the land', () {
      for (final side in [3.0, 12.0, 45.0, 200.0, 1300.0]) {
        final p = ReportProjection([at(0, 0), at(side, 0), at(side, side), at(0, side)]);
        final bar = p.scaleBar();
        final mantissa = bar.meters / math.pow(10, (math.log(bar.meters) / math.ln10).floor());
        expect([1.0, 2.0, 5.0].any((m) => (mantissa - m).abs() < 1e-9), isTrue, reason: '$side: ${bar.meters}');
        expect(bar.points, lessThanOrEqualTo((p.width - 2 * p.padding) * 0.25 + 1e-6));
        expect(bar.points, closeTo(bar.meters * p.scale, 1e-9));
      }
    });
  });

  group('the words of the section', () {
    test('the satellite disclaimer is there, and no sentence carries a raw coordinate', () {
      expect(ReportMapText.notSatellite, 'مخطط مرسوم من بيانات المستخدم، وليس صورة أقمار صناعية.');
      final sentences = [
        ReportMapText.title,
        ReportMapText.notSatellite,
        ReportMapText.advisory,
        ReportMapText.unavailable,
        ReportMapText.scale,
        ReportMapText.aerial,
        ReportMapText.aerialFailed,
        ReportMapText.withoutBoundary(['أ', 'ب']),
        ReportMapText.zoneTitle('الحديقة'),
        ReportMapText.zoneFacts(areaM2: 40000.4, sensors: 3, pumps: 1, unplaced: 2, sprinklers: 1, dripLines: 1),
        ReportMapText.heatUnavailable(null),
      ];
      for (final s in sentences) {
        expect(RegExp(r'\d+\.\d{3,}').hasMatch(s), isFalse, reason: s); // no 33.3152-style numbers
        expect(RegExp('خط (عرض|طول)|latitude|longitude', caseSensitive: false).hasMatch(s), isFalse, reason: s);
      }
    });
  });

  group('the PDF itself', () {
    late MockApiService api;
    setUp(() async => api = await _garden());

    test('without maps the report is the same single document as before', () async {
      final bytes = await _pdf(api, null);
      expect(bytes.length, greaterThan(1000));
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
      expect(_pages(bytes), greaterThanOrEqualTo(1));
      expect(_pdfText(bytes).runes.any(_arabic), isTrue);
    });

    test('with maps: non-empty file, more content, Arabic text, the disclaimer, the key, the scale and the zones', () async {
      final plain = await _pdf(api, null);
      final bytes = await _pdf(api, await _data(api));
      expect(bytes.length, greaterThan(plain.length));
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
      expect(_pages(bytes), greaterThanOrEqualTo(_pages(plain)));
      final text = _pdfText(bytes);
      expect(text.runes.where(_arabic).length, greaterThan(200)); // real Arabic text, not blanks
      final words = _words(text);
      // the line that says this is not a satellite picture, and what the section is
      expect(_has(words, ReportMapText.notSatellite), isTrue);
      expect(_has(words, ReportMapText.title), isTrue);
      expect(_has(words, ReportMapText.advisory), isTrue);
      // the zone, its facts, the scale and the colour key
      expect(_has(words, 'مخطط الحديقة الرئيسية'), isTrue);
      expect(_has(words, 'المساحة التقريبية'), isTrue);
      expect(_has(words, ReportMapText.scale), isTrue);
      for (final item in ['حدود الأرض', 'حساس متصل', 'مضخة تعمل', 'مضخة متوقفة', 'مدى المرشّة', 'خط تقطير', 'جاف', 'جيد', 'رطب']) {
        expect(_has(words, item), isTrue, reason: item);
      }
      // the heat map's own label, and the zone without a boundary named in a clear line
      expect(_has(words, 'تقدير بين نقاط القياس وليس قياساً لكل نقطة'), isTrue);
      expect(_has(words, 'مجموعة بلا حدود'), isTrue);
      expect(_has(words, 'تقدير من مواصفات أدخلها المستخدم'), isTrue);
      // the numbers on the marks: sensors 1, 2, 3 and pump 1 are all there
      expect(text.contains('\n1\n2\n3\n1\n'), isTrue);
      expect(bytes.length - plain.length, greaterThan(2000)); // the map section really drew something
    });

    test('no raw coordinate is printed anywhere in the report', () async {
      // Fixed statistics: the mock's random volumes (e.g. "144.3 لتر") must not look like a leaked coordinate.
      final stats = WeeklyStats(
        range: StatsRange.daily,
        points: const [],
        totalWaterLiters: 100,
        baselineLiters: 200,
        waterSavedLiters: 100,
        fertilizer: const FertilizerSummary(liters: 1, nitrogenGrams: 2, phosphorusGrams: 3, potassiumGrams: 4),
        soil: const SoilSummary(labelAr: 'جيدة', avgMoisture: 50, avgNitrogen: 40, avgPhosphorus: 20, avgPotassium: 30),
        activePlantId: '',
        generatedAt: DateTime(2026, 1, 1),
      );
      final built = await ReportService().build(stats: stats, mockMode: true, maps: await _data(api), compress: false);
      final text = _pdfText(built.valueOrNull!);
      expect(RegExp(r'\d{1,3}\.\d{4,}').hasMatch(text), isFalse); // no 33.3152-style number
      for (final digits in ['33.31', '44.36', '33.3', '44.3']) {
        expect(text.contains(digits), isFalse, reason: digits);
      }
      expect(_words(text).any((w) => w.contains('عرض') && w.contains('خط')), isFalse);
    });

    test('no map tile and no photo enters the PDF unless the user uploaded the photo themselves', () async {
      final bytes = await _pdf(api, await _data(api));
      expect(_images(bytes), 0);
      final photo = AerialImage(
        bytes: await _png(80, 60),
        placement: AerialPlacement.fromCenter(center: baghdad, widthM: 260, heightM: 200, rotationDeg: 20),
      );
      final withPhoto = await _pdf(api, await _data(api, aerial: photo));
      expect(_images(withPhoto), greaterThanOrEqualTo(1));
      expect(withPhoto.length, greaterThan(bytes.length));
    });

    test('a photo that is nowhere near the land is not drawn, and a broken photo never breaks the report', () async {
      final far = AerialImage(
        bytes: await _png(40, 40),
        placement: AerialPlacement.fromCenter(center: at(5000, 5000), widthM: 100, heightM: 100),
      );
      expect(_images(await _pdf(api, await _data(api, aerial: far))), 0);
      final broken = AerialImage(
        bytes: Uint8List.fromList([1, 2, 3, 4]),
        placement: AerialPlacement.fromCenter(center: baghdad, widthM: 260, heightM: 200),
      );
      final bytes = await _pdf(api, await _data(api, aerial: broken));
      expect(bytes.length, greaterThan(1000));
      expect(_images(bytes), 0);
    });

    test('a zone without a boundary is skipped with a clear line, and unavailable data says so', () async {
      final data = await _data(api);
      expect(data.zones, hasLength(1));
      expect(data.withoutBoundary, ['مجموعة بلا حدود']);
      final only = await _pdf(api, const ReportMapData(withoutBoundary: ['س']));
      expect(only.length, greaterThan(1000));
      final unavailable = await _pdf(api, const ReportMapData.unavailable());
      expect(unavailable.length, greaterThan(1000));
      expect(const ReportMapData().isEmpty, isTrue);
      expect(ReportMapBuilder(sectionTitle: (s) => throw StateError(s)).build(const ReportMapData()), isEmpty);
    });

    test('a sensor or pump whose position is outside the land is not drawn, and the report says how many were left out', () async {
      final data = await _data(api);
      final z = data.zones.first.zone;
      final moved = MapZoneItem(
        zoneId: z.zoneId,
        name: z.name,
        layout: z.layout,
        moistureState: z.moistureState,
        alerts: z.alerts,
        criticalAlert: z.criticalAlert,
        emergencyStop: z.emergencyStop,
        boundary: z.boundary,
        sensors: [
          for (final (i, s) in z.sensors.indexed)
            MapSensorItem(id: s.id, name: s.name, online: s.online, x: s.x, y: s.y, geo: i == 0 ? at(5000, 5000) : s.geo),
        ],
        pumps: [
          for (final p in z.pumps) MapPumpItem(id: p.id, name: p.name, kind: p.kind, running: p.running, x: p.x, y: p.y, geo: null),
        ],
      );
      final inside = z.sensors.where((s) => s.geo != null).length - 1;
      final text = _pdfText(await _pdf(api, ReportMapData(zones: [ReportZoneMap(zone: moved, plan: data.zones.first.plan)])));
      final words = _words(text);
      expect(_has(words, 'عناصر بلا موقع حقيقي غير مرسومة'), isTrue);
      expect(_has(words, 'حساسات $inside مضخات 0'), isTrue); // the counts are of what was drawn
      expect(text.contains('\n1\n2\n'), isTrue);
      expect(text.contains('\n1\n2\n3\n'), isFalse); // only two sensor marks, and no pump mark
    });

    test('a heat map that is not available is not drawn: its Arabic reason is printed instead, with no colour key', () async {
      final zone = (await api.getZones()).valueOrNull!.first;
      final small = square(40, dx: -20, dy: -20); // every sensor is now outside the land, so none can be used
      await api.saveBoundary(zone.id, points: small, landType: LandType.farmland, acceptedAreaM2: Geo.measure(small).areaM2);
      final data = await _data(api);
      expect(data.zones.first.heat!.available, isFalse);
      final words = _words(_pdfText(await _pdf(api, data)));
      expect(_has(words, ReportMapText.heatUnavailable('تحتاج حساسين على الأقل بمواقع حقيقية.')), isTrue);
      expect(_has(words, 'تقدير بين نقاط القياس وليس قياساً لكل نقطة'), isFalse);
      expect(_has(words, 'جاف'), isFalse);
    });
  });

  group('the report gets its maps from read-only calls', () {
    test('exportReport passes the boundary zones, the plans, the heat maps and the aerial photo to the report', () async {
      final api = await _garden();
      final reports = _CapturingReports();
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        reports: reports,
        apiFactory: (settings, store) => api,
      );
      final stats = StatsProvider(locator);
      await stats.load();
      final photo = AerialImage(
        bytes: await _png(10, 10),
        placement: AerialPlacement.fromCenter(center: baghdad, widthM: 100, heightM: 100),
      );
      final result = await stats.exportReport(share: true, aerial: photo);
      expect(result.isSuccess, isTrue);
      final maps = reports.maps!;
      expect(maps.zones, hasLength(1));
      expect(maps.zones.first.plan!.elements, hasLength(2));
      expect(maps.zones.first.heat!.available, isTrue);
      expect(maps.withoutBoundary, ['مجموعة بلا حدود']);
      expect(maps.aerial, same(photo));
      stats.dispose();
    });

    test('a failing map call leaves a clear line in the report instead of failing it', () async {
      final api = _NoMap();
      final reports = _CapturingReports();
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        reports: reports,
        apiFactory: (settings, store) => api,
      );
      final stats = StatsProvider(locator);
      await stats.load();
      final result = await stats.exportReport(share: false);
      expect(result.isSuccess, isTrue);
      expect(reports.maps!.unavailable, isTrue);
      stats.dispose();
    });

    test('building the report changes no pump, no mode and no decision', () async {
      final api = await _garden();
      final before = (await api.getStatus()).valueOrNull!;
      await _pdf(api, await _data(api));
      final after = (await api.getStatus()).valueOrNull!;
      expect(after.water.running, before.water.running);
      expect(after.water.maxRunSeconds, before.water.maxRunSeconds);
      expect(after.autoMode, before.autoMode);
      expect(after.aiDecision.code, before.aiDecision.code);
    });

    test('the map section never touches pumps or the AI advisor (checked on the source)', () {
      final map = File('lib/services/report_map.dart').readAsStringSync();
      final imports = RegExp(r"^import '([^']+)';", multiLine: true).allMatches(map).map((m) => m.group(1)!).toList();
      expect(imports.where((i) => i.contains('api_service') || i.contains('ai_advice') || i.contains('provider')), isEmpty);
      expect(RegExp(r'setPump|stopAllPumps|setAutoMode|saveGeoLayout|getReportSummary|tile|http', caseSensitive: false).hasMatch(map.replaceAll(RegExp(r'//.*'), '')), isFalse);
      final stats = File('lib/providers/stats_provider.dart').readAsStringSync();
      // The AI paragraph is asked for with the range only: no map, no geometry, no coordinates.
      expect(stats.contains('getReportSummary(data.range)'), isTrue);
      expect(RegExp(r'getReportSummary\([^)]*(maps|aerial|zone)').hasMatch(stats), isFalse);
    });
  });

  group('"my location" on the real map', () {
    late MockApiService mock;

    Future<FixedLocationService> boot(WidgetTester tester, {String? failure}) async {
      tester.view.physicalSize = const Size(1080, 6000);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      final location = FixedLocationService((latitude: 33.3152, longitude: 44.3661), failure);
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        deviceLocation: location,
        apiFactory: (settings, store) => mock = MockApiService(latency: Duration.zero),
        tileProviderFactory: (health) => FakeTiles(health, Tiles.good),
      );
      final settings = SettingsProvider(locator);
      await settings.load();
      await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      final zone = (await mock.getZones()).valueOrNull!.first;
      final ring = square(200, dx: -100, dy: -100);
      await mock.saveBoundary(zone.id, points: ring, landType: LandType.farmland, acceptedAreaM2: Geo.measure(ring).areaM2);
      await tester.tap(find.text('الخريطة').last);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.pump(const Duration(seconds: 6));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      return location;
    }

    Future<void> settle(WidgetTester tester, [int n = 5]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    testWidgets('the button is there, nothing is asked on opening the screen, and a press shows a dot and the privacy note', (tester) async {
      final location = await boot(tester);
      expect(find.byKey(const ValueKey('my-location')), findsOneWidget);
      expect(find.text('موقعي الحالي'), findsOneWidget);
      expect(location.locateCalls, 0); // permission is asked at the press, never on opening
      expect(find.byKey(const ValueKey('my-location-dot')), findsNothing);
      final before = (await mock.getLocation()).valueOrNull!;
      await tester.tap(find.byKey(const ValueKey('my-location')));
      await settle(tester);
      expect(location.locateCalls, 1);
      expect(find.byKey(const ValueKey('my-location-dot')), findsOneWidget);
      expect(find.byKey(const ValueKey('my-location-note')), findsOneWidget);
      expect(find.textContaining('لا تُحفظ ولا تُسجَّل ولا تُرسل'), findsOneWidget);
      // the position stays on the device: the system's own location is exactly what it was
      final after = (await mock.getLocation()).valueOrNull!;
      expect(after.latitude, before.latitude);
      expect(after.longitude, before.longitude);
      expect(after.name, before.name);
      await tester.tap(find.byKey(const ValueKey('my-location-hide')));
      await settle(tester, 2);
      expect(find.byKey(const ValueKey('my-location-dot')), findsNothing);
      expect(find.byKey(const ValueKey('my-location-note')), findsNothing);
    });

    testWidgets('the dot sits where the device is: the camera moves to it', (tester) async {
      await boot(tester);
      await tester.tap(find.byKey(const ValueKey('my-location')));
      await settle(tester);
      final dot = tester.getCenter(find.byKey(const ValueKey('my-location-dot')));
      final box = tester.getRect(find.byKey(const ValueKey('real-map')));
      expect((dot - box.center).distance, lessThan(2)); // the camera moved to the fix, so the dot is in the middle
    });

    for (final message in [
      'لم يتم السماح بالوصول إلى الموقع، فلا يمكن عرض موقعك على الخريطة.',
      'خدمة الموقع متوقفة على هذا الجهاز. فعّلها من الإعدادات ثم أعد المحاولة.',
      'تعذّر جلب موقعك الآن. تأكد من تفعيل الموقع وحاول مرة أخرى.',
    ]) {
      testWidgets('a refusal or failure shows its Arabic message and no dot: $message', (tester) async {
        final location = await boot(tester, failure: message);
        await tester.tap(find.byKey(const ValueKey('my-location')));
        await settle(tester, 3);
        expect(location.locateCalls, 1);
        expect(find.text(message), findsOneWidget);
        expect(find.byKey(const ValueKey('my-location-dot')), findsNothing);
        await tester.pump(const Duration(seconds: 8));
      });
    }

    test('the web message names localhost and HTTPS, and the service never logs or stores a position (source check)', () {
      expect(locationWebHint, contains('localhost'));
      expect(locationWebHint, contains('HTTPS'));
      final source = File('lib/services/device_location_service.dart').readAsStringSync();
      final locate = source.substring(source.indexOf('Future<Result<({double latitude, double longitude})>> locate() async {'));
      expect(locate.contains('debugPrint'), isFalse);
      expect(locate.contains('print('), isFalse);
      expect(locate.contains('setLocation'), isFalse);
      final map = File('lib/widgets/real_map_view.dart').readAsStringSync();
      final handler = map.substring(map.indexOf('Future<void> _locateMe()'), map.indexOf('void dispose()'));
      expect(handler.contains('setLocation'), isFalse);
      expect(handler.contains('api.'), isFalse);
      expect(handler.contains('SharedPreferences'), isFalse);
    });
  });
}

class _CapturingReports extends ReportService {
  ReportMapData? maps;

  @override
  Future<Result<Uint8List>> build({
    required WeeklyStats stats,
    Plant? plant,
    required bool mockMode,
    summary,
    DateTime? now,
    ReportMapData? maps,
    bool compress = true,
  }) async {
    this.maps = maps;
    return Result.success(Uint8List.fromList([37, 80, 68, 70]));
  }

  @override
  Future<Result<void>> share(Uint8List bytes, String filename) async => const Result.success(null);

  @override
  Future<Result<void>> printOrSave(Uint8List bytes, String filename) async => const Result.success(null);
}

class _NoMap extends MockApiService {
  _NoMap() : super(latency: Duration.zero);

  @override
  Future<Result<FieldMap>> getFieldMap() async => Result.failure(AppException.invalidResponse());
}
