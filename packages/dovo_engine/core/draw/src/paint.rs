//! Paints: what colour each covered pixel gets.
//!
//! A paint is anything implementing [`Shader`], so paints are added without touching the canvas:
//! here solid colours, axial and radial gradients (ISO 32000-2 §8.7.4.5.3 and §8.7.4.5.4, shading
//! types 2 and 3) whose colours are a sampled function of the parameter, and pictures through a
//! [`Sampler`] (the image crate's filters). PDF's function-based and mesh shadings (types 1 and 4
//! to 7) and tiling patterns are further implementations of the same trait.

use std::ops::{Add, Sub};

use crate::geom::{Point, Transform};

/// A paint: premultiplied RGBA for each device pixel along a row.
pub trait Shader: Sync {
    /// Fills `out` with the colours of the pixels from `(x, y)` rightward, taken at the pixels'
    /// centres (`x + i + 0.5`, `y + 0.5`) in device space.
    fn shade(&self, x: usize, y: usize, out: &mut [[f32; 4]]);

    /// The one colour the paint has everywhere, if it has one (the canvas then skips shading).
    fn solid(&self) -> Option<[f32; 4]> {
        None
    }
}

/// Straight RGBA (0..1) premultiplied.
#[inline(always)]
pub fn premultiply(c: [f32; 4]) -> [f32; 4] {
    let a = c[3].clamp(0.0, 1.0);
    [c[0].clamp(0.0, 1.0) * a, c[1].clamp(0.0, 1.0) * a, c[2].clamp(0.0, 1.0) * a, a]
}

/// One colour everywhere (premultiplied).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Solid(pub [f32; 4]);

impl Solid {
    /// A solid paint of straight RGBA.
    pub fn rgba(c: [f32; 4]) -> Solid {
        Solid(premultiply(c))
    }
}

impl Shader for Solid {
    fn shade(&self, _: usize, _: usize, out: &mut [[f32; 4]]) {
        out.fill(self.0);
    }

    fn solid(&self) -> Option<[f32; 4]> {
        Some(self.0)
    }
}

/// A gradient's colours: a function of the parameter 0..1 sampled evenly (premultiplied), read
/// back with linear interpolation.
#[derive(Clone, Debug, PartialEq)]
pub struct ColorRamp {
    samples: Vec<[f32; 4]>,
}

impl ColorRamp {
    /// `count` samples (2 to 65 536) of `f`, which gives straight RGBA for a parameter 0..1:
    /// a PDF shading's function over its domain, scaled to 0..1.
    pub fn from_fn(count: usize, f: impl Fn(f64) -> [f32; 4]) -> ColorRamp {
        let n = count.clamp(2, 65_536);
        ColorRamp { samples: (0..n).map(|i| premultiply(f(i as f64 / (n - 1) as f64))).collect() }
    }

    /// Colour stops `(offset, straight RGBA)`, offsets rising within 0..1 (a stop before the
    /// previous one is moved up to it), interpolated in premultiplied colour, sampled 1 024
    /// times; the first and last stops' colours reach the ends. None without a stop.
    pub fn from_stops(stops: &[(f64, [f32; 4])]) -> Option<ColorRamp> {
        stops.first()?;
        let mut at = 0.0f64;
        let stops: Vec<(f64, [f32; 4])> = stops
            .iter()
            .map(|&(o, c)| {
                at = if o.is_finite() { o.clamp(at, 1.0) } else { at };
                (at, premultiply(c))
            })
            .collect();
        let last = stops[stops.len() - 1];
        let first = stops[0];
        let colour = |t: f64| -> [f32; 4] {
            if t <= first.0 {
                return first.1;
            }
            match stops.windows(2).find(|w| t <= w[1].0) {
                Some(w) if w[1].0 > w[0].0 => {
                    let k = ((t - w[0].0) / (w[1].0 - w[0].0)) as f32;
                    std::array::from_fn(|i| w[0].1[i] + (w[1].1[i] - w[0].1[i]) * k)
                }
                Some(w) => w[1].1,
                None => last.1,
            }
        };
        let n = 1024;
        Some(ColorRamp { samples: (0..n).map(|i| colour(i as f64 / (n - 1) as f64)).collect() })
    }

