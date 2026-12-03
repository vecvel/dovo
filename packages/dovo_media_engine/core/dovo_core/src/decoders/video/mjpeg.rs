//! Motion JPEG (`V_MJPEG`; AVI and MOV `MJPG` / `jpeg` / `AVRn` / `AVDJ` style tracks) decoder
//! with a portable ITU-T T.81 baseline/extended-sequential 8-bit JPEG decoder.

use std::sync::OnceLock;

use crate::decoders::video::{
    ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoDecoder, VideoPicture,
};
use crate::media::Track;

/// Un-zigzag order: zigzag position `k` -> raster index `ZIGZAG[k]`.
const ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20,
    13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59,
    52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

/// Motion JPEG decoder.
pub struct MjpegDecoder {
    width: usize,
    height: usize,
    duration_ns: Option<i64>,
    track_field_order: i64,
    first_field_bottom: bool,
    crop_height: Option<usize>,
}

impl MjpegDecoder {
    pub fn new(track: &Track) -> Self {
        let fcc_buf;
        let four_cc = if let Some(fcc) = track.four_cc.as_deref() {
            fcc
        } else if track.codec_id == "V_MS/VFW/FOURCC" {
            if let Some(priv_data) = track.codec_private.as_deref() {
                if priv_data.len() >= 20 {
                    fcc_buf = String::from_utf8_lossy(&priv_data[16..20]).to_ascii_uppercase();
                    fcc_buf.as_str()
                } else {
                    ""
                }
            } else {
                ""
            }
        } else {
            ""
        };
        let first_field_bottom = track.field_order == 6
            || track.field_order == 9
            || (track.field_order == 2 && four_cc.eq_ignore_ascii_case("MJPG"));
        let crop_height = ((four_cc.eq_ignore_ascii_case("AVRN") || four_cc.eq_ignore_ascii_case("AVDJ"))
            && track.height > 0)
            .then_some(track.height as usize);
        Self {
            width: track.width.max(0) as usize,
            height: track.height.unsigned_abs() as usize,
            duration_ns: track.default_duration_ns,
            track_field_order: track.field_order,
            first_field_bottom,
            crop_height,
        }
    }

    /// Splits a packet into up to two JPEG images (SOI ... EOI each).
    pub fn split(data: &[u8]) -> Vec<&[u8]> {
        let mut out = Vec::with_capacity(2);
        let mut i = 0usize;
        while let Some(soi) = find_marker(data, i, [0xFF, 0xD8]) {
            let mut end = data.len();
            let mut at = soi + 2;
            while at + 1 < data.len() && data[at] == 0xFF {
                let marker = data[at + 1];
                if marker == 0xFF {
                    at += 1;
                    continue;
                }
                if marker == 0x00 || marker == 0x01 || (0xD0..=0xD9).contains(&marker) {
                    at += 2;
                    if marker == 0xD9 {
                        end = at;
                        break;
                    }
                    continue;
                }
                if at + 4 > data.len() {
                    break;
                }
                let length = u16::from_be_bytes([data[at + 2], data[at + 3]]) as usize;
                at += 2 + length;
                if marker == 0xDA {
                    break;
                }
            }
            if end == data.len()
                && let Some(eoi) = find_marker(data, at.min(data.len()), [0xFF, 0xD9])
            {
                end = eoi + 2;
            }
            out.push(&data[soi..end]);
            i = end;
            if out.len() == 2 {
                break;
            }
        }
        out
    }

    /// Whether an AVI1 APP0 segment marks the first field as bottom (polarity == 1).
    pub fn first_field_is_bottom(jpeg: &[u8]) -> bool {
        let mut at = 2usize;
        while at + 4 <= jpeg.len() && jpeg[at] == 0xFF {
            let marker = jpeg[at + 1];
            if marker == 0xFF {
                at += 1;
                continue;
            }
            if marker == 0x00 || marker == 0x01 || (0xD0..=0xD9).contains(&marker) {
                at += 2;
                continue;
            }
            if at + 4 > jpeg.len() {
                break;
            }
            let length = u16::from_be_bytes([jpeg[at + 2], jpeg[at + 3]]) as usize;
            if marker == 0xE0 && length >= 7 && at + 9 <= jpeg.len() && &jpeg[at + 4..at + 8] == b"AVI1" {
                return jpeg[at + 8] == 1;
            }
            if marker == 0xDA {
                break;
            }
            at += 2 + length;
        }
        false
    }

    /// Frame size from the SOF segment.
    pub fn frame_size(jpeg: &[u8]) -> Option<(usize, usize)> {
        let mut at = 2usize;
        while at + 9 <= jpeg.len() && jpeg[at] == 0xFF {
            let marker = jpeg[at + 1];
            if marker == 0xFF {
                at += 1;
                continue;
            }
            if marker == 0x00 || marker == 0x01 || (0xD0..=0xD9).contains(&marker) {
                at += 2;
                continue;
            }
            let length = u16::from_be_bytes([jpeg[at + 2], jpeg[at + 3]]) as usize;
            if (0xC0..=0xCF).contains(&marker) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
                let h = u16::from_be_bytes([jpeg[at + 5], jpeg[at + 6]]) as usize;
                let w = u16::from_be_bytes([jpeg[at + 7], jpeg[at + 8]]) as usize;
                return Some((w, h));
            }
            if marker == 0xDA {
                break;
            }
            at += 2 + length;
        }
        None
    }
}

impl VideoDecoder for MjpegDecoder {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn decode(&mut self, packet: &[u8], pts_ns: i64, _dts_ns: Option<i64>, _keyframe: bool) -> Vec<VideoPicture> {
        let images = Self::split(packet);
        let Some(&first_raw) = images.first() else {
            return Vec::new();
        };
        let Some(mut frame) = decode_jpeg(first_raw) else {
            return Vec::new();
        };
        if images.len() >= 2
            && let Some(second) = decode_jpeg(images[1])
        {
            let bottom_first = self.first_field_bottom
                || (self.track_field_order == 2 && Self::first_field_is_bottom(first_raw));
            let woven = if bottom_first {
                weave_fields(&second, &frame)
            } else {
                weave_fields(&frame, &second)
            };
            if let Some(woven) = woven {
                self.width = woven.width;
                self.height = woven.height;
                return vec![woven.into_picture(pts_ns, self.duration_ns)];
            }
        }
        if let Some(crop) = self.crop_height
            && crop < frame.height
        {
            frame = crop_bottom(frame, crop);
        }
        self.width = frame.width;
        self.height = frame.height;
        vec![frame.into_picture(pts_ns, self.duration_ns)]
    }

    fn reset(&mut self) {}
}

