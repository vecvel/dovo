//! RealVideo 1.0–4.0 decoders (`V_REAL/RV10`, `V_REAL/RV20`, `V_REAL/RV30`, `V_REAL/RV40`).

pub mod rv12;
pub mod rv34;
pub mod tables;

use crate::codec::real_audio::RealVideoHeader;
use crate::decoders::video::{
    ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoDecoder, VideoPicture,
};
use crate::types::Track;

/// Opens a RealVideo decoder from `track`, or `None` when the codec id or private header is not
/// a supported RealVideo stream.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    match track.codec_id.as_str() {
        "V_REAL/RV10" | "V_REAL/RV20" | "V_REAL/RVTR" => {
            rv12::RealVideo12Decoder::new(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>)
        }
        "V_REAL/RV30" | "V_REAL/RV40" => {
            rv34::RealVideo34Decoder::new(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>)
        }
        _ => None,
    }
}

/// Parses a `Track`'s `codec_private` into a `RealVideoHeader`, filling in `four_cc` / size from
/// the track if needed.
pub(crate) fn parse_header(track: &Track) -> Option<RealVideoHeader> {
    let config = track.codec_private.as_deref()?;
    RealVideoHeader::parse(config)
}

/// Zero-padded packet buffer so bit peeks near the end never read out of bounds.
pub(crate) struct PaddedBuffer {
    bytes: Vec<u8>,
    count: usize,
}

impl PaddedBuffer {
    const PADDING: usize = 16;

    pub fn new() -> Self {
        Self { bytes: vec![0u8; Self::PADDING], count: 0 }
    }

    pub fn load(&mut self, data: &[u8]) {
        self.count = data.len();
        self.bytes.resize(self.count + Self::PADDING, 0);
        self.bytes[..self.count].copy_from_slice(data);
        self.bytes[self.count..].fill(0);
    }
}

/// Big-endian bit reader over `[start, end)` of a `PaddedBuffer`.
#[derive(Clone, Copy)]
pub(crate) struct BitReader<'a> {
    base: &'a [u8],
    pub position: usize,
    pub end_bit: usize,
}

impl<'a> BitReader<'a> {
    pub fn new(buffer: &'a PaddedBuffer, from_byte: usize, to_byte: usize) -> Self {
        let clamped_end = to_byte.min(buffer.count);
        let clamped_start = from_byte.min(clamped_end);
        Self {
            base: &buffer.bytes,
            position: clamped_start * 8,
            end_bit: clamped_end * 8,
        }
    }

    #[inline]
    pub fn bits_left(&self) -> isize {
        self.end_bit as isize - self.position as isize
    }

    #[inline]
    pub fn overrun(&self) -> bool {
        self.position > self.end_bit
    }

    #[inline]
    pub fn peek(&self, n: usize) -> u32 {
        if n == 0 {
            return 0;
        }
        let byte = self.position >> 3;
        if byte >= (self.end_bit >> 3) + 8 {
            return 0;
        }
        let word = u64::from_be_bytes(self.base[byte..byte + 8].try_into().unwrap());
        ((word << (self.position & 7)) >> (64 - n)) as u32
    }

    #[inline]
    pub fn skip(&mut self, n: usize) {
        self.position += n;
    }

    #[inline]
    pub fn read(&mut self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n) as i32;
        self.position += n;
        v
    }

    #[inline]
    pub fn flag(&mut self) -> bool {
        self.read(1) == 1
    }

    #[inline]
    pub fn vlc(&mut self, table: &VlcTable) -> Option<i32> {
        table.read(self)
    }

    /// An interleaved exponential-Golomb number: each data bit follows a 0, a 1 ends it.
    #[inline]
    pub fn interleaved_golomb(&mut self) -> Option<i32> {
        let mut value: i32 = 1;
        while self.read(1) == 0 {
            value = (value << 1) | self.read(1);
            if value >= (1 << 30) || self.overrun() {
                return None;
            }
        }
        Some(value - 1)
    }

    /// The signed form: 1, -1, 2, -2, ... for 1, 2, 3, 4, ....
    #[inline]
    pub fn interleaved_signed_golomb(&mut self) -> Option<i32> {
        let k = self.interleaved_golomb()?;
        Some(if (k & 1) != 0 { (k + 1) >> 1 } else { -(k >> 1) })
    }
}

/// Two-level prefix-code lookup table (9-bit root table, second-level subtables for longer codes).
pub(crate) struct VlcTable {
    table: Vec<i32>,
}

impl VlcTable {
    const ROOT_BITS: usize = 9;

