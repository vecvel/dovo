//! Classic QuickTime video decoders:
//! - Animation (`rle `): run-length rows at 1, 2, 4, 8, 16, 24, or 32 bits per pixel.
//! - Graphics (`smc `): 4×4 blocks of 8-bit palette indices with cached 2-, 4-, and 8-colour rings.
//! - Video (`rpza`): 4×4 blocks of 15-bit RGB with skips, solid fills, 4-colour gradients, and literals.

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};
use super::support::{ByteCursor, gray_ramp, mac_default_palette};

/// Decoder for QuickTime Animation (`rle `) video streams.
pub struct QtRleDecoder {
    width: usize,
    height: usize,
    /// Bits per pixel (1, 2, 4, 8, 16, 24, 32); gray modes map 33..=40 to 1..=8 with a gray ramp.
    bits: usize,
    /// Padded row stride so pixel-group writes cannot cross past the end of a row.
    stride: usize,
    indices: Vec<u8>,
    words: Vec<u16>,
    colours: Vec<u32>,
    palette: [u32; 256],
}

impl QtRleDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        let depth = if config.bit_count == 0 {
            24
        } else {
            config.bit_count
        };
        let bits = if depth > 32 { depth - 32 } else { depth };
        if width == 0
            || height == 0
            || width > 16384
            || height > 16384
            || !matches!(bits, 1 | 2 | 4 | 8 | 16 | 24 | 32)
        {
            return None;
        }
        let stride = (width + 31) & !15;
        let mut indices = Vec::new();
        let mut words = Vec::new();
        let mut colours = Vec::new();
        match bits {
            16 => words = vec![0u16; stride * height],
            24 | 32 => colours = vec![0xFF00_0000u32; stride * height],
            _ => indices = vec![0u8; stride * height],
        }
        let default_pal;
        let src_pal = match config.palette.as_deref() {
            Some(p) => p,
            None => {
                default_pal = if depth > 32 {
                    gray_ramp(bits.min(8))
                } else {
                    mac_default_palette(bits.min(8))
                };
                &default_pal
            }
        };
        let mut palette = [0xFF00_0000u32; 256];
        let n = src_pal.len().min(256);
        palette[..n].copy_from_slice(&src_pal[..n]);
        Some(Self {
            width,
            height,
            bits,
            stride,
            indices,
            words,
            colours,
            palette,
        })
    }

    #[inline]
    fn limit(&self) -> usize {
        self.stride * self.height
    }

    fn output(&self) -> DecodedFrame {
        match self.bits {
            16 => {
                let mut f = DecodedFrame::new(FrameLayout::Rgb15, self.width, self.height, 8, false);
                f.planes16 = vec![crop_plane(&self.words, self.width, self.height, self.stride)];
                f
            }
            24 | 32 => {
                let mut f = DecodedFrame::new(
                    FrameLayout::Argb,
                    self.width,
                    self.height,
                    8,
                    self.bits == 32,
                );
                f.packed = crop_plane(&self.colours, self.width, self.height, self.stride);
                f
            }
            _ => {
                let mut f = DecodedFrame::new(FrameLayout::Argb, self.width, self.height, 8, false);
                let mut packed = vec![0u32; self.width * self.height];
                for y in 0..self.height {
                    let src_row = &self.indices[y * self.stride..y * self.stride + self.width];
                    let dst_row = &mut packed[y * self.width..(y + 1) * self.width];
                    for (dst, &idx) in dst_row.iter_mut().zip(src_row.iter()) {
                        *dst = self.palette[idx as usize];
                    }
                }
                f.packed = packed;
                f
            }
        }
    }

    /// One-bit pictures: a skip byte with its top bit set advances to the next row.
    fn decode_one_bit(&mut self, c: &mut ByteCursor<'_>, first: usize, lines: usize) {
        let limit = self.limit();
        let mut row = (first as isize - 1) * self.stride as isize;
        let mut p = row;
        let mut left = lines + 1;
        while left > 0 && !c.at_end() {
            let skip = c.u8();
            let code = (c.u8() as u8) as i8 as isize;
            if code == 0 {
                break;
            }
            if (skip & 0x80) != 0 {
                left -= 1;
                row += self.stride as isize;
                p = row + 16 * (skip & 0x7F) as isize;
            } else {
                p += 16 * skip as isize;
            }
            if p < 0 {
                return;
            }
            if code == -1 {
                continue;
            }
            let mut pu = p as usize;
            if code < 0 {
                let n = (-code) as usize;
                let a = c.u8() as u8;
                let b = c.u8() as u8;
                if pu.saturating_add(n.saturating_mul(16)) > limit {
                    return;
                }
                for _ in 0..n {
                    for k in 0..8 {
                        self.indices[pu + k] = (a >> (7 - k)) & 1;
                    }
                    for k in 0..8 {
                        self.indices[pu + 8 + k] = (b >> (7 - k)) & 1;
                    }
                    pu += 16;
                }
                p = pu as isize;
            } else {
                let n = code as usize;
                if pu.saturating_add(n.saturating_mul(16)) > limit {
                    return;
                }
                for _ in 0..(n * 2) {
                    let v = c.u8() as u8;
                    for k in 0..8 {
                        self.indices[pu + k] = (v >> (7 - k)) & 1;
                    }
                    pu += 8;
                }
                p = pu as isize;
            }
        }
    }

    /// Two- and four-bit pictures: codes operate on 4-byte groups (16 or 8 pixels).
    fn decode_small(&mut self, c: &mut ByteCursor<'_>, first: usize, lines: usize) {
        let limit = self.limit();
        let per_group: usize = if self.bits == 4 { 8 } else { 16 };
        let per_byte: usize = 8 / self.bits;
        let mask: u8 = ((1usize << self.bits) - 1) as u8;
        let mut row = (first * self.stride) as isize;
        for _ in 0..lines {
            let mut p = row + per_group as isize * (c.u8() as isize - 1);
            if p < 0 {
                return;
            }
            loop {
                let code = (c.u8() as u8) as i8 as isize;
                if code == -1 || c.at_end() {
                    break;
                }
                if code == 0 {
                    p += per_group as isize * (c.u8() as isize - 1);
                    if p < 0 {
                        return;
                    }
                } else if code < 0 {
                    let n = (-code) as usize;
                    let mut group = [0u8; 16];
                    for byte in 0..4 {
                        let v = c.u8() as u8;
                        for k in 0..per_byte {
                            group[byte * per_byte + k] = (v >> (8 - self.bits * (k + 1))) & mask;
                        }
                    }
                    let mut pu = p as usize;
                    if pu.saturating_add(n.saturating_mul(per_group)) > limit {
                        return;
                    }
                    for _ in 0..n {
                        self.indices[pu..pu + per_group].copy_from_slice(&group[..per_group]);
                        pu += per_group;
                    }
                    p = pu as isize;
                } else {
                    let n = code as usize;
                    let mut pu = p as usize;
                    if pu.saturating_add(n.saturating_mul(4 * per_byte)) > limit {
                        return;
                    }
                    for _ in 0..(n * 4) {
                        let v = c.u8() as u8;
                        for k in 0..per_byte {
                            self.indices[pu + k] = (v >> (8 - self.bits * (k + 1))) & mask;
                        }
                        pu += per_byte;
                    }
                    p = pu as isize;
                }
            }
            row += self.stride as isize;
        }
    }

    /// 8-bit (in groups of 4), 15-, 24-, and 32-bit pictures (one pixel per unit).
    fn decode_wide(&mut self, c: &mut ByteCursor<'_>, first: usize, lines: usize) {
        let limit = self.limit();
        let unit: usize = if self.bits == 8 { 4 } else { 1 };
        let mut row = (first * self.stride) as isize;
        for _ in 0..lines {
            let mut p = row + unit as isize * (c.u8() as isize - 1);
            if p < 0 {
                return;
            }
            loop {
                let code = (c.u8() as u8) as i8 as isize;
                if code == -1 || c.at_end() {
                    break;
                }
                if code == 0 {
                    p += unit as isize * (c.u8() as isize - 1);
                    if p < 0 {
                        return;
                    }
                } else if code < 0 {
                    let n = (-code) as usize;
                    let mut pu = p as usize;
                    if pu.saturating_add(n.saturating_mul(unit)) > limit {
                        return;
                    }
                    if self.bits == 8 {
                        let a = c.u8() as u8;
                        let b = c.u8() as u8;
                        let d = c.u8() as u8;
                        let e = c.u8() as u8;
                        for _ in 0..n {
                            self.indices[pu] = a;
                            self.indices[pu + 1] = b;
                            self.indices[pu + 2] = d;
                            self.indices[pu + 3] = e;
                            pu += 4;
                        }
                    } else {
                        let v = self.read_wide_pixel(c);
                        for _ in 0..n {
                            self.put_wide_pixel(pu, v);
                            pu += 1;
                        }
                    }
                    p = pu as isize;
                } else {
                    let n = code as usize;
                    let mut pu = p as usize;
                    if pu.saturating_add(n.saturating_mul(unit)) > limit {
                        return;
                    }
                    if self.bits == 8 {
                        for _ in 0..(n * 4) {
                            self.indices[pu] = c.u8() as u8;
                            pu += 1;
                        }
                    } else {
                        for _ in 0..n {
                            let v = self.read_wide_pixel(c);
                            self.put_wide_pixel(pu, v);
                            pu += 1;
                        }
                    }
                    p = pu as isize;
                }
            }
            row += self.stride as isize;
        }
    }

    #[inline]
    fn read_wide_pixel(&self, c: &mut ByteCursor<'_>) -> u32 {
        match self.bits {
            16 => c.u16_be() as u32,
            24 => 0xFF00_0000 | (c.u24_be() as u32),
            _ => c.u32_be(),
        }
    }

    #[inline]
    fn put_wide_pixel(&mut self, p: usize, v: u32) {
        if self.bits == 16 {
            self.words[p] = (v & 0x7FFF) as u16;
        } else {
            self.colours[p] = v;
        }
    }
}

