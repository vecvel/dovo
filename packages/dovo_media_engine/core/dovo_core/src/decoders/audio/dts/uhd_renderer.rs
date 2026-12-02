//! The spatial renderer of Dovo's DTS-UHD decoder (ETSI TS 103 584 V1.1.1 + extended sources + Ambisonics).

use std::collections::HashSet;
use std::f32::consts::PI;

use crate::decoders::audio::dts::uhd_metadata::DtsUhdSource;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DtsUhdDirection {
    pub azimuth: f32,
    pub elevation: f32,
}

#[derive(Clone, Copy, Debug)]
struct Vec3(f32, f32, f32);

impl Vec3 {
    #[inline]
    fn dot(self, other: Self) -> f32 {
        self.0 * other.0 + self.1 * other.1 + self.2 * other.2
    }

    #[inline]
    fn cross(self, other: Self) -> Self {
        Self(
            self.1 * other.2 - self.2 * other.1,
            self.2 * other.0 - self.0 * other.2,
            self.0 * other.1 - self.1 * other.0,
        )
    }

    #[inline]
    fn normalize(self) -> Self {
        let len = self.dot(self).sqrt();
        if len > 0.0 {
            Self(self.0 / len, self.1 / len, self.2 / len)
        } else {
            self
        }
    }
}

impl DtsUhdDirection {
    pub const fn new(azimuth: f32, elevation: f32) -> Self {
        Self { azimuth, elevation }
    }

    fn cartesian(self) -> Vec3 {
        let a = self.azimuth * PI / 180.0;
        let e = self.elevation * PI / 180.0;
        Vec3(a.sin() * e.cos(), e.sin(), -a.cos() * e.cos())
    }
}

/// Matrix stored as three column vectors `c0, c1, c2`, matching `simd_float3x3(c0, c1, c2)`.
#[derive(Clone, Copy, Debug)]
struct Mat3 {
    cols: [Vec3; 3],
}

impl Mat3 {
    fn from_cols(c0: Vec3, c1: Vec3, c2: Vec3) -> Self {
        Self { cols: [c0, c1, c2] }
    }

    fn det(self) -> f32 {
        self.cols[0].dot(self.cols[1].cross(self.cols[2]))
    }

    fn inverse(self) -> Self {
        // Inverse of M = [c0 c1 c2] has rows:
        // (c1 x c2)/det, (c2 x c0)/det, (c0 x c1)/det
        let r0 = self.cols[1].cross(self.cols[2]);
        let r1 = self.cols[2].cross(self.cols[0]);
        let r2 = self.cols[0].cross(self.cols[1]);
        let inv_det = 1.0 / self.cols[0].dot(r0);
        // Store in column-major form `[Vec3(r0.x, r1.x, r2.x), ...]` or compute row-dots directly:
        Self::from_cols(
            Vec3(r0.0 * inv_det, r1.0 * inv_det, r2.0 * inv_det),
            Vec3(r0.1 * inv_det, r1.1 * inv_det, r2.1 * inv_det),
            Vec3(r0.2 * inv_det, r1.2 * inv_det, r2.2 * inv_det),
        )
    }

    #[inline]
    fn mul_vec(self, p: Vec3) -> Vec3 {
        Vec3(
            self.cols[0].0 * p.0 + self.cols[1].0 * p.1 + self.cols[2].0 * p.2,
            self.cols[0].1 * p.0 + self.cols[1].1 * p.1 + self.cols[2].1 * p.2,
            self.cols[0].2 * p.0 + self.cols[1].2 * p.1 + self.cols[2].2 * p.2,
        )
    }
}

#[derive(Clone, Debug)]
struct Triplet {
    points: (usize, usize, usize),
    inverse: Mat3,
}

/// VectorBasedPanner (TS 103 584 §6.5.2) for one speaker configuration.
#[derive(Clone, Debug)]
pub struct DtsUhdPanner {
    points: Vec<DtsUhdDirection>,
    physical: usize,
    triplets: Vec<Triplet>,
    fold_down: Vec<Vec<f32>>,
}

impl DtsUhdPanner {
    const EPSILON: f32 = 1e-6;

