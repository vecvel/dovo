//! Opus multistream / ambisonics software decoder (RFC 6716 / RFC 7845 / RFC 8251 / RFC 8486).

pub mod celt;
pub mod celt_bands;
pub mod celt_transform;
pub mod range;
pub mod silk;
pub mod silk_math;
#[allow(clippy::excessive_precision)]
pub mod tables;

use self::celt::OpusCeltDecoder;
use self::celt_bands::celt_exp2;
use self::celt_transform::comb_filter_copy;
use self::range::OpusRangeDecoder;
use self::silk::OpusSilkDecoder;
use crate::decoders::audio::speakers::{self, ambisonics, ChannelMatrix};
use crate::decoders::audio::AudioDecoder;

pub const MAX_FRAMES: usize = 5760;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    None,
    Silk,
    Hybrid,
    Celt,
}

#[derive(Clone)]
pub struct OpusHead {
    pub channels: usize,
    pub gain_q8: i32,
    pub family: usize,
    pub streams: usize,
    pub coupled: usize,
    pub mapping: Vec<u8>,
    pub demixing: Vec<i16>,
}

impl OpusHead {
    pub fn from_channels(channels: usize) -> Option<Self> {
        if channels != 1 && channels != 2 {
            return None;
        }
        Some(Self {
            channels,
            gain_q8: 0,
            family: 0,
            streams: 1,
            coupled: channels - 1,
            mapping: (0..channels as u8).collect(),
            demixing: Vec::new(),
        })
    }

    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() < 19 || &data[..8] != b"OpusHead" || (data[8] >> 4) != 0 {
            return None;
        }
        let channels = data[9] as usize;
        let gain_q8 = i16::from_le_bytes([data[16], data[17]]) as i32;
        let family = data[18] as usize;
        if channels == 0 {
            return None;
        }
        if family == 0 {
            if channels > 2 {
                return None;
            }
            Some(Self {
                channels,
                gain_q8,
                family,
                streams: 1,
                coupled: channels - 1,
                mapping: (0..channels as u8).collect(),
                demixing: Vec::new(),
            })
        } else if family == 3 {
            if data.len() < 21 {
                return None;
            }
            let streams = data[19] as usize;
            let coupled = data[20] as usize;
            let coded = streams + coupled;
            if streams == 0
                || coupled > streams
                || coded > 255
                || data.len() < 21 + 2 * channels * coded
                || ambisonics::order(channels).is_none()
            {
                return None;
            }
            let demixing = (0..(channels * coded))
                .map(|i| i16::from_le_bytes([data[21 + 2 * i], data[22 + 2 * i]]))
                .collect();
            Some(Self {
                channels,
                gain_q8,
                family,
                streams,
                coupled,
                mapping: Vec::new(),
                demixing,
            })
        } else {
            if data.len() < 21 + channels {
                return None;
            }
            let streams = data[19] as usize;
            let coupled = data[20] as usize;
            let mapping = data[21..21 + channels].to_vec();
            if streams == 0
                || coupled > streams
                || streams + coupled > 255
                || !mapping
                    .iter()
                    .all(|&m| m == 255 || (m as usize) < streams + coupled)
            {
                return None;
            }
            if family == 2 && ambisonics::order(channels).is_none() {
                return None;
            }
            Some(Self {
                channels,
                gain_q8,
                family,
                streams,
                coupled,
                mapping,
                demixing: Vec::new(),
            })
        }
    }
}

pub struct ParsedPacket {
    pub toc: u8,
    pub frames: Vec<(usize, usize)>,
    pub consumed: usize,
}

impl ParsedPacket {
    pub fn samples_per_frame(toc: u8) -> usize {
        if (toc & 0x80) != 0 {
            (48000usize << ((toc >> 3) & 3)) / 400
        } else if (toc & 0x60) == 0x60 {
            if (toc & 0x08) != 0 { 960 } else { 480 }
        } else {
            let size = ((toc >> 3) & 3) as usize;
            if size == 3 { 2880 } else { (48000usize << size) / 100 }
        }
    }

    pub fn samples(&self) -> usize {
        self.frames.len() * Self::samples_per_frame(self.toc)
    }

