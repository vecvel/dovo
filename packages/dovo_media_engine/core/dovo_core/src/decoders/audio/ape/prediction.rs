//! Monkey's Audio reconstruction filters and predictors:
//!
//! - 3.93+: up to three sign-sign LMS adaptive filter stages per channel followed by the cascade
//!   predictor (4-tap + 31/32 integrator in 3.93–3.94; 4-tap + 5-tap cross-channel + 31/32
//!   integrator in 3.95+, with 32-bit and 64-bit modes for 24-bit stereo);
//! - before 3.93: optional long sign-sign filters (plus an 8-tap pre-filter at extra-high from
//!   3.83) followed by a 3-tap + 2-tap predictor (or 1-tap fast predictor).
//!
//! All wrapping arithmetic preserves bit-exact integer behavior.

use super::tables::{
    FAST_WEIGHT, SECOND_WEIGHTS_BEFORE_393, WEIGHTS_BEFORE_393, WEIGHTS_FROM_393,
};

#[inline(always)]
fn sign(v: i32) -> i32 {
    i32::from(v > 0) - i32::from(v < 0)
}

/// Sign of a 64-bit history value as seen by the format (from its low 32 bits).
#[inline(always)]
fn sign32(v: i64) -> i64 {
    sign(v as i32) as i64
}

// --- Adaptive stages (3.93+) ---

/// One adaptive LMS filter stage of one channel.
pub struct ApeAdaptiveStage {
    order: usize,
    shift: u32,
    round: i64,
    /// 3.93–3.97 steps: fixed ±4 decaying after 4 and 8 samples.
    fixed_steps: bool,
    weights: Vec<i16>,
    /// Stage outputs saturated to 16 bits, newest at `cursor - 1`.
    outputs: Vec<i16>,
    /// Per-tap weight steps aligned with `outputs`.
    steps: Vec<i16>,
    cursor: usize,
    average: u32,
}

impl ApeAdaptiveStage {
    /// Samples processed between history compactions.
    const WINDOW: usize = 4096;

    pub fn new(order: usize, shift: u32, fixed_steps: bool) -> Self {
        let mut stage = Self {
            order,
            shift,
            round: 1i64 << (shift - 1),
            fixed_steps,
            weights: vec![0i16; order],
            outputs: vec![0i16; order + Self::WINDOW],
            steps: vec![0i16; order + Self::WINDOW],
            cursor: order,
            average: 0,
        };
        stage.reset();
        stage
    }

    pub fn reset(&mut self) {
        self.weights.fill(0);
        self.outputs[..self.order].fill(0);
        self.steps[..self.order].fill(0);
        self.cursor = self.order;
        self.average = 0;
    }

    /// Filters `x` in place.
    pub fn run(&mut self, x: &mut [i32]) {
        let order = self.order;
        let shift = self.shift;
        let round = self.round;
        let fixed_steps = self.fixed_steps;
        let weights = &mut self.weights[..order];
        let outputs = &mut self.outputs;
        let steps = &mut self.steps;
        let mut c = self.cursor;
        let mut avg = self.average;

        for slot in x.iter_mut() {
            if c == order + Self::WINDOW {
                outputs.copy_within(Self::WINDOW..Self::WINDOW + order, 0);
                steps.copy_within(Self::WINDOW..Self::WINDOW + order, 0);
                c = order;
            }
            let input = *slot;
            let start = c - order;
            let past = &outputs[start..c];
            let delta = &steps[start..c];

            let mut sum = 0i32;
            if input > 0 {
                for j in 0..order {
                    sum = sum.wrapping_add((weights[j] as i32).wrapping_mul(past[j] as i32));
                    weights[j] = weights[j].wrapping_sub(delta[j]);
                }
            } else if input < 0 {
                for j in 0..order {
                    sum = sum.wrapping_add((weights[j] as i32).wrapping_mul(past[j] as i32));
                    weights[j] = weights[j].wrapping_add(delta[j]);
                }
            } else {
                for j in 0..order {
                    sum = sum.wrapping_add((weights[j] as i32).wrapping_mul(past[j] as i32));
                }
            }

            let dot = sum as i64;
            let y = ((dot + round) >> shift) as i32;
            let y = y.wrapping_add(input);
            *slot = y;
            outputs[c] = y.clamp(i16::MIN as i32, i16::MAX as i32) as i16;

            if fixed_steps {
                steps[c] = if y == 0 {
                    0
                } else if y < 0 {
                    4
                } else {
                    -4
                };
                steps[c - 4] >>= 1;
                steps[c - 8] >>= 1;
            } else {
                let size = y.unsigned_abs();
                if size != 0 {
                    let mut step: i16 = 8;
                    if (size as u64) > (avg as u64) * 3 {
                        step <<= 1;
                    }
                    if size > avg.wrapping_add(avg / 3) {
                        step <<= 1;
                    }
                    steps[c] = if y > 0 { -step } else { step };
                } else {
                    steps[c] = 0;
                }
                avg = avg.wrapping_add((size.wrapping_sub(avg) as i32 / 16) as u32);
                steps[c - 1] >>= 1;
                steps[c - 2] >>= 1;
                steps[c - 8] >>= 1;
            }
            c += 1;
        }
        self.cursor = c;
        self.average = avg;
    }
}

