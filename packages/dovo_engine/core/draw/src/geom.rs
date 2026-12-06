//! Points and affine transforms.

/// A point (or a vector) in some coordinate space.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

impl Point {
    #[inline(always)]
    pub const fn new(x: f64, y: f64) -> Point {
        Point { x, y }
    }

    #[inline(always)]
    pub fn scale(self, k: f64) -> Point {
        Point::new(self.x * k, self.y * k)
    }

    #[inline(always)]
    pub fn dot(self, o: Point) -> f64 {
        self.x * o.x + self.y * o.y
    }

    /// The z of the cross product: positive when `o` turns counter-clockwise from `self` with y
    /// up (clockwise on a screen, y down).
    #[inline(always)]
    pub fn cross(self, o: Point) -> f64 {
        self.x * o.y - self.y * o.x
    }

    #[inline(always)]
    pub fn length(self) -> f64 {
        self.x.hypot(self.y)
    }

    /// The vector turned a quarter turn: (-y, x).
    #[inline(always)]
    pub fn perp(self) -> Point {
        Point::new(-self.y, self.x)
    }

    #[inline(always)]
    pub fn is_finite(self) -> bool {
        self.x.is_finite() && self.y.is_finite()
    }
}

impl std::ops::Add for Point {
    type Output = Point;

    #[inline(always)]
    fn add(self, o: Point) -> Point {
        Point::new(self.x + o.x, self.y + o.y)
    }
}

impl std::ops::Sub for Point {
    type Output = Point;

    #[inline(always)]
    fn sub(self, o: Point) -> Point {
        Point::new(self.x - o.x, self.y - o.y)
    }
}

/// An affine map in PDF's order `[a b c d e f]`: (x, y) to (a·x + c·y + e, b·x + d·y + f).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Transform {
    pub a: f64,
    pub b: f64,
    pub c: f64,
    pub d: f64,
    pub e: f64,
    pub f: f64,
}

impl Default for Transform {
    fn default() -> Transform {
        Transform::IDENTITY
    }
}

impl Transform {
    pub const IDENTITY: Transform = Transform { a: 1.0, b: 0.0, c: 0.0, d: 1.0, e: 0.0, f: 0.0 };

    pub const fn new(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) -> Transform {
        Transform { a, b, c, d, e, f }
    }

    pub const fn translate(x: f64, y: f64) -> Transform {
        Transform::new(1.0, 0.0, 0.0, 1.0, x, y)
    }

    pub const fn scale(sx: f64, sy: f64) -> Transform {
        Transform::new(sx, 0.0, 0.0, sy, 0.0, 0.0)
    }

    /// A turn by `radians`, counter-clockwise with y up (clockwise on a screen).
    pub fn rotate(radians: f64) -> Transform {
        let (s, c) = radians.sin_cos();
        Transform::new(c, s, -s, c, 0.0, 0.0)
    }

    /// This map followed by `next` (PDF's `self × next`: `cm` with `self` concatenates `self`
    /// before the current matrix `next`).
    pub fn then(&self, next: &Transform) -> Transform {
        let n = next;
        Transform {
            a: self.a * n.a + self.b * n.c,
            b: self.a * n.b + self.b * n.d,
            c: self.c * n.a + self.d * n.c,
            d: self.c * n.b + self.d * n.d,
            e: self.e * n.a + self.f * n.c + n.e,
            f: self.e * n.b + self.f * n.d + n.f,
        }
    }

    #[inline(always)]
    pub fn apply(&self, p: Point) -> Point {
        Point::new(self.a * p.x + self.c * p.y + self.e, self.b * p.x + self.d * p.y + self.f)
    }

    /// A vector mapped without the translation.
    #[inline(always)]
    pub fn apply_vector(&self, p: Point) -> Point {
        Point::new(self.a * p.x + self.c * p.y, self.b * p.x + self.d * p.y)
    }

    pub fn determinant(&self) -> f64 {
        self.a * self.d - self.b * self.c
    }

    /// The inverse map, or None when the map flattens the plane (or isn't finite).
    pub fn invert(&self) -> Option<Transform> {
        let det = self.determinant();
        if det == 0.0 || !det.is_finite() {
            return None;
        }
        let k = 1.0 / det;
        let t = Transform {
            a: self.d * k,
            b: -self.b * k,
            c: -self.c * k,
            d: self.a * k,
            e: (self.c * self.f - self.d * self.e) * k,
            f: (self.b * self.e - self.a * self.f) * k,
        };
        [t.a, t.b, t.c, t.d, t.e, t.f].iter().all(|v| v.is_finite()).then_some(t)
    }

    /// The largest factor the map stretches a length by (its larger singular value).
    pub fn max_scale(&self) -> f64 {
        let (p, q) = (self.a * self.a + self.b * self.b, self.c * self.c + self.d * self.d);
        let r = self.a * self.c + self.b * self.d;
        let mid = (p + q) / 2.0;
        let dev = (((p - q) / 2.0).powi(2) + r * r).sqrt();
        (mid + dev).sqrt()
    }

    /// Whether the map only moves (no scale, turn or skew), so coordinates keep their fractions.
    pub fn is_translation(&self) -> bool {
        self.a == 1.0 && self.b == 0.0 && self.c == 0.0 && self.d == 1.0
    }

    pub fn is_finite(&self) -> bool {
        [self.a, self.b, self.c, self.d, self.e, self.f].iter().all(|v| v.is_finite())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(p: Point, q: Point) -> bool {
        (p.x - q.x).abs() < 1e-9 && (p.y - q.y).abs() < 1e-9
    }

    #[test]
    fn concatenation_follows_pdf_order() {
        // Scale by 2, then move by (10, 5): (1, 1) → (2, 2) → (12, 7).
        let t = Transform::scale(2.0, 2.0).then(&Transform::translate(10.0, 5.0));
        assert!(close(t.apply(Point::new(1.0, 1.0)), Point::new(12.0, 7.0)));
        let r = Transform::rotate(std::f64::consts::FRAC_PI_2);
        assert!(close(r.apply(Point::new(1.0, 0.0)), Point::new(0.0, 1.0)));
        let m = Transform::new(2.0, 1.0, -0.5, 3.0, 7.0, -4.0);
        let i = m.invert().unwrap();
        for p in [Point::new(3.0, -2.0), Point::new(-100.0, 0.25)] {
            assert!(close(i.apply(m.apply(p)), p));
            assert!(close(m.then(&i).apply(p), p));
        }
        assert!(Transform::scale(0.0, 1.0).invert().is_none());
    }

    #[test]
    fn largest_stretch() {
        assert!((Transform::scale(3.0, -0.5).max_scale() - 3.0).abs() < 1e-12);
        let t = Transform::rotate(0.7).then(&Transform::scale(2.0, 5.0));
        assert!((t.max_scale() - 5.0).abs() < 1e-12);
        let skew = Transform::new(1.0, 0.0, 1.0, 1.0, 0.0, 0.0);
        // Singular values of [[1, 1], [0, 1]]: the golden ratio and its inverse.
        assert!((skew.max_scale() - (1.0 + 5f64.sqrt()) / 2.0).abs() < 1e-12);
    }
}
