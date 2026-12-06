//! Resizing: separable resampling, across each row and then down each column.
//!
//! Each output sample is a weighted sum of the source samples under a filter kernel centred on
//! the output pixel's centre mapped into the source; when shrinking, the kernel is widened by the
//! scale so every source pixel counts (area-correct). Taps that fall outside the picture are left
//! out and the rest renormalised. Filters: nearest, bilinear (triangle), bicubic (Catmull-Rom, or
//! Mitchell-Netravali B = C = 1/3), Lanczos with 3 lobes, and area (each output pixel the exact
//! average of the source area it covers, partial pixels weighted by how much of them it covers).
//!
//! Work is in 32-bit float. Pictures with alpha are resampled premultiplied (so transparent
//! pixels lend no colour); `linear_light` resamples light rather than the encoded sRGB values.
//! A [`Resizer`] takes source rows in bands and gives output rows as soon as they are complete,
//! holding only the rows under the kernel, so a large picture is never held whole.

use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef, Sample, alpha_index};
use dovo_base::threads::threads_for;

use crate::formats::{Band, Flow};
use crate::raster::{OpError, Packed, new_like, packed};

use crate::color::transfer;

/// A resampling filter.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Filter {
    Nearest,
    Bilinear,
    /// Keys cubic with a = -0.5: sharp, interpolating.
    CatmullRom,
    /// Mitchell-Netravali cubic, B = C = 1/3: softer, little ringing.
    Mitchell,
    Lanczos3,
    /// The exact average of the covered source area (box with partial pixels).
    Area,
}

impl Filter {
    /// Half-width of the kernel at scale 1, in source pixels.
    fn support(self) -> f64 {
        match self {
            Filter::Nearest | Filter::Area => 0.5,
            Filter::Bilinear => 1.0,
            Filter::CatmullRom | Filter::Mitchell => 2.0,
            Filter::Lanczos3 => 3.0,
        }
    }

    fn kernel(self, x: f64) -> f64 {
        let x = x.abs();
        let cubic = |b: f64, c: f64| {
            if x < 1.0 {
                ((12.0 - 9.0 * b - 6.0 * c) * x * x * x + (-18.0 + 12.0 * b + 6.0 * c) * x * x + (6.0 - 2.0 * b)) / 6.0
            } else if x < 2.0 {
                ((-b - 6.0 * c) * x * x * x + (6.0 * b + 30.0 * c) * x * x + (-12.0 * b - 48.0 * c) * x + (8.0 * b + 24.0 * c)) / 6.0
            } else {
                0.0
            }
        };
        let sinc = |x: f64| if x == 0.0 { 1.0 } else { (std::f64::consts::PI * x).sin() / (std::f64::consts::PI * x) };
        match self {
            Filter::Nearest | Filter::Area => (x < 0.5) as u8 as f64,
            Filter::Bilinear => (1.0 - x).max(0.0),
            Filter::CatmullRom => cubic(0.0, 0.5),
            Filter::Mitchell => cubic(1.0 / 3.0, 1.0 / 3.0),
            Filter::Lanczos3 => {
                if x < 3.0 {
                    sinc(x) * sinc(x / 3.0)
                } else {
                    0.0
                }
            }
        }
    }
}

/// How to resize.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Options {
    pub filter: Filter,
    /// Resample light, not encoded values (the samples taken as sRGB-encoded; CMYK never).
    pub linear_light: bool,
}

impl Default for Options {
    fn default() -> Options {
        Options { filter: Filter::Lanczos3, linear_light: false }
    }
}

/// The weights of one direction: output sample i is the sum over k < taps of
/// `weights[i * taps + k]` times source sample `starts[i] + k`.
#[derive(Clone, Debug)]
pub(crate) struct Weights {
    pub starts: Vec<usize>,
    pub taps: usize,
    pub weights: Vec<f32>,
}

impl Weights {
    #[cfg(test)]
    pub fn new(src: usize, dst: usize, filter: Filter) -> Weights {
        Weights::window(src, 0.0, src as f64, dst, filter)
    }

