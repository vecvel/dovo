//! Slice and macroblock decoding for MPEG-1 / MPEG-2 (ISO/IEC 13818-2 6.2.4 - 6.2.6, 7.1 - 7.6).

use super::idct;
use super::motion::{self, FramePtrs};
use super::tables::{
    ADDRESS_INCREMENT, ALTERNATE, CODED_BLOCK_PATTERN, COEFFICIENTS_ONE, COEFFICIENTS_ZERO,
    DC_SIZE_CHROMA, DC_SIZE_LUMA, DM_VECTOR, END_OF_BLOCK, ESCAPE, INCREMENT_ESCAPE,
    INCREMENT_STUFFING, MB_BACKWARD, MB_FORWARD, MB_INTRA, MB_PATTERN, MB_QUANT, MOTION_CODE,
    Mpeg2Bits, Mpeg2Vlc, NON_LINEAR_SCALE, TYPE_B, TYPE_I, TYPE_P, ZIGZAG,
};

/// Picture-wide parameters shared across all slices of a picture.
pub(crate) struct Mpeg2PictureParams<'a> {
    pub(crate) mpeg2: bool,
    /// 1 I, 2 P, 3 B, 4 D (MPEG-1 DC-only pictures).
    pub(crate) coding_type: i32,
    /// 1 top field, 2 bottom field, 3 frame.
    pub(crate) structure: i32,
    pub(crate) second_field: bool,
    /// `f_code[s][t]` indexed as `s * 2 + t`.
    pub(crate) fcode: [i32; 4],
    pub(crate) full_pel_forward: bool,
    pub(crate) full_pel_backward: bool,
    pub(crate) intra_dc_precision: i32,
    pub(crate) frame_pred_frame_dct: bool,
    pub(crate) concealment: bool,
    pub(crate) q_scale_type: bool,
    pub(crate) intra_vlc: bool,
    pub(crate) alternate_scan: bool,
    pub(crate) top_field_first: bool,
    /// `chroma_format`: 1 4:2:0, 2 4:2:2, 3 4:4:4.
    pub(crate) chroma: i32,
    pub(crate) mb_width: usize,
    /// Macroblock rows of this picture (half the frame's for a field picture).
    pub(crate) mb_rows: usize,
    pub(crate) vertical_extension: bool,
    /// Base partition of a data-partitioned stream: slices carry `priority_breakpoint`.
    pub(crate) data_partitioning: bool,
    pub(crate) intra_q: &'a [u8; 64],
    pub(crate) non_intra_q: &'a [u8; 64],
    pub(crate) chroma_intra_q: &'a [u8; 64],
    pub(crate) chroma_non_intra_q: &'a [u8; 64],
    pub(crate) current: FramePtrs,
    pub(crate) forward: Option<FramePtrs>,
    pub(crate) backward: Option<FramePtrs>,
    /// Per macroblock `[status, x, y]` for concealment (`0` lost, `1` decoded, `2` decoded with
    /// forward vector `(x, y)` in half-samples of the picture's own lines, `3` concealed).
    pub(crate) map: &'a mut [i32],
}

impl Mpeg2PictureParams<'_> {
    #[inline]
    pub(crate) fn fcode(&self, s: usize, t: usize) -> i32 {
        self.fcode[s * 2 + t]
    }

    /// Parity of a field picture (`0` top, `1` bottom).
    #[inline]
    pub(crate) fn parity(&self) -> i32 {
        if self.structure == 2 { 1 } else { 0 }
    }

    #[inline]
    pub(crate) fn block_count(&self) -> usize {
        match self.chroma {
            1 => 6,
            2 => 8,
            _ => 12,
        }
    }
}

/// Decodes slices for a picture, keeping reusable coefficient and predictor scratch buffers.
pub(crate) struct Mpeg2SliceWorker {
    block: [i16; 64],
    /// `PMV[r][s][t]` and current macroblock vectors as `r * 4 + s * 2 + t`.
    pmv: [i32; 8],
    mv: [i32; 8],
    /// `motion_vertical_field_select[r][s]` as `r * 2 + s`.
    field_select: [i32; 4],
    /// DC predictors for Y, Cb, Cr.
    dc_predictor: [i32; 3],
    dmv0: i32,
    dmv1: i32,
    quantiser_scale: i32,
    previous_flags: i32,
    dc_only: bool,
    coefficient_limit: usize,
    vector: Option<(i32, i32)>,
    headers_only: i32,
}

