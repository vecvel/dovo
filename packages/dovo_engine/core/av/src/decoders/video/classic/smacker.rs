//! Smacker (`SMK2` / `SMK4`) video decoder.
//!
//! Each packet from `SmackerReader` begins with a flags byte, a 768-byte RGB palette, and the
//! LSB-first video bitstream coding 4×4 palette-indexed blocks through four 16-bit Huffman trees
//! (block types, two-colour pairs, 16-bit masks, and full pixels), each with a three-entry MTF
//! value cache.

use dovo_base::io;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};

/// LSB-first bit reader over a byte slice; reads past the end return 0 and set `overrun`.
struct LsbBitReader<'a> {
    bytes: &'a [u8],
    end: usize,
    position: usize,
    overrun: bool,
}

impl<'a> LsbBitReader<'a> {
    fn new(bytes: &'a [u8], start: usize) -> Self {
        Self {
            bytes,
            end: bytes.len() * 8,
            position: start * 8,
            overrun: false,
        }
    }

    #[inline]
    fn bits_left(&self) -> isize {
        self.end as isize - self.position as isize
    }

    #[inline]
    fn bit(&mut self) -> usize {
        if self.position >= self.end {
            self.overrun = true;
            self.position += 1;
            return 0;
        }
        let v = ((self.bytes[self.position >> 3] >> (self.position & 7)) & 1) as usize;
        self.position += 1;
        v
    }

    fn read(&mut self, n: usize) -> usize {
        let mut v = 0usize;
        for k in 0..n {
            v |= self.bit() << k;
        }
        v
    }
}

/// Pre-order byte Huffman tree (`0` = leaf + 8-bit value, `1` = internal node).
struct SmackerByteTree {
    /// Non-negative entries are leaf values; negative entries are `-(right child index)` while
    /// the left child is at `index + 1`.
    nodes: Vec<i32>,
}

impl SmackerByteTree {
    fn parse(r: &mut LsbBitReader<'_>) -> Option<Self> {
        let mut nodes = Vec::new();
        let mut leaves = 0usize;
        fn walk(r: &mut LsbBitReader<'_>, nodes: &mut Vec<i32>, leaves: &mut usize, depth: usize) -> bool {
            if depth > 32 || r.overrun {
                return false;
            }
            if r.bit() == 0 {
                if *leaves >= 256 {
                    return false;
                }
                *leaves += 1;
                nodes.push(r.read(8) as i32);
                return true;
            }
            let me = nodes.len();
            nodes.push(0);
            if !walk(r, nodes, leaves, depth + 1) {
                return false;
            }
            nodes[me] = -(nodes.len() as i32);
            walk(r, nodes, leaves, depth + 1)
        }
        if !walk(r, &mut nodes, &mut leaves, 0) {
            return None;
        }
        Some(Self { nodes })
    }

    fn constant(value: u8) -> Self {
        Self {
            nodes: vec![value as i32],
        }
    }

    #[inline]
    fn decode(&self, r: &mut LsbBitReader<'_>) -> usize {
        let mut i = 0usize;
        while self.nodes[i] < 0 {
            if r.bit() == 1 {
                i = (-self.nodes[i]) as usize;
            } else {
                i += 1;
            }
            if r.overrun || i >= self.nodes.len() {
                return 0;
            }
        }
        self.nodes[i] as usize
    }
}

/// 16-bit Huffman value tree from the file header, with a three-entry recent-value cache.
struct SmackerValueTree {
    /// Values, or internal nodes with `NODE_FLAG` set holding the offset to the right subtree.
    values: Vec<u32>,
    recent: [usize; 3],
}

impl SmackerValueTree {
    const NODE_FLAG: u32 = 0x4000_0000;

    fn empty() -> Self {
        Self {
            values: vec![0, 0, 0, 0],
            recent: [1, 2, 3],
        }
    }

