//! Decoding the scans of a JPEG file into rows of samples.
//!
//! A file coded in one interleaved sequential scan (nearly every camera and web picture) streams:
//! each row of MCUs is decoded, transformed into a ring of three rows of component samples (the
//! upsampler looks one sample row above and below) and turned into output rows, so memory stays at
//! a few rows whatever the picture's size. Progressive and multi-scan files keep the coefficients
//! of the whole picture (two bytes each, as the format needs), then go through the same output
//! stage row by row.
//!
//! Damaged data is decoded the way the reference decoder decodes it: a code no table has reads as
//! zero, data that runs out early is completed with zero bits and the rest of the restart interval
//! is left empty, and restart markers out of turn are resynchronised by the same rules.

use dovo_base::pixels::{Limits, PictureError};

use super::arith::{Arith, ArithComp};
use super::colour::{Convert, Upsample, YccTables, convert_row, upsample_row};
use super::huffman::{Bits, Table};
use super::idct::{Multipliers, RangeLimit, Sample, idct_block, idct_scaled};
use super::parse::{Event, Frame, Parser, Scan};
use super::tables::{ZIGZAG, standard};
use crate::formats::{Error, Flow};

/// Coefficients of some block rows of every component: the whole picture, or one MCU row.
struct Coefs {
    blocks: Vec<Vec<[i16; 64]>>,
    stride: Vec<usize>,
    /// The first block row held, per component.
    first: Vec<usize>,
}

impl Coefs {
    fn new(frame: &Frame, whole: bool) -> Coefs {
        let rows = |c: &super::parse::Component| if whole { c.bh } else { c.v };
        Coefs {
            blocks: frame.comps.iter().map(|c| vec![[0i16; 64]; c.bw * rows(c)]).collect(),
            stride: frame.comps.iter().map(|c| c.bw).collect(),
            first: vec![0; frame.comps.len()],
        }
    }

    /// Clears the store for MCU row `r` of a streamed scan.
    fn start_row(&mut self, frame: &Frame, r: usize) {
        for (i, c) in frame.comps.iter().enumerate() {
            self.first[i] = r * c.v;
            self.blocks[i].fill([0; 64]);
        }
    }

    #[inline(always)]
    fn block(&mut self, c: usize, bx: usize, by: usize) -> &mut [i16; 64] {
        &mut self.blocks[c][(by - self.first[c]) * self.stride[c] + bx]
    }

    fn get(&self, c: usize, bx: usize, by: usize) -> &[i16; 64] {
        &self.blocks[c][(by - self.first[c]) * self.stride[c] + bx]
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Sequential,
    DcFirst,
    DcRefine,
    AcFirst,
    AcRefine,
}

struct ScanComp {
    index: usize,
    h: usize,
    v: usize,
    dc: Option<Table>,
    ac: Option<Table>,
}

/// One scan being decoded.
struct ScanDecoder<'a> {
    /// The scan's data: Huffman codes, or the bytes the arithmetic decoder takes.
    bits: Bits<'a>,
    /// The arithmetic decoder, for arithmetic-coded files.
    arith: Option<Box<Arith>>,
    comps: Vec<ScanComp>,
    mode: Mode,
    ss: usize,
    se: usize,
    al: u32,
    interval: usize,
    to_go: usize,
    next_rst: u8,
    pred: [i32; 4],
    eobrun: u32,
    /// The last MCU row started with data still in hand.
    last_good: usize,
}