impl Mpeg2SliceWorker {
    pub(crate) fn new() -> Self {
        Self {
            block: [0; 64],
            pmv: [0; 8],
            mv: [0; 8],
            field_select: [0; 4],
            dc_predictor: [0; 3],
            dmv0: 0,
            dmv1: 0,
            quantiser_scale: 2,
            previous_flags: 0,
            dc_only: true,
            coefficient_limit: usize::MAX,
            vector: None,
            headers_only: 0,
        }
    }

    /// Decodes the slice whose start code is at byte `start`; a syntax error ends it early.
    pub(crate) fn decode_slice(
        &mut self,
        start: usize,
        code: u8,
        data: &[u8],
        limit: usize,
        p: &mut Mpeg2PictureParams<'_>,
    ) {
        let mut bits = Mpeg2Bits::new(data, limit, start + 4);
        let mut row = (code as usize).saturating_sub(1);
        if p.vertical_extension {
            row += (bits.read(3) as usize) << 7;
        }
        self.coefficient_limit = usize::MAX;
        self.headers_only = 0;
        if p.data_partitioning {
            let breakpoint = bits.read(7);
            match breakpoint {
                64..=127 => self.coefficient_limit = (breakpoint - 63) as usize,
                1 => {
                    let first = row * p.mb_width;
                    let total = p.mb_width * p.mb_rows;
                    let end = (first + p.mb_width).min(total);
                    for address in first..end {
                        self.conceal(address, p);
                    }
                    return;
                }
                2 | 3 => self.headers_only = breakpoint,
                _ => return,
            }
        }
        self.quantiser_scale = Self::scale(bits.read(5), p);
        if p.mpeg2 && bits.peek(1) == 1 {
            bits.skip(9);
        }
        while bits.flag() {
            bits.skip(8);
            if bits.overrun() {
                return;
            }
        }
        self.reset_dc(p);
        self.reset_vectors();
        self.previous_flags = 0;

        let total = p.mb_width * p.mb_rows;
        let mut increment = Self::read_increment(&mut bits);
        if increment <= 0 {
            return;
        }
        let mut address = row * p.mb_width + (increment as usize) - 1;
        while address < total && !bits.overrun() {
            if self.headers_only == 2 {
                self.conceal(address, p);
            } else {
                if !self.decode_macroblock(address, &mut bits, p) {
                    return;
                }
                self.record(address, p);
            }
            if bits.peek(23) == 0 || bits.overrun() {
                return;
            }
            increment = Self::read_increment(&mut bits);
            if increment <= 0 {
                return;
            }
            if increment > 1 {
                let end = (address + increment as usize).min(total);
                for skipped in (address + 1)..end {
                    if self.headers_only == 2 && p.coding_type == 3 {
                        self.conceal(skipped, p);
                    } else {
                        self.skip_macroblock(skipped, p);
                        self.record(skipped, p);
                    }
                }
            }
            address += increment as usize;
        }
    }

    fn read_increment(bits: &mut Mpeg2Bits<'_>) -> i32 {
        let mut increment = 0i32;
        loop {
            let value = ADDRESS_INCREMENT.read(bits);
            if value == Mpeg2Vlc::INVALID || bits.overrun() {
                return 0;
            }
            if value == INCREMENT_STUFFING {
                continue;
            }
            if value == INCREMENT_ESCAPE {
                increment += 33;
                continue;
            }
            return increment + value;
        }
    }

    #[inline]
    fn scale(code: i32, p: &Mpeg2PictureParams<'_>) -> i32 {
        let c = (code & 31) as usize;
        if p.mpeg2 && p.q_scale_type {
            NON_LINEAR_SCALE[c]
        } else {
            (c as i32) << 1
        }
    }

    #[inline]
    fn reset_dc(&mut self, p: &Mpeg2PictureParams<'_>) {
        let value = 1 << (7 + p.intra_dc_precision);
        self.dc_predictor = [value, value, value];
    }

    #[inline]
    fn reset_vectors(&mut self) {
        self.pmv.fill(0);
    }

