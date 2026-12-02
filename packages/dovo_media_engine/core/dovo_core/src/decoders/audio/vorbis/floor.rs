//! Vorbis floors (Vorbis I specification, sections 6 and 7).

use std::collections::HashSet;
use std::f64::consts::PI;

use super::codebook::{ilog, VorbisCodebook};
use super::setup::VorbisIdentification;
use crate::decoders::audio::bits::LsbBits;

pub struct VorbisFloorState {
    pub values: Vec<i32>,
    pub coefficients: Vec<f32>,
    pub amplitude: usize,
}

impl VorbisFloorState {
    pub fn new(capacity: usize) -> Self {
        Self {
            values: vec![0; capacity],
            coefficients: vec![0.0; capacity],
            amplitude: 0,
        }
    }
}

#[allow(clippy::large_enum_variant)]
pub enum VorbisFloor {
    Zero(VorbisFloor0),
    One(VorbisFloor1),
}

impl VorbisFloor {
    pub fn read(
        b: &mut LsbBits<'_>,
        codebooks: usize,
        id: &VorbisIdentification,
    ) -> Option<Self> {
        match b.read(16) {
            0 => VorbisFloor0::from_bits(b, codebooks, id).map(Self::Zero),
            1 => VorbisFloor1::from_bits(b, codebooks).map(Self::One),
            _ => None,
        }
    }

    pub fn state_capacity(&self) -> usize {
        match self {
            Self::Zero(f) => f.order + 64,
            Self::One(f) => f.x_list.len(),
        }
    }

    pub fn decode(
        &self,
        b: &mut LsbBits<'_>,
        books: &[VorbisCodebook],
        state: &mut VorbisFloorState,
    ) -> bool {
        match self {
            Self::Zero(f) => f.decode(b, books, state),
            Self::One(f) => f.decode(b, books, state),
        }
    }

    pub fn apply(&self, state: &mut VorbisFloorState, spectrum: &mut [f32], long: bool) {
        match self {
            Self::Zero(f) => f.apply(state, spectrum, long),
            Self::One(f) => f.apply(state, spectrum),
        }
    }
}

pub struct VorbisFloor0 {
    pub order: usize,
    rate: usize,
    bark_map_size: usize,
    amplitude_bits: usize,
    amplitude_offset: usize,
    books: Vec<usize>,
    cos_short: Vec<f32>,
    cos_long: Vec<f32>,
    map_short: Vec<i32>,
    map_long: Vec<i32>,
}

impl VorbisFloor0 {
    fn from_bits(
        b: &mut LsbBits<'_>,
        codebooks: usize,
        id: &VorbisIdentification,
    ) -> Option<Self> {
        let order = b.read(8) as usize;
        let rate = b.read(16) as usize;
        let bark_map_size = b.read(16) as usize;
        let amplitude_bits = b.read(6) as usize;
        let amplitude_offset = b.read(8) as usize;
        let count = b.read(4) as usize + 1;
        let mut books = Vec::with_capacity(count);
        for _ in 0..count {
            books.push(b.read(8) as usize);
        }
        if order == 0
            || bark_map_size == 0
            || rate == 0
            || amplitude_bits > 32
            || books.iter().any(|&idx| idx >= codebooks)
        {
            return None;
        }
        let (map_short, cos_short) = Self::bark_map(id.blocksize0 / 2, rate, bark_map_size);
        let (map_long, cos_long) = Self::bark_map(id.blocksize1 / 2, rate, bark_map_size);
        Some(Self {
            order,
            rate,
            bark_map_size,
            amplitude_bits,
            amplitude_offset,
            books,
            cos_short,
            cos_long,
            map_short,
            map_long,
        })
    }

    #[inline]
    fn bark(x: f64) -> f64 {
        13.1 * (0.00074 * x).atan() + 2.24 * (0.0000000185 * x * x).atan() + 0.0001 * x
    }

    fn bark_map(n: usize, rate: usize, size: usize) -> (Vec<i32>, Vec<f32>) {
        let mut map = vec![0i32; n + 1];
        let mut cosines = vec![0.0f32; n];
        let scale = size as f64 / Self::bark(0.5 * rate as f64);
        for i in 0..n {
            let v = (Self::bark(rate as f64 * i as f64 / (2 * n) as f64) * scale).floor() as usize;
            map[i] = v.min(size - 1) as i32;
            cosines[i] = (PI * map[i] as f64 / size as f64).cos() as f32;
        }
        map[n] = -1;
        (map, cosines)
    }

    fn decode(
        &self,
        b: &mut LsbBits<'_>,
        codebooks: &[VorbisCodebook],
        state: &mut VorbisFloorState,
    ) -> bool {
        let amplitude = b.read(self.amplitude_bits) as usize;
        if amplitude == 0 {
            return false;
        }
        let number = b.read(ilog(self.books.len())) as usize;
        if number >= self.books.len() || b.exhausted() {
            return false;
        }
        let book = &codebooks[self.books[number]];
        if !book.has_lookup() || book.dimensions == 0 {
            return false;
        }
        let mut count = 0usize;
        let mut last = 0.0f32;
        while count < self.order {
            let entry = book.decode(b);
            if entry < 0 {
                return false;
            }
            let start = book.vector_start(entry as usize);
            for j in 0..book.dimensions {
                if count + j < state.coefficients.len() {
                    state.coefficients[count + j] = book.vectors[start + j] + last;
                }
            }
            count += book.dimensions;
            let last_idx = count.min(state.coefficients.len()) - 1;
            last = state.coefficients[last_idx];
        }
        state.amplitude = amplitude;
        true
    }