impl<'a> ScanDecoder<'a> {
    /// Checks the scan and builds its tables; latches the quantisation table of each component
    /// at its first scan.
    fn new(p: &Parser<'a>, frame: &Frame, scan: &Scan, latched: &mut [Option<[u16; 64]>]) -> Result<ScanDecoder<'a>, Error> {
        let progressive = frame.progressive();
        let mode = if !progressive {
            Mode::Sequential
        } else {
            let dc_band = scan.ss == 0;
            let bad = if dc_band { scan.se != 0 } else { scan.ss > scan.se || scan.se > 63 || scan.comps.len() != 1 };
            if bad || (scan.ah != 0 && scan.al + 1 != scan.ah) || scan.al > 13 {
                return Err(Error::Invalid("progression"));
            }
            match (dc_band, scan.ah != 0) {
                (true, false) => Mode::DcFirst,
                (true, true) => Mode::DcRefine,
                (false, false) => Mode::AcFirst,
                (false, true) => Mode::AcRefine,
            }
        };
        let table = |ac: bool, slot: usize| -> Result<Table, Error> {
            let given = if ac { p.ac[slot].as_ref() } else { p.dc[slot].as_ref() };
            // Sequential files may leave out the standard tables (motion-JPEG frames do).
            let spec = match given {
                Some(s) => s.clone(),
                None if !progressive && slot < 2 => standard(ac, slot == 1),
                None => return Err(Error::Invalid("missing Huffman table")),
            };
            Table::new(&spec.counts, &spec.values, !ac).ok_or(Error::Invalid("Huffman table"))
        };
        let arithmetic = frame.arithmetic();
        let mut comps = Vec::with_capacity(scan.comps.len());
        for sc in &scan.comps {
            let c = &frame.comps[sc.index];
            let (mut dc, mut ac) = (None, None);
            if !arithmetic {
                dc = matches!(mode, Mode::Sequential | Mode::DcFirst).then(|| table(false, sc.td)).transpose()?;
                ac = matches!(mode, Mode::Sequential | Mode::AcFirst | Mode::AcRefine).then(|| table(true, sc.ta)).transpose()?;
            }
            comps.push(ScanComp { index: sc.index, h: c.h, v: c.v, dc, ac });
        }
        for sc in &scan.comps {
            if latched[sc.index].is_none() {
                let tq = frame.comps[sc.index].tq;
                latched[sc.index] = Some(p.quant[tq].ok_or(Error::Invalid("missing quantisation table"))?);
            }
        }
        let interval = p.restart_interval as usize;
        let mut bits = Bits::new(p.data, scan.data);
        let arith = arithmetic.then(|| Box::new(Arith::new(&mut bits, p.conditioning, scan.comps.iter().map(|c| ArithComp::new(c.td, c.ta)).collect())));
        Ok(ScanDecoder {
            bits,
            arith,
            comps,
            mode,
            ss: scan.ss as usize,
            se: scan.se as usize,
            al: scan.al as u32,
            interval,
            to_go: interval,
            next_rst: 0,
            pred: [0; 4],
            eobrun: 0,
            last_good: 0,
        })
    }

    /// MCU rows of the scan: block rows of its component, or the frame's MCU rows.
    fn rows(&self, frame: &Frame) -> usize {
        if self.comps.len() == 1 { frame.comps[self.comps[0].index].hb } else { frame.mcus_y }
    }

    fn mcu_row(&mut self, frame: &Frame, coefs: &mut Coefs, my: usize) {
        if self.comps.len() == 1 {
            let c = self.comps[0].index;
            for mx in 0..frame.comps[c].wb {
                self.note_good(my / frame.comps[c].v);
                if self.start_mcu() {
                    self.block(0, coefs.block(c, mx, my));
                }
            }
        } else {
            for mx in 0..frame.mcus_x {
                self.note_good(my);
                if !self.start_mcu() {
                    continue;
                }
                for i in 0..self.comps.len() {
                    let (c, h, v) = (self.comps[i].index, self.comps[i].h, self.comps[i].v);
                    for by in 0..v {
                        for bx in 0..h {
                            self.block(i, coefs.block(c, mx * h + bx, my * v + by));
                        }
                    }
                }
            }
        }
    }

    #[inline(always)]
    fn note_good(&mut self, row: usize) {
        // The arithmetic decoder never runs short of data (it reads zeros at a marker).
        if self.arith.is_some() || !self.bits.ran_out() {
            self.last_good = row;
        }
    }

    /// Whether the data ran out (Huffman) or the arithmetic decoder stopped for the rest of the
    /// restart interval.
    #[inline(always)]
    fn ran_out(&self) -> bool {
        match &self.arith {
            None => self.bits.ran_out(),
            Some(a) => a.skipping,
        }
    }

    /// Handles a due restart; false when the MCU is to be left as it is (the data ran out).
    #[inline(always)]
    fn start_mcu(&mut self) -> bool {
        if self.interval > 0 {
            if self.to_go == 0 {
                self.bits.restart(self.next_rst);
                if let Some(a) = &mut self.arith {
                    let dc = matches!(self.mode, Mode::Sequential | Mode::DcFirst);
                    a.restart(&mut self.bits, dc, self.ss > 0 || self.mode == Mode::Sequential);
                }
                self.next_rst = (self.next_rst + 1) & 7;
                self.pred = [0; 4];
                self.eobrun = 0;
                self.to_go = self.interval;
            }
            self.to_go -= 1;
        }
        !self.ran_out()
    }

    #[inline(always)]
    fn block(&mut self, i: usize, blk: &mut [i16; 64]) {
        if let Some(a) = &mut self.arith {
            return arith_block(a, &mut self.bits, self.mode, i, self.ss, self.se, self.al, &mut self.pred[i], blk);
        }
        let comp = &self.comps[i];
        let b = &mut self.bits;
        match self.mode {
            Mode::Sequential => {
                // On a copy, so the reader's state stays in registers.
                let mut local = *b;
                sequential(&mut local, comp.dc.as_ref().expect("DC table"), comp.ac.as_ref().expect("AC table"), &mut self.pred[i], blk);
                *b = local;
            }
            Mode::DcFirst => {
                let (_, diff) = b.symbol_value(comp.dc.as_ref().expect("DC table"));
                self.pred[i] = self.pred[i].wrapping_add(diff);
                blk[0] = self.pred[i].wrapping_shl(self.al) as i16;
            }
            Mode::DcRefine => {
                if b.get(1) != 0 {
                    blk[0] |= 1 << self.al;
                }
            }
            Mode::AcFirst => ac_first(b, comp.ac.as_ref().expect("AC table"), &mut self.eobrun, self.ss, self.se, self.al, blk),
            Mode::AcRefine => ac_refine(b, comp.ac.as_ref().expect("AC table"), &mut self.eobrun, self.ss, self.se, self.al, blk),
        }
    }

    /// What was wrong with the scan's data, if anything.
    fn damage(&self, data_len: usize) -> Option<Error> {
        if let Some(a) = &self.arith {
            // The arithmetic decoder reads zeros at the closing marker as a matter of course; only
            // the end of the file, a code past a block or a restart out of turn is damage.
            return if self.bits.pos >= data_len {
                Some(Error::Truncated)
            } else if a.damaged || self.bits.bad {
                Some(Error::Invalid("damaged scan data"))
            } else {
                None
            };
        }
        if self.bits.ran_out() {
            Some(if self.bits.pos >= data_len { Error::Truncated } else { Error::Invalid("scan data ends early") })
        } else if self.bits.bad {
            Some(Error::Invalid("damaged scan data"))
        } else {
            None
        }
    }
}

/// One block of an arithmetic-coded scan.
#[allow(clippy::too_many_arguments)]
#[inline(always)]
fn arith_block(a: &mut Arith, bits: &mut Bits, mode: Mode, i: usize, ss: usize, se: usize, al: u32, pred: &mut i32, blk: &mut [i16; 64]) {
    if a.skipping {
        return;
    }
    match mode {
        Mode::Sequential | Mode::DcFirst => {
            let Some(diff) = a.dc_diff(bits, i) else { return };
            *pred = pred.wrapping_add(diff);
            blk[0] = pred.wrapping_shl(al) as i16;
            if mode == Mode::Sequential && !a.skipping {
                a.ac_first(bits, i, 1, 63, 0, blk);
            }
        }
        Mode::DcRefine => a.dc_refine(bits, al, blk),
        Mode::AcFirst => a.ac_first(bits, i, ss, se, al, blk),
        Mode::AcRefine => a.ac_refine(bits, i, ss, se, al, blk),
    }
}

#[inline(always)]
fn sequential(b: &mut Bits, dc: &Table, ac: &Table, pred: &mut i32, blk: &mut [i16; 64]) {
    let (_, diff) = b.symbol_value(dc);
    *pred = pred.wrapping_add(diff);
    blk[0] = *pred as i16;
    let mut k = 1;
    while k < 64 {
        let f = b.lookup_fast(ac);
        if f != 0 {
            b.skip((f & 0xFF) as u32);
            k += ((f >> 12) & 15) as usize;
            blk[ZIGZAG[k] & 63] = (f >> 16) as i16;
            k += 1;
            continue;
        }
        let (rs, value) = b.symbol_value_slow(ac);
        let (r, s) = ((rs >> 4) as usize, rs & 15);
        if s != 0 {
            k += r;
            blk[ZIGZAG[k] & 63] = value as i16;
        } else if r == 15 {
            k += 15;
        } else {
            break;
        }
        k += 1;
    }
}

fn ac_first(bits: &mut Bits, ac: &Table, eobrun: &mut u32, ss: usize, se: usize, al: u32, blk: &mut [i16; 64]) {
    if *eobrun > 0 {
        *eobrun -= 1;
        return;
    }
    let mut local = *bits;
    let b = &mut local;
    let mut k = ss;
    while k <= se {
        let (rs, value) = b.symbol_value(ac);
        let (r, s) = (rs >> 4, rs & 15);
        if s != 0 {
            k += r as usize;
            blk[ZIGZAG[k] & 63] = value.wrapping_shl(al) as i16;
        } else if r == 15 {
            k += 15;
        } else {
            *eobrun = (1 << r) + b.get(r) - 1;
            break;
        }
        k += 1;
    }
    *bits = local;
}

fn ac_refine(bits: &mut Bits, ac: &Table, eobrun: &mut u32, ss: usize, se: usize, al: u32, blk: &mut [i16; 64]) {
    let mut local = *bits;
    let b = &mut local;
    let p1 = 1i16 << al;
    let m1 = -1i16 << al;
    // Adds a correction bit to a coefficient already nonzero.
    let refine = |b: &mut Bits, c: &mut i16| {
        if b.get(1) != 0 && *c & p1 == 0 {
            *c = c.wrapping_add(if *c >= 0 { p1 } else { m1 });
        }
    };
    let mut k = ss;
    if *eobrun == 0 {
        while k <= se {
            let rs = b.decode(ac);
            let (mut r, s) = ((rs >> 4) as i32, rs & 15);
            let mut value = 0;
            if s != 0 {
                value = if b.get(1) != 0 { p1 } else { m1 };
            } else if r != 15 {
                *eobrun = (1 << r) + b.get(r as u32);
                break;
            }
            // Skip `r` zero coefficients (refining the nonzero ones passed), then place the value.
            loop {
                let c = &mut blk[ZIGZAG[k]];
                if *c != 0 {
                    refine(b, c);
                } else {
                    r -= 1;
                    if r < 0 {
                        break;
                    }
                }
                k += 1;
                if k > se {
                    break;
                }
            }
            if s != 0 {
                blk[ZIGZAG[k]] = value;
            }
            k += 1;
        }
    }
    if *eobrun > 0 {
        while k <= se {
            let c = &mut blk[ZIGZAG[k]];
            if *c != 0 {
                refine(b, c);
            }
            k += 1;
        }
        *eobrun -= 1;
    }
    *bits = local;
}

/// One component's part of the output stage.
struct OutComp<S> {
    method: Upsample,
    /// Samples each block becomes across and down: 8, or 4, 2 or 1 when scaling down.
    size: usize,
    /// The component's size in samples at that block size.
    width: usize,
    height: usize,
    /// Three MCU rows of samples (the one being output and its neighbours).
    ring: Vec<S>,
    stride: usize,
    ring_rows: usize,
    quant: Multipliers,
    /// The latched table as the file gives it (for smoothing).
    table: [u16; 64],
}

/// The output stage: inverse transform, upsampling and colour conversion.
struct Output<S> {
    comps: Vec<OutComp<S>>,
    up: Vec<Vec<S>>,
    convert: Convert,
    ycc: YccTables,
    range: RangeLimit<S>,
    row: Vec<S>,
    /// Output samples a block of the most sampled component becomes (8 at full size).
    scale: usize,
    width: usize,
    height: usize,
}

/// Output size of `len` samples scaled by `scale` / 8, rounded up.
pub fn scaled_len(len: usize, scale: usize) -> usize {
    (len * scale).div_ceil(8)
}

impl<S: Sample> Output<S> {
    /// The stage for output at `scale` / 8 of full size (8, 4, 2 or 1). As the reference decoder
    /// does, a subsampled component is brought up by transforming its blocks to more samples
    /// (up to 8) where that makes its ratio smaller, and interpolated upsampling is used only
    /// when blocks become more than one sample.
    fn new(frame: &Frame, latched: &[Option<[u16; 64]>], convert: Convert, channels: usize, scale: usize) -> Output<S> {
        let comps: Vec<OutComp<S>> = frame
            .comps
            .iter()
            .zip(latched)
            .map(|(c, q)| {
                let mut size = scale;
                while size < 8 && (frame.hmax * scale).is_multiple_of(c.h * size * 2) && (frame.vmax * scale).is_multiple_of(c.v * size * 2) {
                    size *= 2;
                }
                let width = (frame.width * c.h * size).div_ceil(frame.hmax * 8);
                let height = (frame.height * c.v * size).div_ceil(frame.vmax * 8);
                let method = Upsample::choose(c.h * size, c.v * size, frame.hmax * scale, frame.vmax * scale, width).expect("sampling checked before decoding");
                let method = match method {
                    Upsample::H2V1 | Upsample::H1V2 | Upsample::H2V2 if scale == 1 => Upsample::Box(method.ratios().0, method.ratios().1),
                    m => m,
                };
                // A component never scanned has no table and no coefficients: it comes out flat.
                let table = q.unwrap_or([0; 64]);
                let quant = Multipliers::new::<S>(&table);
                let (stride, ring_rows) = (c.bw * size, 3 * size * c.v);
                OutComp { method, size, width, height, ring: vec![S::default(); stride * ring_rows], stride, ring_rows, quant, table }
            })
            .collect();
        let up = comps.iter().map(|oc| vec![S::default(); oc.width * oc.method.ratios().0 + 2]).collect();
        let (width, height) = (scaled_len(frame.width, scale), scaled_len(frame.height, scale));
        Output { comps, up, convert, ycc: YccTables::new(S::BITS), range: RangeLimit::new(), row: vec![S::default(); width * channels], scale, width, height }
    }

