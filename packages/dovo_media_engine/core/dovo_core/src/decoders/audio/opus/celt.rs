//! Opus CELT layer decoder (RFC 6716 section 4.3).

use super::celt_bands::{
    apply_anti_collapse, celt_exp2, celt_random, coarse_energy, finalise_energy, fine_energy,
    renormalise, CeltAllocation, CeltBandDecoder, BANDS,
};
use super::celt_transform::{comb_filter_copy, comb_filter_in_place, inverse_mdct};
use super::range::OpusRangeDecoder;
use super::tables;

const BUFFER_SIZE: usize = 2048;
const OVERLAP: usize = 120;
const LPC_ORDER: usize = 24;
const PREEMPHASIS: f32 = 0.850_006_1;
const MAX_PERIOD: usize = 1024;
const PITCH_LAG_MAX: usize = 720;
const PITCH_LAG_MIN: usize = 100;

const TAPSET_ICDF: [u8; 3] = [2, 1, 0];
const SPREAD_ICDF: [u8; 4] = [25, 23, 2, 0];
const TRIM_ICDF: [u8; 11] = [126, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0];

pub struct OpusCeltDecoder {
    pub channels: usize,
    pub stream_channels: usize,
    pub start_band: usize,
    pub end_band: usize,
    disable_inversion: bool,

    pub rng: u32,
    last_pitch: usize,
    loss_duration: usize,
    skip_plc: bool,
    post_period: usize,
    post_period_old: usize,
    post_gain: f32,
    post_gain_old: f32,
    post_tapset: usize,
    post_tapset_old: usize,
    prefilter_and_fold: bool,
    deemphasis_memory: [f32; 2],

    memory: Vec<Vec<f32>>,
    lpc: Vec<[f32; LPC_ORDER]>,
    old_band_e: [f32; 42],
    old_log_e: [f32; 42],
    old_log_e2: [f32; 42],
    background_log_e: [f32; 42],

    x: [f32; 2 * 960],
    freq: [f32; 960],
}

impl OpusCeltDecoder {
    pub fn new(channels: usize) -> Self {
        let mut d = Self {
            channels,
            stream_channels: channels,
            start_band: 0,
            end_band: 21,
            disable_inversion: channels == 1,
            rng: 0,
            last_pitch: 0,
            loss_duration: 0,
            skip_plc: true,
            post_period: 0,
            post_period_old: 0,
            post_gain: 0.0,
            post_gain_old: 0.0,
            post_tapset: 0,
            post_tapset_old: 0,
            prefilter_and_fold: false,
            deemphasis_memory: [0.0; 2],
            memory: vec![vec![0.0; BUFFER_SIZE + OVERLAP]; channels],
            lpc: vec![[0.0; LPC_ORDER]; channels],
            old_band_e: [0.0; 42],
            old_log_e: [-28.0; 42],
            old_log_e2: [-28.0; 42],
            background_log_e: [0.0; 42],
            x: [0.0; 2 * 960],
            freq: [0.0; 960],
        };
        d.reset();
        d
    }

    pub fn reset(&mut self) {
        self.rng = 0;
        self.last_pitch = 0;
        self.loss_duration = 0;
        self.post_period = 0;
        self.post_period_old = 0;
        self.post_gain = 0.0;
        self.post_gain_old = 0.0;
        self.post_tapset = 0;
        self.post_tapset_old = 0;
        self.prefilter_and_fold = false;
        self.deemphasis_memory = [0.0; 2];
        for mem in &mut self.memory {
            mem.fill(0.0);
        }
        for l in &mut self.lpc {
            l.fill(0.0);
        }
        self.old_band_e.fill(0.0);
        self.old_log_e.fill(-28.0);
        self.old_log_e2.fill(-28.0);
        self.background_log_e.fill(0.0);
        self.skip_plc = true;
    }