    pub fn new(speakers: &[DtsUhdDirection]) -> Self {
        let physical = speakers.len();
        let equatorial = Self::virtual_equatorial(speakers);
        let mut ring = equatorial.clone();
        ring.extend(speakers.iter().copied().filter(|s| s.elevation == 0.0));
        let upper: Vec<DtsUhdDirection> = if speakers.iter().any(|s| s.elevation > 0.0) {
            Vec::new()
        } else {
            ring.iter().map(|s| DtsUhdDirection::new(s.azimuth, 45.0)).collect()
        };
        let lower: Vec<DtsUhdDirection> = if speakers.iter().any(|s| s.elevation < 0.0) {
            Vec::new()
        } else {
            ring.iter().map(|s| DtsUhdDirection::new(s.azimuth, -45.0)).collect()
        };

        let mut points = Vec::with_capacity(physical + equatorial.len() + upper.len() + lower.len());
        points.extend_from_slice(speakers);
        points.extend_from_slice(&equatorial);
        points.extend_from_slice(&upper);
        points.extend_from_slice(&lower);

        let triplets = Self::hull(&points);
        let mut panner = Self {
            points,
            physical,
            triplets,
            fold_down: Vec::new(),
        };

        let mut fd_equatorial: Vec<Vec<f32>> = Vec::new();
        if !equatorial.is_empty()
            && let Some((from, to, _)) = Self::largest_gap(speakers)
        {
            let lo = from.min(to);
            let hi = from.max(to);
            for v in &equatorial {
                let az = Self::to_360(v.azimuth);
                let remapped = hi - (az - hi) / (360.0 - (hi - lo)) * (hi - lo);
                let mut h = panner.hull_pan(DtsUhdDirection::new(remapped, 0.0));
                h.truncate(physical);
                fd_equatorial.push(h);
            }
        }

        let mut fold_down = fd_equatorial.clone();
        let spread_angles = [-45.0f32, 0.0, 45.0];
        let half_pow = 10.0f32.powf(-3.0 / 20.0);
        let spread_gains = [half_pow, 1.0, half_pow];
        for v in upper.iter().chain(lower.iter()) {
            let mut fd = vec![0.0f32; panner.points.len()];
            for (&angle, &g) in spread_angles.iter().zip(spread_gains.iter()) {
                let h = panner.hull_pan(DtsUhdDirection::new(Self::wrap(v.azimuth + angle), 0.0));
                for i in 0..fd.len() {
                    fd[i] = (fd[i] * fd[i] + h[i] * g * h[i] * g).sqrt();
                }
            }
            for (k, fd_eq) in fd_equatorial.iter().enumerate() {
                let gv = fd[physical + k];
                for s in 0..physical {
                    fd[s] += gv * fd_eq[s];
                }
            }
            fd.truncate(physical);
            fold_down.push(fd);
        }
        panner.fold_down = fold_down;
        panner
    }

    pub fn pan(&self, direction: DtsUhdDirection) -> Vec<f32> {
        let h = self.hull_pan(direction);
        let mut g = h[..self.physical].to_vec();
        for (v, fd) in self.fold_down.iter().enumerate() {
            let gv = h[self.physical + v];
            if gv == 0.0 {
                continue;
            }
            for s in 0..self.physical {
                g[s] += gv * fd[s];
            }
        }
        let power: f32 = g.iter().map(|&v| v * v).sum();
        if power <= 0.0 || power.is_nan() {
            let p = direction.cartesian();
            if let Some(nearest) = (0..self.physical).max_by(|&a, &b| {
                self.points[a]
                    .cartesian()
                    .dot(p)
                    .total_cmp(&self.points[b].cartesian().dot(p))
            }) {
                g[nearest] = 1.0;
            }
            return g;
        }
        let norm = 1.0 / power.sqrt();
        for v in &mut g {
            *v *= norm;
        }
        g
    }

    fn hull_pan(&self, direction: DtsUhdDirection) -> Vec<f32> {
        let mut gain = vec![0.0f32; self.points.len()];
        let p = direction.cartesian();
        let mut significant = HashSet::<usize>::new();
        let mut panned = HashSet::<usize>::new();
        let edge = |a: usize, b: usize| -> usize { (a.min(b) << 16) | a.max(b) };
        let e = Self::EPSILON;
        let mut count = 0usize;
        for t in &self.triplets {
            let g = t.inverse.mul_vec(p);
            if g.0 < -e || g.1 < -e || g.2 < -e {
                continue;
            }
            let gx = g.0.max(0.0);
            let gy = g.1.max(0.0);
            let gz = g.2.max(0.0);
            let (i, j, k) = t.points;
            let strong = usize::from(gx > e) + usize::from(gy > e) + usize::from(gz > e);
            if strong == 2 {
                let s = if gx > e && gy > e {
                    edge(i, j)
                } else if gx > e && gz > e {
                    edge(i, k)
                } else {
                    edge(j, k)
                };
                if panned.contains(&s) {
                    continue;
                }
                significant.insert(s);
            }
            let edges = [edge(i, j), edge(i, k), edge(j, k)];
            if edges
                .iter()
                .any(|ed| significant.contains(ed) && panned.contains(ed))
            {
                continue;
            }
            for ed in edges {
                panned.insert(ed);
            }
            gain[i] += gx;
            gain[j] += gy;
            gain[k] += gz;
            count += 1;
        }
        if count > 1 {
            let inv = 1.0 / count as f32;
            for v in &mut gain {
                *v *= inv;
            }
        }
        gain
    }

