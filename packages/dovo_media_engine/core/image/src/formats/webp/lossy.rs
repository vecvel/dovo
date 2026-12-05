//! WebP lossy pictures: a VP8 key frame (decoded by the engine's VP8 decoder), turned into RGB
//! the way the format's reference decoder does by default, so the colours are the same.
//!
//! Chroma is upsampled with the "fancy" filter: each output pixel's chroma is the 9-3-3-1
//! weighted mix of the four nearest chroma samples (the nearest weighing 9), with the edges
//! mirrored, and Y'CbCr goes to RGB with BT.601 limited-range coefficients in 14-bit fixed point.

use dovo_av::decoders::video::VideoDecoder;
use dovo_av::decoders::video::vpx::Vp8Decoder;
use dovo_base::pixels::PicturePlanes;

use crate::formats::Error;

/// Largest lossy picture decoded, in pixels (the engine's VP8 decoder's budget, an 8K picture);
/// the format allows up to 16383 × 16383.
const MAX_PIXELS: usize = 8192 * 8192;

/// Size of a VP8 key frame from its first 10 bytes or more, after checking its header as the
/// reference decoder does before decoding: a shown key frame of profile 0 to 3 whose first
/// partition fits the `declared` frame size.
pub(crate) fn info(frame: &[u8], declared: usize) -> Option<(usize, usize)> {
    if frame.len() < 10 {
        return None;
    }
    let tag = frame[0] as u32 | (frame[1] as u32) << 8 | (frame[2] as u32) << 16;
    let (key, profile, shown, first) = (tag & 1 == 0, (tag >> 1) & 7, (tag >> 4) & 1 == 1, tag >> 5);
    if !key || profile > 3 || !shown || first as usize >= declared || frame[3..6] != [0x9d, 0x01, 0x2a] {
        return None;
    }
    let w = u16::from_le_bytes([frame[6], frame[7]]) as usize & 0x3fff;
    let h = u16::from_le_bytes([frame[8], frame[9]]) as usize & 0x3fff;
    (w > 0 && h > 0).then_some((w, h))
}

/// A decoded frame's planes (chroma at half width and height, rounded up).
pub(crate) struct Yuv {
    pub width: usize,
    pub height: usize,
    pub y: Vec<u8>,
    pub u: Vec<u8>,
    pub v: Vec<u8>,
    pub y_stride: usize,
    pub c_stride: usize,
}

/// Decodes a VP8 key frame. A frame whose partitions end before the decoder is done comes back
/// with `Truncated` (the missing bits read as zeros).
pub(crate) fn decode(frame: &[u8]) -> Result<(Yuv, Option<Error>), Error> {
    let (w, h) = info(frame, frame.len()).ok_or(Error::Invalid("lossy frame header"))?;
    if w * h > MAX_PIXELS {
        return Err(Error::Unsupported("lossy pictures over 64 megapixels"));
    }
    let mut decoder = Vp8Decoder::new(&Default::default()).ok_or(Error::Invalid("lossy frame"))?;
    let picture = decoder.decode(frame, 0, None, true).pop().ok_or(Error::Invalid("lossy frame"))?;
    let damage = decoder.ran_out().then_some(Error::Truncated);
    match picture.planes {
        PicturePlanes::U8 { y, cb, cr, y_stride, c_stride } if picture.width == w && picture.height == h => {
            Ok((Yuv { width: w, height: h, y, u: cb, v: cr, y_stride, c_stride }, damage))
        }
        _ => Err(Error::Invalid("lossy frame")),
    }
}

#[inline(always)]
fn mul_hi(v: i32, c: i32) -> i32 {
    (v * c) >> 8
}

#[inline(always)]
fn clip8(v: i32) -> u8 {
    if v & !((256 << 6) - 1) == 0 {
        (v >> 6) as u8
    } else if v < 0 {
        0
    } else {
        255
    }
}

#[inline(always)]
fn rgb(y: u8, u: u32, v: u32, out: &mut [u8]) {
    let (y, u, v) = (mul_hi(y as i32, 19077), u as i32, v as i32);
    out[0] = clip8(y + mul_hi(v, 26149) - 14234);
    out[1] = clip8(y - mul_hi(u, 6419) - mul_hi(v, 13320) + 8708);
    out[2] = clip8(y + mul_hi(u, 33050) - 17685);
}

