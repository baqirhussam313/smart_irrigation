/// CSV for spreadsheets, safe against formula injection.
///
/// A cell that starts with `=`, `+`, `-` or `@` (or a tab / carriage return, which some spreadsheets strip before
/// reading the formula) is prefixed with a single quote, so Excel / LibreOffice / Google Sheets show it as text
/// instead of running it. Every cell is quoted, quotes are doubled, and lines end with CRLF (RFC 4180). The file
/// starts with a UTF-8 BOM so Excel reads Arabic correctly.
library;

const String csvBom = '﻿';

const Set<String> _formulaStarts = {'=', '+', '-', '@', '\t', '\r'};

/// The cell as it should appear in the file, without the surrounding quotes.
String csvSafeCell(Object? value) {
  final text = value?.toString() ?? '';
  if (text.isNotEmpty && _formulaStarts.contains(text[0])) return "'$text";
  return text;
}

String _quote(Object? value) => '"${csvSafeCell(value).replaceAll('"', '""')}"';

/// [header] then [rows], every cell made safe and quoted.
String toCsv(List<String> header, Iterable<List<Object?>> rows, {bool bom = true}) {
  final out = StringBuffer(bom ? csvBom : '');
  out.write(header.map(_quote).join(','));
  out.write('\r\n');
  for (final row in rows) {
    out.write(row.map(_quote).join(','));
    out.write('\r\n');
  }
  return out.toString();
}