    fn deemphasis(&mut self, n: usize, pcm: &mut [f32]) {
        for c in 0..self.channels {
            let start = BUFFER_SIZE - n;
            let mut m = self.deemphasis_memory[c];
            for j in 0..n {
                let tmp = self.memory[c][start + j] + 1e-30 + m;
                m = PREEMPHASIS * tmp;
                pcm[j * self.channels + c] = tmp * (1.0 / 32768.0);
            }
            self.deemphasis_memory[c] = m;
        }
    }

    fn denormalise(
        x: &[f32],
        freq: &mut [f32],
        log_e: &[f32],
        start_in: usize,
        end_in: usize,
        m: usize,
        silence: bool,
    ) {
        let e = tables::CELT_BANDS;
        let n = m * 120;
        let (mut start, mut end) = (start_in, end_in);
        let mut bound = m * e[end] as usize;
        if silence {
            bound = 0;
            start = 0;
            end = 0;
        }
        freq[..m * e[start] as usize].fill(0.0);
        for i in start..end {
            let lg = log_e[i] + tables::CELT_MEANS[i];
            let g = celt_exp2(lg.min(32.0));
            for j in (m * e[i] as usize)..(m * e[i + 1] as usize) {
                freq[j] = x[j] * g;
            }
        }
        freq[bound..n].fill(0.0);
    }

    fn synthesis(
        &mut self,
        start: usize,
        eff_end: usize,
        c: usize,
        transient: bool,
        lm: usize,
        silence: bool,
    ) {
        let n = 120usize << lm;
        let m = 1usize << lm;
        let blocks = if transient { m } else { 1 };
        let nb = if transient { 120 } else { n };
        let shift = if transient { 3 } else { 3 - lm };
        let out_at = BUFFER_SIZE - n;

        if self.channels == 2 && c == 1 {
            Self::denormalise(&self.x, &mut self.freq, &self.old_band_e, start, eff_end, m, silence);
            for ch in 0..2 {
                for b in 0..blocks {
                    inverse_mdct(
                        &self.freq[b..],
                        &mut self.memory[ch][out_at + nb * b..],
                        shift,
                        blocks,
                    );
                }
            }
        } else if self.channels == 1 && c == 2 {
            let mut second = vec![0.0f32; n];
            Self::denormalise(&self.x, &mut self.freq, &self.old_band_e, start, eff_end, m, silence);
            Self::denormalise(
                &self.x[n..],
                &mut second,
                &self.old_band_e[BANDS..],
                start,
                eff_end,
                m,
                silence,
            );
            for (f, &s) in self.freq[..n].iter_mut().zip(&second[..n]) {
                *f = 0.5 * *f + 0.5 * s;
            }
            for b in 0..blocks {
                inverse_mdct(
                    &self.freq[b..],
                    &mut self.memory[0][out_at + nb * b..],
                    shift,
                    blocks,
                );
            }
        } else {
            for ch in 0..self.channels {
                Self::denormalise(
                    &self.x[ch * n..],
                    &mut self.freq,
                    &self.old_band_e[ch * BANDS..],
                    start,
                    eff_end,
                    m,
                    silence,
                );
                for b in 0..blocks {
                    inverse_mdct(
                        &self.freq[b..],
                        &mut self.memory[ch][out_at + nb * b..],
                        shift,
                        blocks,
                    );
                }
            }
        }
    }

    fn prefilter_fold(&mut self, n: usize) {
        let mut etmp = [0.0f32; OVERLAP];
        let window = tables::CELT_WINDOW;
        let at = BUFFER_SIZE - n;
        for c in 0..self.channels {
            comb_filter_copy(
                &mut etmp,
                &self.memory[c],
                at,
                self.post_period_old,
                self.post_period,
                OVERLAP,
                -self.post_gain_old,
                -self.post_gain,
                self.post_tapset_old,
                self.post_tapset,
            );
            for i in 0..(OVERLAP / 2) {
                self.memory[c][at + i] =
                    window[i] * etmp[OVERLAP - 1 - i] + window[OVERLAP - i - 1] * etmp[i];
            }
        }
    }

