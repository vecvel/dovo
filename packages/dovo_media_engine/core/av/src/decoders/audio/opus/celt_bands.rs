//! CELT band energy, bit allocation, PVQ shape decoding, stereo coupling, and anti-collapse
//! (RFC 6716 sections 4.3.2 to 4.3.6).
#![allow(clippy::approx_constant)]

use super::range::OpusRangeDecoder;
use super::tables;

pub const BANDS: usize = 21;

const PREDICTION_COEFFICIENT: [f32; 4] = [
    29440.0 / 32768.0,
    26112.0 / 32768.0,
    21248.0 / 32768.0,
    16384.0 / 32768.0,
];
const BETA_COEFFICIENT: [f32; 4] = [
    30147.0 / 32768.0,
    22282.0 / 32768.0,
    12124.0 / 32768.0,
    6554.0 / 32768.0,
];
const BETA_INTRA: f32 = 4915.0 / 32768.0;
const SMALL_ENERGY: [u8; 3] = [2, 1, 0];

#[inline]
pub fn celt_exp2(x: f32) -> f32 {
    if matches!(x.partial_cmp(&-50.0), None | Some(std::cmp::Ordering::Less)) {
        return 0.0;
    }
    let whole = x.min(64.0).floor() as i32;
    let fraction = x - whole as f32;
    let r = 0.999_925_2_f32
        + fraction * (0.69583354f32 + fraction * (0.22606716f32 + 0.078_024_52_f32 * fraction));
    let bits = (r.to_bits().wrapping_add((whole as u32) << 23)) & 0x7FFF_FFFF;
    f32::from_bits(bits)
}

#[inline]
pub fn celt_random(seed: u32) -> u32 {
    1_664_525u32.wrapping_mul(seed).wrapping_add(1_013_904_223)
}

#[inline]
fn frac_mul16(a: isize, b: isize) -> isize {
    (16384 + ((a as i16 as i32) * (b as i16 as i32)) as isize) >> 15
}

fn bitexact_cos(x: isize) -> isize {
    let t = (4096 + x * x) >> 13;
    let x2 = (32767 - t) + frac_mul16(t, -7651 + frac_mul16(t, 8277 + frac_mul16(-626, t)));
    1 + x2
}

fn bitexact_log2_tan(isin: isize, icos: isize) -> isize {
    let lc = (64 - (icos as u64).leading_zeros()) as isize;
    let ls = (64 - (isin as u64).leading_zeros()) as isize;
    let c = icos << (15 - lc);
    let s = isin << (15 - ls);
    (ls - lc) * (1 << 11)
        + frac_mul16(s, frac_mul16(s, -2597) + 7932)
        - frac_mul16(c, frac_mul16(c, -2597) + 7932)
}

fn integer_sqrt(value: u32) -> u32 {
    let mut v = value;
    let mut g = 0u32;
    let mut shift = ((32 - v.leading_zeros() as isize) - 1) >> 1;
    let mut b = 1u32 << (shift.max(0) as u32);
    loop {
        let t = ((g << 1) + b).wrapping_shl(shift.max(0) as u32);
        if t <= v {
            g += b;
            v -= t;
        }
        b >>= 1;
        shift -= 1;
        if shift < 0 {
            break;
        }
    }
    g
}

#[inline]
fn pulses_of(q: usize) -> usize {
    if q < 8 {
        q
    } else {
        (8 + (q & 7)) << ((q >> 3) - 1)
    }
}

#[inline]
fn cache_start(band: usize, lm: isize) -> usize {
    tables::CELT_CACHE_INDEX[((lm + 1) as usize) * BANDS + band] as usize
}