    /// The weights that resample the span `from .. to` of `src` samples (within `0 ..= src`,
    /// `from < to`) to `dst`.
    pub fn window(src: usize, from: f64, to: f64, dst: usize, filter: Filter) -> Weights {
        let scale = (to - from) / dst as f64;
        if filter == Filter::Nearest {
            let starts = (0..dst).map(|i| ((from + (i as f64 + 0.5) * scale) as usize).min(src - 1)).collect();
            return Weights { starts, taps: 1, weights: vec![1.0; dst] };
        }
        let mut rows: Vec<(usize, Vec<f64>)> = Vec::with_capacity(dst);
        for i in 0..dst {
            let center = from + (i as f64 + 0.5) * scale;
            let (lo, w) = if filter == Filter::Area {
                // Exact overlap of [j, j + 1] with the output pixel's footprint.
                let (a, b) = (from + i as f64 * scale, from + (i + 1) as f64 * scale);
                let lo = (a.floor() as usize).min(src - 1);
                let hi = (b.ceil() as usize).clamp(lo + 1, src);
                (lo, (lo..hi).map(|j| (b.min(j as f64 + 1.0) - a.max(j as f64)).max(0.0)).collect::<Vec<_>>())
            } else {
                let fscale = scale.max(1.0);
                let support = filter.support() * fscale;
                let lo = ((center - support + 0.5).floor().max(0.0) as usize).min(src - 1);
                let hi = ((center + support + 0.5).floor() as usize).clamp(lo + 1, src);
                (lo, (lo..hi).map(|j| filter.kernel((j as f64 + 0.5 - center) / fscale)).collect())
            };
            let sum: f64 = w.iter().sum();
            let w = if sum != 0.0 { w.iter().map(|v| v / sum).collect() } else { w };
            rows.push((lo, w));
        }
        // Trim zero weights at both ends, then pad every row to the same tap count.
        for (lo, w) in &mut rows {
            while w.len() > 1 && w[w.len() - 1] == 0.0 {
                w.pop();
            }
            let lead = w.iter().take_while(|&&v| v == 0.0).count().min(w.len() - 1);
            w.drain(..lead);
            *lo += lead;
        }
        let taps = rows.iter().map(|(_, w)| w.len()).max().unwrap_or(1).min(src);
        let mut starts = Vec::with_capacity(dst);
        let mut weights = vec![0f32; dst * taps];
        for (i, (lo, w)) in rows.into_iter().enumerate() {
            let start = lo.min(src - taps);
            starts.push(start);
            for (k, v) in w.into_iter().enumerate() {
                weights[i * taps + lo - start + k] = v as f32;
            }
        }
        Weights { starts, taps, weights }
    }
}

/// Source rows in, output rows out: see the module comment.
pub struct Resizer {
    src_w: usize,
    src_h: usize,
    dst_w: usize,
    dst_h: usize,
    format: Format,
    ch: usize,
    alpha: Option<usize>,
    linear: bool,
    max: f32,
    /// Across: starts counted from column `cols.0`; only columns `cols` are read.
    h: Weights,
    cols: (usize, usize),
    v: Weights,
    /// For each output row, the first source row it or a later one reads (starts aren't in
    /// order where zero weights were trimmed).
    keep: Vec<usize>,
    /// Source rows any output row reads.
    rows: (usize, usize),
    /// Horizontally resampled rows `mid_y0 ..`, `dst_w * ch` floats each.
    mid: Vec<f32>,
    mid_y0: usize,
    next_in: usize,
    next_out: usize,
    out: Picture,
}

/// Output rows a Resizer hands out at a time, at most.
const OUT_BAND: usize = 64;
/// Source rows resampled across at a time, at most (a larger band pushed is split).
const IN_BAND: usize = 64;

