//! ICC colour profiles (ICC.1:2022 and the v2 format before it): reading the parts that convert
//! colours, and evaluating them exactly in 64-bit float.
//!
//! A profile maps device values (each 0..1) to the profile connection space (PCS: CIE XYZ or
//! L*a*b*, D50) and back. Display profiles do it with a 3 × 3 matrix and a tone curve per channel
//! (gray ones with one curve); printer and colour-space profiles with lookup pipelines: curves, a
//! matrix, and a multidimensional table (CLUT) interpolated between its grid points. Tables of
//! three inputs are interpolated tetrahedrally, more inputs linearly along the first and
//! tetrahedrally in the last three; tables indexed by L*a*b* (into the device from a Lab
//! connection space) trilinearly, as the reference colour management does (ICC leaves the
//! method open, and these tables are built expecting it).

use crate::metadata::icc::{ColourSpace, header};
use crate::raster::OpError;

/// The D50 white of the connection space.
pub const D50: [f64; 3] = [0.9642, 1.0, 0.8249];

/// Most channels a pipeline stage carries.
const MAX_CH: usize = 15;
/// Most CLUT entries read (grid points to the power of the inputs, times the outputs).
const MAX_CLUT: usize = 1 << 24;

/// A tone curve: device value (0..1) to linear value.
#[derive(Clone, Debug, PartialEq)]
pub enum Curve {
    Gamma(f64),
    /// Evenly spaced samples (0..1), interpolated linearly.
    Table(Vec<f64>),
    /// A parametric curve: function type 0 to 4, parameters g, a, b, c, d, e, f.
    Param {
        kind: u16,
        p: [f64; 7],
    },
}

impl Curve {
    pub fn eval(&self, x: f64) -> f64 {
        match self {
            Curve::Gamma(g) => {
                if *g == 1.0 {
                    x
                } else {
                    x.max(0.0).powf(*g)
                }
            }
            Curve::Table(t) => {
                let x = x.clamp(0.0, 1.0) * (t.len() - 1) as f64;
                let i = (x as usize).min(t.len().saturating_sub(2));
                let f = x - i as f64;
                if t.len() < 2 { t[0] } else { t[i] + (t[i + 1] - t[i]) * f }
            }
            Curve::Param { kind, p } => {
                let [g, a, b, c, d, e, f] = *p;
                let pw = |v: f64| v.max(0.0).powf(g);
                match kind {
                    0 => pw(x),
                    1 => {
                        if a != 0.0 && x >= -b / a {
                            pw(a * x + b)
                        } else {
                            0.0
                        }
                    }
                    2 => {
                        if a != 0.0 && x >= -b / a {
                            pw(a * x + b) + c
                        } else {
                            c
                        }
                    }
                    3 => {
                        if x >= d {
                            pw(a * x + b)
                        } else {
                            c * x
                        }
                    }
                    _ => {
                        if x >= d {
                            pw(a * x + b) + e
                        } else {
                            c * x + f
                        }
                    }
                }
            }
        }
    }

    /// The device value giving linear value `y` (the curve run backwards).
    pub fn eval_inverse(&self, y: f64) -> f64 {
        match self {
            Curve::Gamma(g) => {
                if *g == 1.0 {
                    y
                } else {
                    y.max(0.0).powf(1.0 / g)
                }
            }
            Curve::Table(t) => invert_table(t, y),
            Curve::Param { kind, p } => {
                let [g, a, b, c, d, e, f] = *p;
                let root = |v: f64| if a == 0.0 { 0.0 } else { (v.max(0.0).powf(1.0 / g) - b) / a };
                match kind {
                    0 => y.max(0.0).powf(1.0 / g),
                    1 => {
                        if y > 0.0 {
                            root(y)
                        } else if a != 0.0 {
                            -b / a
                        } else {
                            0.0
                        }
                    }
                    2 => {
                        if y > c {
                            root(y - c)
                        } else if a != 0.0 {
                            -b / a
                        } else {
                            0.0
                        }
                    }
                    3 => {
                        if y >= (a * d + b).max(0.0).powf(g) {
                            root(y)
                        } else if c != 0.0 {
                            y / c
                        } else {
                            0.0
                        }
                    }
                    _ => {
                        if y >= (a * d + b).max(0.0).powf(g) + e {
                            root(y - e)
                        } else if c != 0.0 {
                            (y - f) / c
                        } else {
                            0.0
                        }
                    }
                }
            }
        }
    }

    fn is_identity(&self) -> bool {
        matches!(self, Curve::Gamma(g) if *g == 1.0)
    }
}

/// The input of a monotonic piecewise-linear table that gives `y` (clamped to its range).
fn invert_table(t: &[f64], y: f64) -> f64 {
    let n = t.len();
    if n < 2 {
        return 0.0;
    }
    let rising = t[n - 1] >= t[0];
    let at = |i: usize| if rising { t[i] } else { -t[i] };
    let y = if rising { y } else { -y };
    if y <= at(0) {
        return 0.0;
    }
    if y >= at(n - 1) {
        return 1.0;
    }
    // The first segment whose top reaches y.
    let (mut lo, mut hi) = (0, n - 1);
    while hi - lo > 1 {
        let mid = (lo + hi) / 2;
        if at(mid) >= y { hi = mid } else { lo = mid }
    }
    let (a, b) = (at(lo), at(hi));
    let f = if b > a { (y - a) / (b - a) } else { 0.0 };
    (lo as f64 + f) / (n - 1) as f64
}

