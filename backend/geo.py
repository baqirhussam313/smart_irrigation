"""Land boundaries: validation, area and centre of a polygon drawn on a real map.

HARD RULE: this is display and estimation only. The controller, the rules, the store, the pump safety code and the
Gemini advisor never import this module (tests/test_boundary.py checks the imports statically), and nothing here
starts, stops or limits a pump or changes an irrigation decision.

Area is computed on the WGS84 ellipsoid: every vertex goes to its authalic (equal-area) latitude and the polygon is
integrated in (longitude, authalic latitude). Edges are straight in that plane instead of true geodesics; for a field
of at most 100 ha the difference is far below a square metre. Self-intersection, overlap and the centre are computed
in a local metric plane around the polygon, which is exact enough at this size.
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Sequence

WGS84_A = 6378137.0
WGS84_F = 1 / 298.257223563
_E2 = WGS84_F * (2 - WGS84_F)
_E = math.sqrt(_E2)

MIN_VERTICES = 3
MAX_VERTICES = 50
MIN_AREA_M2 = 1.0
MAX_AREA_M2 = 1_000_000.0  # 100 hectares
MAX_SPAN_DEGREES = 0.5  # about 55 km: also keeps a polygon away from the antimeridian
MIN_EDGE_M = 0.01
_EPS = 1e-9  # square metres, for orientation tests
_ON_EDGE_M = 1e-6


class GeoError(ValueError):
    """A boundary the user must fix. `code` is stable for clients, `message_ar` is shown as is."""

    def __init__(self, code: str, message_ar: str) -> None:
        super().__init__(message_ar)
        self.code = code
        self.message_ar = message_ar


@dataclass(frozen=True)
class LatLon:
    lat: float
    lon: float


Point = tuple[float, float]


# ---------------------------------------------------------------- the ellipsoid


def _authalic_q(lat_rad: float) -> float:
    s = math.sin(lat_rad)
    es = _E * s
    return (1 - _E2) * (s / (1 - es * es) - math.log((1 - es) / (1 + es)) / (2 * _E))


def geodesic_area_m2(points: Sequence[LatLon]) -> float:
    """Area of the polygon in square metres on the WGS84 ellipsoid (always positive)."""
    q0 = _authalic_q(math.radians(sum(p.lat for p in points) / len(points)))  # shifts q near 0: no cancellation
    total = 0.0
    for i, a in enumerate(points):
        b = points[(i + 1) % len(points)]
        dlon = math.radians(b.lon - a.lon)
        total += dlon * ((_authalic_q(math.radians(a.lat)) - q0) + (_authalic_q(math.radians(b.lat)) - q0)) / 2
    return abs(total) * WGS84_A**2 / 2


# ---------------------------------------------------------------- the local metric plane


def _radii(lat_deg: float) -> tuple[float, float]:
    """Meridian radius M and prime-vertical radius N at a latitude."""
    s = math.sin(math.radians(lat_deg))
    w = 1 - _E2 * s * s
    return WGS84_A * (1 - _E2) / w**1.5, WGS84_A / math.sqrt(w)


class Plane:
    """East/north metres around an origin. Valid for the few kilometres a boundary spans."""

    def __init__(self, origin: LatLon) -> None:
        self.origin = origin
        meridian, prime = _radii(origin.lat)
        self._m_per_lat = math.radians(1) * meridian
        self._m_per_lon = math.radians(1) * prime * math.cos(math.radians(origin.lat))

    def to_xy(self, p: LatLon) -> Point:
        return ((p.lon - self.origin.lon) * self._m_per_lon, (p.lat - self.origin.lat) * self._m_per_lat)

    def to_latlon(self, xy: Point) -> LatLon:
        return LatLon(self.origin.lat + xy[1] / self._m_per_lat, self.origin.lon + xy[0] / self._m_per_lon)


def _orient(a: Point, b: Point, c: Point) -> float:
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])


def _sign(value: float) -> int:
    return 0 if abs(value) <= _EPS else (1 if value > 0 else -1)


def _within(a: Point, b: Point, p: Point) -> bool:
    """p (already collinear with a-b) lies inside the segment's bounding box."""
    return (
        min(a[0], b[0]) - _ON_EDGE_M <= p[0] <= max(a[0], b[0]) + _ON_EDGE_M
        and min(a[1], b[1]) - _ON_EDGE_M <= p[1] <= max(a[1], b[1]) + _ON_EDGE_M
    )


