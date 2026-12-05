//! Writing JPEG files: baseline or progressive, 4:4:4, 4:2:2 or 4:2:0 chroma, the standard
//! quantisation tables scaled by a 1-100 quality, Huffman tables optimised for the picture (or
//! the standard ones), and an optional perceptual tuning that spends fewer bits where the eye
//! won't miss them.

use dovo_base::pixels::{Format, Layout, PictureRef};

use super::tables::{CHROMA_QUANT, HuffmanSpec, LUMA_QUANT, ZIGZAG, standard};
use super::trellis::{self, Rates};
use crate::formats::Error;
use crate::kernels::Quantiser;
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
    /// Blocks across and down (the MCU grid) and those holding samples.
    bw: usize,
    bh: usize,
    wb: usize,
    hb: usize,
    /// Quantised coefficients, zigzag order, of block rows from `first` on: the whole picture,
    /// or one MCU row when the file is written as it goes.
    blocks: Vec<[i16; 64]>,
    first: usize,
}

impl Comp {
    fn block(&self, bx: usize, by: usize) -> &[i16; 64] {
        &self.blocks[(by - self.first) * self.bw + bx]
    }
}

/// Rows `y0 ..` of a picture `height` rows tall, `stride` bytes apart; rows past the bottom read
/// as the last.
struct Rows<'a> {
    data: &'a [u8],
    stride: usize,
    y0: usize,
    height: usize,
}

impl Rows<'_> {
    #[inline]
    fn row(&self, y: usize) -> &[u8] {
        &self.data[(y.min(self.height - 1) - self.y0) * self.stride..][..self.stride]
    }
}

/// Converts the picture to component samples, transforms and quantises its blocks, some MCU rows
/// at a time, reusing its buffers.
struct Stage {
    hmax: usize,
    vmax: usize,
    mcus_x: usize,
    /// Full-resolution Y, Cb, Cr rows of one MCU row, edges repeated, and the subsampled ones.
    full: Vec<Vec<u8>>,
    sub: Vec<Vec<u8>>,
    quant: [[u16; 64]; 2],
    quantisers: [Quantiser; 2],
}

impl Stage {
    fn new(comps: &[Comp], quant: [[u16; 64]; 2], hmax: usize, vmax: usize) -> Stage {
        let mcus_x = comps[0].bw / comps[0].h;
        let full_w = mcus_x * hmax * 8;
        Stage {
            hmax,
            vmax,
            mcus_x,
            full: comps.iter().map(|_| vec![0; full_w * vmax * 8]).collect(),
            sub: comps.iter().map(|c| vec![0; c.bw * 8 * c.v * 8]).collect(),
            quant,
            quantisers: quant.map(|q| Quantiser::new(&q)),
        }
    }

    /// MCU rows `mcu_rows` of a `w` pixels wide picture in `layout` into the components'
    /// blocks (block rows counted from their `first`), each coefficient rounded, or chosen with
    /// `rates` (perceptual tuning).
    fn run(&mut self, src: &Rows<'_>, w: usize, layout: Layout, comps: &mut [Comp], rates: Option<&[Rates; 2]>, mcu_rows: std::ops::Range<usize>) {
        let ch = layout.channels();
        let (hmax, vmax) = (self.hmax, self.vmax);
        let full_w = self.mcus_x * hmax * 8;
        let bgr = matches!(layout, Layout::Bgr | Layout::Bgra);
        let (full, sub) = (&mut self.full, &mut self.sub);
        let mut block = [0i32; 64];
        for my in mcu_rows {
            for r in 0..vmax * 8 {
                let src = src.row(my * vmax * 8 + r);
                let at = r * full_w;
                if comps.len() == 1 {
                    let y = &mut full[0][at..at + full_w];
                    for (o, px) in y.iter_mut().zip(src.chunks_exact(ch)) {
                        *o = px[0];
                    }
                    let last = y[w - 1];
                    y[w..].fill(last);
                    continue;
                }
                let [y, cb, cr] = &mut full[..] else { unreachable!("three components") };
                let (y, cb, cr) = (&mut y[at..at + full_w], &mut cb[at..at + full_w], &mut cr[at..at + full_w]);
                crate::kernels::jpeg_rgb_ycc(src, ch, bgr, &mut y[..w], &mut cb[..w], &mut cr[..w]);
                for c in [y, cb, cr] {
                    let last = c[w - 1];
                    c[w..].fill(last);
                }
            }
            for (c, comp) in comps.iter_mut().enumerate() {
                let (fx, fy) = (hmax / comp.h, vmax / comp.v);
                let sw = comp.bw * 8;
                let samples: &[u8] = if fx == 1 && fy == 1 {
                    &full[c]
                } else {
                    downsample(&full[c], full_w, fx, fy, &mut sub[c]);
                    &sub[c]
                };
                let quantiser = &self.quantisers[comp.slot];
                for by in 0..comp.v {
                    let at = (my * comp.v + by - comp.first) * comp.bw;
                    for (bx, out) in comp.blocks[at..at + comp.bw].iter_mut().enumerate() {
                        crate::kernels::jpeg_fdct(&samples[by * 8 * sw + bx * 8..], sw, &mut block);
                        match rates {
                            None => quantiser.quantise(&block, out),
                            Some(r) => trellis::quantise(&block, &self.quant[comp.slot], &r[comp.slot], out),
                        }
                    }
                }
            }
        }
    }
}

