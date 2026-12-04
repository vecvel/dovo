//! Decoding a page: each chunk (strip or tile) is decompressed, its predictor undone, and its
//! samples turned into the picture's, a strip or a row of tiles at a time.

use dovo_base::compress::inflate::{Framing, InflateError, Inflater};
use dovo_base::pixels::{Format, Limits, Picture, PictureRef};

use super::{DEFLATE, DEFLATE_OLD, Info, JPEG, LZW, MIN_IS_BLACK, MIN_IS_WHITE, Mapping, NONE, Order, PACKBITS, Page, RGB, SEPARATED, Storage, YCBCR, lzw};
use crate::formats::jpeg::{self, ColourModel};
use crate::formats::{Error, Flow, check_size, fax};

/// The stored bytes of one chunk of `cw` by `ch` pixels (one plane when `planar`).
pub(super) fn chunk_bytes(p: &Page, mapping: &Mapping, planar: bool, cw: u32, ch: u32) -> Option<u64> {
    if let Mapping::YCbCr { sub, .. } = mapping {
        let blocks = (cw as u64).div_ceil(sub.0 as u64) * (ch as u64).div_ceil(sub.1 as u64);
        return blocks.checked_mul((sub.0 * sub.1 + 2) as u64);
    }
    row_bytes(p, planar, cw)?.checked_mul(ch as u64)
}

/// Stored bytes of one row of a chunk `cw` pixels wide.
fn row_bytes(p: &Page, planar: bool, cw: u32) -> Option<u64> {
    let spp = if planar { 1 } else { p.samples as u64 };
    Some((cw as u64).checked_mul(spp)?.checked_mul(p.bits as u64)?.div_ceil(8))
}

/// Y'CbCr to RGB as TIFF 6.0 gives it (section 21), in 16-bit fixed point:
/// R = Y + Cr (2 - 2 Lr), B = Y + Cb (2 - 2 Lb), G = Y - Lb Cb (2 - 2 Lb) / Lg - Lr Cr (2 - 2 Lr) / Lg,
/// each code first scaled from the page's reference black and white levels.
#[derive(Clone, Debug)]
pub(super) struct YccTables {
    y: [i32; 256],
    cr_r: [i32; 256],
    cb_b: [i32; 256],
    cr_g: [i32; 256],
    cb_g: [i32; 256],
}

impl YccTables {
    /// Tables for the luma coefficients (red, green, blue) and reference levels (Y black, white,
    /// Cb black, white, Cr black, white); None when they are unusable.
    pub fn new(luma: [f32; 3], levels: [f32; 6]) -> Option<YccTables> {
        if luma.iter().any(|v| v.is_nan()) || luma[1] == 0.0 || levels.iter().any(|&v| !(v > -2_147_483_520.0 && v < 2_147_483_647.0)) {
            return None;
        }
        // Fixed point with 16 fractional bits, products in single precision as the reference
        // computes them.
        let fixed = |v: f32| {
            // NaN becomes 0 in the cast.
            let v = v.clamp(0.0, 2.0);
            (v as f64 * 65536.0 + 0.5) as i32
        };
        let f1 = 2.0 - 2.0 * luma[0];
        let f3 = 2.0 - 2.0 * luma[2];
        let (d1, d2, d3, d4) = (fixed(f1), -fixed(luma[0] * f1 / luma[1]), fixed(f3), -fixed(luma[2] * f3 / luma[1]));
        // A code scaled from its reference range to `range`, kept within -4096..4096.
        let scale = |code: i32, black: f32, white: f32, range: f32| -> i32 {
            let span = if white - black != 0.0 { white - black } else { 1.0 };
            let v = (code - black as i32) as f32 * range / span;
            v.clamp(-4096.0, 4096.0) as i32
        };
        let mut t = YccTables { y: [0; 256], cr_r: [0; 256], cb_b: [0; 256], cr_g: [0; 256], cb_g: [0; 256] };
        for i in 0..256 {
            let x = i as i32 - 128;
            let cr = scale(x, levels[4] - 128.0, levels[5] - 128.0, 127.0);
            let cb = scale(x, levels[2] - 128.0, levels[3] - 128.0, 127.0);
            t.cr_r[i] = (d1 * cr + (1 << 15)) >> 16;
            t.cb_b[i] = (d3 * cb + (1 << 15)) >> 16;
            t.cr_g[i] = d2 * cr;
            t.cb_g[i] = d4 * cb + (1 << 15);
            t.y[i] = scale(x + 128, levels[0], levels[1], 255.0);
        }
        Some(t)
    }

