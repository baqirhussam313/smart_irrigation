import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/http_client.dart';
import '../core/json.dart';
import '../core/result.dart';
import '../models/alert.dart';
import '../models/irrigation_status.dart';
import '../models/overview.dart';
import '../models/plant.dart';
import '../models/scan_result.dart';
import '../models/sensor_reading.dart';
import '../models/weather_info.dart';
import '../models/weekly_stats.dart';
import '../models/zone.dart';

/// Contract shared by the real backend client and the in-app mock.
abstract interface class IrrigationApi {
  bool get isMock;

  Future<Result<bool>> checkHealth();
  Future<Result<IrrigationStatus>> getStatus();
  Future<Result<SensorReading>> getLatestReading();
  Future<Result<CommandResult>> setAutoMode(bool auto, {int? zoneId});
  Future<Result<CommandResult>> setPump(PumpType pump, bool on, {int? zoneId, int? pumpId});
  /// Emergency stop. With [zoneId] only that zone's pumps stop; without it every pump stops.
  Future<Result<CommandResult>> stopAllPumps({int? zoneId});

  /// The home page in one request: main status, reading, weather, alerts and every zone.
  Future<Result<Overview>> getOverview();
  Future<Result<List<Plant>>> getPlants();
  Future<Result<CommandResult>> setActivePlant(String plantId);
  Future<Result<WeeklyStats>> getStats(StatsRange range);
  Future<Result<WeatherInfo>> getWeather();
  Future<Result<CommandResult>> setWeatherSync(bool enabled);
  Future<Result<List<Alert>>> getAlerts();
  Future<Result<CommandResult>> acknowledgeAlert(String alertId);
  Future<Result<ScanResult>> scanLeaf(
    Uint8List bytes, {
    required String filename,
    required String contentType,
    String? plantId,
  });
  Future<Result<CommandResult>> syncSystem();
  Future<Result<CommandResult>> rebootHardware();

  Future<Result<List<Zone>>> getZones();
  Future<Result<ZonesSummary>> getSummary(StatsRange range);
  Future<Result<List<HardwareItem>>> getHardware();
  Future<Result<Zone>> createZone({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
  });

  /// Deletes the zone. The backend stops the zone's pumps first.
  Future<Result<String>> deleteZone(int zoneId);

  /// Creates the plant, then puts it into the zone together with the area (m²).
  Future<Result<Zone>> addPlantToZone(int zoneId, NewPlant plant, {required double areaM2});

  void dispose();
}

/// Real backend client (FastAPI). All calls go through [ApiHttpClient].
class ApiService implements IrrigationApi {
  ApiService(this._http);

  final ApiHttpClient _http;

  @override
  bool get isMock => false;

  Result<T> _parse<T>(Result<dynamic> raw, T Function(Map<String, dynamic>) parse) {
    return switch (raw) {
      Failure(:final error) => Result.failure(error),
      Success(:final value) => _safe(() => parse(asMap(value))),
    };
  }

  Result<List<T>> _parseList<T>(Result<dynamic> raw, T Function(Map<String, dynamic>) parse) {
    return switch (raw) {
      Failure(:final error) => Result.failure(error),
      Success(:final value) => _safe(() => asList(value).map((e) => parse(asMap(e))).toList()),
    };
  }

  Result<T> _safe<T>(T Function() build) {
    try {
      return Result.success(build());
    } on TypeError {
      return Result.failure(AppException.invalidResponse());
    } on FormatException {
      return Result.failure(AppException.invalidResponse());
    }
  }

  @override
  Future<Result<bool>> checkHealth() async {
    final raw = await _http.get('/health', auth: false);
    return _parse(raw, (json) => json['status'] == 'ok');
  }

  @override
  Future<Result<IrrigationStatus>> getStatus() async =>
      _parse(await _http.get('/api/status'), IrrigationStatus.fromJson);

  @override
  Future<Result<SensorReading>> getLatestReading() async =>
      _parse(await _http.get('/api/sensors/latest'), SensorReading.fromJson);

  @override
  Future<Result<Overview>> getOverview() async =>
      _parse(await _http.get('/api/overview', query: {'range': StatsRange.weekly.apiName}), Overview.fromJson);

  @override
  Future<Result<CommandResult>> setAutoMode(bool auto, {int? zoneId}) async => _parse(
        await _http.post('/api/mode', body: {'auto': auto, 'zone_id': ?zoneId}),
        CommandResult.fromJson,
      );

  @override
  Future<Result<CommandResult>> setPump(PumpType pump, bool on, {int? zoneId, int? pumpId}) async => _parse(
        await _http.post('/api/pump', body: {
          'pump': pump.apiName,
          'on': on,
          'zone_id': ?zoneId,
          'pump_id': ?pumpId,
        }),
        CommandResult.fromJson,
      );

  @override
  Future<Result<CommandResult>> stopAllPumps({int? zoneId}) async => _parse(
        await _http.post('/api/pump/stop-all', body: zoneId == null ? null : {'zone_id': zoneId}),
        CommandResult.fromJson,
      );