impl Resizer {
    pub fn new(src_w: usize, src_h: usize, format: Format, dst_w: usize, dst_h: usize, options: Options, limits: &Limits) -> Result<Resizer, OpError> {
        Resizer::window(src_w, src_h, format, [0.0, 0.0, src_w as f64, src_h as f64], dst_w, dst_h, options, limits)
    }

    /// Resizes the part `[x0, y0, x1, y1]` of the source (fractions of pixels allowed, within
    /// the picture) to `dst_w` × `dst_h`: cropping and resizing in one step. Filter taps beyond
    /// the window read the pixels there.
    #[allow(clippy::too_many_arguments)]
    pub fn window(
        src_w: usize,
        src_h: usize,
        format: Format,
        window: [f64; 4],
        dst_w: usize,
        dst_h: usize,
        options: Options,
        limits: &Limits,
    ) -> Result<Resizer, OpError> {
        if format.layout.is_yuv() {
            return Err(OpError::Layout("Y'CbCr pictures (convert to RGB first)"));
        }
        if src_w == 0 || src_h == 0 {
            return Err(OpError::Invalid("an empty picture"));
        }
        let [x0, y0, x1, y1] = window;
        let inside = |a: f64, b: f64, len: usize| a.is_finite() && b.is_finite() && 0.0 <= a && a < b && b <= len as f64;
        if !inside(x0, x1, src_w) || !inside(y0, y1, src_h) {
            return Err(OpError::Invalid("a window outside the picture"));
        }
        limits.check(dst_w, dst_h, format)?;
        let ch = format.layout.channels();
        let linear = options.linear_light && format.layout != Layout::Cmyk;
        let out = new_like(dst_w, OUT_BAND.min(dst_h), format, limits)?;
        let mut h = Weights::window(src_w, x0, x1, dst_w, options.filter);
        let v = Weights::window(src_h, y0, y1, dst_h, options.filter);
        let span = |w: &Weights| (w.starts[0], w.starts.iter().max().map_or(0, |&s| s + w.taps));
        let cols = span(&h);
        h.starts.iter_mut().for_each(|s| *s -= cols.0);
        let rows = span(&v);
        let mut keep = v.starts.clone();
        for j in (1..keep.len()).rev() {
            keep[j - 1] = keep[j - 1].min(keep[j]);
        }
        Ok(Resizer {
            src_w,
            src_h,
            dst_w,
            dst_h,
            format,
            ch,
            alpha: alpha_index(format.layout),
            linear,
            max: format.max_value() as f32,
            h,
            cols,
            v,
            keep,
            rows,
            mid: Vec::new(),
            mid_y0: rows.0,
            next_in: 0,
            next_out: 0,
            out,
        })
    }

    /// Output rows given so far.
    pub fn rows_out(&self) -> usize {
        self.next_out
    }