    fn decode_macroblock(
        &mut self,
        address: usize,
        bits: &mut Mpeg2Bits<'_>,
        p: &mut Mpeg2PictureParams<'_>,
    ) -> bool {
        let mbx = address % p.mb_width;
        let mby = address / p.mb_width;
        self.vector = None;

        if p.coding_type == 4 {
            if bits.read(1) != 1 {
                return false;
            }
            for b in 0..6 {
                if !self.decode_block(b, true, bits, p) {
                    self.block.fill(0);
                    return false;
                }
                let (dst, stride) = Self::destination(b, mbx, mby, false, p);
                unsafe {
                    idct::apply(&mut self.block, self.dc_only, dst, stride, false);
                }
            }
            return bits.read(1) == 1 && !bits.overrun();
        }

        let table = match p.coding_type {
            1 => &*TYPE_I,
            2 => &*TYPE_P,
            _ => &*TYPE_B,
        };
        let flags = table.read(bits);
        if flags == Mpeg2Vlc::INVALID {
            return false;
        }
        let intra = (flags & MB_INTRA) != 0;
        let mut forward = (flags & MB_FORWARD) != 0;
        let backward = (flags & MB_BACKWARD) != 0;
        let mut motion_type = if p.structure == 3 { 2 } else { 1 };
        let mut field_dct = false;
        if p.mpeg2 {
            if forward || backward {
                if p.structure != 3 || !p.frame_pred_frame_dct {
                    motion_type = bits.read(2);
                }
                if motion_type == 0 {
                    return false;
                }
            }
            if p.structure == 3 && !p.frame_pred_frame_dct && (flags & (MB_INTRA | MB_PATTERN)) != 0
            {
                field_dct = bits.flag();
            }
        }
        if (flags & MB_QUANT) != 0 {
            self.quantiser_scale = Self::scale(bits.read(5), p);
        }

        if intra {
            if p.concealment {
                let mt = if p.structure == 3 { 2 } else { 1 };
                if !self.motion_vectors(0, mt, bits, p) {
                    return false;
                }
                bits.skip(1);
                self.vector = Some((self.mv[0], self.mv[1]));
            } else {
                self.reset_vectors();
            }
            self.previous_flags = 0;
            if self.headers_only == 3 {
                self.conceal(address, p);
                return !bits.overrun();
            }
        } else {
            self.reset_dc(p);
            if forward || backward {
                if forward && !self.motion_vectors(0, motion_type, bits, p) {
                    return false;
                }
                if backward && !self.motion_vectors(1, motion_type, bits, p) {
                    return false;
                }
            } else {
                self.reset_vectors();
                self.zero_prediction(p);
                motion_type = if p.structure == 3 { 2 } else { 1 };
                forward = true;
            }
            self.previous_flags =
                (if forward { MB_FORWARD } else { 0 }) | (if backward { MB_BACKWARD } else { 0 });
            if forward {
                self.vector = Some(self.forward_vector(motion_type, p));
            }
            self.predict(mbx, mby, forward, backward, motion_type, p);
            if self.headers_only == 3 {
                return !bits.overrun();
            }
        }

        let count = p.block_count();
        let pattern: usize = if intra {
            (1usize << count) - 1
        } else if (flags & MB_PATTERN) != 0 {
            let mut cbp = CODED_BLOCK_PATTERN.read(bits);
            if cbp == Mpeg2Vlc::INVALID {
                return false;
            }
            if p.chroma == 2 {
                cbp = (cbp << 2) | bits.read(2);
            } else if p.chroma == 3 {
                cbp = (cbp << 6) | bits.read(6);
            }
            cbp as usize
        } else {
            0
        };
        if pattern == 0 {
            return !bits.overrun();
        }
        for b in 0..count {
            if (pattern & (1usize << (count - 1 - b))) == 0 {
                continue;
            }
            if !self.decode_block(b, intra, bits, p) {
                self.block.fill(0);
                return false;
            }
            let (dst, stride) = Self::destination(b, mbx, mby, field_dct, p);
            unsafe {
                idct::apply(&mut self.block, self.dc_only, dst, stride, !intra);
            }
        }
        !bits.overrun()
    }

