import 'dart:math';
import 'dart:ui' show Offset, Rect;

import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/map_geometry.dart';
import '../core/geo.dart';
import '../core/result.dart';
import '../models/ai_advice.dart';
import '../models/alert.dart';
import '../models/boundary.dart';
import '../models/device.dart';
import '../models/device_status.dart';
import '../models/field_map.dart';
import '../models/irrigation_advice.dart';
import '../models/irrigation_elements.dart';
import '../models/moisture_heatmap.dart';
import '../models/operation.dart';
import '../models/irrigation_status.dart';
import '../models/overview.dart';
import '../models/plant.dart';
import '../models/scan_result.dart';
import '../models/sensor_reading.dart';
import '../models/weather_info.dart';
import '../models/weekly_stats.dart';
import '../models/zone.dart';
import 'api_service.dart';
import 'irrigation_timing.dart';

/// Pump limits — identical to backend/rules.py so mock mode behaves like the real system.
class MockPumpSpec {
  const MockPumpSpec(this.maxRunSeconds, this.cooldownSeconds, this.flowLitersPerMinute, this.dailyCapLiters);

  final int maxRunSeconds;
  final int cooldownSeconds;
  final double flowLitersPerMinute;
  final double dailyCapLiters;
}

const Map<PumpType, MockPumpSpec> mockPumpSpecs = {
  PumpType.water: MockPumpSpec(600, 300, 12.0, 300.0),
  PumpType.fertilizer: MockPumpSpec(120, 1800, 0.5, 3.0),
};

const double _baselineDailyLiters = 240;
const double _reservoirMinLevel = 15;
const int _weekDays = 7; // the totals of cards, status and statistics always cover the last 7 days
const List<double> _npkGramsPerLiter = [20, 10, 15];
const List<String> _weekdaysAr = ['الاثنين', 'الثلاثاء', 'الأربعاء', 'الخميس', 'الجمعة', 'السبت', 'الأحد'];
const String _mainDeviceId = 'dev_default';
const String _noAiYet = 'الري التلقائي متوقف. يمكنك تفعيله من تفاصيل المجموعة.';

class _PumpRuntime {
  bool running = false;
  DateTime? startedAt;
  DateTime? deadline;
  String deadlineReason = 'max_runtime';
  DateTime? accountedUntil;
  DateTime? lastStoppedAt;
  String? lastStopReason;
  double dailyUsed = 0;
  DateTime? day;
}

class _Day {
  double water = 0;
  double fertilizer = 0;
  bool estimated = false;
  double moistureSum = 0;
  double nSum = 0;
  double pSum = 0;
  double kSum = 0;
  int samples = 0;
}

class _MDevice {
  _MDevice(this.id, this.name, {this.paired = true});

  final String id;
  String name;
  bool paired;
  String? code;
  DateTime? pairAt; // the simulated hardware pairs by itself at this time
}

class _MSensor {
  _MSensor(this.id, this.deviceId, this.name, this.kind, this.zoneId);

  final int id;
  final String deviceId;
  String name;
  SensorKind kind;
  int? zoneId;
  Offset? pos; // inside the zone's rectangle (fractions), drawn for [posZone]
  int? posZone;
  GeoPoint? geo; // real position on the land, shown only while inside its zone's boundary
}

class _MElement {
  _MElement(this.id, this.zoneId, this.kind);

  final int id;
  final int zoneId;
  final ElementKind kind;
  GeoPoint? center;
  double? radiusM;
  double? flowLpm;
  List<GeoPoint>? points;
  double? spacingCm;
  double? emitterLph;
  double? wetWidthM;
}

class _MPump {
  _MPump(this.id, this.deviceId, this.name, this.kind, this.flowLpm, this.zoneId);

  final int id;
  final String deviceId;
  String name;
  final PumpType kind;
  double? flowLpm;
  int? zoneId;
  Offset? pos;
  int? posZone;
  GeoPoint? geo;
  final _PumpRuntime rt = _PumpRuntime();
}

class _MZone {
  _MZone(this.id, this.name, this.createdAt);

  final int id;
  String name;
  final DateTime createdAt;
  String? plantId;
  double areaM2 = 0;
  IrrigationType irrigationType = IrrigationType.drip;
  bool auto = false;
  ZoneLocation? location;
  bool notifications = true;
  Rect? layout; // the zone's rectangle on the field map (fractions 0..1), display only
  DateTime? emergencyAt; // when this zone's emergency stop was last pressed
  List<GeoPoint>? boundary; // the land drawn on a real map, display and estimates only
  LandType? landType;
  double? boundaryArea;
  GeoPoint? boundaryCenter;

  // This zone's own simulated soil and tank.
  double moisture = 52;
  double n = 38;
  double p = 24;
  double k = 33;
  double soilTemp = 24;
  double reservoir = 85;
  double battery = 95;
  int rssi = -58;

  String aiText = _noAiYet;
  String aiCode = 'auto_off';
  DateTime? aiAt;
  final Map<DateTime, _Day> days = {};
}

/// In-app simulation of the whole backend. Used when "mock mode" is on, so the
/// app can be demonstrated with no server and no hardware. It has the same
/// model as the real system: devices own sensors and pumps, zones group them,
/// every zone has its own plant, soil, AI decision, statistics and alerts.
class MockApiService implements IrrigationApi {
  MockApiService({
    DateTime Function()? clock,
    Random? random,
    this.latency = const Duration(milliseconds: 250),
  })  : _clock = clock ?? DateTime.now,
        _rng = random ?? Random(7) {
    _lastTick = _clock();
    _setSimulatedTime(_clock(), 5);
    _seed();
  }

  final DateTime Function() _clock;
  final Random _rng;
  final Duration latency;

  late DateTime _lastTick;
  DateTime? _rebootUntil;
  bool _weatherSync = true;

  // The simulated place, weather and wall clock that the irrigation timing rules run on. It starts at
  // 05:00 on a mild day in Baghdad (inside the preferred window) and moves with the mock clock.
  AppLocation _location = const AppLocation(latitude: 33.3152, longitude: 44.3661, isDefault: true);
  MockWeather _weather = MockWeather.mild;
  late DateTime _simBase;
  late DateTime _simSetAt;

  final Map<String, _MDevice> _devices = {};
  final Map<int, _MSensor> _sensors = {};
  final Map<int, _MPump> _pumps = {};
  final Map<int, _MZone> _zones = {};
  DateTime? _emergencyAllAt;
  final Map<String, Plant> _plants = {}; // the user's plants (a used template is copied here)
  final List<Alert> _alerts = [];
  final List<OperationEvent> _ops = []; // the operations log, like the server's (no IP, key or coordinate)

  void _logOp(OperationKind kind, String action, String message, {int? zoneId, String result = 'ok', String actor = 'user'}) {
    _ops.add(OperationEvent(
      ts: _clock(),
      zoneId: zoneId,
      zoneName: zoneId == null ? null : _zones[zoneId]?.name,
      kind: kind,
      action: action,
      result: result,
      actor: actor,
      messageAr: message,
    ));
    if (_ops.length > 2000) _ops.removeRange(0, _ops.length - 2000);
  }
  int _deviceSeq = 0;
  int _sensorSeq = 0;
  int _pumpSeq = 0;
  int _zoneSeq = 0;
  int _plantSeq = 0;
  int _alertSeq = 0;

  static const List<Plant> _templates = [
    Plant(
      id: 'bermuda',
      nameAr: 'ثيل',
      nameEn: 'Bermuda Grass',
      scientificName: 'Cynodon dactylon',
      moistureMin: 35,
      moistureTarget: 55,
      nitrogen: 45,
      phosphorus: 20,
      potassium: 35,
      descriptionAr: 'عشب متحمل للحرارة والجفاف، يحتاج نيتروجين عالياً للحفاظ على اللون الأخضر.',
    ),
    Plant(
      id: 'jasmine',
      nameAr: 'ياس',
      nameEn: 'Jasmine',
      scientificName: 'Jasminum sambac',
      moistureMin: 40,
      moistureTarget: 60,
      nitrogen: 35,
      phosphorus: 30,
      potassium: 40,
      descriptionAr: 'شجيرة عطرية تفضل تربة رطبة جيدة التصريف، ويحتاج الإزهار إلى البوتاسيوم.',
    ),
    Plant(
      id: 'damask_rose',
      nameAr: 'ورد جوري',
      nameEn: 'Damask Rose',
      scientificName: 'Rosa × damascena',
      moistureMin: 45,
      moistureTarget: 65,
      nitrogen: 40,
      phosphorus: 45,
      potassium: 50,
      descriptionAr: 'ورد عطري يحتاج رطوبة منتظمة وفسفوراً وبوتاسيوم عاليين لتكوين الأزهار.',
    ),
  ];

  @override
  bool get isMock => true;

  // ---------------------------------------------------------------- simulated environment (mock only)

  /// Sets the simulated local time of the current location to [hour]:00 on the calendar day of [day].
  void _setSimulatedTime(DateTime day, int hour) {
    _simBase = DateTime.utc(day.year, day.month, day.day, hour).subtract(estimatedOffset(_location.longitude));
    _simSetAt = _clock();
  }

  /// The simulated instant (UTC) the timing rules judge.
  DateTime _simNow() => _simBase.add(_clock().difference(_simSetAt));

  /// Demo switch: a weather scenario, with the place and season that fit it.
  void setWeatherScenario(MockWeather scenario) {
    final hour = _simNow().add(estimatedOffset(_location.longitude)).hour;
    _weather = scenario;
    switch (scenario) {
      case MockWeather.hotSummer:
        _location = const AppLocation(latitude: 33.3152, longitude: 44.3661, name: 'بغداد');
        _setSimulatedTime(DateTime(2026, 7, 15), hour);
      case MockWeather.freezingWinter:
        _location = const AppLocation(latitude: 55.7558, longitude: 37.6173, name: 'موسكو');
        _setSimulatedTime(DateTime(2026, 1, 15), hour);
      case MockWeather.coolDay:
        _location = const AppLocation(latitude: 33.3152, longitude: 44.3661, name: 'بغداد');
        _setSimulatedTime(DateTime(2026, 12, 15), hour);
      case MockWeather.mild || MockWeather.rain || MockWeather.windy:
        _location = const AppLocation(latitude: 33.3152, longitude: 44.3661, name: 'بغداد');
        _setSimulatedTime(DateTime(2026, 5, 10), hour);
    }
  }

  MockWeather get weatherScenario => _weather;

  /// Demo switch: moves the simulated wall clock to [hour]:00 of the same day.
  void setSimulatedHour(int hour) {
    final local = _simNow().add(estimatedOffset(_location.longitude));
    _setSimulatedTime(local, hour);
  }

  int get simulatedHour => _simNow().add(estimatedOffset(_location.longitude)).hour;

  IrrigationAdvice _adviceOf(_MZone z) {
    final place = z.location;
    final latitude = place?.latitude ?? _location.latitude;
    final longitude = place?.longitude ?? _location.longitude;
    final plant = _plantById(z.plantId);
    return computeIrrigationAdvice(
      zoneId: z.id,
      latitude: latitude,
      longitude: longitude,
      irrigationType: z.irrigationType,
      now: _simNow(),
      weather: _weatherSync ? _weather : null,
      moisture: _sensorsOf(z.id).isEmpty ? null : z.moisture,
      moistureMin: plant?.moistureMin,
      sensorSoilC: _sensorsOf(z.id).isEmpty ? null : z.soilTemp,
      weatherMessage: _weatherSync ? null : 'مزامنة الطقس متوقفة، التوقيت تقديري من موقع الشمس.',
    );
  }

  // ---------------------------------------------------------------- seed

  /// The same first-run setup as the backend: one main device, one zone with a sensor and both pumps.
  void _seed() {
    _devices[_mainDeviceId] = _MDevice(_mainDeviceId, 'الجهاز الرئيسي');
    final zone = _MZone(++_zoneSeq, 'الحديقة الرئيسية', _clock())
      ..battery = 18
      ..plantId = _ensurePlant('bermuda')!.id;
    _zones[zone.id] = zone;
    _sensors[++_sensorSeq] = _MSensor(_sensorSeq, _mainDeviceId, 'حساس التربة الرئيسي', SensorKind.moisture, zone.id);
    _pumps[++_pumpSeq] = _MPump(_pumpSeq, _mainDeviceId, PumpType.water.labelAr, PumpType.water, null, zone.id);
    _pumps[++_pumpSeq] = _MPump(_pumpSeq, _mainDeviceId, PumpType.fertilizer.labelAr, PumpType.fertilizer, null, zone.id);
    _seedHistory(zone);
    _raiseAlert(
      zone.id,
      AlertType.lowBattery,
      AlertSeverity.warning,
      'بطارية الجهاز منخفضة (18%). يرجى الشحن أو الاستبدال. (تنبيه تجريبي في وضع المحاكاة)',
    );
  }

  static DateTime _dateOnly(DateTime t) => DateTime(t.year, t.month, t.day);

  _Day _dayStats(_MZone z, DateTime t) => z.days.putIfAbsent(_dateOnly(t), _Day.new);

