//! MPEG-1 / MPEG-2 video decoder (ISO/IEC 11172-2 and ISO/IEC 13818-2).

use crate::decoders::video::{
    ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoDecoder, VideoPicture,
};
use crate::types::Track;

use super::concealment;
use super::motion::Mpeg2Frame;
use super::slice::{Mpeg2PictureParams, Mpeg2SliceWorker};
use super::tables::{DEFAULT_INTRA, FRAME_PERIOD_NS, MPEG1_PEL_ASPECT, Mpeg2Bits, ZIGZAG};

const MAX_SIZE: usize = 4096;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Context {
    None,
    Sequence,
    Gop,
    Picture,
}

#[derive(Clone, Copy)]
struct FirstField {
    frame_idx: usize,
    structure: i32,
    coding_type: i32,
}

/// Software MPEG-1 / MPEG-2 video decoder.
pub struct Mpeg2VideoDecoder {
    track_width: usize,
    track_height: usize,
    track_colour: VideoColour,
    track_aspect: Option<(u32, u32)>,

    // Sequence state.
    horizontal_size: usize,
    vertical_size: usize,
    mpeg2: bool,
    progressive_sequence: bool,
    chroma_format: i32,
    low_delay: bool,
    aspect_code: usize,
    frame_rate_code: usize,
    frame_rate_extension: (i32, i32),
    data_partitioning: bool,
    enhancement_layer: bool,
    display_width: usize,
    display_height: usize,
    closed_gop: bool,
    stream_colour: VideoColour,
    stream_aspect: Option<(u32, u32)>,
    chroma_siting: ChromaSiting,
    /// Quantiser matrices in raster order: intra, non-intra, chroma intra, chroma non-intra.
    intra_q: [u8; 64],
    non_intra_q: [u8; 64],
    chroma_intra_q: [u8; 64],
    chroma_non_intra_q: [u8; 64],

    // Picture header & coding extension state.
    coding_type: i32,
    structure: i32,
    fcode: [i32; 4],
    full_pel_forward: bool,
    full_pel_backward: bool,
    intra_dc_precision: i32,
    top_field_first: bool,
    frame_pred_frame_dct: bool,
    concealment: bool,
    q_scale_type: bool,
    intra_vlc: bool,
    alternate_scan: bool,
    progressive_frame: bool,
    repeat_first_field: bool,
    slices: Vec<(usize, u8)>,

    // Frame stores and reordering state.
    frames: Vec<Mpeg2Frame>,
    older: Option<usize>,
    newer: Option<usize>,
    first_field: Option<FirstField>,
    skipped_first_field: Option<i32>,
    worker: Mpeg2SliceWorker,
    concealment_map: Vec<i32>,
    concealed_macroblocks: usize,

    // Packet parse buffer (padded with 16 zero bytes past `length`).
    buffer: Vec<u8>,
    length: usize,
    start_codes: Vec<(usize, u8)>,
    context: Context,
}

