//! Classic Video for Windows decoders: Microsoft RLE (`MRLE`, `BI_RLE4`, `BI_RLE8`, and
//! 16/24/32-bit RLE) and Microsoft Video 1 (`MSVC` / `CRAM` / `WHAM`).

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};
use super::support::{ByteCursor, IndexedPicture};

/// Decoder for Microsoft RLE (`BI_RLE4`, `BI_RLE8`, and 16/24/32-bit run-length frames).
pub struct MsRleDecoder {
    width: usize,
    height: usize,
    depth: usize,
    picture: IndexedPicture,
    /// 16-bit pictures (15-bit RGB), top-down.
    words: Vec<u16>,
    /// 24/32-bit pictures (`0xAARRGGBB`), top-down.
    colours: Vec<u32>,
}

impl MsRleDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        let depth = if config.bit_count == 0 {
            8
        } else {
            config.bit_count
        };
        if width == 0
            || height == 0
            || width > 16384
            || height > 16384
            || !matches!(depth, 4 | 8 | 16 | 24 | 32)
        {
            return None;
        }
        let indexed = depth <= 8;
        let picture = IndexedPicture::new(
            if indexed { width } else { 0 },
            if indexed { height } else { 0 },
            config.palette.as_deref(),
        );
        let words = if depth == 16 {
            vec![0u16; width * height]
        } else {
            Vec::new()
        };
        let colours = if depth >= 24 {
            vec![0xFF00_0000u32; width * height]
        } else {
            Vec::new()
        };
        Some(Self {
            width,
            height,
            depth,
            picture,
            words,
            colours,
        })
    }

    fn output(&self) -> DecodedFrame {
        match self.depth {
            16 => {
                let mut f = DecodedFrame::new(FrameLayout::Rgb15, self.width, self.height, 8, false);
                f.planes16 = vec![self.words.clone()];
                f
            }
            24 | 32 => {
                let mut f = DecodedFrame::new(FrameLayout::Argb, self.width, self.height, 8, false);
                f.packed = self.colours.clone();
                f
            }
            _ => self.picture.frame(),
        }
    }

    /// Decodes an uncompressed bottom-up frame.
    fn decode_raw(&mut self, c: &mut ByteCursor<'_>, stride: usize) {
        for y in 0..self.height {
            let row = (self.height - 1 - y) * self.width;
            c.position = y * stride;
            for x in 0..self.width {
                match self.depth {
                    4 => {
                        let b = c.bytes()[y * stride + x / 2];
                        self.picture.indices[row + x] =
                            if (x & 1) == 0 { b >> 4 } else { b & 15 };
                    }
                    8 => {
                        self.picture.indices[row + x] = c.u8() as u8;
                    }
                    16 => {
                        self.words[row + x] = (c.u16_le() & 0x7FFF) as u16;
                    }
                    24 => {
                        let b = c.u8() as u32;
                        let g = c.u8() as u32;
                        let r = c.u8() as u32;
                        self.colours[row + x] = 0xFF00_0000 | b | (g << 8) | (r << 16);
                    }
                    _ => {
                        let px = c.u32_le() & 0x00FF_FFFF;
                        self.colours[row + x] = 0xFF00_0000 | px;
                    }
                }
            }
        }
    }

    fn decode_rle4(&mut self, c: &mut ByteCursor<'_>) {
        let mut line = self.height as isize - 1;
        let mut x = 0usize;
        while line >= 0 && !c.at_end() {
            let code = c.u8();
            if code == 0 {
                let op = c.u8();
                match op {
                    0 => {
                        line -= 1;
                        x = 0;
                    }
                    1 => return,
                    2 => {
                        x = x.saturating_add(c.u8());
                        line -= c.u8() as isize;
                    }
                    _ => {
                        // `op` literal nibbles, padded to a 16-bit boundary.
                        let bytes = op.div_ceil(2);
                        if x + op > self.width + 1 || c.left() < bytes {
                            return;
                        }
                        let row = line as usize * self.width;
                        for k in 0..op {
                            let b = c.bytes()[c.position + k / 2];
                            if x < self.width {
                                self.picture.indices[row + x] =
                                    if (k & 1) == 0 { b >> 4 } else { b & 15 };
                            }
                            x += 1;
                        }
                        c.skip(bytes + (bytes & 1));
                    }
                }
            } else {
                let b = c.u8() as u8;
                if x + code > self.width + 1 {
                    return;
                }
                let row = line as usize * self.width;
                for k in 0..code {
                    if x < self.width {
                        self.picture.indices[row + x] =
                            if (k & 1) == 0 { b >> 4 } else { b & 15 };
                        x += 1;
                    }
                }
            }
            if line < 0 {
                return;
            }
        }
    }

    fn decode_rle(&mut self, c: &mut ByteCursor<'_>) {
        let mut line = self.height as isize - 1;
        let mut x = 0usize;
        let size = self.depth / 8;

        let read_pixel = |c: &mut ByteCursor<'_>| -> u32 {
            match size {
                1 => c.u8() as u32,
                2 => c.u16_le() as u32,
                3 => {
                    let b = c.u8() as u32;
                    let g = c.u8() as u32;
                    let r = c.u8() as u32;
                    b | (g << 8) | (r << 16)
                }
                _ => c.u32_le() & 0x00FF_FFFF,
            }
        };

        while line >= 0 && !c.at_end() {
            let code = c.u8();
            if code == 0 {
                let op = c.u8();
                if op == 0 {
                    line -= 1;
                    x = 0;
                    if line < 0 {
                        return;
                    }
                    continue;
                }
                if op == 1 {
                    return;
                }
                if op == 2 {
                    x = x.saturating_add(c.u8());
                    line -= c.u8() as isize;
                    if line < 0 || x >= self.width {
                        return;
                    }
                    continue;
                }
                // Literal string; 8-bit strings are padded to a 16-bit boundary.
                if x + op > self.width {
                    c.skip(2 * size);
                    continue;
                }
                if c.left() < op * size {
                    return;
                }
                let row = line as usize * self.width;
                for _ in 0..op {
                    let v = read_pixel(c);
                    self.put_pixel(row + x, size, v);
                    x += 1;
                }
                if size == 1 && (op & 1) == 1 {
                    c.skip(1);
                }
            } else {
                if x + code > self.width {
                    continue;
                }
                let v = read_pixel(c);
                let row = line as usize * self.width;
                for _ in 0..code {
                    self.put_pixel(row + x, size, v);
                    x += 1;
                }
            }
        }
    }

    #[inline]
    fn put_pixel(&mut self, idx: usize, size: usize, v: u32) {
        match size {
            1 => self.picture.indices[idx] = v as u8,
            2 => self.words[idx] = (v & 0x7FFF) as u16,
            _ => self.colours[idx] = 0xFF00_0000 | v,
        }
    }
}

