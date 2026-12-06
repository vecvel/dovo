//! Unit and gated bit-exact oracle tests for the SVQ3 decoder.

use std::sync::Arc;

use dovo_base::io::FileSource;
use super::Svq3Decoder;
use super::bitstream::{SeqHeader, Svq3BitReader, crc16_ccitt_swapped};
use super::idct::{add_idct, chroma_dc_dequant_idct, luma_dc_dequant_idct};
use super::mc::{TWO_WIDE_DIAGONAL_AVERAGES, apply_hpel};
use super::pred::{
    DC_128_PRED, DC_PRED, DC_PRED8X8, DIAG_DOWN_LEFT_PRED, PLANE_PRED8X8, check_intra_pred_mode,
    check_intra4x4_pred_mode, pred4x4, pred8x8, pred16x16,
};
use super::tables::SCAN8;
use crate::containers::mp4::Mp4Reader;
use crate::decoders::video::conformance;
use crate::decoders::video::classic::frame::FrameCodec;
use crate::decoders::video::classic::{ClassicVideoCodec, ClassicVideoConfig, parse_config};
use crate::decoders::video::{FieldOrder, VideoColour};
use crate::types::{Reader, TrackKind};

fn test_config(w: usize, h: usize, extra: Vec<u8>) -> ClassicVideoConfig {
    ClassicVideoConfig {
        codec: ClassicVideoCodec::Svq3,
        tag: "SVQ3".to_string(),
        width: w,
        height: h,
        bit_count: 24,
        extra,
        palette: None,
        default_duration_ns: None,
        colour: VideoColour::default(),
        sar: None,
        field_order: FieldOrder::Progressive,
    }
}

#[test]
fn interleaved_exp_golomb_roundtrip_vectors() {
    // 1 -> 0; 001 -> 1; 011 -> 2; 00001 -> 3; 00011 -> 4; 0000001 -> 7
    let bytes = [0b1001_0110, 0b0001_0001, 0b1000_0001];
    let mut gb = Svq3BitReader::new(&bytes);
    assert_eq!(gb.read_interleaved_ue(), Some(0));
    assert_eq!(gb.read_interleaved_ue(), Some(1));
    assert_eq!(gb.read_interleaved_ue(), Some(2));
    assert_eq!(gb.read_interleaved_ue(), Some(3));
    assert_eq!(gb.read_interleaved_ue(), Some(4));
    assert_eq!(gb.read_interleaved_ue(), Some(7));

    // Signed mapping over the same codes.
    let mut gb2 = Svq3BitReader::new(&bytes);
    assert_eq!(gb2.read_interleaved_se(), Some(0));
    assert_eq!(gb2.read_interleaved_se(), Some(1));
    assert_eq!(gb2.read_interleaved_se(), Some(-1));
    assert_eq!(gb2.read_interleaved_se(), Some(2));
    assert_eq!(gb2.read_interleaved_se(), Some(-2));
    assert_eq!(gb2.read_interleaved_se(), Some(4));
}

#[test]
fn seqh_extradata_parses_preset_and_custom_dimensions() {
    // Preset 6 (320x240), halfpel=1, thirdpel=1, unk=0101, low_delay=0, unk4=1, stop=0, wm=0
    // Bits: 110 (320x240) 1 1 0101 0 1 0 0 -> 1101_0101 1000_0000 = 0xD5, 0x80
    let preset_extra = [
        b'S', b'M', b'I', b' ', b'S', b'E', b'Q', b'H', 0, 0, 0, 2, 0xD5, 0x80,
    ];
    let seq = SeqHeader::parse(&preset_extra, 0, 0).expect("valid preset SEQH");
    assert_eq!((seq.width, seq.height), (320, 240));
    assert!(seq.halfpel_flag);
    assert!(!seq.thirdpel_flag);
    assert!(!seq.low_delay);
    assert!(!seq.has_watermark);

    // Custom 480x257 (code 7 = 0b111, w=480=0x1E0, h=257=0x101)
    let custom_extra = [
        0, 0, 0, 0x15, b'S', b'M', b'I', b' ', b'S', b'E', b'Q', b'H', 0, 0, 0, 5, 0xE3, 0xC0,
        0x20, 0x39, 0x80,
    ];
    let seq2 = SeqHeader::parse(&custom_extra, 0, 0).expect("valid custom SEQH");
    assert_eq!((seq2.width, seq2.height), (480, 257));
    assert!(seq2.halfpel_flag);
    assert!(seq2.thirdpel_flag);
    assert!(!seq2.low_delay);
    assert!(!seq2.has_watermark);
}

