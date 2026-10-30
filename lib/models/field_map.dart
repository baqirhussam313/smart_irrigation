import 'dart:ui';

import '../core/geo.dart';
import '../core/json.dart';
import 'boundary.dart';

/// Colour class of a zone on the map. Display only: it never feeds an irrigation decision.
enum MoistureState {
  dry,
  ok,
  wet,
  unknown;

  static MoistureState parse(Object? value) => switch (value) {
        'dry' => MoistureState.dry,
        'ok' => MoistureState.ok,
        'wet' => MoistureState.wet,
        _ => MoistureState.unknown,
      };

  String get labelAr => switch (this) {
        MoistureState.dry => 'جافة',
        MoistureState.ok => 'مناسبة',
        MoistureState.wet => 'رطبة',
        MoistureState.unknown => 'غير معروفة',
      };
}

/// The emergency-stop button, global or of one zone: when it was last pressed and whether it still holds
/// (no pump of that scope has run since).
class EmergencyStop {
  const EmergencyStop({this.active = false, this.at});

  final bool active;
  final DateTime? at;

  factory EmergencyStop.fromJson(Map<String, dynamic> json) =>
      EmergencyStop(active: asBool(json['active']), at: asDateOrNull(json['at']));
}

class MapAlertInfo {
  const MapAlertInfo({required this.id, required this.type, required this.severity, required this.messageAr});

  final String id;
  final String type;
  final String severity;
  final String messageAr;

  bool get isCritical => severity == 'critical';

  factory MapAlertInfo.fromJson(Map<String, dynamic> json) => MapAlertInfo(
        id: asString(json['id']),
        type: asString(json['type']),
        severity: asString(json['severity'], 'info'),
        messageAr: asString(json['message_ar']),
      );
}

/// A sensor or pump drawn inside its zone. [x] and [y] are fractions (0..1) of the zone's rectangle.
class MapSensorItem {
  const MapSensorItem(
      {required this.id, required this.name, required this.online, required this.x, required this.y, this.geo});

  final int id;
  final String name;
  final bool online;
  final double x;
  final double y;

  /// Real position on the land, or null when it was never placed (or is no longer inside its zone's boundary).
  final GeoPoint? geo;

  factory MapSensorItem.fromJson(Map<String, dynamic> json) => MapSensorItem(
        id: asInt(json['sensor_id']),
        name: asString(json['name']),
        online: asBool(json['online'], true),
        x: asDouble(json['x'], 0.5),
        y: asDouble(json['y'], 0.5),
        geo: _geoOf(json['geo']),
      );
}

GeoPoint? _geoOf(Object? value) {
  if (value is! Map<String, dynamic>) return null;
  if (value['latitude'] is! num || value['longitude'] is! num) return null;
  return GeoPoint(asDouble(value['latitude']), asDouble(value['longitude']));
}

class MapPumpItem {
  const MapPumpItem({
    required this.id,
    required this.name,
    required this.kind,
    required this.running,
    required this.x,
    required this.y,
    this.geo,
  });

  final int id;
  final String name;
  final String kind;
  final bool running;
  final double x;
  final double y;

  /// Real position on the land, or null (see [MapSensorItem.geo]).
  final GeoPoint? geo;

  factory MapPumpItem.fromJson(Map<String, dynamic> json) => MapPumpItem(
        id: asInt(json['pump_id']),
        name: asString(json['name']),
        kind: asString(json['kind'], 'water'),
        running: asBool(json['running']),
        x: asDouble(json['x'], 0.5),
        y: asDouble(json['y'], 0.5),
        geo: _geoOf(json['geo']),
      );
}

class MapZoneItem {
  const MapZoneItem({
    required this.zoneId,
    required this.name,
    required this.layout,
    required this.moistureState,
    required this.alerts,
    required this.criticalAlert,
    required this.emergencyStop,
    required this.sensors,
    required this.pumps,
    this.plantNameAr,
    this.moisture,
    this.activeAlerts = 0,
    this.boundary,
    this.landType,
    this.center,
  });

  final int zoneId;
  final String name;
  final String? plantNameAr;

  /// The zone's rectangle in map fractions, or null when the map had no room for it.
  final Rect? layout;
  final double? moisture;
  final MoistureState moistureState;
  final int activeAlerts;
  final List<MapAlertInfo> alerts;

  /// An active critical alert (leak, pump failure). Not the same thing as [emergencyStop].
  final bool criticalAlert;
  final EmergencyStop emergencyStop;
  final List<MapSensorItem> sensors;
  final List<MapPumpItem> pumps;

  /// The land boundary on the real map, or null when the zone has none (it is then shown on the 2D plan only).
  final List<GeoPoint>? boundary;
  final LandType? landType;
  final GeoPoint? center;

  bool get hasBoundary => boundary != null && boundary!.length >= 3;