  /// 56 days of history for the main zone. A day never exceeds the daily caps of the zone's pumps.
  void _seedHistory(_MZone zone) {
    final today = _dateOnly(_clock());
    final waterCap = mockPumpSpecs[PumpType.water]!.dailyCapLiters;
    final fertCap = mockPumpSpecs[PumpType.fertilizer]!.dailyCapLiters;
    for (var i = 56; i >= 1; i--) {
      final day = _dayStats(zone, today.subtract(Duration(days: i)));
      day.water = min(80 + _rng.nextDouble() * 130, waterCap);
      day.fertilizer = _rng.nextDouble() < 0.4 ? min(0.5 + _rng.nextDouble() * 2, fertCap) : 0;
      day.estimated = true;
      day.samples = 24;
      day.moistureSum = (40 + _rng.nextDouble() * 20) * 24;
      day.nSum = (30 + _rng.nextDouble() * 20) * 24;
      day.pSum = (18 + _rng.nextDouble() * 17) * 24;
      day.kSum = (25 + _rng.nextDouble() * 20) * 24;
    }
  }

  // ---------------------------------------------------------------- lookups

  _MZone? _zoneOrMain(int? zoneId) => zoneId == null ? _zones.values.firstOrNull : _zones[zoneId];

  List<_MSensor> _sensorsOf(int zoneId) => _sensors.values.where((s) => s.zoneId == zoneId).toList();

  List<_MPump> _pumpsOf(int zoneId, [PumpType? kind]) =>
      _pumps.values.where((p) => p.zoneId == zoneId && (kind == null || p.kind == kind)).toList();

  /// The zone's device: the one of its first sensor, else of its first pump.
  String? _deviceIdOf(_MZone z) {
    final sensors = _sensorsOf(z.id);
    if (sensors.isNotEmpty) return sensors.first.deviceId;
    final pumps = _pumpsOf(z.id);
    return pumps.isEmpty ? null : pumps.first.deviceId;
  }