impl FrameCodec for QtRleDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        if packet.len() >= 8 {
            let mut c = ByteCursor::new(packet, 0);
            c.skip(4);
            let header = c.u16_be();
            let mut first = 0usize;
            let mut lines = self.height;
            let mut changed = true;
            if (header & 8) != 0 {
                if packet.len() < 14 {
                    changed = false;
                } else {
                    first = c.u16_be();
                    c.skip(2);
                    lines = c.u16_be();
                    c.skip(2);
                    if first > self.height || lines > self.height - first {
                        changed = false;
                    }
                }
            }
            if changed {
                match self.bits {
                    1 => self.decode_one_bit(&mut c, first, lines),
                    2 | 4 => self.decode_small(&mut c, first, lines),
                    _ => self.decode_wide(&mut c, first, lines),
                }
            }
        }
        Some(self.output())
    }

    fn reset_codec(&mut self) {}
}

fn crop_plane<T: Copy>(plane: &[T], width: usize, height: usize, stride: usize) -> Vec<T> {
    if stride == width {
        return plane.to_vec();
    }
    let mut out = Vec::with_capacity(width * height);
    for y in 0..height {
        out.extend_from_slice(&plane[y * stride..y * stride + width]);
    }
    out
}

/// Decoder for QuickTime Graphics (`smc `) 8-bit paletted video streams.
pub struct SmcDecoder {
    width: usize,
    height: usize,
    stride: usize,
    rows: usize,
    picture: Vec<u8>,
    palette: [u32; 256],
    pairs: Vec<u8>,
    quads: Vec<u8>,
    octets: Vec<u8>,
}

