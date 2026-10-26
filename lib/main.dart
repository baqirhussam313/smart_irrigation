import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import 'app/app.dart';
import 'providers/settings_provider.dart';
import 'services/notification_service.dart';
import 'services/service_locator.dart';
import 'services/settings_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Tajawal is bundled in assets/fonts; runtime fetching is only a fallback.
  GoogleFonts.config.allowRuntimeFetching = true;

  final notifications = LocalNotificationService();
  await notifications.init();

  final locator = ServiceLocator(
    settingsStore: PersistentSettingsStore(),
    notifications: notifications,
  );
  final settings = SettingsProvider(locator);
  await settings.load();

  runApp(SmartIrrigationApp(locator: locator, settings: settings));
}