impl FrameCodec for MsRleDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        if packet.len() < 2 {
            return None;
        }
        let stride = (self.width * self.depth).div_ceil(32) * 4;
        let mut c = ByteCursor::new(packet, 0);
        if packet.len() == stride.saturating_mul(self.height) {
            self.decode_raw(&mut c, stride);
        } else if self.depth == 4 {
            self.decode_rle4(&mut c);
        } else {
            self.decode_rle(&mut c);
        }
        Some(self.output())
    }

    fn reset_codec(&mut self) {}
}

/// Decoder for Microsoft Video 1 (`MSVC` / `CRAM` / `WHAM`): bottom-up 4×4 blocks of 8-bit
/// palette indices or 15-bit RGB pixels.
pub struct MsVideo1Decoder {
    width: usize,
    height: usize,
    paletted: bool,
    picture: IndexedPicture,
    words: Vec<u16>,
}

impl MsVideo1Decoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        if width == 0 || height == 0 || width > 16384 || height > 16384 {
            return None;
        }
        let paletted = config.bit_count == 8;
        let picture = IndexedPicture::new(
            if paletted { width } else { 0 },
            if paletted { height } else { 0 },
            config.palette.as_deref(),
        );
        let words = if paletted {
            Vec::new()
        } else {
            vec![0u16; width * height]
        };
        Some(Self {
            width,
            height,
            paletted,
            picture,
            words,
        })
    }
}

