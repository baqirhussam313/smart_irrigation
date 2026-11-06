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
  /// No tile at all after this long counts as a failure too: offline browsers can leave requests hanging.
  static const Duration defaultPatience = Duration(seconds: 12);

  int _loaded = 0;
  int _failed = 0;
  bool _timedOut = false;
  Timer? _watchdog;

  int get loaded => _loaded;
  int get failed => _failed;
  bool get timedOut => _timedOut;

  /// No tile has ever arrived and several have failed (or none arrived in time): the map is not usable (offline,
  /// blocked or the server is down).
  bool get unusable => _loaded == 0 && (_failed >= 3 || _timedOut);

  bool _disposed = false;

  /// Starts the "nothing arrived in time" clock. Called once the map is on screen.
  void watch([Duration patience = defaultPatience]) {
    _watchdog?.cancel();
    _watchdog = Timer(patience, () {
      if (_loaded > 0 || _disposed) return;
      _timedOut = true;
      _notifyLater();
    });
  }

  void tileLoaded() {
    _loaded++;
    _watchdog?.cancel();
    _notifyLater();
  }

  void tileFailed([Object? error]) {
    _failed++;
    // Only the type: a URL or message could carry the place being looked at.
    if (_failed <= 3) debugPrint('map tile failed: ${error?.runtimeType ?? 'unknown'}');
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
    _watchdog?.cancel();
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
    onError: (error, _) {
      health.tileFailed(error);
      stream.removeListener(listener);
    },
  );
  stream.addListener(listener);
  return provider;
}

/// The tile provider for the real map: the standard network provider plus load/fail counting.
///
/// Exceptions are deliberately NOT silenced: with `silenceExceptions` flutter_map turns every failed tile into a
/// transparent image that reports success, so a map with no internet looked "loaded" (a dark empty screen) and the
/// switch back to the 2D plan never happened.
class OsmTileProvider extends NetworkTileProvider {
  OsmTileProvider({this.health, super.httpClient, super.cachingProvider}) : super(silenceExceptions: false);

  final TileHealth? health;

  @override
  ImageProvider getImageWithCancelLoadingSupport(TileCoordinates coordinates, TileLayer options, Future<void> cancelLoading) =>
      watchTile(super.getImageWithCancelLoadingSupport(coordinates, options, cancelLoading), health);
}
