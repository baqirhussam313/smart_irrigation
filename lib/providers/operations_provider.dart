import 'package:flutter/foundation.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/operation.dart';
import '../services/file_saver.dart';
import '../services/service_locator.dart';

typedef TextFileSaver = Future<String> Function(String fileName, String content);

/// State of the operations-log screen: the filters, the loaded lines and the CSV export. Read only.
class OperationsProvider extends ChangeNotifier {
  OperationsProvider(this._locator, {TextFileSaver? saver}) : _saver = saver ?? saveTextFile;

  final ServiceLocator _locator;
  final TextFileSaver _saver;

  OperationFilter _filter = const OperationFilter();
  List<OperationEvent> _events = const [];
  AppException? _error;
  bool _loading = false;
  bool _exporting = false;
  bool _disposed = false;

  OperationFilter get filter => _filter;
  List<OperationEvent> get events => _events;
  AppException? get error => _error;
  bool get loading => _loading;
  bool get exporting => _exporting;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    _loading = true;
    _notify();
    final result = await _locator.api.getOperations(_filter);
    if (_disposed) return;
    switch (result) {
      case Success(:final value):
        _events = value;
        _error = null;
      case Failure(:final error):
        _error = error;
    }
    _loading = false;
    _notify();
  }

  Future<void> setFilter(OperationFilter next) {
    _filter = next;
    return load();
  }

  /// The lines on screen (the current filters), as a CSV file.
  Future<Result<String>> exportCsv() async {
    if (_events.isEmpty) {
      return Result.failure(const AppException(AppErrorType.validation, 'لا توجد عمليات للتصدير بهذه الفلاتر.'));
    }
    _exporting = true;
    _notify();
    try {
      final now = DateTime.now();
      final name = 'operations_${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}.csv';
      return Result.success(await _saver(name, operationsCsv(_events)));
    } catch (_) {
      return Result.failure(const AppException(AppErrorType.unknown, 'تعذّر حفظ ملف CSV على هذا الجهاز.'));
    } finally {
      _exporting = false;
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
