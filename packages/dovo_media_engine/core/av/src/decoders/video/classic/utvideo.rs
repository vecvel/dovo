//! Ut Video lossless intra video decoder.
//!
//! Supports 8-bit (`UL*`), 10-bit pro (`UQ*`), and packed (`UM*`) streams in 4:2:0 / 4:2:2 / 4:4:4
//! Y'CbCr and RGB(A) (green-difference planes). Each plane carries per-symbol Huffman code lengths
//! (or fixed-width bit groups for packed streams) and is partitioned into horizontal slices of
//! whole rows, followed by frame-wide none, left, gradient, or median prediction (per field when
//! interlaced).

use dovo_base::io;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};

const MAX_DIMENSION: usize = 16384;
const BIT_PADDING: usize = 16;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Gbr,
    Gbra,
    Yuv420,
    Yuv422,
    Yuv444,
}

/// Lossless intra decoder for Ut Video (`UL*` / `UQ*` / `UM*`) streams.
pub struct UtVideoDecoder {
    width: usize,
    height: usize,
    kind: Kind,
    plane_count: usize,
    pro: bool,
    packed: bool,
    slices: usize,
    interlaced: bool,
}

impl UtVideoDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        if width == 0 || height == 0 || width > MAX_DIMENSION || height > MAX_DIMENSION {
            return None;
        }
        let tag = config.tag.to_ascii_uppercase();
        if tag.len() < 4 {
            return None;
        }
        let pro = tag.starts_with("UQ");
        let packed = tag.starts_with("UM");
        let kind = match &tag[2..4] {
            "RG" => Kind::Gbr,
            "RA" => Kind::Gbra,
            "Y0" | "H0" => Kind::Yuv420,
            "Y2" | "H2" => Kind::Yuv422,
            "Y4" | "H4" => Kind::Yuv444,
            _ => return None,
        };
        let plane_count = if kind == Kind::Gbra { 4 } else { 3 };
        if kind == Kind::Yuv420 && ((width & 1) != 0 || (height & 1) != 0) {
            return None;
        }
        if kind == Kind::Yuv422 && (width & 1) != 0 {
            return None;
        }

        let e = &config.extra;
        let (slices, interlaced) = if packed {
            if e.len() < 16 {
                return None;
            }
            ((e[9] as usize) + 1, false)
        } else if !pro {
            if e.len() < 16 {
                return None;
            }
            let flags = io::u32_le(e, 12) as usize;
            ((flags >> 24) + 1, (flags & 0x800) != 0)
        } else {
            if e.len() < 8 {
                return None;
            }
            (1, false)
        };

        Some(Self {
            width,
            height,
            kind,
            plane_count,
            pro,
            packed,
            slices,
            interlaced,
        })
    }

    fn plane_size(&self, p: usize) -> (usize, usize) {
        if p != 1 && p != 2 {
            return (self.width, self.height);
        }
        match self.kind {
            Kind::Yuv420 => (self.width >> 1, self.height >> 1),
            Kind::Yuv422 => (self.width >> 1, self.height),
            _ => (self.width, self.height),
        }
    }

    fn layout(&self) -> FrameLayout {
        match self.kind {
            Kind::Gbr | Kind::Gbra => FrameLayout::Gbr,
            Kind::Yuv420 => FrameLayout::Yuv {
                shift_x: 1,
                shift_y: 1,
            },
            Kind::Yuv422 => FrameLayout::Yuv {
                shift_x: 1,
                shift_y: 0,
            },
            Kind::Yuv444 => FrameLayout::Yuv {
                shift_x: 0,
                shift_y: 0,
            },
        }
    }

    /// Rows of a plane's slices end on multiples of this (4:2:0 luma pairs rows; fields double it).
    fn row_mask(&self, p: usize) -> usize {
        let luma_pairs = self.kind == Kind::Yuv420 && p == 0;
        if self.interlaced {
            if luma_pairs { !3 } else { !1 }
        } else if luma_pairs {
            !1
        } else {
            !0
        }
    }

    /// Builds a decoding table from per-symbol lengths, or returns the single fill symbol when
    /// one length is 0.
    fn build_table(lengths: &[u8]) -> Option<(Option<VlcTable>, Option<usize>)> {
        let mut entries: Vec<(usize, usize)> = Vec::new();
        for (i, &l) in lengths.iter().enumerate() {
            if l == 0 {
                return Some((None, Some(i)));
            }
            if l == 255 {
                continue;
            }
            if l > 32 {
                return None;
            }
            entries.push((l as usize, i));
        }
        if entries.is_empty() {
            return None;
        }
        entries.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
        let mut codes = vec![0u32; lengths.len()];
        let mut lens = vec![0u8; lengths.len()];
        let mut next = 0u64;
        for (length, symbol) in entries {
            if next >= (1u64 << 32) {
                return None;
            }
            codes[symbol] = (next >> (32 - length)) as u32;
            lens[symbol] = length as u8;
            next += 1u64 << (32 - length);
        }
        Some((Some(VlcTable::new(&codes, &lens, 11)), None))
    }

    /// Reads one plane's slices: `offsets` points at the slice end offsets, `data` after them.
    #[allow(clippy::too_many_arguments)]
    fn read_plane(
        &self,
        b: &[u8],
        offsets: usize,
        data: usize,
        lengths: &[u8],
        p: usize,
        out: &mut [u16],
        left_predicted: bool,
        depth_mask: u16,
    ) -> bool {
        let (w, h) = self.plane_size(p);
        let mask = self.row_mask(p);
        let start: u16 = if depth_mask == 0xFF { 0x80 } else { 0x200 };
        let Some((table, fill)) = Self::build_table(lengths) else {
            return false;
        };
        let mut swapped = Vec::new();
        let mut end = 0usize;
        for s in 0..self.slices {
            let first = end;
            end = (h * (s + 1) / self.slices) & mask;
            if end > h {
                return false;
            }
            if let Some(fill_sym) = fill {
                let mut prev = start;
                for y in first..end {
                    let row = y * w;
                    for x in 0..w {
                        let mut v = fill_sym as u16;
                        if left_predicted {
                            prev = prev.wrapping_add(v) & depth_mask;
                            v = prev;
                        }
                        out[row + x] = v;
                    }
                }
                continue;
            }
            let Some(ref vlc_table) = table else {
                return false;
            };
            let slice_start = if s == 0 {
                0
            } else {
                io::u32_le(b, offsets + 4 * (s - 1)) as usize
            };
            let slice_end = io::u32_le(b, offsets + 4 * s) as usize;
            if slice_end <= slice_start {
                return false;
            }
            let Some(abs_end) = data.checked_add(slice_end) else {
                return false;
            };
            if abs_end > b.len() {
                return false;
            }
            let size = slice_end - slice_start;
            let padded_len = ((size + 3) & !3) + BIT_PADDING;
            swapped.clear();
            swapped.resize(padded_len, 0);
            let words = size.div_ceil(4);
            let src_base = data + slice_start;
            for i in 0..words {
                for k in 0..4 {
                    let idx = src_base + i * 4 + k;
                    if idx < b.len() {
                        swapped[i * 4 + 3 - k] = b[idx];
                    }
                }
            }
            let mut r = BitReader::new(&swapped, size);
            let mut prev = start;
            for y in first..end {
                let row = y * w;
                for x in 0..w {
                    let v = if r.bits_left() > 0 {
                        r.vlc(vlc_table).max(0) as u16
                    } else {
                        0
                    };
                    if left_predicted {
                        prev = prev.wrapping_add(v) & depth_mask;
                        out[row + x] = prev;
                    } else {
                        out[row + x] = v;
                    }
                }
                if w > 0 {
                    prev = out[row + w - 1];
                }
            }
        }
        true
    }

    fn decode_eight(&self, b: &[u8], planes: &mut [Vec<u16>]) -> bool {
        let mut at = 0usize;
        let mut starts = Vec::with_capacity(self.plane_count);
        for _ in 0..self.plane_count {
            let Some(hdr_end) = at.checked_add(256).and_then(|v| v.checked_add(4 * self.slices))
            else {
                return false;
            };
            if hdr_end > b.len() {
                return false;
            }
            starts.push(at);
            let last = io::u32_le(b, at + 256 + 4 * (self.slices - 1)) as usize;
            let Some(next) = hdr_end.checked_add(last) else {
                return false;
            };
            if next > b.len() {
                return false;
            }
            at = next;
        }
        if at + 4 > b.len() {
            return false;
        }
        let predictor = (io::u32_le(b, at) >> 8) & 3;
        for (p, &s) in starts.iter().enumerate() {
            if !self.read_plane(
                b,
                s + 256,
                s + 256 + 4 * self.slices,
                &b[s..s + 256],
                p,
                &mut planes[p],
                predictor == 1,
                0xFF,
            ) {
                return false;
            }
            let (w, h) = self.plane_size(p);
            let pairs = self.kind == Kind::Yuv420 && p == 0;
            if predictor == 2 {
                self.restore_gradient(&mut planes[p], w, h, pairs);
            } else if predictor == 3 {
                self.restore_median(&mut planes[p], w, h, pairs);
            }
        }
        true
    }

    fn decode_pro(&mut self, b: &[u8], planes: &mut [Vec<u16>]) -> bool {
        if b.len() < 4 {
            return false;
        }
        let info = io::u32_le(b, 0) as usize;
        self.slices = ((info >> 16) & 0xFF) + 1;
        let predictor = (info >> 8) & 3;
        let mut at = 4usize;
        for (p, plane) in planes.iter_mut().enumerate().take(self.plane_count) {
            let Some(data) = at.checked_add(4 * self.slices) else {
                return false;
            };
            if data + 1024 > b.len() {
                return false;
            }
            let last = io::u32_le(b, at + 4 * (self.slices - 1)) as usize;
            let Some(len_start) = data.checked_add(last) else {
                return false;
            };
            let Some(len_end) = len_start.checked_add(1024) else {
                return false;
            };
            if len_end > b.len() {
                return false;
            }
            if !self.read_plane(
                b,
                at,
                data,
                &b[len_start..len_end],
                p,
                plane,
                predictor == 1,
                0x3FF,
            ) {
                return false;
            }
            at = len_end;
        }
        true
    }

    /// Groups of eight samples: a 3-bit width per group from the control stream (0 = all zero),
    /// then eight values of `width + 1` bits from the packed stream, both read LSB-first.
    fn decode_packed(&self, b: &[u8], planes: &mut [Vec<u16>]) -> bool {
        if b.len() < 12 || b[0] != 1 {
            return false;
        }
        let offset = io::u32_le(b, 4) as usize;
        let Some(ctrl_pos) = offset.checked_add(8) else {
            return false;
        };
        if ctrl_pos + 4 > b.len() {
            return false;
        }
        let mut at = ctrl_pos;
        let controls = io::u32_le(b, at) as usize;
        at += 4;
        if controls > offset {
            return false;
        }
        let mut packed_start = 8usize;
        let mut control_start = 8 + offset - controls;
        let mut sizes = vec![vec![(0usize, 0usize); self.slices]; self.plane_count];
        for row in sizes.iter_mut() {
            for slot in row.iter_mut() {
                if at + 4 > b.len() {
                    return false;
                }
                slot.0 = io::u32_le(b, at) as usize;
                at += 4;
            }
        }
        for row in sizes.iter_mut() {
            for slot in row.iter_mut() {
                if at + 4 > b.len() {
                    return false;
                }
                slot.1 = io::u32_le(b, at) as usize;
                at += 4;
            }
        }

        for (p, plane) in planes.iter_mut().enumerate().take(self.plane_count) {
            let (w, h) = self.plane_size(p);
            let mask = self.row_mask(p);
            let mut end = 0usize;
            for (s, &(packed_sz, ctrl_sz)) in sizes[p].iter().enumerate() {
                let first = end;
                end = (h * (s + 1) / self.slices) & mask;
                let mut packed_bits = LsbBits::new(b, packed_start, packed_sz);
                let mut control_bits = LsbBits::new(b, control_start, ctrl_sz);
                packed_start = packed_start.saturating_add(packed_sz);
                control_start = control_start.saturating_add(ctrl_sz);
                let mut i = first * w;
                let limit = end * w;
                while i < limit {
                    let bits = control_bits.read(3);
                    for k in 0..8 {
                        if i + k >= limit {
                            break;
                        }
                        if bits == 0 {
                            plane[i + k] = 0;
                        } else {
                            let mut v = packed_bits.read(bits + 1) as i32;
                            let sign = 0x80i32 >> (8 - (bits + 1));
                            v = v
                                .wrapping_sub(sign)
                                .wrapping_add((!v & sign) << (8 - bits))
                                & 0xFF;
                            plane[i + k] = v as u16;
                        }
                    }
                    if bits != 0 && limit - i < 8 {
                        let _ = packed_bits.read((bits + 1) * (8 - (limit - i)));
                    }
                    i += 8;
                }
            }
            self.restore_gradient(plane, w, h, self.kind == Kind::Yuv420 && p == 0);
        }
        true
    }

    fn slice_rows(&self, h: usize, pairs: bool) -> Vec<(usize, usize)> {
        let mask = if self.interlaced {
            if pairs { !3 } else { !1 }
        } else if pairs {
            !1
        } else {
            !0
        };
        (0..self.slices)
            .map(|s| {
                let start = (s * h / self.slices) & mask;
                let stop = ((s + 1) * h / self.slices) & mask;
                (start, stop.saturating_sub(start))
            })
            .collect()
    }

    #[inline]
    fn median(a: i32, b: i32, c: i32) -> i32 {
        a.min(b).max(a.max(b).min(c))
    }

    fn restore_median(&self, plane: &mut [u16], w: usize, h: usize, pairs: bool) {
        if w == 0 || h == 0 {
            return;
        }
        let step = if self.interlaced { 2 } else { 1 };
        for (start, rows) in self.slice_rows(h, pairs) {
            let lines = rows / step;
            if lines == 0 {
                continue;
            }
            let mut a = 0i32;
            let mut b = 0i32;
            // First line (of each field): left prediction from 0x80; second field continues it.
            let mut acc = 0i32;
            for f in 0..step {
                let row = (start + f) * w;
                if f == 0 {
                    plane[row] = ((plane[row] as i32 + 0x80) & 0xFF) as u16;
                    acc = 0;
                }
                for x in 0..w {
                    acc = (acc + plane[row + x] as i32) & 0xFF;
                    plane[row + x] = acc as u16;
                }
            }
            if lines <= 1 {
                continue;
            }
            let continuous = |plane: &mut [u16], row: usize, above: usize, a: &mut i32, b: &mut i32| {
                let mut l = *a;
                let mut lt = *b;
                for x in 0..w {
                    let t = plane[above + x] as i32;
                    l = (Self::median(l, t, (l + t - lt) & 0xFF) + plane[row + x] as i32) & 0xFF;
                    lt = t;
                    plane[row + x] = l as u16;
                }
                *a = l;
                *b = lt;
            };
            for line in 1..lines {
                let row = (start + line * step) * w;
                let above = row - step * w;
                if line == 1 {
                    // First sample predicted from above, the rest by median.
                    let mut c = plane[above] as i32;
                    plane[row] = ((plane[row] as i32 + c) & 0xFF) as u16;
                    a = plane[row] as i32;
                    b = a;
                    for x in 1..w {
                        b = plane[above + x] as i32;
                        let v = (plane[row + x] as i32
                            + Self::median(a, b, (a + b - c) & 0xFF))
                            & 0xFF;
                        plane[row + x] = v as u16;
                        c = b;
                        a = v;
                    }
                } else {
                    continuous(plane, row, above, &mut a, &mut b);
                }
                if step == 2 {
                    continuous(plane, row + w, row - w, &mut a, &mut b);
                }
            }
        }
    }

    fn restore_gradient(&self, plane: &mut [u16], w: usize, h: usize, pairs: bool) {
        if w == 0 || h == 0 {
            return;
        }
        let step = if self.interlaced { 2 } else { 1 };
        for (start, rows) in self.slice_rows(h, pairs) {
            let lines = rows / step;
            if lines == 0 {
                continue;
            }
            let mut acc = 0i32;
            for f in 0..step {
                let row = (start + f) * w;
                if f == 0 {
                    plane[row] = ((plane[row] as i32 + 0x80) & 0xFF) as u16;
                    acc = 0;
                }
                for x in 0..w {
                    acc = (acc + plane[row + x] as i32) & 0xFF;
                    plane[row + x] = acc as u16;
                }
            }
            if lines <= 1 {
                continue;
            }
            for line in 1..lines {
                let row = (start + line * step) * w;
                let above = row - step * w;
                plane[row] = ((plane[row] as i32 + plane[above] as i32) & 0xFF) as u16;
                for x in 1..w {
                    let v = plane[above + x] as i32 - plane[above + x - 1] as i32
                        + plane[row + x - 1] as i32
                        + plane[row + x] as i32;
                    plane[row + x] = (v & 0xFF) as u16;
                }
                if step == 2 {
                    // Second field's row: first sample's left and top-left neighbours are the
                    // ends of the first field's rows (this one and the one above).
                    let r2 = row + w;
                    let a2 = row - w;
                    let first = plane[a2] as i32 - plane[row - w - 1] as i32
                        + plane[row + w - 1] as i32
                        + plane[r2] as i32;
                    plane[r2] = (first & 0xFF) as u16;
                    for x in 1..w {
                        let v = plane[a2 + x] as i32 - plane[a2 + x - 1] as i32
                            + plane[r2 + x - 1] as i32
                            + plane[r2 + x] as i32;
                        plane[r2 + x] = (v & 0xFF) as u16;
                    }
                }
            }
        }
    }
}