def _segments_touch(p1: Point, p2: Point, p3: Point, p4: Point) -> bool:
    """Any shared point at all, including an endpoint resting on the other segment."""
    d1, d2 = _sign(_orient(p3, p4, p1)), _sign(_orient(p3, p4, p2))
    d3, d4 = _sign(_orient(p1, p2, p3)), _sign(_orient(p1, p2, p4))
    if d1 * d2 < 0 and d3 * d4 < 0:
        return True
    return (
        (d1 == 0 and _within(p3, p4, p1)) or (d2 == 0 and _within(p3, p4, p2))
        or (d3 == 0 and _within(p1, p2, p3)) or (d4 == 0 and _within(p1, p2, p4))
    )


def _segments_cross(p1: Point, p2: Point, p3: Point, p4: Point) -> bool:
    """The segments pass through each other (touching or sharing an edge is not crossing)."""
    d1, d2 = _sign(_orient(p3, p4, p1)), _sign(_orient(p3, p4, p2))
    d3, d4 = _sign(_orient(p1, p2, p3)), _sign(_orient(p1, p2, p4))
    return d1 * d2 < 0 and d3 * d4 < 0


def _dist_to_segment(a: Point, b: Point, p: Point) -> float:
    dx, dy = b[0] - a[0], b[1] - a[1]
    length2 = dx * dx + dy * dy
    t = 0.0 if length2 == 0 else max(0.0, min(1.0, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / length2))
    return math.hypot(p[0] - (a[0] + t * dx), p[1] - (a[1] + t * dy))


def _point_state(ring: Sequence[Point], p: Point) -> str:
    """'inside', 'edge' or 'outside' for a point against a closed ring (even-odd rule)."""
    inside = False
    n = len(ring)
    for i in range(n):
        a, b = ring[i], ring[(i + 1) % n]
        if _dist_to_segment(a, b, p) <= _ON_EDGE_M:
            return "edge"
        if (a[1] > p[1]) != (b[1] > p[1]):
            x_cross = a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1])
            if p[0] < x_cross:
                inside = not inside
    return "inside" if inside else "outside"


def _signed_area(ring: Sequence[Point]) -> float:
    return sum(a[0] * b[1] - b[0] * a[1] for a, b in zip(ring, list(ring[1:]) + [ring[0]])) / 2


def _centroid_xy(ring: Sequence[Point]) -> Point:
    area2 = 0.0
    cx = cy = 0.0
    for a, b in zip(ring, list(ring[1:]) + [ring[0]]):
        cross = a[0] * b[1] - b[0] * a[1]
        area2 += cross
        cx += (a[0] + b[0]) * cross
        cy += (a[1] + b[1]) * cross
    if abs(area2) < 1e-12:
        return (sum(p[0] for p in ring) / len(ring), sum(p[1] for p in ring) / len(ring))
    return (cx / (3 * area2), cy / (3 * area2))


# ---------------------------------------------------------------- validation


def _plane_for(points: Sequence[LatLon]) -> Plane:
    return Plane(LatLon(sum(p.lat for p in points) / len(points), sum(p.lon for p in points) / len(points)))


