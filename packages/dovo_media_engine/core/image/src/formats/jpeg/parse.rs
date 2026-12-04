//! The marker structure of a JPEG file: frame and scan headers, tables, and the application
//! segments that carry metadata. The walk stops at each scan so the decoder can read its data,
//! then goes on from wherever the scan's data ended.

use super::arith::Conditioning;
use super::colour::Convert;
use super::huffman::next_marker;
use super::tables::{HuffmanSpec, ZIGZAG};
use crate::formats::Error;

/// Largest width or height a frame may give.
pub const MAX_DIMENSION: usize = 65_500;
/// Most components a frame may have.
const MAX_COMPONENTS: usize = 10;
/// Most blocks one MCU of an interleaved scan may hold.
const MAX_BLOCKS_IN_MCU: usize = 10;

/// One component of the frame, with the sizes derived from its sampling.
#[derive(Clone, Debug)]
pub struct Component {
    pub id: u8,
    pub h: usize,
    pub v: usize,
    /// Quantisation table slot.
    pub tq: usize,
    /// Samples across and down.
    pub dw: usize,
    pub dh: usize,
    /// Blocks holding samples, across and down.
    pub wb: usize,
    pub hb: usize,
    /// Blocks stored: the MCU grid of an interleaved scan, padding included.
    pub bw: usize,
    pub bh: usize,
}

/// The frame header (SOF).
#[derive(Clone, Debug)]
pub struct Frame {
    /// The SOF marker: 0xC0 baseline, 0xC1 extended, 0xC2 progressive; 0xC9 extended and 0xCA
    /// progressive with arithmetic coding.
    pub marker: u8,
    pub precision: u8,
    pub width: usize,
    pub height: usize,
    pub comps: Vec<Component>,
    pub hmax: usize,
    pub vmax: usize,
    /// MCUs of an interleaved scan across and down.
    pub mcus_x: usize,
    pub mcus_y: usize,
}

impl Frame {
    pub fn progressive(&self) -> bool {
        matches!(self.marker, 0xC2 | 0xCA)
    }

    pub fn arithmetic(&self) -> bool {
        matches!(self.marker, 0xC9 | 0xCA)
    }

    /// Bytes the coefficients of the whole picture take.
    pub fn coefficient_bytes(&self) -> u64 {
        self.comps.iter().map(|c| c.bw as u64 * c.bh as u64 * 128).sum()
    }
}

/// One component of a scan: its frame index and Huffman table slots.
#[derive(Clone, Copy, Debug)]
pub struct ScanComponent {
    pub index: usize,
    pub td: usize,
    pub ta: usize,
}

/// A scan header (SOS); its entropy-coded data starts at `data`.
#[derive(Clone, Debug)]
pub struct Scan {
    pub comps: Vec<ScanComponent>,
    pub ss: u8,
    pub se: u8,
    pub ah: u8,
    pub al: u8,
    pub data: usize,
}

pub enum Event {
    Scan(Scan),
    /// The end-of-image marker.
    End,
}

/// The walk through a file's markers, with the tables and metadata met so far.
pub struct Parser<'a> {
    pub data: &'a [u8],
    pub pos: usize,
    pub quant: [Option<[u16; 64]>; 4],
    pub dc: [Option<HuffmanSpec>; 4],
    pub ac: [Option<HuffmanSpec>; 4],
    pub restart_interval: u16,
    /// Arithmetic coding conditioning (DAC segments).
    pub conditioning: Conditioning,
    pub frame: Option<Frame>,
    pub jfif: bool,
    /// The Adobe segment's colour transform.
    pub adobe: Option<u8>,
    /// The colour conversion a container gives (a TIFF's photometric interpretation), used
    /// instead of guessing from the markers.
    pub given: Option<Convert>,
    pub exif: Option<&'a [u8]>,
    pub xmp: Option<&'a [u8]>,
    /// ICC profile pieces: sequence number, count, bytes.
    icc: Vec<(u8, u8, &'a [u8])>,
    scans: usize,
}

fn be16(d: &[u8], at: usize) -> usize {
    u16::from_be_bytes([d[at], d[at + 1]]) as usize
}