    /// The colour at `t` (clamped to 0..1).
    #[inline]
    pub fn at(&self, t: f64) -> [f32; 4] {
        let n = self.samples.len() - 1;
        let p = (t.clamp(0.0, 1.0) * n as f64) as f32;
        let i = (p as usize).min(n - 1);
        let k = p - i as f32;
        let (a, b) = (self.samples[i], self.samples[i + 1]);
        [a[0] + (b[0] - a[0]) * k, a[1] + (b[1] - a[1]) * k, a[2] + (b[2] - a[2]) * k, a[3] + (b[3] - a[3]) * k]
    }
}

/// An axial gradient (PDF shading type 2): colour `ramp(s)` along the line from `from` (s = 0)
/// to `to` (s = 1), constant across it; before and after the line, the end colours where
/// `extend` says, nothing otherwise.
#[derive(Clone, Debug)]
pub struct LinearGradient {
    from: Point,
    axis: Point,
    ramp: ColorRamp,
    extend: [bool; 2],
    inverse: Transform,
}

impl LinearGradient {
    /// The gradient in its own space, mapped to the device by `t`. None when `t` flattens the
    /// plane.
    pub fn new(from: Point, to: Point, ramp: ColorRamp, extend: [bool; 2], t: &Transform) -> Option<LinearGradient> {
        let d = to.sub(from);
        let len2 = d.dot(d);
        let axis = if len2 > 0.0 && len2.is_finite() { d.scale(1.0 / len2) } else { Point::default() };
        Some(LinearGradient { from, axis, ramp, extend, inverse: t.invert()? })
    }
}

impl Shader for LinearGradient {
    fn shade(&self, x: usize, y: usize, out: &mut [[f32; 4]]) {
        if self.axis == Point::default() {
            // An axis of no length shows nothing.
            out.fill([0.0; 4]);
            return;
        }
        // The parameter changes by a constant step along a row.
        let q = self.inverse.apply(Point::new(x as f64 + 0.5, y as f64 + 0.5));
        let s0 = q.sub(self.from).dot(self.axis);
        let ds = self.inverse.apply_vector(Point::new(1.0, 0.0)).dot(self.axis);
        for (i, o) in out.iter_mut().enumerate() {
            let s = s0 + ds * i as f64;
            *o = if (s < 0.0 && !self.extend[0]) || (s > 1.0 && !self.extend[1]) { [0.0; 4] } else { self.ramp.at(s) };
        }
    }
}

/// A radial gradient (PDF shading type 3): the circles from (`c0`, `r0`) at s = 0 to (`c1`, `r1`)
/// at s = 1, each pixel taking the colour of the largest s whose circle passes through it;
/// circles beyond either end where `extend` says.
#[derive(Clone, Debug)]
pub struct RadialGradient {
    c0: Point,
    r0: f64,
    cd: Point,
    dr: f64,
    a: f64,
    ramp: ColorRamp,
    extend: [bool; 2],
    inverse: Transform,
}

impl RadialGradient {
    /// The gradient in its own space, mapped to the device by `t`. None when `t` flattens the
    /// plane or a radius is negative.
    pub fn new(c0: Point, r0: f64, c1: Point, r1: f64, ramp: ColorRamp, extend: [bool; 2], t: &Transform) -> Option<RadialGradient> {
        if !(r0 >= 0.0 && r1 >= 0.0) {
            return None;
        }
        let (cd, dr) = (c1.sub(c0), r1 - r0);
        Some(RadialGradient { c0, r0, cd, dr, a: cd.dot(cd) - dr * dr, ramp, extend, inverse: t.invert()? })
    }

    /// The parameter at point `q`, if any circle passes through it.
    #[inline]
    fn parameter(&self, q: Point) -> Option<f64> {
        // |q - c(s)| = r(s) with c(s) = c0 + s·cd, r(s) = r0 + s·dr: a·s² - 2b·s + c = 0.
        let pd = q.sub(self.c0);
        let b = pd.dot(self.cd) + self.r0 * self.dr;
        let c = pd.dot(pd) - self.r0 * self.r0;
        let ok = |s: f64| s.is_finite() && self.r0 + s * self.dr >= 0.0 && (s >= 0.0 || self.extend[0]) && (s <= 1.0 || self.extend[1]);
        if self.a.abs() < 1e-12 * (self.cd.dot(self.cd) + self.dr * self.dr).max(1e-300) {
            let s = c / (2.0 * b);
            return ok(s).then_some(s);
        }
        let disc = b * b - self.a * c;
        if disc < 0.0 {
            return None;
        }
        let root = disc.sqrt();
        let (s1, s2) = ((b + root) / self.a, (b - root) / self.a);
        let (hi, lo) = if s1 > s2 { (s1, s2) } else { (s2, s1) };
        if ok(hi) {
            Some(hi)
        } else if ok(lo) {
            Some(lo)
        } else {
            None
        }
    }
}

