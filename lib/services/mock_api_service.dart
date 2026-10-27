import 'dart:math';

import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/alert.dart';
import '../models/device_status.dart';
import '../models/irrigation_status.dart';
import '../models/overview.dart';
import '../models/plant.dart';
import '../models/scan_result.dart';
import '../models/sensor_reading.dart';
import '../models/weather_info.dart';
import '../models/weekly_stats.dart';
import '../models/zone.dart';
import 'api_service.dart';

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
const double _rainPostpone = 60;
const List<double> _npkGramsPerLiter = [20, 10, 15];
const List<String> _weekdaysAr = ['الاثنين', 'الثلاثاء', 'الأربعاء', 'الخميس', 'الجمعة', 'السبت', 'الأحد'];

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
  double moistureSum = 0;
  double nSum = 0;
  double pSum = 0;
  double kSum = 0;
  int samples = 0;
}

/// In-app simulation of the whole backend. Used when "mock mode" is on, so the
/// app can be demonstrated with no server and no hardware.
class MockApiService implements IrrigationApi {
  MockApiService({
    DateTime Function()? clock,
    Random? random,
    this.latency = const Duration(milliseconds: 250),
  })  : _clock = clock ?? DateTime.now,
        _rng = random ?? Random(7) {
    _lastTick = _clock();
    _seedHistory();
    _raiseAlert(
      AlertType.lowBattery,
      AlertSeverity.warning,
      'بطارية الجهاز منخفضة (18%). يرجى الشحن أو الاستبدال. (تنبيه تجريبي في وضع المحاكاة)',
    );
  }

  final DateTime Function() _clock;
  final Random _rng;
  final Duration latency;

  late DateTime _lastTick;
  double _moisture = 52;
  double _n = 38;
  double _p = 24;
  double _k = 33;
  double _soilTemp = 24;
  double _reservoir = 85;
  double _battery = 18;
  int _rssi = -58;
  DateTime? _rebootUntil;

  bool _auto = false;
  bool _weatherSync = true;
  String _activePlantId = 'bermuda';
  String _aiText = 'الري التلقائي متوقف. يمكنك تفعيله من الشاشة الرئيسية.';
  String _aiCode = 'auto_off';
  DateTime? _aiAt;

  final Map<PumpType, _PumpRuntime> _pumps = {for (final p in PumpType.values) p: _PumpRuntime()};
  final Map<DateTime, _Day> _days = {};
  final List<Alert> _alerts = [];
  final Map<int, Zone> _zones = {
    1: const Zone(
      id: 1,
      name: 'الحديقة الرئيسية',
      plantId: 'bermuda',
      sensorCount: 1,
      pumpCount: 2,
      areaM2: 0,
      irrigationType: IrrigationType.drip,
      autoMode: false,
    ),
  };
  int _zoneSeq = 1;
  int _alertSeq = 0;