impl FrameCodec for UtVideoDecoder {
    fn reset_codec(&mut self) {}

    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let mut planes: Vec<Vec<u16>> = (0..self.plane_count)
            .map(|p| {
                let (w, h) = self.plane_size(p);
                vec![0u16; w * h]
            })
            .collect();
        let ok = if self.packed {
            self.decode_packed(packet, &mut planes)
        } else if self.pro {
            self.decode_pro(packet, &mut planes)
        } else {
            self.decode_eight(packet, &mut planes)
        };
        if !ok {
            return None;
        }
        let mut frame = DecodedFrame::new(
            self.layout(),
            self.width,
            self.height,
            if self.pro { 10 } else { 8 },
            self.kind == Kind::Gbra,
        );
        if self.kind == Kind::Gbr || self.kind == Kind::Gbra {
            // Red and blue are stored as differences from green.
            let mask: u16 = if self.pro { 0x3FF } else { 0xFF };
            let half: u16 = if self.pro { 0x200 } else { 0x80 };
            let (p0, rest) = planes.split_at_mut(1);
            let (p1, p2_rest) = rest.split_at_mut(1);
            for ((&g, b_px), r_px) in p0[0]
                .iter()
                .zip(p1[0].iter_mut())
                .zip(p2_rest[0].iter_mut())
            {
                *b_px = b_px.wrapping_add(g).wrapping_sub(half) & mask;
                *r_px = r_px.wrapping_add(g).wrapping_sub(half) & mask;
            }
        }
        if self.pro {
            frame.planes16 = planes;
        } else {
            frame.planes8 = planes
                .into_iter()
                .map(|pl| pl.into_iter().map(|v| v as u8).collect())
                .collect();
        }
        Some(frame)
    }
}

