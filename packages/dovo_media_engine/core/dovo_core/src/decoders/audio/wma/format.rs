//! `WAVEFORMATEX` header parsing and WMA frame-length / speaker layout helpers.

use crate::decoders::audio::speakers;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WmaCodec {
    V1,
    V2,
    Pro,
    Lossless,
    Voice,
}

#[derive(Clone, Debug)]
pub struct WmaFormat {
    pub codec: WmaCodec,
    pub channels: usize,
    pub sample_rate: usize,
    pub bit_rate: usize,
    pub block_align: usize,
    pub bits_per_sample: usize,
    pub extra: Vec<u8>,
}

impl WmaFormat {
    pub fn codec_from_tag(tag: u16) -> Option<WmaCodec> {
        match tag {
            0x0160 => Some(WmaCodec::V1),
            0x0161 => Some(WmaCodec::V2),
            0x0162 => Some(WmaCodec::Pro),
            0x0163 => Some(WmaCodec::Lossless),
            0x000A => Some(WmaCodec::Voice),
            _ => None,
        }
    }

    pub fn parse_wave_format(data: &[u8]) -> Option<Self> {
        if data.len() < 16 {
            return None;
        }
        let u16_le = |i: usize| -> usize { u16::from_le_bytes([data[i], data[i + 1]]) as usize };
        let u32_le = |i: usize| -> usize {
            u32::from_le_bytes([data[i], data[i + 1], data[i + 2], data[i + 3]]) as usize
        };
        let codec = Self::codec_from_tag(u16_le(0) as u16)?;
        let channels = u16_le(2);
        let sample_rate = u32_le(4);
        let bit_rate = u32_le(8).saturating_mul(8);
        let block_align = u16_le(12);
        let bits_per_sample = u16_le(14);
        let extra = if data.len() >= 18 {
            let size = u16_le(16).min(data.len() - 18);
            data[18..18 + size].to_vec()
        } else {
            Vec::new()
        };
        if channels == 0 || sample_rate == 0 || block_align == 0 {
            return None;
        }
        Some(Self {
            codec,
            channels,
            sample_rate,
            bit_rate,
            block_align,
            bits_per_sample,
            extra,
        })
    }

    #[inline]
    pub fn extra16(&self, offset: usize) -> Option<usize> {
        if offset + 2 <= self.extra.len() {
            Some(u16::from_le_bytes([self.extra[offset], self.extra[offset + 1]]) as usize)
        } else {
            None
        }
    }

    #[inline]
    pub fn extra32(&self, offset: usize) -> Option<u32> {
        let lo = self.extra16(offset)? as u32;
        let hi = self.extra16(offset + 2)? as u32;
        Some(lo | (hi << 16))
    }

    pub fn frame_length_bits(sample_rate: usize, version: usize, flags: usize) -> usize {
        let mut bits: usize = if sample_rate <= 16000 {
            9
        } else if sample_rate <= 22050 || (sample_rate <= 32000 && version == 1) {
            10
        } else if sample_rate <= 48000 || version < 3 {
            11
        } else if sample_rate <= 96000 {
            12
        } else {
            13
        };
        if version == 3 {
            match flags & 0x6 {
                0x2 => bits += 1,
                0x4 => bits = bits.saturating_sub(1),
                0x6 => bits = bits.saturating_sub(2),
                _ => {}
            }
        }
        bits
    }

    pub fn speakers(mask: u32, channels: usize) -> Option<Vec<u32>> {
        speakers::wave(mask, channels)
            .or_else(|| speakers::wave_default(channels).map(|s| s.to_vec()))
    }
}

