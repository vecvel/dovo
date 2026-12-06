//! Shared helpers for classic, archival, and game video decoders: bounds-checked packet
//! reading, indexed-palette pictures, QuickTime image descriptions, and default Macintosh
//! / Video for Windows colour tables.

use dovo_base::io;
use crate::decoders::video::classic::frame::{DecodedFrame, FrameLayout};

/// Bounds-checked sequential byte cursor over a packet slice.
///
/// Reads past the end yield zero and set `overrun` so truncated packets never panic or read
/// out of bounds.
#[derive(Clone, Debug)]
pub struct ByteCursor<'a> {
    bytes: &'a [u8],
    pub position: usize,
    overrun: bool,
}

impl<'a> ByteCursor<'a> {
    pub fn new(bytes: &'a [u8], offset: usize) -> Self {
        Self {
            bytes,
            position: offset,
            overrun: false,
        }
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.bytes.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }

    #[inline]
    pub fn left(&self) -> usize {
        self.bytes.len().saturating_sub(self.position)
    }

    #[inline]
    pub fn at_end(&self) -> bool {
        self.position >= self.bytes.len()
    }

    #[inline]
    pub fn overrun(&self) -> bool {
        self.overrun
    }

    #[inline]
    pub fn bytes(&self) -> &'a [u8] {
        self.bytes
    }

    #[inline]
    pub fn u8(&mut self) -> usize {
        if self.position < self.bytes.len() {
            let v = self.bytes[self.position] as usize;
            self.position += 1;
            v
        } else {
            self.overrun = true;
            0
        }
    }

    #[inline]
    pub fn u16_be(&mut self) -> usize {
        let a = self.u8();
        (a << 8) | self.u8()
    }

    #[inline]
    pub fn u16_le(&mut self) -> usize {
        let a = self.u8();
        a | (self.u8() << 8)
    }

    #[inline]
    pub fn u24_be(&mut self) -> usize {
        let a = self.u16_be();
        (a << 8) | self.u8()
    }

    #[inline]
    pub fn u32_be(&mut self) -> u32 {
        let a = self.u16_be() as u32;
        (a << 16) | (self.u16_be() as u32)
    }

    #[inline]
    pub fn u32_le(&mut self) -> u32 {
        let a = self.u16_le() as u32;
        a | ((self.u16_le() as u32) << 16)
    }

    #[inline]
    pub fn skip(&mut self, n: usize) {
        let next = self.position.saturating_add(n);
        if next > self.bytes.len() {
            self.overrun = true;
            self.position = self.bytes.len();
        } else {
            self.position = next;
        }
    }
}

/// A 256-entry colour table (`0xAARRGGBB`) and the palette-indexed picture it colours.
#[derive(Clone, Debug)]
pub struct IndexedPicture {
    pub width: usize,
    pub height: usize,
    pub indices: Vec<u8>,
    pub palette: Vec<u32>,
}

impl IndexedPicture {
    pub fn new(width: usize, height: usize, palette: Option<&[u32]>) -> Self {
        let mut table = palette.map(<[u32]>::to_vec).unwrap_or_default();
        if table.len() < 256 {
            table.resize(256, 0xFF00_0000);
        }
        Self {
            width,
            height,
            indices: vec![0u8; width.saturating_mul(height)],
            palette: table,
        }
    }

    /// Expands the indexed pixels through `palette` into a packed ARGB `DecodedFrame`.
    pub fn frame(&self) -> DecodedFrame {
        let mut f = DecodedFrame::new(FrameLayout::Argb, self.width, self.height, 8, false);
        f.packed = self.indices.iter().map(|&idx| self.palette[idx as usize]).collect();
        f
    }
}

/// Parses the colour table following a VFW `BITMAPINFOHEADER` (`B, G, R, reserved` per entry)
/// for 1–8 bit formats into `0xAARRGGBB` words.
pub fn vfw_palette(extra: &[u8], bit_count: usize) -> Option<Vec<u32>> {
    if bit_count == 0 || bit_count > 8 {
        return None;
    }
    let count = (extra.len() / 4).min(1usize << bit_count);
    if count == 0 {
        return None;
    }
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let o = i * 4;
        out.push(
            0xFF00_0000
                | ((extra[o + 2] as u32) << 16)
                | ((extra[o + 1] as u32) << 8)
                | (extra[o] as u32),
        );
    }
    Some(out)
}

/// Parsed QuickTime video sample description (bytes after box size and type): dimensions,
/// depth, colour table, and trailing child atoms.
#[derive(Clone, Debug)]
pub struct QuickTimeImageDescription {
    pub width: usize,
    pub height: usize,
    pub depth: usize,
    pub palette: Option<Vec<u32>>,
    pub atoms: Vec<u8>,
}

