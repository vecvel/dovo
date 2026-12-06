//! Top-level VC-1 / WMV3 decoder implementing the `VideoDecoder` trait.
//!
//! Covers WMV3 / WMVP (Simple/Main profile, `STRUCT_C` in codec private data), WVC1 / WMVA
//! (Advanced profile, start-code delimited) and WMVP / WVP2 Windows Media Image sprite streams.
//!
//! Pictures leave in presentation order: anchors (I / P / skipped) are held until the next
//! anchor arrives; B and BI pictures go out immediately.

use super::bits::Vc1PacketBuffer;
use super::context::{Vc1Context, Vc1FrameCoding, Vc1PictureType};
use super::headers::{Vc1Sequence, Vc1StartCode};
use super::picture::{Vc1Intensity, Vc1Picture, Vc1TimestampQueue};
use super::sprites::Vc1Sprites;
use crate::decoders::video::{
    ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoDecoder, VideoPicture,
};
use crate::types::Track;
use std::sync::Arc;

/// A decoded anchor (I, P or skipped picture), shared by the pictures predicting from it, and its
/// intensity compensation as a reference: pictures that predict from it later compose onto it.
struct Vc1Anchor {
    pic: Arc<Vc1Picture>,
    ic: Vc1Intensity,
}

pub struct Vc1Decoder {
    ctx: Vc1Context,
    advanced: bool,
    sprite_mode: bool,
    pub width: usize,
    pub height: usize,
    have_sequence: bool,
    need_keyframe: bool,
    timestamps: Vc1TimestampQueue,
    frame_duration_ns: Option<i64>,

    // Anchors: the newest, the one before it (forward reference of B pictures), and the newest
    // again until a later anchor releases it for output.
    last_anchor: Option<Vc1Anchor>,
    prev_anchor: Option<Vc1Anchor>,
    held_anchor: Option<Arc<Vc1Picture>>,
    spare_pictures: Vec<Vc1Picture>,

    // Sprite state
    sprite_cur: Option<Vc1Picture>,
    sprite_prev: Option<Vc1Picture>,
}

impl Vc1Decoder {
    /// Constructs from a media `Track` for `V_VC1` or VFW FourCC WMV3 / WMVP / WVC1 / WMVA / WVP2.
    pub fn from_track(track: &Track) -> Option<Self> {
        let codec = track.codec_id.as_str();
        let extra = track.codec_private.as_deref().unwrap_or(&[]);
        let (advanced, sprite, private, w, h) = match codec {
            "V_VC1" => {
                let w = if track.width > 0 { track.width as usize } else { 0 };
                let h = if track.height > 0 { track.height.unsigned_abs() as usize } else { 0 };
                (true, false, extra, w, h)
            }
            "V_MS/VFW/FOURCC" => {
                if extra.len() < 40 {
                    return None;
                }
                let fourcc = &extra[16..20];
                let (adv, spr) = match fourcc {
                    b"WMV3" => (false, false),
                    b"WMVP" => (false, true),
                    b"WVC1" | b"WMVA" => (true, false),
                    b"WVP2" => (true, true),
                    _ => return None,
                };
                let bw = i32::from_le_bytes([extra[4], extra[5], extra[6], extra[7]]);
                let bh = i32::from_le_bytes([extra[8], extra[9], extra[10], extra[11]]);
                let w = if bw > 0 { bw as usize } else if track.width > 0 { track.width as usize } else { 0 };
                let h = if bh != 0 { bh.unsigned_abs() as usize } else if track.height > 0 { track.height.unsigned_abs() as usize } else { 0 };
                (adv, spr, &extra[40..], w, h)
            }
            _ => return None,
        };
        Self::new(advanced, sprite, private, w, h, track.default_duration_ns)
    }

