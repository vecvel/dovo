//! Palettes: choosing up to 256 colours for a picture, and mapping each pixel to one of them,
//! with or without dithering.
//!
//! Colours are compared premultiplied (a transparent pixel has no colour), as 8-bit RGBA with
//! equal weights (squared error, which is what PSNR measures). Choosing: a histogram of the
//! picture's colours is split into boxes, each time cutting the box whose colours are furthest
//! from their mean along its widest channel at the point that leaves the least error on both
//! sides; the boxes' means are then refined by k-means (each colour to its nearest entry, each
//! entry to the mean of its colours) until the error stops falling.

use std::collections::HashMap;
use std::hash::{BuildHasherDefault, Hasher};

use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef};

use crate::raster::{OpError, rgba8};

/// How pixels between palette colours are mapped.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Dither {
    /// Each pixel to its nearest colour.
    None,
    /// An 8 × 8 ordered (Bayer) threshold pattern: stable from frame to frame and tile to tile.
    Ordered,
    /// Floyd–Steinberg error diffusion, serpentine.
    #[default]
    FloydSteinberg,
}

/// The 8 × 8 Bayer matrix: each entry's rank 0..63, built by interleaving the bits of
/// `x ^ y` and `y`, least significant bits first.
const ORDERED_8: [[u8; 8]; 8] = {
    let mut m = [[0u8; 8]; 8];
    let mut y = 0;
    while y < 8 {
        let mut x = 0;
        while x < 8 {
            let (a, b) = (x ^ y, y);
            let mut v = 0;
            let mut bit = 0;
            while bit < 3 {
                v |= ((a >> bit) & 1) << (5 - 2 * bit) | ((b >> bit) & 1) << (4 - 2 * bit);
                bit += 1;
            }
            m[y][x] = v as u8;
            x += 1;
        }
        y += 1;
    }
    m
};

/// A palette of straight-alpha RGBA colours.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Palette {
    pub colours: Vec<[u8; 4]>,
}

/// How to choose a palette.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Options {
    /// Most colours, 2 to 256.
    pub colours: usize,
    /// Refinement passes, at most (they stop early once the error stops falling).
    pub passes: usize,
}

impl Default for Options {
    fn default() -> Options {
        Options { colours: 256, passes: 10 }
    }
}

/// A colour in the space colours are compared in: premultiplied RGBA, 0..255.
type Point = [f32; 4];

fn point(c: [u8; 4]) -> Point {
    let a = c[3] as f32 / 255.0;
    [c[0] as f32 * a, c[1] as f32 * a, c[2] as f32 * a, c[3] as f32]
}

fn colour(p: Point) -> [u8; 4] {
    let a = p[3].clamp(0.0, 255.0);
    if a < 0.5 {
        return [0, 0, 0, 0];
    }
    let k = 255.0 / a;
    [(p[0] * k + 0.5).clamp(0.0, 255.0) as u8, (p[1] * k + 0.5).clamp(0.0, 255.0) as u8, (p[2] * k + 0.5).clamp(0.0, 255.0) as u8, (a + 0.5) as u8]
}

#[inline(always)]
fn dist(a: &Point, b: &Point) -> f32 {
    let d = [a[0] - b[0], a[1] - b[1], a[2] - b[2], a[3] - b[3]];
    d[0] * d[0] + d[1] * d[1] + d[2] * d[2] + d[3] * d[3]
}

/// A hash for packed colours: one multiply, high bits folded down (the table indexes by the low
/// bits).
#[derive(Default)]
struct ColourHash(u64);

