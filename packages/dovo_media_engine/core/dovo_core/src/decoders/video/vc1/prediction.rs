use super::codes::Vc1Codes;
use super::context::{Vc1BType, Vc1Context, Vc1MvMode, Vc1PictureType};
use super::tables::*;

#[inline]
pub fn vc1_median(a: i32, b: i32, c: i32) -> i32 {
    a.min(b).max(a.max(b).min(c))
}

#[inline]
pub fn vc1_median4(a: i32, b: i32, c: i32, d: i32) -> i32 {
    if a < b {
        if c < d {
            (b.min(d) + a.max(c)) / 2
        } else {
            (b.min(c) + a.max(d)) / 2
        }
    } else if c < d {
        (a.min(d) + b.max(c)) / 2
    } else {
        (a.min(c) + b.max(d)) / 2
    }
}

#[inline]
pub fn vc1_scale_mv(value: i32, bfraction: i32, inverse: bool, quarter_sample: bool) -> i32 {
    let n = if inverse { bfraction - 256 } else { bfraction };
    if quarter_sample {
        (value * n + 128) >> 8
    } else {
        2 * ((value * n + 255) >> 9)
    }
}

impl Vc1Context {
    pub fn read_mv_data(&mut self) -> (i32, i32, bool, bool) {
        let codes = Vc1Codes::shared();
        let mut index = 1 + self.bits.vlc(&codes.mv_diff[self.mv_table_index]);
        let mut coeffs = false;
        if index > 36 {
            coeffs = true;
            index -= 37;
        }
        if index == 0 {
            return (0, 0, coeffs, false);
        }
        if index == 35 {
            let qs = i32::from(self.quarter_sample);
            return (
                self.bits.read(self.kx - 1 + qs),
                self.bits.read(self.ky - 1 + qs),
                coeffs,
                false,
            );
        }
        if index == 36 {
            return (0, 0, coeffs, true);
        }
        let component = |ctx: &mut Vc1Context, i: usize| -> i32 {
            let mut v = MV_OFFSETS[1][i];
            let size = MV_SIZES[i] - i32::from(!ctx.quarter_sample && i == 5);
            if size > 0 {
                let raw = ctx.bits.read(size);
                let sign = -(raw & 1);
                v = (sign ^ ((raw >> 1) + v)) - sign;
            }
            v
        };
        let dx = component(self, (index as usize) % 6);
        let dy = component(self, (index as usize) / 6);
        (dx, dy, coeffs, false)
    }

    pub fn read_mv_data_interlaced(&mut self) -> (i32, i32, i32) {
        let Some(vlc) = self.mv_vlc else {
            return (0, 0, 0);
        };
        let escape = if self.numref != 0 { 125 } else { 71 };
        let extend_x = (self.dmvrange & 1) as usize;
        let extend_y = ((self.dmvrange >> 1) & 1) as usize;
        let index = self.bits.vlc(vlc);
        if index == escape || index < 0 {
            let dx = self.bits.read(self.kx);
            let mut dy = self.bits.read(self.ky);
            let mut flag = 0;
            if self.numref != 0 {
                flag = dy & 1;
                dy = (dy + (dy & 1)) >> 1;
            }
            return (dx, dy, flag);
        }
        let mut dx = 0;
        let mut dy = 0;
        let mut i1 = (index + 1) % 9;
        if i1 != 0 {
            let v = self.bits.read(i1 + extend_x as i32);
            let sign = -(v & 1);
            dx = (sign ^ ((v >> 1) + MV_OFFSETS[extend_x][i1 as usize])) - sign;
        }
        i1 = (index + 1) / 9;
        if i1 > self.numref {
            let k = i1 >> self.numref;
            let v = self.bits.read(k + extend_y as i32);
            let sign = -(v & 1);
            dy = (sign ^ ((v >> 1) + MV_OFFSETS[extend_y][k as usize])) - sign;
        }
        (dx, dy, if self.numref != 0 { i1 & 1 } else { 0 })
    }

    #[inline]
    fn ref_distance(&self, dir: usize) -> usize {
        let d = if self.pict_type != Vc1PictureType::B {
            self.refdist
        } else if dir != 0 {
            self.brfd
        } else {
            self.frfd
        };
        d.clamp(0, 3) as usize
    }

