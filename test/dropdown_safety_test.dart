import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:smart_irrigation/app/app.dart';
import 'package:smart_irrigation/core/dropdown_utils.dart';
import 'package:smart_irrigation/core/result.dart';
import 'package:smart_irrigation/models/app_settings.dart';
import 'package:smart_irrigation/models/plant.dart';
import 'package:smart_irrigation/providers/plants_provider.dart';
import 'package:smart_irrigation/providers/settings_provider.dart';
import 'package:smart_irrigation/services/device_location_service.dart';
import 'package:smart_irrigation/services/mock_api_service.dart';
import 'package:smart_irrigation/services/notification_service.dart';
import 'package:smart_irrigation/services/service_locator.dart';
import 'package:smart_irrigation/services/settings_store.dart';

/// A backend whose plant list changes between loads the way a real one does: new objects on every
/// call (nothing is identical to what the form saw before), a plant that disappears, one that is listed twice.
class _ChangingPlantsMock extends MockApiService {
  _ChangingPlantsMock() : super(latency: Duration.zero);

  /// Ids to hide from the list (a deleted plant).
  final Set<String> hidden = {};

  /// Ids that are replaced by a new plant id, keeping the list the same length.
  final Map<String, String> renamed = {};

  /// Ids listed twice.
  final Set<String> duplicated = {};

  static Plant _copy(Plant p, {String? id}) => Plant(
        id: id ?? p.id,
        nameAr: id == null ? p.nameAr : 'نبات $id',
        nameEn: p.nameEn,
        scientificName: p.scientificName,
        moistureMin: p.moistureMin,
        moistureTarget: p.moistureTarget,
        nitrogen: p.nitrogen,
        phosphorus: p.phosphorus,
        potassium: p.potassium,
        descriptionAr: p.descriptionAr,
        kc: p.kc,
      );

  @override
  Future<Result<List<Plant>>> getPlants() async {
    final base = (await super.getPlants()).valueOrNull!;
    return Result.success([
      for (final p in base)
        if (!hidden.contains(p.id)) ...[
          _copy(p, id: renamed[p.id]),
          if (duplicated.contains(p.id)) _copy(p, id: renamed[p.id]),
        ],
    ]);
  }
}

late _ChangingPlantsMock _mock;

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _boot(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1080, 6000);
  tester.view.devicePixelRatio = 2.5;
  addTearDown(tester.view.reset);
  final locator = ServiceLocator(
    settingsStore: InMemorySettingsStore(initial: AppSettings.defaults),
    notifications: NoopNotificationService(),
    deviceLocation: FixedLocationService((latitude: 24.7136, longitude: 46.6753)),
    apiFactory: (settings, store) => _mock = _ChangingPlantsMock(),
  );
  final settings = SettingsProvider(locator);
  await settings.load();
  await tester.pumpWidget(SmartIrrigationApp(locator: locator, settings: settings, useGoogleFonts: false));
  await tester.pump();
  await _settle(tester);
}

/// Reloads the plant list the way pull-to-refresh or a server change would.
Future<void> _reloadPlants(WidgetTester tester) async {
  await tester.element(find.byType(MaterialApp)).read<PlantsProvider>().load();
  await _settle(tester);
}

Future<void> _openDropdown(WidgetTester tester, Finder dropdown) async {
  await tester.ensureVisible(dropdown);
  await tester.tap(dropdown);
  await _settle(tester);
}

Future<void> _pick(WidgetTester tester, Finder dropdown, String text) async {
  await _openDropdown(tester, dropdown);
  await tester.tap(find.text(text).last);
  await _settle(tester);
}

Future<void> _openNewZoneForm(WidgetTester tester) async {
  await tester.tap(find.text('المجموعات'));
  await _settle(tester);
  await tester.ensureVisible(find.text('مجموعة جديدة'));
  await tester.tap(find.text('مجموعة جديدة'));
  await _settle(tester);
}

Future<void> _openNewPlantForm(WidgetTester tester) async {
  await tester.tap(find.text('النباتات'));
  await _settle(tester);
  await tester.ensureVisible(find.text('نبات جديد').first);
  await tester.tap(find.text('نبات جديد').first);
  await _settle(tester);
}