impl Hasher for ColourHash {
    fn finish(&self) -> u64 {
        self.0 ^ (self.0 >> 29)
    }
    fn write(&mut self, bytes: &[u8]) {
        bytes.iter().for_each(|&b| self.write_u32(b as u32));
    }
    fn write_u32(&mut self, v: u32) {
        self.0 = (self.0 ^ v as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
    }
}

type ColourMap<V> = HashMap<u32, V, BuildHasherDefault<ColourHash>>;

/// Distinct colours of `pixels` and how often each occurs; above 2^18 colours the lowest bits
/// are dropped (and the colours averaged) until fewer are left (4 bits dropped leave at most
/// 2^16).
fn histogram(pixels: &[[u8; 4]]) -> Vec<(Point, f32)> {
    let mut shift = 0;
    loop {
        let mask = !((1u8 << shift) - 1);
        let mut h: ColourMap<(u64, [u64; 4])> = ColourMap::default();
        let mut over = false;
        for px in pixels {
            let px = if px[3] == 0 { [0; 4] } else { *px };
            let e = h.entry(u32::from_le_bytes(px.map(|v| v & mask))).or_insert((0, [0; 4]));
            e.0 += 1;
            e.1.iter_mut().zip(px).for_each(|(s, v)| *s += v as u64);
            if shift < 4 && h.len() > 1 << 18 {
                over = true;
                break;
            }
        }
        if !over {
            return h.into_values().map(|(n, s)| (point(s.map(|v| ((v + n / 2) / n) as u8)), n as f32)).collect();
        }
        shift += 1;
    }
}

struct Cell {
    lo: usize,
    hi: usize,
    error: f64,
}

fn stats(colours: &[(Point, f32)]) -> (Point, f64) {
    let (mut w, mut s, mut s2) = (0f64, [0f64; 4], 0f64);
    for (p, n) in colours {
        let n = *n as f64;
        w += n;
        for c in 0..4 {
            s[c] += p[c] as f64 * n;
            s2 += (p[c] as f64) * (p[c] as f64) * n;
        }
    }
    let mean = s.map(|v| (v / w.max(1e-9)) as f32);
    let error = s2 - s.iter().map(|v| v * v).sum::<f64>() / w.max(1e-9);
    (mean, error.max(0.0))
}

/// Splits `colours[lo..hi]` (sorted in place) at the point along the widest channel that leaves
/// the least squared error on both sides.
fn split(colours: &mut [(Point, f32)]) -> usize {
    let (mean, _) = stats(colours);
    let spread: [f64; 4] = std::array::from_fn(|c| colours.iter().map(|(p, n)| (p[c] - mean[c]) as f64 * (p[c] - mean[c]) as f64 * *n as f64).sum());
    let axis = (0..4).max_by(|&a, &b| spread[a].total_cmp(&spread[b])).unwrap_or(0);
    colours.sort_unstable_by(|a, b| a.0[axis].total_cmp(&b.0[axis]));
    // Error of a side = sum of n·|p|² - |sum n·p|² / sum n; prefix sums give every cut.
    let n = colours.len();
    let mut pre = Vec::with_capacity(n + 1);
    let (mut w, mut s, mut s2) = (0f64, [0f64; 4], 0f64);
    pre.push((w, s, s2));
    for (p, k) in colours.iter() {
        let k = *k as f64;
        w += k;
        for c in 0..4 {
            s[c] += p[c] as f64 * k;
            s2 += (p[c] as f64) * (p[c] as f64) * k;
        }
        pre.push((w, s, s2));
    }
    let (tw, ts, ts2) = pre[n];
    let err = |w: f64, s: [f64; 4], s2: f64| if w > 0.0 { s2 - s.iter().map(|v| v * v).sum::<f64>() / w } else { 0.0 };
    let mut best = (f64::INFINITY, n / 2);
    for i in 1..n {
        if colours[i].0[axis] == colours[i - 1].0[axis] {
            continue;
        }
        let (w, s, s2) = pre[i];
        let e = err(w, s, s2) + err(tw - w, std::array::from_fn(|c| ts[c] - s[c]), ts2 - s2);
        if e < best.0 {
            best = (e, i);
        }
    }
    best.1.clamp(1, n - 1)
}

/// Nearest-entry search over a palette: entries sorted along their widest direction, searched
/// outwards from the query's place until no closer entry can follow. A hint (the entry found for
/// a neighbouring pixel) bounds the search from the start, and ends it at once when the query
/// lies within half the distance from the hint to the hint's own nearest entry.
pub(crate) struct Nearest {
    points: Vec<Point>,
    index: Vec<u8>,
    keys: Vec<f32>,
    /// A quarter of the squared distance from each entry to its nearest other entry.
    alone: Vec<f32>,
    axis: Point,
}

impl Nearest {
    pub fn new(palette: &[[u8; 4]]) -> Nearest {
        let pts: Vec<Point> = palette.iter().map(|&c| point(c)).collect();
        // The direction of most spread (power iteration on the scatter matrix).
        let n = pts.len().max(1) as f32;
        let mean: Point = std::array::from_fn(|c| pts.iter().map(|p| p[c]).sum::<f32>() / n);
        let mut axis = [0.577, 0.577, 0.577, 0.1];
        for _ in 0..8 {
            let mut next = [0f32; 4];
            for p in &pts {
                let d: Point = std::array::from_fn(|c| p[c] - mean[c]);
                let k: f32 = (0..4).map(|c| d[c] * axis[c]).sum();
                for c in 0..4 {
                    next[c] += k * d[c];
                }
            }
            let len = next.iter().map(|v| v * v).sum::<f32>().sqrt();
            if len < 1e-6 {
                break;
            }
            axis = next.map(|v| v / len);
        }
        let mut order: Vec<usize> = (0..pts.len()).collect();
        let key = |p: &Point| (0..4).map(|c| p[c] * axis[c]).sum::<f32>();
        order.sort_by(|&a, &b| key(&pts[a]).total_cmp(&key(&pts[b])));
        let points: Vec<Point> = order.iter().map(|&i| pts[i]).collect();
        let alone = points
            .iter()
            .enumerate()
            .map(|(i, p)| points.iter().enumerate().filter(|&(j, _)| j != i).map(|(_, q)| dist(p, q)).fold(f32::INFINITY, f32::min) * 0.25)
            .collect();
        Nearest { keys: points.iter().map(key).collect(), points, index: order.iter().map(|&i| i as u8).collect(), alone, axis }
    }