    pub fn from_codes(codes: &[(u32, usize, i32)]) -> Self {
        let root = Self::ROOT_BITS;
        let mut table = vec![0i32; 1 << root];
        let mut groups: std::collections::BTreeMap<usize, Vec<(u32, usize, i32)>> =
            std::collections::BTreeMap::new();
        for &(code, length, symbol) in codes {
            if length == 0 {
                continue;
            }
            if length <= root {
                let base = (code as usize) << (root - length);
                let count = 1usize << (root - length);
                let entry = (symbol << 8) | (length as i32);
                for k in 0..count {
                    table[base + k] = entry;
                }
            } else {
                let prefix = (code >> (length - root)) as usize;
                groups.entry(prefix).or_default().push((code, length, symbol));
            }
        }
        for (prefix, list) in groups {
            let max_len = list.iter().map(|c| c.1).max().unwrap();
            let width = max_len - root;
            let offset = table.len();
            table.resize(offset + (1 << width), 0);
            for (code, length, symbol) in list {
                let rem_len = length - root;
                let rest = (code as usize) & ((1usize << rem_len) - 1);
                let base = rest << (width - rem_len);
                let count = 1usize << (width - rem_len);
                let entry = (symbol << 8) | (rem_len as i32);
                for k in 0..count {
                    table[offset + base + k] = entry;
                }
            }
            table[prefix] = ((offset as i32) << 8) | 0x80 | (width as i32);
        }
        Self { table }
    }

    pub fn from_bitstrings(items: &[(&str, i32)]) -> Self {
        let mut codes = Vec::with_capacity(items.len());
        for &(bits, sym) in items {
            let mut code = 0u32;
            let mut len = 0usize;
            for b in bits.bytes() {
                if b == b'0' || b == b'1' {
                    code = (code << 1) | u32::from(b == b'1');
                    len += 1;
                }
            }
            codes.push((code, len, sym));
        }
        Self::from_codes(&codes)
    }

    /// Canonical codes from lengths in symbol order (`0` = no code).
    pub fn from_canonical_lengths<F: Fn(usize) -> i32>(lengths: &[u8], offset_sub: u8, symbols: F) -> Self {
        let mut counts = [0u32; 33];
        for &raw in lengths {
            let l = raw.saturating_sub(offset_sub) as usize;
            if l > 0 && l < 33 {
                counts[l] += 1;
            }
        }
        let mut next = [0u32; 33];
        for l in 1..33 {
            next[l] = (next[l - 1] + counts[l - 1]) << 1;
        }
        let mut codes = Vec::new();
        for (i, &raw) in lengths.iter().enumerate() {
            let l = raw.saturating_sub(offset_sub) as usize;
            if l > 0 && l < 33 {
                codes.push((next[l], l, symbols(i)));
                next[l] += 1;
            }
        }
        Self::from_codes(&codes)
    }

    /// Codes in code order given by their lengths (each the next value at its length).
    pub fn from_ordered_lengths(lengths: &[u8], symbols: &[i32]) -> Self {
        let mut acc = 0u64;
        let mut codes = Vec::new();
        for (&raw_l, &sym) in lengths.iter().zip(symbols.iter()) {
            let l = raw_l as usize;
            if l > 0 && l <= 32 {
                codes.push(((acc >> (32 - l)) as u32, l, sym));
                acc = acc.wrapping_add(1u64 << (32 - l));
            }
        }
        Self::from_codes(&codes)
    }

    #[inline]
    pub fn read(&self, r: &mut BitReader<'_>) -> Option<i32> {
        let mut entry = self.table[r.peek(Self::ROOT_BITS) as usize];
        if (entry & 0x80) != 0 {
            r.skip(Self::ROOT_BITS);
            let width = (entry & 0x7F) as usize;
            let offset = (entry >> 8) as usize;
            entry = self.table[offset + r.peek(width) as usize];
        }
        let length = (entry & 0x7F) as usize;
        if length == 0 {
            return None;
        }
        r.skip(length);
        Some(entry >> 8)
    }
}

/// One plane with `border` replicated samples on every side.
pub(crate) struct Plane {
    pub width: usize,
    pub height: usize,
    pub stride: usize,
    pub border: usize,
    pub storage: Vec<u8>,
    rows: usize,
}

impl Plane {
    pub fn new(width: usize, height: usize, border: usize) -> Self {
        let stride = (width + 2 * border + 15) & !15;
        let rows = height + 2 * border;
        Self {
            width,
            height,
            stride,
            border,
            storage: vec![128u8; stride * rows],
            rows,
        }
    }

