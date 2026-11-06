import 'package:flutter/foundation.dart';

import '../app/env_config.dart';
import '../core/app_exception.dart';
import '../core/http_client.dart';
import '../core/json.dart';
import '../core/geo.dart';
import '../core/result.dart';
import '../models/ai_advice.dart';
import '../models/alert.dart';
import '../models/boundary.dart';
import '../models/device.dart';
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
  /// The user's plants plus the built-in templates that no zone has used yet.
  Future<Result<List<Plant>>> getPlants();
  Future<Result<Plant>> createPlant(NewPlant plant);

  /// Totals cover the last 7 days. Without [zoneId] the main (first) zone is used.
  Future<Result<WeeklyStats>> getStats(StatsRange range, {int? zoneId});
  Future<Result<WeatherInfo>> getWeather();
  Future<Result<CommandResult>> setWeatherSync(bool enabled);

  // Irrigation elements drawn on the real map. Advisory estimates only: nothing here reaches a pump or a decision.
  Future<Result<List<IrrigationPlan>>> getIrrigationPlans();
  Future<Result<IrrigationPlan>> getIrrigationPlan(int zoneId);

  /// A moisture estimate between the zone's sensors, computed on request and never stored. Display only.
  Future<Result<MoistureHeatmap>> getMoistureHeatmap(int zoneId);
  Future<Result<IrrigationElement>> createElement(int zoneId, ElementDraft draft);

  /// Only the fields set in [changes] are sent.
  Future<Result<IrrigationElement>> updateElement(int elementId, ElementDraft changes);
  Future<Result<bool>> deleteElement(int elementId);

  /// The global location used for weather and irrigation timing (Baghdad until the user sets one).
  Future<Result<AppLocation>> getLocation();
  Future<Result<AppLocation>> setLocation({required double latitude, required double longitude, String? name});

  /// When to irrigate this zone, and why. The overview carries the same advice for every zone.
  Future<Result<IrrigationAdvice>> getIrrigationAdvice(int zoneId);
  Future<Result<List<Alert>>> getAlerts();
  Future<Result<CommandResult>> acknowledgeAlert(String alertId);
  /// The operations log (pump and mode commands, decisions, alerts), newest first, filtered. Read only.
  Future<Result<List<OperationEvent>>> getOperations(OperationFilter filter);
  /// The 2D field map: every zone's rectangle with its sensors, pumps, alerts and emergency-stop state.
  Future<Result<FieldMap>> getFieldMap();

  /// Saves what the map edit mode changed, all together or not at all (`409 layout_overlap` and nothing changes).
  Future<Result<bool>> saveMapLayout(MapLayoutEdit edit);

  /// Real positions of sensors and pumps, each inside its own zone's boundary. Display only.
  Future<Result<bool>> saveGeoLayout(GeoLayoutEdit edit);

  Future<Result<ScanResult>> scanLeaf(
    Uint8List bytes, {
    required String filename,
    required String contentType,
    String? plantId,
  });
  Future<Result<CommandResult>> syncSystem();
  Future<Result<CommandResult>> rebootHardware();

  // ---- AI advisor: text and pending suggestions only. It never controls a pump.
  // Every call fails with code `advisor_disabled` (message [aiDisabledAr]) when the backend has no Gemini key.

  /// Suggested values for the add-plant form. Nothing is stored on the server.
  Future<Result<PlantAdvice>> suggestPlant({required String nameAr, String nameEn = ''});
  Future<Result<PlantAdvice>> generatePlantAdvice(String plantId);

  /// The latest advice of a plant, or null when none was generated yet.
  Future<Result<PlantAdvice?>> getPlantAdvice(String plantId);
  Future<Result<AdviceDecision>> approvePlantAdvice(String plantId, String adviceId);
  Future<Result<AdviceDecision>> rejectPlantAdvice(String plantId, String adviceId);
  Future<Result<AiExplanation>> getZoneExplanation(int zoneId);
  Future<Result<AiReportSummary>> getReportSummary(StatsRange range);

  Future<Result<List<Zone>>> getZones();
  Future<Result<ZonesSummary>> getSummary(StatsRange range);
  Future<Result<Zone>> createZone({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    String? plantId,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
    ZoneLocation? location,
    bool notificationsEnabled = true,
  });

  /// Edits a zone. [sensorIds] and [pumpIds] replace the zone's hardware; null leaves it as it is.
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
  });

  /// Deletes the zone. The backend stops the zone's pumps first.
  Future<Result<String>> deleteZone(int zoneId);

  // Land boundary on a real map. Display and estimates only: nothing here reaches a pump.
  /// Validates the polygon and returns the area, centre and the water-need figures to confirm. Writes nothing.
  Future<Result<BoundaryPreview>> previewBoundary(List<GeoPoint> points, {int? zoneId});

  /// Saves the boundary. [acceptedAreaM2] is the area the user saw and confirmed; the server refuses a different one.
  Future<Result<Zone>> saveBoundary(
    int zoneId, {
    required List<GeoPoint> points,
    required LandType landType,
    required double acceptedAreaM2,
    bool useCenterAsSystemLocation = false,
  });

  Future<Result<Zone>> clearBoundary(int zoneId);

  /// One place lookup per button press (never as-you-type). Fails with a clear message when offline or switched off.
  Future<Result<List<PlaceResult>>> searchPlaces(String query);

  // ---- devices, sensors and pumps (user API key only)

  Future<Result<List<DeviceInfo>>> getDevices();
  Future<Result<List<SensorInfo>>> getSensors();
  Future<Result<List<PumpInfo>>> getPumps();

  /// Adds a device that waits for its hardware and returns the single-use pairing code (shown once).
  Future<Result<PairingCode>> createPairing(String name);

  /// A new code for a device that has not paired yet; the old code stops working.
  Future<Result<PairingCode>> renewPairing(String deviceId);
  Future<Result<DeviceInfo>> renameDevice(String deviceId, String name);

  /// Deletes the device with its sensors and pumps. Running pumps are stopped first.
  Future<Result<String>> deleteDevice(String deviceId);
  Future<Result<SensorInfo>> createSensor({required String deviceId, required String name, required SensorKind kind});
  Future<Result<SensorInfo>> updateSensor(int sensorId, {String? name, SensorKind? kind});
  Future<Result<void>> deleteSensor(int sensorId);
  Future<Result<PumpInfo>> createPump({
    required String deviceId,
    required String name,
    required PumpType kind,
    required double flowLpm,
  });
  Future<Result<PumpInfo>> updatePump(int pumpId, {String? name, double? flowLpm});

  /// Deletes the pump. The backend stops it first.
  Future<Result<void>> deletePump(int pumpId);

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
  /// every one of them can be picked for a zone (the backend creates the plant
  /// from the template on first use).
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
  Future<Result<Plant>> createPlant(NewPlant plant) async =>
      _parse(await _http.post('/api/plants', body: plant.toJson()), Plant.fromJson);

  @override
  Future<Result<WeeklyStats>> getStats(StatsRange range, {int? zoneId}) async => _parse(
        await _http.get('/api/stats', query: {'range': range.apiName, if (zoneId != null) 'zone_id': '$zoneId'}),
        WeeklyStats.fromJson,
      );

  @override
  Future<Result<WeatherInfo>> getWeather() async =>
      _parse(await _http.get('/api/weather'), WeatherInfo.fromJson);

  @override
  Future<Result<List<IrrigationPlan>>> getIrrigationPlans() async =>
      _parseList(await _http.get('/api/irrigation-plans'), IrrigationPlan.fromJson);

  @override
  Future<Result<IrrigationPlan>> getIrrigationPlan(int zoneId) async =>
      _parse(await _http.get('/api/zones/$zoneId/irrigation-plan'), IrrigationPlan.fromJson);

  @override
  Future<Result<MoistureHeatmap>> getMoistureHeatmap(int zoneId) async =>
      _parse(await _http.get('/api/zones/$zoneId/moisture-heatmap'), MoistureHeatmap.fromJson);

  @override
  Future<Result<IrrigationElement>> createElement(int zoneId, ElementDraft draft) async =>
      _parse(await _http.post('/api/zones/$zoneId/irrigation-elements', body: draft.toJson()), IrrigationElement.fromJson);

  @override
  Future<Result<IrrigationElement>> updateElement(int elementId, ElementDraft changes) async => _parse(
        await _http.patch('/api/irrigation-elements/$elementId', body: changes.toJson(includeKind: false)),
        IrrigationElement.fromJson,
      );

  @override
  Future<Result<bool>> deleteElement(int elementId) async =>
      _parse(await _http.delete('/api/irrigation-elements/$elementId'), (_) => true);

  @override
  Future<Result<CommandResult>> setWeatherSync(bool enabled) async => _parse(
        await _http.post('/api/settings/weather', body: {'enabled': enabled}),
        CommandResult.fromJson,
      );

  @override
  Future<Result<AppLocation>> getLocation() async => _parse(await _http.get('/api/settings/location'), AppLocation.fromJson);

  @override
  Future<Result<AppLocation>> setLocation({required double latitude, required double longitude, String? name}) async =>
      _parse(
        await _http.put('/api/settings/location', body: {'latitude': latitude, 'longitude': longitude, 'name': ?name}),
        AppLocation.fromJson,
      );

  @override
  Future<Result<IrrigationAdvice>> getIrrigationAdvice(int zoneId) async => _parse(
        await _http.get('/api/zones/$zoneId/irrigation-advice'),
        (json) => IrrigationAdvice.fromJson(json, zoneId: zoneId),
      );

  @override
  Future<Result<PlantAdvice>> suggestPlant({required String nameAr, String nameEn = ''}) async => _parse(
        await _http.post('/api/plants/suggest',
            body: {'name_ar': nameAr, 'name_en': nameEn}, timeout: EnvConfig.aiRequestTimeout),
        PlantAdvice.fromJson,
      );

  @override
  Future<Result<PlantAdvice>> generatePlantAdvice(String plantId) async =>
      _parse(await _http.post('/api/plants/$plantId/advice/generate', timeout: EnvConfig.aiRequestTimeout), PlantAdvice.fromJson);

  @override
  Future<Result<PlantAdvice?>> getPlantAdvice(String plantId) async {
    final raw = await _http.get('/api/plants/$plantId/advice');
    return switch (raw) {
      // 404 means "nothing generated yet" (or a plant no zone uses): not an error for the screen.
      Failure(:final error) when error.type == AppErrorType.notFound => const Result.success(null),
      Failure(:final error) => Result.failure(error),
      Success(:final value) => _safe<PlantAdvice?>(() => PlantAdvice.fromJson(asMap(value))),
    };
  }

  @override
  Future<Result<AdviceDecision>> approvePlantAdvice(String plantId, String adviceId) async =>
      _parse(await _http.post('/api/plants/$plantId/advice/$adviceId/approve'), AdviceDecision.fromJson);

  @override
  Future<Result<AdviceDecision>> rejectPlantAdvice(String plantId, String adviceId) async =>
      _parse(await _http.post('/api/plants/$plantId/advice/$adviceId/reject'), AdviceDecision.fromJson);

  @override
  Future<Result<AiExplanation>> getZoneExplanation(int zoneId) async =>
      _parse(await _http.get('/api/zones/$zoneId/ai-explanation', timeout: EnvConfig.aiRequestTimeout), AiExplanation.fromJson);

  @override
  Future<Result<AiReportSummary>> getReportSummary(StatsRange range) async =>
      _parse(await _http.get('/api/summary/ai-text', query: {'range': range.apiName}, timeout: EnvConfig.aiRequestTimeout),
          AiReportSummary.fromJson);

  @override
  Future<Result<List<Alert>>> getAlerts() async =>
      _parseList(await _http.get('/api/alerts'), Alert.fromJson);

  @override
  Future<Result<List<OperationEvent>>> getOperations(OperationFilter filter) async => _parse(
        await _http.get('/api/operations', query: filter.toQuery()),
        (json) => [for (final e in asList(json['events'])) OperationEvent.fromJson(asMap(e))],
      );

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
  Future<Result<FieldMap>> getFieldMap() async => _parse(await _http.get('/api/map'), FieldMap.fromJson);

  @override
  Future<Result<bool>> saveGeoLayout(GeoLayoutEdit edit) async {
    final raw = await _http.put('/api/map/geo-layout', body: edit.toJson());
    return _parse(raw, (_) => true);
  }

  @override
  Future<Result<bool>> saveMapLayout(MapLayoutEdit edit) async {
    final raw = await _http.put('/api/map/layout', body: edit.toJson());
    return switch (raw) {
      Failure(:final error) => Result.failure(error),
      Success() => const Result.success(true),
    };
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
      timeout: EnvConfig.aiRequestTimeout,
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
  Future<Result<Zone>> createZone({
    required String name,
    required double areaM2,
    required IrrigationType irrigationType,
    String? plantId,
    List<int> sensorIds = const [],
    List<int> pumpIds = const [],
    ZoneLocation? location,
    bool notificationsEnabled = true,
  }) async =>
      _parse(
        await _http.post('/api/zones', body: {
          'name': name,
          'area_m2': areaM2,
          'irrigation_type': irrigationType.apiName,
          'plant_id': ?plantId,
          'sensor_ids': sensorIds,
          'pump_ids': pumpIds,
          if (location != null) ...{
            'latitude': location.latitude,
            'longitude': location.longitude,
            'location_name': ?location.name,
          },
          if (!notificationsEnabled) 'notifications_enabled': false,
        }),
        Zone.fromJson,
      );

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
  }) async =>
      _parse(
        await _http.patch('/api/zones/$zoneId', body: {
          'name': ?name,
          'area_m2': ?areaM2,
          'irrigation_type': ?irrigationType?.apiName,
          'plant_id': ?plantId,
          'sensor_ids': ?sensorIds,
          'pump_ids': ?pumpIds,
          if (location != null) ...{
            'latitude': location.latitude,
            'longitude': location.longitude,
            'location_name': ?location.name,
          } else if (clearLocation) ...{
            'latitude': null,
            'longitude': null,
          },
          'notifications_enabled': ?notificationsEnabled,
        }),
        Zone.fromJson,
      );

  @override
  Future<Result<BoundaryPreview>> previewBoundary(List<GeoPoint> points, {int? zoneId}) async => _parse(
        await _http.post('/api/boundary/preview', body: {'points': _pointsJson(points), 'zone_id': ?zoneId}),
        BoundaryPreview.fromJson,
      );

  @override
  Future<Result<Zone>> saveBoundary(
    int zoneId, {
    required List<GeoPoint> points,
    required LandType landType,
    required double acceptedAreaM2,
    bool useCenterAsSystemLocation = false,
  }) async =>
      _parse(
        await _http.put('/api/zones/$zoneId/boundary', body: {
          'points': _pointsJson(points),
          'land_type': landType.apiName,
          'accepted_area_m2': acceptedAreaM2,
          'use_center_as_system_location': useCenterAsSystemLocation,
        }),
        Zone.fromJson,
      );

  @override
  Future<Result<Zone>> clearBoundary(int zoneId) async =>
      _parse(await _http.delete('/api/zones/$zoneId/boundary'), Zone.fromJson);

  @override
  Future<Result<List<PlaceResult>>> searchPlaces(String query) async => _parse(
        await _http.post('/api/geo/search', body: {'query': query}),
        (json) => [for (final r in asList(json['results'])) PlaceResult.fromJson(asMap(r))],
      );

  static List<Map<String, double>> _pointsJson(List<GeoPoint> points) =>
      [for (final p in points) {'latitude': p.latitude, 'longitude': p.longitude}];

  @override
  Future<Result<String>> deleteZone(int zoneId) async {
    final raw = await _http.delete('/api/zones/$zoneId');
    return _parse(raw, (json) => asString(json['message_ar'], 'تم الحذف.'));
  }

  @override
  Future<Result<List<DeviceInfo>>> getDevices() async =>
      _parseList(await _http.get('/api/devices'), DeviceInfo.fromJson);

  @override
  Future<Result<List<SensorInfo>>> getSensors() async =>
      _parseList(await _http.get('/api/sensors'), SensorInfo.fromJson);

  @override
  Future<Result<List<PumpInfo>>> getPumps() async => _parseList(await _http.get('/api/pumps'), PumpInfo.fromJson);

  @override
  Future<Result<PairingCode>> createPairing(String name) async =>
      _parse(await _http.post('/api/devices/pairing-code', body: {'name': name}), PairingCode.fromJson);

  @override
  Future<Result<PairingCode>> renewPairing(String deviceId) async =>
      _parse(await _http.post('/api/devices/$deviceId/pairing-code'), PairingCode.fromJson);

  @override
  Future<Result<DeviceInfo>> renameDevice(String deviceId, String name) async =>
      _parse(await _http.patch('/api/devices/$deviceId', body: {'name': name}), DeviceInfo.fromJson);

  @override
  Future<Result<String>> deleteDevice(String deviceId) async {
    final raw = await _http.delete('/api/devices/$deviceId');
    return _parse(raw, (json) => asString(json['message_ar'], 'تم حذف الجهاز.'));
  }

  @override
  Future<Result<SensorInfo>> createSensor({
    required String deviceId,
    required String name,
    required SensorKind kind,
  }) async =>
      _parse(
        await _http.post('/api/sensors', body: {'device_id': deviceId, 'name': name, 'kind': kind.apiName}),
        SensorInfo.fromJson,
      );

  @override
  Future<Result<SensorInfo>> updateSensor(int sensorId, {String? name, SensorKind? kind}) async => _parse(
        await _http.patch('/api/sensors/$sensorId', body: {'name': ?name, 'kind': ?kind?.apiName}),
        SensorInfo.fromJson,
      );

  @override
  Future<Result<void>> deleteSensor(int sensorId) async =>
      (await _http.delete('/api/sensors/$sensorId')).map((_) {});

  @override
  Future<Result<PumpInfo>> createPump({
    required String deviceId,
    required String name,
    required PumpType kind,
    required double flowLpm,
  }) async =>
      _parse(
        await _http.post('/api/pumps', body: {
          'device_id': deviceId,
          'name': name,
          'kind': kind.apiName,
          'flow_lpm': flowLpm,
        }),
        PumpInfo.fromJson,
      );

  @override
  Future<Result<PumpInfo>> updatePump(int pumpId, {String? name, double? flowLpm}) async => _parse(
        await _http.patch('/api/pumps/$pumpId', body: {'name': ?name, 'flow_lpm': ?flowLpm}),
        PumpInfo.fromJson,
      );

  @override
  Future<Result<void>> deletePump(int pumpId) async => (await _http.delete('/api/pumps/$pumpId')).map((_) {});

  @override
  void dispose() => _http.close();
}