    /// Inverse-transforms MCU row `r` into the ring, estimating missing coefficients first when
    /// `smoothing` says so.
    fn transform(&mut self, frame: &Frame, coefs: &Coefs, r: usize, smoothing: Option<&Smoothing>) {
        let range = &self.range;
        for (ci, (c, oc)) in frame.comps.iter().zip(&mut self.comps).enumerate() {
            let size = oc.size;
            let mut put = |blk: &[i16; 64], bx: usize, by: usize| {
                let at = (by * size % oc.ring_rows) * oc.stride + bx * size;
                if size == 8 {
                    idct_block(blk, &oc.quant, range, &mut oc.ring[at..], oc.stride);
                } else {
                    idct_scaled(size, blk, &oc.quant, range, &mut oc.ring[at..], oc.stride);
                }
            };
            let Some(sm) = smoothing else {
                for by in r * c.v..((r + 1) * c.v).min(c.hb) {
                    for bx in 0..c.wb {
                        put(coefs.get(ci, bx, by), bx, by);
                    }
                }
                continue;
            };
            let bits = if r > sm.last_good { &sm.prev[ci] } else { &sm.known[ci] };
            let t = frame.mcus_y;
            // The reference counts block rows from this MCU row's own height, which differs from
            // the true count in the last row; the neighbour choice at the edges follows it.
            let block_rows = if r + 1 < t { c.v } else { c.hb - r * c.v };
            let counted = block_rows * t;
            for br in 0..block_rows {
                let (ib, a) = (r * block_rows + br, r * c.v + br);
                let p = if ib > 0 { a - 1 } else { a };
                let pp = if ib > 1 { a - 2 } else { p };
                let n = if ib + 1 < counted { a + 1 } else { a };
                let nn = if ib + 2 < counted { a + 2 } else { n };
                let rows = [pp, p, a, n, nn];
                for bx in 0..c.wb {
                    let mut dcs = [0i64; 25];
                    for (k, &row) in rows.iter().enumerate() {
                        for d in 0..5 {
                            let x = (bx + d).saturating_sub(2).min(c.wb - 1);
                            dcs[k * 5 + d] = coefs.get(ci, x, row)[0] as i64;
                        }
                    }
                    let mut blk = *coefs.get(ci, bx, a);
                    smooth_block(&mut blk, &dcs, bits, &oc.table);
                    put(&blk, bx, a);
                }
            }
        }
    }

