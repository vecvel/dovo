//! CineForm (`CFHD`, SMPTE ST 2073) wavelet video decoder.
//!
//! Decodes 10-bit Y'CbCr 4:2:2, 12-bit RGB 4:4:4, 12-bit RGBA 4:4:4:4, and
//! 12-bit Bayer RAW streams (both progressive and interlaced, 2D spatial and
//! 3D temporal wavelet transforms) into Dovo's planar `VideoPicture` format.

mod decoder;
#[cfg(test)]
mod reftest;
mod tables;
#[cfg(test)]
mod test_fixtures;
mod wavelet;

use dovo_base::io;
use crate::codec::riff::VFW_CODEC_ID;
use crate::decoders::video::{FieldOrder, VideoColour, VideoDecoder, VideoPicture};
use crate::types::{Track, TrackKind};

use decoder::CineFormEngine;

/// Opens a CineForm (`CFHD`) software video decoder for `track`, or `None` if
/// `track` is not a CineForm video stream.
pub fn open(track: &Track) -> Option<Box<dyn VideoDecoder>> {
    CineFormDecoder::from_track(track).map(|d| Box::new(d) as Box<dyn VideoDecoder>)
}

/// Software decoder for SMPTE ST 2073 / CineForm (`CFHD`) video streams.
pub struct CineFormDecoder {
    engine: CineFormEngine,
    width: usize,
    height: usize,
    duration_ns: Option<i64>,
    colour: VideoColour,
    sar: Option<(u32, u32)>,
    field_order: FieldOrder,
}

