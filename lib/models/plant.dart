import '../core/json.dart';

/// Plant species profile used by the AI irrigation rules. A plant belongs to no zone by itself:
/// each zone picks its own plant.
class Plant {
  const Plant({
    required this.id,
    required this.nameAr,
    required this.nameEn,
    required this.scientificName,
    required this.moistureMin,
    required this.moistureTarget,
    required this.nitrogen,
    required this.phosphorus,
    required this.potassium,
    required this.descriptionAr,
    this.kc,
    this.kcAiUnverified = false,
  });

  final String id;
  final String nameAr;
  final String nameEn;
  final String scientificName;
  final double moistureMin;
  final double moistureTarget;
  final double nitrogen;
  final double phosphorus;
  final double potassium;
  final String descriptionAr;

  /// Crop coefficient. Null until the user sets it (built-in templates start without one).
  final double? kc;

  /// True when the Kc came from an approved AI suggestion that nobody verified.
  final bool kcAiUnverified;

  factory Plant.fromJson(Map<String, dynamic> json) => Plant(
        id: asString(json['id']),
        nameAr: asString(json['name_ar']),
        nameEn: asString(json['name_en']),
        scientificName: asString(json['scientific_name']),
        moistureMin: asDouble(json['moisture_min']),
        moistureTarget: asDouble(json['moisture_target']),
        nitrogen: asDouble(json['nitrogen']),
        phosphorus: asDouble(json['phosphorus']),
        potassium: asDouble(json['potassium']),
        descriptionAr: asString(json['description_ar']),
        kc: asDoubleOrNull(json['kc']),
        kcAiUnverified: asBool(json['kc_ai_unverified']),
      );
}
