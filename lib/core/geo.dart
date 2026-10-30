import 'dart:math' as math;

/// Land boundaries: the same rules and numbers as `backend/geo.py`, so the editor can validate and show the area while
/// the user draws. The server stays the authority; this file is display and estimation only and never reaches a pump.
class GeoPoint {
  const GeoPoint(this.latitude, this.longitude);

  final double latitude;
  final double longitude;

  @override
  bool operator ==(Object other) => other is GeoPoint && other.latitude == latitude && other.longitude == longitude;

  @override
  int get hashCode => Object.hash(latitude, longitude);

  @override
  String toString() => 'GeoPoint($latitude, $longitude)';
}

/// A boundary the user must fix. [code] matches the server's error code, [messageAr] is shown as is.
class GeoError implements Exception {
  const GeoError(this.code, this.messageAr);

  final String code;
  final String messageAr;

  @override
  String toString() => 'GeoError($code)';
}

class BoundaryMeasure {
  const BoundaryMeasure({required this.areaM2, required this.center, required this.perimeterM});

  final double areaM2;
  final GeoPoint center;
  final double perimeterM;
}

class Geo {
  const Geo._();

  static const double wgs84A = 6378137.0;
  static const double _f = 1 / 298.257223563;
  static final double _e2 = _f * (2 - _f);
  static final double _e = math.sqrt(_e2);

  static const int minVertices = 3;
  static const int maxVertices = 50;
  static const double minAreaM2 = 1.0;
  static const double maxAreaM2 = 1000000.0; // 100 hectares
  static const double maxSpanDegrees = 0.5;
  static const double _minEdgeM = 0.01;
  static const double _eps = 1e-9;
  static const double _onEdgeM = 1e-6;

  static double _authalicQ(double latRad) {
    final s = math.sin(latRad);
    final es = _e * s;
    return (1 - _e2) * (s / (1 - es * es) - math.log((1 - es) / (1 + es)) / (2 * _e));
  }

  static double _rad(double deg) => deg * math.pi / 180;

  /// Area on the WGS84 ellipsoid in square metres (always positive).
  static double geodesicAreaM2(List<GeoPoint> points) {
    final meanLat = points.fold<double>(0, (a, p) => a + p.latitude) / points.length;
    final q0 = _authalicQ(_rad(meanLat));
    var total = 0.0;
    for (var i = 0; i < points.length; i++) {
      final a = points[i];
      final b = points[(i + 1) % points.length];
      final dlon = _rad(b.longitude - a.longitude);
      total += dlon * ((_authalicQ(_rad(a.latitude)) - q0) + (_authalicQ(_rad(b.latitude)) - q0)) / 2;
    }
    return total.abs() * wgs84A * wgs84A / 2;
  }

  // ---------------------------------------------------------------- local metric plane

  static (double, double) _radii(double latDeg) {
    final s = math.sin(_rad(latDeg));
    final w = 1 - _e2 * s * s;
    return (wgs84A * (1 - _e2) / math.pow(w, 1.5), wgs84A / math.sqrt(w));
  }

  /// East/north metres around [origin].
  static Plane planeAround(GeoPoint origin) => Plane._(origin);

  static Plane _planeFor(List<GeoPoint> points) => Plane._(GeoPoint(
        points.fold<double>(0, (a, p) => a + p.latitude) / points.length,
        points.fold<double>(0, (a, p) => a + p.longitude) / points.length,
      ));

  static double _orient((double, double) a, (double, double) b, (double, double) c) =>
      (b.$1 - a.$1) * (c.$2 - a.$2) - (b.$2 - a.$2) * (c.$1 - a.$1);

  static int _sign(double v) => v.abs() <= _eps ? 0 : (v > 0 ? 1 : -1);

  static bool _within((double, double) a, (double, double) b, (double, double) p) =>
      math.min(a.$1, b.$1) - _onEdgeM <= p.$1 &&
      p.$1 <= math.max(a.$1, b.$1) + _onEdgeM &&
      math.min(a.$2, b.$2) - _onEdgeM <= p.$2 &&
      p.$2 <= math.max(a.$2, b.$2) + _onEdgeM;

  static bool _touch((double, double) p1, (double, double) p2, (double, double) p3, (double, double) p4) {
    final d1 = _sign(_orient(p3, p4, p1)), d2 = _sign(_orient(p3, p4, p2));
    final d3 = _sign(_orient(p1, p2, p3)), d4 = _sign(_orient(p1, p2, p4));
    if (d1 * d2 < 0 && d3 * d4 < 0) return true;
    return (d1 == 0 && _within(p3, p4, p1)) ||
        (d2 == 0 && _within(p3, p4, p2)) ||
        (d3 == 0 && _within(p1, p2, p3)) ||
        (d4 == 0 && _within(p1, p2, p4));
  }

