use std::sync::OnceLock;

use super::bits::Vc1Vlc;
use super::coeff_tables::*;
use super::tables::*;

#[derive(Clone, Debug)]
pub struct Vc1AcSet {
    pub vlc: Vc1Vlc,
    pub escape: usize,
    pub first_last: usize,
    pub run: Vec<u8>,
    pub level: Vec<u8>,
    pub delta_level: Vec<i32>,
    pub last_delta_level: Vec<i32>,
    pub delta_run: Vec<i32>,
    pub last_delta_run: Vec<i32>,
}

impl Vc1AcSet {
    pub fn new(codes: &[(u32, u8)], max_level: &[i32], max_last_level: &[i32]) -> Self {
        let vlc = Vc1Vlc::from_pairs(codes, 9);
        let escape = codes.len() - 1;
        let mut run = Vec::new();
        let mut level = Vec::new();
        for (r, &n) in max_level.iter().enumerate() {
            for l in 1..=n {
                run.push(r as u8);
                level.push(l as u8);
            }
        }
        let first_last = run.len();
        for (r, &n) in max_last_level.iter().enumerate() {
            for l in 1..=n {
                run.push(r as u8);
                level.push(l as u8);
            }
        }
        let mut delta_level = Vec::with_capacity(max_level.len() + 64);
        delta_level.extend_from_slice(max_level);
        delta_level.resize(max_level.len() + 64, 0);

        let mut last_delta_level = Vec::with_capacity(max_last_level.len() + 64);
        last_delta_level.extend_from_slice(max_last_level);
        last_delta_level.resize(max_last_level.len() + 64, 0);

        fn build_runs(levels: &[i32]) -> Vec<i32> {
            let mut out = vec![0i32; 128];
            for (l, slot) in out.iter_mut().enumerate().skip(1) {
                let li = l as i32;
                let mut best = -1isize;
                for (r, &n) in levels.iter().enumerate() {
                    if n >= li {
                        best = r as isize;
                    }
                }
                *slot = best.max(0) as i32;
            }
            out
        }

        let delta_run = build_runs(max_level);
        let last_delta_run = build_runs(max_last_level);

        Self {
            vlc,
            escape,
            first_last,
            run,
            level,
            delta_level,
            last_delta_level,
            delta_run,
            last_delta_run,
        }
    }
}

pub struct Vc1Codes {
    pub imode: Vc1Vlc,
    pub norm2: Vc1Vlc,
    pub norm6: Vc1Vlc,
    pub bfraction: Vc1Vlc,
    pub intra_cbp: Vc1Vlc,
    pub p_cbp: Vec<Vc1Vlc>,
    pub interlaced_cbp: Vec<Vc1Vlc>,
    pub ttmb: Vec<Vc1Vlc>,
    pub ttblk: Vec<Vc1Vlc>,
    pub subblock: Vec<Vc1Vlc>,
    pub mv_diff: Vec<Vc1Vlc>,
    pub four_mv_pattern: Vec<Vc1Vlc>,
    pub two_mv_pattern: Vec<Vc1Vlc>,
    pub frame_4mv_mode: Vec<Vc1Vlc>,
    pub frame_mv_mode: Vec<Vc1Vlc>,
    pub field_mixed_mode: Vec<Vc1Vlc>,
    pub field_1mv_mode: Vec<Vc1Vlc>,
    pub one_ref_mv: Vec<Vc1Vlc>,
    pub two_ref_mv: Vec<Vc1Vlc>,
    pub ac: Vec<Vc1AcSet>,
    pub dc: Vec<Vec<Vc1Vlc>>,
}

impl Vc1Codes {
    pub fn shared() -> &'static Self {
        static SHARED: OnceLock<Vc1Codes> = OnceLock::new();
        SHARED.get_or_init(Self::build)
    }

    fn build() -> Self {
        fn build_set(codes: &[&[u32]], bits: &[&[u8]], root: usize) -> Vec<Vc1Vlc> {
            codes
                .iter()
                .zip(bits.iter())
                .map(|(c, b)| Vc1Vlc::from_codes_and_bits(c, b, root))
                .collect()
        }

        Self {
            imode: Vc1Vlc::from_codes_and_bits(&IMODE_CODES, &IMODE_BITS, 4),
            norm2: Vc1Vlc::from_codes_and_bits(&NORM2_CODES, &NORM2_BITS, 3),
            norm6: Vc1Vlc::from_codes_and_bits(&NORM6_CODES, &NORM6_BITS, 9),
            bfraction: Vc1Vlc::from_codes_and_bits(&BFRACTION_CODES, &BFRACTION_BITS, 7),
            intra_cbp: Vc1Vlc::from_pairs(&INTRA_CBP, 9),
            p_cbp: build_set(P_CBP_CODES, P_CBP_BITS, 9),
            interlaced_cbp: build_set(INTERLACED_CBP_CODES, INTERLACED_CBP_BITS, 9),
            ttmb: build_set(TTMB_CODES, TTMB_BITS, 9),
            ttblk: build_set(TTBLK_CODES, TTBLK_BITS, 5),
            subblock: build_set(SUBBLOCK_CODES, SUBBLOCK_BITS, 6),
            mv_diff: build_set(MV_DIFF_CODES, MV_DIFF_BITS, 9),
            four_mv_pattern: build_set(FOUR_MV_PATTERN_CODES, FOUR_MV_PATTERN_BITS, 6),
            two_mv_pattern: build_set(TWO_MV_PATTERN_CODES, TWO_MV_PATTERN_BITS, 3),
            frame_4mv_mode: build_set(FRAME4_MV_MODE_CODES, FRAME4_MV_MODE_BITS, 9),
            frame_mv_mode: build_set(FRAME_MV_MODE_CODES, FRAME_MV_MODE_BITS, 8),
            field_mixed_mode: build_set(FIELD_MIXED_MODE_CODES, FIELD_MIXED_MODE_BITS, 6),
            field_1mv_mode: build_set(FIELD1_MV_MODE_CODES, FIELD1_MV_MODE_BITS, 5),
            one_ref_mv: build_set(ONE_REF_MV_CODES, ONE_REF_MV_BITS, 9),
            two_ref_mv: build_set(TWO_REF_MV_CODES, TWO_REF_MV_BITS, 9),
            ac: (0..8)
                .map(|i| Vc1AcSet::new(AC_CODES[i], AC_MAX_LEVEL[i], AC_MAX_LAST_LEVEL[i]))
                .collect(),
            dc: DC_CODES
                .iter()
                .map(|pair| pair.iter().map(|tbl| Vc1Vlc::from_pairs(tbl, 9)).collect())
                .collect(),
        }
    }
}