def validate_ring(points: Sequence[LatLon]) -> None:
    """Raises GeoError for the first rule the polygon breaks. The ring is open: the last vertex is not the first."""
    if len(points) < MIN_VERTICES:
        raise GeoError("boundary_too_few_points", f"الحدود تحتاج {MIN_VERTICES} رؤوس على الأقل.")
    if len(points) > MAX_VERTICES:
        raise GeoError("boundary_too_many_points", f"الحدود لا تزيد عن {MAX_VERTICES} رأساً.")
    for p in points:
        if not (math.isfinite(p.lat) and math.isfinite(p.lon)) or not (-90 <= p.lat <= 90 and -180 <= p.lon <= 180):
            raise GeoError("boundary_out_of_range", "إحداثيات خارج النطاق: خط العرض بين -90 و90 وخط الطول بين -180 و180.")
    if (
        max(p.lat for p in points) - min(p.lat for p in points) > MAX_SPAN_DEGREES
        or max(p.lon for p in points) - min(p.lon for p in points) > MAX_SPAN_DEGREES
    ):
        raise GeoError("boundary_too_wide", "الحدود تمتد على مسافة كبيرة جداً. ارسم حدود الأرض فقط.")
    plane = _plane_for(points)
    ring = [plane.to_xy(p) for p in points]
    n = len(ring)
    for i in range(n):
        a, b = ring[i], ring[(i + 1) % n]
        if math.hypot(b[0] - a[0], b[1] - a[1]) < MIN_EDGE_M:
            raise GeoError("boundary_duplicate_vertex", "رأسان متطابقان أو متقاربان جداً. احذف أحدهما.")
    for i in range(n):
        a, b = ring[i], ring[(i + 1) % n]
        for j in range(i + 1, n):
            c, d = ring[j], ring[(j + 1) % n]
            if j == i + 1:  # neighbours share vertex b == c
                crossing = _folds_back(a, b, d)
            elif i == 0 and j == n - 1:  # the last edge and the first share vertex a == d
                crossing = _folds_back(c, a, b)
            else:
                crossing = _segments_touch(a, b, c, d)
            if crossing:
                raise GeoError("boundary_self_intersect", "الحدود تتقاطع مع نفسها. عدّل مواقع الرؤوس.")
    area = geodesic_area_m2(points)
    if area < MIN_AREA_M2:
        raise GeoError("boundary_area_too_small", "مساحة الأرض أقل من متر مربع واحد.")
    if area > MAX_AREA_M2:
        raise GeoError("boundary_area_too_large", "مساحة الأرض تزيد عن 100 هكتار (مليون متر مربع).")


def _folds_back(a: Point, shared: Point, c: Point) -> bool:
    """Two neighbouring edges a-shared and shared-c that lie on one line and overlap (the polygon doubles back)."""
    if _sign(_orient(a, shared, c)) != 0:
        return False
    return (shared[0] - a[0]) * (c[0] - shared[0]) + (shared[1] - a[1]) * (c[1] - shared[1]) < 0


# ---------------------------------------------------------------- results


@dataclass(frozen=True)
class BoundaryResult:
    area_m2: float
    center: LatLon
    perimeter_m: float


def measure(points: Sequence[LatLon]) -> BoundaryResult:
    """Validates, then returns the area (rounded to 0.1 m2), the centre and the perimeter."""
    validate_ring(points)
    plane = _plane_for(points)
    ring = [plane.to_xy(p) for p in points]
    perimeter = sum(math.hypot(b[0] - a[0], b[1] - a[1]) for a, b in zip(ring, ring[1:] + ring[:1]))
    center = plane.to_latlon(_centroid_xy(ring))
    return BoundaryResult(round(geodesic_area_m2(points), 1), LatLon(round(center.lat, 7), round(center.lon, 7)), round(perimeter, 1))