  /// The backend starts with no plants and offers three templates. The app lists
  /// the user's plants first, then the templates that have not been used yet, so
  /// every one of them can be set as the active plant (the backend creates the
  /// plant from the template on selection).
  @override
  Future<Result<List<Plant>>> getPlants() async {
    final own = _parseList(await _http.get('/api/plants'), Plant.fromJson);
    final plants = own.valueOrNull;
    if (plants == null) return own;
    final templates = _parseList(await _http.get('/api/plants/templates'), Plant.fromJson);
    final used = {for (final p in plants) p.id};
    final unused = templates.valueOrNull?.where((t) => !used.contains(t.id)) ?? const <Plant>[];
    return Result.success([...plants, ...unused]);
  }

  @override
  Future<Result<CommandResult>> setActivePlant(String plantId) async => _parse(
        await _http.post('/api/plants/active', body: {'plant_id': plantId}),
        CommandResult.fromJson,
      );

  @override
  Future<Result<WeeklyStats>> getStats(StatsRange range) async => _parse(
        await _http.get('/api/stats', query: {'range': range.apiName}),
        WeeklyStats.fromJson,
      );

  @override
  Future<Result<WeatherInfo>> getWeather() async =>
      _parse(await _http.get('/api/weather'), WeatherInfo.fromJson);

  @override
  Future<Result<CommandResult>> setWeatherSync(bool enabled) async => _parse(
        await _http.post('/api/settings/weather', body: {'enabled': enabled}),
        CommandResult.fromJson,
      );

  @override
  Future<Result<List<Alert>>> getAlerts() async =>
      _parseList(await _http.get('/api/alerts'), Alert.fromJson);

  @override
  Future<Result<CommandResult>> acknowledgeAlert(String alertId) async {
    if (!RegExp(r'^[a-f0-9]{12}$').hasMatch(alertId)) {
      return Result.failure(
        const AppException(AppErrorType.validation, 'معرّف التنبيه غير صالح.'),
      );
    }
    return _parse(await _http.post('/api/alerts/$alertId/ack'), CommandResult.fromJson);
  }

  @override
  Future<Result<ScanResult>> scanLeaf(
    Uint8List bytes, {
    required String filename,
    required String contentType,
    String? plantId,
  }) async {
    final raw = await _http.postMultipart(
      '/api/scan',
      field: 'image',
      bytes: bytes,
      filename: filename,
      contentType: contentType,
      fields: {'plant_id': ?plantId},
    );
    return _parse(raw, ScanResult.fromJson);
  }

  @override
  Future<Result<CommandResult>> syncSystem() async => _parse(
        await _http.post('/api/system/sync', body: {'confirm': true}),
        CommandResult.fromJson,
      );

  @override
  Future<Result<CommandResult>> rebootHardware() async => _parse(
        await _http.post('/api/system/reboot', body: {'confirm': true}),
        CommandResult.fromJson,
      );

  @override
  Future<Result<List<Zone>>> getZones() async => _parseList(await _http.get('/api/zones'), Zone.fromJson);

  @override
  Future<Result<ZonesSummary>> getSummary(StatsRange range) async =>
      _parse(await _http.get('/api/summary', query: {'range': range.apiName}), ZonesSummary.fromJson);

  @override
  Future<Result<List<HardwareItem>>> getHardware() async {
    final sensors = _parseList(await _http.get('/api/sensors'), HardwareItem.sensor);
    final pumps = _parseList(await _http.get('/api/pumps'), HardwareItem.pump);
    if (sensors case Failure(:final error)) return Result.failure(error);
    if (pumps case Failure(:final error)) return Result.failure(error);
    return Result.success([...sensors.valueOrNull!, ...pumps.valueOrNull!]);
  }

  @override
  Future<Result<Zone>> createZone({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
  }) async =>
      _parse(
        await _http.post('/api/zones', body: {
          'name': name,
          'area_m2': areaM2,
          'irrigation_type': irrigationType.apiName,
          'sensor_ids': sensorIds,
          'pump_ids': pumpIds,
        }),
        Zone.fromJson,
      );

  @override
  Future<Result<String>> deleteZone(int zoneId) async {
    final raw = await _http.delete('/api/zones/$zoneId');
    return _parse(raw, (json) => asString(json['message_ar'], 'تم الحذف.'));
  }

  @override
  Future<Result<Zone>> addPlantToZone(int zoneId, NewPlant plant, {required double areaM2}) async {
    final created = await _http.post('/api/plants', body: plant.toJson());
    if (created case Failure(:final error)) return Result.failure(error);
    final plantId = asString(asMap(created.valueOrNull)['id']);
    if (plantId.isEmpty) return Result.failure(AppException.invalidResponse());
    return _parse(
      await _http.patch('/api/zones/$zoneId', body: {'plant_id': plantId, 'area_m2': areaM2}),
      Zone.fromJson,
    );
  }

  @override
  void dispose() => _http.close();
}
