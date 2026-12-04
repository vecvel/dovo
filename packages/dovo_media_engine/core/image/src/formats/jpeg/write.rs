//! Writing JPEG files: baseline or progressive, 4:4:4, 4:2:2 or 4:2:0 chroma, the standard
//! quantisation tables scaled by a 1-100 quality, Huffman tables optimised for the picture (or
//! the standard ones), and an optional perceptual tuning that spends fewer bits where the eye
//! won't miss them.

use dovo_base::pixels::{Layout, PictureRef};

use super::fdct::fdct;
use super::tables::{CHROMA_QUANT, HuffmanSpec, LUMA_QUANT, ZIGZAG, standard};
use super::trellis::{self, Rates};
use crate::formats::Error;
use crate::metadata::{Keep, Metadata};

/// Chroma resolution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Subsampling {
    /// Full resolution.
    S444,
    /// Half width.
    S422,
    /// Half width and half height (smallest files; what cameras write).
    S420,
}

/// How coefficients are chosen.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tuning {
    /// Each coefficient rounded to its nearest step, as every encoder does.
    Standard,
    /// Coefficients chosen for the fewest bits at a given visible error (rate-distortion
    /// optimised): smaller files at the same measured quality, slower to write.
    Perceptual,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Options {
    /// 1 (smallest) to 100 (best).
    pub quality: u8,
    pub subsampling: Subsampling,
    /// Progressive: shows coarse-to-fine while loading, and usually a few percent smaller.
    pub progressive: bool,
    /// Huffman tables built for the picture (always for progressive files).
    pub optimize: bool,
    pub tuning: Tuning,
    /// Which metadata the file keeps.
    pub keep: Keep,
}

impl Default for Options {
    fn default() -> Options {
        Options { quality: 90, subsampling: Subsampling::S420, progressive: false, optimize: true, tuning: Tuning::Standard, keep: Keep::All }
    }
}

/// The quantisation table of `base` at `quality`, on the usual scale (50 gives the standard's
/// tables, 100 all ones), limited to 8-bit entries.
pub fn scaled_table(base: &[u16; 64], quality: u8) -> [u16; 64] {
    let q = quality.clamp(1, 100) as u32;
    let scale = if q < 50 { 5000 / q } else { 200 - 2 * q };
    base.map(|b| ((b as u32 * scale + 50) / 100).clamp(1, 255) as u16)
}

/// One component being written.
struct Comp {
    id: u8,
    h: usize,
    v: usize,
    /// Table slot: 0 luma, 1 chroma.
    slot: usize,
    /// Blocks stored across and down (the MCU grid) and those holding samples.
    bw: usize,
    bh: usize,
    wb: usize,
    hb: usize,
    blocks: Vec<[i16; 64]>,
}

impl Comp {
    fn block(&self, bx: usize, by: usize) -> &[i16; 64] {
        &self.blocks[by * self.bw + bx]
    }
}

