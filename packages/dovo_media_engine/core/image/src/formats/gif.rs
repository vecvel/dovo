//! GIF reading: every frame, drawn on the canvas the way browsers show it.
//!
//! The canvas starts transparent; each frame's pixels (but its transparent index) are drawn into
//! its rectangle, clipped to the canvas, with the local palette or else the global one. After a
//! frame is shown, its disposal applies: keep it, clear its rectangle to transparent (the
//! background colour of the file is ignored, as browsers do), or put back what was under it.
//! Image data is variable-length LZW over 255-byte sub-blocks; a damaged frame draws the pixels
//! decoded before the damage.

use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef};

use crate::formats::{Decoded, Error, Flow};
use crate::metadata::Metadata;

/// Frames read at most.
const MAX_FRAMES: usize = 1 << 16;

/// What a frame's area becomes before the next frame is drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dispose {
    /// Left as drawn (disposal 0, "unspecified", and 1).
    Keep,
    /// Cleared to transparent.
    Background,
    /// Put back as it was before the frame.
    Previous,
}

/// A frame's graphic control and placement.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameInfo {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
    /// Hundredths of a second.
    pub delay_cs: u16,
    pub dispose: Dispose,
    pub transparent: Option<u8>,
    pub interlaced: bool,
}

/// The file's screen and animation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Info {
    pub width: u16,
    pub height: u16,
    /// Times the animation plays after the first (NETSCAPE2.0 extension; 0 forever), None when
    /// the file doesn't say (it plays once).
    pub loops: Option<u16>,
    pub metadata: Metadata,
}

/// The canvas after a frame was drawn.
#[derive(Clone, Debug)]
pub struct Frame<'a> {
    pub index: usize,
    pub info: FrameInfo,
    pub canvas: PictureRef<'a>,
}

/// Reads the bytes of a sub-block chain from `at`: calls `f` with each block's data, returns the
/// position after the terminator (or Truncated).
fn sub_blocks<'a>(d: &'a [u8], mut at: usize, mut f: impl FnMut(&'a [u8])) -> Result<usize, Error> {
    loop {
        let n = *d.get(at).ok_or(Error::Truncated)? as usize;
        at += 1;
        if n == 0 {
            return Ok(at);
        }
        let block = d.get(at..at + n).ok_or(Error::Truncated)?;
        f(block);
        at += n;
    }
}

/// LZW codes, least significant bit first, from a chain of sub-blocks.
struct Codes<'a> {
    blocks: Vec<&'a [u8]>,
    block: usize,
    pos: usize,
    buf: u32,
    count: u32,
}

impl Codes<'_> {
    #[inline]
    fn next(&mut self, size: u32) -> Option<u16> {
        while self.count < size {
            let b = loop {
                let blk = self.blocks.get(self.block)?;
                if let Some(&b) = blk.get(self.pos) {
                    self.pos += 1;
                    break b;
                }
                self.block += 1;
                self.pos = 0;
            };
            self.buf |= (b as u32) << self.count;
            self.count += 8;
        }
        let code = (self.buf & ((1 << size) - 1)) as u16;
        self.buf >>= size;
        self.count -= size;
        Some(code)
    }
}

/// Decodes LZW image data into `out` (one palette index a pixel): the count of pixels decoded,
/// and the damage if the data ended or broke before `out` was full.
fn lzw(min_size: u8, blocks: Vec<&[u8]>, out: &mut [u8]) -> (usize, Option<Error>) {
    if !(1..=11).contains(&min_size) {
        return (0, Some(Error::Invalid("code size")));
    }
    let clear = 1u16 << min_size;
    let end = clear + 1;
    // Each code: the code before its last byte, its last byte, its first byte and its length.
    let mut prefix = [0u16; 4096];
    let mut suffix = [0u8; 4096];
    let mut first = [0u8; 4096];
    let mut len = [0u16; 4096];
    for c in 0..clear {
        suffix[c as usize] = c as u8;
        first[c as usize] = c as u8;
        len[c as usize] = 1;
    }
    let mut codes = Codes { blocks, block: 0, pos: 0, buf: 0, count: 0 };
    let base_size = min_size as u32 + 1;
    let mut size = base_size;
    let mut next = end + 1;
    let mut prev: Option<u16> = None;
    let mut at = 0;
    let n = out.len();
    loop {
        if at >= n {
            return (at, None);
        }
        let Some(code) = codes.next(size) else { return (at, Some(Error::Truncated)) };
        if code == clear {
            size = base_size;
            next = end + 1;
            prev = None;
            continue;
        }
        if code == end {
            return (at, if at < n { Some(Error::Truncated) } else { None });
        }
        match prev {
            None if code < clear => {}
            Some(p) if code <= next && code < 4096 => {
                // A new entry: the previous code's string and the first byte of this one's (of
                // the previous code's own when this is the entry being made).
                if next < 4096 {
                    let byte = if code < next { first[code as usize] } else { first[p as usize] };
                    let i = next as usize;
                    prefix[i] = p;
                    suffix[i] = byte;
                    first[i] = first[p as usize];
                    len[i] = len[p as usize] + 1;
                    next += 1;
                } else if code == next {
                    return (at, Some(Error::Invalid("image data")));
                }
            }
            _ => return (at, Some(Error::Invalid("image data"))),
        }
        prev = Some(code);
        // Codes widen once the next entry needs the extra bit (checked after every code, the
        // first after a clear too, which only matters for 1-bit minimum sizes).
        if next >= 1 << size && size < 12 {
            size += 1;
        }
        // The code's bytes, written from the end back.
        let l = len[code as usize] as usize;
        let mut c = code;
        for k in (at..at + l).rev() {
            if k < n {
                out[k] = suffix[c as usize];
            }
            c = prefix[c as usize];
        }
        at = (at + l).min(n);
    }
}