impl SmcDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        if width == 0 || height == 0 || width > 16384 || height > 16384 {
            return None;
        }
        let stride = (width + 3) & !3;
        let rows = (height + 3) & !3;
        let default_pal;
        let src_pal = match config.palette.as_deref() {
            Some(p) => p,
            None => {
                default_pal = mac_default_palette(8);
                &default_pal
            }
        };
        let mut palette = [0xFF00_0000u32; 256];
        let n = src_pal.len().min(256);
        palette[..n].copy_from_slice(&src_pal[..n]);
        Some(Self {
            width,
            height,
            stride,
            rows,
            picture: vec![0u8; stride * rows],
            palette,
            pairs: vec![0u8; 256 * 2],
            quads: vec![0u8; 256 * 4],
            octets: vec![0u8; 256 * 8],
        })
    }

    #[inline]
    fn copy_block(&mut self, src: usize, dst: usize) {
        let stride = self.stride;
        for y in 0..4 {
            for x in 0..4 {
                self.picture[dst + y * stride + x] = self.picture[src + y * stride + x];
            }
        }
    }
}

impl FrameCodec for SmcDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let mut c = ByteCursor::new(packet, 0);
        c.skip(4);
        let stride = self.stride;
        let blocks_wide = stride / 4;
        let mut total = blocks_wide * (self.rows / 4);
        let mut block = 0usize;
        let mut pair_next = 0usize;
        let mut quad_next = 0usize;
        let mut octet_next = 0usize;

        let origin = |n: usize| -> usize { (n / blocks_wide) * 4 * stride + (n % blocks_wide) * 4 };

        while total > 0 && !c.at_end() {
            let op = c.u8();
            // Skips, repeats, and one-colour runs take a count byte when bit 4 is set; colour
            // blocks use bit 4 to select a cached colour set instead.
            let count = if op < 0x80 && (op & 0x10) != 0 {
                1 + c.u8()
            } else {
                1 + (op & 0x0F)
            };
            let n = count.min(total);
            match op & 0xF0 {
                0x00 | 0x10 => {}
                0x20 | 0x30 => {
                    if block < 1 {
                        break;
                    }
                    let previous = origin(block - 1);
                    for k in 0..n {
                        self.copy_block(previous, origin(block + k));
                    }
                }
                0x40 | 0x50 => {
                    if block < 2 {
                        break;
                    }
                    let a = origin(block - 2);
                    let b = origin(block - 1);
                    let m = (count * 2).min(total);
                    for k in 0..m {
                        self.copy_block(if (k & 1) == 0 { a } else { b }, origin(block + k));
                    }
                    block += m;
                    total -= m;
                    continue;
                }
                0x60 | 0x70 => {
                    let v = c.u8() as u8;
                    for k in 0..n {
                        let dst = origin(block + k);
                        for y in 0..4 {
                            self.picture[dst + y * stride..dst + y * stride + 4].fill(v);
                        }
                    }
                }
                0x80 | 0x90 => {
                    let base = if (op & 0xF0) == 0x80 {
                        let b = pair_next * 2;
                        self.pairs[b] = c.u8() as u8;
                        self.pairs[b + 1] = c.u8() as u8;
                        pair_next = (pair_next + 1) & 255;
                        b
                    } else {
                        c.u8() * 2
                    };
                    for k in 0..n {
                        let flags = c.u16_be() as u32;
                        let dst = origin(block + k);
                        for y in 0..4 {
                            for x in 0..4 {
                                let sel = ((flags >> (15 - y * 4 - x)) & 1) as usize;
                                self.picture[dst + y * stride + x] = self.pairs[base + sel];
                            }
                        }
                    }
                }
                0xA0 | 0xB0 => {
                    let base = if (op & 0xF0) == 0xA0 {
                        let b = quad_next * 4;
                        for i in 0..4 {
                            self.quads[b + i] = c.u8() as u8;
                        }
                        quad_next = (quad_next + 1) & 255;
                        b
                    } else {
                        c.u8() * 4
                    };
                    for k in 0..n {
                        let flags = c.u32_be();
                        let dst = origin(block + k);
                        for y in 0..4 {
                            for x in 0..4 {
                                let sel = ((flags >> (30 - 2 * (y * 4 + x))) & 3) as usize;
                                self.picture[dst + y * stride + x] = self.quads[base + sel];
                            }
                        }
                    }
                }
                0xC0 | 0xD0 => {
                    let base = if (op & 0xF0) == 0xC0 {
                        let b = octet_next * 8;
                        for i in 0..8 {
                            self.octets[b + i] = c.u8() as u8;
                        }
                        octet_next = (octet_next + 1) & 255;
                        b
                    } else {
                        c.u8() * 8
                    };
                    for k in 0..n {
                        // 48 bits of 3-bit indices: top two rows lead each 16-bit word, low
                        // nibbles of the three words hold the bottom half's third row.
                        let w1 = c.u16_be() as u32;
                        let w2 = c.u16_be() as u32;
                        let w3 = c.u16_be() as u32;
                        let top = ((w1 & 0xFFF0) << 8) | (w2 >> 4);
                        let bottom = ((w3 & 0xFFF0) << 8)
                            | ((w1 & 15) << 8)
                            | ((w2 & 15) << 4)
                            | (w3 & 15);
                        let dst = origin(block + k);
                        for y in 0..4 {
                            let word = if y < 2 { top } else { bottom };
                            for x in 0..4 {
                                let sel = ((word >> (21 - 3 * ((y & 1) * 4 + x))) & 7) as usize;
                                self.picture[dst + y * stride + x] = self.octets[base + sel];
                            }
                        }
                    }
                }
                _ => {
                    for k in 0..n {
                        let dst = origin(block + k);
                        for y in 0..4 {
                            for x in 0..4 {
                                self.picture[dst + y * stride + x] = c.u8() as u8;
                            }
                        }
                    }
                }
            }
            block += n;
            total -= n;
        }

        let mut f = DecodedFrame::new(FrameLayout::Argb, self.width, self.height, 8, false);
        let mut packed = vec![0u32; self.width * self.height];
        for y in 0..self.height {
            let src_row = &self.picture[y * stride..y * stride + self.width];
            let dst_row = &mut packed[y * self.width..(y + 1) * self.width];
            for (dst, &idx) in dst_row.iter_mut().zip(src_row.iter()) {
                *dst = self.palette[idx as usize];
            }
        }
        f.packed = packed;
        Some(f)
    }

    fn reset_codec(&mut self) {}
}