    fn scale_same(&self, n: i32, y: bool, dir: usize) -> i32 {
        let t = dir ^ usize::from(self.second_field);
        let table = FIELD_MV_SCALES[t];
        let r = self.ref_distance(dir);
        let s1 = table[1][r];
        let s2 = table[2][r];
        let z1 = table[if y { 4 } else { 3 }][r];
        let zo = table[if y { 6 } else { 5 }][r];
        let limit = if y { 63 } else { 255 };
        let sv = if n.abs() > limit {
            n
        } else if n.abs() < z1 {
            (n * s1) >> 8
        } else if n < 0 {
            ((n * s2) >> 8) - zo
        } else {
            ((n * s2) >> 8) + zo
        };
        if !y {
            return sv.clamp(-self.range_x, self.range_x - 1);
        }
        if self.cur_field_type == 1 && self.ref_field_type[dir] == 0 {
            return sv.clamp(-self.range_y / 2 + 1, self.range_y / 2);
        }
        sv.clamp(-self.range_y / 2, self.range_y / 2 - 1)
    }

    fn scale_opp_b(&self, n: i32, y: bool, dir: usize) -> i32 {
        let b = self.brfd.clamp(0, 3) as usize;
        let z1 = B_FIELD_MV_SCALES[if y { 4 } else { 3 }][b];
        let zo = B_FIELD_MV_SCALES[if y { 6 } else { 5 }][b];
        let o1 = B_FIELD_MV_SCALES[1][b];
        let o2 = B_FIELD_MV_SCALES[2][b];
        let limit = if y { 63 } else { 255 };
        let sv = if n.abs() > limit {
            n
        } else if n.abs() < z1 {
            (n * o1) >> 8
        } else if n < 0 {
            ((n * o2) >> 8) - zo
        } else {
            ((n * o2) >> 8) + zo
        };
        if !y {
            return sv.clamp(-self.range_x, self.range_x - 1);
        }
        if self.cur_field_type == 1 && self.ref_field_type[dir] == 0 {
            return sv.clamp(-self.range_y / 2 + 1, self.range_y / 2);
        }
        sv.clamp(-self.range_y / 2, self.range_y / 2 - 1)
    }

    pub fn scale_for_same(&self, n: i32, y: bool, dir: usize) -> i32 {
        let hpel = i32::from(!self.quarter_sample);
        let v = n >> hpel;
        if self.pict_type != Vc1PictureType::B || self.second_field || dir == 0 {
            return self.scale_same(v, y, dir) << hpel;
        }
        let b = self.brfd.clamp(0, 3) as usize;
        ((v * B_FIELD_MV_SCALES[0][b]) >> 8) << hpel
    }

    pub fn scale_for_opp(&self, n: i32, y: bool, dir: usize) -> i32 {
        let hpel = i32::from(!self.quarter_sample);
        let v = n >> hpel;
        if self.pict_type == Vc1PictureType::B && !self.second_field && dir == 1 {
            return self.scale_opp_b(v, y, dir) << hpel;
        }
        let r = self.ref_distance(dir);
        ((v * FIELD_MV_SCALES[dir ^ usize::from(self.second_field)][0][r]) >> 8) << hpel
    }