/// Places each packet's output on the stream's timeline.
///
/// Once placed, the output runs on gaplessly: each packet's output follows the previous one's
/// until a frame is lost. The first output after the decoder starts (at the stream's start or
/// after a seek) is placed from its packet's time, the presentation time of the first frame that
/// starts in the packet, in whole milliseconds. Encoders stamp those times truncated, a
/// millisecond or two early, or up to nearly half a frame late or early; streams start at time
/// zero and their frames lie on a fixed grid of `frame_len` samples from it, so the nearest grid
/// point is the frame's exact start. The output sits whole frames from that frame, counted in the
/// bitstream: the frames a decode finishes or reads from an earlier packet's data come before it.
///
/// Where the times are those of the decoder's output, the frames that only prime the decoder lie
/// before time zero, and the stream's first packet is stamped with its first output instead
/// (times are never negative): a packet stamped zero places the frames counted since the decoder
/// started from the stream's start.
pub struct PacketClock {
    frame_len: i64,
    rate: f64,
    /// The codec's delay in frames: a frame's output is the input of the frame this many before it.
    delay: i64,
    /// The frames that prime the decoder at the stream's start, when the times count them in.
    priming: i64,
    /// Frames begun since the decoder started, before this packet.
    before: i64,
    /// Frames begun in this packet's decode.
    frames: usize,
    /// How many of them started before the packet, once its first own frame is reached.
    origin: Option<usize>,
    /// The first output's frame (an index into `frames`) and the samples cut from its start.
    first: Option<(usize, usize)>,
    /// A frame failed past the point the packet's frames can be counted: later output can't be placed.
    lost: bool,
    /// Where the next output goes (samples), while the output runs on unbroken.
    next: Option<i64>,
    /// Where this packet's output goes, once known.
    placed: Option<i64>,
}

impl PacketClock {
    pub fn new(frame_len: usize, rate: f64, delay: usize, priming: usize) -> Self {
        Self {
            frame_len: frame_len as i64,
            rate,
            delay: delay as i64,
            priming: priming as i64,
            before: 0,
            frames: 0,
            origin: None,
            first: None,
            lost: false,
            next: None,
            placed: None,
        }
    }

    /// The decoder starts over (at the stream's start, or after a seek).
    pub fn reset(&mut self) {
        self.before = 0;
        self.frames = 0;
        self.next = None;
    }

    /// Starts a packet.
    pub fn begin(&mut self) {
        self.before = self.before.saturating_add(self.frames as i64);
        self.frames = 0;
        self.origin = None;
        self.first = None;
        self.lost = false;
        self.placed = self.next;
    }

    /// Ends a packet that output `frames` samples per channel.
    pub fn end(&mut self, frames: usize) {
        if self.lost {
            self.next = None;
        } else if let Some(at) = self.placed.filter(|_| frames > 0) {
            self.next = Some(at + frames as i64);
        }
    }

    /// A frame starts decoding.
    pub fn frame(&mut self) {
        self.frames += 1;
    }

    /// The next frame is the first that starts in the packet.
    pub fn own_frames_start(&mut self) {
        self.origin.get_or_insert(self.frames);
    }

    /// The current frame outputs, its first `trim` samples cut: false when its time is unknown
    /// (the output is then dropped).
    pub fn output(&mut self, trim: usize) -> bool {
        if self.lost {
            return false;
        }
        self.first.get_or_insert((self.frames.saturating_sub(1), trim));
        true
    }

    /// Data was lost (a frame failed and the frames after it in the decoder's data were dropped,
    /// or a packet went missing): later output is placed from a packet time again. True when the
    /// packet's output so far can't be placed either (its own frames weren't reached, so how many
    /// came before them is unknown) and must be dropped.
    pub fn failed(&mut self) -> bool {
        self.lost = true;
        if self.origin.is_none() {
            self.first = None;
            self.placed = None;
            return true;
        }
        false
    }

    /// The time of the packet's first output (`frames` per channel), given the packet's time.
    pub fn output_pts_ns(&mut self, pts_ns: i64, frames: usize) -> i64 {
        if frames == 0 {
            return pts_ns;
        }
        let at = match self.placed {
            Some(at) => at,
            None => {
                let Some((frame, trim)) = self.first else { return pts_ns };
                let n = self.frame_len;
                let stamp = (pts_ns as f64 * self.rate / 1e9).round() as i64;
                let origin = self.origin.unwrap_or(self.frames) as i64;
                let mut start = (stamp + n / 2).div_euclid(n) * n;
                if start == 0 && self.priming > 0 {
                    start = (self.before + origin - self.priming).min(0) * n;
                }
                // No output precedes the stream's start: a packet stamped earlier than the frames
                // the decode counts before it (a muxer's made-up times) is placed at the start.
                let at = (start + (frame as i64 - origin - self.delay) * n + trim as i64).max(0);
                self.placed = Some(at);
                if !self.lost {
                    self.next = Some(at + frames as i64);
                }
                at
            }
        };
        (at as f64 * 1e9 / self.rate).round() as i64
    }
}