fn find_marker(b: &[u8], from: usize, pattern: [u8; 2]) -> Option<usize> {
    let mut i = from;
    while i + 1 < b.len() {
        if b[i] == pattern[0] && b[i + 1] == pattern[1] {
            return Some(i);
        }
        i += 1;
    }
    None
}

// MARK: - Planar frame helpers (weave / Avid top-crop)

struct DecodedJpeg {
    width: usize,
    height: usize,
    chroma_shift_x: u8,
    chroma_shift_y: u8,
    is_rgb: bool,
    y: Vec<u8>,
    cb: Vec<u8>,
    cr: Vec<u8>,
    y_stride: usize,
    c_stride: usize,
}

impl DecodedJpeg {
    fn into_picture(self, pts_ns: i64, duration_ns: Option<i64>) -> VideoPicture {
        let colour = if self.is_rgb {
            VideoColour { primaries: None, transfer: None, matrix: None, full_range: true }
        } else {
            VideoColour { primaries: None, transfer: None, matrix: Some(6), full_range: false }
        };
        VideoPicture {
            planes: PicturePlanes::U8 {
                y: self.y,
                cb: self.cb,
                cr: self.cr,
                y_stride: self.y_stride,
                c_stride: self.c_stride,
            },
            width: self.width,
            height: self.height,
            bit_depth: 8,
            chroma_shift_x: self.chroma_shift_x,
            chroma_shift_y: self.chroma_shift_y,
            is_rgb: self.is_rgb,
            pts_ns,
            duration_ns,
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour,
            chroma_siting: ChromaSiting::Center,
            sar: None,
        }
    }
}

fn weave_fields(top: &DecodedJpeg, bottom: &DecodedJpeg) -> Option<DecodedJpeg> {
    if top.width != bottom.width
        || top.height != bottom.height
        || top.chroma_shift_x != bottom.chroma_shift_x
        || top.chroma_shift_y != bottom.chroma_shift_y
        || top.is_rgb != bottom.is_rgb
    {
        return None;
    }
    let w = top.width;
    let fh = top.height;
    let h = fh * 2;
    let sx = top.chroma_shift_x;
    let sy = top.chroma_shift_y;
    let cw = (w + ((1 << sx) - 1)) >> sx;
    let ch = (h + ((1 << sy) - 1)) >> sy;
    let fch = (fh + ((1 << sy) - 1)) >> sy;

    let mut y = vec![0u8; w * h];
    let mut cb = vec![0u8; cw * ch];
    let mut cr = vec![0u8; cw * ch];

    for row in 0..fh {
        y[(row * 2) * w..(row * 2 + 1) * w]
            .copy_from_slice(&top.y[row * top.y_stride..row * top.y_stride + w]);
        y[(row * 2 + 1) * w..(row * 2 + 2) * w]
            .copy_from_slice(&bottom.y[row * bottom.y_stride..row * bottom.y_stride + w]);
    }
    for row in 0..fch {
        if row * 2 < ch {
            cb[(row * 2) * cw..(row * 2 + 1) * cw]
                .copy_from_slice(&top.cb[row * top.c_stride..row * top.c_stride + cw]);
            cr[(row * 2) * cw..(row * 2 + 1) * cw]
                .copy_from_slice(&top.cr[row * top.c_stride..row * top.c_stride + cw]);
        }
        if row * 2 + 1 < ch {
            cb[(row * 2 + 1) * cw..(row * 2 + 2) * cw]
                .copy_from_slice(&bottom.cb[row * bottom.c_stride..row * bottom.c_stride + cw]);
            cr[(row * 2 + 1) * cw..(row * 2 + 2) * cw]
                .copy_from_slice(&bottom.cr[row * bottom.c_stride..row * bottom.c_stride + cw]);
        }
    }

    Some(DecodedJpeg {
        width: w,
        height: h,
        chroma_shift_x: sx,
        chroma_shift_y: sy,
        is_rgb: top.is_rgb,
        y,
        cb,
        cr,
        y_stride: w,
        c_stride: cw,
    })
}

/// Keeps the bottom `crop_h` lines of `src` (Avid pictures store extra lines at the top).
fn crop_bottom(src: DecodedJpeg, crop_h: usize) -> DecodedJpeg {
    let w = src.width;
    let sx = src.chroma_shift_x;
    let sy = src.chroma_shift_y;
    let skip_y = src.height - crop_h;
    let cw = (w + ((1 << sx) - 1)) >> sx;
    let src_ch = (src.height + ((1 << sy) - 1)) >> sy;
    let dst_ch = (crop_h + ((1 << sy) - 1)) >> sy;
    let skip_c = src_ch - dst_ch;

    let mut y = Vec::with_capacity(w * crop_h);
    for row in 0..crop_h {
        let off = (row + skip_y) * src.y_stride;
        y.extend_from_slice(&src.y[off..off + w]);
    }
    let mut cb = Vec::with_capacity(cw * dst_ch);
    let mut cr = Vec::with_capacity(cw * dst_ch);
    for row in 0..dst_ch {
        let off = (row + skip_c) * src.c_stride;
        cb.extend_from_slice(&src.cb[off..off + cw]);
        cr.extend_from_slice(&src.cr[off..off + cw]);
    }
    DecodedJpeg {
        width: w,
        height: crop_h,
        chroma_shift_x: sx,
        chroma_shift_y: sy,
        is_rgb: src.is_rgb,
        y,
        cb,
        cr,
        y_stride: w,
        c_stride: cw,
    }
}

// MARK: - ITU-T T.81 Baseline / Extended Sequential JPEG Decoder

#[derive(Clone)]
struct JpegHuff {
    /// 9-bit root lookup: `(symbol << 8) | length` when `length > 0`, `0` -> slow path.
    lut: [u16; 512],
    maxcode: [i32; 17],
    valoffset: [i32; 17],
    symbols: Vec<u8>,
}