/// Averages `fx` x `fy` boxes (each 1 or 2) of `full` (rows `full_w` wide) into `out`, rounding
/// alternately down and up across each row.
fn downsample(full: &[u8], full_w: usize, fx: usize, fy: usize, out: &mut [u8]) {
    let ow = full_w / fx;
    let shift = (fx * fy).trailing_zeros();
    let base = (1 << shift >> 1) - 1;
    for (oy, row) in out.chunks_exact_mut(ow).enumerate() {
        let a = &full[oy * fy * full_w..][..full_w];
        let b = &full[(oy * fy + fy - 1) * full_w..][..full_w];
        for (x, o) in row.iter_mut().enumerate() {
            let sum = if fx == 2 {
                let (i, j) = (2 * x, 2 * x + 1);
                a[i] as u32 + a[j] as u32 + if fy == 2 { b[i] as u32 + b[j] as u32 } else { 0 }
            } else {
                a[x] as u32 + b[x] as u32
            };
            *o = ((sum + base + (x as u32 & 1)) >> shift) as u8;
        }
    }
}

/// Y', Cb and Cr of an RGB colour, the JFIF equations in 16-bit fixed point (the colour
/// conversion kernel's scalar twin).
#[cfg(test)]
pub fn rgb_ycc_scalar(r: u8, g: u8, b: u8) -> [u8; 3] {
    let (r, g, b) = (r as i32, g as i32, b as i32);
    [
        ((19595 * r + 38470 * g + 7471 * b + 32768) >> 16) as u8,
        ((-11059 * r - 21709 * g + 32768 * b + (128 << 16) + 32767) >> 16) as u8,
        ((32768 * r - 27439 * g - 5329 * b + (128 << 16) + 32767) >> 16) as u8,
    ]
}