/// A multidimensional lookup table: `grid[k]` points along input k (the first input varying
/// slowest), `outputs` values (0..1) at each.
#[derive(Clone, Debug, PartialEq)]
pub struct Clut {
    pub grid: Vec<usize>,
    pub outputs: usize,
    pub data: Vec<f64>,
    /// Interpolate linearly along every input (no tetrahedra).
    pub trilinear: bool,
}

impl Clut {
    fn strides(&self) -> Vec<usize> {
        let mut s = vec![self.outputs; self.grid.len()];
        for k in (0..self.grid.len().saturating_sub(1)).rev() {
            s[k] = s[k + 1] * self.grid[k + 1];
        }
        s
    }

    pub fn eval(&self, input: &[f64], out: &mut [f64]) {
        let strides = self.strides();
        let mut pos = [(0usize, 0f64); MAX_CH];
        for (k, &g) in self.grid.iter().enumerate() {
            let x = input[k].clamp(0.0, 1.0) * (g - 1) as f64;
            let i = (x as usize).min(g.saturating_sub(2));
            pos[k] = (i, if g < 2 { 0.0 } else { x - i as f64 });
        }
        self.interp(0, 0, &strides, &pos, out);
    }

    fn interp(&self, dim: usize, base: usize, strides: &[usize], pos: &[(usize, f64)], out: &mut [f64]) {
        let n = self.grid.len() - dim;
        let o = self.outputs;
        if n == 0 {
            out[..o].copy_from_slice(&self.data[base..base + o]);
            return;
        }
        if n == 3 && !self.trilinear {
            let step = |k: usize| if self.grid[dim + k] > 1 { strides[dim + k] } else { 0 };
            let b = base + (0..3).map(|k| pos[dim + k].0 * strides[dim + k]).sum::<usize>();
            let (sx, sy, sz) = (step(0), step(1), step(2));
            let (rx, ry, rz) = (pos[dim].1, pos[dim + 1].1, pos[dim + 2].1);
            let v = |off: usize, c: usize| self.data[b + off + c];
            for (c, out) in out.iter_mut().enumerate().take(o) {
                let c0 = v(0, c);
                let (c1, c2, c3) = if rx >= ry && ry >= rz {
                    (v(sx, c) - c0, v(sx + sy, c) - v(sx, c), v(sx + sy + sz, c) - v(sx + sy, c))
                } else if rx >= rz && rz >= ry {
                    (v(sx, c) - c0, v(sx + sy + sz, c) - v(sx + sz, c), v(sx + sz, c) - v(sx, c))
                } else if rz >= rx && rx >= ry {
                    (v(sx + sz, c) - v(sz, c), v(sx + sy + sz, c) - v(sx + sz, c), v(sz, c) - c0)
                } else if ry >= rx && rx >= rz {
                    (v(sx + sy, c) - v(sy, c), v(sy, c) - c0, v(sx + sy + sz, c) - v(sx + sy, c))
                } else if ry >= rz && rz >= rx {
                    (v(sx + sy + sz, c) - v(sy + sz, c), v(sy, c) - c0, v(sy + sz, c) - v(sy, c))
                } else {
                    (v(sx + sy + sz, c) - v(sy + sz, c), v(sy + sz, c) - v(sz, c), v(sz, c) - c0)
                };
                *out = c0 + c1 * rx + c2 * ry + c3 * rz;
            }
            return;
        }
        // Linear along this input between two tables of one input fewer.
        let (i, f) = pos[dim];
        self.interp(dim + 1, base + i * strides[dim], strides, pos, out);
        if f > 0.0 && self.grid[dim] > 1 {
            let mut hi = [0f64; MAX_CH];
            self.interp(dim + 1, base + (i + 1) * strides[dim], strides, pos, &mut hi);
            for c in 0..o {
                out[c] += (hi[c] - out[c]) * f;
            }
        }
    }
}

/// One step of a lookup pipeline.
#[derive(Clone, Debug, PartialEq)]
pub enum Stage {
    Curves(Vec<Curve>),
    /// out = m · in + offset (3 × 3).
    Matrix {
        m: [f64; 9],
        offset: [f64; 3],
    },
    Clut(Clut),
}

/// How a pipeline's PCS values are encoded as 0..1.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Encoding {
    /// lut16 (v2): L* 0..100 at 0..0xFF00, a* and b* -128 at 0.
    Legacy16,
    /// lut8 and the v4 types: L* 0..100 at 0..1, a* and b* -128..127 at 0..1.
    V4,
}

/// A lookup pipeline (device to PCS, or PCS to device) and its PCS encoding.
#[derive(Clone, Debug, PartialEq)]
pub struct Lut {
    stages: Vec<Stage>,
    inputs: usize,
    outputs: usize,
    encoding: Encoding,
}

impl Lut {
    fn run(&self, input: &[f64], out: &mut [f64]) {
        let mut a = [0f64; MAX_CH];
        let mut n = self.inputs;
        a[..n].copy_from_slice(&input[..n]);
        for s in &self.stages {
            match s {
                Stage::Curves(c) => {
                    for (v, c) in a.iter_mut().zip(c) {
                        *v = c.eval(*v);
                    }
                }
                Stage::Matrix { m, offset } => {
                    let v = [a[0], a[1], a[2]];
                    for r in 0..3 {
                        a[r] = m[3 * r] * v[0] + m[3 * r + 1] * v[1] + m[3 * r + 2] * v[2] + offset[r];
                    }
                }
                Stage::Clut(t) => {
                    let mut o = [0f64; MAX_CH];
                    t.eval(&a[..n], &mut o);
                    n = t.outputs;
                    a = o;
                }
            }
        }
        out[..self.outputs].copy_from_slice(&a[..self.outputs]);
    }
}