impl Mpeg2VideoDecoder {
    /// Creates a decoder for a `"V_MPEG2"` or `"V_MPEG1"` track.
    pub fn new(track: &Track) -> Option<Self> {
        if track.codec_id != "V_MPEG2" && track.codec_id != "V_MPEG1" {
            return None;
        }
        let siting = if track.codec_id == "V_MPEG1" {
            ChromaSiting::Center
        } else {
            ChromaSiting::Left
        };
        let clean = |v: Option<i64>| v.map(|x| x as i32).filter(|&x| x != 2);
        let track_colour = VideoColour {
            primaries: clean(track.colour.primaries),
            transfer: clean(track.colour.transfer),
            matrix: clean(track.colour.matrix),
            full_range: track.colour.full_range,
        };
        let track_aspect = match (track.display_width, track.display_height) {
            (Some(dw), Some(dh))
                if dw > 0
                    && dh > 0
                    && track.width > 0
                    && track.height > 0
                    && dw * track.height != dh * track.width =>
            {
                reduced_sar(
                    (dw as u64) * (track.height as u64),
                    (dh as u64) * (track.width as u64),
                )
            }
            _ => None,
        };

        let mut dec = Self {
            track_width: track.width.max(0) as usize,
            track_height: track.height.max(0) as usize,
            track_colour,
            track_aspect,
            horizontal_size: 0,
            vertical_size: 0,
            mpeg2: false,
            progressive_sequence: true,
            chroma_format: 1,
            low_delay: false,
            aspect_code: 0,
            frame_rate_code: 0,
            frame_rate_extension: (0, 0),
            data_partitioning: false,
            enhancement_layer: false,
            display_width: 0,
            display_height: 0,
            closed_gop: false,
            stream_colour: VideoColour::default(),
            stream_aspect: None,
            chroma_siting: siting,
            intra_q: DEFAULT_INTRA,
            non_intra_q: [16; 64],
            chroma_intra_q: DEFAULT_INTRA,
            chroma_non_intra_q: [16; 64],
            coding_type: 0,
            structure: 3,
            fcode: [1, 1, 1, 1],
            full_pel_forward: false,
            full_pel_backward: false,
            intra_dc_precision: 0,
            top_field_first: true,
            frame_pred_frame_dct: true,
            concealment: false,
            q_scale_type: false,
            intra_vlc: false,
            alternate_scan: false,
            progressive_frame: true,
            repeat_first_field: false,
            slices: Vec::new(),
            frames: Vec::new(),
            older: None,
            newer: None,
            first_field: None,
            skipped_first_field: None,
            worker: Mpeg2SliceWorker::new(),
            concealment_map: Vec::new(),
            concealed_macroblocks: 0,
            buffer: vec![0; 64 * 1024 + 16],
            length: 0,
            start_codes: Vec::new(),
            context: Context::None,
        };

        if let Some(config) = track.codec_private.as_deref().filter(|c| !c.is_empty()) {
            let _ = dec.parse(config, 0, true, true);
            if dec.horizontal_size == 0 && (dec.track_width == 0 || dec.track_height == 0) {
                return None;
            }
        }
        Some(dec)
    }

    /// Number of macroblocks filled by error concealment so far.
    pub fn concealed_macroblocks(&self) -> usize {
        self.concealed_macroblocks
    }

    /// Decodes a packet, optionally skipping disposable (B / D) pictures.
    pub fn decode_skipping(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        skip_disposable: bool,
    ) -> Vec<VideoPicture> {
        self.parse(packet, pts_ns, skip_disposable, false)
    }

    fn parse(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        skip_disposable: bool,
        headers_only: bool,
    ) -> Vec<VideoPicture> {
        self.load(packet);
        self.find_start_codes();
        let mut out = Vec::new();
        let mut next_pts_ns = pts_ns;
        let mut collecting = false;

        let count = self.start_codes.len();
        for idx in 0..count {
            let (start, code) = self.start_codes[idx];
            if (0x01..=0xAF).contains(&code) {
                if collecting {
                    self.slices.push((start, code));
                }
                continue;
            }
            if code == 0xB5 {
                self.parse_extension(start + 4);
                continue;
            }
            if code == 0xB2 {
                continue;
            }
            if collecting {
                collecting = false;
                if !headers_only {
                    self.finish_picture(&mut next_pts_ns, skip_disposable, &mut out);
                }
            }
            match code {
                0xB3 => self.parse_sequence_header(start + 4),
                0xB8 => {
                    let mut bits = Mpeg2Bits::new(&self.buffer, self.length, start + 4);
                    bits.skip(25);
                    self.closed_gop = bits.flag();
                    self.context = Context::Gop;
                }
                0x00 => {
                    collecting = self.parse_picture_header(start + 4);
                    self.slices.clear();
                }
                _ => self.context = Context::None,
            }
        }
        if collecting && !headers_only {
            self.finish_picture(&mut next_pts_ns, skip_disposable, &mut out);
        }
        out
    }

