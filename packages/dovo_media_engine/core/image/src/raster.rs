//! What the operations share: the error they return, the packed pictures they work on (one plane
//! of `u8` or `u16` samples, every channel of a pixel together), and running rows on all cores.

use dovo_base::pixels::{Alpha, Format, Layout, Limits, Picture, PictureError, PictureRef, PlaneMut, PlaneRef};

/// Why an operation couldn't run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpError {
    /// The picture's layout or depth isn't one this operation takes.
    Layout(&'static str),
    /// A parameter outside what the operation accepts.
    Invalid(&'static str),
    /// The result would be larger than the limits allow.
    TooLarge(PictureError),
    /// Stopped by the caller.
    Cancelled,
}

impl From<PictureError> for OpError {
    fn from(e: PictureError) -> OpError {
        OpError::TooLarge(e)
    }
}

/// A sample type: `u8` (up to 8 bits) or `u16`.
pub trait Sample: Copy + Default + Send + Sync + PartialEq + 'static {
    fn to_f32(self) -> f32;
    /// `v` rounded to the nearest sample and clamped to `0 ..= max`.
    fn from_f32(v: f32, max: f32) -> Self;
    fn to_u32(self) -> u32;
    fn from_u32(v: u32) -> Self;
}

impl Sample for u8 {
    #[inline(always)]
    fn to_f32(self) -> f32 {
        self as f32
    }
    #[inline(always)]
    fn from_f32(v: f32, max: f32) -> u8 {
        (v + 0.5).clamp(0.0, max) as u8
    }
    #[inline(always)]
    fn to_u32(self) -> u32 {
        self as u32
    }
    #[inline(always)]
    fn from_u32(v: u32) -> u8 {
        v as u8
    }
}

impl Sample for u16 {
    #[inline(always)]
    fn to_f32(self) -> f32 {
        self as f32
    }
    #[inline(always)]
    fn from_f32(v: f32, max: f32) -> u16 {
        (v + 0.5).clamp(0.0, max) as u16
    }
    #[inline(always)]
    fn to_u32(self) -> u32 {
        self as u32
    }
    #[inline(always)]
    fn from_u32(v: u32) -> u16 {
        v as u16
    }
}

/// The plane of a packed picture, by sample type.
#[derive(Clone, Copy, Debug)]
pub enum Packed<'a> {
    U8(PlaneRef<'a, u8>),
    U16(PlaneRef<'a, u16>),
}

/// The one plane of a packed (not Y'CbCr) picture.
pub fn packed<'a>(p: &PictureRef<'a>) -> Result<Packed<'a>, OpError> {
    if p.format.layout.is_yuv() {
        return Err(OpError::Layout("Y'CbCr pictures (convert to RGB first)"));
    }
    if let Some(plane) = p.plane_u8(0) {
        Ok(Packed::U8(plane))
    } else if let Some(plane) = p.plane_u16(0) {
        Ok(Packed::U16(plane))
    } else {
        Err(OpError::Layout("a picture without samples"))
    }
}

/// The writable plane of a packed picture.
pub enum PackedMut<'a> {
    U8(PlaneMut<'a, u8>),
    U16(PlaneMut<'a, u16>),
}

pub fn packed_mut(p: &mut Picture) -> Result<PackedMut<'_>, OpError> {
    if p.format.layout.is_yuv() {
        return Err(OpError::Layout("Y'CbCr pictures (convert to RGB first)"));
    }
    if p.format.wide() { p.plane_u16_mut(0).map(PackedMut::U16) } else { p.plane_u8_mut(0).map(PackedMut::U8) }
        .ok_or(OpError::Layout("a picture without samples"))
}

/// Index of the alpha channel within a pixel, if the layout has one.
pub const fn alpha_index(layout: Layout) -> Option<usize> {
    match layout {
        Layout::GrayAlpha => Some(1),
        Layout::Rgba | Layout::Bgra => Some(3),
        _ => None,
    }
}

