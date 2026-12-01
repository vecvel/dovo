//! Sorenson Video 3 (`SVQ3`) video decoder.

mod bitstream;
mod idct;
mod mc;
mod pred;
mod tables;
#[cfg(test)]
mod tests;

use crate::decoders::video::classic::ClassicVideoConfig;
use crate::decoders::video::classic::frame::{DecodedFrame, FrameCodec, FrameLayout};

use bitstream::{SeqHeader, Svq3BitReader};
use idct::{add_idct, chroma_dc_dequant_idct, luma_dc_dequant_idct};
use mc::{McMode, PART_NOT_AVAILABLE, mc_dir_part, pred_motion};
use pred::{
    DC_128_PRED, DC_PRED, DC_PRED8X8, DIAG_DOWN_LEFT_PRED, VERT_LEFT_PRED,
    check_intra_pred_mode, check_intra4x4_pred_mode, pred4x4, pred8x8, pred16x16,
};
use tables::{
    CHROMA_DC_SCAN, CHROMA_QP_8BIT, GOLOMB_TO_INTER_CBP, GOLOMB_TO_INTRA4X4_CBP, I_MB_TYPE_INFO,
    SCAN8, SVQ3_DCT_TABLES, SVQ3_PRED_0, SVQ3_PRED_1, SVQ3_SCAN, ZIGZAG_SCAN,
};

const MB_TYPE_INTRA4X4: u32 = 1 << 0;
const MB_TYPE_INTRA16X16: u32 = 1 << 1;
const MB_TYPE_16X16: u32 = 1 << 3;
const MB_TYPE_SKIP: u32 = 1 << 17;

#[inline]
fn is_intra4x4(mb_type: u32) -> bool {
    (mb_type & MB_TYPE_INTRA4X4) != 0
}

#[inline]
fn is_intra16x16(mb_type: u32) -> bool {
    (mb_type & MB_TYPE_INTRA16X16) != 0
}

#[inline]
fn is_intra(mb_type: u32) -> bool {
    (mb_type & (MB_TYPE_INTRA4X4 | MB_TYPE_INTRA16X16)) != 0
}

#[inline]
fn is_inter(mb_type: u32) -> bool {
    (mb_type & MB_TYPE_16X16) != 0
}

