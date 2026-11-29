use super::codes::Vc1Codes;
use super::context::{
    tt, Vc1Context, Vc1FrameCoding, Vc1IntensityOp, Vc1IntensityTarget, Vc1MvMode,
    Vc1PictureType,
};
use super::headers::Vc1PanScanWindow;
use super::tables::{BFRACTION, PQUANT};

const PMODE: [[Vc1MvMode; 5]; 2] = [
    [
        Vc1MvMode::HalfPelBilinear,
        Vc1MvMode::OneMv,
        Vc1MvMode::HalfPel,
        Vc1MvMode::Intensity,
        Vc1MvMode::Mixed,
    ],
    [
        Vc1MvMode::OneMv,
        Vc1MvMode::Mixed,
        Vc1MvMode::HalfPel,
        Vc1MvMode::Intensity,
        Vc1MvMode::HalfPelBilinear,
    ],
];

const PMODE2: [[Vc1MvMode; 4]; 2] = [
    [
        Vc1MvMode::HalfPelBilinear,
        Vc1MvMode::OneMv,
        Vc1MvMode::HalfPel,
        Vc1MvMode::Mixed,
    ],
    [
        Vc1MvMode::OneMv,
        Vc1MvMode::Mixed,
        Vc1MvMode::HalfPel,
        Vc1MvMode::HalfPelBilinear,
    ],
];

#[derive(Clone, Copy)]
enum BitplaneTarget {
    MvType,
    Skip,
    Direct,
    AcPred,
    Overflags,
    FieldTx,
    Forward,
}

impl Vc1Context {
    fn bitplane_mut(&mut self, target: BitplaneTarget) -> &mut Vec<u8> {
        match target {
            BitplaneTarget::MvType => &mut self.plane_mv_type,
            BitplaneTarget::Skip => &mut self.plane_skip,
            BitplaneTarget::Direct => &mut self.plane_direct,
            BitplaneTarget::AcPred => &mut self.plane_ac_pred,
            BitplaneTarget::Overflags => &mut self.plane_overflags,
            BitplaneTarget::FieldTx => &mut self.plane_field_tx,
            BitplaneTarget::Forward => &mut self.plane_forward,
        }
    }

