//! VP8 macroblock header parsing (RFC 6386 sections 10, 11, 16, 17).

use crate::decoders::video::vpx::bool_decoder::BoolDecoder;
use super::tables::{self, bmode, mode};
use super::{Vp8MacroblockInfo, Vp8Mv};

pub struct ModeContext<'a> {
    pub mb_cols: usize,
    pub mb_rows: usize,
    pub mb_stride: usize,
    pub key_frame: bool,
    pub update_segment_map: bool,
    pub segment_tree_probs: [u8; 3],
    pub skip_enabled: bool,
    pub skip_prob: u8,
    pub prob_intra: u8,
    pub prob_last: u8,
    pub prob_golden: u8,
    pub sign_bias: [bool; 4],
    pub has_ref: [bool; 4],
    pub y_mode_probs: [u8; 4],
    pub uv_mode_probs: [u8; 3],
    pub mv_probs: &'a [u8; 38],
    pub mb_info: *mut Vp8MacroblockInfo,
    pub b_modes: *mut i8,
    pub sub_mvs: *mut Vp8Mv,
    pub damaged_macroblocks: usize,
}

unsafe impl<'a> Send for ModeContext<'a> {}

impl<'a> ModeContext<'a> {
    #[inline(always)]
    fn mb_index(&self, row: isize, col: isize) -> usize {
        ((row + 1) * self.mb_stride as isize + col + 1) as usize
    }

