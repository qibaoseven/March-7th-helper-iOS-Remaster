"""Pure-Python minimal pyclipper shim for RapidOCR raster post-processing.

Only offsetting simple convex polygons (the DB unclip step) is implemented.
Coordinates/rounding follow the integer behaviour expected by RapidOCR.
"""
import math

JT_SQUARE = 0
JT_ROUND = 1
JT_MITER = 2
ET_OPENBUTT = 0
ET_CLOSEDLINE = 1
ET_CLOSEDPOLYGON = 2
ET_OPENROUND = 3
ET_OPENROUND2 = 4


def _poly_area(pts):
    s = 0.0
    n = len(pts)
    for i in range(n):
        x1, y1 = pts[i]
        x2, y2 = pts[(i + 1) % n]
        s += x1 * y2 - x2 * y1
    return 0.5 * s


class PyclipperOffset:
    def __init__(self, miter_limit=2.0, arc_tolerance=0.25):
        self.miter_limit = float(miter_limit)
        self.arc_tolerance = float(arc_tolerance)
        self.paths = []

    def AddPath(self, path, join_type=JT_ROUND, end_type=ET_CLOSEDPOLYGON):
        pts = [(float(p[0]), float(p[1])) for p in path]
        if len(pts) >= 3:
            # drop duplicated closing point
            if abs(pts[0][0] - pts[-1][0]) < 1e-9 and abs(pts[0][1] - pts[-1][1]) < 1e-9:
                pts = pts[:-1]
            self.paths.append(pts)
        return True

    def AddPaths(self, paths, join_type=JT_ROUND, end_type=ET_CLOSEDPOLYGON):
        for p in paths:
            self.AddPath(p, join_type, end_type)
        return True

    def Execute(self, delta, poly_tree=None):
        out = []
        d = float(delta)
        for pts in self.paths:
            n = len(pts)
            if n < 3:
                continue
            area = _poly_area(pts)
            sign = 1.0 if area >= 0 else -1.0
            # Build offset lines for each edge along the outward normal.
            lines = []
            for i in range(n):
                x1, y1 = pts[i]
                x2, y2 = pts[(i + 1) % n]
                dx, dy = x2 - x1, y2 - y1
                L = math.hypot(dx, dy)
                if L < 1e-12:
                    continue
                # outward normal for positive-area (CCW math) polygon: (dy, -dx)
                nx, ny = (dy / L) * sign, (-dx / L) * sign
                ox, oy = x1 + nx * d, y1 + ny * d
                lines.append((ox, oy, dx, dy))
            m = len(lines)
            if m < 3:
                continue
            newpts = []
            for i in range(m):
                ax, ay, adx, ady = lines[i - 1]
                bx, by, bdx, bdy = lines[i]
                den = adx * bdy - ady * bdx
                if abs(den) < 1e-9:
                    newpts.append((bx, by))
                    continue
                t = ((bx - ax) * bdy - (by - ay) * bdx) / den
                newpts.append((ax + t * adx, ay + t * ady))
            # pyclipper returns integer points for integer input; round to nearest
            rp = [(int(round(x)), int(round(y))) for x, y in newpts]
            # de-duplicate consecutive points
            rp2 = []
            for p in rp:
                if not rp2 or p != rp2[-1]:
                    rp2.append(p)
            if len(rp2) >= 3:
                out.append(rp2)
        return out


def SimplifyPolygon(path, fill_type=0):
    return [list(path)]