    #[inline]
    pub fn origin_offset(&self) -> usize {
        self.border * self.stride + self.border
    }

    #[inline]
    pub fn index(&self, x: isize, y: isize) -> usize {
        (self.origin_offset() as isize + y * self.stride as isize + x) as usize
    }

    #[inline]
    pub fn ptr(&self, x: isize, y: isize) -> *const u8 {
        unsafe { self.storage.as_ptr().add(self.index(x, y)) }
    }

    #[inline]
    pub fn mut_ptr(&mut self, x: isize, y: isize) -> *mut u8 {
        let idx = self.index(x, y);
        unsafe { self.storage.as_mut_ptr().add(idx) }
    }

    /// Replicates the samples of the `visible_width` x `visible_height` picture into the border
    /// and over everything right of and below it.
    pub fn extend_edges(&mut self, visible_width: usize, visible_height: usize) {
        let w = visible_width.min(self.width);
        let h = visible_height.min(self.height);
        if w == 0 || h == 0 {
            return;
        }
        let origin = self.origin_offset();
        let right = self.stride - self.border - w;
        for y in 0..h {
            let row = origin + y * self.stride;
            let left_val = self.storage[row];
            let right_val = self.storage[row + w - 1];
            self.storage[row - self.border..row].fill(left_val);
            self.storage[row + w..row + w + right].fill(right_val);
        }
        let first_start = origin - self.border;
        for y in 1..=self.border {
            let dst = first_start - y * self.stride;
            self.storage.copy_within(first_start..first_start + self.stride, dst);
        }
        let last_start = origin + (h - 1) * self.stride - self.border;
        let bottom_rows = self.rows - self.border - h;
        for y in 1..=bottom_rows {
            let dst = last_start + y * self.stride;
            self.storage.copy_within(last_start..last_start + self.stride, dst);
        }
    }
}

/// A decoded 4:2:0 planar picture at macroblock-aligned coded size.
pub(crate) struct PlanarFrame {
    pub y: Plane,
    pub cb: Plane,
    pub cr: Plane,
    pub width: usize,
    pub height: usize,
}

impl PlanarFrame {
    const LUMA_BORDER: usize = 48;
    const CHROMA_BORDER: usize = 24;

    pub fn new(width: usize, height: usize) -> Self {
        Self {
            y: Plane::new(width, height, Self::LUMA_BORDER),
            cb: Plane::new(width / 2, height / 2, Self::CHROMA_BORDER),
            cr: Plane::new(width / 2, height / 2, Self::CHROMA_BORDER),
            width,
            height,
        }
    }

    pub fn extend_edges(&mut self, visible_width: usize, visible_height: usize) {
        self.y.extend_edges(visible_width, visible_height);
        self.cb.extend_edges(visible_width.div_ceil(2), visible_height.div_ceil(2));
        self.cr.extend_edges(visible_width.div_ceil(2), visible_height.div_ceil(2));
    }

