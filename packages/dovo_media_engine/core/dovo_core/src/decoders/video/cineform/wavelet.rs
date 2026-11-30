//! Cache-friendly 2-6 inverse lifting wavelet synthesis, interlaced Haar
//! synthesis, temporal inverse filtering, alpha decompanding, and Bayer RGGB
//! demosaicing for CineForm (SMPTE ST 2073).

#[inline(always)]
fn clamp_i16(v: i32) -> i16 {
    v.clamp(i16::MIN as i32, i16::MAX as i32) as i16
}

#[inline(always)]
fn clamp_u16(v: i32, max_val: i32) -> u16 {
    v.clamp(0, max_val) as u16
}

/// Vertical 2-6 inverse wavelet synthesis processed row-by-row for sequential
/// cache access and auto-vectorization.
///
/// Combines `low` (`width x height`, stride `low_stride`) and `high`
/// (`width x height`, stride `high_stride`) into `out` (`width x (2*height)`,
/// stride `out_stride`). Requires `height >= 3`.
#[allow(clippy::too_many_arguments)]
pub fn vert_synth(
    low: &[i16],
    low_stride: usize,
    high: &[i16],
    high_stride: usize,
    out: &mut [i16],
    out_stride: usize,
    width: usize,
    height: usize,
) {
    if width == 0 || height < 3 {
        return;
    }

    // Top boundary (y = 0)
    {
        let l0 = &low[..width];
        let l1 = &low[low_stride..low_stride + width];
        let l2 = &low[2 * low_stride..2 * low_stride + width];
        let h0 = &high[..width];
        let (o0, rest) = out.split_at_mut(out_stride);
        let o0 = &mut o0[..width];
        let o1 = &mut rest[..width];
        for x in 0..width {
            let a = l0[x] as i32;
            let b = l1[x] as i32;
            let c = l2[x] as i32;
            let h = h0[x] as i32;
            let t0 = (11 * a - 4 * b + c + 4) >> 3;
            let t1 = (5 * a + 4 * b - c + 4) >> 3;
            o0[x] = clamp_i16((t0 + h) >> 1);
            o1[x] = clamp_i16((t1 - h) >> 1);
        }
    }

    // Interior rows (1..height - 1)
    for y in 1..height - 1 {
        let lp = &low[(y - 1) * low_stride..(y - 1) * low_stride + width];
        let lc = &low[y * low_stride..y * low_stride + width];
        let ln = &low[(y + 1) * low_stride..(y + 1) * low_stride + width];
        let hc = &high[y * high_stride..y * high_stride + width];
        let out_base = (2 * y) * out_stride;
        let (o0, rest) = out[out_base..].split_at_mut(out_stride);
        let o0 = &mut o0[..width];
        let o1 = &mut rest[..width];
        for x in 0..width {
            let d = lp[x] as i32 - ln[x] as i32;
            let c = lc[x] as i32;
            let h = hc[x] as i32;
            let t0 = (d + 4) >> 3;
            let t1 = (-d + 4) >> 3;
            o0[x] = clamp_i16((t0 + c + h) >> 1);
            o1[x] = clamp_i16((t1 + c - h) >> 1);
        }
    }

    // Bottom boundary (y = height - 1)
    {
        let y = height - 1;
        let lc = &low[y * low_stride..y * low_stride + width];
        let lp1 = &low[(y - 1) * low_stride..(y - 1) * low_stride + width];
        let lp2 = &low[(y - 2) * low_stride..(y - 2) * low_stride + width];
        let hc = &high[y * high_stride..y * high_stride + width];
        let out_base = (2 * y) * out_stride;
        let (o0, rest) = out[out_base..].split_at_mut(out_stride);
        let o0 = &mut o0[..width];
        let o1 = &mut rest[..width];
        for x in 0..width {
            let a = lc[x] as i32;
            let b = lp1[x] as i32;
            let c = lp2[x] as i32;
            let h = hc[x] as i32;
            let t0 = (5 * a + 4 * b - c + 4) >> 3;
            let t1 = (11 * a - 4 * b + c + 4) >> 3;
            o0[x] = clamp_i16((t0 + h) >> 1);
            o1[x] = clamp_i16((t1 - h) >> 1);
        }
    }
}

