"""An exact reference for the drawing oracle: the coverage a scene should have, computed apart from
both renderers.

Each draw is turned into exact geometry: a fill into its polygons (curves cut into thousands of
pieces, far below a pixel), a stroke into the union of its pen's pieces from ISO 32000-2 §8.5.3
(a rectangle per segment, the cap and join shapes, the dash pattern laid along the arc length, a
hairline as a one-pixel pen in device space). A pixel's coverage is the area of that geometry
inside it, integrated over 256 rows a pixel: within each row the inside spans are exact, so the
only error is the rows' midpoint rule, far below 1/255. Clips multiply coverage, pixel by pixel,
the way a coverage mask clips; draws compose source-over.
"""
import math

import numpy as np

ROWS = 256
CURVE_PIECES = 512


class Scene:
    def __init__(self, text):
        self.width = self.height = 0
        self.ops = []  # (kind, data, transform)
        t = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)
        subpaths, cur = [], None
        for line in text.splitlines():
            w = line.split("#")[0].split()
            if not w:
                continue
            op, n = w[0], [float(v) for v in w[1:] if _number(v)]
            if op == "size":
                self.width, self.height = int(n[0]), int(n[1])
            elif op == "ctm":
                t = tuple(n[:6])
            elif op == "m":
                cur = {"points": [(n[0], n[1])], "corner": [True], "closed": False}
                subpaths.append(cur)
            elif op == "l":
                cur["points"].append((n[0], n[1]))
                cur["corner"].append(True)
            elif op in ("q", "c"):
                p0 = cur["points"][-1]
                ctrl = [p0] + [(n[i], n[i + 1]) for i in range(0, len(n), 2)]
                for i in range(1, CURVE_PIECES + 1):
                    cur["points"].append(_bezier(ctrl, i / CURVE_PIECES))
                    cur["corner"].append(i == CURVE_PIECES)
            elif op == "z":
                cur["closed"] = True
            else:
                self.ops.append((op, w[1:], [s for s in subpaths if len(s["points"]) > 0], t))
                subpaths, cur = [], None

    def coverage(self):
        """The scene's exact coverage, 0..1 a pixel, as a height x width array."""
        out = np.zeros((self.height, self.width))
        clips = []
        for op, words, subpaths, t in self.ops:
            if op == "clip":
                clips.append(self._fill(subpaths, t, words[0]))
            elif op == "unclip":
                clips.pop()
            else:
                c = self._fill(subpaths, t, words[0]) if op == "fill" else self._stroke(subpaths, t, words)
                for m in clips:
                    c = c * m
                out = out + c * (1 - out)
        return out

    # Fills: polygons and a winding rule.

    def _fill(self, subpaths, t, rule):
        edges = []
        for s in subpaths:
            pts = [_apply(t, p) for p in s["points"]]
            edges += [(pts[i], pts[(i + 1) % len(pts)]) for i in range(len(pts)) if len(pts) > 1]
        edges = [(a, b) for a, b in edges if a[1] != b[1]]
        even = rule == "evenodd"

        def row(py):
            near = [(a, b) for a, b in edges if min(a[1], b[1]) < py + 1 and max(a[1], b[1]) > py]

            def spans(y):
                xs = sorted((a[0] + (y - a[1]) / (b[1] - a[1]) * (b[0] - a[0]), 1 if b[1] > a[1] else -1)
                            for a, b in near if (a[1] <= y) != (b[1] <= y))
                out, wind = [], 0
                for i, (x, d) in enumerate(xs):
                    wind += d
                    if (wind % 2 if even else wind) and i + 1 < len(xs):
                        out.append((x, xs[i + 1][0]))
                return out

            return spans

        return self._integrate(row)

    # Strokes: the union of convex pieces and pen discs.

    def _stroke(self, subpaths, t, words):
        width, miter = float(words[0]), float(words[3])
        cap, join = words[1], words[2]
        dash = [float(v) for v in words[5:]] if len(words) > 4 else []
        phase = float(words[4]) if len(words) > 4 else 0.0
        if width == 0:
            # A hairline: one device pixel wide whatever the transform; the pen works in device space.
            subpaths = [dict(s, points=[_apply(t, p) for p in s["points"]]) for s in subpaths]
            t, hw = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0), 0.5
        else:
            hw = width / 2
        polys, discs = [], []
        for s in subpaths:
            pts, corner = _dedup(s["points"], s["corner"])
            closed = s["closed"]
            if closed and len(pts) > 1 and pts[0] != pts[-1]:
                pts, corner = pts + [pts[0]], corner + [True]
            if len(pts) < 2:
                continue
            for piece, joined in _dashes(pts, corner, closed, dash, phase):
                _pen(piece, joined, hw, cap, join, miter, polys, discs)
        polys = [[_apply(t, p) for p in poly] for poly in polys]
        inv = _invert(t)
        boxes = [(min(p[1] for p in poly), max(p[1] for p in poly)) for poly in polys]
        reach = hw * math.hypot(t[1], t[3])
        dboxes = [(_apply(t, c)[1] - reach, _apply(t, c)[1] + reach) for c, _ in discs]
        ux, uy = inv[0], inv[1]

        def row(py):
            near_polys = [poly for poly, (lo, hi) in zip(polys, boxes) if lo < py + 1 and hi > py]
            near_discs = [d for d, (lo, hi) in zip(discs, dboxes) if lo < py + 1 and hi > py]
            return lambda y: _union(near_polys, near_discs, inv, ux, uy, y)

        return self._integrate(row)

    def _integrate(self, row):
        cov = np.zeros((self.height, self.width))
        edges = np.arange(self.width + 1, dtype=float)
        for py in range(self.height):
            spans = row(py)
            acc = np.zeros(self.width + 1)
            for k in range(ROWS):
                for a, b in spans(py + (k + 0.5) / ROWS):
                    # Area to the left of each pixel edge, so a pixel gets the difference.
                    acc += np.clip(edges, a, b) - a
            cov[py] = np.diff(acc) / ROWS
        return cov