    fn autocorrelation(x: &[f32], lag: usize, n: usize, window: Option<&[f32]>, overlap: usize) -> Vec<f32> {
        let mut xx = x[..n].to_vec();
        if let Some(w) = window {
            for i in 0..overlap {
                xx[i] = x[i] * w[i];
                xx[n - i - 1] = x[n - i - 1] * w[i];
            }
        }
        let mut ac = vec![0.0f32; lag + 1];
        let fast = n - lag;
        for k in 0..=lag {
            let mut sum = 0.0f32;
            for i in 0..fast {
                sum += xx[i] * xx[i + k];
            }
            let mut d = 0.0f32;
            for i in (k + fast)..n {
                d += xx[i] * xx[i - k];
            }
            ac[k] = sum + d;
        }
        ac
    }

    fn levinson(ac: &[f32], p: usize) -> Vec<f32> {
        let mut lpc = vec![0.0f32; p];
        let mut error = ac[0];
        if ac[0] <= 1e-10 {
            return lpc;
        }
        for i in 0..p {
            let mut rr = 0.0f32;
            for j in 0..i {
                rr += lpc[j] * ac[i - j];
            }
            rr += ac[i + 1];
            let r = -(rr / error);
            lpc[i] = r;
            for j in 0..((i + 1) >> 1) {
                let t1 = lpc[j];
                let t2 = lpc[i - 1 - j];
                lpc[j] = t1 + r * t2;
                lpc[i - 1 - j] = t2 + r * t1;
            }
            error -= r * r * error;
            if error <= 0.001 * ac[0] {
                break;
            }
        }
        lpc
    }

    fn find_best_pitch(xcorr: &[f32], y: &[f32], len: usize, max_pitch: usize) -> (usize, usize) {
        let mut syy = 1.0f32;
        let mut best_num = [-1.0f32, -1.0f32];
        let mut best_den = [0.0f32, 0.0f32];
        let mut best = (0usize, 1usize);
        for &yv in &y[..len] {
            syy += yv * yv;
        }
        for (i, &xc) in xcorr.iter().enumerate().take(max_pitch) {
            if xc > 0.0 {
                let x16 = xc * 1e-12;
                let num = x16 * x16;
                if num * best_den[1] > best_num[1] * syy {
                    if num * best_den[0] > best_num[0] * syy {
                        best_num[1] = best_num[0];
                        best_den[1] = best_den[0];
                        best.1 = best.0;
                        best_num[0] = num;
                        best_den[0] = syy;
                        best.0 = i;
                    } else {
                        best_num[1] = num;
                        best_den[1] = syy;
                        best.1 = i;
                    }
                }
            }
            syy += y[i + len] * y[i + len] - y[i] * y[i];
            syy = syy.max(1.0);
        }
        best
    }

