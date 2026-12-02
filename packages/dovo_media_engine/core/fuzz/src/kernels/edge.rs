//! `kernel_edge_filter`: VC-1 overlap smoothing and in-loop deblocking (SMPTE 421M 8.5, 8.6), the
//! WMV 7/8 in-loop filter (H.263 Annex J strengths) and the X8 intra edge filter, across vertical
//! and horizontal edges.
//!
//! Arguments: VC-1 runs of 1-32 lines (deblocking: 4-16, a multiple of 4), PQUANT 0-31; WMV
//! QSCALE around 1-31 (the kernel clamps); X8 quantisers 1-127. Overlap smoothing works on the
//! signed reconstruction, any 16-bit value.

use dovo_core::kernels as k;

use super::{clamp_u8, same, Input, Margin, Plane};

/// A plane around an edge: `reach_before` / `reach_after` samples across it, `lines` along it,
/// vertical (across = 1) or horizontal (across = stride). Returns the plane and (across, along).
fn edge_plane<T: Copy>(
    input: &mut Input,
    vertical: bool,
    reach_before: usize,
    reach_after: usize,
    lines: usize,
    sample: impl FnMut(&mut Input) -> T,
) -> (Plane<T>, isize, isize) {
    if vertical {
        let p = Plane::new(input, reach_after, lines, Margin { left: reach_before, ..Margin::NONE }, sample);
        let s = p.stride as isize;
        (p, 1, s)
    } else {
        let p = Plane::new(input, lines, reach_after, Margin { top: reach_before, ..Margin::NONE }, sample);
        let s = p.stride as isize;
        (p, s, 1)
    }
}

/// Index of sample `k` across the edge on line `line`.
fn ix<T: Copy>(p: &Plane<T>, across: isize, along: isize, k: isize, line: isize) -> usize {
    (p.origin as isize + k * across + line * along) as usize
}

/// Pixels with long flat runs now and then, so the smoothing branches are taken.
fn pixel(input: &mut Input) -> u8 {
    if input.one_in(3) { 128 + (input.u8() % 3) } else { input.edgy(0, 255) as u8 }
}

pub fn check(input: &mut Input) {
    match input.u8() % 5 {
        0 => {
            let rows = input.range(1, 32) as usize;
            let start_odd = input.bool();
            let (mut c, _, _) = edge_plane(input, true, 2, 2, rows, |i| i.edgy(i16::MIN as i64, i16::MAX as i64) as i16);
            let mut r = c.clone();
            unsafe { k::dovo_vc1_overlap_v(c.ptr(), c.stride as isize, rows as i32, start_odd as i32) };
            let rnd1 = if start_odd { 3 } else { 4 };
            for y in 0..rows as isize {
                let r1 = if y & 1 != 0 { 7 - rnd1 } else { rnd1 };
                let q: [usize; 4] = std::array::from_fn(|i| r.at(i as isize - 2, y));
                overlap_line(&mut r.data, q, r1, 7 - r1);
            }
            same("vc1 overlap vertical", &c.data, &r.data);
        }
        1 => {
            let columns = input.range(1, 32) as usize;
            let (mut c, _, _) = edge_plane(input, false, 2, 2, columns, |i| i.edgy(i16::MIN as i64, i16::MAX as i64) as i16);
            let mut r = c.clone();
            unsafe { k::dovo_vc1_overlap_h(c.ptr(), c.stride as isize, columns as i32) };
            for x in 0..columns as isize {
                let rnd = if x & 1 != 0 { 3 } else { 4 };
                let q: [usize; 4] = std::array::from_fn(|i| r.at(x, i as isize - 2));
                overlap_line(&mut r.data, q, rnd, 7 - rnd);
            }
            same("vc1 overlap horizontal", &c.data, &r.data);
        }
        2 => {
            let length = 4 * input.range(1, 4) as usize;
            let pq = input.range(0, 31) as i32;
            let vertical = input.bool();
            let (mut c, across, along) = edge_plane(input, vertical, 4, 4, length, pixel);
            let mut r = c.clone();
            unsafe { k::dovo_vc1_loop_filter_edge(c.ptr(), along, across, length as i32, pq) };
            // The third line of each group of four decides for the group.
            for g in (0..length as isize).step_by(4) {
                if vc1_filter_line(&mut r, across, along, g + 2, pq) {
                    for line in [g, g + 1, g + 3] {
                        vc1_filter_line(&mut r, across, along, line, pq);
                    }
                }
            }
            same("vc1 loop filter", &c.data, &r.data);
        }
        3 => {
            let qscale = input.range(-4, 40) as i32;
            let vertical = input.bool();
            let (mut c, across, along) = edge_plane(input, vertical, 2, 2, 8, pixel);
            let mut r = c.clone();
            unsafe { k::dovo_wmv_loop_filter_edge(c.ptr(), across, along, qscale) };
            wmv_edge(&mut r, across, along, qscale);
            same("wmv loop filter", &c.data, &r.data);
        }
        _ => {
            let quant = input.range(1, 127) as i32;
            let vertical = input.bool();
            let (mut c, across, along) = edge_plane(input, vertical, 5, 5, 8, pixel);
            let mut r = c.clone();
            unsafe { k::dovo_x8_loop_filter(c.ptr(), across, along, quant) };
            x8_edge(&mut r, across, along, quant);
            same("x8 loop filter", &c.data, &r.data);
        }
    }
}

/// Overlap smoothing of the four samples a | b || c | d across one edge, kept to 16 bits.
fn overlap_line(data: &mut [i16], q: [usize; 4], rnd1: i32, rnd2: i32) {
    let [a, b, c, d] = q.map(|i| data[i] as i32);
    let d1 = a - d;
    let d2 = a - d + b - c;
    data[q[0]] = ((a * 8 - d1 + rnd1) >> 3) as i16;
    data[q[1]] = ((b * 8 - d2 + rnd2) >> 3) as i16;
    data[q[2]] = ((c * 8 + d2 + rnd1) >> 3) as i16;
    data[q[3]] = ((d * 8 + d1 + rnd2) >> 3) as i16;
}

