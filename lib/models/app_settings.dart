import '../app/env_config.dart';

/// User preferences persisted with shared_preferences.
/// The API key is not part of this object; it lives in secure storage only.
class AppSettings {
  const AppSettings({
    required this.baseUrl,
    required this.mockMode,
    required this.notificationsEnabled,
    required this.weatherSyncEnabled,
  });

  final String baseUrl;
  final bool mockMode;
  final bool notificationsEnabled;
  final bool weatherSyncEnabled;

  static AppSettings get defaults => AppSettings(
        baseUrl: EnvConfig.defaultBaseUrl,
        mockMode: EnvConfig.defaultMockMode,
        notificationsEnabled: false,
        weatherSyncEnabled: true,
      );

  AppSettings copyWith({
    String? baseUrl,
    bool? mockMode,
    bool? notificationsEnabled,
    bool? weatherSyncEnabled,
  }) =>
      AppSettings(
        baseUrl: baseUrl ?? this.baseUrl,
        mockMode: mockMode ?? this.mockMode,
        notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
        weatherSyncEnabled: weatherSyncEnabled ?? this.weatherSyncEnabled,
      );
}
