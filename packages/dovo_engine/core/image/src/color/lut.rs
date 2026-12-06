//! Lookup tables: a grid of output colours over the input colours, interpolated between grid
//! points (linearly for one input, tetrahedrally for three, and for four linearly along the
//! first between two tetrahedral lookups in the other three, as CMYK tables are). Colour
//! conversions use them as precomputed device links; looks come as `.cube` files (3D tables,
//! or a 1D table per channel).

use dovo_base::pixels::{Limits, Picture, PictureRef, Sample};

use crate::raster::{OpError, Packed, PackedMut, is_rgb, new_like, packed, packed_mut};

/// A table of `outputs` values (0..1) at `size` points along each of `inputs` inputs, the first
/// input varying slowest.
#[derive(Clone, Debug, PartialEq)]
pub struct Grid {
    pub inputs: usize,
    pub outputs: usize,
    pub size: usize,
    pub data: Vec<f32>,
}

impl Grid {
    /// A grid filled by `f` (inputs 0..1 to outputs), or None for other than 1, 3 or 4 inputs,
    /// fewer than 2 points, or more than 2^24 values.
    pub fn build(inputs: usize, outputs: usize, size: usize, mut f: impl FnMut(&[f64], &mut [f64])) -> Option<Grid> {
        if !matches!(inputs, 1 | 3 | 4) || size < 2 || !(1..=15).contains(&outputs) {
            return None;
        }
        let n = size.checked_pow(inputs as u32)?;
        if n.checked_mul(outputs)? > 1 << 24 {
            return None;
        }
        let mut data = Vec::with_capacity(n * outputs);
        let (mut x, mut y) = ([0f64; 4], [0f64; 15]);
        for i in 0..n {
            let mut idx = i;
            for k in (0..inputs).rev() {
                x[k] = (idx % size) as f64 / (size - 1) as f64;
                idx /= size;
            }
            f(&x[..inputs], &mut y[..outputs]);
            data.extend(y[..outputs].iter().map(|&v| v as f32));
        }
        Some(Grid { inputs, outputs, size, data })
    }

    /// The outputs at `x` (each 0..1, clamped).
    #[inline]
    pub fn eval(&self, x: &[f32], out: &mut [f32]) {
        let (s, o) = (self.size, self.outputs);
        let pos = |v: f32| {
            let p = v.clamp(0.0, 1.0) * (s - 1) as f32;
            let i = (p as usize).min(s - 2);
            (i, p - i as f32)
        };
        match self.inputs {
            1 => {
                let (i, f) = pos(x[0]);
                for (c, out) in out.iter_mut().enumerate().take(o) {
                    let (a, b) = (self.data[i * o + c], self.data[(i + 1) * o + c]);
                    *out = a + (b - a) * f;
                }
            }
            3 => {
                let p = [pos(x[0]), pos(x[1]), pos(x[2])];
                self.tetra(0, p, out);
            }
            _ => {
                let (i, f) = pos(x[0]);
                let p = [pos(x[1]), pos(x[2]), pos(x[3])];
                let base = i * s * s * s * o;
                self.tetra(base, p, out);
                if f > 0.0 {
                    let mut hi = [0f32; 15];
                    self.tetra(base + s * s * s * o, p, &mut hi);
                    for c in 0..o {
                        out[c] += (hi[c] - out[c]) * f;
                    }
                }
            }
        }
    }

    #[inline(always)]
    fn tetra(&self, base: usize, p: [(usize, f32); 3], out: &mut [f32]) {
        let (s, o) = (self.size, self.outputs);
        let (sx, sy, sz) = (s * s * o, s * o, o);
        let b = base + p[0].0 * sx + p[1].0 * sy + p[2].0 * sz;
        let (rx, ry, rz) = (p[0].1, p[1].1, p[2].1);
        let d = &self.data;
        // The tetrahedron holding the point: its corners from (0,0,0) to (1,1,1) along the
        // inputs in falling order of their fractions.
        let (o1, o2, w1, w2, w3) = if rx >= ry {
            if ry >= rz {
                (sx, sx + sy, rx - ry, ry - rz, rz)
            } else if rx >= rz {
                (sx, sx + sz, rx - rz, rz - ry, ry)
            } else {
                (sz, sx + sz, rz - rx, rx - ry, ry)
            }
        } else if rx >= rz {
            (sy, sx + sy, ry - rx, rx - rz, rz)
        } else if ry >= rz {
            (sy, sy + sz, ry - rz, rz - rx, rx)
        } else {
            (sz, sy + sz, rz - ry, ry - rx, rx)
        };
        let w0 = 1.0 - w1 - w2 - w3;
        let o3 = sx + sy + sz;
        for c in 0..o {
            out[c] = w0 * d[b + c] + w1 * d[b + o1 + c] + w2 * d[b + o2 + c] + w3 * d[b + o3 + c];
        }
    }
}