    fn apply(&self, state: &VorbisFloorState, spectrum: &mut [f32], long: bool) {
        let n = spectrum.len();
        let (map, cosines) = if long {
            (&self.map_long, &self.cos_long)
        } else {
            (&self.map_short, &self.cos_short)
        };
        if map.len() != n + 1 {
            return;
        }
        let _ = (self.rate, self.bark_map_size);
        let lsp: Vec<f32> = (0..self.order)
            .map(|i| (state.coefficients[i] as f64).cos() as f32)
            .collect();
        let max_amplitude = ((1u64 << self.amplitude_bits) - 1) as f64;
        let gain = state.amplitude as f64 * self.amplitude_offset as f64 / max_amplitude;
        let mut i = 0usize;
        while i < n {
            let w = cosines[i];
            let (mut p, mut q): (f32, f32);
            if (self.order & 1) == 1 {
                p = 1.0 - w * w;
                q = 0.25;
                for j in 0..(self.order - 1) / 2 {
                    let d = lsp[2 * j + 1] - w;
                    p *= 4.0 * d * d;
                }
                for j in 0..=(self.order - 1) / 2 {
                    let d = lsp[2 * j] - w;
                    q *= 4.0 * d * d;
                }
            } else {
                p = (1.0 - w) / 2.0;
                q = (1.0 + w) / 2.0;
                for j in 0..(self.order / 2) {
                    let dp = lsp[2 * j + 1] - w;
                    let dq = lsp[2 * j] - w;
                    p *= 4.0 * dp * dp;
                    q *= 4.0 * dq * dq;
                }
            }
            let value = (0.11512925 * (gain / ((p + q).sqrt() as f64) - self.amplitude_offset as f64))
                .exp() as f32;
            let bin = map[i];
            while i < n && map[i] == bin {
                spectrum[i] *= value;
                i += 1;
            }
        }
    }
}

pub struct VorbisFloor1 {
    partition_class: Vec<usize>,
    class_dimensions: Vec<usize>,
    class_subclasses: Vec<usize>,
    class_masterbook: Vec<usize>,
    subclass_books: Vec<Vec<isize>>,
    multiplier: usize,
    pub x_list: Vec<usize>,
    sorted: Vec<usize>,
    low: Vec<usize>,
    high: Vec<usize>,
    inverse_db: [f32; 256],
}

impl VorbisFloor1 {
    const RANGES: [usize; 4] = [256, 128, 86, 64];

    fn from_bits(b: &mut LsbBits<'_>, codebooks: usize) -> Option<Self> {
        let partitions = b.read(5) as usize;
        let mut partition_class = Vec::with_capacity(partitions);
        for _ in 0..partitions {
            partition_class.push(b.read(4) as usize);
        }
        let class_count = partition_class.iter().copied().max().map_or(0, |m| m + 1);
        let mut class_dimensions = Vec::with_capacity(class_count);
        let mut class_subclasses = Vec::with_capacity(class_count);
        let mut class_masterbook = Vec::with_capacity(class_count);
        let mut subclass_books = Vec::with_capacity(class_count);
        for _ in 0..class_count {
            class_dimensions.push(b.read(3) as usize + 1);
            let sub = b.read(2) as usize;
            class_subclasses.push(sub);
            class_masterbook.push(if sub != 0 { b.read(8) as usize } else { 0 });
            let mut list = Vec::with_capacity(1 << sub);
            for _ in 0..(1 << sub) {
                list.push(b.read(8) as isize - 1);
            }
            subclass_books.push(list);
        }
        let multiplier = b.read(2) as usize + 1;
        let range_bits = b.read(4) as usize;
        let mut x = vec![0usize, 1usize << range_bits];
        for &c in &partition_class {
            for _ in 0..class_dimensions[c] {
                x.push(b.read(range_bits) as usize);
            }
        }
        if x.len() > 65 * 4
            || b.exhausted()
            || class_masterbook.iter().any(|&m| m >= codebooks)
            || subclass_books
                .iter()
                .any(|sub| sub.iter().any(|&bk| bk >= codebooks as isize))
        {
            return None;
        }
        let unique: HashSet<usize> = x.iter().copied().collect();
        if unique.len() != x.len() {
            return None;
        }
        let mut sorted: Vec<usize> = (0..x.len()).collect();
        sorted.sort_by_key(|&i| x[i]);

        let mut low = vec![0usize; x.len()];
        let mut high = vec![0usize; x.len()];
        for i in 2..x.len() {
            let (mut lo, mut hi) = (0usize, 1usize);
            let (mut lo_x, mut hi_x) = (-1isize, isize::MAX);
            for j in 0..i {
                let xj = x[j] as isize;
                let xi = x[i] as isize;
                if xj < xi && xj > lo_x {
                    lo = j;
                    lo_x = xj;
                }
                if xj > xi && xj < hi_x {
                    hi = j;
                    hi_x = xj;
                }
            }
            low[i] = lo;
            high[i] = hi;
        }

        let mut inverse_db = [0.0f32; 256];
        for (i, slot) in inverse_db.iter_mut().enumerate() {
            *slot = (1.0649863e-07 * (1.0 / 1.0649863e-07f64).powf(i as f64 / 255.0)) as f32;
        }

        Some(Self {
            partition_class,
            class_dimensions,
            class_subclasses,
            class_masterbook,
            subclass_books,
            multiplier,
            x_list: x,
            sorted,
            low,
            high,
            inverse_db,
        })
    }