void main() {
  group('dropdown helpers', () {
    test('uniqueBy keeps the first item of each key', () {
      expect(uniqueBy(['a1', 'b', 'a2'], (s) => s[0]), ['a1', 'b']);
    });

    test('validDropdownValue is null unless the value is among the options', () {
      expect(validDropdownValue('a', ['a', 'b']), 'a');
      expect(validDropdownValue('gone', ['a', 'b']), isNull);
      expect(validDropdownValue<String>(null, ['a']), isNull);
      expect(validDropdownValue('a', <String>[]), isNull);
    });
  });

  testWidgets('new plant form: the "start from a plant" dropdown survives a plant list reload', (tester) async {
    await _boot(tester);
    await _openNewPlantForm(tester);
    final dropdown = find.byType(DropdownButtonFormField<String>);
    expect(dropdown, findsOneWidget);

    await _pick(tester, dropdown, 'ثيل');
    expect(find.text('ثيل'), findsWidgets);

    // Every plant is now a new object; before the fix the selected Plant instance was no longer among the items.
    await _reloadPlants(tester);
    expect(tester.takeException(), isNull);
    // The form still works.
    await _pick(tester, dropdown, 'ياس');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('new plant form: the selected plant is deleted while the form is open', (tester) async {
    await _boot(tester);
    await _openNewPlantForm(tester);
    final dropdown = find.byType(DropdownButtonFormField<String>);
    await _pick(tester, dropdown, 'ثيل');

    _mock.hidden.add('bermuda');
    await _reloadPlants(tester);
    expect(tester.takeException(), isNull);
    // The selection fell back to nothing, and the remaining plants can still be picked.
    await _openDropdown(tester, dropdown);
    expect(find.text('ثيل'), findsNothing);
    await tester.tap(find.text('ياس').last);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('new plant form: a plant listed twice does not break the dropdown', (tester) async {
    _mock = _ChangingPlantsMock();
    await _boot(tester);
    _mock.duplicated.add('bermuda');
    await _reloadPlants(tester);
    await _openNewPlantForm(tester);
    expect(tester.takeException(), isNull);
    await _pick(tester, find.byType(DropdownButtonFormField<String>), 'ثيل');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('zone form: the selected plant is replaced by another one with the list the same length', (tester) async {
    await _boot(tester);
    await _openNewZoneForm(tester);
    final dropdown = find.widgetWithText(DropdownButtonFormField<String>, 'النبات');
    await _pick(tester, dropdown, 'ثيل — بدون Kc');

    // Same number of plants, but the chosen id is gone: the key used to stay the same, so the stale value stayed.
    _mock.renamed['bermuda'] = 'bermuda2';
    await _reloadPlants(tester);
    expect(tester.takeException(), isNull);
    await _openDropdown(tester, dropdown);
    expect(find.text('نبات bermuda2 — بدون Kc'), findsWidgets);
    await tester.tap(find.text('ياس — بدون Kc').last);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('zone form: the selected plant is deleted and a duplicate id is listed', (tester) async {
    await _boot(tester);
    await _openNewZoneForm(tester);
    final dropdown = find.widgetWithText(DropdownButtonFormField<String>, 'النبات');
    await _pick(tester, dropdown, 'ثيل — بدون Kc');

    _mock.hidden.add('bermuda');
    _mock.duplicated.add('jasmine');
    await _reloadPlants(tester);
    expect(tester.takeException(), isNull);
    await _openDropdown(tester, dropdown);
    expect(find.text('ثيل — بدون Kc'), findsNothing);
    await tester.tap(find.text('ياس — بدون Kc').last);
    await _settle(tester);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('zone form: editing a zone whose plant no longer exists opens without an assertion', (tester) async {
    await _boot(tester);
    _mock.hidden.add('bermuda'); // the main zone still points at it
    await _reloadPlants(tester);
    await tester.tap(find.byKey(const ValueKey('zone-tile-1')));
    await _settle(tester);
    await tester.tap(find.byTooltip('تعديل المجموعة'));
    await _settle(tester);
    expect(find.text('تعديل المجموعة'), findsWidgets); // the edit form is open
    expect(tester.takeException(), isNull);
    final dropdown = find.widgetWithText(DropdownButtonFormField<String>, 'النبات');
    expect(dropdown, findsOneWidget);
    await _pick(tester, dropdown, 'ياس — بدون Kc'); // and still usable
    await tester.pumpWidget(const SizedBox());
  });
}