/// Where entropy-coded symbols and bits go: counted (to build tables) or written.
trait Sink {
    /// What a run of a few blocks (an MCU at most) is coded into: the sink itself, or a packer
    /// that keeps the bit state in registers.
    type Run<'r>: Sink
    where
        Self: 'r;
    fn run(&mut self, f: impl FnOnce(&mut Self::Run<'_>));
    fn symbol(&mut self, table: usize, s: u8);
    fn bits(&mut self, v: u32, n: u32);
    /// A symbol and `n` (at most 16) bits after it.
    #[inline(always)]
    fn symbol_bits(&mut self, table: usize, s: u8, v: u32, n: u32) {
        self.symbol(table, s);
        self.bits(v, n);
    }
}

/// Symbol counts per table (0, 1: DC luma and chroma; 2, 3: AC).
struct Counter([[u32; 256]; 4]);

impl Sink for Counter {
    type Run<'r> = Counter;
    #[inline(always)]
    fn run(&mut self, f: impl FnOnce(&mut Counter)) {
        f(self)
    }
    #[inline(always)]
    fn symbol(&mut self, table: usize, s: u8) {
        self.0[table][s as usize] += 1;
    }
    #[inline(always)]
    fn bits(&mut self, _: u32, _: u32) {}
}

/// Code and length of each symbol, per table.
type Codes = [[(u16, u8); 256]; 4];

/// The most bytes one run of blocks can give: 6 blocks of at most 64 codes of 27 bits, every
/// byte stuffed, and the bits held before.
const RUN_BYTES: usize = 4096;

/// Entropy-coded bytes, with a zero stuffed after each 0xFF.
struct BitWriter {
    out: Vec<u8>,
    acc: u64,
    n: u32,
    codes: Codes,
    buf: Box<[u8; RUN_BYTES]>,
}

impl BitWriter {
    fn new(out: Vec<u8>) -> BitWriter {
        BitWriter { out, acc: 0, n: 0, codes: [[(0, 0); 256]; 4], buf: Box::new([0; RUN_BYTES]) }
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

    /// Writes the bits held, the last byte padded with one bits.
    fn finish_scan(&mut self) {
        let pad = (8 - self.n % 8) % 8;
        self.acc = (self.acc << pad) | ((1 << pad) - 1);
        self.n += pad;
        while self.n >= 8 {
            self.n -= 8;
            let b = (self.acc >> self.n) as u8;
            self.out.push(b);
            if b == 0xFF {
                self.out.push(0);
            }
        }
        self.acc = 0;
    }
}

impl Sink for BitWriter {
    type Run<'r> = Packer<'r>;
    #[inline(always)]
    fn run(&mut self, f: impl FnOnce(&mut Packer<'_>)) {
        let mut p = Packer { codes: &self.codes, buf: &mut self.buf, len: 0, acc: self.acc, n: self.n };
        f(&mut p);
        let (len, acc, n) = (p.len, p.acc, p.n);
        self.out.extend_from_slice(&self.buf[..len]);
        (self.acc, self.n) = (acc, n);
    }
    fn symbol(&mut self, table: usize, s: u8) {
        self.run(|p| p.symbol(table, s));
    }
    fn bits(&mut self, v: u32, n: u32) {
        self.run(|p| p.bits(v, n));
    }
}

/// A [`BitWriter`]'s state for a run of blocks, its bytes gathered in the writer's buffer.
struct Packer<'a> {
    codes: &'a Codes,
    buf: &'a mut [u8; RUN_BYTES],
    len: usize,
    acc: u64,
    n: u32,
}

impl Packer<'_> {
    /// Appends the low `n` bits of `v` (at most 32).
    #[inline(always)]
    fn put(&mut self, v: u32, n: u32) {
        self.acc = (self.acc << n) | (v as u64 & ((1u64 << n) - 1));
        self.n += n;
        if self.n >= 32 {
            self.n -= 32;
            let w = (self.acc >> self.n) as u32;
            if (!w).wrapping_sub(0x0101_0101) & w & 0x8080_8080 == 0 {
                self.buf[self.len..self.len + 4].copy_from_slice(&w.to_be_bytes());
                self.len += 4;
            } else {
                self.bytes_with_ff(w);
            }
        }
    }

    /// Four bytes, some 0xFF, each of those followed by a stuffed zero.
    #[cold]
    fn bytes_with_ff(&mut self, w: u32) {
        for b in w.to_be_bytes() {
            self.buf[self.len] = b;
            self.len += 1;
            if b == 0xFF {
                self.buf[self.len] = 0;
                self.len += 1;
            }
        }
    }
}

impl<'a> Sink for Packer<'a> {
    type Run<'r>
        = Packer<'a>
    where
        Self: 'r;
    #[inline(always)]
    fn run(&mut self, f: impl FnOnce(&mut Packer<'a>)) {
        f(self)
    }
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
    #[inline(always)]
    fn symbol_bits(&mut self, table: usize, s: u8, v: u32, n: u32) {
        let (code, len) = self.codes[table][s as usize];
        debug_assert!(len > 0, "symbol {s:#x} missing from table {table}");
        self.put((code as u32) << n | (v & ((1 << n) - 1)), len as u32 + n);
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
    sink.symbol_bits(slot, n as u8, b, n);
    // The nonzero AC coefficients, one bit each, visited in order.
    let mut nonzero = crate::kernels::jpeg_nonzero(blk) & !1;
    let mut last = 0;
    while nonzero != 0 {
        let k = nonzero.trailing_zeros() as usize;
        nonzero &= nonzero - 1;
        let mut run = k - last - 1;
        while run > 15 {
            sink.symbol(2 + slot, 0xF0);
            run -= 16;
        }
        let (n, b) = magnitude(blk[k] as i32);
        sink.symbol_bits(2 + slot, (run << 4) as u8 | n as u8, b, n);
        last = k;
    }
    if last < 63 {
        sink.symbol(2 + slot, 0);
    }
}

/// MCU rows `rows` of a baseline (one interleaved scan) file's entropy-coded data, with the DC
/// predictions carried from the rows before.
fn sequential_scan(sink: &mut impl Sink, comps: &[Comp], pred: &mut [i32; 3], rows: std::ops::Range<usize>) {
    if comps.len() == 1 {
        let c = &comps[0];
        for by in rows.start..rows.end.min(c.hb) {
            for bx in 0..c.wb {
                sink.run(|s| sequential_block(s, c.slot, &mut pred[0], c.block(bx, by)));
            }
        }
        return;
    }
    let mcus_x = comps[0].bw / comps[0].h;
    for my in rows {
        for mx in 0..mcus_x {
            sink.run(|s| {
                for (i, c) in comps.iter().enumerate() {
                    for by in 0..c.v {
                        for bx in 0..c.h {
                            sequential_block(s, c.slot, &mut pred[i], c.block(mx * c.h + bx, my * c.v + by));
                        }
                    }
                }
            });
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
struct Bands {
    table: usize,
    eobrun: u32,
    held: Vec<u8>,
}

impl Bands {
    fn flush(&mut self, sink: &mut impl Sink) {
        if self.eobrun > 0 {
            let n = 31 - self.eobrun.leading_zeros();
            sink.symbol(self.table, (n << 4) as u8);
            sink.bits(self.eobrun, n);
            self.eobrun = 0;
            for &b in &self.held {
                sink.bits(b as u32, 1);
            }
            self.held.clear();
        }
    }

    fn first(&mut self, sink: &mut impl Sink, blk: &[i16; 64], ss: usize, se: usize, al: u32) {
        // The coefficients still nonzero at this precision, one bit each.
        let mut nonzero = 0u64;
        for (k, &c) in blk.iter().enumerate().take(se + 1).skip(ss) {
            nonzero |= ((c.unsigned_abs() >> al != 0) as u64) << k;
        }
        let mut next = ss;
        while nonzero != 0 {
            let k = nonzero.trailing_zeros() as usize;
            nonzero &= nonzero - 1;
            let c = blk[k] as i32;
            let v = if c < 0 { -((-c) >> al) } else { c >> al };
            self.flush(sink);
            let mut run = k - next;
            while run > 15 {
                sink.symbol(self.table, 0xF0);
                run -= 16;
            }
            let (n, b) = magnitude(v);
            sink.symbol_bits(self.table, (run << 4) as u8 | n as u8, b, n);
            next = k + 1;
        }
        if next <= se {
            self.eobrun += 1;
            if self.eobrun == 0x7FFF {
                self.flush(sink);
            }
        }
    }

    fn refine(&mut self, sink: &mut impl Sink, blk: &[i16; 64], ss: usize, se: usize, al: u32) {
        let mut abs = [0u32; 64];
        let mut last_new = None;
        for k in ss..=se {
            abs[k] = blk[k].unsigned_abs() as u32 >> al;
            if abs[k] == 1 {
                last_new = Some(k);
            }
        }
        let mut run = 0;
        // Correction bits of coefficients already nonzero, sent after the next symbol.
        let (mut pending, mut held) = ([0u8; 64], 0);
        for k in ss..=se {
            let a = abs[k];
            if a == 0 {
                run += 1;
                continue;
            }
            // Zero runs ahead of a coefficient that becomes nonzero here are coded; trailing
            // ones go into the end-of-band run.
            while run > 15 && last_new.is_some_and(|e| k <= e) {
                self.flush(sink);
                sink.symbol(self.table, 0xF0);
                run -= 16;
                pending[..held].iter().for_each(|&b| sink.bits(b as u32, 1));
                held = 0;
            }
            if a > 1 {
                pending[held] = (a & 1) as u8;
                held += 1;
                continue;
            }
            self.flush(sink);
            sink.symbol(self.table, (run << 4 | 1) as u8);
            sink.bits((blk[k] >= 0) as u32, 1);
            pending[..held].iter().for_each(|&b| sink.bits(b as u32, 1));
            held = 0;
            run = 0;
        }
        if run > 0 || held > 0 {
            self.eobrun += 1;
            self.held.extend_from_slice(&pending[..held]);
            if self.eobrun == 0x7FFF || self.held.len() > MAX_HELD_BITS {
                self.flush(sink);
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
                // A row of DC values at a time: at most 27 bits each.
                for x0 in (0..c.wb).step_by(64) {
                    sink.run(|s| {
                        for bx in x0..(x0 + 64).min(c.wb) {
                            dc_band(s, scan, &mut pred[0], c, c.block(bx, by));
                        }
                    });
                }
            }
        } else {
            let (mcus_x, mcus_y) = (comps[0].bw / comps[0].h, comps[0].bh / comps[0].v);
            for my in 0..mcus_y {
                for mx in 0..mcus_x {
                    sink.run(|s| {
                        for (i, &ci) in scan.comps.iter().enumerate() {
                            let c = &comps[ci];
                            for by in 0..c.v {
                                for bx in 0..c.h {
                                    dc_band(s, scan, &mut pred[i], c, c.block(mx * c.h + bx, my * c.v + by));
                                }
                            }
                        }
                    });
                }
            }
        }
        return;
    }
    let c = &comps[scan.comps[0]];
    let mut bands = Bands { table: 2 + c.slot, eobrun: 0, held: Vec::new() };
    for by in 0..c.hb {
        for bx in 0..c.wb {
            sink.run(|s| {
                if scan.ah == 0 {
                    bands.first(s, c.block(bx, by), scan.ss, scan.se, scan.al);
                } else {
                    bands.refine(s, c.block(bx, by), scan.ss, scan.se, scan.al);
                }
            });
        }
    }
    sink.run(|s| bands.flush(s));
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
    let mut e = Encoder::new(picture.width, picture.height, picture.format, metadata, options)?;
    e.push(picture)?;
    e.finish()
}

/// What an [`Encoder`] keeps until the file can be finished.
enum Hold {
    /// Standard tables: each MCU row coded as soon as its rows are in.
    Coded { bw: BitWriter, pred: [i32; 3] },
    /// Tables built for the picture: each MCU row's symbols recorded as they come (every symbol
    /// eight bits, then its extra bits) and counted; coded once the counts are complete. About a
    /// fifth of the picture's bytes for a photo.
    Symbols { rec: Recorder, pred: [i32; 3] },
    /// Progressive: every block's coefficients, as the scans each go over the whole picture.
    Blocks,
    /// Perceptual tuning: the rows themselves, quantised twice once all are in.
    Rows(Vec<u8>),
}

/// A JPEG file written from rows given top to bottom in bands ([`Encoder::push`]): baseline
/// files hold one MCU row of samples and the coded data (with optimised tables, the recorded
/// symbols); progressive files every block's coefficients; perceptual tuning the picture.
pub struct Encoder {
    width: usize,
    height: usize,
    format: Format,
    options: Options,
    comps: Vec<Comp>,
    stage: Stage,
    mcus_y: usize,
    /// The file so far.
    out: Vec<u8>,
    /// Rows of the MCU row being gathered (packed, `width * channels` each), and how many.
    rows: Vec<u8>,
    have: usize,
    next_y: usize,
    hold: Hold,
}

impl Encoder {
    pub fn new(width: usize, height: usize, format: Format, metadata: &Metadata, options: &Options) -> Result<Encoder, Error> {
        let gray = match format.layout {
            Layout::Gray => true,
            Layout::Rgb | Layout::Rgba | Layout::Bgr | Layout::Bgra => false,
            _ => return Err(Error::Unsupported("layout")),
        };
        if format.bits != 8 || format.wide() {
            return Err(Error::Unsupported("sample depth"));
        }
        let (w, h) = (width, height);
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
        let perceptual = options.tuning == Tuning::Perceptual;
        let whole = options.progressive || perceptual;
        let comps: Vec<Comp> = layout
            .iter()
            .map(|&(id, ch, cv, slot)| {
                let (bw, bh) = (mcus_x * ch, mcus_y * cv);
                let wb = (w * ch).div_ceil(hmax).div_ceil(8);
                let hb = (h * cv).div_ceil(vmax).div_ceil(8);
                let held = if whole { bh } else { cv };
                Comp { id, h: ch, v: cv, slot, bw, bh, wb, hb, blocks: vec![[0; 64]; bw * held], first: 0 }
            })
            .collect();
        let quant = [scaled_table(&LUMA_QUANT, options.quality), scaled_table(&CHROMA_QUANT, options.quality)];
        let stage = Stage::new(&comps, quant, hmax, vmax);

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

        let hold = if perceptual {
            Hold::Rows(Vec::new())
        } else if options.progressive {
            Hold::Blocks
        } else if options.optimize {
            Hold::Symbols { rec: Recorder::new(), pred: [0; 3] }
        } else {
            let specs: Vec<HuffmanSpec> = (0..4).map(|t| standard(t >= 2, t % 2 == 1)).collect();
            let used: Vec<(usize, &HuffmanSpec)> = (0..4).filter(|t| t % 2 < slots).map(|t| (t, &specs[t])).collect();
            dht(&mut out, &used);
            sos(&mut out, &comps, &(0..comps.len()).collect::<Vec<_>>(), 0, 63, 0, 0);
            let mut bw = BitWriter::new(Vec::new());
            for (t, spec) in used {
                bw.set_table(t, spec);
            }
            Hold::Coded { bw, pred: [0; 3] }
        };
        let ch = format.layout.channels();
        let rows = if perceptual { Vec::new() } else { vec![0; w * ch * vmax * 8] };
        Ok(Encoder { width, height, format, options: *options, comps, stage, mcus_y, out, rows, have: 0, next_y: 0, hold })
    }

    /// Rows per MCU row.
    fn mcu_rows(&self) -> usize {
        self.stage.vmax * 8
    }

    /// Takes the next rows of the picture (the band must continue the rows given so far).
    pub fn push(&mut self, band: &PictureRef<'_>) -> Result<(), Error> {
        if band.width != self.width || band.format != self.format || self.next_y + band.height > self.height {
            return Err(Error::Invalid("rows that don't continue the picture"));
        }
        let plane = band.plane_u8(0).ok_or(Error::Unsupported("sample depth"))?;
        let row_len = self.width * self.format.layout.channels();
        for row in plane.rows() {
            if let Hold::Rows(all) = &mut self.hold {
                all.extend_from_slice(&row[..row_len]);
                self.next_y += 1;
                continue;
            }
            self.rows[self.have * row_len..][..row_len].copy_from_slice(&row[..row_len]);
            self.have += 1;
            self.next_y += 1;
            if self.have == self.mcu_rows() || self.next_y == self.height {
                self.mcu_row();
            }
        }
        Ok(())
    }

    /// Transforms, quantises and codes (or records) the MCU row gathered.
    fn mcu_row(&mut self) {
        let my = (self.next_y - 1) / self.mcu_rows();
        let rows = Rows { data: &self.rows, stride: self.width * self.format.layout.channels(), y0: my * self.mcu_rows(), height: self.height };
        let whole = matches!(self.hold, Hold::Blocks);
        if !whole {
            for c in self.comps.iter_mut() {
                c.first = my * c.v;
            }
        }
        self.stage.run(&rows, self.width, self.format.layout, &mut self.comps, None, my..my + 1);
        match &mut self.hold {
            Hold::Coded { bw, pred } => sequential_scan(bw, &self.comps, pred, my..my + 1),
            Hold::Symbols { rec, pred } => sequential_scan(rec, &self.comps, pred, my..my + 1),
            Hold::Blocks | Hold::Rows(_) => {}
        }
        self.have = 0;
    }

    /// The file. Rows not given are an error.
    pub fn finish(mut self) -> Result<Vec<u8>, Error> {
        if self.next_y != self.height {
            return Err(Error::Truncated);
        }
        let mut out = std::mem::take(&mut self.out);
        let comps = &mut self.comps;
        let all: Vec<usize> = (0..comps.len()).collect();
        let slots = if comps.len() == 1 { 1 } else { 2 };
        match std::mem::replace(&mut self.hold, Hold::Blocks) {
            Hold::Coded { mut bw, .. } => {
                bw.finish_scan();
                out.extend_from_slice(&bw.out);
            }
            Hold::Symbols { rec, .. } => {
                let specs: Vec<HuffmanSpec> = rec.counts.iter().map(optimal_table).collect();
                let used: Vec<(usize, &HuffmanSpec)> = (0..4).filter(|t| t % 2 < slots).map(|t| (t, &specs[t])).collect();
                dht(&mut out, &used);
                sos(&mut out, comps, &all, 0, 63, 0, 0);
                let mut bw = BitWriter::new(out);
                for (t, spec) in used {
                    bw.set_table(t, spec);
                }
                rec.replay(comps, self.mcus_y, &mut bw);
                bw.finish_scan();
                out = bw.out;
            }
            hold => {
                if let Hold::Rows(all_rows) = &hold {
                    // Bit costs from the picture's own statistics, then the coefficients chosen
                    // again with them.
                    let rows = Rows { data: all_rows, stride: self.width * self.format.layout.channels(), y0: 0, height: self.height };
                    self.stage.run(&rows, self.width, self.format.layout, comps, None, 0..self.mcus_y);
                    let mut counter = Counter([[0; 256]; 4]);
                    sequential_scan(&mut counter, comps, &mut [0; 3], 0..self.mcus_y);
                    let rates = [2, 3].map(|t| Rates::from_lengths(code_lengths(&optimal_table(&counter.0[t]))));
                    self.stage.run(&rows, self.width, self.format.layout, comps, Some(&rates), 0..self.mcus_y);
                }
                if self.options.progressive {
                    let script: &[ScanSpec] = if comps.len() == 1 { &PROGRESSION_GRAY } else { &PROGRESSION_COLOUR };
                    for scan in script {
                        // DC refinement codes no symbols; every other scan gets tables of its own.
                        let mut counter = Counter([[0; 256]; 4]);
                        progressive_scan(&mut counter, comps, scan);
                        let specs: Vec<(usize, HuffmanSpec)> =
                            (0..4).filter(|&t| counter.0[t].iter().any(|&n| n > 0)).map(|t| (t, optimal_table(&counter.0[t]))).collect();
                        if !specs.is_empty() {
                            dht(&mut out, &specs.iter().map(|(t, s)| (*t, s)).collect::<Vec<_>>());
                        }
                        sos(&mut out, comps, scan.comps, scan.ss, scan.se, scan.ah, scan.al);
                        let mut bw = BitWriter::new(out);
                        for (t, spec) in &specs {
                            bw.set_table(*t, spec);
                        }
                        progressive_scan(&mut bw, comps, scan);
                        bw.finish_scan();
                        out = bw.out;
                    }
                } else {
                    let specs: Vec<HuffmanSpec> = if self.options.optimize {
                        let mut counter = Counter([[0; 256]; 4]);
                        sequential_scan(&mut counter, comps, &mut [0; 3], 0..self.mcus_y);
                        counter.0.iter().map(optimal_table).collect()
                    } else {
                        (0..4).map(|t| standard(t >= 2, t % 2 == 1)).collect()
                    };
                    let used: Vec<(usize, &HuffmanSpec)> = (0..4).filter(|t| t % 2 < slots).map(|t| (t, &specs[t])).collect();
                    dht(&mut out, &used);
                    sos(&mut out, comps, &all, 0, 63, 0, 0);
                    let mut bw = BitWriter::new(out);
                    for (t, spec) in used {
                        bw.set_table(t, spec);
                    }
                    sequential_scan(&mut bw, comps, &mut [0; 3], 0..self.mcus_y);
                    bw.finish_scan();
                    out = bw.out;
                }
            }
        }
        out.extend_from_slice(&[0xFF, 0xD9]);
        Ok(out)
    }
}

/// A start-of-scan segment for components `ids`.
fn sos(out: &mut Vec<u8>, comps: &[Comp], ids: &[usize], ss: usize, se: usize, ah: u32, al: u32) {
    let mut d = vec![ids.len() as u8];
    for &i in ids {
        let c = &comps[i];
        d.extend_from_slice(&[c.id, (c.slot << 4 | c.slot) as u8]);
    }
    d.extend_from_slice(&[ss as u8, se as u8, (ah << 4 | al) as u8]);
    segment(out, 0xDA, &d);
}

/// Symbols of a sequential scan recorded for later coding: each symbol as eight bits, then its
/// extra bits, packed into pieces given back as they are coded; and how often each symbol of
/// each table came.
struct Recorder {
    pieces: Vec<Vec<u8>>,
    piece: Vec<u8>,
    acc: u64,
    n: u32,
    counts: [[u32; 256]; 4],
}

/// Bytes of one piece of a recording (a whole number of 32-bit words).
const PIECE: usize = 1 << 20;

impl Recorder {
    fn new() -> Recorder {
        Recorder { pieces: Vec::new(), piece: Vec::with_capacity(PIECE), acc: 0, n: 0, counts: [[0; 256]; 4] }
    }

    #[inline(always)]
    fn put(&mut self, v: u32, n: u32) {
        self.acc = (self.acc << n) | (v as u64 & ((1u64 << n) - 1));
        self.n += n;
        if self.n >= 32 {
            self.n -= 32;
            self.piece.extend_from_slice(&((self.acc >> self.n) as u32).to_be_bytes());
            if self.piece.len() == PIECE {
                self.pieces.push(std::mem::replace(&mut self.piece, Vec::with_capacity(PIECE)));
            }
        }
    }

    /// Codes the recorded symbols with `bw`'s tables, walking the blocks as the scan did.
    fn replay(mut self, comps: &[Comp], mcus_y: usize, bw: &mut BitWriter) {
        // The bits held, padded out to whole bytes, and eight spare for the reader.
        let pad = (8 - self.n % 8) % 8;
        self.acc <<= pad;
        self.n += pad;
        while self.n > 0 {
            self.n -= 8;
            self.piece.push((self.acc >> self.n) as u8);
        }
        self.piece.extend_from_slice(&[0; 8]);
        self.pieces.push(std::mem::take(&mut self.piece));
        let mut r = Replay { pieces: std::mem::take(&mut self.pieces).into_iter(), piece: Vec::new(), at: 0, acc: 0, n: 0 };
        if comps.len() == 1 {
            let c = &comps[0];
            for _ in 0..c.hb {
                for _ in 0..c.wb {
                    bw.run(|s| r.block(s, c.slot));
                }
            }
            return;
        }
        let mcus_x = comps[0].bw / comps[0].h;
        for _ in 0..mcus_y * mcus_x {
            bw.run(|s| {
                for c in comps {
                    for _ in 0..c.v * c.h {
                        r.block(s, c.slot);
                    }
                }
            });
        }
    }
}

impl Sink for Recorder {
    type Run<'r> = Recorder;
    #[inline(always)]
    fn run(&mut self, f: impl FnOnce(&mut Recorder)) {
        f(self)
    }
    #[inline(always)]
    fn symbol(&mut self, table: usize, s: u8) {
        self.counts[table][s as usize] += 1;
        self.put(s as u32, 8);
    }
    #[inline(always)]
    fn bits(&mut self, v: u32, n: u32) {
        self.put(v, n);
    }
    #[inline(always)]
    fn symbol_bits(&mut self, table: usize, s: u8, v: u32, n: u32) {
        self.counts[table][s as usize] += 1;
        self.put((s as u32) << n | (v & ((1 << n) - 1)), 8 + n);
    }
}

/// Reads recorded symbols back, dropping each piece once read.
struct Replay {
    pieces: std::vec::IntoIter<Vec<u8>>,
    piece: Vec<u8>,
    at: usize,
    acc: u64,
    n: u32,
}

impl Replay {
    #[inline(always)]
    fn take(&mut self, n: u32) -> u32 {
        if self.n < n {
            // Four more bytes: whole pieces hold whole words, and the last ends in eight spare
            // bytes.
            if self.at >= self.piece.len() {
                self.piece = self.pieces.next().unwrap_or_default();
                self.at = 0;
            }
            let w = self.piece.get(self.at..self.at + 4).map_or(0, |b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]));
            self.acc = (self.acc << 32) | w as u64;
            self.at += 4;
            self.n += 32;
        }
        self.n -= n;
        ((self.acc >> self.n) & ((1u64 << n) - 1)) as u32
    }

    /// One block of the scan, as [`sequential_block`] recorded it.
    #[inline(always)]
    fn block(&mut self, sink: &mut impl Sink, slot: usize) {
        let n = self.take(8);
        let v = self.take(n);
        sink.symbol_bits(slot, n as u8, v, n);
        let mut k = 1;
        while k < 64 {
            let s = self.take(8);
            if s == 0 {
                sink.symbol(2 + slot, 0);
                break;
            }
            if s == 0xF0 {
                sink.symbol(2 + slot, 0xF0);
                k += 16;
                continue;
            }
            let n = s & 15;
            let v = self.take(n);
            sink.symbol_bits(2 + slot, s as u8, v, n);
            k += (s >> 4) as usize + 1;
        }
    }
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

    #[test]
    fn bands_write_the_same_file_as_the_whole() {
        let p = picture(Layout::Rgb, 61, 37);
        for (progressive, optimize, tuning) in
            [(false, false, Tuning::Standard), (false, true, Tuning::Standard), (true, true, Tuning::Standard), (false, true, Tuning::Perceptual)]
        {
            let o = Options { progressive, optimize, tuning, ..Options::default() };
            let whole = write(&p.view(), &Metadata::default(), &o).unwrap();
            for band in [1, 5, 16, 36] {
                let mut e = Encoder::new(61, 37, p.format, &Metadata::default(), &o).unwrap();
                for y in (0..37).step_by(band) {
                    e.push(&p.tile(0, y, 61, band.min(37 - y)).unwrap()).unwrap();
                }
                assert_eq!(e.finish().unwrap(), whole, "{o:?} bands of {band}");
            }
        }
        let mut e = Encoder::new(61, 37, p.format, &Metadata::default(), &Options::default()).unwrap();
        e.push(&p.tile(0, 0, 61, 20).unwrap()).unwrap();
        assert!(e.push(&p.tile(0, 0, 61, 20).unwrap()).is_err());
        assert_eq!(e.finish(), Err(Error::Truncated));
    }

    #[test]
    fn long_recordings_code_the_same_coefficients() {
        // Noise at full quality records several pieces of symbols.
        let mut x = 7u32;
        let data = (0..1000 * 800 * 3)
            .map(|_| {
                x ^= x << 13;
                x ^= x >> 17;
                x ^= x << 5;
                x as u8
            })
            .collect();
        let p = Picture::from_u8(1000, 800, Format::new(Layout::Rgb, 8), data).unwrap();
        let o = Options { quality: 100, subsampling: Subsampling::S444, ..Options::default() };
        let optimised = write(&p.view(), &Metadata::default(), &o).unwrap();
        let standard = write(&p.view(), &Metadata::default(), &Options { optimize: false, ..o }).unwrap();
        assert!(optimised.len() > 2 * PIECE && optimised.len() < standard.len());
        assert_eq!(read(&optimised, &Limits::DEFAULT).unwrap().picture, read(&standard, &Limits::DEFAULT).unwrap().picture);
    }
}
