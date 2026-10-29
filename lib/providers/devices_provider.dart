import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/device.dart';
import '../models/irrigation_status.dart';
import '../services/service_locator.dart';

/// Devices with their sensors and pumps. A pairing code is handed to the caller once and is not kept here.
class DevicesProvider extends ChangeNotifier {
  DevicesProvider(this._locator) {
    _locator.addListener(_onApiChanged);
  }

  final ServiceLocator _locator;

  List<DeviceInfo> _devices = const [];
  List<SensorInfo> _sensors = const [];
  List<PumpInfo> _pumps = const [];
  bool _loading = false;
  bool _loaded = false;
  AppException? _error;
  bool _disposed = false;

  List<DeviceInfo> get devices => _devices;
  List<SensorInfo> get sensors => _sensors;
  List<PumpInfo> get pumps => _pumps;
  bool get loading => _loading;
  bool get loaded => _loaded;
  AppException? get error => _error;

  List<SensorInfo> sensorsOf(String deviceId) => _sensors.where((s) => s.deviceId == deviceId).toList();
  List<PumpInfo> pumpsOf(String deviceId) => _pumps.where((p) => p.deviceId == deviceId).toList();

  String deviceName(String deviceId) {
    for (final d in _devices) {
      if (d.id == deviceId) return d.name;
    }
    return deviceId;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _onApiChanged() {
    _devices = const [];
    _sensors = const [];
    _pumps = const [];
    _loaded = false;
    load();
  }

  Future<void> load({bool silent = false}) async {
    if (!silent) {
      _loading = true;
      _notify();
    }
    final api = _locator.api;
    final devices = await api.getDevices();
    final sensors = await api.getSensors();
    final pumps = await api.getPumps();
    if (_disposed || !identical(api, _locator.api)) return;
    switch (devices) {
      case Success(:final value):
        _devices = value;
        _loaded = true;
        _error = null;
      case Failure(:final error):
        _error = error;
    }
    if (sensors case Success(:final value)) _sensors = value;
    if (pumps case Success(:final value)) _pumps = value;
    _loading = false;
    _notify();
  }

  Future<Result<T>> _mutate<T>(Future<Result<T>> Function() call) async {
    final result = await call();
    if (result.isSuccess) await load();
    return result;
  }

  /// Adds a device that waits for its hardware. The returned code is for the caller to show; it is not stored.
  Future<Result<PairingCode>> createPairing(String name) => _mutate(() => _locator.api.createPairing(name));

  Future<Result<PairingCode>> renewPairing(String deviceId) => _mutate(() => _locator.api.renewPairing(deviceId));

  Future<Result<DeviceInfo>> renameDevice(String deviceId, String name) =>
      _mutate(() => _locator.api.renameDevice(deviceId, name));

  Future<Result<String>> deleteDevice(String deviceId) => _mutate(() => _locator.api.deleteDevice(deviceId));

  Future<Result<SensorInfo>> addSensor(String deviceId, String name, SensorKind kind) =>
      _mutate(() => _locator.api.createSensor(deviceId: deviceId, name: name, kind: kind));

  Future<Result<SensorInfo>> updateSensor(int sensorId, {String? name, SensorKind? kind}) =>
      _mutate(() => _locator.api.updateSensor(sensorId, name: name, kind: kind));

  Future<Result<void>> deleteSensor(int sensorId) => _mutate(() => _locator.api.deleteSensor(sensorId));

  Future<Result<PumpInfo>> addPump(String deviceId, String name, PumpType kind, double flowLpm) =>
      _mutate(() => _locator.api.createPump(deviceId: deviceId, name: name, kind: kind, flowLpm: flowLpm));

  Future<Result<PumpInfo>> updatePump(int pumpId, {String? name, double? flowLpm}) =>
      _mutate(() => _locator.api.updatePump(pumpId, name: name, flowLpm: flowLpm));

  /// The backend stops the pump before deleting it.
  Future<Result<void>> deletePump(int pumpId) => _mutate(() => _locator.api.deletePump(pumpId));

  @override
  void dispose() {
    _disposed = true;
    _locator.removeListener(_onApiChanged);
    super.dispose();
  }
}
