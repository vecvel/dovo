//! FFV1 lossless intra video decoder (versions 0, 1, 2, and 3, per RFC 9043).
//!
//! Supports Y'CbCr (any subsampling, optional alpha), grayscale, and RGB (reversible colour
//! transform) at 8 to 16 bits per sample, using either the adaptive binary range coder (default or
//! custom state transitions, optional initial states) or adaptive Golomb-Rice coding with run mode.
//! Context states persist across frames until the next keyframe; slices failing CRC retain the
//! previous frame's samples.

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};

const MAX_DIMENSION: usize = 32768;
const BIT_PADDING: usize = 16;

const LOG2_RUN: [usize; 41] = [
    0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 9, 10, 11, 12, 13,
    14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24,
];

/// Binary range decoder of RFC 9043 section 3.8 (8-bit states, 16-bit low and range).
struct RangeDecoder<'a> {
    bytes: &'a [u8],
    position: usize,
    end: usize,
    start: usize,
    low: i32,
    range: i32,
    overread: usize,
    one: [u8; 256],
    zero: [u8; 256],
}

impl<'a> RangeDecoder<'a> {
    fn new(bytes: &'a [u8], start: usize, end: usize) -> Self {
        let mut end = end.min(bytes.len());
        let mut position = start;
        let mut low = if position + 1 < end {
            ((bytes[position] as i32) << 8) | (bytes[position + 1] as i32)
        } else {
            0
        };
        position += 2;
        if low >= 0xFF00 {
            low = 0xFF00;
            end = position;
        }
        let one = Self::default_one();
        let mut dec = Self {
            bytes,
            position,
            end,
            start,
            low,
            range: 0xFF00,
            overread: 0,
            one,
            zero: [0u8; 256],
        };
        dec.set_zero_from_one();
        dec
    }

    /// Bytes the coder has consumed (including its two-byte lookahead).
    fn consumed(&self) -> usize {
        self.position.saturating_sub(self.start)
    }

    fn use_states(&mut self, table: &[u8; 256]) {
        self.one = *table;
        self.set_zero_from_one();
        // Custom transition table also defines the zero transition of state 255.
        self.zero[255] = 0u8.wrapping_sub(self.one[1]);
    }

    fn set_zero_from_one(&mut self) {
        self.zero = [0u8; 256];
        for i in 1..255 {
            self.zero[i] = 0u8.wrapping_sub(self.one[256 - i]);
        }
    }

    fn set_end(&mut self, new_end: usize) {
        self.end = new_end.min(self.bytes.len());
    }

    #[inline]
    fn refill(&mut self) {
        self.range <<= 8;
        self.low <<= 8;
        if self.position < self.end {
            self.low += self.bytes[self.position] as i32;
            self.position += 1;
        } else {
            self.overread += 1;
        }
    }

    #[inline]
    fn bit(&mut self, state: &mut u8) -> bool {
        let split = (self.range * (*state as i32)) >> 8;
        self.range -= split;
        if self.low < self.range {
            *state = self.zero[*state as usize];
            if self.range < 0x100 {
                self.refill();
            }
            return false;
        }
        self.low -= self.range;
        *state = self.one[*state as usize];
        self.range = split;
        if self.range < 0x100 {
            self.refill();
        }
        true
    }

    /// Decodes a symbol with a 32-entry state set: zero flag, unary exponent, mantissa, sign.
    fn symbol(&mut self, states: &mut [u8], signed: bool) -> i32 {
        if self.bit(&mut states[0]) {
            return 0;
        }
        let mut e = 0usize;
        while self.bit(&mut states[1 + e.min(9)]) {
            e += 1;
            if e > 31 {
                return 0;
            }
        }
        let mut a = 1i32;
        for i in (0..e).rev() {
            let b = i32::from(self.bit(&mut states[22 + i.min(9)]));
            a = a.wrapping_add(a).wrapping_add(b);
        }
        let negative = signed && self.bit(&mut states[11 + e.min(10)]);
        if negative { a.wrapping_neg() } else { a }
    }

    /// Default state transitions (RFC 9043 section 3.8.2.4).
    fn default_one() -> [u8; 256] {
        let mut one = [0i32; 256];
        let unit: i64 = 1i64 << 32;
        let factor = (0.05 * (unit as f64)) as i64;
        let max_p: i32 = 256 - 8;
        let mut last: i32 = 0;
        let mut p: i64 = unit / 2;
        for _ in 0..128 {
            let mut p8 = ((256 * p + unit / 2) >> 32) as i32;
            if p8 <= last {
                p8 = last + 1;
            }
            if last > 0 && last < 256 && p8 <= max_p {
                one[last as usize] = p8;
            }
            p += ((unit - p) * factor + unit / 2) >> 32;
            last = p8;
        }
        for i in (256 - max_p)..=max_p {
            if one[i as usize] == 0 {
                let mut q = ((i as i64) * unit + 128) >> 8;
                q += ((unit - q) * factor + unit / 2) >> 32;
                let mut p8 = ((256 * q + unit / 2) >> 32) as i32;
                if p8 <= i {
                    p8 = i + 1;
                }
                if p8 > max_p {
                    p8 = max_p;
                }
                one[i as usize] = p8;
            }
        }
        let mut out = [0u8; 256];
        for i in 0..256 {
            out[i] = one[i] as u8;
        }
        out
    }
}

