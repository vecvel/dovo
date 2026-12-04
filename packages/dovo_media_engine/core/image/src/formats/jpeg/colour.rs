//! Chroma upsampling and colour conversion, exact to the reference decoder's defaults.
//!
//! Upsampling by 2 in either direction interpolates (3/4 of the nearer sample, 1/4 of the
//! farther, with alternating rounding), with the edges repeating their last sample; other
//! ratios repeat samples. Y'CbCr goes to RGB with 16-bit fixed-point tables of the JFIF
//! (BT.601 full-range) equations, YCCK to CMYK the same way, inverted.

use super::idct::Sample;

/// How a component is brought to full size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Upsample {
    /// Already full size.
    None,
    /// 2:1 across, interpolated.
    H2V1,
    /// 2:1 down, interpolated.
    H1V2,
    /// 2:1 both ways, interpolated.
    H2V2,
    /// Any whole ratio, samples repeated.
    Box(usize, usize),
}

impl Upsample {
    /// The method for a component of `h`x`v` sampling under maxima `hmax`x`vmax` that is `width`
    /// samples wide; None for ratios that aren't whole.
    pub fn choose(h: usize, v: usize, hmax: usize, vmax: usize, width: usize) -> Option<Upsample> {
        if !hmax.is_multiple_of(h) || !vmax.is_multiple_of(v) {
            return None;
        }
        let (fh, fv) = (hmax / h, vmax / v);
        Some(match (fh, fv) {
            (1, 1) => Upsample::None,
            (2, 1) if width > 2 => Upsample::H2V1,
            (1, 2) => Upsample::H1V2,
            (2, 2) if width > 2 => Upsample::H2V2,
            _ => Upsample::Box(fh, fv),
        })
    }

    pub fn ratios(self) -> (usize, usize) {
        match self {
            Upsample::None => (1, 1),
            Upsample::H2V1 => (2, 1),
            Upsample::H1V2 => (1, 2),
            Upsample::H2V2 => (2, 2),
            Upsample::Box(h, v) => (h, v),
        }
    }
}

/// Output row `y`'s samples of a component into `out` (at least `width * fh` long): `row(i)` gives
/// component row `i` (callers keep the rows around `y / fv` available); `width` and `height` are
/// the component's own size, used to repeat the edges.
pub fn upsample_row<'a, S: Sample>(method: Upsample, y: usize, width: usize, height: usize, row: impl Fn(usize) -> &'a [S], out: &mut [i32]) {
    let (fh, fv) = method.ratios();
    let cy = y / fv;
    let near = row(cy);
    match method {
        Upsample::None => {
            for (o, s) in out[..width].iter_mut().zip(near) {
                *o = s.get();
            }
        }
        Upsample::Box(..) => {
            for (x, s) in near[..width].iter().enumerate() {
                out[x * fh..x * fh + fh].fill(s.get());
            }
        }
        Upsample::H2V1 => {
            let s = |i: usize| near[i].get();
            out[0] = s(0);
            out[1] = (s(0) * 3 + s(1) + 2) >> 2;
            for i in 1..width - 1 {
                let v = s(i) * 3;
                out[2 * i] = (v + s(i - 1) + 1) >> 2;
                out[2 * i + 1] = (v + s(i + 1) + 2) >> 2;
            }
            let l = width - 1;
            out[2 * l] = (s(l) * 3 + s(l - 1) + 1) >> 2;
            out[2 * l + 1] = s(l);
        }
        Upsample::H1V2 => {
            let (far, bias) = if y.is_multiple_of(2) { (row(cy.saturating_sub(1)), 1) } else { (row((cy + 1).min(height - 1)), 2) };
            for x in 0..width {
                out[x] = (near[x].get() * 3 + far[x].get() + bias) >> 2;
            }
        }
        Upsample::H2V2 => {
            let far = if y.is_multiple_of(2) { row(cy.saturating_sub(1)) } else { row((cy + 1).min(height - 1)) };
            let sum = |i: usize| near[i].get() * 3 + far[i].get();
            let mut this = sum(0);
            let mut next = sum(1);
            out[0] = (this * 4 + 8) >> 4;
            out[1] = (this * 3 + next + 7) >> 4;
            let mut last = this;
            for i in 1..width - 1 {
                this = next;
                next = sum(i + 1);
                out[2 * i] = (this * 3 + last + 8) >> 4;
                out[2 * i + 1] = (this * 3 + next + 7) >> 4;
                last = this;
            }
            let this = next;
            let l = width - 1;
            out[2 * l] = (this * 3 + last + 8) >> 4;
            out[2 * l + 1] = (this * 4 + 7) >> 4;
        }
    }
}

