//! AMR-NB (`A_AMR/NB`, `A_QUICKTIME/samr`) and AMR-WB (`A_AMR/WB`, `A_QUICKTIME/sawb`)
//! fixed-point 3GPP speech decoders and standalone `.amr` / `.awb` file reader.

pub mod fixed;
pub mod nb;
pub mod nb_tables;
pub mod reader;
pub mod tables;
pub mod wb;
pub mod wb_tables;

use dovo_base::io::Source;
use dovo_base::samples::speakers;
use super::AudioDecoder;
use crate::types::{Reader, Track};
use fixed::AmrFrameKind;

/// Opens an AMR-NB or AMR-WB software audio decoder for `track`, or `None` for other codecs.
pub fn open(track: &Track) -> Option<Box<dyn AudioDecoder>> {
    let wideband = match track.codec_id.as_str() {
        "A_AMR/NB" | "A_QUICKTIME/samr" => false,
        "A_AMR/WB" | "A_QUICKTIME/sawb" => true,
        _ => return None,
    };
    // Multichannel storage files carry `AMR_MC<channels>` in codec_private; 3GP/MP4 sample entries
    // claim two channels in their box header even though the stream is mono.
    let mut channels = 1usize;
    if let Some(tag) = track.codec_private.as_deref()
        && tag.len() == reader::MULTICHANNEL_TAG.len() + 1
        && tag.starts_with(reader::MULTICHANNEL_TAG)
    {
        channels = (tag[tag.len() - 1] as usize).clamp(1, 8);
    }
    AmrDecoder::new(wideband, channels).map(|d| Box::new(d) as Box<dyn AudioDecoder>)
}

/// Reads MSB-first fields from a frame's parameter bits, held one bit per byte in parameter order
/// after unpacking from storage order (not a packed bitstream); zeros past the end.
pub(crate) struct ParamBits<'a> {
    bits: &'a [u8],
    at: usize,
}

impl<'a> ParamBits<'a> {
    pub(crate) fn new(bits: &'a [u8]) -> Self {
        Self { bits, at: 0 }
    }

    pub(crate) fn read(&mut self, n: usize) -> i16 {
        let mut v = 0i16;
        for _ in 0..n {
            let b = self.bits.get(self.at).map_or(0, |&b| b as i16);
            v = (v << 1) | b;
            self.at += 1;
        }
        v
    }
}

/// Opens a container reader for raw `.amr` / `.awb` storage files.
pub fn open_reader(source: Source, ext: &str) -> Option<Box<dyn Reader>> {
    reader::open_reader(source, ext)
}

/// Software decoder turning AMR-NB or AMR-WB storage packets (one or more frames) into `f32` PCM.
pub struct AmrDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    wideband: bool,
    lanes: Vec<AmrFrameDecoder>,
    per_channel: Vec<Vec<i16>>,
    pcm: Vec<f32>,
}

impl AmrDecoder {
    pub fn new(wideband: bool, channels: usize) -> Option<Self> {
        let speakers = speakers::wave_default(channels)?;
        let sample_rate = if wideband { 16_000.0 } else { 8_000.0 };
        let frame_len = if wideband { wb::FRAME_LENGTH } else { nb::FRAME_LENGTH };
        let lanes = (0..channels).map(|_| AmrFrameDecoder::new(wideband)).collect();
        let per_channel = (0..channels).map(|_| Vec::with_capacity(frame_len)).collect();
        Some(Self {
            sample_rate,
            channels,
            speakers,
            wideband,
            lanes,
            per_channel,
            pcm: Vec::with_capacity(frame_len * channels),
        })
    }
}

impl AudioDecoder for AmrDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn frames_per_packet(&self) -> usize {
        if self.wideband { wb::FRAME_LENGTH } else { nb::FRAME_LENGTH }
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        for ch in &mut self.per_channel {
            ch.clear();
        }
        let mut at = 0usize;
        let mut lane = 0usize;
        while at < packet.len() {
            let size = reader::frame_size(packet[at], self.wideband);
            if at + size > packet.len() {
                break;
            }
            self.lanes[lane].decode_into(
                packet[at],
                &packet[at + 1..at + size],
                &mut self.per_channel[lane],
            );
            at += size;
            lane = (lane + 1) % self.channels;
        }
        let frames = self.per_channel.iter().map(Vec::len).min().unwrap_or(0);
        if frames == 0 {
            return None;
        }
        let total = frames * self.channels;
        self.pcm.resize(total, 0.0);
        for (c, src) in self.per_channel.iter().enumerate() {
            for (i, &sample) in src.iter().take(frames).enumerate() {
                self.pcm[i * self.channels + c] = sample as f32 / 32768.0;
            }
        }
        Some(&self.pcm[..total])
    }

    fn reset(&mut self) {
        for lane in &mut self.lanes {
            lane.reset();
        }
    }
}

