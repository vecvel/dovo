//! Musepack SV7 (`A_MPC`) stream header parser and frame decoder.

use crate::io;

use super::synth::{FRAME_SAMPLES, NoiseGen, PolyphaseSynth, SUBBANDS, SUBBAND_SAMPLES, SYNTH_DELAY};
use crate::decoders::audio::bits::MsbBits;

use super::tables::{QUANT_OFFSET, SV7_RAW_BITS, requantize_pair, sv7_tables};

/// Supported Musepack sample rates indexed by the 2-bit header code.
pub const SAMPLE_RATES: [u32; 4] = [44_100, 48_000, 37_800, 32_000];

/// Parsed Musepack SV7 stream header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sv7Header {
    pub frames: u32,
    pub sample_rate: u32,
    pub channels: usize,
    pub max_band: usize,
    pub ms: bool,
    pub true_gapless: bool,
    /// Valid samples in the last frame (`0` means unknown / full 1152 until trailing 11-bit field).
    pub last_frame_samples: usize,
    pub fast_seek: bool,
    pub encoder_version: u8,
}

impl Sv7Header {
    /// Parses either a full 28-byte SV7 header starting with `b"MP+"` (at least 25 bytes)
    /// or a compact 16-byte extradata block (header words 1..=4).
    pub fn parse(raw: &[u8]) -> Option<Self> {
        if raw.len() >= 25 && &raw[0..3] == b"MP+" {
            let version = raw[3] & 0x0F;
            if version != 7 {
                return None;
            }
            let frames = io::u32_le(raw, 4);
            let w1 = io::u32_le(raw, 8);
            let w4 = io::u32_le(raw, 20);
            let encoder_version = if raw.len() >= 28 {
                ((io::u32_le(raw, 24) >> 24) & 0xFF) as u8
            } else {
                raw[24]
            };
            return Self::from_words(frames, w1, w4, encoder_version);
        }
        if raw.len() == 16 {
            let w1 = io::u32_le(raw, 0);
            let w4 = io::u32_le(raw, 12);
            return Self::from_words(0, w1, w4, 0);
        }
        None
    }

    fn from_words(frames: u32, w1: u32, w4: u32, encoder_version: u8) -> Option<Self> {
        let ms = ((w1 >> 30) & 1) != 0;
        let max_band = ((w1 >> 24) & 0x3F) as usize;
        let sr_idx = ((w1 >> 16) & 3) as usize;
        if max_band == 0 || max_band >= SUBBANDS {
            return None;
        }
        let sample_rate = SAMPLE_RATES[sr_idx];
        let true_gapless = ((w4 >> 31) & 1) != 0;
        let last_frame_samples = ((w4 >> 20) & 0x7FF) as usize;
        if last_frame_samples > FRAME_SAMPLES {
            return None;
        }
        let fast_seek = ((w4 >> 19) & 1) != 0;
        Some(Self {
            frames,
            sample_rate,
            channels: 2,
            max_band,
            ms,
            true_gapless,
            last_frame_samples,
            fast_seek,
            encoder_version,
        })
    }

    /// Total valid PCM samples per channel in the stream (0 when frame count is unknown).
    pub fn total_samples(&self) -> u64 {
        if self.frames == 0 {
            return 0;
        }
        let raw = (self.frames as u64) * (FRAME_SAMPLES as u64);
        if self.true_gapless {
            let lfs = if self.last_frame_samples == 0 {
                FRAME_SAMPLES
            } else {
                self.last_frame_samples
            };
            raw.saturating_sub((FRAME_SAMPLES - lfs) as u64)
        } else {
            raw.saturating_sub(SYNTH_DELAY as u64)
        }
    }

    /// Number of encoded SV7 frames stored in the bitstream (includes the optional flush frame
    /// emitted when `true_gapless && last_frame_samples > FRAME_SAMPLES - SYNTH_DELAY`).
    pub fn encoded_frame_count(&self) -> usize {
        if self.frames == 0 {
            return 0;
        }
        let mut count = self.frames as usize;
        if self.true_gapless {
            let lfs = if self.last_frame_samples == 0 {
                FRAME_SAMPLES
            } else {
                self.last_frame_samples
            };
            if lfs > FRAME_SAMPLES - SYNTH_DELAY {
                count = count.saturating_add(1);
            }
        }
        count
    }
}