/// The profile connection space.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pcs {
    Xyz,
    Lab,
}

/// Rendering intents, numbered as in ICC.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Intent {
    #[default]
    Perceptual = 0,
    RelativeColorimetric = 1,
    Saturation = 2,
    AbsoluteColorimetric = 3,
}

#[derive(Clone, Debug, PartialEq)]
enum Kind {
    /// Rows of the matrix give X, Y and Z from linear R, G and B.
    Matrix {
        m: [f64; 9],
        trc: [Curve; 3],
    },
    Gray(Curve),
    Lut {
        a2b: [Option<Lut>; 3],
        b2a: [Option<Lut>; 3],
    },
}

/// A colour profile, ready to convert colours.
#[derive(Clone, Debug, PartialEq)]
pub struct Profile {
    pub space: ColourSpace,
    pub pcs: Pcs,
    pub class: [u8; 4],
    pub version: (u8, u8),
    /// The media white (absolute XYZ) for the absolute intent.
    pub media_white: [f64; 3],
    kind: Kind,
}

struct Reader<'a> {
    d: &'a [u8],
}

impl<'a> Reader<'a> {
    fn bytes(&self, at: usize, n: usize) -> Result<&'a [u8], OpError> {
        self.d.get(at..at.checked_add(n).ok_or(BAD)?).ok_or(BAD)
    }
    fn u8(&self, at: usize) -> Result<u8, OpError> {
        Ok(self.bytes(at, 1)?[0])
    }
    fn u16(&self, at: usize) -> Result<u16, OpError> {
        let b = self.bytes(at, 2)?;
        Ok(u16::from_be_bytes([b[0], b[1]]))
    }
    fn u32(&self, at: usize) -> Result<u32, OpError> {
        let b = self.bytes(at, 4)?;
        Ok(u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
    }
    fn s15(&self, at: usize) -> Result<f64, OpError> {
        Ok(self.u32(at)? as i32 as f64 / 65536.0)
    }
}

const BAD: OpError = OpError::Invalid("damaged colour profile");

/// A curve (`curv` or `para`) at `at` and the bytes it takes, 4-byte aligned.
fn curve(r: &Reader<'_>, at: usize) -> Result<(Curve, usize), OpError> {
    match r.bytes(at, 4)? {
        b"curv" => {
            let n = r.u32(at + 8)? as usize;
            let len = 12 + 2 * n;
            let c = match n {
                0 => Curve::Gamma(1.0),
                1 => Curve::Gamma(r.u16(at + 12)? as f64 / 256.0),
                _ => {
                    let raw = r.bytes(at + 12, 2 * n)?;
                    Curve::Table(raw.as_chunks::<2>().0.iter().map(|b| u16::from_be_bytes(*b) as f64 / 65535.0).collect())
                }
            };
            Ok((c, (len + 3) & !3))
        }
        b"para" => {
            let kind = r.u16(at + 8)?;
            let count = *[1usize, 3, 4, 5, 7].get(kind as usize).ok_or(OpError::Invalid("parametric curve type"))?;
            let mut p = [0f64; 7];
            for (i, v) in p.iter_mut().take(count).enumerate() {
                *v = r.s15(at + 12 + 4 * i)?;
            }
            Ok((Curve::Param { kind, p }, (12 + 4 * count + 3) & !3))
        }
        _ => Err(OpError::Invalid("curve type")),
    }
}

fn curves(r: &Reader<'_>, mut at: usize, n: usize) -> Result<Vec<Curve>, OpError> {
    let mut v = Vec::with_capacity(n);
    for _ in 0..n {
        let (c, len) = curve(r, at)?;
        v.push(c);
        at += len;
    }
    Ok(v)
}

fn clut_size(grid: &[usize], outputs: usize) -> Result<usize, OpError> {
    grid.iter().try_fold(outputs, |n, &g| n.checked_mul(g)).filter(|&n| n <= MAX_CLUT).ok_or(OpError::Invalid("colour table too large"))
}

/// A `mft1` or `mft2` lookup (lut8, lut16). `xyz_in`: the input is XYZ, so its matrix applies.
fn lut_8_16(r: &Reader<'_>, at: usize, wide: bool, xyz_in: bool) -> Result<Lut, OpError> {
    let (inputs, outputs, g) = (r.u8(at + 8)? as usize, r.u8(at + 9)? as usize, r.u8(at + 10)? as usize);
    if !(1..=MAX_CH).contains(&inputs) || !(1..=MAX_CH).contains(&outputs) || g < 2 {
        return Err(OpError::Invalid("lookup table channels"));
    }
    let mut m = [0f64; 9];
    for (i, v) in m.iter_mut().enumerate() {
        *v = r.s15(at + 12 + 4 * i)?;
    }
    let (n_in, n_out, mut p, size, scale) =
        if wide { (r.u16(at + 48)? as usize, r.u16(at + 50)? as usize, at + 52, 2, 65535.0) } else { (256, 256, at + 48, 1, 255.0) };
    if n_in < 2 || n_out < 2 {
        return Err(OpError::Invalid("lookup table curves"));
    }
    let values = |p: usize, n: usize| -> Result<Vec<f64>, OpError> {
        let raw = r.bytes(p, n.checked_mul(size).ok_or(BAD)?)?;
        Ok(if wide {
            raw.as_chunks::<2>().0.iter().map(|b| u16::from_be_bytes(*b) as f64 / scale).collect()
        } else {
            raw.iter().map(|&b| b as f64 / scale).collect()
        })
    };
    let mut ins = Vec::with_capacity(inputs);
    for _ in 0..inputs {
        ins.push(Curve::Table(values(p, n_in)?));
        p += n_in * size;
    }
    let grid = vec![g; inputs];
    let n = clut_size(&grid, outputs)?;
    let data = values(p, n)?;
    p += n * size;
    let mut outs = Vec::with_capacity(outputs);
    for _ in 0..outputs {
        outs.push(Curve::Table(values(p, n_out)?));
        p += n_out * size;
    }
    let mut stages = Vec::new();
    let identity = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];
    if xyz_in && inputs == 3 && m != identity {
        stages.push(Stage::Matrix { m, offset: [0.0; 3] });
    }
    stages.push(Stage::Curves(ins));
    stages.push(Stage::Clut(Clut { grid, outputs, data, trilinear: false }));
    stages.push(Stage::Curves(outs));
    Ok(Lut { stages, inputs, outputs, encoding: if wide { Encoding::Legacy16 } else { Encoding::V4 } })
}