impl JpegHuff {
    fn from_counts(counts: &[u8; 16], syms: &[u8]) -> Option<Self> {
        let total: usize = counts.iter().map(|&c| c as usize).sum();
        if total > 256 || total > syms.len() {
            return None;
        }
        let symbols = syms[..total].to_vec();
        let mut huffsize = Vec::with_capacity(total + 1);
        for (i, &cnt) in counts.iter().enumerate() {
            for _ in 0..cnt {
                huffsize.push((i + 1) as u8);
            }
        }
        let mut huffcode = vec![0u32; total];
        let mut code = 0u32;
        let mut si = if total > 0 { huffsize[0] } else { 1 };
        let mut k = 0usize;
        while k < total {
            while k < total && huffsize[k] == si {
                huffcode[k] = code;
                code += 1;
                k += 1;
            }
            // Over-subscribed lengths (codes past `si` bits, or the all-ones code) make no table.
            if code >= 1 << si {
                return None;
            }
            code <<= 1;
            si += 1;
        }

        let mut lut = [0u16; 512];
        for i in 0..total {
            let len = huffsize[i] as usize;
            if len <= 9 {
                let c = huffcode[i] as usize;
                let base = c << (9 - len);
                let fill = 1usize << (9 - len);
                let entry = ((symbols[i] as u16) << 8) | (len as u16);
                for j in 0..fill {
                    lut[base + j] = entry;
                }
            }
        }

        let mut maxcode = [-1i32; 17];
        let mut valoffset = [0i32; 17];
        let mut p = 0i32;
        for l in 1..=16 {
            let cnt = counts[l - 1] as i32;
            if cnt != 0 {
                valoffset[l] = p - huffcode[p as usize] as i32;
                p += cnt;
                maxcode[l] = huffcode[(p - 1) as usize] as i32;
            }
        }

        Some(Self { lut, maxcode, valoffset, symbols })
    }
}

struct AnnexKTables {
    dc: [JpegHuff; 2],
    ac: [JpegHuff; 2],
}

fn annex_k_tables() -> &'static AnnexKTables {
    static CACHE: OnceLock<AnnexKTables> = OnceLock::new();
    CACHE.get_or_init(|| {
        fn build_ac(head: &[u8]) -> Vec<u8> {
            let mut out = head.to_vec();
            let mut seen = [false; 256];
            for &b in head {
                seen[b as usize] = true;
            }
            if !seen[0x00] {
                out.push(0x00);
                seen[0x00] = true;
            }
            if !seen[0xF0] {
                out.push(0xF0);
                seen[0xF0] = true;
            }
            for run in 0..16u8 {
                for size in 1..=10u8 {
                    let sym = (run << 4) | size;
                    if !seen[sym as usize] {
                        out.push(sym);
                    }
                }
            }
            out
        }
        let dc0 = JpegHuff::from_counts(
            &[0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0],
            &[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
        )
        .unwrap();
        let dc1 = JpegHuff::from_counts(
            &[0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0],
            &[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
        )
        .unwrap();
        let ac_luma_syms = build_ac(&[
            0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51,
            0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1,
            0x15, 0x52, 0xD1, 0xF0, 0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18,
            0x19, 0x1A, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39,
            0x3A,
        ]);
        let ac_chroma_syms = build_ac(&[
            0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07,
            0x61, 0x71, 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xA1, 0xB1, 0xC1, 0x09,
            0x23, 0x33, 0x52, 0xF0, 0x15, 0x62, 0x72, 0xD1, 0x0A, 0x16, 0x24, 0x34, 0xE1, 0x25,
            0xF1, 0x17, 0x18, 0x19, 0x1A, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x35, 0x36, 0x37, 0x38,
            0x39, 0x3A,
        ]);
        let ac0 = JpegHuff::from_counts(
            &[0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D],
            &ac_luma_syms,
        )
        .unwrap();
        let ac1 = JpegHuff::from_counts(
            &[0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77],
            &ac_chroma_syms,
        )
        .unwrap();
        AnnexKTables { dc: [dc0, dc1], ac: [ac0, ac1] }
    })
}

struct ScanBits<'a> {
    data: &'a [u8],
    pos: usize,
    buf: u64,
    bits: u8,
    eof: bool,
    marker: Option<u8>,
}

impl<'a> ScanBits<'a> {
    fn new(data: &'a [u8], start: usize) -> Self {
        Self { data, pos: start, buf: 0, bits: 0, eof: false, marker: None }
    }

    #[inline]
    fn fill(&mut self, need: u8) {
        while self.bits < need && !self.eof {
            if self.pos >= self.data.len() {
                self.eof = true;
                break;
            }
            let b = self.data[self.pos];
            self.pos += 1;
            if b == 0xFF {
                while self.pos < self.data.len() && self.data[self.pos] == 0xFF {
                    self.pos += 1;
                }
                if self.pos >= self.data.len() {
                    self.eof = true;
                    break;
                }
                let next = self.data[self.pos];
                if next == 0x00 {
                    self.pos += 1;
                    self.buf = (self.buf << 8) | 0xFF;
                    self.bits += 8;
                } else {
                    self.marker = Some(next);
                    self.eof = true;
                    break;
                }
            } else {
                self.buf = (self.buf << 8) | (b as u64);
                self.bits += 8;
            }
        }
    }

    #[inline]
    fn read_bits(&mut self, n: u8) -> Option<i32> {
        if n == 0 {
            return Some(0);
        }
        self.fill(n);
        if self.bits < n {
            return None;
        }
        self.bits -= n;
        let v = ((self.buf >> self.bits) & ((1u64 << n) - 1)) as i32;
        Some(v)
    }

    #[inline]
    fn receive_extend(&mut self, s: u8) -> Option<i32> {
        if s == 0 {
            return Some(0);
        }
        let v = self.read_bits(s)?;
        let threshold = 1i32 << (s - 1);
        Some(if v < threshold { v - (1i32 << s) + 1 } else { v })
    }

    #[inline]
    fn decode_huff(&mut self, table: &JpegHuff) -> Option<u8> {
        self.fill(9);
        if self.bits >= 9 {
            let peek = ((self.buf >> (self.bits - 9)) & 0x1FF) as usize;
            let entry = table.lut[peek];
            if entry != 0 {
                let len = (entry & 0xFF) as u8;
                self.bits -= len;
                return Some((entry >> 8) as u8);
            }
        }
        let mut code = 0i32;
        for l in 1..=16usize {
            let bit = self.read_bits(1)?;
            code = (code << 1) | bit;
            if code <= table.maxcode[l] {
                let idx = (table.valoffset[l] + code) as usize;
                return table.symbols.get(idx).copied();
            }
        }
        None
    }

    fn consume_restart(&mut self) -> bool {
        self.buf = 0;
        self.bits = 0;
        if let Some(m) = self.marker.take() {
            if (0xD0..=0xD7).contains(&m) {
                self.pos += 1;
                self.eof = false;
                return true;
            }
            self.marker = Some(m);
            return false;
        }
        while self.pos < self.data.len() {
            if self.data[self.pos] == 0xFF {
                let mut j = self.pos + 1;
                while j < self.data.len() && self.data[j] == 0xFF {
                    j += 1;
                }
                if j < self.data.len() {
                    let m = self.data[j];
                    if m == 0x00 {
                        self.pos = j + 1;
                        continue;
                    }
                    if (0xD0..=0xD7).contains(&m) {
                        self.pos = j + 1;
                        self.eof = false;
                        return true;
                    }
                }
                return false;
            }
            self.pos += 1;
        }
        false
    }
}

