//! Cut-outs: the platform's matte of what stands in front, its edge fitted to the picture's own
//! edges, the text that goes with it kept, and the things a tap can keep or drop.
//!
//! The platform's models work on a small copy and hand back a soft, blocky edge. Near that edge
//! the subject's colour and the background's are sampled from the pixels the matte is sure about,
//! and each unsure pixel takes its share of subject from where its colour lies between the two:
//! hair and fur get their strands, and the edge moves onto the picture's own. Where the two colours
//! are too close to tell apart the matte stays as found, as do solid subject and clear background.
//!
//! Subject models leave out flat text (a caption, a logo, the print on a poster), which isn't a
//! thing in front to them. The platform says where text is; the ink inside each region is what
//! differs from the paper around it, cut at the threshold that best splits the two (Otsu's).

use dovo_base::pixels::{Format as PixelFormat, Layout, Picture};

use crate::recipe::{Error, Platform};

/// Most things handed back on their own: the platform's, then blocks of text.
pub const MAX_THINGS: usize = 16;
/// Most blocks of text among them.
const MAX_TEXT_THINGS: usize = 8;
/// Largest grid the colours near the edge are gathered on (they change slowly, so a coarse grid
/// loses nothing and keeps the memory small).
const GRID_PIXELS: usize = 262_144;
/// The edge's scale: a share of the picture's longer side.
const RADIUS_SHARE: usize = 200;
/// How many of those the subject's and background's colours are gathered from.
const REACH: usize = 3;
/// Matte values (0..255) sure enough to sample the subject's and the background's colour.
const SURE_IN: u8 = 250;
const SURE_OUT: u8 = 5;
/// Subject and background colours closer than `APART_FROM` (0..1 RGB distance) can't place the
/// edge, and the matte is kept; from `APART_FULL` on, the colours decide.
const APART_FROM: f32 = 0.06;
const APART_FULL: f32 = 0.15;
/// A pixel further off the line between the two colours than `OFF_FROM` of their distance is
/// neither (a third colour); from `OFF_FULL` on, the matte is kept for it.
const OFF_FROM: f32 = 0.35;
const OFF_FULL: f32 = 0.7;
/// Where the subject's and background's colours spread (texture) by more than `SPREAD_FROM` of
/// their distance, single pixels can't be told apart; from `SPREAD_FULL` on, the matte is kept.
const SPREAD_FROM: f32 = 0.5;
const SPREAD_FULL: f32 = 1.0;
/// How far from 0 and 1 the refined matte still counts as all out or all in.
const SNAP: f32 = 0.04;
/// Text further than this share of the longer side from the subject isn't part of it.
const NEAR_SHARE: usize = 25;
/// Text whose ink differs from its paper by less than this (0..255) isn't kept.
const MIN_CONTRAST: u8 = 28;

/// The subject's matte of an 8-bit RGBA picture, its size, 255 on the subject: its edge refined,
/// and the text near it (all text when there is no subject) kept with it when `keep_text`.
pub fn matte(platform: &dyn Platform, picture: &Picture, keep_text: bool) -> Result<Picture, Error> {
    let found = find(platform, picture, keep_text, false)?;
    gray(picture, found.whole)
}

/// All of the subject (as [`matte`] makes it), then each thing in front on its own, then each
/// block of text on its own: at most [`MAX_THINGS`] after the first. Things come from the platform
/// where it finds them, else from the pieces of the subject's matte that don't touch.
pub fn things(platform: &dyn Platform, picture: &Picture, keep_text: bool) -> Result<Vec<Picture>, Error> {
    let found = find(platform, picture, keep_text, true)?;
    let mut out = Vec::with_capacity(1 + found.things.len());
    out.push(gray(picture, found.whole)?);
    for t in found.things {
        out.push(gray(picture, t)?);
    }
    Ok(out)
}

struct Found {
    whole: Vec<u8>,
    things: Vec<Vec<u8>>,
}