    /// Takes the next source rows (`band` must be the rows right after those already pushed) and
    /// hands every output row they complete to `emit`, in bands, top to bottom.
    pub fn push(&mut self, band: &PictureRef<'_>, emit: &mut dyn FnMut(Band<'_>) -> Flow) -> Result<Flow, OpError> {
        if band.width != self.src_w || band.format != self.format || self.next_in + band.height > self.src_h {
            return Err(OpError::Invalid("rows that don't continue the picture"));
        }
        let plane = packed(band)?;
        // Only the rows some output row reads are resampled.
        let first = self.rows.0.saturating_sub(self.next_in).min(band.height);
        let last = self.rows.1.saturating_sub(self.next_in).min(band.height);
        self.next_in += first;
        let mut y = first;
        while y < last {
            let n = IN_BAND.min(last - y);
            match plane {
                Packed::U8(p) => self.across(|r| p.row(y + r), n),
                Packed::U16(p) => self.across(|r| p.row(y + r), n),
            }
            y += n;
            if self.down(emit) == Flow::Stop {
                return Ok(Flow::Stop);
            }
        }
        self.next_in += band.height - last.max(first);
        Ok(Flow::Continue)
    }

    /// Resamples `n` source rows across into `mid`.
    fn across<'a, T: Sample>(&mut self, row: impl Fn(usize) -> &'a [T] + Sync, n: usize) {
        let row_len = self.dst_w * self.ch;
        let at = self.mid.len();
        self.mid.resize(at + n * row_len, 0.0);
        let mid = &mut self.mid[at..];
        let (h, ch, alpha, linear, max, (c0, c1)) = (&self.h, self.ch, self.alpha, self.linear, self.max, self.cols);
        let threads = threads_for((c1 - c0) * n, n);
        let per = n.div_ceil(threads);
        let work = |r0: usize, out: &mut [f32]| {
            let mut buf = vec![0f32; (c1 - c0) * ch];
            for (i, out) in out.chunks_exact_mut(row_len).enumerate() {
                to_float(&row(r0 + i)[c0 * ch..c1 * ch], &mut buf, ch, alpha, linear, max);
                match ch {
                    1 => across_row::<1>(&buf, h, out),
                    2 => across_row::<2>(&buf, h, out),
                    3 => across_row::<3>(&buf, h, out),
                    _ => across_row::<4>(&buf, h, out),
                }
            }
        };
        if threads <= 1 {
            work(0, mid);
        } else {
            std::thread::scope(|s| {
                for (t, chunk) in mid.chunks_mut(per * row_len).enumerate() {
                    let work = &work;
                    s.spawn(move || work(t * per, chunk));
                }
            });
        }
        self.next_in += n;
    }

    /// Hands out every output row the rows in `mid` complete, and drops rows no later output
    /// row needs.
    fn down(&mut self, emit: &mut dyn FnMut(Band<'_>) -> Flow) -> Flow {
        let taps = self.v.taps;
        let row_len = self.dst_w * self.ch;
        loop {
            let ready = (self.next_out..self.dst_h).take_while(|&j| self.v.starts[j] + taps <= self.next_in).count().min(OUT_BAND);
            if ready == 0 {
                break;
            }
            let (y0, mid, mid_y0, v, ch, alpha, linear, max) = (self.next_out, &self.mid, self.mid_y0, &self.v, self.ch, self.alpha, self.linear, self.max);
            let out_rows = |j: usize, out: &mut dyn FnMut(&[f32])| {
                let start = v.starts[j] - mid_y0;
                let w = &v.weights[j * taps..(j + 1) * taps];
                let mut acc = vec![0f32; row_len];
                for (k, &wk) in w.iter().enumerate() {
                    let src = &mid[(start + k) * row_len..(start + k + 1) * row_len];
                    for (a, &s) in acc.iter_mut().zip(src) {
                        *a += wk * s;
                    }
                }
                out(&acc);
            };
            let pixels = self.dst_w * ready;
            let stride = self.out.planes[0].stride;
            match &mut self.out.planes[0].data {
                dovo_base::pixels::PlaneData::U8(d) => {
                    fill_rows(d, stride, ready, pixels, |r, dst| out_rows(y0 + r, &mut |acc| from_float(acc, dst, ch, alpha, linear, max)))
                }
                dovo_base::pixels::PlaneData::U16(d) => {
                    fill_rows(d, stride, ready, pixels, |r, dst| out_rows(y0 + r, &mut |acc| from_float(acc, dst, ch, alpha, linear, max)))
                }
            }
            self.next_out += ready;
            let band = self.out.tile(0, 0, self.dst_w, ready).expect("rows of the band");
            if emit(Band { y: y0, picture: band }) == Flow::Stop {
                return Flow::Stop;
            }
        }
        // Rows below the first one any later output row needs are done with.
        let keep_from = if self.next_out < self.dst_h { self.keep[self.next_out] } else { self.next_in };
        if keep_from > self.mid_y0 {
            let drop = (keep_from - self.mid_y0).min(self.mid.len() / row_len);
            self.mid.drain(..drop * row_len);
            self.mid_y0 += drop;
        }
        Flow::Continue
    }
}