/// A `mAB ` (device to PCS) or `mBA ` (PCS to device) lookup.
fn lut_ab(r: &Reader<'_>, at: usize, a_to_b: bool) -> Result<Lut, OpError> {
    let (inputs, outputs) = (r.u8(at + 8)? as usize, r.u8(at + 9)? as usize);
    if !(1..=MAX_CH).contains(&inputs) || !(1..=MAX_CH).contains(&outputs) {
        return Err(OpError::Invalid("lookup table channels"));
    }
    let off = |i: usize| -> Result<Option<usize>, OpError> {
        Ok(match r.u32(at + 12 + 4 * i)? as usize {
            0 => None,
            o => Some(at + o),
        })
    };
    let (b, matrix, m, clut, a) = (off(0)?, off(1)?, off(2)?, off(3)?, off(4)?);
    let matrix_stage = |p: usize| -> Result<Stage, OpError> {
        let mut v = [0f64; 12];
        for (i, x) in v.iter_mut().enumerate() {
            *x = r.s15(p + 4 * i)?;
        }
        Ok(Stage::Matrix { m: [v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8]], offset: [v[9], v[10], v[11]] })
    };
    let (clut_in, clut_out) = (inputs, outputs);
    let clut_stage = |p: usize| -> Result<Stage, OpError> {
        let grid: Vec<usize> = r.bytes(p, clut_in)?.iter().map(|&g| g as usize).collect();
        if grid.contains(&0) {
            return Err(OpError::Invalid("colour table grid"));
        }
        let precision = r.u8(p + 16)? as usize;
        let n = clut_size(&grid, clut_out)?;
        let data = match precision {
            1 => r.bytes(p + 20, n)?.iter().map(|&v| v as f64 / 255.0).collect(),
            2 => r.bytes(p + 20, 2 * n)?.as_chunks::<2>().0.iter().map(|v| u16::from_be_bytes(*v) as f64 / 65535.0).collect(),
            _ => return Err(OpError::Invalid("colour table precision")),
        };
        Ok(Stage::Clut(Clut { grid, outputs: clut_out, data, trilinear: false }))
    };
    let mut stages = Vec::new();
    if a_to_b {
        // A curves, CLUT, M curves, matrix, B curves.
        if let Some(p) = a {
            stages.push(Stage::Curves(curves(r, p, inputs)?));
        }
        if let Some(p) = clut {
            stages.push(clut_stage(p)?);
        } else if inputs != outputs {
            return Err(OpError::Invalid("lookup without a colour table"));
        }
        if outputs == 3 {
            if let Some(p) = m {
                stages.push(Stage::Curves(curves(r, p, 3)?));
            }
            if let Some(p) = matrix {
                stages.push(matrix_stage(p)?);
            }
        }
        stages.push(Stage::Curves(curves(r, b.ok_or(BAD)?, outputs)?));
    } else {
        // B curves, matrix, M curves, CLUT, A curves.
        stages.push(Stage::Curves(curves(r, b.ok_or(BAD)?, inputs)?));
        if inputs == 3 {
            if let Some(p) = matrix {
                stages.push(matrix_stage(p)?);
            }
            if let Some(p) = m {
                stages.push(Stage::Curves(curves(r, p, 3)?));
            }
        }
        if let Some(p) = clut {
            stages.push(clut_stage(p)?);
        } else if inputs != outputs {
            return Err(OpError::Invalid("lookup without a colour table"));
        }
        if let Some(p) = a {
            stages.push(Stage::Curves(curves(r, p, outputs)?));
        }
    }
    stages.retain(|s| !matches!(s, Stage::Curves(c) if c.iter().all(Curve::is_identity)));
    Ok(Lut { stages, inputs, outputs, encoding: Encoding::V4 })
}

fn channels(space: ColourSpace) -> Option<usize> {
    match space {
        ColourSpace::Gray => Some(1),
        ColourSpace::Rgb | ColourSpace::Lab | ColourSpace::YCbCr => Some(3),
        ColourSpace::Cmyk => Some(4),
        ColourSpace::Other(_) => None,
    }
}