  Plant? _plantById(String? id) {
    if (id == null) return null;
    final own = _plants[id];
    if (own != null) return own;
    for (final t in _templates) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// A plant of the user, or a template copied into the user's plants on first use (its Kc stays empty).
  Plant? _ensurePlant(String id) {
    final existing = _plants[id];
    if (existing != null) return existing;
    for (final t in _templates) {
      if (t.id == id) return _plants[id] = t;
    }
    return null;
  }

  Zone _zoneModel(_MZone z) => Zone(
        id: z.id,
        name: z.name,
        plantId: z.plantId,
        sensorIds: [for (final s in _sensorsOf(z.id)) s.id],
        pumpIds: [for (final p in _pumpsOf(z.id)) p.id],
        areaM2: z.areaM2,
        irrigationType: z.irrigationType,
        autoMode: z.auto,
        location: z.location,
        notificationsEnabled: z.notifications,
        boundary: z.boundary == null
            ? null
            : BoundaryInfo(
                points: z.boundary!,
                landType: z.landType ?? LandType.other,
                areaM2: z.boundaryArea ?? z.areaM2,
                center: z.boundaryCenter ?? z.boundary!.first,
              ),
      );

  // ---------------------------------------------------------------- simulation

  bool _online(DateTime now) => _rebootUntil == null || !now.isBefore(_rebootUntil!);

  MockPumpSpec _spec(_MPump p) {
    final base = mockPumpSpecs[p.kind]!;
    final flow = p.flowLpm;
    return flow == null ? base : MockPumpSpec(base.maxRunSeconds, base.cooldownSeconds, flow, base.dailyCapLiters);
  }

  void _rollDay(_PumpRuntime rt, DateTime now) {
    final today = _dateOnly(now);
    if (rt.day != today) {
      rt.day = today;
      rt.dailyUsed = 0;
    }
  }

  double _cooldownRemaining(_MPump pump, DateTime now) {
    final rt = pump.rt;
    if (rt.running || rt.lastStoppedAt == null) return 0;
    final elapsed = now.difference(rt.lastStoppedAt!).inMilliseconds / 1000;
    return max(0, _spec(pump).cooldownSeconds - elapsed);
  }

  void _stopRuntime(_PumpRuntime rt, DateTime at, String reason) {
    rt
      ..running = false
      ..lastStoppedAt = at
      ..lastStopReason = reason
      ..startedAt = null
      ..deadline = null
      ..accountedUntil = null;
  }

  /// Books the water a running pump moved since the last tick into its zone's day. Returns run seconds per zone.
  ({Map<int, double> water, Map<int, double> fertilizer}) _accountPumps(DateTime now) {
    final water = <int, double>{};
    final fertilizer = <int, double>{};
    for (final pump in _pumps.values) {
      final rt = pump.rt;
      final spec = _spec(pump);
      _rollDay(rt, now);
      if (!rt.running) continue;
      final end = now.isBefore(rt.deadline!) ? now : rt.deadline!;
      final dt = max(0, end.difference(rt.accountedUntil!).inMilliseconds / 1000).toDouble();
      // Never book more than what is left of the pump's daily cap, so a zone's week stays under caps x 7.
      final liters = min(spec.flowLitersPerMinute * dt / 60, max(0.0, spec.dailyCapLiters - rt.dailyUsed));
      rt.dailyUsed += liters;
      rt.accountedUntil = end;
      final zoneId = pump.zoneId;
      if (zoneId != null) {
        final seconds = pump.kind == PumpType.water ? water : fertilizer;
        seconds[zoneId] = (seconds[zoneId] ?? 0) + dt;
        final day = _dayStats(_zones[zoneId]!, now);
        if (pump.kind == PumpType.water) {
          day.water += liters;
        } else {
          day.fertilizer += liters;
        }
        if (pump.flowLpm == null) day.estimated = true;
      }
      if (!now.isBefore(rt.deadline!)) _stopRuntime(rt, rt.deadline!, rt.deadlineReason);
    }
    return (water: water, fertilizer: fertilizer);
  }

  void _stopPump(_MPump pump, DateTime now, String reason) {
    if (pump.rt.running) _stopRuntime(pump.rt, now, reason);
  }

  void _advance() {
    final now = _clock();
    final dt = max(0, now.difference(_lastTick).inMilliseconds / 1000).toDouble();
    _lastTick = now;
    final ran = _accountPumps(now);

    for (final zone in _zones.values) {
      final waterSeconds = ran.water[zone.id] ?? 0;
      final fertSeconds = ran.fertilizer[zone.id] ?? 0;
      double noise(double amp) => (_rng.nextDouble() * 2 - 1) * amp;
      final dry = (0.02 + max(0, zone.soilTemp - 25) * 0.002) * dt;
      zone.moisture = (zone.moisture - dry + 0.3 * waterSeconds + noise(0.25)).clamp(5, 98).toDouble();
      zone.reservoir =
          (zone.reservoir - 0.06 * waterSeconds + 0.01 * max(0, dt - waterSeconds)).clamp(0, 100).toDouble();
      zone.n = (zone.n - 0.001 * dt + 0.25 * fertSeconds + noise(0.3)).clamp(1, 400).toDouble();
      zone.p = (zone.p - 0.001 * dt + 0.12 * fertSeconds + noise(0.3)).clamp(1, 400).toDouble();
      zone.k = (zone.k - 0.001 * dt + 0.18 * fertSeconds + noise(0.3)).clamp(1, 400).toDouble();
      zone.soilTemp = (zone.soilTemp + noise(0.05)).clamp(15, 42).toDouble();
      zone.rssi = (zone.rssi + _rng.nextInt(5) - 2).clamp(-85, -40);

      // Only a zone with a sensor produces readings (and so soil statistics).
      if (_sensorsOf(zone.id).isNotEmpty) {
        _dayStats(zone, now)
          ..moistureSum += zone.moisture
          ..nSum += zone.n
          ..pSum += zone.p
          ..kSum += zone.k
          ..samples += 1;
      }
    }

    if (!_online(now)) {
      for (final pump in _pumps.values) {
        _stopPump(pump, now, 'device_offline');
      }
    }
    for (final zone in _zones.values) {
      if (zone.auto) _runAi(zone, now);
    }
  }

  void _setAi(_MZone z, String code, String text, DateTime now) {
    const passive = {'moisture_ok', 'irrigating'};
    if (passive.contains(code) &&
        !passive.contains(z.aiCode) &&
        z.aiAt != null &&
        now.difference(z.aiAt!).inSeconds < 60) {
      return;
    }
    if (code != z.aiCode || text != z.aiText) {
      z.aiCode = code;
      z.aiText = text;
      z.aiAt = now;
      _logOp(OperationKind.decision, code, text, zoneId: z.id, actor: 'ai');
    }
  }

  /// Starts the first pump of [pumps] that may start. Returns null on success, else the first refusal.
  AppException? _startFirst(List<_MPump> pumps, DateTime now) {
    AppException? refusal;
    for (final pump in pumps) {
      if (pump.rt.running) return null;
      final check = _checkStart(pump, now);
      if (check == null) {
        _start(pump, now);
        return null;
      }
      refusal ??= check;
    }
    return refusal;
  }

  void _runAi(_MZone z, DateTime now) {
    final plant = _plantById(z.plantId);
    if (plant == null) {
      _setAi(z, 'no_plant', 'اختر نباتاً لهذه المجموعة ليعمل الري التلقائي.', now);
      return;
    }
    if (_sensorsOf(z.id).isEmpty) {
      _setAi(z, 'no_data', 'لا توجد قراءات من حساسات هذه المجموعة بعد.', now);
      return;
    }
    if (!_online(now)) {
      _setAi(z, 'device_offline', 'الجهاز غير متصل، تم إيقاف الري التلقائي مؤقتاً.', now);
      return;
    }
    final advice = _adviceOf(z);
    final waterPumps = _pumpsOf(z.id, PumpType.water);
    final fertPumps = _pumpsOf(z.id, PumpType.fertilizer);

    if (advice.frostBlocked) {
      final running = [...waterPumps, ...fertPumps].where((p) => p.rt.running).toList();
      for (final p in running) {
        _stopPump(p, now, 'ai_frost_block');
      }
      if (running.isNotEmpty) {
        _setAi(z, 'frost_block', 'تم إيقاف الري: ${advice.reasonAr}', now);
        return;
      }
    }
    if (waterPumps.any((p) => p.rt.running)) {
      if (z.moisture >= plant.moistureTarget) {
        for (final p in waterPumps) {
          _stopPump(p, now, 'ai_target_reached');
        }
        _setAi(z, 'target_reached', 'تم الوصول إلى الرطوبة المستهدفة (${z.moisture.round()}%)، تم إيقاف الري.', now);
      } else {
        _setAi(z, 'irrigating',
            'جاري الري حتى تصل الرطوبة إلى ${plant.moistureTarget.round()}% (الحالية ${z.moisture.round()}%).', now);
      }
      return;
    }
    if (z.moisture < plant.moistureMin) {
      if (advice.frostBlocked) {
        _setAi(z, 'frost_block', 'تم منع الري: ${advice.reasonAr}', now);
        return;
      }
      if (!advice.allowedNow && !advice.criticalOverride) {
        final code = switch (advice.reasonCode) {
          'rain_postponed' => 'rain_postponed',
          'wind_postponed' => 'wind_postponed',
          _ => 'timing_postponed',
        };
        _setAi(z, code, 'تم تأجيل الري: ${advice.reasonAr}', now);
        return;
      }
      final override = !advice.allowedNow ? ' الرطوبة حرجة فتم تجاوز وقت الري المفضل.' : '';
      final text =
          'رطوبة التربة ${z.moisture.round()}% أقل من الحد الأدنى ${plant.moistureMin.round()}%، تم بدء الري.$override';
      if (waterPumps.isEmpty) {
        _setAi(z, 'irrigation_started_no_pump', '$text (لا توجد ${PumpType.water.labelAr} في هذه المجموعة)', now);
        return;
      }
      final refusal = _startFirst(waterPumps, now);
      _setAi(z, refusal == null ? 'irrigation_started' : 'irrigation_started_blocked',
          refusal == null ? text : '$text لكن تم المنع: ${refusal.message}', now);
      return;
    }
    final deficits = <String>[
      if (z.n < plant.nitrogen * 0.8) 'النيتروجين',
      if (z.p < plant.phosphorus * 0.8) 'الفسفور',
      if (z.k < plant.potassium * 0.8) 'البوتاسيوم',
    ];
    if (deficits.isNotEmpty && !fertPumps.any((p) => p.rt.running)) {
      final names = deficits.join('، ');
      if (!advice.allowedNow) {
        _setAi(z, 'fertilizer_postponed', 'نقص في $names، تم تأجيل التسميد: ${advice.reasonAr}', now);
        return;
      }
      if (fertPumps.isEmpty) {
        _setAi(z, 'fertilizer_started_no_pump', 'نقص في $names (لا توجد ${PumpType.fertilizer.labelAr} في هذه المجموعة)', now);
        return;
      }
      final refusal = _startFirst(fertPumps, now);
      _setAi(z, refusal == null ? 'fertilizer_started' : 'fertilizer_started_blocked',
          refusal == null ? 'نقص في $names، تم تشغيل مضخة السماد.' : 'نقص في $names لكن تم المنع: ${refusal.message}', now);
      return;
    }
    _setAi(z, 'moisture_ok', 'الرطوبة ضمن المجال المناسب (${z.moisture.round()}%)، لا حاجة للري حالياً.', now);
  }

  /// Returns null when the start is allowed, otherwise the refusal.
  AppException? _checkStart(_MPump pump, DateTime now) {
    final rt = pump.rt;
    final spec = _spec(pump);
    _rollDay(rt, now);
    AppException refuse(String code, String message, [int? retry]) =>
        AppException(AppErrorType.refused, message, code: code, statusCode: 409, retryAfterSeconds: retry);
    if (!_online(now)) {
      return refuse('device_offline', 'الجهاز غير متصل، لا يمكن تشغيل المضخات حتى يعود الاتصال.');
    }
    if (rt.running) return null;
    final label = pump.kind.labelAr;
    final cooldown = _cooldownRemaining(pump, now);
    if (cooldown > 0) {
      return refuse(
        'cooldown_active',
        '$label في فترة التبريد، يمكن التشغيل بعد ${_fmtDuration(cooldown)}.',
        cooldown.ceil(),
      );
    }
    if (spec.dailyCapLiters - rt.dailyUsed <= 0.05) {
      return refuse(
        'daily_cap_reached',
        'تم بلوغ الحد اليومي لـ$label (${_fmtNum(spec.dailyCapLiters)} لتر). يُعاد ضبط الحد في منتصف الليل.',
      );
    }
    final zone = pump.zoneId == null ? null : _zones[pump.zoneId];
    if (pump.kind == PumpType.water && zone != null && _sensorsOf(zone.id).isNotEmpty && zone.reservoir < _reservoirMinLevel) {
      return refuse(
        'reservoir_low',
        'مستوى الخزان منخفض (${zone.reservoir.round()}%). تم منع التشغيل لحماية المضخة من العمل على الجاف.',
      );
    }
    return null;
  }

  void _start(_MPump pump, DateTime now) {
    final rt = pump.rt;
    final spec = _spec(pump);
    if (rt.running) return;
    final remaining = spec.dailyCapLiters - rt.dailyUsed;
    final capSeconds = remaining / spec.flowLitersPerMinute * 60;
    final useCap = capSeconds < spec.maxRunSeconds;
    final seconds = useCap ? capSeconds : spec.maxRunSeconds.toDouble();
    rt
      ..running = true
      ..startedAt = now
      ..accountedUntil = now
      ..deadline = now.add(Duration(milliseconds: (seconds * 1000).round()))
      ..deadlineReason = useCap ? 'daily_cap' : 'max_runtime';
  }

  static String _fmtDuration(double seconds) {
    final total = seconds.round();
    final m = total ~/ 60;
    final s = total % 60;
    if (m > 0 && s > 0) return '$m دقيقة و$s ثانية';
    if (m > 0) return '$m دقيقة';
    return '$s ثانية';
  }

  static String _fmtNum(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();

  void _raiseAlert(int zoneId, AlertType type, AlertSeverity severity, String message) {
    final now = _clock();
    _alertSeq++;
    _alerts.add(Alert(
      id: _alertSeq.toRadixString(16).padLeft(12, '0'),
      type: type,
      severity: severity,
      message: message,
      zoneId: zoneId,
      createdAt: now,
      updatedAt: now,
      active: true,
      acknowledged: false,
    ));
    _logOp(OperationKind.alert, 'alert_${type.name}', 'تنبيه: $message', zoneId: zoneId, actor: 'system', result: severity.name);
  }

  // ---------------------------------------------------------------- views

  Future<Result<T>> _respond<T>(T Function() build) async {
    if (latency > Duration.zero) await Future<void>.delayed(latency);
    _advance();
    return Result.success(build());
  }

  Future<Result<T>> _refuse<T>(AppException error) async {
    if (latency > Duration.zero) await Future<void>.delayed(latency);
    return Result.failure(error);
  }

  static const AppException _zoneNotFound =
      AppException(AppErrorType.notFound, 'المنطقة غير موجودة.', code: 'zone_not_found', statusCode: 404);
  static const AppException _deviceNotFound =
      AppException(AppErrorType.notFound, 'الجهاز غير موجود.', code: 'device_not_found', statusCode: 404);
  static const AppException _plantNotFound =
      AppException(AppErrorType.notFound, 'النبات المطلوب غير موجود.', code: 'plant_not_found', statusCode: 404);

  PumpState _pumpState(_MPump pump, DateTime now) {
    final rt = pump.rt;
    final spec = _spec(pump);
    _rollDay(rt, now);
    return PumpState(
      pump: pump.kind,
      pumpId: pump.id,
      name: pump.name,
      running: rt.running,
      startedAt: rt.startedAt,
      runSeconds: rt.running ? now.difference(rt.startedAt!).inSeconds : 0,
      remainingSeconds: rt.running ? max(0, rt.deadline!.difference(now).inSeconds) : 0,
      maxRunSeconds: spec.maxRunSeconds,
      cooldownSeconds: spec.cooldownSeconds,
      cooldownRemainingSeconds: _cooldownRemaining(pump, now).round(),
      dailyUsedLiters: double.parse(rt.dailyUsed.toStringAsFixed(2)),
      dailyCapLiters: spec.dailyCapLiters,
      flowLitersPerMinute: spec.flowLitersPerMinute,
      lastStopReason: rt.lastStopReason,
    );
  }

  IrrigationStatus _status(_MZone z) {
    final now = _clock();
    final deviceId = _deviceIdOf(z);
    final online = deviceId != null && _online(now);
    final hasSensor = _sensorsOf(z.id).isNotEmpty;
    final pumps = [for (final p in _pumpsOf(z.id)) _pumpState(p, now)];
    PumpState firstOf(PumpType t) => pumps.firstWhere((p) => p.pump == t, orElse: () => PumpState.absent(t));
    return IrrigationStatus(
      mode: 'mock',
      autoMode: z.auto,
      weatherSync: _weatherSync,
      activePlantId: z.plantId ?? '',
      device: DeviceStatus(
        deviceId: deviceId,
        online: online,
        rebooting: deviceId != null && !_online(now),
        lastSeen: online ? now : null,
        wifiRssi: hasSensor ? z.rssi : null,
        battery: hasSensor ? z.battery : null,
        reservoirLevel: hasSensor ? double.parse(z.reservoir.toStringAsFixed(1)) : null,
      ),
      water: firstOf(PumpType.water),
      fertilizer: firstOf(PumpType.fertilizer),
      // The same figure as the statistics screen and the zone card: the last 7 days.
      waterSavedLiters: double.parse(_headline(z).saved.toStringAsFixed(1)),
      baselineDailyLiters: _baselineDailyLiters,
      aiDecision: AiDecision(text: z.aiText, code: z.aiCode, at: z.aiAt),
      activeAlerts: _alerts.where((a) => a.active && a.zoneId == z.id).length,
      scenario: 'in-app',
      serverTime: now,
      zoneId: z.id,
      zoneName: z.name,
      pumpList: pumps,
    );
  }

  SensorReading? _reading(_MZone z) {
    final sensors = _sensorsOf(z.id);
    if (sensors.isEmpty) return null;
    return SensorReading(
      deviceId: sensors.first.deviceId,
      moisture: double.parse(z.moisture.toStringAsFixed(1)),
      nitrogen: double.parse(z.n.toStringAsFixed(1)),
      phosphorus: double.parse(z.p.toStringAsFixed(1)),
      potassium: double.parse(z.k.toStringAsFixed(1)),
      soilTemperature: double.parse(z.soilTemp.toStringAsFixed(1)),
      reservoirLevel: double.parse(z.reservoir.toStringAsFixed(1)),
      battery: z.battery,
      wifiRssi: z.rssi,
      timestamp: _clock(),
    );
  }

  CommandResult _command(_MZone z, String message) => CommandResult(message: message, status: _status(z));

  // ---------------------------------------------------------------- statistics

  /// The last 7 days of one zone: water, fixed schedule, water saved, fertilizer. One calculation for the zone
  /// card, the status and the statistics screen (the same maths as backend/stats.py).
  ({double water, double fertilizer, double baseline, double saved, bool estimated}) _headline(_MZone z) {
    final now = _clock();
    final today = _dateOnly(now);
    final fraction = _dayFraction(now);
    var water = 0.0, fert = 0.0, baseline = 0.0, saved = 0.0;
    var estimated = false;
    for (var i = 0; i < _weekDays; i++) {
      final d = today.subtract(Duration(days: i));
      final stats = z.days[d];
      final dayBaseline = _dayBaseline(z, d, today, fraction, stats != null);
      baseline += dayBaseline;
      saved += max(0, dayBaseline - (stats?.water ?? 0));
      if (stats != null) {
        water += stats.water;
        fert += stats.fertilizer;
        estimated = estimated || (stats.estimated && (stats.water > 0 || stats.fertilizer > 0));
      }
    }
    return (water: water, fertilizer: fert, baseline: baseline, saved: saved, estimated: estimated);
  }

  static double _dayFraction(DateTime now) => (now.hour * 3600 + now.minute * 60 + now.second) / 86400;

  /// The same rule as backend/stats.py: the schedule only counts on a day with recorded data, and never for a zone
  /// without a water pump (nothing to compare, so nothing saved).
  double _dayBaseline(_MZone z, DateTime d, DateTime today, double fraction, bool recorded) {
    if (!recorded || !_hasWaterPump(z)) return 0;
    return d == today ? _baselineDailyLiters * fraction : _baselineDailyLiters;
  }

  bool _hasWaterPump(_MZone z) => _pumpsOf(z.id).any((p) => p.kind == PumpType.water);

  String? _savingExcluded(_MZone z) {
    if (!_hasWaterPump(z)) return kSavingNoPumpAr;
    final today = _dateOnly(_clock());
    for (var i = 0; i < _weekDays; i++) {
      if (z.days[today.subtract(Duration(days: i))] != null) return null;
    }
    return kSavingNoDataAr;
  }

  WeeklyStats _stats(_MZone z, StatsRange range) {
    final now = _clock();
    final today = _dateOnly(now);
    final fraction = _dayFraction(now);
    final buckets = <(DateTime, DateTime)>[];
    if (range == StatsRange.daily) {
      for (var i = 6; i >= 0; i--) {
        final d = today.subtract(Duration(days: i));
        buckets.add((d, d));
      }
    } else {
      for (var i = 7; i >= 0; i--) {
        final end = today.subtract(Duration(days: 7 * i));
        buckets.add((end.subtract(const Duration(days: 6)), end));
      }
    }
    final points = <StatsPoint>[];
    var mSum = 0.0, nSum = 0.0, pSum = 0.0, kSum = 0.0;
    var samples = 0;
    for (final (start, end) in buckets) {
      var water = 0.0, fert = 0.0, baseline = 0.0;
      for (var d = start; !d.isAfter(end); d = DateTime(d.year, d.month, d.day + 1)) {
        final stats = z.days[d];
        baseline += _dayBaseline(z, d, today, fraction, stats != null);
        if (stats != null) {
          water += stats.water;
          fert += stats.fertilizer;
          mSum += stats.moistureSum;
          nSum += stats.nSum;
          pSum += stats.pSum;
          kSum += stats.kSum;
          samples += stats.samples;
        }
      }
      final label = range == StatsRange.daily
          ? (start == today ? 'اليوم' : _weekdaysAr[start.weekday - 1])
          : '${start.day}/${start.month}';
      points.add(StatsPoint(
        label: label,
        startDate: start.toIso8601String().substring(0, 10),
        endDate: end.toIso8601String().substring(0, 10),
        waterLiters: double.parse(water.toStringAsFixed(1)),
        fertilizerLiters: double.parse(fert.toStringAsFixed(2)),
        baselineLiters: double.parse(baseline.toStringAsFixed(1)),
      ));
    }
    final plant = _plantById(z.plantId);
    SoilSummary soil;
    if (samples == 0) {
      soil = const SoilSummary(labelAr: 'لا توجد بيانات كافية');
    } else {
      final m = mSum / samples, n = nSum / samples, p = pSum / samples, k = kSum / samples;
      if (plant == null) {
        soil = SoilSummary(
          avgMoisture: double.parse(m.toStringAsFixed(1)),
          avgNitrogen: double.parse(n.toStringAsFixed(1)),
          avgPhosphorus: double.parse(p.toStringAsFixed(1)),
          avgPotassium: double.parse(k.toStringAsFixed(1)),
          labelAr: 'اختر نباتاً للمنطقة لتقييم جودة التربة',
        );
      } else {
        final nutrient =
            (min(1.0, n / plant.nitrogen) + min(1.0, p / plant.phosphorus) + min(1.0, k / plant.potassium)) / 3;
        final double moistureScore;
        if (m >= plant.moistureMin && m <= plant.moistureTarget + 10) {
          moistureScore = 1.0;
        } else if (m < plant.moistureMin) {
          moistureScore = m / plant.moistureMin;
        } else {
          moistureScore = max(0.0, 1 - (m - plant.moistureTarget - 10) / 30);
        }
        final score = ((0.6 * nutrient + 0.4 * moistureScore) * 100).round();
        final label = score >= 80
            ? 'ممتازة'
            : score >= 60
                ? 'جيدة'
                : score >= 40
                    ? 'متوسطة'
                    : 'ضعيفة';
        soil = SoilSummary(
          avgMoisture: double.parse(m.toStringAsFixed(1)),
          avgNitrogen: double.parse(n.toStringAsFixed(1)),
          avgPhosphorus: double.parse(p.toStringAsFixed(1)),
          avgPotassium: double.parse(k.toStringAsFixed(1)),
          score: score,
          labelAr: label,
        );
      }
    }
    final week = _headline(z);
    return WeeklyStats(
      range: range,
      points: points,
      totalWaterLiters: double.parse(week.water.toStringAsFixed(1)),
      baselineLiters: double.parse(week.baseline.toStringAsFixed(1)),
      waterSavedLiters: double.parse(week.saved.toStringAsFixed(1)),
      fertilizer: FertilizerSummary(
        liters: double.parse(week.fertilizer.toStringAsFixed(2)),
        nitrogenGrams: double.parse((week.fertilizer * _npkGramsPerLiter[0]).toStringAsFixed(1)),
        phosphorusGrams: double.parse((week.fertilizer * _npkGramsPerLiter[1]).toStringAsFixed(1)),
        potassiumGrams: double.parse((week.fertilizer * _npkGramsPerLiter[2]).toStringAsFixed(1)),
      ),
      soil: soil,
      activePlantId: z.plantId ?? '',
      generatedAt: now,
      savingExcludedReasonAr: _savingExcluded(z),
    );
  }

  ZoneSummary _summaryOf(_MZone z) {
    final stats = _stats(z, StatsRange.weekly);
    return ZoneSummary(
      zoneId: z.id,
      name: z.name,
      plantId: z.plantId,
      waterLiters: stats.totalWaterLiters,
      fertilizerLiters: stats.fertilizer.liters,
      waterSavedLiters: stats.waterSavedLiters,
      volumesEstimated: _headline(z).estimated,
      baselineLiters: stats.baselineLiters,
      savingExcludedReasonAr: stats.savingExcludedReasonAr,
    );
  }

  WeatherInfo _mockWeatherData() => WeatherInfo(
        available: true,
        temperature: _weather.tempAt(simulatedHour).roundToDouble(),
        humidity: 28,
        windSpeed: _weather.wind,
        weatherCode: 1,
        conditionAr: _weather.labelAr,
        rainProbability: _weather.rainPct,
        source: 'mock',
        stale: false,
        fetchedAt: _clock(),
        aiDecision: '',
      );

  // ---------------------------------------------------------------- API: status and control

  @override
  Future<Result<bool>> checkHealth() => _respond(() => true);

  @override
  Future<Result<IrrigationStatus>> getStatus() {
    final zone = _zoneOrMain(null);
    if (zone == null) return _refuse(_zoneNotFound);
    return _respond(() => _status(zone));
  }

  @override
  Future<Result<SensorReading>> getLatestReading() {
    final zone = _zoneOrMain(null);
    final reading = zone == null ? null : _reading(zone);
    if (reading == null) {
      return _refuse(const AppException(AppErrorType.notFound, 'لا توجد قراءات من الحساسات بعد.',
          code: 'no_readings', statusCode: 404));
    }
    return _respond(() => _reading(zone!)!);
  }

  @override
  Future<Result<Overview>> getOverview() => _respond(() {
        final zones = [
          for (final z in _zones.values)
            ZoneOverview(
              zone: _zoneModel(z),
              status: _status(z),
              reading: _reading(z),
              summary: _summaryOf(z),
              advice: _adviceOf(z),
            ),
        ];
        return Overview(
          status: zones.isEmpty ? null : zones.first.status,
          reading: zones.isEmpty ? null : zones.first.reading,
          weather: zones.isEmpty ? null : _weatherFor(_zones.values.first),
          alerts: _sortedAlerts(),
          zones: zones,
          totalWaterSavedLiters: zones.fold<double>(0, (sum, z) => sum + z.summary.waterSavedLiters),
        );
      });

  @override
  Future<Result<CommandResult>> setAutoMode(bool auto, {int? zoneId}) {
    final zone = _zoneOrMain(zoneId);
    if (zone == null) return _refuse(_zoneNotFound);
    _advance();
    final now = _clock();
    if (zone.auto != auto) {
      for (final pump in _pumpsOf(zone.id)) {
        _stopPump(pump, now, 'mode_change');
      }
    }
    zone.auto = auto;
    _logOp(OperationKind.mode, 'set_mode', auto ? 'تفعيل الري التلقائي' : 'تعطيل الري التلقائي', zoneId: zone.id);
    if (auto) {
      _setAi(zone, 'auto_on', 'تم تفعيل الري التلقائي بالذكاء الاصطناعي.', now);
      _runAi(zone, now);
    } else {
      _setAi(zone, 'auto_off', 'الري التلقائي متوقف. التحكم اليدوي متاح.', now);
    }
    return _respond(() =>
        _command(zone, auto ? 'تم تفعيل الري التلقائي.' : 'تم إيقاف الري التلقائي، التحكم اليدوي متاح الآن.'));
  }

  @override
  Future<Result<CommandResult>> setPump(PumpType pump, bool on, {int? zoneId, int? pumpId}) {
    final zone = _zoneOrMain(zoneId);
    if (zone == null) return _refuse(_zoneNotFound);
    _advance();
    final now = _clock();
    final candidates = _pumpsOf(zone.id, pump);
    final List<_MPump> chosen;
    if (pumpId != null) {
      chosen = candidates.where((p) => p.id == pumpId).toList();
      if (chosen.isEmpty) {
        return _refuse(const AppException(AppErrorType.notFound, 'المضخة المطلوبة غير موجودة في هذه المنطقة.',
            code: 'pump_not_found', statusCode: 404));
      }
    } else if (candidates.isEmpty) {
      return _refuse(AppException(AppErrorType.notFound, 'لا توجد ${pump.labelAr} في هذه المنطقة.',
          code: 'pump_not_found', statusCode: 404));
    } else if (candidates.length > 1 && on) {
      return _refuse(AppException(AppErrorType.validation,
          'في هذه المنطقة أكثر من ${pump.labelAr}. حدد المضخة المطلوبة بالمعرّف pump_id.',
          code: 'pump_id_required', statusCode: 422));
    } else {
      chosen = candidates;
    }
    if (!on) {
      final stopped = chosen.where((p) => p.rt.running).toList();
      for (final p in stopped) {
        _stopRuntime(p.rt, now, 'manual_stop');
      }
      _logOp(OperationKind.pump, 'pump_stop', 'إيقاف مضخة (إيقاف يدوي)', zoneId: zone.id);
      final name = chosen.length == 1 ? chosen.first.name : pump.labelAr;
      return _respond(() => _command(zone, stopped.isNotEmpty ? 'تم إيقاف $name.' : '$name متوقفة بالفعل.'));
    }
    if (zone.auto) {
      const refusal = AppException(
        AppErrorType.refused,
        'الري التلقائي مفعّل. أوقف الوضع التلقائي أولاً لاستخدام التحكم اليدوي.',
        code: 'auto_mode_active',
        statusCode: 409,
      );
      _logOp(OperationKind.pump, 'pump_start', 'رُفض تشغيل مضخة: ${refusal.message}', zoneId: zone.id, result: 'refused');
      return _refuse(refusal);
    }
    final target = chosen.first;
    final refusal = _checkStart(target, now);
    if (refusal != null) {
      _logOp(OperationKind.pump, 'pump_start', 'رُفض تشغيل مضخة: ${refusal.message}', zoneId: zone.id, result: 'refused');
      return _refuse(refusal);
    }
    final already = target.rt.running;
    _start(target, now);
    _logOp(OperationKind.pump, 'pump_start', 'تشغيل مضخة', zoneId: zone.id);
    return _respond(() => _command(zone, already ? '${target.name} تعمل بالفعل.' : 'تم تشغيل ${target.name}.'));
  }

  @override
  Future<Result<CommandResult>> stopAllPumps({int? zoneId}) {
    final zone = _zoneOrMain(zoneId);
    if (zone == null) return _refuse(_zoneNotFound);
    final now = _clock();
    _accountPumps(now);
    for (final pump in _pumps.values) {
      if (zoneId == null || pump.zoneId == zoneId) _stopPump(pump, now, 'emergency_stop');
    }
    // Remember the press (the field map shows it); like the server this records only the time.
    if (zoneId == null) {
      _emergencyAllAt = now;
    } else {
      zone.emergencyAt = now;
    }
    // The AI must not restart what was just stopped: auto mode goes off for the zones the stop covered, and
    // comes back only when the user turns it on again.
    _logOp(OperationKind.pump, 'pump_stop_all',
        zoneId == null ? 'إيقاف طوارئ لجميع المضخات' : 'إيقاف طوارئ لمضخات المجموعة', zoneId: zoneId);
    final covered = zoneId == null ? _zones.values.toList() : [zone];
    final wasAuto = covered.where((z) => z.auto).toList();
    for (final z in wasAuto) {
      z.auto = false;
      _setAi(z, 'emergency_stop', 'تم إيقاف الطوارئ وتعطيل الري التلقائي لهذه المجموعة. فعّله من جديد عندما تريد.', now);
    }
    var message = zoneId == null
        ? 'تم إيقاف جميع المضخات فوراً (إيقاف طوارئ).'
        : 'تم إيقاف مضخات المجموعة فوراً (إيقاف طوارئ).';
    if (wasAuto.isNotEmpty) message += ' وتم تعطيل الري التلقائي، فعّله من جديد عندما تريد.';
    return _respond(() => _command(zone, message));
  }

  @override
  Future<Result<List<OperationEvent>>> getOperations(OperationFilter filter) => _respond(() {
        final rows = [for (final e in _ops.reversed) if (filter.matches(e)) e];
        return rows.take(filter.limit.clamp(1, 1000)).toList();
      });

  // ---------------------------------------------------------------- API: plants, stats, weather, alerts

  @override
  Future<Result<List<Plant>>> getPlants() => _respond(() {
        final used = _plants.keys.toSet();
        return [..._plants.values, ..._templates.where((t) => !used.contains(t.id))];
      });

  @override
  Future<Result<Plant>> createPlant(NewPlant plant) {
    final created = Plant(
      id: 'p_${++_plantSeq}',
      nameAr: plant.nameAr,
      nameEn: '',
      scientificName: '',
      moistureMin: plant.moistureMin,
      moistureTarget: plant.moistureTarget,
      nitrogen: plant.nitrogen,
      phosphorus: plant.phosphorus,
      potassium: plant.potassium,
      descriptionAr: '',
      kc: plant.kc,
    );
    _plants[created.id] = created;
    return _respond(() => created);
  }

  @override
  Future<Result<WeeklyStats>> getStats(StatsRange range, {int? zoneId}) {
    final zone = _zoneOrMain(zoneId);
    if (zone == null) return _refuse(_zoneNotFound);
    return _respond(() => _stats(zone, range));
  }

  WeatherInfo _weatherFor(_MZone z) {
    final base = _mockWeatherData();
    final String text;
    if (!_weatherSync) {
      text = 'مزامنة الطقس متوقفة، قرارات الري لا تعتمد على الطقس حالياً.';
    } else if (!z.auto) {
      text = 'الري التلقائي متوقف.';
    } else {
      text = z.aiText;
    }
    return WeatherInfo(
      available: base.available,
      temperature: base.temperature,
      humidity: base.humidity,
      windSpeed: base.windSpeed,
      weatherCode: base.weatherCode,
      conditionAr: base.conditionAr,
      rainProbability: base.rainProbability,
      source: base.source,
      stale: !_weatherSync,
      fetchedAt: base.fetchedAt,
      aiDecision: text,
    );
  }

  @override
  Future<Result<WeatherInfo>> getWeather() {
    final zone = _zoneOrMain(null);
    if (zone == null) return _refuse(_zoneNotFound);
    return _respond(() => _weatherFor(zone));
  }

  @override
  Future<Result<CommandResult>> setWeatherSync(bool enabled) {
    final zone = _zoneOrMain(null);
    if (zone == null) return _refuse(_zoneNotFound);
    _weatherSync = enabled;
    return _respond(() => _command(zone, enabled ? 'تم تفعيل مزامنة الطقس.' : 'تم إيقاف مزامنة الطقس.'));
  }

  @override
  Future<Result<AppLocation>> getLocation() => _respond(() => _location);

  @override
  Future<Result<AppLocation>> setLocation({required double latitude, required double longitude, String? name}) {
    if (latitude < -90 || latitude > 90 || longitude < -180 || longitude > 180) {
      return _refuse(const AppException(AppErrorType.validation, 'إحداثيات الموقع خارج المدى المسموح.',
          code: 'validation_error', statusCode: 422));
    }
    final hour = simulatedHour;
    final day = _simNow().add(estimatedOffset(_location.longitude));
    _location = AppLocation(latitude: latitude, longitude: longitude, name: name);
    _setSimulatedTime(day, hour);
    return _respond(() => _location);
  }

  @override
  Future<Result<IrrigationAdvice>> getIrrigationAdvice(int zoneId) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    return _respond(() => _adviceOf(zone));
  }

  // ---------------------------------------------------------------- AI advisor (canned Arabic, works offline)

  final Map<String, PlantAdvice> _advice = {}; // the latest pending or decided advice per plant
  int _adviceSeq = 0;

  PlantAdvice _cannedAdvice(String plantName, {String? id, String? plantId}) => PlantAdvice(
        id: id,
        plantId: plantId,
        status: 'pending',
        summaryAr: '$plantName نبات يفضّل ري منتظماً دون إغراق، وتربة جيدة التصريف. هذه نصيحة تجريبية من وضع المحاكاة.',
        wateringNotesAr: 'اسقِ عندما يجف سنتيمتران من سطح التربة، ويفضّل الصباح الباكر.',
        fertilizerNotesAr: 'سماد متوازن مرة كل شهر في موسم النمو، وخفّف الكمية شتاءً.',
        warningSignsAr: 'اصفرار الأوراق السفلية قد يعني زيادة الماء، وذبول الأطراف قد يعني نقصه.',
        suggested: const SuggestedValues(
          kc: 0.8,
          moistureMin: 30,
          moistureTarget: 60,
          nitrogen: 45,
          phosphorus: 28,
          potassium: 38,
        ),
        confidence: AdviceConfidence.medium,
        kcNoteAr: 'اقتراح من الذكاء الاصطناعي، غير موثّق',
        isTemplate: false,
      );

  @override
  Future<Result<PlantAdvice>> suggestPlant({required String nameAr, String nameEn = ''}) =>
      _respond(() => _cannedAdvice(nameAr));

  @override
  Future<Result<PlantAdvice>> generatePlantAdvice(String plantId) {
    final plant = _plantById(plantId);
    if (plant == null) {
      return _refuse(const AppException(AppErrorType.notFound, 'النبات المطلوب غير موجود.', code: 'plant_not_found', statusCode: 404));
    }
    if (!_zones.values.any((z) => z.plantId == plantId)) {
      return _refuse(const AppException(AppErrorType.refused, 'اربط هذه النبتة بمجموعة أولاً', code: 'plant_not_linked', statusCode: 409));
    }
    return _respond(() => _advice[plantId] = _cannedAdvice(plant.nameAr, id: 'a${(++_adviceSeq).toString().padLeft(11, '0')}', plantId: plantId));
  }

  @override
  Future<Result<PlantAdvice?>> getPlantAdvice(String plantId) => _respond(() => _advice[plantId]);

  PlantAdvice _decided(PlantAdvice a, String status) => PlantAdvice(
        id: a.id,
        plantId: a.plantId,
        status: status,
        summaryAr: a.summaryAr,
        wateringNotesAr: a.wateringNotesAr,
        fertilizerNotesAr: a.fertilizerNotesAr,
        warningSignsAr: a.warningSignsAr,
        suggested: a.suggested,
        confidence: a.confidence,
        kcNoteAr: a.kcNoteAr,
        isTemplate: false,
      );

  static const AppException _adviceGone =
      AppException(AppErrorType.notFound, 'النصيحة غير موجودة.', code: 'advice_not_found', statusCode: 404);

  @override
  Future<Result<AdviceDecision>> approvePlantAdvice(String plantId, String adviceId) {
    final advice = _advice[plantId];
    final plant = _ensurePlant(plantId);
    if (advice == null || advice.id != adviceId || plant == null) return _refuse(_adviceGone);
    if (!advice.isPending) {
      return _refuse(const AppException(AppErrorType.refused, 'تم البتّ في هذه النصيحة مسبقاً.', code: 'advice_not_pending', statusCode: 409));
    }
    final v = advice.suggested ?? const SuggestedValues();
    final keepKc = plant.kc != null; // a Kc the user entered stays the source of truth
    final applied = <String>[
      if (v.kc != null && !keepKc) 'kc',
      if (v.moistureMin != null) 'moisture_min',
      if (v.moistureTarget != null) 'moisture_target',
      if (v.nitrogen != null) 'nitrogen',
      if (v.phosphorus != null) 'phosphorus',
      if (v.potassium != null) 'potassium',
    ];
    _plants[plantId] = Plant(
      id: plant.id,
      nameAr: plant.nameAr,
      nameEn: plant.nameEn,
      scientificName: plant.scientificName,
      moistureMin: v.moistureMin ?? plant.moistureMin,
      moistureTarget: v.moistureTarget ?? plant.moistureTarget,
      nitrogen: v.nitrogen ?? plant.nitrogen,
      phosphorus: v.phosphorus ?? plant.phosphorus,
      potassium: v.potassium ?? plant.potassium,
      descriptionAr: plant.descriptionAr,
      kc: keepKc ? plant.kc : (v.kc ?? plant.kc),
      kcAiUnverified: keepKc ? plant.kcAiUnverified : (v.kc != null || plant.kcAiUnverified),
    );
    final done = _advice[plantId] = _decided(advice, 'approved');
    return _respond(() => AdviceDecision(advice: done, applied: applied, skipped: [if (v.kc != null && keepKc) 'kc']));
  }

  @override
  Future<Result<AdviceDecision>> rejectPlantAdvice(String plantId, String adviceId) {
    final advice = _advice[plantId];
    if (advice == null || advice.id != adviceId) return _refuse(_adviceGone);
    final done = _advice[plantId] = _decided(advice, 'rejected');
    return _respond(() => AdviceDecision(advice: done));
  }

  @override
  Future<Result<AiExplanation>> getZoneExplanation(int zoneId) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    final advice = _adviceOf(zone);
    return _respond(
      () => AiExplanation(
        zoneId: zoneId,
        textAr: 'قرر النظام الانتظار لأن ${advice.reasonAr} عندما يحين الوقت المناسب وتنخفض الرطوبة عن الحد الأدنى سيبدأ الري تلقائياً. هذا شرح تجريبي من وضع المحاكاة.',
        isTemplate: false,
      ),
    );
  }

