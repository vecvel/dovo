//! `gvar`: per-glyph point deltas for TrueType outlines (tuple variation store), with the
//! inferred deltas of untouched points.

use crate::error::{Error, Result};
use crate::parse::{Reader, i16_at, slice, tail, u16_at, u32_at};

#[derive(Clone, Debug)]
pub struct Gvar<'a> {
    axis_count: usize,
    shared: &'a [u8],
    shared_count: usize,
    glyph_count: usize,
    long_offsets: bool,
    offsets: &'a [u8],
    data: &'a [u8],
}

/// Most tuples one glyph may carry (the format allows 4095).
const MAX_TUPLES: usize = 4095;

impl<'a> Gvar<'a> {
    pub fn parse(data: &'a [u8], axis_count: usize) -> Result<Gvar<'a>> {
        let mut r = Reader::new(data);
        if r.u16()? != 1 {
            return Err(Error::Malformed("gvar version"));
        }
        r.skip(2)?;
        let axes = r.u16()? as usize;
        if axes != axis_count {
            return Err(Error::Malformed("gvar axis count"));
        }
        let shared_count = r.u16()? as usize;
        let shared_at = r.u32()? as usize;
        let glyph_count = r.u16()? as usize;
        let flags = r.u16()?;
        let data_at = r.u32()? as usize;
        let long_offsets = flags & 1 != 0;
        let offsets = r.bytes((glyph_count + 1) * if long_offsets { 4 } else { 2 })?;
        let shared = slice(data, shared_at, shared_count * axis_count * 2)?;
        Ok(Gvar { axis_count, shared, shared_count, glyph_count, long_offsets, offsets, data: tail(data, data_at)? })
    }

    fn glyph_data(&self, glyph: u16) -> Option<&'a [u8]> {
        let g = glyph as usize;
        if g >= self.glyph_count {
            return None;
        }
        let (a, b) = if self.long_offsets {
            (u32_at(self.offsets, g * 4).ok()? as usize, u32_at(self.offsets, g * 4 + 4).ok()? as usize)
        } else {
            (u16_at(self.offsets, g * 2).ok()? as usize * 2, u16_at(self.offsets, g * 2 + 2).ok()? as usize * 2)
        };
        if b <= a {
            return None;
        }
        self.data.get(a..b)
    }

    /// Adds the glyph's deltas at `coords` to `deltas` (one (x, y) per point, phantom points
    /// included). `points` are the unvaried coordinates, `ends` the last point of each contour,
    /// both needed to infer the deltas of points a tuple leaves out (composite glyphs pass no
    /// contours: their "points" are component offsets, which are never inferred).
    pub fn apply(
        &self,
        glyph: u16,
        coords: &[i16],
        points: &[(f32, f32)],
        ends: &[usize],
        deltas: &mut [(f32, f32)],
    ) -> Result<()> {
        if coords.iter().all(|&c| c == 0) {
            return Ok(());
        }
        let Some(data) = self.glyph_data(glyph) else { return Ok(()) };
        let n = points.len();
        let mut r = Reader::new(data);
        let count_word = r.u16()?;
        let shared_points = count_word & 0x8000 != 0;
        let tuples = (count_word & 0x0FFF) as usize;
        if tuples > MAX_TUPLES {
            return Err(Error::Limit("gvar tuples"));
        }
        let serialized_at = r.u16()? as usize;
        let mut serial = Reader::at(data, serialized_at)?;
        let shared_list = if shared_points { Some(read_points(&mut serial, n)?) } else { None };
        // Summed in double precision so the rounding that follows sees the exact value.
        let mut sum = vec![(0f64, 0f64); n];
        let mut tuple_deltas = vec![(0f64, 0f64); n];
        let mut touched = vec![false; n];
        for _ in 0..tuples {
            let size = r.u16()? as usize;
            let index = r.u16()?;
            let mut peak = [0i16; 64];
            let axes = self.axis_count.min(64);
            if index & 0x8000 != 0 {
                for p in peak.iter_mut().take(axes) {
                    *p = r.i16()?;
                }
            } else {
                let i = (index & 0x0FFF) as usize;
                if i >= self.shared_count {
                    return Err(Error::Malformed("gvar shared tuple index"));
                }
                for (a, p) in peak.iter_mut().take(axes).enumerate() {
                    *p = i16_at(self.shared, (i * self.axis_count + a) * 2)?;
                }
            }
            let mut start = [0i16; 64];
            let mut end = [0i16; 64];
            if index & 0x4000 != 0 {
                for s in start.iter_mut().take(axes) {
                    *s = r.i16()?;
                }
                for e in end.iter_mut().take(axes) {
                    *e = r.i16()?;
                }
            } else {
                for a in 0..axes {
                    start[a] = peak[a].min(0);
                    end[a] = peak[a].max(0);
                }
            }
            let body = serial.bytes(size)?;
            let scalar = super::region_scalar((0..axes).map(|a| (start[a], peak[a], end[a])), coords);
            if scalar == 0.0 {
                continue;
            }
            let mut b = Reader::new(body);
            let private;
            // An empty list means every point (and a tuple with neither its own nor shared
            // point numbers covers every point too).
            let list: &[u16] = if index & 0x2000 != 0 {
                private = read_points(&mut b, n)?;
                &private
            } else {
                shared_list.as_deref().unwrap_or(&[])
            };
            match list {
                [] => {
                    let xs = read_deltas(&mut b, n)?;
                    let ys = read_deltas(&mut b, n)?;
                    for i in 0..n {
                        sum[i].0 += xs[i] as f64 * scalar;
                        sum[i].1 += ys[i] as f64 * scalar;
                    }
                }
                list => {
                    let xs = read_deltas(&mut b, list.len())?;
                    let ys = read_deltas(&mut b, list.len())?;
                    tuple_deltas.iter_mut().for_each(|d| *d = (0.0, 0.0));
                    touched.iter_mut().for_each(|t| *t = false);
                    for (k, &p) in list.iter().enumerate() {
                        let p = p as usize;
                        if p < n {
                            tuple_deltas[p] = (xs[k] as f64, ys[k] as f64);
                            touched[p] = true;
                        }
                    }
                    infer_untouched(points, ends, &touched, &mut tuple_deltas);
                    for i in 0..n {
                        sum[i].0 += tuple_deltas[i].0 * scalar;
                        sum[i].1 += tuple_deltas[i].1 * scalar;
                    }
                }
            }
        }
        for (d, s) in deltas.iter_mut().zip(&sum) {
            d.0 += s.0 as f32;
            d.1 += s.1 as f32;
        }
        Ok(())
    }
}