    pub fn new(
        advanced: bool,
        sprite: bool,
        extra_data: &[u8],
        width: usize,
        height: usize,
        frame_duration_ns: Option<i64>,
    ) -> Option<Self> {
        if width > 8192 || height > 8192 {
            return None;
        }
        let mut dec = Self {
            ctx: Vc1Context::new(),
            advanced,
            sprite_mode: sprite,
            width,
            height,
            have_sequence: false,
            need_keyframe: true,
            timestamps: Vc1TimestampQueue::default(),
            frame_duration_ns,
            last_anchor: None,
            prev_anchor: None,
            held_anchor: None,
            spare_pictures: Vec::new(),
            sprite_cur: None,
            sprite_prev: None,
        };
        if advanced {
            if !extra_data.is_empty() {
                dec.process_data(extra_data, 0, true, &mut Vec::new());
            }
            if sprite && (!dec.have_sequence || width == 0 || height == 0) {
                return None;
            }
        } else {
            if extra_data.len() < 4 || width == 0 || height == 0 {
                return None;
            }
            let mut buf = Vc1PacketBuffer::new();
            buf.load(extra_data);
            let mut reader = buf.reader();
            let seq = Vc1Sequence::parse_simple_main(&mut reader, width, height)?;
            if seq.res_sprite != sprite {
                return None;
            }
            dec.ctx.seq = seq;
            dec.ctx.configure(dec.ctx.seq.coded_width, dec.ctx.seq.coded_height);
            dec.have_sequence = true;
        }
        if sprite {
            let sw = dec.ctx.seq.coded_width;
            let sh = dec.ctx.seq.coded_height;
            if sw == 0
                || sh == 0
                || sw & 1 != 0
                || sh & 1 != 0
                || sw > (1 << 14)
                || sh > (1 << 14)
                || width > (1 << 14)
                || height > (1 << 14)
            {
                return None;
            }
        }
        Some(dec)
    }

    // ── Reference-picture pool ─────────────────────────────────────────────

    fn new_picture(&mut self) -> Vc1Picture {
        let w = self.ctx.mb_width;
        let h = self.ctx.mb_height_frame;
        let pic_w = w * 16;
        let pic_h = h * 16;
        let mut pic = if let Some(idx) = self
            .spare_pictures
            .iter()
            .position(|p| p.mb_width == w && p.mb_height == h)
        {
            self.spare_pictures.remove(idx)
        } else {
            Vc1Picture::new(pic_w, pic_h, w, h)
        };
        pic.coded_width = self.ctx.width;
        pic.coded_height = self.ctx.height;
        pic.repeat_frames = self.ctx.rptfrm;
        pic.repeat_field = self.ctx.rff;
        pic.pan_scan = self.ctx.pan_scan.clone();
        pic
    }

    fn recycle(&mut self, pic: Vc1Picture) {
        if self.spare_pictures.len() < 4 {
            self.spare_pictures.push(pic);
        }
    }

    /// Recycles `pic` once nothing else holds it.
    fn release(&mut self, pic: Arc<Vc1Picture>) {
        if let Ok(p) = Arc::try_unwrap(pic) {
            self.recycle(p);
        }
    }

    fn usable(&self, anchor: &Option<Vc1Anchor>) -> bool {
        anchor
            .as_ref()
            .is_some_and(|a| a.pic.mb_width == self.ctx.mb_width && a.pic.mb_height == self.ctx.mb_height_frame)
    }

    fn start_field(&mut self) {
        self.ctx.reset_picture_state();
        self.ctx.apply_pending_intensity();
        self.ctx.prepare_reference_maps();
    }

    // ── Simple/Main decode ─────────────────────────────────────────────────

    fn decode_simple_main(&mut self, data: &[u8], pts_ns: i64, out: &mut Vec<VideoPicture>) {
        if !self.have_sequence {
            self.timestamps.drop_exact(pts_ns);
            return;
        }
        self.ctx.bits.load(data);
        if self.sprite_mode {
            self.decode_sprite(pts_ns, out, |ctx| ctx.parse_simple_main_header());
            return;
        }
        if data.len() <= 2 {
            self.repeat_anchor(pts_ns, out);
            return;
        }
        if !self.ctx.parse_simple_main_header() {
            self.timestamps.drop_exact(pts_ns);
            return;
        }
        self.ctx.rptfrm = 0;
        self.ctx.rff = false;
        self.decode_picture(pts_ns, out, |ctx| {
            if ctx.x8_picture {
                ctx.decode_x8_picture()
            } else {
                ctx.decode_rows(0, ctx.mb_height)
            }
        });
    }