impl Shader for RadialGradient {
    fn shade(&self, x: usize, y: usize, out: &mut [[f32; 4]]) {
        let q0 = self.inverse.apply(Point::new(x as f64 + 0.5, y as f64 + 0.5));
        let step = self.inverse.apply_vector(Point::new(1.0, 0.0));
        for (i, o) in out.iter_mut().enumerate() {
            *o = match self.parameter(q0.add(step.scale(i as f64))) {
                Some(s) => self.ramp.at(s),
                None => [0.0; 4],
            };
        }
    }
}

/// Where a picture's colours come from: the image crate's sampling (nearest, bilinear, bicubic)
/// over its pixels.
pub trait Sampler: Sync {
    /// The premultiplied colour at `(u, v)` in the picture's pixels (pixel `i` spans `i..i + 1`).
    fn sample(&self, u: f64, v: f64) -> [f32; 4];

    /// The colours at `(u0 + i·du, v0 + i·dv)` for each of `out` (one call a row; a sampler may
    /// do it faster than one point at a time).
    fn sample_row(&self, u0: f64, v0: f64, du: f64, dv: f64, out: &mut [[f32; 4]]) {
        for (i, o) in out.iter_mut().enumerate() {
            *o = self.sample(u0 + du * i as f64, v0 + dv * i as f64);
        }
    }
}

/// A picture as a paint, placed on the device by a transform from its pixels.
pub struct ImageShader<'a> {
    sampler: &'a dyn Sampler,
    inverse: Transform,
}

