import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

Future<String> saveTextFile(String fileName, String content, {required String mimeType}) async {
  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}${Platform.pathSeparator}$fileName');
  await file.writeAsBytes(utf8.encode(content), flush: true);
  return 'تم حفظ الملف: ${file.path}';
}
