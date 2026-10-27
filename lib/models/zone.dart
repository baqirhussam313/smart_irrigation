import '../core/json.dart';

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
    required this.sensorCount,
    required this.pumpCount,
    required this.areaM2,
    required this.irrigationType,
    required this.autoMode,
  });

  final int id;
  final String name;
  final String? plantId;
  final int sensorCount;
  final int pumpCount;
  final double areaM2;
  final IrrigationType irrigationType;
  final bool autoMode;

  Zone copyWith({bool? autoMode}) => Zone(
        id: id,
        name: name,
        plantId: plantId,
        sensorCount: sensorCount,
        pumpCount: pumpCount,
        areaM2: areaM2,
        irrigationType: irrigationType,
        autoMode: autoMode ?? this.autoMode,
      );

  factory Zone.fromJson(Map<String, dynamic> json) => Zone(
        id: asInt(json['zone_id']),
        name: asString(json['name']),
        plantId: json['plant_id'] is String ? json['plant_id'] as String : null,
        sensorCount: asList(json['sensor_ids']).length,
        pumpCount: asList(json['pump_ids']).length,
        areaM2: asDouble(json['area_m2']),
        irrigationType: IrrigationType.fromApi(asString(json['irrigation_type'])),
        autoMode: asBool(json['auto_mode']),
      );
}

/// Per-zone totals for the selected range, from `/api/summary`.
class ZoneSummary {
  const ZoneSummary({
    required this.zoneId,
    required this.name,
    required this.plantId,
    required this.waterLiters,
    required this.fertilizerLiters,
    required this.waterSavedLiters,
    required this.volumesEstimated,
  });

  final int zoneId;
  final String name;
  final String? plantId;
  final double waterLiters;
  final double fertilizerLiters;
  final double waterSavedLiters;
  final bool volumesEstimated;

  factory ZoneSummary.fromJson(Map<String, dynamic> json) => ZoneSummary(
        zoneId: asInt(json['zone_id']),
        name: asString(json['name']),
        plantId: json['plant_id'] is String ? json['plant_id'] as String : null,
        waterLiters: asDouble(json['water_liters']),
        fertilizerLiters: asDouble(json['fertilizer_liters']),
        waterSavedLiters: asDouble(json['water_saved_liters']),
        volumesEstimated: asBool(json['volumes_estimated']),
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

/// A sensor or pump that can be put into a zone.
class HardwareItem {
  const HardwareItem({required this.id, required this.name, required this.zoneId, required this.isPump});

  final int id;
  final String name;
  final int? zoneId;
  final bool isPump;

  bool get free => zoneId == null;

  factory HardwareItem.sensor(Map<String, dynamic> json) => HardwareItem(
        id: asInt(json['sensor_id']),
        name: asString(json['name']),
        zoneId: asIntOrNull(json['zone_id']),
        isPump: false,
      );

  factory HardwareItem.pump(Map<String, dynamic> json) => HardwareItem(
        id: asInt(json['pump_id']),
        name: asString(json['name']),
        zoneId: asIntOrNull(json['zone_id']),
        isPump: true,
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