    fn decode_bitplane(&mut self, target: BitplaneTarget) -> bool {
        let width = self.mb_width;
        let height = self.mb_height;
        let stride = self.mb_width;
        if width == 0 || height == 0 {
            return true;
        }
        let codes = Vc1Codes::shared();
        let invert = self.bits.bit();
        let imode = self.bits.vlc(&codes.imode);
        let mut buf = vec![0u8; width * height];

        match imode {
            0 => return true,
            1 | 2 => {
                let mut p = 0usize;
                let mut y = 0usize;
                if ((width * height) & 1) == 1 {
                    buf[p] = self.bits.bit() as u8;
                    p += 1;
                    y = 1;
                }
                while y < width * height {
                    let code = self.bits.vlc(&codes.norm2);
                    buf[p] = (code & 1) as u8;
                    buf[p + 1] = (code >> 1) as u8;
                    p += 2;
                    y += 2;
                }
            }
            3 | 4 => {
                if height.is_multiple_of(3) && !width.is_multiple_of(3) {
                    let mut y = 0;
                    while y < height {
                        let mut x = width & 1;
                        while x < width {
                            let code = self.bits.vlc(&codes.norm6);
                            let idx = y * stride + x;
                            buf[idx] = (code & 1) as u8;
                            buf[idx + 1] = ((code >> 1) & 1) as u8;
                            buf[idx + stride] = ((code >> 2) & 1) as u8;
                            buf[idx + stride + 1] = ((code >> 3) & 1) as u8;
                            buf[idx + 2 * stride] = ((code >> 4) & 1) as u8;
                            buf[idx + 2 * stride + 1] = ((code >> 5) & 1) as u8;
                            x += 2;
                        }
                        y += 3;
                    }
                    if (width & 1) == 1 {
                        self.decode_col_skip(&mut buf, 0, 1, height, stride);
                    }
                } else {
                    let mut y = height & 1;
                    while y < height {
                        let mut x = width % 3;
                        while x < width {
                            let code = self.bits.vlc(&codes.norm6);
                            let idx = y * stride + x;
                            buf[idx] = (code & 1) as u8;
                            buf[idx + 1] = ((code >> 1) & 1) as u8;
                            buf[idx + 2] = ((code >> 2) & 1) as u8;
                            buf[idx + stride] = ((code >> 3) & 1) as u8;
                            buf[idx + stride + 1] = ((code >> 4) & 1) as u8;
                            buf[idx + stride + 2] = ((code >> 5) & 1) as u8;
                            x += 3;
                        }
                        y += 2;
                    }
                    let x = width % 3;
                    if x > 0 {
                        self.decode_col_skip(&mut buf, 0, x, height, stride);
                    }
                    if (height & 1) == 1 {
                        self.decode_row_skip(&mut buf, x, width - x, 1, stride);
                    }
                }
            }
            5 => self.decode_row_skip(&mut buf, 0, width, height, stride),
            6 => self.decode_col_skip(&mut buf, 0, width, height, stride),
            _ => return true,
        }

        if imode == 2 || imode == 4 {
            let inv = invert as u8;
            buf[0] ^= inv;
            for x in 1..width {
                buf[x] ^= buf[x - 1];
            }
            for y in 1..height {
                let r = y * stride;
                buf[r] ^= buf[r - stride];
                for x in 1..width {
                    if buf[r + x - 1] != buf[r + x - stride] {
                        buf[r + x] ^= inv;
                    } else {
                        buf[r + x] ^= buf[r + x - 1];
                    }
                }
            }
        } else if invert == 1 {
            for b in &mut buf {
                *b ^= 1;
            }
        }

        let dst = self.bitplane_mut(target);
        let copy_len = dst.len().min(buf.len());
        dst[..copy_len].copy_from_slice(&buf[..copy_len]);
        false
    }

    fn decode_row_skip(
        &mut self,
        plane: &mut [u8],
        start: usize,
        width: usize,
        height: usize,
        stride: usize,
    ) {
        for y in 0..height {
            let r = start + y * stride;
            if self.bits.bit() == 0 {
                plane[r..r + width].fill(0);
            } else {
                for x in 0..width {
                    plane[r + x] = self.bits.bit() as u8;
                }
            }
        }
    }

    fn decode_col_skip(
        &mut self,
        plane: &mut [u8],
        start: usize,
        width: usize,
        height: usize,
        stride: usize,
    ) {
        for x in 0..width {
            if self.bits.bit() == 0 {
                for y in 0..height {
                    plane[start + y * stride + x] = 0;
                }
            } else {
                for y in 0..height {
                    plane[start + y * stride + x] = self.bits.bit() as u8;
                }
            }
        }
    }

    fn read_quantizer(&mut self) -> bool {
        self.pqindex = self.bits.read(5);
        if self.pqindex <= 0 {
            return false;
        }
        let table = usize::from(self.seq.quantizer_mode != 0);
        self.pq = PQUANT[table][self.pqindex as usize];
        self.halfpq = if self.pqindex < 9 {
            self.bits.bit()
        } else {
            0
        };
        self.pquantizer = match self.seq.quantizer_mode {
            0 => i32::from(self.pqindex < 9),
            2 => 0,
            1 => self.bits.bit(),
            _ => 1,
        };
        self.dquantfrm = false;
        true
    }

