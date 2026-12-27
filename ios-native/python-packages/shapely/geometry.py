import math


class Polygon:
    def __init__(self, shell=None, holes=None):
        if shell is None:
            self._pts = []
        else:
            try:
                pts = [(float(p[0]), float(p[1])) for p in shell]
            except Exception:
                pts = []
            if len(pts) >= 2 and abs(pts[0][0]-pts[-1][0]) < 1e-12 and abs(pts[0][1]-pts[-1][1]) < 1e-12:
                pts = pts[:-1]
            self._pts = pts

    @property
    def area(self):
        pts = self._pts
        n = len(pts)
        if n < 3:
            return 0.0
        s = 0.0
        for i in range(n):
            x1, y1 = pts[i]
            x2, y2 = pts[(i + 1) % n]
            s += x1 * y2 - x2 * y1
        return abs(s) * 0.5

    @property
    def length(self):
        pts = self._pts
        n = len(pts)
        if n < 2:
            return 0.0
        s = 0.0
        for i in range(n):
            x1, y1 = pts[i]
            x2, y2 = pts[(i + 1) % n]
            s += math.hypot(x2 - x1, y2 - y1)
        return s

    @property
    def bounds(self):
        if not self._pts:
            return ()
        xs = [p[0] for p in self._pts]; ys = [p[1] for p in self._pts]
        return (min(xs), min(ys), max(xs), max(ys))

    @property
    def exterior(self):
        class _Ext:
            def __init__(self, pts): self._pts = pts
            @property
            def coords(self): return list(self._pts) + ([self._pts[0]] if self._pts else [])
        return _Ext(self._pts)


def box(*args, **kwargs):
    return Polygon()