#[derive(Clone, Copy)]
struct VlcState {
    error_sum: i64,
    drift: i64,
    bias: i64,
    count: i64,
}

impl Default for VlcState {
    fn default() -> Self {
        Self {
            error_sum: 4,
            drift: 0,
            bias: 0,
            count: 1,
        }
    }
}

#[derive(Clone, Default)]
struct PlaneState {
    table: usize,
    contexts: usize,
    states: Vec<u8>,
    vlc: Vec<VlcState>,
}

#[derive(Clone, Default)]
struct Slice {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    planes: Vec<PlaneState>,
}

/// Lossless intra decoder for FFV1 (`V_FFV1` / `FFV1`) streams.
pub struct Ffv1Decoder {
    width: usize,
    height: usize,
    version: usize,
    micro: usize,
    coder: usize,
    transitions: [u8; 256],
    colourspace: usize,
    bits: usize,
    chroma: bool,
    shift_x: usize,
    shift_y: usize,
    alpha: bool,
    plane_count: usize,
    h_slices: usize,
    v_slices: usize,
    quant_tables: Vec<Vec<i32>>,
    context_counts: Vec<usize>,
    initial_states: Vec<Option<Vec<u8>>>,
    error_check: usize,
    crc_reference: u32,
    header_read: bool,
    slices: Vec<Slice>,
    planes: Vec<Vec<u16>>,
    container_bits: usize,
}