    fn conceal(&mut self, address: usize, p: &mut Mpeg2PictureParams<'_>) {
        let mbx = address % p.mb_width;
        let mby = address / p.mb_width;
        let source = p.forward.or(p.backward);
        for b in 0..p.block_count() {
            let (dst, stride) = Self::destination(b, mbx, mby, false, p);
            if let Some(src_frame) = source {
                let (cur_base, src_base) = if b < 4 {
                    (p.current.y, src_frame.y)
                } else if ((b - 4) & 1) == 0 {
                    (p.current.cb, src_frame.cb)
                } else {
                    (p.current.cr, src_frame.cr)
                };
                unsafe {
                    let offset = dst.offset_from(cur_base);
                    let src = src_base.offset(offset);
                    for row in 0..8 {
                        std::ptr::copy_nonoverlapping(
                            src.add(row * stride),
                            dst.add(row * stride),
                            8,
                        );
                    }
                }
            } else {
                for row in 0..8 {
                    unsafe {
                        std::ptr::write_bytes(dst.add(row * stride), 128, 8);
                    }
                }
            }
        }
        self.vector = None;
        self.record(address, p);
    }

    #[inline]
    fn record(&self, address: usize, p: &mut Mpeg2PictureParams<'_>) {
        let base = address * 3;
        if let Some((vx, vy)) = self.vector {
            p.map[base] = 2;
            p.map[base + 1] = vx;
            p.map[base + 2] = vy;
        } else {
            p.map[base] = 1;
        }
    }

    fn skip_macroblock(&mut self, address: usize, p: &Mpeg2PictureParams<'_>) {
        self.reset_dc(p);
        self.vector = None;
        let mbx = address % p.mb_width;
        let mby = address / p.mb_width;
        let default_mt = if p.structure == 3 { 2 } else { 1 };
        if p.coding_type == 2 {
            self.reset_vectors();
            self.zero_prediction(p);
            self.vector = Some((0, 0));
            self.predict(mbx, mby, true, false, default_mt, p);
        } else if p.coding_type == 3 && self.previous_flags != 0 {
            self.mv[..4].copy_from_slice(&self.pmv[..4]);
            if p.structure != 3 {
                let parity = p.parity();
                self.field_select[0] = parity;
                self.field_select[1] = parity;
            }
            if (self.previous_flags & MB_FORWARD) != 0 {
                self.vector = Some(self.forward_vector(default_mt, p));
            }
            self.predict(
                mbx,
                mby,
                (self.previous_flags & MB_FORWARD) != 0,
                (self.previous_flags & MB_BACKWARD) != 0,
                default_mt,
                p,
            );
        }
    }

    #[inline]
    fn forward_vector(&self, motion_type: i32, p: &Mpeg2PictureParams<'_>) -> (i32, i32) {
        let unit = if !p.mpeg2 && p.full_pel_forward { 2 } else { 1 };
        let field_in_frame = p.structure == 3 && p.mpeg2 && motion_type != 2;
        (
            self.mv[0] * unit,
            self.mv[1] * unit * if field_in_frame { 2 } else { 1 },
        )
    }

    #[inline]
    fn zero_prediction(&mut self, p: &Mpeg2PictureParams<'_>) {
        self.mv.fill(0);
        self.field_select[0] = p.parity();
    }

    fn motion_vectors(
        &mut self,
        s: usize,
        motion_type: i32,
        bits: &mut Mpeg2Bits<'_>,
        p: &Mpeg2PictureParams<'_>,
    ) -> bool {
        let mut count = 1;
        let mut field_format = false;
        let mut dual_prime = false;
        if p.mpeg2 {
            if p.structure == 3 {
                match motion_type {
                    1 => {
                        count = 2;
                        field_format = true;
                    }
                    3 => {
                        field_format = true;
                        dual_prime = true;
                    }
                    _ => {}
                }
            } else {
                field_format = true;
                match motion_type {
                    2 => count = 2,
                    3 => dual_prime = true,
                    _ => {}
                }
            }
        }
        let field_in_frame = field_format && p.structure == 3;
        if count == 1 {
            if field_format && !dual_prime {
                self.field_select[s] = bits.read(1);
            }
            if !self.vector(0, s, dual_prime, field_in_frame, bits, p) {
                return false;
            }
            self.pmv[4 + s * 2] = self.pmv[s * 2];
            self.pmv[5 + s * 2] = self.pmv[s * 2 + 1];
        } else {
            self.field_select[s] = bits.read(1);
            if !self.vector(0, s, false, field_in_frame, bits, p) {
                return false;
            }
            self.field_select[2 + s] = bits.read(1);
            if !self.vector(1, s, false, field_in_frame, bits, p) {
                return false;
            }
        }
        true
    }