    /// Hands out the rows of MCU row `r` (the ring must hold rows `r - 1 ..= r + 1`).
    fn emit(&mut self, frame: &Frame, r: usize, emit: &mut dyn FnMut(usize, &[S]) -> Flow) -> Flow {
        let rows = self.scale * frame.vmax;
        for y in r * rows..((r + 1) * rows).min(self.height) {
            // Full-size components are read in the ring; the others are upsampled first.
            let mut src: [&[S]; 4] = [&[]; 4];
            for (i, (oc, up)) in self.comps.iter().zip(&mut self.up).enumerate() {
                let (ring, stride, rr) = (&oc.ring, oc.stride, oc.ring_rows);
                let at = |i: usize| &ring[(i % rr) * stride..(i % rr + 1) * stride];
                src[i] = if oc.method == Upsample::None {
                    at(y)
                } else {
                    upsample_row(oc.method, y, oc.width, oc.height, at, up);
                    up
                };
            }
            convert_row(self.convert, &self.ycc, &src[..frame.comps.len()], self.width, &mut self.row);
            if emit(y, &self.row) == Flow::Stop {
                return Flow::Stop;
            }
        }
        Flow::Continue
    }
}

/// The colour conversion the reference decoder chooses by default for the file.
pub fn convert_for(p: &Parser, frame: &Frame) -> Result<Convert, Error> {
    let ids: Vec<u8> = frame.comps.iter().map(|c| c.id).collect();
    if let Some(c) = p.given {
        let n = match c {
            Convert::Gray => 1,
            Convert::YccToRgb | Convert::Rgb => 3,
            Convert::Cmyk | Convert::YcckToCmyk => 4,
        };
        return if frame.comps.len() == n { Ok(c) } else { Err(Error::Invalid("component count differs from the container's")) };
    }
    Ok(match frame.comps.len() {
        1 => Convert::Gray,
        3 if p.jfif => Convert::YccToRgb,
        3 => match p.adobe {
            Some(0) => Convert::Rgb,
            Some(_) => Convert::YccToRgb,
            None if ids == b"RGB" => Convert::Rgb,
            None => Convert::YccToRgb,
        },
        4 => match p.adobe {
            Some(0) | None => Convert::Cmyk,
            Some(_) => Convert::YcckToCmyk,
        },
        _ => return Err(Error::Unsupported("component count")),
    })
}

/// Decodes the picture whose first scan is `scan` at `scale` / 8 of its size (8, 4, 2 or 1),
/// handing each output row (top to bottom) to `emit` until it says stop. Returns what was wrong
/// with the file, if anything; fails only when nothing could be decoded.
pub fn decode<S: Sample>(p: &mut Parser, scan: Scan, scale: usize, limits: &Limits, emit: &mut dyn FnMut(usize, &[S]) -> Flow) -> Result<Option<Error>, Error> {
    let frame = p.frame.clone().ok_or(Error::Invalid("scan before the frame header"))?;
    let convert = convert_for(p, &frame)?;
    if frame.comps.iter().any(|c| Upsample::choose(c.h, c.v, frame.hmax, frame.vmax, c.dw).is_none()) {
        return Err(Error::Unsupported("fractional sampling ratio"));
    }
    let channels = match convert {
        Convert::Gray => 1,
        Convert::YccToRgb | Convert::Rgb => 3,
        Convert::Cmyk | Convert::YcckToCmyk => 4,
    };
    let mut latched = vec![None; frame.comps.len()];
    let len = p.data.len();
    if !frame.progressive() && scan.comps.len() == frame.comps.len() {
        // One interleaved scan: stream it.
        let mut coefs = Coefs::new(&frame, false);
        let mut sd = ScanDecoder::new(p, &frame, &scan, &mut latched)?;
        let mut out = Output::<S>::new(&frame, &latched, convert, channels, scale);
        for r in 0..frame.mcus_y {
            coefs.start_row(&frame, r);
            if sd.comps.len() == 1 {
                let c = &frame.comps[sd.comps[0].index];
                for my in r * c.v..((r + 1) * c.v).min(c.hb) {
                    sd.mcu_row(&frame, &mut coefs, my);
                }
            } else {
                sd.mcu_row(&frame, &mut coefs, r);
            }
            out.transform(&frame, &coefs, r, None);
            if r > 0 && out.emit(&frame, r - 1, emit) == Flow::Stop {
                return Ok(sd.damage(len));
            }
        }
        out.emit(&frame, frame.mcus_y - 1, emit);
        let mut damage = sd.damage(len);
        p.pos = sd.bits.pos;
        match p.next() {
            Ok(Event::End) => {}
            Ok(Event::Scan(_)) => {
                damage.get_or_insert(Error::Invalid("scan after a complete picture"));
            }
            Err(e) => {
                damage.get_or_insert(e);
            }
        }
        return Ok(damage);
    }
    // Several scans: gather the coefficients of the whole picture first.
    if frame.coefficient_bytes() > limits.max_bytes {
        return Err(Error::TooLarge(PictureError::Memory));
    }
    let mut coefs = Coefs::new(&frame, true);
    let mut damage = None;
    let mut scan = scan;
    let mut first = true;
    let n = frame.comps.len();
    // Which bit of each coefficient the scans so far have sent (-1: none), and as of each
    // component's previous scan; the number of scans; the last MCU row decoded with data.
    let (mut known, mut prev) = (vec![[-1i32; 64]; n], vec![[0i32; 64]; n]);
    let (mut scans, mut last_good) = (0, 0);
    loop {
        scans += 1;
        let mut sd = match ScanDecoder::new(p, &frame, &scan, &mut latched) {
            Ok(sd) => sd,
            Err(e) if first => return Err(e),
            Err(e) => {
                damage.get_or_insert(e);
                break;
            }
        };
        first = false;
        if frame.progressive() {
            for sc in &scan.comps {
                let (ss, se) = (scan.ss as usize, scan.se as usize);
                for k in ss.min(1)..=se.max(9) {
                    prev[sc.index][k] = if scans > 1 { known[sc.index][k] } else { 0 };
                }
                known[sc.index][ss..=se].fill(scan.al as i32);
            }
        }
        for my in 0..sd.rows(&frame) {
            sd.mcu_row(&frame, &mut coefs, my);
        }
        last_good = sd.last_good;
        if let Some(e) = sd.damage(len) {
            damage.get_or_insert(e);
        }
        p.pos = sd.bits.pos;
        match p.next() {
            Ok(Event::Scan(s)) => scan = s,
            Ok(Event::End) => break,
            Err(e) => {
                damage.get_or_insert(e);
                break;
            }
        }
    }
    let mut out = Output::<S>::new(&frame, &latched, convert, channels, scale);
    let smoothing = Smoothing::new(&frame, &latched, &known, &prev, scans, last_good);
    for r in 0..frame.mcus_y {
        out.transform(&frame, &coefs, r, smoothing.as_ref());
        if r > 0 && out.emit(&frame, r - 1, emit) == Flow::Stop {
            return Ok(damage);
        }
    }
    out.emit(&frame, frame.mcus_y - 1, emit);
    Ok(damage)
}

/// Coefficient estimation for progressive files whose low-frequency coefficients aren't all
/// known to full precision (files cut short, or coded without them): the first nine AC
/// coefficients still zero are estimated from the DC values of the block and its 24 neighbours,
/// and when no AC coefficient has arrived at all the DC value is interpolated too, as the
/// reference decoder does by default.
struct Smoothing {
    /// Bits known of coefficients 0-9 per component, and as of the component's previous scan.
    known: Vec<[i32; 10]>,
    prev: Vec<[i32; 10]>,
    /// MCU rows after this one use `prev`: the last scan didn't reach them.
    last_good: usize,
}

/// Natural positions of the estimated coefficients: the first five are estimated whenever their
/// bits are incomplete, the last four only when no AC coefficient is known.
const SMOOTH_POS: [usize; 9] = [1, 8, 16, 9, 2, 3, 10, 17, 24];

/// Weights of the 5x5 neighbourhood of DC values (rows top to bottom, columns left to right) for
/// each estimated coefficient, when no AC coefficient is known.
#[rustfmt::skip]
const SMOOTH_FULL: [[i16; 25]; 9] = [
    [-1, -1, 0, 1, 1, -3, 13, 0, -13, 3, -3, 38, 0, -38, 3, -3, 13, 0, -13, 3, -1, -1, 0, 1, 1],
    [-1, -3, -3, -3, -1, -1, 13, 38, 13, -1, 0, 0, 0, 0, 0, 1, -13, -38, -13, 1, 1, 3, 3, 3, 1],
    [0, 0, 1, 0, 0, 0, 2, 7, 2, 0, 0, -5, -14, -5, 0, 0, 2, 7, 2, 0, 0, 0, 1, 0, 0],
    [-1, 0, 0, 0, 1, 0, 9, 0, -9, 0, 0, 0, 0, 0, 0, 0, -9, 0, 9, 0, 1, 0, 0, 0, -1],
    [0, 0, 0, 0, 0, 0, 2, -5, 2, 0, 1, 7, -14, 7, 1, 0, 2, -5, 2, 0, 0, 0, 0, 0, 0],
    [0, 0, 0, 0, 0, 0, 1, 0, -1, 0, 0, 2, 0, -2, 0, 0, 1, 0, -1, 0, 0, 0, 0, 0, 0],
    [0, 0, 0, 0, 0, 0, 1, -3, 1, 0, 0, 0, 0, 0, 0, 0, -1, 3, -1, 0, 0, 0, 0, 0, 0],
    [0, 0, 0, 0, 0, 0, 1, 0, -1, 0, 0, -3, 0, 3, 0, 0, 1, 0, -1, 0, 0, 0, 0, 0, 0],
    [0, 0, 0, 0, 0, 0, 1, 2, 1, 0, 0, 0, 0, 0, 0, 0, -1, -2, -1, 0, 0, 0, 0, 0, 0],
];

/// The same for the first five coefficients when some AC coefficient is known.
#[rustfmt::skip]
const SMOOTH_PARTIAL: [[i16; 25]; 5] = [
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, -7, 50, 0, -50, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 0, -7, 0, 0, 0, 0, 50, 0, 0, 0, 0, 0, 0, 0, 0, 0, -50, 0, 0, 0, 0, 7, 0, 0],
    [0, 0, -1, 0, 0, 0, 0, 13, 0, 0, 0, 0, -24, 0, 0, 0, 0, 13, 0, 0, 0, 0, -1, 0, 0],
    [0, -1, 0, 1, 0, -1, 10, 0, -10, 1, 0, 0, 0, 0, 0, 1, -10, 0, 10, -1, 0, 1, 0, -1, 0],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, -1, 13, -24, 13, -1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
];

