//! Raw DV file reader (`.dv`, `.dif`, IEC 61834 / SMPTE 314M / SMPTE 370M).
//!
//! Reads back-to-back DV frames of fixed 80-byte DIF blocks, emitting each frame as a `V_DV`
//! video packet and deshuffling its audio DIF blocks into 16-bit little-endian stereo PCM.

use dovo_base::io::Source;
use crate::types::{Container, Packet, Reader, Track, TrackKind};

/// Chroma subsampling of a DV profile.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DvSampling {
    S411,
    S420,
    S422,
}

/// Frame geometry and system parameters of a DV format variant.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DvProfile {
    pub frame_size: usize,
    pub sequences: usize,
    pub channels: usize,
    pub width: usize,
    pub height: usize,
    pub sampling: DvSampling,
    /// DCT blocks per macroblock (6 for SD, 8 for DVCPRO HD).
    pub blocks: usize,
    pub hd: bool,
    pub five_two_five: bool,
    /// Frame duration as a rational `(num, den)` in seconds (e.g. `(1001, 30000)`).
    pub rate: (u32, u32),
    /// Sample aspect ratios for 4:3 and 16:9 pictures.
    pub aspect: [(u32, u32); 2],
}

impl DvProfile {
    /// Detects the DV profile from a frame's DIF header and video auxiliary pack.
    pub fn of(b: &[u8], previous: Option<DvProfile>) -> Option<DvProfile> {
        if b.len() < 80 * 6 {
            return None;
        }
        let dsf = b[3] >> 7;
        let vaux = b[80 * 5 + 48 + 3];
        let stype = vaux & 0x1F;
        let pal = (vaux & 0x20) != 0;
        let apt = b[4] & 7;
        const NTSC_ASPECT: [(u32, u32); 2] = [(8, 9), (32, 27)];
        const PAL_ASPECT: [(u32, u32); 2] = [(16, 15), (64, 45)];
        const NTSC_RATE: (u32, u32) = (1001, 30000);
        const PAL_RATE: (u32, u32) = (1, 25);

        let sd = |pal625: bool, sampling: DvSampling, frame_size: usize, channels: usize| DvProfile {
            frame_size,
            sequences: if pal625 { 12 } else { 10 },
            channels,
            width: 720,
            height: if pal625 { 576 } else { 480 },
            sampling,
            blocks: 6,
            hd: false,
            five_two_five: !pal625,
            rate: if pal625 { PAL_RATE } else { NTSC_RATE },
            aspect: if pal625 { PAL_ASPECT } else { NTSC_ASPECT },
        };
        let hd = |pal625: bool,
                  width: usize,
                  height: usize,
                  channels: usize,
                  frame_size: usize,
                  rate: (u32, u32),
                  wide_aspect: (u32, u32)| DvProfile {
            frame_size,
            sequences: if pal625 { 12 } else { 10 },
            channels,
            width,
            height,
            sampling: DvSampling::S422,
            blocks: 8,
            hd: true,
            five_two_five: !pal625,
            rate,
            aspect: [(1, 1), wide_aspect],
        };

        // 625/50 4:1:1 (25 Mb/s professional variant) is flagged by the application ID.
        if dsf == 1 && stype == 0 && apt != 0 {
            return Some(sd(true, DvSampling::S411, 144_000, 1));
        }
        if dsf == 0 && pal && stype == 0 && b.len() == 144_000 {
            return Some(sd(true, DvSampling::S420, 144_000, 1));
        }
        match (dsf, stype) {
            (0, 0) => return Some(sd(false, DvSampling::S411, 120_000, 1)),
            (1, 0) | (1, 1) => return Some(sd(true, DvSampling::S420, 144_000, 1)),
            (0, 4) => return Some(sd(false, DvSampling::S422, 240_000, 2)),
            (1, 4) => return Some(sd(true, DvSampling::S422, 288_000, 2)),
            (0, 0x14) => return Some(hd(false, 1280, 1080, 4, 480_000, NTSC_RATE, (3, 2))),
            (1, 0x14) => return Some(hd(true, 1440, 1080, 4, 576_000, PAL_RATE, (4, 3))),
            (0, 0x18) => return Some(hd(false, 960, 720, 2, 240_000, (1001, 60000), (4, 3))),
            (1, 0x18) => return Some(hd(true, 960, 720, 2, 288_000, (1, 50), (4, 3))),
            _ => {}
        }
        if let Some(prev) = previous
            && b.len() == prev.frame_size
        {
            return Some(prev);
        }
        // Some early QuickTime files leave the VAUX stype byte unset (0xFF).
        if (b[3] & 0x7F) == 0x3F && vaux == 0xFF {
            return Some(if dsf == 1 {
                sd(true, DvSampling::S420, 144_000, 1)
            } else {
                sd(false, DvSampling::S411, 120_000, 1)
            });
        }
        None
    }

