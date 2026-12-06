//! Bink video decoder, first generation (revisions `b` through `k`).
//!
//! Decodes 4:2:0 Y'CbCr planes (and an optional alpha plane) of 8×8 blocks row by row, using
//! per-row value bundles coded with sixteen fixed 4-bit Huffman trees remapped per bundle,
//! bit-plane coded DCT coefficients and motion residues, and the codec's integer 8×8 inverse
//! transform. Revision `b` uses fixed-width bundles and intra-frame prediction.

use std::sync::LazyLock;

use dovo_base::io;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};
use super::tables::{
    BINK_INTER_QUANT, BINK_INTRA_QUANT, BINK_OLD_DENOMINATORS, BINK_OLD_INTER_SEED,
    BINK_OLD_INTRA_SEED, BINK_OLD_NUMERATORS, BINK_OLD_RUN_BITS, BINK_OLD_SCALE, BINK_PATTERNS,
    BINK_SCAN, BINK_TREE_CODES, BINK_TREE_LENGTHS,
};

/// LSB-first bit reader over a zero-padded byte slice.
struct BinkBits<'a> {
    bytes: &'a [u8],
    size: usize,
    position: usize,
}

impl<'a> BinkBits<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            size: bytes.len() * 8,
            position: 0,
        }
    }

    #[inline]
    fn left(&self) -> isize {
        self.size as isize - self.position as isize
    }

    #[inline]
    fn peek(&self, n: usize) -> usize {
        let mut v = 0usize;
        let mut got = 0usize;
        let mut at = self.position;
        while got < n {
            let byte = at >> 3;
            if byte >= self.bytes.len() {
                break;
            }
            let shift = at & 7;
            let take = (8 - shift).min(n - got);
            v |= (((self.bytes[byte] as usize) >> shift) & ((1usize << take) - 1)) << got;
            got += take;
            at += take;
        }
        v
    }

    #[inline]
    fn read(&mut self, n: usize) -> usize {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n);
        self.position += n;
        v
    }

    #[inline]
    fn bit(&mut self) -> usize {
        self.read(1)
    }

    #[inline]
    fn skip(&mut self, n: usize) {
        self.position += n;
    }

    #[inline]
    fn align32(&mut self) {
        self.position = (self.position + 31) & !31;
    }
}

struct BinkTree {
    bits: usize,
    symbol: Vec<u8>,
    length: Vec<u8>,
}

impl BinkTree {
    fn new(n: usize) -> Self {
        let codes = &BINK_TREE_CODES[n * 16..n * 16 + 16];
        let lengths = &BINK_TREE_LENGTHS[n * 16..n * 16 + 16];
        let bits = lengths.iter().copied().max().unwrap_or(4) as usize;
        let table_len = 1usize << bits;
        let mut symbol = vec![0u8; table_len];
        let mut length = vec![0u8; table_len];
        for k in 0..16 {
            let code = codes[k] as usize;
            let len = lengths[k] as usize;
            for high in 0..(1usize << (bits - len)) {
                let idx = code | (high << len);
                symbol[idx] = k as u8;
                length[idx] = len as u8;
            }
        }
        Self {
            bits,
            symbol,
            length,
        }
    }
}

static BINK_TREES: LazyLock<[BinkTree; 16]> =
    LazyLock::new(|| std::array::from_fn(BinkTree::new));

struct OldQuant {
    intra: [[i32; 64]; 16],
    inter: [[i32; 64]; 16],
}

static OLD_QUANT: LazyLock<OldQuant> = LazyLock::new(|| {
    let mut inverse = [0usize; 64];
    for (i, &pos) in BINK_SCAN.iter().enumerate() {
        inverse[pos as usize] = i;
    }
    let mut intra = [[0i32; 64]; 16];
    let mut inter = [[0i32; 64]; 16];
    let unit = 1i64 << 18;
    for j in 0..16 {
        let num = BINK_OLD_NUMERATORS[j] as i64;
        let den = BINK_OLD_DENOMINATORS[j] as i64;
        for i in 0..64 {
            let k = inverse[i];
            let s = BINK_OLD_SCALE[i];
            intra[j][k] = (BINK_OLD_INTRA_SEED[i] as i64 * s * num / (den * unit)) as i32;
            inter[j][k] = (BINK_OLD_INTER_SEED[i] as i64 * s * num / (den * unit)) as i32;
        }
    }
    OldQuant { intra, inter }
});

#[derive(Clone, Copy)]
struct BinkHuffman {
    tree: usize,
    map: [u8; 16],
}

impl Default for BinkHuffman {
    fn default() -> Self {
        Self {
            tree: 0,
            map: std::array::from_fn(|i| i as u8),
        }
    }
}

impl BinkHuffman {
    #[inline]
    fn decode(&self, r: &mut BinkBits<'_>) -> usize {
        let t = &BINK_TREES[self.tree];
        let i = r.peek(t.bits);
        r.skip(t.length[i] as usize);
        self.map[t.symbol[i] as usize] as usize
    }