/// The DC interpolation weights.
#[rustfmt::skip]
const SMOOTH_DC: [i16; 25] = [
    -2, -6, -8, -6, -2, -6, 6, 42, 6, -6, -8, 42, 152, 42, -8, -6, 6, 42, 6, -6, -2, -6, -8, -6, -2,
];

impl Smoothing {
    /// The smoothing a progressive file gets after its scans, or None when it needs none (every
    /// estimated coefficient complete) or can't have it (a table entry is zero, or a component
    /// has no DC value yet).
    fn new(frame: &Frame, latched: &[Option<[u16; 64]>], known: &[[i32; 64]], prev: &[[i32; 64]], scans: usize, last_good: usize) -> Option<Smoothing> {
        if !frame.progressive() {
            return None;
        }
        let mut useful = false;
        for (q, bits) in latched.iter().zip(known) {
            let q = q.as_ref()?;
            if q[0] == 0 || SMOOTH_POS.iter().any(|&p| q[p] == 0) || bits[0] < 0 {
                return None;
            }
            useful |= bits[1..10].iter().any(|&b| b != 0);
        }
        useful.then(|| Smoothing {
            known: known.iter().map(|b| b[..10].try_into().expect("10 entries")).collect(),
            prev: prev
                .iter()
                .map(|b| {
                    let mut p = [-1i32; 10];
                    if scans > 1 {
                        p[1..].copy_from_slice(&b[1..10]);
                    }
                    p
                })
                .collect(),
            last_good,
        })
    }
}