  bool get hasRunningPump => pumps.any((p) => p.running);
  bool get hasOfflineSensor => sensors.any((s) => !s.online);

  factory MapZoneItem.fromJson(Map<String, dynamic> json) {
    final layout = json['layout'];
    Rect? rect;
    if (layout is Map<String, dynamic>) {
      rect = Rect.fromLTWH(
        asDouble(layout['x']),
        asDouble(layout['y']),
        asDouble(layout['width']),
        asDouble(layout['height']),
      );
    }
    return MapZoneItem(
      zoneId: asInt(json['zone_id']),
      name: asString(json['name']),
      plantNameAr: json['plant_name_ar'] as String?,
      layout: rect,
      moisture: asDoubleOrNull(json['moisture']),
      moistureState: MoistureState.parse(json['moisture_state']),
      activeAlerts: asInt(json['active_alerts']),
      alerts: asList(json['alerts']).whereType<Map<String, dynamic>>().map(MapAlertInfo.fromJson).toList(),
      criticalAlert: asBool(json['critical_alert']),
      emergencyStop: EmergencyStop.fromJson(asMap(json['emergency_stop'])),
      sensors: asList(json['sensors']).whereType<Map<String, dynamic>>().map(MapSensorItem.fromJson).toList(),
      pumps: asList(json['pumps']).whereType<Map<String, dynamic>>().map(MapPumpItem.fromJson).toList(),
      boundary: json['boundary'] is List && (json['boundary'] as List).length >= 3
          ? [for (final p in asList(json['boundary'])) ?_geoOf(p)]
          : null,
      landType: LandType.fromApi(json['land_type']),
      center: json['center_latitude'] is num && json['center_longitude'] is num
          ? GeoPoint(asDouble(json['center_latitude']), asDouble(json['center_longitude']))
          : null,
    );
  }
}

class FieldMap {
  const FieldMap({
    required this.zones,
    this.criticalAlert = false,
    this.emergencyStop = const EmergencyStop(),
    this.generatedAt,
  });

  final List<MapZoneItem> zones;
  final bool criticalAlert;

  /// The global emergency stop (every pump of every zone).
  final EmergencyStop emergencyStop;
  final DateTime? generatedAt;

  MapZoneItem? zoneById(int id) {
    for (final z in zones) {
      if (z.zoneId == id) return z;
    }
    return null;
  }

  factory FieldMap.fromJson(Map<String, dynamic> json) => FieldMap(
        zones: asList(json['zones']).whereType<Map<String, dynamic>>().map(MapZoneItem.fromJson).toList(),
        criticalAlert: asBool(json['critical_alert']),
        emergencyStop: EmergencyStop.fromJson(asMap(json['emergency_stop'])),
        generatedAt: asDateOrNull(json['generated_at']),
      );
}

/// What the edit mode saves in one `PUT /api/map/layout`, applied all together or not at all.
class MapLayoutEdit {
  const MapLayoutEdit({this.zones = const {}, this.sensors = const {}, this.pumps = const {}});

  final Map<int, Rect> zones;
  final Map<int, Offset> sensors;
  final Map<int, Offset> pumps;

  bool get isEmpty => zones.isEmpty && sensors.isEmpty && pumps.isEmpty;

  /// Six decimals are plenty for a drawing, and keep float noise (0.30000000000000004) out of the request.
  static double _r(double v) => (v * 1000000).round() / 1000000;

  Map<String, dynamic> toJson() => {
        'zones': [
          for (final e in zones.entries)
            {
              'zone_id': e.key,
              'x': _r(e.value.left),
              'y': _r(e.value.top),
              'width': _r(e.value.width),
              'height': _r(e.value.height),
            },
        ],
        'sensors': [
          for (final e in sensors.entries) {'sensor_id': e.key, 'x': _r(e.value.dx), 'y': _r(e.value.dy)},
        ],
        'pumps': [
          for (final e in pumps.entries) {'pump_id': e.key, 'x': _r(e.value.dx), 'y': _r(e.value.dy)},
        ],
      };
}

/// What the real-map edit mode saves in one `PUT /api/map/geo-layout`, applied all together or not at all.
class GeoLayoutEdit {
  const GeoLayoutEdit({this.sensors = const {}, this.pumps = const {}});

  final Map<int, GeoPoint> sensors;
  final Map<int, GeoPoint> pumps;

  bool get isEmpty => sensors.isEmpty && pumps.isEmpty;

  Map<String, dynamic> toJson() => {
        'sensors': [
          for (final e in sensors.entries)
            {'sensor_id': e.key, 'latitude': e.value.latitude, 'longitude': e.value.longitude},
        ],
        'pumps': [
          for (final e in pumps.entries)
            {'pump_id': e.key, 'latitude': e.value.latitude, 'longitude': e.value.longitude},
        ],
      };
}