#[inline]
fn is_skip(mb_type: u32) -> bool {
    (mb_type & MB_TYPE_SKIP) != 0
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum FrameKind {
    I,
    P,
    B,
}

#[derive(Clone)]
struct PictureSlot {
    valid: bool,
    pts_ns: i64,
    planes: [Vec<u8>; 3],
    motion_val: [Vec<[i16; 2]>; 2],
    mb_type: Vec<i32>,
}

impl PictureSlot {
    fn new(
        y_stride: usize,
        c_stride: usize,
        mb_width: usize,
        mb_height: usize,
        mb_stride: usize,
    ) -> Self {
        let y_len = y_stride * (mb_height * 16 + 4);
        let c_len = c_stride * (mb_height * 8 + 4);
        let mv_len = (4 * mb_width) * (4 * mb_height) + 8;
        let mb_len = mb_stride * (mb_height + 2);
        Self {
            valid: false,
            pts_ns: 0,
            planes: [vec![0u8; y_len], vec![128u8; c_len], vec![128u8; c_len]],
            motion_val: [vec![[0i16; 2]; mv_len], vec![[0i16; 2]; mv_len]],
            mb_type: vec![-1i32; mb_len],
        }
    }

    fn reset_blank(&mut self, c_stride: usize, height: usize) {
        let chroma_rows = height / 2;
        self.planes[0].fill(0);
        self.planes[1].fill(0);
        self.planes[2].fill(0);
        let fill_len = (chroma_rows * c_stride).min(self.planes[1].len());
        self.planes[1][..fill_len].fill(128);
        self.planes[2][..fill_len].fill(128);
        self.motion_val[0].fill([0, 0]);
        self.motion_val[1].fill([0, 0]);
        self.mb_type.fill(-1);
        self.valid = true;
    }
}

/// Decoder for Sorenson Video 3 (`SVQ3`) video streams.
pub struct Svq3Decoder {
    width: usize,
    height: usize,
    mb_width: usize,
    mb_height: usize,
    mb_stride: usize,
    mb_num: usize,
    b_stride: usize,
    y_stride: usize,
    c_stride: usize,
    h_edge_pos: usize,
    v_edge_pos: usize,

    halfpel_flag: bool,
    thirdpel_flag: bool,
    low_delay: bool,
    has_watermark: bool,
    watermark_key: u32,

    frames: [PictureSlot; 3],
    cur_idx: usize,
    last_idx: usize,
    next_idx: usize,

    pict_type: FrameKind,
    slice_type: FrameKind,
    slice_num: i32,
    qscale: usize,
    adaptive_quant: bool,
    cbp: u8,
    frame_num: i32,
    prev_frame_num: i32,
    frame_num_offset: i32,
    prev_frame_num_offset: i32,

    mb_x: usize,
    mb_y: usize,
    mb_xy: usize,
    chroma_pred_mode: i8,
    intra16x16_pred_mode: i8,
    intra4x4_pred_mode_cache: [i8; 5 * 8],
    intra4x4_pred_mode: Vec<[i8; 8]>,
    top_samples_available: u32,
    left_samples_available: u32,

    mv_cache: [[[i16; 2]; 5 * 8]; 2],
    ref_cache: [[i8; 5 * 8]; 2],
    mb: [i16; 16 * 48],
    mb_luma_dc: [i16; 16],
    nnz_cache: [u8; 15 * 8],
    block_offset: [usize; 48],
    slice_buf: Vec<u8>,
}

impl Svq3Decoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let seq = SeqHeader::parse(&config.extra, config.width, config.height)?;
        let width = seq.width;
        let height = seq.height;
        if width == 0 || height == 0 || width > 16384 || height > 16384 {
            return None;
        }

        let mb_width = width.div_ceil(16);
        let mb_height = height.div_ceil(16);
        let mb_stride = mb_width + 1;
        let mb_num = mb_width * mb_height;
        let b_stride = 4 * mb_width;
        let y_stride = mb_width * 16 + 16;
        let c_stride = mb_width * 8 + 8;

        let mut block_offset = [0usize; 48];
        for i in 0..16 {
            let dx = (SCAN8[i] - SCAN8[0]) & 7;
            let dy = (SCAN8[i] - SCAN8[0]) >> 3;
            block_offset[i] = 4 * dx + 4 * y_stride * dy;
        }
        for i in 0..16 {
            let dx = (SCAN8[i] - SCAN8[0]) & 7;
            let dy = (SCAN8[i] - SCAN8[0]) >> 3;
            let off = 4 * dx + 4 * c_stride * dy;
            block_offset[16 + i] = off;
            block_offset[32 + i] = off;
        }

        let frames = [
            PictureSlot::new(y_stride, c_stride, mb_width, mb_height, mb_stride),
            PictureSlot::new(y_stride, c_stride, mb_width, mb_height, mb_stride),
            PictureSlot::new(y_stride, c_stride, mb_width, mb_height, mb_stride),
        ];

        Some(Self {
            width,
            height,
            mb_width,
            mb_height,
            mb_stride,
            mb_num,
            b_stride,
            y_stride,
            c_stride,
            h_edge_pos: mb_width * 16,
            v_edge_pos: mb_height * 16,
            halfpel_flag: seq.halfpel_flag,
            thirdpel_flag: seq.thirdpel_flag,
            low_delay: seq.low_delay,
            has_watermark: seq.has_watermark,
            watermark_key: seq.watermark_key,
            frames,
            cur_idx: 0,
            last_idx: 1,
            next_idx: 2,
            pict_type: FrameKind::I,
            slice_type: FrameKind::I,
            slice_num: 0,
            qscale: 0,
            adaptive_quant: false,
            cbp: 0,
            frame_num: 0,
            prev_frame_num: 0,
            frame_num_offset: 0,
            prev_frame_num_offset: 0,
            mb_x: 0,
            mb_y: 0,
            mb_xy: 0,
            chroma_pred_mode: 0,
            intra16x16_pred_mode: 0,
            intra4x4_pred_mode_cache: [-1; 5 * 8],
            intra4x4_pred_mode: vec![[-1i8; 8]; mb_stride * (mb_height + 1)],
            top_samples_available: 0xFFFF,
            left_samples_available: 0xFFFF,
            mv_cache: [[[0; 2]; 5 * 8]; 2],
            ref_cache: [[0; 5 * 8]; 2],
            mb: [0; 16 * 48],
            mb_luma_dc: [0; 16],
            nnz_cache: [0; 15 * 8],
            block_offset,
            slice_buf: Vec::new(),
        })
    }

    fn export_frame(&self, slot_idx: usize) -> DecodedFrame {
        let slot = &self.frames[slot_idx];
        let mut frame = DecodedFrame::blank(
            FrameLayout::Yuv {
                shift_x: 1,
                shift_y: 1,
            },
            self.width,
            self.height,
            8,
            false,
        );
        let cw = frame.plane_width(1);
        let ch = frame.plane_height(1);

        let dst_y = &mut frame.planes8[0];
        let src_y = &slot.planes[0];
        for r in 0..self.height {
            dst_y[r * self.width..(r + 1) * self.width]
                .copy_from_slice(&src_y[r * self.y_stride..r * self.y_stride + self.width]);
        }

        for p in 1..3 {
            let dst_c = &mut frame.planes8[p];
            let src_c = &slot.planes[p];
            for r in 0..ch {
                dst_c[r * cw..(r + 1) * cw]
                    .copy_from_slice(&src_c[r * self.c_stride..r * self.c_stride + cw]);
            }
        }
        frame
    }

    fn decode_slice_header(
        &mut self,
        packet: &[u8],
        pkt_byte: &mut usize,
    ) -> Option<(usize, usize)> {
        let header = *packet.get(*pkt_byte)?;
        *pkt_byte += 1;

        if ((header & 0x9F) != 1 && (header & 0x9F) != 2) || (header & 0x60) == 0 {
            return None;
        }

        let length = ((header >> 5) & 3) as usize;
        if *pkt_byte + length > packet.len() {
            return None;
        }
        let mut slice_length = 0usize;
        for i in 0..length {
            slice_length = (slice_length << 8) | packet[*pkt_byte + i] as usize;
        }
        *pkt_byte += 1;
        let slice_bytes = slice_length.checked_add(length)?.checked_sub(1)?;
        if *pkt_byte + slice_bytes > packet.len() {
            return None;
        }

        let buf_len = slice_bytes.max(5) + 8;
        self.slice_buf.clear();
        self.slice_buf.resize(buf_len, 0);
        self.slice_buf[..slice_bytes].copy_from_slice(&packet[*pkt_byte..*pkt_byte + slice_bytes]);
        *pkt_byte += slice_bytes;

        if length > 1 && slice_length + length - 1 <= self.slice_buf.len() {
            self.slice_buf
                .copy_within(slice_length..slice_length + length - 1, 0);
        }

        if self.watermark_key != 0 {
            let key_bytes = self.watermark_key.to_le_bytes();
            for (i, &k) in key_bytes.iter().enumerate() {
                self.slice_buf[1 + i] ^= k;
            }
        }

        let slice_bits = slice_length.saturating_mul(8);
        let mut gb = Svq3BitReader::with_bit_len(&self.slice_buf, slice_bits);
        let slice_id = gb.read_interleaved_ue()?;
        self.slice_type = match slice_id {
            0 => FrameKind::P,
            1 => FrameKind::B,
            2 => FrameKind::I,
            _ => return None,
        };

        if (header & 0x9F) == 2 {
            let bits = if self.mb_num < 64 {
                6
            } else {
                1 + (self.mb_num - 1).ilog2() as usize
            };
            if !gb.skip_bits(bits) {
                return None;
            }
        } else if gb.read_bit()? == 1 {
            return None;
        }

        self.slice_num = gb.read_bits(8)? as i32;
        self.qscale = gb.read_bits(5)? as usize;
        self.adaptive_quant = gb.read_bit()? != 0;
        if !gb.skip_bits(1) {
            return None;
        }
        if self.has_watermark && !gb.skip_bits(1) {
            return None;
        }
        if !gb.skip_bits(3) || !gb.skip_1stop_8data_bits() {
            return None;
        }

        if self.mb_x > 0 {
            self.intra4x4_pred_mode[self.mb_xy - 1][3..7].fill(-1);
            let row_start = self.mb_xy - self.mb_x;
            for entry in &mut self.intra4x4_pred_mode[row_start..self.mb_xy] {
                entry.fill(-1);
            }
        }
        if self.mb_y > 0 {
            let prev_row = self.mb_xy - self.mb_stride;
            let count = self.mb_width.saturating_sub(self.mb_x);
            for entry in &mut self.intra4x4_pred_mode[prev_row..prev_row + count] {
                entry.fill(-1);
            }
            if self.mb_x > 0 {
                self.intra4x4_pred_mode[self.mb_xy - self.mb_stride - 1][3] = -1;
            }
        }

        Some((gb.bit_pos, slice_bits))
    }

    fn decode_block(
        gb: &mut Svq3BitReader<'_>,
        block: &mut [i16],
        mut index: usize,
        kind: usize,
    ) -> bool {
        let intra = (3 * kind) >> 2;
        let scan: &[usize] = match kind {
            1 => &ZIGZAG_SCAN,
            2 => &SVQ3_SCAN,
            3 => &CHROMA_DC_SCAN,
            _ => &ZIGZAG_SCAN,
        };

        let mut limit = 16 >> intra;
        while index < 16 {
            loop {
                let Some(mut vlc) = gb.read_interleaved_ue() else {
                    return false;
                };
                if vlc == 0 {
                    break;
                }
                if (vlc as i32) < 0 {
                    return false;
                }
                let sign = if (vlc & 1) != 0 { 0i32 } else { -1i32 };
                vlc = (vlc + 1) >> 1;

                let (run, level) = if kind == 3 {
                    if vlc < 3 {
                        (0usize, vlc as i32)
                    } else if vlc < 4 {
                        (1usize, 1i32)
                    } else {
                        let r = (vlc & 0x3) as usize;
                        let l = (((vlc + 9) >> 2) as i32) - r as i32;
                        (r, l)
                    }
                } else if vlc < 16 {
                    let (r, l) = SVQ3_DCT_TABLES[intra][vlc as usize];
                    (r as usize, l as i32)
                } else if intra != 0 {
                    let r = (vlc & 0x7) as usize;
                    let adj = if r == 0 {
                        8
                    } else if r < 2 {
                        2
                    } else if r < 5 {
                        0
                    } else {
                        -1
                    };
                    (r, (vlc >> 3) as i32 + adj)
                } else {
                    let r = (vlc & 0xF) as usize;
                    let adj = if r == 0 {
                        4
                    } else if r < 3 {
                        2
                    } else if r < 10 {
                        1
                    } else {
                        0
                    };
                    (r, (vlc >> 4) as i32 + adj)
                };

                index += run;
                if index >= limit {
                    return false;
                }
                block[scan[index]] = ((level ^ sign) - sign) as i16;
                index += 1;
            }
            if kind != 2 {
                break;
            }
            index = limit;
            limit += 8;
        }
        true
    }

    fn mc_dir(
        &mut self,
        gb: &mut Svq3BitReader<'_>,
        size: usize,
        mode: McMode,
        dir: usize,
        avg: bool,
    ) -> bool {
        let part_width = if (size & 5) == 4 {
            4
        } else {
            16 >> (size & 1)
        };
        let part_height = 16 >> ((size + 1) / 3);
        let extra_width = if mode == McMode::Predict { -16 * 6 } else { 0 };
        let h_edge = 6 * (self.h_edge_pos as i32 - part_width as i32) - extra_width;
        let v_edge = 6 * (self.v_edge_pos as i32 - part_height as i32) - extra_width;

        let ref_idx = if dir == 0 { self.last_idx } else { self.next_idx };
        let pw_blocks = part_width >> 2;
        let ph_blocks = part_height >> 2;

        for i in (0..16).step_by(part_height) {
            for j in (0..16).step_by(part_width) {
                let b_xy = (4 * self.mb_x + (j >> 2)) + (4 * self.mb_y + (i >> 2)) * self.b_stride;
                let x = 16 * self.mb_x + j;
                let y = 16 * self.mb_y + i;
                let k = ((j >> 2) & 1) + ((i >> 1) & 2) + ((j >> 1) & 4) + (i & 8);

                let (mut mx, mut my) = if mode != McMode::Predict {
                    pred_motion(&self.mv_cache, &self.ref_cache, k, pw_blocks, dir)
                } else {
                    if self.prev_frame_num_offset == 0 {
                        return false;
                    }
                    let pmx = self.frames[self.next_idx].motion_val[0][b_xy][0] as i32 * 2;
                    let pmy = self.frames[self.next_idx].motion_val[0][b_xy][1] as i32 * 2;
                    let scale = if dir == 0 {
                        self.frame_num_offset
                    } else {
                        self.frame_num_offset - self.prev_frame_num_offset
                    };
                    (
                        (pmx * scale / self.prev_frame_num_offset + 1) >> 1,
                        (pmy * scale / self.prev_frame_num_offset + 1) >> 1,
                    )
                };

                mx = mx.clamp(extra_width - 6 * x as i32, h_edge - 6 * x as i32);
                my = my.clamp(extra_width - 6 * y as i32, v_edge - 6 * y as i32);

                let (dx, dy) = if mode == McMode::Predict {
                    (0i32, 0i32)
                } else {
                    let Some(dy_v) = gb.read_interleaved_se() else {
                        return false;
                    };
                    let Some(dx_v) = gb.read_interleaved_se() else {
                        return false;
                    };
                    if i16::try_from(dx_v).is_err() || i16::try_from(dy_v).is_err() {
                        return false;
                    }
                    (dx_v, dy_v)
                };

                let (px, py, dxy, thirdpel) = match mode {
                    McMode::Thirdpel => {
                        mx = ((mx + 1) >> 1) + dx;
                        my = ((my + 1) >> 1) + dy;
                        let fx = ((mx + 0x30000) as u32 / 3) as i32 - 0x10000;
                        let fy = ((my + 0x30000) as u32 / 3) as i32 - 0x10000;
                        let dxy = ((mx - 3 * fx) + 4 * (my - 3 * fy)) as usize;
                        mx *= 2;
                        my *= 2;
                        (fx, fy, dxy, true)
                    }
                    McMode::Halfpel | McMode::Predict => {
                        let hx = ((mx + 1 + 0x30000) as u32 / 3) as i32 + dx - 0x10000;
                        let hy = ((my + 1 + 0x30000) as u32 / 3) as i32 + dy - 0x10000;
                        let dxy = ((hx & 1) + 2 * (hy & 1)) as usize;
                        mx = hx * 3;
                        my = hy * 3;
                        (hx >> 1, hy >> 1, dxy, false)
                    }
                    McMode::Fullpel => {
                        let fx = ((mx + 3 + 0x60000) as u32 / 6) as i32 + dx - 0x10000;
                        let fy = ((my + 3 + 0x60000) as u32 / 6) as i32 + dy - 0x10000;
                        mx = fx * 6;
                        my = fy * 6;
                        (fx, fy, 0, false)
                    }
                };

                // Borrow cur_planes and ref_planes disjointly via split_at_mut.
                let (cur_planes, ref_planes) = if self.cur_idx < ref_idx {
                    let (a, b) = self.frames.split_at_mut(ref_idx);
                    (&mut a[self.cur_idx].planes, &b[0].planes)
                } else {
                    let (a, b) = self.frames.split_at_mut(self.cur_idx);
                    (&mut b[0].planes, &a[ref_idx].planes)
                };

                mc_dir_part(
                    cur_planes,
                    ref_planes,
                    self.y_stride,
                    self.c_stride,
                    self.h_edge_pos,
                    self.v_edge_pos,
                    x,
                    y,
                    part_width,
                    part_height,
                    px,
                    py,
                    dxy,
                    thirdpel,
                    avg,
                );

                let mv = [mx as i16, my as i16];
                if mode != McMode::Predict {
                    let s8 = SCAN8[k];
                    if part_height == 8 && i < 8 {
                        self.mv_cache[dir][s8 + 8] = mv;
                        if part_width == 8 && j < 8 {
                            self.mv_cache[dir][s8 + 1 + 8] = mv;
                        }
                    }
                    if part_width == 8 && j < 8 {
                        self.mv_cache[dir][s8 + 1] = mv;
                    }
                    if part_width == 4 || part_height == 4 {
                        self.mv_cache[dir][s8] = mv;
                    }
                }

                for r in 0..ph_blocks {
                    let row = b_xy + r * self.b_stride;
                    self.frames[self.cur_idx].motion_val[dir][row..row + pw_blocks].fill(mv);
                }
            }
        }
        true
    }

    fn decode_mb(&mut self, gb: &mut Svq3BitReader<'_>, raw_mb_type: u32) -> bool {
        let mb_xy = self.mb_xy;
        let b_xy = 4 * self.mb_x + 4 * self.mb_y * self.b_stride;

        self.top_samples_available = if self.mb_y == 0 { 0x33FF } else { 0xFFFF };
        self.left_samples_available = if self.mb_x == 0 { 0x5F5F } else { 0xFFFF };

        let mut cbp = 0u8;
        let mb_type: u32;

        if raw_mb_type == 0 {
            if self.pict_type == FrameKind::P || self.frames[self.next_idx].mb_type[mb_xy] == -1 {
                let (cur_planes, last_planes) = if self.cur_idx < self.last_idx {
                    let (a, b) = self.frames.split_at_mut(self.last_idx);
                    (&mut a[self.cur_idx].planes, &b[0].planes)
                } else {
                    let (a, b) = self.frames.split_at_mut(self.cur_idx);
                    (&mut b[0].planes, &a[self.last_idx].planes)
                };
                mc_dir_part(
                    cur_planes,
                    last_planes,
                    self.y_stride,
                    self.c_stride,
                    self.h_edge_pos,
                    self.v_edge_pos,
                    16 * self.mb_x,
                    16 * self.mb_y,
                    16,
                    16,
                    0,
                    0,
                    0,
                    false,
                    false,
                );
                if self.pict_type == FrameKind::B {
                    let (cur_planes, next_planes) = if self.cur_idx < self.next_idx {
                        let (a, b) = self.frames.split_at_mut(self.next_idx);
                        (&mut a[self.cur_idx].planes, &b[0].planes)
                    } else {
                        let (a, b) = self.frames.split_at_mut(self.cur_idx);
                        (&mut b[0].planes, &a[self.next_idx].planes)
                    };
                    mc_dir_part(
                        cur_planes,
                        next_planes,
                        self.y_stride,
                        self.c_stride,
                        self.h_edge_pos,
                        self.v_edge_pos,
                        16 * self.mb_x,
                        16 * self.mb_y,
                        16,
                        16,
                        0,
                        0,
                        0,
                        false,
                        true,
                    );
                }
                mb_type = MB_TYPE_SKIP;
            } else {
                let next_type = self.frames[self.next_idx].mb_type[mb_xy].min(6) as usize;
                if !self.mc_dir(gb, next_type, McMode::Predict, 0, false)
                    || !self.mc_dir(gb, next_type, McMode::Predict, 1, true)
                {
                    return false;
                }
                mb_type = MB_TYPE_16X16;
            }
        } else if raw_mb_type < 8 {
            let mode = if self.thirdpel_flag
                && self.halfpel_flag == (gb.read_bit() == Some(0))
            {
                McMode::Thirdpel
            } else if self.halfpel_flag && self.thirdpel_flag == (gb.read_bit() == Some(0)) {
                McMode::Halfpel
            } else {
                McMode::Fullpel
            };

            for m in 0..2 {
                if self.mb_x > 0 && self.intra4x4_pred_mode[mb_xy - 1][6] != -1 {
                    for i in 0..4 {
                        self.mv_cache[m][SCAN8[0] - 1 + i * 8] =
                            self.frames[self.cur_idx].motion_val[m][b_xy - 1 + i * self.b_stride];
                    }
                } else {
                    for i in 0..4 {
                        self.mv_cache[m][SCAN8[0] - 1 + i * 8] = [0, 0];
                    }
                }

                if self.mb_y > 0 {
                    for c in 0..4 {
                        self.mv_cache[m][SCAN8[0] - 8 + c] =
                            self.frames[self.cur_idx].motion_val[m][b_xy - self.b_stride + c];
                    }
                    let top_avail = if self.intra4x4_pred_mode[mb_xy - self.mb_stride][0] == -1 {
                        PART_NOT_AVAILABLE
                    } else {
                        1
                    };
                    self.ref_cache[m][SCAN8[0] - 8..SCAN8[0] - 4].fill(top_avail);

                    if self.mb_x < self.mb_width - 1 {
                        self.mv_cache[m][SCAN8[0] + 4 - 8] = self.frames[self.cur_idx].motion_val
                            [m][b_xy - self.b_stride + 4];
                        self.ref_cache[m][SCAN8[0] + 4 - 8] =
                            if self.intra4x4_pred_mode[mb_xy - self.mb_stride + 1][6] == -1
                                || self.intra4x4_pred_mode[mb_xy - self.mb_stride][0] == -1
                            {
                                PART_NOT_AVAILABLE
                            } else {
                                1
                            };
                    } else {
                        self.ref_cache[m][SCAN8[0] + 4 - 8] = PART_NOT_AVAILABLE;
                    }

                    if self.mb_x > 0 {
                        self.mv_cache[m][SCAN8[0] - 1 - 8] = self.frames[self.cur_idx].motion_val
                            [m][b_xy - self.b_stride - 1];
                        self.ref_cache[m][SCAN8[0] - 1 - 8] =
                            if self.intra4x4_pred_mode[mb_xy - self.mb_stride - 1][3] == -1 {
                                PART_NOT_AVAILABLE
                            } else {
                                1
                            };
                    } else {
                        self.ref_cache[m][SCAN8[0] - 1 - 8] = PART_NOT_AVAILABLE;
                    }
                } else {
                    self.ref_cache[m][SCAN8[0] - 9..SCAN8[0] - 1].fill(PART_NOT_AVAILABLE);
                }

                if self.pict_type != FrameKind::B {
                    break;
                }
            }

            if self.pict_type == FrameKind::P {
                if !self.mc_dir(gb, (raw_mb_type - 1) as usize, mode, 0, false) {
                    return false;
                }
            } else {
                if raw_mb_type != 2 {
                    if !self.mc_dir(gb, 0, mode, 0, false) {
                        return false;
                    }
                } else {
                    for r in 0..4 {
                        let row = b_xy + r * self.b_stride;
                        self.frames[self.cur_idx].motion_val[0][row..row + 4].fill([0, 0]);
                    }
                }
                if raw_mb_type != 1 {
                    if !self.mc_dir(gb, 0, mode, 1, raw_mb_type == 3) {
                        return false;
                    }
                } else {
                    for r in 0..4 {
                        let row = b_xy + r * self.b_stride;
                        self.frames[self.cur_idx].motion_val[1][row..row + 4].fill([0, 0]);
                    }
                }
            }

            mb_type = MB_TYPE_16X16;
        } else if raw_mb_type == 8 || raw_mb_type == 33 {
            self.intra4x4_pred_mode_cache.fill(-1);

            if raw_mb_type == 8 {
                if self.mb_x > 0 {
                    for i in 0..4 {
                        self.intra4x4_pred_mode_cache[SCAN8[0] - 1 + i * 8] =
                            self.intra4x4_pred_mode[mb_xy - 1][6 - i];
                    }
                    if self.intra4x4_pred_mode_cache[SCAN8[0] - 1] == -1 {
                        self.left_samples_available = 0x5F5F;
                    }
                }
                if self.mb_y > 0 {
                    let top_row = self.intra4x4_pred_mode[mb_xy - self.mb_stride];
                    self.intra4x4_pred_mode_cache[4..8].copy_from_slice(&top_row[0..4]);
                    if self.intra4x4_pred_mode_cache[4] == -1 {
                        self.top_samples_available = 0x33FF;
                    }
                }

                for i in (0..16).step_by(2) {
                    let Some(vlc) = gb.read_interleaved_ue() else {
                        return false;
                    };
                    if vlc >= 25 {
                        return false;
                    }
                    let base = SCAN8[i];
                    let top0 = self.intra4x4_pred_mode_cache[base - 8];
                    let top1 = self.intra4x4_pred_mode_cache[base - 7];
                    let left0 = self.intra4x4_pred_mode_cache[base - 1];
                    let p0 = SVQ3_PRED_1[(top0 + 1) as usize][(left0 + 1) as usize]
                        [SVQ3_PRED_0[vlc as usize][0]];
                    let p1 = SVQ3_PRED_1[(top1 + 1) as usize][(p0 + 1) as usize]
                        [SVQ3_PRED_0[vlc as usize][1]];
                    if p0 == -1 || p1 == -1 {
                        return false;
                    }
                    self.intra4x4_pred_mode_cache[base] = p0;
                    self.intra4x4_pred_mode_cache[base + 1] = p1;
                }
            } else {
                for i in 0..4 {
                    let row = SCAN8[0] + 8 * i;
                    self.intra4x4_pred_mode_cache[row..row + 4].fill(DC_PRED);
                }
            }

            self.intra4x4_pred_mode[mb_xy][0..4]
                .copy_from_slice(&self.intra4x4_pred_mode_cache[4 + 8 * 4..8 + 8 * 4]);
            self.intra4x4_pred_mode[mb_xy][4] = self.intra4x4_pred_mode_cache[7 + 8 * 3];
            self.intra4x4_pred_mode[mb_xy][5] = self.intra4x4_pred_mode_cache[7 + 8 * 2];
            self.intra4x4_pred_mode[mb_xy][6] = self.intra4x4_pred_mode_cache[7 + 8];

            if raw_mb_type == 8 {
                if !check_intra4x4_pred_mode(
                    &mut self.intra4x4_pred_mode_cache,
                    self.top_samples_available,
                    self.left_samples_available,
                ) {
                    return false;
                }
                self.top_samples_available = if self.mb_y == 0 { 0x33FF } else { 0xFFFF };
                self.left_samples_available = if self.mb_x == 0 { 0x5F5F } else { 0xFFFF };
            } else {
                for i in 0..4 {
                    let row = SCAN8[0] + 8 * i;
                    self.intra4x4_pred_mode_cache[row..row + 4].fill(DC_128_PRED);
                }
                self.top_samples_available = 0x33FF;
                self.left_samples_available = 0x5F5F;
            }

            mb_type = MB_TYPE_INTRA4X4;
        } else {
            let idx = (raw_mb_type - 8) as usize;
            if idx >= I_MB_TYPE_INFO.len() || I_MB_TYPE_INFO[idx].0 < 0 {
                return false;
            }
            let dir = I_MB_TYPE_INFO[idx].0;
            let mapped = (dir >> 1) ^ (3 * (dir & 1)) ^ 1;
            let Some(pred_mode) = check_intra_pred_mode(
                self.top_samples_available,
                self.left_samples_available,
                mapped,
                false,
            ) else {
                return false;
            };
            self.intra16x16_pred_mode = pred_mode;
            cbp = I_MB_TYPE_INFO[idx].1 as u8;
            mb_type = MB_TYPE_INTRA16X16;
        }

        if !is_inter(mb_type) && self.pict_type != FrameKind::I {
            for r in 0..4 {
                let row = b_xy + r * self.b_stride;
                self.frames[self.cur_idx].motion_val[0][row..row + 4].fill([0, 0]);
                if self.pict_type == FrameKind::B {
                    self.frames[self.cur_idx].motion_val[1][row..row + 4].fill([0, 0]);
                }
            }
        }
        if !is_intra4x4(mb_type) {
            self.intra4x4_pred_mode[mb_xy].fill(DC_PRED);
        }
        if !is_skip(mb_type) || self.pict_type == FrameKind::B {
            self.nnz_cache[8..15 * 8].fill(0);
        }

        if !is_intra16x16(mb_type) && (!is_skip(mb_type) || self.pict_type == FrameKind::B) {
            let Some(vlc) = gb.read_interleaved_ue() else {
                return false;
            };
            if vlc >= 48 {
                return false;
            }
            cbp = if is_intra(mb_type) {
                GOLOMB_TO_INTRA4X4_CBP[vlc as usize]
            } else {
                GOLOMB_TO_INTER_CBP[vlc as usize]
            };
        }

        if is_intra16x16(mb_type)
            || (self.pict_type != FrameKind::I && self.adaptive_quant && cbp != 0)
        {
            let Some(delta) = gb.read_interleaved_se() else {
                return false;
            };
            let new_qp = self.qscale as i32 + delta;
            if !(0..=31).contains(&new_qp) {
                return false;
            }
            self.qscale = new_qp as usize;
        }

        if is_intra16x16(mb_type) {
            self.mb_luma_dc.fill(0);
            if !Self::decode_block(gb, &mut self.mb_luma_dc, 0, 1) {
                return false;
            }
        }

        if cbp != 0 {
            let start_idx = usize::from(is_intra16x16(mb_type));
            let kind = if self.qscale < 24 && is_intra4x4(mb_type) {
                2
            } else {
                1
            };

            for i in 0..4 {
                if (cbp & (1 << i)) != 0 {
                    for j in 0..4 {
                        let k = if start_idx != 0 {
                            (j & 1) + 2 * (i & 1) + 2 * (j & 2) + 4 * (i & 2)
                        } else {
                            4 * i + j
                        };
                        self.nnz_cache[SCAN8[k]] = 1;
                        if !Self::decode_block(gb, &mut self.mb[16 * k..16 * (k + 1)], start_idx, kind)
                        {
                            return false;
                        }
                    }
                }
            }

            if (cbp & 0x30) != 0 {
                for i in 1..3 {
                    if !Self::decode_block(gb, &mut self.mb[16 * 16 * i..], 0, 3) {
                        return false;
                    }
                }
                if (cbp & 0x20) != 0 {
                    for i in 1..3 {
                        for j in 0..4 {
                            let k = 16 * i + j;
                            self.nnz_cache[SCAN8[k]] = 1;
                            if !Self::decode_block(gb, &mut self.mb[16 * k..16 * (k + 1)], 1, 1) {
                                return false;
                            }
                        }
                    }
                }
            }
        }

        self.cbp = cbp;
        self.frames[self.cur_idx].mb_type[mb_xy] = mb_type as i32;

        if is_intra(mb_type) {
            let Some(chroma_mode) = check_intra_pred_mode(
                self.top_samples_available,
                self.left_samples_available,
                DC_PRED8X8,
                true,
            ) else {
                return false;
            };
            self.chroma_pred_mode = chroma_mode;
        }

        true
    }

    fn reconstruct_mb(&mut self) {
        let mb_type = self.frames[self.cur_idx].mb_type[self.mb_xy] as u32;
        let y_base = (self.mb_x + self.mb_y * self.y_stride) * 16;
        let c_base = self.mb_x * 8 + self.mb_y * self.c_stride * 8;
        let qscale = self.qscale;

        if is_intra(mb_type) {
            pred8x8(
                &mut self.frames[self.cur_idx].planes[1],
                c_base,
                self.c_stride,
                self.chroma_pred_mode,
            );
            pred8x8(
                &mut self.frames[self.cur_idx].planes[2],
                c_base,
                self.c_stride,
                self.chroma_pred_mode,
            );

            if is_intra4x4(mb_type) {
                for (i, &scan_idx) in SCAN8[..16].iter().enumerate() {
                    let base = y_base + self.block_offset[i];
                    let dir = self.intra4x4_pred_mode_cache[scan_idx];
                    if dir == DIAG_DOWN_LEFT_PRED || dir == VERT_LEFT_PRED {
                        debug_assert!(self.mb_y > 0 || self.y_stride <= self.block_offset[i]);
                    }
                    pred4x4(
                        &mut self.frames[self.cur_idx].planes[0],
                        base,
                        self.y_stride,
                        dir,
                    );
                    if self.nnz_cache[scan_idx] != 0 {
                        add_idct(
                            &mut self.frames[self.cur_idx].planes[0],
                            base,
                            self.y_stride,
                            &mut self.mb[16 * i..16 * (i + 1)],
                            qscale,
                            0,
                        );
                    }
                }
            } else {
                pred16x16(
                    &mut self.frames[self.cur_idx].planes[0],
                    y_base,
                    self.y_stride,
                    self.intra16x16_pred_mode,
                );
                luma_dc_dequant_idct(&mut self.mb, &self.mb_luma_dc, qscale);
            }
        }

        if !is_intra4x4(mb_type) {
            let dc_mode = u8::from(is_intra(mb_type));
            for (i, &scan_idx) in SCAN8[..16].iter().enumerate() {
                if self.nnz_cache[scan_idx] != 0 || self.mb[16 * i] != 0 {
                    let base = y_base + self.block_offset[i];
                    add_idct(
                        &mut self.frames[self.cur_idx].planes[0],
                        base,
                        self.y_stride,
                        &mut self.mb[16 * i..16 * (i + 1)],
                        qscale,
                        dc_mode,
                    );
                }
            }
        }

        if (self.cbp & 0x30) != 0 {
            chroma_dc_dequant_idct(&mut self.mb[16 * 16..]);
            chroma_dc_dequant_idct(&mut self.mb[16 * 16 * 2..]);
            let c_qp = (CHROMA_QP_8BIT[qscale + 12] - 12) as usize;
            for p in 1..3 {
                let start = p * 16;
                for (off, &scan_idx) in SCAN8[start..start + 4].iter().enumerate() {
                    let i = start + off;
                    if self.nnz_cache[scan_idx] != 0 || self.mb[16 * i] != 0 {
                        let base = c_base + self.block_offset[i];
                        add_idct(
                            &mut self.frames[self.cur_idx].planes[p],
                            base,
                            self.c_stride,
                            &mut self.mb[16 * i..16 * (i + 1)],
                            c_qp,
                            2,
                        );
                    }
                }
            }
        }
    }

    fn decode_packet(&mut self, packet: &[u8], pts_ns: i64) -> Option<Vec<(DecodedFrame, i64)>> {
        if packet.len() < self.mb_width * self.mb_height / 8 {
            return None;
        }

        self.mb_x = 0;
        self.mb_y = 0;
        self.mb_xy = 0;
        let mut pkt_byte = 0usize;

        let (mut slice_bit_pos, mut slice_bits) = self.decode_slice_header(packet, &mut pkt_byte)?;
        self.pict_type = self.slice_type;

        if self.pict_type == FrameKind::B {
            self.frame_num_offset = self.slice_num - self.prev_frame_num;
            if self.frame_num_offset < 0 {
                self.frame_num_offset += 256;
            }
            if self.frame_num_offset == 0 || self.frame_num_offset >= self.prev_frame_num_offset {
                return None;
            }
        } else {
            self.prev_frame_num = self.frame_num;
            self.frame_num = self.slice_num;
            self.prev_frame_num_offset = self.frame_num - self.prev_frame_num;
            if self.prev_frame_num_offset < 0 {
                self.prev_frame_num_offset += 256;
            }
        }

        if self.pict_type != FrameKind::B {
            std::mem::swap(&mut self.next_idx, &mut self.last_idx);
        }

        self.frames[self.cur_idx].valid = true;
        self.frames[self.cur_idx].pts_ns = pts_ns;

        if self.pict_type != FrameKind::I {
            if !self.frames[self.last_idx].valid {
                self.frames[self.last_idx].reset_blank(self.c_stride, self.height);
            }
            if self.pict_type == FrameKind::B && !self.frames[self.next_idx].valid {
                self.frames[self.next_idx].reset_blank(self.c_stride, self.height);
            }
        }

        for m in 0..2 {
            for i in 0..4 {
                for j in -1isize..4 {
                    self.ref_cache[m][(SCAN8[0] as isize + 8 * i as isize + j) as usize] = 1;
                }
                if i < 3 {
                    self.ref_cache[m][SCAN8[0] + 8 * i + 4] = PART_NOT_AVAILABLE;
                }
            }
        }

        let mut slice_buf = std::mem::take(&mut self.slice_buf);
        for mb_y in 0..self.mb_height {
            self.mb_y = mb_y;
            for mb_x in 0..self.mb_width {
                self.mb_x = mb_x;
                self.mb_xy = mb_x + mb_y * self.mb_stride;

                let (need_next_slice, next_pos) = {
                    let gb = Svq3BitReader::with_bit_len(&slice_buf, slice_bits);
                    let mut gb_cur = gb;
                    gb_cur.bit_pos = slice_bit_pos;
                    let left = gb_cur.bits_left();
                    let need = left <= 7
                        && ((gb_cur.bit_pos & 7) == 0 || gb_cur.show_bits(left & 7) == 0);
                    (need, gb_cur.bit_pos)
                };
                slice_bit_pos = next_pos;

                if need_next_slice {
                    self.slice_buf = slice_buf;
                    let Some((pos, bits)) = self.decode_slice_header(packet, &mut pkt_byte) else {
                        self.frames[self.cur_idx].valid = false;
                        self.mb.fill(0);
                        return None;
                    };
                    slice_buf = std::mem::take(&mut self.slice_buf);
                    slice_bit_pos = pos;
                    slice_bits = bits;
                }

                let mut gb = Svq3BitReader::with_bit_len(&slice_buf, slice_bits);
                gb.bit_pos = slice_bit_pos;

                let Some(mut mb_type) = gb.read_interleaved_ue() else {
                    self.slice_buf = slice_buf;
                    self.frames[self.cur_idx].valid = false;
                    self.mb.fill(0);
                    return None;
                };
                if self.pict_type == FrameKind::I {
                    mb_type = mb_type.saturating_add(8);
                } else if self.pict_type == FrameKind::B && mb_type >= 4 {
                    mb_type = mb_type.saturating_add(4);
                }
                if mb_type > 33 || !self.decode_mb(&mut gb, mb_type) {
                    self.slice_buf = slice_buf;
                    self.frames[self.cur_idx].valid = false;
                    self.mb.fill(0);
                    return None;
                }
                slice_bit_pos = gb.bit_pos;

                if mb_type != 0 || self.cbp != 0 {
                    self.reconstruct_mb();
                }

                if self.pict_type != FrameKind::B && !self.low_delay {
                    self.frames[self.cur_idx].mb_type[self.mb_xy] =
                        if self.pict_type == FrameKind::P && mb_type < 8 {
                            mb_type as i32 - 1
                        } else {
                            -1
                        };
                }
            }
        }
        self.slice_buf = slice_buf;

        let mut out = Vec::new();
        if self.pict_type == FrameKind::B || self.low_delay {
            let f = self.export_frame(self.cur_idx);
            out.push((f, self.frames[self.cur_idx].pts_ns));
        } else if self.frames[self.last_idx].valid {
            let f = self.export_frame(self.last_idx);
            out.push((f, self.frames[self.last_idx].pts_ns));
        }

        if self.pict_type != FrameKind::B {
            std::mem::swap(&mut self.cur_idx, &mut self.next_idx);
        } else {
            self.frames[self.cur_idx].valid = false;
        }

        Some(out)
    }
}