    pub fn predict_mv(
        &mut self,
        n: usize,
        dmv_x: i32,
        dmv_y: i32,
        one_mv: bool,
        pred_flag: i32,
        dir: usize,
    ) {
        let mut dx = dmv_x;
        let mut dy = dmv_y;
        if !self.quarter_sample {
            dx <<= 1;
            dy <<= 1;
        }
        let xy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
        let wrap = self.b8_stride;
        if self.mb_intra {
            for d in 0..2 {
                self.mv[d][xy] = [0, 0];
                if one_mv {
                    self.mv[d][xy + 1] = [0, 0];
                    self.mv[d][xy + wrap] = [0, 0];
                    self.mv[d][xy + wrap + 1] = [0, 0];
                }
            }
            self.cur_mv[dir][n] = [0, 0];
            if one_mv {
                let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
                self.chroma_mv[mbi] = [0, 0];
            }
            return;
        }
        let field_mode = self.field_mode();
        let mixed = self.mv_mode == Vc1MvMode::Mixed
            || (self.mv_mode == Vc1MvMode::Intensity && self.mv_mode2 == Vc1MvMode::Mixed);
        let last_col = self.mb_x == self.mb_width - 1;
        let mut a_valid = !self.first_slice_line || n == 2 || n == 3;
        let mut b_valid = a_valid;
        let mut c_valid = self.mb_x != 0 || n == 1 || n == 3;
        let b_index_i: isize;
        if one_mv {
            let off: isize = if field_mode && mixed {
                if last_col { -2 } else { 2 }
            } else if last_col {
                -1
            } else {
                2
            };
            b_index_i = (xy as isize) - (wrap as isize) + off;
            b_valid = b_valid && self.mb_width > 1;
        } else {
            b_index_i = match n {
                0 => {
                    if self.mb_x != 0 {
                        (xy as isize) - (wrap as isize) - 1
                    } else if self.seq.res_rtm_flag {
                        (xy as isize) - (wrap as isize) + 1
                    } else {
                        (2 * (self.mb_y as isize) - 1) * (wrap as isize)
                            + 2 * (self.mb_width as isize)
                    }
                }
                1 => (xy as isize) - (wrap as isize) + if last_col { -1 } else { 1 },
                2 => (xy as isize) - (wrap as isize) + 1,
                _ => (xy as isize) - (wrap as isize) - 1,
            };
            if field_mode && self.mb_width == 1 {
                b_valid = b_valid && c_valid;
            }
        }
        let b_index = b_index_i.max(0) as usize;
        if b_index_i < 0 {
            b_valid = false;
        }
        if field_mode {
            a_valid = a_valid && self.blk_intra[xy - wrap] == 0;
            b_valid = b_valid && self.blk_intra[b_index] == 0;
            c_valid = c_valid && self.blk_intra[xy - 1] == 0;
        }
        let mut a = [0i32; 2];
        let mut b = [0i32; 2];
        let mut c = [0i32; 2];
        let mut fa = 0i32;
        let mut fb = 0i32;
        let mut fc = 0i32;
        let mut same = 0i32;
        let mut opp = 0i32;
        if a_valid {
            let v = self.mv[dir][xy - wrap];
            a = [v[0] as i32, v[1] as i32];
            fa = self.mv_field[dir][xy - wrap] as i32;
            opp += fa;
            same += 1 - fa;
        }
        if b_valid {
            let v = self.mv[dir][b_index];
            b = [v[0] as i32, v[1] as i32];
            fb = self.mv_field[dir][b_index] as i32;
            opp += fb;
            same += 1 - fb;
        }
        if c_valid {
            let v = self.mv[dir][xy - 1];
            c = [v[0] as i32, v[1] as i32];
            fc = self.mv_field[dir][xy - 1] as i32;
            opp += fc;
            same += 1 - fc;
        }

        let opposite = if field_mode {
            if self.numref == 0 {
                1 - self.reffield as i32
            } else if same <= opp {
                1 - pred_flag
            } else {
                pred_flag
            }
        } else {
            0
        };
        if field_mode {
            if opposite != 0 {
                self.mv_field[dir][xy] = 1;
                self.ref_field_type[dir] = 1 - self.cur_field_type;
                if a_valid && fa == 0 {
                    a = [
                        self.scale_for_opp(a[0], false, dir),
                        self.scale_for_opp(a[1], true, dir),
                    ];
                }
                if b_valid && fb == 0 {
                    b = [
                        self.scale_for_opp(b[0], false, dir),
                        self.scale_for_opp(b[1], true, dir),
                    ];
                }
                if c_valid && fc == 0 {
                    c = [
                        self.scale_for_opp(c[0], false, dir),
                        self.scale_for_opp(c[1], true, dir),
                    ];
                }
            } else {
                self.mv_field[dir][xy] = 0;
                self.ref_field_type[dir] = self.cur_field_type;
                if a_valid && fa == 1 {
                    a = [
                        self.scale_for_same(a[0], false, dir),
                        self.scale_for_same(a[1], true, dir),
                    ];
                }
                if b_valid && fb == 1 {
                    b = [
                        self.scale_for_same(b[0], false, dir),
                        self.scale_for_same(b[1], true, dir),
                    ];
                }
                if c_valid && fc == 1 {
                    c = [
                        self.scale_for_same(c[0], false, dir),
                        self.scale_for_same(c[1], true, dir),
                    ];
                }
            }
        }
        let mut p = if a_valid {
            a
        } else if c_valid {
            c
        } else if b_valid {
            b
        } else {
            [0, 0]
        };
        if same + opp > 1 {
            p = [
                vc1_median(a[0], b[0], c[0]),
                vc1_median(a[1], b[1], c[1]),
            ];
        }
        if !field_mode {
            let qx = ((self.mb_x as i32) << 6) + if n == 1 || n == 3 { 32 } else { 0 };
            let qy = ((self.mb_y as i32) << 6) + if n == 2 || n == 3 { 32 } else { 0 };
            let limit_x = ((self.mb_width as i32) << 6) - 4;
            let limit_y = ((self.mb_height as i32) << 6) - 4;
            let low = if one_mv { -60 } else { -28 };
            if qx + p[0] < low {
                p[0] = low - qx;
            }
            if qy + p[1] < low {
                p[1] = low - qy;
            }
            if qx + p[0] > limit_x {
                p[0] = limit_x - qx;
            }
            if qy + p[1] > limit_y {
                p[1] = limit_y - qy;
            }
        }
        if (!field_mode || self.pict_type != Vc1PictureType::B) && a_valid && c_valid {
            let sum_a = (p[0] - a[0]).abs() + (p[1] - a[1]).abs();
            if sum_a > 32 {
                p = if self.bits.flag() { a } else { c };
            } else {
                let sum_c = (p[0] - c[0]).abs() + (p[1] - c[1]).abs();
                if sum_c > 32 {
                    p = if self.bits.flag() { a } else { c };
                }
            }
        }
        let mut ry = self.range_y;
        let rx = self.range_x;
        if field_mode && self.numref != 0 {
            ry >>= 1;
        }
        let bias = i32::from(field_mode && self.cur_field_type == 1 && self.ref_field_type[dir] == 0);
        let x = ((p[0] + dx + rx) & (2 * rx - 1)) - rx;
        let y = ((p[1] + dy + ry - bias) & (2 * ry - 1)) - ry + bias;
        let value = [x as i16, y as i16];
        self.mv[dir][xy] = value;
        self.cur_mv[dir][n] = [x, y];
        if one_mv {
            self.mv[dir][xy + 1] = value;
            self.mv[dir][xy + wrap] = value;
            self.mv[dir][xy + wrap + 1] = value;
            let f = self.mv_field[dir][xy];
            self.mv_field[dir][xy + 1] = f;
            self.mv_field[dir][xy + wrap] = f;
            self.mv_field[dir][xy + wrap + 1] = f;
        }
    }

