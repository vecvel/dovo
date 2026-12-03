//! RealAudio 2.0 (28.8 kbit/s LD-CELP) decoder for `A_REAL/28_8`.

use super::tables::*;
use super::LsbBits;
use crate::codec::real_audio::RealAudioHeader;
use crate::decoders::audio::speakers::speaker::CENTER;
use crate::decoders::audio::AudioDecoder;

const FRAME_BYTES: usize = 38;

pub struct RealAudio288Decoder {
    speakers: [u32; 1],
    speech: [f32; 111],
    speech_recursive: [f32; 37],
    speech_lpc: [f32; 36],
    gains: [f32; 38],
    gain_recursive: [f32; 11],
    gain_lpc: [f32; 10],
    pcm_out: Vec<f32>,
}

impl RealAudio288Decoder {
    pub fn new(header: &RealAudioHeader) -> Option<Self> {
        if header.codec_frame_size() != FRAME_BYTES {
            return None;
        }
        Some(Self {
            speakers: [CENTER],
            speech: [0.0; 111],
            speech_recursive: [0.0; 37],
            speech_lpc: [0.0; 36],
            gains: [0.0; 38],
            gain_recursive: [0.0; 11],
            gain_lpc: [0.0; 10],
            pcm_out: Vec::new(),
        })
    }

    fn vector(&mut self, level: f32, shape: usize) {
        self.speech.copy_within(75..111, 70);
        let mut predicted = 32.0f32;
        for i in 0..10 {
            predicted -= self.gains[37 - i] * self.gain_lpc[i];
        }
        predicted = predicted.clamp(0.0, 60.0);
        let scale = (predicted as f64 * 0.1151292546497).exp() * level as f64 / ((1u32 << 23) as f64);
        let mut excitation = [0.0f32; 5];
        let mut energy = 0.0f32;
        for k in 0..5 {
            let e = (R288_SHAPES[shape * 5 + k] as f64 * scale) as f32;
            excitation[k] = e;
            energy += e * e;
        }
        energy = energy.max(5.0 / ((1u32 << 24) as f32));
        self.gains.copy_within(29..38, 28);
        self.gains[37] = (10.0 * (energy as f64).log10()) as f32 + (10.0 * (((1u32 << 24) as f64) / 5.0).log10() - 32.0) as f32;
        for (n, &exc) in excitation.iter().enumerate() {
            let mut v = exc;
            for i in 1..=36 {
                v -= self.speech_lpc[i - 1] * self.speech[106 + n - i];
            }
            self.speech[106 + n] = v;
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn update(
        history: &mut [f32],
        recursive: &mut [f32],
        window: &[f32],
        lpc: &mut [f32],
        expansion: &[f32],
        order: usize,
        n: usize,
        non_recursive: usize,
        keep: usize,
    ) {
        let total = order + n + non_recursive;
        let mut work = [0.0f32; 111];
        for i in 0..total {
            work[i] = window[i] * history[i];
        }
        let mut auto = [0.0f32; 37];
        for k in 0..=order {
            let mut a = 0.0f32;
            let mut b = 0.0f32;
            for i in 0..n {
                a += work[order + i] * work[order + i - k];
            }
            for i in 0..non_recursive {
                b += work[order + n + i] * work[order + n + i - k];
            }
            recursive[k] = recursive[k] * 0.5625 + a;
            auto[k] = recursive[k] + b;
        }
        auto[0] *= 257.0 / 256.0;
        if Self::levinson(&auto[..=order], order, lpc) {
            for i in 0..order {
                lpc[i] *= expansion[i];
            }
        }
        history.copy_within(n..n + keep, 0);
    }

    fn levinson(auto: &[f32], order: usize, lpc: &mut [f32]) -> bool {
        let mut error = auto[0];
        if auto[order] == 0.0 || error <= 0.0 {
            return false;
        }
        for i in 0..order {
            let mut r = -auto[i + 1];
            for j in 0..i {
                r -= lpc[j] * auto[i - j];
            }
            if error != 0.0 {
                r /= error;
            }
            error *= 1.0 - r * r;
            lpc[i] = r;
            for j in 0..((i + 1) >> 1) {
                let f = lpc[j];
                let b = lpc[i - 1 - j];
                lpc[j] = f + r * b;
                lpc[i - 1 - j] = b + r * f;
            }
            if error < 0.0 {
                return false;
            }
        }
        true
    }
}

impl AudioDecoder for RealAudio288Decoder {
    fn sample_rate(&self) -> f64 {
        8000.0
    }
    fn channels(&self) -> usize {
        1
    }
    fn speakers(&self) -> &[u32] {
        &self.speakers
    }
    fn frames_per_packet(&self) -> usize {
        160
    }
    /// Decodes the packet's frames; an empty packet is one lost frame (its bytes never arrived),
    /// concealed by running the synthesis on silence, so the filters ring down and keep adapting.
    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        let lost = packet.is_empty();
        let frames = if lost { 1 } else { packet.len() / FRAME_BYTES };
        if frames == 0 {
            return None;
        }
        self.pcm_out.resize(frames * 160, 0.0);
        for f in 0..frames {
            let mut r = LsbBits::new(if lost { &[] } else { &packet[f * FRAME_BYTES..(f + 1) * FRAME_BYTES] });
            for i in 0..32 {
                let (level, shape) = if lost { (0.0, 0) } else { (R288_GAIN[r.int(3)], r.int(6 + (i & 1))) };
                self.vector(level, shape);
                self.pcm_out[f * 160 + i * 5..f * 160 + i * 5 + 5].copy_from_slice(&self.speech[106..111]);
                if (i & 7) == 3 {
                    Self::update(
                        &mut self.speech,
                        &mut self.speech_recursive,
                        R288_SYNTHESIS_WINDOW,
                        &mut self.speech_lpc,
                        R288_SYNTHESIS_EXPANSION,
                        36,
                        40,
                        35,
                        70,
                    );
                    Self::update(
                        &mut self.gains,
                        &mut self.gain_recursive,
                        R288_GAIN_WINDOW,
                        &mut self.gain_lpc,
                        R288_GAIN_EXPANSION,
                        10,
                        8,
                        20,
                        28,
                    );
                }
            }
        }
        Some(&self.pcm_out)
    }
    fn reset(&mut self) {
        self.speech = [0.0; 111];
        self.speech_recursive = [0.0; 37];
        self.speech_lpc = [0.0; 36];
        self.gains = [0.0; 38];
        self.gain_recursive = [0.0; 11];
        self.gain_lpc = [0.0; 10];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A lost frame (an empty packet) is one frame of the synthesis ringing down.
    #[test]
    fn lost_frames_are_concealed() {
        let header = RealAudioHeader {
            version: 4,
            four_cc: "28_8".into(),
            interleaver: "Int4".into(),
            flavor: 0,
            coded_frame_size: FRAME_BYTES,
            sub_packet_height: 12,
            frame_size: 228,
            sub_packet_size: 0,
            sample_rate: 8000,
            sample_bits: 16,
            channels: 1,
            config: Vec::new(),
            length: 0,
        };
        let mut d = RealAudio288Decoder::new(&header).unwrap();
        let frame: Vec<u8> = (0..FRAME_BYTES).map(|k| (k * 53 + 7) as u8).collect();
        for _ in 0..10 {
            d.decode(&frame).unwrap();
        }
        for _ in 0..10 {
            let out = d.decode(&[]).unwrap();
            assert_eq!(out.len(), 160);
            assert!(out.iter().all(|v| v.is_finite()));
        }
        assert_eq!(d.decode(&frame).unwrap().len(), 160);
    }
}
