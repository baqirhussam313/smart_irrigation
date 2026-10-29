import '../core/json.dart';
import 'weekly_stats.dart';

/// Shown on every AI-generated text and suggestion.
const aiBannerAr = 'اقتراح من الذكاء الاصطناعي، راجع المختص قبل التطبيق';

/// Shown instead of any advisor feature when the backend has no Gemini key.
const aiDisabledAr = 'المستشار غير مفعّل';

/// Values the advisor proposes for a plant. Every field is optional and never applied without approval.
class SuggestedValues {
  const SuggestedValues({
    this.kc,
    this.moistureMin,
    this.moistureTarget,
    this.nitrogen,
    this.phosphorus,
    this.potassium,
  });

  final double? kc;
  final double? moistureMin;
  final double? moistureTarget;
  final double? nitrogen;
  final double? phosphorus;
  final double? potassium;

  bool get isEmpty =>
      kc == null &&
      moistureMin == null &&
      moistureTarget == null &&
      nitrogen == null &&
      phosphorus == null &&
      potassium == null;

  factory SuggestedValues.fromJson(Map<String, dynamic> json) => SuggestedValues(
        kc: asDoubleOrNull(json['kc']),
        moistureMin: asDoubleOrNull(json['moisture_min']),
        moistureTarget: asDoubleOrNull(json['moisture_target']),
        nitrogen: asDoubleOrNull(json['nitrogen']),
        phosphorus: asDoubleOrNull(json['phosphorus']),
        potassium: asDoubleOrNull(json['potassium']),
      );
}

enum AdviceConfidence {
  low('منخفضة'),
  medium('متوسطة'),
  high('عالية');

  const AdviceConfidence(this.labelAr);
  final String labelAr;

  static AdviceConfidence? parse(Object? value) {
    for (final c in values) {
      if (c.name == value) return c;
    }
    return null;
  }
}

/// Advice for a plant. [id] is null for a template fallback (the advisor failed), which has no suggestions.
class PlantAdvice {
  const PlantAdvice({
    this.id,
    this.plantId,
    required this.status,
    required this.summaryAr,
    required this.wateringNotesAr,
    required this.fertilizerNotesAr,
    required this.warningSignsAr,
    this.suggested,
    this.confidence,
    this.kcNoteAr,
    required this.isTemplate,
  });

  final String? id;
  final String? plantId;

  /// pending, approved, rejected, superseded or fallback.
  final String status;
  final String summaryAr;
  final String wateringNotesAr;
  final String fertilizerNotesAr;
  final String warningSignsAr;
  final SuggestedValues? suggested;
  final AdviceConfidence? confidence;
  final String? kcNoteAr;
  final bool isTemplate;

  bool get isPending => status == 'pending' && id != null;
  bool get hasSuggestions => suggested != null && !suggested!.isEmpty;

  factory PlantAdvice.fromJson(Map<String, dynamic> json) => PlantAdvice(
        id: json['id'] as String?,
        plantId: json['plant_id'] as String?,
        status: asString(json['status']),
        summaryAr: asString(json['summary_ar']),
        wateringNotesAr: asString(json['watering_notes_ar']),
        fertilizerNotesAr: asString(json['fertilizer_notes_ar']),
        warningSignsAr: asString(json['warning_signs_ar']),
        suggested: json['suggested'] is Map ? SuggestedValues.fromJson(asMap(json['suggested'])) : null,
        confidence: AdviceConfidence.parse(json['confidence']),
        kcNoteAr: json['kc_note_ar'] as String?,
        isTemplate: json['source'] == 'template',
      );
}

/// Result of approving a suggestion: what was written and what the user's own verified values kept.
class AdviceDecision {
  const AdviceDecision({required this.advice, this.applied = const [], this.skipped = const []});

  final PlantAdvice advice;
  final List<String> applied;
  final List<String> skipped;

  factory AdviceDecision.fromJson(Map<String, dynamic> json) => AdviceDecision(
        advice: PlantAdvice.fromJson(asMap(json['advice'])),
        applied: [for (final v in asList(json['applied'])) asString(v)],
        skipped: [for (final v in asList(json['skipped'])) asString(v)],
      );
}

/// Why the system acted or waited, in simple Arabic.
class AiExplanation {
  const AiExplanation({required this.zoneId, required this.textAr, required this.isTemplate, this.cached = false});

  final int zoneId;
  final String textAr;
  final bool isTemplate;
  final bool cached;

  factory AiExplanation.fromJson(Map<String, dynamic> json) => AiExplanation(
        zoneId: asInt(json['zone_id']),
        textAr: asString(json['text_ar']),
        isTemplate: json['source'] == 'template',
        cached: asBool(json['cached']),
      );
}

/// The sustainability paragraph of the PDF report. Every number in it comes from /api/summary.
class AiReportSummary {
  const AiReportSummary({required this.range, required this.textAr, required this.isTemplate});

  final StatsRange range;
  final String textAr;
  final bool isTemplate;

  factory AiReportSummary.fromJson(Map<String, dynamic> json) => AiReportSummary(
        range: StatsRange.values.firstWhere((r) => r.apiName == json['range'], orElse: () => StatsRange.daily),
        textAr: asString(json['text_ar']),
        isTemplate: json['source'] == 'template',
      );
}
