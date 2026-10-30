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

class CoverageGrid {
  const CoverageGrid({
    required this.cellSizeM,
    required this.cellsTotal,
    required this.cellsInside,
    required this.cellsCovered,
    required this.percent,
    required this.gaps,
  });

  final double cellSizeM;
  final int cellsTotal;
  final int cellsInside;
  final int cellsCovered;
  final double percent;

  /// Row runs `[south, west, north, east]` in degrees of the land nothing reaches.
  final List<List<double>> gaps;
}

/// A moisture estimate over a zone's land: cells run south to north and west to east, `null` is outside the land.
class IdwGrid {
  const IdwGrid({
    required this.south,
    required this.west,
    required this.north,
    required this.east,
    required this.nx,
    required this.ny,
    required this.cellSizeM,
    required this.cellsInside,
    required this.values,
    required this.far,
    this.minValue,
    this.maxValue,
  });

  final double south;
  final double west;
  final double north;
  final double east;
  final int nx;
  final int ny;
  final double cellSizeM;
  final int cellsInside;
  final List<List<double?>> values;

  /// 1 = farther than the "far" distance from every sensor: a guess.
  final List<List<int>> far;
  final double? minValue;
  final double? maxValue;

  int get cellsTotal => nx * ny;

  /// The centre of the cell in column [i], row [j].
  GeoPoint cellCentre(int i, int j) =>
      GeoPoint(south + (j + 0.5) * (north - south) / ny, west + (i + 0.5) * (east - west) / nx);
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

  // ---------------------------------------------------------------- irrigation elements (estimates only)

  static const int maxGridCells = 10000;

  /// Signed area of (circle of radius [r] at the origin) intersected with the triangle (origin, a, b).
  static double _triCircleSignedArea((double, double) a, (double, double) b, double r) {
    final dx = b.$1 - a.$1, dy = b.$2 - a.$2;
    final qa = dx * dx + dy * dy;
    final cuts = <double>[0, 1];
    if (qa > 0) {
      final qb = a.$1 * dx + a.$2 * dy;
      final qc = a.$1 * a.$1 + a.$2 * a.$2 - r * r;
      final disc = qb * qb - qa * qc;
      if (disc > 0) {
        final root = math.sqrt(disc);
        for (final t in [(-qb - root) / qa, (-qb + root) / qa]) {
          if (t > 0 && t < 1) cuts.add(t);
        }
      }
    }
    cuts.sort();
    var total = 0.0;
    for (var i = 0; i + 1 < cuts.length; i++) {
      final t0 = cuts[i], t1 = cuts[i + 1];
      final p = (a.$1 + dx * t0, a.$2 + dy * t0);
      final q = (a.$1 + dx * t1, a.$2 + dy * t1);
      final mid = (a.$1 + dx * (t0 + t1) / 2, a.$2 + dy * (t0 + t1) / 2);
      final cross = p.$1 * q.$2 - p.$2 * q.$1;
      if (mid.$1 * mid.$1 + mid.$2 * mid.$2 <= r * r) {
        total += cross / 2;
      } else {
        total += r * r * math.atan2(cross, p.$1 * q.$1 + p.$2 * q.$2) / 2;
      }
    }
    return total;
  }

  /// Exact area (m²) of the part of a circle that lies inside the polygon, for any simple polygon.
  static double circlePolygonAreaM2(List<GeoPoint> polygon, GeoPoint center, double radiusM) {
    final plane = planeAround(center);
    final ring = [for (final p in polygon) plane.toXy(p)];
    var total = 0.0;
    for (var i = 0; i < ring.length; i++) {
      total += _triCircleSignedArea(ring[i], ring[(i + 1) % ring.length], radiusM);
    }
    return total.abs();
  }

  static double polylineLengthM(List<GeoPoint> line) {
    final plane = _planeFor(line);
    final xy = [for (final p in line) plane.toXy(p)];
    var total = 0.0;
    for (var i = 0; i + 1 < xy.length; i++) {
      total += math.sqrt(math.pow(xy[i + 1].$1 - xy[i].$1, 2) + math.pow(xy[i + 1].$2 - xy[i].$2, 2));
    }
    return total;
  }

