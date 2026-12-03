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
/// stride `out_stride`). Requires `height >= 3`, or `height >= 4` with `bottom_up`.
///
/// With `bottom_up` the bottom border filter reads the three lowpass rows above the last one
/// instead of the last three, as the original decoder does for the unscaled coarsest band of a
/// two-frame group and for the band its temporal highpass is rebuilt from.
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
    bottom_up: bool,
) {
    let lift = usize::from(bottom_up);
    if width == 0 || height < 3 + lift {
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
        let ly = y - lift;
        let lc = &low[ly * low_stride..ly * low_stride + width];
        let lp1 = &low[(ly - 1) * low_stride..(ly - 1) * low_stride + width];
        let lp2 = &low[(ly - 2) * low_stride..(ly - 2) * low_stride + width];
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

/// The last step of a horizontal inverse filter: the filter sum is halved for an unscaled band, and
/// for a band the encoder prescaled the halving and the undoing of the prescale are one step, so the
/// sum's lowest bit is kept.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Descale {
    Half,
    Keep,
    Double,
}

#[inline(always)]
fn descale(sum: i32, how: Descale) -> i32 {
    match how {
        Descale::Half => sum >> 1,
        Descale::Keep => sum,
        Descale::Double => sum << 1,
    }
}

/// Horizontal 2-6 inverse wavelet synthesis that also undoes the band's prescaling.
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
    how: Descale,
) {
    if width < 3 || height == 0 {
        return;
    }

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
            o[0] = clamp_i16(descale(((11 * a - 4 * b + c + 4) >> 3) + hv, how));
            o[1] = clamp_i16(descale(((5 * a + 4 * b - c + 4) >> 3) - hv, how));
        }

        // Interior samples (1..width - 1)
        for x in 1..width - 1 {
            let d = l[x - 1] as i32 - l[x + 1] as i32;
            let c = l[x] as i32;
            let hv = h[x] as i32;
            o[2 * x] = clamp_i16(descale(((d + 4) >> 3) + c + hv, how));
            o[2 * x + 1] = clamp_i16(descale(((-d + 4) >> 3) + c - hv, how));
        }

        // Right boundary (x = width - 1)
        {
            let last = width - 1;
            let a = l[last] as i32;
            let b = l[last - 1] as i32;
            let c = l[last - 2] as i32;
            let hv = h[last] as i32;
            o[2 * last] = clamp_i16(descale(((5 * a + 4 * b - c + 4) >> 3) + hv, how));
            o[2 * last + 1] = clamp_i16(descale(((11 * a - 4 * b + c + 4) >> 3) - hv, how));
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

/// In-place inverse temporal Haar pass of a two-frame group: `low` becomes the first frame's
/// band, `(low - high) >> 1`, and `high` the second's, `(low + high) >> 1`.
///
/// The original decoder forms the sum and difference with 16-bit saturation in whole blocks of 40
/// columns and in plain integers for the rest of the row; this does the same.
pub fn inverse_temporal_pass(
    low: &mut [i16],
    high: &mut [i16],
    stride: usize,
    width: usize,
    height: usize,
) {
    let blocks = width - width % 40;
    for y in 0..height {
        let base = y * stride;
        let l = &mut low[base..base + width];
        let h = &mut high[base..base + width];
        for x in 0..width {
            let (lv, hv) = (l[x], h[x]);
            if x < blocks {
                l[x] = lv.saturating_sub(hv) >> 1;
                h[x] = lv.saturating_add(hv) >> 1;
            } else {
                l[x] = ((i32::from(lv) - i32::from(hv)) >> 1) as i16;
                h[x] = ((i32::from(lv) + i32::from(hv)) >> 1) as i16;
            }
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

/// Rebuilds the R G / G B mosaic (`2*sub_w` x `2*sub_h`) from the four coded Bayer channels:
/// the green average, red and blue as differences from it, and the difference of the two greens,
/// the three differences centred on the mid-level.
///
/// The channels hold `bit_depth`-bit samples, with `1 << bit_depth` standing for any value above
/// the range. The sums are formed on 16-bit samples (shifted up to 16 bits, a value above the range
/// saturating at 0xFFFF) and the result shifted back down, as the original decoder does.
pub fn bayer_mosaic(channels: &[Vec<u16>], sub_w: usize, sub_h: usize, bit_depth: u8) -> Vec<u16> {
    let shift = 16 - u32::from(bit_depth);
    let wide = |v: u16| (i32::from(v) << shift).min(0xFFFF);
    let narrow = |v: i32| (v.clamp(0, 0xFFFF) >> shift) as u16;
    const MID: i32 = 1 << 15;
    let full_w = sub_w * 2;
    let mut bayer = vec![0u16; full_w * sub_h * 2];
    for cy in 0..sub_h {
        let srow = cy * sub_w;
        let row0 = (2 * cy) * full_w;
        let row1 = (2 * cy + 1) * full_w;
        for cx in 0..sub_w {
            let idx = srow + cx;
            let g = wide(channels[0][idx]);
            let rg = wide(channels[1][idx]);
            let bg = wide(channels[2][idx]);
            let gd = wide(channels[3][idx]) - MID;
            bayer[row0 + 2 * cx] = narrow(((rg - MID) << 1) + g);
            bayer[row0 + 2 * cx + 1] = narrow(g + gd);
            bayer[row1 + 2 * cx] = narrow(g - gd);
            bayer[row1 + 2 * cx + 1] = narrow(((bg - MID) << 1) + g);
        }
    }
    bayer
}

/// Bilinear demosaic of an R G / G B `mosaic` (`full_w` x `full_h`) into planar `(G, B, R)`
/// cropped to `disp_w` x `disp_h`.
pub fn demosaic_rggb(
    bayer: &[u16],
    full_w: usize,
    full_h: usize,
    disp_w: usize,
    disp_h: usize,
    bit_depth: u8,
) -> (Vec<u16>, Vec<u16>, Vec<u16>) {
    let max_val = (1i32 << bit_depth) - 1;

    // Bilinear interpolation of the two missing components at each site.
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
        vert_synth(&low, w, &zero, w, &mut tmp_l, w, w, h, false);
        vert_synth(&zero, w, &zero, w, &mut tmp_h, w, w, h, false);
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

    #[test]
    fn prescaled_bands_keep_the_lowest_bit_of_the_sum() {
        // Constant lowpass 7 and highpass 0: each filter sum is 7.
        let low = vec![7i16; 4];
        let high = vec![0i16; 4];
        let mut out = vec![0i16; 8];
        horiz_synth(&low, 4, &high, 4, &mut out, 8, 4, 1, Descale::Half);
        assert!(out.iter().all(|&v| v == 3));
        horiz_synth(&low, 4, &high, 4, &mut out, 8, 4, 1, Descale::Keep);
        assert!(out.iter().all(|&v| v == 7));
        // Not (7 >> 1) << 2 = 12.
        horiz_synth(&low, 4, &high, 4, &mut out, 8, 4, 1, Descale::Double);
        assert!(out.iter().all(|&v| v == 14));
    }

    #[test]
    fn bottom_up_border_filter_reads_the_rows_above() {
        // Lowpass rows 0..5 hold 0, 8, 16, 24, 32, 40; highpass 0.
        let w = 2;
        let h = 6;
        let low: Vec<i16> = (0..h).flat_map(|y| [8 * y as i16; 2]).collect();
        let high = vec![0i16; w * h];
        let mut normal = vec![0i16; w * 2 * h];
        let mut lifted = vec![0i16; w * 2 * h];
        vert_synth(&low, w, &high, w, &mut normal, w, w, h, false);
        vert_synth(&low, w, &high, w, &mut lifted, w, w, h, true);
        assert_eq!(normal[..w * 10], lifted[..w * 10]);
        // Rows 5, 4, 3: (5*40 + 4*32 - 24 + 4) >> 3 = 38, halved 19; (11*40 - 4*32 + 24 + 4) >> 3
        // = 42, halved 21. Rows 4, 3, 2 give 15 and 17.
        assert_eq!((normal[w * 10], normal[w * 11]), (19, 21));
        assert_eq!((lifted[w * 10], lifted[w * 11]), (15, 17));
    }

    #[test]
    fn temporal_pass_rounds_down_and_saturates_in_whole_blocks() {
        let width = 41;
        let mut low = vec![0i16; width];
        let mut high = vec![0i16; width];
        low[0] = -3;
        low[1] = 30000;
        high[1] = 10000;
        low[40] = 30000;
        high[40] = 10000;
        inverse_temporal_pass(&mut low, &mut high, width, width, 1);
        // Floor, not truncation: -3 >> 1 = -2 for both frames.
        assert_eq!((low[0], high[0]), (-2, -2));
        // The first 40 columns saturate the sum before halving; the rest do not.
        assert_eq!((low[1], high[1]), (10000, 16383));
        assert_eq!((low[40], high[40]), (10000, 20000));
    }

    #[test]
    fn bayer_mosaic_sums_channels_on_16_bits() {
        // Channels: green average, red and blue differences, green difference (12-bit, mid 2048);
        // 4096 marks a channel above the range, which saturates at 0xFFFF on 16 bits.
        let quad = |g: u16, rg: u16, bg: u16, gd: u16| {
            bayer_mosaic(&[vec![g], vec![rg], vec![bg], vec![gd]], 1, 1, 12)
        };
        assert_eq!(quad(1000, 2148, 1948, 2058), [1200, 1010, 990, 800]);
        // A saturated green difference: 3000 * 16 - (0xFFFF - 0x8000) = 15233, 952 on 12 bits
        // (a 12-bit clamp first would give 953).
        assert_eq!(quad(3000, 2048, 2048, 4096)[2], 952);
        // Sums above the range clamp to the top.
        assert_eq!(quad(4096, 3000, 2048, 2048), [4095, 4095, 4095, 4095]);
    }
}
