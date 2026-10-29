import 'package:flutter_test/flutter_test.dart';
import 'package:smart_irrigation/models/alert.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/irrigation_advice.dart';
import 'package:smart_irrigation/models/irrigation_status.dart';
import 'package:smart_irrigation/models/zone.dart';
import 'package:smart_irrigation/providers/dashboard_provider.dart';
import 'package:smart_irrigation/services/irrigation_timing.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

// Baghdad and Moscow are UTC+3 in the estimate (longitude / 15, rounded); Sydney is UTC+10.
const _baghdad = (lat: 33.3152, lon: 44.3661);
const _moscow = (lat: 55.7558, lon: 37.6173);
const _sydney = (lat: -33.8688, lon: 151.2093);

IrrigationAdvice _advise(
  ({double lat, double lon}) place,
  MockWeather? weather,
  DateTime localTime, {
  IrrigationType type = IrrigationType.drip,
  double? moisture,
  double moistureMin = 35,
  double? soil,
}) =>
    computeIrrigationAdvice(
      zoneId: 1,
      latitude: place.lat,
      longitude: place.lon,
      irrigationType: type,
      now: localTime.subtract(estimatedOffset(place.lon)), // [localTime] is a wall-clock time, given as a UTC-flagged value
      weather: weather,
      moisture: moisture,
      moistureMin: moistureMin,
      sensorSoilC: soil,
    );

DateTime _at(int y, int m, int d, int h, [int min = 0]) => DateTime.utc(y, m, d, h, min);

class _Clock {
  DateTime now = DateTime(2026, 5, 10, 9);
  DateTime call() => now;
  void advance(int seconds) => now = now.add(Duration(seconds: seconds));
}