impl<'a> Parser<'a> {
    pub fn new(data: &'a [u8]) -> Result<Parser<'a>, Error> {
        if data.len() < 2 || data[0] != 0xFF || data[1] != 0xD8 {
            return Err(Error::Invalid("not a JPEG file"));
        }
        Ok(Parser {
            data,
            pos: 2,
            quant: [None; 4],
            dc: Default::default(),
            ac: Default::default(),
            restart_interval: 0,
            conditioning: Conditioning::default(),
            frame: None,
            jfif: false,
            adobe: None,
            given: None,
            exif: None,
            xmp: None,
            icc: Vec::new(),
            scans: 0,
        })
    }

    /// Reads markers up to the next scan or the end of the image.
    pub fn next(&mut self) -> Result<Event, Error> {
        loop {
            let at = next_marker(self.data, self.pos).ok_or(Error::Truncated)?;
            let marker = self.data[at + 1];
            self.pos = at + 2;
            match marker {
                0xD9 => return Ok(Event::End),
                // Restart markers out of place and TEM carry nothing.
                0xD0..=0xD7 | 0x01 => continue,
                0xD8 => return Err(Error::Invalid("second start of image")),
                _ => {}
            }
            let seg = self.segment()?;
            match marker {
                0xC0..=0xC2 | 0xC9 | 0xCA => self.frame(marker, seg)?,
                0xC3 | 0xC5..=0xC7 | 0xCB | 0xCD..=0xCF => {
                    return Err(Error::Unsupported("lossless or hierarchical JPEG"));
                }
                0xCC => self.conditioning(seg)?,
                0xC4 => self.huffman(seg)?,
                0xDB => self.quantisation(seg)?,
                0xDD => {
                    if seg.len() != 2 {
                        return Err(Error::Invalid("restart interval length"));
                    }
                    self.restart_interval = be16(seg, 0) as u16;
                }
                0xDA => return Ok(Event::Scan(self.scan(seg)?)),
                0xE0..=0xEF => self.application(marker, seg),
                // Comments and line counts don't change the decoding.
                0xFE | 0xDC => {}
                _ => return Err(Error::Invalid("unknown marker")),
            }
        }
    }

    /// The current marker's segment (after its length), stepping past it.
    fn segment(&mut self) -> Result<&'a [u8], Error> {
        let d = self.data;
        if self.pos + 2 > d.len() {
            return Err(Error::Truncated);
        }
        let len = be16(d, self.pos);
        if len < 2 {
            return Err(Error::Invalid("segment length"));
        }
        let end = self.pos + len;
        if end > d.len() {
            return Err(Error::Truncated);
        }
        let seg = &d[self.pos + 2..end];
        self.pos = end;
        Ok(seg)
    }

    fn frame(&mut self, marker: u8, d: &[u8]) -> Result<(), Error> {
        if self.frame.is_some() {
            return Err(Error::Invalid("second frame header"));
        }
        if d.len() < 6 || d.len() != 6 + 3 * d[5] as usize {
            return Err(Error::Invalid("frame header length"));
        }
        let precision = d[0];
        if precision != 8 && precision != 12 {
            return Err(Error::Unsupported("sample precision"));
        }
        let (height, width, n) = (be16(d, 1), be16(d, 3), d[5] as usize);
        if height == 0 {
            return Err(Error::Unsupported("height given after the first scan"));
        }
        if width == 0 || n == 0 {
            return Err(Error::Invalid("empty frame"));
        }
        if n > MAX_COMPONENTS {
            return Err(Error::Unsupported("more than 10 components"));
        }
        if width > MAX_DIMENSION || height > MAX_DIMENSION {
            return Err(Error::TooLarge(dovo_base::pixels::PictureError::Size));
        }
        let mut comps: Vec<Component> = Vec::with_capacity(n);
        for i in 0..n {
            let c = &d[6 + 3 * i..9 + 3 * i];
            let (h, v) = ((c[1] >> 4) as usize, (c[1] & 15) as usize);
            if !(1..=4).contains(&h) || !(1..=4).contains(&v) {
                return Err(Error::Invalid("sampling factors"));
            }
            if c[2] > 3 {
                return Err(Error::Invalid("quantisation table slot"));
            }
            // A repeated id (seen in some files) becomes one past the largest so far.
            let mut id = c[0];
            if comps.iter().any(|p| p.id == id) {
                id = comps.iter().map(|p| p.id).max().unwrap_or(0).wrapping_add(1);
            }
            comps.push(Component { id, h, v, tq: c[2] as usize, dw: 0, dh: 0, wb: 0, hb: 0, bw: 0, bh: 0 });
        }
        let hmax = comps.iter().map(|c| c.h).max().unwrap_or(1);
        let vmax = comps.iter().map(|c| c.v).max().unwrap_or(1);
        let (mcus_x, mcus_y) = (width.div_ceil(8 * hmax), height.div_ceil(8 * vmax));
        for c in &mut comps {
            c.dw = (width * c.h).div_ceil(hmax);
            c.dh = (height * c.v).div_ceil(vmax);
            c.wb = c.dw.div_ceil(8);
            c.hb = c.dh.div_ceil(8);
            c.bw = mcus_x * c.h;
            c.bh = mcus_y * c.v;
        }
        self.frame = Some(Frame { marker, precision, width, height, comps, hmax, vmax, mcus_x, mcus_y });
        Ok(())
    }

    /// A DAC segment: per table, the DC bounds (L in the low nibble, U in the high one, L <= U)
    /// or the AC split (1..=63).
    fn conditioning(&mut self, d: &[u8]) -> Result<(), Error> {
        if !d.len().is_multiple_of(2) {
            return Err(Error::Invalid("conditioning length"));
        }
        for e in d.as_chunks::<2>().0 {
            let (class, slot, v) = (e[0] >> 4, (e[0] & 15) as usize, e[1]);
            if class > 1 || slot > 3 {
                return Err(Error::Invalid("conditioning table"));
            }
            let c = &mut self.conditioning;
            if class == 0 {
                let (l, u) = (v & 15, v >> 4);
                if l > u {
                    return Err(Error::Invalid("conditioning bounds"));
                }
                (c.dc_l[slot], c.dc_u[slot]) = (l, u);
            } else {
                if !(1..=63).contains(&v) {
                    return Err(Error::Invalid("conditioning split"));
                }
                c.ac_k[slot] = v;
            }
        }
        Ok(())
    }