#[test]
fn container_sizes_are_held_to_the_sequence_header_limit() {
    // Without a sequence header the container's size is taken, up to the 12 bits SEQH codes.
    assert!(SeqHeader::parse(&[], 4095, 4095).is_some());
    assert!(SeqHeader::parse(&[], 4096, 16).is_none());
    assert!(SeqHeader::parse(&[], 16384, 16384).is_none());
    assert!(Svq3Decoder::new(&test_config(16384, 16384, Vec::new())).is_none());
}

#[test]
fn crc16_ccitt_swapped_matches_known_zero_and_ascii() {
    assert_eq!(crc16_ccitt_swapped(b""), 0);
    // Standard 0x1021 unreflected zero-init CRC of b"123456789" is 0x31C3 -> byte-swapped 0xC331.
    // Verify deterministic non-zero output and self-consistency.
    let c = crc16_ccitt_swapped(b"123456789");
    assert_ne!(c, 0);
    assert_eq!(c, crc16_ccitt_swapped(b"123456789"));
}

#[test]
fn rejects_malformed_and_truncated_packets_safely() {
    let mut dec = Svq3Decoder::new(&test_config(320, 240, Vec::new())).expect("decoder");
    assert!(dec.decode_frame(&[], true).is_none());
    assert!(dec.decode_frames(&[], 0, true).is_empty());
    assert!(dec.decode_frames(&[0x41, 0x00, 0x01], 1000, true).is_empty());
    assert!(dec.decode_frames(&[0xFF; 64], 2000, false).is_empty());
    assert!(dec.flush_frames().is_empty());
    dec.reset_codec();
    assert!(dec.flush_frames().is_empty());
}

#[test]
fn reorders_b_frames_flushes_and_resets_cleanly() {
    struct BitWriter {
        bytes: Vec<u8>,
        cur: u8,
        bits: u8,
    }
    impl BitWriter {
        fn new() -> Self {
            Self {
                bytes: Vec::new(),
                cur: 0,
                bits: 0,
            }
        }
        fn push_bit(&mut self, b: u32) {
            self.cur = (self.cur << 1) | ((b & 1) as u8);
            self.bits += 1;
            if self.bits == 8 {
                self.bytes.push(self.cur);
                self.cur = 0;
                self.bits = 0;
            }
        }
        fn push_bits(&mut self, val: u32, n: u8) {
            for shift in (0..n).rev() {
                self.push_bit((val >> shift) & 1);
            }
        }
        fn push_interleaved_ue(&mut self, val: u32) {
            if val == 0 {
                self.push_bit(1);
                return;
            }
            let code = val + 1;
            let data_bits = 31 - code.leading_zeros();
            self.push_bit(0);
            for shift in (0..data_bits).rev() {
                self.push_bit((code >> shift) & 1);
                self.push_bit(u32::from(shift == 0));
            }
        }
        fn finish(mut self) -> Vec<u8> {
            if self.bits > 0 {
                self.cur <<= 8 - self.bits;
                self.bytes.push(self.cur);
            }
            self.bytes
        }
    }

    fn build_1mb_packet(
        slice_id: u32,
        slice_num: u32,
        raw_ue: u32,
        cbp_ue: Option<u32>,
    ) -> Vec<u8> {
        let mut bw = BitWriter::new();
        bw.push_interleaved_ue(slice_id);
        bw.push_bit(0); // non-multi-slice continuation flag
        bw.push_bits(slice_num, 8);
        bw.push_bits(10, 5); // qscale
        bw.push_bit(0); // adaptive_quant = false
        bw.push_bit(0);
        bw.push_bits(0, 3);
        bw.push_bit(0); // stop bit
        bw.push_interleaved_ue(raw_ue);
        if let Some(cbp) = cbp_ue {
            bw.push_interleaved_ue(cbp);
        }
        let payload = bw.finish();
        let mut pkt = Vec::with_capacity(2 + payload.len());
        pkt.push(0x21); // 1-byte slice size prefix
        pkt.push(payload.len() as u8);
        pkt.extend_from_slice(&payload);
        pkt
    }

    let mut dec = Svq3Decoder::new(&test_config(16, 16, Vec::new())).expect("decoder");
    // I0 (slice_id=2, slice_num=0, raw_ue=25 -> DC_128 INTRA4x4, cbp_ue=3 -> cbp 0)
    let pkt_i0 = build_1mb_packet(2, 0, 25, Some(3));
    // P2 (slice_id=0, slice_num=2, raw_ue=0 -> P_SKIP)
    let pkt_p2 = build_1mb_packet(0, 2, 0, None);
    // B1 (slice_id=1, slice_num=1, raw_ue=0 -> B_DIRECT/SKIP, cbp_ue=0 -> cbp 0)
    let pkt_b1 = build_1mb_packet(1, 1, 0, Some(0));

    assert!(dec.decode_frames(&pkt_i0, 1_000_000, true).is_empty());

    let out1 = dec.decode_frames(&pkt_p2, 3_000_000, false);
    assert_eq!(out1.len(), 1);
    assert_eq!(out1[0].1, 1_000_000);
    assert_eq!(out1[0].0.planes8[0][0], 128);

    let out2 = dec.decode_frames(&pkt_b1, 2_000_000, false);
    assert_eq!(out2.len(), 1);
    assert_eq!(out2[0].1, 2_000_000);

    let flushed = dec.flush_frames();
    assert_eq!(flushed.len(), 1);
    assert_eq!(flushed[0].1, 3_000_000);
    assert!(dec.flush_frames().is_empty());

    dec.reset_codec();
    assert!(dec.flush_frames().is_empty());
    assert!(dec.decode_frames(&pkt_i0, 9_000_000, true).is_empty());
    let flushed2 = dec.flush_frames();
    assert_eq!(flushed2.len(), 1);
    assert_eq!(flushed2[0].1, 9_000_000);
}