    fn parse(r: &mut LsbBitReader<'_>, size: usize) -> Option<Self> {
        let low = if r.bit() == 0 {
            SmackerByteTree::constant(0)
        } else {
            let t = SmackerByteTree::parse(r)?;
            let _ = r.bit();
            t
        };
        let high = if r.bit() == 0 {
            SmackerByteTree::constant(0)
        } else {
            let t = SmackerByteTree::parse(r)?;
            let _ = r.bit();
            t
        };
        let escapes = [r.read(16) as u32, r.read(16) as u32, r.read(16) as u32];
        let mut last = [usize::MAX; 3];
        let limit = (size + 3) >> 2;
        let mut values = Vec::new();

        #[allow(clippy::too_many_arguments)]
        fn walk(
            r: &mut LsbBitReader<'_>,
            low: &SmackerByteTree,
            high: &SmackerByteTree,
            escapes: &[u32; 3],
            last: &mut [usize; 3],
            values: &mut Vec<u32>,
            limit: usize,
            depth: usize,
        ) -> Option<u32> {
            if depth > 500 || values.len() >= limit || r.bits_left() <= 0 {
                return None;
            }
            if r.bit() == 0 {
                let mut v = (low.decode(r) | (high.decode(r) << 8)) as u32;
                if let Some(e) = escapes.iter().position(|&esc| esc == v) {
                    last[e] = values.len();
                    v = 0;
                }
                values.push(v);
                return Some(1);
            }
            let me = values.len();
            values.push(0);
            let left = walk(r, low, high, escapes, last, values, limit, depth + 1)?;
            values[me] = SmackerValueTree::NODE_FLAG | left;
            let right = walk(r, low, high, escapes, last, values, limit, depth + 1)?;
            Some(left + 1 + right)
        }

        walk(r, &low, &high, &escapes, &mut last, &mut values, limit, 0)?;
        let _ = r.bit();
        for slot in &mut last {
            if *slot == usize::MAX {
                *slot = values.len();
                values.push(0);
            }
        }
        Some(Self {
            values,
            recent: last,
        })
    }

    fn reset_cache(&mut self) {
        for &k in &self.recent {
            self.values[k] = 0;
        }
    }

    #[inline]
    fn decode(&mut self, r: &mut LsbBitReader<'_>) -> usize {
        let mut i = 0usize;
        while (self.values[i] & Self::NODE_FLAG) != 0 {
            if r.bit() == 1 {
                i += (self.values[i] & !Self::NODE_FLAG) as usize;
            }
            i += 1;
            if r.overrun || i >= self.values.len() {
                return 0;
            }
        }
        let v = self.values[i];
        let r0 = self.recent[0];
        if v != self.values[r0] {
            let r1 = self.recent[1];
            let r2 = self.recent[2];
            self.values[r2] = self.values[r1];
            self.values[r1] = self.values[r0];
            self.values[r0] = v;
        }
        v as usize
    }
}

const RUNS: [usize; 64] = {
    let mut t = [0usize; 64];
    let mut i = 0;
    while i < 64 {
        t[i] = if i < 59 { i + 1 } else { 128 << (i - 59) };
        i += 1;
    }
    t
};

/// Software decoder for Smacker (`SMK2` / `SMK4`) video streams.
pub struct SmackerVideoDecoder {
    width: usize,
    height: usize,
    version4: bool,
    picture: Vec<u8>,
    maps: SmackerValueTree,
    pairs: SmackerValueTree,
    full: SmackerValueTree,
    types: SmackerValueTree,
}

impl SmackerVideoDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        let e = &config.extra;
        if width == 0 || height == 0 || width > 8192 || height > 8192 || e.len() <= 20 {
            return None;
        }
        let version4 = e[3] == b'4';
        let sizes: [usize; 4] = std::array::from_fn(|i| io::u32_le(e, 4 + 4 * i) as usize);
        let mut r = LsbBitReader::new(e, 20);
        let mut trees = Vec::with_capacity(4);
        for size in sizes {
            if r.bit() == 0 {
                trees.push(SmackerValueTree::empty());
            } else {
                trees.push(SmackerValueTree::parse(&mut r, size)?);
            }
        }
        let mut iter = trees.into_iter();
        Some(Self {
            width,
            height,
            version4,
            picture: vec![0u8; width * height],
            maps: iter.next()?,
            pairs: iter.next()?,
            full: iter.next()?,
            types: iter.next()?,
        })
    }
}