/// Chroma at the two pixels of a column pair of one output row, from the chroma samples above
/// and below the row pair (`near` the row's own side, `far` the other) at x - 1 and x.
#[inline(always)]
fn mix(near_l: u32, near: u32, far_l: u32, far: u32) -> (u32, u32) {
    // The left pixel is nearest near_l (weight 9 = 8 + 1 of the half-way mix), the right one
    // near; the diagonal opposite weighs 1, the other two 3.
    let d_left = (near_l + 3 * near + 3 * far_l + far + 8) >> 3;
    let d_right = (3 * near_l + near + far_l + 3 * far + 8) >> 3;
    ((d_left + near_l) >> 1, (d_right + near) >> 1)
}

/// One output row: `near` chroma (u, v) is the sample row on this row's side of the pair, `far`
/// the other; `ch` is 3 or 4 bytes a pixel (the 4th is left alone).
#[allow(clippy::too_many_arguments)]
fn row(y: &[u8], near_u: &[u8], near_v: &[u8], far_u: &[u8], far_v: &[u8], out: &mut [u8], ch: usize, width: usize) {
    let edge = |n: u8, f: u8| (3 * n as u32 + f as u32 + 2) >> 2;
    rgb(y[0], edge(near_u[0], far_u[0]), edge(near_v[0], far_v[0]), &mut out[..3]);
    let pairs = (width - 1) >> 1;
    for x in 1..=pairs {
        let (ul, ur) = mix(near_u[x - 1] as u32, near_u[x] as u32, far_u[x - 1] as u32, far_u[x] as u32);
        let (vl, vr) = mix(near_v[x - 1] as u32, near_v[x] as u32, far_v[x - 1] as u32, far_v[x] as u32);
        rgb(y[2 * x - 1], ul, vl, &mut out[(2 * x - 1) * ch..(2 * x - 1) * ch + 3]);
        rgb(y[2 * x], ur, vr, &mut out[2 * x * ch..2 * x * ch + 3]);
    }
    if width & 1 == 0 {
        let c = pairs;
        rgb(y[width - 1], edge(near_u[c], far_u[c]), edge(near_v[c], far_v[c]), &mut out[(width - 1) * ch..(width - 1) * ch + 3]);
    }
}

impl Yuv {
    /// Writes RGB of rows `y0 .. y0 + rows` into the first three bytes of each `ch`-byte pixel
    /// of `out` (rows `stride` bytes apart), on all cores for large pictures.
    pub fn to_rgb<'a>(&'a self, y0: usize, rows: usize, out: &mut [u8], stride: usize, ch: usize) {
        let (w, h) = (self.width, self.height);
        let cw = w.div_ceil(2);
        let last = h.div_ceil(2) - 1;
        let c = |plane: &'a [u8], c: usize| &plane[c * self.c_stride..c * self.c_stride + cw];
        crate::formats::for_rows(&mut out[..stride * rows], stride, w * rows, |i, out| {
            // Row 0 has chroma row 0 on both sides; rows 2k - 1 and 2k sit between chroma rows
            // k - 1 and k (each nearer its own side); the last row of an even height has the
            // last chroma row on both sides.
            let r = y0 + i;
            let (near, far) = match r {
                0 => (0, 0),
                _ if r & 1 == 1 => ((r >> 1).min(last), ((r + 1) >> 1).min(last)),
                _ => (r >> 1, (r >> 1) - 1),
            };
            let y = &self.y[r * self.y_stride..r * self.y_stride + w];
            row(y, c(&self.u, near), c(&self.v, near), c(&self.u, far), c(&self.v, far), &mut out[..w * ch], ch, w);
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colour_conversion_matches_the_fixed_point_formulas() {
        let mut px = [0u8; 3];
        rgb(16, 128, 128, &mut px);
        assert_eq!(px, [0, 0, 0]);
        rgb(235, 128, 128, &mut px);
        assert_eq!(px, [255, 255, 255]);
    }

    #[test]
    fn flat_chroma_stays_flat() {
        let yuv = Yuv { width: 5, height: 4, y: vec![100; 20], u: vec![60; 6], v: vec![200; 6], y_stride: 5, c_stride: 3 };
        let mut out = vec![0u8; 5 * 4 * 3];
        yuv.to_rgb(0, 4, &mut out, 15, 3);
        let mut want = [0u8; 3];
        rgb(100, 60, 200, &mut want);
        assert!(out.chunks(3).all(|p| p == want));
    }

    #[test]
    fn headers_are_checked() {
        let mut f = vec![0x50, 0x02, 0x00, 0x9d, 0x01, 0x2a, 0x10, 0x00, 0x08, 0x00];
        f.resize(40, 0);
        assert_eq!(info(&f, 40), Some((16, 8)));
        assert_eq!(info(&f, 18), None);
        f[0] |= 1; // inter frame
        assert_eq!(info(&f, 40), None);
        f[0] = 0x40; // not shown
        assert_eq!(info(&f, 40), None);
    }
}