def polygons_overlap(a: Sequence[LatLon], b: Sequence[LatLon]) -> bool:
    """True when the two polygons share any area. Sharing only a boundary (neighbouring plots) is fine."""
    plane = _plane_for(list(a) + list(b))
    ra, rb = [plane.to_xy(p) for p in a], [plane.to_xy(p) for p in b]
    for i in range(len(ra)):
        for j in range(len(rb)):
            if _segments_cross(ra[i], ra[(i + 1) % len(ra)], rb[j], rb[(j + 1) % len(rb)]):
                return True

    def probes(ring: Sequence[Point]) -> list[Point]:
        mids = [((p[0] + q[0]) / 2, (p[1] + q[1]) / 2) for p, q in zip(ring, list(ring[1:]) + [ring[0]])]
        return list(ring) + mids + [_centroid_xy(ring)]

    return any(_point_state(rb, p) == "inside" for p in probes(ra)) or any(
        _point_state(ra, p) == "inside" for p in probes(rb)
    )


def contains(points: Sequence[LatLon], p: LatLon) -> bool:
    """True when `p` is inside the polygon or exactly on its edge (a sensor placed on the fence is still on the land)."""
    plane = _plane_for(list(points) + [p])
    return _point_state([plane.to_xy(q) for q in points], plane.to_xy(p)) != "outside"


def distance_km(a: LatLon, b: LatLon) -> float:
    """Great-circle distance, only used to tell the user how far a suggested location is from the current one."""
    p1, p2 = math.radians(a.lat), math.radians(b.lat)
    h = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(math.radians(b.lon - a.lon) / 2) ** 2
    return 2 * 6371.0088 * math.asin(min(1.0, math.sqrt(h)))


# ---------------------------------------------------------------- irrigation elements (estimates only)

MAX_GRID_CELLS = 10_000


def _tri_circle_signed_area(a: Point, b: Point, r: float) -> float:
    """Signed area of (circle of radius r at the origin) intersected with the triangle (origin, a, b)."""
    dx, dy = b[0] - a[0], b[1] - a[1]
    # |a + t d|^2 = r^2  ->  (d.d) t^2 + 2 (a.d) t + (a.a - r^2) = 0
    qa = dx * dx + dy * dy
    cuts = [0.0, 1.0]
    if qa > 0:
        qb = a[0] * dx + a[1] * dy
        qc = a[0] * a[0] + a[1] * a[1] - r * r
        disc = qb * qb - qa * qc
        if disc > 0:
            root = math.sqrt(disc)
            for t in ((-qb - root) / qa, (-qb + root) / qa):
                if 0 < t < 1:
                    cuts.append(t)
    cuts.sort()
    total = 0.0
    for t0, t1 in zip(cuts, cuts[1:]):
        p = (a[0] + dx * t0, a[1] + dy * t0)
        q = (a[0] + dx * t1, a[1] + dy * t1)
        mid = (a[0] + dx * (t0 + t1) / 2, a[1] + dy * (t0 + t1) / 2)
        cross = p[0] * q[1] - p[1] * q[0]
        if mid[0] * mid[0] + mid[1] * mid[1] <= r * r:
            total += cross / 2  # inside the circle: the plain triangle
        else:
            total += r * r * math.atan2(cross, p[0] * q[0] + p[1] * q[1]) / 2  # outside: a circular sector
    return total


def circle_polygon_area_m2(points: Sequence[LatLon], center: LatLon, radius_m: float) -> float:
    """Exact area (m2) of the part of a circle that lies inside the polygon, for any simple polygon."""
    plane = Plane(center)
    ring = [plane.to_xy(p) for p in points]  # the circle's centre is the origin
    total = sum(_tri_circle_signed_area(a, b, radius_m) for a, b in zip(ring, ring[1:] + ring[:1]))
    return abs(total)


def polyline_length_m(points: Sequence[LatLon]) -> float:
    plane = _plane_for(points)
    xy = [plane.to_xy(p) for p in points]
    return sum(math.hypot(b[0] - a[0], b[1] - a[1]) for a, b in zip(xy, xy[1:]))