    fn load(&mut self, packet: &[u8]) {
        self.length = packet.len();
        if self.length + 16 > self.buffer.len() {
            let new_cap = self.length + self.length / 2 + 16;
            self.buffer.resize(new_cap, 0);
        }
        self.buffer[..self.length].copy_from_slice(packet);
        self.buffer[self.length..self.length + 16].fill(0);
    }

    fn find_start_codes(&mut self) {
        self.start_codes.clear();
        let b = &self.buffer[..self.length];
        let mut i = 0usize;
        while i + 3 < self.length {
            let c = b[i + 2];
            if c > 1 {
                i += 3;
            } else if c == 1 && b[i] == 0 && b[i + 1] == 0 {
                self.start_codes.push((i, b[i + 3]));
                i += 4;
            } else {
                i += 1;
            }
        }
    }

    fn parse_sequence_header(&mut self, offset: usize) {
        let mut bits = Mpeg2Bits::new(&self.buffer, self.length, offset);
        let h = bits.read(12) as usize;
        let v = bits.read(12) as usize;
        let aspect = bits.read(4) as usize;
        let rate = bits.read(4) as usize;
        bits.skip(18 + 1 + 10 + 1);
        if h == 0 || v == 0 || bits.overrun() {
            return;
        }
        self.horizontal_size = h;
        self.vertical_size = v;
        self.aspect_code = aspect;
        self.frame_rate_code = rate;
        let load_intra = bits.flag();
        if load_intra {
            let mut m = [0u8; 64];
            Self::read_matrix(&mut bits, &mut m);
            self.intra_q = m;
        }
        let load_non_intra = bits.flag();
        if load_non_intra {
            let mut m = [0u8; 64];
            Self::read_matrix(&mut bits, &mut m);
            self.non_intra_q = m;
        }
        self.reset_matrices(load_intra, load_non_intra);
        self.mpeg2 = false;
        self.progressive_sequence = true;
        self.chroma_format = 1;
        self.low_delay = false;
        self.frame_rate_extension = (0, 0);
        self.data_partitioning = false;
        self.enhancement_layer = false;
        self.display_width = 0;
        self.display_height = 0;
        self.context = Context::Sequence;
    }

    fn reset_matrices(&mut self, load_intra: bool, load_non_intra: bool) {
        if !load_intra {
            self.intra_q = DEFAULT_INTRA;
        }
        if !load_non_intra {
            self.non_intra_q = [16; 64];
        }
        self.chroma_intra_q = self.intra_q;
        self.chroma_non_intra_q = self.non_intra_q;
    }

    fn read_matrix(bits: &mut Mpeg2Bits<'_>, dst: &mut [u8; 64]) {
        for &pos in &ZIGZAG {
            dst[pos as usize] = bits.read(8).max(1) as u8;
        }
    }