const IDENTITY_LUT: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut i = 0;
    while i < 256 {
        t[i] = i as u8;
        i += 1;
    }
    t
};

/// Full-range `[0..255]` luma to BT.601 video range `[16..235]`: `round(16 + v * 219 / 255)`.
const Y_LIMIT_LUT: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut i = 0;
    while i < 256 {
        t[i] = (16 + (i * 219 + 127) / 255) as u8;
        i += 1;
    }
    t
};

/// Full-range `[0..255]` chroma to BT.601 video range `[16..240]`: `128 + round((v - 128) * 224 / 255)`.
const C_LIMIT_LUT: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut i = 0;
    while i < 256 {
        let v = 128 + (((i as i32 - 128) * 14392 + 8192) >> 14);
        t[i] = if v < 16 { 16 } else if v > 240 { 240 } else { v as u8 };
        i += 1;
    }
    t
};

/// Largest dequantized coefficient magnitude: 8-bit samples give DCT coefficients of at most 11
/// bits plus sign, and the IDCT stays inside `i32` for inputs in that range.
const COEFF_LIMIT: i32 = 2047;

/// `v / sqrt(2)` in 8-bit fixed point. The product needs 64 bits: with coefficients at the
/// limit, the odd-part sum times 181 passes `i32::MAX`.
#[inline]
fn scale_sqrt_half(v: i32) -> i32 {
    ((181 * v as i64 + 128) >> 8) as i32
}

/// Fixed-point Loeffler 8x8 IDCT (with +128 level shift, clamping to `0..=255`, and range LUT).
/// Coefficients must lie within `±COEFF_LIMIT` (see `decode_block`).
fn idct_jpeg(block: &[i32; 64], dst: &mut [u8], stride: usize, lut: &[u8; 256]) {
    const W1: i32 = 2841;
    const W2: i32 = 2676;
    const W3: i32 = 2408;
    const W5: i32 = 1609;
    const W6: i32 = 1108;
    const W7: i32 = 565;

    let mut tmp = [0i32; 64];

    for r in 0..8 {
        let s = &block[r * 8..(r + 1) * 8];
        if s[1] | s[2] | s[3] | s[4] | s[5] | s[6] | s[7] == 0 {
            let dc = s[0] << 3;
            tmp[r * 8..(r + 1) * 8].fill(dc);
            continue;
        }
        let mut x0 = (s[0] << 11) + 128;
        let mut x1 = s[4] << 11;
        let mut x2 = s[6];
        let mut x3 = s[2];
        let mut x4 = s[1];
        let mut x5 = s[7];
        let mut x6 = s[5];
        let mut x7 = s[3];

        let x8 = W7 * (x4 + x5);
        x4 = x8 + (W1 - W7) * x4;
        x5 = x8 - (W1 + W7) * x5;
        let x8 = W3 * (x6 + x7);
        x6 = x8 - (W3 - W5) * x6;
        x7 = x8 - (W3 + W5) * x7;

        let x8 = x0 + x1;
        x0 -= x1;
        x1 = W6 * (x3 + x2);
        x2 = x1 - (W2 + W6) * x2;
        x3 = x1 + (W2 - W6) * x3;
        x1 = x4 + x6;
        x4 -= x6;
        x6 = x5 + x7;
        x5 -= x7;

        x7 = x8 + x3;
        let y8 = x8 - x3;
        let y3 = x0 + x2;
        x0 -= x2;
        let y2 = scale_sqrt_half(x4 + x5);
        let y4 = scale_sqrt_half(x4 - x5);

        let o = &mut tmp[r * 8..(r + 1) * 8];
        o[0] = (x7 + x1) >> 8;
        o[1] = (y3 + y2) >> 8;
        o[2] = (x0 + y4) >> 8;
        o[3] = (y8 + x6) >> 8;
        o[4] = (y8 - x6) >> 8;
        o[5] = (x0 - y4) >> 8;
        o[6] = (y3 - y2) >> 8;
        o[7] = (x7 - x1) >> 8;
    }

    for c in 0..8 {
        let mut x0 = (tmp[c] << 8) + 8192;
        let mut x1 = tmp[8 * 4 + c] << 8;
        let mut x2 = tmp[8 * 6 + c];
        let mut x3 = tmp[8 * 2 + c];
        let mut x4 = tmp[8 + c];
        let mut x5 = tmp[8 * 7 + c];
        let mut x6 = tmp[8 * 5 + c];
        let mut x7 = tmp[8 * 3 + c];

        if x1 | x2 | x3 | x4 | x5 | x6 | x7 == 0 {
            let v = lut[(((tmp[c] + 32) >> 6) + 128).clamp(0, 255) as usize];
            for r in 0..8 {
                dst[r * stride + c] = v;
            }
            continue;
        }

        let x8 = W7 * (x4 + x5) + 4;
        x4 = (x8 + (W1 - W7) * x4) >> 3;
        x5 = (x8 - (W1 + W7) * x5) >> 3;
        let x8 = W3 * (x6 + x7) + 4;
        x6 = (x8 - (W3 - W5) * x6) >> 3;
        x7 = (x8 - (W3 + W5) * x7) >> 3;

        let x8 = x0 + x1;
        x0 -= x1;
        x1 = W6 * (x3 + x2) + 4;
        x2 = (x1 - (W2 + W6) * x2) >> 3;
        x3 = (x1 + (W2 - W6) * x3) >> 3;
        x1 = x4 + x6;
        x4 -= x6;
        x6 = x5 + x7;
        x5 -= x7;

        x7 = x8 + x3;
        let y8 = x8 - x3;
        let y3 = x0 + x2;
        x0 -= x2;
        let y2 = scale_sqrt_half(x4 + x5);
        let y4 = scale_sqrt_half(x4 - x5);

        dst[c] = lut[(((x7 + x1) >> 14) + 128).clamp(0, 255) as usize];
        dst[stride + c] = lut[(((y3 + y2) >> 14) + 128).clamp(0, 255) as usize];
        dst[2 * stride + c] = lut[(((x0 + y4) >> 14) + 128).clamp(0, 255) as usize];
        dst[3 * stride + c] = lut[(((y8 + x6) >> 14) + 128).clamp(0, 255) as usize];
        dst[4 * stride + c] = lut[(((y8 - x6) >> 14) + 128).clamp(0, 255) as usize];
        dst[5 * stride + c] = lut[(((x0 - y4) >> 14) + 128).clamp(0, 255) as usize];
        dst[6 * stride + c] = lut[(((y3 - y2) >> 14) + 128).clamp(0, 255) as usize];
        dst[7 * stride + c] = lut[(((x7 - x1) >> 14) + 128).clamp(0, 255) as usize];
    }
}

