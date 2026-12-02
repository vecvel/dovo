//! RealVideo 3.0 and 4.0 (`V_REAL/RV30`, `V_REAL/RV40`) decoder.

use std::sync::OnceLock;

use crate::codec::real_audio::RealVideoHeader;
use crate::decoders::video::{VideoDecoder, VideoPicture};
use crate::media::Track;

use super::tables::*;
use super::{BitReader, PaddedBuffer, PlanarFrame, Plane, VlcTable};

#[derive(Clone, Copy, Default)]
struct Mv {
    x: i32,
    y: i32,
}

impl Mv {
    const ZERO: Mv = Mv { x: 0, y: 0 };
}

struct Rv34CodeSet {
    pattern: Vec<VlcTable>,
    groups: Vec<Vec<VlcTable>>,
    first: Vec<VlcTable>,
    second: Vec<VlcTable>,
    third: Vec<VlcTable>,
    coefficient: VlcTable,
}

impl Rv34CodeSet {
    #[inline]
    fn fields(v: usize) -> i32 {
        (((v / 27) << 6) | (((v / 9) % 3) << 4) | (((v / 3) % 3) << 2) | (v % 3)) as i32
    }

    fn pattern_code(lengths: &[u8]) -> VlcTable {
        VlcTable::from_canonical_lengths(lengths, b'a', |i| (Self::fields(i >> 4) << 4) | (i & 15) as i32)
    }

    fn first_code(lengths: &[u8]) -> VlcTable {
        VlcTable::from_canonical_lengths(lengths, b'a', |i| (Self::fields(i >> 3) << 3) | (i & 7) as i32)
    }

    fn group_code(lengths: &[u8]) -> VlcTable {
        VlcTable::from_canonical_lengths(lengths, b'a', Self::fields)
    }

    fn cbp_code(lengths: &[u8]) -> VlcTable {
        VlcTable::from_canonical_lengths(lengths, b'a', |i| RV34_CBP_CODE[i] as i32)
    }

    fn plain_code(lengths: &[u8]) -> VlcTable {
        VlcTable::from_canonical_lengths(lengths, b'a', |i| i as i32)
    }
}

struct Rv34TablesCache {
    intra_sets: Vec<Rv34CodeSet>,
    inter_sets: Vec<Rv34CodeSet>,
    top_modes: VlcTable,
    pair_modes: Vec<VlcTable>,
    single_modes: Vec<Option<VlcTable>>,
    p_types: Vec<VlcTable>,
    b_types: Vec<VlcTable>,
}

fn pairs_table(list: &[u8], from: usize, count: usize) -> VlcTable {
    let slice = &list[from..from + 2 * count];
    let lengths: Vec<u8> = slice.iter().skip(1).step_by(2).copied().collect();
    let symbols: Vec<i32> = slice.iter().step_by(2).map(|&s| s as i32).collect();
    VlcTable::from_ordered_lengths(&lengths, &symbols)
}

fn rv34_tables() -> &'static Rv34TablesCache {
    static CACHE: OnceLock<Rv34TablesCache> = OnceLock::new();
    CACHE.get_or_init(|| {
        let intra_sets = (0..5)
            .map(|i| Rv34CodeSet {
                pattern: (0..2)
                    .map(|j| Rv34CodeSet::pattern_code(RV34_INTRA_PATTERN_LENGTHS[i * 2 + j]))
                    .collect(),
                groups: (0..2)
                    .map(|j| {
                        (0..4)
                            .map(|k| Rv34CodeSet::cbp_code(RV34_INTRA_CBP_LENGTHS[i * 8 + j + k * 2]))
                            .collect()
                    })
                    .collect(),
                first: (0..4)
                    .map(|j| Rv34CodeSet::first_code(RV34_INTRA_FIRST_LENGTHS[i * 4 + j]))
                    .collect(),
                second: (0..2)
                    .map(|j| Rv34CodeSet::group_code(RV34_INTRA_SECOND_LENGTHS[i * 2 + j]))
                    .collect(),
                third: (0..2)
                    .map(|j| Rv34CodeSet::group_code(RV34_INTRA_THIRD_LENGTHS[i * 2 + j]))
                    .collect(),
                coefficient: Rv34CodeSet::plain_code(RV34_INTRA_COEFFICIENT_LENGTHS[i]),
            })
            .collect();

        let inter_sets = (0..7)
            .map(|i| Rv34CodeSet {
                pattern: vec![Rv34CodeSet::pattern_code(RV34_INTER_PATTERN_LENGTHS[i])],
                groups: vec![(0..4)
                    .map(|k| Rv34CodeSet::cbp_code(RV34_INTER_CBP_LENGTHS[i * 4 + k]))
                    .collect()],
                first: (0..2)
                    .map(|j| Rv34CodeSet::first_code(RV34_INTER_FIRST_LENGTHS[i * 2 + j]))
                    .collect(),
                second: (0..2)
                    .map(|j| Rv34CodeSet::group_code(RV34_INTER_SECOND_LENGTHS[i * 2 + j]))
                    .collect(),
                third: (0..2)
                    .map(|j| Rv34CodeSet::group_code(RV34_INTER_THIRD_LENGTHS[i * 2 + j]))
                    .collect(),
                coefficient: Rv34CodeSet::plain_code(RV34_INTER_COEFFICIENT_LENGTHS[i]),
            })
            .collect();

        let top_modes = pairs_table(RV40_TOP_MODES, 0, 16);
        let pair_modes = (0..20)
            .map(|k| {
                let syms: Vec<i32> = RV40_PAIR_SYMBOLS[k * 81..(k + 1) * 81]
                    .iter()
                    .map(|&v| v as i32)
                    .collect();
                VlcTable::from_ordered_lengths(&RV40_PAIR_LENGTHS[k * 81..(k + 1) * 81], &syms)
            })
            .collect();
        let single_modes = (0..90)
            .map(|k| {
                if k % 10 == 9 {
                    None
                } else {
                    Some(pairs_table(RV40_SINGLE_MODES, k * 18, 9))
                }
            })
            .collect();
        let p_types = (0..7).map(|k| pairs_table(RV40_P_TYPES, k * 16, 8)).collect();
        let b_types = (0..6).map(|k| pairs_table(RV40_B_TYPES, k * 14, 7)).collect();

        Rv34TablesCache {
            intra_sets,
            inter_sets,
            top_modes,
            pair_modes,
            single_modes,
            p_types,
            b_types,
        }
    })
}

fn choose_code_set(quant: i32, modifier: i32, inter: bool) -> &'static Rv34CodeSet {
    let mut q = quant;
    if modifier == 2 && q < 19 {
        q += 10;
    } else if modifier != 0 && q < 26 {
        q += 5;
    }
    let q = q.clamp(0, 31) as usize;
    let index = RV34_QUANT_TO_SET[if inter { 32 } else { 0 } + q] as usize;
    let cache = rv34_tables();
    if inter {
        &cache.inter_sets[index.min(6)]
    } else {
        &cache.intra_sets[index.min(4)]
    }
}

// MARK: - DSP

mod dsp {
    #[inline]
    pub fn clip(v: i32) -> u8 {
        v.clamp(0, 255) as u8
    }

    #[inline]
    fn rows(b: &[i16; 16]) -> [i32; 16] {
        let mut t = [0i32; 16];
        for i in 0..4 {
            let a = b[i] as i32;
            let c = b[i + 4] as i32;
            let e = b[i + 8] as i32;
            let g = b[i + 12] as i32;
            let z0 = 13 * (a + e);
            let z1 = 13 * (a - e);
            let z2 = 7 * c - 17 * g;
            let z3 = 17 * c + 7 * g;
            t[4 * i] = z0 + z3;
            t[4 * i + 1] = z1 + z2;
            t[4 * i + 2] = z1 - z2;
            t[4 * i + 3] = z0 - z3;
        }
        t
    }

    pub fn add_transform(dst: *mut u8, stride: isize, b: &mut [i16; 16]) {
        let m = rows(b);
        b.fill(0);
        unsafe {
            let mut row = dst;
            for i in 0..4 {
                let z0 = 13 * (m[i] + m[8 + i]) + 0x200;
                let z1 = 13 * (m[i] - m[8 + i]) + 0x200;
                let z2 = 7 * m[4 + i] - 17 * m[12 + i];
                let z3 = 17 * m[4 + i] + 7 * m[12 + i];
                *row = clip(*row as i32 + ((z0 + z3) >> 10));
                *row.add(1) = clip(*row.add(1) as i32 + ((z1 + z2) >> 10));
                *row.add(2) = clip(*row.add(2) as i32 + ((z1 - z2) >> 10));
                *row.add(3) = clip(*row.add(3) as i32 + ((z0 - z3) >> 10));
                row = row.offset(stride);
            }
        }
    }

    pub fn add_dc(dst: *mut u8, stride: isize, dc: i32) {
        let d = (169 * dc + 0x200) >> 10;
        unsafe {
            let mut row = dst;
            for _ in 0..4 {
                for x in 0..4 {
                    *row.add(x) = clip(*row.add(x) as i32 + d);
                }
                row = row.offset(stride);
            }
        }
    }

    pub fn dc_block_transform(b: &mut [i16; 16]) {
        let m = rows(b);
        for i in 0..4 {
            let z0 = 39 * (m[i] + m[8 + i]);
            let z1 = 39 * (m[i] - m[8 + i]);
            let z2 = 21 * m[4 + i] - 51 * m[12 + i];
            let z3 = 51 * m[4 + i] + 21 * m[12 + i];
            b[i * 4] = ((z0 + z3) >> 11) as i16;
            b[i * 4 + 1] = ((z1 + z2) >> 11) as i16;
            b[i * 4 + 2] = ((z1 - z2) >> 11) as i16;
            b[i * 4 + 3] = ((z0 - z3) >> 11) as i16;
        }
    }

    pub fn dc_block_dc_only(b: &mut [i16; 16]) {
        let dc = ((169 * 3 * (b[0] as i32)) >> 11) as i16;
        b.fill(dc);
    }

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Mode4 {
        Dc,
        Vertical,
        Horizontal,
        DownRight,
        DownLeft,
        VerticalRight,
        VerticalLeft,
        HorizontalUp,
        HorizontalDown,
        LeftDc,
        TopDc,
        Flat,
        DownLeftNoDown,
        VerticalLeftNoDown,
        HorizontalUpNoDown,
    }

    const MODES4: [Mode4; 9] = [
        Mode4::Dc,
        Mode4::Vertical,
        Mode4::Horizontal,
        Mode4::DownRight,
        Mode4::DownLeft,
        Mode4::VerticalRight,
        Mode4::VerticalLeft,
        Mode4::HorizontalUp,
        Mode4::HorizontalDown,
    ];