/// Reads bit fields LSB-first from a byte range (zeros past the end).
struct LsbBits<'a> {
    bytes: &'a [u8],
    start: usize,
    end: usize,
    position: usize,
}

impl<'a> LsbBits<'a> {
    fn new(bytes: &'a [u8], start: usize, count: usize) -> Self {
        Self {
            bytes,
            start,
            end: bytes.len().min(start.saturating_add(count)),
            position: 0,
        }
    }

    fn read(&mut self, n: usize) -> usize {
        let mut v = 0usize;
        for k in 0..n {
            let byte = self.start + (self.position >> 3);
            if byte < self.end && ((self.bytes[byte] >> (self.position & 7)) & 1) != 0 {
                v |= 1usize << k;
            }
            self.position += 1;
        }
        v
    }
}

/// Big-endian bit reader over a zero-padded slice (`payload_len + BIT_PADDING` bytes).
struct BitReader<'a> {
    bytes: &'a [u8],
    count: usize,
    position: usize,
}

impl<'a> BitReader<'a> {
    fn new(bytes: &'a [u8], count: usize) -> Self {
        Self {
            bytes,
            count,
            position: 0,
        }
    }

    #[inline]
    fn bits_left(&self) -> isize {
        (self.count * 8) as isize - self.position as isize
    }

