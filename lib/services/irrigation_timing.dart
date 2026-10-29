import 'dart:math' as math;

import '../models/irrigation_advice.dart';
import '../models/zone.dart';

/// The irrigation-timing rules for the in-app mock. They mirror backend/rules.py (`irrigation_advice`)
/// and backend/config.py one to one, so mock mode and the real server give the same answers.
///
/// Every threshold is a HEURISTIC that has not been validated for a particular crop or climate:
/// check them against FAO irrigation guidance and local extension services before relying on them.
abstract final class TimingRules {
  static const double frostAirTempC = 2.0;
  static const double frostSoilTempC = 2.0;
  static const int frostLookaheadHours = 6;
  static const int rainBlockProbability = 60;
  static const int rainLookaheadHours = 6;
  static const double windBlockKmh = 16.0; // sprinkler zones only
  static const int windLookaheadHours = 2;
  static const double hotDayMaxC = 30.0;
  static const double coolDayMaxC = 15.0;
  static const double hotBeforeSunriseHours = 2.0;
  static const double hotAfterSunriseHours = 1.0;
  static const double hotEveningAfterSunsetHours = 2.0;
  static const double mildBeforeSunriseHours = 1.0;
  static const double mildAfterSunriseHours = 3.0;
  static const int coolStartHour = 10;
  static const int coolEndHour = 14;
  static const double criticalMoistureMargin = 10.0;
  static const double defaultEstimatedMaxC = 25.0;
}

const _seasonsAr = {'winter': 'الشتاء', 'spring': 'الربيع', 'summer': 'الصيف', 'autumn': 'الخريف'};
const _northern = {
  12: 'winter', 1: 'winter', 2: 'winter', 3: 'spring', 4: 'spring', 5: 'spring',
  6: 'summer', 7: 'summer', 8: 'summer', 9: 'autumn', 10: 'autumn', 11: 'autumn', //
};
const _opposite = {'winter': 'summer', 'summer': 'winter', 'spring': 'autumn', 'autumn': 'spring'};

/// Meteorological season of a date; the southern hemisphere is six months apart.
String seasonFor(DateTime day, double latitude) {
  final season = _northern[day.month]!;
  return latitude < 0 ? _opposite[season]! : season;
}

/// Whole-hour time zone offset guessed from the longitude alone.
Duration estimatedOffset(double longitude) => Duration(hours: (longitude / 15).round());

/// Sunrise and sunset (UTC instants) for the local calendar [day], from latitude and longitude alone
/// (NOAA's low-precision formulas, good to a few minutes away from the poles). Null in polar day or night.
({DateTime sunrise, DateTime sunset})? solarTimes(DateTime day, double latitude, double longitude) {
  final dayOfYear = DateTime.utc(day.year, day.month, day.day).difference(DateTime.utc(day.year, 1, 1)).inDays + 1;
  final g = 2 * math.pi / 365 * (dayOfYear - 1);
  final eqTime = 229.18 *
      (0.000075 +
          0.001868 * math.cos(g) -
          0.032077 * math.sin(g) -
          0.014615 * math.cos(2 * g) -
          0.040849 * math.sin(2 * g));
  final declination = 0.006918 -
      0.399912 * math.cos(g) +
      0.070257 * math.sin(g) -
      0.006758 * math.cos(2 * g) +
      0.000907 * math.sin(2 * g) -
      0.002697 * math.cos(3 * g) +
      0.00148 * math.sin(3 * g);
  final lat = latitude * math.pi / 180;
  final cosHour = math.cos(90.833 * math.pi / 180) / (math.cos(lat) * math.cos(declination)) -
      math.tan(lat) * math.tan(declination);
  if (cosHour < -1 || cosHour > 1) return null;
  final hourAngle = math.acos(cosHour) * 180 / math.pi;
  final midnight = DateTime.utc(day.year, day.month, day.day);
  DateTime at(double minutes) => midnight.add(Duration(microseconds: (minutes * 60 * 1000000).round()));
  return (
    sunrise: at(720 - 4 * (longitude + hourAngle) - eqTime),
    sunset: at(720 - 4 * (longitude - hourAngle) - eqTime),
  );
}

