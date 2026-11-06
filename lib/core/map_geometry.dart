import 'dart:math';
import 'dart:ui';

import 'geo.dart';

/// A zone's real boundary fitted inside its rectangle on the 2D plan: true proportions, north up, east to the right
/// (whatever the reading direction), centred. Drawing only.
class ShapeFit {
  ShapeFit._(this._plane, this._minX, this._maxY, this._origin, this.pxPerMeter, this.polygon);

  final Plane _plane;
  final double _minX, _maxY;
  final Offset _origin;

  /// Pixels per metre on the plan, so a sprinkler radius in metres can be drawn to scale.
  final double pxPerMeter;

  /// The boundary in pixels.
  final List<Offset> polygon;

  /// Null when [ring] is not a polygon (fewer than three points) or has no extent.
  static ShapeFit? fit(List<GeoPoint> ring, Rect box, {double padding = 10}) {
    if (ring.length < 3) return null;
    var lat = 0.0, lon = 0.0;
    for (final p in ring) {
      lat += p.latitude;
      lon += p.longitude;
    }
    final plane = Geo.planeAround(GeoPoint(lat / ring.length, lon / ring.length));
    final xy = [for (final p in ring) plane.toXy(p)];
    final minX = xy.map((p) => p.$1).reduce(min), maxX = xy.map((p) => p.$1).reduce(max);
    final minY = xy.map((p) => p.$2).reduce(min), maxY = xy.map((p) => p.$2).reduce(max);
    final w = maxX - minX, h = maxY - minY;
    if (w <= 0 || h <= 0) return null;
    final pad = min(padding, min(box.width, box.height) / 4);
    final s = min((box.width - 2 * pad) / w, (box.height - 2 * pad) / h);
    if (!s.isFinite || s <= 0) return null;
    final origin = Offset(box.left + (box.width - w * s) / 2, box.top + (box.height - h * s) / 2);
    Offset px((double, double) p) => Offset(origin.dx + (p.$1 - minX) * s, origin.dy + (maxY - p.$2) * s);
    return ShapeFit._(plane, minX, maxY, origin, s, [for (final p in xy) px(p)]);
  }

  Offset at(GeoPoint p) {
    final (x, y) = _plane.toXy(p);
    return Offset(_origin.dx + (x - _minX) * pxPerMeter, _origin.dy + (_maxY - y) * pxPerMeter);
  }
}

/// Pure geometry of the field map. Every rectangle is in fractions (0..1) of the map, the same
/// numbers the server stores. The server re-checks everything; these rules only keep the edit mode honest.
const double kMinSide = 0.05;
const double _eps = 1e-9;
const int kMaxMapZonesPerSave = 50;

/// True when [r] stays inside the map and is at least [kMinSide] wide and tall.
bool insideMap(Rect r) =>
    r.left >= -_eps &&
    r.top >= -_eps &&
    r.width >= kMinSide - _eps &&
    r.height >= kMinSide - _eps &&
    r.right <= 1 + _eps &&
    r.bottom <= 1 + _eps;

/// Sharing any area is an overlap; touching edges is not.
bool rectsOverlap(Rect a, Rect b) =>
    a.left < b.right - _eps && b.left < a.right - _eps && a.top < b.bottom - _eps && b.top < a.bottom - _eps;

bool overlapsAny(Rect r, Iterable<Rect> others) => others.any((o) => rectsOverlap(r, o));

double _grid(double v) => (v * 10000).round() / 10000;

/// Snaps the edges to a 0.0001 grid, so a stored rectangle has short decimals, two zones that touch share exactly
/// the same edge, and rounding can never push a rectangle outside the map or under the minimum side.
Rect quantize(Rect r) {
  var left = _grid(r.left);
  var top = _grid(r.top);
  var right = _grid(r.right);
  var bottom = _grid(r.bottom);
  if (right - left < kMinSide - 1e-12) {
    right = _grid(left + kMinSide);
    if (right > 1) {
      right = 1;
      left = _grid(1 - kMinSide);
    }
  }
  if (bottom - top < kMinSide - 1e-12) {
    bottom = _grid(top + kMinSide);
    if (bottom > 1) {
      bottom = 1;
      top = _grid(1 - kMinSide);
    }
  }
  return Rect.fromLTRB(left, top, right, bottom);
}