#[derive(Clone, Copy)]
struct CompInfo {
    id: u8,
    h_samp: usize,
    v_samp: usize,
    tq: usize,
}

fn decode_jpeg(data: &[u8]) -> Option<DecodedJpeg> {
    if data.len() < 4 || data[0] != 0xFF || data[1] != 0xD8 {
        return None;
    }
    let mut pos = 2usize;
    let mut qtables = [[0i32; 64]; 4];
    let mut qvalid = [false; 4];
    let mut dc_huff: [Option<JpegHuff>; 4] = [None, None, None, None];
    let mut ac_huff: [Option<JpegHuff>; 4] = [None, None, None, None];
    let mut restart_interval = 0usize;
    let mut adobe_transform: Option<u8> = None;

    let mut width = 0usize;
    let mut height = 0usize;
    let mut comps: Vec<CompInfo> = Vec::new();
    let mut h_max = 1usize;
    let mut v_max = 1usize;
    let mut sof_seen = false;
    let mut planes: Vec<Vec<u8>> = Vec::new();
    let mut plane_strides: Vec<usize> = Vec::new();
    let mut mcu_cols = 0usize;
    let mut mcu_rows = 0usize;
    let mut decoded_any_scan = false;

    while pos + 1 < data.len() {
        if data[pos] != 0xFF {
            pos += 1;
            continue;
        }
        while pos + 1 < data.len() && data[pos + 1] == 0xFF {
            pos += 1;
        }
        if pos + 1 >= data.len() {
            break;
        }
        let marker = data[pos + 1];
        pos += 2;
        if marker == 0xD9 {
            break;
        }
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }
        if pos + 2 > data.len() {
            break;
        }
        let seg_len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
        if seg_len < 2 || pos + seg_len > data.len() {
            break;
        }
        let seg = &data[pos + 2..pos + seg_len];
        pos += seg_len;

        match marker {
            0xDB => {
                // DQT
                let mut k = 0usize;
                while k < seg.len() {
                    let pq_tq = seg[k];
                    k += 1;
                    let pq = pq_tq >> 4;
                    let tq = (pq_tq & 0x0F) as usize;
                    if tq >= 4 || pq > 1 {
                        break;
                    }
                    let elem_size = if pq == 0 { 1 } else { 2 };
                    if k + 64 * elem_size > seg.len() {
                        break;
                    }
                    for z in 0..64 {
                        let val = if pq == 0 {
                            seg[k + z] as i32
                        } else {
                            u16::from_be_bytes([seg[k + 2 * z], seg[k + 2 * z + 1]]) as i32
                        };
                        qtables[tq][z] = val;
                    }
                    qvalid[tq] = true;
                    k += 64 * elem_size;
                }
            }
            0xC4 => {
                // DHT
                let mut k = 0usize;
                while k + 17 <= seg.len() {
                    let tc_th = seg[k];
                    k += 1;
                    let tc = tc_th >> 4;
                    let th = (tc_th & 0x0F) as usize;
                    if th >= 4 || tc > 1 {
                        break;
                    }
                    let mut counts = [0u8; 16];
                    counts.copy_from_slice(&seg[k..k + 16]);
                    k += 16;
                    let total: usize = counts.iter().map(|&c| c as usize).sum();
                    if k + total > seg.len() {
                        break;
                    }
                    if let Some(huff) = JpegHuff::from_counts(&counts, &seg[k..k + total]) {
                        if tc == 0 {
                            dc_huff[th] = Some(huff);
                        } else {
                            ac_huff[th] = Some(huff);
                        }
                    }
                    k += total;
                }
            }
            0xDD => {
                // DRI
                if seg.len() >= 2 {
                    restart_interval = u16::from_be_bytes([seg[0], seg[1]]) as usize;
                }
            }
            0xEE => {
                // APP14 Adobe
                if seg.len() >= 12 && &seg[..5] == b"Adobe" {
                    adobe_transform = Some(seg[11]);
                }
            }
            0xC0 | 0xC1 => {
                // SOF0 / SOF1
                if seg.len() < 6 {
                    return None;
                }
                let precision = seg[0];
                if precision != 8 {
                    return None;
                }
                height = u16::from_be_bytes([seg[1], seg[2]]) as usize;
                width = u16::from_be_bytes([seg[3], seg[4]]) as usize;
                let nf = seg[5] as usize;
                if width == 0
                    || height == 0
                    || width.saturating_mul(height) > 8192 * 8192
                    || (nf != 1 && nf != 3)
                    || seg.len() < 6 + 3 * nf
                {
                    return None;
                }
                comps.clear();
                h_max = 1;
                v_max = 1;
                let mut total_blocks = 0usize;
                for c in 0..nf {
                    let id = seg[6 + 3 * c];
                    let hv = seg[7 + 3 * c];
                    let tq = seg[8 + 3 * c] as usize;
                    let hs = (hv >> 4) as usize;
                    let vs = (hv & 0x0F) as usize;
                    if hs == 0 || hs > 4 || vs == 0 || vs > 4 || tq >= 4 {
                        return None;
                    }
                    h_max = h_max.max(hs);
                    v_max = v_max.max(vs);
                    total_blocks += hs * vs;
                    comps.push(CompInfo { id, h_samp: hs, v_samp: vs, tq });
                }
                if total_blocks > 10 {
                    return None;
                }
                mcu_cols = width.div_ceil(h_max * 8);
                mcu_rows = height.div_ceil(v_max * 8);
                planes.clear();
                plane_strides.clear();
                let rgb_frame = adobe_transform == Some(0)
                    || (adobe_transform.is_none()
                        && comps.len() == 3
                        && comps[0].id == b'R'
                        && comps[1].id == b'G'
                        && comps[2].id == b'B');
                for (ci, comp) in comps.iter().enumerate() {
                    let stride = mcu_cols * comp.h_samp * 8;
                    let rows = mcu_rows * comp.v_samp * 8;
                    let fill = if !rgb_frame && ci == 0 { Y_LIMIT_LUT[128] } else { 128 };
                    planes.push(vec![fill; stride * rows]);
                    plane_strides.push(stride);
                }
                sof_seen = true;
            }
            0xC2..=0xCF => {
                // Progressive / lossless / arithmetic SOFs not supported in baseline MJPEG.
                return None;
            }
            0xDA => {
                // SOS
                if !sof_seen || seg.is_empty() {
                    return None;
                }
                let ns = seg[0] as usize;
                if ns == 0 || ns > comps.len() || seg.len() < 1 + 2 * ns + 3 {
                    return None;
                }
                let is_rgb = adobe_transform == Some(0)
                    || (adobe_transform.is_none()
                        && comps.len() == 3
                        && comps[0].id == b'R'
                        && comps[1].id == b'G'
                        && comps[2].id == b'B');
                let mut scan_comps = Vec::with_capacity(ns);
                let defaults = annex_k_tables();
                for k in 0..ns {
                    let cs = seg[1 + 2 * k];
                    let td_ta = seg[2 + 2 * k];
                    let td = (td_ta >> 4) as usize;
                    let ta = (td_ta & 0x0F) as usize;
                    let comp_idx = comps.iter().position(|c| c.id == cs)?;
                    if td >= 4 || ta >= 4 || !qvalid[comps[comp_idx].tq] {
                        return None;
                    }
                    let dc = dc_huff[td].as_ref().unwrap_or(&defaults.dc[td.min(1)]);
                    let ac = ac_huff[ta].as_ref().unwrap_or(&defaults.ac[ta.min(1)]);
                    let lut = if is_rgb {
                        &IDENTITY_LUT
                    } else if comp_idx == 0 {
                        &Y_LIMIT_LUT
                    } else {
                        &C_LIMIT_LUT
                    };
                    scan_comps.push((comp_idx, dc, ac, lut));
                }
                let mut bits = ScanBits::new(data, pos);
                let mut dc_pred = [0i32; 4];
                let mut block = [0i32; 64];

                if ns == 1 {
                    let (ci, dc_t, ac_t, lut) = scan_comps[0];
                    let comp = comps[ci];
                    let stride = plane_strides[ci];
                    let qtab = &qtables[comp.tq];
                    let blocks_x = (width * comp.h_samp).div_ceil(h_max).div_ceil(8);
                    let blocks_y = (height * comp.v_samp).div_ceil(v_max).div_ceil(8);
                    let mut mcu_idx = 0usize;
                    'non_interleaved: for by in 0..blocks_y {
                        for bx in 0..blocks_x {
                            if restart_interval > 0 && mcu_idx > 0 && mcu_idx.is_multiple_of(restart_interval) {
                                dc_pred[0] = 0;
                                if !bits.consume_restart() {
                                    break 'non_interleaved;
                                }
                            }
                            if !decode_block(&mut bits, dc_t, ac_t, qtab, &mut dc_pred[0], &mut block) {
                                break 'non_interleaved;
                            }
                            let dst_off = by * 8 * stride + bx * 8;
                            idct_jpeg(&block, &mut planes[ci][dst_off..], stride, lut);
                            mcu_idx += 1;
                        }
                    }
                } else {
                    let mut mcu_idx = 0usize;
                    'interleaved: for my in 0..mcu_rows {
                        for mx in 0..mcu_cols {
                            if restart_interval > 0 && mcu_idx > 0 && mcu_idx.is_multiple_of(restart_interval) {
                                dc_pred = [0; 4];
                                if !bits.consume_restart() {
                                    break 'interleaved;
                                }
                            }
                            for (si, &(ci, dc_t, ac_t, lut)) in scan_comps.iter().enumerate() {
                                let comp = comps[ci];
                                let stride = plane_strides[ci];
                                let qtab = &qtables[comp.tq];
                                for v in 0..comp.v_samp {
                                    for h in 0..comp.h_samp {
                                        if !decode_block(
                                            &mut bits,
                                            dc_t,
                                            ac_t,
                                            qtab,
                                            &mut dc_pred[si],
                                            &mut block,
                                        ) {
                                            break 'interleaved;
                                        }
                                        let px = (mx * comp.h_samp + h) * 8;
                                        let py = (my * comp.v_samp + v) * 8;
                                        let dst_off = py * stride + px;
                                        idct_jpeg(&block, &mut planes[ci][dst_off..], stride, lut);
                                    }
                                }
                            }
                            mcu_idx += 1;
                        }
                    }
                }
                decoded_any_scan = true;
                pos = bits.pos;
            }
            _ => {}
        }
    }

    if !sof_seen || !decoded_any_scan {
        return None;
    }

    if comps.len() == 1 {
        let cw = width.div_ceil(2);
        let ch = height.div_ceil(2);
        let mut y = Vec::with_capacity(width * height);
        for r in 0..height {
            let off = r * plane_strides[0];
            y.extend_from_slice(&planes[0][off..off + width]);
        }
        return Some(DecodedJpeg {
            width,
            height,
            chroma_shift_x: 1,
            chroma_shift_y: 1,
            is_rgb: false,
            y,
            cb: vec![128; cw * ch],
            cr: vec![128; cw * ch],
            y_stride: width,
            c_stride: cw,
        });
    }

    let is_rgb = adobe_transform == Some(0)
        || (adobe_transform.is_none()
            && comps[0].id == b'R'
            && comps[1].id == b'G'
            && comps[2].id == b'B');

    let y_comp = comps[0];
    let c1 = comps[1];
    let c2 = comps[2];

    if is_rgb && y_comp.h_samp == 1 && y_comp.v_samp == 1 && c1.h_samp == 1 && c1.v_samp == 1 {
        // VideoPicture RGB convention: y = G, cb = B, cr = R.
        let pack = |idx: usize| -> Vec<u8> {
            let s = plane_strides[idx];
            let mut out = Vec::with_capacity(width * height);
            for r in 0..height {
                out.extend_from_slice(&planes[idx][r * s..r * s + width]);
            }
            out
        };
        return Some(DecodedJpeg {
            width,
            height,
            chroma_shift_x: 0,
            chroma_shift_y: 0,
            is_rgb: true,
            y: pack(1),
            cb: pack(2),
            cr: pack(0),
            y_stride: width,
            c_stride: width,
        });
    }

    // Subsampling: require matching Cb/Cr sampling factors.
    if c1.h_samp != c2.h_samp || c1.v_samp != c2.v_samp {
        return None;
    }

    let mut y_out = Vec::with_capacity(width * height);
    let ys = plane_strides[0];
    for r in 0..height {
        y_out.extend_from_slice(&planes[0][r * ys..r * ys + width]);
    }

    let (sx, sy) = match (y_comp.h_samp, y_comp.v_samp, c1.h_samp, c1.v_samp) {
        (2, 2, 1, 1) => (1u8, 1u8),
        (2, 1, 1, 1) => (1u8, 0u8),
        (1, 2, 1, 1) => (0u8, 1u8),
        (1, 1, 1, 1) => (0u8, 0u8),
        (4, 1, 1, 1) => {
            // 4:1:1 -> upsample chroma 2x horizontally into 4:2:2.
            let cw = width.div_ceil(2);
            let ch = height;
            let mut cb_out = vec![128u8; cw * ch];
            let mut cr_out = vec![128u8; cw * ch];
            let s1 = plane_strides[1];
            let s2 = plane_strides[2];
            for r in 0..ch {
                for x in 0..cw {
                    cb_out[r * cw + x] = planes[1][r * s1 + (x >> 1)];
                    cr_out[r * cw + x] = planes[2][r * s2 + (x >> 1)];
                }
            }
            return Some(DecodedJpeg {
                width,
                height,
                chroma_shift_x: 1,
                chroma_shift_y: 0,
                is_rgb: false,
                y: y_out,
                cb: cb_out,
                cr: cr_out,
                y_stride: width,
                c_stride: cw,
            });
        }
        _ => {
            // Generic resampling to 4:4:4.
            let mut cb_out = vec![128u8; width * height];
            let mut cr_out = vec![128u8; width * height];
            let s1 = plane_strides[1];
            let s2 = plane_strides[2];
            for r in 0..height {
                let sy_idx = (r * c1.v_samp) / v_max;
                for x in 0..width {
                    let sx_idx = (x * c1.h_samp) / h_max;
                    cb_out[r * width + x] = planes[1][sy_idx * s1 + sx_idx];
                    cr_out[r * width + x] = planes[2][sy_idx * s2 + sx_idx];
                }
            }
            return Some(DecodedJpeg {
                width,
                height,
                chroma_shift_x: 0,
                chroma_shift_y: 0,
                is_rgb: false,
                y: y_out,
                cb: cb_out,
                cr: cr_out,
                y_stride: width,
                c_stride: width,
            });
        }
    };

    let cw = (width + ((1 << sx) - 1)) >> sx;
    let ch = (height + ((1 << sy) - 1)) >> sy;
    let s1 = plane_strides[1];
    let s2 = plane_strides[2];
    let mut cb_out = Vec::with_capacity(cw * ch);
    let mut cr_out = Vec::with_capacity(cw * ch);
    for r in 0..ch {
        cb_out.extend_from_slice(&planes[1][r * s1..r * s1 + cw]);
        cr_out.extend_from_slice(&planes[2][r * s2..r * s2 + cw]);
    }

    Some(DecodedJpeg {
        width,
        height,
        chroma_shift_x: sx,
        chroma_shift_y: sy,
        is_rgb: false,
        y: y_out,
        cb: cb_out,
        cr: cr_out,
        y_stride: width,
        c_stride: cw,
    })
}

