import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

/// OpenStreetMap's public tile server: interactive viewing only (no prefetching, no offline use) and the
/// attribution must stay visible. https://operations.osmfoundation.org/policies/tiles/
const String osmTileUrl = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
const String osmAttribution = '© OpenStreetMap contributors';

/// The app id sent in the User-Agent of native requests (browsers set their own and the header cannot be changed).
const String tileUserAgentPackageName = 'com.irrigation.smart_irrigation';

/// Counts the tiles that loaded and the ones that failed, so the app can tell "no internet" from "slow".
class TileHealth extends ChangeNotifier {
  int _loaded = 0;
  int _failed = 0;

  int get loaded => _loaded;
  int get failed => _failed;

  /// No tile has ever arrived and several have failed: the map is not usable (offline, blocked or the server is down).
  bool get unusable => _loaded == 0 && _failed >= 3;

  bool _disposed = false;

  void tileLoaded() {
    _loaded++;
    _notifyLater();
  }

  void tileFailed() {
    _failed++;
    _notifyLater();
  }

  /// A tile can finish while the map is still building (a cached image completes at once), so listeners are told
  /// right after the current build instead of during it.
  void _notifyLater() => scheduleMicrotask(() {
        if (!_disposed) notifyListeners();
      });

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Reports to [health] how a tile image ended, without changing the image.
ImageProvider watchTile(ImageProvider provider, TileHealth? health) {
  if (health == null) return provider;
  final stream = provider.resolve(ImageConfiguration.empty);
  late final ImageStreamListener listener;
  listener = ImageStreamListener(
    (_, _) {
      health.tileLoaded();
      stream.removeListener(listener);
    },
    onError: (_, _) {
      health.tileFailed();
      stream.removeListener(listener);
    },
  );
  stream.addListener(listener);
  return provider;
}

/// The tile provider for the real map: the standard network provider plus load/fail counting.
class OsmTileProvider extends NetworkTileProvider {
  OsmTileProvider({this.health, super.silenceExceptions = true});

  final TileHealth? health;

  @override
  ImageProvider getImageWithCancelLoadingSupport(TileCoordinates coordinates, TileLayer options, Future<void> cancelLoading) =>
      watchTile(super.getImageWithCancelLoadingSupport(coordinates, options, cancelLoading), health);
}