impl Ffv1Decoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        if width == 0 || height == 0 || width > MAX_DIMENSION || height > MAX_DIMENSION {
            return None;
        }
        let container_bits = if (8..=16).contains(&config.bit_count) {
            config.bit_count
        } else {
            8
        };
        let mut dec = Self {
            width,
            height,
            version: 0,
            micro: 0,
            coder: 0,
            transitions: RangeDecoder::default_one(),
            colourspace: 0,
            bits: 8,
            chroma: true,
            shift_x: 1,
            shift_y: 1,
            alpha: false,
            plane_count: 2,
            h_slices: 1,
            v_slices: 1,
            quant_tables: Vec::new(),
            context_counts: Vec::new(),
            initial_states: Vec::new(),
            error_check: 0,
            crc_reference: 0,
            header_read: false,
            slices: Vec::new(),
            planes: Vec::new(),
            container_bits,
        };
        if !config.extra.is_empty() && !dec.read_extra(&config.extra) {
            return None;
        }
        Some(dec)
    }

    fn read_quant_tables(c: &mut RangeDecoder<'_>) -> Option<(Vec<i32>, usize)> {
        let mut table = vec![0i32; 5 * 256];
        let mut product = 1i32;
        for t in 0..5 {
            let mut states = [128u8; 32];
            let mut i = 0usize;
            let mut v = 0i32;
            while i < 128 {
                let len = c.symbol(&mut states, false).checked_add(1)?;
                if len < 1 || (len as usize) > 128 - i {
                    return None;
                }
                for _ in 0..(len as usize) {
                    table[t * 256 + i] = product.wrapping_mul(v);
                    i += 1;
                }
                v += 1;
            }
            for k in 1..128 {
                table[t * 256 + 256 - k] = -table[t * 256 + k];
            }
            table[t * 256 + 128] = -table[t * 256 + 127];
            product = product.checked_mul(2 * v - 1)?;
            if product > 32768 {
                return None;
            }
        }
        Some((table, ((product + 1) / 2) as usize))
    }

    fn read_extra(&mut self, b: &[u8]) -> bool {
        if b.len() < 2 {
            return false;
        }
        let mut c = RangeDecoder::new(b, 0, b.len());
        let mut s = [128u8; 32];
        let ver = c.symbol(&mut s, false);
        if !(2..=3).contains(&ver) {
            return false;
        }
        self.version = ver as usize;
        if self.version > 2 {
            if b.len() < 4 {
                return false;
            }
            c.set_end(b.len() - 4);
            let micro = c.symbol(&mut s, false);
            if micro < 0 {
                return false;
            }
            self.micro = micro as usize;
        }
        let coder = c.symbol(&mut s, false);
        if coder < 0 {
            return false;
        }
        self.coder = coder as usize;
        if self.coder == 2 {
            for i in 1..256 {
                let delta = c.symbol(&mut s, true);
                self.transitions[i] = delta.wrapping_add(c.one[i] as i32) as u8;
            }
        }
        let cs = c.symbol(&mut s, false);
        let bits = c.symbol(&mut s, false);
        let chroma = c.bit(&mut s[0]);
        let sx = c.symbol(&mut s, false);
        let sy = c.symbol(&mut s, false);
        let alpha = c.bit(&mut s[0]);
        let hs = c.symbol(&mut s, false).saturating_add(1);
        let vs = c.symbol(&mut s, false).saturating_add(1);
        if cs < 0
            || bits < 0
            || !(0..=4).contains(&sx)
            || !(0..=4).contains(&sy)
            || hs < 1
            || vs < 1
            || (hs as usize) > self.width
            || (vs as usize) > self.height
            || (hs as usize).saturating_mul(vs as usize) > 1024
        {
            return false;
        }
        self.colourspace = cs as usize;
        self.bits = bits as usize;
        self.chroma = chroma;
        self.shift_x = sx as usize;
        self.shift_y = sy as usize;
        self.alpha = alpha;
        self.plane_count = 2 + usize::from(alpha);
        self.h_slices = hs as usize;
        self.v_slices = vs as usize;

        let count = c.symbol(&mut s, false);
        if !(1..=8).contains(&count) {
            return false;
        }
        let count = count as usize;
        for _ in 0..count {
            let Some((table, contexts)) = Self::read_quant_tables(&mut c) else {
                return false;
            };
            self.quant_tables.push(table);
            self.context_counts.push(contexts);
        }
        let mut delta_states = [[128u8; 32]; 32];
        for i in 0..count {
            if c.bit(&mut s[0]) {
                let ctx_n = self.context_counts[i];
                let mut states = vec![0u8; ctx_n * 32];
                for j in 0..ctx_n {
                    for k in 0..32 {
                        let previous = if j > 0 {
                            states[(j - 1) * 32 + k] as i32
                        } else {
                            128
                        };
                        let delta = c.symbol(&mut delta_states[k], true);
                        states[j * 32 + k] = (previous.wrapping_add(delta) & 0xFF) as u8;
                    }
                }
                self.initial_states.push(Some(states));
            } else {
                self.initial_states.push(None);
            }
        }
        if self.version > 2 {
            let ec = c.symbol(&mut s, false);
            if ec < 0 {
                return false;
            }
            self.error_check = ec as usize;
            if self.error_check >= 2 {
                self.crc_reference = 0x7A8C_4079;
            }
            if self.micro >= 3 {
                let _ = c.symbol(&mut s, false);
            }
            if b.len() < 4 || Self::crc(b, 0, b.len(), self.crc_reference) != self.crc_reference {
                return false;
            }
        }
        self.header_read = true;
        true
    }

    /// Keyframe header of versions 0, 1, and 2.
    fn read_frame_header(&mut self, c: &mut RangeDecoder<'_>, s: &mut [u8; 32]) -> bool {
        if self.version < 2 {
            let v = c.symbol(s, false);
            if !(0..2).contains(&v) {
                return false;
            }
            self.version = v as usize;
            let coder = c.symbol(s, false);
            if coder < 0 {
                return false;
            }
            self.coder = coder as usize;
            if self.coder == 2 {
                for i in 1..256 {
                    let t = c.symbol(s, true) + c.one[i] as i32;
                    if !(1..=255).contains(&t) {
                        return false;
                    }
                    self.transitions[i] = t as u8;
                }
            } else {
                self.transitions = RangeDecoder::default_one();
            }
            let cs = c.symbol(s, false);
            let bits = if self.version > 0 {
                c.symbol(s, false)
            } else {
                self.container_bits as i32
            };
            let chroma = c.bit(&mut s[0]);
            let sx = c.symbol(s, false);
            let sy = c.symbol(s, false);
            let alpha = c.bit(&mut s[0]);
            if cs < 0 || bits < 0 || !(0..=4).contains(&sx) || !(0..=4).contains(&sy) {
                return false;
            }
            self.colourspace = cs as usize;
            self.bits = bits as usize;
            self.chroma = chroma;
            self.shift_x = sx as usize;
            self.shift_y = sy as usize;
            self.alpha = alpha;
            self.plane_count = 2 + usize::from(alpha);
            let Some((table, contexts)) = Self::read_quant_tables(c) else {
                return false;
            };
            self.quant_tables = vec![table];
            self.context_counts = vec![contexts];
            self.initial_states = vec![None];
            if self.slices.len() != 1 || self.slices[0].planes.len() != self.plane_count {
                self.slices = vec![Slice {
                    x: 0,
                    y: 0,
                    w: self.width,
                    h: self.height,
                    planes: vec![PlaneState::default(); self.plane_count],
                }];
            }
            for p in self.slices[0].planes.iter_mut() {
                p.table = 0;
                p.contexts = contexts;
            }
            self.header_read = true;
        } else if self.version == 2 {
            let count = c.symbol(s, false);
            let max_slices = self.h_slices * self.v_slices;
            if count < 1 || (count as usize) > max_slices {
                return false;
            }
            let count = count as usize;
            let mut made = Vec::with_capacity(count);
            for i in 0..count {
                let sx = c.symbol(s, false);
                let sy = c.symbol(s, false);
                let sw = c.symbol(s, false).saturating_add(1);
                let sh = c.symbol(s, false).saturating_add(1);
                if sx < 0
                    || sy < 0
                    || sw < 1
                    || sh < 1
                    || (sx as usize) + (sw as usize) > self.h_slices
                    || (sy as usize) + (sh as usize) > self.v_slices
                {
                    return false;
                }
                let (sx, sy, sw, sh) = (sx as usize, sy as usize, sw as usize, sh as usize);
                let x = sx * self.width / self.h_slices;
                let y = sy * self.height / self.v_slices;
                let w = (sx + sw) * self.width / self.h_slices - x;
                let h = (sy + sh) * self.height / self.v_slices - y;
                let mut planes =
                    if i < self.slices.len() && self.slices[i].planes.len() == self.plane_count {
                        std::mem::take(&mut self.slices[i].planes)
                    } else {
                        vec![PlaneState::default(); self.plane_count]
                    };
                for p in planes.iter_mut() {
                    let idx = c.symbol(s, false);
                    if idx < 0 || (idx as usize) >= self.quant_tables.len() {
                        return false;
                    }
                    let idx = idx as usize;
                    p.table = idx;
                    p.contexts = self.context_counts[idx];
                }
                made.push(Slice { x, y, w, h, planes });
            }
            self.slices = made;
        }
        true
    }

    fn layout_supported(&self) -> bool {
        if !((self.bits >= 8 || self.bits == 0) && self.bits <= 16) {
            return false;
        }
        if self.colourspace == 1 {
            return self.shift_x == 0 && self.shift_y == 0;
        }
        self.colourspace == 0
    }

    fn sample_bits(&self) -> usize {
        if self.bits == 0 { 8 } else { self.bits }
    }

    fn plane_size(&self, p: usize) -> (usize, usize) {
        if self.colourspace == 0 && self.chroma && (p == 1 || p == 2) {
            let cw = (self.width + (1usize << self.shift_x) - 1) >> self.shift_x;
            let ch = (self.height + (1usize << self.shift_y) - 1) >> self.shift_y;
            return (cw, ch);
        }
        (self.width, self.height)
    }

    fn output_planes(&self) -> usize {
        if self.colourspace == 1 {
            3 + usize::from(self.alpha)
        } else {
            1 + if self.chroma { 2 } else { 0 } + usize::from(self.alpha)
        }
    }

    fn allocate_planes(&mut self) {
        let count = self.output_planes();
        if self.planes.len() == count {
            return;
        }
        self.planes = (0..count)
            .map(|p| {
                let (w, h) = self.plane_size(p);
                vec![0u16; w * h]
            })
            .collect();
    }

    fn output(&self) -> DecodedFrame {
        let layout = if self.colourspace == 1 {
            FrameLayout::Gbr
        } else if self.chroma {
            FrameLayout::Yuv {
                shift_x: self.shift_x as u8,
                shift_y: self.shift_y as u8,
            }
        } else {
            FrameLayout::Gray
        };
        let depth = self.sample_bits() as u8;
        let mut f = DecodedFrame::new(layout, self.width, self.height, depth, self.alpha);
        if depth > 8 {
            f.planes16 = self.planes.clone();
        } else {
            f.planes8 = self
                .planes
                .iter()
                .map(|pl| pl.iter().map(|&v| v as u8).collect())
                .collect();
        }
        f
    }

    fn decode_slice(&mut self, index: usize, c: &mut RangeDecoder<'_>, b: &[u8], key: bool) {
        let mut slice = std::mem::take(&mut self.slices[index]);
        // Custom transitions apply from the slice header on.
        if self.coder == 2 {
            c.use_states(&self.transitions);
        }
        if self.version > 2 {
            let mut s = [128u8; 32];
            let sx = c.symbol(&mut s, false);
            let sy = c.symbol(&mut s, false);
            let sw = c.symbol(&mut s, false).saturating_add(1);
            let sh = c.symbol(&mut s, false).saturating_add(1);
            if sx < 0
                || sy < 0
                || sw < 1
                || sh < 1
                || (sx as usize) + (sw as usize) > self.h_slices
                || (sy as usize) + (sh as usize) > self.v_slices
            {
                self.slices[index] = slice;
                return;
            }
            let (sx, sy, sw, sh) = (sx as usize, sy as usize, sw as usize, sh as usize);
            slice.x = sx * self.width / self.h_slices;
            slice.y = sy * self.height / self.v_slices;
            slice.w = (sx + sw) * self.width / self.h_slices - slice.x;
            slice.h = (sy + sh) * self.height / self.v_slices - slice.y;
            for p in slice.planes.iter_mut() {
                let idx = c.symbol(&mut s, false);
                if idx < 0 || (idx as usize) >= self.quant_tables.len() {
                    self.slices[index] = slice;
                    return;
                }
                let idx = idx as usize;
                if p.contexts < self.context_counts[idx] {
                    p.states.clear();
                    p.vlc.clear();
                }
                p.table = idx;
                p.contexts = self.context_counts[idx];
            }
            let _ = c.symbol(&mut s, false); // picture structure
            let _ = c.symbol(&mut s, false); // sample aspect ratio
            let _ = c.symbol(&mut s, false);
        }
        if slice.w == 0 || slice.h == 0 {
            self.slices[index] = slice;
            return;
        }
        for p in slice.planes.iter_mut() {
            if self.coder != 0 {
                if p.states.len() != p.contexts * 32 || key {
                    if let Some(ref initial) = self.initial_states[p.table]
                        && initial.len() == p.contexts * 32
                    {
                        p.states = initial.clone();
                    } else {
                        p.states = vec![128u8; p.contexts * 32];
                    }
                }
            } else if p.vlc.len() != p.contexts || key {
                p.vlc = vec![VlcState::default(); p.contexts];
            }
        }

        // Golomb-Rice slices: bits start where the range-coded slice header ends (one byte of
        // lookahead is returned).
        let mut padded = Vec::new();
        let payload_len = if self.coder == 0 {
            if self.version == 3 && self.micro >= 2 {
                let mut st = 129u8;
                let _ = c.bit(&mut st);
            }
            let skip = if self.version > 2 || (slice.x == 0 && slice.y == 0) {
                c.consumed().saturating_sub(1)
            } else {
                0
            };
            let start = c.start.saturating_add(skip).min(c.end);
            let slice_bytes = &b[start..c.end];
            padded.extend_from_slice(slice_bytes);
            padded.resize(slice_bytes.len() + BIT_PADDING, 0);
            slice_bytes.len()
        } else {
            padded.resize(BIT_PADDING, 0);
            0
        };
        let mut g = BitReader::new(&padded, payload_len);

        if self.colourspace == 0 {
            let cw = (slice.w + (1usize << self.shift_x) - 1) >> self.shift_x;
            let ch = (slice.h + (1usize << self.shift_y) - 1) >> self.shift_y;
            let cx = slice.x >> self.shift_x;
            let cy = slice.y >> self.shift_y;
            let mut out = 0usize;
            self.decode_plane(
                c,
                &mut g,
                0,
                &mut slice.planes[0],
                slice.x,
                slice.y,
                slice.w,
                slice.h,
            );
            out += 1;
            if self.chroma {
                self.decode_plane(c, &mut g, 1, &mut slice.planes[1], cx, cy, cw, ch);
                self.decode_plane(c, &mut g, 2, &mut slice.planes[1], cx, cy, cw, ch);
                out = 3;
            }
            if self.alpha {
                let context = if self.chroma { 2 } else { 1 }.min(slice.planes.len() - 1);
                self.decode_plane(
                    c,
                    &mut g,
                    out,
                    &mut slice.planes[context],
                    slice.x,
                    slice.y,
                    slice.w,
                    slice.h,
                );
            }
        } else {
            self.decode_rgb(c, &mut g, &mut slice);
        }

        self.slices[index] = slice;
    }

    /// Two line buffers per plane (`w + 6`, samples at offset 3) swapped each row so the current
    /// buffer still holds the row two above for five-input contexts.
    #[allow(clippy::too_many_arguments)]
    fn decode_plane(
        &mut self,
        c: &mut RangeDecoder<'_>,
        g: &mut BitReader<'_>,
        index: usize,
        state: &mut PlaneState,
        x: usize,
        y: usize,
        w: usize,
        h: usize,
    ) {
        if w == 0 || h == 0 {
            return;
        }
        let (pw, ph) = self.plane_size(index);
        if x + w > pw || y + h > ph {
            return;
        }
        let bits = self.sample_bits();
        let coder = self.coder;
        let q = &self.quant_tables[state.table];
        let mut previous = vec![0i32; w + 6];
        let mut current = vec![0i32; w + 6];
        let mut run_index = 0usize;
        for row in 0..h {
            std::mem::swap(&mut previous, &mut current);
            current[2] = previous[3];
            previous[3 + w] = previous[2 + w];
            Self::decode_line(
                c,
                g,
                &mut current,
                &previous,
                w,
                state,
                q,
                coder,
                bits,
                &mut run_index,
            );
            let base = (y + row) * pw + x;
            let out = &mut self.planes[index];
            for k in 0..w {
                out[base + k] = current[3 + k] as u16;
            }
        }
    }

    /// RGB: G, B, R(, A) lines interleaved per row, coded with reversible colour transform at
    /// `sample_bits + 1` bits.
    fn decode_rgb(&mut self, c: &mut RangeDecoder<'_>, g: &mut BitReader<'_>, slice: &mut Slice) {
        let w = slice.w;
        if w == 0 || slice.h == 0 || slice.x + w > self.width || slice.y + slice.h > self.height {
            return;
        }
        let count = 3 + usize::from(self.alpha);
        let sample_bits = self.sample_bits();
        let offset = 1i32 << sample_bits;
        let coder = self.coder;
        let mut previous = vec![vec![0i32; w + 6]; count];
        let mut current = vec![vec![0i32; w + 6]; count];
        let mut run_index = 0usize;
        let swapped = sample_bits > 8 && sample_bits < 16 && !self.alpha;

        for row in 0..slice.h {
            for p in 0..count {
                std::mem::swap(&mut previous[p], &mut current[p]);
                current[p][2] = previous[p][3];
                previous[p][3 + w] = previous[p][2 + w];
                let plane_state = &mut slice.planes[p.div_ceil(2)];
                let q = &self.quant_tables[plane_state.table];
                Self::decode_line(
                    c,
                    g,
                    &mut current[p],
                    &previous[p],
                    w,
                    plane_state,
                    q,
                    coder,
                    sample_bits + 1,
                    &mut run_index,
                );
            }
            let base = (slice.y + row) * self.width + slice.x;
            for k in 0..w {
                let mut bb = current[1][3 + k].wrapping_sub(offset);
                let mut rr = current[2][3 + k].wrapping_sub(offset);
                let gg = current[0][3 + k].wrapping_sub(bb.wrapping_add(rr) >> 2);
                bb = bb.wrapping_add(gg);
                rr = rr.wrapping_add(gg);
                // Between 9 and 15 bits without alpha the first two planes come out swapped.
                self.planes[usize::from(swapped)][base + k] = gg as u16;
                self.planes[usize::from(!swapped)][base + k] = bb as u16;
                self.planes[2][base + k] = rr as u16;
                if self.alpha {
                    self.planes[3][base + k] = current[3][3 + k] as u16;
                }
            }
        }
    }

    #[inline]
    fn median(a: i32, b: i32, c: i32) -> i32 {
        a.min(b).max(a.max(b).min(c))
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_line(
        c: &mut RangeDecoder<'_>,
        g: &mut BitReader<'_>,
        cur: &mut [i32],
        last: &[i32],
        w: usize,
        state: &mut PlaneState,
        q: &[i32],
        coder: usize,
        bits: usize,
        run_index: &mut usize,
    ) {
        let mask = ((1i64 << bits) - 1) as i32;
        let five_inputs = q[3 * 256 + 127] != 0 || q[4 * 256 + 127] != 0;
        let wrap = bits == 16;

        let context = |cur: &[i32], x: usize| -> i32 {
            let l = cur[x + 2];
            let lt = last[x + 2];
            let t = last[x + 3];
            let rt = last[x + 4];
            let mut v = q[(l.wrapping_sub(lt) & 255) as usize]
                + q[256 + (lt.wrapping_sub(t) & 255) as usize]
                + q[512 + (t.wrapping_sub(rt) & 255) as usize];
            if five_inputs {
                // `cur[x + 3]` still holds the sample two rows above.
                v += q[768 + (cur[x + 1].wrapping_sub(l) & 255) as usize]
                    + q[1024 + (cur[x + 3].wrapping_sub(t) & 255) as usize];
            }
            v
        };
        let predict = |cur: &[i32], x: usize| -> i32 {
            let l = cur[x + 2];
            let t = last[x + 3];
            Self::median(l, l.wrapping_add(t).wrapping_sub(last[x + 2]), t)
        };
        let store = |v: i32| -> i32 { if wrap { (v as i16) as i32 } else { v } };

        if coder != 0 {
            for x in 0..w {
                let mut ctx = context(cur, x);
                let negative = ctx < 0;
                if negative {
                    ctx = -ctx;
                }
                let ctx_idx = ctx as usize;
                let mut diff = if ctx_idx < state.contexts {
                    c.symbol(&mut state.states[ctx_idx * 32..(ctx_idx + 1) * 32], true)
                } else {
                    0
                };
                if negative {
                    diff = diff.wrapping_neg();
                }
                cur[x + 3] = store(predict(cur, x).wrapping_add(diff) & mask);
            }
            return;
        }

        let mut run_mode = 0i32;
        let mut run_count = 0i32;
        let mut x = 0usize;
        while x < w {
            let mut ctx = context(cur, x);
            let negative = ctx < 0;
            if negative {
                ctx = -ctx;
            }
            let ctx_idx = ctx as usize;
            if ctx == 0 && run_mode == 0 {
                run_mode = 1;
            }
            let mut diff: i32;
            if run_mode != 0 {
                if run_count == 0 && run_mode == 1 {
                    if g.bit() == 1 {
                        run_count = 1i32 << LOG2_RUN[*run_index];
                        if x + (run_count as usize) <= w {
                            *run_index = (*run_index + 1).min(40);
                        }
                    } else {
                        let rbits = LOG2_RUN[*run_index];
                        run_count = if rbits > 0 { g.read(rbits) as i32 } else { 0 };
                        if *run_index > 0 {
                            *run_index -= 1;
                        }
                        run_mode = 2;
                    }
                }
                if cur[x + 2] == last[x + 2] {
                    while run_count > 1 && w - x > 1 {
                        cur[x + 3] = last[x + 3];
                        x += 1;
                        run_count -= 1;
                    }
                } else {
                    while run_count > 1 && w - x > 1 {
                        cur[x + 3] = predict(cur, x);
                        x += 1;
                        run_count -= 1;
                    }
                }
                run_count -= 1;
                if run_count < 0 {
                    run_mode = 0;
                    run_count = 0;
                    diff = if ctx_idx < state.vlc.len() {
                        Self::vlc_symbol(g, &mut state.vlc[ctx_idx], bits)
                    } else {
                        0
                    };
                    if diff >= 0 {
                        diff += 1;
                    }
                } else {
                    diff = 0;
                }
            } else {
                diff = if ctx_idx < state.vlc.len() {
                    Self::vlc_symbol(g, &mut state.vlc[ctx_idx], bits)
                } else {
                    0
                };
            }
            if negative {
                diff = diff.wrapping_neg();
            }
            cur[x + 3] = store(predict(cur, x).wrapping_add(diff) & mask);
            x += 1;
        }
    }

    /// Adaptive Golomb-Rice residual (RFC 9043 section 3.8.1).
    fn vlc_symbol(g: &mut BitReader<'_>, s: &mut VlcState, bits: usize) -> i32 {
        let mut k = 0usize;
        let mut i = s.count;
        while i < s.error_sum {
            k += 1;
            i += i;
        }
        k = k.min(20);
        // Unsigned Golomb-Rice with a 12-zero escape to a raw `bits`-bit value.
        let mut zeros = 0usize;
        while zeros < 12 && g.bits_left() > 0 && g.bit() == 0 {
            zeros += 1;
        }
        let u = if zeros < 12 {
            (zeros << k) | if k > 0 { g.read(k) } else { 0 }
        } else {
            g.read(bits) + 11
        };
        let mut v = ((u as i64) >> 1) ^ -((u as i64) & 1);
        if 2 * s.drift + s.count < 0 {
            v = !v;
        }
        let mut r = v + s.bias;
        // Sign-extend to `bits`.
        let shift = 64 - bits;
        r = (r << shift) >> shift;
        // Adapt state.
        s.error_sum += v.abs();
        let mut drift = s.drift + v;
        let mut count = s.count;
        if count == 128 {
            count >>= 1;
            drift >>= 1;
            s.error_sum >>= 1;
        }
        count += 1;
        if drift <= -count {
            s.bias = (s.bias - 1).max(-128);
            drift = (drift + count).max(-count + 1);
        } else if drift > 0 {
            s.bias = (s.bias + 1).min(127);
            drift = (drift - count).min(0);
        }
        s.drift = drift;
        s.count = count;
        r as i32
    }

    /// CRC-32 (IEEE polynomial, MSB-first, no final inversion).
    fn crc(b: &[u8], start: usize, end: usize, initial: u32) -> u32 {
        const TABLE: [u32; 256] = {
            let mut table = [0u32; 256];
            let mut n = 0usize;
            while n < 256 {
                let mut c = (n as u32) << 24;
                let mut k = 0;
                while k < 8 {
                    c = if (c & 0x8000_0000) != 0 {
                        (c << 1) ^ 0x04C1_1DB7
                    } else {
                        c << 1
                    };
                    k += 1;
                }
                table[n] = c;
                n += 1;
            }
            table
        };
        let mut c = initial;
        for &byte in &b[start..end] {
            c = (c << 8) ^ TABLE[((c >> 24) as u8 ^ byte) as usize];
        }
        c
    }
}

