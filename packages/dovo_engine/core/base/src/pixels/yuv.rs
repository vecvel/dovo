//! Y'CbCr ↔ RGB with an explicit matrix and range.
//!
//! Integer maths with 16 fraction bits, rounded to nearest, clamped to the sample range: the same
//! result on every CPU. Subsampled chroma is brought to full size with a triangle filter centred
//! between luma samples (3/4 of the nearer chroma sample, 1/4 of the further one, in each
//! direction), and made from full-size chroma by averaging the luma samples each chroma sample
//! covers.

use super::{Alpha, Format, Layout, Limits, Picture, PictureError, PictureRef, PlaneView, chroma_len};

/// The coefficients relating R'G'B' to Y'CbCr.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Matrix {
    /// Standard-definition video and JPEG (ITU-R BT.601).
    Bt601,
    /// High-definition video (ITU-R BT.709).
    Bt709,
    /// Ultra-high-definition video, non-constant luminance (ITU-R BT.2020).
    Bt2020,
}

impl Matrix {
    /// (Kr, Kb).
    const fn weights(self) -> (f64, f64) {
        match self {
            Matrix::Bt601 => (0.299, 0.114),
            Matrix::Bt709 => (0.2126, 0.0722),
            Matrix::Bt2020 => (0.2627, 0.0593),
        }
    }
}

/// Which codes the samples use.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Range {
    /// Every code: 0 is black, the maximum is white (JPEG, PNG).
    Full,
    /// Video codes: luma from 16 to 235, chroma from 16 to 240 (at 8 bits, scaled up for more).
    Limited,
}

/// Matrix and range of a Y'CbCr picture.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct YuvSpec {
    pub matrix: Matrix,
    pub range: Range,
}

impl YuvSpec {
    pub const JPEG: YuvSpec = YuvSpec { matrix: Matrix::Bt601, range: Range::Full };
    pub const BT601_LIMITED: YuvSpec = YuvSpec { matrix: Matrix::Bt601, range: Range::Limited };
    pub const BT709_LIMITED: YuvSpec = YuvSpec { matrix: Matrix::Bt709, range: Range::Limited };
    pub const BT709_FULL: YuvSpec = YuvSpec { matrix: Matrix::Bt709, range: Range::Full };
}

const FRAC: u32 = 16;
const ONE: f64 = (1u64 << FRAC) as f64;

fn fix(v: f64) -> i64 {
    (v * ONE).round() as i64
}

/// Offsets and spans of the codes at `bits` bits: (luma black, luma span, chroma span, chroma centre).
fn codes(range: Range, bits: u8) -> (i64, f64, f64, i64) {
    let max = ((1u32 << bits) - 1) as f64;
    let centre = 1i64 << (bits - 1);
    match range {
        Range::Full => (0, max, max, centre),
        Range::Limited => {
            let scale = (1u32 << (bits - 8)) as f64;
            (16 * scale as i64, 219.0 * scale, 224.0 * scale, centre)
        }
    }
}

/// Fixed-point factors for Y'CbCr → RGB at `bits` bits.
struct ToRgb {
    y0: i64,
    y: i64,
    cr_r: i64,
    cb_g: i64,
    cr_g: i64,
    cb_b: i64,
    centre: i64,
    max: i64,
}

impl ToRgb {
    fn new(spec: YuvSpec, bits: u8) -> ToRgb {
        let (kr, kb) = spec.matrix.weights();
        let kg = 1.0 - kr - kb;
        let (y0, yspan, cspan, centre) = codes(spec.range, bits);
        let max = (1i64 << bits) - 1;
        let m = max as f64;
        ToRgb {
            y0,
            y: fix(m / yspan),
            cr_r: fix(2.0 * (1.0 - kr) * m / cspan),
            cb_g: fix(2.0 * kb * (1.0 - kb) / kg * m / cspan),
            cr_g: fix(2.0 * kr * (1.0 - kr) / kg * m / cspan),
            cb_b: fix(2.0 * (1.0 - kb) * m / cspan),
            centre,
            max,
        }
    }

    #[inline]
    fn pixel(&self, y: i64, cb: i64, cr: i64) -> [i64; 3] {
        let half = 1i64 << (FRAC - 1);
        let yy = (y - self.y0) * self.y + half;
        let (cb, cr) = (cb - self.centre, cr - self.centre);
        let r = (yy + cr * self.cr_r) >> FRAC;
        let g = (yy - cb * self.cb_g - cr * self.cr_g) >> FRAC;
        let b = (yy + cb * self.cb_b) >> FRAC;
        [r.clamp(0, self.max), g.clamp(0, self.max), b.clamp(0, self.max)]
    }
}

