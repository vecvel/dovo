//! MPEG audio layers I and II decoder (ISO/IEC 11172-3 + ISO/IEC 13818-3 lower sample rates)
//! for `A_MPEG/L1` and `A_MPEG/L2`.

use std::f64::consts::PI;
use std::sync::OnceLock;

use super::{speakers, AudioDecoder};

const CLASSES: [(i32, usize, bool); 17] = [
    (3, 5, true),
    (5, 7, true),
    (7, 3, false),
    (9, 10, true),
    (15, 4, false),
    (31, 5, false),
    (63, 6, false),
    (127, 7, false),
    (255, 8, false),
    (511, 9, false),
    (1023, 10, false),
    (2047, 11, false),
    (4095, 12, false),
    (8191, 13, false),
    (16383, 14, false),
    (32767, 15, false),
    (65535, 16, false),
];

const FULL_A: &[u8] = &[0, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
const FULL_B: &[u8] = &[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16];
const LOW_FULL: &[u8] = &[0, 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];
const MID_SEVEN: &[u8] = &[0, 1, 2, 3, 4, 5, 16];
const TOP_THREE: &[u8] = &[0, 1, 16];
const LOW_EIGHT: &[u8] = &[0, 1, 3, 4, 5, 6, 7];
const LSF_THREE: &[u8] = &[0, 1, 3];

const PROTOTYPE_WINDOW: [i32; 257] = [
    0, -1, -1, -1, -1, -1, -1, -2, -2, -2, -2, -3, -3, -4, -4, -5, -5, -6, -7, -7, -8, -9, -10, -11, -13, -14, -16,
    -17, -19, -21, -24, -26, -29, -31, -35, -38, -41, -45, -49, -53, -58, -63, -68, -73, -79, -85, -91, -97, -104,
    -111, -117, -125, -132, -139, -147, -154, -161, -169, -176, -183, -190, -196, -202, -208, -213, -218, -222,
    -225, -227, -228, -228, -227, -224, -221, -215, -208, -200, -189, -177, -163, -146, -127, -106, -83, -57, -29,
    2, 36, 72, 111, 153, 197, 244, 294, 347, 401, 459, 519, 581, 645, 711, 779, 848, 919, 991, 1064, 1137, 1210,
    1283, 1356, 1428, 1498, 1567, 1634, 1698, 1759, 1817, 1870, 1919, 1962, 2001, 2032, 2057, 2075, 2085, 2087,
    2080, 2063, 2037, 2000, 1952, 1893, 1822, 1739, 1644, 1535, 1414, 1280, 1131, 970, 794, 605, 402, 185, -45,
    -288, -545, -814, -1095, -1388, -1692, -2006, -2330, -2663, -3004, -3351, -3705, -4063, -4425, -4788, -5153,
    -5517, -5879, -6237, -6589, -6935, -7271, -7597, -7910, -8209, -8491, -8755, -8998, -9219, -9416, -9585, -9727,
    -9838, -9916, -9959, -9966, -9935, -9863, -9750, -9592, -9389, -9139, -8840, -8492, -8092, -7640, -7134, -6574,
    -5959, -5288, -4561, -3776, -2935, -2037, -1082, -70, 998, 2122, 3300, 4533, 5818, 7154, 8540, 9975, 11455,
    12980, 14548, 16155, 17799, 19478, 21189, 22929, 24694, 26482, 28289, 30112, 31947, 33791, 35640, 37489, 39336,
    41176, 43006, 44821, 46617, 48390, 50137, 51853, 53534, 55178, 56778, 58333, 59838, 61289, 62684, 64019, 65290,
    66494, 67629, 68692, 69679, 70590, 71420, 72169, 72835, 73415, 73908, 74313, 74630, 74856, 74992, 75038,
];

struct Tables {
    scale_factors: [f32; 63],
    matrix: Vec<f32>, // 64 x 32 row-major
    window: [f32; 512],
}

fn tables() -> &'static Tables {
    static T: OnceLock<Tables> = OnceLock::new();
    T.get_or_init(|| {
        let mut scale_factors = [0.0f32; 63];
        for (i, slot) in scale_factors.iter_mut().enumerate() {
            *slot = (2.0 * 2.0f64.powf(-(i as f64) / 3.0)) as f32;
        }
        let mut matrix = Vec::with_capacity(64 * 32);
        for i in 0..64 {
            for k in 0..32 {
                matrix.push((((16 + i) * (2 * k + 1)) as f64 * PI / 64.0).cos() as f32);
            }
        }
        let mut window = [0.0f32; 512];
        for (i, slot) in window.iter_mut().enumerate() {
            let v = PROTOTYPE_WINDOW[if i <= 256 { i } else { 512 - i }] as f32 / 65536.0;
            *slot = if ((i / 64) & 1) == 1 { -v } else { v };
        }
        Tables { scale_factors, matrix, window }
    })
}

