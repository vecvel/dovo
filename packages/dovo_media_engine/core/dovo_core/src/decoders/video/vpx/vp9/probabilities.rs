//! VP9 probability tables, symbol counts, and backward probability adaptation (sections 7.2, 8.3, 8.4).

use std::sync::LazyLock;

use super::constants as c;
use super::tables as t;

/// Offsets of the probability tables in a frame context.
pub mod prob {
    use std::ops::Range;
    pub const TX8: usize = 0; // [2][1]
    pub const TX16: usize = 2; // [2][2]
    pub const TX32: usize = 6; // [2][3]
    pub const COEF: usize = 12; // [4][2][2][6][6][3]
    pub const SKIP: usize = 1740; // [3]
    pub const INTER_MODE: usize = 1743; // [7][3]
    pub const INTERP_FILTER: usize = 1764; // [4][2]
    pub const IS_INTER: usize = 1772; // [4]
    pub const COMP_MODE: usize = 1776; // [5]
    pub const SINGLE_REF: usize = 1781; // [5][2]
    pub const COMP_REF: usize = 1791; // [5]
    pub const Y_MODE: usize = 1796; // [4][9]
    pub const UV_MODE: usize = 1832; // [10][9]
    pub const PARTITION: usize = 1922; // [16][3]
    pub const MV_JOINT: usize = 1970; // [3]
    pub const MV_SIGN: usize = 1973; // [2]
    pub const MV_CLASS: usize = 1975; // [2][10]
    pub const MV_CLASS0_BIT: usize = 1995; // [2]
    pub const MV_BITS: usize = 1997; // [2][10]
    pub const MV_CLASS0_FR: usize = 2017; // [2][2][3]
    pub const MV_FR: usize = 2029; // [2][3]
    pub const MV_CLASS0_HP: usize = 2035; // [2]
    pub const MV_HP: usize = 2037; // [2]
    pub const SIZE: usize = 2039;

    pub const LOAD_RANGES: [Range<usize>; 2] = [COEF..SKIP, INTER_MODE..SIZE];
    pub const LOAD2_RANGES: [Range<usize>; 2] = [TX8..COEF, SKIP..INTER_MODE];
}

pub static DEFAULT_PROBS: LazyLock<[u8; prob::SIZE]> = LazyLock::new(|| {
    let mut p = [0u8; prob::SIZE];
    for ctx in 0..2 {
        p[prob::TX8 + ctx] = t::DEFAULT_TX_PROBS[(1 * 2 + ctx) * 3];
        for j in 0..2 {
            p[prob::TX16 + ctx * 2 + j] = t::DEFAULT_TX_PROBS[(2 * 2 + ctx) * 3 + j];
        }
        for j in 0..3 {
            p[prob::TX32 + ctx * 3 + j] = t::DEFAULT_TX_PROBS[(3 * 2 + ctx) * 3 + j];
        }
    }
    p[prob::COEF..prob::COEF + t::DEFAULT_COEF_PROBS.len()].copy_from_slice(&t::DEFAULT_COEF_PROBS);
    p[prob::SKIP..prob::SKIP + 3].copy_from_slice(&t::DEFAULT_SKIP_PROB);
    p[prob::INTER_MODE..prob::INTER_MODE + 21].copy_from_slice(&t::DEFAULT_INTER_MODE_PROBS);
    p[prob::INTERP_FILTER..prob::INTERP_FILTER + 8].copy_from_slice(&t::DEFAULT_INTERP_FILTER_PROBS);
    p[prob::IS_INTER..prob::IS_INTER + 4].copy_from_slice(&t::DEFAULT_IS_INTER_PROB);
    p[prob::COMP_MODE..prob::COMP_MODE + 5].copy_from_slice(&t::DEFAULT_COMP_MODE_PROB);
    p[prob::SINGLE_REF..prob::SINGLE_REF + 10].copy_from_slice(&t::DEFAULT_SINGLE_REF_PROB);
    p[prob::COMP_REF..prob::COMP_REF + 5].copy_from_slice(&t::DEFAULT_COMP_REF_PROB);
    p[prob::Y_MODE..prob::Y_MODE + 36].copy_from_slice(&t::DEFAULT_Y_MODE_PROBS);
    p[prob::UV_MODE..prob::UV_MODE + 90].copy_from_slice(&t::DEFAULT_UV_MODE_PROBS);
    p[prob::PARTITION..prob::PARTITION + 48].copy_from_slice(&t::DEFAULT_PARTITION_PROBS);
    p[prob::MV_JOINT..prob::MV_JOINT + 3].copy_from_slice(&t::DEFAULT_MV_JOINT_PROBS);
    p[prob::MV_SIGN..prob::MV_SIGN + 2].copy_from_slice(&t::DEFAULT_MV_SIGN_PROB);
    p[prob::MV_CLASS..prob::MV_CLASS + 20].copy_from_slice(&t::DEFAULT_MV_CLASS_PROBS);
    p[prob::MV_CLASS0_BIT..prob::MV_CLASS0_BIT + 2].copy_from_slice(&t::DEFAULT_MV_CLASS0_BIT_PROB);
    p[prob::MV_BITS..prob::MV_BITS + 20].copy_from_slice(&t::DEFAULT_MV_BITS_PROB);
    p[prob::MV_CLASS0_FR..prob::MV_CLASS0_FR + 12].copy_from_slice(&t::DEFAULT_MV_CLASS0_FR_PROBS);
    p[prob::MV_FR..prob::MV_FR + 6].copy_from_slice(&t::DEFAULT_MV_FR_PROBS);
    p[prob::MV_CLASS0_HP..prob::MV_CLASS0_HP + 2].copy_from_slice(&t::DEFAULT_MV_CLASS0_HP_PROB);
    p[prob::MV_HP..prob::MV_HP + 2].copy_from_slice(&t::DEFAULT_MV_HP_PROB);
    p
});