    #[inline(always)]
    fn rgb(&self, y: u8, cb: u8, cr: u8) -> [u8; 3] {
        let y = self.y[y as usize];
        let (cb, cr) = (cb as usize, cr as usize);
        let r = y + self.cr_r[cr];
        let g = y + ((self.cb_g[cb] + self.cr_g[cr]) >> 16);
        let b = y + self.cb_b[cb];
        [r.clamp(0, 255) as u8, g.clamp(0, 255) as u8, b.clamp(0, 255) as u8]
    }
}

/// The value of a stored integer sample on its own scale (signed ones offset to unsigned).
/// Samples of 8, 16, 24, 32 and 64 bits are whole bytes in the file's byte order; others are
/// packed most significant bit first.
/// 1-bit gray as 8-bit: the 8 pixels of each byte, white 255 (inverted for MinIsWhite).
const fn bilevel_table(invert: bool) -> [[u8; 8]; 256] {
    let mut t = [[0u8; 8]; 256];
    let mut i = 0;
    while i < 256 {
        let mut k = 0;
        while k < 8 {
            t[i][k] = if (i >> (7 - k) & 1 == 1) != invert { 255 } else { 0 };
            k += 1;
        }
        i += 1;
    }
    t
}

static BILEVEL: [[[u8; 8]; 256]; 2] = [bilevel_table(false), bilevel_table(true)];

fn unpack(row: &[u8], bits: u16, be: bool, n: usize, out: &mut [u64]) {
    let out = &mut out[..n];
    match bits {
        8 => out.iter_mut().zip(row).for_each(|(o, &b)| *o = b as u64),
        16 => out.iter_mut().zip(row.as_chunks::<2>().0).for_each(|(o, b)| *o = if be { u16::from_be_bytes(*b) } else { u16::from_le_bytes(*b) } as u64),
        24 => out.iter_mut().zip(row.as_chunks::<3>().0).for_each(|(o, b)| {
            *o = if be { (b[0] as u64) << 16 | (b[1] as u64) << 8 | b[2] as u64 } else { (b[2] as u64) << 16 | (b[1] as u64) << 8 | b[0] as u64 }
        }),
        32 => out.iter_mut().zip(row.as_chunks::<4>().0).for_each(|(o, b)| *o = if be { u32::from_be_bytes(*b) } else { u32::from_le_bytes(*b) } as u64),
        64 => out.iter_mut().zip(row.as_chunks::<8>().0).for_each(|(o, b)| *o = if be { u64::from_be_bytes(*b) } else { u64::from_le_bytes(*b) }),
        _ => {
            let bits = bits as usize;
            for (i, o) in out.iter_mut().enumerate() {
                let mut v = 0u64;
                for bit in i * bits..(i + 1) * bits {
                    v = v << 1 | (row[bit >> 3] >> (7 - (bit & 7)) & 1) as u64;
                }
                *o = v;
            }
        }
    }
}

/// How a stored sample becomes an output one.
#[derive(Clone, Copy, Debug)]
struct Convert {
    bits: u16,
    float: bool,
    signed: bool,
    /// 8-bit output (else 16-bit).
    narrow: bool,
}

impl Convert {
    #[inline(always)]
    fn sample(self, raw: u64, invert: bool) -> u16 {
        if self.float {
            let mut v = match self.bits {
                16 => half(raw as u16),
                32 => f32::from_bits(raw as u32) as f64,
                _ => f64::from_bits(raw),
            };
            if invert {
                v = 1.0 - v;
            }
            let v = if v > 0.0 { v.min(1.0) } else { 0.0 };
            return (v * 65535.0 + 0.5).floor() as u16;
        }
        let max = if self.bits == 64 { u64::MAX } else { (1u64 << self.bits) - 1 };
        let mut raw = raw;
        if self.signed {
            raw = raw.wrapping_add(1 << (self.bits - 1)) & max;
        }
        if invert {
            raw = max - raw;
        }
        match (self.narrow, self.bits) {
            (true, 8) | (false, 16) => raw as u16,
            (true, _) => (raw * 255 / max) as u16,
            (false, _) => ((raw as u128 * 65535 + (max / 2) as u128) / max as u128) as u16,
        }
    }
}