    pub fn predict_b_mv(&mut self, dmv_x: [i32; 2], dmv_y: [i32; 2], direct: bool, btype: Vc1BType) {
        let mut dx = dmv_x;
        let mut dy = dmv_y;
        if !self.quarter_sample {
            for d in 0..2 {
                dx[d] <<= 1;
                dy[d] <<= 1;
            }
        }
        let xy = self.block_index(self.mb_x as isize, self.mb_y as isize, 0);
        let wrap = self.b8_stride;
        if self.mb_intra {
            self.mv[0][xy] = [0, 0];
            self.mv[1][xy] = [0, 0];
            self.cur_mv[0][0] = [0, 0];
            self.cur_mv[1][0] = [0, 0];
            return;
        }
        let co = self.colocated_mv(0, 0);
        let mut v = [[0i32; 2]; 2];
        for (d, vd) in v.iter_mut().enumerate() {
            let mut vx = vc1_scale_mv(co[0], self.bfraction, d == 1, self.quarter_sample);
            let mut vy = vc1_scale_mv(co[1], self.bfraction, d == 1, self.quarter_sample);
            let bx = (self.mb_x as i32) << 6;
            let by = (self.mb_y as i32) << 6;
            vx = vx.clamp(-60 - bx, ((self.mb_width as i32) << 6) - 4 - bx);
            vy = vy.clamp(-60 - by, ((self.mb_height as i32) << 6) - 4 - by);
            *vd = [vx, vy];
        }
        if !direct {
            let rx = self.range_x;
            let ry = self.range_y;
            for (d, vd) in v.iter_mut().enumerate() {
                let active = (d == 0 && (btype == Vc1BType::Forward || btype == Vc1BType::Interpolated))
                    || (d == 1 && (btype == Vc1BType::Backward || btype == Vc1BType::Interpolated));
                if !active {
                    continue;
                }
                if self.mb_x == 0 {
                    self.mv[d][xy - 2] = [0, 0];
                }
                let c = self.mv[d][xy - 2];
                let mut p = if !self.first_slice_line {
                    let a = self.mv[d][xy - 2 * wrap];
                    let b_off = if self.mb_x == self.mb_width - 1 { -2 } else { 2 };
                    let b = self.mv[d][((xy as isize) - 2 * (wrap as isize) + b_off) as usize];
                    if self.mb_width == 1 {
                        [a[0] as i32, a[1] as i32]
                    } else {
                        [
                            vc1_median(a[0] as i32, b[0] as i32, c[0] as i32),
                            vc1_median(a[1] as i32, b[1] as i32, c[1] as i32),
                        ]
                    }
                } else if self.mb_x != 0 {
                    [c[0] as i32, c[1] as i32]
                } else {
                    [0, 0]
                };
                let sh = if self.seq.is_advanced() { 6 } else { 5 };
                let low = 4 - (1 << sh);
                let qx = (self.mb_x as i32) << sh;
                let qy = (self.mb_y as i32) << sh;
                let limit_x = ((self.mb_width as i32) << sh) - 4;
                let limit_y = ((self.mb_height as i32) << sh) - 4;
                if qx + p[0] < low {
                    p[0] = low - qx;
                }
                if qy + p[1] < low {
                    p[1] = low - qy;
                }
                if qx + p[0] > limit_x {
                    p[0] = limit_x - qx;
                }
                if qy + p[1] > limit_y {
                    p[1] = limit_y - qy;
                }
                *vd = [
                    ((p[0] + dx[d] + rx) & (2 * rx - 1)) - rx,
                    ((p[1] + dy[d] + ry) & (2 * ry - 1)) - ry,
                ];
            }
        }
        for (d, vd) in v.iter().enumerate() {
            self.mv[d][xy] = [vd[0] as i16, vd[1] as i16];
            self.cur_mv[d][0] = *vd;
        }
    }

