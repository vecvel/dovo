//! DTS-UHD Audio Compression Engine (ACE) decoder (ETSI TS 103 491 V1.2.1 clauses 8 to 10).

use std::collections::HashSet;
use std::f32::consts::PI as PI32;
use std::f64::consts::PI as PI64;
use std::sync::OnceLock;

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::dts::lossless::REFLECTION_TABLE;
use crate::decoders::audio::dts::uhd_metadata::bits_align;
use crate::decoders::audio::dts::uhd_tables::{self, DtsUhdBands};
use crate::decoders::audio::mdct::Mdct;

/// ACE bitstream operations (clause 8.2) over a frame's bytes.
pub struct AceBits<'a> {
    bits: MsbBits<'a>,
    origin: usize,
    total: usize,
}

impl<'a> AceBits<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self {
            bits: MsbBits::new(bytes),
            origin: 0,
            total: usize::MAX / 2,
        }
    }

    #[inline]
    pub fn position(&self) -> usize {
        self.bits.position
    }

    #[inline]
    pub fn used(&self) -> usize {
        self.bits.position.saturating_sub(self.origin)
    }

    #[inline]
    pub fn left(&self) -> usize {
        self.total.saturating_sub(self.used())
    }

    #[inline]
    pub fn start_stream(&mut self, capacity: usize) {
        self.origin = self.bits.position;
        self.total = capacity;
    }

    #[inline]
    pub fn end_stream(&mut self) {
        self.total = usize::MAX / 2;
        self.origin = 0;
    }

    #[inline]
    pub fn seek_to_bit(&mut self, bit: usize) {
        self.bits.seek_to_bit(bit);
    }

    #[inline]
    pub fn align(&mut self) {
        bits_align(&mut self.bits);
    }

    #[inline]
    pub fn uint(&mut self, n: usize) -> usize {
        if n == 0 {
            0
        } else {
            self.bits.int(n.min(32))
        }
    }

    #[inline]
    pub fn bool(&mut self) -> bool {
        self.bits.bit()
    }

    pub fn unary(&mut self, alpha: usize) -> usize {
        if alpha <= 1 {
            return 0;
        }
        let mut result = 0usize;
        while result + 1 < alpha && !self.bits.bit() {
            result += 1;
        }
        result
    }

    pub fn uniform(&mut self, alpha: usize) -> usize {
        if alpha <= 1 {
            return 0;
        }
        let m = AceMath::num_bits((alpha - 1) as isize);
        let gap = (1usize << m) - alpha;
        let mut result = self.uint(m - 1);
        if result >= gap {
            result = ((result << 1) | usize::from(self.bits.bit())) - gap;
        }
        result
    }

    pub fn golomb(&mut self, alpha: usize, k: usize) -> usize {
        if alpha <= 1 {
            return 0;
        }
        let kmax = AceMath::num_bits((alpha - 1) as isize).saturating_sub(1);
        if k >= kmax {
            return self.uniform(alpha);
        }
        let low = self.uint(k);
        let unary_max = 1 + if k < usize::BITS as usize {
            (alpha - 1) >> k
        } else {
            0
        };
        low | (self.unary(unary_max) << k)
    }

    pub fn golomb_limited(&mut self, alpha: usize, k: usize, limit_in: usize) -> usize {
        if alpha <= 1 {
            return 0;
        }
        let mut limit = if k < 31 {
            limit_in.max(1usize << k)
        } else {
            alpha - 1
        };
        if limit >= alpha {
            limit = alpha - 1;
        }
        let result = self.golomb(limit + 1, k);
        if result == limit {
            self.uniform(alpha - limit) + limit
        } else {
            result
        }
    }

    pub fn vlc(&mut self, primary: &[usize], escape: &[usize]) -> usize {
        let alpha_sum = |table: &[usize], count: usize| -> u64 {
            table[..count].iter().map(|&w| 1u64 << w).sum()
        };
        let p = self.unary(primary.len());
        let mut result = self.uint(primary[p]) as u64 + alpha_sum(primary, p);
        if !escape.is_empty() {
            let full = alpha_sum(primary, primary.len());
            if result + escape.len() as u64 >= full {
                let e = (result + escape.len() as u64 - full) as usize;
                if e < escape.len() {
                    result = self.uint(escape[e]) as u64 + alpha_sum(escape, e) + full;
                }
            }
        }
        result as usize
    }

    pub fn limits_vlc(&mut self) -> usize {
        let mut result = 0usize;
        for width in [1usize, 1, 2, 2, 2, 4, 4, 16] {
            let value = self.uint(width);
            result += value;
            if value + 1 < (1usize << width) {
                break;
            }
        }
        result
    }

    pub fn five_ten(&mut self) -> usize {
        let mut result = self.uint(5);
        if result > 23 {
            result = ((result - 24) << 5) + self.uint(5);
        }
        if result == 279 {
            result += self.uint(22);
        }
        result
    }
}

struct AceMath;

impl AceMath {
    #[inline]
    fn num_bits(v: isize) -> usize {
        if v <= 0 {
            0
        } else {
            (isize::BITS - v.leading_zeros()) as usize
        }
    }

    #[inline]
    fn modular(v: isize, low: isize, high: isize) -> isize {
        let alpha = high - low + 1;
        if alpha <= 0 {
            return low;
        }
        let mut r = (v - low) % alpha;
        if r < 0 {
            r += alpha;
        }
        r + low
    }

    #[inline]
    fn negative_rice(v: isize) -> isize {
        if (v & 1) == 1 {
            -((v + 1) / 2)
        } else {
            v / 2
        }
    }

    #[inline]
    fn positive_rice(v: isize) -> isize {
        -Self::negative_rice(v)
    }

    fn center_map(alpha: isize, c: isize, y: isize) -> isize {
        if c < 0 || c >= alpha {
            return y.clamp(0, alpha - 1);
        }
        if c <= (alpha - 1) / 2 {
            if y > 2 * c {
                return y;
            }
            if y % 2 == 0 {
                c - y / 2
            } else {
                c + (y + 1) / 2
            }
        } else {
            alpha - 1 - Self::center_map(alpha, alpha - 1 - c, y)
        }
    }

    /// FixedPoint<P>::exp2 on raw data (clause 8.4.1).
    fn exp2(data: isize, p: usize) -> i64 {
        let int_part = data >> p;
        let mut frac = (data & ((1isize << p) - 1)) as usize;
        frac = if p >= 7 {
            frac >> (p - 7)
        } else {
            frac << (7 - p)
        };
        let mut e = uhd_tables::EXPONENTIAL[frac.min(127)] as i64;
        let p_i = p as isize;
        if int_part >= 9 - p_i {
            e <<= (int_part + p_i - 9).min(40) as u32;
        } else {
            e >>= (9 - p_i - int_part).min(62) as u32;
        }
        e
    }

    fn pyramid(n: usize, k: usize) -> u64 {
        if k == 0 {
            return 1;
        }
        if n == 0 {
            return 0;
        }
        let kk = k.min(n - 1);
        let mut r = 1u64;
        let top = n + k - 1;
        for i in 0..kk {
            let Some(m) = r.checked_mul((top - i) as u64) else {
                return u64::MAX;
            };
            r = m / (i as u64 + 1);
        }
        r
    }
}

#[derive(Clone, Debug)]
struct AceNoise {
    state: u32,
}

impl Default for AceNoise {
    fn default() -> Self {
        Self { state: 0x1234_5678 }
    }
}

impl AceNoise {
    #[inline]
    fn sign(&mut self) -> f32 {
        self.state = self.state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        if (self.state & 0x8000_0000) != 0 {
            1.0
        } else {
            -1.0
        }
    }

    #[inline]
    fn uniform(&mut self) -> f32 {
        self.state = self.state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        (self.state >> 8) as f32 / (1u32 << 24) as f32 * 2.0 - 1.0
    }
}

/// Shared immutable window / Walsh permutation tables for ACE transforms.
struct AceWindowTables {
    win_1024_1024: Vec<f32>,
    win_1024_128: Vec<f32>,
    win_128_128: Vec<f32>,
    walsh_perms: Vec<Vec<usize>>, // indexed by log2(n), 0..=10
}

impl AceWindowTables {
    fn get() -> &'static Self {
        static TABLES: OnceLock<AceWindowTables> = OnceLock::new();
        TABLES.get_or_init(|| {
            let make_window = |n: usize, k: usize| -> Vec<f32> {
                let mut w = vec![0.0f32; n];
                let edge = (n - k) / 2;
                for i in 0..edge {
                    w[n - 1 - i] = 1.0;
                }
                for i in 0..k {
                    let s = (PI64 / 2.0 * (i as f64 + 0.5) / k as f64).sin();
                    w[edge + i] = (PI64 / 2.0 * s * s).sin() as f32;
                }
                w
            };
            let mut walsh_perms = Vec::with_capacity(11);
            for m in 0..=10usize {
                let n = 1usize << m;
                let perm = (0..n)
                    .map(|i| {
                        let g = i ^ (i >> 1);
                        let mut r = 0usize;
                        for b in 0..m {
                            if ((g >> b) & 1) == 1 {
                                r |= 1usize << (m - 1 - b);
                            }
                        }
                        r
                    })
                    .collect();
                walsh_perms.push(perm);
            }
            Self {
                win_1024_1024: make_window(1024, 1024),
                win_1024_128: make_window(1024, 128),
                win_128_128: make_window(128, 128),
                walsh_perms,
            }
        })
    }

    fn window(&self, n: usize, k: usize) -> &[f32] {
        match (n, k) {
            (1024, 1024) => &self.win_1024_1024,
            (1024, 128) => &self.win_1024_128,
            _ => &self.win_128_128,
        }
    }

    fn walsh(&self, v: &mut [f32], n: usize, scratch: &mut [f32]) {
        if n <= 1 {
            return;
        }
        let m = n.trailing_zeros() as usize;
        let perm = &self.walsh_perms[m];
        for i in 0..n {
            scratch[perm[i]] = v[i];
        }
        let mut h = 1usize;
        while h < n {
            let mut i = 0usize;
            while i < n {
                for j in i..(i + h) {
                    let a = scratch[j];
                    let b = scratch[j + h];
                    scratch[j] = a + b;
                    scratch[j + h] = a - b;
                }
                i += 2 * h;
            }
            h <<= 1;
        }
        let s = 1.0f32 / (n as f32).sqrt();
        for i in 0..n {
            v[i] = scratch[i] * s;
        }
    }
}