    #[inline]
    fn window(&self) -> u64 {
        let byte = (self.position >> 3).min(self.count);
        let raw = u64::from_be_bytes(self.bytes[byte..byte + 8].try_into().unwrap_or([0; 8]));
        raw << (self.position & 7)
    }

    #[inline]
    fn peek(&self, n: usize) -> usize {
        (self.window() >> (64 - n)) as usize
    }

    #[inline]
    fn vlc(&mut self, table: &VlcTable) -> i32 {
        let mut bits = table.root_bits;
        let mut index = self.peek(bits);
        let mut entry = table.entries[index];
        while entry < 0 {
            self.position += bits;
            bits = ((entry >> 24) & 0x7F) as usize;
            index = ((entry & 0x00FF_FFFF) as usize) + self.peek(bits);
            entry = table.entries[index];
        }
        let length = (entry & 0xFF) as usize;
        if length == 0 {
            return -1;
        }
        self.position += length;
        entry >> 8
    }
}

/// Multi-level prefix-code lookup table.
struct VlcTable {
    root_bits: usize,
    entries: Vec<i32>,
}

impl VlcTable {
    fn new(codes: &[u32], lengths: &[u8], root_bits: usize) -> Self {
        let mut list = Vec::new();
        for (i, (&code, &len)) in codes.iter().zip(lengths.iter()).enumerate() {
            if len > 0 {
                list.push((code, len as usize, i));
            }
        }
        let mut entries = Vec::new();
        Self::build(&list, 0, 0, root_bits, &mut entries);
        Self { root_bits, entries }
    }