void main() {
  group('irrigation timing rules (same answers as the backend)', () {
    test('Baghdad hot summer: midday is blocked and before sunrise is allowed', () {
      final midday = _advise(_baghdad, MockWeather.hotSummer, _at(2026, 7, 15, 12));
      expect(midday.allowedNow, isFalse);
      expect(midday.reasonCode, 'outside_window');
      expect(midday.estimated, isFalse);
      final early = _advise(_baghdad, MockWeather.hotSummer, _at(2026, 7, 15, 5));
      expect(early.allowedNow, isTrue);
      expect(early.reasonCode, 'in_window');
      expect(early.preferredWindow!.startLocal.compareTo('05:00') < 0, isTrue);
      expect(early.preferredWindow!.endLocal.compareTo('05:00') > 0, isTrue);
      expect(early.seasonAr, 'الصيف');
      for (var hour = 9; hour < 17; hour++) {
        expect(_advise(_baghdad, MockWeather.hotSummer, _at(2026, 7, 15, hour, 30)).allowedNow, isFalse, reason: '$hour');
      }
    });

    test('hot evening is allowed only when the soil is below the plant minimum', () {
      final evening = _at(2026, 7, 15, 19, 30);
      expect(_advise(_baghdad, MockWeather.hotSummer, evening, moisture: 30).reasonCode, 'evening_fallback');
      expect(_advise(_baghdad, MockWeather.hotSummer, evening, moisture: 50).allowedNow, isFalse);
      expect(_advise(_baghdad, MockWeather.hotSummer, evening).allowedNow, isFalse);
    });

    test('Moscow freezing winter: blocked at every hour, nothing overrides frost', () {
      for (var hour = 0; hour < 24; hour++) {
        final advice = _advise(_moscow, MockWeather.freezingWinter, _at(2026, 1, 15, hour), moisture: 3);
        expect(advice.allowedNow, isFalse, reason: '$hour');
        expect(advice.frostBlocked, isTrue);
        expect(advice.reasonCode, 'frost_block');
        expect(advice.criticalOverride, isFalse);
        expect(advice.nextWindow, isNull);
        expect(advice.season, 'winter');
        expect(advice.recommendationAr, contains('ممنوع'));
      }
    });

    test('cool day: midday is preferred, 05:00 is not', () {
      final noon = _advise(_baghdad, MockWeather.coolDay, _at(2026, 12, 15, 12));
      expect(noon.allowedNow, isTrue);
      expect((noon.preferredWindow!.startLocal, noon.preferredWindow!.endLocal), ('10:00', '14:00'));
      final early = _advise(_baghdad, MockWeather.coolDay, _at(2026, 12, 15, 5));
      expect(early.allowedNow, isFalse);
      expect(early.nextWindow!.startLocal, '10:00');
    });

    test('rain postpones; wind postpones sprinklers but not drip', () {
      final five = _at(2026, 5, 10, 5);
      expect(_advise(_baghdad, MockWeather.rain, five).reasonCode, 'rain_postponed');
      expect(_advise(_baghdad, MockWeather.mild, five).allowedNow, isTrue);
      expect(_advise(_baghdad, MockWeather.windy, five, type: IrrigationType.sprinkler).reasonCode, 'wind_postponed');
      expect(_advise(_baghdad, MockWeather.windy, five, type: IrrigationType.drip).allowedNow, isTrue);
      expect(_advise(_baghdad, MockWeather.windy, five, type: IrrigationType.surface).allowedNow, isTrue);
    });

    test('critical dryness overrides the window but never frost', () {
      final critical = _advise(_baghdad, MockWeather.hotSummer, _at(2026, 7, 15, 12), moisture: 20);
      expect(critical.allowedNow, isFalse);
      expect(critical.criticalOverride, isTrue);
      expect(_advise(_baghdad, MockWeather.hotSummer, _at(2026, 7, 15, 12), moisture: 25).criticalOverride, isFalse);
      final frozen = _advise(_moscow, MockWeather.freezingWinter, _at(2026, 1, 15, 12), moisture: 5);
      expect(frozen.criticalOverride, isFalse);
    });

    test('no weather: the advice is estimated from the sun, and the sensor still guards against frost', () {
      final advice = _advise(_baghdad, null, _at(2026, 5, 10, 5));
      expect(advice.estimated, isTrue);
      expect(advice.weatherAvailable, isFalse);
      expect(advice.weatherMessage, contains('الطقس غير متاح'));
      expect(advice.allowedNow, isTrue);
      expect(_advise(_baghdad, null, _at(2026, 5, 10, 13)).allowedNow, isFalse);
      expect(_advise(_baghdad, null, _at(2026, 5, 10, 5), soil: 0).frostBlocked, isTrue);
    });

    test('the southern hemisphere flips the season', () {
      expect(seasonFor(DateTime(2026, 1, 15), 33), 'winter');
      expect(seasonFor(DateTime(2026, 1, 15), -33.9), 'summer');
      expect(seasonFor(DateTime(2026, 4, 10), -40), 'autumn');
      expect(seasonFor(DateTime(2026, 7, 1), -33), 'winter');
      expect(_advise(_sydney, MockWeather.mild, _at(2026, 1, 15, 6)).season, 'summer');
    });

    test('sunrise is computed from latitude, longitude and date', () {
      final sun = solarTimes(DateTime(2026, 5, 10), _baghdad.lat, _baghdad.lon)!;
      final rise = sun.sunrise.add(const Duration(hours: 3));
      expect(rise.hour * 60 + rise.minute, inInclusiveRange(4 * 60 + 55, 5 * 60 + 35));
      expect(solarTimes(DateTime(2026, 6, 21), 78.2, 15.6), isNull); // polar day
    });

    test('windows read as "5:30 - 7:00 ص"', () {
      expect(formatWindowAr('05:30', '07:00'), '5:30 - 7:00 ص');
      expect(formatWindowAr('10:00', '14:00'), '10:00 ص - 2:00 م');
      expect(formatWindowAr('00:15', '03:00'), '12:15 - 3:00 ص');
    });
  });

  group('mock mode: auto irrigation follows the timing, manual control only warns', () {
    late _Clock clock;
    late MockApiService api;

    setUp(() {
      clock = _Clock();
      api = MockApiService(clock: clock.call, latency: Duration.zero);
    });

    Future<IrrigationStatus> status() async => (await api.getStatus()).valueOrNull!;

    test('hot summer midday: dry (not critical) soil waits; early morning irrigates', () async {
      api.setWeatherScenario(MockWeather.hotSummer);
      api.setSimulatedHour(12);
      clock.advance(900); // the soil dries below the Bermuda minimum (35 %) but not below 25 %
      await status();
      await api.setAutoMode(true, zoneId: 1);
      var s = await status();
      expect(s.pumps.where((p) => p.running), isEmpty);
      expect(s.aiDecision.code, 'timing_postponed');
      expect(s.aiDecision.text, contains('الأنسب'));

      api.setSimulatedHour(5);
      clock.advance(5);
      s = await status();
      expect(s.pumps.any((p) => p.pump == PumpType.water && p.running), isTrue);
    });

    test('critical dryness starts irrigation at midday, but not under frost', () async {
      api.setWeatherScenario(MockWeather.hotSummer);
      api.setSimulatedHour(12);
      clock.advance(1600); // below 25 %
      await status();
      await api.setAutoMode(true, zoneId: 1);
      var s = await status();
      expect(s.pumps.any((p) => p.pump == PumpType.water && p.running), isTrue);
      expect(s.aiDecision.text, contains('حرجة'));

      await api.stopAllPumps();
      await api.setAutoMode(false, zoneId: 1);
      api.setWeatherScenario(MockWeather.freezingWinter);
      clock.advance(1);
      await api.setAutoMode(true, zoneId: 1);
      s = await status();
      expect(s.pumps.where((p) => p.running), isEmpty);
      expect(s.aiDecision.code, 'frost_block');
    });

    test('manual control is never blocked by timing, and the overview carries the warning', () async {
      api.setWeatherScenario(MockWeather.hotSummer);
      api.setSimulatedHour(12);
      final advice = (await api.getIrrigationAdvice(1)).valueOrNull!;
      expect(advice.allowedNow, isFalse);
      expect(advice.manualWarningAr, contains('تحذير'));
      final overview = (await api.getOverview()).valueOrNull!;
      expect(overview.zones.first.advice!.reasonCode, 'outside_window');

      final started = await api.setPump(PumpType.water, true, zoneId: 1);
      expect(started.isSuccess, isTrue); // the timing does not stop a manual start
      final again = await api.setPump(PumpType.water, true, zoneId: 1); // already running: fine
      expect(again.isSuccess, isTrue);
      await api.setPump(PumpType.water, false, zoneId: 1);
      final refused = await api.setPump(PumpType.water, true, zoneId: 1); // the pump safety limits still apply
      expect(refused.isSuccess, isFalse);
      expect(refused.errorOrNull?.code, 'cooldown_active');
    });

    test('rain scenario postpones, and the location is validated and used', () async {
      api.setWeatherScenario(MockWeather.rain);
      expect((await api.getIrrigationAdvice(1)).valueOrNull!.reasonCode, 'rain_postponed');
      expect((await api.setLocation(latitude: 95, longitude: 0)).isSuccess, isFalse);
      expect((await api.setLocation(latitude: -33.9, longitude: 151.2, name: 'سيدني')).isSuccess, isTrue);
      expect((await api.getLocation()).valueOrNull!.name, 'سيدني');
      api.setWeatherScenario(MockWeather.mild);
      expect((await api.getLocation()).valueOrNull!.name, 'بغداد'); // a scenario brings its own place
    });

    test('a zone can have its own location', () async {
      final created = await api.createZone(
        name: 'موسكو',
        areaM2: 10,
        irrigationType: IrrigationType.drip,
        location: const ZoneLocation(latitude: 55.7558, longitude: 37.6173),
      );
      final zone = created.valueOrNull!;
      expect(zone.location!.latitude, 55.7558);
      api.setWeatherScenario(MockWeather.freezingWinter);
      expect((await api.getIrrigationAdvice(zone.id)).valueOrNull!.frostBlocked, isTrue);
      await api.updateZone(zone.id, clearLocation: true);
      expect((await api.getZones()).valueOrNull!.firstWhere((z) => z.id == zone.id).location, isNull);
    });

    test('weather sync off gives an estimated advice, not an error', () async {
      await api.setWeatherSync(false);
      final advice = (await api.getIrrigationAdvice(1)).valueOrNull!;
      expect(advice.estimated, isTrue);
      expect(advice.weatherAvailable, isFalse);
    });
  });

  group('per-zone notifications', () {
    Alert alert(String id, int? zoneId) => Alert(
          id: id,
          type: AlertType.pipeLeak,
          severity: AlertSeverity.critical,
          message: 'تسرب',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
          active: true,
          acknowledged: false,
          zoneId: zoneId,
        );

    test('a notification carries its own zone name and is grouped under that zone only', () async {
      final api = MockApiService(latency: Duration.zero);
      final b = (await api.createZone(name: 'الورد', areaM2: 5, irrigationType: IrrigationType.drip)).valueOrNull!;
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        apiFactory: (settings, store) => api,
      );
      final dashboard = DashboardProvider(locator, notificationsEnabled: () => true);
      await dashboard.refresh();

      final main = dashboard.notificationFor(alert('a' * 12, 1))!;
      final rose = dashboard.notificationFor(alert('b' * 12, b.id))!;
      expect(main.title, startsWith('الحديقة الرئيسية'));
      expect(main.groupKey, 'zone_1');
      expect(rose.title, startsWith('الورد'));
      expect(rose.title, isNot(contains('الحديقة الرئيسية')));
      expect(rose.groupKey, 'zone_${b.id}');
      expect(main.groupKey, isNot(rose.groupKey));
      dashboard.dispose();
    });

    test('muting one zone silences only that zone', () async {
      final api = MockApiService(latency: Duration.zero);
      final b = (await api.createZone(name: 'الورد', areaM2: 5, irrigationType: IrrigationType.drip)).valueOrNull!;
      await api.updateZone(1, notificationsEnabled: false);
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: NoopNotificationService(),
        apiFactory: (settings, store) => api,
      );
      final dashboard = DashboardProvider(locator, notificationsEnabled: () => true);
      await dashboard.refresh();
      expect(dashboard.notificationFor(alert('a' * 12, 1)), isNull);
      expect(dashboard.notificationFor(alert('b' * 12, b.id)), isNotNull);
      expect(dashboard.notificationFor(alert('c' * 12, 999)), isNull); // an unknown zone never borrows another's name
      expect(dashboard.notificationFor(alert('d' * 12, null))!.groupKey, 'zone_general');
      expect((await api.getZones()).valueOrNull!.firstWhere((z) => z.id == b.id).notificationsEnabled, isTrue);
      dashboard.dispose();
    });

    test('the global switch still wins: nothing is shown when notifications are off', () async {
      final api = MockApiService(latency: Duration.zero);
      final noop = NoopNotificationService();
      final locator = ServiceLocator(
        settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
        notifications: noop,
        apiFactory: (settings, store) => api,
      );
      final dashboard = DashboardProvider(locator, notificationsEnabled: () => false);
      await dashboard.refresh();
      await dashboard.refresh();
      expect(noop.shown, isEmpty);
      dashboard.dispose();
    });
  });
}