  @override
  Future<Result<AiReportSummary>> getReportSummary(StatsRange range) => _respond(() {
        final items = [for (final z in _zones.values) _summaryOf(z)];
        final water = items.fold(0.0, (sum, z) => sum + z.waterLiters);
        final saved = items.fold(0.0, (sum, z) => sum + z.waterSavedLiters);
        String n(double v) => v.toStringAsFixed(1).replaceAll(RegExp(r'\.0$'), '');
        return AiReportSummary(
          range: range,
          textAr: 'بلغ استهلاك المياه ${n(water)} لتر، ووفّرت المنظومة ${n(saved)} لتر مقارنة بالري التقليدي، مما يدعم ترشيد استهلاك المياه.',
          isTemplate: false,
        );
      });

  List<Alert> _sortedAlerts() => [..._alerts]..sort((a, b) {
      if (a.active != b.active) return a.active ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });

  @override
  Future<Result<List<Alert>>> getAlerts() => _respond(_sortedAlerts);

  @override
  Future<Result<CommandResult>> acknowledgeAlert(String alertId) {
    final index = _alerts.indexWhere((a) => a.id == alertId);
    if (index < 0) {
      return _refuse(const AppException(AppErrorType.notFound, 'التنبيه غير موجود.', statusCode: 404));
    }
    final a = _alerts[index];
    final now = _clock();
    _alerts[index] = Alert(
      id: a.id,
      type: a.type,
      severity: a.severity,
      message: a.message,
      zoneId: a.zoneId,
      createdAt: a.createdAt,
      updatedAt: now,
      active: false,
      acknowledged: true,
      resolvedAt: now,
    );
    final zone = a.zoneId == null ? null : _zones[a.zoneId];
    if (a.type == AlertType.lowBattery && zone != null) zone.battery = 95;
    final main = zone ?? _zoneOrMain(null);
    if (main == null) return _refuse(_zoneNotFound);
    return _respond(() => _command(main, 'تم إغلاق التنبيه.'));
  }

