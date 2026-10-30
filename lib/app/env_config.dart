/// Static app configuration. Contains no secrets: the API key lives only in
/// flutter_secure_storage and is entered once in Settings.
abstract final class EnvConfig {
  /// Android emulator alias for the host machine.
  static const String emulatorBaseUrl = 'http://10.0.2.2:8000';

  /// Optional build-time override:
  /// `flutter run --dart-define=API_BASE_URL=http://192.168.1.10:8000`
  static const String _baseUrlOverride = String.fromEnvironment('API_BASE_URL');

  static String get defaultBaseUrl =>
      _baseUrlOverride.isNotEmpty ? _baseUrlOverride : emulatorBaseUrl;

  /// Mock mode works with no backend at all; it is the default for demos.
  static const bool defaultMockMode = true;

  static const Duration requestTimeout = Duration(seconds: 8);

  /// One Gemini attempt on the server may take this long (GEMINI_TIMEOUT_SECONDS, default 20).
  static const int aiAttemptSeconds = 20;

  /// The app waits longer than the server's attempt, so a slow answer is not cut off first. Used only by AI routes.
  static const Duration aiRequestTimeout = Duration(seconds: aiAttemptSeconds + 10);
  static const Duration pollInterval = Duration(seconds: 5);
  static const int maxUploadBytes = 5 * 1024 * 1024;
  static const String appVersion = '1.0.0';
}

/// Keys used for shared_preferences / secure storage.
abstract final class StorageKeys {
  static const String baseUrl = 'base_url';
  static const String mockMode = 'mock_mode';
  static const String notifications = 'notifications_enabled';
  static const String weatherSync = 'weather_sync_enabled';
  static const String apiKey = 'api_key';
}