    pub fn colocated_mv(&self, block: usize, field: usize) -> [i32; 2] {
        let Some(anchor) = self.bwd.as_ref() else {
            return [0, 0];
        };
        if anchor.mb_width != self.mb_width || self.mb_y >= anchor.mb_height {
            return [0, 0];
        }
        let i = anchor.direct_index(field, self.mb_y * self.mb_width + self.mb_x);
        if (anchor.direct_flags[i] & 1) != 0 {
            return [0, 0];
        }
        let v = anchor.direct_mv[i * 2 + usize::from(block == 2)];
        [v[0] as i32, v[1] as i32]
    }

    pub fn predict_mv_frame(&mut self, n: usize, dmv_x: i32, dmv_y: i32, mvn: usize, dir: usize) {
        let xy = self.block_index(self.mb_x as isize, self.mb_y as isize, n);
        let wrap = self.b8_stride;
        let mbi = self.mb_index(self.mb_x as isize, self.mb_y as isize);
        if self.mb_intra {
            for d in 0..2 {
                self.mv[d][xy] = [0, 0];
                if mvn == 1 {
                    self.mv[d][xy + 1] = [0, 0];
                    self.mv[d][xy + wrap] = [0, 0];
                    self.mv[d][xy + wrap + 1] = [0, 0];
                }
            }
            self.cur_mv[0][n] = [0, 0];
            if mvn == 1 {
                self.chroma_mv[mbi] = [0, 0];
            }
            return;
        }
        let at = |ctx: &Vc1Context, i: usize| -> [i32; 2] {
            let v = ctx.mv[dir][i];
            [v[0] as i32, v[1] as i32]
        };
        let avg = |p: [i32; 2], q: [i32; 2]| -> [i32; 2] {
            [(p[0] + q[0] + 1) >> 1, (p[1] + q[1] + 1) >> 1]
        };
        let mb_is_intra = |ctx: &Vc1Context, i: usize| -> bool { ctx.mb_intra_bits[i] == 0x3F };
        let off: isize = if n == 0 || n == 1 { 1 } else { -1 };
        let cur_field = self.blk_field_mv[xy] != 0;
        let mut a = [0i32; 2];
        let mut b = [0i32; 2];
        let mut c = [0i32; 2];
        let mut a_valid = false;
        let mut b_valid = false;
        let mut c_valid = false;

        if self.mb_x != 0 || n == 1 || n == 3 {
            a = if cur_field || self.blk_field_mv[xy - 1] == 0 {
                at(self, xy - 1)
            } else {
                let idx2 = ((xy - 1) as isize + off * (wrap as isize)) as usize;
                avg(at(self, xy - 1), at(self, idx2))
            };
            a_valid = true;
            if (n & 1) == 0 && mb_is_intra(self, mbi - 1) {
                a_valid = false;
                a = [0, 0];
            }
        }

        let above = self.block_index(self.mb_x as isize, self.mb_y as isize, 0) - 2 * wrap;
        if n == 0 || n == 1 || cur_field {
            if !self.first_slice_line {
                if !mb_is_intra(self, mbi - self.mb_stride) {
                    b_valid = true;
                    let mut n_adj = n | 2;
                    let pos_b = above + (n_adj >> 1) * wrap + (n_adj & 1);
                    if self.blk_field_mv[pos_b] != 0 && cur_field {
                        n_adj = (n & 2) | (n & 1);
                    }
                    b = at(self, above + (n_adj >> 1) * wrap + (n_adj & 1));
                    if self.blk_field_mv[pos_b] != 0 && !cur_field {
                        let o = n_adj ^ 2;
                        b = avg(b, at(self, above + (o >> 1) * wrap + (o & 1)));
                    }
                }
                if self.mb_width > 1 {
                    if !mb_is_intra(self, mbi - self.mb_stride + 1) {
                        c_valid = true;
                        let mut n_adj = 2usize;
                        let pos_c = above + wrap + 2;
                        if self.blk_field_mv[pos_c] != 0 && cur_field {
                            n_adj = n & 2;
                        }
                        c = at(self, above + (n_adj >> 1) * wrap + (n_adj & 1) + 2);
                        if self.blk_field_mv[pos_c] != 0 && !cur_field {
                            let o = n_adj ^ 2;
                            c = avg(c, at(self, above + (o >> 1) * wrap + (o & 1) + 2));
                        }
                    }
                    if self.mb_x == self.mb_width - 1 {
                        if !mb_is_intra(self, mbi - self.mb_stride - 1) {
                            c_valid = true;
                            let mut n_adj = 3usize;
                            let pos_c = above + wrap + 1 - 2;
                            if self.blk_field_mv[pos_c] != 0 && cur_field {
                                n_adj = n | 1;
                            }
                            c = at(self, above + (n_adj >> 1) * wrap + (n_adj & 1) - 2);
                            if self.blk_field_mv[pos_c] != 0 && !cur_field {
                                c = avg(c, at(self, above + 1 - 2));
                            }
                        } else {
                            c_valid = false;
                        }
                    }
                }
            }
        } else {
            b = at(self, self.block_index(self.mb_x as isize, self.mb_y as isize, 1));
            b_valid = true;
            c = at(self, self.block_index(self.mb_x as isize, self.mb_y as isize, 0));
            c_valid = true;
        }

        let total = i32::from(a_valid) + i32::from(b_valid) + i32::from(c_valid);
        if self.mb_x == 0 && !(n == 1 || n == 3) {
            a = [0, 0];
        }
        if (self.first_slice_line && cur_field) || (self.first_slice_line && (n & 2) == 0) {
            b = [0, 0];
            c = [0, 0];
        }

        let mut p = [0i32; 2];
        if !cur_field {
            if self.mb_width == 1 {
                p = b;
            } else if total >= 2 {
                p = [
                    vc1_median(a[0], b[0], c[0]),
                    vc1_median(a[1], b[1], c[1]),
                ];
            } else if total == 1 {
                p = if a_valid {
                    a
                } else if b_valid {
                    b
                } else {
                    c
                };
            }
        } else {
            let fa = a_valid && (a[1] & 4) != 0;
            let fb = b_valid && (b[1] & 4) != 0;
            let fc = c_valid && (c[1] & 4) != 0;
            let num_opp = i32::from(fa) + i32::from(fb) + i32::from(fc);
            let num_same = total - num_opp;
            if total == 3 {
                if num_same == 3 || num_opp == 3 {
                    p = [
                        vc1_median(a[0], b[0], c[0]),
                        vc1_median(a[1], b[1], c[1]),
                    ];
                } else if num_same >= num_opp {
                    p = if !fa { a } else { b };
                } else {
                    p = if fa { a } else { b };
                }
            } else if total == 2 {
                if num_same >= num_opp {
                    p = if !fa && a_valid {
                        a
                    } else if !fb && b_valid {
                        b
                    } else {
                        c
                    };
                } else {
                    p = if fa && a_valid { a } else { b };
                }
            } else if total == 1 {
                p = if a_valid {
                    a
                } else if b_valid {
                    b
                } else {
                    c
                };
            }
        }

        let rx = self.range_x;
        let ry = self.range_y;
        let x = ((p[0] + dmv_x + rx) & (2 * rx - 1)) - rx;
        let y = ((p[1] + dmv_y + ry) & (2 * ry - 1)) - ry;
        let value = [x as i16, y as i16];
        self.mv[dir][xy] = value;
        self.cur_mv[dir][n] = [x, y];
        if mvn == 1 {
            self.mv[dir][xy + 1] = value;
            self.mv[dir][xy + wrap] = value;
            self.mv[dir][xy + wrap + 1] = value;
            for k in 1..4 {
                self.cur_mv[dir][k] = self.cur_mv[dir][n];
            }
        } else if mvn == 2 {
            self.mv[dir][xy + 1] = value;
            if n + 1 < 4 {
                self.cur_mv[dir][n + 1] = self.cur_mv[dir][n];
            }
        }
    }

