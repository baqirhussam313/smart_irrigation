/// Error categories the UI can react to.
enum AppErrorType {
  network,
  timeout,
  unauthorized,
  refused,
  validation,
  notFound,
  rateLimited,
  server,
  missingApiKey,
  invalidResponse,
  permissionDenied,
  unknown,
}

/// A failure with an Arabic message that is safe to show to the user.
class AppException implements Exception {
  const AppException(
    this.type,
    this.message, {
    this.code,
    this.statusCode,
    this.retryAfterSeconds,
  });

  final AppErrorType type;
  final String message;
  final String? code;
  final int? statusCode;
  final int? retryAfterSeconds;

  factory AppException.network() => const AppException(
        AppErrorType.network,
        'تعذر الاتصال بالخادم. تحقق من الشبكة وعنوان الخادم في الإعدادات.',
      );

  factory AppException.timeout([int seconds = 8]) => AppException(
        AppErrorType.timeout,
        'انتهت مهلة الاتصال بالخادم ($seconds ثانية). تحقق من عنوان الخادم في الإعدادات '
        '(على الويب: http://127.0.0.1:8000، وعلى محاكي أندرويد: http://10.0.2.2:8000) وأن الخادم يعمل، ثم حاول مرة أخرى.',
      );

  factory AppException.missingApiKey() => const AppException(
        AppErrorType.missingApiKey,
        'يرجى إدخال مفتاح API في الإعدادات أولاً.',
      );

  factory AppException.invalidResponse() => const AppException(
        AppErrorType.invalidResponse,
        'استجابة غير متوقعة من الخادم.',
      );

  factory AppException.unknown() => const AppException(
        AppErrorType.unknown,
        'حدث خطأ غير متوقع. حاول مرة أخرى.',
      );

  /// Builds an exception from the backend error envelope
  /// `{"error": {"code": ..., "message": ..., "retry_after_seconds": ...}}`.
  factory AppException.fromResponse(int statusCode, Object? body) {
    String? code;
    String? message;
    int? retryAfter;
    if (body is Map && body['error'] is Map) {
      final error = body['error'] as Map;
      code = error['code'] as String?;
      message = error['message'] as String?;
      final retry = error['retry_after_seconds'];
      if (retry is num) retryAfter = retry.toInt();
    }
    final type = switch (statusCode) {
      401 || 403 => AppErrorType.unauthorized,
      404 => AppErrorType.notFound,
      409 => AppErrorType.refused,
      400 || 413 || 415 || 422 => AppErrorType.validation,
      429 => AppErrorType.rateLimited,
      >= 500 => AppErrorType.server,
      _ => AppErrorType.unknown,
    };
    final fallback = switch (type) {
      AppErrorType.unauthorized => 'مفتاح API غير صحيح. تحقق منه في الإعدادات.',
      AppErrorType.notFound => 'العنصر المطلوب غير موجود.',
      AppErrorType.refused => 'تم رفض الأمر من نظام الأمان.',
      AppErrorType.validation => 'البيانات المرسلة غير صالحة.',
      AppErrorType.rateLimited => 'طلبات كثيرة جداً، حاول بعد دقيقة.',
      AppErrorType.server => 'حدث خطأ في الخادم، حاول لاحقاً.',
      _ => 'حدث خطأ غير متوقع (رمز $statusCode).',
    };
    return AppException(
      type,
      (message == null || message.isEmpty) ? fallback : message,
      code: code,
      statusCode: statusCode,
      retryAfterSeconds: retryAfter,
    );
  }

  bool get isConnectivity =>
      type == AppErrorType.network || type == AppErrorType.timeout;

  @override
  String toString() => 'AppException($type, $code, $statusCode)';
}
