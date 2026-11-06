import 'package:flutter/foundation.dart';
import 'package:flutter_map/flutter_map.dart' show TileProvider;

import '../app/env_config.dart';
import '../core/http_client.dart';
import '../models/app_settings.dart';
import 'api_service.dart';
import 'device_location_service.dart';
import 'mock_api_service.dart';
import 'notification_service.dart';
import 'report_service.dart';
import 'settings_store.dart';
import '../widgets/osm_tile_provider.dart' show TileHealth;

typedef ApiFactory = IrrigationApi Function(AppSettings settings, SettingsStore store);

/// Owns the long-lived services and swaps the API implementation when the
/// mock/real switch or the base URL changes. Listeners are notified on swap.
class ServiceLocator extends ChangeNotifier {
  ServiceLocator({
    required this.settingsStore,
    required this.notifications,
    ReportService? reports,
    DeviceLocationService? deviceLocation,
    ApiFactory? apiFactory,
    this.tileProviderFactory,
  })  : reports = reports ?? ReportService(),
        deviceLocation = deviceLocation ?? GeolocatorLocationService(),
        _apiFactory = apiFactory ?? defaultApiFactory;

  final SettingsStore settingsStore;
  final NotificationService notifications;
  final ReportService reports;
  final DeviceLocationService deviceLocation;
  final ApiFactory _apiFactory;

  /// Builds the map tile provider. Null means the real OpenStreetMap one; tests pass one that needs no internet.
  final TileProvider Function(TileHealth health)? tileProviderFactory;

  IrrigationApi? _api;
  AppSettings _settings = AppSettings.defaults;

  IrrigationApi get api => _api ??= _apiFactory(_settings, settingsStore);
  AppSettings get settings => _settings;

  static IrrigationApi defaultApiFactory(AppSettings settings, SettingsStore store) {
    if (settings.mockMode) return MockApiService();
    // The same rule as the settings field shows, so the screen and the requests can never disagree.
    final baseUrl = EnvConfig.effectiveBaseUrl(settings.baseUrl);
    return ApiService(
      ApiHttpClient(baseUrl: () => baseUrl, apiKey: store.readApiKey),
    );
  }

  /// Applies new settings. The API is rebuilt only when mode or URL changed.
  void configure(AppSettings settings) {
    final rebuild = _api == null ||
        settings.mockMode != _settings.mockMode ||
        settings.baseUrl != _settings.baseUrl;
    _settings = settings;
    if (rebuild) {
      _api?.dispose();
      _api = _apiFactory(settings, settingsStore);
      notifyListeners();
    }
  }

  /// Forces a new API instance (e.g. after the API key changed).
  void rebuildApi() {
    _api?.dispose();
    _api = _apiFactory(_settings, settingsStore);
    notifyListeners();
  }

  @override
  void dispose() {
    _api?.dispose();
    super.dispose();
  }
}