    pub fn predict_b_mv_field(
        &mut self,
        n: usize,
        dmv_x: [i32; 2],
        dmv_y: [i32; 2],
        one_mv: bool,
        pred_flag: [i32; 2],
    ) {
        let dir = usize::from(self.bmv_type == Vc1BType::Backward);
        if self.bmv_type == Vc1BType::Direct {
            let mut f = 0usize;
            let mut v = [[0i32; 2]; 2];
            if let Some(anchor) = self.bwd.as_ref() {
                if anchor.mb_width == self.mb_width && self.mb_y < anchor.mb_height {
                    let field_index = usize::from(self.second_field);
                    let i = anchor.direct_index(field_index, self.mb_y * self.mb_width + self.mb_x);
                    if (anchor.direct_flags[i] & 1) == 0 {
                        let co = anchor.direct_mv[i * 2];
                        for (d, vd) in v.iter_mut().enumerate() {
                            *vd = [
                                vc1_scale_mv(co[0] as i32, self.bfraction, d == 1, self.quarter_sample),
                                vc1_scale_mv(co[1] as i32, self.bfraction, d == 1, self.quarter_sample),
                            ];
                        }
                        f = usize::from((anchor.direct_flags[i] & 2) != 0);
                    }
                }
            }
            self.ref_field_type[0] = self.cur_field_type ^ f;
            self.ref_field_type[1] = self.cur_field_type ^ f;
            for k in 0..4 {
                let xy = self.block_index(self.mb_x as isize, self.mb_y as isize, k);
                for (d, vd) in v.iter().enumerate() {
                    self.mv[d][xy] = [vd[0] as i16, vd[1] as i16];
                    self.mv_field[d][xy] = f as u8;
                    self.cur_mv[d][k] = *vd;
                }
            }
            return;
        }
        if self.bmv_type == Vc1BType::Interpolated {
            self.predict_mv(0, dmv_x[0], dmv_y[0], true, pred_flag[0], 0);
            self.predict_mv(0, dmv_x[1], dmv_y[1], true, pred_flag[1], 1);
            return;
        }
        self.predict_mv(n, dmv_x[dir], dmv_y[dir], one_mv, pred_flag[dir], dir);
        if n == 3 || one_mv {
            let other = 1 - dir;
            self.predict_mv(0, dmv_x[other], dmv_y[other], true, 0, other);
        }
    }