    pub fn predict4(
        p: *mut u8,
        s: isize,
        stream_mode: i32,
        up: bool,
        left: bool,
        down: bool,
        right: bool,
    ) {
        let mut mode = MODES4[stream_mode.clamp(0, 8) as usize];
        if !up && !left {
            mode = Mode4::Flat;
        } else if !up {
            if mode == Mode4::Vertical {
                mode = Mode4::Horizontal;
            }
            if mode == Mode4::Dc {
                mode = Mode4::LeftDc;
            }
        } else if !left {
            if mode == Mode4::Horizontal {
                mode = Mode4::Vertical;
            }
            if mode == Mode4::Dc {
                mode = Mode4::TopDc;
            }
            if mode == Mode4::DownLeft {
                mode = Mode4::DownLeftNoDown;
            }
        }
        if !down {
            if mode == Mode4::DownLeft {
                mode = Mode4::DownLeftNoDown;
            }
            if mode == Mode4::HorizontalUp {
                mode = Mode4::HorizontalUpNoDown;
            }
            if mode == Mode4::VerticalLeft {
                mode = Mode4::VerticalLeftNoDown;
            }
        }
        unsafe {
            let top = p.offset(-s);
            let t0 = *top as i32;
            let t1 = *top.offset(1) as i32;
            let t2 = *top.offset(2) as i32;
            let t3 = *top.offset(3) as i32;
            let (t4, t5, t6, t7) = if !right && up {
                (t3, t3, t3, t3)
            } else {
                (
                    *top.offset(4) as i32,
                    *top.offset(5) as i32,
                    *top.offset(6) as i32,
                    *top.offset(7) as i32,
                )
            };
            let l0 = *p.offset(-1) as i32;
            let l1 = *p.offset(s - 1) as i32;
            let l2 = *p.offset(2 * s - 1) as i32;
            let l3 = *p.offset(3 * s - 1) as i32;
            let put = |x: isize, y: isize, v: i32| {
                *p.offset(y * s + x) = v as u8;
            };
            let fill = |v: i32| {
                for y in 0..4isize {
                    for x in 0..4isize {
                        put(x, y, v);
                    }
                }
            };
            match mode {
                Mode4::Dc => fill((t0 + t1 + t2 + t3 + l0 + l1 + l2 + l3 + 4) >> 3),
                Mode4::LeftDc => fill((l0 + l1 + l2 + l3 + 2) >> 2),
                Mode4::TopDc => fill((t0 + t1 + t2 + t3 + 2) >> 2),
                Mode4::Flat => fill(128),
                Mode4::Vertical => {
                    for y in 0..4isize {
                        put(0, y, t0);
                        put(1, y, t1);
                        put(2, y, t2);
                        put(3, y, t3);
                    }
                }
                Mode4::Horizontal => {
                    for (y, &l) in [l0, l1, l2, l3].iter().enumerate() {
                        for x in 0..4isize {
                            put(x, y as isize, l);
                        }
                    }
                }
                Mode4::DownRight => {
                    let lt = *top.offset(-1) as i32;
                    put(0, 3, (l3 + 2 * l2 + l1 + 2) >> 2);
                    let a = (l2 + 2 * l1 + l0 + 2) >> 2;
                    put(0, 2, a);
                    put(1, 3, a);
                    let b = (l1 + 2 * l0 + lt + 2) >> 2;
                    put(0, 1, b);
                    put(1, 2, b);
                    put(2, 3, b);
                    let c = (l0 + 2 * lt + t0 + 2) >> 2;
                    put(0, 0, c);
                    put(1, 1, c);
                    put(2, 2, c);
                    put(3, 3, c);
                    let d = (lt + 2 * t0 + t1 + 2) >> 2;
                    put(1, 0, d);
                    put(2, 1, d);
                    put(3, 2, d);
                    let e = (t0 + 2 * t1 + t2 + 2) >> 2;
                    put(2, 0, e);
                    put(3, 1, e);
                    put(3, 0, (t1 + 2 * t2 + t3 + 2) >> 2);
                }
                Mode4::VerticalRight => {
                    let lt = *top.offset(-1) as i32;
                    let a = (lt + t0 + 1) >> 1;
                    put(0, 0, a);
                    put(1, 2, a);
                    let b = (t0 + t1 + 1) >> 1;
                    put(1, 0, b);
                    put(2, 2, b);
                    let c = (t1 + t2 + 1) >> 1;
                    put(2, 0, c);
                    put(3, 2, c);
                    put(3, 0, (t2 + t3 + 1) >> 1);
                    let d = (l0 + 2 * lt + t0 + 2) >> 2;
                    put(0, 1, d);
                    put(1, 3, d);
                    let e = (lt + 2 * t0 + t1 + 2) >> 2;
                    put(1, 1, e);
                    put(2, 3, e);
                    let f = (t0 + 2 * t1 + t2 + 2) >> 2;
                    put(2, 1, f);
                    put(3, 3, f);
                    put(3, 1, (t1 + 2 * t2 + t3 + 2) >> 2);
                    put(0, 2, (lt + 2 * l0 + l1 + 2) >> 2);
                    put(0, 3, (l0 + 2 * l1 + l2 + 2) >> 2);
                }
                Mode4::HorizontalDown => {
                    let lt = *top.offset(-1) as i32;
                    let a = (lt + l0 + 1) >> 1;
                    put(0, 0, a);
                    put(2, 1, a);
                    let b = (l0 + 2 * lt + t0 + 2) >> 2;
                    put(1, 0, b);
                    put(3, 1, b);
                    put(2, 0, (lt + 2 * t0 + t1 + 2) >> 2);
                    put(3, 0, (t0 + 2 * t1 + t2 + 2) >> 2);
                    let c = (l0 + l1 + 1) >> 1;
                    put(0, 1, c);
                    put(2, 2, c);
                    let d = (lt + 2 * l0 + l1 + 2) >> 2;
                    put(1, 1, d);
                    put(3, 2, d);
                    let e = (l1 + l2 + 1) >> 1;
                    put(0, 2, e);
                    put(2, 3, e);
                    let f = (l0 + 2 * l1 + l2 + 2) >> 2;
                    put(1, 2, f);
                    put(3, 3, f);
                    put(0, 3, (l2 + l3 + 1) >> 1);
                    put(1, 3, (l1 + 2 * l2 + l3 + 2) >> 2);
                }
                Mode4::DownLeft | Mode4::DownLeftNoDown => {
                    let full = mode == Mode4::DownLeft;
                    let l4 = if full { *p.offset(4 * s - 1) as i32 } else { l3 };
                    let l5 = if full { *p.offset(5 * s - 1) as i32 } else { l3 };
                    let l6 = if full { *p.offset(6 * s - 1) as i32 } else { l3 };
                    let l7 = if full { *p.offset(7 * s - 1) as i32 } else { l3 };
                    let diag = [
                        (t0 + t2 + 2 * t1 + 2 + l0 + l2 + 2 * l1 + 2) >> 3,
                        (t1 + t3 + 2 * t2 + 2 + l1 + l3 + 2 * l2 + 2) >> 3,
                        (t2 + t4 + 2 * t3 + 2 + l2 + l4 + 2 * l3 + 2) >> 3,
                        (t3 + t5 + 2 * t4 + 2 + l3 + l5 + 2 * l4 + 2) >> 3,
                        (t4 + t6 + 2 * t5 + 2 + l4 + l6 + 2 * l5 + 2) >> 3,
                        (t5 + t7 + 2 * t6 + 2 + l5 + l7 + 2 * l6 + 2) >> 3,
                        (t6 + t7 + 1 + l6 + l7 + 1) >> 2,
                    ];
                    for y in 0..4usize {
                        for x in 0..4usize {
                            put(x as isize, y as isize, diag[x + y]);
                        }
                    }
                }
                Mode4::VerticalLeft | Mode4::VerticalLeftNoDown => {
                    let l4 = if mode == Mode4::VerticalLeft {
                        *p.offset(4 * s - 1) as i32
                    } else {
                        l3
                    };
                    put(0, 0, (2 * t0 + 2 * t1 + l1 + 2 * l2 + l3 + 4) >> 3);
                    let a = (t1 + t2 + 1) >> 1;
                    put(1, 0, a);
                    put(0, 2, a);
                    let b = (t2 + t3 + 1) >> 1;
                    put(2, 0, b);
                    put(1, 2, b);
                    let c = (t3 + t4 + 1) >> 1;
                    put(3, 0, c);
                    put(2, 2, c);
                    put(3, 2, (t4 + t5 + 1) >> 1);
                    put(0, 1, (t0 + 2 * t1 + t2 + l2 + 2 * l3 + l4 + 4) >> 3);
                    let d = (t1 + 2 * t2 + t3 + 2) >> 2;
                    put(1, 1, d);
                    put(0, 3, d);
                    let e = (t2 + 2 * t3 + t4 + 2) >> 2;
                    put(2, 1, e);
                    put(1, 3, e);
                    let f = (t3 + 2 * t4 + t5 + 2) >> 2;
                    put(3, 1, f);
                    put(2, 3, f);
                    put(3, 3, (t4 + 2 * t5 + t6 + 2) >> 2);
                }
                Mode4::HorizontalUp => {
                    let l4 = *p.offset(4 * s - 1) as i32;
                    let l5 = *p.offset(5 * s - 1) as i32;
                    let l6 = *p.offset(6 * s - 1) as i32;
                    put(0, 0, (t1 + 2 * t2 + t3 + 2 * l0 + 2 * l1 + 4) >> 3);
                    put(1, 0, (t2 + 2 * t3 + t4 + l0 + 2 * l1 + l2 + 4) >> 3);
                    let a = (t3 + 2 * t4 + t5 + 2 * l1 + 2 * l2 + 4) >> 3;
                    put(2, 0, a);
                    put(0, 1, a);
                    let b = (t4 + 2 * t5 + t6 + l1 + 2 * l2 + l3 + 4) >> 3;
                    put(3, 0, b);
                    put(1, 1, b);
                    let c = (t5 + 2 * t6 + t7 + 2 * l2 + 2 * l3 + 4) >> 3;
                    put(2, 1, c);
                    put(0, 2, c);
                    let d = (t6 + 3 * t7 + l2 + 3 * l3 + 4) >> 3;
                    put(3, 1, d);
                    put(1, 2, d);
                    let e = (l3 + 2 * l4 + l5 + 2) >> 2;
                    put(3, 2, e);
                    put(1, 3, e);
                    let f = (t6 + t7 + l3 + l4 + 2) >> 2;
                    put(0, 3, f);
                    put(2, 2, f);
                    put(2, 3, (l4 + l5 + 1) >> 1);
                    put(3, 3, (l4 + 2 * l5 + l6 + 2) >> 2);
                }
                Mode4::HorizontalUpNoDown => {
                    put(0, 0, (t1 + 2 * t2 + t3 + 2 * l0 + 2 * l1 + 4) >> 3);
                    put(1, 0, (t2 + 2 * t3 + t4 + l0 + 2 * l1 + l2 + 4) >> 3);
                    let a = (t3 + 2 * t4 + t5 + 2 * l1 + 2 * l2 + 4) >> 3;
                    put(2, 0, a);
                    put(0, 1, a);
                    let b = (t4 + 2 * t5 + t6 + l1 + 2 * l2 + l3 + 4) >> 3;
                    put(3, 0, b);
                    put(1, 1, b);
                    let c = (t5 + 2 * t6 + t7 + 2 * l2 + 2 * l3 + 4) >> 3;
                    put(2, 1, c);
                    put(0, 2, c);
                    let d = (t6 + 3 * t7 + l2 + 3 * l3 + 4) >> 3;
                    put(3, 1, d);
                    put(1, 2, d);
                    put(3, 2, l3);
                    put(1, 3, l3);
                    let f = (t6 + t7 + 2 * l3 + 2) >> 2;
                    put(0, 3, f);
                    put(2, 2, f);
                    put(2, 3, l3);
                    put(3, 3, l3);
                }
            }
        }
    }

    pub fn predict_block(p: *mut u8, s: isize, n: usize, stream_mode: i32, up: bool, left: bool) {
        let mut mode = stream_mode;
        if n == 8 && mode == 3 {
            mode = 0;
        }
        if !up && !left {
            mode = 6;
        } else if !up {
            if mode == 3 || mode == 1 {
                mode = 2;
            }
            if mode == 0 {
                mode = 4;
            }
        } else if !left {
            if mode == 3 || mode == 2 {
                mode = 1;
            }
            if mode == 0 {
                mode = 5;
            }
        }
        unsafe {
            let fill = |v: u8| {
                for y in 0..n as isize {
                    std::slice::from_raw_parts_mut(p.offset(y * s), n).fill(v);
                }
            };
            match mode {
                1 => {
                    let top = std::slice::from_raw_parts(p.offset(-s), n);
                    for y in 0..n as isize {
                        std::slice::from_raw_parts_mut(p.offset(y * s), n).copy_from_slice(top);
                    }
                }
                2 => {
                    for y in 0..n as isize {
                        let lv = *p.offset(y * s - 1);
                        std::slice::from_raw_parts_mut(p.offset(y * s), n).fill(lv);
                    }
                }
                3 => plane_predict(p, s),
                4 => {
                    let mut sum = 0i32;
                    for y in 0..n as isize {
                        sum += *p.offset(y * s - 1) as i32;
                    }
                    fill(if n == 16 { (sum + 8) >> 4 } else { (sum + 4) >> 3 } as u8);
                }
                5 => {
                    let mut sum = 0i32;
                    for x in 0..n as isize {
                        sum += *p.offset(x - s) as i32;
                    }
                    fill(if n == 16 { (sum + 8) >> 4 } else { (sum + 4) >> 3 } as u8);
                }
                6 => fill(128),
                _ => {
                    let mut sum = 0i32;
                    for k in 0..n as isize {
                        sum += *p.offset(k * s - 1) as i32 + *p.offset(k - s) as i32;
                    }
                    fill(if n == 16 { (sum + 16) >> 5 } else { (sum + 8) >> 4 } as u8);
                }
            }
        }
    }

    unsafe fn plane_predict(p: *mut u8, s: isize) {
        unsafe {
            let top = p.offset(7 - s);
            let mut h = *top.offset(1) as i32 - *top.offset(-1) as i32;
            let mut lower = p.offset(8 * s - 1);
            let mut upper = lower.offset(-2 * s);
            let mut v = *lower as i32 - *upper as i32;
            for k in 2..=8isize {
                lower = lower.offset(s);
                upper = upper.offset(-s);
                h += (k as i32) * (*top.offset(k) as i32 - *top.offset(-k) as i32);
                v += (k as i32) * (*lower as i32 - *upper as i32);
            }
            h = (h + (h >> 2)) >> 4;
            v = (v + (v >> 2)) >> 4;
            let mut a = 16 * (*lower as i32 + *upper.offset(16) as i32 + 1) - 7 * (v + h);
            let mut row = p;
            for _ in 0..16 {
                let mut b = a;
                for x in 0..16 {
                    *row.add(x) = clip(b >> 5);
                    b += h;
                }
                a += v;
                row = row.offset(s);
            }
        }
    }

    #[inline]
    pub fn copy(dst: *mut u8, src: *const u8, s: isize, w: usize, h: usize, average: bool) {
        unsafe {
            for y in 0..h as isize {
                let d = dst.offset(y * s);
                let q = src.offset(y * s);
                if average {
                    for x in 0..w {
                        *d.add(x) = ((*d.add(x) as i32 + *q.add(x) as i32 + 1) >> 1) as u8;
                    }
                } else {
                    std::ptr::copy_nonoverlapping(q, d, w);
                }
            }
        }
    }

    #[inline]
    unsafe fn store(d: *mut u8, v: i32, average: bool) {
        let c = clip(v) as i32;
        unsafe {
            *d = (if average { (*d as i32 + c + 1) >> 1 } else { c }) as u8;
        }
    }

    #[inline]
    unsafe fn tap6(q: *const u8, step: isize, c1: i32, c2: i32, shift: u32) -> i32 {
        unsafe {
            (*q.offset(-2 * step) as i32 + *q.offset(3 * step) as i32
                - 5 * (*q.offset(-step) as i32 + *q.offset(2 * step) as i32)
                + *q as i32 * c1
                + *q.offset(step) as i32 * c2
                + (1 << (shift - 1)))
                >> shift
        }
    }