/// A look: a `.cube` file's table.
#[derive(Clone, Debug, PartialEq)]
pub struct Cube {
    pub table: Table,
    /// The inputs the table's first and last points stand for, per channel (`DOMAIN_MIN` and
    /// `DOMAIN_MAX`; 0 and 1 by default). Inputs outside take the nearest end.
    pub domain: [[f32; 3]; 2],
}

/// A look's table.
#[derive(Clone, Debug, PartialEq)]
pub enum Table {
    /// RGB in, RGB out.
    Grid(Grid),
    /// One curve per channel, `size` points each: `data[i * 3 + c]`.
    Curves { size: usize, data: Vec<f32> },
}

impl Cube {
    /// Reads a `.cube` file (the common look format: `LUT_3D_SIZE` or `LUT_1D_SIZE`, optional
    /// `DOMAIN_MIN`/`DOMAIN_MAX`, then rows of three numbers with red changing fastest).
    pub fn parse(text: &str) -> Result<Cube, OpError> {
        let bad = OpError::Invalid("look file");
        let (mut size3, mut size1) = (None, None);
        let (mut lo, mut hi) = ([0f32; 3], [1f32; 3]);
        let mut rows: Vec<[f32; 3]> = Vec::new();
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let mut parts = line.split_whitespace();
            let first = parts.next().unwrap_or("");
            let nums = |parts: std::str::SplitWhitespace<'_>| -> Result<[f32; 3], OpError> {
                let v: Vec<f32> = parts.map(|p| p.parse::<f32>().map_err(|_| bad)).collect::<Result<_, _>>()?;
                <[f32; 3]>::try_from(v).map_err(|_| bad).and_then(|v| if v.iter().all(|x| x.is_finite()) { Ok(v) } else { Err(bad) })
            };
            match first {
                "TITLE" => {}
                "LUT_3D_SIZE" => size3 = Some(parts.next().and_then(|v| v.parse::<usize>().ok()).filter(|&n| (2..=256).contains(&n)).ok_or(bad)?),
                "LUT_1D_SIZE" => size1 = Some(parts.next().and_then(|v| v.parse::<usize>().ok()).filter(|&n| (2..=65536).contains(&n)).ok_or(bad)?),
                "DOMAIN_MIN" => lo = nums(parts)?,
                "DOMAIN_MAX" => hi = nums(parts)?,
                _ if first.starts_with(|c: char| c.is_ascii_digit() || c == '-' || c == '.') => {
                    let v = nums(line.split_whitespace())?;
                    if rows.len() >= 1 << 24 {
                        return Err(bad);
                    }
                    rows.push(v);
                }
                _ if first.starts_with("LUT_") || first.chars().all(|c| c.is_ascii_uppercase() || c == '_') => {}
                _ => return Err(bad),
            }
        }
        if (0..3).any(|c| lo[c] >= hi[c]) {
            return Err(bad);
        }
        let table = match (size3, size1) {
            (Some(n), None) if rows.len() == n * n * n => {
                // Our grids vary the first input slowest; the file varies red fastest.
                let mut data = vec![0f32; n * n * n * 3];
                for (i, v) in rows.iter().enumerate() {
                    let (r, g, b) = (i % n, (i / n) % n, i / (n * n));
                    data[((r * n + g) * n + b) * 3..][..3].copy_from_slice(v);
                }
                Table::Grid(Grid { inputs: 3, outputs: 3, size: n, data })
            }
            (None, Some(n)) if rows.len() == n => Table::Curves { size: n, data: rows.concat() },
            _ => return Err(bad),
        };
        Ok(Cube { table, domain: [lo, hi] })
    }

    fn eval(&self, x: [f32; 3]) -> [f32; 3] {
        let [lo, hi] = self.domain;
        let x: [f32; 3] = std::array::from_fn(|c| (x[c] - lo[c]) / (hi[c] - lo[c]));
        match &self.table {
            Table::Grid(g) => {
                let mut o = [0f32; 3];
                g.eval(&x, &mut o);
                o
            }
            Table::Curves { size, data } => std::array::from_fn(|c| {
                let p = x[c].clamp(0.0, 1.0) * (size - 1) as f32;
                let i = (p as usize).min(size - 2);
                let f = p - i as f32;
                data[i * 3 + c] + (data[(i + 1) * 3 + c] - data[i * 3 + c]) * f
            }),
        }
    }

    /// Applies the look to an RGB picture (alpha kept), on the encoded values as they are.
    pub fn apply(&self, src: &PictureRef<'_>, limits: &Limits) -> Result<Picture, OpError> {
        if !is_rgb(src.format.layout) {
            return Err(OpError::Layout("looks apply to RGB pictures"));
        }
        let mut out = new_like(src.width, src.height, src.format, limits)?;
        let bgr = matches!(src.format.layout, dovo_base::pixels::Layout::Bgr | dovo_base::pixels::Layout::Bgra);
        let ch = src.format.layout.channels();
        let max = src.format.max_value() as f32;
        fn run<T: Sample>(cube: &Cube, s: &dovo_base::pixels::PlaneRef<'_, T>, d: dovo_base::pixels::PlaneMut<'_, T>, ch: usize, bgr: bool, max: f32) {
            let stride = d.stride;
            let w = s.width / ch;
            let pixels = w * s.height;
            dovo_base::threads::rows_mut(d.data, stride, s.height, pixels, |y, row| {
                for (o, i) in row[..w * ch].chunks_exact_mut(ch).zip(s.row(y).chunks_exact(ch)) {
                    let (r, b) = if bgr { (2, 0) } else { (0, 2) };
                    let v = cube.eval([i[r].to_f32() / max, i[1].to_f32() / max, i[b].to_f32() / max]);
                    o[r] = T::from_f32(v[0] * max, max);
                    o[1] = T::from_f32(v[1] * max, max);
                    o[b] = T::from_f32(v[2] * max, max);
                    if ch == 4 {
                        o[3] = i[3];
                    }
                }
            });
        }
        match (packed(src)?, packed_mut(&mut out)?) {
            (Packed::U8(s), PackedMut::U8(d)) => run(self, &s, d, ch, bgr, max),
            (Packed::U16(s), PackedMut::U16(d)) => run(self, &s, d, ch, bgr, max),
            _ => unreachable!("same format"),
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grids_reproduce_linear_maps() {
        let f = |x: &[f64], y: &mut [f64]| {
            let s: f64 = x.iter().enumerate().map(|(k, v)| v * (k + 1) as f64).sum::<f64>() / 10.0;
            y[0] = s;
            y[1] = 1.0 - x[0];
        };
        for inputs in [1, 3, 4] {
            let g = Grid::build(inputs, 2, 5, f).unwrap();
            let x: Vec<f32> = (0..inputs).map(|k| 0.11 + 0.21 * k as f32).collect();
            let mut out = [0f32; 2];
            g.eval(&x, &mut out);
            let mut want = [0f64; 2];
            f(&x.iter().map(|&v| v as f64).collect::<Vec<_>>(), &mut want);
            assert!((out[0] as f64 - want[0]).abs() < 1e-6 && (out[1] as f64 - want[1]).abs() < 1e-6, "{inputs}");
        }
    }

    #[test]
    fn cube_files_read_and_apply() {
        // A 2-point table that swaps red and blue.
        let mut text = String::from("TITLE \"swap\"\nLUT_3D_SIZE 2\n");
        for i in 0..8 {
            let (r, g, b) = (i & 1, (i >> 1) & 1, i >> 2);
            text += &format!("{b} {g} {r}\n");
        }
        let cube = Cube::parse(&text).unwrap();
        let p = Picture::from_u8(2, 1, dovo_base::pixels::Format::new(dovo_base::pixels::Layout::Rgba, 8), vec![200, 10, 30, 99, 0, 0, 255, 7]).unwrap();
        let o = cube.apply(&p.view(), &Limits::DEFAULT).unwrap();
        assert_eq!(o.plane_u8(0).unwrap().row(0), &[30, 10, 200, 99, 255, 0, 0, 7]);
        assert!(Cube::parse("LUT_3D_SIZE 2\n0 0 0\n").is_err());
        assert!(matches!(Cube::parse("LUT_1D_SIZE 2\n0 0 0\n1 0.5 1\n").unwrap().table, Table::Curves { size: 2, .. }));
        // A domain of 0..2 for red: the table's last point stands for 2.
        let half = Cube::parse("DOMAIN_MIN 0 0 0\nDOMAIN_MAX 2 1 1\nLUT_1D_SIZE 2\n0 0 0\n1 1 1\n").unwrap();
        let o = half.apply(&p.view(), &Limits::DEFAULT).unwrap();
        assert_eq!(o.plane_u8(0).unwrap().row(0), &[100, 10, 30, 99, 0, 0, 255, 7]);
        assert!(Cube::parse("DOMAIN_MIN 0 1 0\nDOMAIN_MAX 1 1 1\nLUT_1D_SIZE 2\n0 0 0\n1 1 1\n").is_err());
    }
}