/// Offsets of the symbol counts (8.3).
pub mod count {
    pub const PARTITION: usize = 0; // [16][4]
    pub const Y_MODE: usize = 64; // [4][10]
    pub const UV_MODE: usize = 104; // [10][10]
    pub const INTERP_FILTER: usize = 204; // [4][3]
    pub const INTER_MODE: usize = 216; // [7][4]
    pub const TX8: usize = 244; // [2][2]
    pub const TX16: usize = 248; // [2][3]
    pub const TX32: usize = 254; // [2][4]
    pub const IS_INTER: usize = 262; // [4][2]
    pub const COMP_MODE: usize = 270; // [5][2]
    pub const SINGLE_REF: usize = 280; // [5][2][2]
    pub const COMP_REF: usize = 300; // [5][2]
    pub const SKIP: usize = 310; // [3][2]
    pub const MV_JOINT: usize = 316; // [4]
    pub const MV_SIGN: usize = 320; // [2][2]
    pub const MV_CLASS: usize = 324; // [2][11]
    pub const MV_CLASS0_BIT: usize = 346; // [2][2]
    pub const MV_CLASS0_FR: usize = 350; // [2][2][4]
    pub const MV_CLASS0_HP: usize = 366; // [2][2]
    pub const MV_BITS: usize = 370; // [2][10][2]
    pub const MV_FR: usize = 410; // [2][4]
    pub const MV_HP: usize = 418; // [2][2]
    pub const TOKEN: usize = 422; // [4][2][2][6][6][3]
    pub const MORE_COEFS: usize = 2150; // [4][2][2][6][6][2]
    pub const SIZE: usize = 3302;
}

const COUNT_SAT: i32 = 20;
const MAX_UPDATE_FACTOR: i32 = 128;

#[inline(always)]
fn merge_prob(pre: u8, ct0: u32, ct1: u32, count_sat: i32, max_update_factor: i32) -> u8 {
    let den = (ct0 as i32) + (ct1 as i32);
    let prob = if den == 0 {
        128
    } else {
        (((ct0 as i32) * 256 + (den >> 1)) / den).clamp(1, 255)
    };
    let cnt = den.min(count_sat);
    let factor = max_update_factor * cnt / count_sat;
    (((pre as i32) * (256 - factor) + prob * factor + 128) >> 8) as u8
}

fn merge_probs(
    tree: &[i8],
    i: usize,
    probs: &mut [u8],
    counts: &[u32],
    count_sat: i32,
    max_update_factor: i32,
) -> u32 {
    let s = tree[i] as i32;
    let left = if s <= 0 {
        counts[(-s) as usize]
    } else {
        merge_probs(tree, s as usize, probs, counts, count_sat, max_update_factor)
    };
    let r = tree[i + 1] as i32;
    let right = if r <= 0 {
        counts[(-r) as usize]
    } else {
        merge_probs(tree, r as usize, probs, counts, count_sat, max_update_factor)
    };
    probs[i >> 1] = merge_prob(probs[i >> 1], left, right, count_sat, max_update_factor);
    left.wrapping_add(right)
}