struct Synthesis {
    v: [f32; 1024],
    vec: [f32; 64],
}

impl Default for Synthesis {
    fn default() -> Self {
        Self { v: [0.0; 1024], vec: [0.0; 64] }
    }
}

impl Synthesis {
    fn run(&mut self, subbands: &[f32], out: &mut [f32], stride: usize, tab: &Tables) {
        self.v.copy_within(0..960, 64);
        for i in 0..64 {
            let row = &tab.matrix[i * 32..(i + 1) * 32];
            let mut sum = 0.0f32;
            for k in 0..32 {
                sum += row[k] * subbands[k];
            }
            self.vec[i] = sum;
        }
        self.v[..64].copy_from_slice(&self.vec);
        for j in 0..32 {
            let mut sum = 0.0f32;
            for i in 0..8 {
                sum += self.v[i * 128 + j] * tab.window[i * 64 + j];
                sum += self.v[i * 128 + 96 + j] * tab.window[i * 64 + 32 + j];
            }
            out[j * stride] = sum;
        }
    }
}

struct AudioBits<'a> {
    bytes: &'a [u8],
    end: usize,
    pos: usize,
}

impl<'a> AudioBits<'a> {
    fn new(bytes: &'a [u8], from: usize, to: usize) -> Self {
        Self {
            bytes,
            end: to.min(bytes.len()) * 8,
            pos: from * 8,
        }
    }

    #[inline]
    fn overrun(&self) -> bool {
        self.pos > self.end
    }

    #[inline]
    fn read(&mut self, n: usize) -> usize {
        let mut v = 0usize;
        for _ in 0..n {
            let byte = self.pos >> 3;
            let bit = if byte < self.bytes.len() && self.pos < self.end {
                ((self.bytes[byte] >> (7 - (self.pos & 7))) & 1) as usize
            } else {
                0
            };
            v = (v << 1) | bit;
            self.pos += 1;
        }
        v
    }
}

struct Header {
    layer: usize,
    lsf: bool,
    crc: bool,
    bitrate: usize,
    sample_rate: usize,
    length: usize,
    mode: usize,
    mode_extension: usize,
}