  static bool _cross((double, double) p1, (double, double) p2, (double, double) p3, (double, double) p4) {
    final d1 = _sign(_orient(p3, p4, p1)), d2 = _sign(_orient(p3, p4, p2));
    final d3 = _sign(_orient(p1, p2, p3)), d4 = _sign(_orient(p1, p2, p4));
    return d1 * d2 < 0 && d3 * d4 < 0;
  }

  static bool _foldsBack((double, double) a, (double, double) shared, (double, double) c) {
    if (_sign(_orient(a, shared, c)) != 0) return false;
    return (shared.$1 - a.$1) * (c.$1 - shared.$1) + (shared.$2 - a.$2) * (c.$2 - shared.$2) < 0;
  }

  static double _distToSegment((double, double) a, (double, double) b, (double, double) p) {
    final dx = b.$1 - a.$1, dy = b.$2 - a.$2;
    final l2 = dx * dx + dy * dy;
    final t = l2 == 0 ? 0.0 : math.max(0.0, math.min(1.0, ((p.$1 - a.$1) * dx + (p.$2 - a.$2) * dy) / l2));
    return math.sqrt(math.pow(p.$1 - (a.$1 + t * dx), 2) + math.pow(p.$2 - (a.$2 + t * dy), 2));
  }

  /// 'inside', 'edge' or 'outside' (even-odd rule).
  static String _state(List<(double, double)> ring, (double, double) p) {
    var inside = false;
    for (var i = 0; i < ring.length; i++) {
      final a = ring[i], b = ring[(i + 1) % ring.length];
      if (_distToSegment(a, b, p) <= _onEdgeM) return 'edge';
      if ((a.$2 > p.$2) != (b.$2 > p.$2)) {
        final xCross = a.$1 + (p.$2 - a.$2) * (b.$1 - a.$1) / (b.$2 - a.$2);
        if (p.$1 < xCross) inside = !inside;
      }
    }
    return inside ? 'inside' : 'outside';
  }

  static (double, double) _centroidXy(List<(double, double)> ring) {
    var area2 = 0.0, cx = 0.0, cy = 0.0;
    for (var i = 0; i < ring.length; i++) {
      final a = ring[i], b = ring[(i + 1) % ring.length];
      final cross = a.$1 * b.$2 - b.$1 * a.$2;
      area2 += cross;
      cx += (a.$1 + b.$1) * cross;
      cy += (a.$2 + b.$2) * cross;
    }
    if (area2.abs() < 1e-12) {
      return (ring.fold<double>(0, (s, p) => s + p.$1) / ring.length, ring.fold<double>(0, (s, p) => s + p.$2) / ring.length);
    }
    return (cx / (3 * area2), cy / (3 * area2));
  }

  // ---------------------------------------------------------------- validation

  /// Throws [GeoError] for the first rule the open ring breaks (the last vertex is not repeated as the first).
  static void validateRing(List<GeoPoint> points) {
    if (points.length < minVertices) {
      throw const GeoError('boundary_too_few_points', 'الحدود تحتاج $minVertices رؤوس على الأقل.');
    }
    if (points.length > maxVertices) {
      throw const GeoError('boundary_too_many_points', 'الحدود لا تزيد عن $maxVertices رأساً.');
    }
    for (final p in points) {
      if (!p.latitude.isFinite ||
          !p.longitude.isFinite ||
          p.latitude < -90 ||
          p.latitude > 90 ||
          p.longitude < -180 ||
          p.longitude > 180) {
        throw const GeoError(
            'boundary_out_of_range', 'إحداثيات خارج النطاق: خط العرض بين -90 و90 وخط الطول بين -180 و180.');
      }
    }
    double span(double Function(GeoPoint) f) =>
        points.map(f).reduce(math.max) - points.map(f).reduce(math.min);
    if (span((p) => p.latitude) > maxSpanDegrees || span((p) => p.longitude) > maxSpanDegrees) {
      throw const GeoError('boundary_too_wide', 'الحدود تمتد على مسافة كبيرة جداً. ارسم حدود الأرض فقط.');
    }
    final plane = _planeFor(points);
    final ring = [for (final p in points) plane.toXy(p)];
    final n = ring.length;
    for (var i = 0; i < n; i++) {
      final a = ring[i], b = ring[(i + 1) % n];
      if (math.sqrt(math.pow(b.$1 - a.$1, 2) + math.pow(b.$2 - a.$2, 2)) < _minEdgeM) {
        throw const GeoError('boundary_duplicate_vertex', 'رأسان متطابقان أو متقاربان جداً. احذف أحدهما.');
      }
    }
    for (var i = 0; i < n; i++) {
      final a = ring[i], b = ring[(i + 1) % n];
      for (var j = i + 1; j < n; j++) {
        final c = ring[j], d = ring[(j + 1) % n];
        final bool bad;
        if (j == i + 1) {
          bad = _foldsBack(a, b, d);
        } else if (i == 0 && j == n - 1) {
          bad = _foldsBack(c, a, b);
        } else {
          bad = _touch(a, b, c, d);
        }
        if (bad) throw const GeoError('boundary_self_intersect', 'الحدود تتقاطع مع نفسها. عدّل مواقع الرؤوس.');
      }
    }
    final area = geodesicAreaM2(points);
    if (area < minAreaM2) throw const GeoError('boundary_area_too_small', 'مساحة الأرض أقل من متر مربع واحد.');
    if (area > maxAreaM2) {
      throw const GeoError('boundary_area_too_large', 'مساحة الأرض تزيد عن 100 هكتار (مليون متر مربع).');
    }
  }