/// Estimates the missing low-frequency coefficients of `blk` from the DC values around it.
fn smooth_block(blk: &mut [i16; 64], dcs: &[i64; 25], bits: &[i32; 10], q: &[u16; 64]) {
    let all_missing = bits[1..10].iter().all(|&b| b == -1);
    let q00 = q[0] as i64;
    let estimate = |w: &[i16; 25], qk: i64| -> (i32, bool) {
        let num = q00 * w.iter().zip(dcs).map(|(&w, &d)| w as i64 * d).sum::<i64>();
        ((((qk << 7) + num.abs()) / (qk << 8)) as i32, num < 0)
    };
    for i in 0..if all_missing { 9 } else { 5 } {
        let (al, pos) = (bits[i + 1], SMOOTH_POS[i]);
        if al == 0 || blk[pos] != 0 {
            continue;
        }
        let w = if all_missing { &SMOOTH_FULL[i] } else { &SMOOTH_PARTIAL[i] };
        let (mut pred, negative) = estimate(w, q[pos] as i64);
        if al > 0 && pred >= 1 << al {
            pred = (1 << al) - 1;
        }
        blk[pos] = if negative { pred.wrapping_neg() } else { pred } as i16;
    }
    if all_missing {
        let (pred, negative) = estimate(&SMOOTH_DC, q00);
        blk[0] = if negative { pred.wrapping_neg() } else { pred } as i16;
    }
}