struct Screen {
    width: usize,
    height: usize,
    global: Option<Vec<[u8; 4]>>,
}

fn palette(d: &[u8], size_bits: u8) -> Vec<[u8; 4]> {
    let n = 2usize << size_bits;
    let mut p = vec![[0, 0, 0, 255]; 256];
    for (e, rgb) in p.iter_mut().zip(d[..3 * n].as_chunks::<3>().0) {
        e[..3].copy_from_slice(rgb);
    }
    p
}

/// Reads the whole file: hands the canvas to `f` after each frame until it says stop.
fn walk(data: &[u8], limits: &Limits, mut f: impl FnMut(Frame<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    if data.len() < 13 || !(data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a")) {
        return Err(Error::Invalid("not a GIF file"));
    }
    let width = u16::from_le_bytes([data[6], data[7]]);
    let height = u16::from_le_bytes([data[8], data[9]]);
    let flags = data[10];
    let mut at = 13;
    let global = if flags & 0x80 != 0 {
        let n = 3 * (2usize << (flags & 7));
        let table = data.get(at..at + n).ok_or(Error::Truncated)?;
        at += n;
        Some(palette(table, flags & 7))
    } else {
        None
    };
    if width == 0 || height == 0 {
        return Err(Error::Invalid("screen size"));
    }
    let screen = Screen { width: width as usize, height: height as usize, global };
    let format = Format::new(Layout::Rgba, 8);
    let mut canvas = Picture::new(screen.width, screen.height, format, limits)?;
    let mut info = Info { width, height, loops: None, metadata: Metadata::default() };
    let mut gce: Option<(u16, Dispose, Option<u8>)> = None;
    let mut index_buf = Vec::new();
    let mut saved: Vec<u8> = Vec::new();
    let mut frames = 0;
    let mut damage = None;
    let mut stopped = false;
    loop {
        let Some(&kind) = data.get(at) else {
            damage = Some(Error::Truncated);
            break;
        };
        at += 1;
        match kind {
            0x3B => break,
            0x21 => {
                let label = *data.get(at).ok_or(Error::Truncated)?;
                at += 1;
                let start = at;
                let mut blocks: Vec<&[u8]> = Vec::new();
                at = match sub_blocks(data, at, |b| blocks.push(b)) {
                    Ok(a) => a,
                    Err(e) => {
                        damage = Some(e);
                        break;
                    }
                };
                match label {
                    0xF9 if blocks.first().is_some_and(|b| b.len() >= 4) => {
                        let b = blocks[0];
                        let dispose = match (b[0] >> 2) & 7 {
                            2 => Dispose::Background,
                            3 => Dispose::Previous,
                            _ => Dispose::Keep,
                        };
                        gce = Some((u16::from_le_bytes([b[1], b[2]]), dispose, (b[0] & 1 == 1).then_some(b[3])));
                    }
                    0xFF if blocks.first().is_some_and(|b| b.len() == 11) => {
                        let id = blocks[0];
                        if (id == b"NETSCAPE2.0" || id == b"ANIMEXTS1.0")
                            && let Some(sub) = blocks.get(1)
                            && sub.len() >= 3
                            && sub[0] == 1
                        {
                            info.loops = Some(u16::from_le_bytes([sub[1], sub[2]]));
                        } else if id == b"XMP DataXMP" {
                            // The packet is stored raw, its bytes read as sub-block lengths; it
                            // ends with a 258-byte "magic trailer" (0x01, 0xFF..0x00, 0x00).
                            let raw = &data[start + 12..at];
                            let packet = raw.len().checked_sub(258).map(|n| &raw[..n]);
                            if let Some(p) = packet
                                && info.metadata.xmp.is_none()
                            {
                                info.metadata.xmp = Some(p.to_vec());
                            }
                        } else if id == b"ICCRGBG1012" && info.metadata.icc.is_none() {
                            info.metadata.icc = Some(blocks[1..].concat());
                        }
                    }
                    _ => {}
                }
            }
            0x2C => {
                let d = data.get(at..at + 9).ok_or(Error::Truncated)?;
                at += 9;
                let fx = u16::from_le_bytes([d[0], d[1]]);
                let fy = u16::from_le_bytes([d[2], d[3]]);
                let fw = u16::from_le_bytes([d[4], d[5]]);
                let fh = u16::from_le_bytes([d[6], d[7]]);
                let flags = d[8];
                let local = if flags & 0x80 != 0 {
                    let n = 3 * (2usize << (flags & 7));
                    let Some(table) = data.get(at..at + n) else {
                        damage = Some(Error::Truncated);
                        break;
                    };
                    at += n;
                    Some(palette(table, flags & 7))
                } else {
                    None
                };
                let Some(&min_size) = data.get(at) else {
                    damage = Some(Error::Truncated);
                    break;
                };
                at += 1;
                let mut blocks: Vec<&[u8]> = Vec::new();
                let chain_end = sub_blocks(data, at, |b| blocks.push(b));
                let (delay_cs, dispose, transparent) = gce.take().unwrap_or((0, Dispose::Keep, None));
                let fi = FrameInfo { x: fx, y: fy, width: fw, height: fh, delay_cs, dispose, transparent, interlaced: flags & 0x40 != 0 };
                let pixels = fw as usize * fh as usize;
                if pixels as u64 > limits.max_pixels {
                    return Err(Error::TooLarge(dovo_base::pixels::PictureError::Size));
                }
                index_buf.clear();
                index_buf.resize(pixels, 0);
                let (decoded, lzw_damage) = lzw(min_size, blocks, &mut index_buf);
                let Some(pal) = local.as_ref().or(screen.global.as_ref()) else {
                    damage.get_or_insert(Error::Invalid("no colour table"));
                    if chain_end.is_err() {
                        break;
                    }
                    at = chain_end.unwrap_or(data.len());
                    continue;
                };
                // The visible part of the frame's rectangle.
                let (x0, y0) = (fx as usize, fy as usize);
                let x1 = (x0 + fw as usize).min(screen.width);
                let y1 = (y0 + fh as usize).min(screen.height);
                let visible = x0 < x1 && y0 < y1;
                if fi.dispose == Dispose::Previous && visible {
                    save(&canvas, x0, y0, x1, y1, &mut saved);
                }
                if visible {
                    draw(&mut canvas, &index_buf[..decoded], &fi, pal, (x0, y0, x1, y1));
                }
                let flow = f(Frame { index: frames, info: fi, canvas: canvas.view() });
                frames += 1;
                if let Some(e) = lzw_damage {
                    damage.get_or_insert(e);
                }
                match chain_end {
                    Ok(a) => at = a,
                    Err(e) => {
                        damage.get_or_insert(e);
                        break;
                    }
                }
                if flow == Flow::Stop || frames >= MAX_FRAMES {
                    stopped = true;
                    break;
                }
                if visible {
                    match fi.dispose {
                        Dispose::Keep => {}
                        Dispose::Background => fill(&mut canvas, x0, y0, x1, y1),
                        Dispose::Previous => restore(&mut canvas, x0, y0, x1, y1, &saved),
                    }
                }
            }
            _ => {
                damage = Some(Error::Invalid("block type"));
                break;
            }
        }
    }
    let _ = stopped;
    if frames == 0 {
        return Err(damage.unwrap_or(Error::Invalid("no frames")));
    }
    Ok((info, damage))
}

/// Draws a frame's decoded pixels (in file order: rows interlaced or not) into its rectangle.
fn draw(canvas: &mut Picture, indices: &[u8], fi: &FrameInfo, pal: &[[u8; 4]], (x0, y0, x1, y1): (usize, usize, usize, usize)) {
    let fw = fi.width as usize;
    let fh = fi.height as usize;
    let mut plane = canvas.plane_u8_mut(0).expect("8-bit canvas");
    let rows_done = indices.len() / fw.max(1);
    let partial = indices.len() % fw.max(1);
    // Interlaced rows come in four passes: every 8th from 0, every 8th from 4, every 4th from 2,
    // every 2nd from 1.
    let mut order = Vec::new();
    if fi.interlaced {
        for (start, step) in [(0, 8), (4, 8), (2, 4), (1, 2)] {
            order.extend((start..fh).step_by(step));
        }
    }
    for (k, src_row) in indices.chunks(fw.max(1)).enumerate() {
        let _ = (rows_done, partial);
        let ry = if fi.interlaced { order[k] } else { k };
        let y = y0 + ry;
        if y >= y1 {
            continue;
        }
        let row = plane.row_mut(y);
        let cols = (x1 - x0).min(src_row.len());
        for (x, &i) in src_row[..cols].iter().enumerate() {
            if fi.transparent == Some(i) {
                continue;
            }
            let at = (x0 + x) * 4;
            row[at..at + 4].copy_from_slice(&pal[i as usize]);
        }
    }
}

fn save(canvas: &Picture, x0: usize, y0: usize, x1: usize, y1: usize, saved: &mut Vec<u8>) {
    let plane = canvas.plane_u8(0).expect("8-bit canvas");
    saved.clear();
    for y in y0..y1 {
        saved.extend_from_slice(&plane.row(y)[x0 * 4..x1 * 4]);
    }
}

fn restore(canvas: &mut Picture, x0: usize, y0: usize, x1: usize, y1: usize, saved: &[u8]) {
    let mut plane = canvas.plane_u8_mut(0).expect("8-bit canvas");
    let w = (x1 - x0) * 4;
    for (y, src) in (y0..y1).zip(saved.chunks_exact(w)) {
        plane.row_mut(y)[x0 * 4..x1 * 4].copy_from_slice(src);
    }
}

fn fill(canvas: &mut Picture, x0: usize, y0: usize, x1: usize, y1: usize) {
    let mut plane = canvas.plane_u8_mut(0).expect("8-bit canvas");
    for y in y0..y1 {
        plane.row_mut(y)[x0 * 4..x1 * 4].fill(0);
    }
}

/// The first frame on its canvas (RGBA).
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    let mut first = None;
    let (info, damage) = walk(data, limits, |f| {
        first = Some(f.canvas.to_picture());
        Flow::Stop
    })?;
    Ok(Decoded { picture: first.expect("one frame"), metadata: info.metadata, damage })
}