    pub fn chroma_from_four(&self, mvx: &[i32; 4], mvy: &[i32; 4], intra: &[bool; 4]) -> (i32, i32, i32) {
        let mut idx = 0u32;
        for (k, &is_intra) in intra.iter().enumerate() {
            if is_intra {
                idx |= 1 << k;
            }
        }
        let count = idx.count_ones();
        match count {
            0 => (
                vc1_median4(mvx[0], mvx[1], mvx[2], mvx[3]),
                vc1_median4(mvy[0], mvy[1], mvy[2], mvy[3]),
                4,
            ),
            1 => {
                let k = idx.trailing_zeros() as usize;
                let mut o = [0usize; 3];
                let mut oi = 0;
                for m in 0..4 {
                    if m != k {
                        o[oi] = m;
                        oi += 1;
                    }
                }
                (
                    vc1_median(mvx[o[0]], mvx[o[1]], mvx[o[2]]),
                    vc1_median(mvy[o[0]], mvy[o[1]], mvy[o[2]]),
                    3,
                )
            }
            2 => {
                let mut o = [0usize; 2];
                let mut oi = 0;
                for (m, &is_intra) in intra.iter().enumerate() {
                    if !is_intra {
                        o[oi] = m;
                        oi += 1;
                    }
                }
                (
                    (mvx[o[0]] + mvx[o[1]]) / 2,
                    (mvy[o[0]] + mvy[o[1]]) / 2,
                    2,
                )
            }
            _ => (0, 0, 0),
        }
    }