    // ── Advanced decode ────────────────────────────────────────────────────

    fn process_data(&mut self, data: &[u8], pts_ns: i64, headers_only: bool, out: &mut Vec<VideoPicture>) {
        let n = data.len();
        type Unit = (u8, usize, usize);
        let mut units: Vec<Unit> = Vec::new();
        let mut i = 0usize;
        let mut current: Option<(u8, usize)> = None;
        while i + 3 < n {
            if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
                if let Some(c) = current {
                    units.push((c.0, c.1, i));
                }
                current = Some((data[i + 3], i + 4));
                i += 4;
            } else {
                i += 1;
            }
        }
        if let Some(c) = current {
            units.push((c.0, c.1, n));
        }
        if units.is_empty() && !headers_only {
            units = vec![(Vc1StartCode::Frame as u8, 0, n)];
        } else if !units.is_empty() && units[0].1 > 4 && !headers_only && data[0] != 0 {
            units.insert(0, (Vc1StartCode::Frame as u8, 0, units[0].1 - 4));
        }
        let mut frame_units: Vec<Unit> = Vec::new();
        let mut hdr_buf = Vc1PacketBuffer::new();
        for u in &units {
            let slice = &data[u.1..u.2];
            match Vc1StartCode::from_raw(u.0) {
                Some(Vc1StartCode::Sequence) => {
                    hdr_buf.load_unescaped(slice);
                    let mut reader = hdr_buf.reader();
                    if let Some(mut seq) = Vc1Sequence::parse_advanced(&mut reader) {
                        seq.has_entry_point = false;
                        self.ctx.seq = seq;
                        self.have_sequence = true;
                    }
                }
                Some(Vc1StartCode::EntryPoint) => {
                    if !self.have_sequence {
                        continue;
                    }
                    hdr_buf.load_unescaped(slice);
                    let mut reader = hdr_buf.reader();
                    self.ctx.seq.parse_entry_point(&mut reader);
                    if self.ctx.seq.coded_width > 0 && self.ctx.seq.coded_height > 0 {
                        if !self.sprite_mode {
                            self.width = self.ctx.seq.coded_width;
                            self.height = self.ctx.seq.coded_height;
                        }
                        let cw = self.ctx.seq.coded_width;
                        let ch = self.ctx.seq.coded_height;
                        self.ctx.configure(cw, ch);
                    }
                }
                Some(Vc1StartCode::Frame) | Some(Vc1StartCode::Field) | Some(Vc1StartCode::Slice) => {
                    frame_units.push(*u);
                }
                _ => {}
            }
        }
        if headers_only {
            return;
        }
        if frame_units.is_empty() {
            self.timestamps.drop_exact(pts_ns);
            return;
        }
        self.decode_advanced_frame(data, &frame_units, pts_ns, out);
    }

    fn decode_advanced_frame(
        &mut self,
        data: &[u8],
        units: &[(u8, usize, usize)],
        pts_ns: i64,
        out: &mut Vec<VideoPicture>,
    ) {
        if !self.have_sequence {
            self.timestamps.drop_exact(pts_ns);
            return;
        }
        if self.ctx.mb_width == 0 {
            if !self.sprite_mode {
                self.width = self.ctx.seq.coded_width;
                self.height = self.ctx.seq.coded_height;
            }
            let cw = self.ctx.seq.coded_width;
            let ch = self.ctx.seq.coded_height;
            self.ctx.configure(cw, ch);
        }
        let mut first: Vec<(u8, usize, usize)> = Vec::new();
        let mut second: Vec<(u8, usize, usize)> = Vec::new();
        for &u in units {
            if u.0 == Vc1StartCode::Field as u8 {
                second.push(u);
                continue;
            }
            if second.is_empty() {
                first.push(u);
            } else {
                second.push(u);
            }
        }
        let Some(&head) = first.first() else {
            self.timestamps.drop_exact(pts_ns);
            return;
        };
        if head.0 != Vc1StartCode::Frame as u8 {
            self.timestamps.drop_exact(pts_ns);
            return;
        }
        self.ctx.bits.load_unescaped(&data[head.1..head.2]);
        if self.sprite_mode {
            self.decode_sprite(pts_ns, out, |ctx| {
                ctx.parse_advanced_header(false) && ctx.fcm != Vc1FrameCoding::Field
            });
            return;
        }
        if !self.ctx.parse_advanced_header(false) {
            self.timestamps.drop_exact(pts_ns);
            return;
        }
        if self.ctx.skipped_picture {
            self.repeat_anchor(pts_ns, out);
            return;
        }
        self.decode_picture(pts_ns, out, |ctx| {
            if !Self::decode_slices_static(data, &first, ctx) {
                return false;
            }
            if ctx.field_mode() {
                ctx.finish_picture();
                let Some(&field_head) = second.first() else {
                    return false;
                };
                ctx.bits.load_unescaped(&data[field_head.1..field_head.2]);
                if !ctx.parse_advanced_header(true) {
                    return false;
                }
                ctx.reset_picture_state();
                ctx.apply_pending_intensity();
                ctx.prepare_reference_maps();
                Self::decode_slices_static(data, &second, ctx)
            } else {
                true
            }
        });
    }

    fn decode_slices_static(
        data: &[u8],
        units: &[(u8, usize, usize)],
        ctx: &mut Vc1Context,
    ) -> bool {
        let mut bounds: Vec<(usize, usize)> = vec![(0, 0)];
        for (k, &u) in units.iter().enumerate() {
            if k == 0 || u.0 != Vc1StartCode::Slice as u8 {
                continue;
            }
            if u.2 - u.1 < 2 {
                continue;
            }
            let address = ((data[u.1] as usize) << 1) | ((data[u.1 + 1] as usize) >> 7);
            let row = if ctx.field_mode() {
                address % ctx.mb_height
            } else {
                address
            };
            if row <= bounds.last().unwrap().0 || row >= ctx.mb_height {
                continue;
            }
            bounds.push((row, k));
        }
        let mut ok = true;
        for (bi, &(row, unit_idx)) in bounds.iter().enumerate() {
            let end_row = bounds.get(bi + 1).map_or(ctx.mb_height, |b| b.0);
            if unit_idx != 0 {
                let u = units[unit_idx];
                ctx.bits.load_unescaped(&data[u.1..u.2]);
                ctx.bits.bit_offset = 9;
                if ctx.bits.flag() && !ctx.parse_repeated_header() {
                    ok = false;
                    continue;
                }
                ctx.esc3_level_length = 0;
                ctx.esc3_run_length = 0;
            }
            if !ctx.decode_rows(row, end_row) {
                ok = false;
            }
        }
        ok
    }

    // ── Picture lifecycle ──────────────────────────────────────────────────

    fn decode_picture<F>(&mut self, pts_ns: i64, out: &mut Vec<VideoPicture>, body: F)
    where
        F: FnOnce(&mut Vc1Context) -> bool,
    {
        let is_b = self.ctx.pict_type == Vc1PictureType::B;
        let intra = self.ctx.pict_type == Vc1PictureType::I || self.ctx.is_bi;
        if self.need_keyframe {
            if !intra || is_b {
                self.timestamps.drop_exact(pts_ns);
                return;
            }
            self.need_keyframe = false;
        }
        let last_ok = self.usable(&self.last_anchor);
        let prev_ok = self.usable(&self.prev_anchor);
        // The forward reference: the anchor before the newest for B pictures, else the newest.
        let fwd_is_prev = is_b && !self.ctx.is_bi && self.prev_anchor.is_some();
        if is_b && !self.ctx.is_bi {
            if !(prev_ok || self.ctx.fcm == Vc1FrameCoding::Field) || !last_ok {
                self.timestamps.drop_exact(pts_ns);
                return;
            }
            let bwd = self.last_anchor.as_ref().expect("checked usable");
            self.ctx.bwd = Some(Arc::clone(&bwd.pic));
            self.ctx.bwd_ic = bwd.ic;
        } else {
            if self.ctx.pict_type == Vc1PictureType::P && !last_ok {
                self.timestamps.drop_exact(pts_ns);
                return;
            }
            self.ctx.bwd = None;
        }
        let fwd = if fwd_is_prev { &self.prev_anchor } else { &self.last_anchor };
        self.ctx.fwd = fwd.as_ref().map(|a| Arc::clone(&a.pic));
        self.ctx.fwd_ic = fwd.as_ref().map_or_else(Vc1Intensity::default, |a| a.ic);
        self.ctx.cur_ic = Vc1Intensity::default();
        let mut picture = self.new_picture();
        picture.pic_type = self.ctx.pict_type;
        picture.fcm = self.ctx.fcm;
        picture.range_reduced = self.ctx.rangeredfrm;
        picture.range_map_y = self.ctx.seq.range_map_y;
        picture.range_map_uv = self.ctx.seq.range_map_uv;
        picture.multires = if self.ctx.seq.multires {
            self.ctx.multires_scale
        } else {
            0
        };
        if intra {
            picture.clear_direct();
        }
        self.ctx.cur = picture;
        self.start_field();
        let complete = body(&mut self.ctx);
        self.ctx.finish_picture();
        // Intensity compensation signalled against the forward reference stays with that anchor:
        // the B pictures that follow predict from it through the same remapping.
        if self.ctx.fwd.take().is_some() {
            let slot = if fwd_is_prev { &mut self.prev_anchor } else { &mut self.last_anchor };
            if let Some(anchor) = slot {
                anchor.ic = self.ctx.fwd_ic;
            }
        }
        self.ctx.bwd = None;
        let picture = std::mem::replace(&mut self.ctx.cur, Vc1Picture::new(0, 0, 0, 0));
        if !complete {
            // A damaged picture is not shown. A damaged anchor also leaves nothing to predict
            // from: decoding resumes at the next intra picture, with no anchor from before it, as
            // after a seek. (B pictures are never references.)
            self.timestamps.drop_exact(pts_ns);
            self.recycle(picture);
            if !is_b {
                self.need_keyframe = true;
                for anchor in [self.last_anchor.take(), self.prev_anchor.take()].into_iter().flatten() {
                    self.release(anchor.pic);
                }
            }
        } else if is_b {
            let pts = self.timestamps.pop_min();
            if let Some(vp) = self.render_picture(&picture, pts, None) {
                out.push(vp);
            }
            self.recycle(picture);
        } else {
            let ic = self.ctx.cur_ic;
            self.push_anchor(picture, ic, out);
        }
    }

    fn push_anchor(&mut self, picture: Vc1Picture, ic: Vc1Intensity, out: &mut Vec<VideoPicture>) {
        if let Some(held) = self.held_anchor.take() {
            let held_pts = self.timestamps.pop_min();
            if let Some(vp) = self.render_picture(&held, held_pts, None) {
                out.push(vp);
            }
            self.release(held);
        }
        let picture = Arc::new(picture);
        let dropped = self.prev_anchor.take();
        self.prev_anchor = self.last_anchor.take();
        self.last_anchor = Some(Vc1Anchor { pic: Arc::clone(&picture), ic });
        self.held_anchor = Some(picture);
        if let Some(anchor) = dropped {
            self.release(anchor.pic);
        }
    }

    /// A skipped picture: the last anchor again. With no anchor, or one of another size (a new
    /// entry point changed the coded size), there is nothing to repeat, and like a predicted
    /// picture the skip waits for the next intra picture.
    fn repeat_anchor(&mut self, pts_ns: i64, out: &mut Vec<VideoPicture>) {
        if !self.usable(&self.last_anchor) {
            self.timestamps.drop_exact(pts_ns);
            return;
        }
        let Some((anchor, ic)) = self.last_anchor.as_ref().map(|a| (Arc::clone(&a.pic), a.ic)) else {
            return;
        };
        let mut picture = self.new_picture();
        picture.copy_as_skipped(&anchor, &ic);
        picture.repeat_frames = self.ctx.rptfrm;
        picture.repeat_field = self.ctx.rff;
        drop(anchor);
        self.push_anchor(picture, Vc1Intensity::default(), out);
    }

    // ── Sprites ────────────────────────────────────────────────────────────

    fn decode_sprite<F>(&mut self, pts_ns: i64, out: &mut Vec<VideoPicture>, parse_header: F)
    where
        F: FnOnce(&mut Vc1Context) -> bool,
    {
        let new_sprite = !self.ctx.bits.flag();
        let mut two_sprites = self.ctx.bits.flag();
        if new_sprite {
            if !parse_header(&mut self.ctx)
                || self.ctx.pict_type != Vc1PictureType::I
                || self.ctx.is_bi
            {
                self.timestamps.drop_exact(pts_ns);
                return;
            }
            let mut picture = self.new_picture();
            picture.pic_type = Vc1PictureType::I;
            picture.fcm = self.ctx.fcm;
            picture.clear_direct();
            self.ctx.fwd = None;
            self.ctx.bwd = None;
            self.ctx.cur = picture;
            self.ctx.cur_ic = Vc1Intensity::default();
            self.start_field();
            let complete = if self.ctx.x8_picture {
                self.ctx.decode_x8_picture()
            } else {
                self.ctx.decode_rows(0, self.ctx.mb_height)
            };
            self.ctx.finish_picture();
            let picture = std::mem::replace(&mut self.ctx.cur, Vc1Picture::new(0, 0, 0, 0));
            if !complete {
                self.timestamps.drop_exact(pts_ns);
                self.recycle(picture);
                return;
            }
            let dropped = self.sprite_prev.take();
            self.sprite_prev = self.sprite_cur.take();
            self.sprite_cur = Some(picture);
            if let Some(p) = dropped {
                self.recycle(p);
            }
        }
        let Some(ref current) = self.sprite_cur else {
            self.timestamps.drop_exact(pts_ns);
            return;
        };
        let transforms = {
            let mut r = self.ctx.bits.reader();
            let t = Vc1Sprites::parse(&mut r, two_sprites);
            self.ctx.bits.bit_offset = r.bits_read() as isize;
            t
        };
        let Some(transforms) = transforms else {
            self.timestamps.drop_exact(pts_ns);
            return;
        };
        if two_sprites && self.sprite_prev.is_none() {
            two_sprites = false;
        }
        let frames: Vec<&super::picture::Vc1Frame> = if two_sprites {
            vec![&current.frame, &self.sprite_prev.as_ref().unwrap().frame]
        } else {
            vec![&current.frame]
        };
        let sw = self.ctx.seq.coded_width;
        let sh = self.ctx.seq.coded_height;
        let dw = (self.width + 15) & !15;
        let dh = (self.height + 15) & !15;
        let mut out_frame = super::picture::Vc1Frame::new(dw, dh);
        Vc1Sprites::draw(
            &mut out_frame,
            self.width,
            self.height,
            &frames,
            sw,
            sh,
            &transforms[..frames.len()],
        );
        let pts = self.timestamps.pop_min();
        if let Some(vp) = self.frame_to_video_picture(
            &out_frame,
            self.width,
            self.height,
            pts,
            None,
            None,
            None,
        ) {
            out.push(vp);
        }
    }

    // ── Output rendering ───────────────────────────────────────────────────

    fn frame_duration(&self) -> Option<i64> {
        if let Some(d) = self.frame_duration_ns {
            return Some(d);
        }
        if let Some(rate) = self.ctx.seq.frame_rate
            && rate.0 > 0
        {
            return Some(rate.1 as i64 * 1_000_000_000 / rate.0 as i64);
        }
        None
    }

    fn render_picture(
        &self,
        picture: &Vc1Picture,
        pts: i64,
        dur_override: Option<Option<i64>>,
    ) -> Option<VideoPicture> {
        let luma_map: Option<Vec<u8>> = if picture.range_reduced {
            Some(
                (0..256)
                    .map(|i| (((i - 128) << 1) + 128).clamp(0, 255) as u8)
                    .collect(),
            )
        } else {
            picture.range_map_y.map(|y| {
                (0..256)
                    .map(|i| ((((i - 128) * (y + 9) + 4) >> 3) + 128).clamp(0, 255) as u8)
                    .collect()
            })
        };
        let chroma_map: Option<Vec<u8>> = if picture.range_reduced {
            luma_map.clone()
        } else {
            picture.range_map_uv.map(|uv| {
                (0..256)
                    .map(|i| ((((i - 128) * (uv + 9) + 4) >> 3) + 128).clamp(0, 255) as u8)
                    .collect()
            })
        };
        let out_w = if picture.multires == 0 && picture.coded_width > 0 {
            picture.coded_width
        } else {
            self.width
        };
        let out_h = if picture.multires == 0 && picture.coded_height > 0 {
            picture.coded_height
        } else {
            self.height
        };
        let mut upsampled;
        let frame = if picture.multires != 0 {
            upsampled = super::picture::Vc1Frame::new((self.width + 15) & !15, (self.height + 15) & !15);
            upsampled.upsample_from(&picture.frame, picture.multires & 1 != 0, picture.multires & 2 != 0);
            &upsampled
        } else {
            &picture.frame
        };
        let mut vp = self.frame_to_video_picture(
            frame,
            out_w,
            out_h,
            pts,
            luma_map.as_deref(),
            chroma_map.as_deref(),
            dur_override,
        )?;
        vp.field_order = if picture.fcm == Vc1FrameCoding::Progressive {
            FieldOrder::Progressive
        } else if picture.tff {
            FieldOrder::TopFirst
        } else {
            FieldOrder::BottomFirst
        };
        vp.repeat_first_field = picture.repeat_field;
        if let Some(d) = vp.duration_ns {
            if picture.repeat_frames > 0 {
                vp.duration_ns = Some(d * (1 + picture.repeat_frames as i64));
            } else if picture.repeat_field {
                vp.duration_ns = Some(d + d / 2);
            }
        }
        Some(vp)
    }

    #[allow(clippy::too_many_arguments)]
    fn frame_to_video_picture(
        &self,
        frame: &super::picture::Vc1Frame,
        out_w: usize,
        out_h: usize,
        pts: i64,
        luma_map: Option<&[u8]>,
        chroma_map: Option<&[u8]>,
        dur_override: Option<Option<i64>>,
    ) -> Option<VideoPicture> {
        let yw = out_w.min(frame.y.width);
        let yh = out_h.min(frame.y.height);
        let cw = ((out_w + 1) >> 1).min(frame.cb.width);
        let ch = ((out_h + 1) >> 1).min(frame.cb.height);
        let y_stride = yw;
        let c_stride = cw;
        let mut y = vec![0u8; y_stride * yh];
        let mut cb = vec![0u8; c_stride * ch];
        let mut cr = vec![0u8; c_stride * ch];
        for row in 0..yh {
            let src_off = frame.y.origin + row * frame.y.stride;
            let dst_off = row * y_stride;
            for col in 0..yw {
                let s = frame.y.storage[src_off + col];
                y[dst_off + col] = luma_map.map_or(s, |m| m[s as usize]);
            }
        }
        for (dst, src_plane) in [(&mut cb, &frame.cb), (&mut cr, &frame.cr)] {
            for row in 0..ch {
                let src_off = src_plane.origin + row * src_plane.stride;
                let dst_off = row * c_stride;
                for col in 0..cw {
                    let s = src_plane.storage[src_off + col];
                    dst[dst_off + col] = chroma_map.map_or(s, |m| m[s as usize]);
                }
            }
        }
        let duration_ns = dur_override.unwrap_or_else(|| self.frame_duration());
        Some(VideoPicture {
            planes: PicturePlanes::U8 {
                y,
                cb,
                cr,
                y_stride,
                c_stride,
            },
            width: out_w,
            height: out_h,
            bit_depth: 8,
            chroma_shift_x: 1,
            chroma_shift_y: 1,
            is_rgb: false,
            pts_ns: pts,
            duration_ns,
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour: VideoColour {
                primaries: None,
                transfer: None,
                matrix: self.ctx.seq.colour_matrix,
                full_range: false,
            },
            chroma_siting: ChromaSiting::Left,
            sar: self.ctx.seq.aspect_ratio,
        })
    }
}

