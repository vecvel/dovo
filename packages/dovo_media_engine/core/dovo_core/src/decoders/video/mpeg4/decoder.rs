//! MPEG-4 Part 2 (ISO/IEC 14496-2 Simple and Advanced Simple Profiles), ITU-T H.263
//! (baseline, PLUSPTYPE version 2, I263), and Flash H.263 decoder.

use std::collections::HashSet;

use crate::decoders::video::mpeg4::bits::{M4vBitReader, M4vPacketBuffer};
use crate::decoders::video::mpeg4::dsp::{
    M4vFrame, M4vPlane, bilinear, half_pel, inverse_transform_store, quarter_pel,
};
use crate::decoders::video::mpeg4::h263::{
    H263IntraPredictor, blend_obmc, deblock, unlimited_component,
};
use crate::decoders::video::mpeg4::headers::{
    EncoderIdentity, H263State, Quirks, SpriteMode, Vol, Vop, VopType,
};
use crate::decoders::video::mpeg4::tables::{
    ALTERNATE_HORIZONTAL, ALTERNATE_VERTICAL, CHROMA_QUANT, COEFFICIENT_ESCAPE, INTRA_DC_THRESHOLD,
    INTRA_LAST_START, INTRA_LEVEL, INTRA_RUN, M4vTables, MODIFIED_QUANT_DOWN, MODIFIED_QUANT_UP,
    ZIGZAG, dc_scaler,
};
use crate::decoders::video::{ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoPicture};
use crate::media::Colour;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Syntax {
    Mpeg4,
    H263,
    I263,
    Flash,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Vec2 {
    x: i32,
    y: i32,
}

impl Vec2 {
    const ZERO: Self = Self { x: 0, y: 0 };

    #[inline]
    fn new(x: i32, y: i32) -> Self {
        Self { x, y }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
enum MbKind {
    Intra = 0,
    Inter = 1,
    Inter4v = 2,
    Skipped = 3,
    Gmc = 4,
    Field = 5,
    GmcSkipped = 6,
}

struct MbStore {
    kind: Vec<MbKind>,
    packet: Vec<i32>,
    qp: Vec<u8>,
    mvs: Vec<Vec2>,
    field_mvs: Vec<Vec2>,
    field_refs: Vec<u8>,
    pred: Vec<i16>,
}

impl MbStore {
    fn new(mb_w: usize, mb_h: usize) -> Self {
        let count = mb_w * mb_h;
        Self {
            kind: vec![MbKind::Intra; count],
            packet: vec![-1; count],
            qp: vec![1; count],
            mvs: vec![Vec2::ZERO; count * 4],
            field_mvs: vec![Vec2::ZERO; count * 2],
            field_refs: vec![0; count],
            pred: vec![0; count * 6 * 16],
        }
    }
}

struct MbHeader {
    mb_type: i32,
    cbp: i32,
    ac_pred: bool,
    mcsel: bool,
    not_coded: bool,
    field_dct: bool,
    field_pred: bool,
    field_refs: i32,
    use_dc_vlc: bool,
    qp: i32,
    dc: [i32; 6],
    mv: [Vec2; 4],
}

impl Default for MbHeader {
    fn default() -> Self {
        Self {
            mb_type: 0,
            cbp: 0,
            ac_pred: false,
            mcsel: false,
            not_coded: false,
            field_dct: false,
            field_pred: false,
            field_refs: 0,
            use_dc_vlc: false,
            qp: 1,
            dc: [0; 6],
            mv: [Vec2::ZERO; 4],
        }
    }
}

impl MbHeader {
    #[inline]
    fn is_intra(&self) -> bool {
        self.mb_type >= 3
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum H263BlockResult {
    Ok,
    Bad,
    Overrun,
}

/// Global motion compensation parameters for an S-VOP (14496-2 section 7.8).
#[derive(Clone, Default)]
struct M4vGmc {
    translation: bool,
    luma_offset: (isize, isize),
    chroma_offset: (isize, isize),
    luma_origin: (isize, isize),
    chroma_origin: (isize, isize),
    dxx: isize,
    dxy: isize,
    dyx: isize,
    dyy: isize,
    shift: usize,
    precision: usize,
    width: usize,
    height: usize,
    edge_width: usize,
    edge_height: usize,
    qpel: bool,
    vector_range: i32,
    legacy: bool,
}

impl M4vGmc {
    fn new(
        vop: &Vop,
        vol: &Vol,
        qpel: bool,
        edge_width: usize,
        edge_height: usize,
        legacy: bool,
    ) -> Self {
        let accuracy = vol.warping_accuracy;
        let precision = accuracy + 1;
        let s = 2isize << accuracy;
        let width = vol.width.max(1);
        let height = vol.height.max(1);
        let edge_width = edge_width.max(1);
        let edge_height = edge_height.max(1);
        let vector_range = 1i32 << (vop.fcode_forward + 4);

        let mut g = Self {
            translation: true,
            precision,
            width,
            height,
            edge_width,
            edge_height,
            qpel,
            vector_range,
            legacy,
            ..Default::default()
        };

        let count = vop.warp.len().min(vol.warping_points).min(3);
        let mut d = [(0isize, 0isize); 3];
        for (slot, &(du, dv)) in d.iter_mut().zip(vop.warp.iter().take(count)) {
            *slot = (du as isize, dv as isize);
        }

        let half = s >> 1;
        let p0 = if legacy {
            d[0]
        } else {
            (d[0].0.wrapping_mul(half), d[0].1.wrapping_mul(half))
        };
        if count < 2 {
            g.set_translation(p0, ((p0.0 >> 1) | (p0.0 & 1), (p0.1 >> 1) | (p0.1 & 1)));
            return g;
        }

        let w = width as isize;
        let h = height as isize;
        let p1 = if legacy {
            (s * w + d[0].0 + d[1].0, d[0].1 + d[1].1)
        } else {
            (
                (2 * w + d[0].0 + d[1].0).wrapping_mul(half),
                (d[0].1 + d[1].1).wrapping_mul(half),
            )
        };
        let p2 = if legacy {
            (d[0].0 + d[2].0, s * h + d[0].1 + d[2].1)
        } else {
            (
                (d[0].0 + d[2].0).wrapping_mul(half),
                (2 * h + d[0].1 + d[2].1).wrapping_mul(half),
            )
        };

        let mut alpha = 0usize;
        let mut beta = 0usize;
        while (1isize << alpha) < w {
            alpha += 1;
        }
        while (1isize << beta) < h {
            beta += 1;
        }
        let wv = 1isize << alpha;
        let hv = 1isize << beta;
        let rho = 3 - accuracy;
        let r = 1isize << rho;

        let v1 = (
            16 * wv + Self::divide_rounded((w - wv) * r * p0.0 + wv * (r * p1.0 - 16 * w), w),
            Self::divide_rounded((w - wv) * r * p0.1 + wv * r * p1.1, w),
        );
        let v2 = (
            Self::divide_rounded((h - hv) * r * p0.0 + hv * r * p2.0, h),
            16 * hv + Self::divide_rounded((h - hv) * r * p0.1 + hv * (r * p2.1 - 16 * h), h),
        );
        let e1 = (v1.0.wrapping_sub(p0.0 * r), v1.1.wrapping_sub(p0.1 * r));
        if count == 2 {
            g.shift = alpha + rho;
            g.dxx = e1.0;
            g.dxy = -e1.1;
            g.dyx = e1.1;
            g.dyy = e1.0;
        } else {
            let common = alpha.min(beta);
            let w3 = wv >> common;
            let h3 = hv >> common;
            let e2 = (v2.0.wrapping_sub(p0.0 * r), v2.1.wrapping_sub(p0.1 * r));
            g.shift = alpha + beta + rho - common;
            g.dxx = e1.0 * h3;
            g.dxy = e2.0 * w3;
            g.dyx = e1.1 * h3;
            g.dyy = e2.1 * w3;
        }

        let shift_bias = if g.shift > 0 {
            1isize << (g.shift - 1)
        } else {
            0
        };
        g.luma_origin = (
            (p0.0.wrapping_shl(g.shift as u32)).wrapping_add(shift_bias),
            (p0.1.wrapping_shl(g.shift as u32)).wrapping_add(shift_bias),
        );
        let chroma_bias = (1isize << (g.shift + 1)) - (1isize << (g.shift + 4 - rho));
        g.chroma_origin = (
            (g.dxx + g.dxy)
                .wrapping_add(p0.0.wrapping_shl((g.shift + 1) as u32))
                .wrapping_add(chroma_bias),
            (g.dyx + g.dyy)
                .wrapping_add(p0.1.wrapping_shl((g.shift + 1) as u32))
                .wrapping_add(chroma_bias),
        );

        if g.dxx == (s << g.shift) && g.dyy == (s << g.shift) && g.dxy == 0 && g.dyx == 0 {
            g.set_translation(
                (g.luma_origin.0 >> g.shift, g.luma_origin.1 >> g.shift),
                (
                    g.chroma_origin.0 >> (g.shift + 2),
                    g.chroma_origin.1 >> (g.shift + 2),
                ),
            );
            return g;
        }
        g.translation = false;
        g
    }

    fn set_translation(&mut self, luma: (isize, isize), chroma: (isize, isize)) {
        self.translation = true;
        self.luma_offset = luma;
        self.chroma_offset = chroma;
    }

    #[inline]
    fn divide_rounded(a: isize, b: isize) -> isize {
        if a >= 0 {
            (a + b / 2) / b
        } else {
            (a - b / 2) / b
        }
    }

    #[inline]
    fn shift_rounded(a: isize, bits: isize) -> isize {
        if bits <= 0 {
            return a << (-bits as u32);
        }
        let half = 1isize << (bits - 1);
        if a > 0 {
            (a + half) >> bits
        } else {
            (a + half - 1) >> bits
        }
    }

    fn vector(&self, mbx: usize, mby: usize) -> Vec2 {
        let units = if self.qpel { 1isize } else { 0isize };
        let prec = self.precision as isize;
        let (sx, sy) = if self.translation && self.legacy && prec > units {
            let divisor = 1isize << ((prec - 1 - units) as u32);
            (self.luma_offset.0 / divisor, self.luma_offset.1 / divisor)
        } else if self.translation {
            (
                Self::shift_rounded(self.luma_offset.0 << units, prec - 1),
                Self::shift_rounded(self.luma_offset.1 << units, prec - 1),
            )
        } else {
            let unit = (1isize << self.precision) << self.shift;
            let x0 = (mbx * 16) as isize;
            let y0 = (mby * 16) as isize;
            let mut total_x = 0isize;
            let mut total_y = 0isize;
            for j in 0..16isize {
                let mut vx = self.luma_origin.0 + (self.dxx - unit) * x0 + self.dxy * (y0 + j);
                let mut vy = self.luma_origin.1 + self.dyx * x0 + (self.dyy - unit) * (y0 + j);
                for _ in 0..16 {
                    total_x += vx >> self.shift;
                    total_y += vy >> self.shift;
                    vx += self.dxx - unit;
                    vy += self.dyx;
                }
            }
            let bits = prec - 1 + 8 - units;
            (
                Self::shift_rounded(total_x, bits),
                Self::shift_rounded(total_y, bits),
            )
        };
        let lo = -self.vector_range;
        let hi = self.vector_range - 1;
        Vec2::new((sx as i32).clamp(lo, hi), (sy as i32).clamp(lo, hi))
    }

    fn predict(
        &self,
        ref_frame: &M4vFrame,
        dst: &mut M4vFrame,
        mbx: usize,
        mby: usize,
        rounding: i32,
    ) {
        let x = (mbx * 16) as isize;
        let y = (mby * 16) as isize;
        if self.translation {
            self.predict_translation(
                &ref_frame.y,
                &mut dst.y,
                x,
                y,
                16,
                self.luma_offset,
                (self.width as isize, self.height as isize),
                rounding,
            );
            let chroma_limit = ((self.width >> 1) as isize, (self.height >> 1) as isize);
            self.predict_translation(
                &ref_frame.cb,
                &mut dst.cb,
                x / 2,
                y / 2,
                8,
                self.chroma_offset,
                chroma_limit,
                rounding,
            );
            self.predict_translation(
                &ref_frame.cr,
                &mut dst.cr,
                x / 2,
                y / 2,
                8,
                self.chroma_offset,
                chroma_limit,
                rounding,
            );
            return;
        }
        let chroma_w = self.edge_width.div_ceil(2) as isize;
        let chroma_h = self.edge_height.div_ceil(2) as isize;
        self.predict_affine(
            &ref_frame.y,
            &mut dst.y,
            x,
            y,
            16,
            self.luma_origin,
            1,
            self.shift,
            self.edge_width as isize,
            self.edge_height as isize,
            rounding,
        );
        self.predict_affine(
            &ref_frame.cb,
            &mut dst.cb,
            x / 2,
            y / 2,
            8,
            self.chroma_origin,
            4,
            self.shift + 2,
            chroma_w,
            chroma_h,
            rounding,
        );
        self.predict_affine(
            &ref_frame.cr,
            &mut dst.cr,
            x / 2,
            y / 2,
            8,
            self.chroma_origin,
            4,
            self.shift + 2,
            chroma_w,
            chroma_h,
            rounding,
        );
    }

    #[allow(clippy::too_many_arguments)]
    fn predict_translation(
        &self,
        src: &M4vPlane,
        dst: &mut M4vPlane,
        x: isize,
        y: isize,
        size: isize,
        offset: (isize, isize),
        limit: (isize, isize),
        rounding: i32,
    ) {
        let mask = (1isize << self.precision) - 1;
        let mut ix = x + (offset.0 >> self.precision);
        let mut iy = y + (offset.1 >> self.precision);
        let mut fx = offset.0 & mask;
        let mut fy = offset.1 & mask;
        ix = ix.clamp(-size, limit.0);
        iy = iy.clamp(-size, limit.1);
        if ix == limit.0 {
            fx = 0;
        }
        if iy == limit.1 {
            fy = 0;
        }
        unsafe {
            bilinear(
                src.ptr(ix, iy),
                src.stride as isize,
                dst.ptr_mut(x, y),
                dst.stride as isize,
                size as i32,
                size as i32,
                fx as i32,
                fy as i32,
                self.precision as i32,
                rounding,
            );
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn predict_affine(
        &self,
        src: &M4vPlane,
        dst: &mut M4vPlane,
        x: isize,
        y: isize,
        size: isize,
        origin: (isize, isize),
        steps: isize,
        shift: usize,
        width: isize,
        height: isize,
        rounding: i32,
    ) {
        let s = 1isize << self.precision;
        let mask = s - 1;
        let bias = (1isize << (2 * self.precision - 1)) - rounding as isize;
        let sxx = self.dxx * steps;
        let sxy = self.dxy * steps;
        let syx = self.dyx * steps;
        let syy = self.dyy * steps;
        let src_stride = src.stride as isize;
        for j in 0..size {
            let out = dst.ptr_mut(x, y + j);
            let mut vx = origin
                .0
                .wrapping_add(sxx.wrapping_mul(x))
                .wrapping_add(sxy.wrapping_mul(y + j));
            let mut vy = origin
                .1
                .wrapping_add(syx.wrapping_mul(x))
                .wrapping_add(syy.wrapping_mul(y + j));
            for i in 0..size {
                let px = vx >> shift;
                let py = vy >> shift;
                let fx = px & mask;
                let fy = py & mask;
                let ix = (px >> self.precision).clamp(-1, width - 1);
                let iy = (py >> self.precision).clamp(-1, height - 1);
                unsafe {
                    let p = src.ptr(ix, iy);
                    let top = (s - fx) * (*p as isize) + fx * (*p.offset(1) as isize);
                    let bottom = (s - fx) * (*p.offset(src_stride) as isize)
                        + fx * (*p.offset(src_stride + 1) as isize);
                    *out.offset(i) =
                        (((s - fy) * top + fy * bottom + bias) >> (2 * self.precision)) as u8;
                }
                vx = vx.wrapping_add(sxx);
                vy = vy.wrapping_add(syx);
            }
        }
    }
}

pub struct Mpeg4Core {
    pub syntax: Syntax,
    pub width: usize,
    pub height: usize,
    default_duration_ns: Option<i64>,
    buffer: M4vPacketBuffer,
    vol: Option<Vol>,
    visual_verid: i32,
    colour: VideoColour,

    mb_w: usize,
    mb_h: usize,
    mb_count: usize,
    store: Option<MbStore>,
    older: Option<M4vFrame>,
    previous: Option<M4vFrame>,
    work: Option<M4vFrame>,
    ref_count: usize,
    pending_ns: Option<i64>,
    output: Vec<VideoPicture>,

    // VOP clock.
    time_base: i64,
    last_time_base: i64,
    last_non_b_ticks: i64,
    pp_ticks: i64,
    pb_ticks: i64,
    pp_field_ticks: i32,
    pb_field_ticks: i32,
    frame_ticks: i64,
    max_ticks: i64,
    anchor: Option<(i64, i64)>,

    encoder: EncoderIdentity,
    four_cc: Option<String>,
    quirks: Quirks,

    vop: Vop,
    qpel: bool,
    interlaced: bool,
    packet_serial: i32,
    current_packet: i32,
    running: i32,
    gmc: M4vGmc,
    reversible_texture: bool,
    blocks: [[i16; 64]; 7],

    h263_state: H263State,
    first_slice_line: bool,
    resync_x: usize,
    resync_y: usize,
    intra_predictor: Option<H263IntraPredictor>,
    obmc_scratch: [[u8; 64]; 5],

    time_bits_candidates: Option<HashSet<usize>>,
    codes_scratch: Vec<usize>,
    header_codes_scratch: Vec<usize>,
    vops_scratch: Vec<(Vop, isize, usize, i64)>,
}

impl Mpeg4Core {
    pub fn new(
        syntax: Syntax,
        config: Option<&[u8]>,
        default_duration_ns: Option<i64>,
        four_cc: Option<&str>,
        size: Option<(usize, usize)>,
        track_colour: &Colour,
    ) -> Self {
        let mut h263_state = H263State::default();
        let (init_w, init_h) = if let Some((w, h)) = size {
            h263_state.width = w;
            h263_state.height = h;
            (w, h)
        } else {
            (0, 0)
        };
        let initial_colour = VideoColour {
            primaries: track_colour.primaries.map(|v| v as i32),
            transfer: track_colour.transfer.map(|v| v as i32),
            matrix: track_colour.matrix.map(|v| v as i32),
            full_range: track_colour.full_range,
        };
        let mut dec = Self {
            syntax,
            width: init_w,
            height: init_h,
            default_duration_ns,
            buffer: M4vPacketBuffer::new(),
            vol: None,
            visual_verid: 1,
            colour: initial_colour,
            mb_w: 0,
            mb_h: 0,
            mb_count: 0,
            store: None,
            older: None,
            previous: None,
            work: None,
            ref_count: 0,
            pending_ns: None,
            output: Vec::new(),
            time_base: 0,
            last_time_base: 0,
            last_non_b_ticks: 0,
            pp_ticks: 0,
            pb_ticks: 0,
            pp_field_ticks: 4,
            pb_field_ticks: 2,
            frame_ticks: 0,
            max_ticks: i64::MIN,
            anchor: None,
            encoder: EncoderIdentity::default(),
            four_cc: four_cc.map(|s| s.to_string()),
            quirks: Quirks::default(),
            vop: Vop::default(),
            qpel: false,
            interlaced: false,
            packet_serial: 0,
            current_packet: 0,
            running: 1,
            gmc: M4vGmc::default(),
            reversible_texture: false,
            blocks: [[0; 64]; 7],
            h263_state,
            first_slice_line: true,
            resync_x: 0,
            resync_y: 0,
            intra_predictor: None,
            obmc_scratch: [[0; 64]; 5],
            time_bits_candidates: None,
            codes_scratch: Vec::new(),
            header_codes_scratch: Vec::new(),
            vops_scratch: Vec::new(),
        };
        if syntax == Syntax::Mpeg4
            && let Some(cfg) = config
        {
            dec.buffer.load(cfg);
            let count = dec.buffer.count;
            dec.read_headers(0..count);
            if let Some(vol) = &dec.vol
                && vol.width > 0
                && vol.height > 0
            {
                dec.width = vol.width;
                dec.height = vol.height;
            }
        }
        dec
    }

    #[inline]
    fn edge_width(&self) -> usize {
        if self.quirks.display_edges {
            self.width
        } else {
            self.mb_w * 16
        }
    }

    #[inline]
    fn edge_height(&self) -> usize {
        if self.quirks.display_edges {
            self.height
        } else {
            self.mb_h * 16
        }
    }

    pub fn decode(&mut self, packet: &[u8], pts_ns: i64) -> Vec<VideoPicture> {
        if packet.is_empty() {
            return Vec::new();
        }
        self.buffer.load(packet);
        self.output.clear();
        match self.syntax {
            Syntax::Mpeg4 => self.decode_mpeg4_packet(pts_ns),
            Syntax::H263 | Syntax::I263 | Syntax::Flash => self.decode_h263_packet(pts_ns),
        }
        std::mem::take(&mut self.output)
    }

    pub fn flush(&mut self) -> Vec<VideoPicture> {
        self.output.clear();
        if let Some(ns) = self.pending_ns.take()
            && let Some(prev) = self.previous.take()
        {
            self.emit(&prev, ns);
            self.previous = Some(prev);
        }
        std::mem::take(&mut self.output)
    }

    pub fn reset(&mut self) {
        self.ref_count = 0;
        self.pending_ns = None;
        self.anchor = None;
        self.max_ticks = i64::MIN;
    }

    // MARK: Packets

    fn decode_mpeg4_packet(&mut self, pts_ns: i64) {
        let mut codes = std::mem::take(&mut self.codes_scratch);
        self.buffer.start_codes_into(0, None, &mut codes);
        let mut vops = std::mem::take(&mut self.vops_scratch);
        vops.clear();
        for n in 0..codes.len() {
            let at = codes[n];
            let end = if n + 1 < codes.len() {
                codes[n + 1] - 3
            } else {
                self.buffer.count
            };
            if at >= self.buffer.count {
                continue;
            }
            let code = self.buffer.bytes[at];
            if code == 0xB6 {
                let Some(mut vol) = self.vol.clone() else {
                    continue;
                };
                if !vol.is_supported() {
                    continue;
                }
                let probe = self.buffer.reader(at + 1, Some(end));
                let widths = Vop::plausible_time_bits(probe, &vol);
                if !widths.is_empty()
                    && (!widths.contains(&vol.time_increment_bits)
                        || self.time_bits_candidates.is_some())
                {
                    let narrowed: HashSet<usize> = match &self.time_bits_candidates {
                        Some(prev) => prev.intersection(&widths).copied().collect(),
                        None => widths.clone(),
                    };
                    let candidates = if narrowed.is_empty() {
                        widths.clone()
                    } else {
                        narrowed
                    };
                    if candidates.len() == 1 {
                        if let Some(&width) = candidates.iter().next() {
                            vol.time_increment_bits = width;
                            self.vol = Some(vol.clone());
                        }
                        self.time_bits_candidates = None;
                    } else {
                        if !widths.contains(&vol.time_increment_bits)
                            && let Some(&guess) = candidates.iter().max()
                        {
                            vol.time_increment_bits = guess;
                        }
                        self.time_bits_candidates = Some(candidates);
                    }
                }
                let mut r = self.buffer.reader(at + 1, Some(end));
                let Some(header) = Vop::parse(&mut r, &vol, self.encoder.is_legacy_gmc_build())
                else {
                    continue;
                };
                let pos = r.position;
                let ticks = self.clock_ticks(&header, &vol);
                vops.push((header, pos, end, ticks));
            } else {
                self.read_headers((at - 3)..end);
            }
        }
        self.codes_scratch = codes;
        let Some(vol) = self.vol.as_ref() else {
            self.vops_scratch = vops;
            return;
        };
        let Some(last) = vops.last() else {
            self.vops_scratch = vops;
            return;
        };
        let res = vol.time_resolution as i64;
        let compute_ns = |ticks: i64, anchor: Option<(i64, i64)>| -> i64 {
            if res > 0
                && let Some((a_ticks, a_ns)) = anchor
            {
                return a_ns
                    + ((ticks - a_ticks) as f64 * 1_000_000_000.0 / res as f64).round() as i64;
            }
            pts_ns
        };
        if res > 0 {
            let current = compute_ns(last.3, self.anchor);
            if self.anchor.is_none() || (current - pts_ns).abs() > 1_000_000_000 {
                self.anchor = Some((last.3, pts_ns));
            }
        }
        let anchor = self.anchor;
        for (header, start, end, ticks) in vops.drain(..) {
            let ns = compute_ns(ticks, anchor);
            self.decode_picture(header, start, end, ns, Some(ticks));
        }
        self.vops_scratch = vops;
    }

    fn decode_h263_packet(&mut self, pts_ns: i64) {
        let mut r = self.buffer.reader(0, None);
        if self.syntax != Syntax::Flash {
            let mut at = 0usize;
            while at + 3 <= self.buffer.count
                && !(self.buffer.bytes[at] == 0
                    && self.buffer.bytes[at + 1] == 0
                    && (self.buffer.bytes[at + 2] & 0xFC) == 0x80)
            {
                at += 1;
            }
            if at + 3 > self.buffer.count {
                return;
            }
            r.seek((at * 8) as isize);
        }
        let parsed = if self.syntax == Syntax::Flash {
            Vop::parse_flash(&mut r)
        } else {
            Vop::parse_h263(&mut r, &mut self.h263_state, self.syntax == Syntax::I263)
        };
        let Some((header, w, h)) = parsed else { return };
        if self
            .vol
            .as_ref()
            .is_none_or(|v| v.width != w || v.height != h)
        {
            self.vol = Some(Vol::short_header(w, h));
        }
        let start = r.position;
        let end = self.buffer.count;
        self.decode_picture(header, start, end, pts_ns, None);
    }

    fn read_headers(&mut self, range: std::ops::Range<usize>) {
        let mut codes = std::mem::take(&mut self.header_codes_scratch);
        self.buffer
            .start_codes_into(range.start, Some(range.end), &mut codes);
        for &at in &codes {
            if at >= range.end {
                continue;
            }
            let code = self.buffer.bytes[at];
            match code {
                0xB2 => {
                    let mut text = Vec::new();
                    let mut i = at + 1;
                    while i < range.end && text.len() < 255 && !self.buffer.start_code_at(i) {
                        text.push(self.buffer.bytes[i]);
                        i += 1;
                    }
                    self.encoder.read(&text);
                }
                0xB5 => {
                    let mut r = self.buffer.reader(at + 1, Some(range.end));
                    if r.flag() {
                        self.visual_verid = r.read(4);
                        r.skip(3);
                    }
                    if r.read(4) == 1 && r.flag() {
                        r.skip(3);
                        self.colour.full_range = r.flag();
                        if r.flag() {
                            self.colour.primaries = Some(r.read(8));
                            self.colour.transfer = Some(r.read(8));
                            self.colour.matrix = Some(r.read(8));
                        }
                    }
                }
                0x20..=0x2F => {
                    let mut r = self.buffer.reader(at + 1, Some(range.end));
                    if let Some(mut parsed) = Vol::parse(&mut r, self.visual_verid) {
                        parsed.colour = self.colour;
                        self.vol = Some(parsed);
                    }
                }
                _ => {}
            }
        }
        self.header_codes_scratch = codes;
    }

    fn clock_ticks(&mut self, v: &Vop, vol: &Vol) -> i64 {
        let res = (vol.time_resolution as i64).max(1);
        if v.vop_type != VopType::B {
            let mut base = self.time_base.saturating_add(v.modulo_time_base);
            let mut t = base.saturating_mul(res).saturating_add(v.time_increment);
            if self.four_cc.as_deref() == Some("UMP4") && t < self.last_non_b_ticks {
                base = base.saturating_add(1);
                t = t.saturating_add(res);
            }
            if !v.coded && t <= self.max_ticks {
                return t;
            }
            self.last_time_base = self.time_base;
            self.time_base = base;
            self.pp_ticks = t.saturating_sub(self.last_non_b_ticks);
            self.last_non_b_ticks = t;
            return t;
        }
        let t = self
            .last_time_base
            .saturating_add(v.modulo_time_base)
            .saturating_mul(res)
            .saturating_add(v.time_increment);
        self.pb_ticks = self
            .pp_ticks
            .saturating_sub(self.last_non_b_ticks.saturating_sub(t));
        if self.frame_ticks == 0 {
            self.frame_ticks = self.pb_ticks.max(1);
        }
        let fields = |ticks: i64| Self::rounded_div(ticks, self.frame_ticks) as i32;
        let origin = fields(self.last_non_b_ticks.saturating_sub(self.pp_ticks));
        self.pp_field_ticks = (fields(self.last_non_b_ticks) - origin) * 2;
        self.pb_field_ticks = (fields(t) - origin) * 2;
        if self.pp_field_ticks <= self.pb_field_ticks || self.pb_field_ticks <= 1 {
            self.pp_field_ticks = 4;
            self.pb_field_ticks = 2;
        }
        t
    }

    #[inline]
    fn rounded_div(a: i64, b: i64) -> i64 {
        if a >= 0 {
            (a + b / 2) / b
        } else {
            (a - b / 2) / b
        }
    }

    // MARK: Pictures

    fn configure(&mut self, w: usize, h: usize) -> bool {
        if w == self.width && h == self.height && self.store.is_some() {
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
        self.store = Some(MbStore::new(self.mb_w, self.mb_h));
        let coded_w = self.mb_w * 16;
        let coded_h = self.mb_h * 16;
        self.older = Some(M4vFrame::new(coded_w, coded_h));
        self.previous = Some(M4vFrame::new(coded_w, coded_h));
        self.work = Some(M4vFrame::new(coded_w, coded_h));
        self.intra_predictor = if self.syntax == Syntax::Mpeg4 {
            None
        } else {
            Some(H263IntraPredictor::new(self.mb_w, self.mb_h))
        };
        self.ref_count = 0;
        self.pending_ns = None;
        true
    }

    fn frame_ns(&self) -> Option<i64> {
        if let Some(vol) = &self.vol
            && vol.fixed_rate
            && vol.fixed_increment > 0
            && vol.time_resolution > 0
            && self.syntax == Syntax::Mpeg4
        {
            return Some(vol.fixed_increment as i64 * 1_000_000_000 / vol.time_resolution as i64);
        }
        self.default_duration_ns
    }

    fn emit(&mut self, frame: &M4vFrame, ns: i64) {
        let w = self.width.min(frame.width);
        let h = self.height.min(frame.height);
        if w == 0 || h == 0 {
            return;
        }
        let cw = w.div_ceil(2);
        let ch = h.div_ceil(2);
        let mut y_out = Vec::with_capacity(w * h);
        for row in 0..h {
            let off = frame.y.offset(0, row as isize);
            y_out.extend_from_slice(&frame.y.storage[off..off + w]);
        }
        let mut cb_out = Vec::with_capacity(cw * ch);
        let mut cr_out = Vec::with_capacity(cw * ch);
        for row in 0..ch {
            let cb_off = frame.cb.offset(0, row as isize);
            let cr_off = frame.cr.offset(0, row as isize);
            cb_out.extend_from_slice(&frame.cb.storage[cb_off..cb_off + cw]);
            cr_out.extend_from_slice(&frame.cr.storage[cr_off..cr_off + cw]);
        }
        let sar = self.vol.as_ref().and_then(|v| {
            if v.par_width > 0 && v.par_height > 0 && v.par_width != v.par_height {
                Some((v.par_width as u32, v.par_height as u32))
            } else {
                None
            }
        });
        self.output.push(VideoPicture {
            planes: PicturePlanes::U8 {
                y: y_out,
                cb: cb_out,
                cr: cr_out,
                y_stride: w,
                c_stride: cw,
            },
            width: w,
            height: h,
            bit_depth: 8,
            chroma_shift_x: 1,
            chroma_shift_y: 1,
            is_rgb: false,
            pts_ns: ns,
            duration_ns: self.frame_ns(),
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour: self.colour,
            chroma_siting: ChromaSiting::Left,
            sar,
        });
    }

    fn decode_picture(
        &mut self,
        header: Vop,
        start: isize,
        end: usize,
        ns: i64,
        ticks: Option<i64>,
    ) {
        let Some(vol) = self.vol.clone() else { return };
        if !self.configure(vol.width, vol.height) {
            return;
        }
        let low_delay = vol.low_delay || self.syntax != Syntax::Mpeg4;
        if let Some(t) = ticks {
            if !header.coded {
                if t <= self.max_ticks || self.ref_count == 0 {
                    return;
                }
                self.max_ticks = t;
                if let Some(pending) = self.pending_ns.take()
                    && let Some(prev) = self.previous.take()
                {
                    self.emit(&prev, pending);
                    self.previous = Some(prev);
                }
                if let Some(prev) = self.previous.take() {
                    self.emit(&prev, ns);
                    self.previous = Some(prev);
                }
                return;
            }
            if header.vop_type != VopType::B {
                self.max_ticks = self.max_ticks.max(t);
            }
        }
        if header.reduced_resolution {
            return;
        }
        if self.syntax == Syntax::Mpeg4 {
            let mut identity = self.encoder.clone();
            identity.apply(self.four_cc.as_deref(), &vol);
            self.quirks = Quirks::from_encoder(&identity);
        }
        match header.vop_type {
            VopType::I => {}
            VopType::P | VopType::S => {
                if self.ref_count < 1 {
                    return;
                }
            }
            VopType::B => {
                if self.ref_count < 2 || low_delay {
                    return;
                }
            }
        }
        if header.droppable && self.ref_count == 0 {
            return;
        }
        let Some(mut target) = self.work.take() else {
            return;
        };
        self.vop = header;
        self.qpel = vol.quarter_sample && self.syntax == Syntax::Mpeg4;
        self.interlaced = vol.interlaced && self.syntax == Syntax::Mpeg4;
        let edge_w = self.edge_width();
        let edge_h = self.edge_height();
        if self.vop.vop_type == VopType::S {
            self.gmc = M4vGmc::new(
                &self.vop,
                &vol,
                self.qpel,
                edge_w,
                edge_h,
                self.quirks.legacy_gmc,
            );
        }

        let buf_bytes = std::mem::take(&mut self.buffer.bytes);
        let buf_count = self.buffer.count;
        let pkt_buf = M4vPacketBuffer {
            bytes: buf_bytes,
            count: buf_count,
        };
        {
            let mut r = pkt_buf.reader((start.max(0) as usize) >> 3, Some(end));
            r.seek(start);
            if self.vop.vop_type == VopType::B {
                self.decode_b(&mut r, &mut target);
                target.extend_edges(edge_w, edge_h);
                self.emit(&target, ns);
                self.work = Some(target);
                self.buffer.bytes = pkt_buf.bytes;
                return;
            }
            self.decode_reference(&mut r, &mut target);
            target.extend_edges(edge_w, edge_h);
        }
        self.buffer.bytes = pkt_buf.bytes;

        if let Some(pending) = self.pending_ns.take()
            && let Some(prev) = self.previous.take()
        {
            self.emit(&prev, pending);
            self.previous = Some(prev);
        }
        let freed = self.older.take();
        self.older = self.previous.take();
        self.previous = Some(target);
        self.work = freed;
        self.ref_count = (self.ref_count + 1).min(2);
        if low_delay {
            if let Some(prev) = self.previous.take() {
                self.emit(&prev, ns);
                self.previous = Some(prev);
            }
        } else {
            self.pending_ns = Some(ns);
        }
    }

    // MARK: I, P and S pictures

    fn resync_length(&self) -> usize {
        match self.vop.vop_type {
            VopType::I => 17,
            VopType::B => 16 + self.vop.fcode_forward.max(self.vop.fcode_backward).max(2),
            _ => 16 + self.vop.fcode_forward,
        }
    }

    fn read_packet_header(&mut self, r: &mut M4vBitReader<'_>) -> Option<usize> {
        let vol = self.vol.as_ref()?.clone();
        r.skip_stuffing();
        r.skip(self.resync_length() as isize);
        self.read_packet_header_body(r, &vol, true)
    }

    fn read_packet_header_aligned(&mut self, r: &mut M4vBitReader<'_>) -> Option<usize> {
        let vol = self.vol.as_ref()?.clone();
        r.skip(self.resync_length() as isize);
        self.read_packet_header_body(r, &vol, false)
    }

    fn read_packet_header_body(
        &mut self,
        r: &mut M4vBitReader<'_>,
        vol: &Vol,
        full_ext: bool,
    ) -> Option<usize> {
        let mb = r.read(Vol::macroblock_number_bits(self.mb_count)) as usize;
        let qp = r.read(vol.quant_precision);
        if r.flag() {
            while r.flag() {
                if r.overrun() {
                    return None;
                }
            }
            r.marker();
            r.skip(vol.time_increment_bits as isize);
            r.marker();
            if full_ext {
                r.skip(2);
                r.skip(3);
            } else {
                r.skip(5);
            }
            if vol.sprite == SpriteMode::Gmc
                && self.vop.vop_type == VopType::S
                && vol.warping_points > 0
            {
                let _ = Vop::read_trajectory(r, vol.warping_points, self.quirks.legacy_gmc);
            }
            if self.vop.vop_type != VopType::I {
                r.skip(3);
            }
            if self.vop.vop_type == VopType::B {
                r.skip(3);
            }
        }
        if mb >= self.mb_count || qp <= 0 || r.overrun() {
            return None;
        }
        self.running = qp;
        self.packet_serial = self.packet_serial.wrapping_add(1);
        self.current_packet = self.packet_serial;
        Some(mb)
    }

    fn decode_reference(&mut self, r: &mut M4vBitReader<'_>, frame: &mut M4vFrame) {
        if self.syntax != Syntax::Mpeg4 {
            self.decode_h263_picture(r, frame);
            return;
        }
        let Some(vol) = self.vol.clone() else { return };
        self.running = self.vop.quant;
        self.packet_serial = self.packet_serial.wrapping_add(1);
        self.current_packet = self.packet_serial;
        let resync_len = self.resync_length();
        if vol.data_partitioned {
            self.decode_partitioned(r, frame, &vol, resync_len);
            return;
        }
        let mut mb = 0usize;
        while mb < self.mb_count {
            let mbx = mb % self.mb_w;
            let mby = mb / self.mb_w;
            if mb > 0 && vol.resync_markers && r.at_resync_marker(resync_len) {
                let Some(next) = self.read_packet_header(r) else {
                    break;
                };
                while mb < next.min(self.mb_count) {
                    self.conceal(mb, frame);
                    mb += 1;
                }
                mb = next;
                continue;
            }
            if !self.decode_macroblock(r, mbx, mby, frame, &vol) {
                if vol.resync_markers
                    && r.find_resync_marker(resync_len)
                    && let Some(next) = self.read_packet_header_aligned(r)
                    && next > mb
                {
                    while mb < next {
                        self.conceal(mb, frame);
                        mb += 1;
                    }
                    continue;
                }
                while mb < self.mb_count {
                    self.conceal(mb, frame);
                    mb += 1;
                }
                break;
            }
            mb += 1;
        }
    }

    fn decode_macroblock(
        &mut self,
        r: &mut M4vBitReader<'_>,
        mbx: usize,
        mby: usize,
        frame: &mut M4vFrame,
        vol: &Vol,
    ) -> bool {
        let tables = M4vTables::get();
        let mb = mby * self.mb_w + mbx;
        let mut h = MbHeader::default();
        if self.vop.vop_type == VopType::I {
            let mut code;
            loop {
                let Some(c) = r.vlc(&tables.mcbpc_intra) else {
                    return false;
                };
                code = c;
                if code != 8 {
                    break;
                }
            }
            h.mb_type = 3 + (code >> 2);
            h.cbp = code & 3;
        } else {
            let mut code = 20;
            while code == 20 {
                if r.flag() {
                    h.not_coded = true;
                    break;
                }
                let Some(c) = r.vlc(&tables.mcbpc_inter) else {
                    return false;
                };
                if c > 20 {
                    return false;
                }
                code = c;
            }
            if h.not_coded {
                if self.vop.vop_type == VopType::S {
                    self.predict_gmc(mbx, mby, frame);
                    let v = self.gmc.vector(mbx, mby);
                    let store = self.store.as_mut().unwrap();
                    store.packet[mb] = self.current_packet;
                    store.qp[mb] = self.running as u8;
                    store.kind[mb] = MbKind::GmcSkipped;
                    store.mvs[mb * 4..mb * 4 + 4].fill(v);
                } else {
                    self.copy_macroblock(mbx, mby, frame);
                    let store = self.store.as_mut().unwrap();
                    store.packet[mb] = self.current_packet;
                    store.qp[mb] = self.running as u8;
                    store.kind[mb] = MbKind::Skipped;
                    store.mvs[mb * 4..mb * 4 + 4].fill(Vec2::ZERO);
                }
                return !r.overrun();
            }
            h.mb_type = code >> 2;
            h.cbp = code & 3;
            if self.vop.vop_type == VopType::S && h.mb_type < 2 {
                h.mcsel = r.flag();
            }
        }
        if h.is_intra() {
            h.ac_pred = r.flag();
        }
        let Some(cbpy) = r.vlc(&tables.cbpy) else {
            return false;
        };
        h.cbp |= (if h.is_intra() { cbpy } else { 15 - cbpy }) << 2;
        h.use_dc_vlc = self.running < INTRA_DC_THRESHOLD[self.vop.intra_dc_threshold];
        if h.mb_type == 1 || h.mb_type == 4 {
            const DQUANT: [i32; 4] = [-1, -2, 1, 2];
            self.running = (self.running + DQUANT[r.read(2) as usize]).clamp(1, 31);
        }
        h.qp = self.running;
        if self.interlaced {
            if h.cbp != 0 || h.is_intra() {
                h.field_dct = r.flag();
            }
            if !h.is_intra() && !h.mcsel && h.mb_type < 2 {
                h.field_pred = r.flag();
                if h.field_pred {
                    h.field_refs = r.read(2);
                }
            }
        }
        {
            let store = self.store.as_mut().unwrap();
            store.packet[mb] = self.current_packet;
            store.qp[mb] = h.qp as u8;
            if h.is_intra() {
                store.kind[mb] = MbKind::Intra;
                store.mvs[mb * 4..mb * 4 + 4].fill(Vec2::ZERO);
            }
        }
        if h.is_intra() {
            return self.reconstruct_intra(r, &h, mbx, mby, frame, vol, false);
        }
        if !self.read_vectors(r, &mut h, mbx, mby) {
            return false;
        }
        self.predict_inter(&h, mbx, mby, frame);
        self.read_residual(r, &h, mbx, mby, frame, vol)
    }

    fn read_vectors(
        &mut self,
        r: &mut M4vBitReader<'_>,
        h: &mut MbHeader,
        mbx: usize,
        mby: usize,
    ) -> bool {
        let mb = mby * self.mb_w + mbx;
        if h.mcsel {
            let v = self.gmc.vector(mbx, mby);
            let store = self.store.as_mut().unwrap();
            store.kind[mb] = MbKind::Gmc;
            h.mv.fill(v);
            store.mvs[mb * 4..mb * 4 + 4].fill(v);
            return true;
        }
        let fcode = self.vop.fcode_forward;
        if h.mb_type == 2 {
            self.store.as_mut().unwrap().kind[mb] = MbKind::Inter4v;
            for k in 0..4 {
                let p = self.predictor(mbx, mby, k);
                let Some(v) = Self::read_vector(r, p, fcode) else {
                    return false;
                };
                h.mv[k] = v;
                self.store.as_mut().unwrap().mvs[mb * 4 + k] = v;
            }
            return true;
        }
        let p = self.predictor(mbx, mby, 0);
        if h.field_pred {
            let fp = Vec2::new(p.x, p.y / 2);
            let Some(top) = Self::read_vector(r, fp, fcode) else {
                return false;
            };
            let Some(bottom) = Self::read_vector(r, fp, fcode) else {
                return false;
            };
            h.mv[0] = top;
            h.mv[1] = bottom;
            let sx = top.x + bottom.x;
            let avg = Vec2::new((sx >> 1) | (sx & 1), top.y + bottom.y);
            let store = self.store.as_mut().unwrap();
            store.kind[mb] = MbKind::Field;
            store.mvs[mb * 4..mb * 4 + 4].fill(avg);
            store.field_mvs[mb * 2] = top;
            store.field_mvs[mb * 2 + 1] = bottom;
            store.field_refs[mb] = h.field_refs as u8;
            return true;
        }
        let Some(v) = Self::read_vector(r, p, fcode) else {
            return false;
        };
        let store = self.store.as_mut().unwrap();
        store.kind[mb] = MbKind::Inter;
        h.mv.fill(v);
        store.mvs[mb * 4..mb * 4 + 4].fill(v);
        true
    }

    #[inline]
    fn read_component(r: &mut M4vBitReader<'_>, fcode: usize) -> Option<i32> {
        let code = r.vlc(&M4vTables::get().motion_code)?;
        if fcode == 1 || code == 0 {
            return Some(code);
        }
        let size = fcode - 1;
        let residual = r.read(size);
        let magnitude = ((code.abs() - 1) << size) + residual + 1;
        Some(if code < 0 { -magnitude } else { magnitude })
    }

    #[inline]
    fn read_vector(r: &mut M4vBitReader<'_>, pred: Vec2, fcode: usize) -> Option<Vec2> {
        let dx = Self::read_component(r, fcode)?;
        let dy = Self::read_component(r, fcode)?;
        let range = 64i32 << (fcode - 1);
        let wrap = |mut v: i32| -> i32 {
            if v < -range / 2 {
                v += range;
            } else if v >= range / 2 {
                v -= range;
            }
            v
        };
        Some(Vec2::new(wrap(pred.x + dx), wrap(pred.y + dy)))
    }

    fn predictor(&self, mbx: usize, mby: usize, block: usize) -> Vec2 {
        let Some(store) = &self.store else {
            return Vec2::ZERO;
        };
        let mb = mby * self.mb_w + mbx;
        let table: [(isize, isize, usize); 3] = match block {
            0 => [(-1, 0, 1), (0, -1, 2), (1, -1, 2)],
            1 => [(0, 0, 0), (0, -1, 3), (1, -1, 2)],
            2 => [(-1, 0, 3), (0, 0, 0), (0, 0, 1)],
            _ => [(0, 0, 2), (0, 0, 0), (0, 0, 1)],
        };
        let mut candidates = [Vec2::ZERO; 3];
        let mut valid = [false; 3];
        for (i, &(dx, dy, b)) in table.iter().enumerate() {
            let x = mbx as isize + dx;
            let y = mby as isize + dy;
            if x < 0 || x >= self.mb_w as isize || y < 0 {
                continue;
            }
            let n = y as usize * self.mb_w + x as usize;
            if n != mb && store.packet[n] != self.current_packet {
                continue;
            }
            valid[i] = true;
            candidates[i] = store.mvs[n * 4 + b];
        }
        let count = valid.iter().filter(|&&v| v).count();
        if count == 0 {
            return Vec2::ZERO;
        }
        if count == 1 {
            let idx = valid.iter().position(|&v| v).unwrap();
            return candidates[idx];
        }
        let a = candidates[0];
        let b = candidates[1];
        let c = candidates[2];
        #[inline]
        fn median(x: i32, y: i32, z: i32) -> i32 {
            x.min(y).max(x.max(y).min(z))
        }
        Vec2::new(median(a.x, b.x, c.x), median(a.y, b.y, c.y))
    }

    // MARK: Prediction

    #[inline]
    fn chroma_vector(&self, v: i32) -> i32 {
        let half = if self.qpel {
            match self.quirks.qpel_chroma {
                1 => (v >> 1) | (v & 1),
                2 => {
                    const TABLE: [i32; 8] = [0, 0, 1, 1, 0, 0, 0, 1];
                    (v >> 1) + TABLE[(v & 7) as usize]
                }
                _ => v / 2,
            }
        } else {
            v
        };
        (half >> 1) | (half & 1)
    }

    #[inline]
    fn field_chroma_vector(&self, v: Vec2) -> Vec2 {
        if self.qpel {
            let hx = v.x / 2;
            let hy = v.y >> 1;
            Vec2::new((hx >> 1) | (hx & 1), (hy >> 1) | (hy & 1))
        } else {
            let cy = if self.quirks.field_chroma_floor {
                v.y >> 1
            } else {
                (v.y >> 1) | (v.y & 1)
            };
            Vec2::new((v.x >> 1) | (v.x & 1), cy)
        }
    }

    #[inline]
    fn chroma_vector4(s: i32) -> i32 {
        const TABLE: [i32; 16] = [0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2];
        let a = s.abs();
        let v = (a >> 4) * 2 + TABLE[(a & 15) as usize];
        if s < 0 { -v } else { v }
    }

    #[inline]
    fn source_ptr(plane: &M4vPlane, x: isize, y: isize, w: isize, h: isize) -> *const u8 {
        let margin = plane.border as isize - 6;
        let cx = x.clamp(-margin, plane.width as isize + margin - w - 2);
        let cy = y.clamp(-margin, plane.height as isize + margin - h - 2);
        plane.ptr(cx, cy)
    }

    #[allow(clippy::too_many_arguments)]
    fn predict_luma(
        &self,
        ref_frame: &M4vFrame,
        dst: &mut M4vFrame,
        x: isize,
        y: isize,
        w: isize,
        h: isize,
        v: Vec2,
        rounding: i32,
        average: bool,
        field: isize,
        ref_field: isize,
        clamp: bool,
    ) {
        let plane = &ref_frame.y;
        let shift = if self.qpel { 2 } else { 1 };
        let mask = (1 << shift) - 1;
        let mut ix = x + (v.x >> shift) as isize;
        let mut fx = v.x & mask;
        let mut fy = v.y & mask;
        let mut iy = y + (v.y >> shift) as isize;
        if clamp {
            let dw = self.width as isize;
            let dh = self.height as isize;
            ix = ix.clamp(-16, dw);
            if ix == dw {
                fx = 0;
            }
            iy = iy.clamp(-16, dh);
            if iy == dh {
                fy = 0;
            }
        }
        let src_stride = if field >= 0 {
            plane.stride * 2
        } else {
            plane.stride
        } as isize;
        let dst_ptr = if field >= 0 {
            dst.y.ptr_mut(x, y + field)
        } else {
            dst.y.ptr_mut(x, y)
        };
        let dst_stride = if field >= 0 {
            dst.y.stride * 2
        } else {
            dst.y.stride
        } as isize;
        let src = if field >= 0 {
            let fy_int = y / 2 + (v.y >> shift) as isize;
            let border_half = (plane.border / 2) as isize;
            let h_half = (plane.height / 2) as isize;
            let clamped = fy_int.clamp(-(border_half - 6), h_half + border_half - h - 6);
            let cx = ix.clamp(
                -(plane.border as isize - 6),
                plane.width as isize + plane.border as isize - 6 - w - 2,
            );
            plane.ptr(cx, clamped * 2 + ref_field)
        } else {
            Self::source_ptr(plane, ix, iy, w, h)
        };
        unsafe {
            if self.qpel {
                quarter_pel(
                    src, src_stride, dst_ptr, dst_stride, w as i32, h as i32, fx, fy, rounding,
                    average,
                );
            } else {
                half_pel(
                    src, src_stride, dst_ptr, dst_stride, w as i32, h as i32, fx, fy, rounding,
                    average,
                );
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn predict_chroma(
        &self,
        ref_frame: &M4vFrame,
        dst: &mut M4vFrame,
        x: isize,
        y: isize,
        w: isize,
        h: isize,
        v: Vec2,
        rounding: i32,
        average: bool,
        field: isize,
        ref_field: isize,
        clamp: bool,
    ) {
        let half_w = (self.width >> 1) as isize;
        let half_h = (self.height >> 1) as isize;
        for (src_plane, dst_plane) in [(&ref_frame.cb, &mut dst.cb), (&ref_frame.cr, &mut dst.cr)] {
            let mut ix = x + (v.x >> 1) as isize;
            let mut fx = v.x & 1;
            let fy = v.y & 1;
            let mut iy = y + (v.y >> 1) as isize;
            if clamp {
                ix = ix.clamp(-8, half_w);
                if ix == half_w {
                    fx = 0;
                }
                iy = iy.clamp(-8, half_h);
                if iy == half_h {
                    // fy stays as computed? Look at Swift line 910:
                    // `if iy == height >> 1 { fy = 0 }`
                }
            }
            let fy_actual = if clamp && iy == half_h { 0 } else { fy };
            let (src, src_stride, dst_ptr, dst_stride) = if field >= 0 {
                let fy_int = y / 2 + (v.y >> 1) as isize;
                let border_half = (src_plane.border / 2) as isize;
                let h_half = (src_plane.height / 2) as isize;
                let clamped = fy_int.clamp(-(border_half - 4), h_half + border_half - h - 4);
                let cx = ix.clamp(
                    -(src_plane.border as isize - 4),
                    src_plane.width as isize + src_plane.border as isize - 4 - w - 2,
                );
                (
                    src_plane.ptr(cx, clamped * 2 + ref_field),
                    (src_plane.stride * 2) as isize,
                    dst_plane.ptr_mut(x, y + field),
                    (dst_plane.stride * 2) as isize,
                )
            } else {
                (
                    Self::source_ptr(src_plane, ix, iy, w, h),
                    src_plane.stride as isize,
                    dst_plane.ptr_mut(x, y),
                    dst_plane.stride as isize,
                )
            };
            unsafe {
                half_pel(
                    src, src_stride, dst_ptr, dst_stride, w as i32, h as i32, fx, fy_actual,
                    rounding, average,
                );
            }
        }
    }

    fn predict_inter(&self, h: &MbHeader, mbx: usize, mby: usize, frame: &mut M4vFrame) {
        if h.mcsel {
            self.predict_gmc(mbx, mby, frame);
            return;
        }
        let Some(ref_frame) = &self.previous else {
            return;
        };
        self.predict_macroblock(
            ref_frame,
            frame,
            mbx,
            mby,
            h.mb_type,
            h.field_pred,
            h.field_refs,
            &h.mv,
            self.vop.rounding,
            false,
        );
    }

    #[allow(clippy::too_many_arguments)]
    fn predict_macroblock(
        &self,
        ref_frame: &M4vFrame,
        frame: &mut M4vFrame,
        mbx: usize,
        mby: usize,
        mb_type: i32,
        field_pred: bool,
        field_refs: i32,
        mv: &[Vec2; 4],
        rounding: i32,
        average: bool,
    ) {
        let x = (mbx * 16) as isize;
        let y = (mby * 16) as isize;
        if field_pred {
            for field in 0..2isize {
                let ref_field = ((field_refs >> (1 - field)) & 1) as isize;
                let v = mv[field as usize];
                self.predict_luma(
                    ref_frame, frame, x, y, 16, 8, v, rounding, average, field, ref_field, false,
                );
                let cv = self.field_chroma_vector(v);
                self.predict_chroma(
                    ref_frame,
                    frame,
                    x / 2,
                    y / 2,
                    8,
                    4,
                    cv,
                    rounding,
                    average,
                    field,
                    ref_field,
                    false,
                );
            }
        } else if mb_type == 2 {
            let mut sx = 0i32;
            let mut sy = 0i32;
            for (k, &v) in mv.iter().enumerate() {
                self.predict_luma(
                    ref_frame,
                    frame,
                    x + ((k & 1) * 8) as isize,
                    y + ((k >> 1) * 8) as isize,
                    8,
                    8,
                    v,
                    rounding,
                    average,
                    -1,
                    0,
                    true,
                );
                if self.qpel {
                    sx = sx.wrapping_add(v.x / 2);
                    sy = sy.wrapping_add(v.y / 2);
                } else {
                    sx = sx.wrapping_add(v.x);
                    sy = sy.wrapping_add(v.y);
                }
            }
            let cv = Vec2::new(Self::chroma_vector4(sx), Self::chroma_vector4(sy));
            self.predict_chroma(
                ref_frame,
                frame,
                x / 2,
                y / 2,
                8,
                8,
                cv,
                rounding,
                average,
                -1,
                0,
                true,
            );
        } else {
            self.predict_luma(
                ref_frame, frame, x, y, 16, 16, mv[0], rounding, average, -1, 0, false,
            );
            let cv = Vec2::new(self.chroma_vector(mv[0].x), self.chroma_vector(mv[0].y));
            self.predict_chroma(
                ref_frame,
                frame,
                x / 2,
                y / 2,
                8,
                8,
                cv,
                rounding,
                average,
                -1,
                0,
                false,
            );
        }
    }

    fn copy_macroblock(&self, mbx: usize, mby: usize, frame: &mut M4vFrame) {
        let Some(ref_frame) = &self.previous else {
            return;
        };
        self.predict_macroblock(
            ref_frame,
            frame,
            mbx,
            mby,
            0,
            false,
            0,
            &[Vec2::ZERO; 4],
            0,
            false,
        );
    }

    fn predict_gmc(&self, mbx: usize, mby: usize, frame: &mut M4vFrame) {
        let Some(ref_frame) = &self.previous else {
            return;
        };
        self.gmc
            .predict(ref_frame, frame, mbx, mby, self.vop.rounding);
    }

    fn conceal(&mut self, mb: usize, frame: &mut M4vFrame) {
        let mbx = mb % self.mb_w;
        let mby = mb / self.mb_w;
        if let Some(store) = &mut self.store {
            store.kind[mb] = MbKind::Skipped;
            store.packet[mb] = -1;
            store.mvs[mb * 4..mb * 4 + 4].fill(Vec2::ZERO);
        }
        if self.ref_count > 0 {
            self.copy_macroblock(mbx, mby, frame);
        } else {
            for row in 0..16isize {
                let off = frame
                    .y
                    .offset((mbx * 16) as isize, (mby * 16) as isize + row);
                frame.y.storage[off..off + 16].fill(128);
            }
            for row in 0..8isize {
                let cb_off = frame
                    .cb
                    .offset((mbx * 8) as isize, (mby * 8) as isize + row);
                frame.cb.storage[cb_off..cb_off + 8].fill(128);
                let cr_off = frame
                    .cr
                    .offset((mbx * 8) as isize, (mby * 8) as isize + row);
                frame.cr.storage[cr_off..cr_off + 8].fill(128);
            }
        }
    }

    // MARK: Texture

    #[inline]
    fn block_target(
        frame: &mut M4vFrame,
        mbx: usize,
        mby: usize,
        k: usize,
        field_dct: bool,
    ) -> (*mut u8, isize) {
        match k {
            4 => (
                frame.cb.ptr_mut((mbx * 8) as isize, (mby * 8) as isize),
                frame.cb.stride as isize,
            ),
            5 => (
                frame.cr.ptr_mut((mbx * 8) as isize, (mby * 8) as isize),
                frame.cr.stride as isize,
            ),
            _ => {
                let x = (mbx * 16 + (k & 1) * 8) as isize;
                if field_dct {
                    (
                        frame.y.ptr_mut(x, (mby * 16 + (k >> 1)) as isize),
                        (frame.y.stride * 2) as isize,
                    )
                } else {
                    (
                        frame.y.ptr_mut(x, (mby * 16 + (k >> 1) * 8) as isize),
                        frame.y.stride as isize,
                    )
                }
            }
        }
    }

    fn read_residual(
        &mut self,
        r: &mut M4vBitReader<'_>,
        h: &MbHeader,
        mbx: usize,
        mby: usize,
        frame: &mut M4vFrame,
        vol: &Vol,
    ) -> bool {
        let inter_scan = if self.vop.alternate_vertical_scan {
            &ALTERNATE_VERTICAL
        } else {
            &ZIGZAG
        };
        for k in 0..6 {
            if h.cbp & (32 >> k) == 0 {
                continue;
            }
            self.blocks[k].fill(0);
            if !vol.mpeg_quant && !self.reversible_texture {
                if !self.read_coefficients(r, k, 0, false, inter_scan, h.qp) {
                    return false;
                }
            } else {
                if !self.read_coefficients(r, k, 0, false, inter_scan, 0) {
                    return false;
                }
                Self::dequant_inter(&mut self.blocks[k], h.qp, vol);
            }
            let (dst, stride) = Self::block_target(frame, mbx, mby, k, h.field_dct);
            unsafe {
                inverse_transform_store(
                    &mut self.blocks[k],
                    dst,
                    stride,
                    true,
                    self.quirks.encoder_idct,
                );
            }
        }
        !r.overrun()
    }

    fn read_coefficients(
        &mut self,
        r: &mut M4vBitReader<'_>,
        blk_idx: usize,
        start: usize,
        intra_table: bool,
        scan: &[u8; 64],
        h263_quant: i32,
    ) -> bool {
        if self.reversible_texture {
            return self.read_reversible_coefficients(r, blk_idx, start, intra_table, scan);
        }
        let tables = M4vTables::get();
        let table = if intra_table {
            &tables.intra_coefficients
        } else {
            &tables.inter_coefficients
        };
        let intra_idx = if intra_table { 1 } else { 0 };
        let blk = &mut self.blocks[blk_idx];
        let mut i = start;
        loop {
            let Some(symbol) = r.vlc(table) else {
                return false;
            };
            let (last, run, mut level);
            if symbol != COEFFICIENT_ESCAPE {
                last = symbol >> 16;
                run = ((symbol >> 8) & 0xFF) as usize;
                level = symbol & 0xFF;
                if r.flag() {
                    level = -level;
                }
            } else if !r.flag() {
                let Some(s) = r.vlc(table) else { return false };
                if s == COEFFICIENT_ESCAPE {
                    return false;
                }
                last = s >> 16;
                run = ((s >> 8) & 0xFF) as usize;
                let last_idx = (last as usize).min(1);
                level = (s & 0xFF) + tables.max_level[intra_idx][last_idx][run.min(63)];
                if r.flag() {
                    level = -level;
                }
            } else if !r.flag() {
                let Some(s) = r.vlc(table) else { return false };
                if s == COEFFICIENT_ESCAPE {
                    return false;
                }
                last = s >> 16;
                level = s & 0xFF;
                let last_idx = (last as usize).min(1);
                run = (((s >> 8) & 0xFF)
                    + tables.max_run[intra_idx][last_idx][(level as usize).min(63)]
                    + 1) as usize;
                if r.flag() {
                    level = -level;
                }
            } else {
                last = r.read(1);
                run = r.read(6) as usize;
                r.marker();
                level = r.read(12);
                if level >= 2048 {
                    level -= 4096;
                }
                r.marker();
                if h263_quant > 0 {
                    let mul = 2 * h263_quant;
                    let add = (h263_quant - 1) | 1;
                    level = (if level > 0 {
                        level * mul + add
                    } else {
                        level * mul - add
                    })
                    .clamp(-2048, 2047);
                    i += run;
                    if i >= 64 {
                        return false;
                    }
                    blk[scan[i] as usize] = level as i16;
                    i += 1;
                    if last == 1 {
                        return true;
                    }
                    continue;
                }
            }
            if h263_quant > 0 {
                let mul = 2 * h263_quant;
                let add = (h263_quant - 1) | 1;
                level = if level > 0 {
                    level * mul + add
                } else {
                    level * mul - add
                };
            }
            i += run;
            if i >= 64 {
                return false;
            }
            blk[scan[i] as usize] = if h263_quant > 0 {
                level as i16
            } else {
                level.clamp(i16::MIN as i32, i16::MAX as i32) as i16
            };
            i += 1;
            if last == 1 {
                return true;
            }
            if r.overrun() {
                return false;
            }
        }
    }

    fn read_reversible_coefficients(
        &mut self,
        r: &mut M4vBitReader<'_>,
        blk_idx: usize,
        start: usize,
        intra_table: bool,
        scan: &[u8; 64],
    ) -> bool {
        let tables = M4vTables::get();
        let table = if intra_table {
            &tables.reversible_intra_coefficients
        } else {
            &tables.reversible_inter_coefficients
        };
        let blk = &mut self.blocks[blk_idx];
        let mut i = start;
        loop {
            let Some(symbol) = r.vlc(table) else {
                return false;
            };
            let (last, run, mut level);
            if symbol != COEFFICIENT_ESCAPE {
                last = symbol >> 16;
                run = ((symbol >> 8) & 0xFF) as usize;
                level = symbol & 0xFF;
            } else {
                if !r.flag() {
                    return false;
                }
                last = r.read(1);
                run = r.read(6) as usize;
                if !r.flag() {
                    return false;
                }
                level = r.read(11);
                if !r.flag() || r.read(4) != 0 || level <= 0 {
                    return false;
                }
            }
            if r.flag() {
                level = -level;
            }
            i += run;
            if i >= 64 {
                return false;
            }
            blk[scan[i] as usize] = level.clamp(i16::MIN as i32, i16::MAX as i32) as i16;
            i += 1;
            if last == 1 {
                return true;
            }
            if r.overrun() {
                return false;
            }
        }
    }

    #[inline]
    fn dequant_inter(blk: &mut [i16; 64], qp: i32, vol: &Vol) {
        if vol.mpeg_quant {
            let mut sum = 0i32;
            for (slot, &q) in blk.iter_mut().zip(vol.inter_matrix.iter()) {
                if *slot != 0 {
                    let l = *slot as i32;
                    let v = ((2 * l + if l > 0 { 1 } else { -1 }) * q as i32 * qp) / 16;
                    *slot = v as i16;
                    sum += v;
                }
            }
            if (sum & 1) == 0 {
                blk[63] ^= 1;
            }
            return;
        }
        let odd = qp & 1;
        for slot in blk.iter_mut() {
            if *slot != 0 {
                let l = *slot as i32;
                let m = qp * (2 * l.abs() + 1) - (1 - odd);
                *slot = (if l < 0 { -m } else { m }) as i16;
            }
        }
    }

    // MARK: Intra

    #[allow(clippy::too_many_arguments)]
    fn reconstruct_intra(
        &mut self,
        r: &mut M4vBitReader<'_>,
        h: &MbHeader,
        mbx: usize,
        mby: usize,
        frame: &mut M4vFrame,
        vol: &Vol,
        preread: bool,
    ) -> bool {
        for k in 0..6 {
            self.blocks[k].fill(0);
            let coded = (h.cbp & (32 >> k)) != 0;
            let dc_diff = if preread { Some(h.dc[k]) } else { None };
            if !self.intra_block(r, k, mbx, mby, h, coded, dc_diff, vol) {
                return false;
            }
            let (dst, stride) = Self::block_target(frame, mbx, mby, k, h.field_dct);
            unsafe {
                inverse_transform_store(
                    &mut self.blocks[k],
                    dst,
                    stride,
                    false,
                    self.quirks.encoder_idct,
                );
            }
        }
        !r.overrun()
    }

    #[inline]
    fn read_dc_diff(r: &mut M4vBitReader<'_>, chroma: bool) -> Option<i32> {
        let tables = M4vTables::get();
        let size = r.vlc(if chroma {
            &tables.dc_size_chroma
        } else {
            &tables.dc_size_luma
        })? as usize;
        if size == 0 {
            return Some(0);
        }
        let code = r.read(size);
        if size > 8 {
            r.marker();
        }
        Some(if (code >> (size - 1)) == 0 {
            code - (1 << size) + 1
        } else {
            code
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn intra_block(
        &mut self,
        r: &mut M4vBitReader<'_>,
        k: usize,
        mbx: usize,
        mby: usize,
        h: &MbHeader,
        coded: bool,
        dc_diff: Option<i32>,
        vol: &Vol,
    ) -> bool {
        let chroma = k >= 4;
        let qp = h.qp;
        let (bx, by, grid_w, base): (usize, usize, usize, usize) = if chroma {
            (
                mbx,
                mby,
                self.mb_w,
                4 * self.mb_count + (k - 4) * self.mb_count,
            )
        } else {
            (mbx * 2 + (k & 1), mby * 2 + (k >> 1), self.mb_w * 2, 0)
        };
        let own_mb = mby * self.mb_w + mbx;
        let (a, b, c) = {
            let store = self.store.as_ref().unwrap();
            let index = |x: isize, y: isize| -> Option<usize> {
                if x < 0 || y < 0 {
                    return None;
                }
                let ux = x as usize;
                let uy = y as usize;
                let mb = if chroma {
                    uy * self.mb_w + ux
                } else {
                    (uy / 2) * self.mb_w + ux / 2
                };
                if mb == own_mb
                    || (store.kind[mb] == MbKind::Intra && store.packet[mb] == self.current_packet)
                {
                    Some(base + uy * grid_w + ux)
                } else {
                    None
                }
            };
            (
                index(bx as isize - 1, by as isize),
                index(bx as isize - 1, by as isize - 1),
                index(bx as isize, by as isize - 1),
            )
        };
        let dc_of = |idx: Option<usize>| -> i32 {
            match idx {
                Some(i) => self.store.as_ref().unwrap().pred[i * 16] as i32,
                None => 1024,
            }
        };
        let fa = dc_of(a);
        let fb = dc_of(b);
        let fc = dc_of(c);
        let vertical = (fa - fb).abs() < (fb - fc).abs();
        let scan_table = if self.vop.alternate_vertical_scan {
            &ALTERNATE_VERTICAL
        } else if h.ac_pred {
            if vertical {
                &ALTERNATE_HORIZONTAL
            } else {
                &ALTERNATE_VERTICAL
            }
        } else {
            &ZIGZAG
        };
        let mut diff = 0i32;
        if h.use_dc_vlc {
            diff = match dc_diff {
                Some(d) => d,
                None => {
                    let Some(d) = Self::read_dc_diff(r, chroma) else {
                        return false;
                    };
                    d
                }
            };
        }
        if coded {
            let start = if h.use_dc_vlc { 1 } else { 0 };
            if !self.read_coefficients(r, k, start, true, scan_table, 0) {
                return false;
            }
        }
        if h.use_dc_vlc {
            self.blocks[k][0] = diff.clamp(i16::MIN as i32, i16::MAX as i32) as i16;
        }
        let scaler = dc_scaler(qp, chroma);
        let fp = if vertical { fc } else { fa };
        let qf_dc = self.blocks[k][0] as i32 + (fp + scaler / 2) / scaler;
        let dc = qf_dc * scaler;
        let predicted = if dc < 0 {
            0
        } else if dc > 2047 && !self.quirks.dc_no_clip {
            2047
        } else {
            dc
        };
        let source = if vertical { c } else { a };
        let blk = &mut self.blocks[k];
        if h.ac_pred
            && let Some(src_idx) = source
        {
            let store = self.store.as_ref().unwrap();
            let p = &store.pred[src_idx * 16..src_idx * 16 + 16];
            let pq = p[15] as i32;
            for i in 1..8 {
                let v = p[if vertical { i } else { 7 + i }] as i32;
                if v == 0 {
                    continue;
                }
                let scaled = if pq == qp {
                    v
                } else {
                    Self::round_div(v * pq, qp)
                };
                let at = if vertical { i } else { i * 8 };
                blk[at] = (blk[at] as i32 + scaled).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
            }
        }
        {
            let store = self.store.as_mut().unwrap();
            let own = &mut store.pred
                [(base + by * grid_w + bx) * 16..(base + by * grid_w + bx) * 16 + 16];
            own[0] = predicted as i16;
            for i in 1..8 {
                own[i] = blk[i];
                own[7 + i] = blk[i * 8];
            }
            own[15] = qp as i16;
        }
        Self::dequant_intra(blk, qp, dc, vol);
        true
    }

    #[inline]
    fn round_div(a: i32, b: i32) -> i32 {
        if a >= 0 {
            (a + b / 2) / b
        } else {
            -((-a + b / 2) / b)
        }
    }

    #[inline]
    fn dequant_intra(blk: &mut [i16; 64], qp: i32, dc: i32, vol: &Vol) {
        if vol.mpeg_quant {
            for (slot, &q) in blk[1..].iter_mut().zip(vol.intra_matrix[1..].iter()) {
                if *slot != 0 {
                    *slot = ((2 * *slot as i32 * q as i32 * qp) / 16) as i16;
                }
            }
        } else {
            let odd = qp & 1;
            for slot in &mut blk[1..] {
                if *slot != 0 {
                    let l = *slot as i32;
                    let m = qp * (2 * l.abs() + 1) - (1 - odd);
                    *slot = (if l < 0 { -m } else { m }) as i16;
                }
            }
        }
        blk[0] = dc as i16;
    }

    // MARK: Data partitioning

    fn decode_partitioned(
        &mut self,
        r: &mut M4vBitReader<'_>,
        frame: &mut M4vFrame,
        vol: &Vol,
        resync_len: usize,
    ) {
        let mut mb = 0usize;
        let mut need_header = false;
        while mb < self.mb_count {
            if need_header {
                let next = if r.at_resync_marker(resync_len) {
                    self.read_packet_header(r)
                } else if r.find_resync_marker(resync_len) {
                    self.read_packet_header_aligned(r)
                } else {
                    None
                };
                let Some(next) = next else { break };
                if next < mb {
                    break;
                }
                while mb < next {
                    self.conceal(mb, frame);
                    mb += 1;
                }
            }
            need_header = true;
            let start = mb;
            if let Some(end) = self.decode_partitioned_packet(r, start, frame, vol)
                && end > start
            {
                mb = end;
                continue;
            }
            self.conceal(start, frame);
            mb = start + 1;
        }
        while mb < self.mb_count {
            self.conceal(mb, frame);
            mb += 1;
        }
    }

    fn decode_partitioned_packet(
        &mut self,
        r: &mut M4vBitReader<'_>,
        from: usize,
        frame: &mut M4vFrame,
        vol: &Vol,
    ) -> Option<usize> {
        let tables = M4vTables::get();
        let mut headers: Vec<MbHeader> = Vec::new();
        let is_i = self.vop.vop_type == VopType::I;
        let marker_len = if is_i { 19 } else { 17 };
        let marker: u32 = if is_i { 0x6B001 } else { 0x1F001 };
        let mut mb = from;

        // Partition 1: types (and DC for I), motion for P/S.
        while r.peek(marker_len) != marker {
            if mb >= self.mb_count || r.bits_left() <= 0 {
                return None;
            }
            let mbx = mb % self.mb_w;
            let mby = mb / self.mb_w;
            let mut h = MbHeader::default();
            self.store.as_mut().unwrap().packet[mb] = self.current_packet;
            if is_i {
                let mut code;
                loop {
                    code = r.vlc(&tables.mcbpc_intra)?;
                    if code != 8 {
                        break;
                    }
                }
                h.mb_type = 3 + (code >> 2);
                h.cbp = code & 3;
                h.use_dc_vlc = self.running < INTRA_DC_THRESHOLD[self.vop.intra_dc_threshold];
                if h.mb_type == 4 {
                    const DQUANT: [i32; 4] = [-1, -2, 1, 2];
                    self.running = (self.running + DQUANT[r.read(2) as usize]).clamp(1, 31);
                }
                h.qp = self.running;
                {
                    let store = self.store.as_mut().unwrap();
                    store.qp[mb] = h.qp as u8;
                    store.kind[mb] = MbKind::Intra;
                }
                if h.use_dc_vlc {
                    for k in 0..6 {
                        h.dc[k] = Self::read_dc_diff(r, k >= 4)?;
                    }
                }
            } else {
                let mut code = 20;
                while code == 20 {
                    if r.flag() {
                        h.not_coded = true;
                        break;
                    }
                    code = r.vlc(&tables.mcbpc_inter)?;
                    if code > 20 {
                        return None;
                    }
                }
                if h.not_coded {
                    let kind = if self.vop.vop_type == VopType::S {
                        MbKind::GmcSkipped
                    } else {
                        MbKind::Skipped
                    };
                    let v = if self.vop.vop_type == VopType::S {
                        self.gmc.vector(mbx, mby)
                    } else {
                        Vec2::ZERO
                    };
                    let store = self.store.as_mut().unwrap();
                    store.kind[mb] = kind;
                    store.mvs[mb * 4..mb * 4 + 4].fill(v);
                } else {
                    h.mb_type = code >> 2;
                    h.cbp = code & 3;
                    if self.vop.vop_type == VopType::S && h.mb_type < 2 {
                        h.mcsel = r.flag();
                    }
                    if h.is_intra() {
                        let store = self.store.as_mut().unwrap();
                        store.kind[mb] = MbKind::Intra;
                        store.mvs[mb * 4..mb * 4 + 4].fill(Vec2::ZERO);
                    } else if !self.read_vectors(r, &mut h, mbx, mby) {
                        return None;
                    }
                }
            }
            headers.push(h);
            mb += 1;
        }
        r.skip(marker_len as isize);

        // Partition 2.
        for (n, h) in headers.iter_mut().enumerate() {
            if is_i {
                h.ac_pred = r.flag();
                let cbpy = r.vlc(&tables.cbpy)?;
                h.cbp |= cbpy << 2;
                continue;
            }
            if h.not_coded {
                continue;
            }
            if h.is_intra() {
                h.ac_pred = r.flag();
            }
            let cbpy = r.vlc(&tables.cbpy)?;
            h.cbp |= (if h.is_intra() { cbpy } else { 15 - cbpy }) << 2;
            h.use_dc_vlc = self.running < INTRA_DC_THRESHOLD[self.vop.intra_dc_threshold];
            if h.mb_type == 1 || h.mb_type == 4 {
                const DQUANT: [i32; 4] = [-1, -2, 1, 2];
                self.running = (self.running + DQUANT[r.read(2) as usize]).clamp(1, 31);
            }
            h.qp = self.running;
            self.store.as_mut().unwrap().qp[from + n] = self.running as u8;
            if h.is_intra() && h.use_dc_vlc {
                for k in 0..6 {
                    h.dc[k] = Self::read_dc_diff(r, k >= 4)?;
                }
            }
        }

        // Partition 3: texture and reconstruction.
        self.reversible_texture = vol.reversible_vlc;
        let mut ok = true;
        for (n, h) in headers.iter().enumerate() {
            let m = from + n;
            let mbx = m % self.mb_w;
            let mby = m / self.mb_w;
            if h.not_coded {
                if self.vop.vop_type == VopType::S {
                    self.predict_gmc(mbx, mby, frame);
                } else {
                    self.copy_macroblock(mbx, mby, frame);
                }
                continue;
            }
            if h.is_intra() {
                if !self.reconstruct_intra(r, h, mbx, mby, frame, vol, true) {
                    ok = false;
                    break;
                }
            } else {
                self.predict_inter(h, mbx, mby, frame);
                if !self.read_residual(r, h, mbx, mby, frame, vol) {
                    ok = false;
                    break;
                }
            }
        }
        self.reversible_texture = false;
        if ok { Some(mb) } else { None }
    }

    // MARK: - H.263

    fn decode_h263_picture(&mut self, r: &mut M4vBitReader<'_>, frame: &mut M4vFrame) {
        let o = self.vop.h263;
        self.running = self.vop.quant;
        if let Some(ip) = &mut self.intra_predictor {
            ip.reset();
        }
        self.store.as_mut().unwrap().mvs.fill(Vec2::ZERO);
        let mut mbx = 0usize;
        let mut mby = 0usize;
        let mut slice_start = *r;
        self.start_h263_slice(mbx, mby);
        let mut done = 0usize;

        while mby < self.mb_h {
            if mbx == self.resync_x && mby == self.resync_y + 1 {
                self.first_slice_line = false;
            }
            let mb = mby * self.mb_w + mbx;
            if self.decode_h263_macroblock(r, mbx, mby, frame) {
                if o.deblocking {
                    let (current_qc, store_kind, store_qp) = {
                        let store = self.store.as_ref().unwrap();
                        let qc = if store.kind[mb] == MbKind::Skipped {
                            0
                        } else {
                            self.running
                        };
                        (qc, &store.kind, &store.qp)
                    };
                    let mod_quant = o.modified_quant;
                    deblock(
                        frame,
                        mbx,
                        mby,
                        self.mb_w,
                        self.mb_h,
                        current_qc,
                        |idx| store_qp[idx] as i32,
                        |idx| store_kind[idx] == MbKind::Skipped,
                        |q| {
                            if mod_quant {
                                CHROMA_QUANT[q.clamp(0, 31) as usize] as i32
                            } else {
                                q
                            }
                        },
                    );
                }
                done = mb + 1;
                mbx += 1;
                if mbx == self.mb_w {
                    mbx = 0;
                    mby += 1;
                }
                if mby >= self.mb_h {
                    break;
                }
                let left = r.bits_left();
                if left < 0 {
                    break;
                }
                let next = if left >= 16 {
                    r.peek(16)
                } else if left > 0 {
                    r.peek(left as usize)
                } else {
                    0
                };
                if next != 0 {
                    continue;
                }
            } else {
                *r = slice_start;
            }
            let Some((x, y)) = self.h263_resync(r) else {
                break;
            };
            if y * self.mb_w + x < done {
                break;
            }
            while done < (y * self.mb_w + x).min(self.mb_count) {
                self.conceal(done, frame);
                done += 1;
            }
            mbx = x;
            mby = y;
            slice_start = *r;
            self.start_h263_slice(mbx, mby);
        }
        while done < self.mb_count {
            self.conceal(done, frame);
            done += 1;
        }
    }

    fn start_h263_slice(&mut self, mbx: usize, mby: usize) {
        self.first_slice_line = true;
        self.resync_x = mbx;
        self.resync_y = mby;
        self.packet_serial = self.packet_serial.wrapping_add(1);
        self.current_packet = self.packet_serial;
    }

    fn h263_resync(&mut self, r: &mut M4vBitReader<'_>) -> Option<(usize, usize)> {
        if r.bits_left() >= 16 && r.peek(16) == 0 {
            let mut probe = *r;
            if let Some(at) = self.read_h263_slice_header(&mut probe) {
                *r = probe;
                return Some(at);
            }
        }
        let mut probe = *r;
        probe.align_to_byte();
        while probe.bits_left() > 16 + 1 + 5 + 5 {
            if probe.peek(16) == 0 {
                let mut header = probe;
                if let Some(at) = self.read_h263_slice_header(&mut header) {
                    *r = header;
                    return Some(at);
                }
            }
            probe.skip(8);
        }
        None
    }

    fn read_h263_slice_header(&mut self, r: &mut M4vBitReader<'_>) -> Option<(usize, usize)> {
        if r.peek(16) != 0 {
            return None;
        }
        r.skip(16);
        let mut left = r.bits_left().min(32);
        while left > 13 {
            if r.flag() {
                break;
            }
            left -= 1;
        }
        if left <= 13 {
            return None;
        }
        let (x, y);
        if self.vop.h263.slice_structured {
            if !r.flag() {
                return None;
            }
            let address = r.read(H263State::address_bits(self.mb_count)) as usize;
            if self.mb_count > 1583 && !r.flag() {
                return None;
            }
            let q = r.read(5);
            if !r.flag() {
                return None;
            }
            r.skip(2);
            x = address % self.mb_w;
            y = address / self.mb_w;
            self.running = q;
            if q <= 0 {
                return None;
            }
        } else {
            let number = r.read(5) as usize;
            r.skip(2);
            let q = r.read(5);
            x = 0;
            y = self.vop.gob_rows * number;
            self.running = q;
            if q <= 0 {
                return None;
            }
        }
        if y >= self.mb_h || r.overrun() {
            return None;
        }
        Some((x, y))
    }

    #[inline]
    fn h263_chroma_quant(&self, q: i32) -> i32 {
        if self.vop.h263.modified_quant {
            CHROMA_QUANT[q.clamp(0, 31) as usize] as i32
        } else {
            q
        }
    }

    fn read_h263_dquant(&mut self, r: &mut M4vBitReader<'_>) {
        if self.vop.h263.modified_quant {
            if r.flag() {
                let table = if r.flag() {
                    &MODIFIED_QUANT_UP
                } else {
                    &MODIFIED_QUANT_DOWN
                };
                self.running = table[self.running as usize] as i32;
            } else {
                self.running = r.read(5);
            }
        } else {
            const DQUANT: [i32; 4] = [-1, -2, 1, 2];
            self.running += DQUANT[r.read(2) as usize];
        }
        self.running = self.running.clamp(1, 31);
    }

    #[inline]
    fn read_h263_component(
        &self,
        r: &mut M4vBitReader<'_>,
        prediction: i32,
        unlimited: bool,
    ) -> Option<i32> {
        if unlimited {
            return unlimited_component(r, prediction);
        }
        let code = r.vlc(&M4vTables::get().motion_code)?;
        if code == 0 {
            return Some(prediction);
        }
        let mut v = prediction + code;
        if !self.vop.h263.long_vectors {
            v = ((v + 32) & 63) - 32;
        } else {
            if prediction < -31 && v < -63 {
                v += 64;
            }
            if prediction > 32 && v > 63 {
                v -= 64;
            }
        }
        Some(v)
    }

    fn read_h263_vector(&self, r: &mut M4vBitReader<'_>, prediction: Vec2) -> Option<Vec2> {
        let unlimited = self.vop.h263.umv_plus;
        let x = self.read_h263_component(r, prediction.x, unlimited)?;
        let y = self.read_h263_component(r, prediction.y, unlimited)?;
        if unlimited && x - prediction.x == 1 && y - prediction.y == 1 {
            r.skip(1);
        }
        Some(Vec2::new(x, y))
    }

    fn h263_predictor(&mut self, mbx: usize, mby: usize, k: usize) -> Vec2 {
        let bx = (2 * mbx + (k & 1)) as isize;
        let by = (2 * mby + (k >> 1)) as isize;
        let at = |store: &MbStore, x: isize, y: isize| -> Vec2 {
            if x < 0 || y < 0 || x >= (2 * self.mb_w) as isize || y >= (2 * self.mb_h) as isize {
                return Vec2::ZERO;
            }
            let ux = x as usize;
            let uy = y as usize;
            store.mvs[((uy >> 1) * self.mb_w + (ux >> 1)) * 4 + (uy & 1) * 2 + (ux & 1)]
        };
        #[inline]
        fn median(x: i32, y: i32, z: i32) -> i32 {
            x.min(y).max(x.max(y).min(z))
        }
        const C_OFFSET: [isize; 4] = [2, 1, 1, -1];
        let c_offset = C_OFFSET[k];
        if self.first_slice_line && k < 3 {
            match k {
                0 => {
                    return if mbx == self.resync_x {
                        Vec2::ZERO
                    } else {
                        at(self.store.as_ref().unwrap(), bx - 1, by)
                    };
                }
                1 => return at(self.store.as_ref().unwrap(), bx - 1, by),
                _ => {
                    let mut left = at(self.store.as_ref().unwrap(), bx - 1, by);
                    if mbx == self.resync_x {
                        left = Vec2::ZERO;
                        if bx > 0 {
                            let ux = (bx - 1) as usize;
                            let uy = by as usize;
                            let store = self.store.as_mut().unwrap();
                            store.mvs[((uy >> 1) * self.mb_w + (ux >> 1)) * 4
                                + (uy & 1) * 2
                                + (ux & 1)] = Vec2::ZERO;
                        }
                    }
                    let store = self.store.as_ref().unwrap();
                    let b = at(store, bx, by - 1);
                    let c = at(store, bx + c_offset, by - 1);
                    return Vec2::new(median(left.x, b.x, c.x), median(left.y, b.y, c.y));
                }
            }
        }
        let store = self.store.as_ref().unwrap();
        let a = at(store, bx - 1, by);
        let b = at(store, bx, by - 1);
        let c = at(store, bx + c_offset, by - 1);
        Vec2::new(median(a.x, b.x, c.x), median(a.y, b.y, c.y))
    }

    fn read_h263_modb(&self, r: &mut M4vBitReader<'_>, cbpb: &mut i32) -> i32 {
        let coded;
        let mut vectors = 1;
        if self.vop.h263.pb_frame < 3 {
            coded = r.flag();
            if self.vop.h263.pb_frame == 2 && coded {
                vectors = if r.flag() { 0 } else { 1 };
            }
        } else {
            let mut n = 0;
            while n < 4 && r.flag() {
                n += 1;
            }
            let mv = n + 1;
            coded = (mv & 1) != 0;
            vectors = if (mv & 2) != 0 { 1 } else { 0 };
        }
        if coded {
            *cbpb = r.read(6);
        }
        vectors
    }

    fn decode_h263_macroblock(
        &mut self,
        r: &mut M4vBitReader<'_>,
        mbx: usize,
        mby: usize,
        frame: &mut M4vFrame,
    ) -> bool {
        let tables = M4vTables::get();
        let o = self.vop.h263;
        let mb = mby * self.mb_w + mbx;
        let intra;
        let quant;
        let mut four = false;
        let cbpc;
        self.store.as_mut().unwrap().packet[mb] = self.current_packet;
        if self.vop.vop_type == VopType::P {
            let mut code = 20;
            while code == 20 {
                if r.flag() {
                    {
                        let store = self.store.as_mut().unwrap();
                        store.kind[mb] = MbKind::Skipped;
                        store.qp[mb] = self.running as u8;
                        store.mvs[mb * 4..mb * 4 + 4].fill(Vec2::ZERO);
                    }
                    if let Some(ip) = &mut self.intra_predictor {
                        ip.clear(mbx, mby);
                    }
                    if o.advanced_prediction && self.previous.is_some() {
                        self.predict_h263_obmc(frame, mbx, mby);
                    } else {
                        self.copy_macroblock(mbx, mby, frame);
                    }
                    return !r.overrun();
                }
                let Some(c) = r.vlc(&tables.h263_inter_types) else {
                    return false;
                };
                code = c;
            }
            intra = (code & 4) != 0;
            quant = (code & 8) != 0;
            four = (code & 16) != 0;
            cbpc = code & 3;
        } else {
            let mut code = 8;
            while code == 8 {
                let Some(c) = r.vlc(&tables.mcbpc_intra) else {
                    return false;
                };
                code = c;
            }
            intra = true;
            quant = (code & 4) != 0;
            cbpc = code & 3;
        }

        let mut cbpb = 0;
        let mut pb_vectors = 0;
        let mut ac_pred = false;
        let mut left_pred = false;
        let cbp;
        let mut one_vector: Option<Vec2> = None;

        if intra {
            if o.advanced_intra {
                ac_pred = r.flag();
                if ac_pred {
                    left_pred = r.flag();
                }
            }
            if o.pb_frame != 0 && r.flag() {
                pb_vectors = self.read_h263_modb(r, &mut cbpb);
            }
            let Some(cbpy) = r.vlc(&tables.cbpy) else {
                return false;
            };
            cbp = cbpc | (cbpy << 2);
            if quant {
                self.read_h263_dquant(r);
            }
            if o.pb_frame != 0 {
                pb_vectors += 1;
            }
            let store = self.store.as_mut().unwrap();
            store.kind[mb] = MbKind::Intra;
            store.mvs[mb * 4..mb * 4 + 4].fill(Vec2::ZERO);
        } else {
            if o.pb_frame != 0 && r.flag() {
                pb_vectors = self.read_h263_modb(r, &mut cbpb);
            }
            let Some(mut cbpy) = r.vlc(&tables.cbpy) else {
                return false;
            };
            if !o.alternative_inter_vlc || cbpc != 3 {
                cbpy ^= 15;
            }
            cbp = cbpc | (cbpy << 2);
            if quant {
                self.read_h263_dquant(r);
            }
            if four {
                self.store.as_mut().unwrap().kind[mb] = MbKind::Inter4v;
                for k in 0..4 {
                    let p = self.h263_predictor(mbx, mby, k);
                    let Some(v) = self.read_h263_vector(r, p) else {
                        return false;
                    };
                    self.store.as_mut().unwrap().mvs[mb * 4 + k] = v;
                }
            } else {
                self.store.as_mut().unwrap().kind[mb] = MbKind::Inter;
                let p = self.h263_predictor(mbx, mby, 0);
                let Some(v) = self.read_h263_vector(r, p) else {
                    return false;
                };
                one_vector = Some(v);
            }
        }
        self.store.as_mut().unwrap().qp[mb] = self.running as u8;
        for _ in 0..pb_vectors {
            if self.read_h263_component(r, 0, false).is_none()
                || self.read_h263_component(r, 0, false).is_none()
            {
                return false;
            }
        }

        let q = self.running;
        let qc = self.h263_chroma_quant(self.running);
        for k in 0..6 {
            self.blocks[k].fill(0);
            let coded = (cbp & (32 >> k)) != 0;
            let bq = if k >= 4 { qc } else { q };
            if intra {
                if !self.read_h263_intra_block(r, k, mbx, mby, coded, bq, ac_pred, left_pred) {
                    return false;
                }
            } else if coded {
                if !self.read_h263_inter_block(r, k) {
                    return false;
                }
                Self::dequant_h263(&mut self.blocks[k], bq, 0, (bq - 1) | 1);
            }
        }
        if o.pb_frame != 0 {
            for k in 0..6 {
                if cbpb & (32 >> k) != 0 {
                    self.blocks[6].fill(0);
                    if !self.read_h263_inter_block(r, 6) {
                        return false;
                    }
                }
            }
        }
        if !intra {
            if let Some(ip) = &mut self.intra_predictor {
                ip.clear(mbx, mby);
            }
            if o.advanced_prediction && self.vop.vop_type == VopType::P && mbx + 1 < self.mb_w {
                self.preview_h263_vectors(*r, mbx + 1, mby);
            }
            if let Some(v) = one_vector {
                self.store.as_mut().unwrap().mvs[mb * 4..mb * 4 + 4].fill(v);
            }
        }

        if intra {
            for k in 0..6 {
                let (dst, stride) = Self::block_target(frame, mbx, mby, k, false);
                unsafe {
                    inverse_transform_store(
                        &mut self.blocks[k],
                        dst,
                        stride,
                        false,
                        self.quirks.encoder_idct,
                    );
                }
            }
        } else {
            if self.previous.is_none() {
                return false;
            }
            if o.advanced_prediction {
                self.predict_h263_obmc(frame, mbx, mby);
            } else {
                let mut mvs = [Vec2::ZERO; 4];
                mvs.copy_from_slice(&self.store.as_ref().unwrap().mvs[mb * 4..mb * 4 + 4]);
                let ref_frame = self.previous.as_ref().unwrap();
                self.predict_macroblock(
                    ref_frame,
                    frame,
                    mbx,
                    mby,
                    if four { 2 } else { 0 },
                    false,
                    0,
                    &mvs,
                    self.vop.rounding,
                    false,
                );
            }
            for k in 0..6 {
                if cbp & (32 >> k) != 0 {
                    let (dst, stride) = Self::block_target(frame, mbx, mby, k, false);
                    unsafe {
                        inverse_transform_store(
                            &mut self.blocks[k],
                            dst,
                            stride,
                            true,
                            self.quirks.encoder_idct,
                        );
                    }
                }
            }
        }
        !r.overrun()
    }

    #[inline]
    fn dequant_h263(blk: &mut [i16; 64], q: i32, from: usize, add: i32) {
        let mul = 2 * q;
        for slot in &mut blk[from..] {
            let level = *slot as i32;
            if level > 0 {
                *slot = (level * mul + add) as i16;
            } else if level < 0 {
                *slot = (level * mul - add) as i16;
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn read_h263_intra_block(
        &mut self,
        r: &mut M4vBitReader<'_>,
        blk_idx: usize,
        mbx: usize,
        mby: usize,
        coded: bool,
        q: i32,
        ac_pred: bool,
        left: bool,
    ) -> bool {
        if self.vop.h263.advanced_intra {
            let scan = if ac_pred {
                if left {
                    &ALTERNATE_VERTICAL
                } else {
                    &ALTERNATE_HORIZONTAL
                }
            } else {
                &ZIGZAG
            };
            if coded
                && self.read_h263_coefficients(r, blk_idx, 0, true, scan) != H263BlockResult::Ok
            {
                return false;
            }
            if let Some(ip) = &mut self.intra_predictor {
                ip.predict(
                    &mut self.blocks[blk_idx],
                    blk_idx,
                    mbx,
                    mby,
                    ac_pred,
                    left,
                    2 * q,
                    self.first_slice_line,
                    self.resync_x,
                );
            }
            Self::dequant_h263(&mut self.blocks[blk_idx], q, 1, 0);
            return true;
        }
        let mut dc = r.read(8);
        if dc == 255 {
            dc = 128;
        }
        if coded
            && self.read_h263_coefficients(r, blk_idx, 1, false, &ZIGZAG) != H263BlockResult::Ok
        {
            return false;
        }
        Self::dequant_h263(&mut self.blocks[blk_idx], q, 1, (q - 1) | 1);
        self.blocks[blk_idx][0] = (dc * 8) as i16;
        true
    }

    fn read_h263_inter_block(&mut self, r: &mut M4vBitReader<'_>, blk_idx: usize) -> bool {
        let start = *r;
        match self.read_h263_coefficients(r, blk_idx, 0, false, &ZIGZAG) {
            H263BlockResult::Ok => true,
            H263BlockResult::Bad => false,
            H263BlockResult::Overrun => {
                if !self.vop.h263.alternative_inter_vlc {
                    return false;
                }
                *r = start;
                self.blocks[blk_idx].fill(0);
                self.read_h263_coefficients(r, blk_idx, 0, true, &ZIGZAG) == H263BlockResult::Ok
            }
        }
    }

    fn read_h263_coefficients(
        &mut self,
        r: &mut M4vBitReader<'_>,
        blk_idx: usize,
        start: usize,
        advanced_intra: bool,
        scan: &[u8; 64],
    ) -> H263BlockResult {
        let tables = M4vTables::get();
        let mut i = start;
        loop {
            let (last, run, mut level);
            if advanced_intra {
                let Some(code) = r.vlc(&tables.advanced_intra_codes) else {
                    return H263BlockResult::Bad;
                };
                if code == 102 {
                    (last, run, level) = self.read_h263_escape(r);
                } else {
                    let idx = code as usize;
                    last = code >= INTRA_LAST_START;
                    run = INTRA_RUN[idx] as usize;
                    level = INTRA_LEVEL[idx] as i32;
                    if r.flag() {
                        level = -level;
                    }
                }
            } else {
                let Some(symbol) = r.vlc(&tables.inter_coefficients) else {
                    return H263BlockResult::Bad;
                };
                if symbol == COEFFICIENT_ESCAPE {
                    (last, run, level) = self.read_h263_escape(r);
                } else {
                    last = (symbol >> 16) != 0;
                    run = ((symbol >> 8) & 0xFF) as usize;
                    level = symbol & 0xFF;
                    if r.flag() {
                        level = -level;
                    }
                }
            }
            i += run;
            if i >= 64 {
                return H263BlockResult::Overrun;
            }
            self.blocks[blk_idx][scan[i] as usize] = level as i16;
            i += 1;
            if last {
                return H263BlockResult::Ok;
            }
            if r.overrun() {
                return H263BlockResult::Bad;
            }
        }
    }

    #[inline]
    fn read_h263_escape(&self, r: &mut M4vBitReader<'_>) -> (bool, usize, i32) {
        if self.syntax == Syntax::Flash && self.vop.flash_version == 1 {
            let wide = r.flag();
            let last = r.flag();
            let run = r.read(6) as usize;
            let bits = if wide { 11 } else { 7 };
            let mut level = r.read(bits);
            if level >= (1 << (bits - 1)) {
                level -= 1 << bits;
            }
            return (last, run, level);
        }
        let last = r.flag();
        let run = r.read(6) as usize;
        let mut level = (r.read(8) as u8 as i8) as i32;
        if level == -128 {
            let low = r.read(5);
            let high = (((r.read(6) as u32) << 26) as i32) >> 26;
            level = low | (high << 5);
        }
        (last, run, level)
    }

    fn preview_h263_vectors(&mut self, mut r: M4vBitReader<'_>, mbx: usize, mby: usize) {
        let tables = M4vTables::get();
        let mb = mby * self.mb_w + mbx;
        let mut code = 20;
        while code == 20 {
            if r.flag() {
                let store = self.store.as_mut().unwrap();
                store.kind[mb] = MbKind::Skipped;
                store.mvs[mb * 4..mb * 4 + 4].fill(Vec2::ZERO);
                return;
            }
            let Some(c) = r.vlc(&tables.h263_inter_types) else {
                self.store.as_mut().unwrap().kind[mb] = MbKind::Intra;
                return;
            };
            code = c;
        }
        if (code & 4) != 0 {
            self.store.as_mut().unwrap().kind[mb] = MbKind::Intra;
            return;
        }
        let _ = r.vlc(&tables.cbpy);
        if (code & 8) != 0 {
            if self.vop.h263.modified_quant {
                let skip = if r.flag() { 1 } else { 5 };
                r.skip(skip);
            } else {
                r.skip(2);
            }
        }
        if (code & 16) == 0 {
            self.store.as_mut().unwrap().kind[mb] = MbKind::Inter;
            let p = self.h263_predictor(mbx, mby, 0);
            let Some(v) = self.read_h263_vector(&mut r, p) else {
                return;
            };
            self.store.as_mut().unwrap().mvs[mb * 4..mb * 4 + 4].fill(v);
        } else {
            self.store.as_mut().unwrap().kind[mb] = MbKind::Inter4v;
            for k in 0..4 {
                let p = self.h263_predictor(mbx, mby, k);
                let Some(v) = self.read_h263_vector(&mut r, p) else {
                    return;
                };
                self.store.as_mut().unwrap().mvs[mb * 4 + k] = v;
            }
        }
    }

    fn predict_h263_obmc(&mut self, frame: &mut M4vFrame, mbx: usize, mby: usize) {
        let Some(ref_frame) = &self.previous else {
            return;
        };
        let Some(store) = &self.store else { return };
        let mb = mby * self.mb_w + mbx;
        let mut cache = [Vec2::ZERO; 16];
        for k in 0..4 {
            cache[(1 + (k >> 1)) * 4 + (1 + (k & 1))] = store.mvs[mb * 4 + k];
        }
        cache[3 * 4 + 1] = store.mvs[mb * 4 + 2];
        cache[3 * 4 + 2] = store.mvs[mb * 4 + 3];
        if mby == 0 || store.kind[mb - self.mb_w] == MbKind::Intra {
            cache[1] = cache[5];
            cache[2] = cache[6];
        } else {
            cache[1] = store.mvs[(mb - self.mb_w) * 4 + 2];
            cache[2] = store.mvs[(mb - self.mb_w) * 4 + 3];
        }
        if mbx == 0 || store.kind[mb - 1] == MbKind::Intra {
            cache[4] = cache[5];
            cache[8] = cache[9];
        } else {
            cache[4] = store.mvs[(mb - 1) * 4 + 1];
            cache[8] = store.mvs[(mb - 1) * 4 + 3];
        }
        if mbx + 1 >= self.mb_w || store.kind[mb + 1] == MbKind::Intra {
            cache[7] = cache[6];
            cache[11] = cache[10];
        } else {
            cache[7] = store.mvs[(mb + 1) * 4];
            cache[11] = store.mvs[(mb + 1) * 4 + 2];
        }

        let rounding = self.vop.rounding;
        let mut sx = 0i32;
        let mut sy = 0i32;
        for k in 0..4 {
            let gx = 1 + (k & 1);
            let gy = 1 + (k >> 1);
            let own = cache[gy * 4 + gx];
            let neighbours = [
                cache[(gy - 1) * 4 + gx],
                cache[gy * 4 + gx - 1],
                cache[gy * 4 + gx + 1],
                cache[(gy + 1) * 4 + gx],
            ];
            let x = (mbx * 16 + (k & 1) * 8) as isize;
            let y = (mby * 16 + (k >> 1) * 8) as isize;
            Self::predict_h263_block(
                ref_frame,
                self.width,
                self.height,
                (x, y),
                own,
                rounding,
                &mut self.obmc_scratch[0],
            );
            let mut slot_idx = [0usize; 4];
            for (n, &nv) in neighbours.iter().enumerate() {
                if nv == own {
                    slot_idx[n] = 0;
                } else {
                    Self::predict_h263_block(
                        ref_frame,
                        self.width,
                        self.height,
                        (x, y),
                        nv,
                        rounding,
                        &mut self.obmc_scratch[n + 1],
                    );
                    slot_idx[n] = n + 1;
                }
            }
            unsafe {
                blend_obmc(
                    frame.y.ptr_mut(x, y),
                    frame.y.stride as isize,
                    &self.obmc_scratch[0],
                    &self.obmc_scratch[slot_idx[0]],
                    &self.obmc_scratch[slot_idx[1]],
                    &self.obmc_scratch[slot_idx[2]],
                    &self.obmc_scratch[slot_idx[3]],
                );
            }
            sx = sx.wrapping_add(own.x);
            sy = sy.wrapping_add(own.y);
        }
        let cv = Vec2::new(Self::chroma_vector4(sx), Self::chroma_vector4(sy));
        self.predict_chroma(
            ref_frame,
            frame,
            (mbx * 8) as isize,
            (mby * 8) as isize,
            8,
            8,
            cv,
            rounding,
            false,
            -1,
            0,
            true,
        );
    }

    fn predict_h263_block(
        ref_frame: &M4vFrame,
        width: usize,
        height: usize,
        pos: (isize, isize),
        v: Vec2,
        rounding: i32,
        dst: &mut [u8; 64],
    ) {
        let mut ix = pos.0 + (v.x >> 1) as isize;
        let mut iy = pos.1 + (v.y >> 1) as isize;
        let mut fx = v.x & 1;
        let mut fy = v.y & 1;
        let dw = width as isize;
        let dh = height as isize;
        ix = ix.clamp(-16, dw);
        if ix == dw {
            fx = 0;
        }
        iy = iy.clamp(-16, dh);
        if iy == dh {
            fy = 0;
        }
        unsafe {
            half_pel(
                Self::source_ptr(&ref_frame.y, ix, iy, 8, 8),
                ref_frame.y.stride as isize,
                dst.as_mut_ptr(),
                8,
                8,
                8,
                fx,
                fy,
                rounding,
                false,
            );
        }
    }

    // MARK: - B pictures

    fn decode_b(&mut self, r: &mut M4vBitReader<'_>, frame: &mut M4vFrame) {
        let Some(vol) = self.vol.clone() else { return };
        if self.store.is_none() || self.older.is_none() || self.previous.is_none() {
            return;
        }
        self.running = self.vop.quant;
        let resync_len = self.resync_length();
        let mut mb = 0usize;
        let mut preds = [Vec2::ZERO; 4];

        while mb < self.mb_count {
            let mbx = mb % self.mb_w;
            let mby = mb / self.mb_w;
            if mbx == 0 {
                preds.fill(Vec2::ZERO);
            }
            if mb > 0 && vol.resync_markers && r.at_resync_marker(resync_len) {
                let Some(next) = self.read_packet_header(r) else {
                    break;
                };
                while mb < next.min(self.mb_count) {
                    self.b_conceal(mb, frame);
                    mb += 1;
                }
                mb = next;
                preds[0] = Vec2::ZERO;
                preds[2] = Vec2::ZERO;
                continue;
            }
            let colocated = self.store.as_ref().unwrap().kind[mb];
            if colocated == MbKind::Skipped {
                if let Some(past) = &self.older {
                    self.predict_macroblock(
                        past,
                        frame,
                        mbx,
                        mby,
                        0,
                        false,
                        0,
                        &[Vec2::ZERO; 4],
                        0,
                        false,
                    );
                }
                mb += 1;
                continue;
            }
            let mut ok = true;
            let mut b_type = 0i32;
            let mut cbp = 0i32;
            let mut direct_delta = true;
            if r.flag() {
                direct_delta = false;
            } else {
                let has_cbp = !r.flag();
                let mut t = 0;
                while t < 3 && !r.flag() {
                    t += 1;
                }
                if t == 3 && !r.flag() {
                    ok = false;
                }
                b_type = t;
                if has_cbp {
                    cbp = r.read(6);
                }
                if b_type != 0 && cbp != 0 && r.flag() {
                    self.running = (self.running + if r.flag() { 2 } else { -2 }).clamp(1, 31);
                }
            }
            let mut field_dct = false;
            let mut field_pred = false;
            let mut field_refs = 0i32;
            if self.interlaced && direct_delta {
                if cbp != 0 {
                    field_dct = r.flag();
                }
                if b_type != 0 {
                    field_pred = r.flag();
                    if field_pred {
                        if b_type != 2 {
                            field_refs = r.read(2);
                        }
                        if b_type != 3 {
                            field_refs |= r.read(2) << 2;
                        }
                    }
                }
            }
            if !ok {
                while mb < self.mb_count {
                    self.b_conceal(mb, frame);
                    mb += 1;
                }
                break;
            }

            let mut forward = [Vec2::ZERO; 4];
            let mut backward = [Vec2::ZERO; 4];
            let mut read_dir_vectors = |dir: usize, fcode: usize| -> Option<[Vec2; 4]> {
                if field_pred {
                    let mut v = [Vec2::ZERO; 4];
                    for f in 0..2 {
                        let p = preds[dir * 2 + f];
                        let m = Self::read_vector(r, Vec2::new(p.x, p.y / 2), fcode)?;
                        preds[dir * 2 + f] = Vec2::new(m.x, m.y.wrapping_mul(2));
                        v[f] = m;
                        v[f + 2] = m;
                    }
                    Some(v)
                } else {
                    let m = Self::read_vector(r, preds[dir * 2], fcode)?;
                    preds[dir * 2] = m;
                    preds[dir * 2 + 1] = m;
                    Some([m; 4])
                }
            };

            let mut block_type = 0i32;
            let mut direct_field = false;
            let mut direct_refs = (0i32, 0i32);
            match b_type {
                1 | 3 => {
                    if let Some(f) = read_dir_vectors(0, self.vop.fcode_forward) {
                        forward = f;
                        if b_type == 1 {
                            if let Some(b) = read_dir_vectors(1, self.vop.fcode_backward) {
                                backward = b;
                            } else {
                                ok = false;
                            }
                        }
                    } else {
                        ok = false;
                    }
                }
                2 => {
                    if let Some(b) = read_dir_vectors(1, self.vop.fcode_backward) {
                        backward = b;
                    } else {
                        ok = false;
                    }
                }
                _ => {
                    let mut delta = Vec2::ZERO;
                    if direct_delta {
                        if let Some(d) = Self::read_vector(r, Vec2::ZERO, 1) {
                            delta = d;
                        } else {
                            ok = false;
                        }
                    }
                    if ok {
                        if colocated == MbKind::Field {
                            direct_field = true;
                            direct_refs =
                                self.direct_field_vectors(mb, delta, &mut forward, &mut backward);
                        } else {
                            let four = colocated == MbKind::Inter4v;
                            let store = self.store.as_ref().unwrap();
                            for k in 0..(if four { 4 } else { 1 }) {
                                let col = if colocated == MbKind::Intra {
                                    Vec2::ZERO
                                } else {
                                    store.mvs[mb * 4 + k]
                                };
                                (forward[k], backward[k]) =
                                    Self::direct_vectors(col, delta, self.pp_ticks, self.pb_ticks);
                            }
                            if !four {
                                for k in 1..4 {
                                    forward[k] = forward[0];
                                    backward[k] = backward[0];
                                }
                            }
                            block_type = if four || self.qpel { 2 } else { 0 };
                        }
                    }
                }
            }
            if !ok {
                while mb < self.mb_count {
                    self.b_conceal(mb, frame);
                    mb += 1;
                }
                break;
            }

            let past = self.older.as_ref().unwrap();
            let future = self.previous.as_ref().unwrap();
            match b_type {
                3 => {
                    self.predict_macroblock(
                        past,
                        frame,
                        mbx,
                        mby,
                        0,
                        field_pred,
                        field_refs & 3,
                        &forward,
                        0,
                        false,
                    );
                }
                2 => {
                    self.predict_macroblock(
                        future,
                        frame,
                        mbx,
                        mby,
                        0,
                        field_pred,
                        field_refs >> 2,
                        &backward,
                        0,
                        false,
                    );
                }
                1 => {
                    self.predict_macroblock(
                        past,
                        frame,
                        mbx,
                        mby,
                        0,
                        field_pred,
                        field_refs & 3,
                        &forward,
                        0,
                        false,
                    );
                    self.predict_macroblock(
                        future,
                        frame,
                        mbx,
                        mby,
                        0,
                        field_pred,
                        field_refs >> 2,
                        &backward,
                        0,
                        true,
                    );
                }
                _ => {
                    self.predict_macroblock(
                        past,
                        frame,
                        mbx,
                        mby,
                        block_type,
                        direct_field,
                        direct_refs.0,
                        &forward,
                        0,
                        false,
                    );
                    self.predict_macroblock(
                        future,
                        frame,
                        mbx,
                        mby,
                        block_type,
                        direct_field,
                        direct_refs.1,
                        &backward,
                        0,
                        true,
                    );
                }
            }

            let h = MbHeader {
                cbp,
                qp: self.running,
                field_dct,
                ..Default::default()
            };
            if cbp != 0 && !self.read_residual(r, &h, mbx, mby, frame, &vol) {
                mb += 1;
                while mb < self.mb_count {
                    self.b_conceal(mb, frame);
                    mb += 1;
                }
                break;
            }
            mb += 1;
        }
    }

    #[inline]
    fn direct_vectors(col: Vec2, delta: Vec2, pp: i64, pb: i64) -> (Vec2, Vec2) {
        let pp = pp.max(1) as i32;
        let pb = pb as i32;
        let f = Vec2::new(
            col.x.wrapping_mul(pb) / pp + delta.x,
            col.y.wrapping_mul(pb) / pp + delta.y,
        );
        let b = Vec2::new(
            if delta.x == 0 {
                col.x.wrapping_mul(pb - pp) / pp
            } else {
                f.x.wrapping_sub(col.x)
            },
            if delta.y == 0 {
                col.y.wrapping_mul(pb - pp) / pp
            } else {
                f.y.wrapping_sub(col.y)
            },
        );
        (f, b)
    }

    fn direct_field_vectors(
        &self,
        mb: usize,
        delta: Vec2,
        forward: &mut [Vec2; 4],
        backward: &mut [Vec2; 4],
    ) -> (i32, i32) {
        let Some(store) = &self.store else {
            return (0, 1);
        };
        let refs = store.field_refs[mb] as i32;
        for f in 0..2 {
            let select = (refs >> (1 - f)) & 1;
            let shift = if self.vop.top_field_first {
                f as i32 - select
            } else {
                select - f as i32
            };
            let pp = ((self.pp_field_ticks + shift) as u16) as i64;
            let pb = ((self.pb_field_ticks + shift) as u16) as i64;
            (forward[f], backward[f]) =
                Self::direct_vectors(store.field_mvs[mb * 2 + f], delta, pp, pb);
        }
        (refs, 1)
    }

    fn b_conceal(&self, mb: usize, frame: &mut M4vFrame) {
        if let Some(past) = &self.older {
            self.predict_macroblock(
                past,
                frame,
                mb % self.mb_w,
                mb / self.mb_w,
                0,
                false,
                0,
                &[Vec2::ZERO; 4],
                0,
                false,
            );
        }
    }
}