/// The weather scenarios of the in-app mock.
enum MockWeather {
  mild('mild', 'عادي', tMax: 27, tMin: 16, rainPct: 10, wind: 9.5, soil: 22),
  hotSummer('hot_summer', 'صيف حار', tMax: 41, tMin: 27, rainPct: 0, wind: 8, soil: 34),
  freezingWinter('freezing_winter', 'شتاء متجمد', tMax: -4, tMin: -12, rainPct: 20, wind: 10, soil: -3),
  coolDay('cool_day', 'يوم بارد', tMax: 12, tMin: 6, rainPct: 10, wind: 9, soil: 9),
  rain('rain', 'مطر', tMax: 22, tMin: 15, rainPct: 85, wind: 12, soil: 17),
  windy('windy', 'رياح قوية', tMax: 26, tMin: 15, rainPct: 5, wind: 32, soil: 21);

  const MockWeather(
    this.apiName,
    this.labelAr, {
    required this.tMax,
    required this.tMin,
    required this.rainPct,
    required this.wind,
    required this.soil,
  });

  final String apiName;
  final String labelAr;
  final double tMax;
  final double tMin;
  final int rainPct;
  final double wind;
  final double soil;

  /// Hourly air temperature: coolest at 05:00, warmest at 15:00 (local hour).
  double tempAt(int hour) => (tMax + tMin) / 2 + (tMax - tMin) / 2 * math.cos((hour - 15) / 24 * 2 * math.pi);
}