fn find(platform: &dyn Platform, picture: &Picture, keep_text: bool, want_things: bool) -> Result<Found, Error> {
    let (w, h) = (picture.width, picture.height);
    if picture.format != PixelFormat::new(Layout::Rgba, 8) || w == 0 || h == 0 {
        return Err(Error::Platform("a picture that isn't 8-bit RGBA"));
    }
    let rgba: Vec<u8> = (0..h).flat_map(|y| picture.plane_u8(0).map(|p| p.row(y)[..w * 4].to_vec()).unwrap_or_default()).collect();
    if rgba.len() != w * h * 4 {
        return Err(Error::Platform("a picture that isn't 8-bit RGBA"));
    }
    let view = picture.view();
    let size_ok = |m: &Picture| m.format == PixelFormat::new(Layout::Gray, 8) && (m.width, m.height) == (w, h);
    let flat = |m: &Picture| -> Vec<u8> { (0..h).flat_map(|y| m.plane_u8(0).map(|p| p.row(y)[..w].to_vec()).unwrap_or_default()).collect() };

    let (mut whole, mut things) = if want_things {
        match platform.subject_things(&view) {
            Ok(stack) => {
                if stack.is_empty() || !stack.iter().all(size_ok) {
                    return Err(Error::Platform("mattes of the wrong size"));
                }
                let mut all: Vec<Vec<u8>> = stack.iter().map(flat).collect();
                let whole = all.remove(0);
                all.truncate(MAX_THINGS);
                (whole, all)
            }
            Err(Error::Unsupported(_)) => {
                let m = platform.subject_matte(&view)?;
                if !size_ok(&m) {
                    return Err(Error::Platform("a matte of the wrong size"));
                }
                let whole = flat(&m);
                let pieces = pieces(&whole, w, h);
                (whole, pieces)
            }
            Err(e) => return Err(e),
        }
    } else {
        let m = platform.subject_matte(&view)?;
        if !size_ok(&m) {
            return Err(Error::Platform("a matte of the wrong size"));
        }
        (flat(&m), Vec::new())
    };

    refine(&rgba, w, h, &mut whole);
    for t in &mut things {
        refine(&rgba, w, h, t);
    }

    if keep_text {
        // Text is an extra: a platform that can't find it (or fails to) leaves the subject as is.
        if let Ok(regions) = platform.text_regions(&view)
            && size_ok(&regions)
        {
            let blocks = text_blocks(&rgba, w, h, &flat(&regions));
            let near = near_box(&whole, w, h);
            for b in &blocks {
                if near.is_none_or(|n| b.bounds.meets(&n)) {
                    b.lay(&mut whole, w);
                }
            }
            if want_things {
                for b in blocks.iter().take(MAX_TEXT_THINGS.min(MAX_THINGS.saturating_sub(things.len()))) {
                    let mut m = vec![0u8; w * h];
                    b.lay(&mut m, w);
                    things.push(m);
                }
            }
        }
    }
    Ok(Found { whole, things })
}

fn gray(picture: &Picture, data: Vec<u8>) -> Result<Picture, Error> {
    Picture::from_u8(picture.width, picture.height, PixelFormat::new(Layout::Gray, 8), data).ok_or(Error::Platform("a matte"))
}

// MARK: - Edge