// --- Predictor, 3.93–3.94 ---

#[derive(Clone, Copy)]
struct ApeChannel393 {
    last: i32,
    smooth: i32,
    x1: i32,
    x2: i32,
    x3: i32,
    w0: i32,
    w1: i32,
    w2: i32,
    w3: i32,
}

impl ApeChannel393 {
    fn new() -> Self {
        Self {
            last: 0,
            smooth: 0,
            x1: 0,
            x2: 0,
            x3: 0,
            w0: WEIGHTS_FROM_393[0],
            w1: WEIGHTS_FROM_393[1],
            w2: WEIGHTS_FROM_393[2],
            w3: WEIGHTS_FROM_393[3],
        }
    }

    #[inline(always)]
    fn step(&mut self, input: i32) -> i32 {
        let x0 = self.last;
        let d0 = x0;
        let d1 = x0.wrapping_sub(self.x1);
        let d2 = self.x1.wrapping_sub(self.x2);
        let d3 = self.x2.wrapping_sub(self.x3);
        let p = d0
            .wrapping_mul(self.w0)
            .wrapping_add(d1.wrapping_mul(self.w1))
            .wrapping_add(d2.wrapping_mul(self.w2))
            .wrapping_add(d3.wrapping_mul(self.w3));
        self.last = input.wrapping_add(p >> 9);
        self.smooth = self.last.wrapping_add(self.smooth.wrapping_mul(31) >> 5);
        let s = sign(input);
        if s != 0 {
            self.w0 = self.w0.wrapping_add(if d0 < 0 { -s } else { s });
            self.w1 = self.w1.wrapping_add(if d1 < 0 { -s } else { s });
            self.w2 = self.w2.wrapping_add(if d2 < 0 { -s } else { s });
            self.w3 = self.w3.wrapping_add(if d3 < 0 { -s } else { s });
        }
        self.x3 = self.x2;
        self.x2 = self.x1;
        self.x1 = x0;
        self.smooth
    }
}

// --- Predictor, 3.95+ ---

#[derive(Clone, Copy)]
struct ApeChannel395 {
    last: i64,
    smooth: i64,
    cross_prev: i64,
    x1: i64,
    dx1: i64,
    dx2: i64,
    y1: i64,
    dy1: i64,
    dy2: i64,
    dy3: i64,
    a0: i64,
    a1: i64,
    a2: i64,
    a3: i64,
    b0: i64,
    b1: i64,
    b2: i64,
    b3: i64,
    b4: i64,
}

impl ApeChannel395 {
    fn new() -> Self {
        Self {
            last: 0,
            smooth: 0,
            cross_prev: 0,
            x1: 0,
            dx1: 0,
            dx2: 0,
            y1: 0,
            dy1: 0,
            dy2: 0,
            dy3: 0,
            a0: WEIGHTS_FROM_393[0] as i64,
            a1: WEIGHTS_FROM_393[1] as i64,
            a2: WEIGHTS_FROM_393[2] as i64,
            a3: WEIGHTS_FROM_393[3] as i64,
            b0: 0,
            b1: 0,
            b2: 0,
            b3: 0,
            b4: 0,
        }
    }