/// Converts the picture to component samples, transforms and quantises every block.
fn transform(p: &PictureRef<'_>, comps: &mut [Comp], quant: &[[u16; 64]; 2], rates: Option<&[Rates; 2]>, hmax: usize, vmax: usize) {
    let (w, h) = (p.width, p.height);
    let layout = p.format.layout;
    let plane = p.plane_u8(0).expect("8-bit picture");
    let ch = layout.channels();
    let gray = comps.len() == 1;
    let (mcus_x, mcus_y) = (comps[0].bw / comps[0].h, comps[0].bh / comps[0].v);
    let full_w = mcus_x * hmax * 8;
    // Full-resolution Y, Cb, Cr rows of one MCU row, edges repeated.
    let rows = vmax * 8;
    let mut full: Vec<Vec<i32>> = (0..comps.len()).map(|_| vec![0; full_w * rows]).collect();
    let (ri, bi) = match layout {
        Layout::Bgr | Layout::Bgra => (2, 0),
        _ => (0, 2),
    };
    let mut block = [0i32; 64];
    for my in 0..mcus_y {
        for r in 0..rows {
            let y = (my * rows + r).min(h - 1);
            let src = plane.row(y);
            for x in 0..full_w {
                let px = &src[x.min(w - 1) * ch..];
                let at = r * full_w + x;
                if gray {
                    full[0][at] = px[0] as i32;
                } else {
                    let (r_, g, b) = (px[ri] as i32, px[1] as i32, px[bi] as i32);
                    full[0][at] = (19595 * r_ + 38470 * g + 7471 * b + 32768) >> 16;
                    full[1][at] = (-11059 * r_ - 21709 * g + 32768 * b + (128 << 16) + 32767) >> 16;
                    full[2][at] = (32768 * r_ - 27439 * g - 5329 * b + (128 << 16) + 32767) >> 16;
                }
            }
        }
        for (c, comp) in comps.iter_mut().enumerate() {
            let (fx, fy) = (hmax / comp.h, vmax / comp.v);
            let q = &quant[comp.slot];
            for by in 0..comp.v {
                for bx in 0..comp.bw {
                    for (i, v) in block.iter_mut().enumerate() {
                        let (x, y) = (bx * 8 + i % 8, by * 8 + i / 8);
                        let s = if fx == 1 && fy == 1 {
                            full[c][y * full_w + x]
                        } else {
                            // Box average, rounding alternately down and up across the row.
                            let mut sum = 0;
                            for dy in 0..fy {
                                for dx in 0..fx {
                                    sum += full[c][(y * fy + dy) * full_w + x * fx + dx];
                                }
                            }
                            let n = (fx * fy) as i32;
                            (sum + n / 2 - 1 + (x as i32 & 1)) / n
                        };
                        *v = s - 128;
                    }
                    fdct(&mut block);
                    let out = &mut comp.blocks[(my * comp.v + by) * comp.bw + bx];
                    match rates {
                        None => quantise(&block, q, out),
                        Some(r) => trellis::quantise(&block, q, &r[comp.slot], out),
                    }
                }
            }
        }
    }
}

/// Each coefficient (8 times the DCT's) to its nearest step, natural order.
pub fn quantise(coef: &[i32; 64], q: &[u16; 64], out: &mut [i16; 64]) {
    for k in 0..64 {
        let d = 8 * q[k] as i32;
        let c = coef[k];
        let v = if c >= 0 { (c + d / 2) / d } else { -((d / 2 - c) / d) };
        out[k] = v.clamp(-1023, 1023) as i16;
    }
}

/// Where entropy-coded symbols and bits go: counted (to build tables) or written.
trait Sink {
    fn symbol(&mut self, table: usize, s: u8);
    fn bits(&mut self, v: u32, n: u32);
}

/// Symbol counts per table (0, 1: DC luma and chroma; 2, 3: AC).
struct Counter([[u32; 256]; 4]);

impl Sink for Counter {
    #[inline(always)]
    fn symbol(&mut self, table: usize, s: u8) {
        self.0[table][s as usize] += 1;
    }
    #[inline(always)]
    fn bits(&mut self, _: u32, _: u32) {}
}

/// Entropy-coded bytes, with a zero stuffed after each 0xFF.
struct BitWriter {
    out: Vec<u8>,
    acc: u64,
    n: u32,
    /// Code and length of each symbol, per table.
    codes: [[(u16, u8); 256]; 4],
}

impl BitWriter {
    fn new(out: Vec<u8>) -> BitWriter {
        BitWriter { out, acc: 0, n: 0, codes: [[(0, 0); 256]; 4] }
    }

    fn set_table(&mut self, table: usize, spec: &HuffmanSpec) {
        self.codes[table] = [(0, 0); 256];
        let mut code = 0u16;
        let mut k = 0;
        for len in 1..=16u8 {
            for _ in 0..spec.counts[len as usize - 1] {
                self.codes[table][spec.values[k] as usize] = (code, len);
                code += 1;
                k += 1;
            }
            code <<= 1;
        }
    }

    #[inline(always)]
    fn put(&mut self, v: u32, n: u32) {
        self.acc = (self.acc << n) | (v as u64 & ((1 << n) - 1));
        self.n += n;
        while self.n >= 8 {
            self.n -= 8;
            let b = (self.acc >> self.n) as u8;
            self.out.push(b);
            if b == 0xFF {
                self.out.push(0);
            }
        }
    }

