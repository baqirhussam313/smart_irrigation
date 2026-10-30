import 'dart:math' as math;

import 'geo.dart';

/// Where the four corners of the user's own aerial photo (a drone shot, for example) sit on the real map.
///
/// The photo is pinned by three corners (top-left, bottom-left, bottom-right) and the fourth is derived so the picture
/// is always a parallelogram, which is what `RotatedOverlayImage` can draw. Dragging a corner moves the opposite one
/// through the centre, so the centre stays put and the photo turns and scales around it. Display only: the photo
/// stays on this device and nothing here reaches a pump.
class AerialPlacement {
  const AerialPlacement({required this.topLeft, required this.bottomLeft, required this.bottomRight});

  final GeoPoint topLeft;
  final GeoPoint bottomLeft;
  final GeoPoint bottomRight;

  static const double minSideM = 1;
  static const double maxSideM = 5000;

  /// Corner order: 0 top-left, 1 top-right, 2 bottom-right, 3 bottom-left (clockwise on the screen).
  static const int cornerCount = 4;

  /// [center] is the middle of the photo, [widthM] and [heightM] its size on the ground, [rotationDeg] how far the
  /// photo is turned clockwise (0 = top of the photo faces north).
  factory AerialPlacement.fromCenter({
    required GeoPoint center,
    required double widthM,
    required double heightM,
    double rotationDeg = 0,
  }) {
    final plane = Geo.planeAround(center);
    final t = rotationDeg * math.pi / 180;
    final right = (math.cos(t), -math.sin(t)); // east, north
    final down = (-math.sin(t), -math.cos(t));
    (double, double) at(double u, double v) =>
        (right.$1 * u * widthM / 2 + down.$1 * v * heightM / 2, right.$2 * u * widthM / 2 + down.$2 * v * heightM / 2);
    return AerialPlacement(
      topLeft: plane.toLatLon(at(-1, -1)),
      bottomLeft: plane.toLatLon(at(-1, 1)),
      bottomRight: plane.toLatLon(at(1, 1)),
    );
  }

  /// The derived fourth corner: top-left + (bottom-right - bottom-left).
  GeoPoint get topRight => GeoPoint(
        topLeft.latitude - bottomLeft.latitude + bottomRight.latitude,
        topLeft.longitude - bottomLeft.longitude + bottomRight.longitude,
      );

  GeoPoint get center => GeoPoint(
        (topLeft.latitude + bottomRight.latitude) / 2,
        (topLeft.longitude + bottomRight.longitude) / 2,
      );

  GeoPoint corner(int index) => switch (index) {
        0 => topLeft,
        1 => topRight,
        2 => bottomRight,
        3 => bottomLeft,
        _ => throw RangeError.index(index, this, 'corner', null, cornerCount),
      };

  List<GeoPoint> get corners => [for (var i = 0; i < cornerCount; i++) corner(i)];

  (double, double) _vector(Plane plane, GeoPoint from, GeoPoint to) {
    final a = plane.toXy(from), b = plane.toXy(to);
    return (b.$1 - a.$1, b.$2 - a.$2);
  }

  double get widthM {
    final v = _vector(Geo.planeAround(center), bottomLeft, bottomRight);
    return math.sqrt(v.$1 * v.$1 + v.$2 * v.$2);
  }

  double get heightM {
    final v = _vector(Geo.planeAround(center), topLeft, bottomLeft);
    return math.sqrt(v.$1 * v.$1 + v.$2 * v.$2);
  }

  /// Clockwise rotation in degrees, in (-180, 180].
  double get rotationDeg {
    final v = _vector(Geo.planeAround(center), bottomLeft, bottomRight);
    return math.atan2(-v.$2, v.$1) * 180 / math.pi;
  }

  /// True when the photo is not mirrored (its "right" and "down" keep their handedness).
  bool get isMirrored {
    final plane = Geo.planeAround(center);
    final right = _vector(plane, bottomLeft, bottomRight);
    final down = _vector(plane, topLeft, bottomLeft);
    return right.$1 * down.$2 - right.$2 * down.$1 > 0;
  }