/// Answers "is now a good moment to irrigate?" for one zone (see backend/rules.py).
/// [weather] null means no forecast: the advice is computed from the sun alone and marked estimated.
IrrigationAdvice computeIrrigationAdvice({
  required int zoneId,
  required double latitude,
  required double longitude,
  required IrrigationType irrigationType,
  required DateTime now,
  MockWeather? weather,
  double? moisture,
  double? moistureMin,
  double? sensorSoilC,
  String? weatherMessage,
}) {
  final offset = estimatedOffset(longitude);
  final localNow = now.toUtc().add(offset); // wall clock of the place, in a UTC-flagged DateTime
  final today = DateTime.utc(localNow.year, localNow.month, localNow.day);
  final tomorrow = today.add(const Duration(days: 1));

  ({DateTime sunrise, DateTime sunset}) sunOf(DateTime day) {
    final sun = solarTimes(day, latitude, longitude);
    if (sun == null) return (sunrise: day.add(const Duration(hours: 6)), sunset: day.add(const Duration(hours: 18)));
    return (sunrise: sun.sunrise.add(offset), sunset: sun.sunset.add(offset));
  }

  final sun = sunOf(today);
  final estimated = weather == null;
  final tMax = weather?.tMax ?? TimingRules.defaultEstimatedMaxC;

  // Frost: forecast air temperature in the next hours, or the soil (sensor or forecast).
  double? airMin;
  if (weather != null) {
    for (var h = -1; h <= TimingRules.frostLookaheadHours; h++) {
      final t = weather.tempAt(localNow.add(Duration(hours: h)).hour);
      airMin = airMin == null ? t : math.min(airMin, t);
    }
  }
  final soilCandidates = <double>[?sensorSoilC, ?weather?.soil];
  final soilMin = soilCandidates.isEmpty ? null : soilCandidates.reduce(math.min);
  final frost = (airMin != null && airMin <= TimingRules.frostAirTempC) ||
      (soilMin != null && soilMin <= TimingRules.frostSoilTempC);

  final rain = weather?.rainPct;
  final wind = weather?.wind;
  final windMatters = irrigationType == IrrigationType.sprinkler;

  final band = tMax >= TimingRules.hotDayMaxC ? 'hot' : (tMax < TimingRules.coolDayMaxC ? 'cool' : 'mild');

  ({DateTime start, DateTime end}) mainWindow(DateTime day, DateTime sunrise) {
    Duration hours(double v) => Duration(minutes: (v * 60).round());
    return switch (band) {
      'hot' => (
          start: sunrise.subtract(hours(TimingRules.hotBeforeSunriseHours)),
          end: sunrise.add(hours(TimingRules.hotAfterSunriseHours)),
        ),
      'mild' => (
          start: sunrise.subtract(hours(TimingRules.mildBeforeSunriseHours)),
          end: sunrise.add(hours(TimingRules.mildAfterSunriseHours)),
        ),
      _ => (
          start: day.add(const Duration(hours: TimingRules.coolStartHour)),
          end: day.add(const Duration(hours: TimingRules.coolEndHour)),
        ),
    };
  }

  AdviceWindow label(({DateTime start, DateTime end}) w) =>
      AdviceWindow(startLocal: _hhmm(w.start), endLocal: _hhmm(w.end));

  final windowToday = mainWindow(today, sun.sunrise);
  final windowNext =
      localNow.isBefore(windowToday.start) ? windowToday : mainWindow(tomorrow, sunOf(tomorrow).sunrise);
  final inWindow = !localNow.isBefore(windowToday.start) && localNow.isBefore(windowToday.end);
  final belowMinimum = moisture != null && moistureMin != null && moisture < moistureMin;
  final eveningEnd = sun.sunset.add(Duration(minutes: (TimingRules.hotEveningAfterSunsetHours * 60).round()));
  final inEvening = band == 'hot' && !localNow.isBefore(sun.sunset) && localNow.isBefore(eveningEnd);
  final critical = moisture != null &&
      moistureMin != null &&
      moisture < moistureMin - TimingRules.criticalMoistureMargin;

  final season = seasonFor(today, latitude);
  final available = weather != null;

  IrrigationAdvice build(bool allowed, String code, String text, {bool frostBlocked = false}) => IrrigationAdvice(
        zoneId: zoneId,
        allowedNow: allowed,
        reasonCode: code,
        reasonAr: text,
        preferredWindow: label(windowToday),
        nextWindow: frostBlocked ? null : label(windowNext),
        season: season,
        seasonAr: _seasonsAr[season]!,
        estimated: estimated,
        criticalOverride: critical && !frost,
        frostBlocked: frostBlocked,
        weatherAvailable: available,
        weatherMessage: weatherMessage ?? (available ? null : 'الطقس غير متاح، التوقيت تقديري من موقع الشمس.'),
      );

  if (frost) {
    final what = airMin != null && airMin <= TimingRules.frostAirTempC
        ? 'حرارة الهواء المتوقعة ${airMin.round()}°'
        : 'حرارة التربة ${soilMin!.round()}°';
    return build(false, 'frost_block', 'خطر تجمّد ($what)، الري ممنوع حتى تزول البرودة.', frostBlocked: true);
  }
  if (rain != null && rain >= TimingRules.rainBlockProbability) {
    return build(false, 'rain_postponed', 'احتمال مطر $rain% خلال الساعات القادمة، تم تأجيل الري.');
  }
  if (windMatters && wind != null && wind > TimingRules.windBlockKmh) {
    return build(false, 'wind_postponed', 'الرياح قوية (${wind.round()} كم/س) وتبعثر رذاذ الرشاشات، تم تأجيل الري.');
  }
  if (inWindow) {
    final reason = switch (band) {
      'hot' => 'الجو حار (${tMax.round()}°)، وقت مناسب للري قبل الشروق وبعده بقليل.',
      'mild' => 'وقت مناسب للري في الصباح الباكر قبل ارتفاع الحرارة.',
      _ => 'الجو بارد (${tMax.round()}°)، منتصف النهار أنسب وقت حتى لا يبقى الماء على النبات ليلاً.',
    };
    return build(true, 'in_window', reason);
  }
  if (inEvening && belowMinimum) {
    return build(true, 'evening_fallback', 'الرطوبة أقل من الحد الأدنى، يُسمح بالري المسائي بعد الغروب.');
  }
  final next = label(windowNext).labelAr;
  final reason = switch (band) {
    'hot' => 'الجو حار (${tMax.round()}°)، الري الآن يضيع بالتبخر. الأنسب $next.',
    'mild' => 'ليس الوقت المناسب، الأنسب $next.',
    _ => 'الجو بارد (${tMax.round()}°)، الأنسب منتصف النهار $next حتى لا يبقى الماء على النبات ليلاً.',
  };
  return build(false, 'outside_window', reason);
}

String _hhmm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