    pub fn parse(p: &[u8], self_delimited: bool) -> Option<Self> {
        let count = p.len();
        if count == 0 {
            return None;
        }
        let toc = p[0];
        let mut pos = 1isize;
        let mut len = count as isize - 1;
        let mut last_size = len;
        let mut sizes: Vec<usize> = Vec::new();
        let mut cbr = false;
        let mut padding = 0usize;

        let read_size = |pos: &mut isize, len: &mut isize| -> Option<usize> {
            if *len < 1 {
                return None;
            }
            let b0 = p[*pos as usize] as usize;
            if b0 < 252 {
                *pos += 1;
                *len -= 1;
                Some(b0)
            } else {
                if *len < 2 {
                    return None;
                }
                let b1 = p[*pos as usize + 1] as usize;
                *pos += 2;
                *len -= 2;
                Some(b0 + 4 * b1)
            }
        };

        let frame_samples = Self::samples_per_frame(toc);
        let frame_count: usize;
        match toc & 3 {
            0 => frame_count = 1,
            1 => {
                frame_count = 2;
                cbr = true;
                if !self_delimited {
                    if (len & 1) != 0 {
                        return None;
                    }
                    last_size = len / 2;
                    sizes.push(last_size as usize);
                }
            }
            2 => {
                frame_count = 2;
                let first = read_size(&mut pos, &mut len)? as isize;
                if first > len {
                    return None;
                }
                sizes.push(first as usize);
                last_size = len - first;
            }
            _ => {
                if len < 1 {
                    return None;
                }
                let header = p[pos as usize];
                pos += 1;
                len -= 1;
                frame_count = (header & 0x3F) as usize;
                if frame_count == 0 || frame_samples * frame_count > 5760 {
                    return None;
                }
                if (header & 0x40) != 0 {
                    loop {
                        if len <= 0 {
                            return None;
                        }
                        let v = p[pos as usize] as isize;
                        pos += 1;
                        len -= 1;
                        let t = if v == 255 { 254 } else { v };
                        len -= t;
                        padding += t as usize;
                        if v != 255 {
                            break;
                        }
                    }
                }
                if len < 0 {
                    return None;
                }
                cbr = (header & 0x80) == 0;
                if !cbr {
                    last_size = len;
                    for _ in 0..(frame_count - 1) {
                        let before = len;
                        let s = read_size(&mut pos, &mut len)? as isize;
                        if s > len {
                            return None;
                        }
                        sizes.push(s as usize);
                        last_size -= (before - len) + s;
                    }
                    if last_size < 0 {
                        return None;
                    }
                } else if !self_delimited {
                    last_size = len / frame_count as isize;
                    if last_size * frame_count as isize != len {
                        return None;
                    }
                    sizes = vec![last_size as usize; frame_count - 1];
                }
            }
        }
        if self_delimited {
            let before = len;
            let s = read_size(&mut pos, &mut len)? as isize;
            if s > len {
                return None;
            }
            let bytes = before - len;
            if cbr {
                if s * frame_count as isize > len {
                    return None;
                }
                sizes = vec![s as usize; frame_count];
            } else {
                if bytes + s > last_size {
                    return None;
                }
                sizes.push(s as usize);
            }
        } else {
            if !(0..=1275).contains(&last_size) {
                return None;
            }
            sizes.push(last_size as usize);
        }
        if sizes.len() != frame_count {
            return None;
        }
        let mut at = pos as usize;
        let mut frames = Vec::with_capacity(frame_count);
        for s in sizes {
            if s > 1275 {
                return None;
            }
            frames.push((at, s));
            at += s;
        }
        if at > count {
            return None;
        }
        let consumed = count.min(at + padding);
        Some(Self { toc, frames, consumed })
    }
}

pub struct OpusElementaryDecoder {
    pub channels: usize,
    pub gain_q8: i32,
    celt: OpusCeltDecoder,
    silk: OpusSilkDecoder,
    stream_channels: usize,
    bandwidth: isize,
    mode: Mode,
    prev_mode: Mode,
    frame_size: usize,
    prev_redundancy: bool,
    silk_internal_rate: usize,
    silk_stream_channels: usize,
    pub final_range: u32,
    silk_pcm: [i16; 2880 * 2],
    transition: [f32; 240 * 2],
    redundant: [f32; 240 * 2],
}

impl OpusElementaryDecoder {
    pub fn new(channels: usize) -> Self {
        Self {
            channels,
            gain_q8: 0,
            celt: OpusCeltDecoder::new(channels),
            silk: OpusSilkDecoder::new(),
            stream_channels: channels,
            bandwidth: 0,
            mode: Mode::None,
            prev_mode: Mode::None,
            frame_size: 120,
            prev_redundancy: false,
            silk_internal_rate: 16000,
            silk_stream_channels: channels,
            final_range: 0,
            silk_pcm: [0; 2880 * 2],
            transition: [0.0; 240 * 2],
            redundant: [0.0; 240 * 2],
        }
    }

    pub fn reset(&mut self) {
        self.celt.reset();
        self.silk.reset();
        self.stream_channels = self.channels;
        self.silk_stream_channels = self.channels;
        self.bandwidth = 0;
        self.mode = Mode::None;
        self.prev_mode = Mode::None;
        self.frame_size = 120;
        self.prev_redundancy = false;
        self.final_range = 0;
    }

    fn smooth_fade(channels: usize, in1: &[f32], in2: &[f32], out: &mut [f32]) {
        let window = tables::CELT_WINDOW;
        for c in 0..channels {
            for (i, &win) in window.iter().enumerate().take(120) {
                let w = win * win;
                let idx = i * channels + c;
                out[idx] = w * in2[idx] + (1.0 - w) * in1[idx];
            }
        }
    }