def _union(polys, discs, inv, ux, uy, y):
    """The inside spans of a row through convex polygons and pen discs (circles before the
    transform, so |inv(x, y) - c| <= r is a quadratic in x)."""
    out = []
    for poly in polys:
        xs = [a[0] + (y - a[1]) / (b[1] - a[1]) * (b[0] - a[0])
              for a, b in zip(poly, poly[1:] + poly[:1]) if (a[1] <= y) != (b[1] <= y)]
        if xs:
            out.append((min(xs), max(xs)))
    for (cx, cy), r in discs:
        ox = inv[2] * y + inv[4] - cx
        oy = inv[3] * y + inv[5] - cy
        a, b, c = ux * ux + uy * uy, 2 * (ux * ox + uy * oy), ox * ox + oy * oy - r * r
        d = b * b - 4 * a * c
        if d > 0:
            q = math.sqrt(d)
            out.append(((-b - q) / (2 * a), (-b + q) / (2 * a)))
    out.sort()
    merged = []
    for a, b in out:
        if merged and a <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    return merged


def _number(v):
    try:
        float(v)
        return True
    except ValueError:
        return False


def _bezier(ctrl, s):
    while len(ctrl) > 1:
        ctrl = [((1 - s) * a[0] + s * b[0], (1 - s) * a[1] + s * b[1]) for a, b in zip(ctrl, ctrl[1:])]
    return ctrl[0]


def _apply(t, p):
    return (t[0] * p[0] + t[2] * p[1] + t[4], t[1] * p[0] + t[3] * p[1] + t[5])


def _invert(t):
    a, b, c, d, e, f = t
    det = a * d - b * c
    ia, ib, ic, id_ = d / det, -b / det, -c / det, a / det
    return (ia, ib, ic, id_, -(ia * e + ic * f), -(ib * e + id_ * f))


def _dedup(points, corner):
    pts, cs = [points[0]], [corner[0]]
    for p, c in zip(points[1:], corner[1:]):
        if p != pts[-1]:
            pts.append(p)
            cs.append(c)
        else:
            cs[-1] = cs[-1] or c
    return pts, cs