/// Horizontal 2-6 inverse wavelet synthesis with fused prescale left-shift.
///
/// Combines `low` (`width x height`) and `high` (`width x height`) into `out`
/// (`(2*width) x height`, stride `out_stride`). Requires `width >= 3`.
#[allow(clippy::too_many_arguments)]
pub fn horiz_synth(
    low: &[i16],
    low_stride: usize,
    high: &[i16],
    high_stride: usize,
    out: &mut [i16],
    out_stride: usize,
    width: usize,
    height: usize,
    prescale_shift: u8,
) {
    if width < 3 || height == 0 {
        return;
    }
    let shift = prescale_shift as u32;

    for y in 0..height {
        let l = &low[y * low_stride..y * low_stride + width];
        let h = &high[y * high_stride..y * high_stride + width];
        let o = &mut out[y * out_stride..y * out_stride + 2 * width];

        // Left boundary (x = 0)
        {
            let a = l[0] as i32;
            let b = l[1] as i32;
            let c = l[2] as i32;
            let hv = h[0] as i32;
            let v0 = (((11 * a - 4 * b + c + 4) >> 3) + hv) >> 1;
            let v1 = (((5 * a + 4 * b - c + 4) >> 3) - hv) >> 1;
            o[0] = clamp_i16(v0 << shift);
            o[1] = clamp_i16(v1 << shift);
        }

        // Interior samples (1..width - 1)
        for x in 1..width - 1 {
            let d = l[x - 1] as i32 - l[x + 1] as i32;
            let c = l[x] as i32;
            let hv = h[x] as i32;
            let v0 = (((d + 4) >> 3) + c + hv) >> 1;
            let v1 = (((-d + 4) >> 3) + c - hv) >> 1;
            o[2 * x] = clamp_i16(v0 << shift);
            o[2 * x + 1] = clamp_i16(v1 << shift);
        }

        // Right boundary (x = width - 1)
        {
            let last = width - 1;
            let a = l[last] as i32;
            let b = l[last - 1] as i32;
            let c = l[last - 2] as i32;
            let hv = h[last] as i32;
            let v0 = (((5 * a + 4 * b - c + 4) >> 3) + hv) >> 1;
            let v1 = (((11 * a - 4 * b + c + 4) >> 3) - hv) >> 1;
            o[2 * last] = clamp_i16(v0 << shift);
            o[2 * last + 1] = clamp_i16(v1 << shift);
        }
    }
}

/// Final progressive horizontal 2-6 synthesis directly into clamped `u16` output
/// cropped to `out_width x out_height`.
#[allow(clippy::too_many_arguments)]
pub fn horiz_synth_to_u16(
    low: &[i16],
    low_stride: usize,
    high: &[i16],
    high_stride: usize,
    out: &mut [u16],
    out_stride: usize,
    out_width: usize,
    out_height: usize,
    band_width: usize,
    max_val: i32,
) {
    if band_width < 3 || out_width == 0 || out_height == 0 {
        return;
    }

    let full_pairs = (out_width / 2).min(band_width);
    let has_odd_tail = (out_width & 1) != 0 && full_pairs < band_width;

    for y in 0..out_height {
        let l = &low[y * low_stride..y * low_stride + band_width];
        let h = &high[y * high_stride..y * high_stride + band_width];
        let o = &mut out[y * out_stride..y * out_stride + out_width];

        // x = 0
        if out_width >= 1 {
            let a = l[0] as i32;
            let b = l[1] as i32;
            let c = l[2] as i32;
            let hv = h[0] as i32;
            let v0 = (((11 * a - 4 * b + c + 4) >> 3) + hv) >> 1;
            o[0] = clamp_u16(v0, max_val);
            if out_width >= 2 {
                let v1 = (((5 * a + 4 * b - c + 4) >> 3) - hv) >> 1;
                o[1] = clamp_u16(v1, max_val);
            }
        }

        // Interior pairs 1 .. min(full_pairs, band_width - 1)
        let interior_end = full_pairs.min(band_width - 1);
        for x in 1..interior_end {
            let d = l[x - 1] as i32 - l[x + 1] as i32;
            let c = l[x] as i32;
            let hv = h[x] as i32;
            let v0 = (((d + 4) >> 3) + c + hv) >> 1;
            let v1 = (((-d + 4) >> 3) + c - hv) >> 1;
            o[2 * x] = clamp_u16(v0, max_val);
            o[2 * x + 1] = clamp_u16(v1, max_val);
        }

        // Right boundary or odd trailing sample
        let last = band_width - 1;
        if full_pairs == band_width {
            let a = l[last] as i32;
            let b = l[last - 1] as i32;
            let c = l[last - 2] as i32;
            let hv = h[last] as i32;
            let v0 = (((5 * a + 4 * b - c + 4) >> 3) + hv) >> 1;
            let v1 = (((11 * a - 4 * b + c + 4) >> 3) - hv) >> 1;
            o[2 * last] = clamp_u16(v0, max_val);
            o[2 * last + 1] = clamp_u16(v1, max_val);
        } else if has_odd_tail && full_pairs > 0 {
            let x = full_pairs;
            let v0 = if x == last {
                let a = l[last] as i32;
                let b = l[last - 1] as i32;
                let c = l[last - 2] as i32;
                (((5 * a + 4 * b - c + 4) >> 3) + h[last] as i32) >> 1
            } else {
                let d = l[x - 1] as i32 - l[x + 1] as i32;
                (((d + 4) >> 3) + l[x] as i32 + h[x] as i32) >> 1
            };
            o[2 * x] = clamp_u16(v0, max_val);
        }
    }
}

