//! Colour spaces (ISO 32000-2 section 8.6), read from their names and arrays and converted to
//! sRGB for display.
//!
//! CIE-based colours map relative to their white point (the space's white becomes sRGB's white,
//! adapted with the Bradford transform), as the relative colorimetric intent does. ICC-based
//! colours go through their profile to the D50 connection space and from there to sRGB. Many
//! colours at once (an image) go through a lookup grid built once per space and conversion.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use dovo_image::color::profile::{D50, Pcs, lab_to_xyz};
use dovo_image::color::spaces::{D65, SRGB_PRIMARIES, adaptation, rgb_matrix};
use dovo_image::color::transfer::{linear_to_srgb, srgb_to_linear};
use dovo_image::color::{Grid, Intent, Profile};
use dovo_image::metadata::icc::ColourSpace as IccSpace;

use crate::document::Document;
use crate::error::{Error, Result};
use crate::function::Functions;
use crate::object::{Dict, Name, Object};

/// How deep colour spaces may nest (an Indexed space over a Separation over an ICC space, names
/// looked up in the resources).
const MAX_DEPTH: usize = 8;
/// Most colorants of a DeviceN space (section 8.6.6.5).
const MAX_COLORANTS: usize = 32;
/// Points along each input of the lookup grids, by inputs (1, 3, 4).
const GRID_1: usize = 256;
const GRID_3: usize = 33;
const GRID_4: usize = 17;
/// Conversions whose grids one space keeps.
const KEPT_GRIDS: usize = 4;
/// Intervals of the table encoding linear light to sRGB for rows.
const ENCODE_POINTS: usize = 4096;

/// How device CMYK and ICC-based colours convert.
#[derive(Clone, Debug, Default)]
pub struct Conversion {
    /// The output profile DeviceCMYK colours convert through. With none, DeviceCMYK converts by
    /// the plain formula of section 10.4.2.4 (red = 1 - min(1, cyan + black) and so on).
    pub cmyk: Option<Arc<Profile>>,
    /// The rendering intent for ICC profiles.
    pub intent: Intent,
}

impl Conversion {
    /// Whether two conversions give the same colours (the same profile, not an equal one).
    fn same(&self, other: &Conversion) -> bool {
        self.intent == other.intent
            && match (&self.cmyk, &other.cmyk) {
                (Some(a), Some(b)) => Arc::ptr_eq(a, b),
                (a, b) => a.is_none() && b.is_none(),
            }
    }

    /// The CMYK output profile, when it is one.
    fn cmyk_profile(&self) -> Option<&Profile> {
        self.cmyk.as_deref().filter(|p| p.channels() == 4)
    }
}

/// A colour space.
#[derive(Debug)]
pub enum ColourSpace {
    DeviceGray,
    DeviceRgb,
    DeviceCmyk,
    /// Gray with a gamma. The white and black points don't change the colour shown: it is
    /// mapped relative to the white.
    CalGray {
        gamma: f32,
        cache: RowCache,
    },
    /// `to_srgb` takes linear A, B and C (after the gammas) to linear sRGB.
    CalRgb {
        gamma: [f32; 3],
        to_srgb: [f64; 9],
        cache: RowCache,
    },
    /// `white` is the white point (Y = 1); `range` the a* and b* ranges; `to_srgb` takes XYZ
    /// relative to the white to linear sRGB.
    Lab {
        white: [f64; 3],
        range: [[f32; 2]; 2],
        to_srgb: [f64; 9],
        cache: RowCache,
    },
    /// A profile with 1, 3 or 4 channels that reads and converts.
    Icc {
        profile: Arc<Profile>,
        range: Vec<[f32; 2]>,
        cache: RowCache,
    },
    /// `lookup` holds `hival + 1` colours of the base's components, a byte each.
    Indexed {
        base: Arc<ColourSpace>,
        hival: u8,
        lookup: Vec<u8>,
        cache: RowCache,
    },
    Separation {
        name: Name,
        alternate: Arc<ColourSpace>,
        tint: Functions,
        cache: RowCache,
    },
    DeviceN {
        names: Vec<Name>,
        alternate: Arc<ColourSpace>,
        tint: Functions,
        cache: RowCache,
    },
    /// A pattern; uncoloured patterns take their colour in `base`.
    Pattern {
        base: Option<Arc<ColourSpace>>,
    },
}

/// A space's fast conversions for many colours, built once per conversion when enough colours
/// have gone through it one by one to pay for the grid.
#[derive(Default)]
pub struct RowCache {
    fast: Mutex<Vec<(Conversion, Arc<Fast>)>>,
    exact: AtomicUsize,
}

impl std::fmt::Debug for RowCache {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("RowCache")
    }
}

enum Fast {
    /// Indexed: every index's colour.
    Palette(Vec<[f32; 3]>),
    /// A grid over the components, each mapped from its range onto 0..1 by `(v - lo) * scale`.
    /// `linear`: the grid holds linear sRGB not yet clipped, encoded after interpolating, so
    /// colours outside sRGB (which CIE-based and ICC spaces of three and four components have)
    /// don't bend the interpolation where they clip.
    Grid { grid: Grid, lo: [f32; 4], scale: [f32; 4], linear: bool },
}

impl ColourSpace {
    /// A colour space from a name or array; names other than the device families and Pattern are
    /// looked up in `resources`' /ColorSpace. Inline-image abbreviations G, RGB, CMYK, I accepted.
    /// When a device space is named directly and `resources` has /DefaultGray, /DefaultRGB or
    /// /DefaultCMYK (§8.6.5.6), that space is used instead.
    pub fn load(doc: &Document, object: &Object, resources: Option<&Dict>) -> Result<Arc<ColourSpace>> {
        load_at(doc, object, resources, 0, true)
    }

    pub fn components(&self) -> usize {
        match self {
            ColourSpace::DeviceGray | ColourSpace::CalGray { .. } | ColourSpace::Indexed { .. } | ColourSpace::Separation { .. } => 1,
            ColourSpace::DeviceRgb | ColourSpace::CalRgb { .. } | ColourSpace::Lab { .. } => 3,
            ColourSpace::DeviceCmyk => 4,
            ColourSpace::Icc { range, .. } => range.len(),
            ColourSpace::DeviceN { names, .. } => names.len(),
            ColourSpace::Pattern { base } => base.as_ref().map_or(0, |b| b.components()),
        }
    }

    /// The colour a space starts with when selected (section 8.6.8): black for the device and
    /// CIE-based spaces (zeros brought into range), full tint for Separation and DeviceN, index
    /// 0 for Indexed; a pattern's is its base's (it paints nothing until a pattern is set).
    pub fn initial_colour(&self) -> Vec<f32> {
        match self {
            ColourSpace::DeviceCmyk => vec![0.0, 0.0, 0.0, 1.0],
            ColourSpace::Separation { .. } | ColourSpace::DeviceN { .. } => vec![1.0; self.components()],
            ColourSpace::Pattern { base } => base.as_ref().map(|b| b.initial_colour()).unwrap_or_default(),
            _ => (0..self.components()).map(|i| clip(0.0, self.range(i))).collect(),
        }
    }