/// Every frame drawn on the canvas (RGBA), in order, until `f` says stop.
pub fn read_frames(data: &[u8], limits: &Limits, f: impl FnMut(Frame<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    walk(data, limits, f)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A minimal LZW encoder (clear code first, no table reuse beyond growing) for tests.
    fn encode(min: u8, pixels: &[u8]) -> Vec<u8> {
        let clear = 1u32 << min;
        let mut out = Vec::new();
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
        let mut dict: std::collections::HashMap<(u32, u8), u32> = std::collections::HashMap::new();
        let mut size = min as u32 + 1;
        let mut next = clear + 2;
        put(clear, size, &mut out);
        let mut cur: Option<u32> = None;
        for &p in pixels {
            match cur {
                None => cur = Some(p as u32),
                Some(c) => {
                    if let Some(&code) = dict.get(&(c, p)) {
                        cur = Some(code);
                    } else {
                        put(c, size, &mut out);
                        if next < 4096 {
                            dict.insert((c, p), next);
                            next += 1;
                            if next > (1 << size) && size < 12 {
                                size += 1;
                            }
                        }
                        cur = Some(p as u32);
                    }
                }
            }
        }
        if let Some(c) = cur {
            put(c, size, &mut out);
        }
        put(clear + 1, size, &mut out);
        if nbits > 0 {
            out.push(acc as u8);
        }
        out
    }

    fn blocks(data: &[u8]) -> Vec<u8> {
        let mut v = Vec::new();
        for c in data.chunks(255) {
            v.push(c.len() as u8);
            v.extend_from_slice(c);
        }
        v.push(0);
        v
    }

    #[test]
    fn lzw_round_trips() {
        let mut seed = 1u32;
        for (min, n) in [(2u8, 10usize), (2, 5000), (8, 70_000), (4, 30_000), (1, 999)] {
            let pixels: Vec<u8> = (0..n)
                .map(|i| {
                    seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
                    let v = if i % 7 < 4 { (i / 13) as u32 } else { seed >> 16 };
                    (v % (1 << min)) as u8
                })
                .collect();
            let z = encode(min, &pixels);
            let mut out = vec![0u8; n];
            let pieces: Vec<&[u8]> = z.chunks(255).collect();
            assert_eq!(lzw(min, pieces, &mut out), (n, None), "min {min} n {n}");
            assert_eq!(out, pixels);
            // Cut short: the pixels before the cut, and damage.
            let cut: Vec<&[u8]> = vec![&z[..z.len() / 2]];
            let (got, damage) = lzw(min, cut, &mut out);
            assert!(got < n && damage == Some(Error::Truncated));
        }
    }

    /// A GIF of `frames`: (x, y, w, h, dispose, transparent, interlaced, indices).
    #[allow(clippy::type_complexity)]
    fn gif(w: u16, h: u16, frames: &[(u16, u16, u16, u16, u8, Option<u8>, bool, Vec<u8>)]) -> Vec<u8> {
        let mut v = b"GIF89a".to_vec();
        v.extend_from_slice(&w.to_le_bytes());
        v.extend_from_slice(&h.to_le_bytes());
        v.extend_from_slice(&[0x81, 0, 0]);
        // Palette: 0 red, 1 green, 2 blue, 3 white.
        v.extend_from_slice(&[255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]);
        v.extend_from_slice(&[0x21, 0xFF, 11]);
        v.extend_from_slice(b"NETSCAPE2.0");
        v.extend_from_slice(&[3, 1, 0, 0, 0]);
        for (x, y, fw, fh, dispose, t, interlaced, px) in frames {
            v.extend_from_slice(&[0x21, 0xF9, 4, (dispose << 2) | t.is_some() as u8, 10, 0, t.unwrap_or(0), 0]);
            v.push(0x2C);
            for n in [x, y, fw, fh] {
                v.extend_from_slice(&n.to_le_bytes());
            }
            v.push(if *interlaced { 0x40 } else { 0 });
            v.push(2);
            let mut stored = px.clone();
            if *interlaced {
                let fw = *fw as usize;
                let mut order = Vec::new();
                for (s, step) in [(0, 8), (4, 8), (2, 4), (1, 2)] {
                    order.extend((s..*fh as usize).step_by(step));
                }
                stored = order.iter().flat_map(|&r| px[r * fw..(r + 1) * fw].to_vec()).collect();
            }
            v.extend_from_slice(&blocks(&encode(2, &stored)));
        }
        v.push(0x3B);
        v
    }

    fn at(p: &PictureRef<'_>, x: usize, y: usize) -> [u8; 4] {
        p.plane_u8(0).unwrap().row(y)[x * 4..x * 4 + 4].try_into().unwrap()
    }

    #[test]
    fn frames_and_disposal() {
        const R: [u8; 4] = [255, 0, 0, 255];
        const G: [u8; 4] = [0, 255, 0, 255];
        const B: [u8; 4] = [0, 0, 255, 255];
        const T: [u8; 4] = [0, 0, 0, 0];
        let full = |i: u8| vec![i; 16];
        let file = gif(
            4,
            4,
            &[
                (0, 0, 4, 4, 1, None, false, full(0)),
                // Green 2x2 at (1,1), then cleared.
                (1, 1, 2, 2, 2, None, false, vec![1; 4]),
                // Blue column at x 3, restored afterwards; one transparent pixel.
                (3, 0, 1, 4, 3, Some(3), false, vec![2, 3, 2, 2]),
                // Interlaced 1x10 frame clipped to the canvas: rows 0-3 visible.
                (0, 0, 1, 10, 1, None, true, vec![0, 1, 2, 0, 1, 2, 0, 1, 2, 0]),
            ],
        );
        let mut seen = Vec::new();
        let (info, damage) = read_frames(&file, &Limits::DEFAULT, |f| {
            let c = &f.canvas;
            seen.push((f.info.delay_cs, f.info.dispose, at(c, 0, 0), at(c, 1, 1), at(c, 3, 0), at(c, 3, 1), at(c, 0, 1), at(c, 0, 2)));
            Flow::Continue
        })
        .unwrap();
        assert_eq!((info.width, info.height, info.loops, damage), (4, 4, Some(0), None));
        assert_eq!(
            seen,
            vec![
                (10, Dispose::Keep, R, R, R, R, R, R),
                (10, Dispose::Background, R, G, R, R, R, R),
                (10, Dispose::Previous, R, T, B, R, R, R),
                (10, Dispose::Keep, R, T, R, R, G, B),
            ]
        );
        let first = read(&file, &Limits::DEFAULT).unwrap();
        assert_eq!(at(&first.picture.view(), 2, 2), R);
        // Damaged anywhere: never a panic.
        for cut in 0..file.len() {
            let _ = read_frames(&file[..cut], &Limits::DEFAULT, |_| Flow::Continue);
        }
        let _ = T;
    }
}
