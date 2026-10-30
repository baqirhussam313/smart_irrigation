import 'dart:io' show Directory, File;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Where the optional garden photo behind the map lives. It stays on this device: it is never sent to the
/// server, and the server has no route that accepts it.
abstract interface class MapBackgroundStore {
  /// False when the photo only lives in memory and is gone after the app or browser closes.
  bool get persistent;

  Future<Uint8List?> load();
  Future<void> save(Uint8List bytes);
  Future<void> clear();
}

/// Keeps the photo for this session only. Used on the web, where there is no app folder, and as the
/// fallback when the app folder is not reachable.
class MemoryMapBackgroundStore implements MapBackgroundStore {
  Uint8List? _bytes;

  @override
  bool get persistent => false;

  @override
  Future<Uint8List?> load() async => _bytes;

  @override
  Future<void> save(Uint8List bytes) async => _bytes = bytes;

  @override
  Future<void> clear() async => _bytes = null;
}

/// Android and other native platforms: a file in the app's private folder.
class FileMapBackgroundStore implements MapBackgroundStore {
  FileMapBackgroundStore({Future<Directory> Function()? directory})
      : _directory = directory ?? getApplicationDocumentsDirectory;

  final Future<Directory> Function() _directory;
  static const _fileName = 'field_map_background.img';

  Future<File> _file() async => File('${(await _directory()).path}/$_fileName');

  @override
  bool get persistent => true;

  @override
  Future<Uint8List?> load() async {
    final file = await _file();
    return await file.exists() ? file.readAsBytes() : null;
  }

  @override
  Future<void> save(Uint8List bytes) async => (await _file()).writeAsBytes(bytes, flush: true);

  @override
  Future<void> clear() async {
    final file = await _file();
    if (await file.exists()) await file.delete();
  }
}

/// Memory on the web, a private file elsewhere.
MapBackgroundStore createMapBackgroundStore() => kIsWeb ? MemoryMapBackgroundStore() : FileMapBackgroundStore();