    fn hull(points: &[DtsUhdDirection]) -> Vec<Triplet> {
        let v: Vec<Vec3> = points.iter().map(|p| p.cartesian()).collect();
        let mut out = Vec::new();
        let n = points.len();
        if n < 3 {
            return out;
        }
        for i in 0..(n - 2) {
            for j in (i + 1)..(n - 1) {
                for k in (j + 1)..n {
                    let (mut a, b, mut c) = (i, j, k);
                    let els = [points[a].elevation, points[b].elevation, points[c].elevation];
                    let upper = els.iter().all(|&e| e >= 0.0);
                    let lower = els.iter().all(|&e| e <= 0.0);
                    if !upper && !lower {
                        continue;
                    }
                    if Mat3::from_cols(v[a], v[b], v[c]).det() < 0.0 {
                        std::mem::swap(&mut a, &mut c);
                    }
                    let m = Mat3::from_cols(v[a], v[b], v[c]);
                    if m.det().abs() <= 1e-5 {
                        continue;
                    }
                    let inverse = m.inverse();
                    let equator = els.iter().all(|&e| e == 0.0);
                    let mut facet = true;
                    for l in 0..n {
                        if !equator && upper && points[l].elevation < 0.0 {
                            continue;
                        }
                        if !equator && lower && points[l].elevation > 0.0 {
                            continue;
                        }
                        let g = inverse.mul_vec(v[l]);
                        if g.0 + g.1 + g.2 > 1.0 + Self::EPSILON {
                            facet = false;
                            break;
                        }
                    }
                    if facet {
                        out.push(Triplet {
                            points: (a, b, c),
                            inverse,
                        });
                    }
                }
            }
        }
        out
    }

    #[inline]
    fn to_360(az: f32) -> f32 {
        az - (az / 360.0).floor() * 360.0
    }

    #[inline]
    fn wrap(az: f32) -> f32 {
        let a = Self::to_360(az + 180.0) - 180.0;
        if a == -180.0 {
            180.0
        } else {
            a
        }
    }

    fn largest_gap(speakers: &[DtsUhdDirection]) -> Option<(f32, f32, f32)> {
        let mut ring: Vec<f32> = speakers
            .iter()
            .filter(|s| s.elevation == 0.0)
            .map(|s| Self::to_360(s.azimuth))
            .collect();
        if ring.is_empty() {
            return None;
        }
        ring.sort_by(|a, b| a.total_cmp(b));
        let first = ring[0];
        ring.push(first + 360.0);
        let mut best: Option<(f32, f32, f32)> = None;
        for i in 1..ring.len() {
            let gap = ring[i] - ring[i - 1];
            if best.map(|b| gap > b.2).unwrap_or(true) {
                best = Some((ring[i - 1], ring[i], gap));
            }
        }
        best
    }

    fn virtual_equatorial(speakers: &[DtsUhdDirection]) -> Vec<DtsUhdDirection> {
        let Some((from, _, gap)) = Self::largest_gap(speakers) else {
            return Vec::new();
        };
        if gap <= 180.0 {
            return Vec::new();
        }
        vec![
            DtsUhdDirection::new(Self::wrap(from + gap / 3.0), 0.0),
            DtsUhdDirection::new(Self::wrap(from + 2.0 * gap / 3.0), 0.0),
        ]
    }
}

/// EMASmoother (TS 103 584 5.2.4): per-sample exponential smoothing of one gain.
#[derive(Clone, Copy, Debug, Default)]
pub struct DtsUhdSmoother {
    pub previous: f32,
}