    /// Pads the last byte with one bits.
    fn finish_scan(&mut self) {
        let pad = (8 - self.n) % 8;
        self.put((1 << pad) - 1, pad);
        self.acc = 0;
    }
}

impl Sink for BitWriter {
    #[inline(always)]
    fn symbol(&mut self, table: usize, s: u8) {
        let (code, len) = self.codes[table][s as usize];
        debug_assert!(len > 0, "symbol {s:#x} missing from table {table}");
        self.put(code as u32, len as u32);
    }
    #[inline(always)]
    fn bits(&mut self, v: u32, n: u32) {
        if n > 0 {
            self.put(v, n);
        }
    }
}

/// A value's magnitude category and its bits (negative values as one less, masked).
#[inline(always)]
fn magnitude(v: i32) -> (u32, u32) {
    let n = 32 - v.unsigned_abs().leading_zeros();
    let bits = if v < 0 { (v - 1) as u32 & ((1 << n) - 1) } else { v as u32 };
    (n, bits)
}

/// One block of a sequential scan.
#[inline(always)]
fn sequential_block(sink: &mut impl Sink, slot: usize, pred: &mut i32, blk: &[i16; 64]) {
    let diff = blk[0] as i32 - *pred;
    *pred = blk[0] as i32;
    let (n, b) = magnitude(diff);
    sink.symbol(slot, n as u8);
    sink.bits(b, n);
    let mut run = 0;
    for &pos in &ZIGZAG[1..64] {
        let v = blk[pos] as i32;
        if v == 0 {
            run += 1;
            continue;
        }
        while run > 15 {
            sink.symbol(2 + slot, 0xF0);
            run -= 16;
        }
        let (n, b) = magnitude(v);
        sink.symbol(2 + slot, (run << 4 | n) as u8);
        sink.bits(b, n);
        run = 0;
    }
    if run > 0 {
        sink.symbol(2 + slot, 0);
    }
}

/// The whole of a baseline (one interleaved scan) file's entropy-coded data.
fn sequential_scan(sink: &mut impl Sink, comps: &[Comp]) {
    let mut pred = [0i32; 3];
    if comps.len() == 1 {
        let c = &comps[0];
        for by in 0..c.hb {
            for bx in 0..c.wb {
                sequential_block(sink, c.slot, &mut pred[0], c.block(bx, by));
            }
        }
        return;
    }
    let (mcus_x, mcus_y) = (comps[0].bw / comps[0].h, comps[0].bh / comps[0].v);
    for my in 0..mcus_y {
        for mx in 0..mcus_x {
            for (i, c) in comps.iter().enumerate() {
                for by in 0..c.v {
                    for bx in 0..c.h {
                        sequential_block(sink, c.slot, &mut pred[i], c.block(mx * c.h + bx, my * c.v + by));
                    }
                }
            }
        }
    }
}

/// A progressive scan: its components (indices), spectral band and successive approximation.
#[derive(Clone, Copy, Debug)]
struct ScanSpec {
    comps: &'static [usize],
    ss: usize,
    se: usize,
    ah: u32,
    al: u32,
}

/// The usual progression: a DC scan, low then high luma frequencies at reduced precision, the
/// chroma bands, then the refinements.
const PROGRESSION_COLOUR: [ScanSpec; 10] = [
    ScanSpec { comps: &[0, 1, 2], ss: 0, se: 0, ah: 0, al: 1 },
    ScanSpec { comps: &[0], ss: 1, se: 5, ah: 0, al: 2 },
    ScanSpec { comps: &[2], ss: 1, se: 63, ah: 0, al: 1 },
    ScanSpec { comps: &[1], ss: 1, se: 63, ah: 0, al: 1 },
    ScanSpec { comps: &[0], ss: 6, se: 63, ah: 0, al: 2 },
    ScanSpec { comps: &[0], ss: 1, se: 63, ah: 2, al: 1 },
    ScanSpec { comps: &[0, 1, 2], ss: 0, se: 0, ah: 1, al: 0 },
    ScanSpec { comps: &[2], ss: 1, se: 63, ah: 1, al: 0 },
    ScanSpec { comps: &[1], ss: 1, se: 63, ah: 1, al: 0 },
    ScanSpec { comps: &[0], ss: 1, se: 63, ah: 1, al: 0 },
];