impl Profile {
    /// Reads a profile; fails on profiles that can't convert colours (named colour, device
    /// link, spaces other than gray, RGB, CMYK and Lab) and on damaged ones.
    pub fn from_icc(icc: &[u8]) -> Result<Profile, OpError> {
        let h = header(icc).ok_or(OpError::Invalid("not a colour profile"))?;
        let r = Reader { d: &icc[..h.size as usize] };
        let pcs = match r.bytes(20, 4)? {
            b"XYZ " => Pcs::Xyz,
            b"Lab " => Pcs::Lab,
            _ => return Err(OpError::Invalid("profile connection space")),
        };
        let dev = channels(h.colour_space).ok_or(OpError::Invalid("profile colour space"))?;
        if matches!(&h.class, b"link" | b"nmcl" | b"abst") {
            return Err(OpError::Invalid("profile class"));
        }
        let count = (r.u32(128)? as usize).min(1024);
        let mut tags = Vec::with_capacity(count);
        for i in 0..count {
            let e = 132 + 12 * i;
            let (sig, at, size) = (r.bytes(e, 4)?, r.u32(e + 4)? as usize, r.u32(e + 8)? as usize);
            if at.checked_add(size).is_none_or(|end| end > r.d.len()) {
                return Err(BAD);
            }
            tags.push((<[u8; 4]>::try_from(sig).map_err(|_| BAD)?, at));
        }
        let tag = |s: &[u8; 4]| tags.iter().find(|(t, _)| t == s).map(|&(_, at)| at);
        let xyz = |s: &[u8; 4]| -> Result<Option<[f64; 3]>, OpError> {
            match tag(s) {
                Some(at) if r.bytes(at, 4)? == b"XYZ " => Ok(Some([r.s15(at + 8)?, r.s15(at + 12)?, r.s15(at + 16)?])),
                Some(_) => Err(BAD),
                None => Ok(None),
            }
        };
        let read_lut = |s: &[u8; 4], to_pcs: bool| -> Result<Option<Lut>, OpError> {
            let Some(at) = tag(s) else { return Ok(None) };
            let xyz_in = !to_pcs && pcs == Pcs::Xyz;
            let lut = match r.bytes(at, 4)? {
                b"mft1" => lut_8_16(&r, at, false, xyz_in)?,
                b"mft2" => lut_8_16(&r, at, true, xyz_in)?,
                b"mAB " if to_pcs => lut_ab(&r, at, true)?,
                b"mBA " if !to_pcs => lut_ab(&r, at, false)?,
                _ => return Err(OpError::Invalid("lookup table type")),
            };
            let (want_in, want_out) = if to_pcs { (dev, 3) } else { (3, dev) };
            if (lut.inputs, lut.outputs) != (want_in, want_out) {
                return Err(OpError::Invalid("lookup table channels"));
            }
            let mut lut = lut;
            if !to_pcs && pcs == Pcs::Lab {
                for s in &mut lut.stages {
                    if let Stage::Clut(c) = s {
                        c.trilinear = true;
                    }
                }
            }
            Ok(Some(lut))
        };
        let a2b = [read_lut(b"A2B0", true)?, read_lut(b"A2B1", true)?, read_lut(b"A2B2", true)?];
        let b2a = [read_lut(b"B2A0", false)?, read_lut(b"B2A1", false)?, read_lut(b"B2A2", false)?];
        let kind = if a2b.iter().chain(&b2a).any(Option::is_some) {
            Kind::Lut { a2b, b2a }
        } else if dev == 3 && h.colour_space == ColourSpace::Rgb {
            let (rx, gx, bx) = (xyz(b"rXYZ")?.ok_or(BAD)?, xyz(b"gXYZ")?.ok_or(BAD)?, xyz(b"bXYZ")?.ok_or(BAD)?);
            let trc = |s: &[u8; 4]| curve(&r, tag(s).ok_or(BAD)?).map(|c| c.0);
            Kind::Matrix { m: [rx[0], gx[0], bx[0], rx[1], gx[1], bx[1], rx[2], gx[2], bx[2]], trc: [trc(b"rTRC")?, trc(b"gTRC")?, trc(b"bTRC")?] }
        } else if dev == 1 {
            Kind::Gray(curve(&r, tag(b"kTRC").ok_or(BAD)?)?.0)
        } else {
            return Err(OpError::Invalid("profile without conversions"));
        };
        if matches!(kind, Kind::Matrix { .. }) && pcs != Pcs::Xyz {
            return Err(OpError::Invalid("matrix profile with a Lab connection space"));
        }
        // Version 2 display profiles have their media white at D50.
        let wtpt = xyz(b"wtpt")?.filter(|w| w.iter().all(|&v| v > 0.0));
        let media_white = if &h.class == b"mntr" && h.version.0 < 4 { D50 } else { wtpt.unwrap_or(D50) };
        let p = Profile { space: h.colour_space, pcs, class: h.class, version: h.version, media_white, kind };
        if !p.converts_finitely() {
            return Err(OpError::Invalid("a profile whose conversions overflow"));
        }
        Ok(p)
    }

    /// Whether conversions both ways give finite values: tried at every corner and the middle of
    /// the device range (the curves are monotone between, the tables bounded) and at black, gray
    /// and white in the connection space. Damaged profiles (a curve's power in the thousands, say)
    /// overflow.
    fn converts_finitely(&self) -> bool {
        let n = self.channels();
        let device: Vec<Vec<f64>> = if n <= 4 {
            (0..3usize.pow(n as u32)).map(|k| (0..n).map(|c| (k / 3usize.pow(c as u32) % 3) as f64 / 2.0).collect()).collect()
        } else {
            [0.0, 0.5, 1.0].iter().map(|&v| vec![v; n]).collect()
        };
        let pcs: [[f64; 3]; 3] = match self.pcs {
            Pcs::Xyz => [[0.0; 3], D50.map(|v| v * 0.18), D50],
            Pcs::Lab => [[0.0; 3], [50.0, 0.0, 0.0], [100.0, 0.0, 0.0]],
        };
        let mut out = vec![0f64; n.max(3)];
        [Intent::Perceptual, Intent::RelativeColorimetric, Intent::Saturation].into_iter().all(|intent| {
            device.iter().all(|d| self.to_pcs(intent, d).is_none_or(|v| v.iter().all(|x| x.is_finite())))
                && pcs.iter().all(|&v| self.from_pcs(intent, v, &mut out[..n]).is_none() || out[..n].iter().all(|x| x.is_finite()))
        })
    }