fn bits_to_pulses(band: usize, lm: isize, bits: isize) -> usize {
    let c = cache_start(band, lm);
    let cache = tables::CELT_CACHE_BITS;
    let mut lo = 0isize;
    let mut hi = cache[c] as isize;
    let bits = bits - 1;
    for _ in 0..6 {
        let mid = (lo + hi + 1) >> 1;
        if (cache[c + mid as usize] as isize) >= bits {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    let lo_bits = if lo == 0 {
        -1
    } else {
        cache[c + lo as usize] as isize
    };
    if bits - lo_bits <= (cache[c + hi as usize] as isize) - bits {
        lo as usize
    } else {
        hi as usize
    }
}

#[inline]
fn pulses_to_bits(band: usize, lm: isize, pulses: usize) -> isize {
    if pulses == 0 {
        0
    } else {
        tables::CELT_CACHE_BITS[cache_start(band, lm) + pulses] as isize + 1
    }
}

fn laplace(rd: &mut OpusRangeDecoder<'_>, fs0: isize, decay: isize) -> isize {
    let mut value = 0isize;
    let mut fs = fs0;
    let fm = rd.decode_binary(15) as isize;
    let mut fl = 0isize;
    if fm >= fs {
        value += 1;
        fl = fs;
        fs = (((32768 - 32 - fs) * (16384 - decay)) >> 15) + 1;
        while fs > 1 && fm >= fl + 2 * fs {
            fs *= 2;
            fl += fs;
            fs = ((fs - 2) * decay) >> 15;
            fs += 1;
            value += 1;
        }
        if fs <= 1 {
            let di = (fm - fl) >> 1;
            value += di;
            fl += 2 * di;
        }
        if fm < fl + fs {
            value = -value;
        } else {
            fl += fs;
        }
    }
    rd.update(fl as u32, (fl + fs).min(32768) as u32, 32768);
    value
}

pub fn coarse_energy(
    rd: &mut OpusRangeDecoder<'_>,
    old: &mut [f32],
    start: usize,
    end: usize,
    intra: bool,
    channels: usize,
    lm: usize,
) {
    let model = (lm * 2 + usize::from(intra)) * 42;
    let mut prev = [0.0f32; 2];
    let coef = if intra { 0.0 } else { PREDICTION_COEFFICIENT[lm] };
    let beta = if intra { BETA_INTRA } else { BETA_COEFFICIENT[lm] };
    let budget = (rd.storage * 8) as isize;
    for i in start..end {
        for (c, prev_c) in prev.iter_mut().enumerate().take(channels) {
            let tell = rd.tell();
            let qi = if budget - tell >= 15 {
                let pi = 2 * i.min(20);
                laplace(
                    rd,
                    (tables::CELT_ENERGY_MODEL[model + pi] as isize) << 7,
                    (tables::CELT_ENERGY_MODEL[model + pi + 1] as isize) << 6,
                )
            } else if budget - tell >= 2 {
                let q = rd.icdf(&SMALL_ENERGY, 2) as isize;
                (q >> 1) ^ -(q & 1)
            } else if budget - tell >= 1 {
                if rd.bit(1) { -1 } else { 0 }
            } else {
                -1
            };
            let q = qi as f32;
            let at = i + c * BANDS;
            old[at] = old[at].max(-9.0);
            old[at] = coef * old[at] + *prev_c + q;
            *prev_c = *prev_c + q - beta * q;
        }
    }
}

pub fn fine_energy(
    rd: &mut OpusRangeDecoder<'_>,
    old: &mut [f32],
    start: usize,
    end: usize,
    fine_quant: &[usize],
    channels: usize,
) {
    for (i, &fq) in fine_quant.iter().enumerate().take(end).skip(start) {
        if fq == 0 {
            continue;
        }
        for c in 0..channels {
            let q2 = rd.raw_bits(fq);
            let offset = (q2 as f32 + 0.5) * ((1usize << (14 - fq)) as f32) * (1.0 / 16384.0) - 0.5;
            old[i + c * BANDS] += offset;
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub fn finalise_energy(
    rd: &mut OpusRangeDecoder<'_>,
    old: &mut [f32],
    start: usize,
    end: usize,
    fine_quant: &[usize],
    priority: &[usize],
    bits_left: isize,
    channels: usize,
) {
    let mut left = bits_left;
    for prio in 0..2 {
        let mut i = start;
        while i < end && left >= channels as isize {
            if fine_quant[i] >= 8 || priority[i] != prio {
                i += 1;
                continue;
            }
            for c in 0..channels {
                let q2 = rd.raw_bits(1);
                let offset =
                    (q2 as f32 - 0.5) * ((1usize << (14 - fine_quant[i] - 1)) as f32) * (1.0 / 16384.0);
                old[i + c * BANDS] += offset;
                left -= 1;
            }
            i += 1;
        }
    }
}

const LOG2_FRACTION: [isize; 24] = [
    0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37,
];

pub struct CeltAllocation {
    pub coded_bands: usize,
    pub intensity: usize,
    pub dual_stereo: bool,
    pub balance: isize,
    pub pulses: [isize; 21],
    pub fine_quant: [usize; 21],
    pub fine_priority: [usize; 21],
}

impl CeltAllocation {
    pub fn caps(lm: usize, channels: usize) -> [isize; 21] {
        std::array::from_fn(|i| {
            let n = (tables::CELT_BANDS[i + 1] - tables::CELT_BANDS[i]) << lm;
            ((tables::CELT_CACHE_CAPS[21 * (2 * lm + channels - 1) + i] as isize + 64)
                * channels as isize
                * n as isize)
                >> 2
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn compute(
        rd: &mut OpusRangeDecoder<'_>,
        start: usize,
        end: usize,
        offsets: &[isize],
        cap: &[isize; 21],
        trim: isize,
        total_in: isize,
        c: usize,
        lm: usize,
    ) -> Self {
        let e = tables::CELT_BANDS;
        let mut total = total_in.max(0);
        let mut skip_start = start;
        let skip_reserve = if total >= 8 { 8 } else { 0 };
        total -= skip_reserve;
        let mut intensity_reserve = 0isize;
        let mut dual_reserve = 0isize;
        if c == 2 {
            intensity_reserve = LOG2_FRACTION[end - start];
            if intensity_reserve > total {
                intensity_reserve = 0;
            } else {
                total -= intensity_reserve;
                dual_reserve = if total >= 8 { 8 } else { 0 };
                total -= dual_reserve;
            }
        }
        let mut thresh = [0isize; 21];
        let mut trim_offset = [0isize; 21];
        for j in start..end {
            let width = (e[j + 1] - e[j]) as isize;
            thresh[j] = ((c as isize) << 3).max(((3 * width) << (lm + 3)) >> 4);
            trim_offset[j] =
                ((c as isize) * width * (trim - 5 - lm as isize) * (end - j - 1) as isize * (1isize << (lm + 3)))
                    >> 6;
            if (width << lm) == 1 {
                trim_offset[j] -= (c as isize) << 3;
            }
        }
        let mut lo = 1isize;
        let mut hi = 10isize;
        while lo <= hi {
            let mut done = false;
            let mut psum = 0isize;
            let mid = (lo + hi) >> 1;
            for j in (start..end).rev() {
                let n = (e[j + 1] - e[j]) as isize;
                let mut bits =
                    (((c as isize) * n * tables::CELT_ALLOCATION[mid as usize * 21 + j] as isize) << lm) >> 2;
                if bits > 0 {
                    bits = (bits + trim_offset[j]).max(0);
                }
                bits += offsets[j];
                if bits >= thresh[j] || done {
                    done = true;
                    psum += bits.min(cap[j]);
                } else if bits >= ((c as isize) << 3) {
                    psum += (c as isize) << 3;
                }
            }
            if psum > total {
                hi = mid - 1;
            } else {
                lo = mid + 1;
            }
        }
        hi = lo;
        lo -= 1;
        let mut bits1 = [0isize; 21];
        let mut bits2 = [0isize; 21];
        for j in start..end {
            let n = (e[j + 1] - e[j]) as isize;
            let mut b1 =
                (((c as isize) * n * tables::CELT_ALLOCATION[lo as usize * 21 + j] as isize) << lm) >> 2;
            let mut b2 = if hi >= 11 {
                cap[j]
            } else {
                (((c as isize) * n * tables::CELT_ALLOCATION[hi as usize * 21 + j] as isize) << lm) >> 2
            };
            if b1 > 0 {
                b1 = (b1 + trim_offset[j]).max(0);
            }
            if b2 > 0 {
                b2 = (b2 + trim_offset[j]).max(0);
            }
            if lo > 0 {
                b1 += offsets[j];
            }
            b2 += offsets[j];
            if offsets[j] > 0 {
                skip_start = j;
            }
            b2 = (b2 - b1).max(0);
            bits1[j] = b1;
            bits2[j] = b2;
        }

        let floor = (c as isize) << 3;
        let stereo = usize::from(c > 1);
        let log_m = (lm as isize) << 3;
        let mut lo_i = 0isize;
        let mut hi_i = 64isize;
        for _ in 0..6 {
            let mid = (lo_i + hi_i) >> 1;
            let mut psum = 0isize;
            let mut done = false;
            for j in (start..end).rev() {
                let tmp = bits1[j] + ((mid * bits2[j]) >> 6);
                if tmp >= thresh[j] || done {
                    done = true;
                    psum += tmp.min(cap[j]);
                } else if tmp >= floor {
                    psum += floor;
                }
            }
            if psum > total {
                hi_i = mid;
            } else {
                lo_i = mid;
            }
        }
        let mut psum = 0isize;
        let mut done = false;
        let mut bits = [0isize; 21];
        for j in (start..end).rev() {
            let mut tmp = bits1[j] + ((lo_i * bits2[j]) >> 6);
            if tmp < thresh[j] && !done {
                tmp = if tmp >= floor { floor } else { 0 };
            } else {
                done = true;
            }
            tmp = tmp.min(cap[j]);
            bits[j] = tmp;
            psum += tmp;
        }
        let mut coded = end;
        loop {
            let j = coded - 1;
            if j <= skip_start {
                total += skip_reserve;
                break;
            }
            let mut left = total - psum;
            let span = (e[coded] - e[start]) as isize;
            let per_coeff = ((left as i32 as u32) / (span as u32)) as isize;
            left -= span * per_coeff;
            let rem = (left - (e[j] - e[start]) as isize).max(0);
            let width = (e[coded] - e[j]) as isize;
            let mut band_bits = bits[j] + per_coeff * width + rem;
            if band_bits >= thresh[j].max(floor + 8) {
                if rd.bit(1) {
                    break;
                }
                psum += 8;
                band_bits -= 8;
            }
            psum -= bits[j] + intensity_reserve;
            if intensity_reserve > 0 {
                intensity_reserve = LOG2_FRACTION[j - start];
            }
            psum += intensity_reserve;
            if band_bits >= floor {
                psum += floor;
                bits[j] = floor;
            } else {
                bits[j] = 0;
            }
            coded -= 1;
        }
        let intensity = if intensity_reserve > 0 {
            start + rd.uniform((coded + 1 - start) as u32) as usize
        } else {
            0
        };
        if intensity <= start {
            total += dual_reserve;
            dual_reserve = 0;
        }
        let dual_stereo = if dual_reserve > 0 { rd.bit(1) } else { false };
        let mut left = total - psum;
        let span = (e[coded] - e[start]) as isize;
        let per_coeff = ((left as i32 as u32) / (span as u32)) as isize;
        left -= span * per_coeff;
        for j in start..coded {
            bits[j] += per_coeff * (e[j + 1] - e[j]) as isize;
        }
        for j in start..coded {
            let tmp = left.min((e[j + 1] - e[j]) as isize);
            bits[j] += tmp;
            left -= tmp;
        }

        let mut fine_quant = [0usize; 21];
        let mut fine_priority = [0usize; 21];
        let mut balance = 0isize;
        let mut j = start;
        while j < coded {
            let n0 = (e[j + 1] - e[j]) as usize;
            let n = n0 << lm;
            let bit = bits[j] + balance;
            let mut excess;
            if n > 1 {
                excess = (bit - cap[j]).max(0);
                bits[j] = bit - excess;
                let den = (c * n
                    + usize::from(c == 2 && n > 2 && !dual_stereo && j < intensity))
                    as isize;
                let nc_log_n = den * (tables::CELT_LOG_N[j] as isize + log_m);
                let mut offset = (nc_log_n >> 1) - den * 21;
                if n == 2 {
                    offset += (den << 3) >> 2;
                }
                if bits[j] + offset < (den * 2) << 3 {
                    offset += nc_log_n >> 2;
                } else if bits[j] + offset < (den * 3) << 3 {
                    offset += nc_log_n >> 3;
                }
                let eb0 = (bits[j] + offset + (den << 2)).max(0);
                let mut eb = (((eb0 as i32 as u32) / (den as u32)) as isize) >> 3;
                if (c as isize) * eb > (bits[j] >> 3) {
                    eb = (bits[j] >> stereo) >> 3;
                }
                eb = eb.clamp(0, 8);
                fine_quant[j] = eb as usize;
                fine_priority[j] = usize::from(eb * (den << 3) >= bits[j] + offset);
                bits[j] -= ((c as isize) * eb) << 3;
            } else {
                excess = (bit - ((c as isize) << 3)).max(0);
                bits[j] = bit - excess;
                fine_quant[j] = 0;
                fine_priority[j] = 1;
            }
            if excess > 0 {
                let extra_fine = (excess >> (stereo + 3)).min(8 - fine_quant[j] as isize);
                fine_quant[j] += extra_fine as usize;
                let extra_bits = (extra_fine * c as isize) << 3;
                fine_priority[j] = usize::from(extra_bits >= excess - balance);
                excess -= extra_bits;
            }
            balance = excess;
            j += 1;
        }
        while j < end {
            fine_quant[j] = ((bits[j] >> stereo) >> 3).max(0) as usize;
            bits[j] = 0;
            fine_priority[j] = usize::from(fine_quant[j] < 1);
            j += 1;
        }
        Self {
            coded_bands: coded,
            intensity,
            dual_stereo,
            balance,
            pulses: bits,
            fine_quant,
            fine_priority,
        }
    }
}

pub fn renormalise(x: &mut [f32], gain: f32) {
    let mut sum = 0.0f32;
    for &v in x.iter() {
        sum += v * v;
    }
    let e = 1e-15f32 + sum;
    let g = (1.0 / (e as f64).sqrt() as f32) * gain;
    for slot in x.iter_mut() {
        *slot *= g;
    }
}

const SPREAD_FACTOR: [usize; 3] = [15, 10, 5];
const HADAMARD_ORDER: [usize; 30] = [
    1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5,
];
const EXP2_TABLE8: [isize; 8] = [16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048];
const BIT_INTERLEAVE: [usize; 16] = [0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3];
const BIT_DEINTERLEAVE: [u32; 16] = [
    0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF,
];

struct Split {
    inv: bool,
    imid: isize,
    iside: isize,
    delta: isize,
    itheta: isize,
    qalloc: isize,
}

pub struct CeltBandDecoder<'a, 'b> {
    pub rd: &'a mut OpusRangeDecoder<'b>,
    pub seed: u32,
    lm: usize,
    spread: usize,
    disable_inversion: bool,
    intensity: usize,
    band: usize,
    tf_change: isize,
    remaining_bits: isize,
    _avoid_split_noise: bool,
    scratch: Vec<f32>,
}

impl<'a, 'b> CeltBandDecoder<'a, 'b> {
    pub fn new(
        rd: &'a mut OpusRangeDecoder<'b>,
        seed: u32,
        lm: usize,
        spread: usize,
        disable_inversion: bool,
    ) -> Self {
        Self {
            rd,
            seed,
            lm,
            spread,
            disable_inversion,
            intensity: 0,
            band: 0,
            tf_change: 0,
            remaining_bits: 0,
            _avoid_split_noise: false,
            scratch: vec![0.0; 960],
        }
    }

    fn decode_pulses(&mut self, y: &mut [i32], n: usize, k: usize) -> f32 {
        let mut row = vec![0u32; k + 2];
        row[0] = 0;
        for (j, slot) in row.iter_mut().enumerate().skip(1) {
            *slot = (2 * j - 1) as u32;
        }
        let mut dim = 2usize;
        while dim < n {
            let mut prev_old = row[0];
            let mut prev_new = 0u32;
            row[0] = 0;
            for slot in &mut row[1..=k + 1] {
                let old = *slot;
                let new = old.wrapping_add(prev_new).wrapping_add(prev_old);
                prev_old = old;
                prev_new = new;
                *slot = new;
            }
            dim += 1;
        }
        let total = row[k].wrapping_add(row[k + 1]);
        let mut i = self.rd.uniform(total.max(2));
        let mut remaining = k;
        let mut energy = 0.0f32;
        let mut dimension = n;
        let mut out_idx = 0usize;
        while dimension > 2 {
            let p = row[remaining + 1];
            let negative = i >= p;
            if negative {
                i = i.wrapping_sub(p);
            }
            let k0 = remaining;
            while remaining > 0 && row[remaining] > i {
                remaining -= 1;
            }
            i = i.wrapping_sub(row[remaining]);
            let value = (k0 - remaining) as i32;
            y[out_idx] = if negative { -value } else { value };
            energy += (value * value) as f32;
            out_idx += 1;
            let mut prev_lower = 0u32;
            let mut prev_upper = row[0];
            for slot in &mut row[1..=k + 1] {
                let upper = *slot;
                let lower = upper.wrapping_sub(prev_upper).wrapping_sub(prev_lower);
                prev_upper = upper;
                prev_lower = lower;
                *slot = lower;
            }
            dimension -= 1;
        }
        let p = (2 * remaining + 1) as u32;
        let negative = i >= p;
        if negative {
            i = i.wrapping_sub(p);
        }
        let k0 = remaining;
        remaining = (i.wrapping_add(1) >> 1) as usize;
        if remaining > 0 {
            i = i.wrapping_sub((2 * remaining - 1) as u32);
        }
        let value = (k0 - remaining) as i32;
        y[out_idx] = if negative { -value } else { value };
        energy += (value * value) as f32;
        let value2 = remaining as i32;
        y[out_idx + 1] = if i != 0 { -value2 } else { value2 };
        energy += (value2 * value2) as f32;
        energy
    }

    fn rotate1(x: &mut [f32], stride: usize, c: f32, s: f32) {
        let len = x.len();
        let ms = -s;
        for p in 0..(len - stride) {
            let x1 = x[p];
            let x2 = x[p + stride];
            x[p + stride] = c * x2 + s * x1;
            x[p] = c * x1 + ms * x2;
        }
        if len > 2 * stride {
            for p in (0..=(len - 2 * stride - 1)).rev() {
                let x1 = x[p];
                let x2 = x[p + stride];
                x[p + stride] = c * x2 + s * x1;
                x[p] = c * x1 + ms * x2;
            }
        }
    }

    fn unspread(&self, x: &mut [f32], length: usize, stride: usize, k: usize) {
        if 2 * k >= length || self.spread == 0 {
            return;
        }
        let factor = SPREAD_FACTOR[self.spread - 1];
        let gain = length as f32 / (length + factor * k) as f32;
        let theta = 0.5 * (gain * gain);
        let half_pi = 0.5 * 3.141_592_7_f32;
        let c = ((half_pi * theta) as f64).cos() as f32;
        let s = ((half_pi * (1.0 - theta)) as f64).cos() as f32;
        let mut stride2 = 0usize;
        if length >= 8 * stride {
            stride2 = 1;
            while (stride2 * stride2 + stride2) * stride + (stride >> 2) < length {
                stride2 += 1;
            }
        }
        let len = length / stride;
        for i in 0..stride {
            let seg = &mut x[i * len..(i + 1) * len];
            if stride2 != 0 {
                Self::rotate1(seg, stride2, s, c);
            }
            Self::rotate1(seg, 1, c, s);
        }
    }

    fn unquantise(&mut self, x: &mut [f32], n: usize, k: usize, b: usize, gain: f32) -> u32 {
        let mut iy = vec![0i32; n];
        let ryy = self.decode_pulses(&mut iy, n, k);
        let g = (1.0 / (ryy as f64).sqrt() as f32) * gain;
        for i in 0..n {
            x[i] = g * iy[i] as f32;
        }
        self.unspread(x, n, b, k);
        if b <= 1 {
            return 1;
        }
        let n0 = n / b;
        let mut mask = 0u32;
        for i in 0..b {
            let mut any = 0i32;
            for j in 0..n0 {
                any |= iy[i * n0 + j];
            }
            if any != 0 {
                mask |= 1u32 << i;
            }
        }
        mask
    }

    fn deinterleave(x: &mut [f32], n0: usize, stride: usize, hadamard: bool) {
        let n = n0 * stride;
        let mut tmp = vec![0.0f32; n];
        if hadamard {
            let o = stride - 2;
            for i in 0..stride {
                for j in 0..n0 {
                    tmp[HADAMARD_ORDER[o + i] * n0 + j] = x[j * stride + i];
                }
            }
        } else {
            for i in 0..stride {
                for j in 0..n0 {
                    tmp[i * n0 + j] = x[j * stride + i];
                }
            }
        }
        x[..n].copy_from_slice(&tmp);
    }

    fn interleave(x: &mut [f32], n0: usize, stride: usize, hadamard: bool) {
        let n = n0 * stride;
        let mut tmp = vec![0.0f32; n];
        if hadamard {
            let o = stride - 2;
            for i in 0..stride {
                for j in 0..n0 {
                    tmp[j * stride + i] = x[HADAMARD_ORDER[o + i] * n0 + j];
                }
            }
        } else {
            for i in 0..stride {
                for j in 0..n0 {
                    tmp[j * stride + i] = x[i * n0 + j];
                }
            }
        }
        x[..n].copy_from_slice(&tmp);
    }

    pub fn haar(x: &mut [f32], n0: usize, stride: usize) {
        let half = n0 >> 1;
        let k = 0.70710678f32;
        for i in 0..stride {
            for j in 0..half {
                let a = stride * 2 * j + i;
                let b = stride * (2 * j + 1) + i;
                let t1 = k * x[a];
                let t2 = k * x[b];
                x[a] = t1 + t2;
                x[b] = t1 - t2;
            }
        }
    }

    fn quantisation_steps(n: usize, b: isize, offset: isize, pulse_cap: isize, stereo: bool) -> isize {
        let mut n2 = (2 * n - 1) as isize;
        if stereo && n == 2 {
            n2 -= 1;
        }
        let mut qb = (b + n2 * offset) / n2;
        qb = qb.min(b - pulse_cap - (4 << 3)).min(8 << 3);
        if qb < 4 {
            return 1;
        }
        let qn = EXP2_TABLE8[(qb & 7) as usize] >> (14 - (qb >> 3));
        ((qn + 1) >> 1) << 1
    }

    #[allow(clippy::too_many_arguments)]
    fn theta(
        &mut self,
        n: usize,
        b: &mut isize,
        blocks: usize,
        blocks0: usize,
        lm: isize,
        stereo: bool,
        fill: &mut usize,
    ) -> Split {
        let mut s = Split { inv: false, imid: 0, iside: 0, delta: 0, itheta: 0, qalloc: 0 };
        let pulse_cap = tables::CELT_LOG_N[self.band] as isize + lm * (1 << 3);
        let offset = (pulse_cap >> 1) - if stereo && n == 2 { 16 } else { 4 };
        let mut qn = Self::quantisation_steps(n, *b, offset, pulse_cap, stereo);
        if stereo && self.band >= self.intensity {
            qn = 1;
        }
        let tell = self.rd.tell_fraction();
        let mut itheta = 0isize;
        if qn != 1 {
            if stereo && n > 2 {
                let p0 = 3isize;
                let x0 = qn / 2;
                let ft = (p0 * (x0 + 1) + x0) as u32;
                let fs = self.rd.decode(ft) as isize;
                let x = if fs < (x0 + 1) * p0 {
                    fs / p0
                } else {
                    x0 + 1 + (fs - (x0 + 1) * p0)
                };
                let low = if x <= x0 { p0 * x } else { (x - 1 - x0) + (x0 + 1) * p0 };
                let high = if x <= x0 { p0 * (x + 1) } else { (x - x0) + (x0 + 1) * p0 };
                self.rd.update(low as u32, high as u32, ft);
                itheta = x;
            } else if blocks0 > 1 || stereo {
                itheta = self.rd.uniform((qn + 1) as u32) as isize;
            } else {
                let half = qn >> 1;
                let ft = (half + 1) * (half + 1);
                let fm = self.rd.decode(ft as u32) as isize;
                let (fl, fs);
                if fm < ((half * (half + 1)) >> 1) {
                    itheta = (integer_sqrt((8 * fm + 1) as u32) as isize - 1) >> 1;
                    fs = itheta + 1;
                    fl = (itheta * (itheta + 1)) >> 1;
                } else {
                    itheta =
                        (2 * (qn + 1) - integer_sqrt((8 * (ft - fm - 1) + 1) as u32) as isize) >> 1;
                    fs = qn + 1 - itheta;
                    fl = ft - (((qn + 1 - itheta) * (qn + 2 - itheta)) >> 1);
                }
                self.rd.update(fl as u32, (fl + fs) as u32, ft as u32);
            }
            itheta = ((itheta * 16384) as u32 / qn as u32) as isize;
        } else if stereo {
            if *b > (2 << 3) && self.remaining_bits > (2 << 3) {
                s.inv = self.rd.bit(2);
            }
            if self.disable_inversion {
                s.inv = false;
            }
            itheta = 0;
        }
        s.qalloc = self.rd.tell_fraction() - tell;
        *b -= s.qalloc;
        if itheta == 0 {
            s.imid = 32767;
            s.iside = 0;
            *fill &= (1usize << blocks) - 1;
            s.delta = -16384;
        } else if itheta == 16384 {
            s.imid = 0;
            s.iside = 32767;
            *fill &= ((1usize << blocks) - 1) << blocks;
            s.delta = 16384;
        } else {
            s.imid = bitexact_cos(itheta);
            s.iside = bitexact_cos(16384 - itheta);
            s.delta = frac_mul16((n as isize - 1) << 7, bitexact_log2_tan(s.iside, s.imid));
        }
        s.itheta = itheta;
        s
    }

    fn band_of_one(
        &mut self,
        x: &mut [f32],
        mut y: Option<&mut [f32]>,
        lowband_out: Option<&mut [f32]>,
    ) -> u32 {
        let chs = if y.is_some() { 2 } else { 1 };
        for c in 0..chs {
            let sign = if self.remaining_bits >= (1 << 3) {
                self.remaining_bits -= 1 << 3;
                self.rd.raw_bits(1) != 0
            } else {
                false
            };
            let val = if sign { -1.0 } else { 1.0 };
            if c == 0 {
                x[0] = val;
            } else if let Some(ref mut yr) = y {
                yr[0] = val;
            }
        }
        if let Some(out) = lowband_out {
            out[0] = x[0];
        }
        1
    }

    #[allow(clippy::too_many_arguments)]
    fn partition(
        &mut self,
        x: &mut [f32],
        n_in: usize,
        b_in: isize,
        blocks_in: usize,
        lowband: Option<&[f32]>,
        lm_in: isize,
        gain: f32,
        fill_in: usize,
    ) -> u32 {
        let mut n = n_in;
        let mut b = b_in;
        let mut blocks = blocks_in;
        let mut lm = lm_in;
        let mut fill = fill_in;
        let blocks0 = blocks;
        let c = cache_start(self.band, lm);
        let cache = tables::CELT_CACHE_BITS;
        let cm;
        if lm != -1 && b > (cache[c + cache[c] as usize] as isize) + 12 && n > 2 {
            n >>= 1;
            lm -= 1;
            if blocks == 1 {
                fill = (fill & 1) | (fill << 1);
            }
            blocks = (blocks + 1) >> 1;
            let s = self.theta(n, &mut b, blocks, blocks0, lm, false, &mut fill);
            let mid = (1.0 / 32768.0) * s.imid as f32;
            let side = (1.0 / 32768.0) * s.iside as f32;
            let mut delta = s.delta;
            if blocks0 > 1 && (s.itheta & 0x3FFF) != 0 {
                if s.itheta > 8192 {
                    delta -= delta >> (4 - lm);
                } else {
                    delta = (delta + (((n as isize) << 3) >> (5 - lm))).min(0);
                }
            }
            let mut mbits = ((b - delta) / 2).clamp(0, b);
            let mut sbits = b - mbits;
            self.remaining_bits -= s.qalloc;
            let (low1, low2) = match lowband {
                Some(lb) => (Some(&lb[..n]), Some(&lb[n..n * 2])),
                None => (None, None),
            };
            let (x_lo, y_hi) = x.split_at_mut(n);
            let rebalance = self.remaining_bits;
            if mbits >= sbits {
                let c0 = self.partition(x_lo, n, mbits, blocks, low1, lm, gain * mid, fill);
                let spent = rebalance - self.remaining_bits;
                let rb = mbits - spent;
                if rb > (3 << 3) && s.itheta != 0 {
                    sbits += rb - (3 << 3);
                }
                let c1 = self.partition(y_hi, n, sbits, blocks, low2, lm, gain * side, fill >> blocks);
                cm = c0 | (c1 << (blocks0 >> 1));
            } else {
                let c1 = self.partition(y_hi, n, sbits, blocks, low2, lm, gain * side, fill >> blocks);
                let spent = rebalance - self.remaining_bits;
                let rb = sbits - spent;
                if rb > (3 << 3) && s.itheta != 16384 {
                    mbits += rb - (3 << 3);
                }
                let c0 = self.partition(x_lo, n, mbits, blocks, low1, lm, gain * mid, fill);
                cm = c1 << (blocks0 >> 1) | c0;
            }
            return cm;
        }

        let mut q = bits_to_pulses(self.band, lm, b);
        let mut current = pulses_to_bits(self.band, lm, q);
        self.remaining_bits -= current;
        while self.remaining_bits < 0 && q > 0 {
            self.remaining_bits += current;
            q -= 1;
            current = pulses_to_bits(self.band, lm, q);
            self.remaining_bits -= current;
        }
        if q != 0 {
            return self.unquantise(x, n, pulses_of(q), blocks, gain);
        }
        let mask = ((1u32).checked_shl(blocks as u32).unwrap_or(0)).wrapping_sub(1);
        fill &= mask as usize;
        if fill == 0 {
            x[..n].fill(0.0);
            return 0;
        }
        if let Some(lb) = lowband {
            for j in 0..n {
                self.seed = celt_random(self.seed);
                let tmp = if (self.seed & 0x8000) != 0 {
                    1.0 / 256.0
                } else {
                    -1.0 / 256.0
                };
                x[j] = lb[j] + tmp;
            }
            cm = fill as u32;
        } else {
            for slot in &mut x[..n] {
                self.seed = celt_random(self.seed);
                *slot = ((self.seed as i32) >> 20) as f32;
            }
            cm = mask;
        }
        renormalise(&mut x[..n], gain);
        cm
    }

    #[allow(clippy::too_many_arguments)]
    fn quant_band(
        &mut self,
        x: &mut [f32],
        n: usize,
        b: isize,
        blocks_in: usize,
        lowband_in: Option<&[f32]>,
        lm: isize,
        lowband_out: Option<&mut [f32]>,
        gain: f32,
        use_scratch: bool,
        fill_in: usize,
    ) -> u32 {
        let n0 = n;
        let mut n_b = n;
        let mut blocks = blocks_in;
        let long_blocks = blocks == 1;
        let mut fill = fill_in;
        let mut tf = self.tf_change;
        n_b /= blocks;
        if n == 1 {
            return self.band_of_one(x, None, lowband_out);
        }
        let _ = use_scratch;
        let recombine = tf.max(0) as usize;
        let mut copied_to_scratch = false;
        if let Some(source) = lowband_in
            && (recombine != 0 || ((n_b & 1) == 0 && tf < 0) || blocks > 1) {
                self.scratch[..n].copy_from_slice(&source[..n]);
                copied_to_scratch = true;
            }
        for k in 0..recombine {
            if copied_to_scratch {
                Self::haar(&mut self.scratch[..n], n >> k, 1 << k);
            }
            fill = BIT_INTERLEAVE[fill & 0xF] | (BIT_INTERLEAVE[fill >> 4] << 2);
        }
        blocks >>= recombine;
        n_b <<= recombine;
        let mut time_divide = 0usize;
        while (n_b & 1) == 0 && tf < 0 {
            if copied_to_scratch {
                Self::haar(&mut self.scratch[..n], n_b, blocks);
            }
            fill |= fill << blocks;
            blocks <<= 1;
            n_b >>= 1;
            time_divide += 1;
            tf += 1;
        }
        let blocks0 = blocks;
        let n_b0 = n_b;
        if blocks0 > 1 && copied_to_scratch {
            Self::deinterleave(
                &mut self.scratch[..n],
                n_b >> recombine,
                blocks0 << recombine,
                long_blocks,
            );
        }
        let cm = if let Some(source) = lowband_in {
            let lb_vec;
            let lb_slice: &[f32] = if copied_to_scratch {
                lb_vec = self.scratch[..n].to_vec();
                &lb_vec
            } else {
                &source[..n]
            };
            self.partition(x, n, b, blocks, Some(lb_slice), lm, gain, fill)
        } else {
            self.partition(x, n, b, blocks, None, lm, gain, fill)
        };
        let mut cm = cm;
        if blocks0 > 1 {
            Self::interleave(x, n_b >> recombine, blocks0 << recombine, long_blocks);
        }
        n_b = n_b0;
        blocks = blocks0;
        for _ in 0..time_divide {
            blocks >>= 1;
            n_b <<= 1;
            cm |= cm >> blocks;
            Self::haar(x, n_b, blocks);
        }
        for k in 0..recombine {
            cm = BIT_DEINTERLEAVE[(cm & 0xF) as usize];
            Self::haar(x, n0 >> k, 1 << k);
        }
        blocks <<= recombine;
        if let Some(out) = lowband_out {
            let scale = (n0 as f64).sqrt() as f32;
            for j in 0..n0 {
                out[j] = scale * x[j];
            }
        }
        cm & ((1u32).checked_shl(blocks as u32).unwrap_or(0)).wrapping_sub(1)
    }

    fn merge(x: &mut [f32], y: &mut [f32], mid: f32, n: usize) {
        let mut xp = 0.0f32;
        let mut side = 0.0f32;
        for j in 0..n {
            xp += y[j] * x[j];
            side += y[j] * y[j];
        }
        xp *= mid;
        let el = mid * mid + side - 2.0 * xp;
        let er = mid * mid + side + 2.0 * xp;
        if er < 6e-4 || el < 6e-4 {
            y[..n].copy_from_slice(&x[..n]);
            return;
        }
        let lgain = 1.0 / (el as f64).sqrt() as f32;
        let rgain = 1.0 / (er as f64).sqrt() as f32;
        for j in 0..n {
            let l = mid * x[j];
            let r = y[j];
            x[j] = lgain * (l - r);
            y[j] = rgain * (l + r);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn quant_band_stereo(
        &mut self,
        x: &mut [f32],
        y: &mut [f32],
        n: usize,
        b_in: isize,
        blocks: usize,
        lowband: Option<&[f32]>,
        lm: isize,
        lowband_out: Option<&mut [f32]>,
        use_scratch: bool,
        fill_in: usize,
    ) -> u32 {
        if n == 1 {
            return self.band_of_one(x, Some(y), lowband_out);
        }
        let mut b = b_in;
        let mut fill = fill_in;
        let original_fill = fill;
        let s = self.theta(n, &mut b, blocks, blocks, lm, true, &mut fill);
        let mid = (1.0 / 32768.0) * s.imid as f32;
        let side = (1.0 / 32768.0) * s.iside as f32;
        let cm;
        if n == 2 {
            let mut mbits = b;
            let sbits = if s.itheta != 0 && s.itheta != 16384 {
                1 << 3
            } else {
                0
            };
            mbits -= sbits;
            let c = s.itheta > 8192;
            self.remaining_bits -= s.qalloc + sbits;
            let sign = if sbits != 0 {
                if self.rd.raw_bits(1) != 0 { -1.0f32 } else { 1.0f32 }
            } else {
                1.0f32
            };
            if c {
                cm = self.quant_band(
                    y,
                    n,
                    mbits,
                    blocks,
                    lowband,
                    lm,
                    None,
                    1.0,
                    use_scratch,
                    original_fill,
                );
                if let Some(out) = lowband_out {
                    let scale = (n as f64).sqrt() as f32;
                    for j in 0..n {
                        out[j] = scale * y[j];
                    }
                }
                x[0] = -sign * y[1];
                x[1] = sign * y[0];
            } else {
                cm = self.quant_band(
                    x,
                    n,
                    mbits,
                    blocks,
                    lowband,
                    lm,
                    lowband_out,
                    1.0,
                    use_scratch,
                    original_fill,
                );
                y[0] = -sign * x[1];
                y[1] = sign * x[0];
            }
            x[0] *= mid;
            x[1] *= mid;
            y[0] *= side;
            y[1] *= side;
            let tmp0 = x[0];
            x[0] = tmp0 - y[0];
            y[0] += tmp0;
            let tmp1 = x[1];
            x[1] = tmp1 - y[1];
            y[1] += tmp1;
        } else {
            let mut mbits = ((b - s.delta) / 2).clamp(0, b);
            let mut sbits = b - mbits;
            self.remaining_bits -= s.qalloc;
            let rebalance = self.remaining_bits;
            if mbits >= sbits {
                let c0 = self.quant_band(
                    x,
                    n,
                    mbits,
                    blocks,
                    lowband,
                    lm,
                    lowband_out,
                    1.0,
                    use_scratch,
                    fill,
                );
                let rb = mbits - (rebalance - self.remaining_bits);
                if rb > (3 << 3) && s.itheta != 0 {
                    sbits += rb - (3 << 3);
                }
                let c1 = self.quant_band(
                    y,
                    n,
                    sbits,
                    blocks,
                    None,
                    lm,
                    None,
                    side,
                    false,
                    fill >> blocks,
                );
                cm = c0 | c1;
            } else {
                let c1 = self.quant_band(
                    y,
                    n,
                    sbits,
                    blocks,
                    None,
                    lm,
                    None,
                    side,
                    false,
                    fill >> blocks,
                );
                let rb = sbits - (rebalance - self.remaining_bits);
                if rb > (3 << 3) && s.itheta != 16384 {
                    mbits += rb - (3 << 3);
                }
                let c0 = self.quant_band(
                    x,
                    n,
                    mbits,
                    blocks,
                    lowband,
                    lm,
                    lowband_out,
                    1.0,
                    use_scratch,
                    fill,
                );
                cm = c1 | c0;
            }
        }
        if n != 2 {
            Self::merge(x, y, mid, n);
        }
        if s.inv {
            for slot in &mut y[..n] {
                *slot = -*slot;
            }
        }
        cm
    }

    #[allow(clippy::too_many_arguments)]
    pub fn decode_all(
        &mut self,
        x: &mut [f32],
        c: usize,
        frame_size: usize,
        start: usize,
        end: usize,
        collapse: &mut [u8],
        alloc: &CeltAllocation,
        short_blocks: bool,
        tf: &[isize],
        total_bits: isize,
        dual_stereo_in: bool,
    ) {
        let e = tables::CELT_BANDS;
        let m = 1usize << self.lm;
        let blocks = if short_blocks { m } else { 1 };
        let norm_offset = m * e[start] as usize;
        let norm_size = m * e[20] as usize - norm_offset;
        let mut norm = vec![0.0f32; (c * norm_size).max(1)];
        let mut balance = alloc.balance;
        let mut dual_stereo = dual_stereo_in;
        self.intensity = alloc.intensity;
        let mut lowband_offset = 0usize;
        let mut update_lowband = true;
        self._avoid_split_noise = blocks > 1;
        let mut tmp_lowband1 = vec![0.0f32; 960];
        let mut tmp_lowband2 = vec![0.0f32; 960];
        let mut tmp_out = vec![0.0f32; 960];

        for i in start..end {
            self.band = i;
            let last = i == end - 1;
            let b_off = m * e[i] as usize;
            let n = m * e[i + 1] as usize - b_off;
            let tell = self.rd.tell_fraction();
            if i != start {
                balance -= tell;
            }
            self.remaining_bits = total_bits - tell - 1;
            let mut b = 0isize;
            if i < alloc.coded_bands {
                let current_balance = balance / 3.min(alloc.coded_bands - i) as isize;
                b = (alloc.pulses[i] + current_balance)
                    .min(self.remaining_bits + 1)
                    .clamp(0, 16383);
            }
            if (b_off as isize - n as isize >= norm_offset as isize || i == start + 1)
                && (update_lowband || lowband_offset == 0)
            {
                lowband_offset = i;
            }
            if i == start + 1 {
                let n1 = m * (e[start + 1] - e[start]) as usize;
                let n2 = m * (e[start + 2] - e[start + 1]) as usize;
                if n2 > n1 {
                    for j in 0..(n2 - n1) {
                        norm[n1 + j] = norm[2 * n1 - n2 + j];
                    }
                    if dual_stereo {
                        for j in 0..(n2 - n1) {
                            norm[norm_size + n1 + j] = norm[norm_size + 2 * n1 - n2 + j];
                        }
                    }
                }
            }
            self.tf_change = tf[i];
            let mut effective_lowband = -1isize;
            let mut xcm: u32;
            let mut ycm: u32;
            if lowband_offset != 0 && (self.spread != 3 || blocks > 1 || self.tf_change < 0) {
                effective_lowband =
                    (m as isize * e[lowband_offset] as isize - norm_offset as isize - n as isize)
                        .max(0);
                let mut fold_start = lowband_offset;
                loop {
                    fold_start -= 1;
                    if m as isize * e[fold_start] as isize <= effective_lowband + norm_offset as isize
                    {
                        break;
                    }
                }
                let mut fold_end = lowband_offset - 1;
                loop {
                    fold_end += 1;
                    if fold_end >= i
                        || m as isize * e[fold_end] as isize
                            >= effective_lowband + norm_offset as isize + n as isize
                    {
                        break;
                    }
                }
                xcm = 0;
                ycm = 0;
                for f in fold_start..fold_end {
                    xcm |= collapse[f * c] as u32;
                    ycm |= collapse[f * c + c - 1] as u32;
                }
            } else {
                xcm = (1u32.checked_shl(blocks as u32).unwrap_or(0)).wrapping_sub(1);
                ycm = xcm;
            }
            if dual_stereo && i == self.intensity {
                dual_stereo = false;
                let len_copy = m * e[i] as usize - norm_offset;
                for j in 0..len_copy {
                    norm[j] = 0.5 * (norm[j] + norm[norm_size + j]);
                }
            }

            let lb1_opt = if effective_lowband != -1 {
                let eff = effective_lowband as usize;
                tmp_lowband1[..n].copy_from_slice(&norm[eff..eff + n]);
                Some(&tmp_lowband1[..n])
            } else {
                None
            };
            let lm_i = self.lm as isize;
            if dual_stereo && c == 2 {
                let (x_ch, y_ch) = x.split_at_mut(frame_size);
                if last {
                    xcm = self.quant_band(
                        &mut x_ch[b_off..b_off + n],
                        n,
                        b / 2,
                        blocks,
                        lb1_opt,
                        lm_i,
                        None,
                        1.0,
                        false,
                        xcm as usize,
                    );
                } else {
                    xcm = self.quant_band(
                        &mut x_ch[b_off..b_off + n],
                        n,
                        b / 2,
                        blocks,
                        lb1_opt,
                        lm_i,
                        Some(&mut tmp_out[..n]),
                        1.0,
                        true,
                        xcm as usize,
                    );
                    let out_off = b_off - norm_offset;
                    norm[out_off..out_off + n].copy_from_slice(&tmp_out[..n]);
                }
                let lb2_opt = if effective_lowband != -1 {
                    let eff = norm_size + effective_lowband as usize;
                    tmp_lowband2[..n].copy_from_slice(&norm[eff..eff + n]);
                    Some(&tmp_lowband2[..n])
                } else {
                    None
                };
                if last {
                    ycm = self.quant_band(
                        &mut y_ch[b_off..b_off + n],
                        n,
                        b / 2,
                        blocks,
                        lb2_opt,
                        lm_i,
                        None,
                        1.0,
                        false,
                        ycm as usize,
                    );
                } else {
                    ycm = self.quant_band(
                        &mut y_ch[b_off..b_off + n],
                        n,
                        b / 2,
                        blocks,
                        lb2_opt,
                        lm_i,
                        Some(&mut tmp_out[..n]),
                        1.0,
                        true,
                        ycm as usize,
                    );
                    let out_off = norm_size + b_off - norm_offset;
                    norm[out_off..out_off + n].copy_from_slice(&tmp_out[..n]);
                }
            } else if c == 2 {
                let (x_ch, y_ch) = x.split_at_mut(frame_size);
                if last {
                    xcm = self.quant_band_stereo(
                        &mut x_ch[b_off..b_off + n],
                        &mut y_ch[b_off..b_off + n],
                        n,
                        b,
                        blocks,
                        lb1_opt,
                        lm_i,
                        None,
                        false,
                        (xcm | ycm) as usize,
                    );
                } else {
                    xcm = self.quant_band_stereo(
                        &mut x_ch[b_off..b_off + n],
                        &mut y_ch[b_off..b_off + n],
                        n,
                        b,
                        blocks,
                        lb1_opt,
                        lm_i,
                        Some(&mut tmp_out[..n]),
                        true,
                        (xcm | ycm) as usize,
                    );
                    let out_off = b_off - norm_offset;
                    norm[out_off..out_off + n].copy_from_slice(&tmp_out[..n]);
                }
                ycm = xcm;
            } else {
                if last {
                    xcm = self.quant_band(
                        &mut x[b_off..b_off + n],
                        n,
                        b,
                        blocks,
                        lb1_opt,
                        lm_i,
                        None,
                        1.0,
                        false,
                        (xcm | ycm) as usize,
                    );
                } else {
                    xcm = self.quant_band(
                        &mut x[b_off..b_off + n],
                        n,
                        b,
                        blocks,
                        lb1_opt,
                        lm_i,
                        Some(&mut tmp_out[..n]),
                        1.0,
                        true,
                        (xcm | ycm) as usize,
                    );
                    let out_off = b_off - norm_offset;
                    norm[out_off..out_off + n].copy_from_slice(&tmp_out[..n]);
                }
                ycm = xcm;
            }
            collapse[i * c] = xcm as u8;
            collapse[i * c + c - 1] = ycm as u8;
            balance += alloc.pulses[i] + tell;
            update_lowband = b > ((n as isize) << 3);
            self._avoid_split_noise = false;
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub fn apply_anti_collapse(
    x: &mut [f32],
    collapse: &[u8],
    lm: usize,
    c: usize,
    size: usize,
    start: usize,
    end: usize,
    log_e: &[f32],
    prev1: &[f32],
    prev2: &[f32],
    pulses: &[isize],
    mut seed: u32,
) {
    let e = tables::CELT_BANDS;
    for i in start..end {
        let n0 = (e[i + 1] - e[i]) as usize;
        let depth = (((1 + pulses[i]) as u32 / n0 as u32) as usize) >> lm;
        let thresh = 0.5 * celt_exp2(-0.125 * depth as f32);
        let sqrt1 = 1.0 / ((n0 << lm) as f64).sqrt() as f32;
        for ch in 0..c {
            let mut p1 = prev1[ch * 21 + i];
            let mut p2 = prev2[ch * 21 + i];
            if c == 1 {
                p1 = p1.max(prev1[21 + i]);
                p2 = p2.max(prev2[21 + i]);
            }
            let ediff = (log_e[ch * 21 + i] - p1.min(p2)).max(0.0);
            let mut r = 2.0 * celt_exp2(-ediff);
            if lm == 3 {
                r *= 1.414_213_5;
            }
            r = thresh.min(r) * sqrt1;
            let band_off = ch * size + ((e[i] as usize) << lm);
            let band = &mut x[band_off..band_off + (n0 << lm)];
            let mut do_renorm = false;
            for k in 0..(1usize << lm) {
                if (collapse[i * c + ch] & (1u8 << k)) == 0 {
                    for j in 0..n0 {
                        seed = celt_random(seed);
                        band[(j << lm) + k] = if (seed & 0x8000) != 0 { r } else { -r };
                    }
                    do_renorm = true;
                }
            }
            if do_renorm {
                renormalise(band, 1.0);
            }
        }
    }
}