  /// Every point of the line is on the land and no segment leaves it (it may touch the boundary).
  static bool polylineInside(List<GeoPoint> polygon, List<GeoPoint> line) {
    final plane = _planeFor([...polygon, ...line]);
    final ring = [for (final p in polygon) plane.toXy(p)];
    final xy = [for (final p in line) plane.toXy(p)];
    if (xy.any((p) => _state(ring, p) == 'outside')) return false;
    for (var i = 0; i + 1 < xy.length; i++) {
      final a = xy[i], b = xy[i + 1];
      for (var k = 0; k < ring.length; k++) {
        if (_cross(a, b, ring[k], ring[(k + 1) % ring.length])) return false;
      }
      if (_state(ring, ((a.$1 + b.$1) / 2, (a.$2 + b.$2) / 2)) == 'outside') return false;
    }
    return true;
  }

  /// Which part of the land no sprinkler circle and no drip strip reaches, by sampling a grid of at most [maxCells]
  /// cells. An estimate: a cell counts as covered when its centre is, and a strip is counted at least one cell wide.
  static CoverageGrid coverageGrid(
    List<GeoPoint> polygon,
    List<(GeoPoint, double)> circles,
    List<(List<GeoPoint>, double)> strips, {
    int maxCells = maxGridCells,
  }) {
    final plane = _planeFor(polygon);
    final ring = [for (final p in polygon) plane.toXy(p)];
    final minX = ring.map((p) => p.$1).reduce(math.min), maxX = ring.map((p) => p.$1).reduce(math.max);
    final minY = ring.map((p) => p.$2).reduce(math.min), maxY = ring.map((p) => p.$2).reduce(math.max);
    final width = math.max(maxX - minX, 1e-6), height = math.max(maxY - minY, 1e-6);
    var cell = math.max(math.sqrt(width * height / maxCells), 0.01);
    while ((width / cell).ceil() * (height / cell).ceil() > maxCells) {
      cell *= 1.02;
    }
    final nx = (width / cell).ceil(), ny = (height / cell).ceil();
    final covered = List.generate(ny, (_) => List.filled(nx, false));

    void near(double x0, double y0, double x1, double y1, void Function(int i, int j, double x, double y) visit) {
      final i0 = math.max(0, ((x0 - minX) / cell).floor()), i1 = math.min(nx - 1, ((x1 - minX) / cell).floor());
      final j0 = math.max(0, ((y0 - minY) / cell).floor()), j1 = math.min(ny - 1, ((y1 - minY) / cell).floor());
      for (var j = j0; j <= j1; j++) {
        for (var i = i0; i <= i1; i++) {
          visit(i, j, minX + (i + 0.5) * cell, minY + (j + 0.5) * cell);
        }
      }
    }

    for (final (centre, radius) in circles) {
      final c = plane.toXy(centre);
      near(c.$1 - radius, c.$2 - radius, c.$1 + radius, c.$2 + radius, (i, j, x, y) {
        if ((x - c.$1) * (x - c.$1) + (y - c.$2) * (y - c.$2) <= radius * radius) covered[j][i] = true;
      });
    }
    for (final (line, halfWidth) in strips) {
      final half = math.max(halfWidth, cell / 2);
      final xy = [for (final p in line) plane.toXy(p)];
      for (var k = 0; k + 1 < xy.length; k++) {
        final a = xy[k], b = xy[k + 1];
        near(math.min(a.$1, b.$1) - half, math.min(a.$2, b.$2) - half, math.max(a.$1, b.$1) + half,
            math.max(a.$2, b.$2) + half, (i, j, x, y) {
          if (!covered[j][i] && _distToSegment(a, b, (x, y)) <= half) covered[j][i] = true;
        });
      }
    }

    var inside = 0, coveredInside = 0;
    final gaps = <List<double>>[];
    for (var j = 0; j < ny; j++) {
      int? runStart;
      for (var i = 0; i <= nx; i++) {
        var isGap = false;
        if (i < nx) {
          final x = minX + (i + 0.5) * cell, y = minY + (j + 0.5) * cell;
          if (_state(ring, (x, y)) != 'outside') {
            inside++;
            if (covered[j][i]) {
              coveredInside++;
            } else {
              isGap = true;
            }
          }
        }
        if (isGap && runStart == null) {
          runStart = i;
        } else if (!isGap && runStart != null) {
          final sw = plane.toLatLon((minX + runStart * cell, minY + j * cell));
          final ne = plane.toLatLon((minX + i * cell, minY + (j + 1) * cell));
          gaps.add([sw.latitude, sw.longitude, ne.latitude, ne.longitude]);
          runStart = null;
        }
      }
    }
    return CoverageGrid(
      cellSizeM: cell,
      cellsTotal: nx * ny,
      cellsInside: inside,
      cellsCovered: coveredInside,
      percent: inside == 0 ? 0 : (1000 * coveredInside / inside).round() / 10,
      gaps: gaps,
    );
  }