    fn parse_extension(&mut self, offset: usize) {
        let mut bits = Mpeg2Bits::new(&self.buffer, self.length, offset);
        let id = bits.read(4);
        match (id, self.context) {
            (1, Context::Sequence) => {
                bits.skip(8);
                self.progressive_sequence = bits.flag();
                let chroma = bits.read(2);
                self.chroma_format = if chroma == 0 { 1 } else { chroma };
                let h_ext = bits.read(2) as usize;
                let v_ext = bits.read(2) as usize;
                bits.skip(12 + 1 + 8);
                self.low_delay = bits.flag();
                self.frame_rate_extension = (bits.read(2), bits.read(5));
                self.horizontal_size = (self.horizontal_size & 0xFFF) | (h_ext << 12);
                self.vertical_size = (self.vertical_size & 0xFFF) | (v_ext << 12);
                self.mpeg2 = true;
            }
            (2, Context::Sequence) => {
                bits.skip(3);
                if bits.flag() {
                    let primaries = bits.read(8);
                    let transfer = bits.read(8);
                    let matrix = bits.read(8);
                    self.stream_colour = VideoColour {
                        primaries: Some(primaries),
                        transfer: Some(transfer),
                        matrix: Some(matrix),
                        full_range: false,
                    };
                }
                self.display_width = bits.read(14) as usize;
                bits.skip(1);
                self.display_height = bits.read(14) as usize;
            }
            (5, Context::Sequence) => {
                let mode = bits.read(2);
                let layer = bits.read(4);
                self.data_partitioning = mode == 0 && layer == 0;
                self.enhancement_layer = !self.data_partitioning;
            }
            (3, _) => {
                if bits.flag() {
                    let mut m = [0u8; 64];
                    Self::read_matrix(&mut bits, &mut m);
                    self.intra_q = m;
                    self.chroma_intra_q = m;
                }
                if bits.flag() {
                    let mut m = [0u8; 64];
                    Self::read_matrix(&mut bits, &mut m);
                    self.non_intra_q = m;
                    self.chroma_non_intra_q = m;
                }
                if bits.flag() {
                    let mut m = [0u8; 64];
                    Self::read_matrix(&mut bits, &mut m);
                    self.chroma_intra_q = m;
                }
                if bits.flag() {
                    let mut m = [0u8; 64];
                    Self::read_matrix(&mut bits, &mut m);
                    self.chroma_non_intra_q = m;
                }
            }
            (8, Context::Picture) => {
                self.fcode = [bits.read(4), bits.read(4), bits.read(4), bits.read(4)];
                self.intra_dc_precision = bits.read(2);
                let s = bits.read(2);
                self.structure = if s == 0 { 3 } else { s };
                self.top_field_first = bits.flag();
                self.frame_pred_frame_dct = bits.flag();
                self.concealment = bits.flag();
                self.q_scale_type = bits.flag();
                self.intra_vlc = bits.flag();
                self.alternate_scan = bits.flag();
                self.repeat_first_field = bits.flag();
                bits.skip(1);
                self.progressive_frame = bits.flag();
            }
            _ => {}
        }
    }

    fn parse_picture_header(&mut self, offset: usize) -> bool {
        let mut bits = Mpeg2Bits::new(&self.buffer, self.length, offset);
        bits.skip(10);
        self.coding_type = bits.read(3);
        bits.skip(16);
        let mut forward_code = 7;
        let mut backward_code = 7;
        self.full_pel_forward = false;
        self.full_pel_backward = false;
        if self.coding_type == 2 || self.coding_type == 3 {
            self.full_pel_forward = bits.flag();
            forward_code = bits.read(3);
        }
        if self.coding_type == 3 {
            self.full_pel_backward = bits.flag();
            backward_code = bits.read(3);
        }
        self.fcode = [forward_code, forward_code, backward_code, backward_code];
        self.structure = 3;
        self.intra_dc_precision = 0;
        self.top_field_first = true;
        self.frame_pred_frame_dct = true;
        self.concealment = false;
        self.q_scale_type = false;
        self.intra_vlc = false;
        self.alternate_scan = false;
        self.progressive_frame = true;
        self.repeat_first_field = false;
        self.context = Context::Picture;
        ((1..=3).contains(&self.coding_type) || (self.coding_type == 4 && !self.mpeg2))
            && !bits.overrun()
    }