/// `adapt_coef_probs` (8.4.3).
pub fn adapt_coefficients(probs: &mut [u8; prob::SIZE], counts: &[u32; count::SIZE], update_factor: i32) {
    for t in 0..4 {
        for i in 0..2 {
            for j in 0..2 {
                for k in 0..6 {
                    let l_limit = if k == 0 { 3 } else { 6 };
                    for l in 0..l_limit {
                        let n = (((t * 2 + i) * 2 + j) * 6 + k) * 6 + l;
                        let p = &mut probs[prob::COEF + n * 3..prob::COEF + n * 3 + 3];
                        merge_probs(&c::SMALL_TOKEN_TREE, 2, p, &counts[count::TOKEN + n * 3..], 24, update_factor);
                        merge_probs(&c::BINARY_TREE, 0, p, &counts[count::MORE_COEFS + n * 2..], 24, update_factor);
                    }
                }
            }
        }
    }
}

/// `adapt_noncoef_probs` (8.4.4).
pub fn adapt_non_coefficients(
    probs: &mut [u8; prob::SIZE],
    counts: &[u32; count::SIZE],
    interp_switchable: bool,
    tx_mode_select: bool,
    allow_high_precision_mv: bool,
) {
    let prob = |probs: &mut [u8], p: usize, c: usize| {
        probs[p] = merge_prob(probs[p], counts[c], counts[c + 1], COUNT_SAT, MAX_UPDATE_FACTOR);
    };
    let tree = |probs: &mut [u8], t: &[i8], p: usize, c: usize| {
        merge_probs(t, 0, &mut probs[p..], &counts[c..], COUNT_SAT, MAX_UPDATE_FACTOR);
    };

    for i in 0..4 {
        prob(probs, prob::IS_INTER + i, count::IS_INTER + i * 2);
    }
    for i in 0..5 {
        prob(probs, prob::COMP_MODE + i, count::COMP_MODE + i * 2);
    }
    for i in 0..5 {
        prob(probs, prob::COMP_REF + i, count::COMP_REF + i * 2);
    }
    for i in 0..5 {
        for j in 0..2 {
            prob(probs, prob::SINGLE_REF + i * 2 + j, count::SINGLE_REF + (i * 2 + j) * 2);
        }
    }
    for i in 0..7 {
        tree(probs, &c::INTER_MODE_TREE, prob::INTER_MODE + i * 3, count::INTER_MODE + i * 4);
    }
    for i in 0..4 {
        tree(probs, &c::INTRA_MODE_TREE, prob::Y_MODE + i * 9, count::Y_MODE + i * 10);
    }
    for i in 0..10 {
        tree(probs, &c::INTRA_MODE_TREE, prob::UV_MODE + i * 9, count::UV_MODE + i * 10);
    }
    for i in 0..16 {
        tree(probs, &c::PARTITION_TREE, prob::PARTITION + i * 3, count::PARTITION + i * 4);
    }
    for i in 0..3 {
        prob(probs, prob::SKIP + i, count::SKIP + i * 2);
    }
    if interp_switchable {
        for i in 0..4 {
            tree(probs, &c::INTERP_FILTER_TREE, prob::INTERP_FILTER + i * 2, count::INTERP_FILTER + i * 3);
        }
    }
    if tx_mode_select {
        for i in 0..2 {
            tree(probs, &c::TX_SIZE_8_TREE, prob::TX8 + i, count::TX8 + i * 2);
            tree(probs, &c::TX_SIZE_16_TREE, prob::TX16 + i * 2, count::TX16 + i * 3);
            tree(probs, &c::TX_SIZE_32_TREE, prob::TX32 + i * 3, count::TX32 + i * 4);
        }
    }
    tree(probs, &c::MV_JOINT_TREE, prob::MV_JOINT, count::MV_JOINT);
    for i in 0..2 {
        prob(probs, prob::MV_SIGN + i, count::MV_SIGN + i * 2);
        tree(probs, &c::MV_CLASS_TREE, prob::MV_CLASS + i * 10, count::MV_CLASS + i * 11);
        prob(probs, prob::MV_CLASS0_BIT + i, count::MV_CLASS0_BIT + i * 2);
        for j in 0..10 {
            prob(probs, prob::MV_BITS + i * 10 + j, count::MV_BITS + (i * 10 + j) * 2);
        }
        for j in 0..2 {
            tree(
                probs,
                &c::MV_FR_TREE,
                prob::MV_CLASS0_FR + (i * 2 + j) * 3,
                count::MV_CLASS0_FR + (i * 2 + j) * 4,
            );
        }
        tree(probs, &c::MV_FR_TREE, prob::MV_FR + i * 3, count::MV_FR + i * 4);
        if allow_high_precision_mv {
            prob(probs, prob::MV_CLASS0_HP + i, count::MV_CLASS0_HP + i * 2);
            prob(probs, prob::MV_HP + i, count::MV_HP + i * 2);
        }
    }
}