    #[inline(always)]
    fn step(&mut self, input: i32, cross: i64, wide: bool) -> i32 {
        let x = self.last;
        let dx = x.wrapping_sub(self.x1);
        let pa = x
            .wrapping_mul(self.a0)
            .wrapping_add(dx.wrapping_mul(self.a1))
            .wrapping_add(self.dx1.wrapping_mul(self.a2))
            .wrapping_add(self.dx2.wrapping_mul(self.a3));
        let y = cross.wrapping_sub(self.cross_prev.wrapping_mul(31) >> 5);
        let dy = y.wrapping_sub(self.y1);
        self.cross_prev = cross;
        let pb = y
            .wrapping_mul(self.b0)
            .wrapping_add(dy.wrapping_mul(self.b1))
            .wrapping_add(self.dy1.wrapping_mul(self.b2))
            .wrapping_add(self.dy2.wrapping_mul(self.b3))
            .wrapping_add(self.dy3.wrapping_mul(self.b4));
        if wide {
            self.last = (input as i64).wrapping_add(pa.wrapping_add(pb >> 1) >> 10);
        } else {
            let narrow_a = (pa as i32) as i64;
            let narrow_b = (pb as i32) as i64;
            let p = narrow_a.wrapping_add(narrow_b >> 1) as i32;
            self.last = input.wrapping_add(p >> 10) as i64;
        }
        self.smooth = self.last.wrapping_add(self.smooth.wrapping_mul(31) >> 5);
        if input != 0 {
            let s: i64 = if input > 0 { 1 } else { -1 };
            self.a0 = self.a0.wrapping_add(s * sign32(x));
            self.a1 = self.a1.wrapping_add(s * sign32(dx));
            self.a2 = self.a2.wrapping_add(s * sign32(self.dx1));
            self.a3 = self.a3.wrapping_add(s * sign32(self.dx2));
            self.b0 = self.b0.wrapping_add(s * sign32(y));
            self.b1 = self.b1.wrapping_add(s * sign32(dy));
            self.b2 = self.b2.wrapping_add(s * sign32(self.dy1));
            self.b3 = self.b3.wrapping_add(s * sign32(self.dy2));
            self.b4 = self.b4.wrapping_add(s * sign32(self.dy3));
        }
        self.x1 = x;
        self.dx2 = self.dx1;
        self.dx1 = dx;
        self.y1 = y;
        self.dy3 = self.dy2;
        self.dy2 = self.dy1;
        self.dy1 = dy;
        self.smooth as i32
    }

    #[inline(always)]
    fn mono_step(&mut self, input: i32) -> i32 {
        let x = self.last;
        let dx = x.wrapping_sub(self.x1);
        let p = x
            .wrapping_mul(self.a0)
            .wrapping_add(dx.wrapping_mul(self.a1))
            .wrapping_add(self.dx1.wrapping_mul(self.a2))
            .wrapping_add(self.dx2.wrapping_mul(self.a3)) as i32;
        let now = input.wrapping_add(p >> 10);
        if input != 0 {
            let s: i64 = if input > 0 { 1 } else { -1 };
            self.a0 = self.a0.wrapping_add(s * sign32(x));
            self.a1 = self.a1.wrapping_add(s * sign32(dx));
            self.a2 = self.a2.wrapping_add(s * sign32(self.dx1));
            self.a3 = self.a3.wrapping_add(s * sign32(self.dx2));
        }
        self.x1 = x;
        self.dx2 = self.dx1;
        self.dx1 = dx;
        self.smooth = (now as i64).wrapping_add(self.smooth.wrapping_mul(31) >> 5);
        self.last = now as i64;
        self.smooth as i32
    }
}

/// 3.93+ predictor state for one frame.
#[derive(Clone, Copy)]
pub struct ApeModernPredictor {
    first395: ApeChannel395,
    second395: ApeChannel395,
    first393: ApeChannel393,
    second393: ApeChannel393,
}

impl ApeModernPredictor {
    pub fn new() -> Self {
        Self {
            first395: ApeChannel395::new(),
            second395: ApeChannel395::new(),
            first393: ApeChannel393::new(),
            second393: ApeChannel393::new(),
        }
    }

    /// 3.93–3.94 stereo: each output channel is predicted from the other input's residuals.
    pub fn stereo393(&mut self, a: &mut [i32], b: &mut [i32]) {
        for (ai, bi) in a.iter_mut().zip(b.iter_mut()) {
            let u = *ai;
            let v = *bi;
            *ai = self.first393.step(v);
            *bi = self.second393.step(u);
        }
    }

    pub fn mono393(&mut self, a: &mut [i32]) {
        for ai in a.iter_mut() {
            *ai = self.first393.step(*ai);
        }
    }

