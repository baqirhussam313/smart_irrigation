/// Lenient JSON readers: backend numbers may arrive as int or double.
double asDouble(Object? value, [double fallback = 0]) =>
    value is num ? value.toDouble() : fallback;

double? asDoubleOrNull(Object? value) => value is num ? value.toDouble() : null;

int asInt(Object? value, [int fallback = 0]) =>
    value is num ? value.toInt() : fallback;

int? asIntOrNull(Object? value) => value is num ? value.toInt() : null;

String asString(Object? value, [String fallback = '']) =>
    value is String ? value : fallback;

bool asBool(Object? value, [bool fallback = false]) =>
    value is bool ? value : fallback;

DateTime? asDateOrNull(Object? value) =>
    value is String ? DateTime.tryParse(value)?.toLocal() : null;

Map<String, dynamic> asMap(Object? value) =>
    value is Map<String, dynamic> ? value : <String, dynamic>{};

List<dynamic> asList(Object? value) => value is List ? value : const [];