/// Musepack SV7 frame decoder state.
pub struct Sv7State {
    header: Sv7Header,
    channels: usize,
    total_samples: u64,
    decoded_samples: u64,
    samples_to_skip: usize,
    scf_l: [[i32; 3]; SUBBANDS],
    scf_r: [[i32; 3]; SUBBANDS],
    res_l: [i32; SUBBANDS],
    res_r: [i32; SUBBANDS],
    scfi_l: [i32; SUBBANDS],
    scfi_r: [i32; SUBBANDS],
    ms_flag: [bool; SUBBANDS],
    q_l: [[i32; SUBBAND_SAMPLES]; SUBBANDS],
    q_r: [[i32; SUBBAND_SAMPLES]; SUBBANDS],
    y_l: [[f32; SUBBANDS]; SUBBAND_SAMPLES],
    y_r: [[f32; SUBBANDS]; SUBBAND_SAMPLES],
    synth_l: PolyphaseSynth,
    synth_r: PolyphaseSynth,
    noise: NoiseGen,
    swap_buf: Vec<u8>,
    frame_pcm: Vec<f32>,
}

impl Sv7State {
    pub fn new(header: Sv7Header, channels: usize) -> Self {
        let ch = channels.clamp(1, 2);
        let total_samples = header.total_samples();
        Self {
            header,
            channels: ch,
            total_samples,
            decoded_samples: 0,
            samples_to_skip: SYNTH_DELAY,
            scf_l: [[0; 3]; SUBBANDS],
            scf_r: [[0; 3]; SUBBANDS],
            res_l: [0; SUBBANDS],
            res_r: [0; SUBBANDS],
            scfi_l: [0; SUBBANDS],
            scfi_r: [0; SUBBANDS],
            ms_flag: [false; SUBBANDS],
            q_l: [[0; SUBBAND_SAMPLES]; SUBBANDS],
            q_r: [[0; SUBBAND_SAMPLES]; SUBBANDS],
            y_l: [[0.0; SUBBANDS]; SUBBAND_SAMPLES],
            y_r: [[0.0; SUBBANDS]; SUBBAND_SAMPLES],
            synth_l: PolyphaseSynth::new(),
            synth_r: PolyphaseSynth::new(),
            noise: NoiseGen::new(),
            swap_buf: Vec::new(),
            frame_pcm: vec![0.0; FRAME_SAMPLES * ch],
        }
    }

    pub fn reset(&mut self) {
        self.total_samples = self.header.total_samples();
        self.decoded_samples = 0;
        self.samples_to_skip = SYNTH_DELAY;
        self.scf_l = [[0; 3]; SUBBANDS];
        self.scf_r = [[0; 3]; SUBBANDS];
        self.res_l = [0; SUBBANDS];
        self.res_r = [0; SUBBANDS];
        self.scfi_l = [0; SUBBANDS];
        self.scfi_r = [0; SUBBANDS];
        self.ms_flag = [false; SUBBANDS];
        self.y_l = [[0.0; SUBBANDS]; SUBBAND_SAMPLES];
        self.y_r = [[0.0; SUBBANDS]; SUBBAND_SAMPLES];
        self.synth_l.reset();
        self.synth_r.reset();
        self.noise.reset();
    }