impl<'a> ImageShader<'a> {
    /// `sampler`'s picture mapped from its pixels to the device by `t` (for a PDF image, the
    /// unit square's map times the image's size). None when `t` flattens the plane.
    pub fn new(sampler: &'a dyn Sampler, t: &Transform) -> Option<ImageShader<'a>> {
        Some(ImageShader { sampler, inverse: t.invert()? })
    }
}

impl Shader for ImageShader<'_> {
    fn shade(&self, x: usize, y: usize, out: &mut [[f32; 4]]) {
        let q = self.inverse.apply(Point::new(x as f64 + 0.5, y as f64 + 0.5));
        let step = self.inverse.apply_vector(Point::new(1.0, 0.0));
        self.sampler.sample_row(q.x, q.y, step.x, step.y, out);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn grey(v: f32) -> [f32; 4] {
        [v, v, v, 1.0]
    }

    fn close(a: [f32; 4], b: [f32; 4], tol: f32) -> bool {
        a.iter().zip(b).all(|(x, y)| (x - y).abs() <= tol)
    }

    #[test]
    fn ramps_sample_functions_and_stops() {
        let r = ColorRamp::from_fn(256, |t| grey(t as f32));
        for t in [0.0, 0.1234, 0.5, 0.99, 1.0] {
            assert!(close(r.at(t), grey(t as f32), 1e-6), "{t}");
        }
        assert_eq!(r.at(-3.0), grey(0.0));
        assert_eq!(r.at(7.0), grey(1.0));
        // Stops: black to white by 0.5, then white to transparent red, premultiplied.
        let s = ColorRamp::from_stops(&[(0.0, grey(0.0)), (0.5, grey(1.0)), (1.0, [1.0, 0.0, 0.0, 0.0])]).unwrap();
        assert!(close(s.at(0.25), grey(0.5), 1e-3));
        assert!(close(s.at(0.75), [0.5, 0.5, 0.5, 0.5], 1e-3));
        // A stop out of order moves up to the one before.
        let o = ColorRamp::from_stops(&[(0.6, grey(0.0)), (0.2, grey(1.0))]).unwrap();
        assert_eq!((o.at(0.59), o.at(0.61)), (grey(0.0), grey(1.0)));
    }

    #[test]
    fn axial_gradients_extend_or_stop() {
        let ramp = ColorRamp::from_fn(256, |t| grey(t as f32));
        // From x 10 to 30 on the device (the gradient in units of 10 pixels from (1, 0) to (3, 0)).
        let t = Transform::scale(10.0, 10.0);
        let g = LinearGradient::new(Point::new(1.0, 0.0), Point::new(3.0, 0.0), ramp.clone(), [false, true], &t).unwrap();
        let mut row = [[0f32; 4]; 40];
        g.shade(0, 5, &mut row);
        assert_eq!(row[5], [0.0; 4]);
        assert!(close(row[19], grey(0.475), 1e-3));
        assert_eq!(row[35], grey(1.0));
        // Turned a quarter: constant along rows.
        let turned = LinearGradient::new(Point::new(0.0, 0.0), Point::new(0.0, 40.0), ramp, [true, true], &Transform::IDENTITY).unwrap();
        turned.shade(3, 10, &mut row);
        assert!(row.iter().all(|c| close(*c, grey(10.5 / 40.0), 1e-3)));
    }

    #[test]
    fn radial_gradients_take_the_largest_circle() {
        let ramp = ColorRamp::from_fn(256, |t| grey(t as f32));
        // Concentric: from radius 0 to 20 round (20, 20); s = distance / 20.
        let g = RadialGradient::new(Point::new(20.0, 20.0), 0.0, Point::new(20.0, 20.0), 20.0, ramp.clone(), [false, false], &Transform::IDENTITY).unwrap();
        let mut row = [[0f32; 4]; 40];
        g.shade(0, 19, &mut row);
        assert!(close(row[29], grey((9.5f64.hypot(0.5) / 20.0) as f32), 1e-3));
        g.shade(0, 0, &mut row);
        assert_eq!(row[0], [0.0; 4]);
        // Two circles side by side (a cone): from (10, 20) radius 5 to (30, 20) radius 5, extended
        // both ways. A point on the axis right of the second circle has s > 1.
        let cone = RadialGradient::new(Point::new(10.0, 20.0), 5.0, Point::new(30.0, 20.0), 5.0, ramp.clone(), [true, true], &Transform::IDENTITY).unwrap();
        cone.shade(0, 19, &mut row);
        assert_eq!(row[38], grey(1.0));
        // (19.5, 19.5) is on the circles at s = 0.226 and 0.724: the larger.
        assert!(close(row[19], grey(0.724), 0.005));
        // Off the cone's band nothing.
        cone.shade(0, 0, &mut row);
        assert_eq!(row[20], [0.0; 4]);
        // A focus inside the outer circle covers everything in it; outside it, nothing unextended.
        let focal = RadialGradient::new(Point::new(15.0, 20.0), 0.0, Point::new(20.0, 20.0), 15.0, ramp, [false, false], &Transform::IDENTITY).unwrap();
        focal.shade(0, 19, &mut row);
        assert!(row[6..34].iter().all(|c| c[3] == 1.0));
        assert_eq!(row[3], [0.0; 4]);
        assert!(RadialGradient::new(Point::default(), -1.0, Point::default(), 2.0, ColorRamp::from_fn(2, grey_f), [false; 2], &Transform::IDENTITY).is_none());
    }

    fn grey_f(t: f64) -> [f32; 4] {
        grey(t as f32)
    }

    #[test]
    fn pictures_through_a_sampler() {
        struct Checker;
        impl Sampler for Checker {
            fn sample(&self, u: f64, v: f64) -> [f32; 4] {
                let on = (u.floor() as i64 + v.floor() as i64) % 2 == 0;
                if on { [1.0; 4] } else { [0.0, 0.0, 0.0, 1.0] }
            }
        }
        // Each picture pixel 4 device pixels wide, moved 8 right.
        let t = Transform::scale(4.0, 4.0).then(&Transform::translate(8.0, 0.0));
        let s = ImageShader::new(&Checker, &t).unwrap();
        let mut row = [[0f32; 4]; 8];
        s.shade(8, 1, &mut row);
        assert_eq!(row.map(|c| c[0]), [1.0, 1.0, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0]);
    }
}