impl CineFormDecoder {
    /// Creates a new standalone CineForm decoder with default container metadata.
    pub fn new(width: usize, height: usize) -> Self {
        Self {
            engine: CineFormEngine::new(),
            width,
            height,
            duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    /// Creates a CineForm decoder configured from a container `Track`, or `None`
    /// when `track` is not a CineForm stream.
    pub fn from_track(track: &Track) -> Option<Self> {
        if track.unsupported_encoding
            || (track.kind != TrackKind::Video && track.kind != TrackKind::Other)
        {
            return None;
        }
        if !is_cineform_track(track) {
            return None;
        }

        let width = track.width.max(0) as usize;
        let height = track.height.unsigned_abs() as usize;
        let colour = VideoColour {
            primaries: track.colour.primaries.and_then(|v| i32::try_from(v).ok()),
            transfer: track.colour.transfer.and_then(|v| i32::try_from(v).ok()),
            matrix: track.colour.matrix.and_then(|v| i32::try_from(v).ok()),
            full_range: track.colour.full_range,
        };
        let field_order = match track.field_order {
            1 | 14 => FieldOrder::TopFirst,
            6 | 9 => FieldOrder::BottomFirst,
            _ => FieldOrder::Progressive,
        };
        let sar = compute_sar(track, width, height);

        Some(Self {
            engine: CineFormEngine::new(),
            width,
            height,
            duration_ns: track.default_duration_ns,
            colour,
            sar,
            field_order,
        })
    }
}

impl VideoDecoder for CineFormDecoder {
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
        let Some(decoded) = self.engine.decode_packet(packet, self.field_order) else {
            return Vec::new();
        };
        self.width = decoded.width;
        self.height = decoded.height;
        let pic = decoded.into_video_picture(pts_ns, self.duration_ns, self.colour, self.sar);
        vec![pic]
    }

    fn reset(&mut self) {
        self.engine.reset();
    }
}

fn is_cineform_track(track: &Track) -> bool {
    if let Some(fcc) = track.four_cc.as_deref()
        && fcc.eq_ignore_ascii_case("CFHD")
    {
        return true;
    }

    let id = track.codec_id.as_str();
    if id.eq_ignore_ascii_case("V_CINEFORM") || id.eq_ignore_ascii_case("V_QUICKTIME/CFHD") {
        return true;
    }

    if id == "V_QUICKTIME"
        && let Some(priv_data) = track.codec_private.as_deref()
        && priv_data.len() >= 8
    {
        let tag = io::four_cc(io::u32_le(priv_data, 4));
        if tag.eq_ignore_ascii_case("CFHD") {
            return true;
        }
    }

    if id == VFW_CODEC_ID
        && let Some(priv_data) = track.codec_private.as_deref()
        && priv_data.len() >= 40
    {
        let tag = io::four_cc(io::u32_le(priv_data, 16));
        if tag.eq_ignore_ascii_case("CFHD") {
            return true;
        }
    }

    false
}

fn compute_sar(track: &Track, width: usize, height: usize) -> Option<(u32, u32)> {
    let dw = track.display_width.filter(|&v| v > 0)? as u64;
    let dh = track.display_height.filter(|&v| v > 0)? as u64;
    let w = if track.width > 0 {
        track.width as u64
    } else {
        width as u64
    };
    let h = if track.height > 0 {
        track.height as u64
    } else {
        height as u64
    };
    if w == 0 || h == 0 || dw * h == dh * w {
        return None;
    }
    let num = dw * h;
    let den = dh * w;
    let g = gcd(num, den).max(1);
    let sh = u32::try_from(num / g).ok()?;
    let sv = u32::try_from(den / g).ok()?;
    (sh > 0 && sv > 0 && sh != sv).then_some((sh, sv))
}

fn gcd(mut a: u64, mut b: u64) -> u64 {
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    a
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::PicturePlanes;

    #[test]
    fn opens_for_all_cineform_track_identifications() {
        let mut t = Track {
            kind: TrackKind::Video,
            codec_id: "V_CINEFORM".to_string(),
            width: 1920,
            height: 1080,
            ..Default::default()
        };
        assert!(open(&t).is_some());

        t.codec_id = "V_QUICKTIME/CFHD".to_string();
        assert!(open(&t).is_some());

        t.codec_id = "V_MS/VFW/FOURCC".to_string();
        t.four_cc = Some("CFHD".to_string());
        assert!(open(&t).is_some());

        t.four_cc = None;
        let mut bih = vec![0u8; 40];
        bih[16..20].copy_from_slice(b"CFHD");
        t.codec_private = Some(bih);
        assert!(open(&t).is_some());

        t.codec_id = "V_QUICKTIME".to_string();
        t.codec_private = Some(vec![0, 0, 0, 86, b'C', b'F', b'H', b'D']);
        assert!(open(&t).is_some());

        // Reject unrelated tracks and unsupported encodings.
        t.codec_id = "V_MPEG4/ISO/AVC".to_string();
        t.codec_private = None;
        assert!(open(&t).is_none());

        t.codec_id = "V_CINEFORM".to_string();
        t.unsupported_encoding = true;
        assert!(open(&t).is_none());
    }

    #[test]
    fn rejects_empty_truncated_and_malformed_packets_without_panicking() {
        let mut dec = CineFormDecoder::new(160, 120);
        assert!(dec.decode(&[], 0, None, true).is_empty());
        assert!(dec.decode(&[0u8; 7], 0, None, true).is_empty());
        assert!(dec.decode(&[0xFFu8; 64], 0, None, true).is_empty());
        // Bogus oversized dimensions should be rejected cleanly.
        let mut bogus = Vec::new();
        bogus.extend_from_slice(&20u16.to_be_bytes());
        bogus.extend_from_slice(&65000u16.to_be_bytes());
        bogus.extend_from_slice(&21u16.to_be_bytes());
        bogus.extend_from_slice(&65000u16.to_be_bytes());
        bogus.extend_from_slice(&4u16.to_be_bytes());
        bogus.extend_from_slice(&0x0F0Fu16.to_be_bytes());
        assert!(dec.decode(&bogus, 0, None, true).is_empty());
        dec.reset();
    }

    /// Builds a minimal valid synthetic CineForm 2D frame with constant DC
    /// lowpass values and all-zero highpass subbands (using codebook 1).
    fn build_synthetic_cfhd_frame(
        width: u16,
        height: u16,
        disp_height: u16,
        encoded_format: u16,
        bpc: u16,
        progressive: bool,
        channel_dc: &[i16],
    ) -> Vec<u8> {
        let mut out = Vec::new();
        let put = |buf: &mut Vec<u8>, tag: i16, val: u16| {
            buf.extend_from_slice(&(tag as u16).to_be_bytes());
            buf.extend_from_slice(&val.to_be_bytes());
        };

        let planes = channel_dc.len() as u16;
        let prescale = if bpc == 12 { 0x2800 } else { 0x2000 };
        let chroma_sx: usize = if encoded_format == 1 { 1 } else { 0 };
        let bayer = encoded_format == 2;

        put(&mut out, 1, 9); // SampleType
        put(&mut out, 10, 0); // TransformType = 0 (2D)
        put(&mut out, 12, planes); // ChannelCount
        put(&mut out, 84, encoded_format); // EncodedFormat
        put(&mut out, 14, 10); // SubbandCount
        put(&mut out, 20, width); // ImageWidth
        put(&mut out, 21, height); // ImageHeight
        put(&mut out, -85, disp_height); // DisplayHeight
        put(&mut out, 70, bpc); // Precision
        put(&mut out, 83, prescale); // PrescaleTable
        put(&mut out, 68, u16::from(progressive)); // SampleFlags

        // Band-end escape codeword in codebook 1: 26 bits = 0x03114BA3
        let eob_code: u32 = 0x0311_4BA3;

        for (p, &dc) in channel_dc.iter().enumerate() {
            if p > 0 {
                put(&mut out, 1, 3);
                put(&mut out, 62, p as u16); // ChannelNumber
            }
            let pw = if p > 0 && !bayer {
                (width as usize) >> chroma_sx
            } else {
                width as usize
            };
            let ph = height as usize;
            let lp_w = pw / 8;
            let lp_h = ph / 8;

            put(&mut out, 4, 0x1A4A); // LowPassSegment
            put(&mut out, 27, lp_w as u16);
            put(&mut out, 28, lp_h as u16);
            put(&mut out, 4, 0x0F0F); // CoefficientSegment
            for _ in 0..(lp_w * lp_h) {
                out.extend_from_slice(&dc.to_be_bytes());
            }
            while out.len() % 4 != 0 {
                out.push(0);
            }
            put(&mut out, 4, 0x1B4B);

            for lv in 0..3usize {
                let bw = lp_w << lv;
                let bh = lp_h << lv;
                put(&mut out, 4, 0x0D0D);
                put(&mut out, 41, bw as u16);
                put(&mut out, 42, bh as u16);
                for sb in 1..=3usize {
                    put(&mut out, 4, 0x0E0E);
                    put(&mut out, 48, sb as u16); // SubbandNumber
                    put(&mut out, 72, 1); // BandCodingFlags: codebook 1
                    put(&mut out, 49, bw as u16);
                    put(&mut out, 50, bh as u16);
                    put(&mut out, 51, (lv * 3 + sb) as u16); // SubbandBand
                    put(&mut out, 52, 3); // BandEncoding
                    put(&mut out, 53, 1); // Quantization
                    put(&mut out, 55, 0); // BandHeader
                    // Emit just the 26-bit EOB escape (remaining coeffs stay 0).
                    let word = eob_code << (32 - 26);
                    out.extend_from_slice(&word.to_be_bytes());
                    put(&mut out, 56, 0); // BandTrailer
                }
                put(&mut out, 4, 0x0C0C);
            }
        }
        put(&mut out, 18, 0); // GroupTrailer
        out
    }

    #[test]
    fn decodes_synthetic_interlaced_yuv422_and_bayer_12bit() {
        // Interlaced YUV 4:2:2 10-bit:
        // Level 0 DC = 4 * 512 (no shift after L0), L1 has <<2 (*4), L2 is 2-6 horiz (/2) + Haar vert (/2):
        // Wait: 10-bit forward gain: L0 LP = 16 * pixel!
        // Trace: L0 vert (/2) + horiz (/2) = LP/4; L1 (*4 -> LP) -> vert (/2) + horiz (/2) = LP/4;
        // L2 (*4 -> LP) -> horiz (/2) = LP/2 -> Haar vert (/2) = LP/4?
        // Actually in 10-bit: L0 LP = 16*px:
        //   L0 out = 16*px / 4 = 4*px (shift_l0 = 0)
        //   L1 out = (4*px / 4) << 2 = 4*px (shift_l1 = 2)
        //   L2 out = 4*px / 4 = px!
        let pkt_interlaced = build_synthetic_cfhd_frame(
            64,
            48,
            46,
            1, // Yuv422
            10,
            false, // interlaced
            &[16 * 500, 16 * 600, 16 * 400], // ch0=Y, ch1=Cr, ch2=Cb
        );
        let mut dec = CineFormDecoder::new(0, 0);
        let pics = dec.decode(&pkt_interlaced, 1000, None, true);
        assert_eq!(pics.len(), 1);
        let pic = &pics[0];
        assert_eq!((pic.width, pic.height), (64, 46));
        assert_eq!(pic.bit_depth, 10);
        assert!(!pic.is_rgb);
        assert_eq!((pic.chroma_shift_x, pic.chroma_shift_y), (1, 0));
        assert_eq!(pic.field_order, FieldOrder::TopFirst);
        let PicturePlanes::U16 { y, cb, cr, y_stride, c_stride } = &pic.planes else {
            panic!("expected U16 planes");
        };
        assert_eq!((*y_stride, *c_stride), (64, 32));
        assert!(y.iter().all(|&v| v == 500));
        assert!(cb.iter().all(|&v| v == 400));
        assert!(cr.iter().all(|&v| v == 600));

        // Bayer RAW 12-bit (sub-channel 32x24 -> full 64x48):
        // 12-bit: shift_l0 = 2, shift_l1 = 2 -> L0 LP = 4 * pixel:
        //   L0 out = (4*px / 4) << 2 = 4*px
        //   L1 out = (4*px / 4) << 2 = 4*px
        //   L2 out = 4*px / 4 = px!
        // Set g=2000, rg=mid+100 (R = 2200), bg=mid-200 (B = 1600), gd=mid (G1=G2=2000).
        let mid = 2048i16;
        let pkt_bayer = build_synthetic_cfhd_frame(
            32,
            24,
            24,
            2, // Bayer
            12,
            true,
            &[4 * 2000, 4 * (mid + 100), 4 * (mid - 200), 4 * mid],
        );
        let pics = dec.decode(&pkt_bayer, 2000, None, true);
        assert_eq!(pics.len(), 1);
        let pic = &pics[0];
        assert_eq!((pic.width, pic.height), (64, 48));
        assert_eq!(pic.bit_depth, 12);
        assert!(pic.is_rgb);
        assert_eq!((pic.chroma_shift_x, pic.chroma_shift_y), (0, 0));
        let PicturePlanes::U16 { y: g, cb: b, cr: r, .. } = &pic.planes else {
            panic!("expected U16 planes");
        };
        // Interior pixels should reconstruct exact R=2200, G=2000, B=1600.
        let center = 24 * 64 + 32;
        assert_eq!((r[center], g[center], b[center]), (2200, 2000, 1600));
    }

    fn fnv1a_u16(samples: &[u16]) -> u64 {
        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
        for &v in samples {
            for b in v.to_le_bytes() {
                h ^= b as u64;
                h = h.wrapping_mul(0x0100_0000_01b3);
            }
        }
        h
    }

    #[test]
    fn decodes_embedded_yuv422_10bit_non_mod8_height_exact() {
        let mut dec = CineFormDecoder::new(0, 0);
        let pics = dec.decode(test_fixtures::YUV422_64X34_PKT, 1234, None, true);
        assert_eq!(pics.len(), 1);
        let pic = &pics[0];
        assert_eq!((pic.width, pic.height), (64, 34));
        assert_eq!((dec.width(), dec.height()), (64, 34));
        assert_eq!(pic.bit_depth, 10);
        assert!(!pic.is_rgb);
        assert_eq!((pic.chroma_shift_x, pic.chroma_shift_y), (1, 0));
        assert_eq!(pic.field_order, FieldOrder::Progressive);
        assert_eq!(pic.pts_ns, 1234);

        let PicturePlanes::U16 { y, cb, cr, y_stride, c_stride } = &pic.planes else {
            panic!("expected U16 planes");
        };
        assert_eq!((*y_stride, *c_stride), (64, 32));
        // The reference decoder's output for this frame.
        assert_eq!(fnv1a_u16(y), 0x511d_2c67_0ec9_5a6f);
        assert_eq!(fnv1a_u16(cb), 0x0d73_57cf_59dd_b14b);
        assert_eq!(fnv1a_u16(cr), 0x9807_bc94_0135_1b27);
        assert_eq!((y[0], y[y.len() / 2], *y.last().unwrap()), (260, 327, 215));
        assert_eq!((cb[0], cb[cb.len() / 2], *cb.last().unwrap()), (857, 369, 554));
        assert_eq!((cr[0], cr[cr.len() / 2], *cr.last().unwrap()), (679, 947, 429));
    }

    #[test]
    fn decodes_embedded_rgb444_12bit_exact() {
        let track = Track {
            kind: TrackKind::Video,
            codec_id: "V_CINEFORM".to_string(),
            colour: crate::types::Colour {
                matrix: Some(1),
                ..Default::default()
            },
            ..Default::default()
        };
        let mut dec = open(&track).unwrap();
        let pics = dec.decode(test_fixtures::RGB444_48X32_PKT, 5678, None, true);
        assert_eq!(pics.len(), 1);
        let pic = &pics[0];
        assert_eq!((pic.width, pic.height), (48, 32));
        assert_eq!(pic.bit_depth, 12);
        assert!(pic.is_rgb);
        assert_eq!((pic.chroma_shift_x, pic.chroma_shift_y), (0, 0));
        assert_eq!(pic.colour.matrix, None);

        // VideoPicture RGB plane convention: y = G, cb = B, cr = R.
        let PicturePlanes::U16 { y: g, cb: b, cr: r, y_stride, c_stride } = &pic.planes else {
            panic!("expected U16 planes");
        };
        assert_eq!((*y_stride, *c_stride), (48, 48));
        // The reference decoder's output for this frame.
        assert_eq!(fnv1a_u16(g), 0xa053_d910_c850_ed39);
        assert_eq!(fnv1a_u16(b), 0x6f78_d54f_a379_17cb);
        assert_eq!(fnv1a_u16(r), 0x8fdd_411b_431b_1536);
    }

    #[test]
    fn decodes_embedded_rgba4444_12bit_with_alpha_exact() {
        let mut engine = CineFormEngine::new();
        let raw = engine
            .decode_packet(test_fixtures::RGBA4444_48X32_PKT, FieldOrder::Progressive)
            .expect("RGBA 4:4:4:4 decode failed");
        assert_eq!((raw.width, raw.height), (48, 32));
        assert_eq!(raw.bit_depth, 12);
        assert_eq!(raw.planes.len(), 4);
        // The reference decoder's output for this frame.
        assert_eq!(fnv1a_u16(&raw.planes[0]), 0xa053_d910_c850_ed39);
        assert_eq!(fnv1a_u16(&raw.planes[1]), 0x6f78_d54f_a379_17cb);
        assert_eq!(fnv1a_u16(&raw.planes[2]), 0x8fdd_411b_431b_1536);
        assert_eq!(fnv1a_u16(&raw.planes[3]), 0x245e_0e10_e532_f39c);
        let a = &raw.planes[3];
        assert_eq!((a[0], a[a.len() / 2], *a.last().unwrap()), (0, 510, 3997));

        let mut dec = CineFormDecoder::new(0, 0);
        let pics = dec.decode(test_fixtures::RGBA4444_48X32_PKT, 9999, None, true);
        assert_eq!(pics.len(), 1);
        assert!(pics[0].is_rgb);
        assert_eq!(pics[0].bit_depth, 12);
        assert_eq!((pics[0].width, pics[0].height), (48, 32));
    }

    #[test]
    fn decodes_odd_display_width_and_codebook0_cleanly() {
        // Build a synthetic RGB 4:4:4 frame with odd DisplayWidth (61) and DisplayHeight (45)
        // encoded in a 64x48 coded grid.
        let mut pkt = build_synthetic_cfhd_frame(
            64,
            48,
            45,
            3, // Rgb444
            12,
            true,
            &[4 * 1500, 4 * 2500, 4 * 500], // ch0=G, ch1=R, ch2=B
        );
        // Splice optional -DisplayWidth (-86) = 61 right after ImageHeight (21).
        let insert_at = pkt
            .as_chunks::<4>().0.iter()
            .position(|c| i16::from_be_bytes([c[0], c[1]]) == 21)
            .unwrap()
            * 4
            + 4;
        let tag_dw = (-86i16 as u16).to_be_bytes();
        let val_dw = 61u16.to_be_bytes();
        pkt.splice(insert_at..insert_at, [tag_dw[0], tag_dw[1], val_dw[0], val_dw[1]]);

        let mut dec = CineFormDecoder::new(0, 0);
        let pics = dec.decode(&pkt, 0, None, true);
        assert_eq!(pics.len(), 1);
        let pic = &pics[0];
        assert_eq!((pic.width, pic.height), (61, 45));
        let PicturePlanes::U16 { y: g, cb: b, cr: r, y_stride, c_stride } = &pic.planes else {
            panic!("expected U16");
        };
        assert_eq!((*y_stride, *c_stride), (61, 61));
        assert!(g.iter().all(|&v| v == 1500));
        assert!(b.iter().all(|&v| v == 500));
        assert!(r.iter().all(|&v| v == 2500));
    }

    #[test]
    fn truncated_and_corrupted_real_frames_never_panic() {
        let mut dec = CineFormDecoder::new(0, 0);
        let src = test_fixtures::YUV422_64X34_PKT;

        // Every prefix truncation must either return empty or a valid frame without panicking.
        for len in (0..src.len()).step_by(29) {
            let _ = dec.decode(&src[..len], 0, None, true);
        }
        // Single-byte corruptions across header and VLC payloads.
        let mut mutated = src.to_vec();
        for pos in (0..src.len()).step_by(37) {
            let orig = mutated[pos];
            mutated[pos] ^= 0xFF;
            let _ = dec.decode(&mutated, 0, None, true);
            mutated[pos] = orig;
        }
        // Decoder must still decode cleanly after error recovery.
        let pics = dec.decode(src, 0, None, true);
        assert_eq!(pics.len(), 1);
        assert_eq!((pics[0].width, pics[0].height), (64, 34));
    }

    /// The index of the first tag-value pair of `pkt` with tag `tag`.
    fn tag_index(pkt: &[u8], tag: i16) -> usize {
        pkt.as_chunks::<4>().0.iter().position(|c| i16::from_be_bytes([c[0], c[1]]) == tag).unwrap()
    }

    fn set_pair(pkt: &mut [u8], at: usize, tag: i16, value: u16) {
        pkt[at * 4..at * 4 + 2].copy_from_slice(&tag.to_be_bytes());
        pkt[at * 4 + 2..at * 4 + 4].copy_from_slice(&value.to_be_bytes());
    }

    fn decode_planes(pkt: &[u8]) -> Option<(FieldOrder, Vec<Vec<u16>>)> {
        let mut engine = CineFormEngine::new();
        engine.decode_packet(pkt, FieldOrder::TopFirst).map(|d| (d.field_order, d.planes))
    }

    #[test]
    fn a_sample_without_sample_flags_is_interlaced() {
        let dc = [16 * 500, 16 * 600, 16 * 400];
        let mut pkt = build_synthetic_cfhd_frame(64, 48, 48, 1, 10, true, &dc);
        assert_eq!(decode_planes(&pkt).unwrap().0, FieldOrder::Progressive);
        let at = tag_index(&pkt, 68);
        pkt.drain(at * 4..at * 4 + 4);
        assert_eq!(decode_planes(&pkt).unwrap().0, FieldOrder::TopFirst);
    }

    #[test]
    fn optional_tags_mean_what_their_positive_forms_do() {
        let dc = [4 * 1500, 4 * 2500, 4 * 500];
        let base = build_synthetic_cfhd_frame(64, 48, 48, 3, 12, true, &dc);
        let at = tag_index(&base, 83);
        let decoded = |tag: i16, value: u16| {
            let mut pkt = base.clone();
            set_pair(&mut pkt, at, tag, value);
            decode_planes(&pkt).unwrap().1
        };
        let plain = decode_planes(&base).unwrap().1;
        // The 12-bit table written by the builder, as an optional tag.
        assert_eq!(decoded(-83, 0x2800), plain);
        // A table without prescaling changes the picture the same either way.
        assert_ne!(decoded(83, 0), plain);
        assert_eq!(decoded(-83, 0), decoded(83, 0));
    }

    #[test]
    fn chunks_are_skipped_by_their_size_and_unknown_required_ones_refused() {
        let dc = [4 * 1500, 4 * 2500, 4 * 500];
        let base = build_synthetic_cfhd_frame(64, 48, 48, 3, 12, true, &dc);
        let plain = decode_planes(&base).unwrap().1;
        let with_chunk = |tag: u16, value: u16, words: usize| {
            let mut pkt = base.clone();
            let mut chunk = [tag.to_be_bytes(), value.to_be_bytes()].concat();
            chunk.extend(std::iter::repeat_n(0xA5, words * 4));
            let at = tag_index(&pkt, 20) * 4;
            pkt.splice(at..at, chunk);
            decode_planes(&pkt).map(|d| d.1)
        };
        // Optional (negative) chunks with 16-bit and 24-bit sizes are skipped.
        assert_eq!(with_chunk((-0x4002i16) as u16, 2, 2), Some(plain.clone()));
        assert_eq!(with_chunk((-0x6000i16) as u16, 3, 3), Some(plain.clone()));
        // A required chunk the decoder does not know stops the decode.
        assert_eq!(with_chunk(0x4002, 2, 2), None);
        assert_eq!(with_chunk(0x6000, 3, 3), None);
        // 0x4003 is not a chunk but the old tag of the encoded format.
        let mut pkt = base.clone();
        let at = tag_index(&pkt, 84);
        set_pair(&mut pkt, at, 0x4003, 3);
        assert_eq!(decode_planes(&pkt).map(|d| d.1), Some(plain));
    }
}
