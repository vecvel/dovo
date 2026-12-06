//! Writing GIF files, still or animated, a frame at a time.
//!
//! Each frame is quantised to its own palette (up to 256 colours, one kept for transparency
//! when the frame needs it) and drawn only where it differs from what is already shown: the
//! frame's rectangle is cut to the pixels that changed, and pixels inside it that didn't change
//! are written transparent so the previous frame shows through (which compresses well and keeps
//! static areas from flickering with new dithering). Pixels are transparent where alpha is
//! under half. When a pixel turns transparent, the frame before is cleared after showing
//! (disposal to background) over a rectangle grown to cover it; that frame is held back until
//! the next one is known, which also lets a frame that changes nothing extend the one before.
//! Image data is LZW-compressed, the table reset when its 4096 codes are used up.

use dovo_base::pixels::{Limits, PictureRef};

use super::Dispose;
use crate::color::quantize::{Dither, Nearest, Options as Quantize, palette, remap_where};
use crate::formats::Error;

/// Writer settings.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Options {
    /// Most colours a frame, 2 to 256.
    pub colours: usize,
    pub dither: Dither,
    /// Times the animation plays after the first (0: forever), or None to play once (no loop
    /// extension written).
    pub loops: Option<u16>,
}

impl Default for Options {
    fn default() -> Options {
        Options { colours: 256, dither: Dither::FloydSteinberg, loops: Some(0) }
    }
}

/// A frame quantised and placed, written when the next frame is known.
struct Pending {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    /// Indices of the rectangle, `transparent` where nothing is drawn.
    indices: Vec<u8>,
    palette: Vec<[u8; 3]>,
    transparent: Option<u8>,
    delay_cs: u16,
    dispose: Dispose,
}

/// A GIF being written: add frames, then finish.
pub struct Writer {
    out: Vec<u8>,
    width: usize,
    height: usize,
    options: Options,
    /// What a viewer shows now: RGB with alpha 0 or 255.
    shown: Vec<[u8; 4]>,
    /// The source pixels of what is shown (alpha 0 where nothing was drawn or it was cleared).
    source: Vec<[u8; 4]>,
    pending: Option<Pending>,
    frames: usize,
}

/// Frames a file holds at most.
const MAX_FRAMES: usize = 1 << 16;

impl Writer {
    /// A writer for a `width × height` canvas.
    pub fn new(width: usize, height: usize, options: Options, limits: &Limits) -> Result<Writer, Error> {
        if width == 0 || height == 0 || width > u16::MAX as usize || height > u16::MAX as usize {
            return Err(Error::Invalid("size"));
        }
        limits.check(width, height, dovo_base::pixels::Format::new(dovo_base::pixels::Layout::Rgba, 16))?;
        let mut out = b"GIF89a".to_vec();
        out.extend_from_slice(&(width as u16).to_le_bytes());
        out.extend_from_slice(&(height as u16).to_le_bytes());
        // No global palette; every frame brings its own.
        out.extend_from_slice(&[0, 0, 0]);
        if let Some(n) = options.loops {
            out.extend_from_slice(&[0x21, 0xFF, 11]);
            out.extend_from_slice(b"NETSCAPE2.0");
            out.extend_from_slice(&[3, 1]);
            out.extend_from_slice(&n.to_le_bytes());
            out.push(0);
        }
        Ok(Writer { out, width, height, options, shown: vec![[0; 4]; width * height], source: vec![[0; 4]; width * height], pending: None, frames: 0 })
    }