    fn build(
        codes: &[(u32, usize, usize)],
        prefix: u32,
        prefix_len: usize,
        bits: usize,
        table: &mut Vec<i32>,
    ) {
        let start = table.len();
        table.resize(start + (1usize << bits), 0);
        let mut longer: std::collections::BTreeMap<usize, Vec<(u32, usize, usize)>> =
            std::collections::BTreeMap::new();
        for &(code, length, symbol) in codes {
            let Some(rest) = length.checked_sub(prefix_len) else {
                continue;
            };
            if rest == 0 {
                continue;
            }
            if prefix_len > 0 && (code >> rest) != prefix {
                continue;
            }
            let tail = if rest >= 32 {
                code
            } else {
                code & ((1u32 << rest) - 1)
            };
            if rest <= bits {
                let first = (tail as usize) << (bits - rest);
                let value = ((symbol as i32) << 8) | (rest as i32);
                for k in 0..(1usize << (bits - rest)) {
                    if table[start + first + k] == 0 {
                        table[start + first + k] = value;
                    }
                }
            } else {
                let slot = (tail >> (rest - bits)) as usize;
                longer.entry(slot).or_default().push((code, length, symbol));
            }
        }
        for (slot, group) in longer {
            let sub_prefix_len = prefix_len + bits;
            let max_rest = group
                .iter()
                .map(|c| c.1.saturating_sub(sub_prefix_len))
                .max()
                .unwrap_or(1)
                .max(1);
            let sub_bits = max_rest.min(bits.max(6));
            let sub_prefix = if prefix_len > 0 {
                (prefix << bits) | (slot as u32)
            } else {
                slot as u32
            };
            let offset = table.len();
            Self::build(&group, sub_prefix, sub_prefix_len, sub_bits, table);
            table[start + slot] =
                (0x8000_0000u32 | ((sub_bits as u32) << 24) | (offset as u32)) as i32;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::{FieldOrder, VideoColour};
    use crate::decoders::video::classic::ClassicVideoCodec;

    fn test_config(tag: &str, width: usize, height: usize, extra: Vec<u8>) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::UtVideo,
            tag: tag.to_string(),
            width,
            height,
            bit_count: 24,
            extra,
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn open_validates_tags_dimensions_and_extra() {
        assert!(UtVideoDecoder::new(&test_config("ULRG", 0, 16, vec![0; 16])).is_none());
        assert!(UtVideoDecoder::new(&test_config("ULRG", 16, 16, vec![0; 4])).is_none());
        assert!(UtVideoDecoder::new(&test_config("ULY0", 15, 16, vec![0; 16])).is_none());
        assert!(UtVideoDecoder::new(&test_config("ULY2", 15, 16, vec![0; 16])).is_none());
        assert!(UtVideoDecoder::new(&test_config("ULRG", 16, 16, vec![0; 16])).is_some());
        assert!(UtVideoDecoder::new(&test_config("UQY2", 16, 16, vec![0; 8])).is_some());
        assert!(UtVideoDecoder::new(&test_config("UMRG", 16, 16, vec![0; 16])).is_some());
    }

    #[test]
    fn empty_and_truncated_packets_return_none() {
        let mut dec = UtVideoDecoder::new(&test_config("ULRG", 16, 16, vec![0; 16])).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0u8; 64], true).is_none());

        let mut pro = UtVideoDecoder::new(&test_config("UQY2", 16, 16, vec![0; 8])).unwrap();
        assert!(pro.decode_frame(&[], true).is_none());
        assert!(pro.decode_frame(&[0u8; 32], true).is_none());

        let mut packed = UtVideoDecoder::new(&test_config("UMRG", 16, 16, vec![0; 16])).unwrap();
        assert!(packed.decode_frame(&[], true).is_none());
        assert!(packed.decode_frame(&[1u8; 16], true).is_none());
    }
}