fn fill_rows<T: Sample>(data: &mut [T], stride: usize, rows: usize, pixels: usize, f: impl Fn(usize, &mut [T]) + Sync) {
    dovo_base::threads::rows_mut(&mut data[..stride * rows], stride, rows, pixels, f);
}

/// One source row to floats in 0..1 (light, when `linear`), colour premultiplied when the
/// picture has alpha.
fn to_float<T: Sample>(row: &[T], out: &mut [f32], ch: usize, alpha: Option<usize>, linear: bool, max: f32) {
    let scale = 1.0 / max;
    if linear {
        let table = transfer::decode_table(max as u32);
        for (o, &s) in out.iter_mut().zip(row) {
            *o = table[s.to_u32() as usize];
        }
        if let Some(a) = alpha {
            for (o, s) in out.chunks_exact_mut(ch).zip(row.chunks_exact(ch)) {
                o[a] = s[a].to_f32() * scale;
            }
        }
    } else {
        for (o, &s) in out.iter_mut().zip(row) {
            *o = s.to_f32() * scale;
        }
    }
    if let Some(a) = alpha {
        for px in out.chunks_exact_mut(ch) {
            let al = px[a];
            for (c, v) in px.iter_mut().enumerate() {
                if c != a {
                    *v *= al;
                }
            }
        }
    }
}

fn from_float<T: Sample>(acc: &[f32], out: &mut [T], ch: usize, alpha: Option<usize>, linear: bool, max: f32) {
    let encode = |v: f32| if linear { transfer::encode(v, max) } else { v * max };
    match alpha {
        None => {
            for (o, &v) in out.iter_mut().zip(acc) {
                *o = T::from_f32(encode(v), max);
            }
        }
        Some(a) => {
            for (o, px) in out.chunks_exact_mut(ch).zip(acc.chunks_exact(ch)) {
                let al = px[a].clamp(0.0, 1.0);
                let inv = if al > 0.0 { 1.0 / al } else { 0.0 };
                for (c, (o, &v)) in o.iter_mut().zip(px).enumerate() {
                    *o = if c == a { T::from_f32(al * max, max) } else { T::from_f32(encode((v * inv).clamp(0.0, 1.0)), max) };
                }
            }
        }
    }
}

fn across_row<const C: usize>(src: &[f32], h: &Weights, out: &mut [f32]) {
    let taps = h.taps;
    for ((o, &start), w) in out.as_chunks_mut::<C>().0.iter_mut().zip(&h.starts).zip(h.weights.chunks_exact(taps)) {
        let s = &src[start * C..(start + taps) * C];
        let mut acc = [0f32; C];
        for (px, &wk) in s.as_chunks::<C>().0.iter().zip(w) {
            for c in 0..C {
                acc[c] += wk * px[c];
            }
        }
        o.copy_from_slice(&acc);
    }
}

/// Resizes a whole picture to `width` × `height`.
pub fn resize(src: &PictureRef<'_>, width: usize, height: usize, options: Options, limits: &Limits) -> Result<Picture, OpError> {
    let mut out = new_like(width, height, src.format, limits)?;
    let mut r = Resizer::new(src.width, src.height, src.format, width, height, options, limits)?;
    let ch = src.format.layout.channels();
    let mut copy = |b: Band<'_>| {
        match (packed(&b.picture), &mut out.planes[0].data) {
            (Ok(Packed::U8(p)), dovo_base::pixels::PlaneData::U8(d)) => {
                for (i, row) in p.rows().enumerate() {
                    d[(b.y + i) * width * ch..(b.y + i + 1) * width * ch].copy_from_slice(row);
                }
            }
            (Ok(Packed::U16(p)), dovo_base::pixels::PlaneData::U16(d)) => {
                for (i, row) in p.rows().enumerate() {
                    d[(b.y + i) * width * ch..(b.y + i + 1) * width * ch].copy_from_slice(row);
                }
            }
            _ => {}
        }
        Flow::Continue
    };
    r.push(src, &mut copy)?;
    Ok(out)
}