    /// Adds a frame the size of the canvas (gray or RGB, any depth), shown for `delay_cs`
    /// hundredths of a second.
    pub fn add(&mut self, picture: &PictureRef<'_>, delay_cs: u16) -> Result<(), Error> {
        if (picture.width, picture.height) != (self.width, self.height) {
            return Err(Error::Invalid("frame size"));
        }
        if self.frames >= MAX_FRAMES {
            return Err(Error::Unsupported("more than 65536 frames"));
        }
        let mut target = crate::raster::rgba8(picture)?;
        for px in &mut target {
            *px = if px[3] < 128 { [0; 4] } else { [px[0], px[1], px[2], 255] };
        }
        let w = self.width;
        // Pixels to clear: transparent now, something shown.
        let clear = bounds(w, self.height, |i| target[i][3] == 0 && self.shown[i][3] != 0);
        if let Some(c) = clear {
            let p = self.pending.as_mut().ok_or(Error::Invalid("nothing to clear"))?;
            // The frame before clears its rectangle, grown to cover every pixel to clear.
            let x0 = p.x.min(c.0);
            let y0 = p.y.min(c.1);
            let x1 = (p.x + p.width).max(c.2);
            let y1 = (p.y + p.height).max(c.3);
            if (x0, y0, x1, y1) != (p.x, p.y, p.x + p.width, p.y + p.height) {
                grow(p, x0, y0, x1 - x0, y1 - y0);
            }
            p.dispose = Dispose::Background;
            for y in y0..y1 {
                for i in y * w + x0..y * w + x1 {
                    self.shown[i] = [0; 4];
                    self.source[i] = [0; 4];
                }
            }
        }
        // Pixels to draw: opaque and not already showing this source pixel.
        let draws = |i: usize| target[i][3] != 0 && (self.shown[i][3] == 0 || self.source[i] != target[i]);
        let Some((x0, y0, x1, y1)) = bounds(w, self.height, draws) else {
            match &mut self.pending {
                // Nothing changes: the frame before stays up longer.
                Some(p) if clear.is_none() => p.delay_cs = p.delay_cs.saturating_add(delay_cs),
                _ => {
                    // An empty first frame, or one that only clears (the frame before clears
                    // as it goes): one transparent pixel.
                    self.flush();
                    self.pending = Some(Pending {
                        x: 0,
                        y: 0,
                        width: 1,
                        height: 1,
                        indices: vec![0],
                        palette: vec![[0; 3]],
                        transparent: Some(0),
                        delay_cs,
                        dispose: Dispose::Keep,
                    });
                    self.frames += 1;
                }
            }
            return Ok(());
        };
        let (fw, fh) = (x1 - x0, y1 - y0);
        let mut region = Vec::with_capacity(fw * fh);
        let mut drawn = Vec::with_capacity(fw * fh);
        for y in y0..y1 {
            let row = y * w + x0..y * w + x1;
            region.extend_from_slice(&target[row.clone()]);
            drawn.extend(row.map(draws));
        }
        let needs_transparent = drawn.iter().any(|&d| !d);
        let colours: Vec<[u8; 4]> = region.iter().zip(&drawn).filter(|(_, d)| **d).map(|(p, _)| *p).collect();
        let pal = palette(&colours, Quantize { colours: self.options.colours.clamp(2, 256) - needs_transparent as usize, passes: 10 });
        // Undrawn pixels keep what is shown: they carry no dithering error.
        let mut indices = remap_where(&region, fw, &pal, self.options.dither, Some(&drawn));
        let transparent = needs_transparent.then_some(pal.colours.len() as u8);
        for (k, (idx, &d)) in indices.iter_mut().zip(&drawn).enumerate() {
            let i = (y0 + k / fw) * w + x0 + k % fw;
            if d {
                let c = pal.colours[*idx as usize];
                self.shown[i] = [c[0], c[1], c[2], 255];
                self.source[i] = target[i];
            } else if let Some(t) = transparent {
                *idx = t;
            }
        }
        let mut rgb: Vec<[u8; 3]> = pal.colours.iter().map(|c| [c[0], c[1], c[2]]).collect();
        if transparent.is_some() {
            rgb.push([0; 3]);
        }
        self.flush();
        self.pending = Some(Pending { x: x0, y: y0, width: fw, height: fh, indices, palette: rgb, transparent, delay_cs, dispose: Dispose::Keep });
        self.frames += 1;
        Ok(())
    }