impl FrameCodec for SmackerVideoDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        if packet.len() <= 769 {
            return None;
        }
        let mut palette = [0u32; 256];
        for (i, slot) in palette.iter_mut().enumerate() {
            let base = 1 + 3 * i;
            *slot = 0xFF00_0000
                | ((packet[base] as u32) << 16)
                | ((packet[base + 1] as u32) << 8)
                | (packet[base + 2] as u32);
        }
        self.maps.reset_cache();
        self.pairs.reset_cache();
        self.full.reset_cache();
        self.types.reset_cache();

        let mut r = LsbBitReader::new(packet, 769);
        let width = self.width;
        let columns = width >> 2;
        let blocks = columns * (self.height >> 2);
        let mut block = 0usize;
        let origin = |n: usize| (n / columns) * 4 * width + (n % columns) * 4;

        while block < blocks && !r.overrun {
            let kind = self.types.decode(&mut r);
            let mut run = RUNS[(kind >> 2) & 0x3F];
            match kind & 3 {
                0 => {
                    while run > 0 && block < blocks {
                        let colours = self.pairs.decode(&mut r);
                        let mut mask = self.maps.decode(&mut r);
                        let hi = (colours >> 8) as u8;
                        let lo = (colours & 0xFF) as u8;
                        let o = origin(block);
                        for y in 0..4 {
                            let row = o + y * width;
                            for x in 0..4 {
                                self.picture[row + x] =
                                    if (mask & (1 << x)) != 0 { hi } else { lo };
                            }
                            mask >>= 4;
                        }
                        block += 1;
                        run -= 1;
                    }
                }
                1 => {
                    let mode = if self.version4 {
                        if r.bit() == 1 {
                            1
                        } else if r.bit() == 1 {
                            2
                        } else {
                            0
                        }
                    } else {
                        0
                    };
                    while run > 0 && block < blocks {
                        let o = origin(block);
                        match mode {
                            0 => {
                                for y in 0..4 {
                                    let right = self.full.decode(&mut r);
                                    let left = self.full.decode(&mut r);
                                    let row = o + y * width;
                                    self.picture[row] = (left & 0xFF) as u8;
                                    self.picture[row + 1] = (left >> 8) as u8;
                                    self.picture[row + 2] = (right & 0xFF) as u8;
                                    self.picture[row + 3] = (right >> 8) as u8;
                                }
                            }
                            1 => {
                                for band in 0..2 {
                                    let v = self.full.decode(&mut r);
                                    let lo = (v & 0xFF) as u8;
                                    let hi = (v >> 8) as u8;
                                    for y in 0..2 {
                                        let row = o + (band * 2 + y) * width;
                                        self.picture[row] = lo;
                                        self.picture[row + 1] = lo;
                                        self.picture[row + 2] = hi;
                                        self.picture[row + 3] = hi;
                                    }
                                }
                            }
                            _ => {
                                for band in 0..2 {
                                    let right = self.full.decode(&mut r);
                                    let left = self.full.decode(&mut r);
                                    for y in 0..2 {
                                        let row = o + (band * 2 + y) * width;
                                        self.picture[row] = (left & 0xFF) as u8;
                                        self.picture[row + 1] = (left >> 8) as u8;
                                        self.picture[row + 2] = (right & 0xFF) as u8;
                                        self.picture[row + 3] = (right >> 8) as u8;
                                    }
                                }
                            }
                        }
                        block += 1;
                        run -= 1;
                    }
                }
                2 => {
                    block += run.min(blocks - block);
                }
                _ => {
                    let v = (kind >> 8) as u8;
                    while run > 0 && block < blocks {
                        let o = origin(block);
                        for y in 0..4 {
                            let row = o + y * width;
                            self.picture[row..row + 4].fill(v);
                        }
                        block += 1;
                        run -= 1;
                    }
                }
            }
        }

        let mut f = DecodedFrame::new(FrameLayout::Argb, self.width, self.height, 8, false);
        f.packed = self
            .picture
            .iter()
            .map(|&idx| palette[idx as usize])
            .collect();
        Some(f)
    }

    fn reset_codec(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::{FieldOrder, VideoColour};
    use crate::decoders::video::classic::ClassicVideoCodec;

    fn empty_trees_config() -> ClassicVideoConfig {
        let mut extra = vec![0u8; 21];
        extra[0..4].copy_from_slice(b"SMK2");
        // Byte 20 = 0 -> four 0 bits -> four empty trees.
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Smacker,
            tag: "V_SMACKER".to_string(),
            width: 8,
            height: 8,
            bit_count: 0,
            extra,
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn rejects_bad_config_and_short_packets() {
        let mut bad = empty_trees_config();
        bad.extra = vec![0u8; 10];
        assert!(SmackerVideoDecoder::new(&bad).is_none());

        let mut dec = SmackerVideoDecoder::new(&empty_trees_config()).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0u8; 769], true).is_none());
    }

    #[test]
    fn decodes_minimal_packet() {
        let mut dec = SmackerVideoDecoder::new(&empty_trees_config()).unwrap();
        let mut pkt = vec![0u8; 770];
        pkt[0] = 2; // keyframe
        pkt[1..4].copy_from_slice(&[0x11, 0x22, 0x33]); // palette[0]
        let f = dec.decode_frame(&pkt, true).unwrap();
        assert_eq!((f.width, f.height), (8, 8));
        assert_eq!(f.layout, FrameLayout::Argb);
        assert_eq!(f.packed.len(), 64);
        assert!(f.packed.iter().all(|&px| px == 0xFF11_2233));
        dec.reset_codec();
    }
}
