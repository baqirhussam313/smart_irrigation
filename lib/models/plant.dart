import '../core/json.dart';

/// Plant species profile used by the AI irrigation rules.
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
    required this.active,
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
  final bool active;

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
        active: asBool(json['active']),
      );

  Plant copyWith({bool? active}) => Plant(
        id: id,
        nameAr: nameAr,
        nameEn: nameEn,
        scientificName: scientificName,
        moistureMin: moistureMin,
        moistureTarget: moistureTarget,
        nitrogen: nitrogen,
        phosphorus: phosphorus,
        potassium: potassium,
        descriptionAr: descriptionAr,
        active: active ?? this.active,
      );
}