  // ---------------------------------------------------------------- moisture heat map (estimate between sensors)

  /// Inverse-distance-weighted (power 2) estimate of a value over the land, on a grid of at most [maxCells]. The same
  /// maths as `geo.idw_grid` on the server: weight = 1 / distance² from the cell centre, exactly the sample's value on
  /// top of it, cells farther than [farM] from every sample flagged `far`, samples sorted first so their order never
  /// changes a digit. Rows run south to north.
  static IdwGrid idwGrid(
    List<GeoPoint> polygon,
    List<(GeoPoint, double)> samples,
    double farM, {
    int maxCells = maxGridCells,
  }) {
    final plane = _planeFor([...polygon, for (final s in samples) s.$1]);
    final ring = [for (final p in polygon) plane.toXy(p)];
    final pts = [
      for (final s in samples) (plane.toXy(s.$1).$1, plane.toXy(s.$1).$2, s.$2),
    ]..sort((a, b) {
        final c = a.$1.compareTo(b.$1);
        if (c != 0) return c;
        final d = a.$2.compareTo(b.$2);
        return d != 0 ? d : a.$3.compareTo(b.$3);
      });
    final minX = ring.map((p) => p.$1).reduce(math.min), maxX = ring.map((p) => p.$1).reduce(math.max);
    final minY = ring.map((p) => p.$2).reduce(math.min), maxY = ring.map((p) => p.$2).reduce(math.max);
    final width = math.max(maxX - minX, 1e-6), height = math.max(maxY - minY, 1e-6);
    var cell = math.max(math.sqrt(width * height / maxCells), 0.01);
    while ((width / cell).ceil() * (height / cell).ceil() > maxCells) {
      cell *= 1.02;
    }
    final nx = (width / cell).ceil(), ny = (height / cell).ceil();
    final far2 = farM * farM;
    final values = <List<double?>>[];
    final far = <List<int>>[];
    var inside = 0;
    double? lo, hi;
    for (var j = 0; j < ny; j++) {
      final y = minY + (j + 0.5) * cell;
      final rowValues = <double?>[];
      final rowFar = <int>[];
      for (var i = 0; i < nx; i++) {
        final x = minX + (i + 0.5) * cell;
        if (_state(ring, (x, y)) == 'outside') {
          rowValues.add(null);
          rowFar.add(0);
          continue;
        }
        inside++;
        var num = 0.0, den = 0.0;
        var nearest2 = double.infinity;
        double? exact;
        for (final (sx, sy, value) in pts) {
          final d2 = (x - sx) * (x - sx) + (y - sy) * (y - sy);
          nearest2 = math.min(nearest2, d2);
          if (d2 < 1e-10) {
            exact = value;
            break;
          }
          final weight = 1.0 / d2;
          num += weight * value;
          den += weight;
        }
        final estimate = ((exact ?? num / den) * 10).round() / 10;
        lo = lo == null ? estimate : math.min(lo, estimate);
        hi = hi == null ? estimate : math.max(hi, estimate);
        rowValues.add(estimate);
        rowFar.add(nearest2 > far2 ? 1 : 0);
      }
      values.add(rowValues);
      far.add(rowFar);
    }
    final sw = plane.toLatLon((minX, minY));
    final ne = plane.toLatLon((minX + nx * cell, minY + ny * cell));
    return IdwGrid(
      south: sw.latitude,
      west: sw.longitude,
      north: ne.latitude,
      east: ne.longitude,
      nx: nx,
      ny: ny,
      cellSizeM: cell,
      cellsInside: inside,
      values: values,
      far: far,
      minValue: lo,
      maxValue: hi,
    );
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