/// Fits the soft edge of `matte` (`w` x `h`, 0..255) to the edges of `rgba` in place, only where
/// the matte is neither clearly in nor clearly out.
///
/// Near the edge, the subject's colour and the background's are the mean colours of the pixels
/// the matte is sure about within reach. Each unsure pixel's colour, placed on the line between
/// those two, says how much of it is subject. That is trusted only where the two colours are
/// apart and the pixel lies close to the line; elsewhere the matte stays as it was.
pub fn refine(rgba: &[u8], w: usize, h: usize, matte: &mut [u8]) {
    let n = w * h;
    if n == 0 || rgba.len() < n * 4 || matte.len() < n {
        return;
    }
    if matte[..n].iter().all(|&v| v == 0) || matte[..n].iter().all(|&v| v == 255) {
        return;
    }
    let s = ((n as f64 / GRID_PIXELS as f64).sqrt().ceil() as usize).max(1);
    let (gw, gh) = (w.div_ceil(s), h.div_ceil(s));
    let gn = gw * gh;
    let r = (w.max(h) / RADIUS_SHARE).max(1);
    let reach = ((r * REACH + s / 2) / s).max(1);

    // Per cell: the colour sums, squared sums and counts of its sure-in and sure-out pixels (0..1).
    let mut sums = vec![[0f32; 10]; gn];
    let mut unsure = false;
    for y in 0..h {
        let row = (y / s) * gw;
        for x in 0..w {
            let i = y * w + x;
            let v = matte[i];
            let k = if v >= SURE_IN {
                0
            } else if v <= SURE_OUT {
                5
            } else {
                unsure = true;
                continue;
            };
            let (r, g, b) = (rgba[i * 4] as f32 / 255.0, rgba[i * 4 + 1] as f32 / 255.0, rgba[i * 4 + 2] as f32 / 255.0);
            let cell = &mut sums[row + x / s];
            cell[k] += r;
            cell[k + 1] += g;
            cell[k + 2] += b;
            cell[k + 3] += r * r + g * g + b * b;
            cell[k + 4] += 1.0;
        }
    }
    if !unsure {
        return;
    }

    // The sums over each cell's reach, as means (their ratios are what matter).
    let mut scratch = vec![0f32; gn];
    let mut plane = vec![0f32; gn];
    let mut near = vec![[0f32; 10]; gn];
    for k in 0..10 {
        let src: Vec<f32> = sums.iter().map(|c| c[k]).collect();
        box_mean(&src, gw, gh, reach, &mut scratch, &mut plane);
        for (c, v) in plane.iter().enumerate() {
            near[c][k] = *v;
        }
    }
    drop(sums);
    // Per cell: the subject's mean colour, the background's, how far each spreads around its mean
    // (summed), and whether both were seen.
    let colours: Vec<([f32; 3], [f32; 3], f32, f32)> = near
        .iter()
        .map(|c| {
            if c[4] <= 0.0 || c[9] <= 0.0 {
                return ([0.0; 3], [0.0; 3], 0.0, 0.0);
            }
            let (fi, bi) = (1.0 / c[4], 1.0 / c[9]);
            let f = [c[0] * fi, c[1] * fi, c[2] * fi];
            let b = [c[5] * bi, c[6] * bi, c[7] * bi];
            let spread = |sq: f32, m: [f32; 3]| (sq - m[0] * m[0] - m[1] * m[1] - m[2] * m[2]).max(0.0).sqrt();
            (f, b, spread(c[3] * fi, f) + spread(c[8] * bi, b), 1.0)
        })
        .collect();
    drop(near);
    let ramp = |v: f32, from: f32, full: f32| ((v - from) / (full - from)).clamp(0.0, 1.0);
    let inv = 1.0 / s as f32;
    for y in 0..h {
        let fy = ((y as f32 + 0.5) * inv - 0.5).clamp(0.0, (gh - 1) as f32);
        let y0 = fy as usize;
        let y1 = (y0 + 1).min(gh - 1);
        let ty = fy - y0 as f32;
        for x in 0..w {
            let i = y * w + x;
            if matte[i] >= SURE_IN || matte[i] <= SURE_OUT {
                continue;
            }
            let fx = ((x as f32 + 0.5) * inv - 0.5).clamp(0.0, (gw - 1) as f32);
            let x0 = fx as usize;
            let x1 = (x0 + 1).min(gw - 1);
            let tx = fx - x0 as f32;
            // The four cells around the pixel, weighted by nearness.
            let mut f = [0f32; 3];
            let mut b = [0f32; 3];
            let mut spread = 0f32;
            let mut seen = 0f32;
            for (c, wt) in [(y0 * gw + x0, (1.0 - tx) * (1.0 - ty)), (y0 * gw + x1, tx * (1.0 - ty)), (y1 * gw + x0, (1.0 - tx) * ty), (y1 * gw + x1, tx * ty)] {
                let (cf, cb, cs, ok) = colours[c];
                let wt = wt * ok;
                for k in 0..3 {
                    f[k] += cf[k] * wt;
                    b[k] += cb[k] * wt;
                }
                spread += cs * wt;
                seen += wt;
            }
            if seen <= 0.0 {
                continue;
            }
            spread /= seen;
            let mut d = [0f32; 3];
            let mut e = [0f32; 3];
            for k in 0..3 {
                f[k] /= seen;
                b[k] /= seen;
                d[k] = f[k] - b[k];
                e[k] = rgba[i * 4 + k] as f32 / 255.0 - b[k];
            }
            let apart = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
            if apart <= 1e-6 {
                continue;
            }
            let along = (e[0] * d[0] + e[1] * d[1] + e[2] * d[2]) / apart;
            let a = along.clamp(0.0, 1.0);
            let off = ((e[0] - a * d[0]).powi(2) + (e[1] - a * d[1]).powi(2) + (e[2] - a * d[2]).powi(2)).sqrt();
            let apart = apart.sqrt();
            let trust = seen.min(1.0)
                * ramp(apart, APART_FROM, APART_FULL)
                * (1.0 - ramp(off / apart, OFF_FROM, OFF_FULL))
                * (1.0 - ramp(spread / apart, SPREAD_FROM, SPREAD_FULL));
            // Small wanderings around 0 and 1 are noise on flat colour, not partial cover.
            let a = ((a - SNAP) / (1.0 - 2.0 * SNAP)).clamp(0.0, 1.0);
            let q = a * trust + matte[i] as f32 / 255.0 * (1.0 - trust);
            matte[i] = (q * 255.0 + 0.5) as u8;
        }
    }
}