    fn finish_picture(
        &mut self,
        next_pts_ns: &mut i64,
        skip_disposable: bool,
        out: &mut Vec<VideoPicture>,
    ) {
        if self.horizontal_size == 0
            || self.vertical_size == 0
            || self.horizontal_size > MAX_SIZE
            || self.vertical_size > MAX_SIZE
            || self.slices.is_empty()
            || self.enhancement_layer
        {
            return;
        }
        let mb_width = self.horizontal_size.div_ceil(16);
        let frame_rows = if !self.mpeg2 || self.progressive_sequence {
            self.vertical_size.div_ceil(16)
        } else {
            2 * self.vertical_size.div_ceil(32)
        };
        self.ensure_frames(mb_width * 16, frame_rows * 16);
        self.chroma_siting = if self.mpeg2 {
            ChromaSiting::Left
        } else {
            ChromaSiting::Center
        };
        self.update_aspect();

        let is_field = self.mpeg2 && self.structure != 3;
        if !is_field {
            self.structure = 3;
        }

        if is_field
            && let Some(skipped) = self.skipped_first_field
            && skipped != self.structure
        {
            self.skipped_first_field = None;
            return;
        }
        self.skipped_first_field = None;

        let frame_idx: usize;
        let second: bool;
        let mut frame_type = self.coding_type;
        if is_field
            && self
                .first_field
                .is_some_and(|f| f.structure != self.structure)
        {
            let first = self.first_field.take().unwrap();
            frame_idx = first.frame_idx;
            second = true;
            frame_type = first.coding_type;
        } else {
            if let Some(first) = self.first_field.take() {
                self.complete(first.frame_idx, first.coding_type, out);
            }
            let missing = match self.coding_type {
                2 => self.newer.is_none(),
                3 => {
                    skip_disposable
                        || self.newer.is_none()
                        || (self.older.is_none() && !self.closed_gop)
                }
                4 => skip_disposable,
                _ => false,
            };
            if missing {
                if is_field {
                    self.skipped_first_field = Some(self.structure);
                }
                return;
            }
            if (self.coding_type == 1 || self.coding_type == 2)
                && let Some(previous) = self.newer
                && !self.frames[previous].shown
            {
                self.emit(previous, out);
            }
            let Some(free) =
                (0..self.frames.len()).find(|&i| Some(i) != self.older && Some(i) != self.newer)
            else {
                return;
            };
            frame_idx = free;
            let dur = self.frame_duration_ns(is_field);
            let frame = &mut self.frames[frame_idx];
            frame.pts_ns = *next_pts_ns;
            frame.duration_ns = dur;
            *next_pts_ns += dur;
            frame.shown = false;
            frame.progressive = !self.mpeg2 || self.progressive_frame;
            frame.top_first = if is_field {
                self.structure == 1
            } else {
                self.top_field_first
            };
            frame.repeat_first_field = !is_field && !frame.progressive && self.repeat_first_field;
            frame.colour = self.stream_colour;
            frame.chroma_siting = self.chroma_siting;
            frame.sar = self.stream_aspect;
            second = false;
        }

        let mb_rows = if is_field { frame_rows / 2 } else { frame_rows };
        let macroblocks = mb_width * mb_rows;
        if self.concealment_map.len() < macroblocks * 3 {
            self.concealment_map.resize(macroblocks * 3, 0);
        }
        self.concealment_map[..macroblocks * 3].fill(0);

        let cur_ptrs = self.frames[frame_idx].ptrs();
        let fwd_ptrs = match self.coding_type {
            2 => Some(self.frames[self.newer.unwrap_or(frame_idx)].ptrs()),
            3 => self.older.or(self.newer).map(|i| self.frames[i].ptrs()),
            _ => None,
        };
        let bwd_ptrs = if self.coding_type == 3 {
            self.newer.map(|i| self.frames[i].ptrs())
        } else {
            None
        };
        let previous_ptrs = self
            .newer
            .and_then(|n| if n == frame_idx { self.older } else { Some(n) })
            .map(|i| self.frames[i].ptrs());

        let mut p = Mpeg2PictureParams {
            mpeg2: self.mpeg2,
            coding_type: self.coding_type,
            structure: self.structure,
            second_field: second,
            fcode: self.fcode,
            full_pel_forward: self.full_pel_forward,
            full_pel_backward: self.full_pel_backward,
            intra_dc_precision: if self.mpeg2 {
                self.intra_dc_precision
            } else {
                0
            },
            frame_pred_frame_dct: self.frame_pred_frame_dct,
            concealment: self.concealment,
            q_scale_type: self.q_scale_type,
            intra_vlc: self.intra_vlc,
            alternate_scan: self.alternate_scan,
            top_field_first: self.top_field_first,
            chroma: if self.mpeg2 { self.chroma_format } else { 1 },
            mb_width,
            mb_rows,
            vertical_extension: self.vertical_size > 2800,
            data_partitioning: self.data_partitioning,
            intra_q: &self.intra_q,
            non_intra_q: &self.non_intra_q,
            chroma_intra_q: &self.chroma_intra_q,
            chroma_non_intra_q: &self.chroma_non_intra_q,
            current: cur_ptrs,
            forward: fwd_ptrs,
            backward: bwd_ptrs,
            map: &mut self.concealment_map[..macroblocks * 3],
        };

        for &(start, code) in &self.slices {
            self.worker
                .decode_slice(start, code, &self.buffer, self.length, &mut p);
        }
        self.concealed_macroblocks += concealment::conceal(&mut p, previous_ptrs);

        if is_field && !second {
            self.first_field = Some(FirstField {
                frame_idx,
                structure: self.structure,
                coding_type: self.coding_type,
            });
            return;
        }
        self.complete(frame_idx, frame_type, out);
    }