  // ---------------------------------------------------------------- API: field map (display only)

  static const double _wetMargin = 10; // points above the plant's target before a zone counts as wet

  EmergencyStop _stopState(Iterable<_MPump> pumps, List<DateTime?> pressed) {
    final times = pressed.whereType<DateTime>().toList();
    if (times.isEmpty || pumps.isEmpty) return const EmergencyStop();
    final at = times.reduce((a, b) => a.isAfter(b) ? a : b);
    final resumed = pumps.any((p) => p.rt.running || (p.rt.lastStoppedAt?.isAfter(at) ?? false));
    return EmergencyStop(active: !resumed, at: at);
  }

  List<(double, double)> _slots(int count, double y) => [for (var i = 0; i < count; i++) ((i + 1) / (count + 1), y)];

  @override
  Future<Result<FieldMap>> getFieldMap() => _respond(() {
        final now = _clock();
        // Zones without a rectangle get the first free slot, and keep it.
        for (final zone in _zones.values.where((z) => z.layout == null)) {
          zone.layout = firstFreeSlot(_zones.values.map((z) => z.layout).whereType<Rect>());
        }
        final items = <MapZoneItem>[];
        for (final zone in _zones.values) {
          final plant = zone.plantId == null ? null : _plants[zone.plantId];
          final state = plant == null
              ? MoistureState.unknown
              : zone.moisture < plant.moistureMin
                  ? MoistureState.dry
                  : (zone.moisture > plant.moistureTarget + _wetMargin ? MoistureState.wet : MoistureState.ok);
          final alerts = _alerts.where((a) => a.active && a.zoneId == zone.id).toList();
          final sensors = _sensorsOf(zone.id);
          final pumps = _pumpsOf(zone.id);
          final sensorSlots = _slots(sensors.length, 0.3);
          final pumpSlots = _slots(pumps.length, 0.7);
          items.add(MapZoneItem(
            zoneId: zone.id,
            name: zone.name,
            plantNameAr: plant?.nameAr,
            layout: zone.layout,
            moisture: zone.moisture,
            moistureState: state,
            activeAlerts: alerts.length,
            alerts: [
              for (final a in alerts)
                MapAlertInfo(id: a.id, type: a.type.apiName, severity: a.severity.name, messageAr: a.message),
            ],
            criticalAlert: alerts.any((a) => a.severity == AlertSeverity.critical),
            emergencyStop: _stopState(pumps, [_emergencyAllAt, zone.emergencyAt]),
            boundary: zone.boundary,
            landType: zone.landType,
            center: zone.boundaryCenter,
            sensors: [
              for (var i = 0; i < sensors.length; i++)
                MapSensorItem(
                  id: sensors[i].id,
                  name: sensors[i].name,
                  online: _online(now),
                  x: sensors[i].posZone == zone.id && sensors[i].pos != null ? sensors[i].pos!.dx : sensorSlots[i].$1,
                  y: sensors[i].posZone == zone.id && sensors[i].pos != null ? sensors[i].pos!.dy : sensorSlots[i].$2,
                  geo: _shownGeo(zone, sensors[i].geo),
                ),
            ],
            pumps: [
              for (var i = 0; i < pumps.length; i++)
                MapPumpItem(
                  id: pumps[i].id,
                  name: pumps[i].name,
                  kind: pumps[i].kind == PumpType.water ? 'water' : 'fertilizer',
                  running: pumps[i].rt.running,
                  x: pumps[i].posZone == zone.id && pumps[i].pos != null ? pumps[i].pos!.dx : pumpSlots[i].$1,
                  y: pumps[i].posZone == zone.id && pumps[i].pos != null ? pumps[i].pos!.dy : pumpSlots[i].$2,
                  geo: _shownGeo(zone, pumps[i].geo),
                ),
            ],
          ));
        }
        return FieldMap(
          zones: items,
          criticalAlert: items.any((z) => z.criticalAlert),
          emergencyStop: _stopState(_pumps.values, [_emergencyAllAt]),
          generatedAt: now,
        );
      });

  AppException _layoutRefusal(String code, String message, int status) => AppException(
        status == 409 ? AppErrorType.refused : AppErrorType.validation,
        message,
        code: code,
        statusCode: status,
      );

  // ---------------------------------------------------------------- irrigation elements (advisory estimates only)

  final Map<int, _MElement> _elements = {};
  int _elementSeq = 0;

  AppException _bad(String code, String message, [int status = 422, AppErrorType type = AppErrorType.validation]) =>
      AppException(type, message, code: code, statusCode: status);

  /// The same checks as the server, in the same order, with the same Arabic messages.
  AppException? _checkElement(ElementKind kind, _MElement e, List<GeoPoint> ring) {
    if (kind == ElementKind.sprinkler) {
      final c = e.center;
      if (c == null) return _bad('invalid_element', 'حدّد مركز المرشّة بالضغط على الخريطة داخل الأرض.');
      if (!Geo.contains(ring, c)) return _bad('element_outside_boundary', 'مركز المرشّة خارج حدود الأرض. ضعه داخل الحدود.');
      final problem = ElementLimits.sprinkler(radiusM: e.radiusM, flowLpm: e.flowLpm);
      return problem == null ? null : _bad('value_out_of_range', problem);
    }
    final line = e.points;
    if (line == null || line.length < ElementLimits.linePoints.$1 || line.length > ElementLimits.linePoints.$2) {
      return _bad('invalid_element', 'خط التقطير يحتاج من ${ElementLimits.linePoints.$1} إلى ${ElementLimits.linePoints.$2} نقطة.');
    }
    if (line.any((p) => !p.latitude.isFinite || !p.longitude.isFinite)) return _bad('invalid_value', 'إحداثيات خارج النطاق.');
    if (!Geo.polylineInside(ring, line)) {
      return _bad('element_outside_boundary', 'جزء من خط التقطير خارج حدود الأرض. اجعل كل نقاطه وأجزائه داخل الحدود.');
    }
    if (Geo.polylineLengthM(line) < 0.05) return _bad('invalid_element', 'خط التقطير قصير جداً. باعد بين نقاطه.');
    final problem = ElementLimits.dripLine(spacingCm: e.spacingCm, emitterLph: e.emitterLph, wetWidthM: e.wetWidthM);
    return problem == null ? null : _bad('value_out_of_range', problem);
  }

