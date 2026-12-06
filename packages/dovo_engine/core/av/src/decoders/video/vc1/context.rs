use super::bits::{Vc1PacketBuffer, Vc1Vlc};
use super::headers::{Vc1PanScanWindow, Vc1Sequence};
use super::interpolation::Vc1McScratch;
use std::sync::Arc;

use super::picture::{Vc1Intensity, Vc1Picture};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Vc1PictureType {
    I,
    P,
    B,
    Bi,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Vc1FrameCoding {
    Progressive = 0,
    Frame = 1,
    Field = 2,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Vc1MvMode {
    HalfPelBilinear,
    OneMv,
    HalfPel,
    Mixed,
    Intensity,
}

pub mod tt {
    pub const T8X8: i32 = 0;
    pub const T8X4_BOTTOM: i32 = 1;
    pub const T8X4_TOP: i32 = 2;
    pub const T8X4: i32 = 3;
    pub const T4X8_RIGHT: i32 = 4;
    pub const T4X8_LEFT: i32 = 5;
    pub const T4X8: i32 = 6;
    pub const T4X4: i32 = 7;

    pub const FROM_TTBLK: [[i32; 8]; 3] = [
        [T8X4, T4X8, T8X8, T4X4, T8X4_TOP, T8X4_BOTTOM, T4X8_RIGHT, T4X8_LEFT],
        [T8X8, T4X8_RIGHT, T4X8_LEFT, T4X4, T8X4, T4X8, T8X4_BOTTOM, T8X4_TOP],
        [T8X8, T4X8, T4X4, T8X4_BOTTOM, T4X8_RIGHT, T4X8_LEFT, T8X4, T8X4_TOP],
    ];

    pub const FROM_TTFRM: [i32; 4] = [T8X8, T8X4, T4X8, T4X4];
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Vc1BType {
    Backward,
    Forward,
    Interpolated,
    Direct,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Vc1IntensityTarget {
    Forward,
    CurrentFrame,
}

#[derive(Clone, Copy, Debug)]
pub struct Vc1IntensityOp {
    pub target: Vc1IntensityTarget,
    pub parity: usize,
    pub scale: i32,
    pub shift: i32,
}

pub struct Vc1PlaneView {
    pub base: *mut u8,
    pub stride: usize,
    pub width: usize,
    pub height: usize,
}

pub struct Vc1IntraView {
    pub base: *mut i16,
    pub stride: usize,
}

/// Complete per-picture decoding state for VC-1 / WMV3.
pub struct Vc1Context {
    pub seq: Vc1Sequence,
    // Geometry
    pub width: usize,
    pub height: usize,
    pub mb_width: usize,
    pub mb_height_frame: usize,
    pub mb_height: usize,
    pub b8_stride: usize,
    pub mb_stride: usize,

    // Picture header
    pub pict_type: Vc1PictureType,
    pub is_bi: bool,
    pub fcm: Vc1FrameCoding,
    pub skipped_picture: bool,
    pub fptype: i32,
    pub second_field: bool,
    pub cur_field_type: usize,
    pub tff: bool,
    pub rnd: i32,
    pub bfraction: i32,
    pub refdist: i32,
    pub frfd: i32,
    pub brfd: i32,
    pub pqindex: i32,
    pub pq: i32,
    pub halfpq: i32,
    pub pquantizer: i32,
    pub dquantfrm: bool,
    pub dqprofile: i32,
    pub dqsbedge: i32,
    pub dqbilevel: bool,
    pub altpq: i32,
    pub rangeredfrm: bool,
    pub mvrange: i32,
    pub dmvrange: i32,
    pub kx: i32,
    pub ky: i32,
    pub range_x: i32,
    pub range_y: i32,
    pub mv_mode: Vc1MvMode,
    pub mv_mode2: Vc1MvMode,
    pub quarter_sample: bool,
    pub mspel: bool,
    pub numref: i32,
    pub reffield: usize,
    pub ref_field_type: [usize; 2],
    pub four_mv_switch: bool,
    pub intcomp: bool,
    pub mb_mode_vlc: Option<&'static Vc1Vlc>,
    pub mv_vlc: Option<&'static Vc1Vlc>,
    pub cbp_vlc: Option<&'static Vc1Vlc>,
    pub two_mv_vlc: Option<&'static Vc1Vlc>,
    pub four_mv_vlc: Option<&'static Vc1Vlc>,
    pub mv_table_index: usize,
    pub ttmbf: bool,
    pub ttfrm: i32,
    pub tt_index: usize,
    pub c_ac_table: usize,
    pub y_ac_table: usize,
    pub dc_table: usize,
    pub condover: i32,
    pub coding_set: usize,
    pub coding_set2: usize,
    pub esc3_level_length: i32,
    pub esc3_run_length: i32,
    pub rptfrm: i32,
    pub rff: bool,
    pub pan_scan: Vec<Vc1PanScanWindow>,
    pub x8_picture: bool,
    pub respic: i32,
    pub multires_scale: i32,

    // Bitplanes
    pub plane_mv_type: Vec<u8>,
    pub plane_skip: Vec<u8>,
    pub plane_direct: Vec<u8>,
    pub plane_ac_pred: Vec<u8>,
    pub plane_overflags: Vec<u8>,
    pub plane_field_tx: Vec<u8>,
    pub plane_forward: Vec<u8>,
    pub raw_mv_type: bool,
    pub raw_skip: bool,
    pub raw_direct: bool,
    pub raw_ac_pred: bool,
    pub raw_overflags: bool,
    pub raw_field_tx: bool,
    pub raw_forward: bool,

    // Block grid
    pub mv: [Vec<[i16; 2]>; 2],
    pub mv_field: [Vec<u8>; 2],
    pub blk_intra: Vec<u8>,
    pub blk_field_mv: Vec<u8>,
    pub dc_luma: Vec<i16>,
    pub ac_luma: Vec<i16>,
    pub coded_block: Vec<u8>,

    // Macroblock grid
    pub dc_cb: Vec<i16>,
    pub dc_cr: Vec<i16>,
    pub ac_cb: Vec<i16>,
    pub ac_cr: Vec<i16>,
    pub qscale: Vec<u8>,
    pub mb_intra_bits: Vec<u8>,
    pub cbp_bits: Vec<u32>,
    pub tt_bits: Vec<u32>,
    pub chroma_mv: Vec<[i16; 2]>,
    pub chroma_mv_field: Vec<u8>,
    pub field_tx: Vec<u8>,
    pub overlap_mb: Vec<u8>,
    pub slice_top: Vec<u8>,

    // Pictures (cur / fwd / bwd)
    pub cur: Vc1Picture,
    pub fwd: Option<Arc<Vc1Picture>>,
    pub bwd: Option<Arc<Vc1Picture>>,
    /// Intensity compensation of `fwd`, `bwd` and `cur` as references; the decoder keeps it with
    /// the anchors between pictures.
    pub fwd_ic: Vc1Intensity,
    pub bwd_ic: Vc1Intensity,
    pub cur_ic: Vc1Intensity,
    pub intra_planes: [Vec<i16>; 3],
    pub intra_strides: [usize; 3],

    pub pending_intensity: Vec<Vc1IntensityOp>,
    pub ref_maps: [[u8; 256]; 12],
    pub ref_map_in_use: [bool; 12],

    pub scratch: Vc1McScratch,
    pub blocks: [i16; 6 * 64],
    pub bits: Vc1PacketBuffer,

    // Per-MB decode state
    pub mb_x: usize,
    pub mb_y: usize,
    pub first_slice_line: bool,
    pub mb_intra: bool,
    pub ac_pred: bool,
    pub cur_mv: [[[i32; 2]; 4]; 2],
    pub bmv_type: Vc1BType,
}

impl Default for Vc1Context {
    fn default() -> Self {
        Self::new()
    }
}

impl Vc1Context {
    pub fn new() -> Self {
        Self {
            seq: Vc1Sequence::default(),
            width: 0,
            height: 0,
            mb_width: 0,
            mb_height_frame: 0,
            mb_height: 0,
            b8_stride: 0,
            mb_stride: 0,
            pict_type: Vc1PictureType::I,
            is_bi: false,
            fcm: Vc1FrameCoding::Progressive,
            skipped_picture: false,
            fptype: 0,
            second_field: false,
            cur_field_type: 0,
            tff: true,
            rnd: 0,
            bfraction: 128,
            refdist: 0,
            frfd: 0,
            brfd: 0,
            pqindex: 1,
            pq: 1,
            halfpq: 0,
            pquantizer: 1,
            dquantfrm: false,
            dqprofile: 0,
            dqsbedge: 0,
            dqbilevel: false,
            altpq: 1,
            rangeredfrm: false,
            mvrange: 0,
            dmvrange: 0,
            kx: 9,
            ky: 8,
            range_x: 256,
            range_y: 128,
            mv_mode: Vc1MvMode::OneMv,
            mv_mode2: Vc1MvMode::OneMv,
            quarter_sample: true,
            mspel: true,
            numref: 0,
            reffield: 0,
            ref_field_type: [0, 0],
            four_mv_switch: false,
            intcomp: false,
            mb_mode_vlc: None,
            mv_vlc: None,
            cbp_vlc: None,
            two_mv_vlc: None,
            four_mv_vlc: None,
            mv_table_index: 0,
            ttmbf: true,
            ttfrm: 0,
            tt_index: 0,
            c_ac_table: 0,
            y_ac_table: 0,
            dc_table: 0,
            condover: 0,
            coding_set: 0,
            coding_set2: 0,
            esc3_level_length: 0,
            esc3_run_length: 0,
            rptfrm: 0,
            rff: false,
            pan_scan: Vec::new(),
            x8_picture: false,
            respic: 0,
            multires_scale: 0,
            plane_mv_type: Vec::new(),
            plane_skip: Vec::new(),
            plane_direct: Vec::new(),
            plane_ac_pred: Vec::new(),
            plane_overflags: Vec::new(),
            plane_field_tx: Vec::new(),
            plane_forward: Vec::new(),
            raw_mv_type: false,
            raw_skip: false,
            raw_direct: false,
            raw_ac_pred: false,
            raw_overflags: false,
            raw_field_tx: false,
            raw_forward: false,
            mv: [Vec::new(), Vec::new()],
            mv_field: [Vec::new(), Vec::new()],
            blk_intra: Vec::new(),
            blk_field_mv: Vec::new(),
            dc_luma: Vec::new(),
            ac_luma: Vec::new(),
            coded_block: Vec::new(),
            dc_cb: Vec::new(),
            dc_cr: Vec::new(),
            ac_cb: Vec::new(),
            ac_cr: Vec::new(),
            qscale: Vec::new(),
            mb_intra_bits: Vec::new(),
            cbp_bits: Vec::new(),
            tt_bits: Vec::new(),
            chroma_mv: Vec::new(),
            chroma_mv_field: Vec::new(),
            field_tx: Vec::new(),
            overlap_mb: Vec::new(),
            slice_top: Vec::new(),
            cur: Vc1Picture::new(0, 0, 0, 0),
            fwd: None,
            bwd: None,
            fwd_ic: Vc1Intensity::default(),
            bwd_ic: Vc1Intensity::default(),
            cur_ic: Vc1Intensity::default(),
            intra_planes: [Vec::new(), Vec::new(), Vec::new()],
            intra_strides: [0, 0, 0],
            pending_intensity: Vec::new(),
            ref_maps: [[0; 256]; 12],
            ref_map_in_use: [false; 12],
            scratch: Vc1McScratch::default(),
            blocks: [0; 6 * 64],
            bits: Vc1PacketBuffer::new(),
            mb_x: 0,
            mb_y: 0,
            first_slice_line: true,
            mb_intra: false,
            ac_pred: false,
            cur_mv: [[[0; 2]; 4]; 2],
            bmv_type: Vc1BType::Backward,
        }
    }

    #[inline]
    pub fn field_mode(&self) -> bool {
        self.fcm == Vc1FrameCoding::Field
    }

    pub fn configure(&mut self, w: usize, h: usize) {
        if w == self.width && h == self.height {
            return;
        }
        self.width = w;
        self.height = h;
        self.mb_width = (w + 15) >> 4;
        self.mb_height_frame = (((h + 15) >> 4) + 1) & !1;
        self.mb_height = self.mb_height_frame;
        self.b8_stride = 2 * self.mb_width + 2;
        self.mb_stride = self.mb_width + 2;

        let blocks_count = self.b8_stride * (2 * self.mb_height_frame + 2);
        let mb_count = self.mb_stride * (self.mb_height_frame + 2);
        let plane_count = self.mb_width * self.mb_height_frame;

        self.plane_mv_type = vec![0; plane_count.max(1)];
        self.plane_skip = vec![0; plane_count.max(1)];
        self.plane_direct = vec![0; plane_count.max(1)];
        self.plane_ac_pred = vec![0; plane_count.max(1)];
        self.plane_overflags = vec![0; plane_count.max(1)];
        self.plane_field_tx = vec![0; plane_count.max(1)];
        self.plane_forward = vec![0; plane_count.max(1)];

        self.mv = [vec![[0, 0]; blocks_count.max(1)], vec![[0, 0]; blocks_count.max(1)]];
        self.mv_field = [vec![0; blocks_count.max(1)], vec![0; blocks_count.max(1)]];
        self.blk_intra = vec![0; blocks_count.max(1)];
        self.blk_field_mv = vec![0; blocks_count.max(1)];
        self.dc_luma = vec![0; blocks_count.max(1)];
        self.ac_luma = vec![0; blocks_count.max(1) * 16];
        self.coded_block = vec![0; blocks_count.max(1)];

        self.dc_cb = vec![0; mb_count.max(1)];
        self.dc_cr = vec![0; mb_count.max(1)];
        self.ac_cb = vec![0; mb_count.max(1) * 16];
        self.ac_cr = vec![0; mb_count.max(1) * 16];
        self.qscale = vec![0; mb_count.max(1)];
        self.mb_intra_bits = vec![0; mb_count.max(1)];
        self.cbp_bits = vec![0; mb_count.max(1)];
        self.tt_bits = vec![0; mb_count.max(1)];
        self.chroma_mv = vec![[0, 0]; mb_count.max(1)];
        self.chroma_mv_field = vec![0; mb_count.max(1)];
        self.field_tx = vec![0; mb_count.max(1)];
        self.overlap_mb = vec![0; mb_count.max(1)];
        self.slice_top = vec![0; self.mb_height_frame + 1];

        let lw = self.mb_width * 16;
        let lh = self.mb_height_frame * 16;
        self.intra_strides = [lw, lw >> 1, lw >> 1];
        self.intra_planes = [
            vec![0; lw * lh],
            vec![0; (lw >> 1) * (lh >> 1)],
            vec![0; (lw >> 1) * (lh >> 1)],
        ];
    }

    #[inline]
    pub fn block_index(&self, x: isize, y: isize, n: usize) -> usize {
        let by = 2 * y + ((n >> 1) as isize) + 1;
        let bx = 2 * x + ((n & 1) as isize) + 1;
        ((by as usize) * self.b8_stride) + (bx as usize)
    }

    #[inline]
    pub fn mb_index(&self, x: isize, y: isize) -> usize {
        ((y + 1) as usize) * self.mb_stride + ((x + 1) as usize)
    }

    #[inline]
    pub fn plane_index(&self, x: usize, y: usize) -> usize {
        y * self.mb_width + x
    }

    pub fn reset_picture_state(&mut self) {
        self.mv[0].fill([0, 0]);
        self.mv[1].fill([0, 0]);
        self.mv_field[0].fill(0);
        self.mv_field[1].fill(0);
        self.blk_intra.fill(0);
        self.blk_field_mv.fill(0);
        self.dc_luma.fill(0);
        self.ac_luma.fill(0);
        self.coded_block.fill(0);
        self.dc_cb.fill(0);
        self.dc_cr.fill(0);
        self.ac_cb.fill(0);
        self.ac_cr.fill(0);
        self.qscale.fill(0);
        self.mb_intra_bits.fill(0);
        self.cbp_bits.fill(0);
        self.tt_bits.fill(0);
        self.chroma_mv.fill([0, 0]);
        self.chroma_mv_field.fill(0);
        self.field_tx.fill(0);
        self.overlap_mb.fill(0);
        self.slice_top.fill(0);
        if !self.slice_top.is_empty() {
            self.slice_top[0] = 1;
        }
        self.esc3_level_length = 0;
        self.esc3_run_length = 0;
    }

    pub fn destination(&mut self, p: usize) -> Vc1PlaneView {
        let field = usize::from(self.field_mode());
        let second = self.field_mode() && self.cur_field_type == 1;
        let lines = if p == 0 {
            self.mb_height * 16
        } else {
            self.mb_height * 8
        };
        let plane = self.cur.frame.plane_mut(p);
        let base = plane.ptr_mut(0, if second { 1 } else { 0 });
        Vc1PlaneView {
            base,
            stride: plane.stride << field,
            width: plane.width,
            height: lines,
        }
    }

    pub fn intra_destination(&mut self, p: usize) -> Vc1IntraView {
        let s = self.intra_strides[p];
        let offset = if self.field_mode() && self.cur_field_type == 1 {
            s
        } else {
            0
        };
        let base = unsafe { self.intra_planes[p].as_mut_ptr().add(offset) };
        Vc1IntraView {
            base,
            stride: s << usize::from(self.field_mode()),
        }
    }

    #[inline]
    pub fn is_slice_top(&self, row: usize) -> bool {
        row == 0 || self.slice_top[row] != 0
    }

    #[inline]
    pub fn is_slice_bottom(&self, row: usize) -> bool {
        row + 1 >= self.mb_height || self.slice_top[row + 1] != 0
    }

}
