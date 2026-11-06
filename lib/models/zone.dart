import '../core/json.dart';
import 'boundary.dart';
import 'irrigation_advice.dart';

enum IrrigationType {
  drip('drip', 'تنقيط'),
  sprinkler('sprinkler', 'رشاشات'),
  surface('surface', 'سطحي');

  const IrrigationType(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;

  static IrrigationType fromApi(String value) =>
      IrrigationType.values.firstWhere((t) => t.apiName == value, orElse: () => IrrigationType.drip);
}

/// An irrigation zone: one plant, its sensors and pumps, its own stats and alerts.
class Zone {
  const Zone({
    required this.id,
    required this.name,
    required this.plantId,
    required this.sensorIds,
    required this.pumpIds,
    required this.areaM2,
    required this.irrigationType,
    required this.autoMode,
    this.location,
    this.notificationsEnabled = true,
    this.boundary,
  });

  final int id;
  final String name;
  final String? plantId;
  final List<int> sensorIds;
  final List<int> pumpIds;
  final double areaM2;
  final IrrigationType irrigationType;
  final bool autoMode;

  /// The zone's own location, or null when it uses the global one.
  final ZoneLocation? location;

  /// Whether this zone's alerts raise notifications. Alerts of one zone never notify under another zone.
  final bool notificationsEnabled;

  /// The land boundary drawn on a real map, or null when the zone has none.
  final BoundaryInfo? boundary;

  int get sensorCount => sensorIds.length;
  int get pumpCount => pumpIds.length;

  Zone copyWith({bool? autoMode, bool? notificationsEnabled}) => Zone(
        id: id,
        name: name,
        plantId: plantId,
        sensorIds: sensorIds,
        pumpIds: pumpIds,
        areaM2: areaM2,
        irrigationType: irrigationType,
        autoMode: autoMode ?? this.autoMode,
        location: location,
        notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
        boundary: boundary,
      );

  factory Zone.fromJson(Map<String, dynamic> json) => Zone(
        id: asInt(json['zone_id']),
        name: asString(json['name']),
        plantId: json['plant_id'] is String ? json['plant_id'] as String : null,
        sensorIds: [for (final e in asList(json['sensor_ids'])) asInt(e)],
        pumpIds: [for (final e in asList(json['pump_ids'])) asInt(e)],
        areaM2: asDouble(json['area_m2']),
        irrigationType: IrrigationType.fromApi(asString(json['irrigation_type'])),
        autoMode: asBool(json['auto_mode']),
        location: json['latitude'] is num && json['longitude'] is num
            ? ZoneLocation(
                latitude: asDouble(json['latitude']),
                longitude: asDouble(json['longitude']),
                name: json['location_name'] is String ? json['location_name'] as String : null,
              )
            : null,
        notificationsEnabled: asBool(json['notifications_enabled'], true),
        boundary: BoundaryInfo.fromZoneJson(json),
      );
}

/// Per-zone totals of the last 7 days, from `/api/summary`. They equal `/api/stats` for the same zone.
class ZoneSummary {
  const ZoneSummary({
    required this.zoneId,
    required this.name,
    required this.plantId,
    required this.waterLiters,
    required this.fertilizerLiters,
    required this.waterSavedLiters,
    required this.volumesEstimated,
    this.baselineLiters = 0,
    this.savingExcludedReasonAr,
  });

  final int zoneId;
  final String name;
  final String? plantId;
  final double waterLiters;
  final double fertilizerLiters;
  final double waterSavedLiters;
  final bool volumesEstimated;

  /// The fixed schedule's volume over the same days (only days with data, only with a water pump).
  final double baselineLiters;

  /// Why this zone saves nothing (no water pump, or no data yet); null when it is counted.
  final String? savingExcludedReasonAr;

  factory ZoneSummary.fromJson(Map<String, dynamic> json) => ZoneSummary(
        zoneId: asInt(json['zone_id']),
        name: asString(json['name']),
        plantId: json['plant_id'] is String ? json['plant_id'] as String : null,
        waterLiters: asDouble(json['water_liters']),
        fertilizerLiters: asDouble(json['fertilizer_liters']),
        waterSavedLiters: asDouble(json['water_saved_liters']),
        volumesEstimated: asBool(json['volumes_estimated']),
        baselineLiters: asDouble(json['baseline_liters']),
        savingExcludedReasonAr:
            json['saving_excluded_reason_ar'] is String ? json['saving_excluded_reason_ar'] as String : null,
      );
}

class ZonesSummary {
  const ZonesSummary({required this.zones, required this.totalWaterSavedLiters, required this.estimatedNote});

  final List<ZoneSummary> zones;
  final double totalWaterSavedLiters;
  final String? estimatedNote;

  factory ZonesSummary.fromJson(Map<String, dynamic> json) => ZonesSummary(
        zones: asList(json['zones']).map((e) => ZoneSummary.fromJson(asMap(e))).toList(),
        totalWaterSavedLiters: asDouble(json['total_water_saved_liters']),
        estimatedNote: json['estimated_note_ar'] is String ? json['estimated_note_ar'] as String : null,
      );
}

/// Input of the "add plant" form. The backend always requires Kc.
class NewPlant {
  const NewPlant({
    required this.nameAr,
    required this.kc,
    required this.moistureMin,
    required this.moistureTarget,
    required this.nitrogen,
    required this.phosphorus,
    required this.potassium,
    this.kcSourceNote,
  });

  final String nameAr;
  final double kc;
  final String? kcSourceNote;
  final double moistureMin;
  final double moistureTarget;
  final double nitrogen;
  final double phosphorus;
  final double potassium;

  Map<String, dynamic> toJson() => {
        'name_ar': nameAr,
        'kc': kc,
        if (kcSourceNote != null && kcSourceNote!.isNotEmpty) 'kc_source_note': kcSourceNote,
        'moisture_min': moistureMin,
        'moisture_target': moistureTarget,
        'nitrogen': nitrogen,
        'phosphorus': phosphorus,
        'potassium': potassium,
      };
}