/// Fixed-point factors for RGB → Y'CbCr at `bits` bits.
struct ToYuv {
    y0: i64,
    yr: i64,
    yg: i64,
    yb: i64,
    cb: [i64; 3],
    cr: [i64; 3],
    centre: i64,
    max: i64,
}

impl ToYuv {
    fn new(spec: YuvSpec, bits: u8) -> ToYuv {
        let (kr, kb) = spec.matrix.weights();
        let kg = 1.0 - kr - kb;
        let (y0, yspan, cspan, centre) = codes(spec.range, bits);
        let m = ((1i64 << bits) - 1) as f64;
        let ys = yspan / m;
        let cs = cspan / m;
        ToYuv {
            y0,
            yr: fix(kr * ys),
            yg: fix(kg * ys),
            yb: fix(kb * ys),
            cb: [fix(-kr / (2.0 * (1.0 - kb)) * cs), fix(-kg / (2.0 * (1.0 - kb)) * cs), fix(0.5 * cs)],
            cr: [fix(0.5 * cs), fix(-kg / (2.0 * (1.0 - kr)) * cs), fix(-kb / (2.0 * (1.0 - kr)) * cs)],
            centre,
            max: (1i64 << bits) - 1,
        }
    }

    #[inline]
    fn luma(&self, [r, g, b]: [i64; 3]) -> i64 {
        (self.y0 + ((r * self.yr + g * self.yg + b * self.yb + (1 << (FRAC - 1))) >> FRAC)).clamp(0, self.max)
    }

    /// Chroma of the sum of `n` pixels (`n` a power of two, `shift` its log2).
    #[inline]
    fn chroma(&self, [r, g, b]: [i64; 3], shift: u32) -> (i64, i64) {
        let round = 1i64 << (FRAC + shift - 1);
        let cb = self.centre + ((r * self.cb[0] + g * self.cb[1] + b * self.cb[2] + round) >> (FRAC + shift));
        let cr = self.centre + ((r * self.cr[0] + g * self.cr[1] + b * self.cr[2] + round) >> (FRAC + shift));
        (cb.clamp(0, self.max), cr.clamp(0, self.max))
    }
}

/// Positions of R, G, B and alpha in a packed RGB layout.
fn rgb_order(layout: Layout) -> Option<([usize; 3], Option<usize>)> {
    match layout {
        Layout::Rgb => Some(([0, 1, 2], None)),
        Layout::Rgba => Some(([0, 1, 2], Some(3))),
        Layout::Bgr => Some(([2, 1, 0], None)),
        Layout::Bgra => Some(([2, 1, 0], Some(3))),
        _ => None,
    }
}

/// Reads sample `i` of a plane of either width as i64.
#[inline]
fn sample(p: &PlaneView<'_>, y: usize, x: usize) -> i64 {
    match p {
        PlaneView::U8(p) => p.row(y)[x] as i64,
        PlaneView::U16(p) => p.row(y)[x] as i64,
    }
}

/// One chroma plane at full size, row `y`, into `out` (`width` samples).
fn chroma_row(p: &PlaneView<'_>, sx: u8, sy: u8, y: usize, width: usize, out: &mut [i64], sums: &mut Vec<i64>) {
    let (cw, ch) = (p.width(), p.height());
    // Vertical: rows weighted 3:1 (subsampled) or the row alone, both scaled to 4.
    sums.clear();
    if sy == 1 {
        let near = (y >> 1).min(ch - 1);
        let far = if y & 1 == 0 { near.saturating_sub(1) } else { (near + 1).min(ch - 1) };
        sums.extend((0..cw).map(|x| 3 * sample(p, near, x) + sample(p, far, x)));
    } else {
        let row = y.min(ch - 1);
        sums.extend((0..cw).map(|x| 4 * sample(p, row, x)));
    }
    if sx == 1 {
        for (x, o) in out.iter_mut().enumerate().take(width) {
            let i = (x >> 1).min(cw - 1);
            let other = if x & 1 == 0 { i.saturating_sub(1) } else { (i + 1).min(cw - 1) };
            *o = (3 * sums[i] + sums[other] + 8) >> 4;
        }
    } else {
        for (x, o) in out.iter_mut().enumerate().take(width) {
            *o = (sums[x] + 2) >> 2;
        }
    }
}