    fn smooth_fade_in_place(channels: usize, in1: &[f32], out: &mut [f32]) {
        let window = tables::CELT_WINDOW;
        for c in 0..channels {
            for (i, &win) in window.iter().enumerate().take(120) {
                let w = win * win;
                let idx = i * channels + c;
                out[idx] = w * out[idx] + (1.0 - w) * in1[idx];
            }
        }
    }

    fn decode_frame(
        &mut self,
        data_in: Option<&[u8]>,
        pcm: &mut [f32],
        frame_size_in: usize,
    ) -> isize {
        let mut data = data_in;
        let mut len = data.map_or(0, <[u8]>::len);
        let mut frame_size = frame_size_in.min(5760);
        if frame_size < 120 {
            return -1;
        }
        if len <= 1 {
            data = None;
            len = 0;
            frame_size = frame_size.min(self.frame_size);
        }

        let mut audio_size;
        let mode;
        let bandwidth;
        let mut rd = data.map(OpusRangeDecoder::new);
        if data.is_some() {
            audio_size = self.frame_size;
            mode = self.mode;
            bandwidth = self.bandwidth;
        } else {
            audio_size = frame_size;
            mode = if self.prev_redundancy {
                Mode::Celt
            } else {
                self.prev_mode
            };
            bandwidth = -1;
            if mode == Mode::None {
                pcm[..audio_size * self.channels].fill(0.0);
                return audio_size as isize;
            }
            if audio_size > 960 {
                let mut out_off = 0usize;
                let mut left = audio_size;
                while left > 0 {
                    let n = self.decode_frame(None, &mut pcm[out_off..], left.min(960));
                    if n <= 0 {
                        return -1;
                    }
                    out_off += (n as usize) * self.channels;
                    left -= n as usize;
                }
                return frame_size as isize;
            } else if audio_size < 960 {
                if audio_size > 480 {
                    audio_size = 480;
                } else if mode != Mode::Silk && audio_size > 240 && audio_size < 480 {
                    audio_size = 240;
                }
            }
        }

        let mut transition = data.is_some()
            && self.prev_mode != Mode::None
            && ((mode == Mode::Celt && self.prev_mode != Mode::Celt && !self.prev_redundancy)
                || (mode != Mode::Celt && self.prev_mode == Mode::Celt));
        if transition && mode == Mode::Celt {
            let mut tr = [0.0f32; 240 * 2];
            let _ = self.decode_frame(None, &mut tr, 240.min(audio_size));
            self.transition = tr;
        }
        if audio_size > frame_size {
            return -1;
        }
        frame_size = audio_size;

        if mode != Mode::Celt {
            if self.prev_mode == Mode::Celt {
                self.silk.reset();
            }
            let payload_ms = 10.max(1000 * audio_size / 48000);
            if data.is_some() {
                self.silk_stream_channels = self.stream_channels;
                self.silk_internal_rate = if mode == Mode::Silk {
                    match bandwidth {
                        0 => 8000,
                        1 => 12000,
                        _ => 16000,
                    }
                } else {
                    16000
                };
            }
            let mut decoded = 0usize;
            let mut dummy = OpusRangeDecoder::new(&[]);
            while decoded < frame_size {
                let first = decoded == 0;
                let out_slice = &mut self.silk_pcm[decoded * self.channels..];
                let n = if let Some(ref mut r) = rd {
                    self.silk.decode(
                        r,
                        self.channels,
                        self.silk_stream_channels,
                        self.silk_internal_rate,
                        payload_ms,
                        data.is_none(),
                        first,
                        out_slice,
                    )
                } else {
                    self.silk.decode(
                        &mut dummy,
                        self.channels,
                        self.silk_stream_channels,
                        self.silk_internal_rate,
                        payload_ms,
                        true,
                        first,
                        out_slice,
                    )
                };
                if n == 0 {
                    return -1;
                }
                decoded += n;
            }
        }

        let mut start_band = 0usize;
        let mut redundancy = false;
        let mut redundancy_bytes = 0usize;
        let mut celt_to_silk = false;
        if mode != Mode::Celt && data.is_some()
            && let Some(ref mut r) = rd
                && r.tell() + 17 + if mode == Mode::Hybrid { 20 } else { 0 } <= (8 * len) as isize {
                    redundancy = if mode == Mode::Hybrid { r.bit(12) } else { true };
                    if redundancy {
                        celt_to_silk = r.bit(1);
                        redundancy_bytes = if mode == Mode::Hybrid {
                            r.uniform(256) as usize + 2
                        } else {
                            len.saturating_sub(((r.tell() + 7) >> 3) as usize)
                        };
                        if len < redundancy_bytes
                            || ((len - redundancy_bytes) * 8) < r.tell().max(0) as usize
                        {
                            len = 0;
                            redundancy_bytes = 0;
                            redundancy = false;
                        } else {
                            len -= redundancy_bytes;
                            r.storage -= redundancy_bytes;
                        }
                    }
                }
        if mode != Mode::Celt {
            start_band = 17;
        }
        if redundancy {
            transition = false;
        }
        if transition && mode != Mode::Celt {
            let mut tr = [0.0f32; 240 * 2];
            let _ = self.decode_frame(None, &mut tr, 240.min(audio_size));
            self.transition = tr;
        }
        if bandwidth >= 0 {
            self.celt.end_band = [13, 17, 17, 19, 21][bandwidth as usize];
        }
        self.celt.stream_channels = self.stream_channels;
        let mut redundant_range = 0u32;
        if redundancy && celt_to_silk
            && let Some(pkt) = data {
                self.celt.start_band = 0;
                let _ = self.celt.decode(
                    Some(&pkt[len..len + redundancy_bytes]),
                    240,
                    None,
                    &mut self.redundant,
                );
                redundant_range = self.celt.rng;
            }
        self.celt.start_band = start_band;
        let mut celt_ok = true;
        if mode != Mode::Silk {
            let celt_frame = 960.min(frame_size);
            if mode != self.prev_mode && self.prev_mode != Mode::None && !self.prev_redundancy {
                self.celt.reset();
            }
            let celt_data = data.map(|pkt| &pkt[..len]);
            celt_ok = self.celt.decode(celt_data, celt_frame, rd.as_mut(), pcm);
        } else {
            pcm[..frame_size * self.channels].fill(0.0);
            if self.prev_mode == Mode::Hybrid
                && !(redundancy && celt_to_silk && self.prev_redundancy)
            {
                self.celt.start_band = 0;
                let _ = self.celt.decode(Some(&[0xFF, 0xFF]), 120, None, pcm);
            }
        }
        if mode != Mode::Celt {
            for (p, &s) in pcm[..frame_size * self.channels]
                .iter_mut()
                .zip(&self.silk_pcm[..frame_size * self.channels])
            {
                *p += (1.0 / 32768.0) * (s as f32);
            }
        }
        if redundancy && !celt_to_silk
            && let Some(pkt) = data {
                self.celt.reset();
                self.celt.start_band = 0;
                let _ = self.celt.decode(
                    Some(&pkt[len..len + redundancy_bytes]),
                    240,
                    None,
                    &mut self.redundant,
                );
                redundant_range = self.celt.rng;
                let at = self.channels * (frame_size - 120);
                let mut faded = [0.0f32; 120 * 2];
                let chs = self.channels;
                Self::smooth_fade(
                    chs,
                    &pcm[at..at + 120 * chs],
                    &self.redundant[chs * 120..chs * 240],
                    &mut faded[..120 * chs],
                );
                pcm[at..at + 120 * chs].copy_from_slice(&faded[..120 * chs]);
            }
        if redundancy && celt_to_silk && (self.prev_mode != Mode::Silk || self.prev_redundancy) {
            let chs = self.channels;
            pcm[..120 * chs].copy_from_slice(&self.redundant[..120 * chs]);
            Self::smooth_fade_in_place(chs, &self.redundant[chs * 120..], &mut pcm[chs * 120..]);
        }
        if transition {
            let chs = self.channels;
            if audio_size >= 240 {
                pcm[..120 * chs].copy_from_slice(&self.transition[..120 * chs]);
                Self::smooth_fade_in_place(chs, &self.transition[chs * 120..], &mut pcm[chs * 120..]);
            } else {
                Self::smooth_fade_in_place(chs, &self.transition, pcm);
            }
        }
        if self.gain_q8 != 0 {
            let gain = celt_exp2(6.488_141e-4 * self.gain_q8 as f32);
            for slot in &mut pcm[..frame_size * self.channels] {
                *slot *= gain;
            }
        }
        self.final_range = if len <= 1 {
            0
        } else {
            rd.map_or(0, |r| r.range) ^ redundant_range
        };
        self.prev_mode = mode;
        self.prev_redundancy = redundancy && !celt_to_silk;
        let _ = comb_filter_copy; // helper resides cleanly in celt_transform
        if celt_ok { audio_size as isize } else { -1 }
    }

