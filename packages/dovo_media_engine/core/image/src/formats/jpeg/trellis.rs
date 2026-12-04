//! Rate-distortion optimised quantisation of AC coefficients.
//!
//! Rounding each coefficient to its nearest step ignores what it costs to code: a lone ±1 far
//! down the zigzag can take more bits than the error it saves is worth. Here each block's AC
//! coefficients are chosen together, by dynamic programming over the zigzag order, to minimise
//! squared error plus λ times the bits of the run-length symbols (from the picture's own code
//! lengths). Every coefficient keeps its rounded value, one step less, or zero, so the error per
//! coefficient never grows beyond one step. λ follows the quantiser (coarser steps, dearer bits)
//! and the block's own activity: busy blocks hide more error than flat ones, which is where the
//! eye (and structural similarity) looks.

use super::tables::ZIGZAG;

/// Bit costs of the AC symbols of one table.
#[derive(Clone)]
pub struct Rates {
    /// Code length of each run/size symbol (absent symbols count as long codes).
    pub len: [u8; 256],
}

impl Rates {
    pub fn from_lengths(len: [u8; 256]) -> Rates {
        Rates { len: len.map(|l| if l == 0 { 18 } else { l }) }
    }
}

/// Weight of λ against the quantiser step squared (tuned on the Kodak set for structural
/// similarity per byte).
const LAMBDA: f64 = 0.004;
/// How strongly a block's activity (the root mean square of its AC coefficients, in steps)
/// raises its λ.
const ACTIVITY: f64 = 1.5;

/// Quantises `coef` (8 times the DCT's, natural order) with `q` (natural order) into `out` (zigzag
/// order): the DC coefficient rounded, the AC coefficients chosen for the least error plus λ times
/// bits.
pub fn quantise(coef: &[i32; 64], q: &[u16; 64], rates: &Rates, out: &mut [i16; 64]) {
    let step = |k: usize| 8 * q[ZIGZAG[k]] as i64;
    let dc_step = 8 * q[0] as i32;
    out.fill(0);
    let c0 = coef[0];
    out[0] = if c0 >= 0 { (c0 + dc_step / 2) / dc_step } else { -((dc_step / 2 - c0) / dc_step) } as i16;

    let mut a = [0i64; 64];
    let mut rounded = [0i64; 64];
    // Z[k]: squared error of setting coefficients 1..=k to zero.
    let mut z = [0i64; 64];
    let mut mean_step2 = 0f64;
    let mut activity = 0f64;
    for k in 1..64 {
        let d = step(k);
        a[k] = (coef[ZIGZAG[k]] as i64).abs();
        rounded[k] = ((a[k] + d / 2) / d).min(1023);
        z[k] = z[k - 1] + a[k] * a[k];
        mean_step2 += (d * d) as f64;
        activity += (a[k] * a[k]) as f64 / (d * d) as f64;
    }
    if rounded[1..].iter().all(|&r| r == 0) {
        return;
    }
    mean_step2 /= 63.0;
    activity /= 63.0;
    let lambda = LAMBDA * mean_step2 * (1.0 + ACTIVITY * activity.sqrt());

    // best[k]: least cost of coding up to coefficient k with k nonzero (0: the start), the
    // value it takes and the previous nonzero position.
    let mut best = [f64::INFINITY; 64];
    let mut value = [0i64; 64];
    let mut from = [0usize; 64];
    best[0] = 0.0;
    let mut nodes: Vec<usize> = Vec::with_capacity(64);
    nodes.push(0);
    for k in 1..64 {
        let r = rounded[k];
        if r == 0 {
            continue;
        }
        let d = step(k);
        for v in [r, r - 1] {
            if v == 0 {
                continue;
            }
            let size = 64 - (v as u64).leading_zeros();
            let err = a[k] - v * d;
            let dist = (err * err) as f64;
            for &j in &nodes {
                let run = k - j - 1;
                let bits = (run / 16) as u32 * rates.len[0xF0] as u32 + rates.len[((run % 16) << 4) | size as usize] as u32 + size;
                let cost = best[j] + (z[k - 1] - z[j]) as f64 + dist + lambda * bits as f64;
                if cost < best[k] {
                    best[k] = cost;
                    value[k] = v;
                    from[k] = j;
                }
            }
        }
        nodes.push(k);
    }
    // The last nonzero coefficient, then an end-of-block code unless it is the 63rd.
    let mut last = 0;
    let mut least = f64::INFINITY;
    for &j in &nodes {
        let eob = if j < 63 { rates.len[0] as f64 } else { 0.0 };
        let cost = best[j] + (z[63] - z[j]) as f64 + lambda * eob;
        if cost < least {
            least = cost;
            last = j;
        }
    }
    let mut k = last;
    while k > 0 {
        out[k] = if coef[ZIGZAG[k]] < 0 { -value[k] } else { value[k] } as i16;
        k = from[k];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_strong_coefficients_and_drops_costly_ones() {
        let rates = Rates::from_lengths([8; 256]);
        let q = [10u16; 64];
        let mut coef = [0i32; 64];
        coef[0] = 800;
        coef[1] = 4000; // 50 steps: kept, within one step
        coef[ZIGZAG[60]] = 45; // a lone 0.56-step coefficient at the end of the zigzag: dropped
        let mut out = [0i16; 64];
        quantise(&coef, &q, &rates, &mut out);
        assert_eq!(out[0], 10);
        assert!((out[1] - 50).abs() <= 1);
        assert_eq!(out[60], 0);
        // All-zero blocks stay zero.
        let mut out = [5i16; 64];
        quantise(&[0; 64], &q, &rates, &mut out);
        assert!(out.iter().all(|&v| v == 0));
    }
}