    fn read_vop_dquant(&mut self) {
        if self.seq.dquant != 2 {
            self.dquantfrm = self.bits.flag();
            if !self.dquantfrm {
                return;
            }
            self.dqprofile = self.bits.read(2);
            match self.dqprofile {
                1 | 2 => self.dqsbedge = self.bits.read(2),
                3 => {
                    self.dqbilevel = self.bits.flag();
                    if !self.dqbilevel {
                        self.halfpq = 0;
                        return;
                    }
                }
                _ => {}
            }
        } else {
            self.dquantfrm = true;
            self.dqprofile = 0;
        }
        let diff = self.bits.read(3);
        self.altpq = if diff == 7 {
            self.bits.read(5)
        } else {
            self.pq + diff + 1
        };
    }

    fn set_mv_range(&mut self) {
        self.kx = self.mvrange + 9 + (self.mvrange >> 1);
        self.ky = self.mvrange + 8;
        self.range_x = 1 << (self.kx - 1);
        self.range_y = 1 << (self.ky - 1);
    }

    fn set_tt_index(&mut self) {
        self.tt_index = if self.pq < 5 {
            0
        } else if self.pq < 13 {
            1
        } else {
            2
        };
    }

    fn read_transform_type(&mut self) {
        if self.seq.vs_transform {
            self.ttmbf = self.bits.flag();
            self.ttfrm = if self.ttmbf {
                tt::FROM_TTFRM[self.bits.read(2) as usize]
            } else {
                tt::T8X8
            };
        } else {
            self.ttmbf = true;
            self.ttfrm = tt::T8X8;
        }
    }

    fn set_motion_precision(&mut self, mode: Vc1MvMode) {
        self.quarter_sample =
            mode != Vc1MvMode::HalfPel && mode != Vc1MvMode::HalfPelBilinear;
        self.mspel = mode != Vc1MvMode::HalfPelBilinear;
    }

    fn read_bfraction(&mut self) -> bool {
        let index = self.bits.vlc(&Vc1Codes::shared().bfraction);
        if index < 0 || (index as usize) >= BFRACTION.len() || BFRACTION[index as usize] < 0 {
            return false;
        }
        self.bfraction = BFRACTION[index as usize];
        true
    }

    fn select_coding_sets(&mut self) {
        let intra = self.pict_type == Vc1PictureType::I || self.is_bi;
        let y = if intra {
            self.y_ac_table
        } else {
            self.c_ac_table
        };
        self.coding_set = match y {
            0 => {
                if self.pqindex <= 8 {
                    6
                } else {
                    2
                }
            }
            1 => 0,
            _ => 4,
        };
        self.coding_set2 = match self.c_ac_table {
            0 => {
                if self.pqindex <= 8 {
                    7
                } else {
                    3
                }
            }
            1 => 1,
            _ => 5,
        };
    }

    fn compensate_forward(&mut self, scale: i32, shift: i32) {
        for parity in 0..2 {
            self.pending_intensity.push(Vc1IntensityOp {
                target: Vc1IntensityTarget::Forward,
                parity,
                scale,
                shift,
            });
        }
    }