    pub fn is_1080i50(&self) -> bool {
        self.hd && self.height == 1080 && !self.five_two_five
    }

    pub fn is_720p50(&self) -> bool {
        self.hd && self.height == 720 && !self.five_two_five
    }

    /// Bit budgets for each DCT block in a macroblock.
    pub fn block_bits(&self) -> &'static [usize] {
        if self.hd {
            &[80, 80, 80, 80, 80, 80, 64, 64]
        } else {
            &[112, 112, 112, 112, 80, 80]
        }
    }
}

/// Audio parameters read from a DV frame's audio source pack (0x50).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DvAudioFormat {
    pub sample_rate: u32,
    pub twelve_bit: bool,
    pub samples: usize,
}

/// DV audio DIF deshuffling and 12-bit non-linear expansion.
pub struct DvAudio;

impl DvAudio {
    /// Parses the audio source pack (0x50) of a frame, or `None` when absent/invalid.
    pub fn format(b: &[u8], p: &DvProfile) -> Option<DvAudioFormat> {
        let pack = Self::pack(b, 0x50)?;
        let frequency = ((b[pack + 4] >> 3) & 7) as usize;
        let quantization = (b[pack + 4] & 7) as usize;
        if frequency >= 3 || quantization >= 2 {
            return None;
        }
        let minimum = if p.five_two_five {
            [1580usize, 1452, 1053]
        } else {
            [1896usize, 1742, 1264]
        };
        const RATES: [u32; 3] = [48_000, 44_100, 32_000];
        Some(DvAudioFormat {
            sample_rate: RATES[frequency],
            twelve_bit: quantization == 1,
            samples: minimum[frequency] + (b[pack + 1] & 0x3F) as usize,
        })
    }

    fn pack(b: &[u8], pack_type: u8) -> Option<usize> {
        for c in 0..10usize {
            let block = if pack_type == 0x50 {
                if c & 1 == 1 { 0 } else { 3 }
            } else if c & 1 == 1 {
                1
            } else {
                4
            };
            let at = 12_000 * c + 80 * 6 + 80 * 16 * block + 3;
            if at + 4 < b.len() && b[at] == pack_type {
                return Some(at);
            }
        }
        None
    }

    /// Maps `(sequence i, audio block j)` to its deshuffled interleaved sample offset.
    fn position(i: usize, j: usize, p: &DvProfile) -> usize {
        let (half, period) = if p.five_two_five { (5, 30) } else { (6, 36) };
        let group_offset = if p.five_two_five {
            [0usize, 20, 10]
        } else {
            [0usize, 26, 16]
        };
        (6 * (i % half) + group_offset[j / 3]) % period + i / half + period * (j % 3)
    }