    /// The entry nearest `p` (premultiplied) and its squared distance, starting from `hint` (a
    /// position this search gave, or `usize::MAX` for none), which is updated to the entry found.
    #[inline]
    pub fn find_from(&self, p: &Point, hint: &mut usize) -> (u8, f32) {
        let (mut best, mut bi) = (f32::INFINITY, 0usize);
        if let Some(q) = self.points.get(*hint) {
            best = dist(p, q);
            bi = *hint;
            if best <= self.alone[bi] {
                return (self.index[bi], best);
            }
        }
        let k: f32 = (0..4).map(|c| p[c] * self.axis[c]).sum();
        let start = self.keys.partition_point(|&v| v < k);
        let (mut lo, mut hi) = (start, start);
        loop {
            let mut moved = false;
            if hi < self.points.len() {
                let gap = self.keys[hi] - k;
                if gap * gap < best {
                    let d = dist(p, &self.points[hi]);
                    if d < best {
                        (best, bi) = (d, hi);
                    }
                    hi += 1;
                    moved = true;
                }
            }
            if lo > 0 {
                let gap = k - self.keys[lo - 1];
                if gap * gap < best {
                    let d = dist(p, &self.points[lo - 1]);
                    if d < best {
                        (best, bi) = (d, lo - 1);
                    }
                    lo -= 1;
                    moved = true;
                }
            }
            if !moved {
                *hint = bi;
                return (self.index[bi], best);
            }
        }
    }
}

/// Calls `f(range)` over `0..n` split across cores (one call when `n` is under `serial`), and
/// gives the results in order.
fn spread<T: Send>(n: usize, serial: usize, f: impl Fn(std::ops::Range<usize>) -> T + Sync) -> Vec<T> {
    let threads = if n < serial { 1 } else { dovo_base::threads::cores().clamp(1, 16) };
    if threads == 1 {
        return vec![f(0..n)];
    }
    let step = n.div_ceil(threads);
    std::thread::scope(|scope| {
        let handles: Vec<_> = (0..threads).map(|t| (t * step).min(n)..((t + 1) * step).min(n)).map(|r| scope.spawn(|| f(r))).collect();
        handles.into_iter().map(|h| h.join().unwrap_or_else(|e| std::panic::resume_unwind(e))).collect()
    })
}

/// Chooses a palette for `pixels` (straight RGBA).
pub fn palette(pixels: &[[u8; 4]], options: Options) -> Palette {
    let want = options.colours.clamp(2, 256);
    let mut colours = histogram(pixels);
    if colours.len() <= want {
        let mut c: Vec<[u8; 4]> = colours.iter().map(|(p, _)| colour(*p)).collect();
        c.sort_unstable();
        c.dedup();
        return Palette { colours: c };
    }
    let mut cells = vec![Cell { lo: 0, hi: colours.len(), error: stats(&colours).1 }];
    while cells.len() < want {
        let Some((i, _)) = cells.iter().enumerate().filter(|(_, c)| c.hi - c.lo > 1).max_by(|a, b| a.1.error.total_cmp(&b.1.error)) else { break };
        let Cell { lo, hi, .. } = cells.swap_remove(i);
        let cut = lo + split(&mut colours[lo..hi]);
        cells.push(Cell { lo, hi: cut, error: stats(&colours[lo..cut]).1 });
        cells.push(Cell { lo: cut, hi, error: stats(&colours[cut..hi]).1 });
    }
    let mut means: Vec<Point> = cells.iter().map(|c| stats(&colours[c.lo..c.hi]).0).collect();
    // k-means refinement.
    let mut last = f64::INFINITY;
    for _ in 0..options.passes {
        let pal: Vec<[u8; 4]> = means.iter().map(|&p| colour(p)).collect();
        let near = Nearest::new(&pal);
        let parts = spread(colours.len(), 1 << 14, |range| {
            let mut sums = vec![([0f64; 4], 0f64); means.len()];
            let mut total = 0f64;
            let mut hint = usize::MAX;
            for (p, n) in &colours[range] {
                let (i, d) = near.find_from(p, &mut hint);
                let n = *n as f64;
                total += d as f64 * n;
                let s = &mut sums[i as usize];
                s.0.iter_mut().zip(p).for_each(|(s, &v)| *s += v as f64 * n);
                s.1 += n;
            }
            (sums, total)
        });
        let mut sums = vec![([0f64; 4], 0f64); means.len()];
        let mut total = 0f64;
        for (part, t) in parts {
            total += t;
            for (s, q) in sums.iter_mut().zip(part) {
                (0..4).for_each(|c| s.0[c] += q.0[c]);
                s.1 += q.1;
            }
        }
        for (m, (s, n)) in means.iter_mut().zip(&sums) {
            if *n > 0.0 {
                *m = s.map(|v| (v / n) as f32);
            }
        }
        if total >= last * 0.999 {
            break;
        }
        last = total;
    }
    let mut c: Vec<[u8; 4]> = means.into_iter().map(colour).collect();
    c.sort_unstable();
    c.dedup();
    Palette { colours: c }
}

/// Each pixel's palette index, `width` a row.
pub fn remap(pixels: &[[u8; 4]], width: usize, palette: &Palette, dither: Dither) -> Vec<u8> {
    remap_where(pixels, width, palette, dither, None)
}

/// Each pixel's palette index, `width` a row, for the pixels `drawn` marks (when given); the
/// others get index 0 and pass no error on (what they show isn't drawn from the palette).
pub fn remap_where(pixels: &[[u8; 4]], width: usize, palette: &Palette, dither: Dither, drawn: Option<&[bool]>) -> Vec<u8> {
    let drawn = |i: usize| drawn.is_none_or(|d| d[i]);
    let near = Nearest::new(&palette.colours);
    let pts: Vec<Point> = palette.colours.iter().map(|&c| point(c)).collect();
    let mut out = vec![0u8; pixels.len()];
    if width == 0 {
        return out;
    }
    let height = pixels.len() / width;
    match dither {
        Dither::None | Dither::Ordered => {
            // Rows across cores; the nearest colours of recent pixels are kept in a small
            // direct-mapped table. Ordered: pixels without an exact colour are offset by the
            // 8 × 8 threshold pattern, as much as half the palette's typical gap.
            let amp = 255.0 / (palette.colours.len() as f32).cbrt() * 0.5;
            let rows = spread(height, 64, |range| {
                let mut out = vec![0u8; range.len() * width];
                // Empty slots hold a key no pixel has (transparent pixels are all keyed 0):
                // (key, nearest, whether it is exact).
                let mut cache = vec![(1u32, 0u8, false); 1 << 12];
                let mut hint = usize::MAX;
                for (y, row) in range.clone().zip(out.chunks_exact_mut(width)) {
                    for (x, (o, px)) in row.iter_mut().zip(&pixels[y * width..(y + 1) * width]).enumerate() {
                        if !drawn(y * width + x) {
                            continue;
                        }
                        let key = u32::from_le_bytes(if px[3] == 0 { [0; 4] } else { *px });
                        let slot = &mut cache[(key.wrapping_mul(0x9e37_79b9) >> 20) as usize];
                        if slot.0 != key {
                            let (i, d) = near.find_from(&point(*px), &mut hint);
                            *slot = (key, i, d == 0.0);
                        }
                        *o = if dither == Dither::None || slot.2 {
                            slot.1
                        } else {
                            let t = ((ORDERED_8[y & 7][x & 7] as f32 + 0.5) / 64.0 - 0.5) * amp;
                            let p = point(*px);
                            near.find_from(&[p[0] + t, p[1] + t, p[2] + t, p[3]], &mut hint).0
                        };
                    }
                }
                out
            });
            out = rows.concat();
        }
        Dither::FloydSteinberg => {
            // Serpentine error diffusion; carried error is limited so it can't run away in
            // flat areas the palette can't reach.
            let mut err = vec![[0f32; 4]; 2 * (width + 2)];
            let mut hint = usize::MAX;
            for y in 0..height {
                let (cur, next) = err.split_at_mut(width + 2);
                next.iter_mut().for_each(|e| *e = [0.0; 4]);
                let back = y & 1 == 1;
                for i in 0..width {
                    let x = if back { width - 1 - i } else { i };
                    if !drawn(y * width + x) {
                        continue;
                    }
                    let p = point(pixels[y * width + x]);
                    let e = cur[x + 1];
                    let q: Point = std::array::from_fn(|c| (p[c] + e[c].clamp(-48.0, 48.0)).clamp(0.0, 255.0));
                    let (idx, _) = near.find_from(&q, &mut hint);
                    out[y * width + x] = idx;
                    let got = pts[idx as usize];
                    let d: Point = std::array::from_fn(|c| q[c] - got[c]);
                    let (ahead, behind) = if back { (x, x + 2) } else { (x + 2, x) };
                    for c in 0..4 {
                        cur[ahead][c] += d[c] * 7.0 / 16.0;
                        next[behind][c] += d[c] * 3.0 / 16.0;
                        next[x + 1][c] += d[c] * 5.0 / 16.0;
                        next[ahead][c] += d[c] / 16.0;
                    }
                }
                let (a, b) = err.split_at_mut(width + 2);
                a.copy_from_slice(b);
            }
        }
    }
    out
}

/// A picture quantised: up to `options.colours` colours, remapped with `dither`, as 8-bit RGBA
/// (or RGB when every pixel is opaque).
pub fn quantize(p: &PictureRef<'_>, options: Options, dither: Dither, limits: &Limits) -> Result<(Picture, Palette, Vec<u8>), OpError> {
    limits.check(p.width, p.height, Format::new(Layout::Rgba, 8))?;
    let px = rgba8(p)?;
    let pal = palette(&px, options);
    let idx = remap(&px, p.width, &pal, dither);
    let opaque = pal.colours.iter().all(|c| c[3] == 255);
    let ch = if opaque { 3 } else { 4 };
    let data = idx.iter().flat_map(|&i| pal.colours[i as usize].into_iter().take(ch)).collect();
    let pic = Picture::from_u8(p.width, p.height, Format::new(if opaque { Layout::Rgb } else { Layout::Rgba }, 8), data).ok_or(OpError::Invalid("picture"))?;
    Ok((pic, pal, idx))
}

/// The picture's main colours: up to `count` colours and the share of pixels nearest each,
/// largest share first.
pub fn dominant(p: &PictureRef<'_>, count: usize) -> Result<Vec<([u8; 4], f32)>, OpError> {
    let px = rgba8(p)?;
    let pal = palette(&px, Options { colours: count.clamp(2, 256), passes: 10 });
    let idx = remap(&px, p.width, &pal, Dither::None);
    let mut n = vec![0usize; pal.colours.len()];
    idx.iter().for_each(|&i| n[i as usize] += 1);
    let mut v: Vec<([u8; 4], f32)> = pal.colours.iter().zip(n).map(|(&c, k)| (c, k as f32 / px.len().max(1) as f32)).collect();
    v.sort_by(|a, b| b.1.total_cmp(&a.1));
    v.truncate(count);
    Ok(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bayer_matrix_holds_every_rank_once() {
        let mut seen = [false; 64];
        ORDERED_8.iter().flatten().for_each(|&v| seen[v as usize] = true);
        assert!(seen.iter().all(|&s| s));
        assert_eq!(ORDERED_8[0][..4], [0, 32, 8, 40]);
        assert_eq!(ORDERED_8[1][..4], [48, 16, 56, 24]);
    }

    #[test]
    fn few_colours_are_kept_exactly() {
        let px: Vec<[u8; 4]> = (0..1000).map(|i| [[255, 0, 0, 255], [0, 0, 255, 255], [9, 9, 9, 0], [1, 2, 3, 128], [255; 4]][i % 5]).collect();
        let pal = palette(&px, Options::default());
        assert_eq!(pal.colours.len(), 5);
        let idx = remap(&px, 100, &pal, Dither::None);
        for (i, p) in idx.iter().zip(&px) {
            let c = pal.colours[*i as usize];
            assert!(c == *p || (p[3] == 0 && c[3] == 0));
        }
    }

    #[test]
    fn nearest_search_matches_brute_force() {
        let pal: Vec<[u8; 4]> =
            (0..200u32).map(|i| [(i * 37 % 256) as u8, (i * 91 % 256) as u8, (i * 13 % 256) as u8, if i % 7 == 0 { 128 } else { 255 }]).collect();
        let near = Nearest::new(&pal);
        let mut hint = usize::MAX;
        for i in 0..5000u32 {
            let q = point([(i * 7 % 256) as u8, (i * 3 % 256) as u8, (i * 11 % 256) as u8, if i % 5 == 0 { 100 } else { 255 }]);
            let best = pal.iter().map(|&c| dist(&q, &point(c))).fold(f32::INFINITY, f32::min);
            // From the entry found for the previous query, and from none.
            assert_eq!(near.find_from(&q, &mut hint).1, best);
            assert_eq!(near.find_from(&q, &mut { usize::MAX }).1, best);
        }
    }

    #[test]
    fn gradients_quantise_close_and_dither_keeps_the_mean() {
        let (w, h) = (256, 32);
        let px: Vec<[u8; 4]> = (0..w * h).map(|i| [(i % w) as u8, ((i % w) / 2) as u8, 200, 255]).collect();
        let pal = palette(&px, Options { colours: 8, passes: 10 });
        assert_eq!(pal.colours.len(), 8);
        for dither in [Dither::None, Dither::Ordered, Dither::FloydSteinberg] {
            let idx = remap(&px, w, &pal, dither);
            // Column means stay near the source's.
            let worst = (0..w)
                .map(|x| {
                    let mean = (0..h).map(|y| pal.colours[idx[y * w + x] as usize][0] as f32).sum::<f32>() / h as f32;
                    (mean - x as f32).abs()
                })
                .fold(0f32, f32::max);
            assert!(worst < if dither == Dither::FloydSteinberg { 20.0 } else { 40.0 }, "{dither:?}: {worst}");
        }
    }
}