impl FrameCodec for Svq3Decoder {
    fn decode_frame(&mut self, _packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        None
    }

    fn decode_frames(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        _keyframe: bool,
    ) -> Vec<(DecodedFrame, i64)> {
        if packet.is_empty() {
            return Vec::new();
        }
        self.decode_packet(packet, pts_ns).unwrap_or_default()
    }

    fn flush_frames(&mut self) -> Vec<(DecodedFrame, i64)> {
        if !self.low_delay && self.frames[self.next_idx].valid {
            let f = self.export_frame(self.next_idx);
            let pts = self.frames[self.next_idx].pts_ns;
            self.frames[self.next_idx].valid = false;
            vec![(f, pts)]
        } else {
            Vec::new()
        }
    }

    fn reset_codec(&mut self) {
        for slot in &mut self.frames {
            slot.valid = false;
            slot.pts_ns = 0;
            slot.mb_type.fill(-1);
        }
        for entry in &mut self.intra4x4_pred_mode {
            entry.fill(-1);
        }
        self.frame_num = 0;
        self.prev_frame_num = 0;
        self.frame_num_offset = 0;
        self.prev_frame_num_offset = 0;
        self.mb.fill(0);
        self.mb_luma_dc.fill(0);
        self.nnz_cache.fill(0);
    }
}