    /// sRGB of one colour; components clamped to the space's ranges, missing ones taken as 0.
    pub fn to_rgb(&self, comps: &[f32], conv: &Conversion) -> [f32; 3] {
        let c = |i: usize| comps.get(i).copied().unwrap_or(0.0);
        match self {
            ColourSpace::DeviceGray => [unit(c(0)); 3],
            ColourSpace::DeviceRgb => [unit(c(0)), unit(c(1)), unit(c(2))],
            ColourSpace::DeviceCmyk => cmyk(conv, [unit(c(0)), unit(c(1)), unit(c(2)), unit(c(3))]),
            ColourSpace::CalGray { gamma, .. } => [linear_to_srgb(unit(c(0)).powf(*gamma)); 3],
            ColourSpace::CalRgb { .. } | ColourSpace::Lab { .. } | ColourSpace::Icc { .. } => {
                self.linear(comps, conv).map_or([0.0; 3], encode)
            }
            ColourSpace::Indexed { base, hival, lookup, .. } => {
                let i = clip(c(0), [0.0, *hival as f32]).round() as usize;
                let m = base.components();
                let mut v = [0f32; MAX_COLORANTS];
                for (j, (v, &b)) in v.iter_mut().zip(&lookup[i * m..(i + 1) * m]).enumerate() {
                    let [lo, hi] = base.range(j);
                    *v = lo + b as f32 / 255.0 * (hi - lo);
                }
                base.to_rgb(&v[..m], conv)
            }
            ColourSpace::Separation { name, alternate, tint, .. } => {
                let t = unit(c(0));
                if name.as_bytes() == b"All" { [1.0 - t; 3] } else { tinted(alternate, tint, &[t], conv) }
            }
            ColourSpace::DeviceN { names, alternate, tint, .. } => {
                let mut t = [0f32; MAX_COLORANTS];
                for (i, t) in t.iter_mut().enumerate().take(names.len()) {
                    *t = unit(c(i));
                }
                tinted(alternate, tint, &t[..names.len()], conv)
            }
            ColourSpace::Pattern { base } => base.as_ref().map_or([0.0; 3], |b| b.to_rgb(comps, conv)),
        }
    }

    /// Many colours (an image's pixels, `components()` values each) at once: device spaces
    /// directly, others through a lookup grid built once per space and conversion and kept in
    /// the space (Indexed through its palette). Spaces of more than four components convert one
    /// colour at a time.
    pub fn to_rgb_row(&self, comps: &[f32], conv: &Conversion, out: &mut [[f32; 3]]) {
        let n = self.components();
        if n == 0 {
            out.fill([0.0; 3]);
            return;
        }
        let count = (comps.len() / n).min(out.len());
        let (comps, out) = (&comps[..count * n], &mut out[..count]);
        match self {
            ColourSpace::DeviceGray => {
                for (o, &g) in out.iter_mut().zip(comps) {
                    *o = [unit(g); 3];
                }
            }
            ColourSpace::DeviceRgb => {
                for (o, c) in out.iter_mut().zip(comps.as_chunks::<3>().0) {
                    *o = c.map(unit);
                }
            }
            ColourSpace::DeviceCmyk => match cmyk_grid(conv) {
                Some(grid) => {
                    for (o, c) in out.iter_mut().zip(comps.as_chunks::<4>().0) {
                        grid.eval(&c.map(unit), o);
                        *o = encode_fast(*o);
                    }
                }
                None => {
                    for (o, c) in out.iter_mut().zip(comps.as_chunks::<4>().0) {
                        *o = plain_cmyk(c.map(unit));
                    }
                }
            },
            ColourSpace::Pattern { base: Some(base) } => base.to_rgb_row(comps, conv, out),
            _ => match self.fast(conv, count).as_deref() {
                Some(Fast::Palette(p)) => {
                    for (o, &v) in out.iter_mut().zip(comps) {
                        *o = p[(clip(v, [0.0, (p.len() - 1) as f32]).round() as usize).min(p.len() - 1)];
                    }
                }
                Some(Fast::Grid { grid, lo, scale, linear }) => {
                    let mut x = [0f32; 4];
                    for (o, c) in out.iter_mut().zip(comps.chunks_exact(n)) {
                        for (i, x) in x.iter_mut().enumerate().take(n) {
                            *x = unit((c[i] - lo[i]) * scale[i]);
                        }
                        grid.eval(&x[..grid.inputs], o);
                        if *linear {
                            *o = encode_fast(*o);
                        }
                    }
                }
                None => {
                    for (o, c) in out.iter_mut().zip(comps.chunks_exact(n)) {
                        *o = self.to_rgb(c, conv);
                    }
                }
            },
        }
    }

    /// An image's default Decode array for `bits` per component (Indexed: 0..2^bits-1; Lab: its
    /// ranges).
    pub fn default_decode(&self, bits: u32) -> Vec<[f32; 2]> {
        match self {
            ColourSpace::Indexed { .. } => vec![[0.0, ((1u64 << bits.min(32)) - 1) as f32]],
            _ => (0..self.components()).map(|i| self.range(i)).collect(),
        }
    }

    /// Separation /None: nothing is painted. So too a DeviceN space whose colorants are all None.
    pub fn paints_nothing(&self) -> bool {
        match self {
            ColourSpace::Separation { name, .. } => name.as_bytes() == b"None",
            ColourSpace::DeviceN { names, .. } => names.iter().all(|n| n.as_bytes() == b"None"),
            _ => false,
        }
    }

    /// Linear sRGB, not clipped, of a colour of a CIE-based or ICC-based space (None for others).
    fn linear(&self, comps: &[f32], conv: &Conversion) -> Option<[f64; 3]> {
        let c = |i: usize| comps.get(i).copied().unwrap_or(0.0);
        match self {
            ColourSpace::CalRgb { gamma, to_srgb, .. } => Some(mul(to_srgb, std::array::from_fn(|i| unit(c(i)).powf(gamma[i]) as f64))),
            ColourSpace::Lab { white, range, to_srgb, .. } => {
                let lab = [clip(c(0), [0.0, 100.0]), clip(c(1), range[0]), clip(c(2), range[1])];
                Some(mul(to_srgb, lab_xyz(lab, white)))
            }
            ColourSpace::Icc { profile, range, .. } => {
                let mut device = [0f64; 4];
                let lab = profile.space == IccSpace::Lab;
                for (i, (d, r)) in device.iter_mut().zip(range).enumerate() {
                    let v = clip(c(i), *r) as f64;
                    // Lab profiles take L*a*b* in the ICC encoding.
                    *d = match (lab, i) {
                        (true, 0) => v / 100.0,
                        (true, _) => (v + 128.0) / 255.0,
                        _ => v.clamp(0.0, 1.0),
                    };
                }
                pcs_linear(profile, conv.intent, &device[..range.len()])
            }
            _ => None,
        }
    }

    /// The range of component `i`.
    fn range(&self, i: usize) -> [f32; 2] {
        match self {
            ColourSpace::Lab { range, .. } => match i {
                0 => [0.0, 100.0],
                _ => range[(i - 1).min(1)],
            },
            ColourSpace::Icc { range, .. } => range.get(i).copied().unwrap_or([0.0, 1.0]),
            ColourSpace::Indexed { hival, .. } => [0.0, *hival as f32],
            ColourSpace::Pattern { base: Some(base) } => base.range(i),
            _ => [0.0, 1.0],
        }
    }

    fn cache(&self) -> Option<&RowCache> {
        match self {
            ColourSpace::CalGray { cache, .. }
            | ColourSpace::CalRgb { cache, .. }
            | ColourSpace::Lab { cache, .. }
            | ColourSpace::Icc { cache, .. }
            | ColourSpace::Indexed { cache, .. }
            | ColourSpace::Separation { cache, .. }
            | ColourSpace::DeviceN { cache, .. } => Some(cache),
            _ => None,
        }
    }

    /// The fast form for `conv`, built when the colours converted one by one so far (with
    /// `count` more) would have cost as much as building it; None to convert one by one.
    fn fast(&self, conv: &Conversion, count: usize) -> Option<Arc<Fast>> {
        let cache = self.cache()?;
        let cost = match (self, self.components()) {
            (ColourSpace::Indexed { .. }, _) => 0,
            (_, 1) => GRID_1,
            (_, 2 | 3) => GRID_3 * GRID_3 * GRID_3,
            (_, 4) => GRID_4 * GRID_4 * GRID_4 * GRID_4,
            _ => return None,
        };
        let mut built = cache.fast.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((_, f)) = built.iter().find(|(c, _)| c.same(conv)) {
            return Some(f.clone());
        }
        if cache.exact.fetch_add(count, Ordering::Relaxed).saturating_add(count) < cost {
            return None;
        }
        let fast = Arc::new(self.build_fast(conv)?);
        if built.len() >= KEPT_GRIDS {
            built.remove(0);
        }
        built.push((conv.clone(), fast.clone()));
        Some(fast)
    }