impl DtsUhdSmoother {
    pub fn apply(&mut self, target: f32, lambda: f32, source: &[f32], destination: &mut [f32]) {
        let mut g = self.previous;
        if lambda <= 0.0 {
            g = target;
            if g != 0.0 {
                for (dst, &src) in destination.iter_mut().zip(source.iter()) {
                    *dst += g * src;
                }
            }
        } else {
            let a = 1.0 - lambda;
            for (dst, &src) in destination.iter_mut().zip(source.iter()) {
                g += (target - g) * a;
                *dst += g * src;
            }
        }
        self.previous = g;
    }
}

pub fn spatial_gains(
    panner: &DtsUhdPanner,
    s: &DtsUhdSource,
    divergence: bool,
    speakers: usize,
    full_band: &[usize],
) -> Vec<f32> {
    let mut power = vec![0.0f32; speakers];
    let centre = DtsUhdDirection::new(s.azimuth, s.elevation);
    let directions = spread(centre, s.spread, s.spread_two, divergence);
    for d in directions {
        let g = panner.pan(d);
        for i in 0..g.len().min(speakers) {
            power[i] += g[i] * g[i];
        }
    }
    let total: f32 = power.iter().sum();
    if total > 0.0 {
        for v in &mut power {
            *v /= total;
        }
    }
    let (r0, r1) = (s.radius, s.aux_radius);
    let radii: Vec<f32> = if (r1 - r0).abs() < 1e-3 {
        vec![r0]
    } else {
        (0..5).map(|i| r0 + (r1 - r0) * i as f32 / 4.0).collect()
    };
    let mut out = vec![0.0f32; speakers];
    let even = 1.0 / full_band.len().max(1) as f32;
    let is_full: Vec<bool> = (0..speakers).map(|i| full_band.contains(&i)).collect();
    for &r in &radii {
        let inside = r.clamp(0.0, 1.0);
        let attenuation = if r > 1.0 { 1.0 / (r * r) } else { 1.0 };
        for i in 0..speakers {
            let uniform = if is_full[i] { even } else { 0.0 };
            out[i] += attenuation * (inside * power[i] + (1.0 - inside) * uniform);
        }
    }
    let denom = radii.len() as f32;
    for v in &mut out {
        *v = (*v / denom).sqrt();
    }
    out
}

pub fn spread(c: DtsUhdDirection, one: f32, two: f32, divergence: bool) -> Vec<DtsUhdDirection> {
    if !(one > 0.0 || two > 0.0) {
        return vec![c];
    }
    let steps = |extent: f32| -> usize { ((extent / 5.0).ceil() as usize).max(1) };
    let mut out = Vec::new();
    if !divergence {
        let na = if one > 0.0 { steps(one) } else { 0 };
        let ne = if two > 0.0 { steps(two) } else { 0 };
        for i in 0..=na {
            for j in 0..=ne {
                let az = if na == 0 {
                    c.azimuth
                } else {
                    c.azimuth - one / 2.0 + one * i as f32 / na as f32
                };
                let el = if ne == 0 {
                    c.elevation
                } else {
                    c.elevation - two / 2.0 + two * j as f32 / ne as f32
                };
                out.push(DtsUhdDirection::new(az, el.clamp(-90.0, 90.0)));
            }
        }
        return out;
    }
    if one > 0.0 {
        let n = steps(one);
        for i in 0..=n {
            out.push(DtsUhdDirection::new(
                c.azimuth - one / 2.0 + one * i as f32 / n as f32,
                c.elevation,
            ));
        }
    }
    if two > 0.0 {
        let axis = c.cartesian();
        let helper = if axis.1.abs() < 0.9 {
            Vec3(0.0, 1.0, 0.0)
        } else {
            Vec3(1.0, 0.0, 0.0)
        };
        let u = axis.cross(helper).normalize();
        let v = axis.cross(u);
        let half = (two / 2.0).min(180.0) * PI / 180.0;
        let rings = steps(two / 2.0);
        out.push(c);
        for r in 1..=rings {
            let theta = half * r as f32 / rings as f32;
            let around = ((360.0 * theta.sin() / 5.0).ceil() as usize).max(4);
            let ct = theta.cos();
            let st = theta.sin();
            for k in 0..around {
                let phi = 2.0 * PI * k as f32 / around as f32;
                let cp = phi.cos();
                let sp = phi.sin();
                let p = Vec3(
                    ct * axis.0 + st * (cp * u.0 + sp * v.0),
                    ct * axis.1 + st * (cp * u.1 + sp * v.1),
                    ct * axis.2 + st * (cp * u.2 + sp * v.2),
                );
                let el = p.1.clamp(-1.0, 1.0).asin() * 180.0 / PI;
                let az = p.0.atan2(-p.2) * 180.0 / PI;
                out.push(DtsUhdDirection::new(az, el));
            }
        }
    }
    if out.is_empty() {
        vec![c]
    } else {
        out
    }
}