def polyline_inside(ring_points: Sequence[LatLon], line: Sequence[LatLon]) -> bool:
    """Every point of the line is on the land and no segment leaves it (it may touch the boundary)."""
    plane = _plane_for(list(ring_points) + list(line))
    ring = [plane.to_xy(p) for p in ring_points]
    xy = [plane.to_xy(p) for p in line]
    if any(_point_state(ring, p) == "outside" for p in xy):
        return False
    edges = list(zip(ring, ring[1:] + ring[:1]))
    for a, b in zip(xy, xy[1:]):
        if any(_segments_cross(a, b, c, d) for c, d in edges):
            return False
        if _point_state(ring, ((a[0] + b[0]) / 2, (a[1] + b[1]) / 2)) == "outside":
            return False
    return True


def _dist_point_segment(p: Point, a: Point, b: Point) -> float:
    return _dist_to_segment(a, b, p)


def coverage_grid(
    ring_points: Sequence[LatLon],
    circles: Sequence[tuple[LatLon, float]],
    strips: Sequence[tuple[Sequence[LatLon], float]],
    max_cells: int = MAX_GRID_CELLS,
) -> dict:
    """Which part of the land no sprinkler circle and no drip strip reaches, by sampling a grid of at most `max_cells`.

    `circles` are (centre, radius in m); `strips` are (line points, half width in m). The cell size adapts to the area.
    An estimate: a cell counts as covered when its centre is. A drip strip is counted at least one cell wide. Returns the cell size, the counts, the covered percentage
    and the gaps as row runs `[south, west, north, east]` in degrees.
    """
    plane = _plane_for(ring_points)
    ring = [plane.to_xy(p) for p in ring_points]
    min_x, max_x = min(p[0] for p in ring), max(p[0] for p in ring)
    min_y, max_y = min(p[1] for p in ring), max(p[1] for p in ring)
    width, height = max(max_x - min_x, 1e-6), max(max_y - min_y, 1e-6)
    cell = max(math.sqrt(width * height / max_cells), 0.01)
    while math.ceil(width / cell) * math.ceil(height / cell) > max_cells:
        cell *= 1.02
    nx, ny = math.ceil(width / cell), math.ceil(height / cell)
    covered = [[False] * nx for _ in range(ny)]

    def cells_near(x0: float, y0: float, x1: float, y1: float):
        i0, i1 = max(0, int((x0 - min_x) // cell)), min(nx - 1, int((x1 - min_x) // cell))
        j0, j1 = max(0, int((y0 - min_y) // cell)), min(ny - 1, int((y1 - min_y) // cell))
        for j in range(j0, j1 + 1):
            for i in range(i0, i1 + 1):
                yield i, j, (min_x + (i + 0.5) * cell, min_y + (j + 0.5) * cell)

    for centre, radius in circles:
        cx, cy = plane.to_xy(centre)
        for i, j, (x, y) in cells_near(cx - radius, cy - radius, cx + radius, cy + radius):
            if (x - cx) ** 2 + (y - cy) ** 2 <= radius * radius:
                covered[j][i] = True
    for line, half in strips:
        half = max(half, cell / 2)  # a strip thinner than one cell still marks the cells it passes through
        xy = [plane.to_xy(p) for p in line]
        for a, b in zip(xy, xy[1:]):
            for i, j, (x, y) in cells_near(min(a[0], b[0]) - half, min(a[1], b[1]) - half,
                                           max(a[0], b[0]) + half, max(a[1], b[1]) + half):
                if not covered[j][i] and _dist_point_segment((x, y), a, b) <= half:
                    covered[j][i] = True

    inside = covered_inside = 0
    gaps: list[list[float]] = []
    for j in range(ny):
        run_start: int | None = None
        for i in range(nx + 1):
            is_gap = False
            if i < nx:
                x, y = min_x + (i + 0.5) * cell, min_y + (j + 0.5) * cell
                if _point_state(ring, (x, y)) != "outside":
                    inside += 1
                    if covered[j][i]:
                        covered_inside += 1
                    else:
                        is_gap = True
            if is_gap and run_start is None:
                run_start = i
            elif not is_gap and run_start is not None:
                sw = plane.to_latlon((min_x + run_start * cell, min_y + j * cell))
                ne = plane.to_latlon((min_x + i * cell, min_y + (j + 1) * cell))
                gaps.append([round(sw.lat, 7), round(sw.lon, 7), round(ne.lat, 7), round(ne.lon, 7)])
                run_start = None
    percent = round(100.0 * covered_inside / inside, 1) if inside else 0.0
    return {
        "cell_size_m": round(cell, 3), "cells_total": nx * ny, "cells_inside": inside,
        "cells_covered": covered_inside, "percent": percent, "gaps": gaps,
    }


# ---------------------------------------------------------------- moisture heat map (estimate between sensors)

IDW_POWER = 2


def idw_grid(
    ring_points: Sequence[LatLon],
    samples: Sequence[tuple[LatLon, float]],
    far_m: float,
    max_cells: int = MAX_GRID_CELLS,
    deadline: float | None = None,
) -> dict:
    """Inverse-distance-weighted (power 2) estimate of a value over the land, on a grid of at most `max_cells`.

    The value of a cell is the weighted mean of the samples, weight = 1 / distance^2 from the cell centre; on top of a
    sample it is exactly that sample's value. Cells whose nearest sample is farther than `far_m` are flagged `far`: the
    estimate there is a guess. The samples are sorted first, so the order they come in never changes a single digit.
    Raises TimeoutError when `deadline` (a time.monotonic() value) passes. Rows run south to north.
    """
    import time as _time

    plane = _plane_for(list(ring_points) + [p for p, _ in samples])
    ring = [plane.to_xy(p) for p in ring_points]
    pts = sorted((plane.to_xy(p) + (float(v),) for p, v in samples))
    min_x, max_x = min(p[0] for p in ring), max(p[0] for p in ring)
    min_y, max_y = min(p[1] for p in ring), max(p[1] for p in ring)
    width, height = max(max_x - min_x, 1e-6), max(max_y - min_y, 1e-6)
    cell = max(math.sqrt(width * height / max_cells), 0.01)
    while math.ceil(width / cell) * math.ceil(height / cell) > max_cells:
        cell *= 1.02
    nx, ny = math.ceil(width / cell), math.ceil(height / cell)
    far2 = far_m * far_m
    values: list[list[float | None]] = []
    far: list[list[int]] = []
    inside = 0
    lo = hi = None
    for j in range(ny):
        if deadline is not None and _time.monotonic() > deadline:
            raise TimeoutError("heat map took too long")
        y = min_y + (j + 0.5) * cell
        row_values: list[float | None] = []
        row_far: list[int] = []
        for i in range(nx):
            x = min_x + (i + 0.5) * cell
            if _point_state(ring, (x, y)) == "outside":
                row_values.append(None)
                row_far.append(0)
                continue
            inside += 1
            num = den = 0.0
            nearest2 = math.inf
            exact: float | None = None
            for sx, sy, value in pts:
                d2 = (x - sx) ** 2 + (y - sy) ** 2
                nearest2 = min(nearest2, d2)
                if d2 < 1e-10:
                    exact = value
                    break
                weight = 1.0 / d2 ** (IDW_POWER / 2)
                num += weight * value
                den += weight
            estimate = exact if exact is not None else num / den
            estimate = round(estimate, 1)
            lo = estimate if lo is None else min(lo, estimate)
            hi = estimate if hi is None else max(hi, estimate)
            row_values.append(estimate)
            row_far.append(1 if nearest2 > far2 else 0)
        values.append(row_values)
        far.append(row_far)
    sw = plane.to_latlon((min_x, min_y))
    ne = plane.to_latlon((min_x + nx * cell, min_y + ny * cell))
    return {
        "south": round(sw.lat, 7), "west": round(sw.lon, 7), "north": round(ne.lat, 7), "east": round(ne.lon, 7),
        "nx": nx, "ny": ny, "cell_size_m": round(cell, 3), "cells_total": nx * ny, "cells_inside": inside,
        "values": values, "far": far, "min_value": lo, "max_value": hi,
    }
