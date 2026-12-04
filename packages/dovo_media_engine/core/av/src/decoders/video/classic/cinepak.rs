//! Cinepak (`cvid`) vector-quantized video decoder.
//!
//! Each frame is partitioned into horizontal strips. Every strip maintains two 256-entry
//! codebooks (2×2 luma blocks with a chroma pair, or 4 grayscale / palette samples) that can be
//! replaced in full or selectively updated by bitmask, then paints 4×4 blocks using a single
//! upscaled entry (V1), four entries (V4), or skips unchanged blocks.

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};

const MAX_STRIPS: usize = 32;

#[derive(Clone)]
struct StripBooks {
    v4: Vec<u32>,
    v1: Vec<u32>,
}

impl StripBooks {
    fn new() -> Self {
        Self {
            v4: vec![0u32; 1024],
            v1: vec![0u32; 1024],
        }
    }
}

/// Decoder for Cinepak (`cvid`) video streams.
pub struct CinepakDecoder {
    width: usize,
    height: usize,
    /// Picture dimensions rounded up to whole 4×4 blocks.
    padded_width: usize,
    padded_height: usize,
    paletted: bool,
    picture: Vec<u32>,
    palette: [u32; 256],
    books: Vec<StripBooks>,
    /// Extra header bytes inserted after the 10-byte frame header by some muxers; detected on the
    /// first valid frame.
    extra_header: Option<usize>,
}