/// Fixed-point tables of the Y'CbCr to RGB equations for one sample depth.
pub struct YccTables {
    cr_r: Vec<i32>,
    cb_b: Vec<i32>,
    cr_g: Vec<i32>,
    cb_g: Vec<i32>,
    max: i32,
}

const SCALE: u32 = 16;
const HALF: i64 = 1 << (SCALE - 1);

const fn fix(x: f64) -> i64 {
    (x * (1u32 << SCALE) as f64 + 0.5) as i64
}

impl YccTables {
    pub fn new(bits: u32) -> YccTables {
        let m = 1i64 << bits;
        let c = m / 2;
        let xs = || (0..m).map(move |i| i - c);
        YccTables {
            cr_r: xs().map(|x| ((fix(1.40200) * x + HALF) >> SCALE) as i32).collect(),
            cb_b: xs().map(|x| ((fix(1.77200) * x + HALF) >> SCALE) as i32).collect(),
            cr_g: xs().map(|x| (-fix(0.71414) * x) as i32).collect(),
            cb_g: xs().map(|x| (-fix(0.34414) * x + HALF) as i32).collect(),
            max: (m - 1) as i32,
        }
    }

    /// R, G, B of one Y'CbCr sample triple.
    #[inline(always)]
    pub fn rgb(&self, y: i32, cb: i32, cr: i32) -> [i32; 3] {
        let (cb, cr) = (cb as usize, cr as usize);
        let clamp = |v: i32| v.clamp(0, self.max);
        [clamp(y + self.cr_r[cr]), clamp(y + ((self.cb_g[cb] + self.cr_g[cr]) >> SCALE)), clamp(y + self.cb_b[cb])]
    }
}

/// How the components become output samples.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Convert {
    Gray,
    YccToRgb,
    Rgb,
    Cmyk,
    YcckToCmyk,
}

/// One output row (`width` pixels) from the components' upsampled rows.
pub fn convert_row<S: Sample>(c: Convert, t: &YccTables, comps: &[Vec<i32>], width: usize, out: &mut [S]) {
    let put = |v: i32| S::from_u16(v as u16);
    match c {
        Convert::Gray => {
            for (o, &y) in out[..width].iter_mut().zip(&comps[0]) {
                *o = put(y);
            }
        }
        Convert::YccToRgb => {
            for x in 0..width {
                let [r, g, b] = t.rgb(comps[0][x], comps[1][x], comps[2][x]);
                out[3 * x] = put(r);
                out[3 * x + 1] = put(g);
                out[3 * x + 2] = put(b);
            }
        }
        Convert::Rgb => {
            for x in 0..width {
                for k in 0..3 {
                    out[3 * x + k] = put(comps[k][x]);
                }
            }
        }
        Convert::Cmyk => {
            for x in 0..width {
                for k in 0..4 {
                    out[4 * x + k] = put(comps[k][x]);
                }
            }
        }
        Convert::YcckToCmyk => {
            for x in 0..width {
                let [r, g, b] = t.rgb(comps[0][x], comps[1][x], comps[2][x]);
                out[4 * x] = put(t.max - r);
                out[4 * x + 1] = put(t.max - g);
                out[4 * x + 2] = put(t.max - b);
                out[4 * x + 3] = put(comps[3][x]);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upsampling_and_colour() {
        let rows: Vec<Vec<u8>> = vec![vec![0, 100, 200], vec![40, 40, 40]];
        let get = |i: usize| rows[i].as_slice();
        let mut out = vec![0i32; 6];
        upsample_row(Upsample::H2V1, 0, 3, 2, get, &mut out);
        assert_eq!(out, [0, 25, 75, 125, 175, 200]);
        upsample_row(Upsample::H1V2, 1, 3, 2, get, &mut out);
        assert_eq!(&out[..3], &[10, 85, 160]);
        upsample_row(Upsample::H1V2, 3, 3, 2, get, &mut out);
        assert_eq!(&out[..3], &[40, 40, 40]);
        upsample_row(Upsample::H2V2, 0, 3, 2, get, &mut out);
        assert_eq!(out, [0, 25, 75, 125, 175, 200]);
        upsample_row(Upsample::Box(3, 1), 0, 2, 2, get, &mut out);
        assert_eq!(out, [0, 0, 0, 100, 100, 100]);
        assert_eq!(Upsample::choose(1, 1, 2, 2, 2), Some(Upsample::Box(2, 2)));
        assert_eq!(Upsample::choose(2, 1, 3, 1, 9), None);
        let t = YccTables::new(8);
        assert_eq!(t.rgb(128, 128, 128), [128, 128, 128]);
        assert_eq!(t.rgb(76, 85, 255), [254, 0, 0]);
        assert_eq!(t.rgb(255, 0, 0), [76, 255, 28]);
    }
}