impl FrameCodec for Ffv1Decoder {
    fn reset_codec(&mut self) {}

    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let b = packet;
        if b.len() < 2 {
            return None;
        }
        let mut c = RangeDecoder::new(b, 0, b.len());
        let mut key_state = 128u8;
        let key = c.bit(&mut key_state);
        let mut s = [128u8; 32];
        if key {
            if !self.read_frame_header(&mut c, &mut s) {
                self.header_read = false;
                return None;
            }
        } else if !self.header_read || (self.slices.is_empty() && self.version < 3) {
            return None;
        }
        if !self.layout_supported() {
            return None;
        }
        self.allocate_planes();

        // Slice positions: v3 slices end with a 24-bit size (and optional CRC trailer), walked
        // backwards from the end of the packet.
        let trailer = 3 + if self.error_check != 0 { 5 } else { 0 };
        let mut ranges: Vec<(usize, usize)> = Vec::new();
        if self.version > 2 {
            let mut end = b.len();
            while ranges.len() < 1024 && end > trailer {
                let size = ((b[end - trailer] as usize) << 16)
                    | ((b[end - trailer + 1] as usize) << 8)
                    | (b[end - trailer + 2] as usize);
                if size + trailer > end {
                    break;
                }
                ranges.push((end - size - trailer, end));
                end -= size + trailer;
            }
            if ranges.is_empty() {
                return None;
            }
            ranges.reverse();
            // First slice starts at packet start (sharing the frame header).
            ranges[0].0 = 0;
            if self.slices.len() != ranges.len() {
                self.slices = (0..ranges.len())
                    .map(|_| Slice {
                        planes: vec![PlaneState::default(); self.plane_count],
                        ..Default::default()
                    })
                    .collect();
            }
        } else {
            let mut end = b.len();
            let mut list = Vec::with_capacity(self.slices.len());
            for i in (0..self.slices.len()).rev() {
                if i == 0 {
                    list.push((0, end));
                } else {
                    if end < trailer {
                        return None;
                    }
                    let size = ((b[end - trailer] as usize) << 16)
                        | ((b[end - trailer + 1] as usize) << 8)
                        | (b[end - trailer + 2] as usize);
                    if size + trailer > end {
                        return None;
                    }
                    list.push((end - size - trailer, end));
                    end -= size + trailer;
                }
            }
            list.reverse();
            ranges = list;
        }