    pub fn decode_packet(&mut self, data: Option<&[u8]>, lost_frames: usize, pcm: &mut [f32]) -> Option<usize> {
        let Some(pkt) = data.filter(|d| !d.is_empty()) else {
            let mut done = 0usize;
            let total = (lost_frames - (lost_frames % 120)).clamp(120, MAX_FRAMES);
            while done < total {
                let n = self.decode_frame(None, &mut pcm[done * self.channels..], total - done);
                if n <= 0 {
                    return None;
                }
                done += n as usize;
            }
            return Some(done);
        };
        let parsed = ParsedPacket::parse(pkt, false)?;
        self.decode_parsed(pkt, &parsed, pcm)
    }

    pub fn decode_parsed(&mut self, pkt: &[u8], parsed: &ParsedPacket, pcm: &mut [f32]) -> Option<usize> {
        let toc = parsed.toc;
        if (toc & 0x80) != 0 {
            self.mode = Mode::Celt;
            let b = ((toc >> 5) & 3) as isize;
            self.bandwidth = if b == 0 { 0 } else { b + 1 };
        } else if (toc & 0x60) == 0x60 {
            self.mode = Mode::Hybrid;
            self.bandwidth = if (toc & 0x10) != 0 { 4 } else { 3 };
        } else {
            self.mode = Mode::Silk;
            self.bandwidth = ((toc >> 5) & 3) as isize;
        }
        self.frame_size = ParsedPacket::samples_per_frame(toc);
        self.stream_channels = if (toc & 4) != 0 { 2 } else { 1 };
        let mut samples = 0usize;
        for &(offset, size) in &parsed.frames {
            let n = self.decode_frame(
                Some(&pkt[offset..offset + size]),
                &mut pcm[samples * self.channels..],
                MAX_FRAMES - samples,
            );
            if n <= 0 {
                return None;
            }
            samples += n as usize;
        }
        Some(samples)
    }
}