    /// Decodes one SV7 packet (`[bit_offset, flags, 0, 0, le_u32_words...]`).
    pub fn decode_packet(&mut self, packet: &[u8]) -> Option<&[f32]> {
        if packet.len() < 8 {
            return None;
        }
        let bit_offset = packet[0] as usize;
        if bit_offset >= 32 {
            return None;
        }

        let mut samples_left = if self.total_samples > 0 {
            let left = (self.total_samples + SYNTH_DELAY as u64) as i64 - self.decoded_samples as i64;
            if left <= 0 {
                return None;
            }
            left
        } else {
            FRAME_SAMPLES as i64
        };

        // Byte-swap 32-bit LE words into MSB-first byte order.
        let raw_words = &packet[4..];
        let padded_len = (raw_words.len() + 3) & !3;
        let mut swapped = std::mem::take(&mut self.swap_buf);
        swapped.resize(padded_len, 0);
        let mut off = 0usize;
        while off < padded_len {
            let b0 = raw_words.get(off).copied().unwrap_or(0);
            let b1 = raw_words.get(off + 1).copied().unwrap_or(0);
            let b2 = raw_words.get(off + 2).copied().unwrap_or(0);
            let b3 = raw_words.get(off + 3).copied().unwrap_or(0);
            swapped[off] = b3;
            swapped[off + 1] = b2;
            swapped[off + 2] = b1;
            swapped[off + 3] = b0;
            off += 4;
        }

        let mut bits = MsbBits::with_bounds(&swapped, None, bit_offset.min(swapped.len() * 8));
        let ok = self.decode_bitstream(&mut bits) && !bits.exhausted();
        let trailing_lfs = if ok
            && self.header.true_gapless
            && self.header.frames > 0
            && self.header.last_frame_samples == 0
            && self.decoded_samples + FRAME_SAMPLES as u64
                == (self.header.frames as u64) * (FRAME_SAMPLES as u64)
            && bits.bits_left() >= 11
        {
            Some(bits.read(11) as usize)
        } else {
            None
        };
        self.swap_buf = swapped;
        if !ok {
            return None;
        }

        // Requantize subbands and synthesize PCM.
        for band in 0..=self.header.max_band {
            requantize_pair(
                band,
                self.res_l[band],
                self.res_r[band],
                self.ms_flag[band],
                &self.scf_l[band],
                &self.scf_r[band],
                &self.q_l[band],
                &self.q_r[band],
                &mut self.y_l,
                &mut self.y_r,
            );
        }

        self.synth_l
            .synthesize_frame(&self.y_l, &mut self.frame_pcm, 0, self.channels);
        if self.channels > 1 {
            self.synth_r
                .synthesize_frame(&self.y_r, &mut self.frame_pcm, 1, self.channels);
        }

        self.decoded_samples += FRAME_SAMPLES as u64;

        // If header left `last_frame_samples == 0` in true-gapless mode, refine from trailing 11 bits.
        if let Some(lfs) = trailing_lfs {
            let eff = if lfs == 0 || lfs > FRAME_SAMPLES { FRAME_SAMPLES } else { lfs };
            let delta = (FRAME_SAMPLES - eff) as i64;
            self.total_samples = self.total_samples.saturating_sub(delta as u64);
            samples_left -= delta;
        }

        let valid = samples_left.clamp(0, FRAME_SAMPLES as i64) as usize;
        if self.samples_to_skip > 0 {
            let drop_n = self.samples_to_skip.min(valid);
            self.samples_to_skip -= drop_n;
            let start = drop_n * self.channels;
            let end = valid * self.channels;
            return Some(&self.frame_pcm[start..end]);
        }
        Some(&self.frame_pcm[..valid * self.channels])
    }

    fn decode_bitstream(&mut self, bits: &mut MsbBits<'_>) -> bool {
        let t = sv7_tables();
        let max_band = self.header.max_band;
        let ms_enabled = self.header.ms;

        // 1. Subband resolutions and mid-side stereo flags.
        let mut max_used = 0usize;
        self.res_l[0] = bits.read(4) as i32;
        self.res_r[0] = bits.read(4) as i32;
        if self.res_l[0] != 0 || self.res_r[0] != 0 {
            self.ms_flag[0] = ms_enabled && bits.bit();
            max_used = 1;
        } else {
            self.ms_flag[0] = false;
        }

        for n in 1..=max_band {
            let dl = t.hdr.decode(bits);
            self.res_l[n] = if dl != 4 {
                self.res_l[n - 1] + dl
            } else {
                bits.read(4) as i32
            };
            let dr = t.hdr.decode(bits);
            self.res_r[n] = if dr != 4 {
                self.res_r[n - 1] + dr
            } else {
                bits.read(4) as i32
            };
            if self.res_l[n] != 0 || self.res_r[n] != 0 {
                self.ms_flag[n] = ms_enabled && bits.bit();
                max_used = n + 1;
            } else {
                self.ms_flag[n] = false;
            }
        }
        if bits.exhausted() {
            return false;
        }

        // 2. Scale-factor change indicators (SCFI).
        for n in 0..max_used {
            if self.res_l[n] != 0 {
                self.scfi_l[n] = t.scfi.decode(bits);
            }
            if self.res_r[n] != 0 {
                self.scfi_r[n] = t.scfi.decode(bits);
            }
        }
        if bits.exhausted() {
            return false;
        }

        // 3. Differential / escaped scalefactors.
        for n in 0..max_used {
            if self.res_l[n] != 0
                && !decode_sv7_scf(bits, &mut self.scf_l[n], self.scfi_l[n]) {
                    return false;
                }
            if self.res_r[n] != 0
                && !decode_sv7_scf(bits, &mut self.scf_r[n], self.scfi_r[n]) {
                    return false;
                }
        }
        if bits.exhausted() {
            return false;
        }

        // 4. Quantized subband samples.
        for n in 0..max_used {
            if !decode_sv7_samples(bits, self.res_l[n], &mut self.q_l[n], &mut self.noise) {
                return false;
            }
            if !decode_sv7_samples(bits, self.res_r[n], &mut self.q_r[n], &mut self.noise) {
                return false;
            }
            if bits.exhausted() {
                return false;
            }
        }
        true
    }
}