    pub fn parse_simple_main_header(&mut self) -> bool {
        self.fcm = Vc1FrameCoding::Progressive;
        self.second_field = false;
        self.cur_field_type = 0;
        self.mb_height = (self.height + 15) >> 4;
        self.is_bi = false;
        if self.seq.finterp_flag {
            self.bits.skip(1);
        }
        self.bits.skip(2);
        self.rangeredfrm = if self.seq.range_red {
            self.bits.flag()
        } else {
            false
        };
        if self.bits.flag() {
            self.pict_type = Vc1PictureType::P;
        } else if self.seq.max_b_frames > 0 && !self.bits.flag() {
            self.pict_type = Vc1PictureType::B;
        } else {
            self.pict_type = Vc1PictureType::I;
        }
        if self.pict_type == Vc1PictureType::B {
            if !self.read_bfraction() {
                return false;
            }
            if self.bfraction == 0 {
                self.pict_type = Vc1PictureType::I;
                self.is_bi = true;
            }
        }
        if self.pict_type == Vc1PictureType::I {
            self.bits.skip(7);
        }
        self.pending_intensity.clear();
        if self.pict_type == Vc1PictureType::I {
            self.rnd = 1;
        }
        if self.pict_type == Vc1PictureType::P {
            self.rnd ^= 1;
        }
        if !self.read_quantizer() {
            return false;
        }
        self.mvrange = if self.seq.extended_mv {
            self.bits.unary(0, 3)
        } else {
            0
        };
        self.set_mv_range();
        if self.seq.multires && self.pict_type != Vc1PictureType::B && !self.is_bi {
            self.respic = self.bits.read(2);
            if self.pict_type == Vc1PictureType::I {
                let (mw, mh) = self.multires_size(self.respic);
                self.configure(mw, mh);
                self.mb_height = (self.height + 15) >> 4;
                self.multires_scale = self.respic;
            }
        }
        self.x8_picture = if self.seq.res_x8 && self.pict_type == Vc1PictureType::I {
            self.bits.flag()
        } else {
            false
        };
        let codes = Vc1Codes::shared();
        match self.pict_type {
            Vc1PictureType::P => {
                self.set_tt_index();
                let lowquant = usize::from(self.pq <= 12);
                self.mv_mode = PMODE[lowquant][self.bits.unary(1, 4) as usize];
                if self.mv_mode == Vc1MvMode::Intensity {
                    self.mv_mode2 = PMODE2[lowquant][self.bits.unary(1, 3) as usize];
                    let scale = self.bits.read(6);
                    let shift = self.bits.read(6);
                    self.compensate_forward(scale, shift);
                }
                let eff = if self.mv_mode == Vc1MvMode::Intensity {
                    self.mv_mode2
                } else {
                    self.mv_mode
                };
                self.set_motion_precision(eff);
                if self.mv_mode == Vc1MvMode::Mixed
                    || (self.mv_mode == Vc1MvMode::Intensity
                        && self.mv_mode2 == Vc1MvMode::Mixed)
                {
                    self.raw_mv_type = self.decode_bitplane(BitplaneTarget::MvType);
                } else {
                    self.raw_mv_type = false;
                    self.plane_mv_type.fill(0);
                }
                self.raw_skip = self.decode_bitplane(BitplaneTarget::Skip);
                self.mv_table_index = self.bits.read(2) as usize;
                self.cbp_vlc = Some(&codes.p_cbp[self.bits.read(2) as usize]);
                if self.seq.dquant != 0 {
                    self.read_vop_dquant();
                }
                self.read_transform_type();
            }
            Vc1PictureType::B => {
                self.set_tt_index();
                self.mv_mode = if self.bits.flag() {
                    Vc1MvMode::OneMv
                } else {
                    Vc1MvMode::HalfPelBilinear
                };
                self.quarter_sample = self.mv_mode == Vc1MvMode::OneMv;
                self.mspel = self.quarter_sample;
                self.raw_direct = self.decode_bitplane(BitplaneTarget::Direct);
                self.raw_skip = self.decode_bitplane(BitplaneTarget::Skip);
                self.mv_table_index = self.bits.read(2) as usize;
                self.cbp_vlc = Some(&codes.p_cbp[self.bits.read(2) as usize]);
                if self.seq.dquant != 0 {
                    self.read_vop_dquant();
                }
                self.read_transform_type();
            }
            _ => {}
        }
        if !self.x8_picture {
            self.c_ac_table = self.bits.decode012() as usize;
            if self.pict_type == Vc1PictureType::I {
                self.y_ac_table = self.bits.decode012() as usize;
            }
            self.dc_table = self.bits.bit() as usize;
        }
        if self.is_bi {
            self.pict_type = Vc1PictureType::B;
        }
        self.select_coding_sets();
        true
    }