    /// 3.95+ stereo in place. When `check` is set, stops and returns `false` at the first sample
    /// whose reconstructed left or right leaves 24 bits.
    pub fn stereo395(&mut self, a: &mut [i32], b: &mut [i32], wide: bool, check: bool) -> bool {
        if wide {
            for (ai, bi) in a.iter_mut().zip(b.iter_mut()) {
                let u = self.first395.step(*ai, self.second395.smooth, true);
                let v = self.second395.step(*bi, self.first395.smooth, true);
                *ai = u;
                *bi = v;
                if check && !Self::fits24(u, v) {
                    return false;
                }
            }
        } else {
            for (ai, bi) in a.iter_mut().zip(b.iter_mut()) {
                let u = self.first395.step(*ai, self.second395.smooth, false);
                let v = self.second395.step(*bi, self.first395.smooth, false);
                *ai = u;
                *bi = v;
                if check && !Self::fits24(u, v) {
                    return false;
                }
            }
        }
        true
    }

    pub fn mono395(&mut self, a: &mut [i32]) {
        for ai in a.iter_mut() {
            *ai = self.first395.mono_step(*ai);
        }
    }

    /// Whether the left and right reconstructed from `mid` and `side` stay within ±2^23.
    #[inline(always)]
    fn fits24(mid: i32, side: i32) -> bool {
        let left = side.wrapping_sub(mid / 2);
        let right = left.wrapping_add(mid);
        let limit: i32 = -(1 << 23);
        let l = if left > 0 { 0i32.wrapping_sub(left) } else { left };
        let r = if right > 0 { 0i32.wrapping_sub(right) } else { right };
        l >= limit && r >= limit
    }
}

impl Default for ApeModernPredictor {
    fn default() -> Self {
        Self::new()
    }
}

// --- Pre-3.93 predictor and filters ---

#[derive(Clone, Copy)]
struct ApeChannelOld {
    last: i32,
    smooth: i32,
    second: i32,
    x1: i32,
    x2: i32,
    s1: i32,
    a0: i32,
    a1: i32,
    a2: i32,
    b0: i32,
    b1: i32,
}

impl ApeChannelOld {
    fn new(fast: bool) -> Self {
        let (a0, a1, a2) = if fast {
            (FAST_WEIGHT, 0, 0)
        } else {
            (WEIGHTS_BEFORE_393[0], WEIGHTS_BEFORE_393[1], WEIGHTS_BEFORE_393[2])
        };
        Self {
            last: 0,
            smooth: 0,
            second: 0,
            x1: 0,
            x2: 0,
            s1: 0,
            a0,
            a1,
            a2,
            b0: SECOND_WEIGHTS_BEFORE_393[0],
            b1: SECOND_WEIGHTS_BEFORE_393[1],
        }
    }

    #[inline(always)]
    fn step(&mut self, input: i32, warm: bool, shift: u32) -> i32 {
        let x0 = self.last;
        let xp1 = self.x1;
        let xp2 = self.x2;
        let s0 = self.second;
        let sp1 = self.s1;
        self.x2 = self.x1;
        self.x1 = x0;
        self.s1 = s0;
        if warm {
            let out = input.wrapping_add(self.smooth);
            self.last = input;
            self.second = input;
            self.smooth = out;
            return out;
        }
        let d2 = x0;
        let d1 = x0.wrapping_sub(xp1).wrapping_mul(2);
        let d0 = x0.wrapping_add(xp2.wrapping_sub(xp1).wrapping_mul(8));
        let d3 = s0.wrapping_mul(2).wrapping_sub(sp1);
        let d4 = s0;
        let pa = d0
            .wrapping_mul(self.a0)
            .wrapping_add(d1.wrapping_mul(self.a1))
            .wrapping_add(d2.wrapping_mul(self.a2));
        let s = sign(input);
        self.a0 = self.a0.wrapping_add(if d0 < 0 { -s } else { s });
        self.a1 = self.a1.wrapping_add(if d1 < 0 { -4 * s } else { 4 * s });
        self.a2 = self.a2.wrapping_add(if d2 < 0 { -4 * s } else { 4 * s });
        let pb = d3.wrapping_mul(self.b0).wrapping_sub(d4.wrapping_mul(self.b1));
        self.last = input.wrapping_add(pa >> 11);
        let t = sign(self.last);
        self.b0 = self.b0.wrapping_add(if d3 < 0 { -2 * t } else { 2 * t });
        self.b1 = self.b1.wrapping_add(if d4 < 0 { t } else { -t });
        self.second = self.last.wrapping_add(pb >> shift);
        self.smooth = self.second.wrapping_add(self.smooth.wrapping_mul(31) >> 5);
        self.smooth
    }