    fn complete(&mut self, frame_idx: usize, coding_type: i32, out: &mut Vec<VideoPicture>) {
        if coding_type == 3 || coding_type == 4 {
            self.emit(frame_idx, out);
            return;
        }
        self.older = self.newer;
        self.newer = Some(frame_idx);
        if self.low_delay {
            self.emit(frame_idx, out);
        }
    }

    fn emit(&mut self, frame_idx: usize, out: &mut Vec<VideoPicture>) {
        self.frames[frame_idx].shown = true;
        let frame = &self.frames[frame_idx];
        let shift_x: u8 = if frame.chroma_width == frame.width {
            0
        } else {
            1
        };
        let shift_y: u8 = if frame.chroma_height == frame.height {
            0
        } else {
            1
        };
        let w = self.horizontal_size.min(frame.width);
        let h = self.vertical_size.min(frame.height);
        if w == 0 || h == 0 {
            return;
        }
        let cw = (w + shift_x as usize) >> shift_x as usize;
        let ch = (h + shift_y as usize) >> shift_y as usize;

        let y = if w == frame.width && h == frame.height {
            frame.y.clone()
        } else {
            crop_plane(&frame.y, frame.width, w, h)
        };
        let (cb, cr) = if cw == frame.chroma_width && ch == frame.chroma_height {
            (frame.cb.clone(), frame.cr.clone())
        } else {
            (
                crop_plane(&frame.cb, frame.chroma_width, cw, ch),
                crop_plane(&frame.cr, frame.chroma_width, cw, ch),
            )
        };

        let (field_order, repeat_first_field) = if frame.progressive {
            (FieldOrder::Progressive, false)
        } else {
            (
                if frame.top_first {
                    FieldOrder::TopFirst
                } else {
                    FieldOrder::BottomFirst
                },
                frame.repeat_first_field,
            )
        };

        let colour = VideoColour {
            primaries: self.track_colour.primaries.or(frame.colour.primaries),
            transfer: self.track_colour.transfer.or(frame.colour.transfer),
            matrix: self.track_colour.matrix.or(frame.colour.matrix),
            full_range: self.track_colour.full_range,
        };

        out.push(VideoPicture {
            planes: PicturePlanes::U8 {
                y,
                cb,
                cr,
                y_stride: w,
                c_stride: cw,
            },
            width: w,
            height: h,
            bit_depth: 8,
            chroma_shift_x: shift_x,
            chroma_shift_y: shift_y,
            is_rgb: false,
            pts_ns: frame.pts_ns,
            duration_ns: (frame.duration_ns > 0).then_some(frame.duration_ns),
            field_order,
            repeat_first_field,
            colour,
            chroma_siting: frame.chroma_siting,
            sar: self.track_aspect.or(frame.sar),
        });
    }