    #[inline]
    fn taps(phase: i32) -> (i32, i32, u32) {
        match phase {
            1 => (52, 20, 6),
            2 => (20, 20, 5),
            _ => (20, 52, 6),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn luma_quarter(
        dst: *mut u8,
        src: *const u8,
        s: isize,
        w: usize,
        h: usize,
        qx: i32,
        qy: i32,
        average: bool,
        scratch: &mut [u8],
    ) {
        if qx == 0 && qy == 0 {
            copy(dst, src, s, w, h, average);
            return;
        }
        unsafe {
            if qx == 3 && qy == 3 {
                for y in 0..h as isize {
                    for x in 0..w as isize {
                        let q = src.offset(y * s + x);
                        let v = (*q as i32
                            + *q.offset(1) as i32
                            + *q.offset(s) as i32
                            + *q.offset(s + 1) as i32
                            + 2)
                            >> 2;
                        store(dst.offset(y * s + x), v, average);
                    }
                }
                return;
            }
            if qy == 0 {
                let (c1, c2, sh) = taps(qx);
                for y in 0..h as isize {
                    for x in 0..w as isize {
                        store(dst.offset(y * s + x), tap6(src.offset(y * s + x), 1, c1, c2, sh), average);
                    }
                }
                return;
            }
            if qx == 0 {
                let (c1, c2, sh) = taps(qy);
                for y in 0..h as isize {
                    for x in 0..w as isize {
                        store(dst.offset(y * s + x), tap6(src.offset(y * s + x), s, c1, c2, sh), average);
                    }
                }
                return;
            }
            let (hc1, hc2, hsh) = taps(qx);
            let (vc1, vc2, vsh) = taps(qy);
            for y in 0..(h + 5) {
                for x in 0..w {
                    let q = src.offset((y as isize - 2) * s + x as isize);
                    scratch[y * w + x] = clip(tap6(q, 1, hc1, hc2, hsh));
                }
            }
            let sp = scratch.as_ptr();
            let wi = w as isize;
            for y in 0..h as isize {
                for x in 0..w as isize {
                    let q = sp.offset((y + 2) * wi + x);
                    store(dst.offset(y * s + x), tap6(q, wi, vc1, vc2, vsh), average);
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn luma_third(
        dst: *mut u8,
        src: *const u8,
        s: isize,
        w: usize,
        h: usize,
        tx: i32,
        ty: i32,
        average: bool,
    ) {
        if tx == 0 && ty == 0 {
            copy(dst, src, s, w, h, average);
            return;
        }
        unsafe {
            let at = |x: isize, y: isize| -> i32 { *src.offset(y * s + x) as i32 };
            match (tx, ty) {
                (_, 0) => {
                    let (c1, c2) = if tx == 1 { (12, 6) } else { (6, 12) };
                    for y in 0..h as isize {
                        for x in 0..w as isize {
                            let v = (-(at(x - 1, y) + at(x + 2, y)) + at(x, y) * c1 + at(x + 1, y) * c2 + 8) >> 4;
                            store(dst.offset(y * s + x), v, average);
                        }
                    }
                }
                (0, _) => {
                    let (c1, c2) = if ty == 1 { (12, 6) } else { (6, 12) };
                    for y in 0..h as isize {
                        for x in 0..w as isize {
                            let v = (-(at(x, y - 1) + at(x, y + 2)) + at(x, y) * c1 + at(x, y + 1) * c2 + 8) >> 4;
                            store(dst.offset(y * s + x), v, average);
                        }
                    }
                }
                (2, 2) => {
                    for y in 0..h as isize {
                        for x in 0..w as isize {
                            let v = 36 * at(x, y)
                                + 54 * at(x + 1, y)
                                + 6 * at(x + 2, y)
                                + 54 * at(x, y + 1)
                                + 81 * at(x + 1, y + 1)
                                + 9 * at(x + 2, y + 1)
                                + 6 * at(x, y + 2)
                                + 9 * at(x + 1, y + 2)
                                + at(x + 2, y + 2);
                            store(dst.offset(y * s + x), (v + 128) >> 8, average);
                        }
                    }
                }
                _ => {
                    let kx = if tx == 1 { [-1, 12, 6, -1] } else { [-1, 6, 12, -1] };
                    let ky = if ty == 1 { [-1, 12, 6, -1] } else { [-1, 6, 12, -1] };
                    for y in 0..h as isize {
                        for x in 0..w as isize {
                            let mut v = 0i32;
                            for j in 0..4isize {
                                for i in 0..4isize {
                                    v += ky[j as usize] * kx[i as usize] * at(x - 1 + i, y - 1 + j);
                                }
                            }
                            store(dst.offset(y * s + x), (v + 128) >> 8, average);
                        }
                    }
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn chroma(
        dst: *mut u8,
        src: *const u8,
        s: isize,
        w: usize,
        h: usize,
        x: i32,
        y: i32,
        bias: i32,
        average: bool,
    ) {
        let a = (8 - x) * (8 - y);
        let b = x * (8 - y);
        let c = (8 - x) * y;
        let d = x * y;
        unsafe {
            for row in 0..h as isize {
                let q = src.offset(row * s);
                let o = dst.offset(row * s);
                for i in 0..w as isize {
                    let v = (a * (*q.offset(i) as i32)
                        + b * (*q.offset(i + 1) as i32)
                        + c * (*q.offset(i + s) as i32)
                        + d * (*q.offset(i + s + 1) as i32)
                        + bias)
                        >> 6;
                    *o.offset(i) = if average {
                        ((*o.offset(i) as i32 + v + 1) >> 1) as u8
                    } else {
                        v as u8
                    };
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn blend(
        dst: *mut u8,
        a: *const u8,
        b: *const u8,
        s: isize,
        size: usize,
        w1: i32,
        w2: i32,
        scaled: bool,
    ) {
        unsafe {
            for y in 0..size as isize {
                for x in 0..size as isize {
                    let off = y * s + x;
                    let fa = *a.offset(off) as i32;
                    let fb = *b.offset(off) as i32;
                    let v = if scaled {
                        (w2 * fa + w1 * fb + 0x10) >> 5
                    } else {
                        (((w2 * fa) >> 9) + ((w1 * fb) >> 9) + 0x10) >> 5
                    };
                    *dst.offset(off) = v as u8;
                }
            }
        }
    }
}

// MARK: - Decoder

#[derive(Clone, Copy, Default)]
struct Slice {
    pic_type: i32,
    quant: i32,
    code_set: i32,
    start: usize,
    width: usize,
    height: usize,
    clock: i32,
}

const INTRA4: u16 = 1;
const INTRA16: u16 = 2;
const SKIP: u16 = 4;
const FORWARD: u16 = 8;
const BACKWARD: u16 = 16;
const WHOLE: u16 = 32;
const WIDE: u16 = 64;
const TALL: u16 = 128;
const QUARTERS: u16 = 256;
const DIRECT: u16 = 512;
const SEPARATE_DC: u16 = 1024;
const INTRA: u16 = INTRA4 | INTRA16;

mod mb_type {
    pub const INTRA: usize = 0;
    pub const INTRA16: usize = 1;
    pub const P16X16: usize = 2;
    pub const P8X8: usize = 3;
    pub const B_FORWARD: usize = 4;
    pub const B_BACKWARD: usize = 5;
    pub const SKIP: usize = 6;
    pub const B_DIRECT: usize = 7;
    pub const P16X8: usize = 8;
    pub const P8X16: usize = 9;
    pub const B_BIDIR: usize = 10;
    pub const P_MIX: usize = 11;
}

const TYPE_KINDS: [u16; 12] = [
    INTRA4,
    INTRA16 | SEPARATE_DC,
    WHOLE | FORWARD,
    QUARTERS | FORWARD,
    WHOLE | FORWARD,
    WHOLE | BACKWARD,
    SKIP,
    DIRECT | WHOLE,
    WIDE | FORWARD,
    TALL | FORWARD,
    WHOLE | FORWARD | BACKWARD,
    WHOLE | FORWARD | SEPARATE_DC,
];

const PART_WIDTH: [usize; 12] = [2, 2, 2, 1, 2, 2, 2, 2, 2, 1, 2, 2];
const PART_HEIGHT: [usize; 12] = [2, 2, 2, 1, 2, 2, 2, 2, 1, 2, 2, 2];
const VECTOR_COUNT: [usize; 12] = [0, 0, 1, 4, 1, 1, 0, 0, 2, 2, 2, 1];
const BLOCK_INDEX: [usize; 4] = [6, 7, 10, 11];

/// RealVideo 3.0 and 4.0 software video decoder.
pub struct RealVideo34Decoder {
    width: usize,
    height: usize,
    is_version3: bool,
    base_size: (usize, usize),
    sizes: Vec<(usize, usize)>,
    size_index_bits: usize,
    default_duration_ns: Option<i64>,

    mb_w: usize,
    mb_h: usize,
    mb_count: usize,
    buffer: PaddedBuffer,
    work: Option<PlanarFrame>,
    next: Option<PlanarFrame>,
    past: Option<PlanarFrame>,
    ref_count: usize,
    pending_ns: Option<i64>,
    output: Vec<VideoPicture>,

    slice: Slice,
    picture_type: i32,
    mb_x: usize,
    mb_y: usize,
    resync_x: usize,
    resync_y: usize,
    first_slice_line: bool,
    mbs_left: isize,
    skip_run: usize,
    decoded: Vec<bool>,

    last_clock: i32,
    next_clock: i32,
    last_reference_ns: i64,
    mv_weight1: i32,
    mv_weight2: i32,
    weight1: i32,
    weight2: i32,
    scaled_weight: bool,

    kinds: Vec<u16>,
    types: Vec<u8>,
    quants: Vec<u8>,
    cbp_luma: Vec<u16>,
    cbp_chroma: Vec<u8>,
    deblock_mask: Vec<u16>,
    vectors: [Vec<Mv>; 2],
    grid_stride: usize,
    next_kinds: Vec<u16>,
    next_vectors: Vec<Mv>,
    modes: Vec<i8>,
    mode_stride: usize,
    neighbours: [usize; 12],

    codes: &'static Rv34CodeSet,
    luma_table: usize,
    chroma_table: usize,
    is16: bool,
    dmv: [Mv; 4],

    coefficients: [i16; 16],
    dc_block: [i16; 16],
    scratch: [u8; 16 * 24],
    edge_buffer: Vec<u8>,
    blend_buffers: [Vec<u8>; 6],
}

impl RealVideo34Decoder {
    pub fn new(track: &Track) -> Option<Self> {
        let header = super::parse_header(track)?;
        Self::from_header(&header, track.default_duration_ns)
    }

    pub fn from_header(header: &RealVideoHeader, default_duration_ns: Option<i64>) -> Option<Self> {
        if (header.four_cc != "RV30" && header.four_cc != "RV40")
            || header.width <= 0
            || header.height <= 0
            || header.width > 4096
            || header.height > 4096
        {
            return None;
        }
        let is_version3 = header.four_cc == "RV30";
        let config = &header.config;
        let w = header.width as usize;
        let h = header.height as usize;
        let mut sizes = Vec::new();
        let mut max_index = 0usize;
        if is_version3 {
            if config.len() < 2 {
                return None;
            }
            max_index = (config[1] & 7) as usize;
            if max_index > 0 {
                for k in 1..=max_index {
                    if 7 + 2 * k < config.len() {
                        sizes.push(((config[6 + 2 * k] as usize) << 2, (config[7 + 2 * k] as usize) << 2));
                    }
                }
            }
        }
        let size_index_bits = (usize::BITS - max_index.max(1).leading_zeros()) as usize;
        let mut dec = Self {
            width: 0,
            height: 0,
            is_version3,
            base_size: (w, h),
            sizes,
            size_index_bits,
            default_duration_ns,
            mb_w: 0,
            mb_h: 0,
            mb_count: 0,
            buffer: PaddedBuffer::new(),
            work: None,
            next: None,
            past: None,
            ref_count: 0,
            pending_ns: None,
            output: Vec::new(),
            slice: Slice::default(),
            picture_type: 0,
            mb_x: 0,
            mb_y: 0,
            resync_x: 0,
            resync_y: 0,
            first_slice_line: true,
            mbs_left: 0,
            skip_run: 0,
            decoded: Vec::new(),
            last_clock: 0,
            next_clock: 0,
            last_reference_ns: 0,
            mv_weight1: 8192,
            mv_weight2: 8192,
            weight1: 8192,
            weight2: 8192,
            scaled_weight: false,
            kinds: Vec::new(),
            types: Vec::new(),
            quants: Vec::new(),
            cbp_luma: Vec::new(),
            cbp_chroma: Vec::new(),
            deblock_mask: Vec::new(),
            vectors: [Vec::new(), Vec::new()],
            grid_stride: 0,
            next_kinds: Vec::new(),
            next_vectors: Vec::new(),
            modes: Vec::new(),
            mode_stride: 0,
            neighbours: [0; 12],
            codes: &rv34_tables().intra_sets[0],
            luma_table: 0,
            chroma_table: 0,
            is16: false,
            dmv: [Mv::ZERO; 4],
            coefficients: [0; 16],
            dc_block: [0; 16],
            scratch: [0; 16 * 24],
            edge_buffer: Vec::new(),
            blend_buffers: Default::default(),
        };
        if !dec.configure(w, h) {
            return None;
        }
        Some(dec)
    }

    fn configure(&mut self, w: usize, h: usize) -> bool {
        if w == self.width && h == self.height && self.work.is_some() {
            return true;
        }
        if w == 0 || h == 0 || w > 4096 || h > 4096 {
            return false;
        }
        self.width = w;
        self.height = h;
        self.mb_w = w.div_ceil(16);
        self.mb_h = h.div_ceil(16);
        self.mb_count = self.mb_w * self.mb_h;
        let frame_w = self.mb_w * 16;
        let frame_h = self.mb_h * 16;
        let work = PlanarFrame::new(frame_w, frame_h);
        let ys = work.y.stride;
        let cs = work.cb.stride;
        self.work = Some(work);
        self.next = Some(PlanarFrame::new(frame_w, frame_h));
        self.past = Some(PlanarFrame::new(frame_w, frame_h));
        self.ref_count = 0;
        self.pending_ns = None;
        self.kinds = vec![0; self.mb_count];
        self.next_kinds = vec![0; self.mb_count];
        self.types = vec![0; self.mb_count];
        self.quants = vec![0; self.mb_count];
        self.cbp_chroma = vec![0; self.mb_count];
        self.cbp_luma = vec![0; self.mb_count];
        self.deblock_mask = vec![0; self.mb_count];
        self.decoded = vec![false; self.mb_count];
        self.grid_stride = 2 * self.mb_w + 2;
        let grid_len = self.grid_stride * (2 * self.mb_h + 2);
        self.vectors = [vec![Mv::ZERO; grid_len], vec![Mv::ZERO; grid_len]];
        self.next_vectors = vec![Mv::ZERO; grid_len];
        self.mode_stride = 4 * self.mb_w + 4;
        self.modes = vec![-1; self.mode_stride * 8];
        self.edge_buffer = vec![0; ys * 24];
        self.blend_buffers = [
            vec![0; ys * 16],
            vec![0; ys * 16],
            vec![0; cs * 8],
            vec![0; cs * 8],
            vec![0; cs * 8],
            vec![0; cs * 8],
        ];
        true
    }

    fn emit(&mut self, frame: &PlanarFrame, ns: i64) {
        self.output.push(frame.to_video_picture(
            self.width,
            self.height,
            ns,
            self.default_duration_ns,
        ));
    }

    fn slice_offset(b: &[u8], n: usize, count: usize, size: usize) -> usize {
        if n >= count {
            return size;
        }
        let marker = 1 + 8 * n;
        let at = marker + 4;
        let le = u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]) as usize;
        if b[marker] == 1 && b[marker + 1] == 0 && b[marker + 2] == 0 && b[marker + 3] == 0 {
            le
        } else {
            u32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]) as usize
        }
    }

    fn decode_frame(&mut self, b: &[u8], ns: i64) {
        if b.len() <= 1 {
            return;
        }
        let count = b[0] as usize + 1;
        let data_start = 1 + 8 * count;
        if data_start >= b.len() {
            return;
        }
        let size = b.len() - data_start;
        self.buffer.load(&b[data_start..]);
        let first = Self::slice_offset(b, 0, count, size);
        if first >= size {
            return;
        }
        let header = {
            let mut r = BitReader::new(&self.buffer, first, size);
            let Some(h) = self.parse_slice_header(&mut r) else { return };
            h
        };
        if header.start != 0 {
            return;
        }
        if header.pic_type == 3 && self.ref_count < 2 {
            return;
        }
        if header.pic_type == 2 && self.ref_count < 1 {
            return;
        }
        if (header.width != self.width || header.height != self.height)
            && (!self.configure(header.width, header.height) || header.pic_type != 0)
        {
            return;
        }
        self.start_picture(header);
        for i in 0..count {
            let offset = Self::slice_offset(b, i, count, size);
            let offset1 = Self::slice_offset(b, i + 1, count, size);
            if offset > offset1 || offset1 > size {
                break;
            }
            let mut length = offset1 - offset;
            let mut end = self.mb_count;
            if i + 1 < count {
                let offset2 = Self::slice_offset(b, i + 2, count, size);
                if offset2 < offset1 || offset2 > size {
                    break;
                }
                let mut probe = BitReader::new(&self.buffer, offset1, size);
                if let Some(following) = self.parse_slice_header(&mut probe) {
                    end = following.start;
                } else {
                    length = offset2 - offset;
                }
            }
            if self.decode_slice(offset, length, end) {
                break;
            }
        }
        self.finish_picture(ns);
    }

    fn parse_slice_header(&self, r: &mut BitReader<'_>) -> Option<Slice> {
        let mut s = Slice::default();
        let (w, h);
        if self.is_version3 {
            if r.read(3) != 0 {
                return None;
            }
            s.pic_type = r.read(2);
            if s.pic_type == 1 {
                s.pic_type = 0;
            }
            if r.read(1) != 0 {
                return None;
            }
            s.quant = r.read(5);
            r.skip(1);
            s.clock = r.read(13);
            let index = r.read(self.size_index_bits) as usize;
            if index > 0 {
                (w, h) = *self.sizes.get(index - 1)?;
            } else {
                (w, h) = self.base_size;
            }
        } else {
            if r.read(1) != 0 {
                return None;
            }
            s.pic_type = r.read(2);
            if s.pic_type == 1 {
                s.pic_type = 0;
            }
            s.quant = r.read(5);
            if r.read(2) != 0 {
                return None;
            }
            s.code_set = r.read(2);
            r.skip(1);
            s.clock = r.read(13);
            if s.pic_type == 0 || r.read(1) == 0 {
                w = self.dimension(r, RV40_WIDTHS)? as usize;
                h = self.dimension(r, RV40_HEIGHTS)? as usize;
            } else {
                w = self.width;
                h = self.height;
            }
        }
        if w == 0 || h == 0 || w > 4096 || h > 4096 {
            return None;
        }
        s.width = w;
        s.height = h;
        let blocks = ((w + 15) >> 4) * ((h + 15) >> 4);
        const LIMITS: [usize; 6] = [0x2F, 0x62, 0x18B, 0x62F, 0x18BF, 0x23FF];
        const BITS: [usize; 6] = [6, 7, 9, 11, 13, 14];
        let mut k = 0;
        while k < 5 && LIMITS[k] < blocks - 1 {
            k += 1;
        }
        s.start = r.read(BITS[k]) as usize;
        if self.is_version3 {
            r.skip(1);
        }
        if r.overrun() || s.start >= blocks {
            return None;
        }
        Some(s)
    }

    fn dimension(&self, r: &mut BitReader<'_>, table: &[i32]) -> Option<i32> {
        let mut value = table[r.read(3) as usize];
        if value < 0 {
            value = table[(r.read(1) - value) as usize];
        }
        if value == 0 {
            loop {
                if r.bits_left() < 8 {
                    return None;
                }
                let t = r.read(8);
                value += t << 2;
                if t != 0xFF {
                    break;
                }
            }
        }
        Some(value)
    }

    fn start_picture(&mut self, header: Slice) {
        self.picture_type = header.pic_type;
        self.kinds.fill(0);
        self.types.fill(0);
        self.cbp_luma.fill(0);
        self.cbp_chroma.fill(0);
        self.deblock_mask.fill(0);
        self.quants.fill(0);
        self.decoded.fill(false);
        self.vectors[0].fill(Mv::ZERO);
        self.vectors[1].fill(Mv::ZERO);
        if self.picture_type != 3 {
            self.last_clock = self.next_clock;
            self.next_clock = header.clock;
        } else {
            let distance = |a: i32, b: i32| -> i32 { (a - b + 8192) & 0x1FFF };
            let reference = distance(self.next_clock, self.last_clock);
            let d0 = distance(header.clock, self.last_clock);
            let d1 = distance(self.next_clock, header.clock);
            if reference == 0 {
                self.mv_weight1 = 8192;
                self.mv_weight2 = 8192;
                self.weight1 = 8192;
                self.weight2 = 8192;
                self.scaled_weight = false;
            } else {
                self.mv_weight1 = (d0 << 14) / reference;
                self.mv_weight2 = (d1 << 14) / reference;
                if ((self.mv_weight1 | self.mv_weight2) & 511) != 0 {
                    self.weight1 = self.mv_weight1;
                    self.weight2 = self.mv_weight2;
                    self.scaled_weight = false;
                } else {
                    self.weight1 = self.mv_weight1 >> 9;
                    self.weight2 = self.mv_weight2 >> 9;
                    self.scaled_weight = true;
                }
            }
        }
        self.slice = header;
        self.mb_x = 0;
        self.mb_y = 0;
    }

    fn finish_picture(&mut self, packet_ns: i64) {
        if self.work.is_none() {
            return;
        }
        if self.ref_count > 0
            && let (Some(ref_frame), Some(target)) = (self.next.as_ref(), self.work.as_mut())
        {
            for mb in 0..self.mb_count {
                if !self.decoded[mb] {
                    copy_macroblock(mb, self.mb_w, ref_frame, target);
                }
            }
        }
        if self.mb_h > 0 {
            self.deblock_row(self.mb_h - 1);
        }
        let mut target = self.work.take().unwrap();
        target.extend_edges(self.mb_w * 16, self.mb_h * 16);
        if self.picture_type == 3 {
            let back = ((self.next_clock - self.slice.clock) & 0x1FFF) as i64;
            self.emit(&target, self.last_reference_ns - back * 1_000_000);
            self.work = Some(target);
            return;
        }
        if let (Some(p_ns), Some(next_frame)) = (self.pending_ns, self.next.as_ref()) {
            let pic = next_frame.to_video_picture(
                self.width,
                self.height,
                p_ns,
                self.default_duration_ns,
            );
            self.output.push(pic);
        }
        self.pending_ns = Some(packet_ns);
        self.last_reference_ns = packet_ns;
        let freed = self.past.take();
        self.past = self.next.take();
        self.next = Some(target);
        self.work = freed;
        self.ref_count = (self.ref_count + 1).min(2);
        std::mem::swap(&mut self.next_kinds, &mut self.kinds);
        std::mem::swap(&mut self.next_vectors, &mut self.vectors[0]);
    }

    fn decode_slice(&mut self, offset: usize, length: usize, end: usize) -> bool {
        let buf = std::mem::replace(&mut self.buffer, PaddedBuffer::new());
        let res = self.decode_slice_inner(&buf, offset, length, end);
        self.buffer = buf;
        res
    }

    fn decode_slice_inner(&mut self, buf: &PaddedBuffer, offset: usize, length: usize, end: usize) -> bool {
        let mut r = BitReader::new(buf, offset, offset + length);
        let Some(header) = self.parse_slice_header(&mut r) else { return false };
        if header.pic_type != self.picture_type
            || header.width != self.width
            || header.height != self.height
        {
            return false;
        }
        self.slice = header;
        self.mbs_left = end as isize - header.start as isize;
        self.skip_run = 0;
        if header.start != self.mb_y * self.mb_w + self.mb_x {
            self.mb_x = header.start % self.mb_w;
            self.mb_y = header.start / self.mb_w;
        }
        self.modes.fill(-1);
        self.first_slice_line = true;
        self.resync_x = self.mb_x;
        self.resync_y = self.mb_y;
        while !self.slice_ended(&r) {
            let ok = if self.picture_type == 0 {
                self.decode_intra_macroblock(&mut r)
            } else {
                self.decode_inter_macroblock(&mut r)
            };
            if !ok || r.overrun() {
                return false;
            }
            self.decoded[self.mb_y * self.mb_w + self.mb_x] = true;
            self.mb_x += 1;
            if self.mb_x == self.mb_w {
                self.mb_x = 0;
                self.mb_y += 1;
                let row_len = 4 * self.mode_stride;
                for i in 0..row_len {
                    self.modes[i] = self.modes[row_len + i];
                    self.modes[row_len + i] = -1;
                }
                if self.mb_y >= 2 {
                    self.deblock_row(self.mb_y - 2);
                }
            }
            if self.mb_x == self.resync_x {
                self.first_slice_line = false;
            }
            self.mbs_left -= 1;
        }
        self.mb_y == self.mb_h
    }

    fn slice_ended(&self, r: &BitReader<'_>) -> bool {
        if self.mb_y >= self.mb_h || self.mbs_left <= 0 {
            return true;
        }
        if self.skip_run > 1 {
            return false;
        }
        let bits = r.bits_left();
        bits <= 0 || (bits < 8 && r.peek(bits as usize) == 0)
    }

    fn set_neighbours(&mut self) {
        let mb = self.mb_y * self.mb_w + self.mb_x;
        self.neighbours = [0; 12];
        for &i in &BLOCK_INDEX {
            self.neighbours[i] = 1;
        }
        let distance =
            (self.mb_x as isize - self.resync_x as isize) + (self.mb_y as isize - self.resync_y as isize) * self.mb_w as isize;
        if self.mb_x > 0 && distance > 0 {
            self.neighbours[5] = self.kinds[mb - 1] as usize;
            self.neighbours[9] = self.neighbours[5];
        }
        if distance >= self.mb_w as isize {
            self.neighbours[2] = self.kinds[mb - self.mb_w] as usize;
            self.neighbours[3] = self.neighbours[2];
        }
        if self.mb_x + 1 < self.mb_w && distance >= self.mb_w as isize - 1 {
            self.neighbours[4] = self.kinds[mb - self.mb_w + 1] as usize;
        }
        if self.mb_x > 0 && distance > self.mb_w as isize {
            self.neighbours[1] = self.kinds[mb - self.mb_w - 1] as usize;
        }
    }

    #[inline]
    fn mode_base(&self) -> usize {
        4 * self.mode_stride + 4 * self.mb_x + 4
    }

    fn fill_modes(&mut self, v: i8) {
        let base = self.mode_base();
        for j in 0..4 {
            for i in 0..4 {
                self.modes[base + j * self.mode_stride + i] = v;
            }
        }
    }

    fn decode_intra_macroblock(&mut self, r: &mut BitReader<'_>) -> bool {
        let mb = self.mb_y * self.mb_w + self.mb_x;
        self.set_neighbours();
        self.is16 = r.read(1) == 1;
        if self.is16 {
            self.kinds[mb] = INTRA16 | SEPARATE_DC;
            self.types[mb] = mb_type::INTRA16 as u8;
            let m = r.read(2) as i8;
            self.fill_modes(m);
            self.luma_table = 2;
        } else {
            if !self.is_version3 {
                r.skip(1);
            }
            self.kinds[mb] = INTRA4;
            self.types[mb] = mb_type::INTRA as u8;
            if !self.read_modes(r) {
                return false;
            }
            self.luma_table = 1;
        }
        self.chroma_table = 0;
        self.codes = choose_code_set(self.slice.quant, self.slice.code_set, false);
        let Some(cbp) = self.read_coded_pattern(r, if self.is16 { 1 } else { 0 }) else {
            return false;
        };
        self.cbp_luma[mb] = (cbp & 0xFFFF) as u16;
        self.cbp_chroma[mb] = ((cbp >> 16) & 0xFF) as u8;
        self.deblock_mask[mb] = 0xFFFF;
        self.quants[mb] = self.slice.quant as u8;
        if self.is16 {
            self.intra16(r, cbp)
        } else {
            self.intra4(r, cbp)
        }
    }

    fn decode_inter_macroblock(&mut self, r: &mut BitReader<'_>) -> bool {
        let mb = self.mb_y * self.mb_w + self.mb_x;
        self.set_neighbours();
        let Some(mtype) = self.read_macroblock_type(r) else { return false };
        self.kinds[mb] = TYPE_KINDS[mtype];
        let mut stored = mtype;
        if mtype == mb_type::SKIP {
            stored = if self.picture_type == 2 { mb_type::P16X16 } else { mb_type::B_DIRECT };
        }
        self.types[mb] = stored as u8;
        self.is16 = (self.kinds[mb] & INTRA16) != 0;
        if !self.motion(r, mtype) {
            return false;
        }
        let mut cbp = 0i32;
        if mtype == mb_type::SKIP {
            self.fill_modes(0);
        } else {
            self.chroma_table = 1;
            self.luma_table = 0;
            if (self.kinds[mb] & INTRA) != 0 {
                if self.is16 {
                    let m = r.read(2) as i8;
                    self.fill_modes(m);
                    self.luma_table = 2;
                } else {
                    if !self.read_modes(r) {
                        return false;
                    }
                    self.luma_table = 1;
                }
                self.chroma_table = 0;
                self.codes = choose_code_set(self.slice.quant, self.slice.code_set, false);
            } else {
                self.fill_modes(0);
                self.codes = choose_code_set(self.slice.quant, self.slice.code_set, true);
                if mtype == mb_type::P_MIX {
                    self.is16 = true;
                    self.chroma_table = 1;
                    self.luma_table = 2;
                    self.codes = choose_code_set(self.slice.quant, self.slice.code_set, false);
                }
            }
            let Some(c) = self.read_coded_pattern(r, if self.is16 { 1 } else { 0 }) else {
                return false;
            };
            cbp = c;
        }
        self.cbp_luma[mb] = (cbp & 0xFFFF) as u16;
        self.cbp_chroma[mb] = ((cbp >> 16) & 0xFF) as u8;
        self.deblock_mask[mb] = self.motion_edges() | self.cbp_luma[mb];
        self.quants[mb] = self.slice.quant as u8;
        if (self.kinds[mb] & INTRA) != 0 {
            if self.is16 {
                self.intra16(r, cbp)
            } else {
                self.intra4(r, cbp)
            }
        } else {
            self.inter_residual(r, cbp)
        }
    }

    fn read_macroblock_type(&mut self, r: &mut BitReader<'_>) -> Option<usize> {
        if self.is_version3 {
            let mut code = r.interleaved_golomb()?;
            if code > 11 {
                return None;
            }
            if code > 5 {
                code -= 6;
            }
            const P: [i32; 6] = [
                mb_type::SKIP as i32,
                mb_type::P16X16 as i32,
                mb_type::P8X8 as i32,
                -1,
                mb_type::INTRA as i32,
                mb_type::INTRA16 as i32,
            ];
            const B: [i32; 6] = [
                mb_type::SKIP as i32,
                mb_type::B_DIRECT as i32,
                mb_type::B_FORWARD as i32,
                mb_type::B_BACKWARD as i32,
                mb_type::INTRA as i32,
                mb_type::INTRA16 as i32,
            ];
            let t = if self.picture_type == 3 { B[code as usize] } else { P[code as usize] };
            return (t >= 0).then_some(t as usize);
        }
        if self.skip_run == 0 {
            let run = r.interleaved_golomb()?;
            if run < 0 || run as usize + 1 > self.mb_count {
                return None;
            }
            self.skip_run = run as usize + 1;
        }
        self.skip_run -= 1;
        if self.skip_run > 0 {
            return Some(mb_type::SKIP);
        }
        let mb = self.mb_y * self.mb_w + self.mb_x;
        let mut previous = 0usize;
        if self.neighbours[2] != 0 {
            let mut counts = [0i32; 12];
            if self.neighbours[5] != 0 {
                counts[self.types[mb - 1] as usize] += 1;
            }
            counts[self.types[mb - self.mb_w] as usize] += 1;
            if self.neighbours[4] != 0 {
                counts[self.types[mb - self.mb_w + 1] as usize] += 1;
            }
            if self.neighbours[1] != 0 {
                counts[self.types[mb - self.mb_w - 1] as usize] += 1;
            }
            let mut best = 0;
            for (i, &cnt) in counts.iter().enumerate() {
                if cnt > best {
                    best = cnt;
                    previous = i;
                    if best > 1 {
                        break;
                    }
                }
            }
        } else if self.neighbours[5] != 0 {
            previous = self.types[mb - 1] as usize;
        }
        let cache = rv34_tables();
        let table = if self.picture_type == 2 {
            &cache.p_types[RV40_P_TYPE_CONTEXT[previous] as usize]
        } else {
            &cache.b_types[RV40_B_TYPE_CONTEXT[previous] as usize]
        };
        let mut q = table.read(r)?;
        if q == 255 {
            let again = table.read(r)?;
            if again == 255 {
                return None;
            }
            q = again;
        }
        (0..12).contains(&q).then_some(q as usize)
    }

    fn read_modes(&mut self, r: &mut BitReader<'_>) -> bool {
        let base = self.mode_base();
        let s = self.mode_stride;
        if self.is_version3 {
            for row in 0..4 {
                for pair in 0..2 {
                    let Some(golomb) = r.interleaved_golomb() else { return false };
                    if !(0..=80).contains(&golomb) {
                        return false;
                    }
                    let code = (golomb as usize) << 1;
                    for k in 0..2 {
                        let at = base + row * s + pair * 2 + k;
                        let above = (self.modes[at - s] as i32 + 1) as usize;
                        let left = (self.modes[at - 1] as i32 + 1) as usize;
                        let mode = RV30_MODE_FROM_CONTEXT
                            [above * 90 + left * 9 + RV30_MODE_CODE[code + k] as usize];
                        if mode == 9 {
                            return false;
                        }
                        self.modes[at] = mode as i8;
                    }
                }
            }
            return true;
        }
        let cache = rv34_tables();
        for row in 0..4 {
            let row_base = base + row * s;
            if row == 0 && self.first_slice_line {
                let Some(pattern) = cache.top_modes.read(r) else { return false };
                self.modes[row_base] = ((pattern >> 2) & 2) as i8;
                self.modes[row_base + 1] = ((pattern >> 1) & 2) as i8;
                self.modes[row_base + 2] = (pattern & 2) as i8;
                self.modes[row_base + 3] = ((pattern << 1) & 2) as i8;
                continue;
            }
            let mut j = 0;
            while j < 4 {
                let at = row_base + j;
                let a = self.modes[at - s + 1] as i32;
                let b = self.modes[at - s] as i32;
                let c = self.modes[at - 1] as i32;
                let key = a + b * 16 + c * 256;
                if j < 3
                    && let Some(k) = RV40_MODE_PATTERNS.iter().position(|&p| p == key)
                {
                    let Some(pair) = cache.pair_modes[k].read(r) else { return false };
                    self.modes[at] = (pair >> 4) as i8;
                    self.modes[at + 1] = (pair & 0xF) as i8;
                    j += 2;
                    continue;
                }
                let mut v = 0i32;
                if b != -1 && c != -1 {
                    let Some(ref table) = cache.single_modes[(b + c * 10) as usize] else {
                        return false;
                    };
                    let Some(m) = table.read(r) else { return false };
                    v = m;
                } else {
                    match c {
                        -1 => {
                            if b < 2 {
                                v = r.read(1) ^ 1;
                            }
                        }
                        0 | 2 => v = (r.read(1) ^ 1) << 1,
                        _ => {}
                    }
                }
                self.modes[at] = v as i8;
                j += 1;
            }
        }
        true
    }

    fn read_coded_pattern(&self, r: &mut BitReader<'_>, table: usize) -> Option<i32> {
        let code = self.codes.pattern.get(table)?.read(r)?;
        let pattern = (code & 0xF) as usize;
        let fields = code >> 4;
        const ONES: [usize; 16] = [0, 0, 0, 1, 0, 1, 1, 2, 0, 1, 1, 2, 1, 2, 2, 3];
        let ones = ONES[pattern];
        let mut cbp = 0i32;
        const SHIFTS: [i32; 4] = [0, 2, 8, 10];
        let mut mask = 8usize;
        let mut k = 0usize;
        while mask > 0 {
            if (pattern & mask) != 0 {
                let v = self.codes.groups[table][ones].read(r)?;
                cbp |= v << SHIFTS[k];
            }
            mask >>= 1;
            k += 1;
        }
        for i in 0..4 {
            let t = (fields >> (6 - 2 * i)) & 3;
            if t == 1 {
                cbp |= (if r.read(1) == 1 { 0x01_0000 } else { 0x10_0000 }) << i;
            }
            if t == 2 {
                cbp |= 0x11_0000 << i;
            }
        }
        Some(cbp)
    }

    #[inline]
    fn coefficient(&mut self, r: &mut BitReader<'_>, at: usize, level: i32, escape: i32, q: i32) -> bool {
        if level == 0 {
            return true;
        }
        let mut v = level;
        if v == escape {
            let Some(mut c) = self.codes.coefficient.read(r) else { return false };
            if c > 23 {
                c -= 23;
                c = 22 + ((1 << c) | r.read(c as usize));
            }
            v = c + escape;
        }
        if r.read(1) == 1 {
            v = -v;
        }
        self.coefficients[at] = ((v * q + 8) >> 4) as i16;
        true
    }

    #[inline]
    fn group(&mut self, r: &mut BitReader<'_>, base: usize, flags: i32, swapped: bool, q: i32) -> bool {
        let s1 = if swapped { 4 } else { 1 };
        let s2 = if swapped { 1 } else { 4 };
        self.coefficient(r, base, flags >> 6, 3, q)
            && self.coefficient(r, base + s1, (flags >> 4) & 3, 2, q)
            && self.coefficient(r, base + s2, (flags >> 2) & 3, 2, q)
            && self.coefficient(r, base + 5, flags & 3, 2, q)
    }

    fn read_block(
        &mut self,
        r: &mut BitReader<'_>,
        first: usize,
        other: usize,
        q_dc: i32,
        q_ac1: i32,
        q_ac2: i32,
    ) -> Option<bool> {
        let mut flags = self.codes.first.get(first)?.read(r)?;
        let pattern = flags & 7;
        flags >>= 3;
        if (flags & 0x3F) != 0 {
            if !self.coefficient(r, 0, flags >> 6, 3, q_dc)
                || !self.coefficient(r, 1, (flags >> 4) & 3, 2, q_ac1)
                || !self.coefficient(r, 4, (flags >> 2) & 3, 2, q_ac1)
                || !self.coefficient(r, 5, flags & 3, 2, q_ac2)
            {
                return None;
            }
        } else {
            if !self.coefficient(r, 0, flags >> 6, 3, q_dc) {
                return None;
            }
            if pattern == 0 {
                return Some(false);
            }
        }
        if (pattern & 4) != 0 {
            let f = self.codes.second[other].read(r)?;
            if !self.group(r, 2, f, false, q_ac2) {
                return None;
            }
        }
        if (pattern & 2) != 0 {
            let f = self.codes.second[other].read(r)?;
            if !self.group(r, 8, f, true, q_ac2) {
                return None;
            }
        }
        if (pattern & 1) != 0 {
            let f = self.codes.third[other].read(r)?;
            if !self.group(r, 10, f, false, q_ac2) {
                return None;
            }
        }
        Some(true)
    }

    #[allow(clippy::too_many_arguments)]
    fn residual_block(
        &mut self,
        r: &mut BitReader<'_>,
        dst: *mut u8,
        stride: isize,
        first: usize,
        other: usize,
        q_dc: i32,
        q_ac: i32,
    ) -> bool {
        self.coefficients.fill(0);
        let Some(has_ac) = self.read_block(r, first, other, q_dc, q_ac, q_ac) else {
            return false;
        };
        if has_ac {
            dsp::add_transform(dst, stride, &mut self.coefficients);
        } else {
            dsp::add_dc(dst, stride, self.coefficients[0] as i32);
        }
        true
    }

    #[inline]
    fn luma_quant(&self) -> i32 {
        RV34_QUANT_SCALE[self.slice.quant as usize]
    }

    #[inline]
    fn chroma_dc_quant(&self) -> i32 {
        RV34_QUANT_SCALE[RV34_CHROMA_QUANT[32 + self.slice.quant as usize] as usize]
    }

    #[inline]
    fn chroma_ac_quant(&self) -> i32 {
        RV34_QUANT_SCALE[RV34_CHROMA_QUANT[self.slice.quant as usize] as usize]
    }

    #[inline]
    fn luma_dc_quant(&self, intra: bool) -> i32 {
        let idx = if self.is_version3 {
            RV30_LUMA_DC_QUANT[self.slice.quant as usize] as usize
        } else {
            RV40_LUMA_DC_QUANT[(if intra { 0 } else { 32 }) + self.slice.quant as usize] as usize
        };
        RV34_QUANT_SCALE[idx]
    }

    fn intra4(&mut self, r: &mut BitReader<'_>, code: i32) -> bool {
        let mut cbp = code;
        let mut avail = [false; 48];
        if self.neighbours[1] != 0 { avail[0] = true; }
        if self.neighbours[2] != 0 { avail[1] = true; avail[2] = true; }
        if self.neighbours[3] != 0 { avail[3] = true; avail[4] = true; }
        if self.neighbours[4] != 0 { avail[5] = true; }
        if self.neighbours[5] != 0 { avail[8] = true; avail[16] = true; }
        if self.neighbours[9] != 0 { avail[24] = true; avail[32] = true; }
        let base = self.mode_base();
        let q = self.luma_quant();
        let ys = self.work.as_ref().unwrap().y.stride as isize;
        let mb_x = self.mb_x;
        let mb_y = self.mb_y;
        let mode_stride = self.mode_stride;
        let luma_table = self.luma_table;
        for j in 0..4 {
            for i in 0..4 {
                let idx = 9 + j * 8 + i;
                let dst = self.work.as_mut().unwrap().y.mut_ptr((mb_x * 16 + 4 * i) as isize, (mb_y * 16 + 4 * j) as isize);
                let m = self.modes[base + j * mode_stride + i] as i32;
                dsp::predict4(dst, ys, m, avail[idx - 8], avail[idx - 1], avail[idx + 7], avail[idx - 7]);
                avail[idx] = true;
                if (cbp & 1) != 0 && !self.residual_block(r, dst, ys, luma_table, 0, q, q) {
                    return false;
                }
                cbp >>= 1;
            }
        }
        let q_dc = self.chroma_dc_quant();
        let q_ac = self.chroma_ac_quant();
        let chroma_table = self.chroma_table;
        for is_cr in [false, true] {
            let cs = self.work.as_ref().unwrap().cb.stride as isize;
            let mut cache = self.neighbours;
            for &i in &BLOCK_INDEX {
                cache[i] = 0;
            }
            for j in 0..2 {
                for i in 0..2 {
                    let at = 6 + j * 4 + i;
                    let m = self.modes[base + i * 2 + j * 2 * mode_stride] as i32;
                    let dst = {
                        let f = self.work.as_mut().unwrap();
                        let p = if is_cr { &mut f.cr } else { &mut f.cb };
                        p.mut_ptr((mb_x * 8 + 4 * i) as isize, (mb_y * 8 + 4 * j) as isize)
                    };
                    dsp::predict4(
                        dst,
                        cs,
                        m,
                        cache[at - 4] != 0,
                        cache[at - 1] != 0,
                        i == 0 && j == 0,
                        cache[at - 3] != 0,
                    );
                    cache[at] = 1;
                    if (cbp & 1) != 0 && !self.residual_block(r, dst, cs, chroma_table, 1, q_dc, q_ac) {
                        return false;
                    }
                    cbp >>= 1;
                }
            }
        }
        true
    }

    fn intra16(&mut self, r: &mut BitReader<'_>, code: i32) -> bool {
        let up = self.neighbours[2] != 0;
        let left = self.neighbours[5] != 0;
        let mode = self.modes[self.mode_base()] as i32;
        let mb_x = self.mb_x;
        let mb_y = self.mb_y;
        {
            let f = self.work.as_mut().unwrap();
            let ys = f.y.stride as isize;
            dsp::predict_block(f.y.mut_ptr(mb_x as isize * 16, mb_y as isize * 16), ys, 16, mode, up, left);
        }
        let dc_q = self.luma_dc_quant(true);
        if !self.luma_with_dc_block(r, code, dc_q) {
            return false;
        }
        let mut cbp = code >> 16;
        let q_dc = self.chroma_dc_quant();
        let q_ac = self.chroma_ac_quant();
        let chroma_table = self.chroma_table;
        for is_cr in [false, true] {
            let cs = self.work.as_ref().unwrap().cb.stride as isize;
            let base_ptr = {
                let f = self.work.as_mut().unwrap();
                let p = if is_cr { &mut f.cr } else { &mut f.cb };
                p.mut_ptr(mb_x as isize * 8, mb_y as isize * 8)
            };
            dsp::predict_block(base_ptr, cs, 8, mode, up, left);
            for i in 0..4 {
                if (cbp & 1) != 0 {
                    let dst = {
                        let f = self.work.as_mut().unwrap();
                        let p = if is_cr { &mut f.cr } else { &mut f.cb };
                        p.mut_ptr((mb_x * 8 + (i & 1) * 4) as isize, (mb_y * 8 + (i >> 1) * 4) as isize)
                    };
                    if !self.residual_block(r, dst, cs, chroma_table, 1, q_dc, q_ac) {
                        return false;
                    }
                }
                cbp >>= 1;
            }
        }
        true
    }

    fn luma_with_dc_block(&mut self, r: &mut BitReader<'_>, code: i32, dc_quant: i32) -> bool {
        let q = self.luma_quant();
        self.coefficients.fill(0);
        let Some(full) = self.read_block(r, 3, 0, dc_quant, dc_quant, q) else {
            return false;
        };
        self.dc_block = self.coefficients;
        if full {
            dsp::dc_block_transform(&mut self.dc_block);
        } else {
            dsp::dc_block_dc_only(&mut self.dc_block);
        }
        let mut cbp = code;
        let ys = self.work.as_ref().unwrap().y.stride as isize;
        let mb_x = self.mb_x;
        let mb_y = self.mb_y;
        let luma_table = self.luma_table;
        for j in 0..4 {
            for i in 0..4 {
                let dc = self.dc_block[i + j * 4];
                let dst = self.work.as_mut().unwrap().y.mut_ptr((mb_x * 16 + 4 * i) as isize, (mb_y * 16 + 4 * j) as isize);
                let mut has_ac = false;
                if (cbp & 1) != 0 {
                    self.coefficients.fill(0);
                    let Some(h) = self.read_block(r, luma_table, 0, q, q, q) else {
                        return false;
                    };
                    has_ac = h;
                }
                if has_ac {
                    self.coefficients[0] = dc;
                    dsp::add_transform(dst, ys, &mut self.coefficients);
                } else {
                    dsp::add_dc(dst, ys, dc as i32);
                }
                cbp >>= 1;
            }
        }
        true
    }

    fn inter_residual(&mut self, r: &mut BitReader<'_>, code: i32) -> bool {
        let mut cbp = code;
        let ys = self.work.as_ref().unwrap().y.stride as isize;
        if self.is16 {
            let dc_q = self.luma_dc_quant(false);
            if !self.luma_with_dc_block(r, cbp, dc_q) {
                return false;
            }
            cbp >>= 16;
            self.codes = choose_code_set(self.slice.quant, self.slice.code_set, true);
        } else {
            let q = self.luma_quant();
            let mb_x = self.mb_x;
            let mb_y = self.mb_y;
            let luma_table = self.luma_table;
            for j in 0..4 {
                for i in 0..4 {
                    if (cbp & 1) != 0 {
                        let dst = self.work.as_mut().unwrap().y.mut_ptr((mb_x * 16 + 4 * i) as isize, (mb_y * 16 + 4 * j) as isize);
                        if !self.residual_block(r, dst, ys, luma_table, 0, q, q) {
                            return false;
                        }
                    }
                    cbp >>= 1;
                }
            }
        }
        let q_dc = self.chroma_dc_quant();
        let q_ac = self.chroma_ac_quant();
        let chroma_table = self.chroma_table;
        let mb_x = self.mb_x;
        let mb_y = self.mb_y;
        for is_cr in [false, true] {
            let cs = self.work.as_ref().unwrap().cb.stride as isize;
            for i in 0..4 {
                if (cbp & 1) != 0 {
                    let dst = {
                        let f = self.work.as_mut().unwrap();
                        let p = if is_cr { &mut f.cr } else { &mut f.cb };
                        p.mut_ptr((mb_x * 8 + (i & 1) * 4) as isize, (mb_y * 8 + (i >> 1) * 4) as isize)
                    };
                    if !self.residual_block(r, dst, cs, chroma_table, 1, q_dc, q_ac) {
                        return false;
                    }
                }
                cbp >>= 1;
            }
        }
        true
    }

    #[inline]
    fn grid(&self, k: usize) -> usize {
        (2 * self.mb_y + (k >> 1) + 1) * self.grid_stride + 2 * self.mb_x + (k & 1) + 1
    }

    fn zero_vectors(&mut self, dir: usize) {
        for k in 0..4 {
            let idx = self.grid(k);
            self.vectors[dir][idx] = Mv::ZERO;
        }
    }

    #[inline]
    fn median(a: i32, b: i32, c: i32) -> i32 {
        a.min(b).max(a.max(b).min(c))
    }

    fn predict_p(&mut self, mtype: usize, sub: usize, d: usize) {
        let pos = self.grid(sub);
        let a0 = BLOCK_INDEX[sub];
        let mut c_offset = PART_WIDTH[mtype] as isize;
        if sub == 3 {
            c_offset = -1;
        }
        let v = &self.vectors[0];
        let gs = self.grid_stride as isize;
        let a = if self.neighbours[a0 - 1] != 0 { v[pos - 1] } else { Mv::ZERO };
        let b = if self.neighbours[a0 - 4] != 0 { v[pos - self.grid_stride] } else { a };
        let c = if self.neighbours[(a0 as isize + c_offset - 4) as usize] == 0 {
            if self.neighbours[a0 - 4] != 0 && (self.neighbours[a0 - 1] != 0 || self.is_version3) {
                v[pos - self.grid_stride - 1]
            } else {
                a
            }
        } else {
            v[(pos as isize - gs + c_offset) as usize]
        };
        let m = Mv {
            x: Self::median(a.x, b.x, c.x).wrapping_add(self.dmv[d].x),
            y: Self::median(a.y, b.y, c.y).wrapping_add(self.dmv[d].y),
        };
        for j in 0..PART_HEIGHT[mtype] {
            for i in 0..PART_WIDTH[mtype] {
                self.vectors[0][pos + i + j * self.grid_stride] = m;
            }
        }
    }

    fn predict_b(&mut self, mtype: usize, dir: usize) {
        let mb = self.mb_y * self.mb_w + self.mb_x;
        let pos = self.grid(0);
        let mask = if dir == 1 { BACKWARD } else { FORWARD } as usize;
        let current = self.kinds[mb] as usize;
        let v = &self.vectors[dir];
        let mut a = Mv::ZERO;
        let mut b = Mv::ZERO;
        let mut c = Mv::ZERO;
        let mut have = 0;
        if (self.neighbours[5] & current & mask) != 0 {
            a = v[pos - 1];
            have += 1;
        }
        if (self.neighbours[2] & current & mask) != 0 {
            b = v[pos - self.grid_stride];
            have += 1;
        }
        if self.neighbours[2] != 0 && (self.neighbours[4] & current & mask) != 0 {
            c = v[pos - self.grid_stride + 2];
            have += 1;
        } else if self.mb_x + 1 == self.mb_w && (self.neighbours[1] & current & mask) != 0 {
            c = v[pos - self.grid_stride - 1];
            have += 1;
        }
        let mut m = if have != 3 {
            let sum = Mv {
                x: a.x.wrapping_add(b.x).wrapping_add(c.x),
                y: a.y.wrapping_add(b.y).wrapping_add(c.y),
            };
            if have == 2 {
                Mv { x: sum.x / 2, y: sum.y / 2 }
            } else {
                sum
            }
        } else {
            Mv {
                x: Self::median(a.x, b.x, c.x),
                y: Self::median(a.y, b.y, c.y),
            }
        };
        m.x = m.x.wrapping_add(self.dmv[dir].x);
        m.y = m.y.wrapping_add(self.dmv[dir].y);
        for j in 0..2 {
            for i in 0..2 {
                self.vectors[dir][pos + i + j * self.grid_stride] = m;
            }
        }
        if mtype == mb_type::B_FORWARD || mtype == mb_type::B_BACKWARD {
            self.zero_vectors(1 - dir);
        }
    }

    fn predict_version3_b(&mut self) {
        let pos = self.grid(0);
        let v = &self.vectors[0];
        let a = if self.neighbours[5] != 0 { v[pos - 1] } else { Mv::ZERO };
        let b = if self.neighbours[2] != 0 { v[pos - self.grid_stride] } else { a };
        let c = if self.neighbours[4] == 0 {
            if self.neighbours[2] != 0 && self.neighbours[5] != 0 {
                v[pos - self.grid_stride - 1]
            } else {
                a
            }
        } else {
            v[pos - self.grid_stride + 2]
        };
        let m = Mv {
            x: Self::median(a.x, b.x, c.x).wrapping_add(self.dmv[0].x),
            y: Self::median(a.y, b.y, c.y).wrapping_add(self.dmv[0].y),
        };
        for d in 0..2 {
            for j in 0..2 {
                for i in 0..2 {
                    self.vectors[d][pos + i + j * self.grid_stride] = m;
                }
            }
        }
    }

    fn motion(&mut self, r: &mut BitReader<'_>, mtype: usize) -> bool {
        self.dmv = [Mv::ZERO; 4];
        for i in 0..VECTOR_COUNT[mtype] {
            let Some(x) = r.interleaved_signed_golomb() else { return false };
            let Some(y) = r.interleaved_signed_golomb() else { return false };
            self.dmv[i] = Mv { x, y };
        }
        match mtype {
            mb_type::INTRA | mb_type::INTRA16 => self.zero_vectors(0),
            mb_type::SKIP if self.picture_type == 2 => {
                self.zero_vectors(0);
                self.compensate(0, 0, 0, 2, 2, 0, false, false);
            }
            mb_type::SKIP | mb_type::B_DIRECT => self.direct(),
            mb_type::P16X16 | mb_type::P_MIX => {
                self.predict_p(mtype, 0, 0);
                self.compensate(0, 0, 0, 2, 2, 0, false, false);
            }
            mb_type::B_FORWARD | mb_type::B_BACKWARD => {
                let dir = usize::from(mtype == mb_type::B_BACKWARD);
                self.dmv[1] = self.dmv[0];
                if self.is_version3 {
                    self.predict_version3_b();
                } else {
                    self.predict_b(mtype, dir);
                }
                self.compensate(0, 0, 0, 2, 2, dir, false, false);
            }
            mb_type::P16X8 => {
                self.predict_p(mtype, 0, 0);
                self.predict_p(mtype, 2, 1);
                self.compensate(0, 0, 0, 2, 1, 0, false, false);
                self.compensate(0, 8, 2, 2, 1, 0, false, false);
            }
            mb_type::P8X16 => {
                self.predict_p(mtype, 0, 0);
                self.predict_p(mtype, 1, 1);
                self.compensate(0, 0, 0, 1, 2, 0, false, false);
                self.compensate(8, 0, 1, 1, 2, 0, false, false);
            }
            mb_type::B_BIDIR => {
                self.predict_b(mtype, 0);
                self.predict_b(mtype, 1);
                self.both_directions(true, false);
            }
            mb_type::P8X8 => {
                for i in 0..4 {
                    self.predict_p(mtype, i, i);
                    self.compensate((i & 1) << 3, (i & 2) << 2, i, 1, 1, 0, false, false);
                }
            }
            _ => return false,
        }
        true
    }

    fn direct(&mut self) {
        let mb = self.mb_y * self.mb_w + self.mb_x;
        let colocated = self.next_kinds[mb];
        if (colocated & (INTRA | SKIP)) != 0 {
            self.zero_vectors(0);
            self.zero_vectors(1);
        } else {
            let scale = |x: i32, mul: i32| -> i32 { (x * mul + 0x2000) >> 14 };
            for k in 0..4 {
                let idx = self.grid(k);
                let v = self.next_vectors[idx];
                self.vectors[0][idx] = Mv { x: scale(v.x, self.mv_weight1), y: scale(v.y, self.mv_weight1) };
                self.vectors[1][idx] = Mv { x: scale(v.x, -self.mv_weight2), y: scale(v.y, -self.mv_weight2) };
            }
        }
        self.both_directions((colocated & (WIDE | TALL | QUARTERS)) == 0, true);
        self.zero_vectors(0);
    }

    fn both_directions(&mut self, whole: bool, blend_allowed: bool) {
        let weighted = !self.is_version3 && blend_allowed && self.weight1 != 8192;
        if whole {
            self.compensate(0, 0, 0, 2, 2, 0, weighted, false);
            self.compensate(0, 0, 0, 2, 2, 1, weighted, !weighted);
        } else {
            for j in 0..2 {
                for i in 0..2 {
                    self.compensate(i * 8, j * 8, i + 2 * j, 1, 1, 0, weighted, false);
                    self.compensate(i * 8, j * 8, i + 2 * j, 1, 1, 1, weighted, !weighted);
                }
            }
        }
        if weighted {
            self.blend();
        }
    }

    fn blend(&mut self) {
        let Some(frame) = self.work.as_mut() else { return };
        let ys = frame.y.stride as isize;
        let cs = frame.cb.stride as isize;
        dsp::blend(
            frame.y.mut_ptr(self.mb_x as isize * 16, self.mb_y as isize * 16),
            self.blend_buffers[0].as_ptr(),
            self.blend_buffers[1].as_ptr(),
            ys,
            16,
            self.weight1,
            self.weight2,
            self.scaled_weight,
        );
        dsp::blend(
            frame.cb.mut_ptr(self.mb_x as isize * 8, self.mb_y as isize * 8),
            self.blend_buffers[2].as_ptr(),
            self.blend_buffers[4].as_ptr(),
            cs,
            8,
            self.weight1,
            self.weight2,
            self.scaled_weight,
        );
        dsp::blend(
            frame.cr.mut_ptr(self.mb_x as isize * 8, self.mb_y as isize * 8),
            self.blend_buffers[3].as_ptr(),
            self.blend_buffers[5].as_ptr(),
            cs,
            8,
            self.weight1,
            self.weight2,
            self.scaled_weight,
        );
    }

    #[inline]
    fn source(plane: &Plane, x: isize, y: isize, w: isize, h: isize, buffer: &mut [u8]) -> *const u8 {
        let margin = 3isize;
        let b = plane.border as isize;
        if x - margin >= -b
            && y - margin >= -b
            && x + w + margin <= plane.width as isize + b
            && y + h + margin <= plane.height as isize + b
        {
            return plane.ptr(x, y);
        }
        let s = plane.stride;
        for row in 0..(h + 2 * margin) {
            let sy = (y - margin + row).clamp(0, plane.height as isize - 1);
            for col in 0..(w + 2 * margin) {
                let sx = (x - margin + col).clamp(0, plane.width as isize - 1);
                buffer[row as usize * s + col as usize] = plane.storage[plane.index(sx, sy)];
            }
        }
        unsafe { buffer.as_ptr().add(margin as usize * s + margin as usize) }
    }

    #[allow(clippy::too_many_arguments)]
    fn compensate(
        &mut self,
        xoff: usize,
        yoff: usize,
        sub: usize,
        w: usize,
        h: usize,
        dir: usize,
        weighted: bool,
        average: bool,
    ) {
        let ref_frame = if self.picture_type == 3 && dir == 0 {
            self.past.as_ref()
        } else {
            self.next.as_ref()
        };
        let (Some(frame), Some(ref_f)) = (self.work.as_mut(), ref_frame) else { return };
        let v = self.vectors[dir][(2 * self.mb_y + (sub >> 1) + 1) * self.grid_stride + 2 * self.mb_x + (sub & 1) + 1];
        let mvx = v.x;
        let mvy = v.y;
        let (mx, my, lx, ly, umx, umy, mut uvx, mut uvy);
        if self.is_version3 {
            mx = floor_div(mvx, 3);
            my = floor_div(mvy, 3);
            lx = mvx - 3 * mx;
            ly = mvy - 3 * my;
            let cx = mvx / 2;
            let cy = mvy / 2;
            umx = floor_div(cx, 3);
            umy = floor_div(cy, 3);
            const THIRD_TO_EIGHTH: [i32; 3] = [0, 3, 5];
            uvx = THIRD_TO_EIGHTH[(cx - 3 * umx) as usize];
            uvy = THIRD_TO_EIGHTH[(cy - 3 * umy) as usize];
        } else {
            mx = mvx >> 2;
            my = mvy >> 2;
            lx = mvx & 3;
            ly = mvy & 3;
            let cx = mvx / 2;
            let cy = mvy / 2;
            umx = cx >> 2;
            umy = cy >> 2;
            uvx = (cx & 3) << 1;
            uvy = (cy & 3) << 1;
            if uvx == 6 && uvy == 6 {
                uvx = 4;
                uvy = 4;
            }
        }
        let ys = frame.y.stride as isize;
        let cs = frame.cb.stride as isize;
        let bw = w * 8;
        let bh = h * 8;
        let src_x = (self.mb_x * 16 + xoff) as isize + mx as isize;
        let src_y = (self.mb_y * 16 + yoff) as isize + my as isize;
        let luma_dst = if weighted {
            unsafe { self.blend_buffers[dir].as_mut_ptr().add(xoff + yoff * frame.y.stride) }
        } else {
            frame.y.mut_ptr((self.mb_x * 16 + xoff) as isize, (self.mb_y * 16 + yoff) as isize)
        };
        let src = Self::source(&ref_f.y, src_x, src_y, bw as isize, bh as isize, &mut self.edge_buffer);
        if self.is_version3 {
            dsp::luma_third(luma_dst, src, ys, bw, bh, lx, ly, average);
        } else {
            dsp::luma_quarter(luma_dst, src, ys, bw, bh, lx, ly, average, &mut self.scratch);
        }
        let cw = w * 4;
        let ch = h * 4;
        let c_x = (self.mb_x * 8 + (xoff >> 1)) as isize + umx as isize;
        let c_y = (self.mb_y * 8 + (yoff >> 1)) as isize + umy as isize;
        let bias = if self.is_version3 {
            32
        } else {
            RV40_CHROMA_BIAS[((uvy >> 1) * 4 + (uvx >> 1)) as usize]
        };
        let c_stride = frame.cb.stride;
        for (k, (plane, out)) in [(&ref_f.cb, &mut frame.cb), (&ref_f.cr, &mut frame.cr)]
            .into_iter()
            .enumerate()
        {
            let dst = if weighted {
                unsafe { self.blend_buffers[2 + 2 * dir + k].as_mut_ptr().add((xoff >> 1) + (yoff >> 1) * c_stride) }
            } else {
                out.mut_ptr((self.mb_x * 8 + (xoff >> 1)) as isize, (self.mb_y * 8 + (yoff >> 1)) as isize)
            };
            let csrc = Self::source(plane, c_x, c_y, cw as isize, ch as isize, &mut self.edge_buffer);
            dsp::chroma(dst, csrc, cs, cw, ch, uvx, uvy, bias, average);
        }
    }

    fn motion_edges(&mut self) -> u16 {
        let mut h = 0u32;
        let mut v = 0u32;
        let gs = self.grid_stride;
        for j in 0..2 {
            for i in 0..2 {
                let pos = self.grid(i + 2 * j);
                let cur = self.vectors[0][pos];
                let far = |other: usize| -> bool {
                    let o = self.vectors[0][other];
                    let dx = cur.x.wrapping_sub(o.x);
                    let dy = cur.y.wrapping_sub(o.y);
                    !(-3..=3).contains(&dx) || !(-3..=3).contains(&dy)
                };
                if far(pos - 1) {
                    v |= 0x11 << (8 * j + i * 2);
                }
                if (j > 0 || self.mb_y > 0) && far(pos - gs) {
                    h |= 0x03 << (8 * j + i * 2);
                }
            }
        }
        if self.first_slice_line {
            h &= !0x000F;
        }
        if self.mb_x == 0 {
            v &= !0x1111;
        }
        if self.is_version3 {
            v |= (v & 0x4444) >> 1;
            h |= (h & 0x0F00) >> 4;
            let mb = self.mb_y * self.mb_w + self.mb_x;
            if self.mb_x > 0 {
                self.deblock_mask[mb - 1] |= ((v & 0x1111) << 3) as u16;
            }
            if !self.first_slice_line {
                self.deblock_mask[mb - self.mb_w] |= ((h & 0xF) << 12) as u16;
            }
        }
        (h | v) as u16
    }

    fn deblock_row(&mut self, row: usize) {
        if row >= self.mb_h || self.work.is_none() {
            return;
        }
        if self.is_version3 {
            self.deblock_version3(row);
        } else {
            self.deblock_version4(row);
        }
    }

    fn deblock_version3(&mut self, row: usize) {
        for x in 0..self.mb_w {
            let mb = row * self.mb_w + x;
            if (self.kinds[mb] & (INTRA | SEPARATE_DC)) != 0 {
                self.deblock_mask[mb] = 0xFFFF;
            }
            if (self.kinds[mb] & INTRA) != 0 {
                self.cbp_chroma[mb] = 0xFF;
            }
        }
        let frame = self.work.as_mut().unwrap();
        let ys = frame.y.stride as isize;
        let cs = frame.cb.stride as isize;
        let limit = |mb: usize| -> i32 { RV30_FILTER_LIMIT[self.quants[mb] as usize] as i32 };

        for x in 0..self.mb_w {
            let mb = row * self.mb_w + x;
            let current = limit(mb);
            let left = if x > 0 { limit(mb - 1) } else { 0 };
            for j in (0..16).step_by(4) {
                for i in (if x == 0 { 1 } else { 0 })..4 {
                    let ij = i + j;
                    let lim = if (self.deblock_mask[mb] & (1 << ij)) != 0 {
                        current
                    } else if i == 0 && (self.deblock_mask[mb - 1] & (1 << (ij + 3))) != 0 {
                        left
                    } else if i > 0 && (self.deblock_mask[mb] & (1 << (ij - 1))) != 0 {
                        current
                    } else {
                        0
                    };
                    if lim > 0 {
                        let p = frame.y.mut_ptr((x * 16 + 4 * i) as isize, (row * 16 + j) as isize);
                        light_filter(p, 1, ys, lim);
                    }
                }
            }
            for (k, plane) in [&mut frame.cb, &mut frame.cr].into_iter().enumerate() {
                let cur = (self.cbp_chroma[mb] >> (4 * k)) & 0xF;
                let left_cbp = if x > 0 { (self.cbp_chroma[mb - 1] >> (4 * k)) & 0xF } else { 0 };
                for j in (0..8).step_by(4) {
                    for i in (if x == 0 { 1 } else { 0 })..2 {
                        let ij = i + (j >> 1);
                        let lim = if (cur & (1 << ij)) != 0 {
                            current
                        } else if i == 0 && (left_cbp & (1 << (ij + 1))) != 0 {
                            left
                        } else if i > 0 && (cur & (1 << (ij - 1))) != 0 {
                            current
                        } else {
                            0
                        };
                        if lim > 0 {
                            let p = plane.mut_ptr((x * 8 + 4 * i) as isize, (row * 8 + j) as isize);
                            light_filter(p, 1, cs, lim);
                        }
                    }
                }
            }
        }

        for x in 0..self.mb_w {
            let mb = row * self.mb_w + x;
            let current = limit(mb);
            let top = if row > 0 { limit(mb - self.mb_w) } else { 0 };
            for j in (if row == 0 { 4 } else { 0 }..16).step_by(4) {
                for i in 0..4 {
                    let ij = i + j;
                    let lim = if (self.deblock_mask[mb] & (1 << ij)) != 0 {
                        current
                    } else if j == 0 && (self.deblock_mask[mb - self.mb_w] & (1 << (ij + 12))) != 0 {
                        top
                    } else if j > 0 && (self.deblock_mask[mb] & (1 << (ij - 4))) != 0 {
                        current
                    } else {
                        0
                    };
                    if lim > 0 {
                        let p = frame.y.mut_ptr((x * 16 + 4 * i) as isize, (row * 16 + j) as isize);
                        light_filter(p, ys, 1, lim);
                    }
                }
            }
            for (k, plane) in [&mut frame.cb, &mut frame.cr].into_iter().enumerate() {
                let cur = (self.cbp_chroma[mb] >> (4 * k)) & 0xF;
                let top_cbp = if row > 0 { (self.cbp_chroma[mb - self.mb_w] >> (4 * k)) & 0xF } else { 0 };
                for j in (if row == 0 { 4 } else { 0 }..8).step_by(4) {
                    for i in 0..2 {
                        let ij = i + (j >> 1);
                        let lim = if (self.cbp_chroma[mb] & (1 << ij)) != 0 {
                            current
                        } else if j == 0 && (top_cbp & (1 << (ij + 2))) != 0 {
                            top
                        } else if j > 0 && (cur & (1 << (ij - 2))) != 0 {
                            current
                        } else {
                            0
                        };
                        if lim > 0 {
                            let p = plane.mut_ptr((x * 8 + 4 * i) as isize, (row * 8 + j) as isize);
                            light_filter(p, cs, 1, lim);
                        }
                    }
                }
            }
        }
    }

    fn deblock_version4(&mut self, row: usize) {
        for x in 0..self.mb_w {
            let mb = row * self.mb_w + x;
            if (self.kinds[mb] & (INTRA | SEPARATE_DC)) != 0 {
                self.cbp_luma[mb] = 0xFFFF;
                self.deblock_mask[mb] = 0xFFFF;
            }
            if (self.kinds[mb] & INTRA) != 0 {
                self.cbp_chroma[mb] = 0xFF;
            }
        }
        let frame = self.work.as_mut().unwrap();
        let ys = frame.y.stride as isize;
        let cs = frame.cb.stride as isize;
        let small = self.width * self.height <= 176 * 144;
        let offsets: [(isize, isize); 4] = [(0, 0), (0, -1), (-1, 0), (0, 1)];
        for x in 0..self.mb_w {
            let mb = row * self.mb_w + x;
            let q = self.quants[mb] as usize;
            let alpha = RV40_ALPHA[q];
            let beta = RV40_BETA[q];
            let beta_y = if small { beta * 4 } else { beta * 3 };
            let beta_c = beta * 3;
            let exists = [true, row > 0, x > 0, row + 1 < self.mb_h];
            let mut masks = [0u32; 4];
            let mut kind = [0u16; 4];
            let mut cbp = [0u32; 4];
            let mut uv = [[0u32; 2]; 4];
            let mut strong = [false; 4];
            let mut clip = [0i32; 4];
            for i in 0..4 {
                if exists[i] {
                    let n = (mb as isize + offsets[i].0 + offsets[i].1 * self.mb_w as isize) as usize;
                    masks[i] = self.deblock_mask[n] as u32;
                    kind[i] = self.kinds[n];
                    cbp[i] = self.cbp_luma[n] as u32;
                    uv[i] = [(self.cbp_chroma[n] & 0xF) as u32, (self.cbp_chroma[n] >> 4) as u32];
                } else {
                    kind[i] = kind[0];
                }
                strong[i] = (kind[i] & (INTRA | SEPARATE_DC)) != 0;
                clip[i] = RV40_CLIP[(if strong[i] { 2 } else { 1 }) * 32 + q];
            }
            let to_deblock = masks[0] | (masks[3] << 16);
            let mut h_edges = to_deblock | ((cbp[0] << 4) & !0x000F) | ((cbp[1] & 0xF000) >> 12);
            let mut v_edges = to_deblock | ((cbp[0] << 1) & !0x1111) | ((cbp[2] & 0x8888) >> 3);
            if x == 0 {
                v_edges &= !0x1111;
            }
            if row == 0 {
                h_edges &= !0x000F;
            }
            if row + 1 == self.mb_h || strong[0] || strong[3] {
                h_edges &= !(0x000F << 16);
            }
            let mut c_deblock = [0u32; 2];
            let mut c_v = [0u32; 2];
            let mut c_h = [0u32; 2];
            for i in 0..2 {
                c_deblock[i] = (uv[3][i] << 4) | uv[0][i];
                c_v[i] = c_deblock[i] | ((uv[0][i] << 1) & !0x5) | ((uv[2][i] & 0xA) >> 1);
                c_h[i] = c_deblock[i] | ((uv[1][i] & 0xC) >> 2) | (uv[0][i] << 2);
                if x == 0 {
                    c_v[i] &= !0x5;
                }
                if row == 0 {
                    c_h[i] &= !0x3;
                }
                if row + 1 == self.mb_h || strong[0] || strong[3] {
                    c_h[i] &= !(0x3 << 4);
                }
            }
            let edge_strong = strong[0] || strong[2];
            let top_strong = strong[0] || strong[1];
            for j in (0..16).step_by(4) {
                for i in 0..4 {
                    let ij = i + j;
                    let p = frame.y.mut_ptr((x * 16 + 4 * i) as isize, (row * 16 + j) as isize);
                    let clip_cur = if (to_deblock & (1 << ij)) != 0 { clip[0] } else { 0 };
                    let dither = if j > 0 { ij } else { i * 4 };
                    if (h_edges & (0x10 << ij)) != 0 {
                        let lim_q1 = if (to_deblock & (0x10 << ij)) != 0 { clip[0] } else { 0 };
                        adaptive_filter(unsafe { p.offset(4 * ys) }, ys, dither, lim_q1, clip_cur, alpha, beta, beta_y, false, false, false);
                    }
                    if (v_edges & (1 << ij)) != 0 && (i > 0 || !edge_strong) {
                        let clip_left = if i == 0 {
                            if (masks[2] & (8 << j)) != 0 { clip[2] } else { 0 }
                        } else if (to_deblock & (1 << (ij - 1))) != 0 {
                            clip[0]
                        } else {
                            0
                        };
                        adaptive_filter(p, ys, dither, clip_cur, clip_left, alpha, beta, beta_y, false, false, true);
                    }
                    if j == 0 && (h_edges & (1 << i)) != 0 && top_strong {
                        let lim_p1 = if (masks[1] & (0x1000 << i)) != 0 { clip[1] } else { 0 };
                        adaptive_filter(p, ys, dither, clip_cur, lim_p1, alpha, beta, beta_y, false, true, false);
                    }
                    if (v_edges & (1 << ij)) != 0 && i == 0 && edge_strong {
                        let clip_left = if (masks[2] & (8 << j)) != 0 { clip[2] } else { 0 };
                        adaptive_filter(p, ys, dither, clip_cur, clip_left, alpha, beta, beta_y, false, true, true);
                    }
                }
            }
            for (k, plane) in [&mut frame.cb, &mut frame.cr].into_iter().enumerate() {
                for j in 0..2 {
                    for i in 0..2 {
                        let ij = i + j * 2;
                        let p = plane.mut_ptr((x * 8 + 4 * i) as isize, (row * 8 + j * 4) as isize);
                        let clip_cur = if (c_deblock[k] & (1 << ij)) != 0 { clip[0] } else { 0 };
                        if (c_h[k] & (1 << (ij + 2))) != 0 {
                            let clip_bottom = if (c_deblock[k] & (1 << (ij + 2))) != 0 { clip[0] } else { 0 };
                            adaptive_filter(unsafe { p.offset(4 * cs) }, cs, i * 8, clip_bottom, clip_cur, alpha, beta, beta_c, true, false, false);
                        }
                        if (c_v[k] & (1 << ij)) != 0 && (i > 0 || !edge_strong) {
                            let clip_left = if i == 0 {
                                if (uv[2][k] & (1 << (2 * j + 1))) != 0 { clip[2] } else { 0 }
                            } else if (c_deblock[k] & (1 << (ij - 1))) != 0 {
                                clip[0]
                            } else {
                                0
                            };
                            adaptive_filter(p, cs, j * 8, clip_cur, clip_left, alpha, beta, beta_c, true, false, true);
                        }
                        if j == 0 && (c_h[k] & (1 << ij)) != 0 && top_strong {
                            let clip_top = if (uv[1][k] & (1 << (ij + 2))) != 0 { clip[1] } else { 0 };
                            adaptive_filter(p, cs, i * 8, clip_cur, clip_top, alpha, beta, beta_c, true, true, false);
                        }
                        if (c_v[k] & (1 << ij)) != 0 && i == 0 && edge_strong {
                            let clip_left = if (uv[2][k] & (1 << (2 * j + 1))) != 0 { clip[2] } else { 0 };
                            adaptive_filter(p, cs, j * 8, clip_cur, clip_left, alpha, beta, beta_c, true, true, true);
                        }
                    }
                }
            }
        }
    }
}

#[inline]
fn floor_div(a: i32, b: i32) -> i32 {
    if a >= 0 { a / b } else { -((-a + b - 1) / b) }
}

fn copy_macroblock(mb: usize, mb_w: usize, ref_frame: &PlanarFrame, dst: &mut PlanarFrame) {
    let x = (mb % mb_w) as isize;
    let y = (mb / mb_w) as isize;
    for row in 0..16isize {
        let s = ref_frame.y.index(x * 16, y * 16 + row);
        let d = dst.y.index(x * 16, y * 16 + row);
        dst.y.storage[d..d + 16].copy_from_slice(&ref_frame.y.storage[s..s + 16]);
    }
    for row in 0..8isize {
        let s_cb = ref_frame.cb.index(x * 8, y * 8 + row);
        let d_cb = dst.cb.index(x * 8, y * 8 + row);
        dst.cb.storage[d_cb..d_cb + 8].copy_from_slice(&ref_frame.cb.storage[s_cb..s_cb + 8]);

        let s_cr = ref_frame.cr.index(x * 8, y * 8 + row);
        let d_cr = dst.cr.index(x * 8, y * 8 + row);
        dst.cr.storage[d_cr..d_cr + 8].copy_from_slice(&ref_frame.cr.storage[s_cr..s_cr + 8]);
    }
}

fn light_filter(p: *mut u8, step: isize, along: isize, lim: i32) {
    unsafe {
        let mut q = p;
        for _ in 0..4 {
            let diff = ((*q.offset(-2 * step) as i32 - *q.offset(step) as i32)
                - (*q.offset(-step) as i32 - *q as i32) * 4)
                >> 3;
            let d = diff.clamp(-lim, lim);
            *q.offset(-step) = dsp::clip(*q.offset(-step) as i32 + d);
            *q = dsp::clip(*q as i32 - d);
            q = q.offset(along);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn adaptive_filter(
    p: *mut u8,
    stride: isize,
    dither: usize,
    lim_q1: i32,
    lim_p1: i32,
    alpha: i32,
    beta: i32,
    beta2: i32,
    chroma: bool,
    edge: bool,
    vertical: bool,
) {
    let step = if vertical { 1 } else { stride };
    let along = if vertical { stride } else { 1 };
    unsafe {
        let mut sum_p1_p0 = 0i32;
        let mut sum_q1_q0 = 0i32;
        for n in 0..4isize {
            let q = p.offset(n * along);
            sum_p1_p0 += *q.offset(-2 * step) as i32 - *q.offset(-step) as i32;
            sum_q1_q0 += *q.offset(step) as i32 - *q as i32;
        }
        let filter_p1 = sum_p1_p0.abs() < (beta << 2);
        let filter_q1 = sum_q1_q0.abs() < (beta << 2);
        if !filter_p1 && !filter_q1 {
            return;
        }
        let mut strong_edge = false;
        if edge {
            let mut sum_p1_p2 = 0i32;
            let mut sum_q1_q2 = 0i32;
            for n in 0..4isize {
                let q = p.offset(n * along);
                sum_p1_p2 += *q.offset(-2 * step) as i32 - *q.offset(-3 * step) as i32;
                sum_q1_q2 += *q.offset(step) as i32 - *q.offset(2 * step) as i32;
            }
            strong_edge = filter_p1 && sum_p1_p2.abs() < beta2 && filter_q1 && sum_q1_q2.abs() < beta2;
        }
        let lims = i32::from(filter_p1) + i32::from(filter_q1) + ((lim_q1 + lim_p1) >> 1) + 1;
        if strong_edge {
            strong_filter(p, step, along, alpha, lims, dither, chroma);
        } else if filter_p1 && filter_q1 {
            weak_filter(p, step, along, true, true, alpha, beta, lims, lim_q1, lim_p1);
        } else {
            weak_filter(
                p,
                step,
                along,
                filter_p1,
                filter_q1,
                alpha,
                beta,
                lims >> 1,
                lim_q1 >> 1,
                lim_p1 >> 1,
            );
        }
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn weak_filter(
    p: *mut u8,
    step: isize,
    along: isize,
    filter_p1: bool,
    filter_q1: bool,
    alpha: i32,
    beta: i32,
    lim_p0_q0: i32,
    lim_q1: i32,
    lim_p1: i32,
) {
    unsafe {
        for n in 0..4isize {
            let s = p.offset(n * along);
            let p2 = *s.offset(-3 * step) as i32;
            let p1 = *s.offset(-2 * step) as i32;
            let p0 = *s.offset(-step) as i32;
            let q0 = *s as i32;
            let q1 = *s.offset(step) as i32;
            let q2 = *s.offset(2 * step) as i32;
            let mut t = q0 - p0;
            if t == 0 {
                continue;
            }
            let u = (alpha * t.abs()) >> 7;
            if u > 3 - i32::from(filter_p1 && filter_q1) {
                continue;
            }
            t <<= 2;
            if filter_p1 && filter_q1 {
                t += p1 - q1;
            }
            let diff = ((t + 4) >> 3).clamp(-lim_p0_q0, lim_p0_q0);
            *s.offset(-step) = dsp::clip(p0 + diff);
            *s = dsp::clip(q0 - diff);
            if filter_p1 && (p1 - p2).abs() <= beta {
                let v = (p1 - p0 + p1 - p2 - diff) >> 1;
                *s.offset(-2 * step) = dsp::clip(p1 - v.clamp(-lim_p1, lim_p1));
            }
            if filter_q1 && (q1 - q2).abs() <= beta {
                let v = (q1 - q0 + q1 - q2 + diff) >> 1;
                *s.offset(step) = dsp::clip(q1 - v.clamp(-lim_q1, lim_q1));
            }
        }
    }
}

unsafe fn strong_filter(
    p: *mut u8,
    step: isize,
    along: isize,
    alpha: i32,
    lims: i32,
    dither: usize,
    chroma: bool,
) {
    unsafe {
        for n in 0..4isize {
            let s = p.offset(n * along);
            let t = *s as i32 - *s.offset(-step) as i32;
            if t == 0 {
                continue;
            }
            let flag = (alpha * t.abs()) >> 7;
            if flag > 1 {
                continue;
            }
            let dl = RV40_DITHER_LEFT[dither + n as usize];
            let dr = RV40_DITHER_RIGHT[dither + n as usize];
            let m4 = *s.offset(-4 * step) as i32;
            let m3 = *s.offset(-3 * step) as i32;
            let m2 = *s.offset(-2 * step) as i32;
            let m1 = *s.offset(-step) as i32;
            let z0 = *s as i32;
            let z1 = *s.offset(step) as i32;
            let z2 = *s.offset(2 * step) as i32;
            let z3 = *s.offset(3 * step) as i32;
            let mut np0 = (25 * m3 + 26 * m2 + 26 * m1 + 26 * z0 + 25 * z1 + dl) >> 7;
            let mut nq0 = (25 * m2 + 26 * m1 + 26 * z0 + 26 * z1 + 25 * z2 + dr) >> 7;
            if flag != 0 {
                np0 = np0.clamp(m1 - lims, m1 + lims);
                nq0 = nq0.clamp(z0 - lims, z0 + lims);
            }
            let mut np1 = (25 * m4 + 26 * m3 + 26 * m2 + 26 * np0 + 25 * z0 + dl) >> 7;
            let mut nq1 = (25 * m1 + 26 * nq0 + 26 * z1 + 26 * z2 + 25 * z3 + dr) >> 7;
            if flag != 0 {
                np1 = np1.clamp(m2 - lims, m2 + lims);
                nq1 = nq1.clamp(z1 - lims, z1 + lims);
            }
            *s.offset(-2 * step) = np1 as u8;
            *s.offset(-step) = np0 as u8;
            *s = nq0 as u8;
            *s.offset(step) = nq1 as u8;
            if !chroma {
                *s.offset(-3 * step) =
                    ((25 * (*s.offset(-step) as i32) + 26 * (*s.offset(-2 * step) as i32) + 51 * m3 + 26 * m4 + 64) >> 7)
                        as u8;
                *s.offset(2 * step) =
                    ((25 * (*s as i32) + 26 * (*s.offset(step) as i32) + 51 * z2 + 26 * z3 + 64) >> 7)
                        as u8;
            }
        }
    }
}

impl VideoDecoder for RealVideo34Decoder {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn decode(&mut self, packet: &[u8], pts_ns: i64, _dts_ns: Option<i64>, _keyframe: bool) -> Vec<VideoPicture> {
        self.output.clear();
        self.decode_frame(packet, pts_ns);
        std::mem::take(&mut self.output)
    }

    fn flush(&mut self) -> Vec<VideoPicture> {
        self.output.clear();
        if let (Some(ns), Some(next_frame)) = (self.pending_ns.take(), self.next.as_ref()) {
            let pic = next_frame.to_video_picture(
                self.width,
                self.height,
                ns,
                self.default_duration_ns,
            );
            self.output.push(pic);
        }
        std::mem::take(&mut self.output)
    }

    fn reset(&mut self) {
        self.ref_count = 0;
        self.pending_ns = None;
    }
}