double _clamp(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);

/// The same rectangle moved so that it lies inside the map.
Rect clampPosition(Rect r) => Rect.fromLTWH(
      _clamp(r.left, 0, 1 - r.width),
      _clamp(r.top, 0, 1 - r.height),
      r.width,
      r.height,
    );

/// Drag: the wanted position, kept inside the map. When it would overlap another zone the rectangle
/// slides along the free axis, and stays where it was if neither axis is free.
Rect moveRect(Rect previous, Offset wantedTopLeft, Iterable<Rect> others) {
  final wanted =
      quantize(clampPosition(Rect.fromLTWH(wantedTopLeft.dx, wantedTopLeft.dy, previous.width, previous.height)));
  if (!overlapsAny(wanted, others)) return wanted;
  final slideX = quantize(Rect.fromLTWH(wanted.left, previous.top, previous.width, previous.height));
  final slideY = quantize(Rect.fromLTWH(previous.left, wanted.top, previous.width, previous.height));
  // Prefer the axis that moved further, so the zone follows the finger as closely as it can.
  final xFirst = (wanted.left - previous.left).abs() >= (wanted.top - previous.top).abs();
  for (final candidate in xFirst ? [slideX, slideY] : [slideY, slideX]) {
    if (!overlapsAny(candidate, others)) return candidate;
  }
  return previous;
}

/// Resize by the bottom corner: the wanted size, kept inside the map and at least [kMinSide].
/// An overlap shrinks the change axis by axis; with no free option the old size stays.
Rect resizeRect(Rect previous, Size wantedSize, Iterable<Rect> others) {
  final width = _clamp(wantedSize.width, kMinSide, 1 - previous.left);
  final height = _clamp(wantedSize.height, kMinSide, 1 - previous.top);
  final wanted = quantize(Rect.fromLTWH(previous.left, previous.top, width, height));
  if (!overlapsAny(wanted, others)) return wanted;
  final onlyWidth = quantize(Rect.fromLTWH(previous.left, previous.top, width, previous.height));
  final onlyHeight = quantize(Rect.fromLTWH(previous.left, previous.top, previous.width, height));
  final widthFirst = (width - previous.width).abs() >= (height - previous.height).abs();
  for (final candidate in widthFirst ? [onlyWidth, onlyHeight] : [onlyHeight, onlyWidth]) {
    if (!overlapsAny(candidate, others)) return candidate;
  }
  return previous;
}

/// The first free square for a new zone: biggest size first, left to right, top to bottom.
/// Mirrors the server's rule so the simulation places zones the same way. Null when the map is full.
Rect? firstFreeSlot(Iterable<Rect> taken) {
  final used = taken.toList();
  for (final size in const [0.3, 0.2, 0.12, 0.08, kMinSide]) {
    final steps = ((1 - size) / 0.01).round();
    for (var row = 0; row <= steps; row++) {
      for (var col = 0; col <= steps; col++) {
        final candidate = Rect.fromLTWH(col * 0.01, row * 0.01, size, size);
        if (!overlapsAny(candidate, used)) return candidate;
      }
    }
  }
  return null;
}

/// The first overlap between two rectangles of [rects] (by id), or null.
(int, int)? firstOverlap(Map<int, Rect> rects) {
  final entries = rects.entries.toList();
  for (var i = 0; i < entries.length; i++) {
    for (var j = i + 1; j < entries.length; j++) {
      if (rectsOverlap(entries[i].value, entries[j].value)) return (entries[i].key, entries[j].key);
    }
  }
  return null;
}

/// Position inside a zone (0..1 each way) for a point given in map fractions.
Offset relativeIn(Rect zone, Offset mapPoint) => Offset(
      _clamp((mapPoint.dx - zone.left) / max(zone.width, _eps), 0, 1),
      _clamp((mapPoint.dy - zone.top) / max(zone.height, _eps), 0, 1),
    );
