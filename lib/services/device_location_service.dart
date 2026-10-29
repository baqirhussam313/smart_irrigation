import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../core/app_exception.dart';
import '../core/result.dart';

/// Where the phone is, for the "use my location" button. Only a coarse position is needed.
abstract interface class DeviceLocationService {
  /// False on platforms with no location sensor (web, desktop): the button is then hidden.
  bool get supported;

  Future<Result<({double latitude, double longitude})>> current();
}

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
}

/// Used in tests: answers with a fixed position, or none at all.
class FixedLocationService implements DeviceLocationService {
  FixedLocationService([this.position]);

  final ({double latitude, double longitude})? position;

  @override
  bool get supported => position != null;

  @override
  Future<Result<({double latitude, double longitude})>> current() async => position == null
      ? Result.failure(const AppException(AppErrorType.refused, 'تحديد الموقع غير متاح.'))
      : Result.success(position!);
}