    /// Reads the headers of macroblock row `row`, reporting finished macroblock count.
    pub fn parse_row<F>(&mut self, bool: &mut BoolDecoder<'_>, row: usize, mut done: F)
    where
        F: FnMut(usize),
    {
        unsafe {
            for col in 0..self.mb_cols {
                let index = self.mb_index(row as isize, col as isize);
                let mb = self.mb_info.add(index);
                if bool.overran() && self.has_ref[1] {
                    let above = self.mb_info.add(self.mb_index(row as isize - 1, col as isize));
                    let mvs = std::slice::from_raw_parts_mut(self.sub_mvs.add(index * 16), 16);
                    self.conceal_macroblock(&mut *mb, &*above, mvs);
                    done(col + 1);
                    continue;
                }
                if self.update_segment_map {
                    (*mb).segment_id = self.read_segment_id(bool) as u8;
                } else if self.key_frame {
                    (*mb).segment_id = 0;
                }
                (*mb).skip = if self.skip_enabled {
                    bool.read(self.skip_prob)
                } else {
                    false
                };
                let block_modes = std::slice::from_raw_parts_mut(self.b_modes.add(index * 16), 16);
                let block_mvs = std::slice::from_raw_parts_mut(self.sub_mvs.add(index * 16), 16);
                if self.key_frame {
                    self.parse_keyframe_modes(bool, &mut *mb, block_modes, index);
                    block_mvs.fill(Vp8Mv::default());
                } else if bool.read(self.prob_intra) {
                    self.parse_inter_modes(bool, row, col, index);
                } else {
                    self.parse_intra_modes(bool, &mut *mb, block_modes);
                    block_mvs.fill(Vp8Mv::default());
                }
                done(col + 1);
            }
        }
    }

    fn conceal_macroblock(
        &mut self,
        mb: &mut Vp8MacroblockInfo,
        above: &Vp8MacroblockInfo,
        mvs: &mut [Vp8Mv],
    ) {
        let moved = above.ref_frame != 0;
        mb.ref_frame = if moved && self.has_ref[above.ref_frame as usize] {
            above.ref_frame
        } else {
            1
        };
        mb.mv = if moved { above.mv } else { Vp8Mv::default() };
        mb.y_mode = if moved && mb.mv != Vp8Mv::default() {
            mode::NEW_MV
        } else {
            mode::ZERO_MV
        };
        mb.uv_mode = mb.y_mode;
        mb.skip = true;
        if self.key_frame {
            mb.segment_id = 0;
        }
        mvs.fill(mb.mv);
        self.damaged_macroblocks += 1;
    }

    #[inline(always)]
    fn read_segment_id(&self, bool: &mut BoolDecoder<'_>) -> i32 {
        if bool.read(self.segment_tree_probs[0]) {
            2 + if bool.read(self.segment_tree_probs[2]) { 1 } else { 0 }
        } else if bool.read(self.segment_tree_probs[1]) {
            1
        } else {
            0
        }
    }

    #[inline(always)]
    fn implied_b_mode(y_mode: i8) -> i8 {
        match y_mode {
            mode::V => bmode::VE,
            mode::H => bmode::HE,
            mode::TM => bmode::TM,
            _ => bmode::DC,
        }
    }

    unsafe fn parse_keyframe_modes(
        &self,
        bool: &mut BoolDecoder<'_>,
        mb: &mut Vp8MacroblockInfo,
        block_modes: &mut [i8],
        index: usize,
    ) {
        let y_mode = bool.tree(&tables::KF_Y_MODE_TREE, &tables::KF_Y_MODE_PROBS) as i8;
        if y_mode == mode::B_PRED {
            let above = unsafe { std::slice::from_raw_parts(self.b_modes.add((index - self.mb_stride) * 16), 16) };
            let left = unsafe { std::slice::from_raw_parts(self.b_modes.add((index - 1) * 16), 16) };
            for b in 0..16 {
                let a = if b < 4 { above[b + 12] } else { block_modes[b - 4] } as usize;
                let l = if (b & 3) == 0 { left[b + 3] } else { block_modes[b - 1] } as usize;
                let off = (a * 10 + l) * 9;
                block_modes[b] = bool.tree(&tables::B_MODE_TREE, &tables::KF_B_MODE_PROBS[off..off + 9]) as i8;
            }
        } else {
            block_modes.fill(Self::implied_b_mode(y_mode));
        }
        let uv_mode = bool.tree(&tables::UV_MODE_TREE, &tables::KF_UV_MODE_PROBS) as i8;
        mb.y_mode = y_mode;
        mb.uv_mode = uv_mode;
        mb.ref_frame = 0;
        mb.mv = Vp8Mv::default();
    }

    fn parse_intra_modes(
        &self,
        bool: &mut BoolDecoder<'_>,
        mb: &mut Vp8MacroblockInfo,
        block_modes: &mut [i8],
    ) {
        let y_mode = bool.tree(&tables::Y_MODE_TREE, &self.y_mode_probs) as i8;
        if y_mode == mode::B_PRED {
            for slot in block_modes.iter_mut() {
                *slot = bool.tree(&tables::B_MODE_TREE, &tables::DEFAULT_B_MODE_PROBS) as i8;
            }
        } else {
            block_modes.fill(Self::implied_b_mode(y_mode));
        }
        let uv_mode = bool.tree(&tables::UV_MODE_TREE, &self.uv_mode_probs) as i8;
        mb.y_mode = y_mode;
        mb.uv_mode = uv_mode;
        mb.ref_frame = 0;
        mb.mv = Vp8Mv::default();
    }

    unsafe fn parse_inter_modes(
        &self,
        bool: &mut BoolDecoder<'_>,
        row: usize,
        col: usize,
        index: usize,
    ) {
        let ref_frame: u8 = if bool.read(self.prob_last) {
            if bool.read(self.prob_golden) { 3 } else { 2 }
        } else {
            1
        };
        unsafe { (*self.mb_info.add(index)).ref_frame = ref_frame };

        let mut near = [Vp8Mv::default(); 4];
        let mut counts = [0usize; 4];
        let mut slot = 0usize;
        let biased = |n: &Vp8MacroblockInfo| -> Vp8Mv {
            let mut mv = n.mv;
            if self.sign_bias[n.ref_frame as usize] != self.sign_bias[ref_frame as usize] {
                mv.x = 0i16.wrapping_sub(mv.x);
                mv.y = 0i16.wrapping_sub(mv.y);
            }
            mv
        };
        let above = unsafe { &*self.mb_info.add(index - self.mb_stride) };
        let left = unsafe { &*self.mb_info.add(index - 1) };
        let above_left = unsafe { &*self.mb_info.add(index - self.mb_stride - 1) };

        if above.ref_frame != 0 {
            if !above.mv.is_zero() {
                slot += 1;
                near[slot] = biased(above);
                counts[slot] += 2;
            } else {
                counts[0] += 2;
            }
        }
        if left.ref_frame != 0 {
            if !left.mv.is_zero() {
                let mv = biased(left);
                if mv != near[slot] {
                    slot += 1;
                    near[slot] = mv;
                }
                counts[slot] += 2;
            } else {
                counts[0] += 2;
            }
        }
        if above_left.ref_frame != 0 {
            if !above_left.mv.is_zero() {
                let mv = biased(above_left);
                if mv != near[slot] {
                    slot += 1;
                    near[slot] = mv;
                }
                counts[slot] += 1;
            } else {
                counts[0] += 1;
            }
        }
        if counts[3] > 0 && near[3] == near[1] {
            counts[1] += 1;
        }
        counts[3] = if above.y_mode == mode::SPLIT_MV { 2 } else { 0 }
            + if left.y_mode == mode::SPLIT_MV { 2 } else { 0 }
            + if above_left.y_mode == mode::SPLIT_MV { 1 } else { 0 };
        if counts[2] > counts[1] {
            counts.swap(1, 2);
            near.swap(1, 2);
        }
        if counts[1] >= counts[0] {
            near[0] = near[1];
        }

        let probs = [
            tables::MODE_CONTEXTS[counts[0].min(5) * 4],
            tables::MODE_CONTEXTS[counts[1].min(5) * 4 + 1],
            tables::MODE_CONTEXTS[counts[2].min(5) * 4 + 2],
            tables::MODE_CONTEXTS[counts[3].min(5) * 4 + 3],
        ];
        let y_mode = bool.tree(&tables::MV_REF_TREE, &probs) as i8;
        let mb = unsafe { &mut *self.mb_info.add(index) };
        mb.y_mode = y_mode;
        mb.uv_mode = y_mode;

        let to_left = -((col as i32 + 1) << 7);
        let to_right = ((self.mb_cols as i32) - (col as i32)) << 7;
        let to_top = -((row as i32 + 1) << 7);
        let to_bottom = ((self.mb_rows as i32) - (row as i32)) << 7;
        let clamped = |mv: Vp8Mv| -> Vp8Mv {
            Vp8Mv {
                x: (mv.x as i32).clamp(to_left, to_right) as i16,
                y: (mv.y as i32).clamp(to_top, to_bottom) as i16,
            }
        };

        let block_mvs = unsafe { std::slice::from_raw_parts_mut(self.sub_mvs.add(index * 16), 16) };
        match y_mode {
            mode::NEAREST_MV => mb.mv = clamped(near[1]),
            mode::NEAR_MV => mb.mv = clamped(near[2]),
            mode::ZERO_MV => mb.mv = Vp8Mv::default(),
            mode::NEW_MV => {
                let best = clamped(near[0]);
                let d = self.read_mv(bool);
                mb.mv = Vp8Mv {
                    x: d.x.wrapping_add(best.x),
                    y: d.y.wrapping_add(best.y),
                };
            }
            _ => {
                unsafe { self.parse_split_mvs(bool, index, clamped(near[0])) };
                mb.mv = block_mvs[15];
                return;
            }
        }
        block_mvs.fill(mb.mv);
    }

    unsafe fn parse_split_mvs(&self, bool: &mut BoolDecoder<'_>, index: usize, best: Vp8Mv) {
        let partitioning = bool.tree(&tables::SPLIT_MV_TREE, &tables::SPLIT_MV_PROBS) as usize;
        let block_mvs = unsafe { std::slice::from_raw_parts_mut(self.sub_mvs.add(index * 16), 16) };
        let above_mvs = unsafe { std::slice::from_raw_parts(self.sub_mvs.add((index - self.mb_stride) * 16), 16) };
        let left_mvs = unsafe { std::slice::from_raw_parts(self.sub_mvs.add((index - 1) * 16), 16) };
        let parts = &tables::MV_PARTITIONS[partitioning * 16..partitioning * 16 + 16];
        for part in 0..tables::MV_PARTITION_COUNTS[partitioning] {
            let mut first = 0;
            while parts[first] as usize != part {
                first += 1;
            }
            let left_mv = if (first & 3) == 0 {
                left_mvs[first + 3]
            } else {
                block_mvs[first - 1]
            };
            let above_mv = if first < 4 {
                above_mvs[first + 12]
            } else {
                block_mvs[first - 4]
            };
            let left_zero = left_mv.is_zero();
            let above_zero = above_mv.is_zero();
            let same = left_mv == above_mv;
            let context = if same && left_zero {
                4
            } else if same {
                3
            } else if above_zero {
                2
            } else if left_zero {
                1
            } else {
                0
            };
            let sub_mode = bool.tree(&tables::SUB_MV_REF_TREE, &tables::SUB_MV_REF_PROBS[context * 3..context * 3 + 3]) as i8;
            let mv = match sub_mode {
                bmode::LEFT4X4 => left_mv,
                bmode::ABOVE4X4 => above_mv,
                bmode::ZERO4X4 => Vp8Mv::default(),
                _ => {
                    let d = self.read_mv(bool);
                    Vp8Mv {
                        x: d.x.wrapping_add(best.x),
                        y: d.y.wrapping_add(best.y),
                    }
                }
            };
            for k in first..16 {
                if parts[k] as usize == part {
                    block_mvs[k] = mv;
                }
            }
        }
    }

    #[inline]
    fn read_mv(&self, bool: &mut BoolDecoder<'_>) -> Vp8Mv {
        let y = self.read_mv_component(bool, &self.mv_probs[0..19]);
        let x = self.read_mv_component(bool, &self.mv_probs[19..38]);
        Vp8Mv {
            x: x as i16,
            y: y as i16,
        }
    }

    fn read_mv_component(&self, bool: &mut BoolDecoder<'_>, p: &[u8]) -> i32 {
        let mut x = 0i32;
        if bool.read(p[0]) {
            for i in 0..3 {
                if bool.read(p[9 + i]) {
                    x += 1 << i;
                }
            }
            for i in (4..=9).rev() {
                if bool.read(p[9 + i]) {
                    x += 1 << i;
                }
            }
            if (x & 0xFFF0) == 0 || bool.read(p[9 + 3]) {
                x += 8;
            }
        } else {
            x = bool.tree(&tables::SMALL_MV_TREE, &p[2..]);
        }
        if x != 0 && bool.read(p[1]) {
            x = -x;
        }
        x << 1
    }
}
