//! Vorbis codebooks (Vorbis I specification, section 3).

use crate::decoders::audio::bits::LsbBits;

const FAST_BITS: usize = 10;

pub struct VorbisCodebook {
    pub dimensions: usize,
    pub entries: usize,
    pub vectors: Vec<f32>,
    fast: Vec<i32>,
    tree: Vec<i32>,
    single: Option<usize>,
}

impl VorbisCodebook {
    pub fn from_bits(b: &mut LsbBits<'_>) -> Option<Self> {
        if b.read(24) != 0x564342 {
            return None;
        }
        let dimensions = b.read(16) as usize;
        let entries = b.read(24) as usize;
        if entries == 0 || entries > (1 << 24) {
            return None;
        }
        let mut lengths = vec![0u8; entries];
        if b.bit() {
            let mut entry = 0usize;
            let mut length = b.read(5) as usize + 1;
            while entry < entries {
                let count = b.read(ilog(entries - entry)) as usize;
                if entry + count > entries || length > 32 {
                    return None;
                }
                for l in &mut lengths[entry..entry + count] {
                    *l = length as u8;
                }
                entry += count;
                length += 1;
            }
        } else {
            let sparse = b.bit();
            for l in &mut lengths {
                if !sparse || b.bit() {
                    *l = (b.read(5) + 1) as u8;
                }
            }
        }

        let lookup = b.read(4) as usize;
        let mut vectors = Vec::new();
        if lookup == 1 || lookup == 2 {
            let minimum = unpack_float(b.read(32));
            let delta = unpack_float(b.read(32));
            let value_bits = b.read(4) as usize + 1;
            let sequence_p = b.bit();
            let values = if lookup == 1 {
                lookup1_values(entries, dimensions)
            } else {
                entries.checked_mul(dimensions)?
            };
            if values > (1 << 24) || dimensions == 0 {
                return None;
            }
            let mut multiplicands = vec![0u32; values];
            for m in &mut multiplicands {
                *m = b.read(value_bits);
            }
            if b.exhausted() {
                return None;
            }
            vectors = unpack_vectors(
                entries,
                dimensions,
                lookup,
                &lengths,
                &multiplicands,
                minimum,
                delta,
                sequence_p,
                values,
            )?;
        } else if lookup != 0 {
            return None;
        }
        if b.exhausted() {
            return None;
        }

        let mut cb = Self {
            dimensions,
            entries,
            vectors,
            fast: vec![-1; 1usize << FAST_BITS],
            tree: vec![0, 0],
            single: None,
        };
        cb.build_decoder(&lengths)?;
        Some(cb)
    }

    #[inline]
    pub fn has_lookup(&self) -> bool {
        !self.vectors.is_empty()
    }

    #[inline]
    pub fn decode(&self, b: &mut LsbBits<'_>) -> isize {
        if let Some(s) = self.single {
            b.skip(1);
            return if b.exhausted() { -1 } else { s as isize };
        }
        let hit = self.fast[b.peek(FAST_BITS) as usize];
        if hit >= 0 {
            b.skip((hit & 31) as usize);
            return if b.exhausted() { -1 } else { (hit >> 5) as isize };
        }
        let mut node = 0usize;
        for _ in 0..32 {
            let next = self.tree[node * 2 + b.read(1) as usize];
            if b.exhausted() {
                return -1;
            }
            if next < 0 {
                return (-next - 1) as isize;
            }
            if next == 0 {
                return -1;
            }
            node = next as usize;
        }
        -1
    }

    #[inline]
    pub fn vector_start(&self, entry: usize) -> usize {
        entry * self.dimensions
    }