    fn quantisation(&mut self, mut d: &[u8]) -> Result<(), Error> {
        while !d.is_empty() {
            let (pq, tq) = ((d[0] >> 4) as usize, (d[0] & 15) as usize);
            if pq > 1 || tq > 3 {
                return Err(Error::Invalid("quantisation table"));
            }
            let len = 1 + 64 * (pq + 1);
            if d.len() < len {
                return Err(Error::Invalid("quantisation table length"));
            }
            let mut t = [0u16; 64];
            for (i, &pos) in ZIGZAG[..64].iter().enumerate() {
                t[pos] = if pq == 1 { be16(d, 1 + 2 * i) as u16 } else { d[1 + i] as u16 };
            }
            self.quant[tq] = Some(t);
            d = &d[len..];
        }
        Ok(())
    }

    fn huffman(&mut self, mut d: &[u8]) -> Result<(), Error> {
        while !d.is_empty() {
            if d.len() < 17 {
                return Err(Error::Invalid("Huffman table length"));
            }
            let ac = d[0] & 0x10 != 0;
            let slot = (d[0] & !0x10) as usize;
            let counts: [u8; 16] = d[1..17].try_into().expect("16 counts");
            let total: usize = counts.iter().map(|&c| c as usize).sum();
            if slot > 3 || total > 256 || d.len() < 17 + total {
                return Err(Error::Invalid("Huffman table"));
            }
            let spec = HuffmanSpec { counts, values: d[17..17 + total].to_vec() };
            if ac {
                self.ac[slot] = Some(spec);
            } else {
                self.dc[slot] = Some(spec);
            }
            d = &d[17 + total..];
        }
        Ok(())
    }

    fn scan(&mut self, d: &[u8]) -> Result<Scan, Error> {
        let frame = self.frame.as_ref().ok_or(Error::Invalid("scan before the frame header"))?;
        let n = d.first().copied().unwrap_or(0) as usize;
        if n == 0 || n > 4 || d.len() != 4 + 2 * n {
            return Err(Error::Invalid("scan header"));
        }
        let mut comps: Vec<ScanComponent> = Vec::with_capacity(n);
        let mut ids: Vec<u8> = Vec::with_capacity(n);
        for i in 0..n {
            let mut id = d[1 + 2 * i];
            // Repeated ids get the same treatment as in the frame header.
            if ids.contains(&id) {
                id = ids.iter().copied().max().unwrap_or(0).wrapping_add(1);
            }
            ids.push(id);
            let index = frame.comps.iter().position(|c| c.id == id).ok_or(Error::Invalid("scan component"))?;
            let t = d[2 + 2 * i];
            let (td, ta) = ((t >> 4) as usize, (t & 15) as usize);
            if td > 3 || ta > 3 {
                return Err(Error::Invalid("Huffman table slot"));
            }
            comps.push(ScanComponent { index, td, ta });
        }
        if n > 1 && comps.iter().map(|c| frame.comps[c.index].h * frame.comps[c.index].v).sum::<usize>() > MAX_BLOCKS_IN_MCU {
            return Err(Error::Invalid("MCU size"));
        }
        let a = d[3 + 2 * n];
        let scan = Scan { comps, ss: d[1 + 2 * n], se: d[2 + 2 * n], ah: a >> 4, al: a & 15, data: self.pos };
        self.scans += 1;
        Ok(scan)
    }

    fn application(&mut self, marker: u8, d: &'a [u8]) {
        const XMP: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";
        // Only segments before the first scan describe the picture.
        if self.scans > 0 {
            return;
        }
        match marker {
            0xE0 if d.len() >= 14 && d.starts_with(b"JFIF\0") => self.jfif = true,
            0xE1 if d.starts_with(b"Exif\0\0") && self.exif.is_none() => self.exif = Some(&d[6..]),
            0xE1 if d.starts_with(XMP) && self.xmp.is_none() => self.xmp = Some(&d[XMP.len()..]),
            0xE2 if d.len() >= 14 && d.starts_with(b"ICC_PROFILE\0") => self.icc.push((d[12], d[13], &d[14..])),
            0xEE if d.len() >= 12 && d.starts_with(b"Adobe") => self.adobe = Some(d[11]),
            _ => {}
        }
    }

    /// The ICC profile, when all its pieces are there and agree on their count.
    pub fn icc(&self) -> Option<Vec<u8>> {
        let count = self.icc.first()?.1;
        if count == 0 || self.icc.len() != count as usize || self.icc.iter().any(|p| p.1 != count) {
            return None;
        }
        let mut out = Vec::new();
        for seq in 1..=count {
            let piece = self.icc.iter().find(|p| p.0 == seq)?;
            out.extend_from_slice(piece.2);
        }
        Some(out)
    }
}
