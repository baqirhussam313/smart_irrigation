import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../core/app_exception.dart';
import '../core/result.dart';

/// Arabic snackbars for success and failure.
abstract final class AppSnackbar {
  static void success(BuildContext context, String message) =>
      _show(context, message, Icons.check_circle_rounded, AppColors.accent);

  static void error(BuildContext context, AppException error) => _show(
        context,
        error.message,
        error.type == AppErrorType.refused ? Icons.shield_rounded : Icons.error_rounded,
        error.type == AppErrorType.refused ? AppColors.warning : AppColors.danger,
      );

  /// Shows the right snackbar for a [Result]; [onSuccess] picks the success text.
  static void result<T>(BuildContext context, Result<T> result, {String Function(T value)? onSuccess}) {
    switch (result) {
      case Success(:final value):
        final text = onSuccess?.call(value);
        if (text != null && text.isNotEmpty) success(context, text);
      case Failure(:final error):
        AppSnackbar.error(context, error);
    }
  }

  static void _show(BuildContext context, String message, IconData icon, Color color) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 4),
          shape: RoundedRectangleBorder(
            borderRadius: AppDecorations.radiusSmall,
            side: BorderSide(color: color.withValues(alpha: 0.6)),
          ),
          content: Row(
            children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text(message)),
            ],
          ),
        ),
      );
  }
}