    fn build_decoder(&mut self, lengths: &[u8]) -> Option<()> {
        let used: Vec<usize> = lengths
            .iter()
            .enumerate()
            .filter_map(|(i, &l)| if l > 0 { Some(i) } else { None })
            .collect();
        if used.len() == 1 {
            self.single = Some(used[0]);
            return Some(());
        }
        if used.is_empty() {
            return Some(());
        }
        let mut available = [0u32; 33];
        let mut first = true;
        for entry in used {
            let length = lengths[entry] as usize;
            let code: u32;
            if first {
                for (l, slot) in available.iter_mut().enumerate().take(length + 1).skip(1) {
                    *slot = if l == 32 { 1 } else { 1u32 << (32 - l) };
                }
                code = 0;
                first = false;
            } else {
                let mut z = length;
                while z > 0 && available[z] == 0 {
                    z -= 1;
                }
                if z == 0 {
                    return None;
                }
                code = available[z];
                available[z] = 0;
                if z != length {
                    let mut y = length;
                    while y > z {
                        available[y] = code.wrapping_add(if y == 32 { 1 } else { 1u32 << (32 - y) });
                        y -= 1;
                    }
                }
            }
            self.insert(code, length, entry);
        }
        Some(())
    }

    fn insert(&mut self, code: u32, length: usize, entry: usize) {
        if length <= FAST_BITS {
            let mut reversed = 0usize;
            for k in 0..length {
                if (code & (1u32 << (31 - k))) != 0 {
                    reversed |= 1usize << k;
                }
            }
            let value = ((entry as i32) << 5) | (length as i32);
            for fill in 0..(1usize << (FAST_BITS - length)) {
                self.fast[reversed | (fill << length)] = value;
            }
        }
        let mut node = 0usize;
        for k in 0..length {
            let bit = ((code >> (31 - k)) & 1) as usize;
            let slot = node * 2 + bit;
            if k == length - 1 {
                self.tree[slot] = -((entry as i32) + 1);
            } else {
                if self.tree[slot] <= 0 {
                    self.tree[slot] = (self.tree.len() / 2) as i32;
                    self.tree.push(0);
                    self.tree.push(0);
                }
                node = self.tree[slot] as usize;
            }
        }
    }
}

#[inline]
pub fn ilog(x: usize) -> usize {
    if x == 0 {
        0
    } else {
        usize::BITS as usize - x.leading_zeros() as usize
    }
}

#[inline]
pub fn unpack_float(x: u32) -> f32 {
    let mut mantissa = (x & 0x1F_FFFF) as f64;
    if (x & 0x8000_0000) != 0 {
        mantissa = -mantissa;
    }
    let exponent = ((x & 0x7FE0_0000) >> 21) as i32;
    (mantissa * 2f64.powi(exponent - 788)) as f32
}

pub fn lookup1_values(entries: usize, dimensions: usize) -> usize {
    if dimensions == 0 {
        return 0;
    }
    let mut r = (entries as f64).powf(1.0 / dimensions as f64) as usize;
    let fits = |v: usize| -> bool {
        let mut p = 1u128;
        for _ in 0..dimensions {
            p = p.saturating_mul(v as u128);
            if p > entries as u128 {
                return false;
            }
        }
        true
    };
    while fits(r + 1) {
        r += 1;
    }
    while r > 0 && !fits(r) {
        r -= 1;
    }
    r
}

#[allow(clippy::too_many_arguments)]
fn unpack_vectors(
    entries: usize,
    dimensions: usize,
    lookup: usize,
    lengths: &[u8],
    multiplicands: &[u32],
    minimum: f32,
    delta: f32,
    sequence_p: bool,
    values: usize,
) -> Option<Vec<f32>> {
    let total = entries.checked_mul(dimensions)?;
    if total > (1 << 22) || values == 0 {
        return None;
    }
    let mut out = vec![0.0f32; total];
    for entry in 0..entries {
        if lengths[entry] == 0 {
            continue;
        }
        let mut last = 0.0f32;
        if lookup == 1 {
            let mut divisor = 1usize;
            for i in 0..dimensions {
                let offset = (entry / divisor) % values;
                let value = multiplicands[offset] as f32 * delta + minimum + last;
                out[entry * dimensions + i] = value;
                if sequence_p {
                    last = value;
                }
                divisor = divisor.saturating_mul(values).max(1);
            }
        } else {
            for i in 0..dimensions {
                let value = multiplicands[entry * dimensions + i] as f32 * delta + minimum + last;
                out[entry * dimensions + i] = value;
                if sequence_p {
                    last = value;
                }
            }
        }
    }
    Some(out)
}
