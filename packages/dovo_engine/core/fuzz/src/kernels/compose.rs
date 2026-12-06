//! `kernel_compose`: source-over compositing of 8-bit pixels (`../../kernels/draw`) against a
//! twin written from the compositing equations: colours scaled to 0..1, straight ones
//! premultiplied, the source scaled by the opacity, `co = cs + cb·(1 - αs)` for colour and alpha,
//! alpha clamped to 0..1, straight results divided by it (times its reciprocal), each sample
//! rounded to the nearest of 0..255, all in single precision one step at a time. Rows of 0 to 300
//! pixels, any samples (premultiplied colour may exceed alpha, as damaged input gives), any
//! opacity from 0 to 1.

use super::{Input, same};

unsafe extern "C" {
    fn dovo_draw_over8(src: *const u8, src_pre: i32, dst: *mut u8, dst_channels: i32, dst_pre: i32, n: usize, opacity: f32);
}

fn to_sample(v: f32) -> u8 {
    (v + 0.5).clamp(0.0, 255.0) as u8
}

fn over_twin(s: &[u8], src_pre: bool, d: &mut [u8], dst_alpha: bool, dst_pre: bool, opacity: f32) {
    let k = 1.0f32 / 255.0;
    let sa = s[3] as f32 * k;
    let mut src = [0f32; 4];
    for i in 0..3 {
        src[i] = if src_pre { s[i] as f32 * k } else { s[i] as f32 * k * sa };
    }
    src[3] = sa;
    let src = src.map(|v| v * opacity);
    let da = if dst_alpha { d[3] as f32 * k } else { 1.0 };
    let mut back = [0f32; 4];
    for i in 0..3 {
        back[i] = if dst_alpha && dst_pre { d[i] as f32 * k } else { d[i] as f32 * k * da };
    }
    back[3] = da;
    let keep = 1.0 - src[3];
    let o: [f32; 4] = std::array::from_fn(|i| src[i] + back[i] * keep);
    let a = o[3].clamp(0.0, 1.0);
    let r = if dst_alpha && !dst_pre { if a > 0.0 { 1.0 / a } else { 0.0 } } else { 1.0 };
    for i in 0..3 {
        let c = if dst_alpha && !dst_pre { o[i] * r } else { o[i] };
        d[i] = to_sample(c * 255.0);
    }
    if dst_alpha {
        d[3] = to_sample(a * 255.0);
    }
}

pub fn check(input: &mut Input) {
    let n = input.range(0, 300) as usize;
    let (src_pre, dst_alpha, dst_pre) = (input.bool(), input.bool(), input.bool());
    let channels = if dst_alpha { 4 } else { 3 };
    let opacity = match input.u8() % 4 {
        0 => 1.0,
        1 => 0.0,
        _ => input.u16() as f32 / 65535.0,
    };
    let src: Vec<u8> = (0..n * 4).map(|_| input.edgy(0, 255) as u8).collect();
    let dst: Vec<u8> = (0..n * channels).map(|_| input.edgy(0, 255) as u8).collect();
    let mut got = dst.clone();
    unsafe { dovo_draw_over8(src.as_ptr(), src_pre as i32, got.as_mut_ptr(), channels as i32, dst_pre as i32, n, opacity) };
    let mut want = dst;
    for (s, d) in src.as_chunks::<4>().0.iter().zip(want.chunks_exact_mut(channels)) {
        over_twin(s, src_pre, d, dst_alpha, dst_pre, opacity);
    }
    same("over8", &got, &want);
}
