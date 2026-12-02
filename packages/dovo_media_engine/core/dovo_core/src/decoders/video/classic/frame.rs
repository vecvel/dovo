//! Decoded pictures of the classic, archival, and game video decoders.
//!
//! Each codec reconstructs samples in its own layout (planar Y'CbCr at any subsampling and depth,
//! planar grayscale, planar GBR, packed ARGB, or 15-bit RGB) and converts into the engine's
//! `VideoPicture` representation.

use crate::decoders::video::{
    ChromaSiting, FieldOrder, PicturePlanes, VideoColour, VideoDecoder, VideoPicture,
};

/// Sample layout of a decoded classic video picture.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameLayout {
    /// Y', Cb, Cr (and optional alpha) planes; chroma subsampled by `2^shift_x` horizontally
    /// and `2^shift_y` vertically.
    Yuv { shift_x: u8, shift_y: u8 },
    /// Single luma plane (and optional alpha).
    Gray,
    /// Planar G, B, R (and optional alpha) planes.
    Gbr,
    /// Packed `0xAARRGGBB` pixels in a single buffer.
    Argb,
    /// Packed `0RRRRRGGGGGBBBBB` pixels in `planes16[0]`.
    Rgb15,
}

/// A decoded picture in its codec's native layout.
#[derive(Clone, Debug)]
pub struct DecodedFrame {
    pub layout: FrameLayout,
    pub width: usize,
    pub height: usize,
    /// Bits per sample (8 for packed layouts).
    pub depth: u8,
    pub has_alpha: bool,
    /// Planes of 8-bit planar layouts, each `plane_width(i) * plane_height(i)` tightly packed.
    pub planes8: Vec<Vec<u8>>,
    /// Planes of >8-bit planar layouts, and the single plane of `FrameLayout::Rgb15`.
    pub planes16: Vec<Vec<u16>>,
    /// Packed `0xAARRGGBB` words of `FrameLayout::Argb`.
    pub packed: Vec<u32>,
    /// Field dominance signalled by the bitstream.
    pub field_order: FieldOrder,
    /// Sample aspect ratio signalled by the bitstream (`None` for square or container default).
    pub pixel_aspect: Option<(u32, u32)>,
}

impl DecodedFrame {
    /// Creates an empty frame metadata shell with unallocated planes.
    pub fn new(layout: FrameLayout, width: usize, height: usize, depth: u8, has_alpha: bool) -> Self {
        Self {
            layout,
            width,
            height,
            depth,
            has_alpha,
            planes8: Vec::new(),
            planes16: Vec::new(),
            packed: Vec::new(),
            field_order: FieldOrder::Progressive,
            pixel_aspect: None,
        }
    }

    /// Creates a frame with zeroed planes sized for `layout`, `width`, `height`, `depth`, and `alpha`.
    pub fn blank(layout: FrameLayout, width: usize, height: usize, depth: u8, alpha: bool) -> Self {
        let mut frame = Self::new(layout, width, height, depth, alpha);
        match layout {
            FrameLayout::Argb => {
                frame.packed = vec![0u32; width.saturating_mul(height)];
            }
            FrameLayout::Rgb15 => {
                frame.planes16 = vec![vec![0u16; width.saturating_mul(height)]];
            }
            _ => {
                let count = frame.plane_count();
                for i in 0..count {
                    let n = frame.plane_width(i).saturating_mul(frame.plane_height(i));
                    if depth > 8 {
                        frame.planes16.push(vec![0u16; n]);
                    } else {
                        frame.planes8.push(vec![0u8; n]);
                    }
                }
            }
        }
        frame
    }

    /// Number of planes stored for this layout.
    pub fn plane_count(&self) -> usize {
        match self.layout {
            FrameLayout::Yuv { .. } | FrameLayout::Gbr => {
                if self.has_alpha {
                    4
                } else {
                    3
                }
            }
            FrameLayout::Gray => {
                if self.has_alpha {
                    2
                } else {
                    1
                }
            }
            FrameLayout::Argb | FrameLayout::Rgb15 => 1,
        }
    }