    fn build_fast(&self, conv: &Conversion) -> Option<Fast> {
        if let ColourSpace::Indexed { hival, .. } = self {
            return Some(Fast::Palette((0..=*hival).map(|i| self.to_rgb(&[i as f32], conv)).collect()));
        }
        let n = self.components();
        // Two components go through a three-input grid whose last input is unused.
        let (inputs, size) = match n {
            1 => (1, GRID_1),
            2 | 3 => (3, GRID_3),
            _ => (4, GRID_4),
        };
        let (mut lo, mut span, mut scale) = ([0f32; 4], [0f32; 4], [0f32; 4]);
        for i in 0..n {
            let [a, b] = self.range(i);
            (lo[i], span[i]) = (a, b - a);
            scale[i] = if b > a { 1.0 / (b - a) } else { 0.0 };
        }
        let linear = n >= 3 && matches!(self, ColourSpace::CalRgb { .. } | ColourSpace::Lab { .. } | ColourSpace::Icc { .. });
        let grid = Grid::build(inputs, 3, size, |x, y| {
            let c: [f32; 4] = std::array::from_fn(|i| lo[i] + x.get(i).copied().unwrap_or(0.0) as f32 * span[i]);
            let rgb = match linear {
                true => self.linear(&c[..n], conv).unwrap_or_default(),
                false => self.to_rgb(&c[..n], conv).map(|v| v as f64),
            };
            y[..3].copy_from_slice(&rgb);
        })?;
        Some(Fast::Grid { grid, lo, scale, linear })
    }
}

/// `v` within `[lo, hi]`; NaN becomes `lo`.
#[inline]
fn clip(v: f32, [lo, hi]: [f32; 2]) -> f32 {
    v.max(lo).min(hi)
}

#[inline]
fn unit(v: f32) -> f32 {
    clip(v, [0.0, 1.0])
}

/// The plain conversion of section 10.4.2.4.
#[inline]
fn plain_cmyk([c, m, y, k]: [f32; 4]) -> [f32; 3] {
    [1.0 - (c + k).min(1.0), 1.0 - (m + k).min(1.0), 1.0 - (y + k).min(1.0)]
}

fn cmyk(conv: &Conversion, c: [f32; 4]) -> [f32; 3] {
    cmyk_linear(conv, c).map_or_else(|| plain_cmyk(c), encode)
}

/// Linear sRGB, not clipped, of DeviceCMYK through `conv`'s profile, when it has one.
fn cmyk_linear(conv: &Conversion, c: [f32; 4]) -> Option<[f64; 3]> {
    pcs_linear(conv.cmyk_profile()?, conv.intent, &c.map(|v| v as f64))
}

/// The grid (of linear sRGB, not clipped) for DeviceCMYK through `conv`'s profile, shared by
/// every space and document (a few profiles kept).
fn cmyk_grid(conv: &Conversion) -> Option<Arc<Grid>> {
    type Grids = Mutex<Vec<(Arc<Profile>, Intent, Arc<Grid>)>>;
    static GRIDS: Grids = Mutex::new(Vec::new());
    conv.cmyk_profile()?;
    let profile = conv.cmyk.as_ref()?;
    let mut grids = GRIDS.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, _, g)) = grids.iter().find(|(p, i, _)| Arc::ptr_eq(p, profile) && *i == conv.intent) {
        return Some(g.clone());
    }
    let grid = Arc::new(Grid::build(4, 3, GRID_4, |x, y| {
        let c = [x[0] as f32, x[1] as f32, x[2] as f32, x[3] as f32];
        let rgb = cmyk_linear(conv, c).unwrap_or_else(|| plain_cmyk(c).map(|v| srgb_to_linear(v) as f64));
        y[..3].copy_from_slice(&rgb);
    })?);
    if grids.len() >= KEPT_GRIDS {
        grids.remove(0);
    }
    grids.push((profile.clone(), conv.intent, grid.clone()));
    Some(grid)
}

/// Device values (0..1) through a profile to the connection space, then to linear sRGB (not
/// clipped).
fn pcs_linear(profile: &Profile, intent: Intent, device: &[f64]) -> Option<[f64; 3]> {
    let pcs = profile.to_pcs(intent, device)?;
    let xyz = if profile.pcs == Pcs::Lab { lab_to_xyz(pcs) } else { pcs };
    Some(mul(d50_to_srgb(), xyz))
}

/// A tint through its transform into the alternate space.
fn tinted(alternate: &ColourSpace, tint: &Functions, t: &[f32], conv: &Conversion) -> [f32; 3] {
    let mut v = [0f32; MAX_COLORANTS];
    tint.eval(t, &mut v);
    alternate.to_rgb(&v[..alternate.components().min(MAX_COLORANTS)], conv)
}

/// Linear sRGB, clipped, to encoded sRGB.
fn encode(rgb: [f64; 3]) -> [f32; 3] {
    rgb.map(|v| linear_to_srgb(unit(v as f32)))
}

/// The same from a table, interpolated (within 2e-5 of the curve), for rows.
fn encode_fast(rgb: [f32; 3]) -> [f32; 3] {
    static TABLE: OnceLock<Vec<f32>> = OnceLock::new();
    let t = TABLE.get_or_init(|| (0..=ENCODE_POINTS).map(|i| linear_to_srgb(i as f32 / ENCODE_POINTS as f32)).collect());
    rgb.map(|v| {
        let p = unit(v) * ENCODE_POINTS as f32;
        let i = (p as usize).min(ENCODE_POINTS - 1);
        t[i] + (t[i + 1] - t[i]) * (p - i as f32)
    })
}

fn mul(m: &[f64; 9], v: [f64; 3]) -> [f64; 3] {
    [m[0] * v[0] + m[1] * v[1] + m[2] * v[2], m[3] * v[0] + m[4] * v[1] + m[5] * v[2], m[6] * v[0] + m[7] * v[1] + m[8] * v[2]]
}

fn mul3(a: &[f64; 9], b: &[f64; 9]) -> [f64; 9] {
    std::array::from_fn(|i| (0..3).map(|k| a[i / 3 * 3 + k] * b[k * 3 + i % 3]).sum())
}

fn invert(m: &[f64; 9]) -> Option<[f64; 9]> {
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

const IDENTITY: [f64; 9] = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];

/// D50 XYZ (the ICC connection space) to linear sRGB.
fn d50_to_srgb() -> &'static [f64; 9] {
    static M: OnceLock<[f64; 9]> = OnceLock::new();
    M.get_or_init(|| invert(&rgb_matrix(D65, SRGB_PRIMARIES)).unwrap_or(IDENTITY))
}

/// XYZ relative to `white` to linear sRGB, the white becoming sRGB's.
fn white_to_srgb(white: [f64; 3]) -> [f64; 9] {
    mul3(d50_to_srgb(), &adaptation(white, D50))
}

/// L*a*b* to XYZ relative to `white`.
fn lab_xyz([l, a, b]: [f32; 3], white: &[f64; 3]) -> [f64; 3] {
    let fy = (l as f64 + 16.0) / 116.0;
    let (fx, fz) = (fy + a as f64 / 500.0, fy - b as f64 / 200.0);
    let g = |t: f64| if t >= 6.0 / 29.0 { t * t * t } else { 108.0 / 841.0 * (t - 4.0 / 29.0) };
    [white[0] * g(fx), white[1] * g(fy), white[2] * g(fz)]
}

// ---------------------------------------------------------------------------------------------
// Loading

fn load_at(doc: &Document, object: &Object, res: Option<&Dict>, depth: usize, top: bool) -> Result<Arc<ColourSpace>> {
    if depth > MAX_DEPTH {
        return Err(Error::Limit("colour spaces nested too deep"));
    }
    match doc.resolve(object)? {
        Object::Name(n) => named(doc, n.as_bytes(), res, depth, top),
        Object::Array(a) => array(doc, &a, res, depth, top),
        _ => Err(Error::Malformed("colour space is not a name or array")),
    }
}

/// The resources' /ColorSpace dictionary.
fn spaces(doc: &Document, res: Option<&Dict>) -> Option<Dict> {
    doc.resolve_dict(res?.get(b"ColorSpace")?).ok().flatten()
}