/// Final interlaced level-3 vertical Haar synthesis into clamped `u16` output.
#[allow(clippy::too_many_arguments)]
pub fn interlaced_vert_synth_to_u16(
    low: &[i16],
    low_stride: usize,
    high: &[i16],
    high_stride: usize,
    out: &mut [u16],
    out_stride: usize,
    out_width: usize,
    out_height: usize,
    max_val: i32,
) {
    let pairs = out_height / 2;
    for y in 0..pairs {
        let l = &low[y * low_stride..y * low_stride + out_width];
        let h = &high[y * high_stride..y * high_stride + out_width];
        let even_row = &mut out[(2 * y) * out_stride..(2 * y) * out_stride + out_width];
        for x in 0..out_width {
            let even = (l[x] as i32 - h[x] as i32) / 2;
            even_row[x] = clamp_u16(even, max_val);
        }
        let odd_row = &mut out[(2 * y + 1) * out_stride..(2 * y + 1) * out_stride + out_width];
        for x in 0..out_width {
            let odd = (l[x] as i32 + h[x] as i32) / 2;
            odd_row[x] = clamp_u16(odd, max_val);
        }
    }
    if (out_height & 1) != 0 {
        let y = pairs;
        if y * low_stride + out_width <= low.len() && y * high_stride + out_width <= high.len() {
            let l = &low[y * low_stride..y * low_stride + out_width];
            let h = &high[y * high_stride..y * high_stride + out_width];
            let even_row = &mut out[(2 * y) * out_stride..(2 * y) * out_stride + out_width];
            for x in 0..out_width {
                let even = (l[x] as i32 - h[x] as i32) / 2;
                even_row[x] = clamp_u16(even, max_val);
            }
        }
    }
}

/// In-place inverse temporal Haar pass for 3D temporal wavelet frames.
pub fn inverse_temporal_pass(
    low: &mut [i16],
    high: &mut [i16],
    stride: usize,
    width: usize,
    height: usize,
) {
    for y in 0..height {
        let base = y * stride;
        let l = &mut low[base..base + width];
        let h = &mut high[base..base + width];
        for x in 0..width {
            let lv = l[x] as i32;
            let hv = h[x] as i32;
            l[x] = clamp_i16((lv - hv) / 2);
            h[x] = clamp_i16((lv + hv) / 2);
        }
    }
}

/// Reverses the CineForm 12-bit alpha companding curve in place.
pub fn decompand_alpha(plane: &mut [u16]) {
    const DC_OFFSET: i32 = 256;
    const GAIN: i32 = 9400;
    for px in plane.iter_mut() {
        let mut ch = *px as i32 - DC_OFFSET;
        ch <<= 3;
        ch = (ch * GAIN) >> 16;
        *px = clamp_u16(ch, 4095);
    }
}

