//! WavPack decorrelation (inverse prediction) passes, joint-stereo reconstruction, and CRC.

use super::entropy::{exp2s, restore_weight};

pub const MAX_PASSES: usize = 16;
pub const MAX_TERM: usize = 8;

/// State of a single adaptive decorrelation filter pass.
#[derive(Clone, Copy, Default)]
pub struct DecorrPass {
    pub term: i32,
    pub delta: i32,
    pub weight_a: i32,
    pub weight_b: i32,
    pub samples_a: [i32; MAX_TERM],
    pub samples_b: [i32; MAX_TERM],
}

/// Applies fixed-point weight (`10`-bit fractional with round-to-nearest) using 64-bit math.
#[inline(always)]
fn apply_weight(weight: i32, sample: i32) -> i32 {
    (((weight as i64) * (sample as i64) + 512) >> 10) as i32
}

/// Adapts an unclamped decorrelation weight from the sign agreement of `source` and `residual`.
#[inline(always)]
fn update_weight(weight: &mut i32, delta: i32, source: i32, residual: i32) {
    if source != 0 && residual != 0 {
        if (source ^ residual) < 0 {
            *weight = weight.wrapping_sub(delta);
        } else {
            *weight = weight.wrapping_add(delta);
        }
    }
}

/// Adapts a cross-channel decorrelation weight, clamping in the updated direction to `±1024`.
#[inline(always)]
fn update_weight_clip(weight: &mut i32, delta: i32, source: i32, residual: i32) {
    if source != 0 && residual != 0 {
        if (source ^ residual) < 0 {
            *weight = weight.wrapping_sub(delta);
            if *weight < -1024 {
                *weight = -1024;
            }
        } else {
            *weight = weight.wrapping_add(delta);
            if *weight > 1024 {
                *weight = 1024;
            }
        }
    }
}

/// Parses `ID_DECORR_TERMS` into `passes[..count]` in reverse decode order.
pub fn parse_terms(data: &[u8], mono_data: bool, passes: &mut [DecorrPass; MAX_PASSES]) -> Option<usize> {
    let count = data.len();
    if count > MAX_PASSES {
        return None;
    }
    for (idx, &byte) in data.iter().enumerate() {
        let term = (byte & 0x1f) as i32 - 5;
        let delta = ((byte >> 5) & 0x07) as i32;
        let valid = matches!(term, 1..=8 | 17 | 18) || (!mono_data && matches!(term, -3..=-1));
        if !valid {
            return None;
        }
        let dst = &mut passes[count - 1 - idx];
        *dst = DecorrPass { term, delta, ..Default::default() };
    }
    Some(count)
}

/// Parses `ID_DECORR_WEIGHTS` for `num_passes` passes (stored from last pass down to first).
pub fn parse_weights(
    data: &[u8],
    mono_data: bool,
    passes: &mut [DecorrPass; MAX_PASSES],
    num_passes: usize,
) -> bool {
    let stride = if mono_data { 1 } else { 2 };
    let term_count = data.len() / stride;
    if term_count > num_passes {
        return false;
    }
    for p in &mut passes[..num_passes] {
        p.weight_a = 0;
        p.weight_b = 0;
    }
    for i in 0..term_count {
        let dst = &mut passes[num_passes - 1 - i];
        dst.weight_a = restore_weight(data[i * stride] as i8);
        if !mono_data {
            dst.weight_b = restore_weight(data[i * stride + 1] as i8);
        }
    }
    true
}

/// Parses `ID_DECORR_SAMPLES` (initial sample history stored in signed log2 format).
pub fn parse_samples(
    data: &[u8],
    version: u16,
    hybrid: bool,
    mono_data: bool,
    passes: &mut [DecorrPass; MAX_PASSES],
    num_passes: usize,
) -> bool {
    for p in &mut passes[..num_passes] {
        p.samples_a = [0; MAX_TERM];
        p.samples_b = [0; MAX_TERM];
    }

    let mut pos = 0usize;
    if version == 0x0402 && hybrid {
        let skip = if mono_data { 2 } else { 4 };
        if pos + skip > data.len() {
            return false;
        }
        pos += skip;
    }

    for i in (0..num_passes).rev() {
        if pos >= data.len() {
            break;
        }
        let pass = &mut passes[i];
        if pass.term > MAX_TERM as i32 {
            let need = if mono_data { 4 } else { 8 };
            if pos + need > data.len() {
                return false;
            }
            pass.samples_a[0] = exp2s(i16::from_le_bytes([data[pos], data[pos + 1]]) as i32);
            pass.samples_a[1] = exp2s(i16::from_le_bytes([data[pos + 2], data[pos + 3]]) as i32);
            pos += 4;
            if !mono_data {
                pass.samples_b[0] = exp2s(i16::from_le_bytes([data[pos], data[pos + 1]]) as i32);
                pass.samples_b[1] = exp2s(i16::from_le_bytes([data[pos + 2], data[pos + 3]]) as i32);
                pos += 4;
            }
        } else if pass.term < 0 {
            if pos + 4 > data.len() {
                return false;
            }
            pass.samples_a[0] = exp2s(i16::from_le_bytes([data[pos], data[pos + 1]]) as i32);
            pass.samples_b[0] = exp2s(i16::from_le_bytes([data[pos + 2], data[pos + 3]]) as i32);
            pos += 4;
        } else {
            let count = pass.term as usize;
            let step = if mono_data { 2 } else { 4 };
            if pos + count * step > data.len() {
                return false;
            }
            for m in 0..count {
                pass.samples_a[m] = exp2s(i16::from_le_bytes([data[pos], data[pos + 1]]) as i32);
                pos += 2;
                if !mono_data {
                    pass.samples_b[m] = exp2s(i16::from_le_bytes([data[pos], data[pos + 1]]) as i32);
                    pos += 2;
                }
            }
        }
    }

    pos == data.len()
}