/// Packed point numbers: an empty list means every point.
fn read_points(r: &mut Reader, max: usize) -> Result<Vec<u16>> {
    let first = r.u8()? as usize;
    let count = if first & 0x80 != 0 { ((first & 0x7F) << 8) | r.u8()? as usize } else { first };
    if count == 0 {
        return Ok(Vec::new());
    }
    if count > max.max(1) * 2 + 65536 {
        return Err(Error::Limit("gvar point count"));
    }
    let mut out = Vec::with_capacity(count.min(max + 4));
    let mut last = 0u16;
    while out.len() < count {
        let control = r.u8()?;
        let run = (control & 0x7F) as usize + 1;
        for _ in 0..run.min(count - out.len()) {
            let d = if control & 0x80 != 0 { r.u16()? } else { r.u8()? as u16 };
            last = last.wrapping_add(d);
            out.push(last);
        }
    }
    Ok(out)
}

/// `count` packed deltas.
fn read_deltas(r: &mut Reader, count: usize) -> Result<Vec<i32>> {
    let mut out = Vec::with_capacity(count);
    while out.len() < count {
        let control = r.u8()?;
        let run = ((control & 0x3F) as usize + 1).min(count - out.len());
        match control & 0xC0 {
            0x80 => out.extend(std::iter::repeat_n(0, run)),
            0x40 => {
                for _ in 0..run {
                    out.push(r.i16()? as i32);
                }
            }
            0xC0 => {
                for _ in 0..run {
                    out.push(r.i32()?);
                }
            }
            _ => {
                for _ in 0..run {
                    out.push(r.i8()? as i32);
                }
            }
        }
    }
    Ok(out)
}

/// Infers deltas for points a tuple didn't reference, contour by contour, from the nearest
/// referenced points before and after them (interpolated between them, or the nearer one's delta
/// outside their range); a contour with no referenced point gets none.
fn infer_untouched(points: &[(f32, f32)], ends: &[usize], touched: &[bool], deltas: &mut [(f64, f64)]) {
    let mut start = 0usize;
    for &end in ends {
        if end >= points.len() || end < start {
            break;
        }
        let idx: Vec<usize> = (start..=end).filter(|&i| touched[i]).collect();
        if idx.len() == 1 {
            let d = deltas[idx[0]];
            deltas[start..=end].fill(d);
        } else if idx.len() > 1 {
            for (k, &p1) in idx.iter().enumerate() {
                let p2 = idx[(k + 1) % idx.len()];
                // Untouched points strictly between p1 and p2, wrapping around the contour.
                let mut i = if p1 == end { start } else { p1 + 1 };
                while i != p2 {
                    deltas[i] = (
                        infer(points[i].0 as f64, points[p1].0 as f64, points[p2].0 as f64, deltas[p1].0, deltas[p2].0),
                        infer(points[i].1 as f64, points[p1].1 as f64, points[p2].1 as f64, deltas[p1].1, deltas[p2].1),
                    );
                    i = if i == end { start } else { i + 1 };
                }
            }
        }
        start = end + 1;
    }
}

fn infer(c: f64, c1: f64, c2: f64, d1: f64, d2: f64) -> f64 {
    if c1 == c2 {
        return if d1 == d2 { d1 } else { 0.0 };
    }
    let (lo_c, lo_d, hi_c, hi_d) = if c1 < c2 { (c1, d1, c2, d2) } else { (c2, d2, c1, d1) };
    if c <= lo_c {
        lo_d
    } else if c >= hi_c {
        hi_d
    } else {
        lo_d + (c - lo_c) / (hi_c - lo_c) * (hi_d - lo_d)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packed_points_and_deltas() {
        // 3 points: run of 3 bytes 1, 2, 3 → points 1, 3, 6.
        let d = [3u8, 2, 1, 2, 3];
        assert_eq!(read_points(&mut Reader::new(&d), 10).unwrap(), vec![1, 3, 6]);
        // Deltas: 2 zeros, then 2 words (-1, 300), then 1 byte (5).
        let d = [0x81u8, 0x41, 0xFF, 0xFF, 0x01, 0x2C, 0x00, 5];
        assert_eq!(read_deltas(&mut Reader::new(&d), 5).unwrap(), vec![0, 0, -1, 300, 5]);
    }

    #[test]
    fn infers_between_and_outside() {
        let points = [(0.0, 0.0), (5.0, 0.0), (10.0, 0.0), (20.0, 0.0)];
        let touched = [true, false, true, false];
        let mut d = [(0.0, 0.0), (9.0, 9.0), (10.0, 0.0), (9.0, 9.0)];
        infer_untouched(&points, &[3], &touched, &mut d);
        assert_eq!(d[1].0, 5.0);
        assert_eq!(d[3].0, 10.0); // beyond the higher reference: its delta
        assert_eq!(d[1].1, 0.0);
    }
}