/// Reconstructs 4 CineForm Bayer sub-channels into a full-resolution RGGB mosaic
/// and demosaics via bilinear interpolation into planar `(G, B, R)` buffers
/// cropped to `disp_w x disp_h`.
#[allow(clippy::too_many_arguments)]
pub fn demosaic_bayer_to_gbr(
    ch0: &[u16],
    ch1: &[u16],
    ch2: &[u16],
    ch3: &[u16],
    sub_w: usize,
    sub_h: usize,
    disp_w: usize,
    disp_h: usize,
    bit_depth: u8,
) -> (Vec<u16>, Vec<u16>, Vec<u16>) {
    let full_w = sub_w * 2;
    let full_h = sub_h * 2;
    let mid = 1i32 << (bit_depth.saturating_sub(1));
    let max_val = (1i32 << bit_depth) - 1;

    // Step 1: reconstruct RGGB Bayer mosaic at full_w x full_h.
    let mut bayer = vec![0u16; full_w * full_h];
    for cy in 0..sub_h {
        let srow = cy * sub_w;
        let row0 = (2 * cy) * full_w;
        let row1 = (2 * cy + 1) * full_w;
        for cx in 0..sub_w {
            let idx = srow + cx;
            let g = ch0[idx] as i32;
            let rg = ch1[idx] as i32;
            let bg = ch2[idx] as i32;
            let gd = ch3[idx] as i32 - mid;

            let r = clamp_u16((rg - mid) * 2 + g, max_val);
            let g1 = clamp_u16(g + gd, max_val);
            let g2 = clamp_u16(g - gd, max_val);
            let b = clamp_u16((bg - mid) * 2 + g, max_val);

            bayer[row0 + 2 * cx] = r;
            bayer[row0 + 2 * cx + 1] = g1;
            bayer[row1 + 2 * cx] = g2;
            bayer[row1 + 2 * cx + 1] = b;
        }
    }

    // Step 2: bilinear RGGB demosaic into G, B, R planes cropped to disp_w x disp_h.
    let out_len = disp_w * disp_h;
    let mut g_out = vec![0u16; out_len];
    let mut b_out = vec![0u16; out_len];
    let mut r_out = vec![0u16; out_len];

    let sample = |x: isize, y: isize| -> i32 {
        let cx = x.clamp(0, full_w as isize - 1) as usize;
        let cy = y.clamp(0, full_h as isize - 1) as usize;
        bayer[cy * full_w + cx] as i32
    };

    for y in 0..disp_h {
        let yi = y as isize;
        let row_base = y * disp_w;
        for x in 0..disp_w {
            let xi = x as isize;
            let (r, g, b) = match (y & 1, x & 1) {
                // R site
                (0, 0) => {
                    let r = sample(xi, yi);
                    let g = (sample(xi - 1, yi)
                        + sample(xi + 1, yi)
                        + sample(xi, yi - 1)
                        + sample(xi, yi + 1)
                        + 2)
                        >> 2;
                    let b = (sample(xi - 1, yi - 1)
                        + sample(xi + 1, yi - 1)
                        + sample(xi - 1, yi + 1)
                        + sample(xi + 1, yi + 1)
                        + 2)
                        >> 2;
                    (r, g, b)
                }
                // G1 site (on R row)
                (0, 1) => {
                    let g = sample(xi, yi);
                    let r = (sample(xi - 1, yi) + sample(xi + 1, yi) + 1) >> 1;
                    let b = (sample(xi, yi - 1) + sample(xi, yi + 1) + 1) >> 1;
                    (r, g, b)
                }
                // G2 site (on B row)
                (1, 0) => {
                    let g = sample(xi, yi);
                    let r = (sample(xi, yi - 1) + sample(xi, yi + 1) + 1) >> 1;
                    let b = (sample(xi - 1, yi) + sample(xi + 1, yi) + 1) >> 1;
                    (r, g, b)
                }
                // B site
                _ => {
                    let b = sample(xi, yi);
                    let g = (sample(xi - 1, yi)
                        + sample(xi + 1, yi)
                        + sample(xi, yi - 1)
                        + sample(xi, yi + 1)
                        + 2)
                        >> 2;
                    let r = (sample(xi - 1, yi - 1)
                        + sample(xi + 1, yi - 1)
                        + sample(xi - 1, yi + 1)
                        + sample(xi + 1, yi + 1)
                        + 2)
                        >> 2;
                    (r, g, b)
                }
            };
            let dst = row_base + x;
            g_out[dst] = clamp_u16(g, max_val);
            b_out[dst] = clamp_u16(b, max_val);
            r_out[dst] = clamp_u16(r, max_val);
        }
    }

    (g_out, b_out, r_out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dc_only_wavelet_reconstructs_constant_signal() {
        // A constant lowpass signal of 4*C (after level gain) with zero highpass
        // must reconstruct C everywhere after vertical + horizontal synthesis.
        let w = 8usize;
        let h = 6usize;
        let dc = 512i16;
        let low = vec![dc * 4; w * h];
        let zero = vec![0i16; w * h];
        let mut tmp_l = vec![0i16; w * (2 * h)];
        let mut tmp_h = vec![0i16; w * (2 * h)];
        vert_synth(&low, w, &zero, w, &mut tmp_l, w, w, h);
        vert_synth(&zero, w, &zero, w, &mut tmp_h, w, w, h);
        let mut out = vec![0u16; (2 * w) * (2 * h)];
        horiz_synth_to_u16(&tmp_l, w, &tmp_h, w, &mut out, 2 * w, 2 * w, 2 * h, w, 1023);
        assert!(out.iter().all(|&v| v == dc as u16));
    }

    #[test]
    fn horiz_synth_crops_odd_width_cleanly() {
        let bw = 5usize; // full synthesized width = 10
        let out_w = 7usize; // odd cropped width
        let out_h = 3usize;
        let low = vec![400i16; bw * out_h];
        let high = vec![0i16; bw * out_h];
        let mut out = vec![0u16; out_w * out_h];
        horiz_synth_to_u16(&low, bw, &high, bw, &mut out, out_w, out_w, out_h, bw, 1023);
        assert!(out.iter().all(|&v| v == 200));
    }
}
