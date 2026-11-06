import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../core/app_exception.dart';
import '../core/result.dart';
import '../models/ai_advice.dart';
import '../models/plant.dart';
import '../models/weekly_stats.dart';
import 'report_map.dart';

/// Builds the Arabic "Sustainability Report" PDF and hands it to the OS share/print sheet.
class ReportService {
  ReportService({AssetBundle? bundle}) : _bundle = bundle ?? rootBundle;

  final AssetBundle _bundle;

  static const _green = PdfColor.fromInt(0xFF1B7F12);
  static const _lightGreen = PdfColor.fromInt(0xFFE8F8E4);
  static const _grey = PdfColor.fromInt(0xFF666666);

  String fileName(DateTime now) =>
      'sustainability_report_${now.year}${_two(now.month)}${_two(now.day)}_${_two(now.hour)}${_two(now.minute)}.pdf';

  static String _two(int v) => v.toString().padLeft(2, '0');

  static String _num(double v, [int digits = 1]) =>
      v.toStringAsFixed(digits).replaceAll(RegExp(r'\.0+$'), '');

  Future<Result<Uint8List>> build({
    required WeeklyStats stats,
    Plant? plant,
    required bool mockMode,
    AiReportSummary? summary,
    DateTime? now,
    ReportMapData? maps,
    @visibleForTesting bool compress = true,
  }) async {
    try {
      final at = now ?? DateTime.now();
      final regularData = await _bundle.load('assets/fonts/Tajawal-Regular.ttf');
      final regular = pw.Font.ttf(regularData);
      final bold = pw.Font.ttf(await _bundle.load('assets/fonts/Tajawal-Bold.ttf'));
      final doc = pw.Document(
        title: 'تقرير الاستدامة - نظام الري الذكي المستدام',
        author: 'Smart Irrigation System',
        compress: compress,
      );
      // The land maps are drawn from the user's own data only (see report_map.dart): no map tile ever enters the PDF.
      final mapWidgets = maps == null
          ? const <pw.Widget>[]
          : ReportMapBuilder(sectionTitle: _sectionTitle, pdf: doc.document, fontData: regularData).build(maps);
      doc.addPage(
        pw.MultiPage(
          pageFormat: PdfPageFormat.a4,
          textDirection: pw.TextDirection.rtl,
          theme: pw.ThemeData.withFont(base: regular, bold: bold),
          margin: const pw.EdgeInsets.all(32),
          header: (context) => _header(at),
          footer: (context) => pw.Align(
            alignment: pw.Alignment.centerLeft,
            child: pw.Text(
              'صفحة ${context.pageNumber} من ${context.pagesCount}',
              style: const pw.TextStyle(fontSize: 9, color: _grey),
            ),
          ),
          build: (context) => [
            _intro(stats, plant, mockMode),
            pw.SizedBox(height: 16),
            if (summary != null) ...[
              _sectionTitle('ملخص الاستدامة'),
              pw.SizedBox(height: 6),
              pw.Text(summary.textAr),
              pw.SizedBox(height: 4),
              pw.Text(
                summary.isTemplate ? 'نص آلي ثابت مبني على أرقام التقرير.' : aiBannerAr,
                style: const pw.TextStyle(fontSize: 9, color: _grey),
              ),
              pw.SizedBox(height: 16),
            ],
            _summaryTable(stats),
            pw.SizedBox(height: 18),
            _sectionTitle('استهلاك المياه (لتر) — ${stats.range.labelAr}'),
            pw.SizedBox(height: 8),
            _barChart(stats.points),
            pw.SizedBox(height: 18),
            _sectionTitle('بيانات الرسم البياني'),
            pw.SizedBox(height: 8),
            _dataTable(stats.points),
            pw.SizedBox(height: 18),
            _sectionTitle('جودة التربة والتسميد'),
            pw.SizedBox(height: 8),
            _soilTable(stats, plant),
            pw.SizedBox(height: 16),
            pw.Text(
              'خط الأساس: جدول ري ثابت (مرتان يومياً × 10 دقائق × 12 لتر/دقيقة = 240 لتر يومياً). '
              'المياه الموفرة هي الفرق بين خط الأساس والاستهلاك الفعلي بقرارات الذكاء الاصطناعي.',
              style: const pw.TextStyle(fontSize: 9, color: _grey),
            ),
            if (mapWidgets.isNotEmpty) ...[pw.SizedBox(height: 18), ...mapWidgets],
          ],
        ),
      );
      return Result.success(await doc.save());
    } catch (e) {
      return Result.failure(
        AppException(AppErrorType.unknown, 'تعذر إنشاء ملف PDF: ${e.runtimeType}'),
      );
    }
  }

