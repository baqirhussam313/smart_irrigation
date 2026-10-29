import '../core/json.dart';
import 'alert.dart';
import 'irrigation_advice.dart';
import 'irrigation_status.dart';
import 'sensor_reading.dart';
import 'weather_info.dart';
import 'zone.dart';

/// One zone on the home page: its own status (with its pumps), latest reading and summary.
class ZoneOverview {
  const ZoneOverview({
    required this.zone,
    required this.status,
    required this.reading,
    required this.summary,
    this.advice,
  });

  final Zone zone;
  final IrrigationStatus status;
  final SensorReading? reading;
  final ZoneSummary summary;

  /// When to irrigate this zone (null if the server did not send it).
  final IrrigationAdvice? advice;

  ZoneOverview withStatus(IrrigationStatus value) => ZoneOverview(
    zone: zone,
    status: value,
    reading: reading,
    summary: summary,
    advice: advice,
  );

  factory ZoneOverview.fromJson(Map<String, dynamic> json) => ZoneOverview(
    zone: Zone.fromJson(asMap(json['zone'])),
    status: IrrigationStatus.fromJson(asMap(json['status'])),
    reading: json['reading'] is Map<String, dynamic>
        ? SensorReading.fromJson(asMap(json['reading']))
        : null,
    summary: ZoneSummary.fromJson(asMap(json['summary'])),
    advice: json['advice'] is Map<String, dynamic>
        ? IrrigationAdvice.fromJson(asMap(json['advice']), zoneId: asInt(asMap(json['zone'])['zone_id']))
        : null,
  );
}

/// GET /api/overview: everything the home page shows, in one response.
class Overview {
  const Overview({
    required this.status,
    required this.reading,
    required this.weather,
    required this.alerts,
    required this.zones,
    this.totalWaterSavedLiters = 0,
  });

  /// The main (first) zone's status, reading and weather. Null when there are no zones.
  final IrrigationStatus? status;
  final SensorReading? reading;
  final WeatherInfo? weather;
  final List<Alert> alerts;
  final List<ZoneOverview> zones;

  /// Water saved by all zones over the last 7 days.
  final double totalWaterSavedLiters;

  factory Overview.fromJson(Map<String, dynamic> json) => Overview(
    status: json['status'] is Map<String, dynamic>
        ? IrrigationStatus.fromJson(asMap(json['status']))
        : null,
    reading: json['sensors'] is Map<String, dynamic>
        ? SensorReading.fromJson(asMap(json['sensors']))
        : null,
    weather: json['weather'] is Map<String, dynamic>
        ? WeatherInfo.fromJson(asMap(json['weather']))
        : null,
    alerts: asList(json['alerts'])
        .map((e) => Alert.fromJson(asMap(e)))
        .toList(),
    zones: asList(json['zones'])
        .map((e) => ZoneOverview.fromJson(asMap(e)))
        .toList(),
    totalWaterSavedLiters: asDouble(json['total_water_saved_liters']),
  );
}
