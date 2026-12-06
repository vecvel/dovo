//! Cut-outs: the platform's matte of what stands in front, its edge fitted to the picture's own
//! edges, the text that goes with it kept, and the things a tap can keep or drop.
//!
//! The platform's models work on a small copy and hand back a soft, blocky edge. Near that edge
//! the subject's colour and the background's are sampled from the pixels the matte is sure about,
//! and each unsure pixel takes its share of subject from where its colour lies between the two:
//! hair and fur get their strands, and the edge moves onto the picture's own. Where the two colours
//! are too close to tell apart the matte stays as found, as do solid subject and clear background.
//!
//! On a plain backdrop (a product shot, an advert) the models often take part of an object for
//! a graphic and drop it. There, whatever stands out from the backdrop is easy to tell apart, so
//! each piece the platform's matte covers a fair share of is taken in whole.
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
const NEAR_SHARE: usize = 16;
/// Text whose ink differs from its paper by less than this (0..255) isn't kept.
const MIN_CONTRAST: u8 = 28;
/// Share (percent) of a line's letters that hold paper inside them for the line to be outlined.
const OUTLINED_PERCENT: usize = 70;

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

    // Text is an extra: a platform that can't find it (or fails to) leaves the subject as is. It
    // is wanted to keep it, and on a plain backdrop to keep captions out of what is filled in.
    let backdrop = Backdrop::find(&rgba, w, h);
    let blocks = if keep_text || backdrop.is_some() {
        match platform.text_regions(&view) {
            Ok(regions) if size_ok(&regions) => text_blocks(&rgba, w, h, &flat(&regions)),
            _ => Vec::new(),
        }
    } else {
        Vec::new()
    };
    if let Some(b) = &backdrop {
        let captions: Vec<&Block> = if keep_text { Vec::new() } else { blocks.iter().filter(|c| colour_distance(c.paper, b.paper) <= BACKDROP_FAR).collect() };
        fill_on_backdrop(&rgba, w, h, b, &captions, &mut whole, &mut things);
    }
    let filled = fill_holes(&rgba, w, h, &mut whole, None);
    refine(&rgba, w, h, &mut whole);
    for t in &mut things {
        // Within one thing, a hole may be another thing in front: only the subject's holes fill.
        fill_holes(&rgba, w, h, t, Some(&filled));
        refine(&rgba, w, h, t);
    }

    if keep_text {
        let near = near_mask(&whole, w, h);
        for b in &blocks {
            if near.as_ref().is_none_or(|n| b.meets(n, w)) {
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

// MARK: - Holes

/// Holes larger than this share (1/n) of the picture are left as they are.
const HOLE_SHARE: usize = 400;
/// A hole whose mean colour is this close (0..255) to the subject around it is the subject.
const HOLE_SAME: u32 = 24;

/// Fills the small holes the platform's model leaves inside a subject (a highlight on a veil):
/// pieces of `matte` that aren't sure subject, that the subject encloses, and whose colour is
/// the subject's around them. Real gaps (between fingers, inside a handle) show what is behind,
/// another colour, and stay. Only pixels in `only` fill, when given; returns those filled.
fn fill_holes(rgba: &[u8], w: usize, h: usize, matte: &mut [u8], only: Option<&[bool]>) -> Vec<bool> {
    let mut filled = vec![false; w * h];
    let open: Vec<u8> = matte.iter().map(|&v| if v < SURE_IN { 255 } else { 0 }).collect();
    let (labels, stats) = label(&open, w, h, 127);
    let r = (w.max(h) / RADIUS_SHARE).max(2);
    let px = rgba.as_chunks::<4>().0;
    let mean = |sum: [u64; 3], n: u64| [(sum[0] / n) as i32, (sum[1] / n) as i32, (sum[2] / n) as i32];
    for (k, (b, n)) in stats.iter().enumerate() {
        if *n * HOLE_SHARE > w * h || b.x0 == 0 || b.y0 == 0 || b.x1 + 1 == w || b.y1 + 1 == h {
            continue;
        }
        let around = b.grown(r, w, h);
        let (mut hole, mut ring, mut nh, mut nr) = ([0u64; 3], [0u64; 3], 0u64, 0u64);
        for y in around.y0..=around.y1 {
            for x in around.x0..=around.x1 {
                let i = y * w + x;
                let (sum, count) = if labels[i] == k as u32 + 1 {
                    (&mut hole, &mut nh)
                } else if matte[i] >= SURE_IN {
                    (&mut ring, &mut nr)
                } else {
                    continue;
                };
                for c in 0..3 {
                    sum[c] += px[i][c] as u64;
                }
                *count += 1;
            }
        }
        if nh == 0 || nr == 0 || colour_distance(mean(hole, nh), mean(ring, nr)) > HOLE_SAME {
            continue;
        }
        for y in b.y0..=b.y1 {
            for x in b.x0..=b.x1 {
                let i = y * w + x;
                if labels[i] == k as u32 + 1 && only.is_none_or(|o| o[i]) {
                    matte[i] = 255;
                    filled[i] = true;
                }
            }
        }
    }
    filled
}

// MARK: - Backdrop

/// The width of the ring along the picture's edge the backdrop is read from: a share of the
/// longer side.
const RING_SHARE: usize = 100;
/// Colour distance (0..255) within which a pixel has the backdrop's colour.
const PLAIN_NEAR: u32 = 16;
/// Share of the ring (percent) that has the backdrop's colour on a plain backdrop.
const PLAIN_PERCENT: usize = 60;
/// Colour distance up to which a pixel joined to the edge is backdrop whatever its neighbours.
const BACKDROP_FAR: u32 = 40;
/// Colour distance up to which a pixel joined to the backdrop through small steps (shading, a
/// shadow, glow or a reflection on it, which change slowly) is backdrop too; past it, and across
/// a sharp step, a pixel stands out.
const SHADE_FAR: u32 = 200;
/// Colour distance at which a pixel of a piece by the backdrop counts as all in front; closer
/// ones fade out.
const SOLID_FAR: u32 = 128;
/// The largest step (colour distance between neighbours) that still follows shading.
const STEP: u32 = 12;
/// A piece that stands out from the backdrop is the subject's when the subject's matte covers at
/// least this share (1/n) of it.
const COVER_SHARE: usize = 10;
/// How far (pixels) past a piece its soft rim reaches.
const RIM: usize = 2;

/// A plain backdrop: its colour, and each pixel's colour distance from it.
struct Backdrop {
    paper: [i32; 3],
    dist: Vec<u8>,
}

fn colour_distance(a: [i32; 3], b: [i32; 3]) -> u32 {
    let d2: i32 = (0..3).map(|c| (a[c] - b[c]).pow(2)).sum();
    ((d2 as f32 / 3.0).sqrt() as u32).min(255)
}

fn rgb(p: &[u8; 4]) -> [i32; 3] {
    [p[0] as i32, p[1] as i32, p[2] as i32]
}

impl Backdrop {
    /// The backdrop when most of the ring along the picture's edge has one colour (its median).
    fn find(rgba: &[u8], w: usize, h: usize) -> Option<Backdrop> {
        let t = (w.max(h) / RING_SHARE).max(2).min(w.min(h).div_ceil(2));
        let in_ring = |i: usize| {
            let (x, y) = (i % w, i / w);
            x < t || y < t || x + t >= w || y + t >= h
        };
        let px = rgba.as_chunks::<4>().0;
        let mut hist = [[0u32; 256]; 3];
        let mut ring = 0u32;
        for (_, p) in px.iter().enumerate().filter(|&(i, _)| in_ring(i)) {
            for (c, hc) in hist.iter_mut().enumerate() {
                hc[p[c] as usize] += 1;
            }
            ring += 1;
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
        let dist: Vec<u8> = px.iter().map(|p| colour_distance(rgb(p), paper) as u8).collect();
        let plain = dist.iter().enumerate().filter(|&(i, &d)| in_ring(i) && d as u32 <= PLAIN_NEAR).count();
        (plain * 100 >= ring as usize * PLAIN_PERCENT).then_some(Backdrop { paper, dist })
    }
}

/// On a plain backdrop (a product shot, an advert, a scan), grows the subject to the whole of
/// each piece that stands out from the backdrop and that the subject's matte covers a fair share
/// of: subject models judge such pictures as graphics and miss parts of what is in front (a card
/// held up to a phone). Things grow the same way, and things that come to share a piece become
/// one. Pieces the matte leaves alone (a headline, a logo) stay out, and so do gaps the matte
/// cuts inside its subject that show the backdrop, and what lies in `captions` (text on the
/// backdrop that touches the subject).
fn fill_on_backdrop(rgba: &[u8], w: usize, h: usize, backdrop: &Backdrop, captions: &[&Block], whole: &mut [u8], things: &mut Vec<Vec<u8>>) {
    let dist = &backdrop.dist;
    let px = rgba.as_chunks::<4>().0;
    // The backdrop: what is joined to the picture's edge without standing out.
    let mut front = vec![255u8; w * h];
    let mut todo: Vec<usize> = Vec::new();
    for y in 0..h {
        for x in 0..w {
            let i = y * w + x;
            if (x == 0 || y == 0 || x + 1 == w || y + 1 == h) && dist[i] as u32 <= BACKDROP_FAR {
                front[i] = 0;
                todo.push(i);
            }
        }
    }
    while let Some(i) = todo.pop() {
        let (x, y) = (i % w, i / w);
        let mut visit = |j: usize| {
            let d = dist[j] as u32;
            if front[j] != 0 && (d <= BACKDROP_FAR || (d <= SHADE_FAR && colour_distance(rgb(&px[i]), rgb(&px[j])) <= STEP)) {
                front[j] = 0;
                todo.push(j);
            }
        };
        if x > 0 {
            visit(i - 1);
        }
        if x + 1 < w {
            visit(i + 1);
        }
        if y > 0 {
            visit(i - w);
        }
        if y + 1 < h {
            visit(i + w);
        }
    }

    let (labels, stats) = label(&front, w, h, 127);
    let covered = |m: &[u8]| -> Vec<usize> {
        let mut n = vec![0usize; stats.len()];
        for (&l, &v) in labels.iter().zip(m) {
            if l > 0 && v > 127 {
                n[l as usize - 1] += 1;
            }
        }
        n
    };
    let keep: Vec<bool> = covered(whole).iter().zip(&stats).map(|(&c, (_, n))| c > 0 && c * COVER_SHARE >= *n).collect();
    if !keep.contains(&true) {
        return;
    }
    // The kept pieces: solid inside; within the edge's scale of the backdrop, and in a thin rim
    // past it, each pixel in front by how far its colour is from the backdrop's.
    let by: Vec<f32> = front.iter().map(|&v| (v == 0) as u8 as f32).collect();
    let mut by_backdrop = vec![0f32; w * h];
    let mut scratch = vec![0f32; w * h];
    box_mean(&by, w, h, (w.max(h) / RADIUS_SHARE).max(RIM), &mut scratch, &mut by_backdrop);
    // Gaps the platform cut inside its subject that show the backdrop (through a handle) stay.
    let open: Vec<u8> = whole.iter().map(|&v| if v <= 127 { 255 } else { 0 }).collect();
    let (gaps, gap_stats) = label(&open, w, h, 127);
    let enclosed: Vec<bool> = gap_stats.iter().map(|(b, _)| b.x0 > 0 && b.y0 > 0 && b.x1 + 1 < w && b.y1 + 1 < h).collect();
    let mut outside: Vec<bool> = gaps.iter().zip(dist).map(|(&g, &d)| g > 0 && enclosed[g as usize - 1] && d as u32 <= BACKDROP_FAR).collect();
    for c in captions {
        for y in c.bounds.y0..=c.bounds.y1 {
            outside[y * w + c.bounds.x0..=y * w + c.bounds.x1].fill(true);
        }
    }
    let fill = |pick: &[bool]| -> Vec<u8> {
        let solid: Vec<f32> = labels.iter().map(|&l| (l > 0 && pick[l as usize - 1]) as u8 as f32).collect();
        let mut near = vec![0f32; w * h];
        let mut scratch = vec![0f32; w * h];
        box_mean(&solid, w, h, RIM, &mut scratch, &mut near);
        let fade = |d: u8| ((d as u32).saturating_sub(PLAIN_NEAR) * 255 / (SOLID_FAR - PLAIN_NEAR)).min(255) as u8;
        (0..w * h)
            .map(|i| match (outside[i], solid[i] > 0.0, near[i] > 0.0) {
                (true, _, _) | (false, false, false) => 0,
                (false, true, _) if by_backdrop[i] <= 0.0 => 255,
                _ => fade(dist[i]),
            })
            .collect()
    };
    for (d, v) in whole.iter_mut().zip(fill(&keep)) {
        *d = (*d).max(v);
    }

    // Each thing takes the kept pieces it touches; things that touch the same piece join.
    let touches: Vec<Vec<bool>> = things.iter().map(|t| covered(t).iter().zip(&keep).map(|(&c, &k)| k && c > 0).collect()).collect();
    let mut groups: Vec<(Vec<usize>, Vec<bool>)> = Vec::new();
    for (i, own) in touches.into_iter().enumerate() {
        let mut merged = (vec![i], own);
        let mut g = 0;
        while g < groups.len() {
            if groups[g].1.iter().zip(&merged.1).any(|(&a, &b)| a && b) {
                let (members, pick) = groups.swap_remove(g);
                merged.0.extend(members);
                for (m, p) in merged.1.iter_mut().zip(pick) {
                    *m |= p;
                }
                g = 0;
            } else {
                g += 1;
            }
        }
        groups.push(merged);
    }
    groups.sort_by_key(|(members, _)| members.iter().copied().min());
    let old = std::mem::take(things);
    for (members, pick) in groups {
        let mut m = if pick.contains(&true) { fill(&pick) } else { vec![0u8; w * h] };
        for &k in &members {
            for (d, &v) in m.iter_mut().zip(&old[k]) {
                *d = (*d).max(v);
            }
        }
        things.push(m);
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
fn near_mask(whole: &[u8], w: usize, h: usize) -> Option<Vec<bool>> {
    let solid: Vec<f32> = whole.iter().map(|&v| (v > 127) as u8 as f32).collect();
    if !solid.contains(&1.0) {
        return None;
    }
    let mut grown = vec![0f32; w * h];
    let mut scratch = vec![0f32; w * h];
    box_mean(&solid, w, h, w.max(h) / NEAR_SHARE, &mut scratch, &mut grown);
    Some(grown.iter().map(|&v| v > 0.0).collect())
}

// MARK: - Text

/// The ink of one block of text: a matte over `bounds`; `lines` is where the platform found its
/// lines, `size` their letters' size (the smallest line's height) and `paper` the colour around
/// the first.
struct Block {
    bounds: Bounds,
    ink: Vec<u8>,
    lines: Bounds,
    size: usize,
    paper: [i32; 3],
}

impl Block {
    /// Whether any of the ink lies inside `near` (the picture's width `w`).
    fn meets(&self, near: &[bool], w: usize) -> bool {
        let bw = self.bounds.width();
        self.ink.chunks(bw).enumerate().any(|(j, row)| {
            let at = (self.bounds.y0 + j) * w + self.bounds.x0;
            row.iter().zip(&near[at..at + bw]).any(|(&v, &n)| v > 127 && n)
        })
    }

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
    // Lines of about the same size that come within half a line's height of each other form one
    // block (a paragraph); a headline and the small print beside it stay apart.
    let mut joined = true;
    while joined {
        joined = false;
        'outer: for i in 0..inks.len() {
            for j in i + 1..inks.len() {
                let (small, large) = (inks[i].size.min(inks[j].size), inks[i].size.max(inks[j].size));
                if large <= small * 2 && inks[i].lines.grown(small / 2, w, h).meets(&inks[j].lines) {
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
    let lines = Bounds { x0: a.lines.x0.min(b.lines.x0), y0: a.lines.y0.min(b.lines.y0), x1: a.lines.x1.max(b.lines.x1), y1: a.lines.y1.max(b.lines.y1) };
    Block { bounds, ink, lines, size: a.size.min(b.size), paper: a.paper }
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
    let mut ink: Vec<u8> = diff.iter().zip(&grown).map(|(&d, &g)| if g > 0.0 { (((d as i32 - lo) * 255) / (hi - lo)).clamp(0, 255) as u8 } else { 0 }).collect();
    fill_outlined(&mut ink, bw, bh, size);
    Some(Block { bounds: inner, ink, lines: *found, size, paper })
}

/// Outlined letters whose fill has the paper's colour (white letters with a black edge on white)
/// show only their outlines as ink. When most letters of a line hold paper inside them, the paper
/// each outline encloses directly is the letter's fill and becomes ink; what lies one level deeper
/// (inside an outlined "o") stays paper. In plain text only some letters (o, e, a) hold paper, and
/// it is left as it is. `ink` is `w` x `h`; letters smaller than `size` pixels are specks.
fn fill_outlined(ink: &mut [u8], w: usize, h: usize, size: usize) {
    // Regions: pieces of ink (8-connected) and of paper (4-connected).
    let mut region = vec![u32::MAX; w * h];
    let (mut inky, mut area): (Vec<bool>, Vec<usize>) = (Vec::new(), Vec::new());
    let mut todo: Vec<usize> = Vec::new();
    for start in 0..w * h {
        if region[start] != u32::MAX {
            continue;
        }
        let id = inky.len() as u32;
        let is_ink = ink[start] > 127;
        inky.push(is_ink);
        area.push(0);
        region[start] = id;
        todo.push(start);
        while let Some(i) = todo.pop() {
            area[id as usize] += 1;
            let (x, y) = ((i % w) as isize, (i / w) as isize);
            for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1)] {
                if !is_ink && dx != 0 && dy != 0 {
                    continue;
                }
                let (nx, ny) = (x + dx, y + dy);
                if nx < 0 || ny < 0 || nx >= w as isize || ny >= h as isize {
                    continue;
                }
                let j = ny as usize * w + nx as usize;
                if region[j] == u32::MAX && (ink[j] > 127) == is_ink {
                    region[j] = id;
                    todo.push(j);
                }
            }
        }
    }
    let mut edges: Vec<(u32, u32)> = Vec::new();
    for y in 0..h {
        for x in 0..w {
            let a = region[y * w + x];
            for j in [(x + 1 < w).then(|| y * w + x + 1), (y + 1 < h).then(|| (y + 1) * w + x)].into_iter().flatten() {
                let b = region[j];
                if a != b {
                    edges.push((a.min(b), a.max(b)));
                }
            }
        }
    }
    edges.sort_unstable();
    edges.dedup();
    let mut next: Vec<Vec<u32>> = vec![Vec::new(); inky.len()];
    for &(a, b) in &edges {
        next[a as usize].push(b);
        next[b as usize].push(a);
    }
    // Depth from the paper around the line: outlines 1, their fill 2, inner outlines 3, ...
    let mut depth = vec![u32::MAX; inky.len()];
    let mut queue = std::collections::VecDeque::new();
    for (i, &r) in region.iter().enumerate() {
        let (x, y) = (i % w, i / w);
        if (x == 0 || y == 0 || x + 1 == w || y + 1 == h) && !inky[r as usize] && depth[r as usize] == u32::MAX {
            depth[r as usize] = 0;
            queue.push_back(r);
        }
    }
    while let Some(r) = queue.pop_front() {
        for &n in &next[r as usize] {
            if depth[n as usize] == u32::MAX {
                depth[n as usize] = depth[r as usize] + 1;
                queue.push_back(n);
            }
        }
    }
    let letters: Vec<usize> = (0..inky.len()).filter(|&r| inky[r] && depth[r] == 1 && area[r] >= size.max(4)).collect();
    let holding = letters.iter().filter(|&&r| next[r].iter().any(|&n| depth[n as usize] == 2)).count();
    if letters.is_empty() || holding * 100 < letters.len() * OUTLINED_PERCENT {
        return;
    }
    for (v, &r) in ink.iter_mut().zip(&region) {
        if !inky[r as usize] && depth[r as usize] % 4 == 2 {
            *v = 255;
        }
    }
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