const PROGRESSION_GRAY: [ScanSpec; 6] = [
    ScanSpec { comps: &[0], ss: 0, se: 0, ah: 0, al: 1 },
    ScanSpec { comps: &[0], ss: 1, se: 5, ah: 0, al: 2 },
    ScanSpec { comps: &[0], ss: 6, se: 63, ah: 0, al: 2 },
    ScanSpec { comps: &[0], ss: 1, se: 63, ah: 2, al: 1 },
    ScanSpec { comps: &[0], ss: 0, se: 0, ah: 1, al: 0 },
    ScanSpec { comps: &[0], ss: 1, se: 63, ah: 1, al: 0 },
];

/// Most correction bits held back for an end-of-band run before it is written out.
const MAX_HELD_BITS: usize = 900;

/// Coding state of a progressive AC scan: the pending end-of-band run and the correction bits
/// that go with it.
struct Bands<'s, K: Sink> {
    sink: &'s mut K,
    table: usize,
    eobrun: u32,
    held: Vec<u8>,
}

impl<K: Sink> Bands<'_, K> {
    fn flush(&mut self) {
        if self.eobrun > 0 {
            let n = 31 - self.eobrun.leading_zeros();
            self.sink.symbol(self.table, (n << 4) as u8);
            self.sink.bits(self.eobrun, n);
            self.eobrun = 0;
            for &b in &self.held {
                self.sink.bits(b as u32, 1);
            }
            self.held.clear();
        }
    }

    fn first(&mut self, blk: &[i16; 64], ss: usize, se: usize, al: u32) {
        let mut run = 0;
        for &pos in &ZIGZAG[ss..=se] {
            let c = blk[pos] as i32;
            let v = if c < 0 { -((-c) >> al) } else { c >> al };
            if v == 0 {
                run += 1;
                continue;
            }
            self.flush();
            while run > 15 {
                self.sink.symbol(self.table, 0xF0);
                run -= 16;
            }
            let (n, b) = magnitude(v);
            self.sink.symbol(self.table, (run << 4 | n) as u8);
            self.sink.bits(b, n);
            run = 0;
        }
        if run > 0 {
            self.eobrun += 1;
            if self.eobrun == 0x7FFF {
                self.flush();
            }
        }
    }

    fn refine(&mut self, blk: &[i16; 64], ss: usize, se: usize, al: u32) {
        let mut abs = [0u32; 64];
        let mut last_new = None;
        for k in ss..=se {
            abs[k] = blk[ZIGZAG[k]].unsigned_abs() as u32 >> al;
            if abs[k] == 1 {
                last_new = Some(k);
            }
        }
        let mut run = 0;
        let mut pending: Vec<u8> = Vec::new();
        for k in ss..=se {
            let a = abs[k];
            if a == 0 {
                run += 1;
                continue;
            }
            // Zero runs ahead of a coefficient that becomes nonzero here are coded; trailing
            // ones go into the end-of-band run.
            while run > 15 && last_new.is_some_and(|e| k <= e) {
                self.flush();
                self.sink.symbol(self.table, 0xF0);
                run -= 16;
                pending.drain(..).for_each(|b| self.sink.bits(b as u32, 1));
            }
            if a > 1 {
                pending.push((a & 1) as u8);
                continue;
            }
            self.flush();
            self.sink.symbol(self.table, (run << 4 | 1) as u8);
            self.sink.bits((blk[ZIGZAG[k]] >= 0) as u32, 1);
            pending.drain(..).for_each(|b| self.sink.bits(b as u32, 1));
            run = 0;
        }
        if run > 0 || !pending.is_empty() {
            self.eobrun += 1;
            self.held.append(&mut pending);
            if self.eobrun == 0x7FFF || self.held.len() > MAX_HELD_BITS {
                self.flush();
            }
        }
    }
}

/// One block of a DC scan: the first bits of the DC value, or one more bit.
fn dc_band(sink: &mut impl Sink, scan: &ScanSpec, pred: &mut i32, c: &Comp, blk: &[i16; 64]) {
    let v = (blk[0] as i32) >> scan.al;
    if scan.ah == 0 {
        let (n, b) = magnitude(v - *pred);
        *pred = v;
        sink.symbol(c.slot, n as u8);
        sink.bits(b, n);
    } else {
        sink.bits(v as u32 & 1, 1);
    }
}