/// The size that fits `width` × `height` into `max_w` × `max_h` keeping its shape (never
/// larger than either bound, at least 1 × 1).
pub fn fit(width: usize, height: usize, max_w: usize, max_h: usize) -> (usize, usize) {
    let s = (max_w as f64 / width as f64).min(max_h as f64 / height as f64);
    (((width as f64 * s).round() as usize).clamp(1, max_w.max(1)), ((height as f64 * s).round() as usize).clamp(1, max_h.max(1)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn gray(w: usize, h: usize, f: impl Fn(usize, usize) -> u8) -> Picture {
        Picture::from_u8(w, h, Format::new(Layout::Gray, 8), (0..w * h).map(|i| f(i % w, i / w)).collect()).unwrap()
    }

    #[test]
    fn weights_sum_to_one_and_stay_inside() {
        for filter in [Filter::Nearest, Filter::Bilinear, Filter::CatmullRom, Filter::Mitchell, Filter::Lanczos3, Filter::Area] {
            for (src, dst) in [(100, 7), (7, 100), (13, 13), (1, 5), (5, 1), (1000, 333)] {
                let w = Weights::new(src, dst, filter);
                for i in 0..dst {
                    assert!(w.starts[i] + w.taps <= src);
                    let s: f32 = w.weights[i * w.taps..(i + 1) * w.taps].iter().sum();
                    assert!((s - 1.0).abs() < 1e-5, "{filter:?} {src}->{dst} row {i}: {s}");
                }
            }
        }
    }

    #[test]
    fn flat_stays_flat_and_area_averages_exactly() {
        let flat = gray(37, 23, |_, _| 77);
        for filter in [Filter::Nearest, Filter::Bilinear, Filter::CatmullRom, Filter::Mitchell, Filter::Lanczos3, Filter::Area] {
            for (w, h) in [(5, 3), (100, 61), (37, 23)] {
                let o = resize(&flat.view(), w, h, Options { filter, linear_light: true }, &Limits::DEFAULT).unwrap();
                assert!(o.plane_u8(0).unwrap().rows().flatten().all(|&v| v == 77), "{filter:?} {w}x{h}");
            }
        }
        // 2x2 blocks average to one pixel.
        let p = gray(4, 2, |x, y| [[0, 100, 10, 30], [200, 40, 50, 70]][y][x]);
        let o = resize(&p.view(), 2, 1, Options { filter: Filter::Area, linear_light: false }, &Limits::DEFAULT).unwrap();
        assert_eq!(o.plane_u8(0).unwrap().row(0), &[85, 40]);
    }

    #[test]
    fn transparent_pixels_lend_no_colour() {
        let px: Vec<u8> = (0..4).flat_map(|i| if i % 2 == 0 { [255, 0, 0, 255] } else { [0, 255, 0, 0] }).collect();
        let p = Picture::from_u8(4, 1, Format::new(Layout::Rgba, 8), px).unwrap();
        let o = resize(&p.view(), 2, 1, Options { filter: Filter::Area, linear_light: false }, &Limits::DEFAULT).unwrap();
        assert_eq!(o.plane_u8(0).unwrap().row(0), &[255, 0, 0, 128, 255, 0, 0, 128]);
    }

    #[test]
    fn bands_in_give_the_same_rows_as_whole() {
        let p = gray(50, 97, |x, y| ((x * 7 + y * 13) % 256) as u8);
        let whole = resize(&p.view(), 31, 40, Options::default(), &Limits::DEFAULT).unwrap();
        let mut r = Resizer::new(50, 97, p.format, 31, 40, Options::default(), &Limits::DEFAULT).unwrap();
        let mut rows = Vec::new();
        for y in (0..97).step_by(10) {
            let band = p.tile(0, y, 50, 10.min(97 - y)).unwrap();
            r.push(&band, &mut |b| {
                rows.extend(b.picture.plane_u8(0).unwrap().rows().flatten().copied());
                Flow::Continue
            })
            .unwrap();
        }
        assert_eq!(rows, whole.plane_u8(0).unwrap().rows().flatten().copied().collect::<Vec<_>>());
    }

    #[test]
    fn bands_in_give_the_same_rows_where_starts_go_back() {
        // Upscaling sizes whose trimmed weights start a row later than the next one's: the rows
        // that next one reads must still be there when rows come one at a time.
        let mut seen = 0;
        for filter in [Filter::Bilinear, Filter::CatmullRom, Filter::Mitchell, Filter::Lanczos3] {
            for (src, dst) in (2..24).flat_map(|s| (1..48).map(move |d| (s, d))) {
                let v = Weights::new(src, dst, filter);
                if v.starts.windows(2).all(|w| w[0] <= w[1]) {
                    continue;
                }
                seen += 1;
                let p = gray(3, src, |x, y| ((x * 31 + y * 57) % 256) as u8);
                let options = Options { filter, linear_light: false };
                let whole = resize(&p.view(), 2, dst, options, &Limits::DEFAULT).unwrap();
                let mut r = Resizer::new(3, src, p.format, 2, dst, options, &Limits::DEFAULT).unwrap();
                let mut rows = Vec::new();
                for y in 0..src {
                    r.push(&p.tile(0, y, 3, 1).unwrap(), &mut |b| {
                        rows.extend(b.picture.plane_u8(0).unwrap().rows().flatten().copied());
                        Flow::Continue
                    })
                    .unwrap();
                }
                assert_eq!(rows, whole.plane_u8(0).unwrap().rows().flatten().copied().collect::<Vec<_>>(), "{filter:?} {src} to {dst}");
            }
        }
        assert!(seen > 0, "no sizes with starts out of order");
    }

    #[test]
    fn windows_crop_and_resize_in_one_step() {
        let p = gray(60, 41, |x, y| ((x * 7 + y * 13 + x * y) % 256) as u8);
        let run = |window: [f64; 4], w: usize, h: usize, filter: Filter, band: usize| {
            let mut r = Resizer::window(60, 41, p.format, window, w, h, Options { filter, linear_light: false }, &Limits::DEFAULT).unwrap();
            let mut rows = Vec::new();
            for y in (0..41).step_by(band) {
                r.push(&p.tile(0, y, 60, band.min(41 - y)).unwrap(), &mut |b| {
                    rows.extend(b.picture.plane_u8(0).unwrap().rows().flatten().copied());
                    Flow::Continue
                })
                .unwrap();
            }
            assert_eq!(r.rows_out(), h);
            rows
        };
        // An area window on whole pixels is the crop resized.
        let crop = crate::geometry::crop(&p.view(), 11, 5, 30, 24).unwrap();
        let want = resize(&crop.view(), 13, 9, Options { filter: Filter::Area, linear_light: false }, &Limits::DEFAULT).unwrap();
        for band in [1, 7, 41] {
            assert_eq!(run([11.0, 5.0, 41.0, 29.0], 13, 9, Filter::Area, band), want.plane_u8(0).unwrap().rows().flatten().copied().collect::<Vec<_>>());
        }
        // At the same size, any filter gives the crop itself.
        for filter in [Filter::Nearest, Filter::Bilinear, Filter::CatmullRom, Filter::Lanczos3] {
            assert_eq!(run([11.0, 5.0, 41.0, 29.0], 30, 24, filter, 5), crop.plane_u8(0).unwrap().rows().flatten().copied().collect::<Vec<_>>(), "{filter:?}");
        }
        // A fractional window: half a pixel in from a whole-pixel one shifts the samples.
        let a = run([0.5, 0.0, 60.0, 41.0], 59, 41, Filter::Bilinear, 3);
        assert_eq!(a.len(), 59 * 41);
        assert!(Resizer::window(60, 41, p.format, [0.0, 0.0, 61.0, 41.0], 5, 5, Options::default(), &Limits::DEFAULT).is_err());
    }
}