    /// Writes the frame held back.
    fn flush(&mut self) {
        let Some(p) = self.pending.take() else { return };
        let disposal = match p.dispose {
            Dispose::Keep => 1,
            Dispose::Background => 2,
            Dispose::Previous => 3,
        };
        let out = &mut self.out;
        out.extend_from_slice(&[0x21, 0xF9, 4, disposal << 2 | p.transparent.is_some() as u8]);
        out.extend_from_slice(&p.delay_cs.to_le_bytes());
        out.extend_from_slice(&[p.transparent.unwrap_or(0), 0]);
        out.push(0x2C);
        for v in [p.x, p.y, p.width, p.height] {
            out.extend_from_slice(&(v as u16).to_le_bytes());
        }
        // Local palette of 2^bits entries.
        let bits = (usize::BITS - (p.palette.len().max(2) - 1).leading_zeros()) as u8;
        out.push(0x80 | (bits - 1));
        for k in 0..1usize << bits {
            out.extend_from_slice(&p.palette.get(k).copied().unwrap_or([0; 3]));
        }
        let min = bits.max(2);
        out.push(min);
        let data = lzw(min, &p.indices);
        for block in data.chunks(255) {
            out.push(block.len() as u8);
            out.extend_from_slice(block);
        }
        out.push(0);
    }

    /// The finished file.
    pub fn finish(mut self) -> Result<Vec<u8>, Error> {
        if self.frames == 0 {
            return Err(Error::Invalid("no frames"));
        }
        self.flush();
        self.out.push(0x3B);
        Ok(self.out)
    }
}

/// A still picture as a GIF.
pub fn write(picture: &PictureRef<'_>, options: &Options, limits: &Limits) -> Result<Vec<u8>, Error> {
    let mut w = Writer::new(picture.width, picture.height, Options { loops: None, ..*options }, limits)?;
    w.add(picture, 0)?;
    w.finish()
}

/// Bounds `(x0, y0, x1, y1)` of the pixels `f` picks.
fn bounds(w: usize, h: usize, f: impl Fn(usize) -> bool) -> Option<(usize, usize, usize, usize)> {
    let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
    for y in 0..h {
        let row = y * w;
        let Some(first) = (0..w).find(|&x| f(row + x)) else { continue };
        let last = (first..w).rev().find(|&x| f(row + x)).unwrap_or(first);
        x0 = x0.min(first);
        x1 = x1.max(last + 1);
        y0 = y0.min(y);
        y1 = y + 1;
    }
    (x1 > 0).then_some((x0, y0, x1, y1))
}

/// Grows a frame's rectangle, the new pixels drawn transparent.
fn grow(p: &mut Pending, x: usize, y: usize, width: usize, height: usize) {
    let t = match p.transparent {
        Some(t) => t,
        None => {
            // A palette entry for transparency: a free one, else the nearest pair merged.
            if p.palette.len() < 256 {
                p.palette.push([0; 3]);
                (p.palette.len() - 1) as u8
            } else {
                let (keep, gone) = closest_pair(&p.palette);
                p.indices.iter_mut().filter(|i| **i == gone).for_each(|i| *i = keep);
                gone
            }
        }
    };
    p.transparent = Some(t);
    let mut indices = vec![t; width * height];
    for r in 0..p.height {
        let at = (p.y + r - y) * width + p.x - x;
        indices[at..at + p.width].copy_from_slice(&p.indices[r * p.width..(r + 1) * p.width]);
    }
    (p.x, p.y, p.width, p.height, p.indices) = (x, y, width, height, indices);
}

/// The two closest palette entries `(kept, freed)`.
fn closest_pair(palette: &[[u8; 3]]) -> (u8, u8) {
    let rgba: Vec<[u8; 4]> = palette.iter().map(|c| [c[0], c[1], c[2], 255]).collect();
    let mut best = (u32::MAX, 0, 1);
    for (i, a) in rgba.iter().enumerate() {
        let others: Vec<[u8; 4]> = rgba.iter().enumerate().filter(|&(j, _)| j != i).map(|(_, c)| *c).collect();
        let mut hint = usize::MAX;
        let (j, _) = Nearest::new(&others).find_from(&[a[0] as f32, a[1] as f32, a[2] as f32, 255.0], &mut hint);
        let j = if (j as usize) < i { j as usize } else { j as usize + 1 };
        let d: u32 = (0..3).map(|c| (a[c] as i32 - rgba[j][c] as i32).pow(2) as u32).sum();
        if d < best.0 {
            best = (d, j, i);
        }
    }
    (best.1 as u8, best.2 as u8)
}