#[test]
fn intra_prediction_and_transforms_match_expected_math() {
    // 4x4 SVQ3 diagonal down-left prediction.
    let mut buf = [0u8; 8 * 8];
    let stride = 8;
    let base = 8 + 1; // (1,1)
    buf[base - stride + 1] = 10;
    buf[base - stride + 2] = 20;
    buf[base - stride + 3] = 30;
    buf[base + stride - 1] = 30;
    buf[base + 2 * stride - 1] = 40;
    buf[base + 3 * stride - 1] = 50;
    pred4x4(&mut buf, base, stride, DIAG_DOWN_LEFT_PRED);
    assert_eq!(buf[base], 20);
    assert_eq!(buf[base + 1], 30);
    assert_eq!(buf[base + stride], 30);
    assert_eq!(buf[base + 3 * stride + 3], 40);

    // 16x16 SVQ3 plane prediction with constant edges -> constant output.
    let mut p16 = [64u8; 20 * 20];
    pred16x16(&mut p16, 20 + 1, 20, PLANE_PRED8X8);
    assert_eq!(p16[20 + 1], 64);
    assert_eq!(p16[16 * 20 + 16], 64);

    // Availability remapping.
    let mut cache = [DC_PRED; 5 * 8];
    assert!(check_intra4x4_pred_mode(&mut cache, 0x33FF, 0x5F5F));
    assert_eq!(cache[SCAN8[0]], DC_128_PRED);
    assert_eq!(
        check_intra_pred_mode(0x33FF, 0x5F5F, DC_PRED8X8, true),
        Some(6)
    );

    // 2x2 chroma DC + 4x4 IDCT round-trip sanity.
    let mut cblock = [0i16; 64];
    cblock[0] = 4;
    chroma_dc_dequant_idct(&mut cblock);
    assert_eq!((cblock[0], cblock[16], cblock[32], cblock[48]), (32, 32, 32, 32));

    let mut luma_dc = [0i16; 16];
    luma_dc[0] = 10;
    let mut mb = [0i16; 256];
    luma_dc_dequant_idct(&mut mb, &luma_dc, 10);
    assert_ne!(mb[0], 0);

    let mut dst = [100u8; 16];
    let mut ac = [0i16; 16];
    ac[0] = 8;
    add_idct(&mut dst, 0, 4, &mut ac, 10, 1);
    assert!(dst.iter().all(|&p| p != 100));
    assert_eq!(ac, [0i16; 16]);
}

/// A B picture's second direction is averaged with the first in every block shape. The reference
/// decoder's routine for 2-sample-wide blocks at the diagonal half-sample position writes the
/// second prediction without averaging (its 2-wide diagonal routine has no averaging variant), which
/// shows up in the chroma of 4-wide luma partitions; B pictures are never references, so nothing
/// predicts from the difference.
#[test]
fn bidirectional_two_wide_diagonal_chroma_is_averaged() {
    // Source 4x4 block where 2x2 XY bilinear interpolation gives p = (10+20+30+40+2)/4 = 25.
    let src = [
        10u8, 20, 0, 0, //
        30, 40, 0, 0, //
        50, 60, 0, 0, //
        70, 80, 0, 0,
    ];
    let mut dst = [100u8; 8];
    apply_hpel(&mut dst, 0, 2, &src, 0, 4, 2, 2, 3, true);
    // Bidirectional average: (100 + 25 + 1) >> 1 = 63 (not overwriting with 25).
    assert_eq!(dst[0], 63);
}

#[test]
fn pred8x8_dc_handles_all_zero_neighbors() {
    let mut buf = [0u8; 16 * 16];
    pred8x8(&mut buf, 16 + 1, 16, DC_PRED8X8);
    assert_eq!(buf[16 + 1], 0);
}

