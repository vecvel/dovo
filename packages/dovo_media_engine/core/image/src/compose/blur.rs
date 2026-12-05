//! Blurred masks and drop shadows. The blur is the W3C Filter Effects' Gaussian blur: from a
//! standard deviation of 2 up, three box blurs of `d = ⌊σ·3·√(2π)/4 + 0.5⌋` (for even `d`, two
//! boxes of `d` offset half a pixel either way and one of `d + 1`), within 3 % of a true
//! Gaussian; below 2, the Gaussian itself (3σ either side).

use dovo_base::pixels::{Format, Layout, Limits, Picture};

use super::path::Mask;
use super::{Colour, Paint, fill_mask};
use crate::raster::OpError;

/// Windows `(left, right)` of the passes along one direction, or a Gaussian kernel.
enum Passes {
    Boxes(Vec<(usize, usize)>),
    Kernel(Vec<f32>),
}

fn passes(sigma: f32) -> Passes {
    if sigma >= 2.0 {
        let d = (sigma as f64 * 3.0 * (2.0 * std::f64::consts::PI).sqrt() / 4.0 + 0.5).floor() as usize;
        let h = d / 2;
        Passes::Boxes(if d % 2 == 1 { vec![(h, h); 3] } else { vec![(h, h - 1), (h - 1, h), (h, h)] })
    } else {
        let r = (3.0 * sigma).ceil() as usize;
        let k: Vec<f32> = (0..=2 * r).map(|i| (-((i as f32 - r as f32).powi(2)) / (2.0 * sigma * sigma)).exp()).collect();
        let sum: f32 = k.iter().sum();
        Passes::Kernel(k.into_iter().map(|v| v / sum).collect())
    }
}

impl Passes {
    /// How far the passes spread a pixel either way.
    fn reach(&self) -> usize {
        match self {
            Passes::Boxes(b) => b.iter().map(|w| w.0.max(w.1)).sum(),
            Passes::Kernel(k) => k.len() / 2,
        }
    }

    /// Blurs `line` in place (zero beyond its ends); `tmp` is as long.
    fn run(&self, line: &mut [f32], tmp: &mut [f32]) {
        let n = line.len();
        match self {
            Passes::Boxes(boxes) => {
                for &(l, r) in boxes {
                    let k = 1.0 / (l + r + 1) as f64;
                    let mut sum: f64 = line[..(r + 1).min(n)].iter().map(|&v| v as f64).sum();
                    for i in 0..n {
                        tmp[i] = (sum * k) as f32;
                        if i + r + 1 < n {
                            sum += line[i + r + 1] as f64;
                        }
                        if i >= l {
                            sum -= line[i - l] as f64;
                        }
                    }
                    line.copy_from_slice(tmp);
                }
            }
            Passes::Kernel(k) => {
                let r = k.len() / 2;
                for (i, t) in tmp.iter_mut().enumerate() {
                    let lo = i.saturating_sub(r);
                    let hi = (i + r + 1).min(n);
                    *t = line[lo..hi].iter().zip(&k[lo + r - i..]).map(|(a, b)| a * b).sum();
                }
                line.copy_from_slice(tmp);
            }
        }
    }
}

impl Mask {
    /// The mask blurred by a Gaussian of standard deviation `sigma` pixels (0 to 500), grown by
    /// the blur's reach on every side.
    pub fn blur(&self, sigma: f32, limits: &Limits) -> Result<Mask, OpError> {
        if !(0.0..=500.0).contains(&sigma) {
            return Err(OpError::Invalid("blur radius"));
        }
        if sigma == 0.0 || self.width == 0 || self.height == 0 {
            return Ok(self.clone());
        }
        let p = passes(sigma);
        let m = p.reach();
        let (w, h) = (self.width + 2 * m, self.height + 2 * m);
        limits.check(w, h, Format::new(Layout::Gray, 16))?;
        let mut buf = vec![0f32; w * h];
        for y in 0..self.height {
            let row = &mut buf[(y + m) * w + m..][..self.width];
            row.iter_mut().zip(&self.data[y * self.width..][..self.width]).for_each(|(o, &v)| *o = v as f32);
        }
        let mut tmp = vec![0f32; w.max(h)];
        for y in m..m + self.height {
            p.run(&mut buf[y * w..(y + 1) * w], &mut tmp[..w]);
        }
        let mut col = vec![0f32; h];
        for x in 0..w {
            col.iter_mut().enumerate().for_each(|(y, c)| *c = buf[y * w + x]);
            p.run(&mut col, &mut tmp[..h]);
            col.iter().enumerate().for_each(|(y, &c)| buf[y * w + x] = c);
        }
        let data = buf.iter().map(|&v| (v + 0.5).clamp(0.0, 255.0) as u8).collect();
        Ok(Mask { x: self.x - m as isize, y: self.y - m as isize, width: w, height: h, data })
    }
}