#[derive(Clone, Debug, Default)]
struct AceStreamSetHeader {
    id: usize,
    predictive: bool,
    lfe_channels: Vec<usize>,
    mono_bandwidth: Vec<usize>,
    stereo_bandwidth: Vec<usize>,
    lfe_sizes: Vec<usize>,
    mono_sizes: Vec<usize>,
    stereo_sizes: Vec<usize>,
}

impl AceStreamSetHeader {
    fn composition(&self) -> Vec<usize> {
        let mut c = Vec::with_capacity(3 + self.lfe_channels.len());
        c.push(self.lfe_channels.len());
        c.push(self.mono_bandwidth.len());
        c.push(self.stereo_bandwidth.len());
        c.extend_from_slice(&self.lfe_channels);
        c
    }
}

#[derive(Clone, Debug)]
pub struct AceStreamSetPcm {
    pub full: Vec<Vec<f32>>,
    pub lfe: Vec<Vec<f32>>,
    pub mono_count: usize,
}

#[derive(Default)]
pub struct AceDecoder {
    pub sample_rate: usize,
    frame_duration: usize,
    deemphasis: bool,
    previous_headers: Vec<AceStreamSetHeader>,
    synced: bool,
    sets: Vec<(usize, AceStreamSetState)>,
}

impl AceDecoder {
    pub fn new() -> Self {
        Self {
            sample_rate: 48000,
            frame_duration: 1024,
            deemphasis: false,
            previous_headers: Vec::new(),
            synced: false,
            sets: Vec::new(),
        }
    }

    pub fn reset(&mut self) {
        self.synced = false;
        self.previous_headers.clear();
        self.sets.clear();
    }

    pub fn decode_frame(&mut self, r: &mut AceBits<'_>, end: usize) -> Option<Vec<AceStreamSetPcm>> {
        r.align();
        let is_sync = r.bool();
        if is_sync {
            let mut coded = 0usize;
            while coded <= 3 {
                if !r.bool() {
                    break;
                }
                coded += 1;
            }
            if coded > 1 {
                return None;
            }
            self.deemphasis = coded == 0;
            if r.unary(2) != 0 {
                return None;
            }
            self.frame_duration = 1024;
            self.sample_rate = if r.unary(2) == 0 { 48000 } else { 44100 };
            self.synced = true;
        }
        if !self.synced {
            return None;
        }
        let count = r.limits_vlc() + 1;
        let has_padding = r.bool();
        if count > 64 {
            return None;
        }
        let mut headers = Vec::with_capacity(count);
        for _ in 0..count {
            headers.push(self.read_stream_set_header(r, is_sync)?);
        }
        let padding = if has_padding { r.vlc(&[7, 31], &[]) } else { 0 };
        r.align();
        let mut cursor = r.position();
        let mut out = Vec::with_capacity(count);
        let mut seen = HashSet::new();
        for h in &headers {
            seen.insert(h.id);
            let comp = h.composition();
            let pos = if let Some(idx) = self.sets.iter().position(|(id, _)| *id == h.id) {
                if self.sets[idx].1.composition != comp {
                    self.sets[idx].1 = AceStreamSetState::new(h);
                }
                idx
            } else {
                self.sets.push((h.id, AceStreamSetState::new(h)));
                self.sets.len() - 1
            };
            out.push(self.sets[pos].1.decode(
                r,
                &mut cursor,
                h,
                self.sample_rate,
                self.frame_duration,
                self.deemphasis,
                end,
            ));
        }
        self.sets.retain(|(id, _)| seen.contains(id));
        self.previous_headers = headers;
        r.seek_to_bit((cursor + padding * 8).min(end));
        Some(out)
    }

    fn read_stream_set_header(
        &self,
        r: &mut AceBits<'_>,
        sync: bool,
    ) -> Option<AceStreamSetHeader> {
        let mut h = AceStreamSetHeader {
            id: r.limits_vlc(),
            ..Default::default()
        };
        if !sync
            && let Some(prev) = self.previous_headers.iter().find(|p| p.id == h.id)
        {
            h.predictive = true;
            h.lfe_channels = prev.lfe_channels.clone();
            h.mono_bandwidth = prev.mono_bandwidth.clone();
            h.stereo_bandwidth = prev.stereo_bandwidth.clone();
        }
        if !h.predictive {
            const COMPOSITIONS: [(usize, usize, usize); 10] = [
                (0, 1, 0),
                (0, 0, 1),
                (1, 1, 2),
                (1, 1, 3),
                (1, 1, 5),
                (0, 1, 2),
                (0, 0, 4),
                (1, 1, 4),
                (1, 2, 3),
                (1, 2, 4),
            ];
            let code = r.limits_vlc();
            let (mono, stereo);
            if code < COMPOSITIONS.len() {
                let (lfe, m, s) = COMPOSITIONS[code];
                mono = m;
                stereo = s;
                h.lfe_channels = vec![1; lfe];
            } else if code == 10 {
                let lfe = r.limits_vlc();
                if lfe > 16 {
                    return None;
                }
                h.lfe_channels = (0..lfe).map(|_| 1 + r.limits_vlc()).collect();
                mono = r.limits_vlc();
                stereo = r.limits_vlc();
            } else {
                return None;
            }
            if mono > 64 || stereo > 64 {
                return None;
            }
            if mono + stereo == 1 {
                let mode = r.uint(2);
                h.mono_bandwidth = vec![mode; mono];
                h.stereo_bandwidth = vec![mode; stereo];
            } else if !r.bool() {
                let m = r.uint(2);
                let s = r.uint(2);
                h.mono_bandwidth = vec![m; mono];
                h.stereo_bandwidth = vec![s; stereo];
            } else {
                h.mono_bandwidth = (0..mono).map(|_| r.uint(2)).collect();
                h.stereo_bandwidth = (0..stereo).map(|_| r.uint(2)).collect();
            }
        }
        h.lfe_sizes = (0..h.lfe_channels.len()).map(|_| r.five_ten()).collect();
        h.mono_sizes = (0..h.mono_bandwidth.len())
            .map(|_| r.vlc(&[2, 7, 9, 13], &[24, 32]))
            .collect();
        h.stereo_sizes = (0..h.stereo_bandwidth.len())
            .map(|_| r.vlc(&[2, 7, 9, 13], &[24, 32]))
            .collect();
        Some(h)
    }
}

struct AceStreamSetState {
    composition: Vec<usize>,
    lfe: Vec<AceLfeChannel>,
    mono: Vec<AceStream>,
    stereo: Vec<AceStream>,
    lfe_per_stream: Vec<usize>,
}

