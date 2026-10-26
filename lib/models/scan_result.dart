import '../core/json.dart';

/// Leaf disease diagnosis returned by POST /api/scan.
class ScanResult {
  const ScanResult({
    required this.diagnosisId,
    required this.label,
    required this.labelAr,
    required this.confidence,
    required this.severity,
    required this.healthy,
    required this.recommendations,
    required this.model,
    required this.isMock,
    required this.analyzedAt,
    this.plantId,
  });

  final String diagnosisId;
  final String label;
  final String labelAr;
  final double confidence;
  final String severity;
  final bool healthy;
  final List<String> recommendations;
  final String? plantId;
  final String model;
  final bool isMock;
  final DateTime analyzedAt;

  String get severityAr => switch (severity) {
        'none' => 'لا توجد إصابة',
        'low' => 'منخفضة',
        'medium' => 'متوسطة',
        'high' => 'عالية',
        _ => severity,
      };

  factory ScanResult.fromJson(Map<String, dynamic> json) => ScanResult(
        diagnosisId: asString(json['diagnosis_id']),
        label: asString(json['label']),
        labelAr: asString(json['label_ar']),
        confidence: asDouble(json['confidence']),
        severity: asString(json['severity'], 'none'),
        healthy: asBool(json['healthy']),
        recommendations: asList(json['recommendations_ar']).whereType<String>().toList(),
        plantId: json['plant_id'] as String?,
        model: asString(json['model']),
        isMock: asBool(json['is_mock'], true),
        analyzedAt: asDateOrNull(json['analyzed_at']) ?? DateTime.now(),
      );
}