#[inline]
fn decode_block(
    bits: &mut ScanBits<'_>,
    dc_huff: &JpegHuff,
    ac_huff: &JpegHuff,
    qtab: &[i32; 64],
    dc_pred: &mut i32,
    block: &mut [i32; 64],
) -> bool {
    block.fill(0);
    let Some(ssss) = bits.decode_huff(dc_huff) else { return false };
    let Some(diff) = bits.receive_extend(ssss & 0x0F) else { return false };
    // Damaged streams can push the predictor and the products past any real coefficient: keep
    // both in the range the IDCT is exact for.
    *dc_pred = (*dc_pred + diff).clamp(-COEFF_LIMIT, COEFF_LIMIT);
    block[0] = (*dc_pred * qtab[0]).clamp(-COEFF_LIMIT, COEFF_LIMIT);

    let mut k = 1usize;
    while k < 64 {
        let Some(rs) = bits.decode_huff(ac_huff) else { return false };
        let r = (rs >> 4) as usize;
        let s = rs & 0x0F;
        if s == 0 {
            if r == 15 {
                k += 16;
                continue;
            }
            break;
        }
        k += r;
        if k >= 64 {
            return false;
        }
        let Some(val) = bits.receive_extend(s) else { return false };
        block[ZIGZAG[k]] = (val * qtab[k]).clamp(-COEFF_LIMIT, COEFF_LIMIT);
        k += 1;
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::TrackKind;

    fn make_minimal_jpeg(w: u16, h: u16, include_dht: bool) -> Vec<u8> {
        let mut out = vec![0xFF, 0xD8];
        out.extend_from_slice(&[0xFF, 0xDB, 0x00, 67, 0x00]);
        out.extend_from_slice(&[1u8; 64]);
        out.extend_from_slice(&[
            0xFF, 0xC0, 0x00, 17, 8,
            (h >> 8) as u8, (h & 0xFF) as u8,
            (w >> 8) as u8, (w & 0xFF) as u8,
            3, 1, 0x22, 0, 2, 0x11, 0, 3, 0x11, 0,
        ]);
        if include_dht {
            out.extend_from_slice(&[
                0xFF, 0xC4, 0x00, 38,
                0x00, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00,
                0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00,
            ]);
        }
        out.extend_from_slice(&[
            0xFF, 0xDA, 0x00, 12,
            3, 1, 0x00, 2, 0x00, 3, 0x00, 0, 63, 0,
        ]);
        if include_dht {
            out.extend_from_slice(&[0x00, 0x00]);
        } else {
            out.extend_from_slice(&[0x28, 0xA2, 0x8A, 0x00]);
        }
        out.extend_from_slice(&[0xFF, 0xD9]);
        out
    }

    #[test]
    fn mjpeg_annex_k_and_interlaced_weave() {
        let jpeg_field = make_minimal_jpeg(16, 8, false);
        let mut packet = Vec::new();
        packet.extend_from_slice(&jpeg_field);
        packet.extend_from_slice(&jpeg_field);

        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_MJPEG".to_string(),
            four_cc: Some("MJPG".to_string()),
            width: 16,
            height: 16,
            field_order: 2,
            ..Default::default()
        };
        let mut dec = MjpegDecoder::new(&track);
        let pics = dec.decode(&packet, 1000, None, true);
        assert_eq!(pics.len(), 1);
        let p = &pics[0];
        assert_eq!(p.width, 16);
        assert_eq!(p.height, 16);
        assert_eq!(p.chroma_shift_x, 1);
        assert_eq!(p.chroma_shift_y, 1);
        assert_eq!(p.chroma_siting, ChromaSiting::Center);
        assert_eq!(p.field_order, FieldOrder::Progressive);
        assert!(!p.colour.full_range);
        if let PicturePlanes::U8 { y, cb, cr, y_stride, c_stride } = &p.planes {
            assert_eq!(*y_stride, 16);
            assert_eq!(*c_stride, 8);
            assert_eq!(y.len(), 256);
            assert_eq!(cb.len(), 64);
            assert_eq!(cr.len(), 64);
            assert!(y.iter().all(|&v| v == Y_LIMIT_LUT[128]));
            assert!(cb.iter().all(|&v| v == 128));
            assert!(cr.iter().all(|&v| v == 128));
        } else {
            panic!("expected U8");
        }
    }

    #[test]
    fn mjpeg_avid_crop_bottom() {
        let jpeg = make_minimal_jpeg(16, 16, true);
        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_MJPEG".to_string(),
            four_cc: Some("AVDJ".to_string()),
            width: 16,
            height: 12,
            ..Default::default()
        };
        let mut dec = MjpegDecoder::new(&track);
        let pics = dec.decode(&jpeg, 42, None, true);
        assert_eq!(pics.len(), 1);
        assert_eq!(pics[0].width, 16);
        assert_eq!(pics[0].height, 12);
        assert_eq!(dec.height(), 12);
    }

    #[test]
    fn mjpeg_422_rgb_and_truncated_safety() {
        // 8x8 RGB JPEG (Adobe APP14 transform = 0)
        let mut rgb_jpg = vec![0xFF, 0xD8];
        rgb_jpg.extend_from_slice(&[0xFF, 0xEE, 0x00, 14]);
        rgb_jpg.extend_from_slice(b"Adobe");
        rgb_jpg.extend_from_slice(&[0, 100, 0, 0, 0, 0, 0]);
        rgb_jpg.extend_from_slice(&[0xFF, 0xDB, 0x00, 67, 0x00]);
        rgb_jpg.extend_from_slice(&[1u8; 64]);
        rgb_jpg.extend_from_slice(&[
            0xFF, 0xC0, 0x00, 17, 8, 0, 8, 0, 8, 3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0,
        ]);
        rgb_jpg.extend_from_slice(&[
            0xFF, 0xC4, 0x00, 38,
            0x00, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00,
            0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00,
        ]);
        rgb_jpg.extend_from_slice(&[0xFF, 0xDA, 0x00, 12, 3, 1, 0x00, 2, 0x00, 3, 0x00, 0, 63, 0]);
        rgb_jpg.extend_from_slice(&[0x00, 0xFF, 0xD9]);

        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_MJPEG".to_string(),
            width: 8,
            height: 8,
            ..Default::default()
        };
        let mut dec = MjpegDecoder::new(&track);
        let pics = dec.decode(&rgb_jpg, 0, None, true);
        assert_eq!(pics.len(), 1);
        assert!(pics[0].is_rgb);
        assert_eq!(pics[0].chroma_shift_x, 0);
        assert_eq!(pics[0].chroma_shift_y, 0);

        // Truncated / empty garbage must not panic.
        assert!(dec.decode(&[], 0, None, true).is_empty());
        assert!(dec.decode(&[0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x02], 0, None, true).is_empty());
    }

    #[test]
    fn jpeg_idct_matches_orthonormal_reference() {
        let mut coeffs = [0i32; 64];
        coeffs[0] = 128;
        coeffs[1] = 80;
        coeffs[8] = -60;
        coeffs[9] = 40;
        coeffs[18] = 25;
        let mut out = [0u8; 64];
        idct_jpeg(&coeffs, &mut out, 8, &IDENTITY_LUT);

        let pi = std::f64::consts::PI;
        for y in 0..8 {
            for x in 0..8 {
                let mut sum = 0.0f64;
                for v in 0..8 {
                    let cv = if v == 0 { 1.0 / 2.0f64.sqrt() } else { 1.0 };
                    for u in 0..8 {
                        let cu = if u == 0 { 1.0 / 2.0f64.sqrt() } else { 1.0 };
                        let val = coeffs[v * 8 + u] as f64;
                        sum += cu * cv * val
                            * ((2 * x + 1) as f64 * u as f64 * pi / 16.0).cos()
                            * ((2 * y + 1) as f64 * v as f64 * pi / 16.0).cos();
                    }
                }
                let expected = (sum * 0.25 + 128.0).round().clamp(0.0, 255.0) as i32;
                let actual = out[y * 8 + x] as i32;
                assert!(
                    (actual - expected).abs() <= 1,
                    "mismatch at ({x},{y}): got {actual}, expected {expected}"
                );
            }
        }
    }

    /// Damaged scans whose coefficients dequantize past the 12-bit range decode without integer
    /// overflow in the IDCT (fuzz regression).
    #[test]
    fn out_of_range_coefficients_decode_without_overflow() {
        let packet: [u8; 111] = [
            0xff, 0xd8, 0xff, 0xdb, 0x00, 0x43, 0x00, 0x08, 0x10, 0x10, 0x13, 0x10, 0xff, 0xe0, 0xff, 0xff,
            0xff, 0xff, 0x00, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x27, 0x21, 0x04, 0x41,
            0x81, 0x32, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1f, 0x7f,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x63, 0x88, 0x8c, 0x02, 0xe5, 0x73, 0xb1, 0x51, 0x5f,
            0xff, 0xff, 0xff, 0xff, 0x05, 0xf1, 0x25, 0xff, 0xc0, 0x00, 0x11, 0x08, 0x00, 0x90, 0x00, 0xb0,
            0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x00, 0x03, 0x11, 0x00, 0xff, 0xda, 0x00, 0x0c, 0x03, 0x01,
            0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0xc6, 0x37, 0xd7, 0x79, 0x48, 0x6b, 0xe5, 0x73, 0x5f,
        ];
        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_MJPEG".to_string(),
            width: 144,
            height: 176,
            ..Default::default()
        };
        let mut dec = MjpegDecoder::new(&track);
        let _ = dec.decode(&packet, 0, None, true);
    }

    /// A Huffman table with nine 1-bit codes is over-subscribed: no table, no frame, no panic
    /// (fuzz regression).
    #[test]
    fn over_subscribed_huffman_table_is_rejected() {
        let packet: [u8; 60] = [
            0xff, 0xd8, 0xff, 0xc4, 0x00, 0x38, 0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x16, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x02, 0x03, 0x01, 0x01,
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x8c, 0x02, 0xe5, 0x73,
            0xb1, 0xa5, 0x06, 0x02, 0xff, 0xd9, 0xb1, 0xa5, 0x06, 0x02, 0xff, 0xd9,
        ];
        let mut counts = [0u8; 16];
        counts.copy_from_slice(&packet[7..23]);
        assert!(JpegHuff::from_counts(&counts, &packet[23..56]).is_none());
        let track = Track { kind: TrackKind::Video, codec_id: "V_MJPEG".to_string(), ..Default::default() };
        let mut dec = MjpegDecoder::new(&track);
        assert!(dec.decode(&packet, 0, None, true).is_empty());
    }
}