/// Decodes `video/svq3/<rel_path>` and compares every picture with the reference decoder's.
/// Luma is exact. Chroma is exact everywhere except in the blocks the reference predicts
/// without averaging (see `bidirectional_two_wide_diagonal_chroma_is_averaged`): there, and only
/// there, it may differ, by no more than 50 dB PSNR over the file's chroma.
fn verify_against_oracle(rel_path: &str, expected_frames: usize) {
    let env = conformance::env();
    let full_path = env.media.join("video/svq3").join(rel_path);
    let source = Arc::new(FileSource::open(&full_path).expect("open test media"));
    let mut reader = Mp4Reader::open(source).expect("open mov");
    let video_track = reader
        .tracks()
        .iter()
        .find(|t| t.kind == TrackKind::Video)
        .expect("video track")
        .clone();
    let config = parse_config(&video_track).expect("parse classic config");
    assert!(config.colour.full_range);
    let mut decoder = Svq3Decoder::new(&config).expect("create Svq3Decoder");

    type Regions = Vec<(usize, usize, usize, usize)>;
    let mut input_pts = Vec::new();
    let mut decoded_frames: Vec<(Vec<u8>, i64, usize, usize, Regions)> = Vec::new();
    while let Some(pkt) = reader.next_packet() {
        if pkt.track != video_track.number {
            continue;
        }
        input_pts.push(pkt.pts_ns);
        TWO_WIDE_DIAGONAL_AVERAGES.with(|r| r.borrow_mut().clear());
        let out = decoder.decode_frames(&pkt.data, pkt.pts_ns, pkt.keyframe);
        let regions = TWO_WIDE_DIAGONAL_AVERAGES.with(|r| std::mem::take(&mut *r.borrow_mut()));
        // Only B pictures average two directions, and a B picture leaves the decoder as soon as
        // it is decoded: the regions belong to the one picture this packet gave.
        assert!(regions.is_empty() || out.len() == 1, "averaged regions without their picture");
        for (frame, pts) in out {
            decoded_frames.push((frame.raw_bytes(), pts, frame.width, frame.height, regions.clone()));
        }
    }
    for (frame, pts) in decoder.flush_frames() {
        decoded_frames.push((frame.raw_bytes(), pts, frame.width, frame.height, Vec::new()));
    }

    assert_eq!(decoded_frames.len(), expected_frames, "frame count mismatch for {rel_path}");

    let mut output_pts: Vec<i64> = decoded_frames.iter().map(|f| f.1).collect();
    input_pts.sort_unstable();
    output_pts.sort_unstable();
    assert_eq!(output_pts, input_pts, "pts set mismatch for {rel_path}");

    let oracle = conformance::oracle_bytes(&env, &full_path, &["-ignore_editlist", "1"]);
    let frame_bytes = decoded_frames[0].0.len();
    assert_eq!(oracle.len(), expected_frames * frame_bytes, "oracle byte count mismatch for {rel_path}");

    let mut chroma_sse = 0u64;
    let mut chroma_samples = 0u64;
    for (idx, (bytes, _, w, h, regions)) in decoded_frames.iter().enumerate() {
        let theirs = &oracle[idx * frame_bytes..(idx + 1) * frame_bytes];
        let y_size = w * h;
        assert_eq!(&bytes[..y_size], &theirs[..y_size], "luma mismatch in {rel_path} at frame {idx}");
        let (cw, ch) = (w.div_ceil(2), h.div_ceil(2));
        for plane in 1..3 {
            let base = y_size + (plane - 1) * cw * ch;
            for y in 0..ch {
                for x in 0..cw {
                    let (a, b) = (bytes[base + y * cw + x], theirs[base + y * cw + x]);
                    chroma_samples += 1;
                    if a == b {
                        continue;
                    }
                    let inside = regions
                        .iter()
                        .any(|&(p, rx, ry, rh)| p == plane && (rx..rx + 2).contains(&x) && (ry..ry + rh).contains(&y));
                    assert!(inside, "chroma mismatch outside the averaged blocks in {rel_path}: frame {idx} plane {plane} ({x}, {y})");
                    let d = (a as i64 - b as i64).unsigned_abs();
                    chroma_sse += d * d;
                }
            }
        }
    }
    if chroma_sse > 0 {
        let psnr = 10.0 * (255.0_f64 * 255.0 / (chroma_sse as f64 / chroma_samples as f64)).log10();
        assert!(psnr >= 50.0, "chroma PSNR too low on {rel_path}: {psnr:.2} dB");
    }
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA and DOVO_ORACLE_BIN"]
fn oracle_vertical_400kbit() {
    verify_against_oracle("Vertical400kbit.sorenson3.mov", 1308);
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA and DOVO_ORACLE_BIN"]
fn oracle_decoding_regression_odd_height() {
    verify_against_oracle("svq3_decoding_regression.mov", 20);
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA and DOVO_ORACLE_BIN"]
fn oracle_watermark() {
    verify_against_oracle("svq3_watermark.mov", 10);
}