/// The entropy-coded data of one progressive scan.
fn progressive_scan(sink: &mut impl Sink, comps: &[Comp], scan: &ScanSpec) {
    if scan.ss == 0 {
        let mut pred = [0i32; 3];
        if scan.comps.len() == 1 {
            let c = &comps[scan.comps[0]];
            for by in 0..c.hb {
                for bx in 0..c.wb {
                    dc_band(sink, scan, &mut pred[0], c, c.block(bx, by));
                }
            }
        } else {
            let (mcus_x, mcus_y) = (comps[0].bw / comps[0].h, comps[0].bh / comps[0].v);
            for my in 0..mcus_y {
                for mx in 0..mcus_x {
                    for (i, &ci) in scan.comps.iter().enumerate() {
                        let c = &comps[ci];
                        for by in 0..c.v {
                            for bx in 0..c.h {
                                dc_band(sink, scan, &mut pred[i], c, c.block(mx * c.h + bx, my * c.v + by));
                            }
                        }
                    }
                }
            }
        }
        return;
    }
    let c = &comps[scan.comps[0]];
    let mut bands = Bands { sink, table: 2 + c.slot, eobrun: 0, held: Vec::new() };
    for by in 0..c.hb {
        for bx in 0..c.wb {
            if scan.ah == 0 {
                bands.first(c.block(bx, by), scan.ss, scan.se, scan.al);
            } else {
                bands.refine(c.block(bx, by), scan.ss, scan.se, scan.al);
            }
        }
    }
    bands.flush();
}

/// Huffman code lengths for `freq` (at most 16 bits, no code of all ones), as a DHT gives them:
/// the procedure of the standard's annex K.2.
fn optimal_table(freq: &[u32; 256]) -> HuffmanSpec {
    let mut f: Vec<u64> = freq.iter().map(|&v| v as u64).collect();
    // A table no symbol uses still needs a code.
    if f.iter().all(|&v| v == 0) {
        f[0] = 1;
    }
    // A reserved symbol with the smallest count keeps every real code off the all-ones code.
    f.push(1);
    let n = f.len();
    let mut size = vec![0usize; n];
    let mut next: Vec<Option<usize>> = vec![None; n];
    loop {
        // The two least frequent subtrees (the later symbol on ties).
        let mut c1: Option<usize> = None;
        let mut c2: Option<usize> = None;
        for i in 0..n {
            if f[i] == 0 {
                continue;
            }
            if c1.is_none_or(|a| f[i] <= f[a]) {
                c2 = c1;
                c1 = Some(i);
            } else if c2.is_none_or(|b| f[i] <= f[b]) {
                c2 = Some(i);
            }
        }
        let (Some(mut a), Some(mut b)) = (c1, c2) else { break };
        f[a] += f[b];
        f[b] = 0;
        loop {
            size[a] += 1;
            match next[a] {
                Some(x) => a = x,
                None => break,
            }
        }
        next[a] = Some(b);
        loop {
            size[b] += 1;
            match next[b] {
                Some(x) => b = x,
                None => break,
            }
        }
    }
    let mut bits = [0u32; 64];
    for &s in &size {
        if s > 0 {
            bits[s] += 1;
        }
    }
    // Lengths over 16: move pairs up the tree.
    for i in (17..64).rev() {
        while bits[i] > 0 {
            let mut j = i - 2;
            while bits[j] == 0 {
                j -= 1;
            }
            bits[i] -= 2;
            bits[i - 1] += 1;
            bits[j + 1] += 2;
            bits[j] -= 1;
        }
    }
    // Drop the reserved symbol (one of the longest codes).
    let mut i = 16;
    while bits[i] == 0 {
        i -= 1;
    }
    bits[i] -= 1;
    let mut counts = [0u8; 16];
    for len in 1..=16 {
        counts[len - 1] = bits[len] as u8;
    }
    // Symbols by code length (shortest first), then value.
    let mut syms: Vec<usize> = (0..256).filter(|&s| size[s] > 0).collect();
    syms.sort_by_key(|&s| (size[s], s));
    HuffmanSpec { counts, values: syms.into_iter().map(|s| s as u8).collect() }
}