    fn read(r: &mut BinkBits<'_>) -> Self {
        let mut h = Self {
            tree: r.read(4),
            ..Self::default()
        };
        if h.tree == 0 {
            return h;
        }
        if r.bit() == 1 {
            let mut count = r.read(3);
            let mut used = [false; 16];
            for i in 0..=count {
                let sym = r.read(4);
                h.map[i] = sym as u8;
                used[sym] = true;
            }
            for (i, &is_used) in used.iter().enumerate() {
                if count < 15 && !is_used {
                    count += 1;
                    h.map[count] = i as u8;
                }
            }
        } else {
            let depth = r.read(2);
            let mut input: [u8; 16] = std::array::from_fn(|i| i as u8);
            for level in 0..=depth {
                let size = 1usize << level;
                let mut output = [0u8; 16];
                for start in (0..16).step_by(size << 1) {
                    let mut a = start;
                    let mut b = start + size;
                    let mut o = start;
                    let mut left_a = size;
                    let mut left_b = size;
                    while left_a > 0 && left_b > 0 {
                        if r.bit() == 0 {
                            output[o] = input[a];
                            a += 1;
                            left_a -= 1;
                        } else {
                            output[o] = input[b];
                            b += 1;
                            left_b -= 1;
                        }
                        o += 1;
                    }
                    while left_a > 0 {
                        output[o] = input[a];
                        a += 1;
                        o += 1;
                        left_a -= 1;
                    }
                    while left_b > 0 {
                        output[o] = input[b];
                        b += 1;
                        o += 1;
                        left_b -= 1;
                    }
                }
                input = output;
            }
            h.map = input;
        }
        h
    }
}

#[derive(Clone, Default)]
struct BinkBundle {
    bits: usize,
    tree: BinkHuffman,
    values: Vec<i32>,
    decoded: Option<usize>,
    read: usize,
}

impl BinkBundle {
    fn reset(&mut self, capacity: usize) {
        if self.values.len() < capacity {
            self.values.resize(capacity, 0);
        }
        self.decoded = Some(0);
        self.read = 0;
    }

    fn count(&mut self, r: &mut BinkBits<'_>) -> Option<usize> {
        let d = self.decoded?;
        if d > self.read {
            return None;
        }
        let n = r.read(self.bits);
        if n == 0 {
            self.decoded = None;
            return None;
        }
        Some(n)
    }

    #[inline]
    fn next(&mut self) -> i32 {
        if self.read < self.values.len() {
            let v = self.values[self.read];
            self.read += 1;
            v
        } else {
            0
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(usize)]
enum Source {
    BlockTypes = 0,
    SubBlockTypes = 1,
    Colours = 2,
    Pattern = 3,
    XOffset = 4,
    YOffset = 5,
    IntraDc = 6,
    InterDc = 7,
    Run = 8,
}

const ALL_SOURCES: [Source; 9] = [
    Source::BlockTypes,
    Source::SubBlockTypes,
    Source::Colours,
    Source::Pattern,
    Source::XOffset,
    Source::YOffset,
    Source::IntraDc,
    Source::InterDc,
    Source::Run,
];

const OLD_BITS: [usize; 10] = [4, 8, 8, 5, 5, 11, 11, 4, 4, 7];
const OLD_SIGNED: [bool; 10] = [false, false, false, true, true, false, true, false, false, false];

/// Software decoder for Bink 1 (`BIKb`..`BIKk`) video streams.
pub struct BinkVideoDecoder {
    width: usize,
    height: usize,
    revision: u8,
    alpha: bool,
    swap_planes: bool,
    planes: Vec<Vec<u8>>,
    previous: Vec<Vec<u8>>,
    strides: [usize; 4],
    rows: [usize; 4],
    frames: usize,
    bundles: [BinkBundle; 10],
    colour_high: [BinkHuffman; 16],
    last_high: usize,
}

impl BinkVideoDecoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        let e = &config.extra;
        if width == 0 || height == 0 || width > 7680 || height > 4800 || e.len() < 8 || e[0] != b'B'
        {
            return None;
        }
        let revision = e[3];
        let flags = io::u32_le(e, 4);
        let alpha = (flags & 0x10_0000) != 0;
        let swap_planes = revision >= b'h';
        let luma_stride = width.div_ceil(8) * 8;
        let luma_rows = height.div_ceil(8) * 8;
        let chroma_stride = width.div_ceil(16) * 8;
        let chroma_rows = height.div_ceil(16) * 8;
        let strides = [luma_stride, chroma_stride, chroma_stride, luma_stride];
        let rows = [luma_rows, chroma_rows, chroma_rows, luma_rows];
        let plane_count = if alpha { 4 } else { 3 };
        let planes: Vec<Vec<u8>> = (0..plane_count)
            .map(|i| vec![0u8; strides[i] * rows[i]])
            .collect();
        let previous = planes.clone();
        Some(Self {
            width,
            height,
            revision,
            alpha,
            swap_planes,
            planes,
            previous,
            strides,
            rows,
            frames: 0,
            bundles: std::array::from_fn(|_| BinkBundle::default()),
            colour_high: [BinkHuffman::default(); 16],
            last_high: 0,
        })
    }

    fn output(&self) -> DecodedFrame {
        let mut f = DecodedFrame::blank(
            FrameLayout::Yuv {
                shift_x: 1,
                shift_y: 1,
            },
            self.width,
            self.height,
            8,
            self.alpha,
        );
        for (p, src) in self.planes.iter().enumerate() {
            let w = f.plane_width(p);
            let h = f.plane_height(p);
            let stride = self.strides[p];
            let dst = &mut f.planes8[p];
            for y in 0..h {
                dst[y * w..y * w + w].copy_from_slice(&src[y * stride..y * stride + w]);
            }
        }
        f
    }

    #[inline]
    fn length_bits(v: usize) -> usize {
        (usize::BITS - v.leading_zeros()) as usize
    }