/// An IEEE half-precision value.
fn half(h: u16) -> f64 {
    let (e, f) = ((h >> 10) & 31, (h & 1023) as f64);
    let v = match e {
        0 => f * (2f64).powi(-24),
        31 if f != 0.0 => f64::NAN,
        31 => f64::INFINITY,
        _ => (f + 1024.0) * (2f64).powi(e as i32 - 25),
    };
    if h & 0x8000 != 0 { -v } else { v }
}

/// Running sums of `N`-byte pixels along a row (the horizontal predictor on 8-bit samples),
/// the sums kept in registers.
fn sum_pixels<const N: usize>(row: &mut [u8]) {
    let (px, _) = row.as_chunks_mut::<N>();
    let Some((first, rest)) = px.split_first_mut() else { return };
    let mut acc = *first;
    for p in rest {
        for c in 0..N {
            acc[c] = acc[c].wrapping_add(p[c]);
        }
        *p = acc;
    }
}

/// Undoes the horizontal predictor on `rows` of `row_len` bytes: each sample was stored as the
/// difference from the one `spp` samples before it in the row.
fn undo_horizontal(buf: &mut [u8], row_len: usize, spp: usize, bits: u16, be: bool) {
    for row in buf.chunks_exact_mut(row_len) {
        match (bits, spp) {
            (8, 1) => sum_pixels::<1>(row),
            (8, 2) => sum_pixels::<2>(row),
            (8, 3) => sum_pixels::<3>(row),
            (8, 4) => sum_pixels::<4>(row),
            (8, _) => {
                for i in spp..row.len() {
                    row[i] = row[i].wrapping_add(row[i - spp]);
                }
            }
            (16, _) => {
                let (s, _) = row.as_chunks_mut::<2>();
                let get = |b: [u8; 2]| if be { u16::from_be_bytes(b) } else { u16::from_le_bytes(b) };
                for i in spp..s.len() {
                    let v = get(s[i]).wrapping_add(get(s[i - spp]));
                    s[i] = if be { v.to_be_bytes() } else { v.to_le_bytes() };
                }
            }
            _ => {
                let (s, _) = row.as_chunks_mut::<4>();
                let get = |b: [u8; 4]| if be { u32::from_be_bytes(b) } else { u32::from_le_bytes(b) };
                for i in spp..s.len() {
                    let v = get(s[i]).wrapping_add(get(s[i - spp]));
                    s[i] = if be { v.to_be_bytes() } else { v.to_le_bytes() };
                }
            }
        }
    }
}

/// Undoes the floating-point predictor (Adobe's TIFF technical note 3) on rows of `row_len`
/// bytes: the bytes of a row's samples were split into planes, most significant first, and
/// each byte stored as the difference from the one `spp` bytes before it. The samples come out
/// in the file's byte order.
fn undo_float(buf: &mut [u8], row_len: usize, spp: usize, bits: u16, be: bool, scratch: &mut Vec<u8>) {
    let size = bits as usize / 8;
    for row in buf.chunks_exact_mut(row_len) {
        let row = &mut row[..row_len / size * size];
        for i in spp..row.len() {
            row[i] = row[i].wrapping_add(row[i - spp]);
        }
        scratch.clear();
        scratch.extend_from_slice(row);
        let n = row.len() / size;
        for j in 0..n {
            for b in 0..size {
                let at = if be { b } else { size - 1 - b };
                row[j * size + at] = scratch[b * n + j];
            }
        }
    }
}

/// PackBits: a header byte n, then n + 1 bytes as they are (n 0..=127) or the next byte
/// 1 - n times (n -127..=-1); -128 is nothing.
fn unpackbits(data: &[u8], out: &mut [u8]) -> (usize, Option<Error>) {
    let (mut at, mut pos) = (0, 0);
    while pos < out.len() {
        let Some(&n) = data.get(at) else { return (pos, Some(Error::Truncated)) };
        at += 1;
        let n = n as i8;
        if n >= 0 {
            let len = n as usize + 1;
            let Some(src) = data.get(at..at + len) else {
                let have = (data.len() - at).min(out.len() - pos);
                out[pos..pos + have].copy_from_slice(&data[at..at + have]);
                return (pos + have, Some(Error::Truncated));
            };
            let k = len.min(out.len() - pos);
            out[pos..pos + k].copy_from_slice(&src[..k]);
            at += len;
            pos += k;
        } else if n != -128 {
            let Some(&b) = data.get(at) else { return (pos, Some(Error::Truncated)) };
            at += 1;
            let k = (1 - n as isize) as usize;
            let k = k.min(out.len() - pos);
            out[pos..pos + k].fill(b);
            pos += k;
        }
    }
    (pos, None)
}