    fn plc_pitch(&self) -> usize {
        let len = BUFFER_SIZE;
        let mut lp = vec![0.0f32; len >> 1];
        let x0 = &self.memory[0];
        for i in 1..(len >> 1) {
            lp[i] = 0.25 * x0[2 * i - 1] + 0.25 * x0[2 * i + 1] + 0.5 * x0[2 * i];
        }
        lp[0] = 0.25 * x0[1] + 0.5 * x0[0];
        if self.channels == 2 {
            let x1 = &self.memory[1];
            for i in 1..(len >> 1) {
                lp[i] += 0.25 * x1[2 * i - 1] + 0.25 * x1[2 * i + 1] + 0.5 * x1[2 * i];
            }
            lp[0] += 0.25 * x1[1] + 0.5 * x1[0];
        }
        let mut ac = Self::autocorrelation(&lp, 4, len >> 1, None, 0);
        ac[0] *= 1.0001;
        for (i, slot) in ac.iter_mut().enumerate().take(5).skip(1) {
            let f = 0.008 * i as f32;
            *slot -= *slot * f * f;
        }
        let mut a = Self::levinson(&ac, 4);
        let mut tmp = 1.0f32;
        for slot in &mut a {
            tmp *= 0.9;
            *slot *= tmp;
        }
        let c1 = 0.8f32;
        let lpc2 = [a[0] + 0.8, a[1] + c1 * a[0], a[2] + c1 * a[1], a[3] + c1 * a[2], c1 * a[3]];
        let mut mem = [0.0f32; 5];
        for slot in &mut lp {
            let cur = *slot;
            let mut sum = cur;
            for k in 0..5 {
                sum += lpc2[k] * mem[k];
            }
            mem[4] = mem[3];
            mem[3] = mem[2];
            mem[2] = mem[1];
            mem[1] = mem[0];
            mem[0] = cur;
            *slot = sum;
        }

        let x_offset = PITCH_LAG_MAX >> 1;
        let search_len = BUFFER_SIZE - PITCH_LAG_MAX;
        let max_pitch = PITCH_LAG_MAX - PITCH_LAG_MIN;
        let lag = search_len + max_pitch;
        let mut x4 = vec![0.0f32; search_len >> 2];
        let mut y4 = vec![0.0f32; lag >> 2];
        for j in 0..(search_len >> 2) {
            x4[j] = lp[x_offset + 2 * j];
        }
        for j in 0..(lag >> 2) {
            y4[j] = lp[2 * j];
        }
        let mut xcorr = vec![0.0f32; max_pitch >> 1];
        for i in 0..(max_pitch >> 2) {
            let mut sum = 0.0f32;
            for j in 0..(search_len >> 2) {
                sum += x4[j] * y4[i + j];
            }
            xcorr[i] = sum;
        }
        let mut best = Self::find_best_pitch(&xcorr, &y4, search_len >> 2, max_pitch >> 2);
        for (i, xc) in xcorr.iter_mut().enumerate().take(max_pitch >> 1) {
            *xc = 0.0;
            if (i as isize - 2 * best.0 as isize).abs() > 2
                && (i as isize - 2 * best.1 as isize).abs() > 2
            {
                continue;
            }
            let mut sum = 0.0f32;
            for j in 0..(search_len >> 1) {
                sum += lp[x_offset + j] * lp[i + j];
            }
            *xc = sum.max(-1.0);
        }
        best = Self::find_best_pitch(&xcorr, &lp, search_len >> 1, max_pitch >> 1);
        let mut offset = 0isize;
        if best.0 > 0 && best.0 < (max_pitch >> 1) - 1 {
            let a = xcorr[best.0 - 1];
            let b = xcorr[best.0];
            let c = xcorr[best.0 + 1];
            if c - a > 0.7 * (b - a) {
                offset = 1;
            } else if a - c > 0.7 * (b - c) {
                offset = -1;
            }
        }
        (PITCH_LAG_MAX as isize - (2 * best.0 as isize - offset)) as usize
    }