    #[inline(always)]
    fn fast_step(&mut self, input: i32, warm: bool) -> i32 {
        let x0 = self.last;
        let xp1 = self.x1;
        self.x1 = x0;
        if warm {
            self.last = input;
            self.smooth = input;
            return input;
        }
        let p = x0.wrapping_mul(2).wrapping_sub(xp1);
        self.last = input.wrapping_add(p.wrapping_mul(self.a0) >> 9);
        self.a0 = self.a0.wrapping_add(if (input ^ p) > 0 { 1 } else { -1 });
        self.smooth = self.smooth.wrapping_add(self.last);
        self.smooth
    }
}

/// Reconstructs a full pre-3.93 frame in place (`b` is `None` for mono).
pub fn old_frame(
    a: &mut [i32],
    mut b: Option<&mut [i32]>,
    level: u16,
    version: u16,
    scratch: &mut [i32; 256],
) {
    let mut start = 4usize;
    let mut shift = 10u32;

    if level == 3000 {
        start = 16;
        long_filter(a, 16, 9, scratch);
        if let Some(b) = b.as_deref_mut() {
            long_filter(b, 16, 9, scratch);
        }
    } else if level == 4000 {
        let mut order = 128usize;
        let mut long_shift = 11u32;
        if version >= 3830 {
            order = 256;
            shift = 11;
            long_shift = 12;
            if a.len() > order {
                short_filter(&mut a[order..]);
            }
            if let Some(b) = b.as_deref_mut()
                && b.len() > order
            {
                short_filter(&mut b[order..]);
            }
        }
        start = order;
        long_filter(a, order, long_shift, scratch);
        if let Some(b) = b.as_deref_mut() {
            long_filter(b, order, long_shift, scratch);
        }
    }

    let fast = level == 1000;
    let mut y = ApeChannelOld::new(fast);
    let mut z = ApeChannelOld::new(fast);
    if let Some(b) = b {
        for (i, (ai, bi)) in a.iter_mut().zip(b.iter_mut()).enumerate() {
            let u = *ai;
            let v = *bi;
            if fast {
                *ai = y.fast_step(v, i < 3);
                *bi = z.fast_step(u, i < 3);
            } else {
                *ai = y.step(v, i < start, shift);
                *bi = z.step(u, i < start, shift);
            }
        }
    } else {
        for (i, ai) in a.iter_mut().enumerate() {
            *ai = if fast {
                y.fast_step(*ai, i < 3)
            } else {
                y.step(*ai, i < start, shift)
            };
        }
    }
}

/// Sign-sign filter of `order` taps over prior outputs (first `order` values pass untouched).
fn long_filter(x: &mut [i32], order: usize, shift: u32, scratch: &mut [i32; 256]) {
    if order >= x.len() {
        return;
    }
    let weights = &mut scratch[..order];
    weights.fill(0);
    for i in order..x.len() {
        let input = x[i];
        let past = &x[i - order..i];
        let mut sum = 0i32;
        if input == 0 {
            for j in 0..order {
                sum = sum.wrapping_add(past[j].wrapping_mul(weights[j]));
            }
        } else {
            let direction: i32 = if input < 0 { 1 } else { -1 };
            for j in 0..order {
                let h = past[j];
                sum = sum.wrapping_add(h.wrapping_mul(weights[j]));
                weights[j] = weights[j].wrapping_add(((h >> 31) | 1).wrapping_mul(direction));
            }
        }
        x[i] = input.wrapping_sub(sum >> shift);
    }
}

/// 3.83+ extra-high pre-filter: 8 sign-sign taps over previous inputs.
fn short_filter(x: &mut [i32]) {
    if x.is_empty() {
        return;
    }
    let mut past = [0i32; 8];
    let mut w = [0i32; 8];
    for slot in x.iter_mut() {
        let input = *slot;
        let mut dot = 0i32;
        for j in 0..8 {
            dot = dot.wrapping_add(past[j].wrapping_mul(w[j]));
        }
        if input != 0 {
            let direction: i32 = if input < 0 { 1 } else { -1 };
            for j in 0..8 {
                w[j] = w[j].wrapping_add(((past[j] >> 31) | 1).wrapping_mul(direction));
            }
        }
        past = [input, past[0], past[1], past[2], past[3], past[4], past[5], past[6]];
        *slot = input.wrapping_sub(dot >> 9);
    }
}