    fn decode(
        &self,
        b: &mut LsbBits<'_>,
        books: &[VorbisCodebook],
        state: &mut VorbisFloorState,
    ) -> bool {
        if !b.bit() {
            return false;
        }
        let range = Self::RANGES[self.multiplier - 1];
        let bits = ilog(range - 1);
        state.values[0] = b.read(bits) as i32;
        state.values[1] = b.read(bits) as i32;
        let mut offset = 2usize;
        for &c in &self.partition_class {
            let dims = self.class_dimensions[c];
            let sub_bits = self.class_subclasses[c];
            let mask = (1isize << sub_bits) - 1;
            let mut cval = 0isize;
            if sub_bits > 0 {
                cval = books[self.class_masterbook[c]].decode(b);
                if cval < 0 {
                    return false;
                }
            }
            for j in 0..dims {
                let book = self.subclass_books[c][(cval & mask) as usize];
                cval >>= sub_bits;
                if book >= 0 {
                    let v = books[book as usize].decode(b);
                    if v < 0 {
                        return false;
                    }
                    state.values[offset + j] = v as i32;
                } else {
                    state.values[offset + j] = 0;
                }
            }
            offset += dims;
        }
        !b.exhausted()
    }

    #[inline]
    fn render_point(x0: usize, y0: isize, x1: usize, y1: isize, x: usize) -> isize {
        let dy = y1 - y0;
        let adx = (x1 - x0) as isize;
        let off = dy.abs() * (x - x0) as isize / adx;
        if dy < 0 {
            y0 - off
        } else {
            y0 + off
        }
    }

    #[inline]
    fn render_line(
        &self,
        x0: usize,
        y0: isize,
        x1: usize,
        y1: isize,
        v: &mut [f32],
    ) {
        let n = v.len();
        let dy = y1 - y0;
        let adx = (x1 - x0) as isize;
        if adx <= 0 || x0 >= n {
            return;
        }
        let base = dy / adx;
        let sy = if dy < 0 { base - 1 } else { base + 1 };
        let ady = dy.abs() - base.abs() * adx;
        let mut y = y0;
        let mut err = 0isize;
        let end = x1.min(n);
        v[x0] *= self.inverse_db[y.clamp(0, 255) as usize];
        for slot in &mut v[(x0 + 1)..end] {
            err += ady;
            if err >= adx {
                err -= adx;
                y += sy;
            } else {
                y += base;
            }
            *slot *= self.inverse_db[y.clamp(0, 255) as usize];
        }
    }

    fn apply(&self, state: &VorbisFloorState, v: &mut [f32]) {
        let n = v.len();
        let range = Self::RANGES[self.multiplier - 1] as isize;
        let count = self.x_list.len();
        let mut final_y = [0isize; 65 * 4];
        let mut used = [false; 65 * 4];
        used[0] = true;
        used[1] = true;
        final_y[0] = state.values[0] as isize;
        final_y[1] = state.values[1] as isize;
        for i in 2..count {
            let lo = self.low[i];
            let hi = self.high[i];
            let predicted =
                Self::render_point(self.x_list[lo], final_y[lo], self.x_list[hi], final_y[hi], self.x_list[i]);
            let val = state.values[i] as isize;
            let high_room = range - predicted;
            let low_room = predicted;
            let room = high_room.min(low_room) * 2;
            if val != 0 {
                used[lo] = true;
                used[hi] = true;
                used[i] = true;
                final_y[i] = if val >= room {
                    if high_room > low_room {
                        val - low_room + predicted
                    } else {
                        predicted - val + high_room - 1
                    }
                } else if (val & 1) == 1 {
                    predicted - (val + 1) / 2
                } else {
                    predicted + val / 2
                };
            } else {
                used[i] = false;
                final_y[i] = predicted;
            }
        }
        let mut lx = 0usize;
        let mut ly = final_y[self.sorted[0]] * self.multiplier as isize;
        let mut hx = 0usize;
        let mut hy = 0isize;
        for &i in &self.sorted[1..] {
            if !used[i] {
                continue;
            }
            hy = final_y[i] * self.multiplier as isize;
            hx = self.x_list[i];
            self.render_line(lx, ly, hx, hy, v);
            lx = hx;
            ly = hy;
        }
        if hx < n {
            self.render_line(hx, hy, n, hy, v);
        }
    }
}