    /// Extracts the first stereo pair from one DV frame as interleaved 16-bit little-endian PCM.
    pub fn extract(b: &[u8], p: &DvProfile) -> Option<(Vec<u8>, DvAudioFormat)> {
        let f = Self::format(b, p)?;
        let stride = if p.five_two_five { 90 } else { 108 };
        let mut pcm = vec![0i16; f.samples * 2];
        let half = p.sequences / 2;
        for i in 0..p.sequences {
            for j in 0..9usize {
                let block = (i * 150 + 6 + j * 16) * 80;
                if block + 80 > b.len() {
                    continue;
                }
                if !f.twelve_bit {
                    for k in 0..36usize {
                        let sample = Self::position(i, j, p) + k * stride;
                        if sample >= pcm.len() {
                            continue;
                        }
                        let at = block + 8 + 2 * k;
                        let mut v = i16::from_be_bytes([b[at], b[at + 1]]);
                        if v == i16::MIN {
                            v = 0;
                        }
                        pcm[sample] = v;
                    }
                } else {
                    if i >= half {
                        continue;
                    }
                    for k in 0..24usize {
                        let at = block + 8 + 3 * k;
                        let left = ((b[at] as i32) << 4) | ((b[at + 2] as i32) >> 4);
                        let right = ((b[at + 1] as i32) << 4) | ((b[at + 2] as i32) & 0x0F);
                        let sample = Self::position(i, j, p) + k * stride;
                        if sample + 1 >= pcm.len() {
                            continue;
                        }
                        pcm[sample] = Self::expand(left);
                        pcm[sample + 1] = Self::expand(right);
                    }
                }
            }
        }
        let mut out = Vec::with_capacity(pcm.len() * 2);
        for s in pcm {
            out.extend_from_slice(&s.to_le_bytes());
        }
        Some((out, f))
    }

    /// Expands a 12-bit non-linear DV audio sample to 16-bit linear PCM (IEC 61834-4).
    pub fn expand(code: i32) -> i16 {
        if code == 0x800 {
            return 0;
        }
        let v = if code >= 0x800 { code - 0x1000 } else { code };
        let magnitude = if v < 0 { -v - 1 } else { v };
        let segment = magnitude >> 8;
        if segment < 2 {
            return v as i16;
        }
        let shift = segment - 1;
        let linear = (magnitude - 256 * shift) << shift;
        let signed = if v < 0 { -linear - 1 } else { linear };
        signed.clamp(i16::MIN as i32, i16::MAX as i32) as i16
    }
}

/// Raw DV / DIF stream reader.
pub struct DvReader {
    source: Source,
    tracks: Vec<Track>,
    duration_ns: i64,
    profile: DvProfile,
    frame_ns: i64,
    frame_count: usize,
    next: usize,
    pending_audio: Option<Packet>,
}

impl DvReader {
    pub const VIDEO_TRACK: i64 = 1;
    pub const AUDIO_TRACK: i64 = 2;

    /// Returns `true` when `head` begins with a DV DIF header block.
    pub fn sniff(head: &[u8]) -> bool {
        head.len() >= 4
            && head[0] == 0x1F
            && head[1] == 0x07
            && head[2] == 0x00
            && (head[3] & 0x7F) == 0x3F
    }