/// The mean of `src` (`w` x `h`) over the (2r+1)^2 window around each cell, over the part of the
/// window inside the grid; `scratch` and `out` are `w * h` long.
fn box_mean(src: &[f32], w: usize, h: usize, r: usize, scratch: &mut [f32], out: &mut [f32]) {
    // Rows: a running sum over the window, divided by how much of it is inside.
    for y in 0..h {
        let row = &src[y * w..(y + 1) * w];
        let dst = &mut scratch[y * w..(y + 1) * w];
        let mut sum = 0f64;
        for v in row.iter().take(r.min(w - 1) + 1) {
            sum += *v as f64;
        }
        for x in 0..w {
            let lo = x.saturating_sub(r);
            let hi = (x + r).min(w - 1);
            dst[x] = (sum / (hi - lo + 1) as f64) as f32;
            if x + r + 1 < w {
                sum += row[x + r + 1] as f64;
            }
            if x >= r {
                sum -= row[x - r] as f64;
            }
        }
    }
    // Columns, the same way.
    let mut sums = vec![0f64; w];
    for y in 0..=r.min(h - 1) {
        for x in 0..w {
            sums[x] += scratch[y * w + x] as f64;
        }
    }
    for y in 0..h {
        let lo = y.saturating_sub(r);
        let hi = (y + r).min(h - 1);
        let k = 1.0 / (hi - lo + 1) as f64;
        for x in 0..w {
            out[y * w + x] = (sums[x] * k) as f32;
        }
        if y + r + 1 < h {
            for x in 0..w {
                sums[x] += scratch[(y + r + 1) * w + x] as f64;
            }
        }
        if y >= r {
            for x in 0..w {
                sums[x] -= scratch[(y - r) * w + x] as f64;
            }
        }
    }
}

// MARK: - Pieces

/// An inclusive box of pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Bounds {
    x0: usize,
    y0: usize,
    x1: usize,
    y1: usize,
}

impl Bounds {
    fn meets(&self, o: &Bounds) -> bool {
        self.x0 <= o.x1 && o.x0 <= self.x1 && self.y0 <= o.y1 && o.y0 <= self.y1
    }

    fn grown(&self, by: usize, w: usize, h: usize) -> Bounds {
        Bounds { x0: self.x0.saturating_sub(by), y0: self.y0.saturating_sub(by), x1: (self.x1 + by).min(w - 1), y1: (self.y1 + by).min(h - 1) }
    }

    fn width(&self) -> usize {
        self.x1 - self.x0 + 1
    }