impl CinepakDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        if width == 0 || height == 0 || width > 16384 || height > 16384 {
            return None;
        }
        let padded_width = (width + 3) & !3;
        let padded_height = (height + 3) & !3;
        let paletted = config.bit_count == 8;
        let mut palette = [0xFF00_0000u32; 256];
        if let Some(src) = &config.palette {
            let n = src.len().min(256);
            palette[..n].copy_from_slice(&src[..n]);
        }
        Some(Self {
            width,
            height,
            padded_width,
            padded_height,
            paletted,
            picture: vec![0u32; padded_width * padded_height],
            palette,
            books: vec![StripBooks::new(); MAX_STRIPS],
            extra_header: None,
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_strip(
        &mut self,
        b: &[u8],
        start: usize,
        end: usize,
        strip: usize,
        x1: usize,
        x2: usize,
        y1: usize,
        y2: usize,
    ) {
        let mut at = start;
        while at + 4 <= end {
            let id = b[at] as usize;
            let raw_size =
                ((b[at + 1] as usize) << 16) | ((b[at + 2] as usize) << 8) | (b[at + 3] as usize);
            if raw_size < 4 {
                return;
            }
            let size = raw_size - 4;
            at += 4;
            let chunk_end = end.min(at.saturating_add(size));
            match id {
                0x20 | 0x21 | 0x24 | 0x25 => {
                    decode_codebook(
                        &mut self.books[strip].v4,
                        self.paletted,
                        id,
                        b,
                        at,
                        chunk_end,
                    );
                }
                0x22 | 0x23 | 0x26 | 0x27 => {
                    decode_codebook(
                        &mut self.books[strip].v1,
                        self.paletted,
                        id,
                        b,
                        at,
                        chunk_end,
                    );
                }
                0x30..=0x32 => {
                    self.decode_vectors(id, b, at, chunk_end, strip, x1, x2, y1, y2);
                    return;
                }
                _ => {}
            }
            at = chunk_end;
        }
    }

    /// Paints the strip's 4×4 blocks: chunk `0x32` is all V1, `0x31` skips by mask, `0x30` picks
    /// V1 or V4 per block.
    #[allow(clippy::too_many_arguments)]
    fn decode_vectors(
        &mut self,
        id: usize,
        b: &[u8],
        start: usize,
        end: usize,
        strip: usize,
        x1: usize,
        x2: usize,
        y1: usize,
        y2: usize,
    ) {
        let mut at = start;
        let mut mask = 0u32;
        let mut bits = 0u32;
        let next_bit = |at: &mut usize, mask: &mut u32, bits: &mut u32| -> Option<bool> {
            *mask >>= 1;
            if *mask == 0 {
                if *at + 4 > end {
                    return None;
                }
                *bits = u32::from_be_bytes([b[*at], b[*at + 1], b[*at + 2], b[*at + 3]]);
                *at += 4;
                *mask = 0x8000_0000;
            }
            Some((*bits & *mask) != 0)
        };

        let v1 = &self.books[strip].v1;
        let v4 = &self.books[strip].v4;
        let stride = self.padded_width;

        let mut y = y1;
        while y < y2 && y + 4 <= self.padded_height {
            let mut x = x1;
            while x < x2 && x + 4 <= stride {
                let bx = x;
                x += 4;
                if (id & 1) != 0 {
                    let Some(coded) = next_bit(&mut at, &mut mask, &mut bits) else {
                        return;
                    };
                    if !coded {
                        continue;
                    }
                }
                let use_v1 = if (id & 2) == 0 {
                    let Some(four) = next_bit(&mut at, &mut mask, &mut bits) else {
                        return;
                    };
                    !four
                } else {
                    true
                };
                let o = y * stride + bx;
                if use_v1 {
                    if at >= end {
                        return;
                    }
                    let e = (b[at] as usize) * 4;
                    at += 1;
                    for k in 0..4 {
                        let v = v1[e + k];
                        let ox = (k & 1) * 2;
                        let oy = (k >> 1) * 2;
                        self.picture[o + oy * stride + ox] = v;
                        self.picture[o + oy * stride + ox + 1] = v;
                        self.picture[o + (oy + 1) * stride + ox] = v;
                        self.picture[o + (oy + 1) * stride + ox + 1] = v;
                    }
                } else {
                    if at + 4 > end {
                        return;
                    }
                    for q in 0..4 {
                        let e = (b[at + q] as usize) * 4;
                        let ox = (q & 1) * 2;
                        let oy = (q >> 1) * 2;
                        self.picture[o + oy * stride + ox] = v4[e];
                        self.picture[o + oy * stride + ox + 1] = v4[e + 1];
                        self.picture[o + (oy + 1) * stride + ox] = v4[e + 2];
                        self.picture[o + (oy + 1) * stride + ox + 1] = v4[e + 3];
                    }
                    at += 4;
                }
            }
            y += 4;
        }
    }
}

/// Fills `book` from a codebook chunk: bit 0 of `id` selects mask-driven updates, bit 2 selects
/// 4-byte grayscale / palette-index entries instead of 6-byte YUV entries.
fn decode_codebook(
    book: &mut [u32],
    paletted: bool,
    id: usize,
    b: &[u8],
    start: usize,
    end: usize,
) {
    let entry_bytes = if (id & 4) != 0 { 4 } else { 6 };
    let mut at = start;
    let mut mask = 0u32;
    let mut bits = 0u32;
    for i in 0..256 {
        if (id & 1) != 0 {
            mask >>= 1;
            if mask == 0 {
                if at + 4 > end {
                    return;
                }
                bits = u32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]);
                at += 4;
                mask = 0x8000_0000;
            }
            if (bits & mask) == 0 {
                continue;
            }
        }
        if at + entry_bytes > end {
            return;
        }
        if paletted {
            for k in 0..4 {
                book[i * 4 + k] = b[at + k] as u32;
            }
        } else if entry_bytes == 4 {
            for k in 0..4 {
                let y = b[at + k] as u32;
                book[i * 4 + k] = 0xFF00_0000 | (y << 16) | (y << 8) | y;
            }
        } else {
            let u = i32::from(b[at + 4] as i8);
            let v = i32::from(b[at + 5] as i8);
            for k in 0..4 {
                let y = i32::from(b[at + k]);
                let r = (y + 2 * v).clamp(0, 255) as u32;
                let g = (y - u / 2 - v).clamp(0, 255) as u32;
                let bl = (y + 2 * u).clamp(0, 255) as u32;
                book[i * 4 + k] = 0xFF00_0000 | (r << 16) | (g << 8) | bl;
            }
        }
        at += entry_bytes;
    }
}

