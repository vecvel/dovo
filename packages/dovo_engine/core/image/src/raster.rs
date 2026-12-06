//! What the operations share: the error they return, the packed pictures they work on (one plane
//! of `u8` or `u16` samples, every channel of a pixel together), and running rows on all cores.

use dovo_base::pixels::{Alpha, Format, Layout, Limits, Picture, PictureError, PictureRef, PlaneMut, PlaneRef, alpha_index};
use dovo_draw::Mask;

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

impl From<dovo_draw::Error> for OpError {
    fn from(e: dovo_draw::Error) -> OpError {
        match e {
            dovo_draw::Error::Layout(s) => OpError::Layout(s),
            dovo_draw::Error::Invalid(s) => OpError::Invalid(s),
            dovo_draw::Error::TooLarge(e) => OpError::TooLarge(e),
        }
    }
}

/// What of a picture becomes a mask's coverage.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MaskSource {
    /// The alpha channel (opaque everywhere without one).
    Alpha,
    /// The luma (BT.709) of the colour, times alpha.
    Luminance,
}

/// A gray or RGB picture as a mask at `(0, 0)`.
pub fn mask_of(p: &PictureRef<'_>, source: MaskSource) -> Result<Mask, OpError> {
    let rgba = rgba8(p)?;
    let has_alpha = alpha_index(p.format.layout).is_some();
    let data = rgba
        .iter()
        .map(|px| match source {
            MaskSource::Alpha => {
                if has_alpha {
                    px[3]
                } else {
                    255
                }
            }
            MaskSource::Luminance => {
                let l = 0.2126 * px[0] as f32 + 0.7152 * px[1] as f32 + 0.0722 * px[2] as f32;
                (l * px[3] as f32 / 255.0 + 0.5) as u8
            }
        })
        .collect();
    Ok(Mask { x: 0, y: 0, width: p.width, height: p.height, data })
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn masks_from_pictures() {
        let p = Picture::from_u8(2, 1, Format::new(Layout::Rgba, 8), vec![255, 255, 255, 128, 255, 0, 0, 255]).unwrap();
        assert_eq!(mask_of(&p.view(), MaskSource::Alpha).unwrap().data, [128, 255]);
        assert_eq!(mask_of(&p.view(), MaskSource::Luminance).unwrap().data, [128, 54]);
        let g = Picture::from_u8(1, 1, Format::new(Layout::Gray, 8), vec![9]).unwrap();
        assert_eq!(mask_of(&g.view(), MaskSource::Alpha).unwrap().data, [255]);
    }
}