    /// A display profile from a matrix (rows: X, Y, Z of linear R, G, B; D50-adapted) and curves.
    pub fn from_matrix(m: [f64; 9], trc: [Curve; 3]) -> Profile {
        Profile { space: ColourSpace::Rgb, pcs: Pcs::Xyz, class: *b"mntr", version: (4, 4), media_white: D50, kind: Kind::Matrix { m, trc } }
    }

    /// A gray display profile.
    pub fn gray(trc: Curve) -> Profile {
        Profile { space: ColourSpace::Gray, pcs: Pcs::Xyz, class: *b"mntr", version: (4, 4), media_white: D50, kind: Kind::Gray(trc) }
    }

    /// Device channels.
    pub fn channels(&self) -> usize {
        channels(self.space).unwrap_or(3)
    }

    /// The matrix and curves of a display profile, if it is one.
    pub fn matrix(&self) -> Option<(&[f64; 9], &[Curve; 3])> {
        match &self.kind {
            Kind::Matrix { m, trc } => Some((m, trc)),
            _ => None,
        }
    }

    /// The curve of a gray display profile, if it is one.
    pub fn gray_curve(&self) -> Option<&Curve> {
        match &self.kind {
            Kind::Gray(c) => Some(c),
            _ => None,
        }
    }

    fn lut_for(luts: &[Option<Lut>; 3], intent: Intent) -> Option<&Lut> {
        let i = match intent {
            Intent::AbsoluteColorimetric => 1,
            i => i as usize,
        };
        luts[i].as_ref().or(luts[0].as_ref())
    }

    /// Device values (0..1) to PCS values (XYZ, or L*a*b* as L 0..100) for `intent`; None when
    /// the profile has no conversion that way.
    pub fn to_pcs(&self, intent: Intent, device: &[f64]) -> Option<[f64; 3]> {
        match &self.kind {
            Kind::Matrix { m, trc } => {
                let l = [trc[0].eval(device[0]), trc[1].eval(device[1]), trc[2].eval(device[2])];
                Some(mul(m, l))
            }
            Kind::Gray(c) => {
                let y = c.eval(device[0]);
                let xyz = [D50[0] * y, y, D50[2] * y];
                Some(if self.pcs == Pcs::Lab { xyz_to_lab(xyz) } else { xyz })
            }
            Kind::Lut { a2b, .. } => {
                let lut = Self::lut_for(a2b, intent)?;
                let mut o = [0f64; MAX_CH];
                lut.run(device, &mut o);
                Some(decode(self.pcs, lut.encoding, [o[0], o[1], o[2]]))
            }
        }
    }

    /// PCS values (in this profile's PCS) to device values (0..1, `out` holds the channels).
    pub fn from_pcs(&self, intent: Intent, pcs: [f64; 3], out: &mut [f64]) -> Option<()> {
        match &self.kind {
            Kind::Matrix { m, trc } => {
                let l = mul(&invert3(m)?, pcs);
                for c in 0..3 {
                    out[c] = trc[c].eval_inverse(l[c]);
                }
            }
            Kind::Gray(c) => out[0] = c.eval_inverse(if self.pcs == Pcs::Lab { lab_to_xyz(pcs)[1] } else { pcs[1] }),
            Kind::Lut { b2a, .. } => {
                let lut = Self::lut_for(b2a, intent)?;
                lut.run(&encode(self.pcs, lut.encoding, pcs), out);
            }
        }
        Some(())
    }

    /// Whether colours convert by matrix and curves (no lookup tables).
    pub fn is_matrix_shaper(&self) -> bool {
        !matches!(self.kind, Kind::Lut { .. })
    }