/// A Y'CbCr picture as packed RGB (`layout`: RGB, RGBA, BGR or BGRA; alpha opaque) of the same
/// bits per sample, converted with the picture's own matrix and range.
pub fn to_rgb(src: &PictureRef<'_>, layout: Layout, limits: &Limits) -> Result<Picture, PictureError> {
    let (order, alpha) = rgb_order(layout).ok_or(PictureError::Format)?;
    if !src.format.layout.is_yuv() || src.format.bits < 8 || src.planes.len() < 3 {
        return Err(PictureError::Format);
    }
    let bits = src.format.bits;
    let format = Format { layout, bits, alpha: Alpha::Straight, yuv: src.format.yuv };
    let mut out = Picture::new(src.width, src.height, format, limits)?;
    let m = ToRgb::new(src.format.yuv, bits);
    let (sx, sy) = src.format.layout.chroma_shift();
    let ch = layout.channels();
    let w = src.width;
    let (mut cb, mut cr, mut sums) = (vec![0i64; w], vec![0i64; w], Vec::with_capacity(chroma_len(w, sx)));
    let mut row = vec![0i64; w * ch];
    for y in 0..src.height {
        chroma_row(&src.planes[1], sx, sy, y, w, &mut cb, &mut sums);
        chroma_row(&src.planes[2], sx, sy, y, w, &mut cr, &mut sums);
        for x in 0..w {
            let rgb = m.pixel(sample(&src.planes[0], y, x), cb[x], cr[x]);
            for (c, v) in order.iter().zip(rgb) {
                row[x * ch + c] = v;
            }
            if let Some(a) = alpha {
                row[x * ch + a] = m.max;
            }
        }
        store(&mut out, 0, y, &row, bits > 8);
    }
    Ok(out)
}

/// A packed RGB picture (RGB, RGBA, BGR or BGRA; alpha dropped) as Y'CbCr in `layout` with
/// `spec`'s matrix and range, same bits per sample (8 or more).
pub fn from_rgb(src: &PictureRef<'_>, layout: Layout, spec: YuvSpec, limits: &Limits) -> Result<Picture, PictureError> {
    let (order, _) = rgb_order(src.format.layout).ok_or(PictureError::Format)?;
    if !layout.is_yuv() || src.format.bits < 8 {
        return Err(PictureError::Format);
    }
    let bits = src.format.bits;
    let mut out = Picture::new(src.width, src.height, Format::yuv(layout, bits, spec), limits)?;
    let m = ToYuv::new(spec, bits);
    let (sx, sy) = layout.chroma_shift();
    let ch = src.format.layout.channels();
    let p = &src.planes[0];
    let rgb = |x: usize, y: usize| -> [i64; 3] { order.map(|c| sample(p, y, x * ch + c)) };
    let (w, h) = (src.width, src.height);
    let (cw, chh) = (chroma_len(w, sx), chroma_len(h, sy));
    let mut luma = Vec::with_capacity(w);
    let mut cbs = Vec::with_capacity(cw);
    let mut crs = Vec::with_capacity(cw);
    let wide = bits > 8;
    for y in 0..h {
        luma.clear();
        luma.extend((0..w).map(|x| m.luma(rgb(x, y))));
        store(&mut out, 0, y, &luma, wide);
    }
    for cy in 0..chh {
        cbs.clear();
        crs.clear();
        for cx in 0..cw {
            // Average the covered pixels; at a ragged edge, the last row or column stands in for
            // the missing ones, so every chroma sample averages a power of two.
            let mut sum = [0i64; 3];
            for dy in 0..(1usize << sy) {
                for dx in 0..(1usize << sx) {
                    let px = rgb(((cx << sx) + dx).min(w - 1), ((cy << sy) + dy).min(h - 1));
                    for c in 0..3 {
                        sum[c] += px[c];
                    }
                }
            }
            let (cb, cr) = m.chroma(sum, (sx + sy) as u32);
            cbs.push(cb);
            crs.push(cr);
        }
        store(&mut out, 1, cy, &cbs, wide);
        store(&mut out, 2, cy, &crs, wide);
    }
    Ok(out)
}