    /// Opens a raw `.dv` / `.dif` source, returning `None` if it is not a valid DV stream.
    pub fn open(source: Source, _ext: &str) -> Option<Self> {
        let size = source.size();
        if size <= 0 {
            return None;
        }
        let probe_len = size.min(576_000) as usize;
        let first = source.read(0, probe_len)?;
        if !Self::sniff(&first) {
            return None;
        }
        let profile = DvProfile::of(&first, None)?;
        if first.len() < profile.frame_size && (first.len() as i64) != size {
            return None;
        }
        let frame_ns = (profile.rate.0 as i64) * 1_000_000_000 / (profile.rate.1 as i64);
        let frame_count = (size / profile.frame_size as i64) as usize;
        if frame_count == 0 {
            return None;
        }
        let duration_ns = (frame_count as i64).saturating_mul(frame_ns);

        let mut tracks = Vec::with_capacity(2);
        tracks.push(Track {
            number: Self::VIDEO_TRACK,
            kind: TrackKind::Video,
            codec_id: "V_DV".to_string(),
            width: profile.width as i64,
            height: profile.height as i64,
            default_duration_ns: Some(frame_ns),
            interlaced: if profile.height == 720 { 2 } else { 1 },
            ..Default::default()
        });

        if first.len() >= profile.frame_size
            && let Some((_, f)) = DvAudio::extract(&first[..profile.frame_size], &profile)
        {
            tracks.push(Track {
                number: Self::AUDIO_TRACK,
                kind: TrackKind::Audio,
                codec_id: "A_PCM/INT/LIT".to_string(),
                sample_rate: f.sample_rate as f64,
                channels: 2,
                bit_depth: Some(16),
                ..Default::default()
            });
        }

        Some(Self {
            source,
            tracks,
            duration_ns,
            profile,
            frame_ns,
            frame_count,
            next: 0,
            pending_audio: None,
        })
    }
}

impl Reader for DvReader {
    fn container(&self) -> Container {
        Container::Elementary
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        self.next = if ns <= 0 {
            0
        } else {
            usize::try_from(ns / self.frame_ns)
                .unwrap_or(self.frame_count)
                .min(self.frame_count)
        };
        self.pending_audio = None;
    }

    fn next_packet(&mut self) -> Option<Packet> {
        if let Some(audio) = self.pending_audio.take() {
            return Some(audio);
        }
        if self.next >= self.frame_count {
            return None;
        }
        let offset = (self.next as i64).checked_mul(self.profile.frame_size as i64)?;
        let data = self.source.read(offset, self.profile.frame_size)?;
        let pts = (self.next as i64).saturating_mul(self.frame_ns);
        self.next += 1;
        if self.tracks.len() > 1
            && let Some((pcm, _)) = DvAudio::extract(&data, &self.profile)
        {
            self.pending_audio = Some(Packet {
                track: Self::AUDIO_TRACK,
                pts_ns: pts,
                duration_ns: Some(self.frame_ns),
                keyframe: true,
                data: pcm,
                ..Default::default()
            });
        }
        Some(Packet {
            track: Self::VIDEO_TRACK,
            pts_ns: pts,
            duration_ns: Some(self.frame_ns),
            keyframe: true,
            data,
            ..Default::default()
        })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use dovo_base::io::MemorySource;
    use super::*;

    #[test]
    fn expand_12bit_audio_endpoints() {
        assert_eq!(DvAudio::expand(0x800), 0);
        assert_eq!(DvAudio::expand(0), 0);
        assert_eq!(DvAudio::expand(0x0FF), 0x0FF);
        assert_eq!(DvAudio::expand(0x7FF), 32704);
        assert_eq!(DvAudio::expand(0x801), -32641);
        assert_eq!(DvAudio::expand(0xFFF), -1);
    }

    #[test]
    fn opens_synthetic_ntsc_dv_frame() {
        let mut frame = vec![0u8; 120_000];
        frame[0] = 0x1F;
        frame[1] = 0x07;
        frame[2] = 0x00;
        frame[3] = 0x3F; // DSF=0 (NTSC)
        frame[80 * 5 + 48 + 3] = 0x00; // STYPE=0 (DV25 4:1:1)
        let source: Source = Arc::new(MemorySource(frame.into()));
        let mut reader = DvReader::open(source, "dv").unwrap();
        assert_eq!(reader.tracks().len(), 1);
        assert_eq!(reader.tracks()[0].codec_id, "V_DV");
        assert_eq!(reader.tracks()[0].width, 720);
        assert_eq!(reader.tracks()[0].height, 480);
        let pkt = reader.next_packet().unwrap();
        assert_eq!(pkt.data.len(), 120_000);
        assert!(pkt.keyframe);
        assert!(reader.next_packet().is_none());
    }
}