    /// Writes a version 4 display profile (matrix and curves, or gray) with `description`;
    /// None for lookup-table profiles.
    pub fn to_icc(&self, description: &str) -> Option<Vec<u8>> {
        let mut tags: Vec<([u8; 4], Vec<u8>)> = Vec::new();
        let mluc = |text: &str| {
            let utf16: Vec<u8> = text.encode_utf16().flat_map(|u| u.to_be_bytes()).collect();
            let mut v = b"mluc\0\0\0\0".to_vec();
            v.extend_from_slice(&1u32.to_be_bytes());
            v.extend_from_slice(&12u32.to_be_bytes());
            v.extend_from_slice(b"enUS");
            v.extend_from_slice(&(utf16.len() as u32).to_be_bytes());
            v.extend_from_slice(&28u32.to_be_bytes());
            v.extend_from_slice(&utf16);
            v
        };
        let s15 = |v: f64| ((v * 65536.0).round() as i32).to_be_bytes();
        let xyz = |p: [f64; 3]| {
            let mut v = b"XYZ \0\0\0\0".to_vec();
            p.iter().for_each(|&c| v.extend_from_slice(&s15(c)));
            v
        };
        let curve = |c: &Curve| {
            let mut v = Vec::new();
            match c {
                Curve::Gamma(g) => {
                    v.extend_from_slice(b"para\0\0\0\0\0\0\0\0");
                    v.extend_from_slice(&s15(*g));
                }
                Curve::Param { kind, p } => {
                    v.extend_from_slice(b"para\0\0\0\0");
                    v.extend_from_slice(&kind.to_be_bytes());
                    v.extend_from_slice(&[0, 0]);
                    p.iter().take([1, 3, 4, 5, 7][*kind as usize]).for_each(|&x| v.extend_from_slice(&s15(x)));
                }
                Curve::Table(t) => {
                    v.extend_from_slice(b"curv\0\0\0\0");
                    v.extend_from_slice(&(t.len() as u32).to_be_bytes());
                    t.iter().for_each(|&x| v.extend_from_slice(&((x.clamp(0.0, 1.0) * 65535.0).round() as u16).to_be_bytes()));
                }
            }
            v
        };
        tags.push((*b"desc", mluc(description)));
        tags.push((*b"cprt", mluc("No copyright, use freely")));
        tags.push((*b"wtpt", xyz(D50)));
        match &self.kind {
            Kind::Matrix { m, trc } => {
                tags.push((*b"rXYZ", xyz([m[0], m[3], m[6]])));
                tags.push((*b"gXYZ", xyz([m[1], m[4], m[7]])));
                tags.push((*b"bXYZ", xyz([m[2], m[5], m[8]])));
                tags.push((*b"rTRC", curve(&trc[0])));
                tags.push((*b"gTRC", curve(&trc[1])));
                tags.push((*b"bTRC", curve(&trc[2])));
            }
            Kind::Gray(c) => tags.push((*b"kTRC", curve(c))),
            Kind::Lut { .. } => return None,
        }
        let mut out = vec![0u8; 128];
        let table_len = 4 + 12 * tags.len();
        let mut body: Vec<u8> = Vec::new();
        let mut entries = Vec::new();
        let mut placed: Vec<(Vec<u8>, usize)> = Vec::new();
        for (sig, data) in &tags {
            // Equal curves share their bytes.
            let at = match placed.iter().find(|(d, _)| d == data) {
                Some(&(_, at)) => at,
                None => {
                    while !body.len().is_multiple_of(4) {
                        body.push(0);
                    }
                    let at = 128 + table_len + body.len();
                    body.extend_from_slice(data);
                    placed.push((data.clone(), at));
                    at
                }
            };
            entries.push((*sig, at as u32, data.len() as u32));
        }
        out.extend_from_slice(&(tags.len() as u32).to_be_bytes());
        for (sig, at, len) in entries {
            out.extend_from_slice(&sig);
            out.extend_from_slice(&at.to_be_bytes());
            out.extend_from_slice(&len.to_be_bytes());
        }
        out.extend_from_slice(&body);
        while !out.len().is_multiple_of(4) {
            out.push(0);
        }
        let len = out.len() as u32;
        out[0..4].copy_from_slice(&len.to_be_bytes());
        out[8..12].copy_from_slice(&[4, 0x40, 0, 0]);
        out[12..16].copy_from_slice(b"mntr");
        out[16..20].copy_from_slice(if self.space == ColourSpace::Gray { b"GRAY" } else { b"RGB " });
        out[20..24].copy_from_slice(b"XYZ ");
        out[36..40].copy_from_slice(b"acsp");
        out[68..80].copy_from_slice(&[0, 0, 0xf6, 0xd6, 0, 1, 0, 0, 0, 0, 0xd3, 0x2d]);
        Some(out)
    }
}

/// PCS values from a pipeline's 0..1 outputs.
fn decode(pcs: Pcs, enc: Encoding, n: [f64; 3]) -> [f64; 3] {
    match (pcs, enc) {
        (Pcs::Xyz, _) => n.map(|v| v * 65535.0 / 32768.0),
        (Pcs::Lab, Encoding::V4) => [n[0] * 100.0, n[1] * 255.0 - 128.0, n[2] * 255.0 - 128.0],
        (Pcs::Lab, Encoding::Legacy16) => [n[0] * 65535.0 / 65280.0 * 100.0, n[1] * 65535.0 / 256.0 - 128.0, n[2] * 65535.0 / 256.0 - 128.0],
    }
}

fn encode(pcs: Pcs, enc: Encoding, v: [f64; 3]) -> [f64; 3] {
    match (pcs, enc) {
        (Pcs::Xyz, _) => v.map(|x| x * 32768.0 / 65535.0),
        (Pcs::Lab, Encoding::V4) => [v[0] / 100.0, (v[1] + 128.0) / 255.0, (v[2] + 128.0) / 255.0],
        (Pcs::Lab, Encoding::Legacy16) => [v[0] / 100.0 * 65280.0 / 65535.0, (v[1] + 128.0) * 256.0 / 65535.0, (v[2] + 128.0) * 256.0 / 65535.0],
    }
}

pub(crate) fn mul(m: &[f64; 9], v: [f64; 3]) -> [f64; 3] {
    [m[0] * v[0] + m[1] * v[1] + m[2] * v[2], m[3] * v[0] + m[4] * v[1] + m[5] * v[2], m[6] * v[0] + m[7] * v[1] + m[8] * v[2]]
}

pub(crate) fn mul3(a: &[f64; 9], b: &[f64; 9]) -> [f64; 9] {
    std::array::from_fn(|i| (0..3).map(|k| a[(i / 3) * 3 + k] * b[k * 3 + i % 3]).sum())
}

pub(crate) fn invert3(m: &[f64; 9]) -> Option<[f64; 9]> {
    let c = [
        m[4] * m[8] - m[5] * m[7],
        m[2] * m[7] - m[1] * m[8],
        m[1] * m[5] - m[2] * m[4],
        m[5] * m[6] - m[3] * m[8],
        m[0] * m[8] - m[2] * m[6],
        m[2] * m[3] - m[0] * m[5],
        m[3] * m[7] - m[4] * m[6],
        m[1] * m[6] - m[0] * m[7],
        m[0] * m[4] - m[1] * m[3],
    ];
    let det = m[0] * c[0] + m[1] * c[3] + m[2] * c[6];
    (det.abs() > 1e-12).then(|| c.map(|v| v / det))
}