/// Inflates a zlib stream into `out`. When the stream ends right after the bytes needed, its
/// checksum is checked too (as the reference does, which reads on to the end of the stream).
fn inflate(data: &[u8], out: &mut [u8]) -> (usize, Option<Error>) {
    let mut z = Inflater::new(data, Framing::Zlib, u64::MAX);
    let mut pos = 0;
    let bad = |e| match e {
        InflateError::Truncated => Error::Truncated,
        _ => Error::Invalid("Deflate data"),
    };
    while pos < out.len() {
        match z.read(&mut out[pos..]) {
            Ok(0) => return (pos, Some(Error::Truncated)),
            Ok(n) => pos += n,
            Err(e) => return (pos, Some(bad(e))),
        }
    }
    match z.read(&mut [0u8]) {
        Err(InflateError::Checksum | InflateError::Invalid) => (pos, Some(Error::Invalid("Deflate data"))),
        _ => (pos, None),
    }
}

/// Decodes one page: what all chunks share.
pub(super) struct Decoder<'a> {
    data: &'a [u8],
    order: Order,
    page: &'a Page,
    s: &'a Storage,
    limits: &'a Limits,
    format: Format,
    convert: Convert,
    planar: bool,
    /// Samples a pixel of a chunk holds (1 for separate planes).
    spp: usize,
    row_len: usize,
    chunk_len: usize,
}

/// One worker's buffers: the strip or row of tiles being made, a decoded chunk, scratch.
struct Work {
    band: Picture,
    chunk: Vec<u8>,
    scratch: Vec<u8>,
    samples: Vec<u64>,
    damage: Option<Error>,
    /// What a fax page's chunks carry from one to the next (such pages decode in order).
    fax: fax::Carry,
}

/// Pages from this many pixels on are decoded on all cores, a strip or row of tiles each.
const PARALLEL_PIXELS: usize = 1 << 20;