fn store(out: &mut Picture, plane: usize, y: usize, values: &[i64], wide: bool) {
    if wide {
        let mut p = out.plane_u16_mut(plane).expect("16-bit plane");
        for (d, &v) in p.row_mut(y).iter_mut().zip(values) {
            *d = v as u16;
        }
    } else {
        let mut p = out.plane_u8_mut(plane).expect("8-bit plane");
        for (d, &v) in p.row_mut(y).iter_mut().zip(values) {
            *d = v as u8;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rgb_picture(w: usize, h: usize, f: impl Fn(usize, usize) -> [u8; 3]) -> Picture {
        let f = &f;
        let data = (0..h).flat_map(|y| (0..w).flat_map(move |x| f(x, y))).collect::<Vec<_>>();
        Picture::from_u8(w, h, Format::new(Layout::Rgb, 8), data).unwrap()
    }

    #[test]
    fn known_values() {
        // Full-range BT.601 white, black and pure red.
        let m = ToRgb::new(YuvSpec::JPEG, 8);
        assert_eq!(m.pixel(255, 128, 128), [255, 255, 255]);
        assert_eq!(m.pixel(0, 128, 128), [0, 0, 0]);
        assert_eq!(m.pixel(76, 85, 255), [254, 0, 0]);
        // Limited-range BT.709: 16 is black, 235 white.
        let m = ToRgb::new(YuvSpec::BT709_LIMITED, 8);
        assert_eq!(m.pixel(16, 128, 128), [0, 0, 0]);
        assert_eq!(m.pixel(235, 128, 128), [255, 255, 255]);
        let m = ToRgb::new(YuvSpec::BT709_LIMITED, 10);
        assert_eq!(m.pixel(940, 512, 512), [1023, 1023, 1023]);
        let y = ToYuv::new(YuvSpec::BT709_LIMITED, 8);
        assert_eq!(y.luma([255, 255, 255]), 235);
        assert_eq!(y.chroma([255, 0, 0], 0).1, 240);
    }

    #[test]
    fn round_trip_444_every_matrix() {
        let src = rgb_picture(17, 9, |x, y| [(x * 15) as u8, (y * 28) as u8, ((x * y) % 256) as u8]);
        for spec in [YuvSpec::JPEG, YuvSpec::BT601_LIMITED, YuvSpec::BT709_LIMITED, YuvSpec::BT709_FULL] {
            let yuv = from_rgb(&src.view(), Layout::Yuv444, spec, &Limits::DEFAULT).unwrap();
            let back = to_rgb(&yuv.view(), Layout::Rgb, &Limits::DEFAULT).unwrap();
            let (a, b) = (src.plane_u8(0).unwrap(), back.plane_u8(0).unwrap());
            let worst = a.data.iter().zip(b.data).map(|(&p, &q)| (p as i32 - q as i32).abs()).max().unwrap();
            // Limited range has fewer codes than full: at most a couple of steps lost.
            assert!(worst <= if spec.range == Range::Full { 1 } else { 2 }, "{spec:?}: {worst}");
        }
    }

    #[test]
    fn subsampled_flat_colour_is_exact() {
        let src = rgb_picture(9, 7, |_, _| [200, 40, 90]);
        for layout in [Layout::Yuv420, Layout::Yuv422] {
            let yuv = from_rgb(&src.view(), layout, YuvSpec::JPEG, &Limits::DEFAULT).unwrap();
            assert_eq!(yuv.planes[1].stride, 5);
            let back = to_rgb(&yuv.view(), Layout::Bgra, &Limits::DEFAULT).unwrap();
            let p = back.plane_u8(0).unwrap();
            for px in p.data.chunks(4) {
                assert!((px[2] as i32 - 200).abs() <= 1 && (px[1] as i32 - 40).abs() <= 1 && (px[0] as i32 - 90).abs() <= 1);
                assert_eq!(px[3], 255);
            }
        }
    }

    #[test]
    fn sixteen_bit_and_errors() {
        let data: Vec<u16> = (0..4 * 2 * 3).map(|i| (i * 2700) as u16).collect();
        let src = Picture::from_u16(4, 2, Format::new(Layout::Rgb, 16), data).unwrap();
        let yuv = from_rgb(&src.view(), Layout::Yuv444, YuvSpec::BT709_FULL, &Limits::DEFAULT).unwrap();
        let back = to_rgb(&yuv.view(), Layout::Rgb, &Limits::DEFAULT).unwrap();
        let (a, b) = (src.plane_u16(0).unwrap(), back.plane_u16(0).unwrap());
        assert!(a.data.iter().zip(b.data).all(|(&p, &q)| (p as i32 - q as i32).abs() <= 1));
        assert_eq!(to_rgb(&src.view(), Layout::Rgb, &Limits::DEFAULT).unwrap_err(), PictureError::Format);
        assert_eq!(from_rgb(&src.view(), Layout::Gray, YuvSpec::JPEG, &Limits::DEFAULT).unwrap_err(), PictureError::Format);
    }
}