  /// Validates, then returns the area (rounded to 0.1 m²), the centre and the perimeter.
  static BoundaryMeasure measure(List<GeoPoint> points) {
    validateRing(points);
    final plane = _planeFor(points);
    final ring = [for (final p in points) plane.toXy(p)];
    var perimeter = 0.0;
    for (var i = 0; i < ring.length; i++) {
      final a = ring[i], b = ring[(i + 1) % ring.length];
      perimeter += math.sqrt(math.pow(b.$1 - a.$1, 2) + math.pow(b.$2 - a.$2, 2));
    }
    final c = plane.toLatLon(_centroidXy(ring));
    return BoundaryMeasure(
      areaM2: (geodesicAreaM2(points) * 10).round() / 10,
      center: GeoPoint((c.latitude * 1e7).round() / 1e7, (c.longitude * 1e7).round() / 1e7),
      perimeterM: (perimeter * 10).round() / 10,
    );
  }

  /// True when the polygons share any area. Sharing only a boundary (neighbouring plots) is fine.
  static bool overlap(List<GeoPoint> a, List<GeoPoint> b) {
    final plane = _planeFor([...a, ...b]);
    final ra = [for (final p in a) plane.toXy(p)];
    final rb = [for (final p in b) plane.toXy(p)];
    for (var i = 0; i < ra.length; i++) {
      for (var j = 0; j < rb.length; j++) {
        if (_cross(ra[i], ra[(i + 1) % ra.length], rb[j], rb[(j + 1) % rb.length])) return true;
      }
    }
    List<(double, double)> probes(List<(double, double)> ring) => [
          ...ring,
          for (var i = 0; i < ring.length; i++)
            ((ring[i].$1 + ring[(i + 1) % ring.length].$1) / 2, (ring[i].$2 + ring[(i + 1) % ring.length].$2) / 2),
          _centroidXy(ring),
        ];
    return probes(ra).any((p) => _state(rb, p) == 'inside') || probes(rb).any((p) => _state(ra, p) == 'inside');
  }

  /// True when [p] is inside the polygon or exactly on its edge (same rule as the server).
  static bool contains(List<GeoPoint> polygon, GeoPoint p) {
    final plane = _planeFor([...polygon, p]);
    return _state([for (final q in polygon) plane.toXy(q)], plane.toXy(p)) != 'outside';
  }

  /// Great-circle distance in kilometres.
  static double distanceKm(GeoPoint a, GeoPoint b) {
    final p1 = _rad(a.latitude), p2 = _rad(b.latitude);
    final h = math.pow(math.sin((p2 - p1) / 2), 2) +
        math.cos(p1) * math.cos(p2) * math.pow(math.sin(_rad(b.longitude - a.longitude) / 2), 2);
    return 2 * 6371.0088 * math.asin(math.min(1.0, math.sqrt(h)));
  }
}

/// East/north metres around an origin. Valid for the few kilometres a boundary spans.
class Plane {
  Plane._(this.origin) {
    final (meridian, prime) = Geo._radii(origin.latitude);
    _mPerLat = Geo._rad(1) * meridian;
    _mPerLon = Geo._rad(1) * prime * math.cos(Geo._rad(origin.latitude));
  }

  final GeoPoint origin;
  late final double _mPerLat;
  late final double _mPerLon;

  (double, double) toXy(GeoPoint p) =>
      ((p.longitude - origin.longitude) * _mPerLon, (p.latitude - origin.latitude) * _mPerLat);

  GeoPoint toLatLon((double, double) xy) =>
      GeoPoint(origin.latitude + xy.$2 / _mPerLat, origin.longitude + xy.$1 / _mPerLon);
}