/// Applies all decorrelation passes in place to a mono sample buffer.
pub fn run_mono_passes(passes: &mut [DecorrPass], samples: &mut [i32]) {
    for pass in passes {
        let delta = pass.delta;
        let mut w = pass.weight_a;
        match pass.term {
            17 => {
                let mut s0 = pass.samples_a[0];
                let mut s1 = pass.samples_a[1];
                for x in samples.iter_mut() {
                    let pred = s0.wrapping_mul(2).wrapping_sub(s1);
                    let res = *x;
                    let out = apply_weight(w, pred).wrapping_add(res);
                    update_weight(&mut w, delta, pred, res);
                    s1 = s0;
                    s0 = out;
                    *x = out;
                }
                pass.samples_a[0] = s0;
                pass.samples_a[1] = s1;
            }
            18 => {
                let mut s0 = pass.samples_a[0];
                let mut s1 = pass.samples_a[1];
                for x in samples.iter_mut() {
                    let pred = s0.wrapping_add(s0.wrapping_sub(s1) >> 1);
                    let res = *x;
                    let out = apply_weight(w, pred).wrapping_add(res);
                    update_weight(&mut w, delta, pred, res);
                    s1 = s0;
                    s0 = out;
                    *x = out;
                }
                pass.samples_a[0] = s0;
                pass.samples_a[1] = s1;
            }
            term @ 1..=8 => {
                let mut m = 0usize;
                let mut k = (term as usize) & (MAX_TERM - 1);
                let ring = &mut pass.samples_a;
                for x in samples.iter_mut() {
                    let pred = ring[m];
                    let res = *x;
                    let out = apply_weight(w, pred).wrapping_add(res);
                    update_weight(&mut w, delta, pred, res);
                    ring[k] = out;
                    *x = out;
                    m = (m + 1) & (MAX_TERM - 1);
                    k = (k + 1) & (MAX_TERM - 1);
                }
            }
            _ => {}
        }
        pass.weight_a = w;
    }
}