    fn read_row(&mut self, r: &mut BinkBits<'_>, s: Source) -> bool {
        let idx = s as usize;
        let Some(count) = self.bundles[idx].count(r) else {
            return true;
        };
        let Some(mut at) = self.bundles[idx].decoded else {
            return true;
        };
        if s != Source::BlockTypes
            && s != Source::SubBlockTypes
            && at.saturating_add(count) > self.bundles[idx].values.len()
        {
            return false;
        }

        match s {
            Source::BlockTypes | Source::SubBlockTypes => {
                let mut n = count;
                if self.revision == b'k' {
                    n ^= 0xBB;
                    if n == 0 {
                        self.bundles[idx].decoded = None;
                        return true;
                    }
                }
                let end = at.saturating_add(n);
                if end > self.bundles[idx].values.len() {
                    return false;
                }
                if r.bit() == 1 {
                    let v = r.read(4) as i32;
                    self.bundles[idx].values[at..end].fill(v);
                    at = end;
                } else {
                    const RUNS: [usize; 4] = [4, 8, 12, 32];
                    let tree = self.bundles[idx].tree;
                    let mut last = 0i32;
                    while at < end {
                        let v = tree.decode(r);
                        if v < 12 {
                            last = v as i32;
                            self.bundles[idx].values[at] = last;
                            at += 1;
                        } else {
                            let run = RUNS[v - 12];
                            if end - at < run {
                                return false;
                            }
                            self.bundles[idx].values[at..at + run].fill(last);
                            at += run;
                        }
                        if r.left() < 0 {
                            return false;
                        }
                    }
                }
            }
            Source::Colours => {
                let tree = self.bundles[idx].tree;
                let rev = self.revision;
                let read_colour = |r: &mut BinkBits<'_>,
                                       colour_high: &[BinkHuffman; 16],
                                       last_high: &mut usize|
                 -> i32 {
                    *last_high = colour_high[*last_high].decode(r);
                    let mut v = ((*last_high) << 4) | tree.decode(r);
                    if rev < b'i' {
                        let neg = (v & 0x80) != 0;
                        let mag = (v & 0x7F) as i32;
                        v = ((if neg { -mag } else { mag }) + 0x80) as usize & 0xFF;
                    }
                    v as i32
                };
                if r.bit() == 1 {
                    let v = read_colour(r, &self.colour_high, &mut self.last_high);
                    self.bundles[idx].values[at..at + count].fill(v);
                    at += count;
                } else {
                    for _ in 0..count {
                        let v = read_colour(r, &self.colour_high, &mut self.last_high);
                        self.bundles[idx].values[at] = v;
                        at += 1;
                        if r.left() < 0 {
                            return false;
                        }
                    }
                }
            }
            Source::Pattern => {
                let tree = self.bundles[idx].tree;
                for _ in 0..count {
                    let v = tree.decode(r) | (tree.decode(r) << 4);
                    self.bundles[idx].values[at] = v as i32;
                    at += 1;
                    if r.left() < 0 {
                        return false;
                    }
                }
            }
            Source::XOffset | Source::YOffset => {
                let tree = self.bundles[idx].tree;
                let read_signed = |v: usize, r: &mut BinkBits<'_>| -> i32 {
                    let iv = v as i32;
                    if iv != 0 && r.bit() == 1 { -iv } else { iv }
                };
                if r.bit() == 1 {
                    let raw = r.read(4);
                    let v = read_signed(raw, r);
                    self.bundles[idx].values[at..at + count].fill(v);
                    at += count;
                } else {
                    for _ in 0..count {
                        let raw = tree.decode(r);
                        self.bundles[idx].values[at] = read_signed(raw, r);
                        at += 1;
                        if r.left() < 0 {
                            return false;
                        }
                    }
                }
            }
            Source::IntraDc | Source::InterDc => {
                let has_sign = s == Source::InterDc;
                let mut v = r.read(11 - usize::from(has_sign)) as i32;
                if has_sign && v != 0 && r.bit() == 1 {
                    v = -v;
                }
                self.bundles[idx].values[at] = v;
                at += 1;
                let rest = count - 1;
                let mut i = 0usize;
                while i < rest {
                    let n = (rest - i).min(8);
                    let size = r.read(4);
                    for _ in 0..n {
                        if size > 0 {
                            let mut d = r.read(size) as i32;
                            if d != 0 && r.bit() == 1 {
                                d = -d;
                            }
                            v += d;
                            if !(-32768..=32767).contains(&v) {
                                return false;
                            }
                        }
                        self.bundles[idx].values[at] = v;
                        at += 1;
                    }
                    i += 8;
                }
            }
            Source::Run => {
                let tree = self.bundles[idx].tree;
                if r.bit() == 1 {
                    let v = r.read(4) as i32;
                    self.bundles[idx].values[at..at + count].fill(v);
                    at += count;
                } else {
                    for _ in 0..count {
                        self.bundles[idx].values[at] = tree.decode(r) as i32;
                        at += 1;
                        if r.left() < 0 {
                            return false;
                        }
                    }
                }
            }
        }
        self.bundles[idx].decoded = Some(at);
        true
    }

    fn read_coefficients(
        r: &mut BinkBits<'_>,
        block: &mut [i32; 64],
        fixed: Option<usize>,
    ) -> Option<(usize, Vec<usize>)> {
        let mut coefficients = [0usize; 128];
        let mut modes = [0u8; 128];
        let mut start = 64usize;
        let mut end = 64usize;
        for (c, m) in [(4usize, 0u8), (24, 0), (44, 0), (1, 3), (2, 3), (3, 3)] {
            coefficients[end] = c;
            modes[end] = m;
            end += 1;
        }
        let mut set = Vec::new();
        let read_val = |bits: usize, r: &mut BinkBits<'_>| -> i32 {
            if bits == 0 {
                return if r.bit() == 1 { -1 } else { 1 };
            }
            let t = (r.read(bits) | (1usize << bits)) as i32;
            if r.bit() == 1 { -t } else { t }
        };
        if r.left() < 4 {
            return None;
        }
        let mut bits = r.read(4) as isize - 1;
        while bits >= 0 {
            let mut pos = start;
            while pos < end {
                if (coefficients[pos] == 0 && modes[pos] == 0) || r.bit() == 0 {
                    pos += 1;
                    continue;
                }
                let mut c = coefficients[pos];
                let mode = modes[pos];
                match mode {
                    0 | 2 => {
                        if mode == 0 {
                            coefficients[pos] = c + 4;
                            modes[pos] = 1;
                        } else {
                            coefficients[pos] = 0;
                            modes[pos] = 0;
                            pos += 1;
                        }
                        for _ in 0..4 {
                            if c >= 64 {
                                return None;
                            }
                            if r.bit() == 1 {
                                start -= 1;
                                coefficients[start] = c;
                                modes[start] = 3;
                            } else {
                                block[BINK_SCAN[c] as usize] = read_val(bits as usize, r);
                                set.push(c);
                            }
                            c += 1;
                        }
                    }
                    1 => {
                        modes[pos] = 2;
                        for _ in 0..3 {
                            c += 4;
                            coefficients[end] = c;
                            modes[end] = 2;
                            end += 1;
                        }
                    }
                    _ => {
                        if c >= 64 {
                            return None;
                        }
                        block[BINK_SCAN[c] as usize] = read_val(bits as usize, r);
                        set.push(c);
                        coefficients[pos] = 0;
                        modes[pos] = 0;
                        pos += 1;
                    }
                }
                if r.left() < 0 || start < 1 || end > 127 {
                    return None;
                }
            }
            bits -= 1;
        }
        let q = fixed.unwrap_or_else(|| r.read(4));
        if q > 15 {
            return None;
        }
        Some((q, set))
    }

    fn dequantize(block: &mut [i32; 64], quant: &[i32], set: &[usize]) {
        block[0] = ((block[0] as i64).wrapping_mul(quant[0] as i64) as i32) >> 11;
        for &c in set {
            let i = BINK_SCAN[c] as usize;
            block[i] = ((block[i] as i64).wrapping_mul(quant[c] as i64) as i32) >> 11;
        }
    }

    fn read_residue(r: &mut BinkBits<'_>, block: &mut [i16; 64], budget: i32) {
        let mut count = budget;
        let mut coefficients = [0usize; 128];
        let mut modes = [0u8; 128];
        let mut start = 64usize;
        let mut end = 64usize;
        for (c, m) in [(4usize, 0u8), (24, 0), (44, 0), (0, 2)] {
            coefficients[end] = c;
            modes[end] = m;
            end += 1;
        }
        let mut non_zero: Vec<usize> = Vec::new();
        let mut mask = 1i16 << r.read(3);
        while mask > 0 {
            for &i in &non_zero {
                if r.bit() == 1 {
                    block[i] = if block[i] < 0 {
                        block[i].wrapping_sub(mask)
                    } else {
                        block[i].wrapping_add(mask)
                    };
                    count -= 1;
                    if count < 0 {
                        return;
                    }
                }
            }
            let mut pos = start;
            while pos < end {
                if (coefficients[pos] == 0 && modes[pos] == 0) || r.bit() == 0 {
                    pos += 1;
                    continue;
                }
                let mut c = coefficients[pos];
                let mode = modes[pos];
                match mode {
                    0 | 2 => {
                        if mode == 0 {
                            coefficients[pos] = c + 4;
                            modes[pos] = 1;
                        } else {
                            coefficients[pos] = 0;
                            modes[pos] = 0;
                            pos += 1;
                        }
                        for _ in 0..4 {
                            if c >= 64 {
                                return;
                            }
                            if r.bit() == 1 {
                                start -= 1;
                                coefficients[start] = c;
                                modes[start] = 3;
                            } else {
                                let i = BINK_SCAN[c] as usize;
                                non_zero.push(i);
                                block[i] = if r.bit() == 1 { -mask } else { mask };
                                count -= 1;
                                if count < 0 {
                                    return;
                                }
                            }
                            c += 1;
                        }
                    }
                    1 => {
                        modes[pos] = 2;
                        for _ in 0..3 {
                            c += 4;
                            coefficients[end] = c;
                            modes[end] = 2;
                            end += 1;
                        }
                    }
                    _ => {
                        if c >= 64 {
                            return;
                        }
                        let i = BINK_SCAN[c] as usize;
                        non_zero.push(i);
                        block[i] = if r.bit() == 1 { -mask } else { mask };
                        coefficients[pos] = 0;
                        modes[pos] = 0;
                        pos += 1;
                        count -= 1;
                        if count < 0 {
                            return;
                        }
                    }
                }
                if r.left() < 0 || start < 1 || end > 127 {
                    return;
                }
            }
            mask >>= 1;
        }
    }

    #[inline]
    fn mul(x: i32, y: i32) -> i32 {
        x.wrapping_mul(y) >> 11
    }

    #[inline]
    fn butterfly(s: [i32; 8]) -> [i32; 8] {
        let a0 = s[0].wrapping_add(s[4]);
        let a1 = s[0].wrapping_sub(s[4]);
        let a2 = s[2].wrapping_add(s[6]);
        let a3 = Self::mul(2896, s[2].wrapping_sub(s[6]));
        let a4 = s[5].wrapping_add(s[3]);
        let a5 = s[5].wrapping_sub(s[3]);
        let a6 = s[1].wrapping_add(s[7]);
        let a7 = s[1].wrapping_sub(s[7]);
        let b0 = a4.wrapping_add(a6);
        let b1 = Self::mul(3784, a5.wrapping_add(a7));
        let b2 = Self::mul(-5352, a5).wrapping_sub(b0).wrapping_add(b1);
        let b3 = Self::mul(2896, a6.wrapping_sub(a4)).wrapping_sub(b2);
        let b4 = Self::mul(2217, a7).wrapping_add(b3).wrapping_sub(b1);
        [
            a0.wrapping_add(a2).wrapping_add(b0),
            a1.wrapping_add(a3).wrapping_sub(a2).wrapping_add(b2),
            a1.wrapping_sub(a3).wrapping_add(a2).wrapping_add(b3),
            a0.wrapping_sub(a2).wrapping_sub(b4),
            a0.wrapping_sub(a2).wrapping_add(b4),
            a1.wrapping_sub(a3).wrapping_add(a2).wrapping_sub(b3),
            a1.wrapping_add(a3).wrapping_sub(a2).wrapping_sub(b2),
            a0.wrapping_add(a2).wrapping_sub(b0),
        ]
    }

    fn inverse(block: &[i32; 64]) -> [i32; 64] {
        let mut temp = [0i32; 64];
        for c in 0..8 {
            if (1..8).all(|k| block[k * 8 + c] == 0) {
                let dc = block[c];
                for k in 0..8 {
                    temp[k * 8 + c] = dc;
                }
            } else {
                let col = std::array::from_fn(|k| block[k * 8 + c]);
                let out = Self::butterfly(col);
                for k in 0..8 {
                    temp[k * 8 + c] = out[k];
                }
            }
        }
        let mut out = [0i32; 64];
        for row in 0..8 {
            let r_in: [i32; 8] = temp[row * 8..row * 8 + 8].try_into().expect("8 elements");
            let r_out = Self::butterfly(r_in);
            for c in 0..8 {
                out[row * 8 + c] = r_out[c].wrapping_add(0x7F) >> 8;
            }
        }
        out
    }

    fn copy_block(&mut self, p: usize, sx: usize, sy: usize, dx: usize, dy: usize) {
        let stride = self.strides[p];
        let src = &self.previous[p];
        let dst = &mut self.planes[p];
        for y in 0..8 {
            let s_row = (sy + y) * stride + sx;
            let d_row = (dy + y) * stride + dx;
            dst[d_row..d_row + 8].copy_from_slice(&src[s_row..s_row + 8]);
        }
    }

    fn run_fill(
        bundles: &mut [BinkBundle; 10],
        r: &mut BinkBits<'_>,
        out: &mut [u8],
        stride: usize,
        base: usize,
    ) -> bool {
        let pattern = r.read(4) * 64;
        let mut i = 0usize;
        let mut k = 0usize;
        loop {
            let run = (bundles[Source::Run as usize].next() + 1).max(0) as usize;
            i += run;
            if i > 64 {
                return false;
            }
            if r.bit() == 1 {
                let v = bundles[Source::Colours as usize].next() as u8;
                for _ in 0..run {
                    let s = BINK_PATTERNS[pattern + k] as usize;
                    out[base + (s >> 3) * stride + (s & 7)] = v;
                    k += 1;
                }
            } else {
                for _ in 0..run {
                    let s = BINK_PATTERNS[pattern + k] as usize;
                    out[base + (s >> 3) * stride + (s & 7)] =
                        bundles[Source::Colours as usize].next() as u8;
                    k += 1;
                }
            }
            if i >= 63 {
                break;
            }
        }
        if i == 63 {
            let s = BINK_PATTERNS[pattern + k] as usize;
            out[base + (s >> 3) * stride + (s & 7)] =
                bundles[Source::Colours as usize].next() as u8;
        }
        true
    }

    fn decode_plane(&mut self, r: &mut BinkBits<'_>, p: usize, chroma: bool) -> bool {
        let stride = self.strides[p];
        let plane_rows = self.rows[p];
        let bw = if chroma {
            self.width.div_ceil(16)
        } else {
            self.width.div_ceil(8)
        };
        let bh = if chroma {
            self.height.div_ceil(16)
        } else {
            self.height.div_ceil(8)
        };
        let plane_w = self.width >> usize::from(chroma);
        let plane_h = self.height >> usize::from(chroma);

        if self.revision == b'k' && r.bit() == 1 {
            let fill = r.read(8) as u8;
            for y in 0..plane_h {
                self.planes[p][y * stride..y * stride + plane_w].fill(fill);
            }
            r.align32();
            return true;
        }

        let aligned = (plane_w.max(8) + 7) & !7;
        let block_bits = Self::length_bits((aligned >> 3) + 511);
        self.bundles[Source::BlockTypes as usize].bits = block_bits;
        self.bundles[Source::SubBlockTypes as usize].bits = Self::length_bits((aligned >> 4) + 511);
        self.bundles[Source::Colours as usize].bits = Self::length_bits(bw * 64 + 511);
        for s in [
            Source::IntraDc,
            Source::InterDc,
            Source::XOffset,
            Source::YOffset,
        ] {
            self.bundles[s as usize].bits = block_bits;
        }
        self.bundles[Source::Pattern as usize].bits = Self::length_bits((bw << 3) + 511);
        self.bundles[Source::Run as usize].bits = Self::length_bits(bw * 48 + 511);

        let capacity = self.width.div_ceil(8) * self.height.div_ceil(8) * 64;
        for s in 0..9 {
            if s == Source::Colours as usize {
                for slot in &mut self.colour_high {
                    *slot = BinkHuffman::read(r);
                }
                self.last_high = 0;
            }
            if s != Source::IntraDc as usize && s != Source::InterDc as usize {
                self.bundles[s].tree = BinkHuffman::read(r);
            }
            self.bundles[s].reset(capacity);
        }

        let limit_x = (bw.saturating_sub(1)) * 8;
        let limit_y = (bh.saturating_sub(1)) * 8;
        let max_offset = (limit_y * stride + limit_x) as isize;

        for by in 0..bh {
            for s in ALL_SOURCES {
                if !self.read_row(r, s) {
                    return false;
                }
            }
            let mut bx = 0usize;
            while bx < bw {
                let x = bx * 8;
                let y = by * 8;
                let mut kind = self.bundles[Source::BlockTypes as usize].next();
                if ((by & 1) == 1 || (bx & 1) == 1) && kind == 1 {
                    bx += 2;
                    continue;
                }
                match kind {
                    0 => {
                        self.copy_block(p, x, y, x, y);
                    }
                    1 => {
                        let mut small = [0u8; 64];
                        kind = self.bundles[Source::SubBlockTypes as usize].next();
                        match kind {
                            3 => {
                                if r.left() < 4
                                    || !Self::run_fill(&mut self.bundles, r, &mut small, 8, 0)
                                {
                                    return false;
                                }
                            }
                            5 => {
                                let mut block = [0i32; 64];
                                block[0] = self.bundles[Source::IntraDc as usize].next();
                                let Some((q, set)) = Self::read_coefficients(r, &mut block, None)
                                else {
                                    return false;
                                };
                                Self::dequantize(
                                    &mut block,
                                    &BINK_INTRA_QUANT[q * 64..q * 64 + 64],
                                    &set,
                                );
                                let pixels = Self::inverse(&block);
                                for (dst, &px) in small.iter_mut().zip(pixels.iter()) {
                                    *dst = px as u8;
                                }
                            }
                            6 => {
                                let v = self.bundles[Source::Colours as usize].next() as u8;
                                for yy in 0..16 {
                                    if y + yy >= plane_rows {
                                        break;
                                    }
                                    let row_base = (y + yy) * stride;
                                    for xx in 0..16 {
                                        if x + xx >= stride {
                                            break;
                                        }
                                        self.planes[p][row_base + x + xx] = v;
                                    }
                                }
                            }
                            8 => {
                                let colours = [
                                    self.bundles[Source::Colours as usize].next() as u8,
                                    self.bundles[Source::Colours as usize].next() as u8,
                                ];
                                for j in 0..8 {
                                    let mut v = self.bundles[Source::Pattern as usize].next();
                                    for i in 0..8 {
                                        small[j * 8 + i] = colours[(v & 1) as usize];
                                        v >>= 1;
                                    }
                                }
                            }
                            9 => {
                                for dst in &mut small {
                                    *dst = self.bundles[Source::Colours as usize].next() as u8;
                                }
                            }
                            _ => return false,
                        }
                        if kind != 6 {
                            for yy in 0..16 {
                                if y + yy >= plane_rows {
                                    break;
                                }
                                let row_base = (y + yy) * stride;
                                for xx in 0..16 {
                                    if x + xx >= stride {
                                        break;
                                    }
                                    self.planes[p][row_base + x + xx] =
                                        small[(yy >> 1) * 8 + (xx >> 1)];
                                }
                            }
                        }
                        bx += 2;
                        continue;
                    }
                    2 => {
                        let sx = x as isize + self.bundles[Source::XOffset as usize].next() as isize;
                        let sy = y as isize + self.bundles[Source::YOffset as usize].next() as isize;
                        let offset = sy * stride as isize + sx;
                        if offset < 0
                            || offset > max_offset
                            || sx < 0
                            || sy < 0
                            || (sx as usize) + 8 > stride
                            || (sy as usize) + 8 > plane_rows
                        {
                            return false;
                        }
                        self.copy_block(p, sx as usize, sy as usize, x, y);
                    }
                    3 => {
                        if !Self::run_fill(
                            &mut self.bundles,
                            r,
                            &mut self.planes[p],
                            stride,
                            y * stride + x,
                        ) {
                            return false;
                        }
                    }
                    4 => {
                        let sx = x as isize + self.bundles[Source::XOffset as usize].next() as isize;
                        let sy = y as isize + self.bundles[Source::YOffset as usize].next() as isize;
                        let offset = sy * stride as isize + sx;
                        if offset < 0
                            || offset > max_offset
                            || sx < 0
                            || sy < 0
                            || (sx as usize) + 8 > stride
                            || (sy as usize) + 8 > plane_rows
                        {
                            return false;
                        }
                        self.copy_block(p, sx as usize, sy as usize, x, y);
                        let mut block = [0i16; 64];
                        let budget = r.read(7) as i32;
                        Self::read_residue(r, &mut block, budget);
                        for (i, &res) in block.iter().enumerate() {
                            let o = (y + i / 8) * stride + x + i % 8;
                            self.planes[p][o] = (self.planes[p][o] as i32 + res as i32) as u8;
                        }
                    }
                    5 => {
                        let mut block = [0i32; 64];
                        block[0] = self.bundles[Source::IntraDc as usize].next();
                        let Some((q, set)) = Self::read_coefficients(r, &mut block, None) else {
                            return false;
                        };
                        Self::dequantize(
                            &mut block,
                            &BINK_INTRA_QUANT[q * 64..q * 64 + 64],
                            &set,
                        );
                        let pixels = Self::inverse(&block);
                        for (i, &px) in pixels.iter().enumerate() {
                            self.planes[p][(y + i / 8) * stride + x + i % 8] = px as u8;
                        }
                    }
                    6 => {
                        let v = self.bundles[Source::Colours as usize].next() as u8;
                        for yy in 0..8 {
                            self.planes[p][(y + yy) * stride + x..(y + yy) * stride + x + 8]
                                .fill(v);
                        }
                    }
                    7 => {
                        let sx = x as isize + self.bundles[Source::XOffset as usize].next() as isize;
                        let sy = y as isize + self.bundles[Source::YOffset as usize].next() as isize;
                        let offset = sy * stride as isize + sx;
                        if offset < 0
                            || offset > max_offset
                            || sx < 0
                            || sy < 0
                            || (sx as usize) + 8 > stride
                            || (sy as usize) + 8 > plane_rows
                        {
                            return false;
                        }
                        self.copy_block(p, sx as usize, sy as usize, x, y);
                        let mut block = [0i32; 64];
                        block[0] = self.bundles[Source::InterDc as usize].next();
                        let Some((q, set)) = Self::read_coefficients(r, &mut block, None) else {
                            return false;
                        };
                        Self::dequantize(
                            &mut block,
                            &BINK_INTER_QUANT[q * 64..q * 64 + 64],
                            &set,
                        );
                        let pixels = Self::inverse(&block);
                        for (i, &px) in pixels.iter().enumerate() {
                            let o = (y + i / 8) * stride + x + i % 8;
                            self.planes[p][o] = (self.planes[p][o] as i32).wrapping_add(px) as u8;
                        }
                    }
                    8 => {
                        let colours = [
                            self.bundles[Source::Colours as usize].next() as u8,
                            self.bundles[Source::Colours as usize].next() as u8,
                        ];
                        for j in 0..8 {
                            let mut v = self.bundles[Source::Pattern as usize].next();
                            for i in 0..8 {
                                self.planes[p][(y + j) * stride + x + i] =
                                    colours[(v & 1) as usize];
                                v >>= 1;
                            }
                        }
                    }
                    9 => {
                        for i in 0..64 {
                            self.planes[p][(y + i / 8) * stride + x + i % 8] =
                                self.bundles[Source::Colours as usize].next() as u8;
                        }
                    }
                    _ => return false,
                }
                bx += 1;
            }
        }
        r.align32();
        true
    }

    fn decode_old_plane(&mut self, r: &mut BinkBits<'_>, p: usize, chroma: bool) -> bool {
        let stride = self.strides[p];
        let plane_rows = self.rows[p];
        let bw = if chroma {
            self.width.div_ceil(16)
        } else {
            self.width.div_ceil(8)
        };
        let bh = if chroma {
            self.height.div_ceil(16)
        } else {
            self.height.div_ceil(8)
        };
        let y_bias: isize = if self.frames == 1 { -15 } else { 0 };
        let capacity = self.width.div_ceil(8) * self.height.div_ceil(8) * 64;
        let mut old: [BinkBundle; 10] = std::array::from_fn(|_| {
            let mut b = BinkBundle {
                bits: 13,
                ..Default::default()
            };
            b.reset(capacity);
            b
        });
        let limit = ((bh.saturating_sub(1) * stride + bw.saturating_sub(1)) * 8) as isize;
        let old_quant = &*OLD_QUANT;

        let copy_within = |plane: &mut [u8], old: &mut [BinkBundle; 10], x: usize, y: usize| {
            let sx = x as isize + old[3].next() as isize;
            let sy = y as isize + old[4].next() as isize + y_bias;
            let offset = sy * stride as isize + sx;
            if offset < 0
                || offset > limit
                || sx < 0
                || sy < 0
                || (sx as usize) + 8 > stride
                || (sy as usize) + 8 > plane_rows
            {
                return;
            }
            let (sx, sy) = (sx as usize, sy as usize);
            let mut temp = [0u8; 64];
            for yy in 0..8 {
                let s_row = (sy + yy) * stride + sx;
                temp[yy * 8..yy * 8 + 8].copy_from_slice(&plane[s_row..s_row + 8]);
            }
            for yy in 0..8 {
                let d_row = (y + yy) * stride + x;
                plane[d_row..d_row + 8].copy_from_slice(&temp[yy * 8..yy * 8 + 8]);
            }
        };

        for by in 0..bh {
            for i in 0..10 {
                let Some(n) = old[i].count(r) else { continue };
                let Some(at) = old[i].decoded else { continue };
                if at.saturating_add(n) > old[i].values.len() {
                    return false;
                }
                let bits = OLD_BITS[i];
                let half = 1i32 << (bits - 1);
                for k in 0..n {
                    let mut v = r.read(bits) as i32;
                    if OLD_SIGNED[i] {
                        v -= half;
                    } else if bits <= 8 {
                        v &= 0xFF;
                    }
                    old[i].values[at + k] = v;
                }
                old[i].decoded = Some(at + n);
            }

            for bx in 0..bw {
                let x = bx * 8;
                let y = by * 8;
                match old[0].next() {
                    0 => {}
                    1 => {
                        let pattern = r.read(4) * 64;
                        let mut i = 0usize;
                        let mut k = 0usize;
                        loop {
                            let fill = r.bit() == 1;
                            let run = r.read(BINK_OLD_RUN_BITS[i] as usize) + 1;
                            i += run;
                            if i > 64 {
                                return false;
                            }
                            let colour = if fill { old[1].next() as u8 } else { 0 };
                            for _ in 0..run {
                                let s = BINK_PATTERNS[pattern + k] as usize;
                                let px = if fill { colour } else { old[1].next() as u8 };
                                self.planes[p][(y + (s >> 3)) * stride + x + (s & 7)] = px;
                                k += 1;
                            }
                            if i >= 63 {
                                break;
                            }
                        }
                        if i == 63 {
                            let s = BINK_PATTERNS[pattern + k] as usize;
                            self.planes[p][(y + (s >> 3)) * stride + x + (s & 7)] =
                                old[1].next() as u8;
                        }
                    }
                    2 => {
                        let mut block = [0i32; 64];
                        block[0] = old[5].next();
                        let q = old[7].next().max(0) as usize;
                        let Some((quant, set)) = Self::read_coefficients(r, &mut block, Some(q))
                        else {
                            return false;
                        };
                        Self::dequantize(&mut block, &old_quant.intra[quant], &set);
                        let pixels = Self::inverse(&block);
                        for (i, &px) in pixels.iter().enumerate() {
                            self.planes[p][(y + i / 8) * stride + x + i % 8] = px as u8;
                        }
                    }
                    3 => {
                        copy_within(&mut self.planes[p], &mut old, x, y);
                        let mut block = [0i16; 64];
                        let budget = old[9].next();
                        Self::read_residue(r, &mut block, budget);
                        for (i, &res) in block.iter().enumerate() {
                            let o = (y + i / 8) * stride + x + i % 8;
                            self.planes[p][o] = (self.planes[p][o] as i32 + res as i32) as u8;
                        }
                    }
                    4 => {
                        copy_within(&mut self.planes[p], &mut old, x, y);
                        let mut block = [0i32; 64];
                        block[0] = old[6].next();
                        let q = old[8].next().max(0) as usize;
                        let Some((quant, set)) = Self::read_coefficients(r, &mut block, Some(q))
                        else {
                            return false;
                        };
                        Self::dequantize(&mut block, &old_quant.inter[quant], &set);
                        let pixels = Self::inverse(&block);
                        for (i, &px) in pixels.iter().enumerate() {
                            let o = (y + i / 8) * stride + x + i % 8;
                            self.planes[p][o] = (self.planes[p][o] as i32).wrapping_add(px) as u8;
                        }
                    }
                    5 => {
                        let v = old[1].next() as u8;
                        for yy in 0..8 {
                            self.planes[p][(y + yy) * stride + x..(y + yy) * stride + x + 8]
                                .fill(v);
                        }
                    }
                    6 => {
                        let colours = [old[1].next() as u8, old[1].next() as u8];
                        for j in 0..8 {
                            let mut v = old[2].next();
                            for i in 0..8 {
                                self.planes[p][(y + j) * stride + x + i] =
                                    colours[(v & 1) as usize];
                                v >>= 1;
                            }
                        }
                    }
                    7 => {
                        copy_within(&mut self.planes[p], &mut old, x, y);
                    }
                    8 => {
                        for i in 0..64 {
                            self.planes[p][(y + i / 8) * stride + x + i % 8] = old[1].next() as u8;
                        }
                    }
                    _ => return false,
                }
            }
        }
        r.align32();
        true
    }
}