/// The code length of each symbol of a table (0: not in it).
fn code_lengths(spec: &HuffmanSpec) -> [u8; 256] {
    let mut len = [0u8; 256];
    let mut k = 0;
    for (l, &n) in spec.counts.iter().enumerate() {
        for _ in 0..n {
            len[spec.values[k] as usize] = l as u8 + 1;
            k += 1;
        }
    }
    len
}

fn segment(out: &mut Vec<u8>, marker: u8, data: &[u8]) {
    out.extend_from_slice(&[0xFF, marker]);
    out.extend_from_slice(&((data.len() + 2) as u16).to_be_bytes());
    out.extend_from_slice(data);
}

fn dht(out: &mut Vec<u8>, tables: &[(usize, &HuffmanSpec)]) {
    let mut d = Vec::new();
    for &(t, spec) in tables {
        d.push(if t >= 2 { 0x10 | (t as u8 - 2) } else { t as u8 });
        d.extend_from_slice(&spec.counts);
        d.extend_from_slice(&spec.values);
    }
    segment(out, 0xC4, &d);
}

/// Largest payload of one marker segment.
const MAX_SEGMENT: usize = 65_533;

fn metadata_segments(out: &mut Vec<u8>, meta: &Metadata) {
    if let Some(exif) = &meta.exif {
        let mut d = b"Exif\0\0".to_vec();
        d.extend_from_slice(exif);
        if d.len() <= MAX_SEGMENT {
            segment(out, 0xE1, &d);
        }
    }
    if let Some(xmp) = &meta.xmp {
        let mut d = b"http://ns.adobe.com/xap/1.0/\0".to_vec();
        d.extend_from_slice(xmp);
        if d.len() <= MAX_SEGMENT {
            segment(out, 0xE1, &d);
        }
    }
    if let Some(icc) = &meta.icc {
        let piece = MAX_SEGMENT - 14;
        let count = icc.len().div_ceil(piece);
        if (1..=255).contains(&count) {
            for (i, chunk) in icc.chunks(piece).enumerate() {
                let mut d = b"ICC_PROFILE\0".to_vec();
                d.extend_from_slice(&[i as u8 + 1, count as u8]);
                d.extend_from_slice(chunk);
                segment(out, 0xE2, &d);
            }
        }
    }
}