        let mut first_coder = Some(c);
        for (i, &(r_start, r_end)) in ranges.iter().enumerate() {
            let damaged = self.error_check != 0
                && Self::crc(b, r_start, r_end, self.crc_reference) != self.crc_reference;
            let mut coder_of_slice = if i == 0 {
                let mut fc = first_coder.take()?;
                fc.set_end(r_end);
                fc
            } else {
                RangeDecoder::new(b, r_start, r_end)
            };
            if damaged {
                continue;
            }
            self.decode_slice(i, &mut coder_of_slice, b, key);
        }
        Some(self.output())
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
    fn read(&mut self, n: usize) -> usize {
        if n == 0 {
            return 0;
        }
        let v = (self.window() >> (64 - n)) as usize;
        self.position += n;
        v
    }

    #[inline]
    fn bit(&mut self) -> usize {
        let byte = (self.position >> 3).min(self.count);
        let v = ((self.bytes[byte] >> (7 - (self.position & 7))) & 1) as usize;
        self.position += 1;
        v
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::{FieldOrder, VideoColour};
    use crate::decoders::video::classic::ClassicVideoCodec;

    fn test_config(width: usize, height: usize, extra: Vec<u8>) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Ffv1,
            tag: "FFV1".to_string(),
            width,
            height,
            bit_count: 8,
            extra,
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn open_validates_dimensions_and_extra() {
        assert!(Ffv1Decoder::new(&test_config(0, 16, Vec::new())).is_none());
        assert!(Ffv1Decoder::new(&test_config(16, 0, Vec::new())).is_none());
        // v0/v1 streams have empty extradata and carry parameters in keyframes.
        assert!(Ffv1Decoder::new(&test_config(16, 16, Vec::new())).is_some());
        // Corrupt extradata for v2/v3 is rejected.
        assert!(Ffv1Decoder::new(&test_config(16, 16, vec![0xFF, 0xFF])).is_none());
    }

    #[test]
    fn empty_and_truncated_packets_return_none() {
        let mut dec = Ffv1Decoder::new(&test_config(16, 16, Vec::new())).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0u8], true).is_none());
        assert!(dec.decode_frame(&[0x00, 0x00], false).is_none());
    }
}