// ── VideoDecoder trait impl ────────────────────────────────────────────────────

impl VideoDecoder for Vc1Decoder {
    fn width(&self) -> usize {
        self.width
    }

    fn height(&self) -> usize {
        self.height
    }

    fn decode(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        _dts_ns: Option<i64>,
        _keyframe: bool,
    ) -> Vec<VideoPicture> {
        self.timestamps.push(pts_ns);
        let mut out = Vec::new();
        if packet.is_empty() {
            self.timestamps.drop_exact(pts_ns);
        } else if self.advanced {
            self.process_data(packet, pts_ns, false, &mut out);
        } else {
            self.decode_simple_main(packet, pts_ns, &mut out);
        }
        out
    }

    fn flush(&mut self) -> Vec<VideoPicture> {
        let mut out = Vec::new();
        if let Some(held) = self.held_anchor.take() {
            let pts = self.timestamps.pop_min();
            if let Some(vp) = self.render_picture(&held, pts, None) {
                out.push(vp);
            }
            self.release(held);
        }
        out
    }

    fn reset(&mut self) {
        self.last_anchor = None;
        self.prev_anchor = None;
        self.held_anchor = None;
        self.sprite_cur = None;
        self.sprite_prev = None;
        self.ctx.pending_intensity.clear();
        self.ctx.fwd = None;
        self.ctx.bwd = None;
        self.ctx.cur_ic = Vc1Intensity::default();
        self.ctx.cur = Vc1Picture::new(0, 0, 0, 0);
        self.timestamps.clear();
        self.need_keyframe = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bit_reader_decode_012_210() {
        let mut buf = Vc1PacketBuffer::new();
        // 0 -> 0, 10 -> 1, 11 -> 2 | 1 -> 0, 01 -> 1, 00 -> 2 => 0b0_10_11_1_01_00 = 0x5d, 0x00
        buf.load(&[0b0101_1101, 0b0000_0000]);
        assert_eq!(buf.decode012(), 0);
        assert_eq!(buf.decode012(), 1);
        assert_eq!(buf.decode012(), 2);
        assert_eq!(buf.decode210(), 0);
        assert_eq!(buf.decode210(), 1);
        assert_eq!(buf.decode210(), 2);
    }

    /// Fuzz finding: a skipped picture after an entry point changed the coded size copied the
    /// old-size anchor into a picture of the new size.
    #[test]
    fn skipped_picture_after_a_size_change_repeats_nothing() {
        let mut dec = Vc1Decoder::new(true, false, &[], 64, 64, None).unwrap();
        dec.ctx.configure(64, 64);
        let old = Vc1Picture::new(48, 64, 3, 4);
        dec.last_anchor = Some(Vc1Anchor { pic: Arc::new(old), ic: Vc1Intensity::default() });
        let mut out = Vec::new();
        dec.repeat_anchor(0, &mut out);
        assert!(out.is_empty() && dec.held_anchor.is_none());
        // At the anchor's own size the skip repeats it.
        dec.ctx.configure(48, 64);
        dec.repeat_anchor(40_000_000, &mut out);
        assert!(dec.held_anchor.as_ref().is_some_and(|p| p.mb_width == 3));
    }

    #[test]
    fn reject_oversized_dimensions() {
        assert!(Vc1Decoder::new(true, false, &[], 8193, 144, None).is_none());
        assert!(Vc1Decoder::new(false, false, &[0, 0, 0, 0], 0, 144, None).is_none());
    }
}