/// Applies all decorrelation passes in place to an interleaved stereo buffer (`[L0, R0, L1, R1, ...]`).
pub fn run_stereo_passes(passes: &mut [DecorrPass], samples: &mut [i32]) {
    let pairs = samples.len() / 2;
    for pass in passes {
        let delta = pass.delta;
        let mut wa = pass.weight_a;
        let mut wb = pass.weight_b;
        match pass.term {
            17 => {
                let (mut a0, mut a1) = (pass.samples_a[0], pass.samples_a[1]);
                let (mut b0, mut b1) = (pass.samples_b[0], pass.samples_b[1]);
                for i in 0..pairs {
                    let pa = a0.wrapping_mul(2).wrapping_sub(a1);
                    let ra = samples[i * 2];
                    let oa = apply_weight(wa, pa).wrapping_add(ra);
                    update_weight(&mut wa, delta, pa, ra);
                    a1 = a0;
                    a0 = oa;
                    samples[i * 2] = oa;

                    let pb = b0.wrapping_mul(2).wrapping_sub(b1);
                    let rb = samples[i * 2 + 1];
                    let ob = apply_weight(wb, pb).wrapping_add(rb);
                    update_weight(&mut wb, delta, pb, rb);
                    b1 = b0;
                    b0 = ob;
                    samples[i * 2 + 1] = ob;
                }
                pass.samples_a[0] = a0;
                pass.samples_a[1] = a1;
                pass.samples_b[0] = b0;
                pass.samples_b[1] = b1;
            }
            18 => {
                let (mut a0, mut a1) = (pass.samples_a[0], pass.samples_a[1]);
                let (mut b0, mut b1) = (pass.samples_b[0], pass.samples_b[1]);
                for i in 0..pairs {
                    let pa = a0.wrapping_add(a0.wrapping_sub(a1) >> 1);
                    let ra = samples[i * 2];
                    let oa = apply_weight(wa, pa).wrapping_add(ra);
                    update_weight(&mut wa, delta, pa, ra);
                    a1 = a0;
                    a0 = oa;
                    samples[i * 2] = oa;

                    let pb = b0.wrapping_add(b0.wrapping_sub(b1) >> 1);
                    let rb = samples[i * 2 + 1];
                    let ob = apply_weight(wb, pb).wrapping_add(rb);
                    update_weight(&mut wb, delta, pb, rb);
                    b1 = b0;
                    b0 = ob;
                    samples[i * 2 + 1] = ob;
                }
                pass.samples_a[0] = a0;
                pass.samples_a[1] = a1;
                pass.samples_b[0] = b0;
                pass.samples_b[1] = b1;
            }
            term @ 1..=8 => {
                let mut m = 0usize;
                let mut k = (term as usize) & (MAX_TERM - 1);
                let ring_a = &mut pass.samples_a;
                let ring_b = &mut pass.samples_b;
                for i in 0..pairs {
                    let pa = ring_a[m];
                    let ra = samples[i * 2];
                    let oa = apply_weight(wa, pa).wrapping_add(ra);
                    update_weight(&mut wa, delta, pa, ra);
                    ring_a[k] = oa;
                    samples[i * 2] = oa;

                    let pb = ring_b[m];
                    let rb = samples[i * 2 + 1];
                    let ob = apply_weight(wb, pb).wrapping_add(rb);
                    update_weight(&mut wb, delta, pb, rb);
                    ring_b[k] = ob;
                    samples[i * 2 + 1] = ob;

                    m = (m + 1) & (MAX_TERM - 1);
                    k = (k + 1) & (MAX_TERM - 1);
                }
            }
            -1 => {
                let mut prev_r = pass.samples_a[0];
                for i in 0..pairs {
                    let rl = samples[i * 2];
                    let rr = samples[i * 2 + 1];
                    let l = rl.wrapping_add(apply_weight(wa, prev_r));
                    update_weight_clip(&mut wa, delta, prev_r, rl);
                    let r = rr.wrapping_add(apply_weight(wb, l));
                    update_weight_clip(&mut wb, delta, l, rr);
                    prev_r = r;
                    samples[i * 2] = l;
                    samples[i * 2 + 1] = r;
                }
                pass.samples_a[0] = prev_r;
            }
            -2 => {
                let mut prev_l = pass.samples_b[0];
                for i in 0..pairs {
                    let rl = samples[i * 2];
                    let rr = samples[i * 2 + 1];
                    let r = rr.wrapping_add(apply_weight(wb, prev_l));
                    update_weight_clip(&mut wb, delta, prev_l, rr);
                    let l = rl.wrapping_add(apply_weight(wa, r));
                    update_weight_clip(&mut wa, delta, r, rl);
                    prev_l = l;
                    samples[i * 2] = l;
                    samples[i * 2 + 1] = r;
                }
                pass.samples_b[0] = prev_l;
            }
            -3 => {
                let mut sa = pass.samples_a[0];
                let mut sb = pass.samples_b[0];
                for i in 0..pairs {
                    let rl = samples[i * 2];
                    let rr = samples[i * 2 + 1];
                    let l = rl.wrapping_add(apply_weight(wa, sa));
                    update_weight_clip(&mut wa, delta, sa, rl);
                    let r = rr.wrapping_add(apply_weight(wb, sb));
                    update_weight_clip(&mut wb, delta, sb, rr);
                    sb = l;
                    sa = r;
                    samples[i * 2] = l;
                    samples[i * 2 + 1] = r;
                }
                pass.samples_a[0] = sa;
                pass.samples_b[0] = sb;
            }
            _ => {}
        }
        pass.weight_a = wa;
        pass.weight_b = wb;
    }
}

/// Undoes mid/side joint stereo in place and computes the block sample CRC.
#[inline]
pub fn finalize_stereo_and_crc(samples: &mut [i32], joint_stereo: bool) -> u32 {
    let mut crc = 0xffff_ffffu32;
    if joint_stereo {
        for pair in samples.as_chunks_mut::<2>().0 {
            let diff = pair[0];
            let right = pair[1].wrapping_sub(diff >> 1);
            let left = diff.wrapping_add(right);
            pair[0] = left;
            pair[1] = right;
            crc = crc.wrapping_mul(3).wrapping_add(left as u32);
            crc = crc.wrapping_mul(3).wrapping_add(right as u32);
        }
    } else {
        for pair in samples.as_chunks::<2>().0 {
            crc = crc.wrapping_mul(3).wrapping_add(pair[0] as u32);
            crc = crc.wrapping_mul(3).wrapping_add(pair[1] as u32);
        }
    }
    crc
}

/// Computes the block sample CRC for mono data.
#[inline]
pub fn crc_mono(samples: &[i32]) -> u32 {
    let mut crc = 0xffff_ffffu32;
    for &s in samples {
        crc = crc.wrapping_mul(3).wrapping_add(s as u32);
    }
    crc
}