    fn frame_duration_ns(&self, field: bool) -> i64 {
        if self.frame_rate_code == 0 || self.frame_rate_code >= FRAME_PERIOD_NS.len() {
            return 0;
        }
        let mut period = FRAME_PERIOD_NS[self.frame_rate_code];
        if self.mpeg2 && self.frame_rate_extension != (0, 0) {
            period = period * (self.frame_rate_extension.1 as i64 + 1)
                / (self.frame_rate_extension.0 as i64 + 1);
        }
        if !self.mpeg2 || field || !self.repeat_first_field {
            return period;
        }
        if self.progressive_sequence {
            period * if self.top_field_first { 3 } else { 2 }
        } else {
            period * 3 / 2
        }
    }

    fn ensure_frames(&mut self, width: usize, height: usize) {
        let chroma = if self.mpeg2 { self.chroma_format } else { 1 };
        let cw = if chroma == 3 { width } else { width >> 1 };
        let ch = if chroma == 1 { height >> 1 } else { height };
        if let Some(f) = self.frames.first()
            && f.width == width
            && f.height == height
            && f.chroma_width == cw
            && f.chroma_height == ch
        {
            return;
        }
        self.frames = (0..3)
            .map(|_| Mpeg2Frame::new(width, height, chroma))
            .collect();
        self.older = None;
        self.newer = None;
        self.first_field = None;
    }

    fn update_aspect(&mut self) {
        if self.mpeg2 {
            let w = (if self.display_width > 0 {
                self.display_width
            } else {
                self.horizontal_size
            }) as u64;
            let h = (if self.display_height > 0 {
                self.display_height
            } else {
                self.vertical_size
            }) as u64;
            match self.aspect_code {
                1 => self.stream_aspect = None,
                2 => self.stream_aspect = reduced_sar(4 * h, 3 * w),
                3 => self.stream_aspect = reduced_sar(16 * h, 9 * w),
                4 => self.stream_aspect = reduced_sar(221 * h, 100 * w),
                _ => {}
            }
        } else if self.aspect_code > 0 && self.aspect_code < MPEG1_PEL_ASPECT.len() {
            self.stream_aspect = reduced_sar(10000, MPEG1_PEL_ASPECT[self.aspect_code]);
        }
    }
}

impl VideoDecoder for Mpeg2VideoDecoder {
    fn width(&self) -> usize {
        if self.horizontal_size > 0 {
            self.horizontal_size
        } else {
            self.track_width
        }
    }

    fn height(&self) -> usize {
        if self.vertical_size > 0 {
            self.vertical_size
        } else {
            self.track_height
        }
    }

    fn decode(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        _dts_ns: Option<i64>,
        _keyframe: bool,
    ) -> Vec<VideoPicture> {
        self.parse(packet, pts_ns, false, false)
    }

    fn flush(&mut self) -> Vec<VideoPicture> {
        let mut out = Vec::new();
        if let Some(first) = self.first_field.take() {
            self.complete(first.frame_idx, first.coding_type, &mut out);
        }
        if let Some(frame_idx) = self.newer
            && !self.frames[frame_idx].shown
        {
            self.emit(frame_idx, &mut out);
        }
        out
    }

    fn reset(&mut self) {
        self.older = None;
        self.newer = None;
        self.first_field = None;
        self.skipped_first_field = None;
        for frame in &mut self.frames {
            frame.shown = true;
        }
    }
}

fn crop_plane(src: &[u8], src_stride: usize, w: usize, h: usize) -> Vec<u8> {
    let mut out = vec![0u8; w * h];
    for r in 0..h {
        let s = r * src_stride;
        let d = r * w;
        out[d..d + w].copy_from_slice(&src[s..s + w]);
    }
    out
}

pub(crate) fn reduced_sar(h: u64, v: u64) -> Option<(u32, u32)> {
    if h == 0 || v == 0 || h == v {
        return None;
    }
    let mut a = h;
    let mut b = v;
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    let g = a.max(1);
    let rh = u32::try_from(h / g).ok()?;
    let rv = u32::try_from(v / g).ok()?;
    Some((rh, rv))
}

#[cfg(test)]
mod tests {
    use super::Mpeg2VideoDecoder;
    use crate::decoders::video::{ChromaSiting, FieldOrder, PicturePlanes, VideoDecoder};
    use crate::types::{Track, TrackKind};