enum CoreDecoder {
    Narrow(Box<nb::AmrNbSpeechDecoder>),
    Wide(Box<wb::AmrWbSpeechDecoder>),
}

/// One channel's frame layer: frame types, storage bit order, homing frames, and output masking.
struct AmrFrameDecoder {
    core: CoreDecoder,
    /// Parameter bits of the last frame that carried any (SID/empty frames leave the rest intact).
    bits: [u8; 477],
    last_mode: usize,
    /// Whether the last frame was a decoder homing frame (a fresh decoder counts as homed).
    homed: bool,
}

impl AmrFrameDecoder {
    fn new(wideband: bool) -> Self {
        let core = if wideband {
            CoreDecoder::Wide(Box::default())
        } else {
            CoreDecoder::Narrow(Box::default())
        };
        Self { core, bits: [0; 477], last_mode: 0, homed: true }
    }

    fn reset(&mut self) {
        self.bits.fill(0);
        self.last_mode = 0;
        self.homed = true;
        match &mut self.core {
            CoreDecoder::Narrow(d) => d.reset(),
            CoreDecoder::Wide(d) => d.reset(),
        }
    }

    fn decode_into(&mut self, toc: u8, payload: &[u8], out: &mut Vec<i16>) {
        match &self.core {
            CoreDecoder::Narrow(_) => {
                let mut frame = [0i16; nb::FRAME_LENGTH];
                self.decode_narrow(toc, payload, &mut frame);
                out.extend_from_slice(&frame);
            }
            CoreDecoder::Wide(_) => {
                let mut frame = [0i16; wb::FRAME_LENGTH];
                self.decode_wide(toc, payload, &mut frame);
                out.extend_from_slice(&frame);
            }
        }
    }

    /// Scatters `count` payload bits from storage order into parameter order.
    fn unpack(&mut self, payload: &[u8], count: usize, order: Option<&[i16]>) {
        for k in 0..count {
            let bit = payload_bit(payload, k);
            let dst = match order {
                Some(map) => map[k] as usize,
                None => k,
            };
            self.bits[dst] = bit;
        }
    }

    /// Reads fields of `widths` bits MSB-first from parameter bits into `dst`.
    fn read_fields(&self, widths: &[i16], dst: &mut [i16; 60]) -> usize {
        let mut r = ParamBits::new(&self.bits);
        for (slot, &w) in dst.iter_mut().zip(widths) {
            *slot = r.read(w as usize);
        }
        widths.len()
    }

    fn is_homing(&self, pattern: &[u8], bit_count: usize, skip_wb_high_band: bool) -> bool {
        for k in 0..bit_count {
            if skip_wb_high_band && is_wb_2385_high_band_gain_bit(k) {
                continue;
            }
            let expected = (pattern[k >> 3] >> (7 - (k & 7))) & 1;
            if self.bits[k] != expected {
                return false;
            }
        }
        true
    }

    fn decode_narrow(&mut self, toc: u8, payload: &[u8], out: &mut [i16; nb::FRAME_LENGTH]) {
        let ft = ((toc >> 3) & 0x0F) as usize;
        let good = ((toc >> 2) & 1) == 1;
        let (kind, mode) = if ft < 8 {
            self.unpack(payload, reader::NARROWBAND_BITS[ft], Some(nb_tables::STORAGE_ORDER[ft]));
            (if good { AmrFrameKind::Speech } else { AmrFrameKind::SpeechBad }, ft)
        } else if ft == 8 {
            self.unpack(payload, 35, None);
            let update = payload_bit(payload, 35) == 1;
            // 3-bit mode indication is sent LSB first.
            let m = payload_bit(payload, 36) as usize
                | ((payload_bit(payload, 37) as usize) << 1)
                | ((payload_bit(payload, 38) as usize) << 2);
            let k = if good {
                if update { AmrFrameKind::SidUpdate } else { AmrFrameKind::SidFirst }
            } else {
                AmrFrameKind::SidBad
            };
            (k, m)
        } else {
            (AmrFrameKind::NoData, self.last_mode)
        };
        if kind != AmrFrameKind::NoData {
            self.last_mode = mode;
        }
        let homing_bits = nb_tables::HOMING_FRAMES[mode];
        let mut homing = false;
        if self.homed {
            homing = self.is_homing(homing_bits, nb_tables::HOMING_FIRST_SUBFRAME_BITS[mode], false);
        }
        if homing && self.homed {
            out.fill(8);
        } else {
            let layout = if matches!(kind, AmrFrameKind::SidUpdate | AmrFrameKind::SidBad) {
                nb_tables::FIELD_BITS[8]
            } else {
                nb_tables::FIELD_BITS[mode]
            };
            let mut params = [0i16; 60];
            let n = self.read_fields(layout, &mut params);
            if let CoreDecoder::Narrow(narrow) = &mut self.core {
                narrow.decode(mode, kind, &params[..n], out);
            }
        }
        if !self.homed {
            let total_bits: usize = nb_tables::FIELD_BITS[mode].iter().map(|&w| w as usize).sum();
            homing = self.is_homing(homing_bits, total_bits, false);
        }
        if homing && let CoreDecoder::Narrow(narrow) = &mut self.core {
            narrow.reset();
        }
        self.homed = homing;
    }