impl<'a> Decoder<'a> {
    pub fn new(data: &'a [u8], info: &'a Info, page: &'a Page, limits: &'a Limits) -> Result<Decoder<'a>, Error> {
        let format = page.format?;
        let s = page.storage.as_ref().ok_or(Error::Invalid("page layout"))?;
        let planar = s.planes > 1;
        let too_large = Error::TooLarge(dovo_base::pixels::PictureError::Memory);
        let chunk_len = chunk_bytes(page, &s.mapping, planar, s.chunk_width, s.chunk_height).ok_or(too_large)?;
        let row_len = row_bytes(page, planar, s.chunk_width).ok_or(too_large)?;
        if chunk_len > limits.max_bytes || row_len.saturating_mul(8) > limits.max_bytes {
            return Err(too_large);
        }
        check_size(limits, page.width as usize, (s.chunk_height as usize).min(page.height as usize), format)?;
        Ok(Decoder {
            data,
            order: Order { be: info.big_endian, big: info.bigtiff },
            page,
            s,
            limits,
            format,
            convert: Convert { bits: page.bits, float: page.sample_format == 3, signed: page.sample_format == 2, narrow: format.bits == 8 },
            planar,
            spp: if planar { 1 } else { page.samples as usize },
            row_len: row_len as usize,
            chunk_len: chunk_len as usize,
        })
    }

    fn work(&self) -> Result<Work, Error> {
        let rows = (self.s.chunk_height as usize).min(self.page.height as usize);
        Ok(Work {
            band: Picture::new(self.page.width as usize, rows, self.format, self.limits)?,
            chunk: vec![0; self.chunk_len],
            scratch: Vec::new(),
            samples: Vec::new(),
            damage: None,
            fax: fax::Carry::default(),
        })
    }

    /// Decodes the page, handing each strip or row of tiles to `emit` (its first row, its rows)
    /// until it says stop. Returns what was wrong with the page, if anything.
    pub fn run(self, emit: &mut dyn FnMut(usize, &PictureRef<'_>) -> Flow) -> Result<Option<Error>, Error> {
        let mut w = self.work()?;
        for down in 0..self.s.down as usize {
            let (y0, rows) = self.chunk_row(&mut w, down);
            if emit(y0, &w.band.tile(0, 0, self.page.width as usize, rows).expect("inside")) == Flow::Stop {
                break;
            }
        }
        Ok(w.damage)
    }

    /// Decodes the whole page into `picture`, large pages on all cores (the result is the same).
    /// Returns what was wrong with the page (the first damaged chunk's), if anything.
    pub fn run_into(self, picture: &mut Picture) -> Result<Option<Error>, Error> {
        let (w, h) = (self.page.width as usize, self.page.height as usize);
        let down = self.s.down as usize;
        let in_order = matches!(self.s.fax, Some(fax::Coding::Group3 { .. } | fax::Coding::Group4));
        let threads = if w * h >= PARALLEL_PIXELS && !in_order { dovo_base::threads::cores().min(down) } else { 1 };
        if threads <= 1 {
            return self.run(&mut |y, rows| {
                super::copy_rows(rows, picture, y);
                Flow::Continue
            });
        }
        let works = (0..threads).map(|_| self.work().map(std::sync::Mutex::new)).collect::<Result<Vec<_>, Error>>()?;
        let damage: Vec<std::sync::Mutex<Option<Error>>> = (0..down).map(|_| std::sync::Mutex::new(None)).collect();
        let out = std::sync::Mutex::new(picture);
        dovo_base::threads::pipeline(down, threads, |row, thread| {
            let mut work = works[thread].lock().expect("one worker each");
            work.damage = None;
            let (y0, rows) = self.chunk_row(&mut work, row);
            *damage[row].lock().expect("one job each") = work.damage;
            let band = work.band.tile(0, 0, w, rows).expect("inside");
            super::copy_rows(&band, &mut out.lock().expect("picture"), y0);
        });
        Ok(damage.into_iter().find_map(|d| d.into_inner().expect("done")))
    }

    /// Decodes chunk row `down` (a strip, or a row of tiles, of every plane) into `w.band`;
    /// returns its first row and its rows.
    fn chunk_row(&self, w: &mut Work, down: usize) -> (usize, usize) {
        let (width, h) = (self.page.width as usize, self.page.height as usize);
        let (cw, ch) = (self.s.chunk_width as usize, self.s.chunk_height as usize);
        let per_plane = self.s.across as usize * self.s.down as usize;
        let y0 = down * ch;
        let rows = ch.min(h - y0);
        for plane in 0..self.s.planes as usize {
            for across in 0..self.s.across as usize {
                let x0 = across * cw;
                let cols = cw.min(width - x0);
                // A strip holds only the page's remaining rows; a tile is always whole.
                let chunk_rows = if self.s.tiled { ch } else { rows };
                let len = if self.s.tiled {
                    self.chunk_len
                } else {
                    chunk_bytes(self.page, &self.s.mapping, self.planar, self.s.chunk_width, rows as u32).unwrap_or(0) as usize
                };
                self.chunk_into(w, plane * per_plane + down * self.s.across as usize + across, len, chunk_rows);
                self.place(w, plane, len, x0, cols, rows);
            }
        }
        (y0, rows)
    }

    /// Decodes chunk `index` (`len` bytes, `rows` rows when decoded) into `w.chunk`; what it
    /// can't decode is zero.
    fn chunk_into(&self, w: &mut Work, index: usize, len: usize, rows: usize) {
        let out = &mut w.chunk[..len];
        let (written, damage) = self.decompress(index, out, rows, &mut w.fax);
        if let Some(e) = damage {
            w.damage.get_or_insert(e);
        }
        out[written..].fill(0);
        if written > 0 {
            let done = &mut out[..written / self.row_len.max(1) * self.row_len];
            let be = self.order.be;
            match self.s.predictor {
                2 => undo_horizontal(done, self.row_len, self.spp, self.page.bits, be),
                3 => undo_float(done, self.row_len, self.spp, self.page.bits, be, &mut w.scratch),
                _ => {}
            }
        }
    }

    /// Decompresses chunk `index` into `out`; returns the bytes written and what was wrong.
    fn decompress(&self, index: usize, out: &mut [u8], rows: usize, carry: &mut fax::Carry) -> (usize, Option<Error>) {
        let (Some(&off), Some(&count)) = (self.s.offsets.get(index), self.s.counts.get(index)) else {
            return (0, Some(Error::Invalid("missing chunk")));
        };
        let start = usize::try_from(off).unwrap_or(usize::MAX);
        if start >= self.data.len() || count == 0 {
            return (0, Some(if count == 0 { Error::Invalid("empty chunk") } else { Error::Truncated }));
        }
        let end = start.saturating_add(usize::try_from(count).unwrap_or(usize::MAX)).min(self.data.len());
        let mut src = &self.data[start..end];
        let reversed: Vec<u8>;
        if self.s.lsb_first {
            reversed = src.iter().map(|b| b.reverse_bits()).collect();
            src = &reversed;
        }
        match self.page.compression {
            NONE => {
                let n = src.len().min(out.len());
                out[..n].copy_from_slice(&src[..n]);
                (n, (n < out.len()).then_some(Error::Truncated))
            }
            PACKBITS => unpackbits(src, out),
            LZW => lzw::decode(src, out),
            DEFLATE | DEFLATE_OLD => inflate(src, out),
            JPEG => self.jpeg(src, out, rows),
            _ => match self.s.fax {
                Some(coding) => {
                    let (rows, damage) = fax::decode(src, start % 2 == 1, coding, carry, self.s.chunk_width as usize, rows, self.row_len, out);
                    (rows * self.row_len, damage)
                }
                None => (0, Some(Error::Unsupported("compression"))),
            },
        }
    }

    /// Decodes a JPEG chunk (after the page's shared tables) into `out` as the page's samples.
    fn jpeg(&self, src: &[u8], out: &mut [u8], rows: usize) -> (usize, Option<Error>) {
        let stream: Vec<u8>;
        let mut data = src;
        if let Some((at, len)) = self.s.jpeg_tables
            && len > 4
            && src.len() > 2
        {
            let tables = &self.data[at..at + len];
            // The tables' stream without its end marker, then the chunk's without its start.
            let tables = if tables.ends_with(&[0xFF, 0xD9]) { &tables[..len - 2] } else { tables };
            stream = [tables, &src[2..]].concat();
            data = &stream;
        }
        let colour = match self.page.photometric {
            _ if self.planar => ColourModel::Gray,
            MIN_IS_WHITE | MIN_IS_BLACK => ColourModel::Gray,
            RGB => ColourModel::Rgb,
            YCBCR => ColourModel::YCbCr,
            SEPARATED => ColourModel::Cmyk,
            _ => return (0, Some(Error::Unsupported("JPEG colour"))),
        };
        let d = match jpeg::read_embedded(data, colour, self.limits) {
            Ok(d) => d,
            Err(e) => return (0, Some(e)),
        };
        let p = &d.picture;
        let ch = p.format.layout.channels();
        let cols = p.width.min(self.s.chunk_width as usize);
        let n = p.height.min(rows);
        if p.format.bits != self.page.bits as u8 || ch != self.spp {
            return (0, Some(Error::Invalid("JPEG precision or components differ from the page's")));
        }
        if let Some(src) = p.plane_u8(0) {
            for y in 0..n {
                out[y * self.row_len..][..cols * ch].copy_from_slice(&src.row(y)[..cols * ch]);
            }
        } else if let Some(src) = p.plane_u16(0) {
            // 12-bit samples, packed most significant bit first.
            for y in 0..n {
                let row = &mut out[y * self.row_len..][..self.row_len];
                for (i, &v) in src.row(y)[..cols * ch].iter().enumerate() {
                    let bit = i * 12;
                    let (b, shift) = (bit / 8, bit % 8);
                    if shift == 0 {
                        row[b] = (v >> 4) as u8;
                        row[b + 1] = (v as u8 & 15) << 4;
                    } else {
                        row[b] |= (v >> 8) as u8 & 15;
                        row[b + 1] = v as u8;
                    }
                }
            }
        }
        let written = if n == rows && cols == self.s.chunk_width as usize { out.len() } else { n * self.row_len };
        (written.min(out.len()), d.damage.or((n < rows).then_some(Error::Truncated)))
    }

    /// Turns the decoded chunk (plane `plane`, `len` bytes) into the band's pixels from column
    /// `x0`: `cols` by `rows`.
    fn place(&self, w: &mut Work, plane: usize, len: usize, x0: usize, cols: usize, rows: usize) {
        let Work { band, chunk, samples, .. } = w;
        let chunk = &chunk[..len];
        let out_ch = self.format.layout.channels();
        let be = self.order.be;
        match &self.s.mapping {
            Mapping::YCbCr { sub, tables } => {
                let (sh, sv) = *sub;
                let blocks_across = (self.s.chunk_width as usize).div_ceil(sh);
                let unit = sh * sv + 2;
                let mut dst = band.plane_u8_mut(0).expect("8-bit");
                for y in 0..rows {
                    let row = &mut dst.row_mut(y)[x0 * 3..(x0 + cols) * 3];
                    let blocks = &chunk[(y / sv) * blocks_across * unit..];
                    for (x, px) in row.as_chunks_mut::<3>().0.iter_mut().enumerate() {
                        let b = &blocks[(x / sh) * unit..][..unit];
                        *px = tables.rgb(b[(y % sv) * sh + x % sh], b[unit - 2], b[unit - 1]);
                    }
                }
            }
            Mapping::Palette { map } => {
                let n = cols;
                samples.resize(n, 0);
                let narrow = self.format.bits == 8;
                for y in 0..rows {
                    unpack(&chunk[y * self.row_len..], self.page.bits, be, n, samples);
                    if narrow {
                        let mut dst = band.plane_u8_mut(0).expect("8-bit");
                        let row = &mut dst.row_mut(y)[x0 * 3..(x0 + cols) * 3];
                        for (px, &i) in row.as_chunks_mut::<3>().0.iter_mut().zip(samples.iter()) {
                            let c = map[i as usize];
                            *px = [(c[0] / 257) as u8, (c[1] / 257) as u8, (c[2] / 257) as u8];
                        }
                    } else {
                        let mut dst = band.plane_u16_mut(0).expect("16-bit");
                        let row = &mut dst.row_mut(y)[x0 * 3..(x0 + cols) * 3];
                        for (px, &i) in row.as_chunks_mut::<3>().0.iter_mut().zip(samples.iter()) {
                            *px = map[i as usize];
                        }
                    }
                }
            }
            Mapping::Direct { from, invert } => {
                let colour = if self.format.layout.has_alpha() { out_ch - 1 } else { out_ch };
                // Output channel k takes stored sample from[k] (of this plane, when planar).
                let pairs: Vec<(usize, usize)> =
                    from.iter().enumerate().filter(|&(_, &f)| !self.planar || f == plane).map(|(k, &f)| (k, if self.planar { 0 } else { f })).collect();
                let spp = self.spp;
                let c = self.convert;
                let plain = !c.float && !c.signed && !*invert;
                let n = cols * spp;
                samples.resize(n, 0);
                let bilevel = c.bits == 1 && spp == 1 && out_ch == 1 && c.narrow && !c.float && !c.signed;
                for y in 0..rows {
                    let src = &chunk[y * self.row_len..];
                    if bilevel {
                        // A byte of 8 pixels at a time.
                        let table = &BILEVEL[*invert as usize];
                        let mut dst = band.plane_u8_mut(0).expect("8-bit");
                        let (whole, rest) = dst.row_mut(y)[x0..x0 + cols].as_chunks_mut::<8>();
                        let n = whole.len();
                        for (o, &b) in whole.iter_mut().zip(src) {
                            *o = table[b as usize];
                        }
                        if !rest.is_empty() {
                            rest.copy_from_slice(&table[src[n] as usize][..rest.len()]);
                        }
                        continue;
                    }
                    if plain && c.bits == 8 && c.narrow {
                        let mut dst = band.plane_u8_mut(0).expect("8-bit");
                        let row = &mut dst.row_mut(y)[x0 * out_ch..(x0 + cols) * out_ch];
                        if pairs.len() == out_ch && spp == out_ch {
                            row.copy_from_slice(&src[..n]);
                        } else {
                            for (px, s) in row.chunks_exact_mut(out_ch).zip(src.chunks_exact(spp)) {
                                for &(k, f) in &pairs {
                                    px[k] = s[f];
                                }
                            }
                        }
                        continue;
                    }
                    unpack(src, c.bits, be, n, samples);
                    let samples = &*samples;
                    if c.narrow {
                        let mut dst = band.plane_u8_mut(0).expect("8-bit");
                        let row = &mut dst.row_mut(y)[x0 * out_ch..(x0 + cols) * out_ch];
                        for (px, s) in row.chunks_exact_mut(out_ch).zip(samples.chunks_exact(spp)) {
                            for &(k, f) in &pairs {
                                px[k] = c.sample(s[f], *invert && k < colour) as u8;
                            }
                        }
                    } else {
                        let mut dst = band.plane_u16_mut(0).expect("16-bit");
                        let row = &mut dst.row_mut(y)[x0 * out_ch..(x0 + cols) * out_ch];
                        for (px, s) in row.chunks_exact_mut(out_ch).zip(samples.chunks_exact(spp)) {
                            for &(k, f) in &pairs {
                                px[k] = c.sample(s[f], *invert && k < colour);
                            }
                        }
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packbits() {
        // The example of TIFF 6.0, section 9.
        let coded = [0xFE, 0xAA, 0x02, 0x80, 0x00, 0x2A, 0xFD, 0xAA, 0x03, 0x80, 0x00, 0x2A, 0x22, 0xF7, 0xAA];
        let want =
            [0xAA, 0xAA, 0xAA, 0x80, 0x00, 0x2A, 0xAA, 0xAA, 0xAA, 0xAA, 0x80, 0x00, 0x2A, 0x22, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA];
        let mut out = [0u8; 24];
        assert_eq!(unpackbits(&coded, &mut out), (24, None));
        assert_eq!(out, want);
        let mut out = [0u8; 30];
        assert_eq!(unpackbits(&coded, &mut out).1, Some(Error::Truncated));
    }

    #[test]
    fn predictors() {
        let mut row = vec![10u8, 20, 1, 1, 1, 1];
        undo_horizontal(&mut row, 6, 2, 8, false);
        assert_eq!(row, [10, 20, 11, 21, 12, 22]);
        let mut row = vec![0, 1, 0, 1];
        undo_horizontal(&mut row, 4, 1, 16, true);
        assert_eq!(row, [0, 1, 0, 2]);
        // Two 32-bit floats 1.0 and 2.0, big-endian planes, differenced bytewise (spp 1).
        let planes: [u8; 8] = [0x3F, 0x40, 0x80, 0x00, 0, 0, 0, 0];
        let mut coded = planes;
        for i in (1..8).rev() {
            coded[i] = coded[i].wrapping_sub(coded[i - 1]);
        }
        let mut scratch = Vec::new();
        let mut le = coded;
        undo_float(&mut le, 8, 1, 32, false, &mut scratch);
        assert_eq!(le, [0, 0, 0x80, 0x3F, 0, 0, 0, 0x40]);
        let mut be = coded;
        undo_float(&mut be, 8, 1, 32, true, &mut scratch);
        assert_eq!(be, [0x3F, 0x80, 0, 0, 0x40, 0, 0, 0]);
    }

    #[test]
    fn samples() {
        let mut out = [0u64; 4];
        unpack(&[0b1011_0001, 0b1100_0000], 3, false, 4, &mut out);
        assert_eq!(out, [0b101, 0b100, 0b011, 0b100]);
        let c = Convert { bits: 3, float: false, signed: false, narrow: false };
        assert_eq!(c.sample(7, false), 65535);
        assert_eq!(c.sample(1, false), ((65535u32 + 3) / 7) as u16);
        assert_eq!(c.sample(0, true), 65535);
        let c = Convert { bits: 8, float: false, signed: true, narrow: true };
        assert_eq!(c.sample(0x80, false), 0);
        assert_eq!(c.sample(0x7F, false), 255);
        let c = Convert { bits: 16, float: true, signed: false, narrow: false };
        assert_eq!(c.sample(0x3C00, false), 65535);
        assert_eq!(c.sample(0x3800, false), 32768);
        assert_eq!(c.sample(0xBC00, false), 0);
        assert_eq!(c.sample(0x7E00, false), 0);
        assert_eq!(half(1), (2f64).powi(-24));
    }

    #[test]
    fn ycbcr() {
        let t = YccTables::new([0.299, 0.587, 0.114], [0.0, 255.0, 128.0, 255.0, 128.0, 255.0]).unwrap();
        assert_eq!(t.rgb(0, 128, 128), [0, 0, 0]);
        assert_eq!(t.rgb(255, 128, 128), [255, 255, 255]);
        assert_eq!(t.rgb(76, 85, 255), [254, 0, 0]);
        assert!(YccTables::new([0.299, 0.0, 0.114], [0.0, 255.0, 128.0, 255.0, 128.0, 255.0]).is_none());
    }
}