impl FrameCodec for MsVideo1Decoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let blocks_wide = self.width / 4;
        let blocks_high = self.height / 4;
        if packet.len() < (blocks_wide * blocks_high) / 512 {
            return None;
        }
        let mut c = ByteCursor::new(packet, 0);
        let mut skip = 0usize;
        let mut remaining = blocks_wide * blocks_high;
        let mut colours = [0u16; 8];

        'blocks: for by in (0..blocks_high).rev() {
            for bx in 0..blocks_wide {
                if skip > 0 {
                    skip -= 1;
                    remaining = remaining.saturating_sub(1);
                    continue;
                }
                if c.left() < 2 {
                    break 'blocks;
                }
                let a = c.u8();
                let b = c.u8();
                if a == 0 && b == 0 && remaining == 0 {
                    break 'blocks;
                }
                if (b & 0xFC) == 0x84 {
                    // Skips this block and the next ones.
                    skip = (((b - 0x84) << 8) + a).saturating_sub(1);
                    remaining = remaining.saturating_sub(1);
                    continue;
                }
                let mut mask = (b << 8) | a;
                let mut quadrants = false;
                let mut fill: Option<u16> = None;
                if b < 0x80 {
                    if self.paletted {
                        if c.left() < 2 {
                            break 'blocks;
                        }
                        colours[0] = c.u8() as u16;
                        colours[1] = c.u8() as u16;
                    } else {
                        if c.left() < 4 {
                            break 'blocks;
                        }
                        colours[0] = c.u16_le() as u16;
                        colours[1] = c.u16_le() as u16;
                        if (colours[0] & 0x8000) != 0 {
                            if c.left() < 12 {
                                break 'blocks;
                            }
                            for slot in &mut colours[2..8] {
                                *slot = c.u16_le() as u16;
                            }
                            quadrants = true;
                        }
                    }
                } else if self.paletted && b >= 0x90 {
                    if c.left() < 8 {
                        break 'blocks;
                    }
                    for slot in &mut colours {
                        *slot = c.u8() as u16;
                    }
                    quadrants = true;
                } else {
                    fill = Some(if self.paletted {
                        a as u16
                    } else {
                        ((b << 8) | a) as u16
                    });
                }

                // Rows from the block's bottom line up; a set mask bit picks the first colour.
                for py in 0..4 {
                    let y = by * 4 + 3 - py;
                    for px in 0..4 {
                        let v = if let Some(fill_v) = fill {
                            fill_v
                        } else {
                            let base = if quadrants {
                                ((py & 2) << 1) + (px & 2)
                            } else {
                                0
                            };
                            let val = colours[base + ((mask & 1) ^ 1)];
                            mask >>= 1;
                            val
                        };
                        let idx = y * self.width + bx * 4 + px;
                        if self.paletted {
                            self.picture.indices[idx] = v as u8;
                        } else {
                            self.words[idx] = v & 0x7FFF;
                        }
                    }
                }
                remaining = remaining.saturating_sub(1);
            }
        }

        if self.paletted {
            return Some(self.picture.frame());
        }
        let mut f = DecodedFrame::new(FrameLayout::Rgb15, self.width, self.height, 8, false);
        f.planes16 = vec![self.words.clone()];
        Some(f)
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
    fn ms_rle_open_and_packet_safety() {
        assert!(MsRleDecoder::new(&config(ClassicVideoCodec::MsRle, 0, 8, 8)).is_none());
        assert!(MsRleDecoder::new(&config(ClassicVideoCodec::MsRle, 8, 8, 12)).is_none());
        let mut dec = MsRleDecoder::new(&config(ClassicVideoCodec::MsRle, 8, 8, 8)).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0], true).is_none());
        // End-of-bitmap escape (0, 1).
        let frame = dec.decode_frame(&[0, 1], true).unwrap();
        assert_eq!((frame.width, frame.height), (8, 8));
        // Truncated literal run.
        let frame = dec.decode_frame(&[0, 5, 1, 2], false).unwrap();
        assert_eq!(frame.packed.len(), 64);
    }

    #[test]
    fn ms_video1_open_and_packet_safety() {
        assert!(MsVideo1Decoder::new(&config(ClassicVideoCodec::MsVideo1, 0, 8, 16)).is_none());
        let mut dec =
            MsVideo1Decoder::new(&config(ClassicVideoCodec::MsVideo1, 16, 16, 16)).unwrap();
        // Empty and truncated packets must not panic.
        let f = dec.decode_frame(&[], true).unwrap();
        assert_eq!((f.width, f.height), (16, 16));
        let f = dec.decode_frame(&[0x12], false).unwrap();
        assert_eq!(f.planes16[0].len(), 256);
    }
}
