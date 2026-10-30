import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/app_exception.dart';
import '../providers/dashboard_provider.dart';
import '../providers/map_provider.dart';
import '../providers/plants_provider.dart';
import '../providers/stats_provider.dart';
import '../providers/zones_provider.dart';
import '../screens/dashboard_screen.dart';
import '../screens/map_screen.dart';
import '../screens/plants_screen.dart';
import '../screens/settings_screen.dart';
import '../screens/statistics_screen.dart';
import '../screens/zones_screen.dart';
import 'app_snackbar.dart';

/// Root shell with the bottom navigation bar. Pauses polling in the background
/// and shows a one-time Arabic snackbar when the connection drops.
class BottomNavShell extends StatefulWidget {
  const BottomNavShell({super.key});

  @override
  State<BottomNavShell> createState() => _BottomNavShellState();
}

class _BottomNavShellState extends State<BottomNavShell> with WidgetsBindingObserver {
  static const int _mapTab = 2;
  int _index = 0;
  late final DashboardProvider _dashboard;
  late final MapProvider _map;

  static const _destinations = [
    NavigationDestination(icon: Icon(Icons.dashboard_outlined), selectedIcon: Icon(Icons.dashboard_rounded), label: 'الرئيسية'),
    NavigationDestination(icon: Icon(Icons.grid_view_outlined), selectedIcon: Icon(Icons.grid_view_rounded), label: 'المجموعات'),
    NavigationDestination(icon: Icon(Icons.map_outlined), selectedIcon: Icon(Icons.map_rounded), label: 'الخريطة'),
    NavigationDestination(icon: Icon(Icons.eco_outlined), selectedIcon: Icon(Icons.eco_rounded), label: 'النباتات'),
    NavigationDestination(icon: Icon(Icons.bar_chart_outlined), selectedIcon: Icon(Icons.bar_chart_rounded), label: 'الإحصائيات'),
    NavigationDestination(icon: Icon(Icons.settings_outlined), selectedIcon: Icon(Icons.settings_rounded), label: 'الإعدادات'),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _dashboard = context.read<DashboardProvider>();
    _map = context.read<MapProvider>();
    _dashboard.errorEvents.addListener(_onError);
    // Start after the first frame: refreshing notifies listeners, which is not
    // allowed while the tree is still being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _dashboard.startPolling();
      context.read<PlantsProvider>().load();
      context.read<ZonesProvider>().load();
      context.read<StatsProvider>().load();
    });
  }

  void _onError() {
    final AppException? error = _dashboard.errorEvents.value;
    if (error != null && mounted) AppSnackbar.error(context, error);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _dashboard.startPolling();
      if (_index == _mapTab) _map.startPolling();
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _dashboard.stopPolling();
      _map.stopPolling();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dashboard.errorEvents.removeListener(_onError);
    _dashboard.stopPolling();
    _map.stopPolling();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: IndexedStack(
          index: _index,
          children: const [DashboardScreen(), ZonesScreen(), MapScreen(), PlantsScreen(), StatisticsScreen(), SettingsScreen()],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        destinations: _destinations,
        onDestinationSelected: (i) {
          setState(() => _index = i);
          // The map refreshes on its own only while its tab is showing.
          if (i == _mapTab) {
            _map.startPolling();
          } else {
            _map.stopPolling();
          }
          if (i == 4) context.read<StatsProvider>().load();
          if (i == 1) context.read<ZonesProvider>().load();
          if (i == 3 && context.read<PlantsProvider>().plants.isEmpty) context.read<PlantsProvider>().load();
        },
      ),
    );
  }
}