/// Variable-length LZW of `indices` with `min` bits a pixel, least significant bit first.
pub(super) fn lzw(min: u8, indices: &[u8]) -> Vec<u8> {
    let clear = 1u32 << min;
    let end = clear + 1;
    let mut out = Vec::with_capacity(indices.len() / 2 + 16);
    let (mut acc, mut nbits) = (0u64, 0u32);
    let mut put = |code: u32, size: u32, out: &mut Vec<u8>| {
        acc |= (code as u64) << nbits;
        nbits += size;
        while nbits >= 8 {
            out.push(acc as u8);
            acc >>= 8;
            nbits -= 8;
        }
    };
    // (prefix code << 8 | byte) → code, open addressing over 8192 slots; a generation stamp
    // empties the table at each reset.
    const SLOTS: usize = 8192;
    let mut keys = vec![0u32; SLOTS];
    let mut codes = vec![0u16; SLOTS];
    let mut stamp = vec![0u16; SLOTS];
    let mut generation = 1u16;
    let mut size = min as u32 + 1;
    let mut next = end + 1;
    put(clear, size, &mut out);
    let Some((&first, rest)) = indices.split_first() else {
        put(end, size, &mut out);
        if nbits > 0 {
            out.push(acc as u8);
        }
        return out;
    };
    let mut cur = first as u32;
    for &b in rest {
        let key = cur << 8 | b as u32;
        let mut slot = (key.wrapping_mul(0x9e37_79b1) >> 19) as usize;
        let found = loop {
            if stamp[slot] != generation {
                break None;
            }
            if keys[slot] == key {
                break Some(codes[slot]);
            }
            slot = (slot + 1) & (SLOTS - 1);
        };
        if let Some(code) = found {
            cur = code as u32;
            continue;
        }
        put(cur, size, &mut out);
        if next < 4095 {
            (keys[slot], codes[slot], stamp[slot]) = (key, next as u16, generation);
            next += 1;
            if next > 1 << size && size < 12 {
                size += 1;
            }
        } else {
            put(clear, size, &mut out);
            size = min as u32 + 1;
            next = end + 1;
            generation = generation.wrapping_add(1);
            if generation == 0 {
                stamp.iter_mut().for_each(|s| *s = 0);
                generation = 1;
            }
        }
        cur = b as u32;
    }
    put(cur, size, &mut out);
    put(end, size, &mut out);
    if nbits > 0 {
        out.push(acc as u8);
    }
    out
}

#[cfg(test)]
mod tests {
    use dovo_base::pixels::{Format, Layout, Picture};

    use super::*;
    use crate::formats::Flow;

    fn frames_of(file: &[u8]) -> Vec<Vec<u8>> {
        let mut v = Vec::new();
        super::super::read_frames(file, &Limits::DEFAULT, |f| {
            v.push(f.canvas.plane_u8(0).unwrap().rows().flatten().copied().collect());
            Flow::Continue
        })
        .unwrap();
        v
    }

