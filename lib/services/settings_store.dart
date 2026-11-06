import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app/env_config.dart';
import '../models/app_settings.dart';

/// Persistence for preferences (shared_preferences) and the API key (secure storage).
abstract interface class SettingsStore {
  Future<AppSettings> load();
  Future<void> save(AppSettings settings);
  Future<String?> readApiKey();
  Future<void> writeApiKey(String? key);
}

class PersistentSettingsStore implements SettingsStore {
  PersistentSettingsStore({FlutterSecureStorage? secureStorage})
      : _secure = secureStorage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _secure;
  String? _cachedKey;
  bool _keyLoaded = false;

  @override
  Future<AppSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final defaults = AppSettings.defaults;
    return AppSettings(
      baseUrl: EnvConfig.effectiveBaseUrl(prefs.getString(StorageKeys.baseUrl)),
      mockMode: prefs.getBool(StorageKeys.mockMode) ?? defaults.mockMode,
      notificationsEnabled: prefs.getBool(StorageKeys.notifications) ?? defaults.notificationsEnabled,
      weatherSyncEnabled: prefs.getBool(StorageKeys.weatherSync) ?? defaults.weatherSyncEnabled,
    );
  }

  @override
  Future<void> save(AppSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(StorageKeys.baseUrl, settings.baseUrl);
    await prefs.setBool(StorageKeys.mockMode, settings.mockMode);
    await prefs.setBool(StorageKeys.notifications, settings.notificationsEnabled);
    await prefs.setBool(StorageKeys.weatherSync, settings.weatherSyncEnabled);
  }

  @override
  Future<String?> readApiKey() async {
    if (_keyLoaded) return _cachedKey;
    try {
      _cachedKey = await _secure.read(key: StorageKeys.apiKey);
    } catch (e) {
      debugPrint('secure storage read failed: ${e.runtimeType}');
      _cachedKey = null;
    }
    _keyLoaded = true;
    return _cachedKey;
  }

  @override
  Future<void> writeApiKey(String? key) async {
    if (key == null || key.isEmpty) {
      await _secure.delete(key: StorageKeys.apiKey);
    } else {
      await _secure.write(key: StorageKeys.apiKey, value: key);
    }
    _cachedKey = (key == null || key.isEmpty) ? null : key;
    _keyLoaded = true;
  }
}

/// Non-persistent store used by widget tests.
class InMemorySettingsStore implements SettingsStore {
  InMemorySettingsStore({AppSettings? initial, this._apiKey})
      : _settings = initial ?? AppSettings.defaults;

  AppSettings _settings;
  String? _apiKey;

  @override
  Future<AppSettings> load() async => _settings;

  @override
  Future<void> save(AppSettings settings) async => _settings = settings;

  @override
  Future<String?> readApiKey() async => _apiKey;

  @override
  Future<void> writeApiKey(String? key) async => _apiKey = (key == null || key.isEmpty) ? null : key;
}