    fn height(&self) -> usize {
        self.y1 - self.y0 + 1
    }
}

/// The pieces of `mask` above `level` that don't touch (8-connected): a label per pixel (0: none)
/// and each label's bounds and size, labels numbered from 1.
fn label(mask: &[u8], w: usize, h: usize, level: u8) -> (Vec<u32>, Vec<(Bounds, usize)>) {
    let mut labels = vec![0u32; w * h];
    let mut parent: Vec<u32> = vec![0];
    fn root(parent: &mut [u32], mut a: u32) -> u32 {
        while parent[a as usize] != a {
            parent[a as usize] = parent[parent[a as usize] as usize];
            a = parent[a as usize];
        }
        a
    }
    for y in 0..h {
        for x in 0..w {
            let i = y * w + x;
            if mask[i] <= level {
                continue;
            }
            let mut best = 0u32;
            let join = |l: u32, best: &mut u32, parent: &mut Vec<u32>| {
                if l == 0 {
                    return;
                }
                let r = root(parent, l);
                if *best == 0 {
                    *best = r;
                } else if r != *best {
                    let (a, b) = if r < *best { (r, *best) } else { (*best, r) };
                    parent[b as usize] = a;
                    *best = a;
                }
            };
            if x > 0 {
                join(labels[i - 1], &mut best, &mut parent);
            }
            if y > 0 {
                join(labels[i - w], &mut best, &mut parent);
                if x > 0 {
                    join(labels[i - w - 1], &mut best, &mut parent);
                }
                if x + 1 < w {
                    join(labels[i - w + 1], &mut best, &mut parent);
                }
            }
            if best == 0 {
                best = parent.len() as u32;
                parent.push(best);
            }
            labels[i] = best;
        }
    }
    // Flatten to consecutive labels with their bounds and sizes.
    let mut renumber = vec![0u32; parent.len()];
    let mut stats: Vec<(Bounds, usize)> = Vec::new();
    for y in 0..h {
        for x in 0..w {
            let i = y * w + x;
            if labels[i] == 0 {
                continue;
            }
            let r = root(&mut parent, labels[i]) as usize;
            if renumber[r] == 0 {
                stats.push((Bounds { x0: x, y0: y, x1: x, y1: y }, 0));
                renumber[r] = stats.len() as u32;
            }
            let l = renumber[r];
            labels[i] = l;
            let (b, n) = &mut stats[l as usize - 1];
            b.x0 = b.x0.min(x);
            b.x1 = b.x1.max(x);
            b.y1 = y;
            *n += 1;
        }
    }
    (labels, stats)
}

/// The pieces of a subject's matte that don't touch, largest first, each as its own matte (at
/// most [`MAX_THINGS`]; specks under a five-hundredth of the picture left out). One piece alone is
/// no choice, so it gives none.
fn pieces(matte: &[u8], w: usize, h: usize) -> Vec<Vec<u8>> {
    let (labels, stats) = label(matte, w, h, 0);
    let min = (w * h / 500).max(1);
    let mut order: Vec<usize> = (0..stats.len()).filter(|&l| stats[l].1 >= min).collect();
    if order.len() < 2 {
        return Vec::new();
    }
    order.sort_by(|&a, &b| stats[b].1.cmp(&stats[a].1).then(a.cmp(&b)));
    order.truncate(MAX_THINGS);
    order
        .iter()
        .map(|&l| {
            let want = l as u32 + 1;
            matte.iter().zip(&labels).map(|(&v, &k)| if k == want { v } else { 0 }).collect()
        })
        .collect()
}

/// Where the subject is, grown by a share of the longer side; None when there is no subject.
fn near_box(whole: &[u8], w: usize, h: usize) -> Option<Bounds> {
    let mut b: Option<Bounds> = None;
    for y in 0..h {
        for x in 0..w {
            if whole[y * w + x] > 127 {
                let n = b.get_or_insert(Bounds { x0: x, y0: y, x1: x, y1: y });
                n.x0 = n.x0.min(x);
                n.x1 = n.x1.max(x);
                n.y1 = y;
            }
        }
    }
    b.map(|b| b.grown(w.max(h) / NEAR_SHARE, w, h))
}

