import '../core/json.dart';

/// "5:30 - 7:00 ص" (or "11:00 ص - 1:00 م" when the two ends fall on different sides of noon).
/// [start] and [end] are 24-hour "HH:MM" strings in the local time of the zone's location.
String formatWindowAr(String start, String end) {
  (String, String) clock(String hhmm) {
    final parts = hhmm.split(':');
    final hour = int.tryParse(parts.first) ?? 0;
    final minute = parts.length > 1 ? parts[1] : '00';
    final hour12 = hour % 12 == 0 ? 12 : hour % 12;
    return ('$hour12:$minute', hour < 12 ? 'ص' : 'م');
  }

  final (a, aSuffix) = clock(start);
  final (b, bSuffix) = clock(end);
  return aSuffix == bSuffix ? '$a - $b $bSuffix' : '$a $aSuffix - $b $bSuffix';
}

/// A time window in the zone's local time.
class AdviceWindow {
  const AdviceWindow({required this.startLocal, required this.endLocal});

  final String startLocal;
  final String endLocal;

  String get labelAr => formatWindowAr(startLocal, endLocal);

  factory AdviceWindow.fromJson(Map<String, dynamic> json) =>
      AdviceWindow(startLocal: asString(json['start_local']), endLocal: asString(json['end_local']));
}

/// When to irrigate a zone: the answer of `GET /api/zones/{id}/irrigation-advice`.
/// The thresholds behind it are heuristics (see docs/README.md), not validated agronomy.
class IrrigationAdvice {
  const IrrigationAdvice({
    required this.zoneId,
    required this.allowedNow,
    required this.reasonCode,
    required this.reasonAr,
    required this.preferredWindow,
    required this.nextWindow,
    required this.season,
    required this.seasonAr,
    required this.estimated,
    required this.criticalOverride,
    required this.frostBlocked,
    required this.weatherAvailable,
    this.weatherMessage,
  });

  final int zoneId;
  final bool allowedNow;
  final String reasonCode;
  final String reasonAr;
  final AdviceWindow? preferredWindow;
  final AdviceWindow? nextWindow;
  final String season;
  final String seasonAr;

  /// True when no forecast was available and the advice comes from the sun's position alone.
  final bool estimated;

  /// Soil is critically dry (and not frozen): automatic irrigation may start outside the window.
  final bool criticalOverride;
  final bool frostBlocked;
  final bool weatherAvailable;
  final String? weatherMessage;

  /// The window worth showing: today's while it is still useful, else the next one. Null under frost.
  AdviceWindow? get shownWindow => frostBlocked ? null : (allowedNow ? preferredWindow : (nextWindow ?? preferredWindow));

  /// "أفضل وقت للري: 5:30 - 7:00 ص", or the frost notice.
  String get recommendationAr =>
      frostBlocked || shownWindow == null ? 'الري ممنوع الآن (خطر تجمّد)' : 'أفضل وقت للري: ${shownWindow!.labelAr}';

  /// Shown on a manual start when the moment is outside the recommended window. Null when it is fine.
  String? get manualWarningAr {
    if (allowedNow) return null;
    return switch (reasonCode) {
      'frost_block' => 'تحذير: خطر تجمّد، الري الآن قد يضر النبات. $reasonAr',
      'rain_postponed' => 'تحذير: $reasonAr يمكنك المتابعة يدوياً.',
      'wind_postponed' => 'تحذير: $reasonAr يمكنك المتابعة يدوياً.',
      _ => 'تحذير: الوقت الحالي خارج وقت الري الموصى به. $reasonAr',
    };
  }

  factory IrrigationAdvice.fromJson(Map<String, dynamic> json, {int? zoneId}) => IrrigationAdvice(
        zoneId: zoneId ?? asInt(json['zone_id']),
        allowedNow: asBool(json['allowed_now']),
        reasonCode: asString(json['reason_code']),
        reasonAr: asString(json['reason_ar']),
        preferredWindow: json['preferred_window'] is Map<String, dynamic>
            ? AdviceWindow.fromJson(asMap(json['preferred_window']))
            : null,
        nextWindow: json['next_window'] is Map<String, dynamic> ? AdviceWindow.fromJson(asMap(json['next_window'])) : null,
        season: asString(json['season']),
        seasonAr: asString(json['season_ar']),
        estimated: asBool(json['estimated']),
        criticalOverride: asBool(json['critical_override']),
        frostBlocked: asBool(json['frost_blocked']),
        weatherAvailable: asBool(json['weather_available'], true),
        weatherMessage: json['weather_message_ar'] is String ? json['weather_message_ar'] as String : null,
      );
}

/// A place on Earth, as the backend stores it (the global location, or a zone's own).
class AppLocation {
  const AppLocation({required this.latitude, required this.longitude, this.name, this.isDefault = false});

  final double latitude;
  final double longitude;
  final String? name;
  final bool isDefault;

  factory AppLocation.fromJson(Map<String, dynamic> json) => AppLocation(
        latitude: asDouble(json['latitude']),
        longitude: asDouble(json['longitude']),
        name: json['name'] is String && (json['name'] as String).isNotEmpty ? json['name'] as String : null,
        isDefault: asBool(json['is_default']),
      );
}

/// The optional location of a single zone.
class ZoneLocation {
  const ZoneLocation({required this.latitude, required this.longitude, this.name});

  final double latitude;
  final double longitude;
  final String? name;
}