  static const List<Plant> _plants = [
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
      active: false,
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
      active: false,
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
      active: false,
    ),
  ];

  Plant get _plant => _plants.firstWhere((p) => p.id == _activePlantId);

  @override
  bool get isMock => true;

  // ---------------------------------------------------------------- simulation

  static DateTime _dateOnly(DateTime t) => DateTime(t.year, t.month, t.day);

  _Day _dayStats(DateTime t) => _days.putIfAbsent(_dateOnly(t), _Day.new);

  void _seedHistory() {
    final today = _dateOnly(_clock());
    for (var i = 56; i >= 1; i--) {
      final day = _dayStats(today.subtract(Duration(days: i)));
      day.water = 80 + _rng.nextDouble() * 130;
      day.fertilizer = _rng.nextDouble() < 0.4 ? 0.5 + _rng.nextDouble() * 2 : 0;
      day.samples = 24;
      day.moistureSum = (40 + _rng.nextDouble() * 20) * 24;
      day.nSum = (30 + _rng.nextDouble() * 20) * 24;
      day.pSum = (18 + _rng.nextDouble() * 17) * 24;
      day.kSum = (25 + _rng.nextDouble() * 20) * 24;
    }
  }

  bool _online(DateTime now) => _rebootUntil == null || !now.isBefore(_rebootUntil!);

  void _rollDay(_PumpRuntime rt, DateTime now) {
    final today = _dateOnly(now);
    if (rt.day != today) {
      rt.day = today;
      rt.dailyUsed = 0;
    }
  }

  double _cooldownRemaining(PumpType pump, DateTime now) {
    final rt = _pumps[pump]!;
    if (rt.running || rt.lastStoppedAt == null) return 0;
    final elapsed = now.difference(rt.lastStoppedAt!).inMilliseconds / 1000;
    return max(0, mockPumpSpecs[pump]!.cooldownSeconds - elapsed);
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

  Map<PumpType, double> _accountPumps(DateTime now) {
    final ran = <PumpType, double>{};
    for (final entry in _pumps.entries) {
      final rt = entry.value;
      final spec = mockPumpSpecs[entry.key]!;
      _rollDay(rt, now);
      if (!rt.running) continue;
      final end = now.isBefore(rt.deadline!) ? now : rt.deadline!;
      final dt = max(0, end.difference(rt.accountedUntil!).inMilliseconds / 1000).toDouble();
      final liters = spec.flowLitersPerMinute * dt / 60;
      rt.dailyUsed = min(spec.dailyCapLiters, rt.dailyUsed + liters);
      rt.accountedUntil = end;
      ran[entry.key] = dt;
      final day = _dayStats(now);
      if (entry.key == PumpType.water) {
        day.water += liters;
      } else {
        day.fertilizer += liters;
      }
      if (!now.isBefore(rt.deadline!)) _stopRuntime(rt, rt.deadline!, rt.deadlineReason);
    }
    return ran;
  }

  void _advance() {
    final now = _clock();
    final dt = max(0, now.difference(_lastTick).inMilliseconds / 1000).toDouble();
    _lastTick = now;
    final ran = _accountPumps(now);
    final waterSeconds = ran[PumpType.water] ?? 0;
    final fertSeconds = ran[PumpType.fertilizer] ?? 0;

    double noise(double amp) => (_rng.nextDouble() * 2 - 1) * amp;
    final dry = (0.02 + max(0, _soilTemp - 25) * 0.002) * dt;
    _moisture = (_moisture - dry + 0.3 * waterSeconds + noise(0.25)).clamp(5, 98).toDouble();
    _reservoir = (_reservoir - 0.06 * waterSeconds + 0.01 * max(0, dt - waterSeconds)).clamp(0, 100).toDouble();
    _n = (_n - 0.001 * dt + 0.25 * fertSeconds + noise(0.3)).clamp(1, 400).toDouble();
    _p = (_p - 0.001 * dt + 0.12 * fertSeconds + noise(0.3)).clamp(1, 400).toDouble();
    _k = (_k - 0.001 * dt + 0.18 * fertSeconds + noise(0.3)).clamp(1, 400).toDouble();
    _soilTemp = (_soilTemp + noise(0.05)).clamp(15, 42).toDouble();
    _rssi = (_rssi + _rng.nextInt(5) - 2).clamp(-85, -40);

    final day = _dayStats(now)
      ..moistureSum += _moisture
      ..nSum += _n
      ..pSum += _p
      ..kSum += _k
      ..samples += 1;
    assert(day.samples > 0);

    if (!_online(now)) {
      for (final rt in _pumps.values) {
        if (rt.running) _stopRuntime(rt, now, 'device_offline');
      }
    }
    if (_auto) _runAi(now);
  }

  void _setAi(String code, String text, DateTime now) {
    const passive = {'moisture_ok', 'irrigating'};
    if (passive.contains(code) &&
        !passive.contains(_aiCode) &&
        _aiAt != null &&
        now.difference(_aiAt!).inSeconds < 60) {
      return;
    }
    if (code != _aiCode || text != _aiText) {
      _aiCode = code;
      _aiText = text;
      _aiAt = now;
    }
  }

  void _runAi(DateTime now) {
    final plant = _plant;
    final weather = _weatherSync ? _mockWeatherData() : null;
    final rain = weather?.rainProbability;
    final water = _pumps[PumpType.water]!;
    final fert = _pumps[PumpType.fertilizer]!;
    if (!_online(now)) {
      _setAi('device_offline', 'الجهاز غير متصل، تم إيقاف الري التلقائي مؤقتاً.', now);
      return;
    }
    if (water.running) {
      if (_moisture >= plant.moistureTarget) {
        _stopRuntime(water, now, 'ai_target_reached');
        _setAi('target_reached', 'تم الوصول إلى الرطوبة المستهدفة (${_moisture.round()}%)، تم إيقاف الري.', now);
      } else {
        _setAi('irrigating',
            'جاري الري حتى تصل الرطوبة إلى ${plant.moistureTarget.round()}% (الحالية ${_moisture.round()}%).', now);
      }
      return;
    }
    if (_moisture < plant.moistureMin) {
      final critical = _moisture < plant.moistureMin - 10;
      if (rain != null && rain >= _rainPostpone && !critical) {
        _setAi('rain_postponed', 'تم تأجيل الري بسبب احتمال مطر $rain%.', now);
        return;
      }
      final text = 'رطوبة التربة ${_moisture.round()}% أقل من الحد الأدنى ${plant.moistureMin.round()}%، تم بدء الري.';
      final refusal = _checkStart(PumpType.water, now);
      if (refusal == null) {
        _start(PumpType.water, now);
        _setAi('irrigation_started', text, now);
      } else {
        _setAi('irrigation_started_blocked', '$text لكن تم المنع: ${refusal.message}', now);
      }
      return;
    }
    final deficits = <String>[
      if (_n < plant.nitrogen * 0.8) 'النيتروجين',
      if (_p < plant.phosphorus * 0.8) 'الفسفور',
      if (_k < plant.potassium * 0.8) 'البوتاسيوم',
    ];
    if (deficits.isNotEmpty && !fert.running) {
      final names = deficits.join('، ');
      if (rain != null && rain >= _rainPostpone) {
        _setAi('fertilizer_postponed', 'نقص في $names، تم تأجيل التسميد بسبب احتمال مطر $rain%.', now);
        return;
      }
      final refusal = _checkStart(PumpType.fertilizer, now);
      if (refusal == null) {
        _start(PumpType.fertilizer, now);
        _setAi('fertilizer_started', 'نقص في $names، تم تشغيل مضخة السماد.', now);
      } else {
        _setAi('fertilizer_started_blocked', 'نقص في $names لكن تم المنع: ${refusal.message}', now);
      }
      return;
    }
    _setAi('moisture_ok', 'الرطوبة ضمن المجال المناسب (${_moisture.round()}%)، لا حاجة للري حالياً.', now);
  }

  /// Returns null when the start is allowed, otherwise the refusal.
  AppException? _checkStart(PumpType pump, DateTime now) {
    final rt = _pumps[pump]!;
    final spec = mockPumpSpecs[pump]!;
    _rollDay(rt, now);
    AppException refuse(String code, String message, [int? retry]) =>
        AppException(AppErrorType.refused, message, code: code, statusCode: 409, retryAfterSeconds: retry);
    if (!_online(now)) {
      return refuse('device_offline', 'الجهاز غير متصل، لا يمكن تشغيل المضخات حتى يعود الاتصال.');
    }
    if (rt.running) return null;
    final cooldown = _cooldownRemaining(pump, now);
    if (cooldown > 0) {
      return refuse(
        'cooldown_active',
        '${pump.labelAr} في فترة التبريد، يمكن التشغيل بعد ${_fmtDuration(cooldown)}.',
        cooldown.ceil(),
      );
    }
    if (spec.dailyCapLiters - rt.dailyUsed <= 0.05) {
      return refuse(
        'daily_cap_reached',
        'تم بلوغ الحد اليومي لـ${pump.labelAr} (${_fmtNum(spec.dailyCapLiters)} لتر). يُعاد ضبط الحد في منتصف الليل.',
      );
    }
    if (pump == PumpType.water && _reservoir < _reservoirMinLevel) {
      return refuse(
        'reservoir_low',
        'مستوى الخزان منخفض (${_reservoir.round()}%). تم منع التشغيل لحماية المضخة من العمل على الجاف.',
      );
    }
    return null;
  }

  void _start(PumpType pump, DateTime now) {
    final rt = _pumps[pump]!;
    final spec = mockPumpSpecs[pump]!;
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

  void _raiseAlert(AlertType type, AlertSeverity severity, String message) {
    final now = _clock();
    _alertSeq++;
    _alerts.add(Alert(
      id: _alertSeq.toRadixString(16).padLeft(12, '0'),
      type: type,
      severity: severity,
      message: message,
      zoneId: 1,
      createdAt: now,
      updatedAt: now,
      active: true,
      acknowledged: false,
    ));
  }

  // ---------------------------------------------------------------- views

  /// True while [getOverview] gathers its parts, so the whole call waits for one latency, not four.
  bool _batching = false;

  Future<Result<T>> _respond<T>(T Function() build) async {
    if (!_batching && latency > Duration.zero) await Future<void>.delayed(latency);
    _advance();
    return Result.success(build());
  }

  Future<Result<T>> _refuse<T>(AppException error) async {
    if (latency > Duration.zero) await Future<void>.delayed(latency);
    return Result.failure(error);
  }

  PumpState _pumpState(PumpType pump, DateTime now) {
    final rt = _pumps[pump]!;
    final spec = mockPumpSpecs[pump]!;
    _rollDay(rt, now);
    return PumpState(
      pump: pump,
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

  IrrigationStatus _status() {
    final now = _clock();
    final online = _online(now);
    return IrrigationStatus(
      mode: 'mock',
      autoMode: _auto,
      weatherSync: _weatherSync,
      activePlantId: _activePlantId,
      device: DeviceStatus(
        deviceId: 'app-mock-01',
        online: online,
        rebooting: !online,
        lastSeen: online ? now : _rebootUntil?.subtract(const Duration(seconds: 8)),
        wifiRssi: _rssi,
        battery: _battery,
        reservoirLevel: double.parse(_reservoir.toStringAsFixed(1)),
      ),
      water: _pumpState(PumpType.water, now),
      fertilizer: _pumpState(PumpType.fertilizer, now),
      // Same calculation as the statistics screen: saved = fixed schedule volume - actual volume.
      waterSavedLiters: _stats(StatsRange.weekly).waterSavedLiters,
      baselineDailyLiters: _baselineDailyLiters,
      aiDecision: AiDecision(text: _aiText, code: _aiCode, at: _aiAt),
      activeAlerts: _alerts.where((a) => a.active).length,
      scenario: 'in-app',
      serverTime: now,
    );
  }

  CommandResult _command(String message) => CommandResult(message: message, status: _status());

  WeatherInfo _mockWeatherData() => WeatherInfo(
        available: true,
        temperature: 31,
        humidity: 28,
        windSpeed: 9.5,
        weatherCode: 1,
        conditionAr: 'صافٍ غالباً',
        rainProbability: 10,
        source: 'mock',
        stale: false,
        fetchedAt: _clock(),
        aiDecision: '',
      );

  // ---------------------------------------------------------------- API

  @override
  Future<Result<bool>> checkHealth() => _respond(() => true);

  @override
  Future<Result<IrrigationStatus>> getStatus() => _respond(_status);

  @override
  Future<Result<SensorReading>> getLatestReading() => _respond(
        () => SensorReading(
          deviceId: 'app-mock-01',
          moisture: double.parse(_moisture.toStringAsFixed(1)),
          nitrogen: double.parse(_n.toStringAsFixed(1)),
          phosphorus: double.parse(_p.toStringAsFixed(1)),
          potassium: double.parse(_k.toStringAsFixed(1)),
          soilTemperature: double.parse(_soilTemp.toStringAsFixed(1)),
          reservoirLevel: double.parse(_reservoir.toStringAsFixed(1)),
          battery: _battery,
          wifiRssi: _rssi,
          timestamp: _clock(),
        ),
      );

  /// Status of one mock zone. Only the first zone is wired to the simulated device; the others have no pumps.
  IrrigationStatus _zoneStatus(Zone zone) => zone.id == 1
      ? _status().copyWith(zoneId: zone.id, zoneName: zone.name)
      : _status().copyWith(zoneId: zone.id, zoneName: zone.name, autoMode: zone.autoMode, pumpList: const []);

  CommandResult _zoneCommand(String message, int zoneId) =>
      CommandResult(message: message, status: _zoneStatus(_zones[zoneId]!));

  Future<Result<CommandResult>> _unknownZone() => _refuse(
        const AppException(AppErrorType.notFound, 'المنطقة غير موجودة.', code: 'zone_not_found', statusCode: 404),
      );

  @override
  Future<Result<Overview>> getOverview() async {
    if (latency > Duration.zero) await Future<void>.delayed(latency);
    _batching = true;
    try {
      final reading = (await getLatestReading()).valueOrNull;
      final weather = (await getWeather()).valueOrNull;
      final alerts = (await getAlerts()).valueOrNull ?? const <Alert>[];
      final summary = (await getSummary(StatsRange.weekly)).valueOrNull;
      final zones = [
        for (final zone in _zones.values)
          ZoneOverview(
            zone: zone,
            status: _zoneStatus(zone),
            reading: zone.id == 1 ? reading : null,
            summary: summary!.zones.firstWhere((s) => s.zoneId == zone.id),
          ),
      ];
      return Result.success(Overview(
        status: zones.isEmpty ? null : zones.first.status,
        reading: zones.isEmpty ? null : reading,
        weather: zones.isEmpty ? null : weather,
        alerts: alerts,
        zones: zones,
      ));
    } finally {
      _batching = false;
    }
  }

  @override
  Future<Result<CommandResult>> setAutoMode(bool auto, {int? zoneId}) {
    if (zoneId != null && !_zones.containsKey(zoneId)) return _unknownZone();
    if (zoneId != null && zoneId != 1) {
      _zones[zoneId] = _zones[zoneId]!.copyWith(autoMode: auto);
      return _respond(() => _zoneCommand(auto ? 'تم تفعيل الري التلقائي.' : 'تم إيقاف الري التلقائي.', zoneId));
    }
    _advance();
    final now = _clock();
    if (_auto != auto) {
      for (final rt in _pumps.values) {
        if (rt.running) _stopRuntime(rt, now, 'mode_change');
      }
    }
    _auto = auto;
    if (_zones.containsKey(1)) _zones[1] = _zones[1]!.copyWith(autoMode: auto);
    if (auto) {
      _setAi('auto_on', 'تم تفعيل الري التلقائي بالذكاء الاصطناعي.', now);
      _runAi(now);
    } else {
      _setAi('auto_off', 'الري التلقائي متوقف. التحكم اليدوي متاح.', now);
    }
    return _respond(() => _command(auto ? 'تم تفعيل الري التلقائي.' : 'تم إيقاف الري التلقائي، التحكم اليدوي متاح الآن.'));
  }

  @override
  Future<Result<CommandResult>> setPump(PumpType pump, bool on, {int? zoneId, int? pumpId}) {
    if (zoneId != null && !_zones.containsKey(zoneId)) return _unknownZone();
    if (zoneId != null && zoneId != 1) {
      return _refuse(const AppException(AppErrorType.notFound, 'لا توجد مضخة في هذه المجموعة.',
          code: 'pump_not_found', statusCode: 404));
    }
    _advance();
    final now = _clock();
    final rt = _pumps[pump]!;
    if (!on) {
      final wasRunning = rt.running;
      if (wasRunning) _stopRuntime(rt, now, 'manual_stop');
      return _respond(() => _command(wasRunning ? 'تم إيقاف ${pump.labelAr}.' : '${pump.labelAr} متوقفة بالفعل.'));
    }
    if (_auto) {
      return _refuse(const AppException(
        AppErrorType.refused,
        'الري التلقائي مفعّل. أوقف الوضع التلقائي أولاً لاستخدام التحكم اليدوي.',
        code: 'auto_mode_active',
        statusCode: 409,
      ));
    }
    final refusal = _checkStart(pump, now);
    if (refusal != null) return _refuse(refusal);
    final already = rt.running;
    _start(pump, now);
    return _respond(() => _command(already ? '${pump.labelAr} تعمل بالفعل.' : 'تم تشغيل ${pump.labelAr}.'));
  }

  @override
  Future<Result<CommandResult>> stopAllPumps({int? zoneId}) {
    if (zoneId != null && !_zones.containsKey(zoneId)) return _unknownZone();
    if (zoneId != null && zoneId != 1) {
      return _respond(() => _zoneCommand('تم إيقاف مضخات المجموعة فوراً (إيقاف طوارئ).', zoneId));
    }
    _accountPumps(_clock());
    final now = _clock();
    for (final rt in _pumps.values) {
      if (rt.running) _stopRuntime(rt, now, 'emergency_stop');
    }
    final message = zoneId == null
        ? 'تم إيقاف جميع المضخات فوراً (إيقاف طوارئ).'
        : 'تم إيقاف مضخات المجموعة فوراً (إيقاف طوارئ).';
    return _respond(() => _command(message));
  }

  @override
  Future<Result<List<Plant>>> getPlants() =>
      _respond(() => _plants.map((p) => p.copyWith(active: p.id == _activePlantId)).toList());

  @override
  Future<Result<CommandResult>> setActivePlant(String plantId) {
    if (!_plants.any((p) => p.id == plantId)) {
      return _refuse(const AppException(AppErrorType.notFound, 'النبات المطلوب غير موجود.',
          code: 'plant_not_found', statusCode: 404));
    }
    _activePlantId = plantId;
    return _respond(() => _command('تم تعيين ${_plant.nameAr} كنبات نشط.'));
  }

  @override
  Future<Result<WeeklyStats>> getStats(StatsRange range) => _respond(() => _stats(range));

  WeeklyStats _stats(StatsRange range) {
    final now = _clock();
    final today = _dateOnly(now);
    final fraction = (now.hour * 3600 + now.minute * 60 + now.second) / 86400;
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
    var totalWater = 0.0, totalFert = 0.0, totalBaseline = 0.0, saved = 0.0;
    var mSum = 0.0, nSum = 0.0, pSum = 0.0, kSum = 0.0;
    var samples = 0;
    for (final (start, end) in buckets) {
      var water = 0.0, fert = 0.0, baseline = 0.0;
      for (var d = start; !d.isAfter(end); d = DateTime(d.year, d.month, d.day + 1)) {
        final dayBaseline = d == today ? _baselineDailyLiters * fraction : _baselineDailyLiters;
        baseline += dayBaseline;
        final stats = _days[d];
        if (stats != null) {
          water += stats.water;
          fert += stats.fertilizer;
          saved += max(0, dayBaseline - stats.water);
          mSum += stats.moistureSum;
          nSum += stats.nSum;
          pSum += stats.pSum;
          kSum += stats.kSum;
          samples += stats.samples;
        } else {
          saved += dayBaseline;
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
      totalWater += water;
      totalFert += fert;
      totalBaseline += baseline;
    }
    final plant = _plant;
    SoilSummary soil;
    if (samples == 0) {
      soil = const SoilSummary(labelAr: 'لا توجد بيانات كافية');
    } else {
      final m = mSum / samples, n = nSum / samples, p = pSum / samples, k = kSum / samples;
      final nutrient = (min(1.0, n / plant.nitrogen) + min(1.0, p / plant.phosphorus) + min(1.0, k / plant.potassium)) / 3;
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
    return WeeklyStats(
      range: range,
      points: points,
      totalWaterLiters: double.parse(totalWater.toStringAsFixed(1)),
      baselineLiters: double.parse(totalBaseline.toStringAsFixed(1)),
      waterSavedLiters: double.parse(saved.toStringAsFixed(1)),
      fertilizer: FertilizerSummary(
        liters: double.parse(totalFert.toStringAsFixed(2)),
        nitrogenGrams: double.parse((totalFert * _npkGramsPerLiter[0]).toStringAsFixed(1)),
        phosphorusGrams: double.parse((totalFert * _npkGramsPerLiter[1]).toStringAsFixed(1)),
        potassiumGrams: double.parse((totalFert * _npkGramsPerLiter[2]).toStringAsFixed(1)),
      ),
      soil: soil,
      activePlantId: _activePlantId,
      generatedAt: now,
    );
  }

  @override
  Future<Result<WeatherInfo>> getWeather() => _respond(() {
        final base = _mockWeatherData();
        final String text;
        if (!_weatherSync) {
          text = 'مزامنة الطقس متوقفة، قرارات الري لا تعتمد على الطقس حالياً.';
        } else if (!_auto) {
          text = 'الري التلقائي متوقف.';
        } else {
          text = _aiText;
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
      });

  @override
  Future<Result<CommandResult>> setWeatherSync(bool enabled) {
    _weatherSync = enabled;
    return _respond(() => _command(enabled ? 'تم تفعيل مزامنة الطقس.' : 'تم إيقاف مزامنة الطقس.'));
  }

  @override
  Future<Result<List<Alert>>> getAlerts() => _respond(() {
        final sorted = [..._alerts]..sort((a, b) {
            if (a.active != b.active) return a.active ? -1 : 1;
            return b.updatedAt.compareTo(a.updatedAt);
          });
        return sorted;
      });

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
      createdAt: a.createdAt,
      updatedAt: now,
      active: false,
      acknowledged: true,
      resolvedAt: now,
    );
    if (a.type == AlertType.lowBattery) _battery = 95;
    return _respond(() => _command('تم إغلاق التنبيه.'));
  }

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
    var hash = 0;
    for (var i = 0; i < bytes.length; i += max(1, bytes.length ~/ 4096)) {
      hash = (hash * 31 + bytes[i]) & 0x7fffffff;
    }
    const catalog = [
      ('healthy', 'ورقة سليمة', 'none', true, ['لا توجد علامات مرض. استمر على جدول الري والتسميد الحالي.']),
      ('powdery_mildew', 'البياض الدقيقي', 'medium', false, [
        'أزل الأوراق المصابة وتخلص منها بعيداً عن الحديقة.',
        'حسّن التهوية بين النباتات وتجنب رش الماء على الأوراق.',
      ]),
      ('black_spot', 'التبقع الأسود', 'high', false, [
        'اقطع الأفرع المصابة بأدوات معقمة.',
        'رش مبيداً فطرياً نحاسياً كل 7–10 أيام.',
      ]),
      ('chlorosis', 'اصفرار (نقص عناصر)', 'low', false, [
        'افحص قيم النيتروجين والحديد في التربة.',
        'طبّق جرعة سماد متوازنة عبر نظام التسميد.',
      ]),
    ];
    final pick = catalog[hash % 10 < 4 ? 0 : 1 + hash % (catalog.length - 1)];
    return Result.success(ScanResult(
      diagnosisId: hash.toRadixString(16).padLeft(12, '0'),
      label: pick.$1,
      labelAr: pick.$2,
      confidence: 0.72 + (hash % 25) / 100,
      severity: pick.$3,
      healthy: pick.$4,
      recommendations: pick.$5,
      plantId: plantId,
      model: 'in-app-mock',
      isMock: true,
      analyzedAt: _clock(),
    ));
  }

  @override
  Future<Result<CommandResult>> syncSystem() => _respond(() => _command('تمت مزامنة النظام بنجاح.'));

  @override
  Future<Result<CommandResult>> rebootHardware() {
    final now = _clock();
    _accountPumps(now);
    for (final rt in _pumps.values) {
      if (rt.running) _stopRuntime(rt, now, 'reboot');
    }
    _rebootUntil = now.add(const Duration(seconds: 8));
    return _respond(() => _command('تم إرسال أمر إعادة التشغيل. سيعود الجهاز خلال ثوانٍ.'));
  }

  // ---- zones (in-memory; the first zone mirrors the simulated device)

  @override
  Future<Result<List<Zone>>> getZones() => _respond(() => _zones.values.toList());

  @override
  Future<Result<ZonesSummary>> getSummary(StatsRange range) => _respond(() {
        final main = _stats(range);
        final items = [
          for (final z in _zones.values)
            ZoneSummary(
              zoneId: z.id,
              name: z.name,
              plantId: z.id == 1 ? _activePlantId : z.plantId,
              waterLiters: z.id == 1 ? main.totalWaterLiters : 0,
              fertilizerLiters: z.id == 1 ? main.fertilizer.liters : 0,
              waterSavedLiters: z.id == 1 ? main.waterSavedLiters : 0,
              volumesEstimated: true,
            ),
        ];
        return ZonesSummary(
          zones: items,
          totalWaterSavedLiters: items.fold(0.0, (sum, z) => sum + z.waterSavedLiters),
          estimatedNote: null,
        );
      });

  @override
  Future<Result<List<HardwareItem>>> getHardware() => _respond(() => const []);

  @override
  Future<Result<Zone>> createZone({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
  }) {
    if (_zones.values.any((z) => z.name == name)) {
      return _refuse(const AppException(AppErrorType.refused, 'اسم المنطقة مستخدم بالفعل.',
          code: 'zone_name_taken', statusCode: 409));
    }
    final zone = Zone(
      id: ++_zoneSeq,
      name: name,
      plantId: null,
      sensorCount: sensorIds.length,
      pumpCount: pumpIds.length,
      areaM2: areaM2,
      irrigationType: irrigationType,
      autoMode: false,
    );
    _zones[zone.id] = zone;
    return _respond(() => zone);
  }

  @override
  Future<Result<String>> deleteZone(int zoneId) {
    if (!_zones.containsKey(zoneId)) {
      return _refuse(const AppException(AppErrorType.notFound, 'المنطقة غير موجودة.',
          code: 'zone_not_found', statusCode: 404));
    }
    if (zoneId == 1) {
      final now = _clock();
      _accountPumps(now);
      for (final rt in _pumps.values) {
        if (rt.running) _stopRuntime(rt, now, 'zone_deleted');
      }
    }
    _zones.remove(zoneId);
    return _respond(() => 'تم حذف المجموعة وإيقاف مضخاتها.');
  }

  @override
  Future<Result<Zone>> addPlantToZone(int zoneId, NewPlant plant, {required double areaM2}) {
    final zone = _zones[zoneId];
    if (zone == null) {
      return _refuse(const AppException(AppErrorType.notFound, 'المنطقة غير موجودة.',
          code: 'zone_not_found', statusCode: 404));
    }
    final updated = Zone(
      id: zone.id,
      name: zone.name,
      plantId: 'p_${zoneId}_${plant.nameAr.hashCode.abs()}',
      sensorCount: zone.sensorCount,
      pumpCount: zone.pumpCount,
      areaM2: areaM2,
      irrigationType: zone.irrigationType,
      autoMode: zone.autoMode,
    );
    _zones[zoneId] = updated;
    return _respond(() => updated);
  }

  @override
  void dispose() {}
}