    struct BitWriter(Vec<u8>, u32, u8);
    impl BitWriter {
        fn new() -> Self {
            Self(Vec::new(), 0, 0)
        }
        fn write(&mut self, val: u32, bits: u8) {
            for i in (0..bits).rev() {
                self.1 = (self.1 << 1) | ((val >> i) & 1);
                self.2 += 1;
                if self.2 == 8 {
                    self.0.push(self.1 as u8);
                    self.1 = 0;
                    self.2 = 0;
                }
            }
        }
        fn align(&mut self) {
            if self.2 > 0 {
                let rem = 8 - self.2;
                self.write(0, rem);
            }
        }
        fn start_code(&mut self, code: u8) {
            self.align();
            self.0.extend_from_slice(&[0, 0, 1, code]);
        }
    }

    #[test]
    fn mpeg1_intra_frame_reorders_and_flushes() {
        let mut bw = BitWriter::new();
        // Sequence header: 16x16, SAR=1 (1:1), fps=3 (25fps), bitrate, marker, vbv, constrained, 0 matrices.
        bw.start_code(0xB3);
        bw.write(16, 12);
        bw.write(16, 12);
        bw.write(1, 4);
        bw.write(3, 4);
        bw.write(0x3FFFF, 18);
        bw.write(1, 1);
        bw.write(10, 10);
        bw.write(0, 1);
        bw.write(0, 1);
        bw.write(0, 1);
        // Picture header: temp_ref=0, I-frame (1), vbv_delay=0xFFFF, extra_bit=0.
        bw.start_code(0x00);
        bw.write(0, 10);
        bw.write(1, 3);
        bw.write(0xFFFF, 16);
        bw.write(0, 1);
        // Slice 1: qscale=8, extra=0, mb_addr_inc=1 ('1'), mb_type_I=('1'), 6 intra blocks DC diff=0 + EOB ('10').
        bw.start_code(0x01);
        bw.write(8, 5);
        bw.write(0, 1);
        bw.write(1, 1); // inc=1
        bw.write(1, 1); // mb_intra
        for b in 0..6 {
            if b < 4 {
                bw.write(0b100, 3); // dc_size_luma = 0
            } else {
                bw.write(0b00, 2); // dc_size_chroma = 0
            }
            bw.write(0b10, 2); // EOB
        }
        bw.align();

        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_MPEG1".to_string(),
            width: 16,
            height: 16,
            ..Default::default()
        };
        let mut dec = Mpeg2VideoDecoder::new(&track).expect("mpeg1 init");
        // Low-delay is false for MPEG-1, so I-frame is buffered until next I/P or flush.
        assert!(dec.decode(&bw.0, 40_000_000, None, true).is_empty());
        assert_eq!(dec.width(), 16);
        assert_eq!(dec.height(), 16);
        let flushed = dec.flush();
        assert_eq!(flushed.len(), 1);
        let pic = &flushed[0];
        assert_eq!(pic.pts_ns, 40_000_000);
        assert_eq!(pic.duration_ns, Some(40_000_000));
        assert_eq!(pic.field_order, FieldOrder::Progressive);
        assert_eq!(pic.chroma_siting, ChromaSiting::Center);
        match &pic.planes {
            PicturePlanes::U8 {
                y,
                cb,
                cr,
                y_stride,
                c_stride,
            } => {
                assert_eq!(*y_stride, 16);
                assert_eq!(*c_stride, 8);
                assert_eq!(y.len(), 256);
                assert_eq!(cb.len(), 64);
                assert_eq!(cr.len(), 64);
                // DC predictor starts at 128; mid-grey Y=128, Cb=128, Cr=128 (or +/-1 rounding).
                assert!((y[0] as i32 - 128).abs() <= 1);
                assert!((cb[0] as i32 - 128).abs() <= 1);
                assert!((cr[0] as i32 - 128).abs() <= 1);
            }
            _ => panic!("expected U8 planes"),
        }
    }
}