    fn vector(
        &mut self,
        r: usize,
        s: usize,
        dual_prime: bool,
        field_in_frame: bool,
        bits: &mut Mpeg2Bits<'_>,
        p: &Mpeg2PictureParams<'_>,
    ) -> bool {
        for t in 0..2 {
            let code = MOTION_CODE.read(bits);
            if code == Mpeg2Vlc::INVALID {
                return false;
            }
            let r_size = (p.fcode(s, t) - 1).clamp(0, 14) as usize;
            let mut delta = code;
            if r_size > 0 && code != 0 {
                let residual = bits.read(r_size);
                delta = ((code.abs() - 1) << r_size) + residual + 1;
                if code < 0 {
                    delta = -delta;
                }
            }
            if dual_prime {
                let d = DM_VECTOR.read(bits);
                if d == Mpeg2Vlc::INVALID {
                    return false;
                }
                if t == 0 {
                    self.dmv0 = d;
                } else {
                    self.dmv1 = d;
                }
            }
            let f = 1i32 << r_size;
            let index = r * 4 + s * 2 + t;
            let mut prediction = self.pmv[index];
            if field_in_frame && t == 1 {
                prediction >>= 1;
            }
            let mut value = prediction + delta;
            if value < -16 * f {
                value += 32 * f;
            } else if value > 16 * f - 1 {
                value -= 32 * f;
            }
            self.pmv[index] = if field_in_frame && t == 1 {
                value * 2
            } else {
                value
            };
            self.mv[index] = value;
        }
        true
    }