    fn decode_lost(&mut self, n: usize, lm: usize) {
        let c = self.channels;
        let e = tables::CELT_BANDS;
        let noise_based = self.loss_duration >= 40 || self.start_band != 0 || self.skip_plc;
        if noise_based {
            let end = self.end_band;
            let eff_end = end.min(21).max(self.start_band);
            for ch in 0..c {
                self.memory[ch].copy_within(n..BUFFER_SIZE + OVERLAP, 0);
            }
            if self.prefilter_and_fold {
                self.prefilter_fold(n);
            }
            let decay = if self.loss_duration == 0 { 1.5 } else { 0.5 };
            for ch in 0..c {
                for i in self.start_band..end {
                    self.old_band_e[ch * 21 + i] =
                        self.background_log_e[ch * 21 + i].max(self.old_band_e[ch * 21 + i] - decay);
                }
            }
            let mut seed = self.rng;
            for ch in 0..c {
                for i in self.start_band..eff_end {
                    let offset = n * ch + ((e[i] as usize) << lm);
                    let width = ((e[i + 1] - e[i]) as usize) << lm;
                    for j in 0..width {
                        seed = celt_random(seed);
                        self.x[offset + j] = ((seed as i32) >> 20) as f32;
                    }
                    renormalise(&mut self.x[offset..offset + width], 1.0);
                }
            }
            self.rng = seed;
            self.synthesis(self.start_band, eff_end, c, false, lm, false);
            self.prefilter_and_fold = false;
            self.skip_plc = true;
        } else {
            let (fade, pitch) = if self.loss_duration == 0 {
                let p = self.plc_pitch();
                self.last_pitch = p;
                (1.0f32, p)
            } else {
                (0.8f32, self.last_pitch)
            };
            let exc_length = (2 * pitch).min(MAX_PERIOD);
            let window = tables::CELT_WINDOW;
            for ch in 0..c {
                let mut exc = vec![0.0f32; MAX_PERIOD + LPC_ORDER];
                let mem_start = BUFFER_SIZE - MAX_PERIOD - LPC_ORDER;
                exc.copy_from_slice(&self.memory[ch][mem_start..mem_start + MAX_PERIOD + LPC_ORDER]);
                if self.loss_duration == 0 {
                    let mut ac = Self::autocorrelation(
                        &exc[LPC_ORDER..],
                        LPC_ORDER,
                        MAX_PERIOD,
                        Some(window),
                        OVERLAP,
                    );
                    ac[0] *= 1.0001;
                    for (i, slot) in ac.iter_mut().enumerate().take(LPC_ORDER + 1).skip(1) {
                        *slot -= *slot * (0.008 * 0.008) * (i as f32) * (i as f32);
                    }
                    let lv = Self::levinson(&ac, LPC_ORDER);
                    self.lpc[ch].copy_from_slice(&lv);
                }
                let a = self.lpc[ch];
                let mut fir_out = vec![0.0f32; exc_length];
                let base = LPC_ORDER + MAX_PERIOD - exc_length;
                for i in 0..exc_length {
                    let mut sum = exc[base + i];
                    for j in 0..LPC_ORDER {
                        sum += a[LPC_ORDER - 1 - j] * exc[base + i + j - LPC_ORDER];
                    }
                    fir_out[i] = sum;
                }
                exc[base..base + exc_length].copy_from_slice(&fir_out);
                let mut e1 = 1.0f32;
                let mut e2 = 1.0f32;
                let decay_length = exc_length >> 1;
                for i in 0..decay_length {
                    let v1 = exc[LPC_ORDER + MAX_PERIOD - decay_length + i];
                    e1 += v1 * v1;
                    let v2 = exc[LPC_ORDER + MAX_PERIOD - 2 * decay_length + i];
                    e2 += v2 * v2;
                }
                e1 = e1.min(e2);
                let decay = ((e1 / e2) as f64).sqrt() as f32;
                self.memory[ch].copy_within(n..BUFFER_SIZE, 0);
                let extrapolation_offset = MAX_PERIOD - pitch;
                let extrapolation_length = n + OVERLAP;
                let mut attenuation = fade * decay;
                let mut s1 = 0.0f32;
                let mut j = 0usize;
                for i in 0..extrapolation_length {
                    if j >= pitch {
                        j -= pitch;
                        attenuation *= decay;
                    }
                    self.memory[ch][BUFFER_SIZE - n + i] =
                        attenuation * exc[LPC_ORDER + extrapolation_offset + j];
                    let tmp = self.memory[ch][BUFFER_SIZE - MAX_PERIOD - n + extrapolation_offset + j];
                    s1 += tmp * tmp;
                    j += 1;
                }
                let mut lpc_memory = [0.0f32; LPC_ORDER];
                for (i, mem) in lpc_memory.iter_mut().enumerate() {
                    *mem = self.memory[ch][BUFFER_SIZE - n - 1 - i];
                }
                Self::iir(
                    &mut self.memory[ch][BUFFER_SIZE - n..],
                    &a,
                    extrapolation_length,
                    &mut lpc_memory,
                );
                let mut s2 = 0.0f32;
                for i in 0..extrapolation_length {
                    let tmp = self.memory[ch][BUFFER_SIZE - n + i];
                    s2 += tmp * tmp;
                }
                if s1.partial_cmp(&(0.2 * s2)) != Some(std::cmp::Ordering::Greater) {
                    self.memory[ch][BUFFER_SIZE - n..BUFFER_SIZE - n + extrapolation_length]
                        .fill(0.0);
                } else if s1 < s2 {
                    let ratio = (((s1 + 1.0) / (s2 + 1.0)) as f64).sqrt() as f32;
                    for (i, &wi) in window.iter().enumerate().take(OVERLAP) {
                        let g = 1.0 - wi * (1.0 - ratio);
                        self.memory[ch][BUFFER_SIZE - n + i] *= g;
                    }
                    for i in OVERLAP..extrapolation_length {
                        self.memory[ch][BUFFER_SIZE - n + i] *= ratio;
                    }
                }
            }
            self.prefilter_and_fold = true;
        }
        self.loss_duration = (self.loss_duration + (1usize << lm)).min(10000);
    }