pub struct OpusMultistreamDecoder {
    head: OpusHead,
    channels: usize,
    speakers: Vec<u32>,
    decoders: Vec<OpusElementaryDecoder>,
    stream_pcm: Vec<Vec<f32>>,
    pcm: Vec<f32>,
    matrix: Option<ChannelMatrix>,
    coded: Vec<f32>,
    last_samples: usize,
}

impl OpusMultistreamDecoder {
    pub fn from_track(codec_private: Option<&[u8]>, channels: usize) -> Option<Self> {
        let head = codec_private
            .and_then(OpusHead::parse)
            .or_else(|| OpusHead::from_channels(channels))?;
        Self::new(head)
    }

    pub fn new(head: OpusHead) -> Option<Self> {
        let coded_count = head.streams + head.coupled;
        let mut matrix = None;
        let sp: Vec<u32>;
        match head.family {
            0 | 1 => {
                sp = speakers::vorbis(head.channels)?.to_vec();
            }
            255 if head.channels <= 8 => {
                sp = speakers::vorbis(head.channels)?.to_vec();
            }
            255 => {
                let fold = speakers::fold_beyond_71(head.channels)?;
                let routing = Self::routing(&head)?;
                matrix = fold.after(&routing);
                sp = speakers::vorbis(8)?.to_vec();
            }
            2 => {
                let render = ambisonics::decoder(head.channels)?;
                let routing = Self::routing(&head)?;
                matrix = render.after(&routing);
                sp = speakers::atmos_714().to_vec();
            }
            3 => {
                let coeffs: Vec<f32> = head.demixing.iter().map(|&v| v as f32 / 32768.0).collect();
                let demix = ChannelMatrix::new(coded_count, head.channels, coeffs)?;
                let render = ambisonics::decoder(head.channels)?;
                matrix = render.after(&demix);
                sp = speakers::atmos_714().to_vec();
            }
            _ => return None,
        }
        let decoders = (0..head.streams)
            .map(|s| {
                let mut dec = OpusElementaryDecoder::new(if s < head.coupled { 2 } else { 1 });
                dec.gain_q8 = head.gain_q8;
                dec
            })
            .collect();
        let out_ch = sp.len();
        let coded_len = if matrix.is_some() {
            MAX_FRAMES * coded_count
        } else {
            0
        };
        Some(Self {
            channels: out_ch,
            speakers: sp,
            stream_pcm: (0..head.streams).map(|_| vec![0.0; MAX_FRAMES * 2]).collect(),
            pcm: vec![0.0; MAX_FRAMES * out_ch],
            matrix,
            coded: vec![0.0; coded_len],
            last_samples: 960,
            head,
            decoders,
        })
    }

    fn routing(head: &OpusHead) -> Option<ChannelMatrix> {
        let coded = head.streams + head.coupled;
        let mut m = vec![0.0f32; coded * head.channels];
        for (c, &index) in head.mapping.iter().enumerate() {
            if index != 255 {
                m[(index as usize) * head.channels + c] = 1.0;
            }
        }
        ChannelMatrix::new(coded, head.channels, m)
    }

    fn gather(&mut self, frames: usize) {
        let stride = self.head.streams + self.head.coupled;
        let mut column = 0usize;
        for (s, dec) in self.decoders.iter().enumerate() {
            let dc = dec.channels;
            for f in 0..frames {
                for k in 0..dc {
                    self.coded[f * stride + column + k] = self.stream_pcm[s][f * dc + k];
                }
            }
            column += dc;
        }
    }