  IrrigationElement _elementView(_MElement e, List<GeoPoint>? ring, int number) {
    if (e.kind == ElementKind.sprinkler) {
      final outside = ring == null || !Geo.contains(ring, e.center!);
      final area = outside ? null : (Geo.circlePolygonAreaM2(ring, e.center!, e.radiusM!) * 100).round() / 100;
      return IrrigationElement(
        id: e.id,
        zoneId: e.zoneId,
        kind: e.kind,
        number: number,
        outsideBoundary: outside,
        center: e.center,
        radiusM: e.radiusM,
        flowLpm: e.flowLpm,
        coverageAreaM2: area,
        rateMmPerH: area == null || area == 0 ? null : (e.flowLpm! * 60 / area * 100).round() / 100,
      );
    }
    final line = e.points!;
    final outside = ring == null || !Geo.polylineInside(ring, line);
    final length = Geo.polylineLengthM(line);
    // Lengths come from a local metric plane, good to about 5e-6 (20.0 m must still give 50 gaps of 40 cm).
    final emitters = (length * 100 / e.spacingCm! * (1 + 2e-5) + 1e-3).floor() + 1;
    final lph = emitters * e.emitterLph!;
    final wetted = length * e.wetWidthM!;
    return IrrigationElement(
      id: e.id,
      zoneId: e.zoneId,
      kind: e.kind,
      number: number,
      outsideBoundary: outside,
      points: line,
      spacingCm: e.spacingCm,
      emitterLph: e.emitterLph,
      wetWidthM: e.wetWidthM,
      lengthM: (length * 100).round() / 100,
      emitters: emitters,
      lineFlowLph: (lph * 100).round() / 100,
      wettedAreaM2: (wetted * 100).round() / 100,
      flowLpm: (lph / 60 * 1000).round() / 1000,
      rateMmPerH: wetted <= 0 ? null : (lph / wetted * 100).round() / 100,
    );
  }

  List<IrrigationElement> _elementViews(_MZone zone) {
    final ring = zone.boundary;
    final seen = {ElementKind.sprinkler: 0, ElementKind.dripLine: 0};
    return [
      for (final e in _elements.values.where((e) => e.zoneId == zone.id))
        _elementView(e, ring, seen.update(e.kind, (n) => n + 1)),
    ];
  }

  IrrigationPlan _plan(_MZone zone) {
    final ring = zone.boundary;
    final views = _elementViews(zone);
    final warnings = <String>[];
    for (final v in views.where((v) => v.outsideBoundary)) {
      warnings.add('${v.isSprinkler ? 'المرشّة' : 'خط التقطير'} رقم ${v.number} خارج حدود الأرض الحالية فلا تُحسب في الأرقام.');
    }
    final usable = views.where((v) => !v.outsideBoundary).toList();
    final sprinklers = usable.where((v) => v.isSprinkler).toList();
    final lines = usable.where((v) => !v.isSprinkler).toList();
    final totalFlow = (usable.fold<double>(0, (a, v) => a + (v.flowLpm ?? 0)) * 1000).round() / 1000;

    final need = _waterFigure(zone.areaM2, zone, zone.irrigationType);
    final daily = need.dailyLiters;
    if (daily == null) warnings.addAll(need.warnings);
    final minutes = daily == null || totalFlow <= 0 ? null : (daily / totalFlow * 10).round() / 10;
    final pumps = _pumpsOf(zone.id).where((p) => p.kind == PumpType.water).toList();
    final specs = [for (final p in pumps) _spec(p)];
    double? maxRunMin;
    var multiple = false;
    int? sessions;
    String? sessionNote;
    if (specs.isNotEmpty) {
      maxRunMin = (specs.map((s) => s.maxRunSeconds).reduce(min) / 60 * 10).round() / 10;
      if (minutes != null && maxRunMin > 0) {
        sessions = max(1, (minutes / maxRunMin - 1e-9).ceil());
        multiple = sessions > 1;
        if (multiple) {
          final cooldown = (specs.map((s) => s.cooldownSeconds).reduce(min) / 60 * 10).round() / 10;
          sessionNote = 'يحتاج أكثر من جلسة: الزمن المقدّر ${_g(minutes)} دقيقة والحد الأقصى لتشغيل المضخة المتواصل '
              '${_g(maxRunMin)} دقيقة، أي نحو $sessions جلسات بينها فترة تبريد إلزامية (${_g(cooldown)} دقيقة). لم يُعدَّل أي حد.';
        }
        final cap = specs.map((s) => s.dailyCapLiters).reduce(min);
        if (daily != null && daily > cap) {
          warnings.add('الاحتياج اليومي (${_g(daily)} لتر) يتجاوز الحد اليومي للمضخة (${_g(cap)} لتر). لم يُعدَّل أي حد.');
        }
      }
    } else if (minutes != null) {
      warnings.add('لا توجد مضخة مياه في المجموعة، فلا يمكن مقارنة الزمن المقدّر بحد التشغيل.');
    }
    double? pumpFlow;
    String? pumpNote;
    if (specs.isNotEmpty) {
      pumpFlow = (specs.fold<double>(0, (a, s) => a + s.flowLitersPerMinute) * 1000).round() / 1000;
      if (totalFlow > 0 && (totalFlow - pumpFlow).abs() > 0.10 * pumpFlow) {
        pumpNote = 'مجموع تدفق العناصر (${_g(totalFlow)} لتر/دقيقة) يختلف عن تدفق مضخة المجموعة '
            '(${_g(pumpFlow)} لتر/دقيقة). هذا للتوضيح فقط ولم يُعدَّل أي شيء.';
      }
    }
    PlanCoverage? coverage;
    if (ring != null && (sprinklers.isNotEmpty || lines.isNotEmpty)) {
      final grid = Geo.coverageGrid(
        ring,
        [for (final v in sprinklers) (v.center!, v.radiusM!)],
        [for (final v in lines) (v.points!, v.wetWidthM! / 2)],
      );
      coverage = PlanCoverage(
        percent: grid.percent,
        cellSizeM: (grid.cellSizeM * 1000).round() / 1000,
        cellsInside: grid.cellsInside,
        gaps: grid.gaps,
        noteAr: 'نسبة التغطية والفجوات تقدير بشبكة عيّنات، وليست قياساً. خطوط التقطير تُحسب بعرض لا يقل عن عرض خلية الشبكة.',
      );
    }
    if (ring == null) warnings.add('لا توجد حدود للمجموعة، فلا يمكن حساب التغطية.');
    return IrrigationPlan(
      zoneId: zone.id,
      zoneName: zone.name,
      labelAr: 'تقدير من مواصفات أدخلها المستخدم',
      hasBoundary: ring != null,
      elements: views,
      sprinklerCount: sprinklers.length,
      dripLineCount: lines.length,
      totalFlowLpm: totalFlow,
      dailyLiters: daily,
      estimatedMinutes: minutes,
      maxRunMinutes: maxRunMin,
      needsMultipleSessions: multiple,
      sessions: sessions,
      sessionNoteAr: sessionNote,
      pumpFlowLpm: pumpFlow,
      pumpFlowNoteAr: pumpNote,
      coverage: coverage,
      warnings: warnings,
    );
  }

  static String _g(double v) => v == v.roundToDouble() ? v.round().toString() : v.toString();

  // ---------------------------------------------------------------- moisture heat map (display only)

  /// The mock's own limits, the same as the server's defaults: a reading counts for two minutes, a cell farther than
  /// 30 m from every sensor is a guess.
  static const _heatFreshSeconds = 120;
  static const _heatFarMeters = 30.0;

  /// Every mock sensor of a zone shares the zone's soil, so each one is given a small steady offset to look like a
  /// real field with wetter and drier corners.
  double _sensorMoisture(_MZone zone, _MSensor sensor) => (zone.moisture + ((sensor.id * 7) % 11 - 5)).clamp(0.0, 100.0);

