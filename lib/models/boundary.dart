import '../core/geo.dart';
import '../core/json.dart';

enum LandType {
  farmland('farmland', 'أرض زراعية'),
  garden('garden', 'حديقة'),
  other('other', 'أخرى');

  const LandType(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;

  static LandType? fromApi(Object? value) {
    for (final t in LandType.values) {
      if (t.apiName == value) return t;
    }
    return null;
  }
}

/// The land boundary of a zone, drawn on a real map. Display and estimates only: nothing here reaches a pump.
class BoundaryInfo {
  const BoundaryInfo({required this.points, required this.landType, required this.areaM2, required this.center});

  final List<GeoPoint> points;
  final LandType landType;
  final double areaM2;
  final GeoPoint center;

  static BoundaryInfo? fromZoneJson(Map<String, dynamic> json) {
    final raw = json['boundary'];
    if (raw is! List || raw.length < 3) return null;
    return BoundaryInfo(
      points: [
        for (final p in raw) GeoPoint(asDouble(asMap(p)['latitude']), asDouble(asMap(p)['longitude'])),
      ],
      landType: LandType.fromApi(json['land_type']) ?? LandType.other,
      areaM2: asDouble(json['boundary_area_m2']),
      center: GeoPoint(asDouble(json['center_latitude']), asDouble(json['center_longitude'])),
    );
  }
}

/// A daily water-need figure with the reasons it may be missing (no plant, no Kc, no area).
class WaterFigure {
  const WaterFigure({required this.areaM2, required this.dailyLiters, required this.warnings});

  final double areaM2;
  final double? dailyLiters;
  final List<String> warnings;

  factory WaterFigure.fromJson(Map<String, dynamic> json) => WaterFigure(
        areaM2: asDouble(json['area_m2']),
        dailyLiters: asDoubleOrNull(json['daily_liters']),
        warnings: [for (final w in asList(json['warnings'])) asString(asMap(w)['message_ar'])],
      );
}

class LocationSuggestion {
  const LocationSuggestion({
    required this.suggested,
    required this.current,
    required this.currentName,
    required this.distanceKm,
    required this.differs,
  });

  final GeoPoint suggested;
  final GeoPoint current;
  final String? currentName;
  final double distanceKm;
  final bool differs;

  factory LocationSuggestion.fromJson(Map<String, dynamic> json) => LocationSuggestion(
        suggested: GeoPoint(asDouble(json['latitude']), asDouble(json['longitude'])),
        current: GeoPoint(asDouble(json['current_latitude']), asDouble(json['current_longitude'])),
        currentName: json['current_name'] is String && (json['current_name'] as String).isNotEmpty
            ? json['current_name'] as String
            : null,
        distanceKm: asDouble(json['distance_km']),
        differs: asBool(json['differs']),
      );
}

/// What the user must see and confirm before a boundary is saved.
class BoundaryPreview {
  const BoundaryPreview({
    required this.areaM2,
    required this.perimeterM,
    required this.vertices,
    required this.center,
    required this.current,
    required this.projected,
    required this.locationSuggestion,
    required this.noteAr,
  });

  final double areaM2;
  final double perimeterM;
  final int vertices;
  final GeoPoint center;
  final WaterFigure? current;
  final WaterFigure projected;
  final LocationSuggestion locationSuggestion;
  final String noteAr;

  factory BoundaryPreview.fromJson(Map<String, dynamic> json) => BoundaryPreview(
        areaM2: asDouble(json['area_m2']),
        perimeterM: asDouble(json['perimeter_m']),
        vertices: asInt(json['vertices']),
        center: GeoPoint(asDouble(asMap(json['center'])['latitude']), asDouble(asMap(json['center'])['longitude'])),
        current: json['current'] is Map ? WaterFigure.fromJson(asMap(json['current'])) : null,
        projected: WaterFigure.fromJson(asMap(json['projected'])),
        locationSuggestion: LocationSuggestion.fromJson(asMap(json['location_suggestion'])),
        noteAr: asString(json['estimate_note_ar']),
      );
}

class PlaceResult {
  const PlaceResult({required this.name, required this.point});

  final String name;
  final GeoPoint point;

  factory PlaceResult.fromJson(Map<String, dynamic> json) => PlaceResult(
        name: asString(json['name']),
        point: GeoPoint(asDouble(json['latitude']), asDouble(json['longitude'])),
      );
}