/// The picture as a JPEG file. Layouts: gray, and RGB or BGR (alpha, if any, is dropped), 8-bit.
pub fn write(picture: &PictureRef<'_>, metadata: &Metadata, options: &Options) -> Result<Vec<u8>, Error> {
    let f = picture.format;
    let gray = match f.layout {
        Layout::Gray => true,
        Layout::Rgb | Layout::Rgba | Layout::Bgr | Layout::Bgra => false,
        _ => return Err(Error::Unsupported("layout")),
    };
    if f.bits != 8 || picture.plane_u8(0).is_none() {
        return Err(Error::Unsupported("sample depth"));
    }
    let (w, h) = (picture.width, picture.height);
    if w == 0 || h == 0 || w > 65_535 || h > 65_535 {
        return Err(Error::Invalid("size"));
    }
    let (hmax, vmax) = match (gray, options.subsampling) {
        (true, _) | (false, Subsampling::S444) => (1, 1),
        (false, Subsampling::S422) => (2, 1),
        (false, Subsampling::S420) => (2, 2),
    };
    let (mcus_x, mcus_y) = (w.div_ceil(8 * hmax), h.div_ceil(8 * vmax));
    let layout: &[(u8, usize, usize, usize)] = if gray { &[(1, 1, 1, 0)] } else { &[(1, hmax, vmax, 0), (2, 1, 1, 1), (3, 1, 1, 1)] };
    let mut comps: Vec<Comp> = layout
        .iter()
        .map(|&(id, ch, cv, slot)| {
            let (bw, bh) = (mcus_x * ch, mcus_y * cv);
            let wb = (w * ch).div_ceil(hmax).div_ceil(8);
            let hb = (h * cv).div_ceil(vmax).div_ceil(8);
            Comp { id, h: ch, v: cv, slot, bw, bh, wb, hb, blocks: vec![[0; 64]; bw * bh] }
        })
        .collect();
    let quant = [scaled_table(&LUMA_QUANT, options.quality), scaled_table(&CHROMA_QUANT, options.quality)];
    transform(picture, &mut comps, &quant, None, hmax, vmax);
    if options.tuning == Tuning::Perceptual {
        // Bit costs from the picture's own statistics, then the coefficients chosen again.
        let mut counter = Counter([[0; 256]; 4]);
        sequential_scan(&mut counter, &comps);
        let rates = [2, 3].map(|t| Rates::from_lengths(code_lengths(&optimal_table(&counter.0[t]))));
        transform(picture, &mut comps, &quant, Some(&rates), hmax, vmax);
    }

    let mut out = vec![0xFF, 0xD8];
    segment(&mut out, 0xE0, b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0");
    metadata_segments(&mut out, &metadata.kept(options.keep));
    let slots = if gray { 1 } else { 2 };
    let mut dqt = Vec::new();
    for (s, q) in quant.iter().enumerate().take(slots) {
        dqt.push(s as u8);
        dqt.extend(ZIGZAG[..64].iter().map(|&p| q[p] as u8));
    }
    segment(&mut out, 0xDB, &dqt);
    let mut sof = vec![8];
    sof.extend_from_slice(&(h as u16).to_be_bytes());
    sof.extend_from_slice(&(w as u16).to_be_bytes());
    sof.push(comps.len() as u8);
    for c in &comps {
        sof.extend_from_slice(&[c.id, (c.h << 4 | c.v) as u8, c.slot as u8]);
    }
    segment(&mut out, if options.progressive { 0xC2 } else { 0xC0 }, &sof);

    let sos = |out: &mut Vec<u8>, ids: &[usize], ss: usize, se: usize, ah: u32, al: u32| {
        let mut d = vec![ids.len() as u8];
        for &i in ids {
            let c = &comps[i];
            d.extend_from_slice(&[c.id, (c.slot << 4 | c.slot) as u8]);
        }
        d.extend_from_slice(&[ss as u8, se as u8, (ah << 4 | al) as u8]);
        segment(out, 0xDA, &d);
    };
    let all: Vec<usize> = (0..comps.len()).collect();
    if !options.progressive {
        let specs: Vec<HuffmanSpec> = if options.optimize {
            let mut counter = Counter([[0; 256]; 4]);
            sequential_scan(&mut counter, &comps);
            counter.0.iter().map(optimal_table).collect()
        } else {
            (0..4).map(|t| standard(t >= 2, t % 2 == 1)).collect()
        };
        let used: Vec<(usize, &HuffmanSpec)> = (0..4).filter(|t| t % 2 < slots).map(|t| (t, &specs[t])).collect();
        dht(&mut out, &used);
        sos(&mut out, &all, 0, 63, 0, 0);
        let mut bw = BitWriter::new(out);
        for (t, spec) in used {
            bw.set_table(t, spec);
        }
        sequential_scan(&mut bw, &comps);
        bw.finish_scan();
        out = bw.out;
    } else {
        let script: &[ScanSpec] = if gray { &PROGRESSION_GRAY } else { &PROGRESSION_COLOUR };
        for scan in script {
            // DC refinement codes no symbols; every other scan gets tables of its own.
            let mut counter = Counter([[0; 256]; 4]);
            progressive_scan(&mut counter, &comps, scan);
            let specs: Vec<(usize, HuffmanSpec)> = (0..4).filter(|&t| counter.0[t].iter().any(|&n| n > 0)).map(|t| (t, optimal_table(&counter.0[t]))).collect();
            if !specs.is_empty() {
                dht(&mut out, &specs.iter().map(|(t, s)| (*t, s)).collect::<Vec<_>>());
            }
            sos(&mut out, scan.comps, scan.ss, scan.se, scan.ah, scan.al);
            let mut bw = BitWriter::new(out);
            for (t, spec) in &specs {
                bw.set_table(*t, spec);
            }
            progressive_scan(&mut bw, &comps, scan);
            bw.finish_scan();
            out = bw.out;
        }
    }
    out.extend_from_slice(&[0xFF, 0xD9]);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::jpeg::{info, read};
    use dovo_base::pixels::{Format, Limits, Picture};

    fn picture(layout: Layout, w: usize, h: usize) -> Picture {
        let ch = layout.channels();
        let data = (0..w * h * ch)
            .map(|i| {
                let (p, c) = (i / ch, i % ch);
                let (x, y) = (p % w, p / w);
                ((x * 7 + y * 3 + c * 50) % 256) as u8 / 2 + ((x / 5 + y / 3) % 2 * 60) as u8
            })
            .collect();
        Picture::from_u8(w, h, Format::new(layout, 8), data).unwrap()
    }

    fn psnr(a: &Picture, b: &Picture) -> f64 {
        let (x, y) = (a.plane_u8(0).unwrap(), b.plane_u8(0).unwrap());
        let mut se = 0f64;
        let mut n = 0f64;
        for r in 0..a.height {
            for (p, q) in x.row(r).iter().zip(y.row(r)) {
                se += (*p as f64 - *q as f64).powi(2);
                n += 1.0;
            }
        }
        10.0 * (255.0f64 * 255.0 / (se / n).max(1e-9)).log10()
    }

    #[test]
    fn every_mode_reads_back() {
        for (layout, w, h) in [(Layout::Rgb, 127, 65), (Layout::Gray, 17, 9), (Layout::Bgra, 1, 1), (Layout::Rgb, 33, 16)] {
            let p = picture(layout, w, h);
            for sub in [Subsampling::S444, Subsampling::S422, Subsampling::S420] {
                for progressive in [false, true] {
                    for optimize in [false, true] {
                        for tuning in [Tuning::Standard, Tuning::Perceptual] {
                            let o = Options { quality: 95, subsampling: sub, progressive, optimize, tuning, keep: Keep::All };
                            let file = write(&p.view(), &Metadata::default(), &o).unwrap();
                            let d = read(&file, &Limits::DEFAULT).unwrap();
                            assert!(d.damage.is_none(), "{layout:?} {o:?}: {:?}", d.damage);
                            assert_eq!((d.picture.width, d.picture.height), (w, h));
                            let want = if layout == Layout::Gray { 1 } else { 3 };
                            assert_eq!(d.picture.format.layout.channels(), want);
                            // The pattern is all fine detail, which the perceptual tuning thins out.
                            let slack = if tuning == Tuning::Perceptual { 6.0 } else { 0.0 };
                            if layout == Layout::Rgb && sub == Subsampling::S444 {
                                let q = psnr(&p, &d.picture);
                                assert!(q > 33.0 - slack, "{o:?}: PSNR {q}");
                            }
                            if layout == Layout::Gray {
                                let q = psnr(&p, &d.picture);
                                assert!(q > 38.0 - slack, "{o:?}: PSNR {q}");
                            }
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn quality_scale_and_metadata() {
        assert_eq!(scaled_table(&LUMA_QUANT, 50), LUMA_QUANT);
        assert!(scaled_table(&LUMA_QUANT, 100).iter().all(|&q| q == 1));
        assert!(scaled_table(&CHROMA_QUANT, 1).iter().all(|&q| q == 255));
        let p = picture(Layout::Rgb, 40, 30);
        let meta = Metadata { icc: Some(crate::metadata::icc::sample(b"RGB ")), xmp: Some(b"<x/>".to_vec()), ..Metadata::default() }
            .with_exif(crate::metadata::exif::only_orientation(crate::metadata::Orientation::Rotate90));
        let file = write(&p.view(), &meta, &Options::default()).unwrap();
        assert_eq!(info(&file).unwrap().metadata, meta);
        let o = Options { keep: Keep::ColourOnly, ..Options::default() };
        let m = info(&write(&p.view(), &meta, &o).unwrap()).unwrap().metadata;
        assert!(m.exif.is_none() && m.xmp.is_none() && m.icc == meta.icc);
        // Smaller at lower quality.
        let small = write(&p.view(), &Metadata::default(), &Options { quality: 30, ..Options::default() }).unwrap();
        let large = write(&p.view(), &Metadata::default(), &Options { quality: 95, ..Options::default() }).unwrap();
        assert!(small.len() < large.len());
    }
}