def _dashes(pts, corner, closed, dash, phase):
    """The pieces to stroke: (points, corners, ends capped?) for each dash, or the whole subpath."""
    if not dash or sum(dash) <= 0:
        yield (pts, corner, not closed), closed
        return
    pattern = dash * (2 if len(dash) % 2 else 1)
    period = sum(pattern)
    lengths = [math.dist(a, b) for a, b in zip(pts, pts[1:])]
    total = sum(lengths)
    # Where the dashes are, in arc length from the start.
    s, i, at = -(phase % period), 0, []
    while s < total:
        if i % 2 == 0 and s + pattern[i % len(pattern)] > 0:
            at.append((max(s, 0.0), min(s + pattern[i % len(pattern)], total)))
        s += pattern[i % len(pattern)]
        i += 1
    for a, b in at:
        if b <= a:
            continue
        piece, cs, run = [], [], 0.0
        for k, ln in enumerate(lengths):
            lo, hi = run, run + ln
            if hi > a and lo < b:
                p0 = _lerp(pts[k], pts[k + 1], (max(a, lo) - lo) / ln)
                p1 = _lerp(pts[k], pts[k + 1], (min(b, hi) - lo) / ln)
                if not piece:
                    piece, cs = [p0], [True]
                piece.append(p1)
                cs.append(corner[k + 1] if hi <= b else True)
            run = hi
        if len(piece) > 1:
            yield (piece, cs, True), False


def _lerp(a, b, s):
    return (a[0] + (b[0] - a[0]) * s, a[1] + (b[1] - a[1]) * s)


def _pen(piece, closed, hw, cap, join, miter, polys, discs):
    pts, corner, capped = piece
    dirs = []
    for a, b in zip(pts, pts[1:]):
        ln = math.dist(a, b)
        dirs.append(((b[0] - a[0]) / ln, (b[1] - a[1]) / ln))
    for (a, b), d in zip(zip(pts, pts[1:]), dirs):
        n = (-d[1] * hw, d[0] * hw)
        polys.append([(a[0] + n[0], a[1] + n[1]), (b[0] + n[0], b[1] + n[1]),
                      (b[0] - n[0], b[1] - n[1]), (a[0] - n[0], a[1] - n[1])])
    joins = [(pts[k], dirs[k - 1], dirs[k], corner[k]) for k in range(1, len(dirs))]
    if closed:
        joins.append((pts[0], dirs[-1], dirs[0], True))
    for p, d1, d2, real in joins:
        cross, dot = d1[0] * d2[1] - d1[1] * d2[0], d1[0] * d2[0] + d1[1] * d2[1]
        style = join if real else "bevel"  # inside a curve the pieces turn by far less than a pixel
        if style == "round":
            discs.append((p, hw))
            continue
        if abs(cross) < 1e-12 and dot > 0:
            continue
        side = -1.0 if cross > 0 else 1.0
        o1 = (-d1[1] * side, d1[0] * side)
        o2 = (-d2[1] * side, d2[0] * side)
        a1 = (p[0] + o1[0] * hw, p[1] + o1[1] * hw)
        a2 = (p[0] + o2[0] * hw, p[1] + o2[1] * hw)
        half = math.sqrt(max((1 + dot) / 2, 0.0))  # cos of half the turn = sin of half the angle
        if style == "miter" and half > 0 and 1 / half <= miter:
            k = hw / (1 + dot)
            polys.append([p, a1, (p[0] + (o1[0] + o2[0]) * k, p[1] + (o1[1] + o2[1]) * k), a2])
        else:
            polys.append([p, a1, a2])
    if capped:
        for p, d in ((pts[0], (-dirs[0][0], -dirs[0][1])), (pts[-1], dirs[-1])):
            if cap == "round":
                discs.append((p, hw))
            elif cap == "square":
                n = (-d[1] * hw, d[0] * hw)
                q = (p[0] + d[0] * hw, p[1] + d[1] * hw)
                polys.append([(p[0] + n[0], p[1] + n[1]), (q[0] + n[0], q[1] + n[1]),
                              (q[0] - n[0], q[1] - n[1]), (p[0] - n[0], p[1] - n[1])])