  @override
  Future<Result<MoistureHeatmap>> getMoistureHeatmap(int zoneId) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    final ring = zone.boundary;
    if (ring == null) {
      return _refuse(_bad('zone_without_boundary', 'لا تُحسب الخريطة الحرارية لمجموعة بلا حدود. ارسم حدود المجموعة أولاً.', 409, AppErrorType.refused));
    }
    final now = _clock();
    final fresh = _online(now);
    final used = <HeatmapSensor>[];
    final excluded = <HeatmapExcluded>[];
    final samples = <(GeoPoint, double)>[];
    void leaveOut(_MSensor s, String reason, String reasonAr) =>
        excluded.add(HeatmapExcluded(sensorId: s.id, name: s.name, reason: reason, reasonAr: reasonAr));
    for (final s in _sensorsOf(zoneId)) {
      if (s.kind != SensorKind.moisture) continue;
      final p = s.geo;
      if (p == null) {
        leaveOut(s, 'no_position', 'ليس له موقع حقيقي على الخريطة');
      } else if (!Geo.contains(ring, p)) {
        leaveOut(s, 'outside_boundary', 'موقعه الحقيقي خارج حدود الأرض الحالية');
      } else if (!fresh) {
        leaveOut(s, 'stale', 'قراءته أقدم من حد الحداثة (الجهاز يُعدّ غير متصل)');
      } else {
        final v = (_sensorMoisture(zone, s) * 10).round() / 10;
        used.add(HeatmapSensor(sensorId: s.id, name: s.name, moisture: v, readAt: now));
        samples.add((p, v));
      }
    }
    final plant = zone.plantId == null ? null : _plants[zone.plantId];
    final thresholds = plant == null
        ? null
        : HeatmapThresholds(
            moistureMin: plant.moistureMin,
            moistureTarget: plant.moistureTarget,
            wetAbove: plant.moistureTarget + _wetMargin,
            plantNameAr: plant.nameAr,
          );
    final available = used.length >= 2;
    return _respond(() => MoistureHeatmap(
          zoneId: zoneId,
          labelAr: 'تقدير بين نقاط القياس وليس قياساً لكل نقطة',
          methodAr: 'استيفاء بالمسافة العكسية (IDW) بالأس 2 من آخر قراءة رطوبة لكل حساس له موقع حقيقي داخل الحدود.',
          available: available,
          messageAr: available ? null : 'تحتاج حساسين على الأقل بمواقع حقيقية.',
          sensors: used,
          excluded: excluded,
          lastReadingAt: used.isEmpty ? null : now,
          lastReadingSecondsAgo: used.isEmpty ? null : 0,
          freshnessSeconds: _heatFreshSeconds,
          farDistanceM: _heatFarMeters,
          thresholds: thresholds,
          grid: available ? Geo.idwGrid(ring, samples, _heatFarMeters) : null,
        ));
  }

  @override
  Future<Result<List<IrrigationPlan>>> getIrrigationPlans() => _respond(() => [
        for (final z in _zones.values)
          if (z.boundary != null || _elements.values.any((e) => e.zoneId == z.id)) _plan(z),
      ]);

  @override
  Future<Result<IrrigationPlan>> getIrrigationPlan(int zoneId) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    return _respond(() => _plan(zone));
  }

  @override
  Future<Result<IrrigationElement>> createElement(int zoneId, ElementDraft draft) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    final ring = zone.boundary;
    if (ring == null) {
      return _refuse(_bad('zone_without_boundary', 'ارسم حدود المجموعة أولاً ثم أضف عناصر الري داخلها.', 409, AppErrorType.refused));
    }
    final isSprinkler = draft.kind == ElementKind.sprinkler;
    if (isSprinkler ? (draft.points != null || draft.spacingCm != null || draft.emitterLph != null || draft.wetWidthM != null)
        : (draft.center != null || draft.radiusM != null || draft.flowLpm != null)) {
      return _refuse(_bad('invalid_element', 'حقول لا تخص هذا النوع من العناصر.'));
    }
    final count = _elements.values.where((e) => e.zoneId == zoneId && e.kind == draft.kind).length;
    final limit = isSprinkler ? ElementLimits.maxSprinklers : ElementLimits.maxDripLines;
    if (count >= limit) {
      return _refuse(_bad('too_many_elements',
          'وصلت إلى الحد الأقصى لعدد العناصر في المجموعة ($limit ${draft.kind.labelAr}).', 409, AppErrorType.refused));
    }
    final e = _MElement(++_elementSeq, zoneId, draft.kind)
      ..center = draft.center
      ..radiusM = draft.radiusM
      ..flowLpm = draft.flowLpm
      ..points = draft.points
      ..spacingCm = draft.spacingCm
      ..emitterLph = draft.emitterLph
      ..wetWidthM = isSprinkler ? null : (draft.wetWidthM ?? ElementLimits.defaultWetWidthM);
    final problem = _checkElement(draft.kind, e, ring);
    if (problem != null) {
      _elementSeq--;
      return _refuse(problem);
    }
    _elements[e.id] = e;
    final number = _elements.values.where((x) => x.zoneId == zoneId && x.kind == e.kind && x.id <= e.id).length;
    return _respond(() => _elementView(e, ring, number));
  }

  @override
  Future<Result<IrrigationElement>> updateElement(int elementId, ElementDraft changes) {
    final e = _elements[elementId];
    if (e == null) return _refuse(_bad('element_not_found', 'عنصر الري غير موجود.', 404, AppErrorType.notFound));
    final ring = _zones[e.zoneId]?.boundary;
    if (ring == null) return _refuse(_bad('zone_without_boundary', 'ارسم حدود المجموعة أولاً.', 409, AppErrorType.refused));
    final isSprinkler = e.kind == ElementKind.sprinkler;
    if (isSprinkler ? (changes.points != null || changes.spacingCm != null || changes.emitterLph != null || changes.wetWidthM != null)
        : (changes.center != null || changes.radiusM != null || changes.flowLpm != null)) {
      return _refuse(_bad('invalid_element', 'حقول لا تخص هذا النوع من العناصر.'));
    }
    final next = _MElement(e.id, e.zoneId, e.kind)
      ..center = changes.center ?? e.center
      ..radiusM = changes.radiusM ?? e.radiusM
      ..flowLpm = changes.flowLpm ?? e.flowLpm
      ..points = changes.points ?? e.points
      ..spacingCm = changes.spacingCm ?? e.spacingCm
      ..emitterLph = changes.emitterLph ?? e.emitterLph
      ..wetWidthM = changes.wetWidthM ?? e.wetWidthM;
    final problem = _checkElement(e.kind, next, ring);
    if (problem != null) return _refuse(problem);
    _elements[e.id] = next;
    final number = _elements.values.where((x) => x.zoneId == e.zoneId && x.kind == e.kind && x.id <= e.id).length;
    return _respond(() => _elementView(next, ring, number));
  }

  @override
  Future<Result<bool>> deleteElement(int elementId) {
    if (_elements.remove(elementId) == null) {
      return _refuse(_bad('element_not_found', 'عنصر الري غير موجود.', 404, AppErrorType.notFound));
    }
    return _respond(() => true);
  }

  /// A real position counts only while it is inside its zone's current boundary (same rule as the server).
  GeoPoint? _shownGeo(_MZone zone, GeoPoint? geo) {
    final ring = zone.boundary;
    if (geo == null || ring == null || !Geo.contains(ring, geo)) return null;
    return geo;
  }

  @override
  Future<Result<bool>> saveGeoLayout(GeoLayoutEdit edit) {
    // Same rules as the server: everything is checked first, so a refusal changes nothing.
    final writes = <void Function()>[];
    for (final entry in [...edit.sensors.entries.map((e) => (true, e)), ...edit.pumps.entries.map((e) => (false, e))]) {
      final isSensor = entry.$1;
      final id = entry.$2.key;
      final sensor = isSensor ? _sensors[id] : null;
      final pump = isSensor ? null : _pumps[id];
      if (sensor == null && pump == null) {
        return _refuse(AppException(AppErrorType.notFound, isSensor ? 'الحساس غير موجود.' : 'المضخة غير موجودة.',
            code: isSensor ? 'sensor_not_found' : 'pump_not_found', statusCode: 404));
      }
      final zoneId = sensor?.zoneId ?? pump!.zoneId;
      final zone = zoneId == null ? null : _zones[zoneId];
      if (zone == null) {
        return _refuse(const AppException(AppErrorType.refused, 'ضع العنصر في مجموعة أولاً ثم حدّد موقعه على الخريطة.',
            code: 'not_in_zone', statusCode: 409));
      }
      if (zone.boundary == null) {
        return _refuse(const AppException(
            AppErrorType.refused, 'ارسم حدود المجموعة أولاً ثم ضع عناصرها على الخريطة الحقيقية.',
            code: 'zone_without_boundary', statusCode: 409));
      }
      final point = entry.$2.value;
      if (!Geo.contains(zone.boundary!, point)) {
        final name = sensor?.name ?? pump!.name;
        return _refuse(AppException(AppErrorType.validation, 'موقع «$name» خارج حدود أرض مجموعته. ضعه داخل الحدود.',
            code: 'position_outside_boundary', statusCode: 422));
      }
      writes.add(() {
        if (sensor != null) sensor.geo = point;
        if (pump != null) pump.geo = point;
      });
    }
    for (final write in writes) {
      write();
    }
    return _respond(() => true);
  }

  @override
  Future<Result<bool>> saveMapLayout(MapLayoutEdit edit) async {
    // Same rules as the server, validated against the final state first so a refusal changes nothing.
    if (edit.zones.length > kMaxMapZonesPerSave) {
      return _refuse(_layoutRefusal('validation_error', 'عدد المجموعات في الدفعة أكبر من الحد المسموح.', 422));
    }
    final finalRects = <int, Rect?>{for (final z in _zones.values) z.id: z.layout};
    for (final entry in edit.zones.entries) {
      if (!_zones.containsKey(entry.key)) return _refuse(_zoneNotFound);
      if (!insideMap(entry.value)) {
        return _refuse(_layoutRefusal(
          'layout_out_of_bounds',
          'مستطيل «${_zones[entry.key]!.name}» يخرج عن حدود الخريطة أو أصغر من الحد الأدنى.',
          422,
        ));
      }
      finalRects[entry.key] = entry.value;
    }
    final placed = <int, Rect>{
      for (final e in finalRects.entries)
        if (e.value != null) e.key: e.value!,
    };
    final clash = firstOverlap(placed);
    if (clash != null) {
      return _refuse(_layoutRefusal(
        'layout_overlap',
        'المجموعتان «${_zones[clash.$1]!.name}» و«${_zones[clash.$2]!.name}» تتداخلان على الخريطة.',
        409,
      ));
    }
    for (final id in edit.sensors.keys) {
      final sensor = _sensors[id];
      if (sensor == null) {
        return _refuse(const AppException(AppErrorType.notFound, 'الحساس غير موجود.', code: 'sensor_not_found', statusCode: 404));
      }
      if (sensor.zoneId == null) return _refuse(_notInZone);
    }
    for (final id in edit.pumps.keys) {
      final pump = _pumps[id];
      if (pump == null) {
        return _refuse(const AppException(AppErrorType.notFound, 'المضخة غير موجودة.', code: 'pump_not_found', statusCode: 404));
      }
      if (pump.zoneId == null) return _refuse(_notInZone);
    }
    for (final entry in edit.zones.entries) {
      _zones[entry.key]!.layout = entry.value;
    }
    for (final entry in edit.sensors.entries) {
      final sensor = _sensors[entry.key]!;
      sensor
        ..pos = entry.value
        ..posZone = sensor.zoneId;
    }
    for (final entry in edit.pumps.entries) {
      final pump = _pumps[entry.key]!;
      pump
        ..pos = entry.value
        ..posZone = pump.zoneId;
    }
    return _respond(() => true);
  }

  static const AppException _notInZone = AppException(
    AppErrorType.refused,
    'ضع العنصر في مجموعة أولاً ثم حدّد موقعه على الخريطة.',
    code: 'not_in_zone',
    statusCode: 409,
  );

  @override
  Future<Result<ScanResult>> scanLeaf(
    Uint8List bytes, {
    required String filename,
    required String contentType,
    String? plantId,
  }) async {
    if (bytes.length > 5 * 1024 * 1024) {
      return _refuse(const AppException(AppErrorType.validation, 'حجم الصورة أكبر من 5 ميغابايت.', statusCode: 413));
    }
    await Future<void>.delayed(latency * 3);
    // The in-app simulation cannot tell a leaf from anything else, so it must not invent a diagnosis
    // (it once called a photo of a person a healthy leaf). The real scan runs on the server through Gemini.
    return _refuse(const AppException(
      AppErrorType.refused,
      'فحص الأوراق غير متاح في وضع المحاكاة. اتصل بالخادم مع تفعيل المستشار لتحليل الصورة.',
      code: 'scan_unavailable',
      statusCode: 503,
    ));
  }

  @override
  Future<Result<CommandResult>> syncSystem() {
    final zone = _zoneOrMain(null);
    if (zone == null) return _refuse(_zoneNotFound);
    return _respond(() => _command(zone, 'تمت مزامنة النظام بنجاح.'));
  }

  @override
  Future<Result<CommandResult>> rebootHardware() {
    final zone = _zoneOrMain(null);
    if (zone == null) return _refuse(_zoneNotFound);
    final now = _clock();
    _accountPumps(now);
    for (final pump in _pumps.values) {
      _stopPump(pump, now, 'reboot');
    }
    _rebootUntil = now.add(const Duration(seconds: 8));
    return _respond(() => _command(zone, 'تم إرسال أمر إعادة التشغيل. سيعود الجهاز خلال ثوانٍ.'));
  }

  // ---------------------------------------------------------------- API: zones

  @override
  Future<Result<List<Zone>>> getZones() => _respond(() => [for (final z in _zones.values) _zoneModel(z)]);

  @override
  Future<Result<ZonesSummary>> getSummary(StatsRange range) => _respond(() {
        final items = [for (final z in _zones.values) _summaryOf(z)];
        return ZonesSummary(
          zones: items,
          totalWaterSavedLiters: items.fold(0.0, (sum, z) => sum + z.waterSavedLiters),
          estimatedNote: null,
        );
      });

  /// A refusal when a sensor or pump does not exist or already belongs to another zone, else null.
  AppException? _checkAssignable(List<int> sensorIds, List<int> pumpIds, int? zoneId) {
    for (final id in sensorIds) {
      final sensor = _sensors[id];
      if (sensor == null) {
        return AppException(AppErrorType.notFound, 'الحساس $id غير موجود.', code: 'sensor_not_found', statusCode: 404);
      }
      if (sensor.zoneId != null && sensor.zoneId != zoneId) {
        return AppException(AppErrorType.refused, 'الحساس $id يتبع منطقة أخرى بالفعل.',
            code: 'sensor_already_assigned', statusCode: 409);
      }
    }
    for (final id in pumpIds) {
      final pump = _pumps[id];
      if (pump == null) {
        return AppException(AppErrorType.notFound, 'المضخة $id غير موجودة.', code: 'pump_not_found', statusCode: 404);
      }
      if (pump.zoneId != null && pump.zoneId != zoneId) {
        return AppException(AppErrorType.refused, 'المضخة $id تتبع منطقة أخرى بالفعل.',
            code: 'pump_already_assigned', statusCode: 409);
      }
    }
    return null;
  }

  @override
  Future<Result<Zone>> createZone({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    String? plantId,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
    ZoneLocation? location,
    bool notificationsEnabled = true,
  }) {
    if (_zones.values.any((z) => z.name == name)) {
      return _refuse(const AppException(AppErrorType.refused, 'اسم المنطقة مستخدم بالفعل.',
          code: 'zone_name_taken', statusCode: 409));
    }
    final plant = plantId == null ? null : _ensurePlant(plantId);
    if (plantId != null && plant == null) return _refuse(_plantNotFound);
    final problem = _checkAssignable(sensorIds, pumpIds, null);
    if (problem != null) return _refuse(problem);
    final zone = _MZone(++_zoneSeq, name, _clock())
      ..plantId = plant?.id
      ..areaM2 = areaM2
      ..irrigationType = irrigationType
      ..location = location
      ..notifications = notificationsEnabled;
    _zones[zone.id] = zone;
    for (final id in sensorIds) {
      _sensors[id]!.zoneId = zone.id;
    }
    for (final id in pumpIds) {
      _pumps[id]!.zoneId = zone.id;
    }
    return _respond(() => _zoneModel(zone));
  }

  @override
  Future<Result<Zone>> updateZone(
    int zoneId, {
    String? name,
    double? areaM2,
    IrrigationType? irrigationType,
    String? plantId,
    List<int>? sensorIds,
    List<int>? pumpIds,
    ZoneLocation? location,
    bool clearLocation = false,
    bool? notificationsEnabled,
  }) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    if (name != null && name != zone.name && _zones.values.any((z) => z.name == name)) {
      return _refuse(const AppException(AppErrorType.refused, 'اسم المنطقة مستخدم بالفعل.',
          code: 'zone_name_taken', statusCode: 409));
    }
    final plant = plantId == null ? null : _ensurePlant(plantId);
    if (plantId != null && plant == null) return _refuse(_plantNotFound);
    final problem = _checkAssignable(sensorIds ?? const [], pumpIds ?? const [], zoneId);
    if (problem != null) return _refuse(problem);
    _advance();
    final now = _clock();
    if (name != null) zone.name = name;
    if (areaM2 != null) zone.areaM2 = areaM2;
    if (irrigationType != null) zone.irrigationType = irrigationType;
    if (plant != null) zone.plantId = plant.id;
    if (location != null) zone.location = location;
    if (clearLocation) zone.location = null;
    if (notificationsEnabled != null) zone.notifications = notificationsEnabled;
    if (sensorIds != null) {
      for (final sensor in _sensorsOf(zoneId)) {
        if (!sensorIds.contains(sensor.id)) sensor.zoneId = null;
      }
      for (final id in sensorIds) {
        _sensors[id]!.zoneId = zoneId;
      }
    }
    if (pumpIds != null) {
      for (final pump in _pumpsOf(zoneId)) {
        if (!pumpIds.contains(pump.id)) {
          _stopPump(pump, now, 'zone_change');
          pump.zoneId = null;
        }
      }
      for (final id in pumpIds) {
        _pumps[id]!.zoneId = zoneId;
      }
    }
    return _respond(() => _zoneModel(zone));
  }

  // ---------------------------------------------------------------- land boundary (display and estimates only)

  static const _mockEt0 = 6.0; // mm/day, the same fixed value the backend's mock weather uses
  static const _efficiency = {
    IrrigationType.drip: 0.9,
    IrrigationType.sprinkler: 0.75,
    IrrigationType.surface: 0.6,
  };

  AppException _geoRefusal(GeoError error) =>
      AppException(AppErrorType.validation, error.messageAr, code: error.code, statusCode: 422);

  AppException? _boundaryOverlap(List<GeoPoint> points, int? zoneId) {
    for (final other in _zones.values) {
      if (other.id == zoneId || other.boundary == null) continue;
      if (Geo.overlap(points, other.boundary!)) {
        return AppException(AppErrorType.refused, 'حدود الأرض تتداخل مع حدود المجموعة «${other.name}».',
            code: 'boundary_overlap', statusCode: 409);
      }
    }
    return null;
  }

  WaterFigure _waterFigure(double area, _MZone? zone, IrrigationType type) {
    final plant = zone?.plantId == null ? null : _plants[zone!.plantId];
    final warnings = <String>[];
    if (plant == null) {
      warnings.add('لم يتم اختيار نبات لهذه المنطقة، لا يمكن حساب الاحتياج المائي.');
    } else if (plant.kc == null) {
      warnings.add('معامل المحصول (Kc) غير محدد لنبات هذه المنطقة. أدخل قيمته من مصدر موثوق (مثل نشرة FAO-56).');
    }
    if (area <= 0) warnings.add('مساحة المنطقة صفر أو غير محددة.');
    final ok = warnings.isEmpty;
    final liters = ok ? ((area * _mockEt0 * plant!.kc! / _efficiency[type]!) * 10).round() / 10 : null;
    return WaterFigure(areaM2: area, dailyLiters: liters, warnings: warnings);
  }

  @override
  Future<Result<BoundaryPreview>> previewBoundary(List<GeoPoint> points, {int? zoneId}) {
    final zone = zoneId == null ? null : _zones[zoneId];
    if (zoneId != null && zone == null) return _refuse(_zoneNotFound);
    final BoundaryMeasure measured;
    try {
      measured = Geo.measure(points);
    } on GeoError catch (e) {
      return _refuse(_geoRefusal(e));
    }
    final overlap = _boundaryOverlap(points, zoneId);
    if (overlap != null) return _refuse(overlap);
    final type = zone?.irrigationType ?? IrrigationType.drip;
    final here = GeoPoint(_location.latitude, _location.longitude);
    final distance = Geo.distanceKm(measured.center, here);
    return _respond(() => BoundaryPreview(
          areaM2: measured.areaM2,
          perimeterM: measured.perimeterM,
          vertices: points.length,
          center: measured.center,
          current: zone == null ? null : _waterFigure(zone.areaM2, zone, type),
          projected: _waterFigure(measured.areaM2, zone, type),
          locationSuggestion: LocationSuggestion(
            suggested: measured.center,
            current: here,
            currentName: _location.name,
            distanceKm: (distance * 100).round() / 100,
            differs: distance >= 0.5,
          ),
          noteAr: 'المساحة محسوبة من الحدود التي رسمتها، والاحتياج المائي تقدير استشاري ولا يغيّر أوامر المضخات.',
        ));
  }

  @override
  Future<Result<Zone>> saveBoundary(
    int zoneId, {
    required List<GeoPoint> points,
    required LandType landType,
    required double acceptedAreaM2,
    bool useCenterAsSystemLocation = false,
  }) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    final BoundaryMeasure measured;
    try {
      measured = Geo.measure(points);
    } on GeoError catch (e) {
      return _refuse(_geoRefusal(e));
    }
    if ((acceptedAreaM2 - measured.areaM2).abs() > 0.1) {
      return _refuse(AppException(
          AppErrorType.refused, 'المساحة المحسوبة ${measured.areaM2} م² تختلف عن التي أكّدتها. راجع الأرقام وأكّد من جديد.',
          code: 'area_not_confirmed', statusCode: 409));
    }
    final overlap = _boundaryOverlap(points, zoneId);
    if (overlap != null) return _refuse(overlap);
    zone
      ..boundary = List.of(points)
      ..landType = landType
      ..boundaryArea = measured.areaM2
      ..boundaryCenter = measured.center
      ..areaM2 = measured.areaM2;
    if (useCenterAsSystemLocation) {
      final hour = simulatedHour;
      final day = _simNow().add(estimatedOffset(_location.longitude));
      _location = AppLocation(latitude: measured.center.latitude, longitude: measured.center.longitude);
      _setSimulatedTime(day, hour);
    }
    return _respond(() => _zoneModel(zone));
  }

  @override
  Future<Result<Zone>> clearBoundary(int zoneId) {
    final zone = _zones[zoneId];
    if (zone == null) return _refuse(_zoneNotFound);
    zone
      ..boundary = null
      ..landType = null
      ..boundaryArea = null
      ..boundaryCenter = null;
    return _respond(() => _zoneModel(zone));
  }

  static const _knownPlaces = [
    ('بغداد، العراق', GeoPoint(33.3152, 44.3661)),
    ('البصرة، العراق', GeoPoint(30.5085, 47.7835)),
    ('الموصل، العراق', GeoPoint(36.3350, 43.1189)),
    ('أربيل، العراق', GeoPoint(36.1911, 44.0092)),
  ];

  @override
  Future<Result<List<PlaceResult>>> searchPlaces(String query) {
    final q = query.trim();
    if (q.length < 2) {
      return _refuse(const AppException(AppErrorType.validation, 'اكتب حرفين على الأقل.',
          code: 'validation_error', statusCode: 422));
    }
    return _respond(() => [
          for (final (name, point) in _knownPlaces)
            if (name.contains(q)) PlaceResult(name: name, point: point),
        ]);
  }

  @override
  Future<Result<String>> deleteZone(int zoneId) {
    if (!_zones.containsKey(zoneId)) return _refuse(_zoneNotFound);
    _elements.removeWhere((_, e) => e.zoneId == zoneId); // the elements go with their zone
    final now = _clock();
    _accountPumps(now);
    for (final pump in _pumpsOf(zoneId)) {
      _stopPump(pump, now, 'zone_deleted');
      pump.zoneId = null;
    }
    for (final sensor in _sensorsOf(zoneId)) {
      sensor.zoneId = null;
    }
    _alerts.removeWhere((a) => a.zoneId == zoneId);
    _zones.remove(zoneId);
    return _respond(() => 'تم حذف المجموعة وإيقاف مضخاتها.');
  }

  // ---------------------------------------------------------------- API: devices, sensors, pumps

  /// The simulated hardware presents the code: the device becomes paired. Tests call this directly.
  void simulatePairing(String deviceId) {
    final device = _devices[deviceId];
    if (device == null) return;
    device.paired = true;
    device.code = null;
    device.pairAt = null;
  }

  void _autoPair() {
    final now = _clock();
    for (final d in _devices.values) {
      final at = d.pairAt;
      if (!d.paired && at != null && !now.isBefore(at)) simulatePairing(d.id);
    }
  }

  DeviceInfo _deviceModel(_MDevice d) => DeviceInfo(
        id: d.id,
        name: d.name,
        simulated: true,
        paired: d.paired,
        online: d.paired && _online(_clock()),
        sensorIds: [for (final s in _sensors.values) if (s.deviceId == d.id) s.id],
        pumpIds: [for (final p in _pumps.values) if (p.deviceId == d.id) p.id],
      );

  SensorInfo _sensorModel(_MSensor s) =>
      SensorInfo(id: s.id, deviceId: s.deviceId, zoneId: s.zoneId, name: s.name, kind: s.kind);

  PumpInfo _pumpModel(_MPump p) =>
      PumpInfo(id: p.id, deviceId: p.deviceId, zoneId: p.zoneId, name: p.name, kind: p.kind, flowLpm: p.flowLpm);

  @override
  Future<Result<List<DeviceInfo>>> getDevices() => _respond(() {
        _autoPair();
        return [for (final d in _devices.values) _deviceModel(d)];
      });

  @override
  Future<Result<List<SensorInfo>>> getSensors() => _respond(() => [for (final s in _sensors.values) _sensorModel(s)]);

  @override
  Future<Result<List<PumpInfo>>> getPumps() => _respond(() => [for (final p in _pumps.values) _pumpModel(p)]);

  /// A random six-digit code. The mock keeps it only until the simulated hardware "types it in".
  String _newCode() => Random.secure().nextInt(1000000).toString().padLeft(6, '0');

  PairingCode _pairingOf(_MDevice d) {
    d.code = _newCode();
    d.pairAt = _clock().add(const Duration(seconds: 20));
    return PairingCode(device: _deviceModel(d), code: d.code!, expiresInSeconds: 600);
  }

  @override
  Future<Result<PairingCode>> createPairing(String name) {
    final device = _MDevice('dev_${(++_deviceSeq).toString().padLeft(4, '0')}', name, paired: false);
    _devices[device.id] = device;
    return _respond(() => _pairingOf(device));
  }

  @override
  Future<Result<PairingCode>> renewPairing(String deviceId) {
    final device = _devices[deviceId];
    if (device == null) return _refuse(_deviceNotFound);
    if (device.paired) {
      return _refuse(const AppException(AppErrorType.refused, 'هذا الجهاز مقترن بالفعل.',
          code: 'device_already_paired', statusCode: 409));
    }
    return _respond(() => _pairingOf(device));
  }

  AppException? _notPaired(String deviceId) {
    final device = _devices[deviceId];
    if (device == null) return _deviceNotFound;
    if (device.paired) return null;
    return const AppException(AppErrorType.refused, 'الجهاز لم يقترن بعد. أضف حساساته ومضخاته بعد الاقتران.',
        code: 'device_not_paired', statusCode: 409);
  }

  @override
  Future<Result<DeviceInfo>> renameDevice(String deviceId, String name) {
    final device = _devices[deviceId];
    if (device == null) return _refuse(_deviceNotFound);
    device.name = name;
    return _respond(() => _deviceModel(device));
  }

  @override
  Future<Result<String>> deleteDevice(String deviceId) {
    final device = _devices[deviceId];
    if (device == null) return _refuse(_deviceNotFound);
    if (deviceId == _mainDeviceId) {
      return _refuse(const AppException(
        AppErrorType.refused,
        'هذا هو الجهاز الرئيسي المرتبط برمز الجهاز المضبوط في إعدادات الخادم، ولا يمكن حذفه من التطبيق.',
        code: 'device_is_legacy',
        statusCode: 409,
      ));
    }
    final now = _clock();
    _accountPumps(now);
    _pumps.removeWhere((_, p) {
      if (p.deviceId != deviceId) return false;
      _stopPump(p, now, 'pump_deleted');
      return true;
    });
    _sensors.removeWhere((_, s) => s.deviceId == deviceId);
    _devices.remove(deviceId);
    return _respond(() => 'تم حذف الجهاز وإيقاف مضخاته.');
  }

  @override
  Future<Result<SensorInfo>> createSensor({
    required String deviceId,
    required String name,
    required SensorKind kind,
  }) {
    final problem = _notPaired(deviceId);
    if (problem != null) return _refuse(problem);
    final sensor = _MSensor(++_sensorSeq, deviceId, name, kind, null);
    _sensors[sensor.id] = sensor;
    return _respond(() => _sensorModel(sensor));
  }

  @override
  Future<Result<SensorInfo>> updateSensor(int sensorId, {String? name, SensorKind? kind}) {
    final sensor = _sensors[sensorId];
    if (sensor == null) {
      return _refuse(const AppException(AppErrorType.notFound, 'الحساس غير موجود.',
          code: 'sensor_not_found', statusCode: 404));
    }
    if (name != null) sensor.name = name;
    if (kind != null) sensor.kind = kind;
    return _respond(() => _sensorModel(sensor));
  }

  @override
  Future<Result<void>> deleteSensor(int sensorId) {
    if (_sensors.remove(sensorId) == null) {
      return _refuse(const AppException(AppErrorType.notFound, 'الحساس غير موجود.',
          code: 'sensor_not_found', statusCode: 404));
    }
    return _respond(() {});
  }

  @override
  Future<Result<PumpInfo>> createPump({
    required String deviceId,
    required String name,
    required PumpType kind,
    required double flowLpm,
  }) {
    final problem = _notPaired(deviceId);
    if (problem != null) return _refuse(problem);
    if (flowLpm <= 0 || flowLpm > 1000) {
      return _refuse(const AppException(AppErrorType.validation, 'معدل التدفق يجب أن يكون بين 0 و1000 لتر/دقيقة.',
          statusCode: 422));
    }
    final pump = _MPump(++_pumpSeq, deviceId, name, kind, flowLpm, null);
    _pumps[pump.id] = pump;
    return _respond(() => _pumpModel(pump));
  }

  @override
  Future<Result<PumpInfo>> updatePump(int pumpId, {String? name, double? flowLpm}) {
    final pump = _pumps[pumpId];
    if (pump == null) {
      return _refuse(const AppException(AppErrorType.notFound, 'المضخة غير موجودة.',
          code: 'pump_not_found', statusCode: 404));
    }
    if (flowLpm != null && (flowLpm <= 0 || flowLpm > 1000)) {
      return _refuse(const AppException(AppErrorType.validation, 'معدل التدفق يجب أن يكون بين 0 و1000 لتر/دقيقة.',
          statusCode: 422));
    }
    _accountPumps(_clock()); // volumes up to now use the old flow rate
    if (name != null) pump.name = name;
    if (flowLpm != null) pump.flowLpm = flowLpm;
    return _respond(() => _pumpModel(pump));
  }

  @override
  Future<Result<void>> deletePump(int pumpId) {
    final pump = _pumps[pumpId];
    if (pump == null) {
      return _refuse(const AppException(AppErrorType.notFound, 'المضخة غير موجودة.',
          code: 'pump_not_found', statusCode: 404));
    }
    final now = _clock();
    _accountPumps(now);
    _stopPump(pump, now, 'pump_deleted'); // always stopped before it disappears
    _pumps.remove(pumpId);
    return _respond(() {});
  }

  @override
  void dispose() {}
}