/// The VC-1 deblocking of one line (8.6.4): whether it was filtered (a line whose edge step is
/// below 2 is not); the two samples at the edge move when the edge is not a real one.
fn vc1_filter_line(p: &mut Plane<u8>, across: isize, along: isize, line: isize, pq: i32) -> bool {
    let v = |p: &Plane<u8>, k: isize| p.data[ix(p, across, along, k, line)] as i32;
    let a0 = (2 * (v(p, -2) - v(p, 1)) - 5 * (v(p, -1) - v(p, 0)) + 4) >> 3;
    if a0.abs() >= pq {
        return false;
    }
    let a1 = ((2 * (v(p, -4) - v(p, -1)) - 5 * (v(p, -3) - v(p, -2)) + 4) >> 3).abs();
    let a2 = ((2 * (v(p, 0) - v(p, 3)) - 5 * (v(p, 1) - v(p, 2)) + 4) >> 3).abs();
    if a1 >= a0.abs() && a2 >= a0.abs() {
        return false;
    }
    let clip = v(p, -1) - v(p, 0);
    let half = clip.abs() >> 1;
    if half == 0 {
        return false;
    }
    let a3 = a1.min(a2);
    let d = (5 * (a3 - a0.abs())).abs() >> 3;
    // The correction applies when its direction (against a0's sign) matches the step's.
    let d_negative = (5 * (a3 - a0.abs()) < 0) != (a0 < 0);
    if d_negative == (clip < 0) {
        let d = d.min(half);
        let d = if d_negative { -d } else { d };
        let (m, z) = (v(p, -1), v(p, 0));
        let (im, iz) = (ix(p, across, along, -1, line), ix(p, across, along, 0, line));
        p.data[im] = clamp_u8(m - d);
        p.data[iz] = clamp_u8(z + d);
    }
    true
}

/// H.263 Annex J filter strength per quantiser.
const WMV_STRENGTH: [i32; 32] = [0, 1, 1, 2, 2, 3, 3, 4, 4, 4, 5, 5, 6, 6, 7, 7, 7, 8, 8, 8, 9, 9, 9, 10, 10, 10, 11, 11, 11, 12, 12, 12];

fn wmv_edge(p: &mut Plane<u8>, across: isize, along: isize, qscale: i32) {
    let s = WMV_STRENGTH[qscale.clamp(0, 31) as usize];
    for line in 0..8 {
        let i: [usize; 4] = std::array::from_fn(|k| ix(p, across, along, k as isize - 2, line));
        let [p0, p1, p2, p3] = i.map(|i| p.data[i] as i32);
        let d = (p0 - p3 + 4 * (p2 - p1)) / 8;
        let d1 = if d < -2 * s {
            0
        } else if d < -s {
            -2 * s - d
        } else if d < s {
            d
        } else if d < 2 * s {
            2 * s - d
        } else {
            0
        };
        p.data[i[1]] = clamp_u8(p1 + d1);
        p.data[i[2]] = clamp_u8(p2 - d1);
        let ad1 = d1.abs() >> 1;
        let d2 = ((p0 - p3) / 4).clamp(-ad1, ad1);
        p.data[i[0]] = clamp_u8(p0 - d2);
        p.data[i[3]] = clamp_u8(p3 + d2);
    }
}

/// The X8 intra edge filter: flat runs smoothed towards their ends, otherwise the edge step
/// corrected as in the VC-1 deblocking.
fn x8_edge(p: &mut Plane<u8>, across: isize, along: isize, quant: i32) {
    let ql = (quant + 10) >> 3;
    for line in 0..8 {
        let i: [usize; 10] = std::array::from_fn(|k| ix(p, across, along, k as isize - 5, line));
        let s = i.map(|i| p.data[i] as i32);
        let near = |a: usize, b: usize| ((s[a] - s[b]).abs() <= ql) as i32;
        let mut t = near(1, 2) + near(2, 3) + near(3, 4) + near(4, 5);
        if t > 0 {
            t += near(5, 6) + near(6, 7) + near(7, 8) + near(8, 9) + near(0, 1);
            let lo = s[1..=8].iter().min().unwrap();
            let hi = s[1..=8].iter().max().unwrap();
            if t >= 6 && hi - lo < 2 * quant {
                p.data[i[3]] = ((4 * s[2] + 3 * s[3] + s[7] + 4) >> 3) as u8;
                p.data[i[4]] = ((3 * s[2] + 3 * s[4] + 2 * s[7] + 4) >> 3) as u8;
                p.data[i[5]] = ((2 * s[2] + 3 * s[5] + 3 * s[7] + 4) >> 3) as u8;
                p.data[i[6]] = ((s[2] + 3 * s[6] + 4 * s[7] + 4) >> 3) as u8;
                continue;
            }
        }
        let tap = |a: usize| (2 * s[a] - 5 * s[a + 1] + 5 * s[a + 2] - 2 * s[a + 3] + 4) >> 3;
        let x0 = tap(3);
        if x0.abs() >= quant {
            continue;
        }
        let x = x0.abs() - tap(1).abs().min(tap(5).abs());
        let m = s[4] - s[5];
        if x <= 0 || (m ^ x0) >= 0 {
            continue;
        }
        let x = ((5 * x) >> 3).min(m.abs() >> 1);
        let x = if m < 0 { -x } else { x };
        p.data[i[4]] = (s[4] - x) as u8;
        p.data[i[5]] = (s[5] + x) as u8;
    }
}