impl AceStreamSetState {
    fn new(h: &AceStreamSetHeader) -> Self {
        let total_lfe: usize = h.lfe_channels.iter().sum();
        Self {
            composition: h.composition(),
            lfe_per_stream: h.lfe_channels.clone(),
            lfe: (0..total_lfe).map(|_| AceLfeChannel::new()).collect(),
            mono: h.mono_bandwidth.iter().map(|_| AceStream::new(false)).collect(),
            stereo: h
                .stereo_bandwidth
                .iter()
                .map(|_| AceStream::new(true))
                .collect(),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn decode(
        &mut self,
        r: &mut AceBits<'_>,
        cursor: &mut usize,
        h: &AceStreamSetHeader,
        sample_rate: usize,
        frame_duration: usize,
        deemphasis: bool,
        end: usize,
    ) -> AceStreamSetPcm {
        let mut lfe_out = Vec::with_capacity(self.lfe.len());
        let mut k = 0usize;
        for (s, &channels) in self.lfe_per_stream.iter().enumerate() {
            let start = *cursor;
            *cursor += h.lfe_sizes.get(s).copied().unwrap_or(0) * 8;
            r.seek_to_bit(start);
            r.start_stream(cursor.saturating_sub(start));
            for _ in 0..channels {
                self.lfe[k].decode(r, h.predictive, frame_duration, *cursor <= end);
                lfe_out.push(self.lfe[k].output.clone());
                k += 1;
            }
            r.end_stream();
        }
        let mut full = Vec::with_capacity(self.mono.len() + 2 * self.stereo.len());
        for (i, stream) in self.mono.iter_mut().enumerate() {
            let start = *cursor;
            *cursor += h.mono_sizes[i] * 8;
            r.seek_to_bit(start);
            let cap = if *cursor <= end {
                cursor.saturating_sub(start)
            } else {
                0
            };
            stream.decode(
                r,
                cap,
                h.predictive,
                h.mono_bandwidth[i],
                sample_rate,
                frame_duration,
                deemphasis,
            );
            full.push(stream.output[0].clone());
        }
        for (i, stream) in self.stereo.iter_mut().enumerate() {
            let start = *cursor;
            *cursor += h.stereo_sizes[i] * 8;
            r.seek_to_bit(start);
            let cap = if *cursor <= end {
                cursor.saturating_sub(start)
            } else {
                0
            };
            stream.decode(
                r,
                cap,
                h.predictive,
                h.stereo_bandwidth[i],
                sample_rate,
                frame_duration,
                deemphasis,
            );
            full.push(stream.output[0].clone());
            full.push(stream.output[1].clone());
        }
        r.end_stream();
        AceStreamSetPcm {
            full,
            lfe: lfe_out,
            mono_count: self.mono.len(),
        }
    }
}

struct AceLfeChannel {
    output: Vec<f32>,
    decimated: Vec<f32>,
    noise: AceNoise,
}

impl AceLfeChannel {
    const DECIMATION: usize = 64;
    const TAPS: usize = 16;

    fn new() -> Self {
        Self {
            output: vec![0.0; 1024],
            decimated: vec![0.0; 32],
            noise: AceNoise::default(),
        }
    }

    fn decode(&mut self, r: &mut AceBits<'_>, predictive: bool, frame_duration: usize, valid: bool) {
        let count = frame_duration / Self::DECIMATION;
        if count != Self::TAPS {
            return;
        }
        let mut current = vec![0.0f32; count];
        if valid {
            let mut resolution = [8isize, 10, 12][r.uniform(3).min(2)];
            let s_raw = r.uint(2);
            let savings = if s_raw == 0 { 0 } else { (s_raw + 1) as isize };
            let dbnorm = r.uint(6);
            let mut mode = 3usize;
            let mut predictor = [0.0f32; 2];
            let mut values = vec![0isize; count];
            if savings != 0 {
                for slot in &mut predictor {
                    let index = r.uniform(255);
                    let t = REFLECTION_TABLE[((index + (index & 1)) / 2).min(127)] as f32 / 65536.0;
                    *slot = if (index & 1) == 1 { -t } else { t };
                }
                predictor[0] = -predictor[0] / (1.0 + predictor[1]);
                predictor[1] = -predictor[1];
                resolution -= savings;
                values = Self::read_residuals(r, resolution, count);
                mode = usize::from(predictive);
            } else if dbnorm <= 45 {
                values = Self::read_residuals(r, resolution, count);
                mode = 0;
            } else if dbnorm <= 60 {
                resolution -= 4;
                values = Self::read_residuals(r, resolution, count);
                mode = 0;
            }
            let linear = Self::db_to_linear(dbnorm);
            let step = 4.48 / (linear * ((1usize << resolution.max(1) as usize) >> 1) as f32);
            match mode {
                1 => {
                    let mut x1 = self.decimated[count + count - 1];
                    let mut x2 = self.decimated[count + count - 2];
                    for i in 0..count {
                        let x = values[i] as f32 * step + predictor[0] * x1 + predictor[1] * x2;
                        current[i] = x;
                        x2 = x1;
                        x1 = x;
                    }
                }
                0 => {
                    for i in 0..count {
                        current[i] = values[i] as f32 * step;
                    }
                }
                _ => {
                    for slot in &mut current {
                        *slot = self.noise.uniform() * 1.73 / linear;
                    }
                }
            }
        }
        self.decimated.copy_within(count..(2 * count), 0);
        self.decimated[count..(2 * count)].copy_from_slice(&current[..count]);
        let filter = &uhd_tables::LFE_INTERPOLATION;
        let gain = Self::DECIMATION as f32;
        for n in 0..count {
            for i in 0..Self::DECIMATION {
                let mut acc = 0.0f32;
                for k in 0..Self::TAPS {
                    let idx = n + Self::TAPS - 1 - k;
                    if idx < 2 * count {
                        acc += filter[i + k * Self::DECIMATION] * self.decimated[idx];
                    }
                }
                self.output[n * Self::DECIMATION + i] = acc * gain;
            }
        }
    }

    fn read_residuals(r: &mut AceBits<'_>, resolution: isize, count: usize) -> Vec<isize> {
        let res = resolution.max(1) as usize;
        let k = r.uniform(res);
        (0..count)
            .map(|_| {
                let s = r.golomb(1usize << res, k) as isize;
                if (s & 1) == 1 {
                    -(s + 1) / 2
                } else {
                    s / 2
                }
            })
            .collect()
    }

    fn db_to_linear(n: usize) -> f32 {
        #[allow(clippy::excessive_precision)]
        const CRT: [f32; 3] = [1.0, 1.25992107, 1.58740103];
        let p = n % 3;
        CRT[p] * 2.0f32.powi(((n - p) / 3) as i32)
    }
}

struct AceStream {
    stereo: bool,
    channels: usize,
    output: [Vec<f32>; 2],

    prev_coded_bands: usize,
    prev_alloc_parameter: usize,
    prev_min_guaranteed: isize,
    prev_ms_mono: usize,
    prev_alloc: [isize; Self::BANDS],
    prev_lognorm: [[i32; Self::BANDS]; 2],
    prev_lag: isize,
    prev_gains: [f32; 3],
    known: bool,

    pending: [Vec<f32>; 2],
    pending_short: bool,
    pending_lag: isize,
    pending_gains: [f32; 3],
    pending_deemphasis: bool,
    older_lag: isize,
    older_gains: [f32; 3],
    history: [Vec<f32>; 2],
    deemphasis_state: [f32; 2],

    cfg: &'static DtsUhdBands,
    total_bits: isize,
    predictive: bool,
    eff_bands: usize,
    coded_bands: usize,
    coding_mode: usize,
    first_ch: usize,
    last_ch: usize,
    neff: usize,
    min_guaranteed: isize,
    is_short: bool,
    highres: bool,
    shf: bool,
    thf: bool,
    reconditioning: usize,
    alloc_model: usize,
    alloc_parameter: usize,
    ms_mono: usize,
    unallocated: isize,
    lag: isize,
    gains: [f32; 3],
    lognorm_wo: [[i32; Self::BANDS]; 2],
    lognorm: [[i32; Self::BANDS]; 2],
    alloc: [isize; Self::BANDS],
    alloc_max: [isize; Self::BANDS],
    alloc_min: [isize; Self::BANDS],
    alloc_delta: [isize; Self::BANDS],
    first_refinement: [usize; Self::BANDS],
    saved_late: [usize; Self::BANDS],
    late_refinement: [usize; Self::BANDS],
    band_blocks: [usize; Self::BANDS],
    stereo_flag: [usize; Self::BANDS],
    lr_mode: [usize; 3],
    spectrum: Vec<f32>,
    scratch: Vec<f32>,
    frame_buffer: Vec<f32>,
    noise: AceNoise,
    mdct_long: Mdct,
    mdct_short: Mdct,
}

impl AceStream {
    const BANDS: usize = 22;
    const MINUS_INFINITY: i32 = -32 << 10;
    const K_CODING_FULL: usize = 0;
    const K_CODING_OFF: usize = 1;
    const K_CODING_LEFT: usize = 2;
    const K_CODING_RIGHT: usize = 3;
    const STEREO_MID_SIDE_MONO: usize = 1;
    const STEREO_LEFT_RIGHT: usize = 2;
    const STEREO_MID_SIDE: usize = 3;

    fn new(stereo: bool) -> Self {
        Self {
            stereo,
            channels: if stereo { 2 } else { 1 },
            output: [vec![0.0; 1024], vec![0.0; 1024]],
            prev_coded_bands: 0,
            prev_alloc_parameter: 10,
            prev_min_guaranteed: 0,
            prev_ms_mono: 0,
            prev_alloc: [0; Self::BANDS],
            prev_lognorm: [[Self::MINUS_INFINITY; Self::BANDS]; 2],
            prev_lag: 0,
            prev_gains: [0.0; 3],
            known: false,
            pending: [vec![0.0; 1024], vec![0.0; 1024]],
            pending_short: false,
            pending_lag: 0,
            pending_gains: [0.0; 3],
            pending_deemphasis: false,
            older_lag: 0,
            older_gains: [0.0; 3],
            history: [vec![0.0; 1024], vec![0.0; 1024]],
            deemphasis_state: [0.0; 2],
            cfg: &uhd_tables::BANDS_48,
            total_bits: 0,
            predictive: false,
            eff_bands: 22,
            coded_bands: 0,
            coding_mode: 0,
            first_ch: 0,
            last_ch: 0,
            neff: 1,
            min_guaranteed: 1,
            is_short: false,
            highres: false,
            shf: false,
            thf: false,
            reconditioning: 0,
            alloc_model: 0,
            alloc_parameter: 10,
            ms_mono: 0,
            unallocated: 0,
            lag: 0,
            gains: [0.0; 3],
            lognorm_wo: [[0; Self::BANDS]; 2],
            lognorm: [[0; Self::BANDS]; 2],
            alloc: [0; Self::BANDS],
            alloc_max: [0; Self::BANDS],
            alloc_min: [0; Self::BANDS],
            alloc_delta: [0; Self::BANDS],
            first_refinement: [0; Self::BANDS],
            saved_late: [0; Self::BANDS],
            late_refinement: [0; Self::BANDS],
            band_blocks: [1; Self::BANDS],
            stereo_flag: [Self::STEREO_LEFT_RIGHT; Self::BANDS],
            lr_mode: [0; 3],
            spectrum: vec![0.0; 2048],
            scratch: vec![0.0; 2048],
            frame_buffer: vec![0.0; 1024],
            noise: AceNoise::default(),
            mdct_long: Mdct::new(2048).expect("2048 is valid MDCT size"),
            mdct_short: Mdct::new(256).expect("256 is valid MDCT size"),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn decode(
        &mut self,
        r: &mut AceBits<'_>,
        capacity: usize,
        header_predictive: bool,
        bandwidth: usize,
        sample_rate: usize,
        frame_duration: usize,
        deemphasis: bool,
    ) {
        r.start_stream(capacity);
        self.total_bits = capacity as isize;
        self.predictive = header_predictive && self.known;
        self.cfg = if sample_rate == 44100 {
            &uhd_tables::BANDS_44
        } else {
            &uhd_tables::BANDS_48
        };
        self.eff_bands = [17, 19, 21, 22][bandwidth.min(3)];
        self.spectrum.fill(0.0);
        for ch in 0..2 {
            self.lognorm_wo[ch].fill(Self::MINUS_INFINITY);
            self.lognorm[ch].fill(Self::MINUS_INFINITY);
        }
        self.alloc.fill(0);
        self.first_refinement.fill(0);
        self.late_refinement.fill(0);
        self.saved_late.fill(0);
        self.band_blocks.fill(1);
        self.stereo_flag.fill(Self::STEREO_LEFT_RIGHT);
        self.alloc_parameter = 10;
        self.is_short = false;
        self.coded_bands = 0;
        self.ms_mono = 0;

        if capacity > 0 {
            self.coding_mode = r.unary(4);
            if !self.stereo || self.coding_mode == Self::K_CODING_FULL {
                self.first_ch = 0;
                self.last_ch = self.channels - 1;
            } else {
                self.first_ch = if self.coding_mode == Self::K_CODING_LEFT {
                    0
                } else {
                    1
                };
                self.last_ch = self.first_ch;
            }
            self.neff = self.last_ch - self.first_ch + 1;
            self.min_guaranteed = self.neff as isize;
            for b in 0..Self::BANDS {
                self.alloc_max[b] = self.cfg.alloc_max[b] as isize * self.neff as isize
                    + if self.stereo {
                        self.cfg.sizes[b] as isize
                    } else {
                        0
                    };
                self.alloc_min[b] = (self.channels as isize).max(self.cfg.alloc_min[b] as isize);
            }
            self.read_long_term_synthesis(r);
            if self.coding_mode != Self::K_CODING_OFF {
                self.highres = if self.total_bits < 1360 * self.neff as isize {
                    false
                } else {
                    r.bool()
                };
                self.is_short = r.bool();
                self.shf = r.bool();
                self.thf = if self.is_short { r.bool() } else { false };
                self.read_lognorm_primary(r);
                self.read_band_blocks(r);
                self.reconditioning = r.uint(2);
                self.read_allocation(r);
                self.first_lognorm_refinement(r);
                self.read_all_bands(r);
                self.late_lognorm_refinement(r);
                self.apply_lognorms();
                self.temporal_hole_fill();
            }
        } else {
            self.coding_mode = Self::K_CODING_OFF;
            self.lag = 0;
            self.gains = [0.0; 3];
        }
        r.end_stream();
        self.synthesize(frame_duration, deemphasis);

        self.prev_coded_bands = self.coded_bands;
        self.prev_alloc_parameter = self.alloc_parameter;
        self.prev_min_guaranteed = self.min_guaranteed;
        self.prev_ms_mono = self.ms_mono;
        self.prev_alloc = self.alloc;
        self.prev_lognorm = self.lognorm_wo;
        self.prev_lag = self.lag;
        self.prev_gains = self.gains;
        self.known = capacity > 0;
    }

    fn read_long_term_synthesis(&mut self, r: &mut AceBits<'_>) {
        self.lag = 0;
        self.gains = [0.0; 3];
        if !r.bool() {
            return;
        }
        let codebook = &uhd_tables::LTS_CODEBOOK;
        let filter = |i: usize| -> [f32; 3] {
            [codebook[3 * i], codebook[3 * i + 1], codebook[3 * i + 2]]
        };
        if !(self.predictive && self.prev_lag > 0) {
            self.lag = r.uniform(1020) as isize + 3;
            self.gains = filter(r.uniform(29));
        } else {
            let diff = AceMath::negative_rice(r.golomb_limited(1020, 4, 127) as isize);
            self.lag = AceMath::modular(self.prev_lag + diff, 3, 1022);
            self.gains = if r.bool() {
                filter(r.uniform(29))
            } else {
                self.prev_gains
            };
        }
    }

    fn read_lognorm_primary(&mut self, r: &mut AceBits<'_>) {
        let transform = usize::from(self.is_short);
        let sync = usize::from(!self.predictive);
        let kboost = r.unary(6);
        for band in 0..self.eff_bands {
            let g = ((sync * 2 + transform) * Self::BANDS + band) * 3;
            let alpha = uhd_tables::LOGNORM_GOLOMB[g] as usize;
            let k = uhd_tables::LOGNORM_GOLOMB[g + 1] as usize + kboost;
            let limit = uhd_tables::LOGNORM_GOLOMB[g + 2] as usize;
            for ch in self.first_ch..=self.last_ch {
                let code = r.golomb_limited(alpha, k, limit) as isize;
                self.lognorm_wo[ch][band] = (AceMath::positive_rice(code) as i32) << 10;
            }
        }
        for ch in self.first_ch..=self.last_ch {
            let mut residual = 0i64;
            for band in 0..self.eff_bands {
                let f = uhd_tables::FORWARD_PREDICTOR[sync * Self::BANDS + band] as i64;
                let bcoef = uhd_tables::BAND_PREDICTOR[sync * Self::BANDS + band] as i64;
                let previous = self.prev_lognorm[ch][band].max(-16 << 10) as i64;
                residual = ((bcoef * residual) >> 10) + self.lognorm_wo[ch][band] as i64;
                self.lognorm_wo[ch][band] = (((f * previous) >> 10) + residual) as i32;
            }
        }
        self.transfer_lognorms();
    }

    fn transfer_lognorms(&mut self) {
        for ch in self.first_ch..=self.last_ch {
            for band in 0..self.eff_bands {
                self.lognorm[ch][band] =
                    self.lognorm_wo[ch][band] + self.cfg.lognorm_offsets[band];
            }
        }
    }

    #[inline]
    fn refinement_correction(nbits: usize, bits: usize, level: usize) -> i32 {
        let half = (1i64 << 10) / (1i64 << (level + 1));
        ((((2 * bits as i64 + 1) << 10) / (1i64 << (nbits + level + 1))) - half) as i32
    }

    fn first_lognorm_refinement(&mut self, r: &mut AceBits<'_>) {
        for band in 0..self.eff_bands {
            let n = self.first_refinement[band];
            if n > 0 {
                for ch in self.first_ch..=self.last_ch {
                    self.lognorm_wo[ch][band] += Self::refinement_correction(n, r.uint(n), 0);
                }
            }
        }
        self.transfer_lognorms();
    }

    fn late_lognorm_refinement(&mut self, r: &mut AceBits<'_>) {
        let mut remaining = self.neff * (r.left() / self.neff);
        for band in 0..self.eff_bands {
            self.late_refinement[band] = 0;
            if self.first_refinement[band] < 8 {
                let take = self.saved_late[band].min(remaining / self.neff);
                self.late_refinement[band] = take;
                remaining -= take * self.neff;
            }
        }
        let mut previous = usize::MAX;
        let mut rounds = 0usize;
        while remaining >= self.neff && (rounds < 2 || previous != remaining) {
            previous = remaining;
            for band in 0..self.eff_bands {
                if remaining < self.neff {
                    break;
                }
                if self.first_refinement[band] + self.late_refinement[band] < 8
                    && (rounds > 0 || self.saved_late[band] == 0)
                {
                    self.late_refinement[band] += 1;
                    remaining -= self.neff;
                }
            }
            rounds += 1;
        }
        for band in 0..self.eff_bands {
            let n = self.late_refinement[band];
            if n > 0 {
                for ch in self.first_ch..=self.last_ch {
                    let bits = r.uint(n);
                    self.lognorm_wo[ch][band] +=
                        Self::refinement_correction(n, bits, self.first_refinement[band]);
                }
            }
        }
        self.transfer_lognorms();
    }

    fn apply_lognorms(&mut self) {
        for ch in 0..self.channels {
            for band in 0..self.eff_bands {
                let ln = self.lognorm[ch][band];
                let norm = if ln <= Self::MINUS_INFINITY || ch < self.first_ch || ch > self.last_ch
                {
                    0.0
                } else {
                    (ln as f32 / 1024.0).exp2()
                };
                let base = ch * 1024;
                let s = self.cfg.boundaries[band];
                let e = self.cfg.boundaries[band + 1];
                for sample in &mut self.spectrum[base + s..base + e] {
                    *sample *= norm;
                }
            }
        }
    }

    fn read_band_blocks(&mut self, r: &mut AceBits<'_>) {
        let mut changes = [0isize; Self::BANDS];
        if r.bool() {
            let dk = [2usize, 3, 0, 1][r.unary(4)];
            let diff = dk >> 1;
            let k = dk & 1;
            let head = 1 + r.uniform(self.eff_bands);
            let narrow_count = self.cfg.narrow_bands;
            for (band, chg) in changes.iter_mut().enumerate().take(head.min(self.eff_bands)) {
                let narrow = band < narrow_count;
                let alpha = if narrow { 4 } else { 5 };
                let m = if k == 0 {
                    r.unary(alpha)
                } else {
                    r.uniform(alpha)
                };
                if diff == 0 {
                    if self.is_short {
                        *chg = if narrow {
                            [0, -1, -2, -3][m.min(3)]
                        } else {
                            [0, 1, -1, -2, -3][m.min(4)]
                        };
                    } else {
                        *chg = m as isize;
                    }
                } else {
                    *chg = AceMath::positive_rice(m as isize);
                }
            }
            if diff == 1 {
                let minimum = if self.is_short { -3isize } else { 0isize };
                let enforce = |v: isize, narrow: bool| -> isize {
                    AceMath::modular(v, minimum, minimum + if narrow { 4 } else { 5 } - 1)
                };
                changes[0] = enforce(changes[0], narrow_count > 0);
                for band in 1..self.eff_bands {
                    changes[band] = enforce(changes[band] + changes[band - 1], band < narrow_count);
                }
            }
        }
        let base = if self.is_short { 3isize } else { 0isize };
        for (band, &chg) in changes.iter().enumerate().take(self.eff_bands) {
            let log = (base + chg).clamp(0, 4) as usize;
            self.band_blocks[band] = (1usize << log).min(self.cfg.sizes[band]);
        }
    }

    #[inline]
    fn bits_step(&self, band: usize) -> isize {
        let bins = (self.neff * self.cfg.sizes[band]) as isize;
        if bins < 6 {
            bins.max(1)
        } else if bins < 48 {
            6
        } else {
            bins / 8
        }
    }

    #[inline]
    fn steps_band(&self, band: usize) -> usize {
        (self.alloc_max[band] / self.bits_step(band)).max(0) as usize
    }

    fn read_num_bands(
        &self,
        r: &mut AceBits<'_>,
        alpha: usize,
        k: usize,
        limit: usize,
        previous: usize,
    ) -> usize {
        if !self.predictive {
            return r.uniform(alpha);
        }
        let g = r.golomb_limited(alpha, k, limit) as isize;
        let residual = AceMath::negative_rice(g) + previous as isize;
        AceMath::modular(residual, 0, alpha as isize - 1) as usize
    }

    fn read_allocation(&mut self, r: &mut AceBits<'_>) {
        self.alloc_delta.fill(0);
        self.alloc.fill(0);
        let noncoded = self.read_num_bands(
            r,
            self.eff_bands + 1,
            0,
            7,
            self.eff_bands.saturating_sub(self.prev_coded_bands),
        );
        self.coded_bands = self.eff_bands.saturating_sub(noncoded);
        let remaining = r.left() as isize;
        if self.coded_bands == 0 {
            if remaining >= self.eff_bands as isize * self.min_guaranteed {
                for b in 0..self.eff_bands {
                    self.alloc[b] = self.min_guaranteed;
                }
            }
            self.finish_allocation();
            return;
        }
        if self.stereo && self.coding_mode == Self::K_CODING_FULL {
            self.ms_mono = self.read_num_bands(r, self.eff_bands, 0, 7, self.prev_ms_mono);
        }
        self.read_stereo_flags(r);
        self.alloc_model = r.uniform(6);
        let mut choose_basic = false;
        match self.alloc_model {
            0..=2 => {
                self.read_alloc_parameter(r);
                self.read_alloc_delta(r);
            }
            3 => self.read_alloc_parameter(r),
            4 => self.alloc_parameter = 10,
            _ => {
                choose_basic = r.bool();
                if choose_basic {
                    self.read_alloc_parameter(r);
                }
            }
        }
        match self.alloc_model {
            1 => {
                let adjustments = self.alloc_delta;
                let mut out = [0isize; Self::BANDS];
                self.allocation_model(remaining, &adjustments, &mut out);
                self.alloc = out;
            }
            2 => {
                let mut adjustments = self.adjustments_from_lognorms();
                for (b, adj) in adjustments.iter_mut().enumerate().take(self.eff_bands) {
                    let step = self.bits_step(b);
                    if *adj > step {
                        *adj -= step;
                    }
                    *adj += self.alloc_delta[b];
                }
                let mut out = [0isize; Self::BANDS];
                self.allocation_model(remaining, &adjustments, &mut out);
                self.alloc = out;
            }
            0 => {
                let mut adjustments = self.adjustments_from_lognorms();
                for (adj, &delta) in adjustments
                    .iter_mut()
                    .zip(self.alloc_delta.iter())
                    .take(self.eff_bands)
                {
                    *adj = (*adj + delta).max(0);
                }
                let mut out = [0isize; Self::BANDS];
                self.allocation_model(remaining, &adjustments, &mut out);
                self.alloc = out;
            }
            3 => {
                let adjustments = self.adjustments_from_lognorms();
                let mut cost = 0isize;
                for (b, &adj) in adjustments.iter().enumerate().take(self.coded_bands) {
                    let step = self.bits_step(b);
                    cost += 1 + if adj > 0 {
                        (adj + step / 2) / step
                    } else {
                        0
                    };
                }
                let mut reference = [0isize; Self::BANDS];
                self.allocation_model(remaining - cost, &adjustments, &mut reference);
                self.read_alloc_diff_steps(r, self.coded_bands, &reference, self.min_guaranteed);
            }
            4 => {
                if self.predictive {
                    let prev = self.prev_alloc;
                    self.read_alloc_diff_steps(
                        r,
                        self.prev_coded_bands,
                        &prev,
                        self.prev_min_guaranteed,
                    );
                } else {
                    let zeros = [0isize; Self::BANDS];
                    self.read_alloc_diff_steps(r, 0, &zeros, 0);
                }
            }
            _ => {
                let estimate = [60isize, 72][self.neff.min(2) - 1];
                let mut foundation = [0isize; Self::BANDS];
                if choose_basic {
                    let zeros = [0isize; Self::BANDS];
                    self.allocation_model(remaining - estimate, &zeros, &mut foundation);
                }
                self.allocation_from_foundation(r, choose_basic, &foundation);
            }
        }
        self.finish_allocation();
    }

    fn finish_allocation(&mut self) {
        self.first_refinement_allocation();
        let mut total = 0isize;
        for b in 0..self.eff_bands {
            total += self.alloc[b] + (self.neff * self.first_refinement[b]) as isize;
        }
        self.unallocated = self.total_bits - total;
    }

    fn read_alloc_parameter(&mut self, r: &mut AceBits<'_>) {
        if !self.predictive {
            self.alloc_parameter = r.unary(11);
        } else {
            let u = r.uniform(11) as isize;
            self.alloc_parameter =
                AceMath::center_map(11, self.prev_alloc_parameter.min(10) as isize, u) as usize;
        }
    }

    fn read_alloc_delta(&mut self, r: &mut AceBits<'_>) {
        let head = if self.alloc_model == 0 {
            if r.bool() {
                0
            } else {
                r.uniform(self.eff_bands) + 1
            }
        } else {
            r.uniform(self.eff_bands + 1)
        };
        for band in 0..head.min(self.eff_bands) {
            let steps = r.unary(self.steps_band(band) + 1) as isize;
            self.alloc_delta[band] = steps * self.bits_step(band);
        }
    }

    fn read_stereo_flags(&mut self, r: &mut AceBits<'_>) {
        if !self.stereo {
            return;
        }
        let non_mono = self.eff_bands.saturating_sub(self.ms_mono);
        for b in non_mono..self.eff_bands {
            self.stereo_flag[b] = Self::STEREO_MID_SIDE_MONO;
        }
        if self.coding_mode != Self::K_CODING_FULL {
            return;
        }
        let mut has_left_right = false;
        if r.bool() {
            let ms = r.bool();
            let flag = if ms {
                Self::STEREO_MID_SIDE
            } else {
                Self::STEREO_LEFT_RIGHT
            };
            self.stereo_flag[..non_mono].fill(flag);
            has_left_right = !ms;
        } else {
            for b in 0..non_mono {
                let ms = r.bool();
                self.stereo_flag[b] = if ms {
                    Self::STEREO_MID_SIDE
                } else {
                    Self::STEREO_LEFT_RIGHT
                };
                if !ms {
                    has_left_right = true;
                }
            }
        }
        let regions = if non_mono == 0 {
            0
        } else {
            Self::region(non_mono - 1) + 1
        };
        self.lr_mode = [0; 3];
        if !has_left_right || r.bool() {
            return;
        }
        let per_region = [4usize, 8, self.eff_bands.saturating_sub(12)];
        let mut band = 0usize;
        for (region, &region_bands) in per_region.iter().enumerate().take(regions) {
            let mut includes = false;
            for _ in 0..region_bands {
                if band < Self::BANDS && self.stereo_flag[band] == Self::STEREO_LEFT_RIGHT {
                    includes = true;
                }
                band += 1;
            }
            if includes {
                let mut mode = r.uint(1);
                if mode == 1 {
                    mode = r.uint(2) + 1;
                }
                self.lr_mode[region] = mode;
            }
        }
    }

    #[inline]
    fn region(band: usize) -> usize {
        if band < 4 {
            0
        } else if band < 12 {
            1
        } else {
            2
        }
    }

    fn allocation_model(
        &self,
        available: isize,
        adjustments: &[isize; Self::BANDS],
        out: &mut [isize; Self::BANDS],
    ) -> isize {
        let mut low = 0isize;
        let mut high = 8 << 10;
        for _ in 0..13 {
            let mid = (low + high) / 2;
            if self.allocation_step(mid, adjustments, out) > available {
                high = mid;
            } else {
                low = mid;
            }
        }
        self.allocation_step(low, adjustments, out)
    }

    fn allocation_step(
        &self,
        first: isize,
        adjustments: &[isize; Self::BANDS],
        out: &mut [isize; Self::BANDS],
    ) -> isize {
        out.fill(0);
        let slope = uhd_tables::ALLOCATION_SLOPE[self.alloc_parameter.min(20)] as isize;
        for band in 0..self.coded_bands {
            let mut per_bin = first - (band as isize) * slope - if band > 19 { 1 << 10 } else { 0 };
            per_bin = per_bin.max(0);
            let mut bits = (self.cfg.sizes[band] * self.channels) as isize * per_bin
                + if first > 0 { adjustments[band] << 10 } else { 0 };
            bits = bits.clamp(self.min_guaranteed << 10, self.alloc_max[band] << 10);
            out[band] = bits >> 10;
        }
        let mut last: isize = -1;
        for band in (0..self.coded_bands).rev() {
            if out[band] >= self.alloc_min[band] {
                last = band as isize;
                break;
            }
        }
        if last >= 0 {
            for (o, &min_val) in out
                .iter_mut()
                .zip(self.alloc_min.iter())
                .take(last as usize + 1)
            {
                *o = (*o).max(min_val);
            }
        }
        let start_min = (last + 1) as usize;
        if self.coded_bands > start_min {
            out[start_min..self.coded_bands].fill(self.min_guaranteed);
        }
        out[..self.eff_bands].iter().sum()
    }

    fn adjustments_from_lognorms(&self) -> [isize; Self::BANDS] {
        let mut level = [0isize; Self::BANDS];
        let mut peak = isize::MIN;
        for (band, lvl) in level.iter_mut().enumerate().take(self.eff_bands) {
            let mut l = Self::MINUS_INFINITY;
            for ch in self.first_ch..=self.last_ch {
                l = l.max(self.lognorm[ch][band]);
            }
            *lvl = l as isize - (((self.cfg.log_sizes[band] as isize) << 6) / 2);
            peak = peak.max(*lvl);
        }
        let mut adjustments = [0isize; Self::BANDS];
        let mut total = 0isize;
        for band in 0..self.eff_bands {
            let unmasked = (level[band] - peak + (8 << 10)).max(0) / 2;
            let bins = (self.channels * self.cfg.sizes[band]) as isize;
            let bits = ((unmasked * bins) >> 10).min(self.alloc_max[band]);
            adjustments[band] = bits;
            total += bits;
        }
        let cap = ((self.total_bits - 60) / 2).max(0);
        if total > cap && total > 0 {
            for adj in adjustments.iter_mut().take(self.eff_bands) {
                if *adj > 0 {
                    *adj = *adj * cap / total;
                }
            }
        }
        adjustments
    }

    fn read_alloc_diff_steps(
        &mut self,
        r: &mut AceBits<'_>,
        reference_bands: usize,
        reference: &[isize; Self::BANDS],
        reference_guaranteed: isize,
    ) {
        let mut ref1 = [0isize; Self::BANDS];
        let mut maxima = [0isize; Self::BANDS];
        for b in 0..self.eff_bands {
            ref1[b] = if reference[b] >= reference_guaranteed {
                reference[b] - reference_guaranteed
            } else {
                0
            };
            maxima[b] = (self.alloc_max[b] - self.min_guaranteed).max(0);
        }
        let mut dmin = [0isize; Self::BANDS];
        let mut dmax = [0isize; Self::BANDS];
        let mut max_alpha = 0isize;
        for b in 0..self.coded_bands {
            let mut r_val = if b < reference_bands { ref1[b] } else { 0 };
            if r_val > maxima[b] {
                r_val = maxima[b];
                ref1[b] = r_val;
            }
            let step = self.bits_step(b);
            dmax[b] = (maxima[b] - r_val + step - 1) / step;
            dmin[b] = -((r_val + step - 1) / step);
            max_alpha = max_alpha.max(dmax[b] - dmin[b] + 1);
        }
        let k = r.unary(AceMath::num_bits(max_alpha - 1));
        for b in 0..self.coded_bands {
            let alpha = dmax[b] - dmin[b] + 1;
            let g = r.golomb(alpha.max(1) as usize, k) as isize;
            let mapped = AceMath::center_map(alpha, -dmin[b], g);
            let delta = mapped + dmin[b];
            let r_val = if b < reference_bands { ref1[b] } else { 0 };
            self.alloc[b] =
                (r_val + self.bits_step(b) * delta).clamp(0, maxima[b]) + self.min_guaranteed;
        }
    }

    fn allocation_from_foundation(
        &mut self,
        r: &mut AceBits<'_>,
        basic: bool,
        foundation: &[isize; Self::BANDS],
    ) {
        let q = r.unary(7);
        self.alloc.fill(0);
        let mut alphas = [1usize; Self::BANDS];
        let mut alpha = 0usize;
        for (alpha_slot, &max_val) in alphas
            .iter_mut()
            .zip(self.alloc_max.iter())
            .take(self.coded_bands)
        {
            *alpha_slot = ((max_val.max(0) as usize) >> q) + 1;
            alpha = alpha.max(*alpha_slot);
        }
        let k = r.uniform(alpha);
        for b in 0..self.coded_bands {
            if basic {
                let delta = AceMath::negative_rice(r.golomb(alphas[b], k) as isize);
                self.alloc[b] = AceMath::modular(
                    (foundation[b] >> q) + delta,
                    0,
                    alphas[b] as isize - 1,
                ) << q;
            } else {
                self.alloc[b] = (r.golomb(alphas[b], k) as isize) << q;
            }
        }
    }

    fn first_refinement_allocation(&mut self) {
        let mut carry = 0isize;
        for band in 0..self.coded_bands {
            let size = self.cfg.sizes[band] as isize;
            let total = self.alloc[band] + carry;
            let band_allocation = total.min(self.alloc_max[band]);
            let mut remainder = total - band_allocation;
            let bins = size * self.channels as isize;
            let mut tentative =
                (band_allocation << 10) + bins * self.cfg.refinement_delta[band] as isize;
            if tentative < (3 * bins) << 10 {
                let multiplier = if tentative < (2 * bins) << 10 { 2 } else { 1 };
                tentative +=
                    uhd_tables::REFINEMENT_BOOST[band] as isize * multiplier * multiplier;
            }
            let mut refinement = (((tentative + (bins << 9)) << 10) / (bins << 10)) >> 10;
            refinement = refinement.max(0);
            if refinement * self.channels as isize > band_allocation {
                refinement = band_allocation / self.channels as isize;
            }
            let refinement_u = (refinement as usize).min(8);
            self.first_refinement[band] = refinement_u;
            self.alloc[band] =
                (self.alloc[band] - (refinement_u * self.neff) as isize).max(0);
            if remainder > 0 {
                let increase = (8 - refinement_u).min((remainder as usize) / self.channels);
                self.first_refinement[band] += increase;
                remainder -= (increase * self.channels) as isize;
            }
            carry = remainder;
        }
        for band in self.coded_bands..self.eff_bands {
            self.first_refinement[band] = (self.alloc[band].max(0) as usize) / self.neff;
            self.alloc[band] = 0;
        }
    }

    fn read_all_bands(&mut self, r: &mut AceBits<'_>) {
        let mut running = self.unallocated;
        let mut saved_total = 0isize;
        for band in 0..self.eff_bands {
            let before = r.used();
            let remaining = (self.total_bits - before as isize - saved_total).max(0);
            let mut allocated = 0isize;
            if band < self.coded_bands {
                let current = Self::distribute(running, (self.coded_bands - band) as isize);
                allocated = (self.alloc[band] + current).clamp(0, remaining);
            }
            let ty = if self.stereo {
                self.stereo_flag[band]
            } else {
                0
            };
            match ty {
                Self::STEREO_LEFT_RIGHT => {
                    let mut left = allocated;
                    let mut right = 0isize;
                    if self.coding_mode == Self::K_CODING_RIGHT {
                        left = 0;
                        right = allocated;
                    } else if self.coding_mode == Self::K_CODING_FULL {
                        let mode = self.lr_mode[Self::region(band)];
                        let params =
                            [(1isize, 2isize, 1isize), (6, 10, 5), (6, 10, 5), (3, 4, 2), (3, 4, 2)]
                                [mode];
                        let larger_left = if mode == 0 {
                            self.lognorm[0][band] >= self.lognorm[1][band]
                        } else {
                            mode == 1 || mode == 3
                        };
                        let larger = (params.0 * allocated + params.2) / params.1;
                        left = if larger_left {
                            larger
                        } else {
                            allocated - larger
                        };
                        right = allocated - left;
                    }
                    let spent = self.read_band_mono(r, band, left, remaining, 0);
                    let _ = self.read_band_mono(r, band, right, (remaining - spent).max(0), 1024);
                }
                Self::STEREO_MID_SIDE | Self::STEREO_MID_SIDE_MONO => {
                    self.read_band_mid_side(r, band, allocated, remaining);
                }
                _ => {
                    let _ = self.read_band_mono(r, band, allocated, remaining, 0);
                }
            }
            let used = (r.used() - before) as isize;
            running += self.alloc[band] - used;
            let unused = allocated - used;
            let saved = usize::from(self.highres && unused > 0 && running >= self.neff as isize);
            self.saved_late[band] = saved;
            running -= (saved * self.neff) as isize;
            saved_total += (saved * self.neff) as isize;
        }
    }

    #[inline]
    fn distribute(balance: isize, distance: isize) -> isize {
        if distance > 4 {
            let magnitude = (balance.abs() * 7) >> 5;
            if balance < 0 {
                -magnitude
            } else {
                magnitude
            }
        } else {
            balance / distance
        }
    }

    fn read_band_mono(
        &mut self,
        r: &mut AceBits<'_>,
        band: usize,
        allocated: isize,
        remaining: isize,
        spec_offset: usize,
    ) -> isize {
        let start = self.cfg.boundaries[band];
        let size = self.cfg.sizes[band];
        let log_n = self.cfg.log_sizes[band] as isize;
        let blocks = self.band_blocks[band];
        let spent = self.read_split_vector(
            r,
            allocated,
            remaining,
            size,
            blocks,
            0,
            1.0,
            spec_offset + start,
            log_n,
        );
        self.reshape_band(
            start,
            start + size,
            blocks,
            if self.is_short { 8 } else { 1 },
            spec_offset + start,
        );
        spent
    }

    fn read_band_mid_side(
        &mut self,
        r: &mut AceBits<'_>,
        band: usize,
        allocated_in: isize,
        remaining: isize,
    ) {
        let start = self.cfg.boundaries[band];
        let size = self.cfg.sizes[band];
        let allocated = allocated_in.min(remaining);
        let split =
            Self::split_parameters(r, allocated, 2 * size, self.cfg.log_sizes[band] as isize + 16);
        let mut bits_m = split.bits1;
        let mut bits_s = split.bits2;
        let mut left = remaining - split.spent;
        if bits_m >= bits_s {
            let spent = self.read_band_mono(r, band, bits_m, left, 0);
            left -= spent;
            if bits_m - spent > 3 && !split.is_final {
                bits_s += bits_m - spent - 3;
            }
            let _ = self.read_band_mono(r, band, bits_s, left.max(0), 1024);
        } else {
            let spent = self.read_band_mono(r, band, bits_s, left, 1024);
            left -= spent;
            if bits_s - spent > 3 && !split.is_final {
                bits_m += bits_s - spent - 3;
            }
            let _ = self.read_band_mono(r, band, bits_m, left.max(0), 0);
        }
        for n in 0..size {
            let m = split.norm1 * self.spectrum[start + n];
            let d = split.norm2 * self.spectrum[1024 + start + n];
            self.spectrum[start + n] = m + d;
            self.spectrum[1024 + start + n] = m - d;
        }
        Self::normalize(&mut self.spectrum[start..start + size], 1.0);
        Self::normalize(&mut self.spectrum[1024 + start..1024 + start + size], 1.0);
    }

    #[allow(clippy::too_many_arguments)]
    fn read_split_vector(
        &mut self,
        r: &mut AceBits<'_>,
        allocated_in: isize,
        remaining_in: isize,
        n: usize,
        blocks: usize,
        depth: usize,
        gain: f32,
        v_offset: usize,
        log_n: isize,
    ) -> isize {
        let allocated = allocated_in.min(remaining_in).max(0);
        let max_depth = 3 + usize::from(self.highres);
        let split =
            depth < max_depth && n >= 4 && allocated > uhd_tables::MAX_BITS_FOR_N[n - 2] as isize;
        if !split {
            return self.read_nonsplit_vector(r, allocated, remaining_in, n, blocks, gain, v_offset);
        }
        let n1 = (n + 1) >> 1;
        let n2 = n - n1;
        let child_blocks = (blocks + 1) >> 1;
        let p = Self::split_parameters(r, allocated, n, log_n);
        let mut remaining = remaining_in - p.spent;
        let mut bits1 = p.bits1;
        let mut bits2 = p.bits2;
        let mut spent;
        if bits1 >= bits2 {
            spent = self.read_split_vector(
                r,
                bits1,
                remaining,
                n1,
                child_blocks,
                depth + 1,
                gain * p.norm1,
                v_offset,
                log_n - 16,
            );
            remaining -= spent;
            if bits1 - spent > 3 && !p.is_final {
                bits2 += bits1 - spent - 3;
            }
            spent += self.read_split_vector(
                r,
                bits2,
                remaining,
                n2,
                child_blocks,
                depth + 1,
                gain * p.norm2,
                v_offset + n1,
                log_n - 16,
            );
        } else {
            spent = self.read_split_vector(
                r,
                bits2,
                remaining,
                n2,
                child_blocks,
                depth + 1,
                gain * p.norm2,
                v_offset + n1,
                log_n - 16,
            );
            remaining -= spent;
            if bits2 - spent > 3 && !p.is_final {
                bits1 += bits2 - spent - 3;
            }
            spent += self.read_split_vector(
                r,
                bits1,
                remaining,
                n1,
                child_blocks,
                depth + 1,
                gain * p.norm1,
                v_offset,
                log_n - 16,
            );
        }
        spent + p.spent
    }

    fn split_parameters(
        r: &mut AceBits<'_>,
        allocated: isize,
        n: usize,
        log_n: isize,
    ) -> SplitParams {
        let q = Self::quantization_level(allocated, n, log_n);
        let start = r.used();
        let index = r.uniform(q + 1);
        let spent = (r.used() - start) as isize;
        let bits = (allocated - spent).max(0);
        if index == 0 {
            return SplitParams {
                spent,
                bits1: 0,
                bits2: bits,
                norm1: 0.0,
                norm2: 1.0,
                is_final: true,
            };
        }
        if index >= q {
            return SplitParams {
                spent,
                bits1: bits,
                bits2: 0,
                norm1: 1.0,
                norm2: 0.0,
                is_final: true,
            };
        }
        let half = q / 2;
        let int_beta = if index <= half {
            Self::beta(q, index)
        } else {
            -Self::beta(q, q - index)
        };
        let delta = (-(n as isize - 1) * int_beta + 1023) >> 11;
        let term = 2.0f32.powf(2.0 * int_beta as f32 / 2048.0);
        let norm1 = (term / (1.0 + term)).sqrt();
        let norm2 = (1.0 / (1.0 + term)).sqrt();
        let bits1 = ((bits - delta + 1) / 2).clamp(0, bits);
        SplitParams {
            spent,
            bits1,
            bits2: bits - bits1,
            norm1,
            norm2,
            is_final: false,
        }
    }

    fn beta(q: usize, index: usize) -> isize {
        static BETA_OFFSETS: OnceLock<[usize; 128]> = OnceLock::new();
        let offsets = BETA_OFFSETS.get_or_init(|| {
            let mut arr = [0usize; 128];
            let mut o = 0usize;
            for (row, slot) in arr.iter_mut().enumerate() {
                *slot = o;
                o += row + 2;
            }
            arr
        });
        let row = (q / 2).saturating_sub(1).min(127);
        let i = index.min(row + 1);
        uhd_tables::BETA_DEQUANT[offsets[row] + i] as isize
    }

    fn quantization_level(bits: isize, n: usize, log_n: isize) -> usize {
        if n <= 1 {
            return 1;
        }
        let n1 = n as isize - 1;
        let e0 = ((bits << 4) + ((log_n / 2) - 16) * n1) / n1;
        let e1 = (bits - 2) << 4;
        let e = e0.min(e1);
        if e < 8 {
            return 1;
        }
        if e > 128 {
            return 256;
        }
        let level = (AceMath::exp2(e, 4) >> 4) as usize;
        (level + 1) & !1
    }

    #[allow(clippy::too_many_arguments)]
    fn read_nonsplit_vector(
        &mut self,
        r: &mut AceBits<'_>,
        allocated: isize,
        remaining: isize,
        n: usize,
        blocks: usize,
        gain: f32,
        v_offset: usize,
    ) -> isize {
        let start = r.used();
        let k = self.best_k(allocated, remaining.max(0), n);
        let alpha = AceMath::pyramid(n, k);
        let index = if alpha > isize::MAX as u64 {
            0
        } else {
            r.uniform(alpha as usize)
        };
        let recond = self.reconditioning;
        let v = &mut self.spectrum[v_offset..v_offset + n];
        Self::unsigned_pyramid(index, n, k, v);
        for item in v.iter_mut() {
            if *item != 0.0 && r.bool() {
                *item = -*item;
            }
        }
        Self::recondition(recond, n, k, blocks, v);
        if k == 0 {
            if self.shf {
                for item in v.iter_mut() {
                    *item = self.noise.sign();
                }
            } else {
                v.fill(0.0);
            }
        }
        Self::normalize(v, gain);
        (r.used() - start) as isize
    }

    fn unsigned_pyramid(index_in: usize, count: usize, k_in: usize, v: &mut [f32]) {
        let mut index = index_in as u64;
        let mut n = count;
        let mut k = k_in;
        let mut pos = 0usize;
        while n > 1 && k > 0 {
            let mut j = k as isize - 1;
            while j >= 0 && index < AceMath::pyramid(n, j as usize) {
                j -= 1;
            }
            v[pos] = (k as isize - j - 1) as f32;
            if j >= 0 {
                index -= AceMath::pyramid(n, j as usize);
            }
            k = (j + 1) as usize;
            n -= 1;
            pos += 1;
        }
        if n == 1 {
            v[pos] = k as f32;
        } else {
            v[pos..count].fill(0.0);
        }
    }

    fn best_k(&self, allocated_in: isize, remaining: isize, n: usize) -> usize {
        let mut allocated = allocated_in.min(remaining);
        if allocated < 2 || !(2..=208).contains(&n) {
            return 0;
        }
        let mut max_k = uhd_tables::MAX_K_FOR_N[n - 1] as isize;
        if !self.highres && max_k > 128 {
            max_k = 128;
        }
        let max_bits = if !self.highres && n < 7 {
            [10isize, 17, 23, 29, 35][n - 2]
        } else if n < 6 {
            uhd_tables::MAX_BITS_FOR_N[n - 2] as isize
        } else {
            32 + n.min(max_k as usize) as isize
        };
        allocated = allocated.min(max_bits);
        let c0 = uhd_tables::K_ESTIMATION[(n - 2) * 2] as i64;
        let c1 = uhd_tables::K_ESTIMATION[(n - 2) * 2 + 1] as i64;
        let exponent = (allocated << 9) / (n as isize - 1);
        let mut term = AceMath::exp2(exponent & 511, 9) * c1;
        let shift = (exponent >> 9) - 9;
        term = if shift >= 0 {
            term << shift.min(40) as u32
        } else {
            term >> (-shift).min(62) as u32
        };
        let mut k = ((term - c0 + 255) >> 9) as isize;
        k = k.clamp(1, max_k);
        let gap = remaining - allocated;
        if gap < 8 {
            let mut may_exceed = true;
            if allocated >= 6 {
                if gap > (78 * allocated + 993 + 256) >> 9 {
                    may_exceed = false;
                }
            } else if n <= 7 && gap > (n as isize - 1) / 2 {
                may_exceed = false;
            }
            if may_exceed {
                let mut signs = (n as isize).min(k);
                if signs >= remaining {
                    k = remaining - 1;
                    signs = k;
                }
                let index_bits = remaining - signs;
                if index_bits < 32 {
                    let mut complement: u64 = if index_bits <= 0 {
                        0xFFFF_FFFF
                    } else {
                        !(0xFFFF_FFFFu64 >> (32 - index_bits as u32)) & 0xFFFF_FFFF
                    };
                    while k > n as isize
                        && (AceMath::pyramid(n, k as usize).wrapping_sub(1) & complement) != 0
                    {
                        k -= 1;
                    }
                    while k > 0
                        && (AceMath::pyramid(n, k as usize).wrapping_sub(1) & complement) != 0
                    {
                        k -= 1;
                        complement = (complement << 1) & 0xFFFF_FFFF;
                    }
                }
            }
        }
        k.max(0) as usize
    }

    fn recondition(reconditioning: usize, n: usize, k: usize, blocks: usize, v: &mut [f32]) {
        if 2 * k >= blocks || reconditioning == 0 || k == 0 || blocks == 0 {
            return;
        }
        const TABLE: [f32; 4] = [0.0, 0.36, 0.47, 0.75];
        let sigma = TABLE[reconditioning] * (-3.0 * (k as f32 / n as f32).powf(0.73)).exp();
        let per_block = n / blocks;
        let segments = per_block / 4;
        if segments == 0 {
            return;
        }
        let a = (sigma * PI32 / 4.0).cos();
        let b = (sigma * PI32 / 4.0).sin();
        let d = (sigma * PI32 / 2.0).sin();
        let div = (a * a + 2.0 * b * b + d * d).sqrt();
        let m: [f32; 16] = [
            a, -b, b, -d, b, a, d, b, -b, -d, a, b, d, -b, -b, a,
        ]
        .map(|x| x / div);
        let apply = |p: &mut [f32]| {
            let (x0, x1, x2, x3) = (p[0], p[1], p[2], p[3]);
            for row in 0..4 {
                p[row] =
                    m[row * 4] * x0 + m[row * 4 + 1] * x1 + m[row * 4 + 2] * x2 + m[row * 4 + 3] * x3;
            }
        };
        let mut tmp = vec![0.0f32; per_block];
        for blk in 0..blocks {
            let base = &mut v[blk * per_block..(blk + 1) * per_block];
            if !per_block.is_multiple_of(4) {
                for seg in 0..segments {
                    apply(&mut base[seg * 4..seg * 4 + 4]);
                }
                base.reverse();
            }
            for seg in 0..segments {
                apply(&mut base[seg * 4..seg * 4 + 4]);
            }
            for row in 0..4 {
                for col in 0..segments {
                    tmp[row * segments + col] = base[col * 4 + row];
                }
            }
            base[..4 * segments].copy_from_slice(&tmp[..4 * segments]);
        }
    }

    fn normalize(v: &mut [f32], gain: f32) {
        let energy: f32 = v.iter().map(|&x| x * x).sum();
        if energy <= 0.0 {
            return;
        }
        let factor = gain / energy.sqrt();
        for x in v.iter_mut() {
            *x *= factor;
        }
    }

    fn reshape_band(
        &mut self,
        start: usize,
        end: usize,
        old: usize,
        new: usize,
        v_offset: usize,
    ) {
        if old == new || old == 0 || new == 0 {
            return;
        }
        let tables = AceWindowTables::get();
        let frame = &mut self.frame_buffer;
        frame.fill(0.0);
        let layout = |blocks: usize| -> (usize, usize, usize) {
            let s = start / blocks;
            (s, end / blocks - s, 1024 / blocks)
        };
        let (a_start, a_count, a_block) = layout(old);
        for blk in 0..old {
            for i in 0..a_count {
                frame[blk * a_block + a_start + i] = self.spectrum[v_offset + blk * a_count + i];
            }
        }
        for blk in 0..old {
            tables.walsh(
                &mut frame[blk * a_block..(blk + 1) * a_block],
                a_block,
                &mut self.scratch,
            );
        }
        let (b_start, b_count, b_block) = layout(new);
        for blk in 0..new {
            tables.walsh(
                &mut frame[blk * b_block..(blk + 1) * b_block],
                b_block,
                &mut self.scratch,
            );
        }
        for blk in 0..new {
            for i in 0..b_count {
                self.spectrum[v_offset + blk * b_count + i] = frame[blk * b_block + b_start + i];
            }
        }
    }

    fn temporal_hole_fill(&mut self) {
        if !self.is_short || !self.thf {
            return;
        }
        for ch in self.first_ch..=self.last_ch {
            for band in 0..self.eff_bands {
                let ln = self.lognorm[ch][band];
                if ln <= Self::MINUS_INFINITY {
                    continue;
                }
                let norm = (ln as f32 / 1024.0).exp2();
                let size = self.cfg.sizes[band];
                let per_block = size / 8;
                if per_block == 0 {
                    continue;
                }
                let bits_per_bin = self.alloc[band] as f32 / (size * self.neff) as f32;
                let level = norm * 2.0f32.powf(-2.0 * bits_per_bin) / (size as f32).sqrt();
                let base = ch * 1024 + self.cfg.boundaries[band];
                let mut filled = false;
                for blk in 0..8 {
                    let o = base + blk * per_block;
                    if self.spectrum[o..o + per_block].iter().all(|&x| x == 0.0) {
                        for i in 0..per_block {
                            self.spectrum[o + i] = self.noise.sign() * level;
                        }
                        filled = true;
                    }
                }
                if filled {
                    Self::normalize(&mut self.spectrum[base..base + size], norm);
                }
            }
        }
    }

    fn synthesize(&mut self, _frame_duration: usize, deemphasis: bool) {
        let length = 1024usize;
        let n_curr = if self.is_short { 128 } else { 1024 };
        let n_prev = if self.pending_short { 128 } else { 1024 };
        let k = n_prev.min(n_curr);
        let tables = AceWindowTables::get();
        let boundary = tables.window(n_curr, k);
        let inner = tables.window(n_curr, n_curr);
        let scale = -(2.0f32 / n_curr as f32).sqrt();

        for ch in 0..self.channels {
            let mdct = if n_curr == 128 {
                &mut self.mdct_short
            } else {
                &mut self.mdct_long
            };
            let curr = &mut self.spectrum[ch * 1024..(ch + 1) * 1024];
            for blk in 0..(length / n_curr) {
                let slice = &mut curr[blk * n_curr..(blk + 1) * n_curr];
                for i in 0..n_curr {
                    self.scratch[i] = slice[n_curr - 1 - i];
                }
                let out = mdct.dct4_slice(&self.scratch[..n_curr]);
                for i in 0..n_curr {
                    slice[i] = out[i] * scale;
                }
            }
            let half = n_curr / 2;
            self.scratch[..half].copy_from_slice(&self.pending[ch][length - half..length]);
            self.scratch[half..n_curr].copy_from_slice(&curr[..half]);
            Self::butterfly(&mut self.scratch[..n_curr], n_curr, boundary);
            self.pending[ch][length - half..length].copy_from_slice(&self.scratch[..half]);
            curr[..half].copy_from_slice(&self.scratch[half..n_curr]);
            if n_curr < length {
                for blk in 1..(length / n_curr) {
                    let start = blk * n_curr - half;
                    Self::butterfly(&mut curr[start..start + n_curr], n_curr, inner);
                }
            }
        }

        for ch in 0..self.channels {
            self.long_term_synthesis(ch);
            self.output[ch].copy_from_slice(&self.pending[ch]);
            self.history[ch].copy_from_slice(&self.pending[ch]);
            if self.pending_deemphasis {
                let mut state = self.deemphasis_state[ch];
                for sample in &mut self.output[ch] {
                    *sample += state;
                    state = 0.85 * *sample;
                }
                self.deemphasis_state[ch] = state;
            } else {
                self.deemphasis_state[ch] = 0.0;
            }
            self.pending[ch].copy_from_slice(&self.spectrum[ch * 1024..(ch + 1) * 1024]);
        }
        self.older_lag = self.pending_lag;
        self.older_gains = self.pending_gains;
        self.pending_lag = self.lag;
        self.pending_gains = self.gains;
        self.pending_short = self.is_short;
        self.pending_deemphasis = deemphasis;
    }

    fn butterfly(v: &mut [f32], n: usize, w: &[f32]) {
        for i in 0..(n / 2) {
            let a = v[i];
            let b = v[n - 1 - i];
            v[i] = w[n - 1 - i] * a - w[i] * b;
            v[n - 1 - i] = w[i] * a + w[n - 1 - i] * b;
        }
    }

    fn long_term_synthesis(&mut self, ch: usize) {
        let curr_lag = self.pending_lag;
        let prev_lag = self.older_lag;
        let curr = self.pending_gains;
        let prev = self.older_gains;
        if !((curr_lag > 0 && curr != [0.0, 0.0, 0.0]) || (prev_lag > 0 && prev != [0.0, 0.0, 0.0]))
        {
            return;
        }
        let range = 1024usize;
        let mut buffer = vec![0.0f32; 2 * range + 4];
        buffer[..range].copy_from_slice(&self.history[ch]);
        buffer[range..2 * range].copy_from_slice(&self.pending[ch]);
        let mut alpha = 2.0f32;
        if prev_lag == curr_lag {
            let diff = (curr[0] - prev[0]).abs();
            alpha = if diff < 0.25 {
                1.75
            } else if diff < 0.5 {
                2.0
            } else {
                2.5
            };
        }
        for i in 0..range {
            let mut w_curr = 1.0f32;
            let mut w_prev = 0.0f32;
            if i < 102 {
                w_curr = (PI32 / 2.0 * (i as f32 + 0.5) / 102.0).sin().powf(alpha);
                w_prev = 1.0 - w_curr;
            }
            let n = range + i;
            let mut add = 0.0f32;
            if prev_lag >= 3 && w_prev > 0.0 {
                let c = (n as isize - prev_lag) as usize;
                add += w_prev
                    * ((buffer[c - 2] + buffer[c + 2]) * prev[2]
                        + (buffer[c - 1] + buffer[c + 1]) * prev[1]
                        + buffer[c] * prev[0]);
            }
            if curr_lag >= 3 {
                let c = (n as isize - curr_lag) as usize;
                add += w_curr
                    * ((buffer[c - 2] + buffer[c + 2]) * curr[2]
                        + (buffer[c - 1] + buffer[c + 1]) * curr[1]
                        + buffer[c] * curr[0]);
            }
            buffer[n] += add;
        }
        self.pending[ch].copy_from_slice(&buffer[range..2 * range]);
    }
}

struct SplitParams {
    spent: isize,
    bits1: isize,
    bits2: isize,
    norm1: f32,
    norm2: f32,
    is_final: bool,
}
