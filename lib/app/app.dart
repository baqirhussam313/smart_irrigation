import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import '../providers/advisor_provider.dart';
import '../providers/dashboard_provider.dart';
import '../providers/devices_provider.dart';
import '../providers/elements_provider.dart';
import '../providers/heatmap_provider.dart';
import '../providers/map_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/stats_provider.dart';
import '../providers/zones_provider.dart';
import '../services/service_locator.dart';
import 'routes.dart';
import 'theme.dart';

/// App root: providers, dark theme, Arabic locale and RTL direction.
class SmartIrrigationApp extends StatelessWidget {
  const SmartIrrigationApp({
    super.key,
    required this.locator,
    required this.settings,
    this.useGoogleFonts = true,
  });

  final ServiceLocator locator;
  final SettingsProvider settings;
  final bool useGoogleFonts;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ServiceLocator>.value(value: locator),
        ChangeNotifierProvider<SettingsProvider>.value(value: settings),
        ChangeNotifierProvider(
          create: (_) => DashboardProvider(locator, notificationsEnabled: () => settings.notificationsEnabled),
        ),
        ChangeNotifierProvider(create: (_) => PlantsProvider(locator)),
        ChangeNotifierProvider(create: (_) => AdvisorProvider(locator)),
        ChangeNotifierProvider(create: (_) => StatsProvider(locator)),
        ChangeNotifierProvider(create: (_) => ZonesProvider(locator)),
        ChangeNotifierProvider(create: (_) => DevicesProvider(locator)),
        ChangeNotifierProvider(create: (_) => MapProvider(locator)),
        ChangeNotifierProvider(create: (_) => ElementsProvider(locator)),
        ChangeNotifierProvider(create: (_) => HeatmapProvider(locator)),
      ],
      child: MaterialApp(
        title: 'نظام الري الذكي',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.dark(useGoogleFonts: useGoogleFonts),
        darkTheme: AppTheme.dark(useGoogleFonts: useGoogleFonts),
        themeMode: ThemeMode.dark,
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar'), Locale('en')],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        builder: (context, child) => Directionality(
          textDirection: TextDirection.rtl,
          child: child ?? const SizedBox.shrink(),
        ),
        initialRoute: AppRoutes.home,
        routes: AppRoutes.routes,
      ),
    );
  }
}