impl Header {
    fn parse(b: &[u8], i: usize) -> Option<Self> {
        if i + 4 > b.len() || b[i] != 0xFF || (b[i + 1] & 0xE0) != 0xE0 {
            return None;
        }
        let version = ((b[i + 1] >> 3) & 3) as usize;
        let layer = 4usize.saturating_sub(((b[i + 1] >> 1) & 3) as usize);
        let br_idx = (b[i + 2] >> 4) as usize;
        let sr_idx = ((b[i + 2] >> 2) & 3) as usize;
        if version == 1 || !(layer == 1 || layer == 2) || br_idx == 0 || br_idx >= 15 || sr_idx >= 3 {
            return None;
        }
        let lsf = version != 3;
        let crc = (b[i + 1] & 1) == 0;
        const BITRATES: [[usize; 15]; 4] = [
            [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
            [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
            [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
            [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
        ];
        let tab = if lsf { if layer == 1 { 2 } else { 3 } } else { layer - 1 };
        let bitrate = BITRATES[tab][br_idx] * 1000;
        let shift = match version {
            3 => 0,
            2 => 1,
            _ => 2,
        };
        let sample_rate = [44100usize, 48000, 32000][sr_idx] >> shift;
        let padding = ((b[i + 2] >> 1) & 1) as usize;
        let length = if layer == 1 {
            (12 * bitrate / sample_rate + padding) * 4
        } else {
            144 * bitrate / sample_rate + padding
        };
        Some(Self {
            layer,
            lsf,
            crc,
            bitrate,
            sample_rate,
            length,
            mode: (b[i + 3] >> 6) as usize,
            mode_extension: ((b[i + 3] >> 4) & 3) as usize,
        })
    }

    #[inline]
    fn channels(&self) -> usize {
        if self.mode == 3 { 1 } else { 2 }
    }
}

pub struct MpegAudioLayer12Decoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    synthesis: [Synthesis; 2],
    granule: [[f32; 96]; 2],
    pcm: Vec<f32>,
}

impl MpegAudioLayer12Decoder {
    pub fn new(sample_rate: f64, channels: i64) -> Option<Self> {
        if !sample_rate.is_finite() || sample_rate <= 0.0 {
            return None;
        }
        let n = channels.clamp(1, 2) as usize;
        let sp = speakers::wave_default(n)?;
        Some(Self {
            sample_rate,
            channels: n,
            speakers: sp,
            synthesis: [Synthesis::default(), Synthesis::default()],
            granule: [[0.0; 96]; 2],
            pcm: Vec::new(),
        })
    }

    fn synthesize(&mut self, nch: usize, count: usize) {
        let tab = tables();
        let start = self.pcm.len();
        self.pcm.resize(start + 32 * count * self.channels, 0.0);
        for k in 0..count {
            for ch in 0..self.channels {
                let src_ch = ch.min(nch - 1);
                let base = start + k * 32 * self.channels + ch;
                self.synthesis[ch].run(
                    &self.granule[src_ch][k * 32..(k + 1) * 32],
                    &mut self.pcm[base..],
                    self.channels,
                    tab,
                );
            }
        }
    }

    fn decode_layer1(&mut self, r: &mut AudioBits<'_>, h: &Header) -> usize {
        let tab = tables();
        let nch = h.channels();
        let bound = if h.mode == 1 { (h.mode_extension + 1) * 4 } else { 32 };
        let mut alloc = [[0usize; 32]; 2];
        for sb in 0..32 {
            if sb < bound {
                for ch_alloc in &mut alloc[..nch] {
                    ch_alloc[sb] = r.read(4);
                }
            } else {
                let a = r.read(4);
                for ch_alloc in &mut alloc[..nch] {
                    ch_alloc[sb] = a;
                }
            }
        }
        let mut scale = [[0.0f32; 32]; 2];
        for sb in 0..32 {
            for ch in 0..nch {
                if alloc[ch][sb] != 0 {
                    scale[ch][sb] = tab.scale_factors[r.read(6).min(62)];
                }
            }
        }
        for s in 0..12 {
            for sb in 0..32 {
                if sb < bound {
                    for ch in 0..nch {
                        self.granule[ch][sb] = sample1(r, alloc[ch][sb]) * scale[ch][sb];
                    }
                } else {
                    let val = sample1(r, alloc[0][sb]);
                    for (g, s) in self.granule[..nch].iter_mut().zip(&scale[..nch]) {
                        g[sb] = val * s[sb];
                    }
                }
            }
            if r.overrun() {
                return s * 32;
            }
            self.synthesize(nch, 1);
        }
        384
    }

    fn decode_layer2(&mut self, r: &mut AudioBits<'_>, h: &Header) -> usize {
        let tab = tables();
        let nch = h.channels();
        let alloc_table = allocation_table(h);
        let limit = alloc_table.len();
        let bound = if h.mode == 1 { ((h.mode_extension + 1) * 4).min(limit) } else { limit };

        let mut alloc = [[-1i32; 32]; 2];
        for sb in 0..limit {
            let bits = match alloc_table[sb].len() {
                15 => 4,
                7 => 3,
                _ => 2,
            };
            if sb < bound {
                for ch_alloc in &mut alloc[..nch] {
                    let code = r.read(bits);
                    ch_alloc[sb] = if code == 0 { -1 } else { alloc_table[sb][code - 1] as i32 };
                }
            } else {
                let code = r.read(bits);
                let cls = if code == 0 { -1 } else { alloc_table[sb][code - 1] as i32 };
                for ch_alloc in &mut alloc[..nch] {
                    ch_alloc[sb] = cls;
                }
            }
        }

        let mut scfsi = [[0usize; 32]; 2];
        for sb in 0..limit {
            for ch in 0..nch {
                if alloc[ch][sb] >= 0 {
                    scfsi[ch][sb] = r.read(2);
                }
            }
        }

        let mut scale = [[[0.0f32; 3]; 32]; 2];
        for sb in 0..limit {
            for ch in 0..nch {
                if alloc[ch][sb] >= 0 {
                    let mut sf = || tab.scale_factors[r.read(6).min(62)];
                    scale[ch][sb] = match scfsi[ch][sb] {
                        0 => [sf(), sf(), sf()],
                        1 => {
                            let a = sf();
                            let b = sf();
                            [a, a, b]
                        }
                        2 => {
                            let a = sf();
                            [a, a, a]
                        }
                        _ => {
                            let a = sf();
                            let b = sf();
                            [a, b, b]
                        }
                    };
                }
            }
        }

        let mut triple = [0.0f32; 3];
        for gr in 0..12 {
            let part = gr / 4;
            for ch in 0..2 {
                self.granule[ch].fill(0.0);
            }
            for sb in 0..limit {
                let shared = sb >= bound;
                for ch in 0..nch {
                    let cls = alloc[ch][sb];
                    if cls < 0 {
                        continue;
                    }
                    if !shared || ch == 0 {
                        let (levels, bits, grouped) = CLASSES[cls as usize];
                        if grouped {
                            let mut code = r.read(bits) as i32;
                            for t in &mut triple {
                                *t = (2 * (code % levels) - (levels - 1)) as f32 / levels as f32;
                                code /= levels;
                            }
                        } else {
                            for t in &mut triple {
                                *t = (2 * r.read(bits) as i32 - (levels - 1)) as f32 / levels as f32;
                            }
                        }
                    }
                    let s = scale[ch][sb][part];
                    for (k, &t) in triple.iter().enumerate() {
                        self.granule[ch][k * 32 + sb] = t * s;
                    }
                }
            }
            if r.overrun() {
                return gr * 96;
            }
            self.synthesize(nch, 3);
        }
        1152
    }
}

#[inline]
fn sample1(r: &mut AudioBits<'_>, allocation: usize) -> f32 {
    if allocation == 0 || allocation >= 15 {
        return 0.0;
    }
    let bits = allocation + 1;
    let levels = (1i32 << bits) - 1;
    (2 * r.read(bits) as i32 - (levels - 1)) as f32 / levels as f32
}

fn allocation_table(h: &Header) -> Vec<&'static [u8]> {
    let mut rows = Vec::with_capacity(30);
    if h.lsf {
        rows.extend(std::iter::repeat_n(LOW_FULL, 4));
        rows.extend(std::iter::repeat_n(LOW_EIGHT, 7));
        rows.extend(std::iter::repeat_n(LSF_THREE, 19));
        return rows;
    }
    let per_ch = h.bitrate / 1000 / h.channels();
    if (h.sample_rate == 48000 && per_ch >= 56) || (56..=80).contains(&per_ch) {
        rows.extend(std::iter::repeat_n(FULL_A, 3));
        rows.extend(std::iter::repeat_n(FULL_B, 8));
        rows.extend(std::iter::repeat_n(MID_SEVEN, 12));
        rows.extend(std::iter::repeat_n(TOP_THREE, 4));
    } else if h.sample_rate != 48000 && per_ch >= 96 {
        rows.extend(std::iter::repeat_n(FULL_A, 3));
        rows.extend(std::iter::repeat_n(FULL_B, 8));
        rows.extend(std::iter::repeat_n(MID_SEVEN, 12));
        rows.extend(std::iter::repeat_n(TOP_THREE, 7));
    } else if h.sample_rate != 32000 && per_ch <= 48 {
        rows.extend(std::iter::repeat_n(LOW_FULL, 2));
        rows.extend(std::iter::repeat_n(LOW_EIGHT, 6));
    } else {
        rows.extend(std::iter::repeat_n(LOW_FULL, 2));
        rows.extend(std::iter::repeat_n(LOW_EIGHT, 10));
    }
    rows
}

impl AudioDecoder for MpegAudioLayer12Decoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.pcm.clear();
        let mut at = 0usize;
        let mut frames = 0usize;
        while at + 4 <= packet.len() {
            let Some(header) = Header::parse(packet, at) else { break };
            if at + header.length > packet.len() + 1 || header.length < 4 {
                break;
            }
            let end = (at + header.length).min(packet.len());
            let start = at + 4 + if header.crc { 2 } else { 0 };
            if start > end {
                break;
            }
            let mut r = AudioBits::new(packet, start, end);
            let produced = if header.layer == 1 {
                self.decode_layer1(&mut r, &header)
            } else {
                self.decode_layer2(&mut r, &header)
            };
            frames += produced;
            at = end;
        }
        (frames > 0).then(|| &self.pcm[..])
    }

    fn reset(&mut self) {
        self.synthesis = [Synthesis::default(), Synthesis::default()];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layer2_zero_frame_synthesizes_silence() {
        // MPEG-1 Layer II, 128 kbps, 48 kHz, stereo: length = 144 * 128000 / 48000 = 384 bytes
        let mut frame = vec![0u8; 384];
        frame[0] = 0xFF;
        frame[1] = 0xFD; // MPEG-1, Layer II, no CRC
        frame[2] = 0x74; // bitrate index 7 (128 kbps), sr index 1 (48 kHz)
        frame[3] = 0x00; // stereo
        let mut dec = MpegAudioLayer12Decoder::new(48_000.0, 2).unwrap();
        let out = dec.decode(&frame).unwrap();
        assert_eq!(out.len(), 1152 * 2);
        assert!(out.iter().all(|&s| s == 0.0));
    }
}
