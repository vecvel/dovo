//! Monkey's Audio (`.ape`, `"A_APE"`) file reader and software decoder (versions 3.80–3.99,
//! all five compression levels, mono/stereo/pseudo-stereo, 8/16/24-bit PCM).

pub mod decoder;
pub mod entropy;
pub mod prediction;
pub mod reader;
pub mod tables;

use dovo_base::io::Source;
use super::AudioDecoder;
use crate::types::{Reader, Track};

/// Opens a Monkey's Audio decoder for `"A_APE"` tracks.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    if track.codec_id != "A_APE" {
        return None;
    }
    let info = reader::ApeStreamInfo::from_track(track)?;
    decoder::ApeDecoder::new(&info).map(|d| Box::new(d) as Box<dyn AudioDecoder>)
}

/// Opens a standalone Monkey's Audio (`.ape`) file reader.
pub fn open_reader(source: Source, ext: &str) -> Option<Box<dyn Reader>> {
    reader::ApeReader::open(source, ext).map(|r| Box::new(r) as Box<dyn Reader>)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::{MemorySource, Source};
    use dovo_base::samples::speakers::speaker;
    use super::decoder::ApeDecoder;
    use super::prediction::{ApeAdaptiveStage, ApeModernPredictor, old_frame};
    use super::reader::{ApeFileHeader, ApeStreamInfo};
    use super::{open, open_reader};
    use crate::decoders::audio::AudioDecoder;
    use crate::types::{Container, Track, TrackKind};

    fn make_v399_file(
        level: u16,
        channels: u16,
        bits: u16,
        sample_rate: u32,
        blocks_per_frame: u32,
        final_blocks: u32,
        frame_payloads: &[&[u8]],
    ) -> Vec<u8> {
        let frames = frame_payloads.len() as u32;
        let descriptor_bytes = 52u32;
        let header_bytes = 24u32;
        let seek_table_bytes = frames * 4;
        let first_frame = descriptor_bytes + header_bytes + seek_table_bytes;

        let mut out = Vec::new();
        // Descriptor (52 bytes)
        out.extend_from_slice(b"MAC ");
        out.extend_from_slice(&3990u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes()); // padding
        out.extend_from_slice(&descriptor_bytes.to_le_bytes());
        out.extend_from_slice(&header_bytes.to_le_bytes());
        out.extend_from_slice(&seek_table_bytes.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes()); // wav_header_bytes
        out.extend_from_slice(&0u32.to_le_bytes()); // audio_data_bytes
        out.extend_from_slice(&0u32.to_le_bytes()); // audio_data_bytes_high
        out.extend_from_slice(&0u32.to_le_bytes()); // wav_tail_bytes
        out.extend_from_slice(&[0u8; 16]); // MD5
        assert_eq!(out.len(), descriptor_bytes as usize);

        // Header (24 bytes)
        out.extend_from_slice(&level.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes()); // flags
        out.extend_from_slice(&blocks_per_frame.to_le_bytes());
        out.extend_from_slice(&final_blocks.to_le_bytes());
        out.extend_from_slice(&frames.to_le_bytes());
        out.extend_from_slice(&bits.to_le_bytes());
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&sample_rate.to_le_bytes());
        assert_eq!(out.len(), (descriptor_bytes + header_bytes) as usize);

        // Seek table
        let mut pos = first_frame;
        for payload in frame_payloads {
            out.extend_from_slice(&pos.to_le_bytes());
            pos += payload.len() as u32;
        }
        assert_eq!(out.len(), first_frame as usize);

        // Frame data
        for payload in frame_payloads {
            out.extend_from_slice(payload);
        }
        out
    }

    fn make_pre398_header(
        version: u16,
        level: u16,
        flags: u16,
        channels: u16,
        sample_rate: u32,
        frames: u32,
        final_blocks: u32,
    ) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(b"MAC ");
        out.extend_from_slice(&version.to_le_bytes());
        out.extend_from_slice(&level.to_le_bytes());
        out.extend_from_slice(&flags.to_le_bytes());
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&sample_rate.to_le_bytes());
        out.extend_from_slice(&44u32.to_le_bytes()); // wav_header_bytes
        out.extend_from_slice(&0u32.to_le_bytes()); // wav_tail_bytes
        out.extend_from_slice(&frames.to_le_bytes());
        out.extend_from_slice(&final_blocks.to_le_bytes());
        if (flags & 4) != 0 {
            out.extend_from_slice(&32767u32.to_le_bytes()); // peak level
        }
        if (flags & 16) != 0 {
            out.extend_from_slice(&(frames + 2).to_le_bytes()); // seek elements
        }
        while out.len() < 44 {
            out.push(0);
        }
        out
    }

    fn make_packet(blocks: u32, start_bit: u32, words_be: &[u32]) -> Vec<u8> {
        let mut pkt = Vec::with_capacity(8 + words_be.len() * 4);
        pkt.extend_from_slice(&blocks.to_le_bytes());
        pkt.extend_from_slice(&start_bit.to_le_bytes());
        for &w in words_be {
            pkt.extend_from_slice(&w.to_le_bytes());
        }
        pkt
    }

    #[test]
    fn parses_v398_plus_and_pre398_headers() {
        let file = make_v399_file(3000, 2, 24, 96_000, 73728, 1234, &[&[0; 16], &[0; 16]]);
        let h = ApeFileHeader::parse(&file).expect("valid 3.99 header");
        assert_eq!(h.version, 3990);
        assert_eq!(h.level, 3000);
        assert_eq!(h.channels, 2);
        assert_eq!(h.bits, 24);
        assert_eq!(h.sample_rate, 96_000);
        assert_eq!(h.blocks_per_frame, 73728);
        assert_eq!(h.final_blocks, 1234);
        assert_eq!(h.frames, 2);
        assert_eq!(h.seek_table_offset(), 76);
        assert_eq!(h.first_frame_offset(), 84);

        // Pre-3.98: v3950 with 24-bit flag (8), peak level (4), custom seek table (16).
        let old = make_pre398_header(3950, 2000, 8 | 4 | 16, 2, 44_100, 3, 512);
        let h = ApeFileHeader::parse(&old).expect("valid 3.95 header");
        assert_eq!(h.version, 3950);
        assert_eq!(h.bits, 24);
        assert_eq!(h.blocks_per_frame, 73728 * 4);
        assert_eq!(h.header_bytes, 40);
        assert_eq!(h.seek_table_bytes, 5 * 4);
        assert_eq!(h.seek_table_offset(), 40 + 44);

        // Pre-3.81: v3800 fast mono 8-bit, implicit 9216 blocks, plus start-bits table.
        let v380 = make_pre398_header(3800, 1000, 1 | 32, 1, 22_050, 4, 100);
        let h = ApeFileHeader::parse(&v380).expect("valid 3.80 header");
        assert_eq!(h.bits, 8);
        assert_eq!(h.blocks_per_frame, 9216);
        assert_eq!(h.seek_table_offset(), 32); // flag 32 => headerless WAV
        assert_eq!(h.first_frame_offset(), 32 + 16 + 44 + 4);

        // Extra-high v3800 uses 73728 blocks per frame.
        let v380_eh = make_pre398_header(3800, 4000, 0, 2, 44_100, 2, 100);
        assert_eq!(ApeFileHeader::parse(&v380_eh).unwrap().blocks_per_frame, 73728);

        // Reject unsupported versions and truncated headers.
        assert!(ApeFileHeader::parse(b"MAC \xE7\x0E").is_none()); // 3799
        assert!(ApeFileHeader::parse(b"MAC \x97\x0F").is_none()); // 3991
        assert!(ApeFileHeader::parse(b"RIFF\x00\x00").is_none());
    }

    #[test]
    fn opens_reader_reads_packets_and_seeks() {
        // Two frames, where the second starts at a non-word-aligned offset (+1 byte into word).
        // Silence frames (CRC top bit set, flags = 3 for stereo silence).
        let mut frame0 = Vec::new();
        frame0.extend_from_slice(&0x8000_0000u32.to_le_bytes());
        frame0.extend_from_slice(&3u32.to_le_bytes());
        frame0.push(0xAA); // 9 bytes total -> frame1 starts at offset +9 (skip = 1 byte = 8 bits)

        let mut frame1 = Vec::new();
        frame1.extend_from_slice(&[0u8; 3]); // rest of word
        frame1.extend_from_slice(&0x8000_0000u32.to_le_bytes());
        frame1.extend_from_slice(&3u32.to_le_bytes());
        frame1.extend_from_slice(&0u32.to_le_bytes());

        // Prepend a 20-byte ID3v2.3 tag to verify tag skipping.
        let mut raw = vec![b'I', b'D', b'3', 3, 0, 0, 0, 0, 0, 10];
        raw.extend_from_slice(&[0u8; 10]);
        raw.extend_from_slice(&make_v399_file(
            2000,
            2,
            16,
            48_000,
            48_000,
            24_000,
            &[&frame0, &frame1],
        ));

        let source: Source = Arc::new(MemorySource(raw.into()));
        let mut reader = open_reader(source, "ape").expect("open APE reader");
        assert_eq!(reader.container(), Container::AudioFile);
        assert_eq!(reader.tracks().len(), 1);
        assert_eq!(reader.tracks()[0].codec_id, "A_APE");
        assert_eq!(reader.duration_ns(), 1_500_000_000);

        let p0 = reader.next_packet().expect("frame 0");
        assert_eq!(p0.pts_ns, 0);
        assert_eq!(p0.duration_ns, Some(1_000_000_000));
        assert!(p0.keyframe);
        assert_eq!(u32::from_le_bytes(p0.data[0..4].try_into().unwrap()), 48_000);
        assert_eq!(u32::from_le_bytes(p0.data[4..8].try_into().unwrap()), 0);

        let p1 = reader.next_packet().expect("frame 1");
        assert_eq!(p1.pts_ns, 1_000_000_000);
        assert_eq!(p1.duration_ns, Some(500_000_000));
        assert_eq!(u32::from_le_bytes(p1.data[0..4].try_into().unwrap()), 24_000);
        assert_eq!(u32::from_le_bytes(p1.data[4..8].try_into().unwrap()), 8);
        assert!(reader.next_packet().is_none());

        // Seek back to 1.2s -> lands on frame 1; seek to 0 -> frame 0.
        reader.seek(1_200_000_000, None);
        assert_eq!(reader.next_packet().unwrap().pts_ns, 1_000_000_000);
        reader.seek(0, None);
        assert_eq!(reader.next_packet().unwrap().pts_ns, 0);
    }

    #[test]
    fn opens_decoder_from_full_and_compact_codec_private() {
        let info = ApeStreamInfo {
            version: 3990,
            level: 5000,
            flags: 0,
            channels: 2,
            bits: 24,
            blocks_per_frame: 73728,
            sample_rate: 44_100,
        };
        let track = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_APE".to_string(),
            codec_private: Some(info.to_bytes()),
            sample_rate: 44_100.0,
            channels: 2,
            bit_depth: Some(24),
            ..Default::default()
        };
        let mut dec = open(&track).expect("open A_APE decoder");
        assert_eq!(dec.sample_rate(), 44_100.0);
        assert_eq!(dec.channels(), 2);
        assert_eq!(dec.speakers(), &[speaker::LEFT, speaker::RIGHT]);

        // Decode a stereo silence frame (CRC top bit set, flags = 3).
        let pkt = make_packet(64, 0, &[0x8000_0000, 3, 0, 0]);
        let pcm = dec.decode(&pkt).expect("decode silence frame");
        assert_eq!(pcm.len(), 128);
        assert!(pcm.iter().all(|&s| s == 0.0));

        // 6-byte bare Matroska codec_private (version 3980, level 2000, flags 1 => 8-bit mono).
        let compact = Track {
            number: 1,
            kind: TrackKind::Audio,
            codec_id: "A_APE".to_string(),
            codec_private: Some(vec![0x8C, 0x0F, 0xD0, 0x07, 0x01, 0x00]),
            sample_rate: 22_050.0,
            channels: 1,
            bit_depth: None,
            ..Default::default()
        };
        let dec = open(&compact).expect("open compact A_APE");
        assert_eq!(dec.channels(), 1);
        assert_eq!(dec.speakers(), &[speaker::CENTER]);

        // Insane (5000) is invalid before 3.93.
        let bad = ApeStreamInfo {
            version: 3920,
            level: 5000,
            flags: 0,
            channels: 2,
            bits: 16,
            blocks_per_frame: 73728,
            sample_rate: 44_100,
        };
        assert!(!bad.is_decodable());
        assert!(ApeDecoder::new(&bad).is_none());

        // Wrong codec_id rejected.
        let mut wrong = track;
        wrong.codec_id = "A_FLAC".to_string();
        assert!(open(&wrong).is_none());
    }

    #[test]
    fn short_and_damaged_packets_are_safe_across_versions() {
        let versions_and_levels: &[(u16, u16, u16, u16)] = &[
            (3800, 1000, 1, 8),
            (3800, 3000, 2, 16),
            (3850, 4000, 2, 16),
            (3890, 2000, 2, 16),
            (3900, 2000, 2, 16),
            (3920, 4000, 2, 16),
            (3940, 3000, 2, 16),
            (3970, 5000, 2, 24),
            (3980, 4000, 1, 16),
            (3990, 5000, 2, 24),
        ];

        for &(version, level, channels, bits) in versions_and_levels {
            let info = ApeStreamInfo {
                version,
                level,
                flags: 0,
                channels,
                bits,
                blocks_per_frame: 4608,
                sample_rate: 44_100,
            };
            let mut dec = ApeDecoder::new(&info).expect("construct decoder");

            // Empty, too short, zero blocks, huge blocks, misaligned start bit.
            assert!(dec.decode(&[]).is_none());
            assert!(dec.decode(&[0u8; 7]).is_none());
            assert!(dec.decode(&make_packet(0, 0, &[0, 0, 0])).is_none());
            assert!(dec.decode(&make_packet(1 << 25, 0, &[0, 0, 0])).is_none());
            if version >= 3900 {
                assert!(dec.decode(&make_packet(16, 3, &[0, 0, 0, 0])).is_none());
                assert!(dec.decode(&make_packet(16, 32, &[0, 0, 0, 0])).is_none());
            }

            // Truncated payload and all-zero / all-FF / patterned garbage payloads must not panic.
            let _ = dec.decode(&make_packet(16, 0, &[]));
            let _ = dec.decode(&make_packet(16, 0, &[0]));
            let _ = dec.decode(&make_packet(128, 0, &[0u32; 32]));
            let _ = dec.decode(&make_packet(128, 0, &[u32::MAX; 32]));
            let pattern: Vec<u32> = (0..64u32).map(|i| i.wrapping_mul(0x9E37_79B9)).collect();
            let _ = dec.decode(&make_packet(128, 0, &pattern));

            // Pseudo-stereo flag (bit 2) with silence flag (bit 0) decodes cleanly to zeros.
            let mut silence_pkt = make_packet(32, 0, &[0x8000_0000, 4 | 1, 0, 0]);
            if version <= 3820 {
                // Pre-3.83 has no flags word; still must be safe.
                let _ = dec.decode(&silence_pkt);
            } else {
                let pcm = dec.decode(&silence_pkt).expect("pseudo-stereo silence");
                assert_eq!(pcm.len(), 32 * channels as usize);
                assert!(pcm.iter().all(|&s| s == 0.0));
            }
            silence_pkt.truncate(10);
            let _ = dec.decode(&silence_pkt);
        }
    }

    #[test]
    fn prediction_stages_and_pre381_start_bits() {
        // Verify adaptive stages (both fixed-step 3.93-3.97 and dynamic 3.98+) and predictors
        // reconstruct deterministic non-zero sequences without overflow.
        let mut stage_old = ApeAdaptiveStage::new(16, 11, true);
        let mut stage_new = ApeAdaptiveStage::new(16, 11, false);
        let mut a = vec![100, -50, 25, -12, 300, -150, 0, 75, 40, -20, 10, -5, 1, -1, 0, 0];
        let mut b = a.clone();
        stage_old.run(&mut a);
        stage_new.run(&mut b);
        assert_eq!(a[0], 100);
        assert_eq!(b[0], 100);

        let mut pred = ApeModernPredictor::new();
        let mut mid = vec![10, -20, 30, -40, 50, -60, 70, -80];
        let mut side = vec![5, 15, -25, 35, -45, 55, -65, 75];
        assert!(pred.stereo395(&mut mid, &mut side, false, true));

        let mut scratch = [0i32; 256];
        let mut old_a = vec![1, 2, 3, 4, 5, 6, 7, 8];
        let mut old_b = vec![-1, -2, -3, -4, -5, -6, -7, -8];
        old_frame(&mut old_a, Some(&mut old_b), 4000, 3850, &mut scratch);
        assert_ne!(old_a, vec![0; 8]);

        // Pre-3.81 file with start_bits table (2 frames, second frame starts 12 bits into its word).
        let mut raw = Vec::new();
        raw.extend_from_slice(b"MAC ");
        raw.extend_from_slice(&3800u16.to_le_bytes());
        raw.extend_from_slice(&2000u16.to_le_bytes()); // normal
        raw.extend_from_slice(&32u16.to_le_bytes()); // headerless WAV
        raw.extend_from_slice(&1u16.to_le_bytes()); // mono
        raw.extend_from_slice(&44_100u32.to_le_bytes());
        raw.extend_from_slice(&0u32.to_le_bytes()); // wav_header_bytes
        raw.extend_from_slice(&0u32.to_le_bytes()); // wav_tail_bytes
        raw.extend_from_slice(&2u32.to_le_bytes()); // frames
        raw.extend_from_slice(&500u32.to_le_bytes()); // final_blocks
        assert_eq!(raw.len(), 32);
        let first_frame = 32 + 8 + 2; // header + 2*4 seek table + 2 start_bits
        raw.extend_from_slice(&(first_frame as u32).to_le_bytes());
        raw.extend_from_slice(&((first_frame + 16) as u32).to_le_bytes());
        raw.extend_from_slice(&[0u8, 12u8]); // start bits per frame
        raw.extend_from_slice(&[0u8; 32]); // two 16-byte frame payloads

        let source: Source = Arc::new(MemorySource(raw.into()));
        let mut reader = open_reader(source, "ape").expect("open v3.80 reader");
        let p0 = reader.next_packet().expect("v3.80 frame 0");
        let p1 = reader.next_packet().expect("v3.80 frame 1");
        assert_eq!(u32::from_le_bytes(p0.data[4..8].try_into().unwrap()), 0);
        // Frame 0 got +4 bytes because frame 1 has non-zero start_bit (12).
        assert_eq!(p0.data.len(), 8 + 20);
        assert_eq!(u32::from_le_bytes(p1.data[4..8].try_into().unwrap()), 12);
    }
}