impl FrameCodec for BinkVideoDecoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let mut r = BinkBits::new(packet);
        if self.revision > b'b' {
            std::mem::swap(&mut self.planes, &mut self.previous);
        }
        self.frames += 1;
        if self.alpha {
            if self.revision >= b'i' {
                r.skip(32);
            }
            if !self.decode_plane(&mut r, 3, false) {
                return None;
            }
        }
        if self.revision >= b'i' {
            r.skip(32);
        }
        for plane in 0..3 {
            let index = if plane == 0 || !self.swap_planes {
                plane
            } else {
                plane ^ 3
            };
            let ok = if self.revision > b'b' {
                self.decode_plane(&mut r, index, plane != 0)
            } else {
                self.decode_old_plane(&mut r, index, plane != 0)
            };
            if !ok {
                return None;
            }
            if r.left() <= 0 {
                break;
            }
        }
        Some(self.output())
    }

    fn reset_codec(&mut self) {
        self.frames = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::{FieldOrder, VideoColour};
    use crate::decoders::video::classic::ClassicVideoCodec;

    fn test_config(rev: u8) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Bink,
            tag: "V_BINK".to_string(),
            width: 16,
            height: 16,
            bit_count: 0,
            extra: vec![b'B', b'I', b'K', rev, 0, 0, 0, 0],
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn rejects_invalid_config_and_handles_short_packets() {
        let mut bad = test_config(b'i');
        bad.extra = vec![b'K', b'B', b'2', b'i', 0, 0, 0, 0];
        assert!(BinkVideoDecoder::new(&bad).is_none());

        let mut dec = BinkVideoDecoder::new(&test_config(b'i')).unwrap();
        let _ = dec.decode_frame(&[], true);
        let _ = dec.decode_frame(&[0xFF; 12], true);
        dec.reset_codec();
    }

    #[test]
    fn decodes_rev_k_constant_fill_frame() {
        let mut dec = BinkVideoDecoder::new(&test_config(b'k')).unwrap();
        // Revision k: 32-bit skip, then per plane: bit=1 (fill) + 8-bit colour, aligned to 32 bits.
        let mut pkt = vec![0u8; 4 + 12];
        // Plane 0 (Y): fill=1, value=0x40 -> low bit 1, next 8 bits 0x40 -> (0x40 << 1) | 1 = 0x81
        pkt[4] = 0x81;
        // Plane 1 (Cr): fill=1, value=0x80 -> (0x80 << 1) | 1 = 0x01, 0x01
        pkt[8] = 0x01;
        pkt[9] = 0x01;
        // Plane 2 (Cb): fill=1, value=0x80 -> 0x01, 0x01
        pkt[12] = 0x01;
        pkt[13] = 0x01;
        let f = dec.decode_frame(&pkt, true).unwrap();
        assert_eq!((f.width, f.height), (16, 16));
        assert!(f.planes8[0].iter().all(|&v| v == 0x40));
        assert!(f.planes8[1].iter().all(|&v| v == 0x80));
        assert!(f.planes8[2].iter().all(|&v| v == 0x80));
    }
}