/// Paints the shadow of `shape`: blurred by `sigma`, moved by `(dx, dy)`, in `colour`. Draw the
/// shape itself afterwards.
pub fn drop_shadow(dst: &mut Picture, shape: &Mask, dx: isize, dy: isize, sigma: f32, colour: Colour, limits: &Limits) -> Result<(), OpError> {
    let shadow = shape.blur(sigma, limits)?.offset(dx, dy);
    fill_mask(dst, &shadow, colour, Paint::default())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The normal distribution function (erf by Abramowitz and Stegun 7.1.26, within 1.5e-7).
    fn phi(x: f64) -> f64 {
        let z = x.abs() / std::f64::consts::SQRT_2;
        let t = 1.0 / (1.0 + 0.3275911 * z);
        let erf = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * (-z * z).exp();
        if x >= 0.0 { 0.5 * (1.0 + erf) } else { 0.5 * (1.0 - erf) }
    }

    #[test]
    fn box_sizes_follow_the_specification() {
        // σ = 2: d = ⌊2·3·2.5066/4 + 0.5⌋ = 4 (even); σ = 3: d = 6; σ = 10: d = 19 (odd).
        let Passes::Boxes(b) = passes(2.0) else { panic!() };
        assert_eq!(b, vec![(2, 1), (1, 2), (2, 2)]);
        let Passes::Boxes(b) = passes(10.0) else { panic!() };
        assert_eq!(b, vec![(9, 9); 3]);
    }

    #[test]
    fn blur_keeps_the_total_and_spreads_like_a_gaussian() {
        for sigma in [0.8f32, 1.5, 2.0, 5.0, 12.0] {
            let mut data = vec![0u8; 9 * 9];
            data[40] = 255;
            let m = Mask::new(10, 20, 9, 9, data).unwrap();
            // A point is too small to keep in 8 bits once spread; blur a block instead.
            // Wide enough that the far edges don't reach the middle.
            let side = 40 + 8 * sigma as usize;
            let block = Mask::new(0, 0, side, side, vec![255; side * side]).unwrap();
            let b = block.blur(sigma, &Limits::DEFAULT).unwrap();
            let total: f64 = b.data.iter().map(|&v| v as f64).sum();
            assert!((total / (255.0 * (side * side) as f64) - 1.0).abs() < 0.01, "σ {sigma}: {total}");
            // The edge profile against the Gaussian's: pixel `k` outside the edge (centre at
            // -(k - 0.5)) is Φ(-(k - 0.5)/σ): within 3 % for the boxes, 2 % for the kernel
            // sampled at pixel centres.
            let row = (b.height / 2) * b.width;
            let edge = (0 - b.x) as usize;
            for k in 0..(3.0 * sigma) as usize {
                let got = b.data[row + edge - 1 - k] as f64 / 255.0;
                let want = phi(-(k as f64 + 0.5) / sigma as f64);
                assert!((got - want).abs() < if sigma < 2.0 { 0.02 } else { 0.03 }, "σ {sigma}, {k} out: {got} against {want}");
            }
            assert!(m.blur(sigma, &Limits::DEFAULT).unwrap().x < 10);
        }
    }

    #[test]
    fn shadows_paint_under_the_shape() {
        let mut p = Picture::from_u8(40, 40, Format::new(Layout::Rgb, 8), vec![255; 40 * 40 * 3]).unwrap();
        let shape = crate::compose::Path::rect(10.0, 10.0, 15.0, 15.0).fill(crate::compose::FillRule::NonZero, 40, 40, &Limits::DEFAULT).unwrap();
        drop_shadow(&mut p, &shape, 4, 4, 3.0, [0.0, 0.0, 0.0, 0.5], &Limits::DEFAULT).unwrap();
        let px = |x: usize, y: usize| p.plane_u8(0).unwrap().row(y)[x * 3];
        assert!(px(20, 20) < 140 && px(20, 20) > 120, "{}", px(20, 20));
        assert_eq!(px(2, 2), 255);
        assert!(px(30, 30) < 255);
    }
}