/// `top`: the space is the one selected, not part of another, so a default space may stand in
/// for a device space.
fn named(doc: &Document, name: &[u8], res: Option<&Dict>, depth: usize, top: bool) -> Result<Arc<ColourSpace>> {
    let device = match name {
        b"DeviceGray" | b"G" => Some((ColourSpace::DeviceGray, &b"DefaultGray"[..])),
        b"DeviceRGB" | b"RGB" => Some((ColourSpace::DeviceRgb, &b"DefaultRGB"[..])),
        b"DeviceCMYK" | b"CMYK" => Some((ColourSpace::DeviceCmyk, &b"DefaultCMYK"[..])),
        _ => None,
    };
    if let Some((space, key)) = device {
        if top && let Some(default) = default_space(doc, res, key, space.components(), depth) {
            return Ok(default);
        }
        return Ok(Arc::new(space));
    }
    if name == b"Pattern" {
        return Ok(Arc::new(ColourSpace::Pattern { base: None }));
    }
    let spaces = spaces(doc, res).ok_or(Error::Malformed("colour space not in the resources"))?;
    let object = spaces.get(name).ok_or(Error::Malformed("colour space not in the resources"))?;
    load_at(doc, object, res, depth + 1, top)
}

/// A default space (section 8.6.5.6), when the resources have one that loads with the device
/// space's number of components.
fn default_space(doc: &Document, res: Option<&Dict>, key: &[u8], n: usize, depth: usize) -> Option<Arc<ColourSpace>> {
    let object = spaces(doc, res)?.get(key)?.clone();
    let space = load_at(doc, &object, res, depth + 1, false).ok()?;
    (space.components() == n && !matches!(*space, ColourSpace::Pattern { .. })).then_some(space)
}

fn array(doc: &Document, a: &[Object], res: Option<&Dict>, depth: usize, top: bool) -> Result<Arc<ColourSpace>> {
    let family = match a.first() {
        Some(o) => doc.resolve(o)?,
        None => return Err(Error::Malformed("empty colour space array")),
    };
    let family = family.as_name().ok_or(Error::Malformed("colour space array without a family name"))?;
    let item = |i: usize| a.get(i).ok_or(Error::Malformed("colour space array too short"));
    // A space inside this one, never a pattern.
    let part = |i: usize| -> Result<Arc<ColourSpace>> {
        let s = load_at(doc, item(i)?, res, depth + 1, false)?;
        if matches!(*s, ColourSpace::Pattern { .. }) {
            return Err(Error::Malformed("pattern inside a colour space"));
        }
        Ok(s)
    };
    let dict = |i: usize| doc.resolve_dict(item(i)?)?.ok_or(Error::Malformed("colour space dictionary"));
    let space = match family {
        b"CalGray" => {
            let d = dict(1)?;
            let gamma = d.get(b"Gamma").and_then(|o| doc.resolve(o).ok()?.as_f64()).filter(|&g| g > 0.0 && g < 1e6);
            ColourSpace::CalGray { gamma: gamma.map_or(1.0, |g| g as f32), cache: RowCache::default() }
        }
        b"CalRGB" => {
            let d = dict(1)?;
            let white = white_point(doc, &d);
            let gamma = positive(numbers(doc, d.get(b"Gamma")).as_deref(), 3).map_or([1.0; 3], |g| [g[0], g[1], g[2]]);
            // The matrix's columns are the XYZ of A, B and C.
            let p = numbers(doc, d.get(b"Matrix")).filter(|m| m.len() == 9);
            let m = p.map_or(IDENTITY, |p| [p[0], p[3], p[6], p[1], p[4], p[7], p[2], p[5], p[8]]);
            let to_srgb = Some(mul3(&white_to_srgb(white), &m)).filter(|m| m.iter().all(|v| v.is_finite())).unwrap_or(IDENTITY);
            ColourSpace::CalRgb { gamma, to_srgb, cache: RowCache::default() }
        }
        b"Lab" => {
            let d = dict(1)?;
            let white = white_point(doc, &d);
            let range = intervals(numbers(doc, d.get(b"Range")).as_deref(), 2).map_or([[-100.0, 100.0]; 2], |r| [r[0], r[1]]);
            ColourSpace::Lab { white, range, to_srgb: white_to_srgb(white), cache: RowCache::default() }
        }
        b"ICCBased" => return icc(doc, item(1)?, res, depth),
        b"Indexed" | b"I" => {
            let base = part(1)?;
            if matches!(*base, ColourSpace::Indexed { .. }) {
                return Err(Error::Malformed("Indexed space over an Indexed space"));
            }
            let hival =
                doc.resolve(item(2)?)?.as_int().filter(|&h| h >= 0).ok_or(Error::Malformed("Indexed space's hival"))?.min(255) as u8;
            let mut lookup = match doc.resolve(item(3)?)? {
                Object::String(s) => s,
                Object::Stream(s) => doc.decode_stream(&s)?.data,
                _ => return Err(Error::Malformed("Indexed space's lookup table")),
            };
            // A short table is padded with zeros.
            lookup.resize((hival as usize + 1) * base.components(), 0);
            ColourSpace::Indexed { base, hival, lookup, cache: RowCache::default() }
        }
        b"Separation" => {
            let name = doc.resolve(item(1)?)?.as_name().map(Name::new).ok_or(Error::Malformed("Separation without a colorant name"))?;
            ColourSpace::Separation { name, alternate: part(2)?, tint: Functions::load(doc, item(3)?)?, cache: RowCache::default() }
        }
        b"DeviceN" => {
            // The fifth entry, /Attributes, describes the colorants for blending and separation
            // output; drawing in sRGB goes through the tint transform alone.
            let names = match doc.resolve(item(1)?)? {
                Object::Array(n) if (1..=MAX_COLORANTS).contains(&n.len()) => {
                    n.iter().map(|o| doc.resolve(o).ok().and_then(|o| o.as_name().map(Name::new))).collect::<Option<Vec<_>>>()
                }
                _ => None,
            }
            .ok_or(Error::Malformed("DeviceN colorant names"))?;
            ColourSpace::DeviceN { names, alternate: part(2)?, tint: Functions::load(doc, item(3)?)?, cache: RowCache::default() }
        }
        b"Pattern" => ColourSpace::Pattern { base: if a.len() > 1 { Some(part(1)?) } else { None } },
        _ if a.len() == 1 => return named(doc, family, res, depth, top),
        _ => return Err(Error::Unsupported("colour space family")),
    };
    Ok(Arc::new(space))
}

/// An ICC-based space; a profile that doesn't read, convert or match /N gives way to /Alternate,
/// and that to the device space of /N components.
fn icc(doc: &Document, object: &Object, res: Option<&Dict>, depth: usize) -> Result<Arc<ColourSpace>> {
    let Object::Stream(s) = doc.resolve(object)? else { return Err(Error::Malformed("ICCBased without a stream")) };
    let d = &s.dict;
    let n = d.get(b"N").and_then(|o| doc.resolve(o).ok()).and_then(|o| o.as_int()).filter(|n| matches!(n, 1 | 3 | 4)).map(|n| n as usize);
    let profile = doc.decode_stream(&s).ok().and_then(|data| Profile::from_icc(&data.data).ok()).filter(|p| {
        let c = p.channels();
        matches!(c, 1 | 3 | 4) && n.is_none_or(|n| n == c) && p.to_pcs(Intent::Perceptual, &[0.5; 4][..c]).is_some()
    });
    if let Some(profile) = profile {
        let c = profile.channels();
        // Lab profiles' default range is the L*a*b* encoding's, not 0..1.
        let default =
            if profile.space == IccSpace::Lab { vec![[0.0, 100.0], [-128.0, 127.0], [-128.0, 127.0]] } else { vec![[0.0, 1.0]; c] };
        let range = intervals(numbers(doc, d.get(b"Range")).as_deref(), c).unwrap_or(default);
        return Ok(Arc::new(ColourSpace::Icc { profile: Arc::new(profile), range, cache: RowCache::default() }));
    }
    if let Some(alt) = d.get(b"Alternate")
        && let Ok(space) = load_at(doc, alt, res, depth + 1, false)
        && n.is_none_or(|n| space.components() == n)
        && !matches!(*space, ColourSpace::Pattern { .. })
    {
        return Ok(space);
    }
    Ok(Arc::new(match n {
        Some(1) => ColourSpace::DeviceGray,
        Some(3) => ColourSpace::DeviceRgb,
        Some(4) => ColourSpace::DeviceCmyk,
        _ => return Err(Error::Malformed("ICCBased without /N")),
    }))
}

