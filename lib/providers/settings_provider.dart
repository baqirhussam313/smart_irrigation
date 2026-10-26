import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../core/validators.dart';
import '../models/app_settings.dart';
import '../models/irrigation_status.dart';
import '../services/service_locator.dart';

/// Settings screen state: connection, API key, toggles and system actions.
class SettingsProvider extends ChangeNotifier {
  SettingsProvider(this._locator);

  final ServiceLocator _locator;

  AppSettings _settings = AppSettings.defaults;
  bool _loaded = false;
  bool _hasApiKey = false;
  bool _busy = false;

  AppSettings get settings => _settings;
  bool get loaded => _loaded;
  bool get hasApiKey => _hasApiKey;
  bool get busy => _busy;
  bool get mockMode => _settings.mockMode;
  bool get notificationsEnabled => _settings.notificationsEnabled;

  Future<void> load() async {
    _settings = await _locator.settingsStore.load();
    final key = await _locator.settingsStore.readApiKey();
    _hasApiKey = key != null && key.isNotEmpty;
    _locator.configure(_settings);
    _loaded = true;
    notifyListeners();
  }

  Future<void> _persist(AppSettings next) async {
    _settings = next;
    await _locator.settingsStore.save(next);
    _locator.configure(next);
    notifyListeners();
  }

  Future<Result<String>> saveBaseUrl(String input) async {
    final error = validateBaseUrl(input);
    if (error != null) {
      return Result.failure(AppException(AppErrorType.validation, error));
    }
    await _persist(_settings.copyWith(baseUrl: normalizeBaseUrl(input)));
    return const Result.success('تم حفظ عنوان الخادم.');
  }

  Future<void> setMockMode(bool mock) => _persist(_settings.copyWith(mockMode: mock));

  Future<Result<String>> saveApiKey(String input) async {
    final error = validateApiKey(input);
    if (error != null) {
      return Result.failure(AppException(AppErrorType.validation, error));
    }
    try {
      await _locator.settingsStore.writeApiKey(input.trim());
    } catch (_) {
      return Result.failure(const AppException(AppErrorType.unknown, 'تعذر حفظ المفتاح في التخزين الآمن.'));
    }
    _hasApiKey = true;
    _locator.rebuildApi();
    notifyListeners();
    return const Result.success('تم حفظ مفتاح API في التخزين الآمن.');
  }

  Future<Result<String>> clearApiKey() async {
    try {
      await _locator.settingsStore.writeApiKey(null);
    } catch (_) {
      return Result.failure(const AppException(AppErrorType.unknown, 'تعذر حذف المفتاح.'));
    }
    _hasApiKey = false;
    _locator.rebuildApi();
    notifyListeners();
    return const Result.success('تم حذف مفتاح API من الجهاز.');
  }

  /// Turning notifications on asks for POST_NOTIFICATIONS (Android 13+) first.
  Future<Result<String>> setNotifications(bool enabled) async {
    if (enabled) {
      final granted = await _locator.notifications.requestPermission();
      if (!granted) {
        return Result.failure(const AppException(
          AppErrorType.permissionDenied,
          'لم يتم منح إذن الإشعارات. فعّله من إعدادات الهاتف.',
        ));
      }
    }
    await _persist(_settings.copyWith(notificationsEnabled: enabled));
    return Result.success(enabled ? 'تم تفعيل الإشعارات.' : 'تم إيقاف الإشعارات.');
  }

  /// Weather auto-sync is stored locally and applied on the backend.
  Future<Result<String>> setWeatherSync(bool enabled) async {
    final previous = _settings;
    _settings = _settings.copyWith(weatherSyncEnabled: enabled);
    notifyListeners();
    final result = await _locator.api.setWeatherSync(enabled);
    switch (result) {
      case Success(:final value):
        await _persist(_settings);
        return Result.success(value.message);
      case Failure(:final error):
        _settings = previous;
        notifyListeners();
        return Result.failure(error);
    }
  }

  Future<Result<String>> testConnection() async {
    return _run(() async {
      final health = await _locator.api.checkHealth();
      if (health case Failure(:final error)) return Result.failure(error);
      final status = await _locator.api.getStatus();
      return status.map(
        (s) => mockMode
            ? 'وضع المحاكاة يعمل بشكل سليم.'
            : 'تم الاتصال بالخادم بنجاح (وضع الجهاز: ${s.mode == 'mock' ? 'محاكاة' : 'حقيقي'}).',
      );
    });
  }

  Future<Result<CommandResult>> syncSystem() => _run(() => _locator.api.syncSystem());

  Future<Result<CommandResult>> rebootHardware() => _run(() => _locator.api.rebootHardware());

  Future<Result<T>> _run<T>(Future<Result<T>> Function() action) async {
    _busy = true;
    notifyListeners();
    try {
      return await action();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }
}
