import 'file_saver_io.dart' if (dart.library.js_interop) 'file_saver_web.dart' as impl;

/// Saves a text file the user exported (for example the operations log as CSV). On the web it is a normal browser
/// download; elsewhere it is written to the app's documents folder. Returns where it went, in Arabic.
Future<String> saveTextFile(String fileName, String content, {String mimeType = 'text/csv'}) =>
    impl.saveTextFile(fileName, content, mimeType: mimeType);
