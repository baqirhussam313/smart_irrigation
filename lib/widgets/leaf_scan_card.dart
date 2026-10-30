import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../app/theme.dart';
import '../core/app_exception.dart';
import '../models/scan_result.dart';
import '../providers/plants_provider.dart';
import 'ai_advice_widgets.dart';
import 'app_snackbar.dart';
import 'glow_card.dart';

/// Leaf disease scanner: pick a photo from the camera or gallery and send it to /api/scan.
class LeafScanCard extends StatelessWidget {
  const LeafScanCard({super.key, this.picker});

  final ImagePicker? picker;

  Future<void> _pick(BuildContext context, ImageSource source) async {
    final provider = context.read<PlantsProvider>();
    final XFile? file;
    try {
      file = await (picker ?? ImagePicker()).pickImage(
        source: source,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 85,
      );
    } catch (_) {
      if (context.mounted) {
        AppSnackbar.error(
          context,
          const AppException(AppErrorType.permissionDenied, 'تعذر فتح الكاميرا أو المعرض. تحقق من الأذونات.'),
        );
      }
      return;
    }
    if (file == null) return;
    final bytes = await file.readAsBytes();
    final result = await provider.scan(bytes);
    // A refused photo is explained inside the card, not as a result; a snackbar only confirms a real diagnosis.
    if (context.mounted && result.isSuccess) {
      AppSnackbar.result(context, result, onSuccess: (r) => 'اكتمل الفحص: ${r.labelAr}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<PlantsProvider>();
    final textTheme = Theme.of(context).textTheme;
    final scan = provider.lastScan;
    return GlowCard(
      active: provider.scanning,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.document_scanner_rounded, color: AppColors.accent, size: 28),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('فحص أمراض الأوراق', style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                    Text(
                      'صوّر ورقة النبات ليتم تحليلها (JPEG/PNG حتى 5 ميغابايت)',
                      style: textTheme.bodySmall?.copyWith(color: AppColors.textSecondary),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: provider.scanning ? null : () => _pick(context, ImageSource.camera),
                  icon: const Icon(Icons.photo_camera_rounded),
                  label: const Text('الكاميرا'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: provider.scanning ? null : () => _pick(context, ImageSource.gallery),
                  icon: const Icon(Icons.photo_library_rounded),
                  label: const Text('المعرض'),
                ),
              ),
            ],
          ),
          if (provider.scanning) const AiWaitIndicator(text: 'جاري تحليل الصورة'),
          if (provider.scanError case final error?) ...[
            const SizedBox(height: 14),
            _ScanRefusal(error: error, image: provider.lastImage),
          ],
          if (scan != null) ...[
            const SizedBox(height: 14),
            _ScanResultView(result: scan, image: provider.lastImage),
          ],
        ],
      ),
    );
  }
}

/// The photo gave no diagnosis: no clear leaf, low confidence, advisor off, or a failed call.
class _ScanRefusal extends StatelessWidget {
  const _ScanRefusal({required this.error, this.image});

  final AppException error;
  final Uint8List? image;

  @override
  Widget build(BuildContext context) {
    final bytes = image;
    return Container(
      key: const ValueKey('scan-refusal'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.cardHigh,
        borderRadius: AppDecorations.radiusSmall,
        border: Border.all(color: AppColors.warning.withValues(alpha: 0.6)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (bytes != null)
            ClipRRect(
              borderRadius: AppDecorations.radiusSmall,
              child: Image.memory(bytes, width: 72, height: 72, fit: BoxFit.cover),
            ),
          if (bytes != null) const SizedBox(width: 12),
          const Icon(Icons.info_outline_rounded, color: AppColors.warning),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              advisorErrorText(error),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }
}

class _ScanResultView extends StatelessWidget {
  const _ScanResultView({required this.result, this.image});

  final ScanResult result;
  final Uint8List? image;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final color = result.healthy
        ? AppColors.accent
        : (result.severity == 'high' ? AppColors.danger : AppColors.warning);
    final bytes = image;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.cardHigh,
        borderRadius: AppDecorations.radiusSmall,
        border: Border.all(color: color.withValues(alpha: 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (bytes != null)
                ClipRRect(
                  borderRadius: AppDecorations.radiusSmall,
                  child: Image.memory(bytes, width: 72, height: 72, fit: BoxFit.cover),
                ),
              if (bytes != null) const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(result.labelAr,
                        style: textTheme.titleMedium?.copyWith(color: color, fontWeight: FontWeight.w800)),
                    Text('الثقة: ${(result.confidence * 100).round()}% · الشدة: ${result.severityAr}',
                        style: textTheme.bodySmall),
                    if (result.isMock)
                      Text('نتيجة تجريبية (نموذج محاكاة: ${result.model})',
                          style: textTheme.labelSmall?.copyWith(color: AppColors.textMuted)),
                  ],
                ),
              ),
            ],
          ),
          if (result.recommendations.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text('التوصيات', style: textTheme.labelLarge?.copyWith(color: AppColors.accent)),
            const SizedBox(height: 4),
            for (final tip in result.recommendations)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 6),
                      child: Icon(Icons.circle, size: 6, color: AppColors.accent),
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: Text(tip, style: textTheme.bodySmall)),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

}