/// An array of finite numbers (None when it isn't one).
fn numbers(doc: &Document, object: Option<&Object>) -> Option<Vec<f64>> {
    let Object::Array(a) = doc.resolve(object?).ok()? else { return None };
    if a.len() > 2 * MAX_COLORANTS {
        return None;
    }
    a.iter().map(|o| doc.resolve(o).ok()?.as_f64().filter(|v| v.is_finite())).collect()
}

/// `n` positive numbers.
fn positive(v: Option<&[f64]>, n: usize) -> Option<Vec<f32>> {
    let v = v?;
    (v.len() == n && v.iter().all(|&g| g > 0.0 && g < 1e6)).then(|| v.iter().map(|&g| g as f32).collect())
}

/// `n` intervals, each low to high.
fn intervals(v: Option<&[f64]>, n: usize) -> Option<Vec<[f32; 2]>> {
    let v = v?;
    let r: Vec<[f32; 2]> = v.as_chunks::<2>().0.iter().map(|p| p.map(|x| x as f32)).collect();
    (v.len() == 2 * n && r.iter().all(|[lo, hi]| lo <= hi && lo.is_finite() && hi.is_finite())).then_some(r)
}

/// /WhitePoint scaled to Y = 1; D50 when it is missing or isn't a white.
fn white_point(doc: &Document, d: &Dict) -> [f64; 3] {
    match numbers(doc, d.get(b"WhitePoint")).as_deref() {
        Some(&[x, y, z]) if x > 0.0 && y > 0.0 && z > 0.0 => [x / y, 1.0, z / y],
        _ => D50,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document::tests::file;
    use crate::object::Ref;
    use dovo_image::color::Space;

    fn stream(dict: &str, data: &[u8]) -> Vec<u8> {
        let mut s = format!("<<{dict}/Length {}>>\nstream\n", data.len()).into_bytes();
        s.extend_from_slice(data);
        s.extend_from_slice(b"\nendstream");
        s
    }

    fn doc(objects: &[&[u8]]) -> Document {
        Document::open(file(objects, ""), "").unwrap()
    }

    fn obj(num: u32) -> Object {
        Object::Ref(Ref::new(num, 0))
    }

    fn name(n: &[u8]) -> Object {
        Object::Name(Name::new(n))
    }

    /// Object 1 of a document of `objects`, as a colour space with no resources.
    fn load(objects: &[&[u8]]) -> Result<Arc<ColourSpace>> {
        ColourSpace::load(&doc(objects), &obj(1), None)
    }

    fn rgb(space: &ColourSpace, comps: &[f32]) -> [f32; 3] {
        space.to_rgb(comps, &Conversion::default())
    }

    fn close(a: [f32; 3], b: [f32; 3], tolerance: f32) -> bool {
        a.iter().zip(b).all(|(x, y)| (x - y).abs() <= tolerance)
    }

    /// A CMYK printer profile (a lut8 to L*a*b*) that shows paper white where there is no ink
    /// and black wherever there is any (between, the table interpolates).
    fn cmyk_profile() -> Arc<Profile> {
        let mut lut = b"mft1\0\0\0\0".to_vec();
        lut.extend_from_slice(&[4, 3, 2, 0]);
        for i in 0..9 {
            lut.extend_from_slice(&(if i % 4 == 0 { 65536i32 } else { 0 }).to_be_bytes());
        }
        for _ in 0..4 {
            lut.extend(0..=255u8);
        }
        for corner in 0..16 {
            lut.extend_from_slice(if corner == 0 { &[255, 128, 128] } else { &[0, 128, 128] });
        }
        for _ in 0..3 {
            lut.extend(0..=255u8);
        }
        let mut p = vec![0u8; 128];
        p[0..4].copy_from_slice(&(144 + lut.len() as u32).to_be_bytes());
        p[8] = 2;
        p[12..16].copy_from_slice(b"prtr");
        p[16..20].copy_from_slice(b"CMYK");
        p[20..24].copy_from_slice(b"Lab ");
        p[36..40].copy_from_slice(b"acsp");
        p.extend_from_slice(&1u32.to_be_bytes());
        p.extend_from_slice(b"A2B0");
        p.extend_from_slice(&144u32.to_be_bytes());
        p.extend_from_slice(&(lut.len() as u32).to_be_bytes());
        p.extend_from_slice(&lut);
        Arc::new(Profile::from_icc(&p).unwrap())
    }

    #[test]
    fn device_spaces() {
        let d = Document::new();
        for (n, comps) in [(&b"DeviceGray"[..], 1), (b"G", 1), (b"DeviceRGB", 3), (b"RGB", 3), (b"DeviceCMYK", 4), (b"CMYK", 4)] {
            let s = ColourSpace::load(&d, &name(n), None).unwrap();
            assert_eq!(s.components(), comps);
            assert_eq!(s.default_decode(8), vec![[0.0, 1.0]; comps]);
            assert!(!s.paints_nothing());
        }
        let gray = ColourSpace::load(&d, &name(b"DeviceGray"), None).unwrap();
        assert_eq!(rgb(&gray, &[0.25]), [0.25; 3]);
        assert_eq!(rgb(&gray, &[2.0]), [1.0; 3]);
        assert_eq!(rgb(&gray, &[f32::NAN]), [0.0; 3]);
        assert_eq!(gray.initial_colour(), [0.0]);
        let rgb_space = ColourSpace::load(&d, &Object::Array(vec![name(b"DeviceRGB")]), None).unwrap();
        assert_eq!(rgb(&rgb_space, &[0.1, 0.2, 0.3]), [0.1, 0.2, 0.3]);
        assert_eq!(rgb(&rgb_space, &[0.1]), [0.1, 0.0, 0.0]);
        assert_eq!(rgb_space.initial_colour(), [0.0; 3]);
        let cmyk = ColourSpace::load(&d, &name(b"CMYK"), None).unwrap();
        assert_eq!(cmyk.initial_colour(), [0.0, 0.0, 0.0, 1.0]);
        assert_eq!(rgb(&cmyk, &cmyk.initial_colour()), [0.0; 3]);
        assert_eq!(rgb(&cmyk, &[0.0; 4]), [1.0; 3]);
        assert_eq!(rgb(&cmyk, &[1.0, 0.0, 0.0, 0.0]), [0.0, 1.0, 1.0]);
        assert_eq!(rgb(&cmyk, &[0.5, 0.25, 0.0, 0.25]), [0.25, 0.5, 0.75]);
        assert!(ColourSpace::load(&d, &name(b"CalRGB"), None).is_err());
        assert!(ColourSpace::load(&d, &name(b"I"), None).is_err());
    }

    #[test]
    fn cmyk_through_a_profile() {
        let d = Document::new();
        let cmyk = ColourSpace::load(&d, &name(b"DeviceCMYK"), None).unwrap();
        let conv = Conversion { cmyk: Some(cmyk_profile()), intent: Intent::RelativeColorimetric };
        assert!(close(cmyk.to_rgb(&[0.0; 4], &conv), [1.0; 3], 0.01));
        assert!(close(cmyk.to_rgb(&[0.0, 0.0, 0.0, 1.0], &conv), [0.0; 3], 0.01));
        // Half cyan is a neutral mid gray through this profile, cyan by the formula.
        let half = cmyk.to_rgb(&[0.5, 0.0, 0.0, 0.0], &conv);
        assert!(close(half, [0.466; 3], 0.01), "{half:?}");
        assert_eq!(rgb(&cmyk, &[0.5, 0.0, 0.0, 0.0]), [0.5, 1.0, 1.0]);
        // Rows go through a grid close to the single colours.
        let comps: Vec<f32> = (0..400).map(|i| (i * 37 % 101) as f32 / 100.0).collect();
        let mut row = vec![[0.0; 3]; 100];
        cmyk.to_rgb_row(&comps, &conv, &mut row);
        for (c, r) in comps.as_chunks::<4>().0.iter().zip(&row) {
            assert!(close(*r, cmyk.to_rgb(c, &conv), 0.02), "{c:?}");
        }
        // A profile that isn't CMYK is not used for DeviceCMYK.
        let rgb_profile = Conversion { cmyk: Some(Arc::new(Space::Srgb.profile())), intent: Intent::Perceptual };
        assert_eq!(cmyk.to_rgb(&[0.5, 0.0, 0.0, 0.0], &rgb_profile), [0.5, 1.0, 1.0]);
        cmyk.to_rgb_row(&[0.5, 0.0, 0.0, 0.0], &rgb_profile, &mut row[..1]);
        assert_eq!(row[0], [0.5, 1.0, 1.0]);
    }

    #[test]
    fn default_spaces_stand_in_for_device_spaces() {
        let d = doc(&[
            b"<</ColorSpace<</DefaultRGB 2 0 R/DefaultGray[/DeviceRGB]/CS0/DeviceRGB/CS1[/Indexed/DeviceRGB 0<FF0000>]>>>>",
            b"[/CalRGB<</WhitePoint[0.9505 1 1.089]/Gamma[2.2 2.2 2.2]>>]",
        ]);
        let res = d.resolve_dict(&obj(1)).unwrap().unwrap();
        let s = ColourSpace::load(&d, &name(b"DeviceRGB"), Some(&res)).unwrap();
        assert!(matches!(*s, ColourSpace::CalRgb { .. }));
        let s = ColourSpace::load(&d, &name(b"RGB"), Some(&res)).unwrap();
        assert!(matches!(*s, ColourSpace::CalRgb { .. }));
        // Through a resource name too.
        let s = ColourSpace::load(&d, &name(b"CS0"), Some(&res)).unwrap();
        assert!(matches!(*s, ColourSpace::CalRgb { .. }));
        // Not for a base space.
        let s = ColourSpace::load(&d, &name(b"CS1"), Some(&res)).unwrap();
        let ColourSpace::Indexed { base, .. } = &*s else { panic!() };
        assert!(matches!(**base, ColourSpace::DeviceRgb));
        // A default with the wrong number of components is ignored.
        let s = ColourSpace::load(&d, &name(b"DeviceGray"), Some(&res)).unwrap();
        assert!(matches!(*s, ColourSpace::DeviceGray));
        let s = ColourSpace::load(&d, &name(b"DeviceCMYK"), Some(&res)).unwrap();
        assert!(matches!(*s, ColourSpace::DeviceCmyk));
    }

    #[test]
    fn names_are_looked_up_in_the_resources() {
        let d = doc(&[
            b"<</ColorSpace 2 0 R>>",
            b"<</CS0[/Separation/Spot/DeviceGray<</FunctionType 2/Domain[0 1]/N 1/C0[1]/C1[0]>>]/Loop/Loop/A/B/B/A/Bad 5>>",
        ]);
        let res = d.resolve_dict(&obj(1)).unwrap().unwrap();
        let s = ColourSpace::load(&d, &name(b"CS0"), Some(&res)).unwrap();
        assert_eq!(s.components(), 1);
        assert_eq!(rgb(&s, &[0.25]), [0.75; 3]);
        assert_eq!(ColourSpace::load(&d, &name(b"Loop"), Some(&res)).unwrap_err(), Error::Limit("colour spaces nested too deep"));
        assert_eq!(ColourSpace::load(&d, &name(b"A"), Some(&res)).unwrap_err(), Error::Limit("colour spaces nested too deep"));
        assert!(ColourSpace::load(&d, &name(b"Bad"), Some(&res)).is_err());
        assert!(ColourSpace::load(&d, &name(b"Missing"), Some(&res)).is_err());
        assert!(ColourSpace::load(&d, &name(b"CS0"), None).is_err());
    }

    #[test]
    fn cal_gray() {
        let s = load(&[b"[/CalGray<</WhitePoint[0.9505 1 1.089]/Gamma 2.2>>]"]).unwrap();
        assert_eq!(s.components(), 1);
        assert_eq!(s.initial_colour(), [0.0]);
        assert!(close(rgb(&s, &[0.5]), [linear_to_srgb(0.5f32.powf(2.2)); 3], 1e-5));
        assert!(close(rgb(&s, &[1.0]), [1.0; 3], 1e-5));
        // Gamma 1 is linear light; a bad gamma counts as 1.
        for text in [&b"[/CalGray<</WhitePoint[0.9642 1 0.8249]>>]"[..], b"[/CalGray<</WhitePoint[0.9642 1 0.8249]/Gamma -2>>]"] {
            let s = load(&[text]).unwrap();
            assert!(close(rgb(&s, &[0.5]), [linear_to_srgb(0.5); 3], 1e-5));
        }
        assert!(load(&[b"[/CalGray]"]).is_err());
        assert!(load(&[b"[/CalGray 5]"]).is_err());
    }

    #[test]
    fn cal_rgb_with_srgb_primaries_is_srgb() {
        // sRGB's primaries (their XYZ, columns R, G, B) and white, linear.
        let s = load(&[b"[/CalRGB<</WhitePoint[0.9505 1 1.089]/Matrix[0.4124 0.2126 0.0193 0.3576 0.7152 0.1192 0.1805 0.0722 0.9505]>>]"])
            .unwrap();
        assert_eq!(s.components(), 3);
        assert!(close(rgb(&s, &[1.0, 1.0, 1.0]), [1.0; 3], 0.01));
        assert!(close(rgb(&s, &[1.0, 0.0, 0.0]), [1.0, 0.0, 0.0], 0.02));
        assert!(close(rgb(&s, &[0.0, 1.0, 0.0]), [0.0, 1.0, 0.0], 0.02));
        let half = linear_to_srgb(0.5);
        assert!(close(rgb(&s, &[0.5, 0.5, 0.5]), [half; 3], 0.01));
        // Gammas apply per component; with no matrix, the components are XYZ.
        let s = load(&[
            b"[/CalRGB<</WhitePoint[0.9505 1 1.089]/Gamma[2 2 2]/Matrix[0.4124 0.2126 0.0193 0.3576 0.7152 0.1192 0.1805 0.0722 0.9505]>>]",
        ])
        .unwrap();
        assert!(close(rgb(&s, &[0.5, 0.5, 0.5]), [linear_to_srgb(0.25); 3], 0.01));
        let s = load(&[b"[/CalRGB<</WhitePoint[0.95 1 0.9]>>]"]).unwrap();
        assert!(close(rgb(&s, &[0.95, 1.0, 0.9]), [1.0; 3], 0.01));
        // A missing white point is taken as D50.
        let s = load(&[b"[/CalRGB<<>>]"]).unwrap();
        assert!(close(rgb(&s, &[0.9642, 1.0, 0.8249]), [1.0; 3], 0.01));
    }

    #[test]
    fn lab() {
        let s = load(&[b"[/Lab<</WhitePoint[0.9505 1 1.089]/Range[-50 50 10 20]>>]"]).unwrap();
        assert_eq!(s.components(), 3);
        assert_eq!(s.default_decode(8), [[0.0, 100.0], [-50.0, 50.0], [10.0, 20.0]]);
        // Zero brought into range.
        assert_eq!(s.initial_colour(), [0.0, 0.0, 10.0]);
        let s = load(&[b"[/Lab<</WhitePoint[0.9642 1 0.8249]>>]"]).unwrap();
        assert_eq!(s.default_decode(8), [[0.0, 100.0], [-100.0, 100.0], [-100.0, 100.0]]);
        assert!(close(rgb(&s, &[100.0, 0.0, 0.0]), [1.0; 3], 0.002));
        assert!(close(rgb(&s, &[0.0, 0.0, 0.0]), [0.0; 3], 0.002));
        // L* 50 is 18.4% of white's light.
        assert!(close(rgb(&s, &[50.0, 0.0, 0.0]), [linear_to_srgb(0.1842); 3], 0.002));
        // Positive a* is red, positive b* yellow; out-of-range values clip.
        let red = rgb(&s, &[50.0, 80.0, 0.0]);
        assert!(red[0] > red[1] && red[0] > red[2]);
        let yellow = rgb(&s, &[80.0, 0.0, 80.0]);
        assert!(yellow[2] < yellow[0] && yellow[2] < yellow[1]);
        assert_eq!(rgb(&s, &[150.0, 0.0, 500.0]), rgb(&s, &[100.0, 0.0, 100.0]));
        // A bad range takes the default.
        let s = load(&[b"[/Lab<</Range[10 -10 0 1]>>]"]).unwrap();
        assert_eq!(s.default_decode(1)[1], [-100.0, 100.0]);
    }

    #[test]
    fn icc_profiles() {
        let srgb = Space::Srgb.icc();
        let gray = Space::GraySrgb.icc();
        let d = doc(&[
            b"[/ICCBased 2 0 R]",
            &stream("/N 3", &srgb),
            b"[/ICCBased 4 0 R]",
            &stream("/N 1", &gray),
            b"[/ICCBased 6 0 R]",
            &stream("/N 1/Alternate/DeviceGray", &srgb),
            b"[/ICCBased 8 0 R]",
            &stream("/N 4", b"not a profile"),
            b"[/ICCBased 10 0 R]",
            &stream("/N 3/Alternate[/CalRGB<<>>]", b"not a profile"),
            b"[/ICCBased 12 0 R]",
            &stream("/Alternate/DeviceRGB", b"not a profile"),
            b"[/ICCBased 14 0 R]",
            &stream("", b"not a profile"),
            b"[/ICCBased 16 0 R]",
            &stream("/N 3/Range[0 1 0 1 0 0.5]", &srgb),
            b"[/ICCBased 18 0 R]",
            &stream("/N 3/Alternate/DeviceGray", b"not a profile"),
            b"[/ICCBased 5]",
        ]);
        let at = |n: u32| ColourSpace::load(&d, &obj(n), None);
        let s = at(1).unwrap();
        assert!(matches!(*s, ColourSpace::Icc { .. }));
        assert_eq!(s.components(), 3);
        assert!(close(rgb(&s, &[0.2, 0.4, 0.6]), [0.2, 0.4, 0.6], 0.002));
        assert!(close(rgb(&s, &[1.0, 1.0, 1.0]), [1.0; 3], 0.002));
        assert_eq!(s.default_decode(8), vec![[0.0, 1.0]; 3]);
        let s = at(3).unwrap();
        assert!(matches!(*s, ColourSpace::Icc { .. }));
        assert!(close(rgb(&s, &[0.5]), [0.5; 3], 0.002));
        // A profile whose channels don't match /N gives way to /Alternate.
        assert!(matches!(*at(5).unwrap(), ColourSpace::DeviceGray));
        // A profile that doesn't read gives way to the device space of /N components.
        assert!(matches!(*at(7).unwrap(), ColourSpace::DeviceCmyk));
        assert!(matches!(*at(9).unwrap(), ColourSpace::CalRgb { .. }));
        assert!(matches!(*at(11).unwrap(), ColourSpace::DeviceRgb));
        assert!(at(13).is_err());
        let s = at(15).unwrap();
        assert_eq!(s.default_decode(8), [[0.0, 1.0], [0.0, 1.0], [0.0, 0.5]]);
        assert!(close(rgb(&s, &[0.0, 0.0, 1.0]), [0.0, 0.0, 0.5], 0.002));
        // An alternate of the wrong size is skipped too.
        assert!(matches!(*at(17).unwrap(), ColourSpace::DeviceRgb));
        assert!(at(19).is_err());
    }

    #[test]
    fn indexed() {
        let d = doc(&[
            b"[/Indexed/DeviceRGB 1<FF0000 00FF00>]",
            b"[/I/RGB 3(\xff\x00\x00)]",
            b"[/Indexed/DeviceRGB 1 4 0 R]",
            &stream("", b"\x00\x00\xff\xff\xff\xff"),
            b"[/Indexed/DeviceGray 300<80>]",
            b"[/Indexed/DeviceRGB -1<>]",
            b"[/Indexed/Pattern 1<>]",
            b"[/Indexed[/Indexed/DeviceGray 1<00FF>]1<0001>]",
            b"[/Indexed/DeviceRGB 1 5]",
            b"[/Indexed[/Lab<</Range[-128 127 -128 127]>>]0<FF8080>]",
        ]);
        let at = |n: u32| ColourSpace::load(&d, &obj(n), None);
        let s = at(1).unwrap();
        assert_eq!(s.components(), 1);
        assert_eq!(s.initial_colour(), [0.0]);
        assert_eq!(s.default_decode(4), [[0.0, 15.0]]);
        assert_eq!(rgb(&s, &[0.0]), [1.0, 0.0, 0.0]);
        assert_eq!(rgb(&s, &[1.0]), [0.0, 1.0, 0.0]);
        assert_eq!(rgb(&s, &[0.7]), [0.0, 1.0, 0.0]);
        assert_eq!(rgb(&s, &[9.0]), [0.0, 1.0, 0.0]);
        assert_eq!(rgb(&s, &[-3.0]), [1.0, 0.0, 0.0]);
        // A short table is padded with black.
        let s = at(2).unwrap();
        assert_eq!(rgb(&s, &[0.0]), [1.0, 0.0, 0.0]);
        assert_eq!(rgb(&s, &[3.0]), [0.0; 3]);
        let s = at(3).unwrap();
        assert_eq!(rgb(&s, &[0.0]), [0.0, 0.0, 1.0]);
        assert_eq!(rgb(&s, &[1.0]), [1.0; 3]);
        // A hival past 255 is 255.
        let s = at(5).unwrap();
        assert_eq!(s.default_decode(8), [[0.0, 255.0]]);
        assert_eq!(rgb(&s, &[255.0]), [0.0; 3]);
        for n in [6, 7, 8, 9] {
            assert!(at(n).is_err(), "{n}");
        }
        // Bytes span the base's ranges.
        let s = at(10).unwrap();
        assert!(close(rgb(&s, &[0.0]), [1.0; 3], 0.01));
    }

    #[test]
    fn separation() {
        let d = doc(&[
            b"[/Separation/Spot/DeviceCMYK<</FunctionType 2/Domain[0 1]/N 1/C0[0 0 0 0]/C1[0 1 1 0]>>]",
            b"[/Separation/All/DeviceCMYK<</FunctionType 2/Domain[0 1]/N 1/C0[0 0 0 0]/C1[1 1 1 1]>>]",
            b"[/Separation/None/DeviceGray<</FunctionType 2/Domain[0 1]/N 1>>]",
            b"[/Separation/Spot/Pattern<</FunctionType 2/Domain[0 1]/N 1>>]",
            b"[/Separation/Spot/DeviceGray]",
            b"[/Separation 5/DeviceGray<</FunctionType 2/Domain[0 1]/N 1>>]",
            b"[/Separation/Spot/DeviceRGB<</FunctionType 2/Domain[0 1]/N 1/C0[0]/C1[1]>>]",
        ]);
        let at = |n: u32| ColourSpace::load(&d, &obj(n), None);
        let s = at(1).unwrap();
        assert_eq!((s.components(), s.initial_colour()), (1, vec![1.0]));
        assert_eq!(s.default_decode(8), [[0.0, 1.0]]);
        assert_eq!(rgb(&s, &[0.0]), [1.0; 3]);
        assert_eq!(rgb(&s, &[1.0]), [1.0, 0.0, 0.0]);
        assert_eq!(rgb(&s, &[0.5]), [1.0, 0.5, 0.5]);
        assert_eq!(rgb(&s, &[7.0]), [1.0, 0.0, 0.0]);
        assert!(!s.paints_nothing());
        let all = at(2).unwrap();
        assert_eq!(rgb(&all, &[0.25]), [0.75; 3]);
        assert!(at(3).unwrap().paints_nothing());
        for n in [4, 5, 6] {
            assert!(at(n).is_err(), "{n}");
        }
        // A transform with fewer outputs than the alternate has components: the rest are 0.
        assert_eq!(rgb(&at(7).unwrap(), &[0.5]), [0.5, 0.0, 0.0]);
    }

    #[test]
    fn device_n() {
        let d = doc(&[
            b"[/DeviceN[/Cyan/Magenta]/DeviceCMYK 2 0 R]",
            &stream("/FunctionType 4/Domain[0 1 0 1]/Range[0 1 0 1 0 1 0 1]", b"{ 0 0 }"),
            b"[/DeviceN[/None/None]/DeviceCMYK 2 0 R<</Subtype/NChannel/Colorants<<>>>>]",
            b"[/DeviceN[/Cyan/None]/DeviceCMYK 2 0 R 99 0 R]",
            b"[/DeviceN[]/DeviceCMYK 2 0 R]",
            b"[/DeviceN[/A 5]/DeviceCMYK 2 0 R]",
            b"[/DeviceN/A/DeviceCMYK 2 0 R]",
        ]);
        let at = |n: u32| ColourSpace::load(&d, &obj(n), None);
        let s = at(1).unwrap();
        assert_eq!((s.components(), s.initial_colour()), (2, vec![1.0, 1.0]));
        assert_eq!(rgb(&s, &[1.0, 0.0]), [0.0, 1.0, 1.0]);
        assert_eq!(rgb(&s, &[0.0, 1.0]), [1.0, 0.0, 1.0]);
        assert_eq!(rgb(&s, &[0.5]), [0.5, 1.0, 1.0]);
        assert!(!s.paints_nothing());
        let none = at(3).unwrap();
        assert!(none.paints_nothing());
        // Attributes are not needed to draw.
        assert!(!at(4).unwrap().paints_nothing());
        for n in [5, 6, 7] {
            assert!(at(n).is_err(), "{n}");
        }
    }

    #[test]
    fn patterns() {
        let d = Document::new();
        let p = ColourSpace::load(&d, &name(b"Pattern"), None).unwrap();
        assert_eq!(p.components(), 0);
        assert!(p.initial_colour().is_empty());
        assert_eq!(rgb(&p, &[]), [0.0; 3]);
        assert!(p.default_decode(8).is_empty());
        let mut row = [[1.0; 3]; 2];
        p.to_rgb_row(&[], &Conversion::default(), &mut row);
        assert_eq!(row, [[0.0; 3]; 2]);
        let p = ColourSpace::load(&d, &Object::Array(vec![name(b"Pattern")]), None).unwrap();
        assert!(matches!(*p, ColourSpace::Pattern { base: None }));
        let u = ColourSpace::load(&d, &Object::Array(vec![name(b"Pattern"), name(b"DeviceRGB")]), None).unwrap();
        assert_eq!(u.components(), 3);
        assert_eq!(u.initial_colour(), [0.0; 3]);
        assert_eq!(rgb(&u, &[0.0, 0.5, 1.0]), [0.0, 0.5, 1.0]);
        u.to_rgb_row(&[0.0, 0.5, 1.0], &Conversion::default(), &mut row);
        assert_eq!(row[0], [0.0, 0.5, 1.0]);
        assert!(ColourSpace::load(&d, &Object::Array(vec![name(b"Pattern"), name(b"Pattern")]), None).is_err());
    }

    #[test]
    fn rows_match_single_colours() {
        let srgb = Space::Srgb.icc();
        let d = doc(&[
            b"[/CalGray<</WhitePoint[0.9505 1 1.089]/Gamma 1.8>>]",
            b"[/CalRGB<</WhitePoint[0.9505 1 1.089]/Gamma[2.2 2.2 2.2]/Matrix[0.4124 0.2126 0.0193 0.3576 0.7152 0.1192 0.1805 0.0722 0.9505]>>]",
            b"[/Lab<</WhitePoint[0.9642 1 0.8249]>>]",
            b"[/ICCBased 5 0 R]",
            &stream("/N 3", &srgb),
            b"[/Indexed/DeviceRGB 2<FF0000 00FF00 0000FF>]",
            b"[/Separation/Spot/DeviceCMYK<</FunctionType 2/Domain[0 1]/N 1/C0[0 0 0 0]/C1[0 1 1 0]>>]",
            b"[/DeviceN[/Cyan/Magenta]/DeviceCMYK 16 0 R]",
            b"[/DeviceN[/A/B/C/D]/DeviceCMYK 10 0 R]",
            &stream("/FunctionType 4/Domain[0 1 0 1 0 1 0 1]/Range[0 1 0 1 0 1 0 1]", b"{ }"),
            b"[/DeviceN[/A/B/C/D/E]/DeviceRGB 12 0 R]",
            &stream("/FunctionType 4/Domain[0 1 0 1 0 1 0 1 0 1]/Range[0 1 0 1 0 1]", b"{ pop pop }"),
            b"/DeviceGray",
            b"/DeviceRGB",
            b"/DeviceCMYK",
            &stream("/FunctionType 4/Domain[0 1 0 1]/Range[0 1 0 1 0 1 0 1]", b"{ 0.5 0 }"),
        ]);
        let conv = Conversion::default();
        for n in [1, 2, 3, 4, 6, 7, 8, 9, 11, 13, 14, 15] {
            let s = ColourSpace::load(&d, &obj(n), None).unwrap();
            let k = s.components();
            // Enough colours to build the grid, spread over each component's range.
            let count = 90_000;
            let comps: Vec<f32> = (0..count * k)
                .map(|i| {
                    let [lo, hi] = s.range(i % k);
                    lo + ((i * 7919 + i / k * 104_729) % 1000) as f32 / 999.0 * (hi - lo)
                })
                .collect();
            // In parts: one colour at a time until the grid pays, then the grid.
            // The plain CMYK formula bends where ink sums reach 1, between grid points.
            let tolerance = if n == 9 { 0.025 } else { 0.005 };
            let mut out = vec![[0.0; 3]; count];
            let (first, rest) = out.split_at_mut(10);
            s.to_rgb_row(&comps[..10 * k], &conv, first);
            s.to_rgb_row(&comps[10 * k..], &conv, rest);
            for (i, (c, o)) in comps.chunks_exact(k).zip(&out).enumerate() {
                let want = s.to_rgb(c, &conv);
                if i < 10 {
                    assert_eq!(*o, want, "object {n}");
                } else {
                    assert!(close(*o, want, tolerance), "object {n}, colour {c:?}: {o:?} for {want:?}");
                }
            }
            if !matches!(*s, ColourSpace::DeviceGray | ColourSpace::DeviceRgb | ColourSpace::DeviceCmyk) && k <= 4 {
                assert!(!s.cache().unwrap().fast.lock().unwrap().is_empty(), "object {n} built no fast form");
            }
        }
    }

    #[test]
    fn rows_take_whole_colours() {
        let s = ColourSpace::load(&Document::new(), &name(b"DeviceRGB"), None).unwrap();
        let mut out = [[9.0; 3]; 3];
        s.to_rgb_row(&[0.1, 0.2, 0.3, 0.4, 0.5], &Conversion::default(), &mut out);
        assert_eq!(out, [[0.1, 0.2, 0.3], [9.0; 3], [9.0; 3]]);
        s.to_rgb_row(&[0.1, 0.2, 0.3, 0.4, 0.5, 0.6], &Conversion::default(), &mut out[..1]);
        assert_eq!(out[0], [0.1, 0.2, 0.3]);
        let gray = ColourSpace::load(&Document::new(), &name(b"G"), None).unwrap();
        gray.to_rgb_row(&[f32::NAN, 0.5], &Conversion::default(), &mut out[..2]);
        assert_eq!(out[..2], [[0.0; 3], [0.5; 3]]);
    }

    #[test]
    fn damaged_spaces_fail_to_load() {
        for text in [
            &b"5"[..],
            b"(DeviceRGB)",
            b"[]",
            b"[5]",
            b"[/Unknown 1]",
            b"[/CalRGB]",
            b"[/Lab 2]",
            b"[/ICCBased]",
            b"[/Indexed/DeviceRGB]",
            b"[/Separation]",
            b"[/DeviceN[/A]]",
            b"[/Indexed 1 0 R 0<00>]",
        ] {
            assert!(load(&[text]).is_err(), "{}", String::from_utf8_lossy(text));
        }
        assert!(ColourSpace::load(&Document::new(), &obj(99), None).is_err());
        // NaN and missing components give colours, not NaN.
        let s = load(&[b"[/Lab<<>>]"]).unwrap();
        assert!(rgb(&s, &[f32::NAN, f32::INFINITY]).iter().all(|v| v.is_finite()));
    }
}
