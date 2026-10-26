import '../core/json.dart';

/// Weather as served by the backend (which caches Open-Meteo for 15 minutes).
class WeatherInfo {
  const WeatherInfo({
    required this.available,
    required this.conditionAr,
    required this.source,
    required this.stale,
    required this.aiDecision,
    this.temperature,
    this.humidity,
    this.windSpeed,
    this.weatherCode,
    this.rainProbability,
    this.fetchedAt,
  });

  final bool available;
  final double? temperature;
  final double? humidity;
  final double? windSpeed;
  final int? weatherCode;
  final String conditionAr;
  final int? rainProbability;
  final String source;
  final bool stale;
  final DateTime? fetchedAt;
  final String aiDecision;

  factory WeatherInfo.fromJson(Map<String, dynamic> json) => WeatherInfo(
        available: asBool(json['available']),
        temperature: asDoubleOrNull(json['temperature']),
        humidity: asDoubleOrNull(json['humidity']),
        windSpeed: asDoubleOrNull(json['wind_speed']),
        weatherCode: asIntOrNull(json['weather_code']),
        conditionAr: asString(json['condition_ar'], 'غير متوفر'),
        rainProbability: asIntOrNull(json['rain_probability']),
        source: asString(json['source']),
        stale: asBool(json['stale']),
        fetchedAt: asDateOrNull(json['fetched_at']),
        aiDecision: asString(json['ai_decision']),
      );
}