    fn decode_wide(&mut self, toc: u8, payload: &[u8], out: &mut [i16; wb::FRAME_LENGTH]) {
        let ft = ((toc >> 3) & 0x0F) as usize;
        let good = ((toc >> 2) & 1) == 1;
        let mut mode = self.last_mode;
        let kind = if ft < 9 {
            self.unpack(payload, reader::WIDEBAND_BITS[ft], Some(wb_tables::STORAGE_ORDER[ft]));
            mode = ft;
            if good { AmrFrameKind::Speech } else { AmrFrameKind::SpeechBad }
        } else if ft == 9 {
            self.unpack(payload, 35, Some(wb_tables::STORAGE_ORDER[9]));
            if good {
                if payload_bit(payload, 35) == 1 {
                    AmrFrameKind::SidUpdate
                } else {
                    AmrFrameKind::SidFirst
                }
            } else {
                AmrFrameKind::SidBad
            }
        } else if ft == 14 {
            AmrFrameKind::SpeechLost
        } else {
            AmrFrameKind::NoData
        };
        self.last_mode = mode;

        let homing_bits = wb_tables::HOMING_FRAMES[mode];
        let mut homing = false;
        let empty = matches!(kind, AmrFrameKind::NoData | AmrFrameKind::SpeechLost);
        if !empty && self.homed {
            homing = if mode == 8 {
                self.is_homing(homing_bits, 473, true)
            } else {
                self.is_homing(homing_bits, wb_tables::HOMING_FIRST_SUBFRAME_BITS[mode], false)
            };
        }
        if homing && self.homed {
            out.fill(8);
        } else if let CoreDecoder::Wide(wide) = &mut self.core {
            wide.decode(mode, kind, &self.bits, out);
        }
        for s in out.iter_mut() {
            *s &= !3;
        }
        if !self.homed {
            homing = if mode == 8 {
                self.is_homing(homing_bits, 473, true)
            } else {
                self.is_homing(homing_bits, reader::WIDEBAND_BITS[mode], false)
            };
        }
        if homing && let CoreDecoder::Wide(wide) = &mut self.core {
            wide.reset();
        }
        self.homed = homing;
    }
}

#[inline]
fn payload_bit(payload: &[u8], k: usize) -> u8 {
    let byte = k >> 3;
    if byte < payload.len() { (payload[byte] >> (7 - (k & 7))) & 1 } else { 0 }
}