    fn predict(
        &self,
        mbx: usize,
        mby: usize,
        forward: bool,
        backward: bool,
        motion_type: i32,
        p: &Mpeg2PictureParams<'_>,
    ) {
        let mut average = false;
        if forward && let Some(ref_frame) = p.forward {
            self.predict_direction(0, ref_frame, mbx, mby, motion_type, false, p);
            average = true;
        }
        if backward && let Some(ref_frame) = p.backward {
            self.predict_direction(1, ref_frame, mbx, mby, motion_type, average, p);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn predict_direction(
        &self,
        s: usize,
        ref_frame: FramePtrs,
        mbx: usize,
        mby: usize,
        motion_type: i32,
        average: bool,
        p: &Mpeg2PictureParams<'_>,
    ) {
        let cur = p.current;
        let x = (mbx * 16) as i32;
        let unit = if !p.mpeg2
            && (if s == 0 {
                p.full_pel_forward
            } else {
                p.full_pel_backward
            }) {
            2
        } else {
            1
        };
        let vx = |r: usize| self.mv[r * 4 + s * 2] * unit;
        let vy = |r: usize| self.mv[r * 4 + s * 2 + 1] * unit;

        if p.structure == 3 {
            match motion_type {
                1 => {
                    for r in 0..2 {
                        unsafe {
                            motion::predict(
                                ref_frame,
                                self.field_select[r * 2 + s],
                                cur,
                                r as i32,
                                x,
                                (mby * 8) as i32,
                                16,
                                8,
                                vx(r),
                                vy(r),
                                p.chroma,
                                average,
                            );
                        }
                    }
                }
                3 => {
                    for parity in 0..2 {
                        unsafe {
                            motion::predict(
                                ref_frame,
                                parity,
                                cur,
                                parity,
                                x,
                                (mby * 8) as i32,
                                16,
                                8,
                                vx(0),
                                vy(0),
                                p.chroma,
                                false,
                            );
                        }
                        let m = if p.top_field_first {
                            if parity == 0 { 1 } else { 3 }
                        } else if parity == 0 {
                            3
                        } else {
                            1
                        };
                        let (dx, dy) = self.dual_prime_vector(
                            vx(0),
                            vy(0),
                            m,
                            if parity == 0 { -1 } else { 1 },
                        );
                        unsafe {
                            motion::predict(
                                ref_frame,
                                1 - parity,
                                cur,
                                parity,
                                x,
                                (mby * 8) as i32,
                                16,
                                8,
                                dx,
                                dy,
                                p.chroma,
                                true,
                            );
                        }
                    }
                }
                _ => unsafe {
                    motion::predict(
                        ref_frame,
                        -1,
                        cur,
                        -1,
                        x,
                        (mby * 16) as i32,
                        16,
                        16,
                        vx(0),
                        vy(0),
                        p.chroma,
                        average,
                    );
                },
            }
            return;
        }

        let parity = p.parity();
        let field_ref = |select: i32| -> FramePtrs {
            if p.coding_type == 2 && p.second_field && select != parity {
                cur
            } else {
                ref_frame
            }
        };
        match motion_type {
            2 => {
                for r in 0..2 {
                    let select = self.field_select[r * 2 + s];
                    unsafe {
                        motion::predict(
                            field_ref(select),
                            select,
                            cur,
                            parity,
                            x,
                            (mby * 16 + r * 8) as i32,
                            16,
                            8,
                            vx(r),
                            vy(r),
                            p.chroma,
                            average,
                        );
                    }
                }
            }
            3 => {
                unsafe {
                    motion::predict(
                        field_ref(parity),
                        parity,
                        cur,
                        parity,
                        x,
                        (mby * 16) as i32,
                        16,
                        16,
                        vx(0),
                        vy(0),
                        p.chroma,
                        false,
                    );
                }
                let (dx, dy) =
                    self.dual_prime_vector(vx(0), vy(0), 1, if parity == 0 { -1 } else { 1 });
                unsafe {
                    motion::predict(
                        field_ref(1 - parity),
                        1 - parity,
                        cur,
                        parity,
                        x,
                        (mby * 16) as i32,
                        16,
                        16,
                        dx,
                        dy,
                        p.chroma,
                        true,
                    );
                }
            }
            _ => {
                let select = self.field_select[s];
                unsafe {
                    motion::predict(
                        field_ref(select),
                        select,
                        cur,
                        parity,
                        x,
                        (mby * 16) as i32,
                        16,
                        16,
                        vx(0),
                        vy(0),
                        p.chroma,
                        average,
                    );
                }
            }
        }
    }

    #[inline]
    fn dual_prime_vector(&self, x: i32, y: i32, m: i32, e: i32) -> (i32, i32) {
        (
            ((x * m + if x > 0 { 1 } else { 0 }) >> 1) + self.dmv0,
            ((y * m + if y > 0 { 1 } else { 0 }) >> 1) + e + self.dmv1,
        )
    }

    fn decode_block(
        &mut self,
        b: usize,
        intra: bool,
        bits: &mut Mpeg2Bits<'_>,
        p: &Mpeg2PictureParams<'_>,
    ) -> bool {
        let luma = b < 4;
        let scan = if p.alternate_scan {
            &ALTERNATE
        } else {
            &ZIGZAG
        };
        let qs = self.quantiser_scale;
        let mut parity: i32 = 0;
        let mut only_dc = true;
        let mut i: isize;
        let mut first: bool;
        let q: &[u8; 64];
        let table: &Mpeg2Vlc;

        if intra {
            q = if luma { p.intra_q } else { p.chroma_intra_q };
            let cc = if luma { 0 } else { 1 + ((b - 4) & 1) };
            let size = if luma {
                DC_SIZE_LUMA.read(bits)
            } else {
                DC_SIZE_CHROMA.read(bits)
            };
            if size == Mpeg2Vlc::INVALID {
                return false;
            }
            let mut diff = 0i32;
            if size > 0 {
                let sz = size as usize;
                let v = bits.read(sz);
                diff = if (v & (1 << (sz - 1))) != 0 {
                    v
                } else {
                    v - (1 << sz) + 1
                };
            }
            let predictor = self.dc_predictor[cc] + diff;
            self.dc_predictor[cc] = predictor;
            let dc = (predictor << (3 - p.intra_dc_precision)).clamp(-2048, 2047);
            self.block[0] = dc as i16;
            if p.coding_type == 4 {
                self.dc_only = true;
                return true;
            }
            parity = dc;
            i = 0;
            first = false;
            table = if p.mpeg2 && p.intra_vlc {
                &*COEFFICIENTS_ONE
            } else {
                &*COEFFICIENTS_ZERO
            };
        } else {
            q = if luma {
                p.non_intra_q
            } else {
                p.chroma_non_intra_q
            };
            i = -1;
            first = true;
            table = &*COEFFICIENTS_ZERO;
        }

        let mut taken = if intra { 1usize } else { 0 };
        let limit = self.coefficient_limit;
        while taken < limit {
            taken += 1;
            let run: i32;
            let mut level: i32;
            if first && bits.peek(1) == 1 {
                level = if (bits.peek(2) & 1) == 1 { -1 } else { 1 };
                run = 0;
                bits.skip(2);
            } else {
                let v = table.read(bits);
                if v == Mpeg2Vlc::INVALID {
                    return false;
                }
                if v == END_OF_BLOCK {
                    break;
                }
                if v == ESCAPE {
                    run = bits.read(6);
                    if p.mpeg2 {
                        level = bits.read(12);
                        if level >= 2048 {
                            level -= 4096;
                        }
                        if level == 0 {
                            return false;
                        }
                    } else {
                        level = bits.read(8);
                        if level == 0 {
                            level = bits.read(8);
                        } else if level == 128 {
                            level = bits.read(8) - 256;
                        } else if level > 128 {
                            level -= 256;
                        }
                    }
                } else {
                    run = v & 63;
                    level = v >> 6;
                }
            }
            first = false;
            i += (run as isize) + 1;
            if i > 63 || bits.overrun() {
                return false;
            }
            let pos = scan[i as usize] as usize;
            let w = q[pos] as i32;
            let mut f = if intra {
                (level * w * qs) / 16
            } else {
                ((2 * level + if level > 0 { 1 } else { -1 }) * w * qs) / 32
            };
            if !p.mpeg2 && (f & 1) == 0 && f != 0 {
                f -= if f > 0 { 1 } else { -1 };
            }
            f = f.clamp(-2048, 2047);
            self.block[pos] = f as i16;
            parity ^= f;
            if pos != 0 {
                only_dc = false;
            }
        }

        if p.mpeg2 && (parity & 1) == 0 {
            self.block[63] ^= 1;
            only_dc = false;
        }
        self.dc_only = only_dc;
        true
    }

    #[inline]
    fn destination(
        b: usize,
        mbx: usize,
        mby: usize,
        field_dct: bool,
        p: &Mpeg2PictureParams<'_>,
    ) -> (*mut u8, usize) {
        let cur = p.current;
        let field_picture = p.structure != 3;
        if b < 4 {
            let stride = if field_picture {
                cur.width * 2
            } else {
                cur.width
            };
            let base = unsafe {
                cur.y
                    .add((if p.structure == 2 { cur.width } else { 0 }) + mbx * 16 + (b & 1) * 8)
            };
            let by = b >> 1;
            return if field_dct {
                (unsafe { base.add((mby * 16 + by) * stride) }, stride * 2)
            } else {
                (unsafe { base.add((mby * 16 + by * 8) * stride) }, stride)
            };
        }
        let plane = if ((b - 4) & 1) == 0 { cur.cb } else { cur.cr };
        let cw = cur.chroma_width;
        let stride = if field_picture { cw * 2 } else { cw };
        let base = unsafe { plane.add(if p.structure == 2 { cw } else { 0 }) };
        let j = (b - 4) >> 1;
        match p.chroma {
            1 => (unsafe { base.add(mby * 8 * stride + mbx * 8) }, stride),
            2 => {
                let x = mbx * 8;
                if field_dct {
                    (unsafe { base.add((mby * 16 + j) * stride + x) }, stride * 2)
                } else {
                    (unsafe { base.add((mby * 16 + j * 8) * stride + x) }, stride)
                }
            }
            _ => {
                let x = mbx * 16 + (j >> 1) * 8;
                let by = j & 1;
                if field_dct {
                    (
                        unsafe { base.add((mby * 16 + by) * stride + x) },
                        stride * 2,
                    )
                } else {
                    (
                        unsafe { base.add((mby * 16 + by * 8) * stride + x) },
                        stride,
                    )
                }
            }
        }
    }
}
