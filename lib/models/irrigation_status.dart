import '../core/json.dart';
import 'device_status.dart';

enum PumpType {
  water('water', 'مضخة المياه'),
  fertilizer('fertilizer', 'مضخة السماد');

  const PumpType(this.apiName, this.labelAr);

  final String apiName;
  final String labelAr;
}

/// Live state of one pump including its safety counters.
class PumpState {
  const PumpState({
    required this.pump,
    required this.running,
    required this.runSeconds,
    required this.remainingSeconds,
    required this.maxRunSeconds,
    required this.cooldownSeconds,
    required this.cooldownRemainingSeconds,
    required this.dailyUsedLiters,
    required this.dailyCapLiters,
    required this.flowLitersPerMinute,
    this.startedAt,
    this.lastStopReason,
  });

  final PumpType pump;
  final bool running;
  final DateTime? startedAt;
  final int runSeconds;
  final int remainingSeconds;
  final int maxRunSeconds;
  final int cooldownSeconds;
  final int cooldownRemainingSeconds;
  final double dailyUsedLiters;
  final double dailyCapLiters;
  final double flowLitersPerMinute;
  final String? lastStopReason;

  bool get inCooldown => !running && cooldownRemainingSeconds > 0;
  bool get capReached => dailyUsedLiters >= dailyCapLiters - 0.05;
  double get dailyUsageRatio =>
      dailyCapLiters <= 0 ? 0 : (dailyUsedLiters / dailyCapLiters).clamp(0, 1).toDouble();

  factory PumpState.fromJson(PumpType pump, Map<String, dynamic> json) => PumpState(
        pump: pump,
        running: asBool(json['running']),
        startedAt: asDateOrNull(json['started_at']),
        runSeconds: asInt(json['run_seconds']),
        remainingSeconds: asInt(json['remaining_seconds']),
        maxRunSeconds: asInt(json['max_run_seconds']),
        cooldownSeconds: asInt(json['cooldown_seconds']),
        cooldownRemainingSeconds: asInt(json['cooldown_remaining_seconds']),
        dailyUsedLiters: asDouble(json['daily_used_liters']),
        dailyCapLiters: asDouble(json['daily_cap_liters']),
        flowLitersPerMinute: asDouble(json['flow_liters_per_minute']),
        lastStopReason: json['last_stop_reason'] as String?,
      );
}

class AiDecision {
  const AiDecision({required this.text, required this.code, this.at});

  final String text;
  final String code;
  final DateTime? at;

  factory AiDecision.fromJson(Map<String, dynamic> json) => AiDecision(
        text: asString(json['text']),
        code: asString(json['code']),
        at: asDateOrNull(json['at']),
      );
}

/// Snapshot returned by GET /api/status.
class IrrigationStatus {
  const IrrigationStatus({
    required this.mode,
    required this.autoMode,
    required this.weatherSync,
    required this.activePlantId,
    required this.device,
    required this.water,
    required this.fertilizer,
    required this.waterSavedLiters,
    required this.baselineDailyLiters,
    required this.aiDecision,
    required this.activeAlerts,
    required this.serverTime,
    this.scenario,
  });

  final String mode;
  final bool autoMode;
  final bool weatherSync;
  final String activePlantId;
  final DeviceStatus device;
  final PumpState water;
  final PumpState fertilizer;
  final double waterSavedLiters;
  final double baselineDailyLiters;
  final AiDecision aiDecision;
  final int activeAlerts;
  final String? scenario;
  final DateTime serverTime;

  PumpState pump(PumpType type) => type == PumpType.water ? water : fertilizer;

  factory IrrigationStatus.fromJson(Map<String, dynamic> json) {
    final pumps = asMap(json['pumps']);
    return IrrigationStatus(
      mode: asString(json['mode'], 'mock'),
      autoMode: asBool(json['auto_mode']),
      weatherSync: asBool(json['weather_sync'], true),
      activePlantId: asString(json['active_plant_id']),
      device: DeviceStatus.fromJson(asMap(json['device'])),
      water: PumpState.fromJson(PumpType.water, asMap(pumps['water'])),
      fertilizer: PumpState.fromJson(PumpType.fertilizer, asMap(pumps['fertilizer'])),
      waterSavedLiters: asDouble(json['water_saved_liters']),
      baselineDailyLiters: asDouble(json['baseline_daily_liters'], 240),
      aiDecision: AiDecision.fromJson(asMap(json['ai_decision'])),
      activeAlerts: asInt(json['active_alerts']),
      scenario: json['scenario'] as String?,
      serverTime: asDateOrNull(json['server_time']) ?? DateTime.now(),
    );
  }
}

/// Result of a control command: a confirmation message plus the new status.
class CommandResult {
  const CommandResult({required this.message, required this.status});

  final String message;
  final IrrigationStatus status;

  factory CommandResult.fromJson(Map<String, dynamic> json) => CommandResult(
        message: asString(json['message_ar']),
        status: IrrigationStatus.fromJson(asMap(json['status'])),
      );
}