// MARK: - Text

/// The ink of one block of text: a matte over `bounds`.
struct Block {
    bounds: Bounds,
    ink: Vec<u8>,
}

impl Block {
    /// Lays the ink over `m` (the picture's width `w`), keeping the larger value.
    fn lay(&self, m: &mut [u8], w: usize) {
        let bw = self.bounds.width();
        for (j, row) in self.ink.chunks(bw).enumerate() {
            let at = (self.bounds.y0 + j) * w + self.bounds.x0;
            for (d, &v) in m[at..at + bw].iter_mut().zip(row) {
                *d = (*d).max(v);
            }
        }
    }
}

/// The ink in each region of `regions` (255 where the platform found text), lines close enough
/// together joined into blocks, largest first. Regions with too little contrast, or whose "ink"
/// fills almost all or almost none of them, aren't text the eye reads as such and are left out.
fn text_blocks(rgba: &[u8], w: usize, h: usize, regions: &[u8]) -> Vec<Block> {
    let (labels, lines) = label(regions, w, h, 127);
    let mut inks: Vec<Block> = lines.iter().enumerate().filter_map(|(i, (b, _))| line_ink(rgba, w, h, b, &labels, i as u32 + 1)).collect();
    if inks.is_empty() {
        return inks;
    }
    // Lines whose boxes come within half a line's height of each other form one block.
    let mut joined = true;
    while joined {
        joined = false;
        'outer: for i in 0..inks.len() {
            for j in i + 1..inks.len() {
                let gap = inks[i].bounds.height().min(inks[i].bounds.width()).min(inks[j].bounds.height().min(inks[j].bounds.width())) / 2;
                if inks[i].bounds.grown(gap, w, h).meets(&inks[j].bounds) {
                    let b = inks.swap_remove(j);
                    let a = inks.swap_remove(i);
                    inks.push(merge(a, b));
                    joined = true;
                    break 'outer;
                }
            }
        }
    }
    inks.sort_by_key(|b| std::cmp::Reverse(b.bounds.width() * b.bounds.height()));
    inks
}

fn merge(a: Block, b: Block) -> Block {
    let bounds = Bounds { x0: a.bounds.x0.min(b.bounds.x0), y0: a.bounds.y0.min(b.bounds.y0), x1: a.bounds.x1.max(b.bounds.x1), y1: a.bounds.y1.max(b.bounds.y1) };
    let bw = bounds.width();
    let mut ink = vec![0u8; bw * bounds.height()];
    for part in [&a, &b] {
        let pw = part.bounds.width();
        for (j, row) in part.ink.chunks(pw).enumerate() {
            let at = (part.bounds.y0 + j - bounds.y0) * bw + part.bounds.x0 - bounds.x0;
            for (d, &v) in ink[at..at + pw].iter_mut().zip(row) {
                *d = (*d).max(v);
            }
        }
    }
    Block { bounds, ink }
}