  Future<Result<void>> share(Uint8List bytes, String filename) async {
    try {
      await Printing.sharePdf(bytes: bytes, filename: filename);
      return const Result.success(null);
    } catch (_) {
      return Result.failure(const AppException(AppErrorType.unknown, 'تعذرت مشاركة التقرير.'));
    }
  }

  Future<Result<void>> printOrSave(Uint8List bytes, String filename) async {
    try {
      await Printing.layoutPdf(onLayout: (_) async => bytes, name: filename);
      return const Result.success(null);
    } catch (_) {
      return Result.failure(const AppException(AppErrorType.unknown, 'تعذر فتح نافذة الحفظ أو الطباعة.'));
    }
  }

  pw.Widget _header(DateTime at) => pw.Container(
        padding: const pw.EdgeInsets.only(bottom: 8),
        margin: const pw.EdgeInsets.only(bottom: 12),
        decoration: const pw.BoxDecoration(
          border: pw.Border(bottom: pw.BorderSide(color: _green, width: 2)),
        ),
        child: pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text('تقرير الاستدامة',
                    style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold, color: _green)),
                pw.Text('نظام الري الذكي المستدام', style: const pw.TextStyle(fontSize: 11)),
              ],
            ),
            pw.Text(
              '${at.year}/${_two(at.month)}/${_two(at.day)}  ${_two(at.hour)}:${_two(at.minute)}',
              style: const pw.TextStyle(fontSize: 10, color: _grey),
            ),
          ],
        ),
      );

  pw.Widget _intro(WeeklyStats stats, Plant? plant, bool mockMode) {
    final period = stats.points.isEmpty
        ? ''
        : '${stats.points.first.startDate} — ${stats.points.last.endDate}';
    return pw.Container(
      padding: const pw.EdgeInsets.all(12),
      decoration: pw.BoxDecoration(color: _lightGreen, borderRadius: pw.BorderRadius.circular(8)),
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Text('الفترة: $period (${stats.range.labelAr})'),
          pw.Text('النبات النشط: ${plant == null ? stats.activePlantId : '${plant.nameAr} (${plant.nameEn})'}'),
          pw.Text('مصدر البيانات: ${mockMode ? 'محاكاة (بدون أجهزة)' : 'الخادم والحساسات الفعلية'}'),
        ],
      ),
    );
  }

  pw.Widget _sectionTitle(String text) =>
      pw.Text(text, style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold, color: _green));

  pw.Widget _summaryTable(WeeklyStats stats) {
    final rows = <List<String>>[
      ['إجمالي استهلاك المياه', '${_num(stats.totalWaterLiters)} لتر'],
      ['استهلاك الجدول الثابت (خط الأساس)', '${_num(stats.baselineLiters)} لتر'],
      ['المياه الموفرة', '${_num(stats.waterSavedLiters)} لتر (${_num(stats.savedPercent)}%)'],
      ['ملاحظة المياه الموفرة', stats.savingExcludedReasonAr ?? '$kWaterSavedNoteAr (مرتان يومياً × 10 دقائق × 12 لتر/دقيقة)'],
      ['السماد المستخدم', '${_num(stats.fertilizer.liters, 2)} لتر'],
    ];
    return _keyValueTable(rows);
  }

  pw.Widget _soilTable(WeeklyStats stats, Plant? plant) {
    final soil = stats.soil;
    String v(double? x, String unit) => x == null ? '—' : '${_num(x)} $unit';
    final rows = <List<String>>[
      ['تقييم جودة التربة', soil.score == null ? soil.labelAr : '${soil.labelAr} (${soil.score}/100)'],
      ['متوسط الرطوبة', v(soil.avgMoisture, '%')],
      ['متوسط النيتروجين (N)', '${v(soil.avgNitrogen, 'mg/kg')}${plant == null ? '' : '  — المطلوب ${_num(plant.nitrogen)}'}'],
      ['متوسط الفسفور (P)', '${v(soil.avgPhosphorus, 'mg/kg')}${plant == null ? '' : '  — المطلوب ${_num(plant.phosphorus)}'}'],
      ['متوسط البوتاسيوم (K)', '${v(soil.avgPotassium, 'mg/kg')}${plant == null ? '' : '  — المطلوب ${_num(plant.potassium)}'}'],
      ['النيتروجين المضاف', '${_num(stats.fertilizer.nitrogenGrams)} غ'],
      ['الفسفور المضاف', '${_num(stats.fertilizer.phosphorusGrams)} غ'],
      ['البوتاسيوم المضاف', '${_num(stats.fertilizer.potassiumGrams)} غ'],
    ];
    return _keyValueTable(rows);
  }

  pw.Widget _keyValueTable(List<List<String>> rows) => pw.Table(
        border: pw.TableBorder.all(color: PdfColors.grey300, width: 0.5),
        columnWidths: const {0: pw.FlexColumnWidth(3), 1: pw.FlexColumnWidth(2)},
        children: [
          for (final row in rows)
            pw.TableRow(
              children: [
                pw.Padding(
                  padding: const pw.EdgeInsets.all(6),
                  child: pw.Text(row[0], style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                ),
                pw.Padding(padding: const pw.EdgeInsets.all(6), child: pw.Text(row[1])),
              ],
            ),
        ],
      );

  pw.Widget _dataTable(List<StatsPoint> points) => pw.TableHelper.fromTextArray(
        headers: ['الفترة', 'من', 'إلى', 'المياه (لتر)', 'خط الأساس (لتر)', 'السماد (لتر)'],
        data: [
          for (final p in points)
            [
              p.label,
              p.startDate,
              p.endDate,
              _num(p.waterLiters),
              _num(p.baselineLiters),
              _num(p.fertilizerLiters, 2),
            ],
        ],
        headerStyle: pw.TextStyle(fontWeight: pw.FontWeight.bold, color: PdfColors.white),
        headerDecoration: const pw.BoxDecoration(color: _green),
        cellStyle: const pw.TextStyle(fontSize: 9),
        cellAlignment: pw.Alignment.center,
        border: pw.TableBorder.all(color: PdfColors.grey300, width: 0.5),
      );

  pw.Widget _barChart(List<StatsPoint> points) {
    if (points.isEmpty) return pw.Text('لا توجد بيانات.');
    const chartHeight = 140.0;
    final maxValue = points.fold<double>(1, (m, p) => max(m, max(p.waterLiters, p.baselineLiters)));
    return pw.Container(
      height: chartHeight + 40,
      padding: const pw.EdgeInsets.all(8),
      decoration: pw.BoxDecoration(
        border: pw.Border.all(color: PdfColors.grey300, width: 0.5),
        borderRadius: pw.BorderRadius.circular(6),
      ),
      child: pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.end,
        mainAxisAlignment: pw.MainAxisAlignment.spaceEvenly,
        children: [
          for (final p in points)
            pw.Column(
              mainAxisAlignment: pw.MainAxisAlignment.end,
              children: [
                pw.Text(_num(p.waterLiters, 0), style: const pw.TextStyle(fontSize: 7)),
                pw.SizedBox(height: 2),
                pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Container(
                      width: 12,
                      height: max(1, p.waterLiters / maxValue * chartHeight),
                      color: _green,
                    ),
                    pw.SizedBox(width: 2),
                    pw.Container(
                      width: 6,
                      height: max(1, p.baselineLiters / maxValue * chartHeight),
                      color: PdfColors.grey400,
                    ),
                  ],
                ),
                pw.SizedBox(height: 4),
                pw.Text(p.label, style: const pw.TextStyle(fontSize: 8)),
              ],
            ),
        ],
      ),
    );
  }
}