    pub fn to_video_picture(
        &self,
        visible_w: usize,
        visible_h: usize,
        pts_ns: i64,
        duration_ns: Option<i64>,
    ) -> VideoPicture {
        let w = visible_w.min(self.width);
        let h = visible_h.min(self.height);
        let cw = w.div_ceil(2);
        let ch = h.div_ceil(2);

        let mut y_out = Vec::with_capacity(w * h);
        for row in 0..h {
            let off = self.y.index(0, row as isize);
            y_out.extend_from_slice(&self.y.storage[off..off + w]);
        }

        let mut cb_out = Vec::with_capacity(cw * ch);
        let mut cr_out = Vec::with_capacity(cw * ch);
        for row in 0..ch {
            let cb_off = self.cb.index(0, row as isize);
            let cr_off = self.cr.index(0, row as isize);
            cb_out.extend_from_slice(&self.cb.storage[cb_off..cb_off + cw]);
            cr_out.extend_from_slice(&self.cr.storage[cr_off..cr_off + cw]);
        }

        VideoPicture {
            planes: PicturePlanes::U8 {
                y: y_out,
                cb: cb_out,
                cr: cr_out,
                y_stride: w,
                c_stride: cw,
            },
            width: w,
            height: h,
            bit_depth: 8,
            chroma_shift_x: 1,
            chroma_shift_y: 1,
            is_rgb: false,
            pts_ns,
            duration_ns,
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour: VideoColour::default(),
            chroma_siting: ChromaSiting::Left,
            sar: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::TrackKind;

    #[test]
    fn open_rv10_rv20_rv30_rv40_and_init_tables() {
        for (cid, fcc, extra) in [
            ("V_REAL/RV10", b"RV10", [0x01, 0x00, 0x10, 0x00, 0x10, 0x00, 0x10, 0x00]),
            ("V_REAL/RV20", b"RV20", [0x01, 0x00, 0x10, 0x00, 0x20, 0x20, 0x00, 0x00]),
            ("V_REAL/RV30", b"RV30", [0x01, 0x00, 0x10, 0x00, 0x30, 0x20, 0x00, 0x00]),
            ("V_REAL/RV40", b"RV40", [0x01, 0x00, 0x10, 0x00, 0x40, 0x00, 0x00, 0x00]),
        ] {
            let mut vido = Vec::new();
            vido.extend_from_slice(&34u32.to_be_bytes());
            vido.extend_from_slice(b"VIDO");
            vido.extend_from_slice(fcc);
            vido.extend_from_slice(&320u16.to_be_bytes());
            vido.extend_from_slice(&240u16.to_be_bytes());
            vido.extend_from_slice(&[0; 10]);
            vido.extend_from_slice(&extra);
            let track = Track {
                kind: TrackKind::Video,
                codec_id: cid.to_string(),
                codec_private: Some(vido),
                width: 320,
                height: 240,
                ..Default::default()
            };
            let mut dec = open(&track).unwrap_or_else(|| panic!("failed to open {cid}"));
            assert_eq!(dec.width(), 320);
            assert_eq!(dec.height(), 240);
            assert!(dec.flush().is_empty());
            // Empty / truncated packet must not panic.
            assert!(dec.decode(&[0], 0, None, true).is_empty());
            dec.reset();
        }
    }

    #[test]
    fn rv10_decode_single_mb_intra_frame() {
        let mut vido = Vec::new();
        vido.extend_from_slice(&34u32.to_be_bytes());
        vido.extend_from_slice(b"VIDORV10");
        vido.extend_from_slice(&16u16.to_be_bytes());
        vido.extend_from_slice(&16u16.to_be_bytes());
        vido.extend_from_slice(&[0; 10]);
        vido.extend_from_slice(&[0x01, 0x00, 0x10, 0x00, 0x10, 0x00, 0x00, 0x00]);
        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_REAL/RV10".to_string(),
            codec_private: Some(vido),
            width: 16,
            height: 16,
            ..Default::default()
        };
        let mut dec = open(&track).unwrap();
        // Build 1-slice RV10 I-frame:
        // Header: 0 (marker), 0 (I), 0 (not PB), 01000 (qscale=8), 100 (peek(12)!=0, skip 3)
        // MB 0: mcbpcIntra "1" (0 -> intra, cbpc=0), cbpy "0011" (0), 6x DC=128 (10000000)
        let mut bits = Vec::<u8>::new();
        let mut push_bits = |val: u32, n: usize, acc: &mut (u32, usize)| {
            acc.0 = (acc.0 << n) | (val & ((1 << n) - 1));
            acc.1 += n;
            while acc.1 >= 8 {
                acc.1 -= 8;
                bits.push(((acc.0 >> acc.1) & 0xFF) as u8);
            }
        };
        let mut acc = (0u32, 0usize);
        push_bits(0, 1, &mut acc);
        push_bits(0, 1, &mut acc);
        push_bits(0, 1, &mut acc);
        push_bits(0b01000, 5, &mut acc);
        push_bits(0b100, 3, &mut acc);
        push_bits(0b1_0011, 5, &mut acc);
        for _ in 0..6 {
            push_bits(128, 8, &mut acc);
        }
        if acc.1 > 0 {
            bits.push(((acc.0 << (8 - acc.1)) & 0xFF) as u8);
        }

        let mut pkt = Vec::new();
        pkt.push(0); // 1 slice
        pkt.extend_from_slice(&1u32.to_le_bytes());
        pkt.extend_from_slice(&0u32.to_le_bytes());
        pkt.extend_from_slice(&bits);

        let pics = dec.decode(&pkt, 5000, None, true);
        assert_eq!(pics.len(), 1);
        assert_eq!(pics[0].width, 16);
        assert_eq!(pics[0].height, 16);
        assert_eq!(pics[0].pts_ns, 5000);
        if let PicturePlanes::U8 { y, cb, cr, .. } = &pics[0].planes {
            assert!(y.iter().all(|&v| v == 128));
            assert!(cb.iter().all(|&v| v == 128));
            assert!(cr.iter().all(|&v| v == 128));
        } else {
            panic!("expected U8");
        }
    }
}