  /// The photo with corner [index] dragged to [to]; the opposite corner follows through the centre.
  AerialPlacement withCorner(int index, GeoPoint to) {
    final plane = Geo.planeAround(center);
    final xy = [for (final c in corners) plane.toXy(c)];
    final target = plane.toXy(to);
    xy[index] = target;
    xy[(index + 2) % cornerCount] = (-target.$1, -target.$2); // the centre is the origin of this plane
    return AerialPlacement(
      topLeft: plane.toLatLon(xy[0]),
      bottomLeft: plane.toLatLon(xy[3]),
      bottomRight: plane.toLatLon(xy[2]),
    );
  }

  /// The photo moved so its centre is at [to].
  AerialPlacement withCenter(GeoPoint to) {
    final dLat = to.latitude - center.latitude;
    final dLon = to.longitude - center.longitude;
    GeoPoint shift(GeoPoint p) => GeoPoint(p.latitude + dLat, p.longitude + dLon);
    return AerialPlacement(topLeft: shift(topLeft), bottomLeft: shift(bottomLeft), bottomRight: shift(bottomRight));
  }

  /// The photo turned by [degrees] (clockwise) around its centre, same size.
  AerialPlacement rotatedBy(double degrees) =>
      AerialPlacement.fromCenter(center: center, widthM: widthM, heightM: heightM, rotationDeg: rotationDeg + degrees);

  /// Throws [GeoError] when the placement cannot be shown: out of range, mirrored, or absurdly small or large.
  void validate() {
    for (final p in corners) {
      if (!p.latitude.isFinite ||
          !p.longitude.isFinite ||
          p.latitude < -90 ||
          p.latitude > 90 ||
          p.longitude < -180 ||
          p.longitude > 180) {
        throw const GeoError('aerial_out_of_range', 'زوايا الصورة خارج النطاق المسموح.');
      }
    }
    if (isMirrored) throw const GeoError('aerial_mirrored', 'انقلبت الصورة. أعد الزاوية إلى مكانها.');
    final w = widthM, h = heightM;
    if (w < minSideM || h < minSideM) throw const GeoError('aerial_too_small', 'الصورة صغيرة جداً على الأرض (أقل من متر).');
    if (w > maxSideM || h > maxSideM) throw const GeoError('aerial_too_large', 'الصورة كبيرة جداً على الأرض (أكثر من 5 كم).');
  }

  Map<String, dynamic> toJson() => {
        'top_left': [topLeft.latitude, topLeft.longitude],
        'bottom_left': [bottomLeft.latitude, bottomLeft.longitude],
        'bottom_right': [bottomRight.latitude, bottomRight.longitude],
      };

  static AerialPlacement? fromJson(Object? json) {
    if (json is! Map) return null;
    GeoPoint? point(Object? v) =>
        v is List && v.length == 2 && v[0] is num && v[1] is num ? GeoPoint((v[0] as num).toDouble(), (v[1] as num).toDouble()) : null;
    final tl = point(json['top_left']), bl = point(json['bottom_left']), br = point(json['bottom_right']);
    if (tl == null || bl == null || br == null) return null;
    final placement = AerialPlacement(topLeft: tl, bottomLeft: bl, bottomRight: br);
    try {
      placement.validate();
    } on GeoError {
      return null;
    }
    return placement;
  }
}

/// The photo with where it sits and how see-through it is.
class AerialImage {
  const AerialImage({required this.bytes, required this.placement, this.opacity = 0.85});

  final List<int> bytes;
  final AerialPlacement placement;
  final double opacity;

  AerialImage copyWith({AerialPlacement? placement, double? opacity}) =>
      AerialImage(bytes: bytes, placement: placement ?? this.placement, opacity: opacity ?? this.opacity);
}