pub fn ambisonic_harmonics(order: usize, d: DtsUhdDirection) -> Vec<f32> {
    let az = -(d.azimuth as f64) * std::f64::consts::PI / 180.0;
    let el = (d.elevation as f64) * std::f64::consts::PI / 180.0;
    let x = el.sin();
    let c = el.cos();
    let mut out = vec![0.0f32; (order + 1) * (order + 1)];
    for n in 0..=order {
        for m in 0..=n {
            let mut pmm = 1.0f64;
            if m > 0 {
                for i in 1..=m {
                    pmm *= (2 * i - 1) as f64 * c;
                }
            }
            let mut p = pmm;
            if n > m {
                let mut pm1 = x * (2 * m + 1) as f64 * pmm;
                if n == m + 1 {
                    p = pm1;
                } else {
                    let mut pm2 = pmm;
                    for l in (m + 2)..=n {
                        let pl = (x * (2 * l - 1) as f64 * pm1 - (l + m - 1) as f64 * pm2) / (l - m) as f64;
                        pm2 = pm1;
                        pm1 = pl;
                    }
                    p = pm1;
                }
            }
            let mut ratio = 1.0f64;
            if m > 0 {
                for k in (n - m + 1)..=(n + m) {
                    ratio /= k as f64;
                }
            }
            let norm = (if m == 0 { 1.0 } else { 2.0 } * ratio).sqrt();
            out[n * n + n + m] = (norm * p * (m as f64 * az).cos()) as f32;
            if m > 0 {
                out[n * n + n - m] = (norm * p * (m as f64 * az).sin()) as f32;
            }
        }
    }
    out
}

pub fn ambisonic_decoder(order: usize, panner: &DtsUhdPanner, speakers: usize) -> Vec<f32> {
    let rows = (order + 1) * (order + 1);
    let directions = sphere(240);
    let angle = 137.9f64 / (order as f64 + 1.51) * std::f64::consts::PI / 180.0;
    let mut weights = vec![1.0f64; order + 1];
    if order >= 1 {
        weights[1] = angle.cos();
    }
    if order >= 2 {
        for n in 2..=order {
            weights[n] =
                ((2 * n - 1) as f64 * angle.cos() * weights[n - 1] - (n - 1) as f64 * weights[n - 2]) / n as f64;
        }
    }
    let mut d = vec![0.0f32; speakers * rows];
    let mut shs = Vec::with_capacity(directions.len());
    for &dir in &directions {
        let g = panner.pan(dir);
        let y = ambisonic_harmonics(order, dir);
        for s in 0..speakers.min(g.len()) {
            if g[s] == 0.0 {
                continue;
            }
            for (n, &weight) in weights.iter().enumerate().take(order + 1) {
                let w = ((2 * n + 1) as f64 * weight) as f32 / directions.len() as f32;
                for acn in (n * n)..((n + 1) * (n + 1)) {
                    d[s * rows + acn] += g[s] * w * y[acn];
                }
            }
        }
        shs.push(y);
    }
    let mut power = 0.0f32;
    for y in &shs {
        for s in 0..speakers {
            let mut v = 0.0f32;
            for acn in 0..rows {
                v += d[s * rows + acn] * y[acn];
            }
            power += v * v;
        }
    }
    power /= shs.len() as f32;
    if power > 0.0 {
        let k = 1.0 / power.sqrt();
        for v in &mut d {
            *v *= k;
        }
    }
    d
}

pub fn sphere(count: usize) -> Vec<DtsUhdDirection> {
    let golden = PI * (3.0 - 5.0f32.sqrt());
    (0..count)
        .map(|i| {
            let y = 1.0 - 2.0 * (i as f32 + 0.5) / count as f32;
            let az = ((golden * i as f32) % (2.0 * PI)) * 180.0 / PI;
            DtsUhdDirection::new(if az > 180.0 { az - 360.0 } else { az }, y.asin() * 180.0 / PI)
        })
        .collect()
}