/// The ink of one line found at `found` (pixels labelled `line` in `labels`): what differs from
/// the paper around it (the median colour of a ring outside the line's box) by more than the
/// threshold that best splits the box's differences in two, with a short ramp either side of it
/// for anti-aliased edges. Only the line's own region counts, grown by a little for the outer edge
/// of the letters, so whatever else the box takes in (the background past a sign's edge) stays out.
fn line_ink(rgba: &[u8], w: usize, h: usize, found: &Bounds, labels: &[u32], line: u32) -> Option<Block> {
    let size = found.width().min(found.height());
    let pad = (size / 4).max(2);
    let inner = found.grown(pad, w, h);
    let outer = found.grown(pad * 2, w, h);
    // The paper: the median of each channel over the ring between the two boxes.
    let mut hist = [[0u32; 256]; 3];
    let mut ring = 0u32;
    for y in outer.y0..=outer.y1 {
        for x in outer.x0..=outer.x1 {
            if x >= inner.x0 && x <= inner.x1 && y >= inner.y0 && y <= inner.y1 {
                continue;
            }
            let i = (y * w + x) * 4;
            for c in 0..3 {
                hist[c][rgba[i + c] as usize] += 1;
            }
            ring += 1;
        }
    }
    if ring == 0 {
        // The line fills the picture: its own border is the paper.
        for y in inner.y0..=inner.y1 {
            for x in inner.x0..=inner.x1 {
                if x != inner.x0 && x != inner.x1 && y != inner.y0 && y != inner.y1 {
                    continue;
                }
                let i = (y * w + x) * 4;
                for c in 0..3 {
                    hist[c][rgba[i + c] as usize] += 1;
                }
                ring += 1;
            }
        }
    }
    let median = |h: &[u32; 256]| -> i32 {
        let mut seen = 0;
        for (v, &n) in h.iter().enumerate() {
            seen += n;
            if seen * 2 >= ring {
                return v as i32;
            }
        }
        255
    };
    let paper = [median(&hist[0]), median(&hist[1]), median(&hist[2])];

    // The line's own region within the box, grown by a few pixels.
    let (bw, bh) = (inner.width(), inner.height());
    let own: Vec<f32> = (0..bh * bw).map(|i| (labels[(inner.y0 + i / bw) * w + inner.x0 + i % bw] == line) as u8 as f32).collect();
    let mut grown = vec![0f32; bw * bh];
    let mut scratch = vec![0f32; bw * bh];
    box_mean(&own, bw, bh, (size / 24).max(2), &mut scratch, &mut grown);

    // How far each pixel of the region is from the paper, 0..255.
    let mut diff = vec![0u8; bw * bh];
    let mut dh = [0u32; 256];
    let mut inside = 0u32;
    for y in 0..bh {
        for x in 0..bw {
            if grown[y * bw + x] <= 0.0 {
                continue;
            }
            inside += 1;
            let i = ((inner.y0 + y) * w + inner.x0 + x) * 4;
            let d2: i32 = (0..3).map(|c| (rgba[i + c] as i32 - paper[c]).pow(2)).sum();
            let d = ((d2 as f32 / 3.0).sqrt() as u32).min(255) as u8;
            diff[y * bw + x] = d;
            dh[d as usize] += 1;
        }
    }
    let t = otsu(&dh);
    if t < MIN_CONTRAST {
        return None;
    }
    let total = inside.max(1);
    let above: u32 = dh[t as usize + 1..].iter().sum();
    if above * 100 < total || above * 100 > total * 70 {
        return None;
    }
    let ramp = (t as i32 / 6).max(6);
    let (lo, hi) = (t as i32 - ramp, t as i32 + ramp);
    let ink = diff.iter().zip(&grown).map(|(&d, &g)| if g > 0.0 { (((d as i32 - lo) * 255) / (hi - lo)).clamp(0, 255) as u8 } else { 0 }).collect();
    Some(Block { bounds: inner, ink })
}

/// The level that best splits a histogram in two (the most variance between the two classes); the
/// middle of the levels that split it equally well (two clean groups leave a gap between them).
fn otsu(hist: &[u32; 256]) -> u8 {
    let total: u64 = hist.iter().map(|&n| n as u64).sum();
    if total == 0 {
        return 0;
    }
    let sum: f64 = hist.iter().enumerate().map(|(v, &n)| v as f64 * n as f64).sum();
    let (mut below, mut below_sum, mut best, mut lo, mut hi) = (0u64, 0f64, -1f64, 0usize, 0usize);
    for (t, &n) in hist.iter().enumerate().take(255) {
        below += n as u64;
        below_sum += t as f64 * n as f64;
        let above = total - below;
        if below == 0 || above == 0 {
            continue;
        }
        let m0 = below_sum / below as f64;
        let m1 = (sum - below_sum) / above as f64;
        let between = below as f64 * above as f64 * (m0 - m1) * (m0 - m1);
        if between > best * (1.0 + 1e-9) {
            best = between;
            (lo, hi) = (t, t);
        } else if between >= best * (1.0 - 1e-9) {
            hi = t;
        }
    }
    ((lo + hi) / 2) as u8
}

#[cfg(test)]
mod tests;