/// Decoder for QuickTime Video (`rpza` / `azpr`) 15-bit RGB streams.
pub struct RpzaDecoder {
    width: usize,
    height: usize,
    stride: usize,
    picture: Vec<u16>,
}

impl RpzaDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        if width == 0 || height == 0 || width > 16384 || height > 16384 {
            return None;
        }
        let stride = (width + 3) & !3;
        let rows = (height + 3) & !3;
        Some(Self {
            width,
            height,
            stride,
            picture: vec![0u16; stride * rows],
        })
    }

    fn output(&self) -> DecodedFrame {
        let mut f = DecodedFrame::new(FrameLayout::Rgb15, self.width, self.height, 8, false);
        f.planes16 = vec![crop_plane(
            &self.picture,
            self.width,
            self.height,
            self.stride,
        )];
        f
    }
}

impl FrameCodec for RpzaDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let mut c = ByteCursor::new(packet, 0);
        c.skip(4);
        let stride = self.stride;
        let blocks_wide = stride / 4;
        let mut total = blocks_wide * self.height.div_ceil(4);
        if total / 32 > c.left() {
            return None;
        }
        let mut block = 0usize;
        let mut colour_a = 0usize;
        let origin = |n: usize| -> usize { (n / blocks_wide) * 4 * stride + (n % blocks_wide) * 4 };

        while !c.at_end() && total > 0 {
            let mut op = c.u8();
            let mut n = (op & 0x1F) + 1;
            if (op & 0x80) == 0 {
                // A colour rather than an opcode: 16 literal colours follow, or (when the next
                // byte has its top bit set) one 4-colour block from this colour and the next.
                colour_a = (op << 8) | c.u8();
                op = 0;
                if c.position < c.len() && (c.bytes()[c.position] & 0x80) != 0 {
                    op = 0x20;
                    n = 1;
                }
            }
            n = n.min(total);
            match op & 0xE0 {
                0x80 => {}
                0xA0 => {
                    let v = (c.u16_be() & 0x7FFF) as u16;
                    for k in 0..n {
                        let o = origin(block + k);
                        for y in 0..4 {
                            self.picture[o + y * stride..o + y * stride + 4].fill(v);
                        }
                    }
                }
                0xC0 | 0x20 => {
                    if (op & 0xE0) == 0xC0 {
                        colour_a = c.u16_be();
                    }
                    let colour_b = c.u16_be();
                    let mut four = [0u16; 4];
                    four[0] = (colour_b & 0x7FFF) as u16;
                    four[3] = (colour_a & 0x7FFF) as u16;
                    for shift in [10u32, 5, 0] {
                        let a = (colour_a >> shift) & 31;
                        let b = (colour_b >> shift) & 31;
                        four[1] |= (((11 * a + 21 * b) >> 5) as u16) << shift;
                        four[2] |= (((21 * a + 11 * b) >> 5) as u16) << shift;
                    }
                    if c.left() < n * 4 {
                        return Some(self.output());
                    }
                    for k in 0..n {
                        let o = origin(block + k);
                        for y in 0..4 {
                            let bits = c.u8();
                            for x in 0..4 {
                                self.picture[o + y * stride + x] = four[(bits >> (6 - 2 * x)) & 3];
                            }
                        }
                    }
                }
                0x00 => {
                    // Always one block, ignoring the colour's low bits.
                    n = 1;
                    if c.left() < 30 {
                        return Some(self.output());
                    }
                    let o = origin(block);
                    for y in 0..4 {
                        for x in 0..4 {
                            if x != 0 || y != 0 {
                                colour_a = c.u16_be();
                            }
                            self.picture[o + y * stride + x] = (colour_a & 0x7FFF) as u16;
                        }
                    }
                }
                _ => return Some(self.output()),
            }
            block += n;
            total -= n;
        }
        Some(self.output())
    }

    fn reset_codec(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::classic::ClassicVideoCodec;
    use crate::decoders::video::{FieldOrder, VideoColour};

    fn config(codec: ClassicVideoCodec, w: usize, h: usize, bit_count: usize) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec,
            tag: String::new(),
            width: w,
            height: h,
            bit_count,
            extra: Vec::new(),
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn qt_rle_open_and_packet_safety() {
        assert!(QtRleDecoder::new(&config(ClassicVideoCodec::QtRle, 0, 8, 24)).is_none());
        assert!(QtRleDecoder::new(&config(ClassicVideoCodec::QtRle, 8, 8, 12)).is_none());
        for depth in [1, 2, 4, 8, 16, 24, 32, 40] {
            let mut dec = QtRleDecoder::new(&config(ClassicVideoCodec::QtRle, 12, 8, depth)).unwrap();
            let f = dec.decode_frame(&[], true).unwrap();
            assert_eq!((f.width, f.height), (12, 8));
            let f = dec.decode_frame(&[0, 0, 0, 8, 0, 8, 0, 0], false).unwrap();
            assert_eq!((f.width, f.height), (12, 8));
        }
    }

    #[test]
    fn smc_open_and_packet_safety() {
        assert!(SmcDecoder::new(&config(ClassicVideoCodec::Smc, 0, 8, 8)).is_none());
        let mut dec = SmcDecoder::new(&config(ClassicVideoCodec::Smc, 8, 8, 8)).unwrap();
        let f = dec.decode_frame(&[], true).unwrap();
        assert_eq!(f.packed.len(), 64);
        // Truncated 4-colour block opcode.
        let f = dec.decode_frame(&[0, 0, 0, 6, 0xA0, 1], false).unwrap();
        assert_eq!(f.packed.len(), 64);
    }

    #[test]
    fn rpza_open_and_packet_safety() {
        assert!(RpzaDecoder::new(&config(ClassicVideoCodec::Rpza, 0, 8, 16)).is_none());
        let mut dec = RpzaDecoder::new(&config(ClassicVideoCodec::Rpza, 64, 64, 16)).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0, 0, 0, 4], true).is_none());
        // Single-block dimensions: empty/truncated packet stays safe.
        let mut small = RpzaDecoder::new(&config(ClassicVideoCodec::Rpza, 8, 8, 16)).unwrap();
        let f = small.decode_frame(&[0, 0, 0, 6, 0xA3, 0x7F], true).unwrap();
        assert_eq!(f.planes16[0].len(), 64);
    }
}