    #[test]
    fn few_colours_round_trip_exactly_with_cropping_and_clearing() {
        let (w, h) = (24, 16);
        let colour = |x: usize, y: usize, t: usize| -> [u8; 4] {
            if (x + t) % 9 < 2 && y > 3 {
                return [0, 0, 0, 0];
            }
            let k = ((x / 4 + y / 4 + t * (x > 12) as usize) % 5) as u8;
            [k * 50, 255 - k * 40, k.wrapping_mul(90), 255]
        };
        let pictures: Vec<Picture> = (0..6)
            .map(|t| {
                let t = if t == 3 { 2 } else { t };
                let d = (0..w * h).flat_map(|i| colour(i % w, i / w, t)).collect();
                Picture::from_u8(w, h, Format::new(Layout::Rgba, 8), d).unwrap()
            })
            .collect();
        let mut wr = Writer::new(w, h, Options { dither: Dither::None, ..Options::default() }, &Limits::DEFAULT).unwrap();
        for p in &pictures {
            wr.add(&p.view(), 7).unwrap();
        }
        let file = wr.finish().unwrap();
        let got = frames_of(&file);
        // Frame 3 repeats frame 2: merged into it.
        assert_eq!(got.len(), 5);
        let expect: Vec<Vec<u8>> = [0, 1, 2, 4, 5].iter().map(|&t| pictures[t].plane_u8(0).unwrap().rows().flatten().copied().collect()).collect();
        for (k, (g, e)) in got.iter().zip(&expect).enumerate() {
            assert_eq!(g, e, "frame {k}");
        }
        let mut delays = Vec::new();
        super::super::read_frames(&file, &Limits::DEFAULT, |f| {
            delays.push(f.info.delay_cs);
            Flow::Continue
        })
        .unwrap();
        assert_eq!(delays, [7, 7, 14, 7, 7]);
    }

    #[test]
    fn a_frame_that_only_clears_is_shown() {
        let (w, h) = (6, 4);
        let solid = |c: [u8; 4]| Picture::from_u8(w, h, Format::new(Layout::Rgba, 8), c.repeat(w * h)).unwrap();
        let (red, clear) = (solid([255, 0, 0, 255]), solid([0; 4]));
        let mut wr = Writer::new(w, h, Options::default(), &Limits::DEFAULT).unwrap();
        for p in [&red, &clear, &red] {
            wr.add(&p.view(), 5).unwrap();
        }
        let got = frames_of(&wr.finish().unwrap());
        let rows = |p: &Picture| -> Vec<u8> { p.plane_u8(0).unwrap().rows().flatten().copied().collect() };
        assert_eq!(got, [rows(&red), rows(&clear), rows(&red)]);
    }

    #[test]
    fn lzw_round_trips_through_the_reader() {
        let mut seed = 1u32;
        for (min, n) in [(2u8, 10usize), (2, 5000), (8, 70_000), (4, 30_000), (2, 1), (8, 0)] {
            let pixels: Vec<u8> = (0..n)
                .map(|i| {
                    seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
                    let v = if i % 7 < 4 { (i / 13) as u32 } else { seed >> 16 };
                    (v % (1 << min)) as u8
                })
                .collect();
            let z = lzw(min, &pixels);
            let mut out = vec![0u8; n];
            assert_eq!(super::super::lzw(min, z.chunks(255).collect(), &mut out), (n, None), "min {min} n {n}");
            assert_eq!(out, pixels);
        }
    }

    #[test]
    fn photos_quantise_close() {
        let (w, h) = (64, 48);
        let d: Vec<u8> = (0..w * h).flat_map(|i| [((i % w) * 4) as u8, ((i / w) * 5) as u8, ((i % w + i / w) * 2) as u8]).collect();
        let p = Picture::from_u8(w, h, Format::new(Layout::Rgb, 8), d.clone()).unwrap();
        let file = write(&p.view(), &Options::default(), &Limits::DEFAULT).unwrap();
        let got = frames_of(&file);
        assert_eq!(got.len(), 1);
        let err: f64 = got[0]
            .as_chunks::<4>()
            .0
            .iter()
            .zip(d.as_chunks::<3>().0)
            .map(|(a, b)| (0..3).map(|c| (a[c] as f64 - b[c] as f64).powi(2)).sum::<f64>())
            .sum::<f64>();
        let psnr = 10.0 * (255.0f64 * 255.0 / (err / (w * h * 3) as f64)).log10();
        assert!(psnr > 35.0, "{psnr}");
        assert!(got[0].as_chunks::<4>().0.iter().all(|p| p[3] == 255));
    }
}
