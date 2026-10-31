import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../core/app_exception.dart';
import '../core/result.dart';

/// Where the phone is, for the "use my location" button. Only a coarse position is needed.
abstract interface class DeviceLocationService {
  /// False on platforms with no location sensor (web, desktop): the button is then hidden.
  bool get supported;

  Future<Result<({double latitude, double longitude})>> current();

  /// One fix for the "my location" button on the real map. Unlike [current] it also works in a browser (which asks
  /// its own permission, and only on localhost or HTTPS). The answer is shown on this device only: it is never
  /// stored, logged or sent anywhere, and it never changes the system location. Permission is asked here, at the
  /// press, never earlier.
  Future<Result<({double latitude, double longitude})>> locate();
}

const locationWebHint = 'على الويب يتطلب تحديد الموقع فتح الصفحة عبر localhost أو HTTPS.';

class GeolocatorLocationService implements DeviceLocationService {
  @override
  bool get supported =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

  @override
  Future<Result<({double latitude, double longitude})>> current() async {
    AppException fail(String message) => AppException(AppErrorType.refused, message);
    if (!supported) return Result.failure(fail('تحديد الموقع غير متاح على هذا الجهاز. أدخل الإحداثيات يدوياً.'));
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        return Result.failure(fail('خدمة الموقع متوقفة. فعّلها من إعدادات الجهاز أو أدخل الإحداثيات يدوياً.'));
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
        return Result.failure(fail('لم يتم السماح بالوصول إلى الموقع. أدخل الإحداثيات يدوياً.'));
      }
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.low, timeLimit: Duration(seconds: 15)),
      );
      return Result.success((latitude: position.latitude, longitude: position.longitude));
    } catch (e) {
      debugPrint('location failed: ${e.runtimeType}');
      return Result.failure(fail('تعذر تحديد الموقع. أدخل الإحداثيات يدوياً.'));
    }
  }

  @override
  Future<Result<({double latitude, double longitude})>> locate() async {
    AppException fail(String message) => AppException(AppErrorType.refused, kIsWeb ? '$message $locationWebHint' : message);
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        return Result.failure(fail('خدمة الموقع متوقفة على هذا الجهاز. فعّلها من الإعدادات ثم أعد المحاولة.'));
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.deniedForever) {
        return Result.failure(fail('إذن الموقع مرفوض نهائياً. فعّله لهذا التطبيق من إعدادات الجهاز أو المتصفح.'));
      }
      if (permission == LocationPermission.denied) {
        return Result.failure(fail('لم يتم السماح بالوصول إلى الموقع، فلا يمكن عرض موقعك على الخريطة.'));
      }
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 15)),
      );
      return Result.success((latitude: position.latitude, longitude: position.longitude));
    } on PermissionDeniedException {
      return Result.failure(fail('لم يتم السماح بالوصول إلى الموقع، فلا يمكن عرض موقعك على الخريطة.'));
    } on LocationServiceDisabledException {
      return Result.failure(fail('خدمة الموقع متوقفة على هذا الجهاز. فعّلها من الإعدادات ثم أعد المحاولة.'));
    } catch (_) {
      // Nothing is logged: not even the error text, only that it failed.
      return Result.failure(fail('تعذّر جلب موقعك الآن. تأكد من تفعيل الموقع وحاول مرة أخرى.'));
    }
  }
}

/// Used in tests: answers with a fixed position, or none at all.
class FixedLocationService implements DeviceLocationService {
  FixedLocationService([this.position, this.locateFailure]);

  final ({double latitude, double longitude})? position;

  /// When set, [locate] fails with this Arabic message (denied, disabled, failed...) instead of answering.
  final String? locateFailure;

  /// How many times the map button asked for a fix: zero until the user presses it.
  int locateCalls = 0;

  @override
  bool get supported => position != null;

  @override
  Future<Result<({double latitude, double longitude})>> current() async => position == null
      ? Result.failure(const AppException(AppErrorType.refused, 'تحديد الموقع غير متاح.'))
      : Result.success(position!);

  @override
  Future<Result<({double latitude, double longitude})>> locate() async {
    locateCalls++;
    final failure = locateFailure;
    if (failure != null || position == null) {
      return Result.failure(AppException(AppErrorType.refused, failure ?? 'تحديد الموقع غير متاح.'));
    }
    return Result.success(position!);
  }
}