/// CIE XYZ (D50-relative) to L*a*b*.
pub fn xyz_to_lab(xyz: [f64; 3]) -> [f64; 3] {
    let f = |t: f64| if t <= (24.0f64 / 116.0).powi(3) { 841.0 / 108.0 * t + 16.0 / 116.0 } else { t.cbrt() };
    let (fx, fy, fz) = (f(xyz[0] / D50[0]), f(xyz[1] / D50[1]), f(xyz[2] / D50[2]));
    [116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz)]
}

/// L*a*b* to CIE XYZ (D50-relative).
pub fn lab_to_xyz(lab: [f64; 3]) -> [f64; 3] {
    let fy = (lab[0] + 16.0) / 116.0;
    let (fx, fz) = (fy + lab[1] / 500.0, fy - lab[2] / 200.0);
    let g = |t: f64| if t <= 24.0 / 116.0 { 108.0 / 841.0 * (t - 16.0 / 116.0) } else { t * t * t };
    [g(fx) * D50[0], g(fy) * D50[1], g(fz) * D50[2]]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn curves_invert() {
        let curves = [
            Curve::Gamma(2.2),
            Curve::Param { kind: 4, p: [2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045, 0.0, 0.0] },
            Curve::Param { kind: 3, p: [2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045, 0.0, 0.0] },
            Curve::Param { kind: 1, p: [2.0, 1.2, -0.1, 0.0, 0.0, 0.0, 0.0] },
            Curve::Param { kind: 2, p: [2.0, 1.0, 0.0, 0.05, 0.0, 0.0, 0.0] },
            Curve::Table((0..=255).map(|i| (i as f64 / 255.0).powf(1.8)).collect()),
            Curve::Table(vec![1.0, 0.6, 0.0]),
        ];
        for c in &curves {
            for i in 1..100 {
                let x = i as f64 / 100.0;
                let y = c.eval(x);
                if y == c.eval(x - 0.005) {
                    continue; // a flat part has no inverse
                }
                assert!((c.eval_inverse(y) - x).abs() < 1e-9, "{c:?} at {x}");
            }
        }
    }

    #[test]
    fn lab_round_trips() {
        for xyz in [[0.2, 0.3, 0.1], D50, [0.001, 0.0005, 0.002], [0.0; 3]] {
            let back = lab_to_xyz(xyz_to_lab(xyz));
            assert!(back.iter().zip(&xyz).all(|(a, b)| (a - b).abs() < 1e-12));
        }
        assert!((xyz_to_lab(D50)[0] - 100.0).abs() < 1e-12);
    }

    #[test]
    fn tetrahedral_tables_are_exact_on_linear_data() {
        // A table of a linear function interpolates it exactly, at any number of inputs.
        for inputs in 1..=5 {
            let grid = vec![3; inputs];
            let n = 3usize.pow(inputs as u32);
            let mut data = Vec::new();
            for i in 0..n {
                let mut idx = i;
                let mut coords = vec![0.0; inputs];
                for k in (0..inputs).rev() {
                    coords[k] = (idx % 3) as f64 / 2.0;
                    idx /= 3;
                }
                data.push(coords.iter().enumerate().map(|(k, c)| c * (k + 1) as f64).sum::<f64>() / 15.0);
                data.push(1.0 - coords[0]);
            }
            let t = Clut { grid, outputs: 2, data, trilinear: inputs == 2 };
            let x: Vec<f64> = (0..inputs).map(|k| 0.13 + 0.17 * k as f64).collect();
            let mut out = [0f64; 2];
            t.eval(&x, &mut out);
            let want = x.iter().enumerate().map(|(k, c)| c * (k + 1) as f64).sum::<f64>() / 15.0;
            assert!((out[0] - want).abs() < 1e-12 && (out[1] - (1.0 - x[0])).abs() < 1e-12, "{inputs} inputs");
        }
    }

    #[test]
    fn written_profiles_read_back() {
        let p = crate::color::spaces::Space::DisplayP3.profile();
        let icc = p.to_icc("Display P3").unwrap();
        let q = Profile::from_icc(&icc).unwrap();
        let (m, _) = q.matrix().unwrap();
        assert!(m.iter().zip(p.matrix().unwrap().0).all(|(a, b)| (a - b).abs() < 1e-4));
        assert!(Profile::from_icc(&icc[..100]).is_err());
    }

    #[test]
    fn profiles_that_overflow_are_refused() {
        // sRGB with its curves' power raised to 25346 and their scale to 1.25 (a damaged file's
        // values): (1.25 x + 0.052)^25346 is infinite at x = 1.
        let mut icc = crate::color::spaces::Space::Srgb.icc();
        assert!(Profile::from_icc(&icc).is_ok());
        let mut at = 0;
        while let Some(k) = icc[at..].windows(4).position(|w| w == b"para") {
            let g = at + k + 12;
            icc[g..g + 4].copy_from_slice(&(25346i32 << 16).to_be_bytes());
            icc[g + 4..g + 8].copy_from_slice(&(5i32 << 14).to_be_bytes());
            at += k + 4;
        }
        assert!(at > 0, "parametric curves");
        assert_eq!(Profile::from_icc(&icc), Err(OpError::Invalid("a profile whose conversions overflow")));
    }
}
