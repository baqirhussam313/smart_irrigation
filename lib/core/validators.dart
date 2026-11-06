/// Unencrypted http:// is allowed only to this machine and to private LAN addresses: localhost, 127.x.x.x,
/// 10.x.x.x (includes the emulator's 10.0.2.2), 172.16-31.x.x and 192.168.x.x. Anything else needs https://.
/// This is the real gate: Android's network security config cannot express IP ranges, and Dart's HTTP client does not
/// consult it.
bool isLocalNetworkHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h == '::1') return true;
  if (!_isValidIpv4(h)) return false;
  final p = h.split('.').map(int.parse).toList();
  return p[0] == 127 ||
      p[0] == 10 ||
      (p[0] == 172 && p[1] >= 16 && p[1] <= 31) ||
      (p[0] == 192 && p[1] == 168);
}

/// Arabic reason when [url] would send unencrypted traffic outside the local network, or null when allowed.
String? cleartextPolicyError(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'http') return null;
  if (isLocalNetworkHost(uri.host)) return null;
  return 'http:// مسموح فقط لعنوان على الشبكة المحلية (192.168.x.x أو 10.x.x.x أو 172.16-31.x.x أو localhost). '
      'لغير ذلك استخدم https://';
}

/// Validates the backend base URL entered in Settings.
/// Returns an Arabic error message, or null when the URL is valid.
String? validateBaseUrl(String? input) {
  final text = input?.trim() ?? '';
  if (text.isEmpty) return 'أدخل عنوان الخادم.';
  final uri = Uri.tryParse(text);
  if (uri == null || !uri.hasScheme) {
    return 'العنوان يجب أن يبدأ بـ http:// أو https://';
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    return 'يُسمح فقط ببروتوكول http أو https.';
  }
  if (uri.host.isEmpty) return 'العنوان لا يحتوي على اسم خادم أو IP.';
  if (uri.userInfo.isNotEmpty) return 'لا تضع اسم مستخدم أو كلمة مرور في العنوان.';
  if (uri.hasQuery || uri.hasFragment) {
    return 'أزل علامات ? أو # من العنوان.';
  }
  if (uri.path.isNotEmpty && uri.path != '/') {
    return 'أدخل عنوان الخادم فقط بدون مسار (مثال: http://192.168.1.10:8000).';
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
    return 'رقم المنفذ غير صالح.';
  }
  if (_looksLikeIpv4(uri.host) && !_isValidIpv4(uri.host)) {
    return 'عنوان IP غير صالح.';
  }
  return cleartextPolicyError(text);
}

/// Trims spaces and the trailing slash so paths can be appended safely.
String normalizeBaseUrl(String input) {
  var text = input.trim();
  while (text.endsWith('/')) {
    text = text.substring(0, text.length - 1);
  }
  return text;
}

/// Validates the API key format before it is written to secure storage.
String? validateApiKey(String? input) {
  final text = input?.trim() ?? '';
  if (text.isEmpty) return 'أدخل مفتاح API.';
  if (text.length < 24) return 'المفتاح قصير جداً (24 حرفاً على الأقل).';
  if (text.length > 256) return 'المفتاح طويل جداً.';
  final printableAscii = RegExp(r'^[\x21-\x7E]+$');
  if (!printableAscii.hasMatch(text)) {
    return 'المفتاح يجب أن يحتوي أحرفاً إنجليزية وأرقاماً ورموزاً فقط بدون مسافات.';
  }
  return null;
}

bool _looksLikeIpv4(String host) => RegExp(r'^[0-9.]+$').hasMatch(host);

bool _isValidIpv4(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return false;
  for (final part in parts) {
    final value = int.tryParse(part);
    if (part.isEmpty || value == null || value < 0 || value > 255) return false;
  }
  return true;
}

/// Parses a decimal typed by the user. Accepts a comma and Arabic-Indic digits.
double? parseNumber(String? input) {
  var text = (input ?? '').trim().replaceAll(',', '.').replaceAll('٫', '.');
  const arabicDigits = '٠١٢٣٤٥٦٧٨٩';
  for (var i = 0; i < arabicDigits.length; i++) {
    text = text.replaceAll(arabicDigits[i], '$i');
  }
  final value = double.tryParse(text);
  return (value == null || value.isNaN || value.isInfinite) ? null : value;
}

/// Form validator for a number inside [min]..[max]. Returns an Arabic message or null.
String? validateRange(String? input, {required String label, required double min, required double max}) {
  final value = parseNumber(input);
  if (value == null) return 'أدخل $label كرقم.';
  if (value < min || value > max) return '$label يجب أن تكون بين $min و$max.';
  return null;
}
