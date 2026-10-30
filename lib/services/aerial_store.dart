import 'dart:convert';
import 'dart:io' show Directory, File;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../core/aerial.dart';

/// Where the user's own aerial photo and its four corners live. It stays on this device: it is never sent to the
/// server, and the server has no route that accepts it (the same promise as the plan's background photo).
abstract interface class AerialStore {
  /// False when the photo only lives in memory and is gone after the app or browser closes.
  bool get persistent;

  Future<AerialImage?> load();
  Future<void> save(AerialImage image);
  Future<void> clear();
}

class MemoryAerialStore implements AerialStore {
  AerialImage? _image;

  @override
  bool get persistent => false;

  @override
  Future<AerialImage?> load() async => _image;

  @override
  Future<void> save(AerialImage image) async => _image = image;

  @override
  Future<void> clear() async => _image = null;
}

/// Android and other native platforms: two files in the app's private folder.
class FileAerialStore implements AerialStore {
  FileAerialStore({Future<Directory> Function()? directory}) : _directory = directory ?? getApplicationDocumentsDirectory;

  final Future<Directory> Function() _directory;

  Future<File> _file(String name) async => File('${(await _directory()).path}/$name');

  @override
  bool get persistent => true;

  @override
  Future<AerialImage?> load() async {
    final image = await _file('field_aerial_image.img');
    final meta = await _file('field_aerial_placement.json');
    if (!await image.exists() || !await meta.exists()) return null;
    final json = jsonDecode(await meta.readAsString());
    final placement = AerialPlacement.fromJson(json is Map ? json['placement'] : null);
    if (placement == null) return null;
    final opacity = json is Map && json['opacity'] is num ? (json['opacity'] as num).toDouble().clamp(0.1, 1.0) : 0.85;
    return AerialImage(bytes: await image.readAsBytes(), placement: placement, opacity: opacity);
  }

  @override
  Future<void> save(AerialImage image) async {
    await (await _file('field_aerial_image.img')).writeAsBytes(image.bytes, flush: true);
    await (await _file('field_aerial_placement.json'))
        .writeAsString(jsonEncode({'placement': image.placement.toJson(), 'opacity': image.opacity}), flush: true);
  }

  @override
  Future<void> clear() async {
    for (final name in ['field_aerial_image.img', 'field_aerial_placement.json']) {
      final file = await _file(name);
      if (await file.exists()) await file.delete();
    }
  }
}

/// Memory on the web, private files elsewhere.
AerialStore createAerialStore() => kIsWeb ? MemoryAerialStore() : FileAerialStore();
