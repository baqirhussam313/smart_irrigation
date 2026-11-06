import '../core/csv.dart';
import '../core/json.dart';

String _two(int v) => v.toString().padLeft(2, '0');

/// Local time as "2026-11-06 14:05:09" (a spreadsheet reads it as a date and time).
String operationTime(DateTime ts) {
  final t = ts.toLocal();
  return '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';
}

/// The operations log as CSV. Every cell goes through [toCsv], so a message or a zone name that starts with
/// = + - @ can never run as a formula. Only what the screen shows: no IP, key, token or coordinate exists here.
String operationsCsv(List<OperationEvent> events) => toCsv(
      const ['الوقت', 'المجموعة', 'النوع', 'العملية', 'النتيجة', 'المنفّذ', 'الوصف'],
      [
        for (final e in events)
          [operationTime(e.ts), e.zoneName ?? 'كل المجموعات', e.kind.labelAr, e.action, e.result, e.actorAr, e.messageAr],
      ],
    );

/// What kind of operation a log line is. The same values the server filters on.
enum OperationKind {
  pump('pump', 'مضخة'),
  mode('mode', 'وضع الري'),
  decision('decision', 'قرار'),
  alert('alert', 'تنبيه');

  const OperationKind(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;

  static OperationKind fromApi(Object? v) =>
      OperationKind.values.firstWhere((k) => k.apiName == v, orElse: () => OperationKind.decision);
}

const Map<String, String> kOperationActorAr = {
  'user': 'المستخدم',
  'system': 'النظام',
  'ai': 'الذكاء الاصطناعي',
  'device': 'الجهاز',
};

/// One line of the operations log (GET /api/operations). It never carries an IP address, a key or a coordinate.
class OperationEvent {
  const OperationEvent({
    required this.ts,
    required this.kind,
    required this.action,
    required this.result,
    required this.actor,
    required this.messageAr,
    this.zoneId,
    this.zoneName,
  });

  final DateTime ts;
  final int? zoneId;
  final String? zoneName;
  final OperationKind kind;
  final String action;
  final String result;
  final String actor;
  final String messageAr;

  String get actorAr => kOperationActorAr[actor] ?? actor;

  factory OperationEvent.fromJson(Map<String, dynamic> json) => OperationEvent(
        ts: asDateOrNull(json['ts']) ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        zoneId: asIntOrNull(json['zone_id']),
        zoneName: json['zone_name'] is String ? json['zone_name'] as String : null,
        kind: OperationKind.fromApi(json['kind']),
        action: asString(json['action']),
        result: asString(json['result']),
        actor: asString(json['actor'], 'system'),
        messageAr: asString(json['message_ar']),
      );
}

/// The filters of the log screen. Dates are local days, both inclusive.
class OperationFilter {
  const OperationFilter({this.zoneId, this.kind, this.since, this.until, this.limit = 200});

  final int? zoneId;
  final OperationKind? kind;
  final DateTime? since;
  final DateTime? until;
  final int limit;

  static String _day(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Map<String, String> toQuery() => {
        if (zoneId != null) 'zone_id': '$zoneId',
        if (kind != null) 'kind': kind!.apiName,
        if (since != null) 'since': _day(since!),
        if (until != null) 'until': _day(until!),
        'limit': '$limit',
      };

  /// The same test the server applies, for the in-app mock.
  bool matches(OperationEvent e) {
    if (zoneId != null && e.zoneId != zoneId) return false;
    if (kind != null && e.kind != kind) return false;
    final local = e.ts.toLocal();
    final day = DateTime(local.year, local.month, local.day);
    if (since != null && day.isBefore(DateTime(since!.year, since!.month, since!.day))) return false;
    if (until != null && day.isAfter(DateTime(until!.year, until!.month, until!.day))) return false;
    return true;
  }

  OperationFilter copyWith({
    int? Function()? zoneId,
    OperationKind? Function()? kind,
    DateTime? Function()? since,
    DateTime? Function()? until,
  }) =>
      OperationFilter(
        zoneId: zoneId == null ? this.zoneId : zoneId(),
        kind: kind == null ? this.kind : kind(),
        since: since == null ? this.since : since(),
        until: until == null ? this.until : until(),
        limit: limit,
      );
}