/// The 23.85 kbit/s high-band gain bit positions ignored by the WB homing test (4 per subframe).
#[inline]
const fn is_wb_2385_high_band_gain_bit(k: usize) -> bool {
    (k >= 152 && k < 156)
        || (k >= 258 && k < 262)
        || (k >= 367 && k < 371)
        || (k >= 473 && k < 477)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::MemorySource;
    use super::*;
    use crate::types::{Container, TrackKind};

    fn pack_nb_homing_frame(mode: usize) -> Vec<u8> {
        let total_bits = reader::NARROWBAND_BITS[mode];
        let order = nb_tables::STORAGE_ORDER[mode];
        let pattern = nb_tables::HOMING_FRAMES[mode];
        let size = reader::NARROWBAND_SIZE[mode];
        let mut out = vec![0u8; size];
        // TOC: FT = mode, Q = 1 (good frame).
        out[0] = ((mode as u8) << 3) | 0x04;
        for k in 0..total_bits {
            let param_bit = order[k] as usize;
            let bit = (pattern[param_bit >> 3] >> (7 - (param_bit & 7))) & 1;
            if bit != 0 {
                out[1 + (k >> 3)] |= 1 << (7 - (k & 7));
            }
        }
        out
    }

    fn pack_wb_homing_frame(mode: usize) -> Vec<u8> {
        let total_bits = reader::WIDEBAND_BITS[mode];
        let order = wb_tables::STORAGE_ORDER[mode];
        let pattern = wb_tables::HOMING_FRAMES[mode];
        let size = reader::WIDEBAND_SIZE[mode];
        let mut out = vec![0u8; size];
        out[0] = ((mode as u8) << 3) | 0x04;
        for k in 0..total_bits {
            let param_bit = order[k] as usize;
            let bit = (pattern[param_bit >> 3] >> (7 - (param_bit & 7))) & 1;
            if bit != 0 {
                out[1 + (k >> 3)] |= 1 << (7 - (k & 7));
            }
        }
        out
    }

    #[test]
    fn header_sniffing() {
        assert_eq!(
            reader::parse_header(b"#!AMR\nrest"),
            Some(reader::AmrHeader { wideband: false, channels: 1, size: 6 })
        );
        assert_eq!(
            reader::parse_header(b"#!AMR-WB\nrest"),
            Some(reader::AmrHeader { wideband: true, channels: 1, size: 9 })
        );
        assert_eq!(
            reader::parse_header(b"#!AMR_MC1.0\n\x00\x00\x00\x02"),
            Some(reader::AmrHeader { wideband: false, channels: 2, size: 16 })
        );
        assert_eq!(
            reader::parse_header(b"#!AMR-WB_MC1.0\n\x00\x00\x00\x06"),
            Some(reader::AmrHeader { wideband: true, channels: 6, size: 19 })
        );
        assert_eq!(reader::parse_header(b"#!AMR_MC1.0\n\x00\x00\x00\x00"), None);
        assert_eq!(reader::parse_header(b"RIFF\x00\x00\x00\x00WAVE"), None);
    }

    #[test]
    fn open_supported_codecs() {
        for (codec_id, rate, fpp) in [
            ("A_AMR/NB", 8000.0, 160),
            ("A_QUICKTIME/samr", 8000.0, 160),
            ("A_AMR/WB", 16000.0, 320),
            ("A_QUICKTIME/sawb", 16000.0, 320),
        ] {
            let track = Track {
                codec_id: codec_id.to_string(),
                channels: 2, // 3GP boxes claim 2; must decode mono without AMR_MC tag.
                ..Track::default()
            };
            let dec = open(&track).expect("decoder should open");
            assert_eq!(dec.sample_rate(), rate);
            assert_eq!(dec.channels(), 1);
            assert_eq!(dec.frames_per_packet(), fpp);
        }

        let mc_track = Track {
            codec_id: "A_AMR/NB".to_string(),
            channels: 2,
            codec_private: Some(b"AMR_MC\x02".to_vec()),
            ..Track::default()
        };
        let mc_dec = open(&mc_track).expect("multichannel decoder should open");
        assert_eq!(mc_dec.channels(), 2);

        let other = Track { codec_id: "A_AAC".to_string(), ..Track::default() };
        assert!(open(&other).is_none());
    }

    #[test]
    fn reader_nb_and_wb_scan_and_seek() {
        // Build a 3-frame AMR-NB file: mode 7 (32B), SID (6B), NO_DATA (1B).
        let mut nb_bytes = b"#!AMR\n".to_vec();
        nb_bytes.extend_from_slice(&pack_nb_homing_frame(7));
        nb_bytes.extend_from_slice(&[(8 << 3) | 0x04, 0, 0, 0, 0, 0]);
        nb_bytes.push((15 << 3) | 0x04);

        let src: Source = Arc::new(MemorySource(nb_bytes.into()));
        let mut r = open_reader(src, "amr").expect("NB reader should open");
        assert_eq!(r.container(), Container::AudioFile);
        assert_eq!(r.tracks().len(), 1);
        assert_eq!(r.tracks()[0].kind, TrackKind::Audio);
        assert_eq!(r.tracks()[0].codec_id, "A_AMR/NB");
        assert_eq!(r.tracks()[0].sample_rate, 8000.0);
        assert_eq!(r.duration_ns(), 60_000_000);

        let p0 = r.next_packet().unwrap();
        assert_eq!(p0.pts_ns, 0);
        assert_eq!(p0.duration_ns, Some(20_000_000));
        assert_eq!(p0.data.len(), 32);
        let p1 = r.next_packet().unwrap();
        assert_eq!(p1.pts_ns, 20_000_000);
        assert_eq!(p1.data.len(), 6);
        let p2 = r.next_packet().unwrap();
        assert_eq!(p2.pts_ns, 40_000_000);
        assert_eq!(p2.data.len(), 1);
        assert!(r.next_packet().is_none());

        r.seek(25_000_000, None);
        let ps = r.next_packet().unwrap();
        assert_eq!(ps.pts_ns, 20_000_000);

        // Build a 2-frame AMR-WB file with a leading ID3v2 header.
        let mut wb_bytes = vec![b'I', b'D', b'3', 3, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0];
        wb_bytes.extend_from_slice(b"#!AMR-WB\n");
        wb_bytes.extend_from_slice(&pack_wb_homing_frame(0));
        wb_bytes.push((15 << 3) | 0x04);
        let src_wb: Source = Arc::new(MemorySource(wb_bytes.into()));
        let mut rw = open_reader(src_wb, "awb").expect("WB reader should open");
        assert_eq!(rw.tracks()[0].codec_id, "A_AMR/WB");
        assert_eq!(rw.tracks()[0].sample_rate, 16000.0);
        assert_eq!(rw.duration_ns(), 40_000_000);
        assert_eq!(rw.next_packet().unwrap().data.len(), 18);
        assert_eq!(rw.next_packet().unwrap().data.len(), 1);
        assert!(rw.next_packet().is_none());
    }

    #[test]
    fn decode_nb_homing_sid_silence_and_short_packets() {
        let track = Track { codec_id: "A_AMR/NB".to_string(), ..Track::default() };
        let mut dec = open(&track).unwrap();

        // Empty and truncated packets return None without panicking.
        assert!(dec.decode(&[]).is_none());
        assert!(dec.decode(&[(7 << 3) | 0x04, 1, 2, 3]).is_none());

        // Homing frame on a freshly reset (homed) decoder yields constant 8 / 32768.0.
        let homing = pack_nb_homing_frame(7);
        let samples = dec.decode(&homing).unwrap();
        assert_eq!(samples.len(), nb::FRAME_LENGTH);
        let expected = 8.0 / 32768.0;
        assert!(samples.iter().all(|&s| (s - expected).abs() < 1e-7));

        // Decode a speech frame across every NB mode (0..8), plus SID_FIRST, SID_UPDATE, NO_DATA.
        for mode in 0..8 {
            let mut pkt = vec![0u8; reader::NARROWBAND_SIZE[mode]];
            pkt[0] = ((mode as u8) << 3) | 0x04;
            let pcm = dec.decode(&pkt).unwrap();
            assert_eq!(pcm.len(), nb::FRAME_LENGTH);
            assert!(pcm.iter().all(|s| s.is_finite() && (-1.0..=1.0).contains(s)));
        }

        // SID_FIRST (bit 35 = 0), SID_UPDATE (bit 35 = 1), SID_BAD (Q = 0), NO_DATA (FT = 15).
        let sid_first = [(8 << 3) | 0x04, 0, 0, 0, 0, 0];
        let sid_update = [(8 << 3) | 0x04, 0, 0, 0, 0, 0x10];
        let sid_bad = [8 << 3, 0, 0, 0, 0, 0];
        let no_data = [(15 << 3) | 0x04];
        for pkt in [&sid_first[..], &sid_update[..], &sid_bad[..], &no_data[..]] {
            let pcm = dec.decode(pkt).unwrap();
            assert_eq!(pcm.len(), nb::FRAME_LENGTH);
            assert!(pcm.iter().all(|s| s.is_finite()));
        }

        // Two concatenated frames in one packet (as in 3GP/MP4).
        let mut multi = Vec::new();
        multi.extend_from_slice(&sid_update);
        multi.extend_from_slice(&no_data);
        assert_eq!(dec.decode(&multi).unwrap().len(), nb::FRAME_LENGTH * 2);

        dec.reset();
        let after_reset = dec.decode(&homing).unwrap();
        assert!(after_reset.iter().all(|&s| (s - expected).abs() < 1e-7));
    }

    #[test]
    fn decode_wb_homing_sid_silence_and_short_packets() {
        let track = Track { codec_id: "A_AMR/WB".to_string(), ..Track::default() };
        let mut dec = open(&track).unwrap();

        assert!(dec.decode(&[]).is_none());
        assert!(dec.decode(&[(8 << 3) | 0x04, 0, 1, 2]).is_none());

        // Homing frame on fresh WB decoder yields 8 / 32768.0 (also verify mode 8 with ignored bits).
        let mut homing8 = pack_wb_homing_frame(8);
        let samples = dec.decode(&homing8).unwrap();
        assert_eq!(samples.len(), wb::FRAME_LENGTH);
        let expected = 8.0 / 32768.0;
        assert!(samples.iter().all(|&s| (s - expected).abs() < 1e-7));

        // Decode every WB speech mode (0..9), SID_FIRST, SID_UPDATE, SPEECH_LOST (FT=14), NO_DATA (FT=15).
        for mode in 0..9 {
            let mut pkt = vec![0u8; reader::WIDEBAND_SIZE[mode]];
            pkt[0] = ((mode as u8) << 3) | 0x04;
            let pcm = dec.decode(&pkt).unwrap();
            assert_eq!(pcm.len(), wb::FRAME_LENGTH);
            assert!(pcm.iter().all(|s| s.is_finite() && (-1.0..=1.0).contains(s)));
        }

        let sid_first = [(9 << 3) | 0x04, 0, 0, 0, 0, 0];
        let sid_update = [(9 << 3) | 0x04, 0, 0, 0, 0, 0x10];
        let sid_bad = [9 << 3, 0, 0, 0, 0, 0];
        let speech_lost = [(14 << 3) | 0x04];
        let no_data = [(15 << 3) | 0x04];
        for pkt in [&sid_first[..], &sid_update[..], &sid_bad[..], &speech_lost[..], &no_data[..]] {
            let pcm = dec.decode(pkt).unwrap();
            assert_eq!(pcm.len(), wb::FRAME_LENGTH);
            assert!(pcm.iter().all(|s| s.is_finite()));
        }

        // After reset, homing frame matches again.
        dec.reset();
        // Flip a trailing padding bit outside 477 bits; still homing.
        homing8[60] ^= 0x01;
        let samples_after = dec.decode(&homing8).unwrap();
        assert!(samples_after.iter().all(|&s| (s - expected).abs() < 1e-7));
    }

    #[test]
    fn decode_multichannel_and_bad_frame_concealment() {
        // 2-channel AMR-NB storage file with two frame blocks.
        let mut mc = b"#!AMR_MC1.0\n\x00\x00\x00\x02".to_vec();
        let f0 = pack_nb_homing_frame(0);
        let f1 = [(8 << 3) | 0x04, 0, 0, 0, 0, 0x10];
        mc.extend_from_slice(&f0);
        mc.extend_from_slice(&f0);
        mc.extend_from_slice(&f1);
        mc.extend_from_slice(&f1);

        let src: Source = Arc::new(MemorySource(mc.into()));
        let mut r = open_reader(src, "amr").expect("MC reader should open");
        assert_eq!(r.tracks()[0].channels, 2);
        assert_eq!(r.duration_ns(), 40_000_000);

        let mut dec = open(&r.tracks()[0]).expect("MC decoder should open");
        assert_eq!(dec.channels(), 2);
        let p0 = r.next_packet().unwrap();
        let pcm0 = dec.decode(&p0.data).unwrap();
        assert_eq!(pcm0.len(), nb::FRAME_LENGTH * 2);

        // Exercise bad-frame concealment on both NB and WB (multiple consecutive SpeechBad frames).
        let mut nb_dec = open(&Track { codec_id: "A_AMR/NB".into(), ..Track::default() }).unwrap();
        let mut wb_dec = open(&Track { codec_id: "A_AMR/WB".into(), ..Track::default() }).unwrap();
        let mut bad_nb = vec![0x55u8; reader::NARROWBAND_SIZE[7]];
        bad_nb[0] = 7 << 3; // Q = 0 (bad speech frame)
        let mut bad_wb = vec![0xAAu8; reader::WIDEBAND_SIZE[8]];
        bad_wb[0] = 8 << 3; // Q = 0 (bad speech frame)
        for _ in 0..8 {
            assert_eq!(nb_dec.decode(&bad_nb).unwrap().len(), nb::FRAME_LENGTH);
            assert_eq!(wb_dec.decode(&bad_wb).unwrap().len(), wb::FRAME_LENGTH);
        }
    }
}