    pub fn multires_size(&self, respic: i32) -> (usize, usize) {
        let mut x = 16 * self.seq.coded_width.div_ceil(16);
        let mut y = 16 * self.seq.coded_height.div_ceil(16);
        if (respic & 1) != 0 {
            x = (x / 2 + 15) & !15;
        }
        if (respic & 2) != 0 {
            y = (y / 2 + 15) & !15;
        }
        (x, y)
    }

    pub fn parse_advanced_header(&mut self, second: bool) -> bool {
        self.numref = 0;
        self.skipped_picture = false;
        if second {
            if self.fcm != Vc1FrameCoding::Field {
                return false;
            }
            self.second_field = true;
            self.set_second_field_type();
            return self.parse_common();
        }
        self.second_field = false;
        if !self.parse_frame_layer() {
            return false;
        }
        if self.skipped_picture {
            return true;
        }
        self.parse_common()
    }

    pub fn parse_repeated_header(&mut self) -> bool {
        let field = self.second_field;
        let coding = self.fcm;
        self.numref = 0;
        if !self.parse_frame_layer() || self.skipped_picture || self.fcm != coding {
            return false;
        }
        self.second_field = field;
        if field {
            self.set_second_field_type();
        }
        let ok = self.parse_common();
        self.pending_intensity.clear();
        ok
    }

    fn set_second_field_type(&mut self) {
        if (self.fptype & 4) != 0 {
            self.pict_type = Vc1PictureType::B;
            self.is_bi = (self.fptype & 1) != 0;
        } else {
            self.pict_type = if (self.fptype & 1) != 0 {
                Vc1PictureType::P
            } else {
                Vc1PictureType::I
            };
            self.is_bi = false;
        }
    }

    fn parse_frame_layer(&mut self) -> bool {
        self.is_bi = false;
        self.fcm = if self.seq.interlace {
            match self.bits.decode012() {
                1 => Vc1FrameCoding::Frame,
                2 => Vc1FrameCoding::Field,
                _ => Vc1FrameCoding::Progressive,
            }
        } else {
            Vc1FrameCoding::Progressive
        };
        self.mb_height = if self.fcm == Vc1FrameCoding::Field {
            self.mb_height_frame >> 1
        } else {
            (self.height + 15) >> 4
        };
        if self.fcm == Vc1FrameCoding::Field {
            self.fptype = self.bits.read(3);
            if (self.fptype & 4) != 0 {
                self.pict_type = Vc1PictureType::B;
                self.is_bi = (self.fptype & 2) != 0;
            } else {
                self.pict_type = if (self.fptype & 2) != 0 {
                    Vc1PictureType::P
                } else {
                    Vc1PictureType::I
                };
            }
        } else {
            match self.bits.unary(0, 4) {
                0 => self.pict_type = Vc1PictureType::P,
                1 => self.pict_type = Vc1PictureType::B,
                2 => self.pict_type = Vc1PictureType::I,
                3 => {
                    self.pict_type = Vc1PictureType::B;
                    self.is_bi = true;
                }
                _ => {
                    self.pict_type = Vc1PictureType::P;
                    self.skipped_picture = true;
                }
            }
        }
        if self.seq.tfcntr_flag {
            self.bits.skip(8);
        }
        self.tff = true;
        self.rff = false;
        self.rptfrm = 0;
        if self.seq.broadcast {
            if !self.seq.interlace || self.seq.psf {
                self.rptfrm = self.bits.read(2);
            } else {
                self.tff = self.bits.flag();
                self.rff = self.bits.flag();
            }
        }
        if self.seq.pan_scan_flag && self.bits.flag() {
            let count = if self.seq.interlace && !self.seq.psf {
                if self.seq.broadcast {
                    2 + usize::from(self.rff)
                } else {
                    2
                }
            } else if self.seq.broadcast {
                1 + (self.rptfrm as usize)
            } else {
                1
            };
            self.pan_scan = (0..count)
                .map(|_| Vc1PanScanWindow {
                    horizontal_offset: self.bits.read(18),
                    vertical_offset: self.bits.read(18),
                    width: self.bits.read(14),
                    height: self.bits.read(14),
                })
                .collect();
        }
        if self.skipped_picture {
            return true;
        }
        self.rnd = self.bits.bit();
        if self.seq.interlace {
            self.bits.skip(1);
        }
        if self.fcm == Vc1FrameCoding::Field {
            if !self.seq.ref_dist_flag {
                self.refdist = 0;
            } else if self.pict_type != Vc1PictureType::B {
                self.refdist = self.bits.read(2);
                if self.refdist == 3 {
                    self.refdist += self.bits.unary(0, 14);
                }
                if self.refdist > 16 {
                    return false;
                }
            }
            if self.pict_type == Vc1PictureType::B {
                if !self.read_bfraction() {
                    return false;
                }
                self.frfd = (self.bfraction * self.refdist) >> 8;
                self.brfd = (self.refdist - self.frfd - 1).max(0);
            }
        } else if self.fcm == Vc1FrameCoding::Progressive {
            if self.seq.finterp_flag {
                self.bits.skip(1);
            }
            if self.pict_type == Vc1PictureType::B && !self.is_bi {
                if !self.read_bfraction() {
                    return false;
                }
                if self.bfraction == 0 {
                    self.is_bi = true;
                }
            }
        }
        true
    }