    fn iir(x: &mut [f32], a: &[f32; LPC_ORDER], n: usize, mem: &mut [f32; LPC_ORDER]) {
        let mut y = vec![0.0f32; n + LPC_ORDER];
        for i in 0..LPC_ORDER {
            y[i] = -mem[LPC_ORDER - i - 1];
        }
        for i in 0..n {
            let mut sum = x[i];
            for j in 0..LPC_ORDER {
                sum += a[LPC_ORDER - 1 - j] * y[i + j];
            }
            y[i + LPC_ORDER] = -sum;
            x[i] = sum;
        }
        for i in 0..LPC_ORDER {
            mem[i] = x[n - i - 1];
        }
    }

    fn decode_tf(
        rd: &mut OpusRangeDecoder<'_>,
        start: usize,
        end: usize,
        transient: bool,
        lm: usize,
    ) -> [isize; 21] {
        let mut tf = [0isize; 21];
        let mut budget = (rd.storage * 8) as isize;
        let mut tell = rd.tell();
        let mut logp = if transient { 2 } else { 4 };
        let select_reserve = lm > 0 && tell + (logp as isize) < budget;
        if select_reserve {
            budget -= 1;
        }
        let mut changed = 0isize;
        let mut current = 0isize;
        for slot in &mut tf[start..end] {
            if tell + (logp as isize) <= budget {
                current ^= if rd.bit(logp) { 1 } else { 0 };
                tell = rd.tell();
                changed |= current;
            }
            *slot = current;
            logp = if transient { 4 } else { 5 };
        }
        let mut select = 0isize;
        let table = tables::CELT_TF_SELECT;
        let t = if transient { 4 } else { 0 };
        if select_reserve
            && table[lm * 8 + t + changed as usize] != table[lm * 8 + t + 2 + changed as usize]
        {
            select = if rd.bit(1) { 1 } else { 0 };
        }
        for slot in &mut tf[start..end] {
            *slot = table[lm * 8 + t + 2 * select as usize + *slot as usize] as isize;
        }
        tf
    }