/// Whether the colour channels are RGB in some order (not gray, not CMYK).
pub const fn is_rgb(layout: Layout) -> bool {
    matches!(layout, Layout::Rgb | Layout::Rgba | Layout::Bgr | Layout::Bgra)
}

/// A new packed picture of zero samples like `format`, within `limits`.
pub fn new_like(width: usize, height: usize, format: Format, limits: &Limits) -> Result<Picture, OpError> {
    Ok(Picture::new(width, height, format, limits)?)
}

/// An 8-bit straight-alpha RGBA copy of a gray, RGB or BGR picture (with or without alpha, any
/// depth up to 16 bits).
pub fn rgba8(p: &PictureRef<'_>) -> Result<Vec<[u8; 4]>, OpError> {
    let f = p.format;
    let (ch, order): (usize, [usize; 3]) = match f.layout {
        Layout::Gray | Layout::GrayAlpha => (f.layout.channels(), [0, 0, 0]),
        Layout::Rgb | Layout::Rgba => (f.layout.channels(), [0, 1, 2]),
        Layout::Bgr | Layout::Bgra => (f.layout.channels(), [2, 1, 0]),
        _ => return Err(OpError::Layout("gray or RGB pictures")),
    };
    let alpha = f.layout.has_alpha().then_some(ch - 1);
    let max = f.max_value() as u32;
    let to8 = |v: u32| ((v * 255 + max / 2) / max) as u8;
    let mut out = Vec::with_capacity(p.width * p.height);
    let mut push = |s: &[u32]| {
        let a = alpha.map_or(255, |i| to8(s[i]));
        let mut px = [to8(s[order[0]]), to8(s[order[1]]), to8(s[order[2]]), a];
        if f.alpha == Alpha::Premultiplied && a > 0 && a < 255 {
            for c in &mut px[..3] {
                *c = ((*c as u32 * 255 + a as u32 / 2) / a as u32).min(255) as u8;
            }
        }
        out.push(px);
    };
    let mut s = [0u32; 4];
    if let Some(plane) = p.plane_u8(0) {
        for row in plane.rows() {
            for px in row.chunks_exact(ch) {
                px.iter().zip(&mut s).for_each(|(&v, o)| *o = v as u32);
                push(&s[..ch]);
            }
        }
    } else if let Some(plane) = p.plane_u16(0) {
        for row in plane.rows() {
            for px in row.chunks_exact(ch) {
                px.iter().zip(&mut s).for_each(|(&v, o)| *o = v as u32);
                push(&s[..ch]);
            }
        }
    } else {
        return Err(OpError::Layout("a picture without samples"));
    }
    Ok(out)
}

/// Pictures from this many pixels on are worked on all cores.
pub const PARALLEL_PIXELS: usize = 1 << 18;

/// Threads for a job over `pixels` pixels in `rows` rows.
pub fn threads_for(pixels: usize, rows: usize) -> usize {
    if pixels < PARALLEL_PIXELS { 1 } else { dovo_base::threads::cores().min(rows).max(1) }
}

/// Calls `f(y, row)` for each `stride`-sample row of `out` (the last may be shorter but holds
/// `width` samples), on all cores in bands when there are `pixels` or more.
pub fn rows_mut<T: Send>(out: &mut [T], stride: usize, height: usize, pixels: usize, f: impl Fn(usize, &mut [T]) + Sync) {
    if stride == 0 || height == 0 {
        return;
    }
    let threads = threads_for(pixels, height);
    let band = height.div_ceil(threads);
    if threads <= 1 {
        for (y, row) in out.chunks_mut(stride).take(height).enumerate() {
            f(y, row);
        }
        return;
    }
    std::thread::scope(|scope| {
        for (i, rows) in out.chunks_mut(band * stride).enumerate() {
            let f = &f;
            scope.spawn(move || {
                for (y, row) in rows.chunks_mut(stride).enumerate() {
                    if i * band + y < height {
                        f(i * band + y, row);
                    }
                }
            });
        }
    });
}