#[inline]
fn read_sv7_dscf(bits: &mut MsbBits<'_>, prev: i32) -> i32 {
    let idx = sv7_tables().dscf.decode(bits);
    if idx != 8 { prev + idx } else { bits.read(6) as i32 }
}

#[inline]
fn decode_sv7_scf(bits: &mut MsbBits<'_>, scf: &mut [i32; 3], scfi: i32) -> bool {
    match scfi {
        1 => {
            scf[0] = read_sv7_dscf(bits, scf[2]);
            scf[1] = read_sv7_dscf(bits, scf[0]);
            scf[2] = scf[1];
        }
        3 => {
            scf[0] = read_sv7_dscf(bits, scf[2]);
            scf[1] = scf[0];
            scf[2] = scf[0];
        }
        2 => {
            scf[0] = read_sv7_dscf(bits, scf[2]);
            scf[1] = scf[0];
            scf[2] = read_sv7_dscf(bits, scf[1]);
        }
        0 => {
            scf[0] = read_sv7_dscf(bits, scf[2]);
            scf[1] = read_sv7_dscf(bits, scf[0]);
            scf[2] = read_sv7_dscf(bits, scf[1]);
        }
        _ => return false,
    }
    for v in scf.iter_mut() {
        if *v > 1024 {
            *v = 0x8080;
        }
    }
    true
}

fn decode_sv7_samples(
    bits: &mut MsbBits<'_>,
    res: i32,
    q: &mut [i32; SUBBAND_SAMPLES],
    noise: &mut NoiseGen,
) -> bool {
    let t = sv7_tables();
    match res {
        -17..=-2 | 0 => {}
        -1 => {
            for slot in q.iter_mut() {
                *slot = noise.next_sample();
            }
        }
        1 => {
            let tbl = &t.q[0][bits.read(1) as usize];
            for chunk in q.as_chunks_mut::<3>().0 {
                let code = tbl.decode(bits).clamp(0, 26);
                chunk[0] = (code % 3) - 1;
                chunk[1] = ((code / 3) % 3) - 1;
                chunk[2] = (code / 9) - 1;
            }
        }
        2 => {
            let tbl = &t.q[1][bits.read(1) as usize];
            for chunk in q.as_chunks_mut::<2>().0 {
                let code = tbl.decode(bits).clamp(0, 24);
                chunk[0] = (code % 5) - 2;
                chunk[1] = (code / 5) - 2;
            }
        }
        3..=7 => {
            let tbl = &t.q[(res - 1) as usize][bits.read(1) as usize];
            for slot in q.iter_mut() {
                *slot = tbl.decode(bits);
            }
        }
        8..=17 => {
            let raw_bits = SV7_RAW_BITS[res as usize];
            let dc = QUANT_OFFSET[(res + 1) as usize];
            for slot in q.iter_mut() {
                *slot = bits.read(raw_bits) as i32 - dc;
            }
        }
        _ => return false,
    }
    true
}