    pub fn dominant_luma_mv(&self, dir: usize) -> (i32, i32, usize) {
        let mut flags = [false; 4];
        let mut opp = 0usize;
        for (k, slot) in flags.iter_mut().enumerate() {
            let f = self.mv_field[dir][self.block_index(self.mb_x as isize, self.mb_y as isize, k)] != 0;
            *slot = f;
            if f {
                opp += 1;
            }
        }
        let mvx = [
            self.cur_mv[dir][0][0],
            self.cur_mv[dir][1][0],
            self.cur_mv[dir][2][0],
            self.cur_mv[dir][3][0],
        ];
        let mvy = [
            self.cur_mv[dir][0][1],
            self.cur_mv[dir][1][1],
            self.cur_mv[dir][2][1],
            self.cur_mv[dir][3][1],
        ];
        match opp {
            0 | 4 => (
                vc1_median4(mvx[0], mvx[1], mvx[2], mvx[3]),
                vc1_median4(mvy[0], mvy[1], mvy[2], mvy[3]),
                opp,
            ),
            1 | 3 => {
                let target = opp == 3;
                let mut o = [0usize; 3];
                let mut oi = 0;
                for (k, &f) in flags.iter().enumerate() {
                    if f == target {
                        o[oi] = k;
                        oi += 1;
                    }
                }
                (
                    vc1_median(mvx[o[0]], mvx[o[1]], mvx[o[2]]),
                    vc1_median(mvy[o[0]], mvy[o[1]], mvy[o[2]]),
                    opp,
                )
            }
            _ => {
                let mut o = [0usize; 2];
                let mut oi = 0;
                for (k, &f) in flags.iter().enumerate() {
                    if !f {
                        o[oi] = k;
                        oi += 1;
                    }
                }
                (
                    (mvx[o[0]] + mvx[o[1]]) / 2,
                    (mvy[o[0]] + mvy[o[1]]) / 2,
                    opp,
                )
            }
        }
    }
}