    pub fn decode<'a>(
        &mut self,
        data: Option<&'a [u8]>,
        frame_size: usize,
        external: Option<&mut OpusRangeDecoder<'a>>,
        pcm: &mut [f32],
    ) -> bool {
        let mut lm = 0usize;
        while lm <= 3 && (120usize << lm) != frame_size {
            lm += 1;
        }
        if lm > 3 {
            return false;
        }
        let m = 1usize << lm;
        let n = m * 120;
        let e = tables::CELT_BANDS;
        let start = self.start_band;
        let end = self.end_band;
        let eff_end = end.min(21);

        let Some(pkt) = data.filter(|d| d.len() > 1) else {
            self.decode_lost(n, lm);
            self.deemphasis(n, pcm);
            return true;
        };
        let len = pkt.len();
        if len > 1275 {
            return false;
        }
        if self.loss_duration == 0 {
            self.skip_plc = false;
        }

        let mut own_rd;
        let rd = match external {
            Some(ext) => ext,
            None => {
                own_rd = OpusRangeDecoder::new(pkt);
                &mut own_rd
            }
        };

        let c = self.stream_channels;
        if c == 1 {
            for i in 0..21 {
                self.old_band_e[i] = self.old_band_e[i].max(self.old_band_e[21 + i]);
            }
        }
        let total_bits = (len * 8) as isize;
        let mut tell = rd.tell();
        let mut silence = false;
        if tell >= total_bits {
            silence = true;
        } else if tell == 1 {
            silence = rd.bit(15);
        }
        if silence {
            rd.skip_to_end(total_bits);
            tell = total_bits;
        }

        let mut postfilter_gain = 0.0f32;
        let mut postfilter_pitch = 0usize;
        let mut postfilter_tapset = 0usize;
        if start == 0 && tell + 16 <= total_bits {
            if rd.bit(1) {
                let octave = rd.uniform(6) as usize;
                postfilter_pitch = (16usize << octave) + rd.raw_bits(4 + octave) as usize - 1;
                let qg = rd.raw_bits(3);
                if rd.tell() + 2 <= total_bits {
                    postfilter_tapset = rd.icdf(&TAPSET_ICDF, 2);
                }
                postfilter_gain = 0.09375 * (qg + 1) as f32;
            }
            tell = rd.tell();
        }
        let transient = if lm > 0 && tell + 3 <= total_bits {
            let tr = rd.bit(3);
            tell = rd.tell();
            tr
        } else {
            false
        };
        let intra = if tell + 3 <= total_bits { rd.bit(3) } else { false };
        if !intra && self.loss_duration != 0 {
            let missing = 10.min(self.loss_duration >> lm);
            let safety = match lm {
                0 => 1.5,
                1 => 0.5,
                _ => 0.0,
            };
            for ch in 0..2 {
                for i in start..end {
                    let at = ch * 21 + i;
                    if self.old_band_e[at] < self.old_log_e[at].max(self.old_log_e2[at]) {
                        let mut e0 = self.old_band_e[at];
                        let e1 = self.old_log_e[at];
                        let e2 = self.old_log_e2[at];
                        let slope = (e1 - e0).max(0.5 * (e2 - e0));
                        e0 -= ((1 + missing) as f32 * slope).max(0.0);
                        self.old_band_e[at] = e0.max(-20.0);
                    } else {
                        self.old_band_e[at] =
                            self.old_band_e[at].min(self.old_log_e[at]).min(self.old_log_e2[at]);
                    }
                    self.old_band_e[at] -= safety;
                }
            }
        }

        coarse_energy(rd, &mut self.old_band_e, start, end, intra, c, lm);
        let tf = Self::decode_tf(rd, start, end, transient, lm);
        tell = rd.tell();
        let spread = if tell + 4 <= total_bits {
            rd.icdf(&SPREAD_ICDF, 5)
        } else {
            2
        };
        let cap = CeltAllocation::caps(lm, c);
        let mut offsets = [0isize; 21];
        let mut dynalloc_logp = 6usize;
        let mut total_bits_frac = total_bits << 3;
        let mut tell_frac = rd.tell_fraction();
        for i in start..end {
            let width = ((c * (e[i + 1] - e[i]) as usize) << lm) as isize;
            let quanta = (width << 3).min(width.max(6 << 3));
            let mut loop_logp = dynalloc_logp;
            let mut boost = 0isize;
            while tell_frac + ((loop_logp as isize) << 3) < total_bits_frac && boost < cap[i] {
                let flag = rd.bit(loop_logp);
                tell_frac = rd.tell_fraction();
                if !flag {
                    break;
                }
                boost += quanta;
                total_bits_frac -= quanta;
                loop_logp = 1;
            }
            offsets[i] = boost;
            if boost > 0 {
                dynalloc_logp = dynalloc_logp.saturating_sub(1).max(2);
            }
        }
        let trim = if tell_frac + (6 << 3) <= total_bits_frac {
            rd.icdf(&TRIM_ICDF, 7) as isize
        } else {
            5
        };
        let mut bits = ((len * 8) as isize) << 3;
        bits -= rd.tell_fraction() + 1;
        let anti_collapse_reserve = if transient && lm >= 2 && bits >= ((lm as isize + 2) << 3) {
            1 << 3
        } else {
            0
        };
        bits -= anti_collapse_reserve;
        let alloc =
            CeltAllocation::compute(rd, start, end, &offsets, &cap, trim, bits, c, lm);
        fine_energy(rd, &mut self.old_band_e, start, end, &alloc.fine_quant, c);

        for ch in 0..self.channels {
            self.memory[ch].copy_within(n..BUFFER_SIZE + OVERLAP, 0);
        }
        let mut collapse = vec![0u8; c * 21];
        let mut bands = CeltBandDecoder::new(rd, self.rng, lm, spread, self.disable_inversion);
        bands.decode_all(
            &mut self.x,
            c,
            n,
            start,
            end,
            &mut collapse,
            &alloc,
            transient,
            &tf,
            ((len as isize) * (8 << 3)) - anti_collapse_reserve,
            alloc.dual_stereo,
        );
        self.rng = bands.seed;

        let anti_collapse_on = if anti_collapse_reserve > 0 {
            rd.raw_bits(1) != 0
        } else {
            false
        };
        finalise_energy(
            rd,
            &mut self.old_band_e,
            start,
            end,
            &alloc.fine_quant,
            &alloc.fine_priority,
            (len * 8) as isize - rd.tell(),
            c,
        );
        if anti_collapse_on {
            apply_anti_collapse(
                &mut self.x,
                &collapse,
                lm,
                c,
                n,
                start,
                end,
                &self.old_band_e,
                &self.old_log_e,
                &self.old_log_e2,
                &alloc.pulses,
                self.rng,
            );
        }
        if silence {
            self.old_band_e[..c * 21].fill(-28.0);
        }
        if self.prefilter_and_fold {
            self.prefilter_fold(n);
        }
        self.synthesis(start, eff_end, c, transient, lm, silence);

        self.post_period = self.post_period.max(15);
        self.post_period_old = self.post_period_old.max(15);
        for ch in 0..self.channels {
            let out = BUFFER_SIZE - n;
            comb_filter_in_place(
                &mut self.memory[ch],
                out,
                self.post_period_old,
                self.post_period,
                120,
                self.post_gain_old,
                self.post_gain,
                self.post_tapset_old,
                self.post_tapset,
                OVERLAP,
            );
            if lm != 0 {
                comb_filter_in_place(
                    &mut self.memory[ch],
                    out + 120,
                    self.post_period,
                    postfilter_pitch,
                    n - 120,
                    self.post_gain,
                    postfilter_gain,
                    self.post_tapset,
                    postfilter_tapset,
                    OVERLAP,
                );
            }
        }
        self.post_period_old = self.post_period;
        self.post_gain_old = self.post_gain;
        self.post_tapset_old = self.post_tapset;
        self.post_period = postfilter_pitch;
        self.post_gain = postfilter_gain;
        self.post_tapset = postfilter_tapset;
        if lm != 0 {
            self.post_period_old = self.post_period;
            self.post_gain_old = self.post_gain;
            self.post_tapset_old = self.post_tapset;
        }
        if c == 1 {
            for i in 0..21 {
                self.old_band_e[21 + i] = self.old_band_e[i];
            }
        }
        if !transient {
            self.old_log_e2 = self.old_log_e;
            self.old_log_e = self.old_band_e;
        } else {
            for i in 0..42 {
                self.old_log_e[i] = self.old_log_e[i].min(self.old_band_e[i]);
            }
        }
        let increase = ((160usize).min(self.loss_duration + m) as f32) * 0.001;
        for i in 0..42 {
            self.background_log_e[i] =
                (self.background_log_e[i] + increase).min(self.old_band_e[i]);
        }
        for ch in 0..2 {
            for i in 0..start {
                self.old_band_e[ch * 21 + i] = 0.0;
                self.old_log_e[ch * 21 + i] = -28.0;
                self.old_log_e2[ch * 21 + i] = -28.0;
            }
            for i in end..21 {
                self.old_band_e[ch * 21 + i] = 0.0;
                self.old_log_e[ch * 21 + i] = -28.0;
                self.old_log_e2[ch * 21 + i] = -28.0;
            }
        }
        self.rng = rd.range;
        self.deemphasis(n, pcm);
        self.loss_duration = 0;
        self.prefilter_and_fold = false;
        rd.tell() <= (8 * len) as isize
    }
}