    fn mix(&mut self, frames: usize) {
        let out_ch = self.channels;
        for (c, &index) in self.head.mapping.iter().enumerate() {
            if index == 255 {
                for i in 0..frames {
                    self.pcm[i * out_ch + c] = 0.0;
                }
            } else if (index as usize) < 2 * self.head.coupled {
                let idx = index as usize;
                let src = &self.stream_pcm[idx / 2];
                let ch_off = idx % 2;
                for i in 0..frames {
                    self.pcm[i * out_ch + c] = src[2 * i + ch_off];
                }
            } else {
                let idx = index as usize;
                let src = &self.stream_pcm[self.head.coupled + idx - 2 * self.head.coupled];
                for (i, &s) in src.iter().enumerate().take(frames) {
                    self.pcm[i * out_ch + c] = s;
                }
            }
        }
    }
}

impl AudioDecoder for OpusMultistreamDecoder {
    fn sample_rate(&self) -> f64 {
        48000.0
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn frames_per_packet(&self) -> usize {
        960
    }

    fn pre_roll_ns(&self) -> i64 {
        80_000_000
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let mut frames = 0usize;
        if packet.is_empty() {
            for s in 0..self.head.streams {
                let n = self.decoders[s].decode_packet(
                    None,
                    self.last_samples,
                    &mut self.stream_pcm[s],
                )?;
                frames = n;
            }
        } else {
            let mut parsed = Vec::with_capacity(self.head.streams);
            let mut offset = 0usize;
            for s in 0..self.head.streams {
                if offset >= packet.len() {
                    return None;
                }
                let p = ParsedPacket::parse(
                    &packet[offset..],
                    s + 1 < self.head.streams,
                )?;
                if let Some((_, first)) = parsed.first() {
                    let first_p: &ParsedPacket = first;
                    if first_p.samples() != p.samples() {
                        return None;
                    }
                }
                let consumed = p.consumed;
                parsed.push((offset, p));
                offset += consumed;
            }
            for (s, (start, p)) in parsed.iter().enumerate() {
                let n = self.decoders[s].decode_parsed(
                    &packet[*start..],
                    p,
                    &mut self.stream_pcm[s],
                )?;
                frames = n;
            }
        }
        if frames == 0 {
            return None;
        }
        self.last_samples = frames;
        if self.matrix.is_some() {
            self.gather(frames);
            if let Some(ref m) = self.matrix {
                m.apply(&self.coded, frames, &mut self.pcm);
            }
        } else {
            self.mix(frames);
        }
        Some(&self.pcm[..frames * self.channels])
    }

    fn reset(&mut self) {
        for dec in &mut self.decoders {
            dec.reset();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode_hex(hex: &str) -> Vec<u8> {
        hex.as_bytes()
            .as_chunks::<2>().0.iter()
            .map(|c| u8::from_str_radix(std::str::from_utf8(c).unwrap(), 16).unwrap())
            .collect()
    }

    #[test]
    fn rfc_8251_vectors_match_final_range_and_multistream_two_stream() {
        let vectors: &[(&str, u32)] = &[
            ("f701c1b6aa0f1e43fca1f76e39da9d16091fcf8851b6f048c981ca4c46a3259b43d9c302d3205fcf206d3c381b484038a90baa27fb23fd35090bff884c7dbd8fd0e45f2f38434d7a7bc9e320bf61b85d5b799e478dfe44a4422f453d1e049d6d3750781bca8dd0519764afa3944d779c3ea60c5c4239", 0x2A79F900),
            ("ef01edec073e02ec3356a81c68a06eb037209c528f2b9239d3b2c9c5aab1ab68e222bf52d115993fa3099c1ae04938a0f658399416ed76550123681971fc046067d6553cb974d5d19c6e9fa276575745", 0x00930200),
            ("e639962248be3ad04b43db05e93074c42783e299be3b224be53d709a98c99996ffb510d558b95ace8418246e49912848b900c93b1ffba013aa39d89e76d8c99ef5e55cfad4f183c0df8c56b759b3529763c4fda31e8161ea7f23220d1d650cc2183fb11dc9ff5c2c25b5c5524962221ce540b54a6cdcd8", 0x02C75ABA),
            ("e7410b965e99cfcae41577f93d2d387d083c33435757d0230fa27f713c46e377a8c3696d01444aad3781e3bb737e563676b68be04ac09d49dfc7f61586d8da00000000000000000000", 0x06968000),
            ("18e7e98c06f0cb42a11f5522861d9c18e6bdf9ecec25998b5f9e86a8d04534fb975aa6db0a0f982f1e92755024c8297f61cde2cbd24080", 0x656FE600),
            ("10c7049eed70ecc403a3c19ca5f459cea507264b6b3187a60699948240568a0c", 0x073470B1),
            ("08a03a027d49761d42697057141f1d97b43e14d9b4894604f83dbe0f02245c5fdd039839b666dac0", 0x323311BB),
            ("009b4a0fa064ce3a81df42766e0468ee2734ed51d98516a3c1f0", 0x068A8DB4),
            ("38e09705ce47aec6016cbb4409e0e7d5260e12fede34e1a22cf1221aaaa4aca49996e502cac65fd162fa1c59beab5fe28411c1f4", 0x0628E3AE),
            ("308d7ffd22d2921a6bb6d648fbe3fb9215e9109caa643b9e5413880452833c325c256d7907a747ae0cd8a9fc60", 0x2D8F5659),
            ("289c4da5ab51b323d66ba7abed1bd2a210eb283a0dee2c5bb5c5cd61b3c441176ace962046298f4512141a75a0438c", 0x04DB3A16),
            ("2088dcb975b6a1cef9ac096b4f10485bf0c6517d9d67e858f7face3bb61ab3e315eaf3a9cf74", 0x05706980),
            ("58e0128bf4b4a743334f0db3f3e097fb371f9f1860f9a592fbb0c520ec17de1f56737a9812d6759fad07d217fe59de02a4097a5bca7fa3795bc4715ab2b4a629e0bdbbdb958d39e0b8ac1d28086a1a37", 0x01305FBF),
            ("50cde62c14b6bc5efc6cfd02fac18fdf31f54d061bccdc32408ef271e565b7e99552be7ac81cab7d85d08f5693c6bbb2eeba8fece8de88a5532f7c4330", 0x0E431F35),
            ("48a3cb0f83d1e1f73f1871d316a4c4a2720b87f9771c37c6b2a4b8747db10f1663c18d140e07a74a1c8ad33a93dc0bfeec", 0x0136DE58),
            ("4098e477d3219e6a6e00cd2559273752a2119f94af1c57a5", 0x0094E7A8),
            ("680c26fa00475b108037a9e0487b82a5d47d8fa5331347c1658a0ab289db6042859c", 0x18F69400),
            ("60876f84e4c35d089548583e8a1704b38f22767d034184aa630411b5e61000daf8341c909be4dc513cb273e195fdba716bedd2f37f", 0x02A13800),
            ("780b613de509ee663cc04fb2cdcb09fbccd5a3e536b0741c", 0x2F465500),
            ("708ce1bd787f0e929222c32d52ba958dd6da6db35dc174881b39d8d629e53f63f7d45d5dcbc7f9863378df7c5bd9ca328e34b74ffd525e", 0x6493C700),
            ("f886d28ddd522e237b58b8be36825711682f8b9cf349683f911535c1d4", 0x3B387000),
            ("d83f113c827e4472f5960155309b37018f61838b6c2292126cc5d87e86", 0x7C3B6400),
            ("b85a104913e45712d5582588aeae863ced69b28c997eb7a9f2afd93ba884f3", 0x0AB35500),
            ("9840360e610bae07071ab85cbf55e38adf9b9542cf6396154cf081e4b1db69093dfaeb3f293c9c0fbc3ebfb2b30c28873e0e", 0x05107B00),
            ("f06a6b5d2996ff198b4159166a949eb5aaea3c6a51edc642ade47c", 0x01762A00),
            ("d0f4bad28eed831a63aa14f262abc6c478143fa2dcb5b39533d3621fc672b0cdb1bb95be", 0x194D9000),
            ("b0c2255b15e714571297c3cfa6a0ea0dcdc6bf983788522ad6e5", 0x018A8200),
            ("90c5e7ea7157af31e04afe39bba9341b27a852bd83e8dd82dce702c1a3f62e87d81666a35d1c125b", 0x06DEB300),
            ("e8f38982a8240c9ddb4a48073433fdfd7c960a4a", 0x013F1420),
            ("c852e3ed326fd6dbc50ad0fa3d49b3dd909fc8", 0x025B5600),
            ("a81dc9c1ab5ac8c68814aff0cbe624c841fb30dd730c", 0x03C58300),
            ("88058abd55b5951264c6ce6549615e035225755cf07cae1209", 0x19F46200),
            ("e08a4c02719f57690f054272695f086016559bc0", 0x70CE9500),
            ("c0db012217cb083b5087f78fdf8878f8e0e24a6504", 0x0472A500),
            ("a08158fee781fa0436e9824a5b6adcfc3d5d2b241257b41c24", 0x0183E100),
            ("801a72dce552867cc64b8b461be786d4499dbe762aa288d99396", 0x75ACCC00),
            ("da02fffecfe05952db155ecbec657faa14fd21afb1ff5dbfa768a5027483b83f139bdd612beb49d665605f9144d0d433a412b77be3af8ae713d537715aa22f0e9bfad62c4809e3e3e9413154810a2c597d46446f1a486c89dd8a8230cc69cf86128f4344efddefe7ef19ce72", 0x2C5EAA00),
            ("fe02fffe146f215502d5ab10b277f65951aeb39d060b0159339ece3dbd5ad00bfd8782a533731b55730cb41ae4c8de3247e3f83e5afbb78d060cd1613693535f9a485443949b2e683ce7f558acfb8a6dc6c9617e3b69a60a50fe471001564d890372f75be00f300c5d6f5a2381bf62d795d343fe2f00f858", 0x2CB6BF00),
            ("dd5b2e12fa325d32abc7d21e9495a4bd0457d0c1cf8984e77880fccc76f2856768cb0b37489bd2bfb9974e75b4f906ee21a55392ce5208e28b21bfa5a013e5bb05f93705a399d2e51882f90bff15e69cfea9a5b661e83ddbde1a0d4d65f08813868c0c", 0x5DCE1600),
            ("bb832f1b7f9c886dbdfda7ccc668f117a6e497f76eb5e79abe926f20860a3ac2ffeb0f1f136ae77c99c4c1c3345760ea6af5565e444c0b88d46f1122958f3ddc9d3ea56e10070bafeb70dfce4ddf452065fb2bd3c39f7a192547da271d274a78f5904912f5b3e8e3d72c", 0x0095A800),
            ("be2074720f595c614bce78f05ce5f1c29ba3cc191e0ada7dd5bf17be2fac584a622f7c01f9dcf48161ee62e99e91fe129b8c72ca3aeade9146505de6f6fc4cbe", 0x00A8B080),
            ("bd5ec02e07a8116c1f11174c09144dfb5a1c81552459e853c6c34bb31ea13e08113945c953132da4dafcbde779", 0x30094000),
            ("ee37e2f7233aad260b161e89ad4424baa447723d764a1f3cec288588a03f8a690912886a5fff04bc0fef2c6bd461b49edfa0067861fd7d5454e030598e8a1c532609ce3c16bf14f75c1782b47fef1da71a843e5b5915df062c47104c739622827215a77168111c99801ff94be00254", 0x02F69900),
            ("e9ea2c0cbebaf280384d5051ee5f3e4c53f27f66080905f1543e23569606afda13a1ed0ad77c7d459f6e2889bc09aeaf0710497d27dec356ea5c315979ded62c7ac3f2ab5acd3748e77ba3b3a294afb4309eef2bef97485fc6f6a7accb1f078fbdb6900fabe37564d21aa850287b54", 0x0A2E9500),
            ("e594a9cd3229d2621463a7bf0ba51dea6d3379835025eaf50155f3752b2d0f2a86e099ee9fc69008ae4809ccdb4b4b808d2bcb22eca08d9f43b5f7f5da677b8d5ad52ceb599f1266fa2ee2", 0x4A0EB000),
        ];

        let mut pcm = vec![0.0f32; MAX_FRAMES * 2];
        for (idx, &(hex, expected)) in vectors.iter().enumerate() {
            let pkt = decode_hex(hex);
            let mut dec = OpusElementaryDecoder::new(2);
            let n = dec.decode_packet(Some(&pkt), 960, &mut pcm).unwrap();
            assert!(n > 0);
            assert_eq!(dec.final_range, expected, "vector {idx} range mismatch");
        }

        let pkts: Vec<Vec<u8>> = vectors.iter().map(|&(h, _)| decode_hex(h)).collect();
        let first = pkts.iter().find(|p| (p[0] & 3) == 0 && p.len() < 253).unwrap();
        let second = pkts
            .iter()
            .find(|p| {
                (p[0] & 3) == 0
                    && ParsedPacket::samples_per_frame(p[0])
                        == ParsedPacket::samples_per_frame(first[0])
                    && *p != first
            })
            .unwrap();
        let mut head = b"OpusHead".to_vec();
        head.extend_from_slice(&[1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 255, 2, 0, 0, 1]);
        let mut ms = OpusMultistreamDecoder::from_track(Some(&head), 2).unwrap();
        let mut pkt = Vec::new();
        pkt.push(first[0]);
        pkt.push((first.len() - 1) as u8);
        pkt.extend_from_slice(&first[1..]);
        pkt.extend_from_slice(second);
        let interleaved = ms.decode(&pkt).unwrap();

        let mut dec_a = OpusElementaryDecoder::new(1);
        let mut out_a = vec![0.0f32; MAX_FRAMES];
        let na = dec_a.decode_packet(Some(first), 960, &mut out_a).unwrap();
        let mut dec_b = OpusElementaryDecoder::new(1);
        let mut out_b = vec![0.0f32; MAX_FRAMES];
        let nb = dec_b.decode_packet(Some(second), 960, &mut out_b).unwrap();
        assert_eq!(na, nb);
        assert_eq!(interleaved.len(), na * 2);
        for i in 0..na {
            assert_eq!(interleaved[2 * i], out_a[i]);
            assert_eq!(interleaved[2 * i + 1], out_b[i]);
        }
    }
}