impl QuickTimeImageDescription {
    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() < 78 {
            return None;
        }
        let width = io::u16_be(data, 24) as usize;
        let height = io::u16_be(data, 26) as usize;
        let raw_depth = io::u16_be(data, 74) as usize;
        let table_id = io::u16_be(data, 76) as i16;
        let mut at = 78usize;
        // Depths 33–40 are grayscale at `depth - 32`.
        let bits = if raw_depth > 32 { raw_depth - 32 } else { raw_depth };
        let palette = if bits > 0 && bits <= 8 {
            if raw_depth > 32 {
                Some(gray_ramp(bits))
            } else if table_id == 0 && at + 8 <= data.len() {
                // Inline colour table: seed (4), flags (2), last index (2), then 8-byte entries
                // of (index, R, G, B) as 16-bit big-endian components.
                let flags = io::u16_be(data, at + 4);
                let last = io::u16_be(data, at + 6) as usize;
                at += 8;
                let mut colours = vec![0xFF00_0000u32; 1usize << bits];
                if last < 256 {
                    for k in 0..=last {
                        if at + 8 > data.len() {
                            break;
                        }
                        let index = if flags & 0x8000 != 0 {
                            k
                        } else {
                            io::u16_be(data, at) as usize
                        };
                        if index < colours.len() {
                            colours[index] = 0xFF00_0000
                                | ((data[at + 2] as u32) << 16)
                                | ((data[at + 4] as u32) << 8)
                                | (data[at + 6] as u32);
                        }
                        at += 8;
                    }
                }
                Some(colours)
            } else {
                Some(mac_default_palette(bits))
            }
        } else {
            None
        };
        let atoms = if at < data.len() {
            data[at..].to_vec()
        } else {
            Vec::new()
        };
        Some(Self {
            width,
            height,
            depth: raw_depth,
            palette,
            atoms,
        })
    }
}

#[inline]
const fn argb(r: u32, g: u32, b: u32) -> u32 {
    0xFF00_0000 | (r << 16) | (g << 8) | b
}

/// Grayscale ramp from white (index 0) to black for 1, 2, 4, or 8 bits.
pub fn gray_ramp(bits: usize) -> Vec<u32> {
    let bits = bits.clamp(1, 8);
    let n = 1usize << bits;
    (0..n)
        .map(|i| {
            let v = (255 - i * 255 / (n - 1)) as u32;
            argb(v, v, v)
        })
        .collect()
}

/// Classic Macintosh system colour tables for 1, 2, 4, and 8 bits (`0xAARRGGBB`).
pub fn mac_default_palette(bits: usize) -> Vec<u32> {
    match bits {
        1 => vec![argb(255, 255, 255), argb(0, 0, 0)],
        2 => vec![
            argb(255, 255, 255),
            argb(172, 172, 172),
            argb(85, 85, 85),
            argb(0, 0, 0),
        ],
        4 => vec![
            argb(255, 255, 255),
            argb(252, 243, 5),
            argb(255, 100, 2),
            argb(221, 8, 6),
            argb(242, 8, 132),
            argb(70, 0, 165),
            argb(0, 0, 212),
            argb(2, 171, 234),
            argb(31, 183, 20),
            argb(0, 100, 17),
            argb(86, 44, 5),
            argb(144, 113, 58),
            argb(192, 192, 192),
            argb(128, 128, 128),
            argb(64, 64, 64),
            argb(0, 0, 0),
        ],
        _ => {
            // 6x6x6 colour cube descending from white (omitting black), followed by red, green,
            // blue, and gray ramps for skipped levels, ending with black.
            let mut out = Vec::with_capacity(256);
            const STEPS: [u32; 6] = [255, 204, 153, 102, 51, 0];
            for r in STEPS {
                for g in STEPS {
                    for b in STEPS {
                        if !(r == 0 && g == 0 && b == 0) {
                            out.push(argb(r, g, b));
                        }
                    }
                }
            }
            const RAMP: [u32; 10] = [238, 221, 187, 170, 136, 119, 85, 68, 34, 17];
            for v in RAMP {
                out.push(argb(v, 0, 0));
            }
            for v in RAMP {
                out.push(argb(0, v, 0));
            }
            for v in RAMP {
                out.push(argb(0, 0, v));
            }
            for v in RAMP {
                out.push(argb(v, v, v));
            }
            out.push(argb(0, 0, 0));
            out
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn byte_cursor_reads_and_flags_overrun() {
        let data = [0x12, 0x34, 0x56, 0x78];
        let mut c = ByteCursor::new(&data, 0);
        assert_eq!(c.u16_be(), 0x1234);
        assert_eq!(c.u16_le(), 0x7856);
        assert!(c.at_end());
        assert!(!c.overrun());
        assert_eq!(c.u8(), 0);
        assert!(c.overrun());
    }

    #[test]
    fn mac_palettes_have_expected_sizes_and_endpoints() {
        assert_eq!(mac_default_palette(1).len(), 2);
        assert_eq!(mac_default_palette(2).len(), 4);
        assert_eq!(mac_default_palette(4).len(), 16);
        let p8 = mac_default_palette(8);
        assert_eq!(p8.len(), 256);
        assert_eq!(p8[0], 0xFFFF_FFFF);
        assert_eq!(p8[255], 0xFF00_0000);
    }

    #[test]
    fn vfw_palette_decodes_bgrx() {
        let raw = [0x33u8, 0x22, 0x11, 0x00, 0xCC, 0xBB, 0xAA, 0x00];
        let pal = vfw_palette(&raw, 1).unwrap();
        assert_eq!(pal, vec![0xFF11_2233, 0xFFAA_BBCC]);
    }
}