    fn parse_common(&mut self) -> bool {
        self.pending_intensity.clear();
        self.cur_field_type = usize::from(self.field_mode() && self.tff == self.second_field);
        if !self.read_quantizer() {
            return false;
        }
        if self.seq.postproc_flag {
            self.bits.skip(2);
        }
        let intra = self.pict_type == Vc1PictureType::I || self.is_bi;
        let codes = Vc1Codes::shared();
        if intra {
            if self.fcm == Vc1FrameCoding::Frame {
                self.raw_field_tx = self.decode_bitplane(BitplaneTarget::FieldTx);
            } else {
                self.raw_field_tx = false;
                self.plane_field_tx.fill(0);
            }
            self.raw_ac_pred = self.decode_bitplane(BitplaneTarget::AcPred);
            self.condover = 0;
            if self.seq.overlap && self.pq <= 8 {
                self.condover = self.bits.decode012();
                if self.condover == 2 {
                    self.raw_overflags = self.decode_bitplane(BitplaneTarget::Overflags);
                }
            }
        } else if self.pict_type == Vc1PictureType::P {
            if self.field_mode() {
                self.numref = self.bits.bit();
                if self.numref == 0 {
                    self.reffield = self.bits.bit() as usize;
                    self.ref_field_type[0] =
                        self.reffield ^ usize::from(self.cur_field_type == 0);
                }
            }
            self.mvrange = if self.seq.extended_mv {
                self.bits.unary(0, 3)
            } else {
                0
            };
            if self.seq.interlace {
                self.dmvrange = if self.seq.extended_dmv {
                    self.bits.unary(0, 3)
                } else {
                    0
                };
                if self.fcm == Vc1FrameCoding::Frame {
                    self.four_mv_switch = self.bits.flag();
                    self.intcomp = self.bits.flag();
                    if self.intcomp {
                        let scale = self.bits.read(6);
                        let shift = self.bits.read(6);
                        self.compensate_forward(scale, shift);
                    }
                    self.raw_skip = self.decode_bitplane(BitplaneTarget::Skip);
                    let mode_table = self.bits.read(2) as usize;
                    self.mb_mode_vlc = Some(if self.four_mv_switch {
                        &codes.frame_4mv_mode[mode_table]
                    } else {
                        &codes.frame_mv_mode[mode_table]
                    });
                    self.mv_vlc = Some(&codes.one_ref_mv[self.bits.read(2) as usize]);
                    self.cbp_vlc = Some(&codes.interlaced_cbp[self.bits.read(3) as usize]);
                    self.two_mv_vlc = Some(&codes.two_mv_pattern[self.bits.read(2) as usize]);
                    if self.four_mv_switch {
                        self.four_mv_vlc = Some(&codes.four_mv_pattern[self.bits.read(2) as usize]);
                    }
                    self.quarter_sample = true;
                    self.mspel = true;
                }
            }
            self.set_mv_range();
            self.set_tt_index();
            if self.fcm != Vc1FrameCoding::Frame {
                let lowquant = usize::from(self.pq <= 12);
                self.mv_mode = PMODE[lowquant][self.bits.unary(1, 4) as usize];
                if self.mv_mode == Vc1MvMode::Intensity {
                    self.mv_mode2 = PMODE2[lowquant][self.bits.unary(1, 3) as usize];
                    let fields = if self.field_mode() {
                        self.bits.decode210() ^ 3
                    } else {
                        3
                    };
                    let (mut s1, mut h1, mut s2, mut h2) = (32, 0, 32, 0);
                    if (fields & 1) != 0 {
                        s1 = self.bits.read(6);
                        h1 = self.bits.read(6);
                    }
                    if (fields & 2) != 0 && self.field_mode() {
                        s2 = self.bits.read(6);
                        h2 = self.bits.read(6);
                    } else if !self.field_mode() {
                        s2 = s1;
                        h2 = h1;
                    }
                    if !self.field_mode() {
                        self.compensate_forward(s1, h1);
                    } else {
                        for parity in 0..2 {
                            if (fields & (1 << parity)) == 0 {
                                continue;
                            }
                            let target = if self.second_field && parity != self.cur_field_type {
                                Vc1IntensityTarget::CurrentFrame
                            } else {
                                Vc1IntensityTarget::Forward
                            };
                            self.pending_intensity.push(Vc1IntensityOp {
                                target,
                                parity,
                                scale: if parity == 0 { s1 } else { s2 },
                                shift: if parity == 0 { h1 } else { h2 },
                            });
                        }
                    }
                }
                let eff = if self.mv_mode == Vc1MvMode::Intensity {
                    self.mv_mode2
                } else {
                    self.mv_mode
                };
                self.set_motion_precision(eff);
            }
            let mixed = self.mv_mode == Vc1MvMode::Mixed
                || (self.mv_mode == Vc1MvMode::Intensity && self.mv_mode2 == Vc1MvMode::Mixed);
            if self.field_mode() {
                let mode_table = self.bits.read(3) as usize;
                let mv_table = self.bits.read(2 + self.numref) as usize;
                self.mv_vlc = Some(if self.numref == 0 {
                    &codes.one_ref_mv[mv_table]
                } else {
                    &codes.two_ref_mv[mv_table]
                });
                self.cbp_vlc = Some(&codes.interlaced_cbp[self.bits.read(3) as usize]);
                if mixed {
                    self.four_mv_vlc = Some(&codes.four_mv_pattern[self.bits.read(2) as usize]);
                    self.mb_mode_vlc = Some(&codes.field_mixed_mode[mode_table]);
                } else {
                    self.mb_mode_vlc = Some(&codes.field_1mv_mode[mode_table]);
                }
            } else if self.fcm == Vc1FrameCoding::Progressive {
                if mixed {
                    self.raw_mv_type = self.decode_bitplane(BitplaneTarget::MvType);
                } else {
                    self.raw_mv_type = false;
                    self.plane_mv_type.fill(0);
                }
                self.raw_skip = self.decode_bitplane(BitplaneTarget::Skip);
                self.mv_table_index = self.bits.read(2) as usize;
                self.cbp_vlc = Some(&codes.p_cbp[self.bits.read(2) as usize]);
            }
            if self.seq.dquant != 0 {
                self.read_vop_dquant();
            }
            self.read_transform_type();
        } else {
            if self.fcm == Vc1FrameCoding::Frame && (!self.read_bfraction() || self.bfraction == 0) {
                return false;
            }
            self.mvrange = if self.seq.extended_mv {
                self.bits.unary(0, 3)
            } else {
                0
            };
            self.set_mv_range();
            self.set_tt_index();
            if self.field_mode() {
                self.dmvrange = if self.seq.extended_dmv {
                    self.bits.unary(0, 3)
                } else {
                    0
                };
                let lowquant = usize::from(self.pq <= 12);
                self.mv_mode = PMODE2[lowquant][self.bits.unary(1, 3) as usize];
                self.quarter_sample =
                    self.mv_mode == Vc1MvMode::OneMv || self.mv_mode == Vc1MvMode::Mixed;
                self.mspel = self.mv_mode != Vc1MvMode::HalfPelBilinear;
                self.raw_forward = self.decode_bitplane(BitplaneTarget::Forward);
                let mode_table = self.bits.read(3) as usize;
                self.mb_mode_vlc = Some(if self.mv_mode == Vc1MvMode::Mixed {
                    &codes.field_mixed_mode[mode_table]
                } else {
                    &codes.field_1mv_mode[mode_table]
                });
                self.mv_vlc = Some(&codes.two_ref_mv[self.bits.read(3) as usize]);
                self.cbp_vlc = Some(&codes.interlaced_cbp[self.bits.read(3) as usize]);
                if self.mv_mode == Vc1MvMode::Mixed {
                    self.four_mv_vlc = Some(&codes.four_mv_pattern[self.bits.read(2) as usize]);
                }
                self.numref = 1;
            } else if self.fcm == Vc1FrameCoding::Frame {
                self.dmvrange = if self.seq.extended_dmv {
                    self.bits.unary(0, 3)
                } else {
                    0
                };
                self.bits.skip(1);
                self.intcomp = false;
                self.mv_mode = Vc1MvMode::OneMv;
                self.four_mv_switch = false;
                self.quarter_sample = true;
                self.mspel = true;
                self.raw_direct = self.decode_bitplane(BitplaneTarget::Direct);
                self.raw_skip = self.decode_bitplane(BitplaneTarget::Skip);
                self.mb_mode_vlc = Some(&codes.frame_mv_mode[self.bits.read(2) as usize]);
                self.mv_vlc = Some(&codes.one_ref_mv[self.bits.read(2) as usize]);
                self.cbp_vlc = Some(&codes.interlaced_cbp[self.bits.read(3) as usize]);
                self.two_mv_vlc = Some(&codes.two_mv_pattern[self.bits.read(2) as usize]);
                self.four_mv_vlc = Some(&codes.four_mv_pattern[self.bits.read(2) as usize]);
            } else {
                self.mv_mode = if self.bits.flag() {
                    Vc1MvMode::OneMv
                } else {
                    Vc1MvMode::HalfPelBilinear
                };
                self.quarter_sample = self.mv_mode == Vc1MvMode::OneMv;
                self.mspel = self.quarter_sample;
                self.raw_direct = self.decode_bitplane(BitplaneTarget::Direct);
                self.raw_skip = self.decode_bitplane(BitplaneTarget::Skip);
                self.mv_table_index = self.bits.read(2) as usize;
                self.cbp_vlc = Some(&codes.p_cbp[self.bits.read(2) as usize]);
            }
            if self.seq.dquant != 0 {
                self.read_vop_dquant();
            }
            self.read_transform_type();
        }
        self.c_ac_table = self.bits.decode012() as usize;
        if intra {
            self.y_ac_table = self.bits.decode012() as usize;
        } else if self.fcm != Vc1FrameCoding::Progressive && !self.quarter_sample {
            self.range_x <<= 1;
            self.range_y <<= 1;
        }
        self.dc_table = self.bits.bit() as usize;
        if intra && self.seq.dquant != 0 {
            self.read_vop_dquant();
        }
        if self.is_bi {
            self.pict_type = Vc1PictureType::B;
        }
        self.select_coding_sets();
        true
    }
}