    /// Width in samples of plane `i`.
    pub fn plane_width(&self, i: usize) -> usize {
        if let FrameLayout::Yuv { shift_x, .. } = self.layout
            && (i == 1 || i == 2)
        {
            let step = 1usize << shift_x;
            return self.width.saturating_add(step - 1) >> shift_x;
        }
        self.width
    }

    /// Height in samples of plane `i`.
    pub fn plane_height(&self, i: usize) -> usize {
        if let FrameLayout::Yuv { shift_y, .. } = self.layout
            && (i == 1 || i == 2)
        {
            let step = 1usize << shift_y;
            return self.height.saturating_add(step - 1) >> shift_y;
        }
        self.height
    }

    /// Serializes raw samples plane-by-plane in little-endian byte order.
    pub fn raw_bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        match self.layout {
            FrameLayout::Argb => {
                out.reserve(self.packed.len() * 4);
                for &w in &self.packed {
                    out.extend_from_slice(&w.to_le_bytes());
                }
            }
            _ if self.depth > 8 || self.layout == FrameLayout::Rgb15 => {
                let total: usize = self.planes16.iter().map(|p| p.len() * 2).sum();
                out.reserve(total);
                for plane in &self.planes16 {
                    for &s in plane {
                        out.extend_from_slice(&s.to_le_bytes());
                    }
                }
            }
            _ => {
                let total: usize = self.planes8.iter().map(Vec::len).sum();
                out.reserve(total);
                for plane in &self.planes8 {
                    out.extend_from_slice(plane);
                }
            }
        }
        out
    }

    /// Short human-readable layout description.
    pub fn layout_name(&self) -> String {
        let a = if self.has_alpha { "a" } else { "" };
        match self.layout {
            FrameLayout::Yuv { shift_x, shift_y } => {
                format!("yuv{a} {shift_x},{shift_y} {}-bit", self.depth)
            }
            FrameLayout::Gray => format!("gray{a} {}-bit", self.depth),
            FrameLayout::Gbr => format!("gbr{a} {}-bit", self.depth),
            FrameLayout::Argb => "argb".to_string(),
            FrameLayout::Rgb15 => "rgb15".to_string(),
        }
    }

    /// Converts this frame into a `VideoPicture` matching the display/FFI contract.
    ///
    /// - YUV 4:1:1 is upsampled horizontally to 4:2:2; 4:1:0 is upsampled to 4:2:0; 4:4:0 is
    ///   upsampled vertically to 4:4:4.
    /// - Grayscale becomes 4:2:0 with neutral chroma.
    /// - YUV depths > 8 are output as 10-bit (for 9–10 bit) or 12-bit (for 11–16 bit).
    /// - RGB layouts (`Gbr`, `Argb`, `Rgb15`) are output with `is_rgb: true` and planar G/B/R
    ///   ordering (`y = G, cb = B, cr = R`) as required by `CoreVideoDecoder.swift`.
    pub fn into_video_picture(
        &self,
        pts_ns: i64,
        duration_ns: Option<i64>,
        field_order: FieldOrder,
        sar: Option<(u32, u32)>,
        colour: VideoColour,
    ) -> VideoPicture {
        let resolved_sar = sar.or(self.pixel_aspect);
        match self.layout {
            FrameLayout::Yuv { shift_x, shift_y } => self.to_yuv_picture(
                shift_x,
                shift_y,
                false,
                pts_ns,
                duration_ns,
                field_order,
                resolved_sar,
                colour,
            ),
            FrameLayout::Gray => self.to_yuv_picture(
                1,
                1,
                true,
                pts_ns,
                duration_ns,
                field_order,
                resolved_sar,
                colour,
            ),
            FrameLayout::Gbr | FrameLayout::Argb | FrameLayout::Rgb15 => {
                self.to_rgb_picture(pts_ns, duration_ns, field_order, resolved_sar, colour)
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn to_yuv_picture(
        &self,
        shift_x: u8,
        shift_y: u8,
        gray: bool,
        pts_ns: i64,
        duration_ns: Option<i64>,
        field_order: FieldOrder,
        sar: Option<(u32, u32)>,
        colour: VideoColour,
    ) -> VideoPicture {
        let w = self.width;
        let h = self.height;
        // CoreVideo supports 4:4:4 (0,0), 4:2:2 (1,0), and 4:2:0 (1,1).
        let out_x = shift_x.min(1);
        let out_y = if out_x == 0 { 0 } else { shift_y.min(1) };
        let cw = (w + out_x as usize) >> out_x;
        let ch = (h + out_y as usize) >> out_y;
        let src_w = self.plane_width(1);
        let src_h = self.plane_height(1);

        if self.depth <= 8 {
            let y = self
                .planes8
                .first()
                .cloned()
                .unwrap_or_else(|| vec![0u8; w * h]);
            let cb = resample_chroma_plane(
                if gray { None } else { self.planes8.get(1).map(Vec::as_slice) },
                src_w,
                src_h,
                shift_x,
                shift_y,
                cw,
                ch,
                out_x,
                out_y,
                128u8,
            );
            let cr = resample_chroma_plane(
                if gray { None } else { self.planes8.get(2).map(Vec::as_slice) },
                src_w,
                src_h,
                shift_x,
                shift_y,
                cw,
                ch,
                out_x,
                out_y,
                128u8,
            );
            return VideoPicture {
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
                chroma_shift_x: out_x,
                chroma_shift_y: out_y,
                is_rgb: false,
                pts_ns,
                duration_ns,
                field_order,
                repeat_first_field: false,
                colour,
                chroma_siting: ChromaSiting::Left,
                sar,
            };
        }

        // Deeper YUV samples: normalize to 10-bit (for 9..=10) or 12-bit (for 11..=16)
        // so CoreVideo's 10-bit and 16-bit bi-planar paths keep precision without 16-bit
        // full-to-video chroma-scale underflow.
        let out_depth: u8 = if self.depth <= 10 { 10 } else { 12 };
        let neutral = 1u16 << (out_depth - 1);
        let scale_plane = |plane: &[u16]| -> Vec<u16> {
            match self.depth.cmp(&out_depth) {
                std::cmp::Ordering::Equal => plane.to_vec(),
                std::cmp::Ordering::Greater => {
                    let shift = self.depth - out_depth;
                    plane.iter().map(|&v| v >> shift).collect()
                }
                std::cmp::Ordering::Less => {
                    let shift = out_depth - self.depth;
                    plane.iter().map(|&v| v << shift).collect()
                }
            }
        };

        let y = self
            .planes16
            .first()
            .map(|p| scale_plane(p))
            .unwrap_or_else(|| vec![0u16; w * h]);
        let cb_scaled = (!gray)
            .then(|| self.planes16.get(1).map(|p| scale_plane(p)))
            .flatten();
        let cr_scaled = (!gray)
            .then(|| self.planes16.get(2).map(|p| scale_plane(p)))
            .flatten();
        let cb = resample_chroma_plane(
            cb_scaled.as_deref(),
            src_w,
            src_h,
            shift_x,
            shift_y,
            cw,
            ch,
            out_x,
            out_y,
            neutral,
        );
        let cr = resample_chroma_plane(
            cr_scaled.as_deref(),
            src_w,
            src_h,
            shift_x,
            shift_y,
            cw,
            ch,
            out_x,
            out_y,
            neutral,
        );
        VideoPicture {
            planes: PicturePlanes::U16 {
                y,
                cb,
                cr,
                y_stride: w,
                c_stride: cw,
            },
            width: w,
            height: h,
            bit_depth: out_depth,
            chroma_shift_x: out_x,
            chroma_shift_y: out_y,
            is_rgb: false,
            pts_ns,
            duration_ns,
            field_order,
            repeat_first_field: false,
            colour,
            chroma_siting: ChromaSiting::Left,
            sar,
        }
    }

    fn to_rgb_picture(
        &self,
        pts_ns: i64,
        duration_ns: Option<i64>,
        field_order: FieldOrder,
        sar: Option<(u32, u32)>,
        mut colour: VideoColour,
    ) -> VideoPicture {
        colour.matrix = None;
        let w = self.width;
        let h = self.height;
        let n = w.saturating_mul(h);

        // VideoPicture RGB plane order (confirmed against CoreVideoDecoder.swift):
        // y = G, cb = B, cr = R.
        let (planes, bit_depth) = match self.layout {
            FrameLayout::Gbr if self.depth > 8 => {
                let g = self.planes16.first().cloned().unwrap_or_else(|| vec![0u16; n]);
                let b = self.planes16.get(1).cloned().unwrap_or_else(|| vec![0u16; n]);
                let r = self.planes16.get(2).cloned().unwrap_or_else(|| vec![0u16; n]);
                (
                    PicturePlanes::U16 {
                        y: g,
                        cb: b,
                        cr: r,
                        y_stride: w,
                        c_stride: w,
                    },
                    self.depth.clamp(9, 16),
                )
            }
            FrameLayout::Gbr => {
                let g = self.planes8.first().cloned().unwrap_or_else(|| vec![0u8; n]);
                let b = self.planes8.get(1).cloned().unwrap_or_else(|| vec![0u8; n]);
                let r = self.planes8.get(2).cloned().unwrap_or_else(|| vec![0u8; n]);
                (
                    PicturePlanes::U8 {
                        y: g,
                        cb: b,
                        cr: r,
                        y_stride: w,
                        c_stride: w,
                    },
                    8,
                )
            }
            FrameLayout::Argb => {
                let mut g = vec![0u8; n];
                let mut b = vec![0u8; n];
                let mut r = vec![0u8; n];
                let count = n.min(self.packed.len());
                for i in 0..count {
                    let px = self.packed[i];
                    r[i] = ((px >> 16) & 0xFF) as u8;
                    g[i] = ((px >> 8) & 0xFF) as u8;
                    b[i] = (px & 0xFF) as u8;
                }
                (
                    PicturePlanes::U8 {
                        y: g,
                        cb: b,
                        cr: r,
                        y_stride: w,
                        c_stride: w,
                    },
                    8,
                )
            }
            FrameLayout::Rgb15 => {
                let mut g = vec![0u8; n];
                let mut b = vec![0u8; n];
                let mut r = vec![0u8; n];
                if let Some(src) = self.planes16.first() {
                    let count = n.min(src.len());
                    for i in 0..count {
                        let v = src[i];
                        let r5 = ((v >> 10) & 31) as u8;
                        let g5 = ((v >> 5) & 31) as u8;
                        let b5 = (v & 31) as u8;
                        r[i] = (r5 << 3) | (r5 >> 2);
                        g[i] = (g5 << 3) | (g5 >> 2);
                        b[i] = (b5 << 3) | (b5 >> 2);
                    }
                }
                (
                    PicturePlanes::U8 {
                        y: g,
                        cb: b,
                        cr: r,
                        y_stride: w,
                        c_stride: w,
                    },
                    8,
                )
            }
            FrameLayout::Yuv { .. } | FrameLayout::Gray => unreachable!(),
        };

        VideoPicture {
            planes,
            width: w,
            height: h,
            bit_depth,
            chroma_shift_x: 0,
            chroma_shift_y: 0,
            is_rgb: true,
            pts_ns,
            duration_ns,
            field_order,
            repeat_first_field: false,
            colour,
            chroma_siting: ChromaSiting::Left,
            sar,
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn resample_chroma_plane<T: Copy>(
    plane: Option<&[T]>,
    src_w: usize,
    src_h: usize,
    shift_x: u8,
    shift_y: u8,
    dst_w: usize,
    dst_h: usize,
    out_x: u8,
    out_y: u8,
    neutral: T,
) -> Vec<T> {
    let dst_len = dst_w.saturating_mul(dst_h);
    let Some(plane) = plane else {
        return vec![neutral; dst_len];
    };
    if shift_x == out_x && shift_y == out_y && plane.len() >= dst_len {
        return plane[..dst_len].to_vec();
    }
    if src_w == 0 || src_h == 0 || plane.len() < src_w.saturating_mul(src_h) {
        return vec![neutral; dst_len];
    }
    let dx = shift_x.saturating_sub(out_x);
    let dy = shift_y.saturating_sub(out_y);
    let mut out = vec![neutral; dst_len];
    for y in 0..dst_h {
        let sy = (y >> dy).min(src_h - 1);
        let src_row = &plane[sy * src_w..(sy + 1) * src_w];
        let dst_row = &mut out[y * dst_w..(y + 1) * dst_w];
        for (x, dst_px) in dst_row.iter_mut().enumerate() {
            let sx = (x >> dx).min(src_w - 1);
            *dst_px = src_row[sx];
        }
    }
    out
}

/// Frame-oriented decoder interface implemented by classic, archival, and game video codecs.
pub trait FrameCodec: Send {
    /// Decodes one compressed packet into a frame, or `None` for skipped/malformed packets.
    fn decode_frame(&mut self, packet: &[u8], keyframe: bool) -> Option<DecodedFrame>;

    /// Resets reference state (called on seek).
    fn reset_codec(&mut self);

    /// Decodes one packet for codecs that reorder frames; defaults to `decode_frame`.
    fn decode_frames(
        &mut self,
        packet: &[u8],
        pts_ns: i64,
        keyframe: bool,
    ) -> Vec<(DecodedFrame, i64)> {
        self.decode_frame(packet, keyframe)
            .map(|frame| vec![(frame, pts_ns)])
            .unwrap_or_default()
    }

    /// Flushes any reordered frames buffered inside the decoder.
    fn flush_frames(&mut self) -> Vec<(DecodedFrame, i64)> {
        Vec::new()
    }
}

/// Adapts a `FrameCodec` into the engine's `VideoDecoder` trait.
pub struct FrameCodecDecoder {
    codec: Box<dyn FrameCodec>,
    width: usize,
    height: usize,
    duration_ns: Option<i64>,
    colour: VideoColour,
    sar: Option<(u32, u32)>,
    field_order: FieldOrder,
}

impl FrameCodecDecoder {
    pub fn new(
        codec: Box<dyn FrameCodec>,
        width: usize,
        height: usize,
        duration_ns: Option<i64>,
        colour: VideoColour,
        sar: Option<(u32, u32)>,
        field_order: FieldOrder,
    ) -> Self {
        Self {
            codec,
            width,
            height,
            duration_ns,
            colour,
            sar,
            field_order,
        }
    }

    fn convert(&mut self, frames: Vec<(DecodedFrame, i64)>) -> Vec<VideoPicture> {
        let mut out = Vec::with_capacity(frames.len());
        for (frame, pts_ns) in frames {
            if frame.width == 0 || frame.height == 0 {
                continue;
            }
            self.width = frame.width;
            self.height = frame.height;
            let field_order = if frame.field_order != FieldOrder::Progressive {
                frame.field_order
            } else {
                self.field_order
            };
            let sar = frame.pixel_aspect.or(self.sar);
            out.push(frame.into_video_picture(
                pts_ns,
                self.duration_ns,
                field_order,
                sar,
                self.colour,
            ));
        }
        out
    }
}

impl VideoDecoder for FrameCodecDecoder {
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
        keyframe: bool,
    ) -> Vec<VideoPicture> {
        let frames = self.codec.decode_frames(packet, pts_ns, keyframe);
        self.convert(frames)
    }

    fn flush(&mut self) -> Vec<VideoPicture> {
        let frames = self.codec.flush_frames();
        self.convert(frames)
    }

    fn reset(&mut self) {
        self.codec.reset_codec();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn yuv_411_upsamples_to_422() {
        let mut f = DecodedFrame::blank(FrameLayout::Yuv { shift_x: 2, shift_y: 0 }, 8, 2, 8, false);
        f.planes8[0] = (0..16).collect();
        f.planes8[1] = vec![10, 20, 30, 40];
        f.planes8[2] = vec![110, 120, 130, 140];
        let pic = f.into_video_picture(100, Some(33), FieldOrder::BottomFirst, Some((8, 9)), VideoColour::default());
        assert!(!pic.is_rgb);
        assert_eq!(pic.chroma_shift_x, 1);
        assert_eq!(pic.chroma_shift_y, 0);
        assert_eq!(pic.bit_depth, 8);
        assert_eq!(pic.field_order, FieldOrder::BottomFirst);
        assert_eq!(pic.sar, Some((8, 9)));
        let PicturePlanes::U8 { cb, cr, c_stride, .. } = pic.planes else { panic!("expected U8") };
        assert_eq!(c_stride, 4);
        assert_eq!(cb, vec![10, 10, 20, 20, 30, 30, 40, 40]);
        assert_eq!(cr, vec![110, 110, 120, 120, 130, 130, 140, 140]);
    }

    #[test]
    fn yuv_410_upsamples_to_420() {
        let mut f = DecodedFrame::blank(FrameLayout::Yuv { shift_x: 2, shift_y: 2 }, 8, 8, 8, false);
        f.planes8[1] = vec![1, 2, 3, 4];
        f.planes8[2] = vec![5, 6, 7, 8];
        let pic = f.into_video_picture(0, None, FieldOrder::Progressive, None, VideoColour::default());
        assert_eq!(pic.chroma_shift_x, 1);
        assert_eq!(pic.chroma_shift_y, 1);
        let PicturePlanes::U8 { cb, c_stride, .. } = pic.planes else { panic!("expected U8") };
        assert_eq!(c_stride, 4);
        assert_eq!(cb, vec![1, 1, 2, 2, 1, 1, 2, 2, 3, 3, 4, 4, 3, 3, 4, 4]);
    }

    #[test]
    fn gray_becomes_420_neutral() {
        let mut f = DecodedFrame::blank(FrameLayout::Gray, 4, 4, 8, false);
        f.planes8[0].fill(200);
        let pic = f.into_video_picture(0, None, FieldOrder::Progressive, None, VideoColour::default());
        assert!(!pic.is_rgb);
        assert_eq!(pic.chroma_shift_x, 1);
        assert_eq!(pic.chroma_shift_y, 1);
        let PicturePlanes::U8 { y, cb, cr, .. } = pic.planes else { panic!("expected U8") };
        assert_eq!(y, vec![200u8; 16]);
        assert_eq!(cb, vec![128u8; 4]);
        assert_eq!(cr, vec![128u8; 4]);
    }

    #[test]
    fn rgb_layouts_map_to_gbr_planes() {
        // ARGB: 0xFF_11_22_33 -> R=0x11, G=0x22, B=0x33 -> y=G, cb=B, cr=R.
        let mut argb = DecodedFrame::blank(FrameLayout::Argb, 2, 1, 8, false);
        argb.packed = vec![0xFF11_2233, 0xFFAA_BBCC];
        let pic = argb.into_video_picture(0, None, FieldOrder::Progressive, None, VideoColour { matrix: Some(1), ..Default::default() });
        assert!(pic.is_rgb);
        assert_eq!(pic.colour.matrix, None);
        let PicturePlanes::U8 { y, cb, cr, .. } = pic.planes else { panic!("expected U8") };
        assert_eq!(y, vec![0x22, 0xBB]);
        assert_eq!(cb, vec![0x33, 0xCC]);
        assert_eq!(cr, vec![0x11, 0xAA]);

        // RGB15: max R (31), zero G, mid B (16 -> 16<<3 | 16>>2 = 132).
        let mut rgb15 = DecodedFrame::blank(FrameLayout::Rgb15, 1, 1, 8, false);
        rgb15.planes16[0][0] = (31 << 10) | 16;
        let pic15 = rgb15.into_video_picture(0, None, FieldOrder::Progressive, None, VideoColour::default());
        assert!(pic15.is_rgb);
        let PicturePlanes::U8 { y, cb, cr, .. } = pic15.planes else { panic!("expected U8") };
        assert_eq!((cr[0], y[0], cb[0]), (255, 0, 132));
    }

    #[test]
    fn deep_yuv_scales_cleanly() {
        let mut f = DecodedFrame::blank(FrameLayout::Yuv { shift_x: 1, shift_y: 0 }, 2, 2, 16, false);
        f.planes16[0] = vec![0x1000, 0x2000, 0x3000, 0x4000];
        f.planes16[1] = vec![0x8000, 0x8000];
        f.planes16[2] = vec![0x8000, 0x8000];
        let pic = f.into_video_picture(0, None, FieldOrder::Progressive, None, VideoColour::default());
        assert_eq!(pic.bit_depth, 12);
        let PicturePlanes::U16 { y, cb, .. } = pic.planes else { panic!("expected U16") };
        assert_eq!(y, vec![0x100, 0x200, 0x300, 0x400]);
        assert_eq!(cb, vec![0x800, 0x800]);
    }
}