impl FrameCodec for CinepakDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        if packet.len() < 10 {
            return None;
        }
        let flags = packet[0] as usize;
        let declared =
            ((packet[1] as usize) << 16) | ((packet[2] as usize) << 8) | (packet[3] as usize);
        let strip_count = ((packet[8] as usize) << 8) | (packet[9] as usize);
        if strip_count == 0 {
            return None;
        }
        let extra = match self.extra_header {
            Some(v) => v,
            None => {
                if declared == 0 {
                    return None;
                }
                let detected = if declared != packet.len() && !packet.len().is_multiple_of(declared)
                {
                    if packet.len() >= 16 && packet[10..16] == [0xFE, 0, 0, 6, 0, 0] {
                        6
                    } else {
                        2
                    }
                } else {
                    0
                };
                self.extra_header = Some(detected);
                detected
            }
        };

        let mut at = 10 + extra;
        if packet.len() < at.saturating_add(strip_count.saturating_mul(12)) {
            return None;
        }
        let mut top = 0usize;
        for i in 0..strip_count.min(MAX_STRIPS) {
            if at + 12 > packet.len() {
                break;
            }
            let mut y1 = ((packet[at + 4] as usize) << 8) | (packet[at + 5] as usize);
            let mut y2 = ((packet[at + 8] as usize) << 8) | (packet[at + 9] as usize);
            if y1 == 0 {
                // Zero means "below the previous strip"; the bottom field is then a height.
                y1 = top;
                y2 = top.saturating_add(y2);
            }
            let x1 = ((packet[at + 6] as usize) << 8) | (packet[at + 7] as usize);
            let x2 = ((packet[at + 10] as usize) << 8) | (packet[at + 11] as usize);
            let size = ((packet[at + 1] as usize) << 16)
                | ((packet[at + 2] as usize) << 8)
                | (packet[at + 3] as usize);
            if size < 12 {
                break;
            }
            at += 12;
            let end = packet.len().min(at.saturating_add(size - 12));
            if i > 0 && (flags & 1) == 0 {
                self.books[i] = self.books[i - 1].clone();
            }
            if x2 > self.padded_width || y2 > self.padded_height || x1 >= x2 || y1 >= y2 {
                break;
            }
            self.decode_strip(packet, at, end, i, x1, x2, y1, y2);
            at = end;
            top = y2;
        }

        let mut f = DecodedFrame::new(FrameLayout::Argb, self.width, self.height, 8, false);
        let mut packed = vec![0u32; self.width * self.height];
        for y in 0..self.height {
            let src_row = &self.picture[y * self.padded_width..y * self.padded_width + self.width];
            let dst_row = &mut packed[y * self.width..(y + 1) * self.width];
            if self.paletted {
                for (dst, &v) in dst_row.iter_mut().zip(src_row.iter()) {
                    *dst = self.palette[(v & 255) as usize];
                }
            } else {
                dst_row.copy_from_slice(src_row);
            }
        }
        f.packed = packed;
        Some(f)
    }

    fn reset_codec(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::classic::ClassicVideoCodec;
    use crate::decoders::video::{FieldOrder, VideoColour};

    fn test_config(width: usize, height: usize, bit_count: usize) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Cinepak,
            tag: "CVID".to_string(),
            width,
            height,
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
    fn opens_and_rejects_invalid_dimensions() {
        assert!(CinepakDecoder::new(&test_config(0, 16, 24)).is_none());
        assert!(CinepakDecoder::new(&test_config(16, 0, 24)).is_none());
        assert!(CinepakDecoder::new(&test_config(16385, 16, 24)).is_none());
        assert!(CinepakDecoder::new(&test_config(32, 24, 24)).is_some());
    }

    #[test]
    fn empty_and_truncated_packets_are_safe() {
        let mut dec = CinepakDecoder::new(&test_config(8, 8, 24)).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0; 9], true).is_none());
        assert!(dec.decode_frame(&[0; 10], true).is_none());
        // Valid 1-strip frame header but truncated strip payload.
        let pkt = [0, 0, 0, 22, 0, 8, 0, 8, 0, 1, 0x10, 0, 0, 12, 0, 0, 0, 0, 0, 8, 0, 8];
        let frame = dec.decode_frame(&pkt, true).unwrap();
        assert_eq!((frame.width, frame.height), (8, 8));
        assert_eq!(frame.packed.len(), 64);
    }
}
