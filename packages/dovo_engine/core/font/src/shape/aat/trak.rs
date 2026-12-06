//! `trak`, the tracking table (TrueType Reference Manual, chapter 6): space added after every
//! grapheme, by track and point size. Shaping uses the normal track (0): between the two tracks
//! around it and between the two sizes around the run's size, interpolated linearly; outside the
//! sizes listed, the nearest one.

use super::super::layout::{i16_, u16_, u32_};

/// The horizontal tracking data of a `trak` table.
#[derive(Clone, Copy, Debug)]
pub(in crate::shape) struct Trak<'a> {
    /// The table (offsets count from its start).
    data: &'a [u8],
    /// Where the horizontal track data starts (0: none).
    horizontal: usize,
}

/// Fixed 16.16 to float.
fn fixed(v: u32) -> f32 {
    v as i32 as f32 / 65536.0
}

impl<'a> Trak<'a> {
    /// The table, `None` when it is damaged.
    pub fn parse(data: &'a [u8]) -> Option<Trak<'a>> {
        if u16_(data, 0)? != 1 {
            return None;
        }
        let t = Trak { data, horizontal: u16_(data, 6)? as usize };
        for at in [t.horizontal, u16_(data, 8)? as usize] {
            if at == 0 {
                continue;
            }
            let (tracks, sizes) = (u16_(data, at)? as usize, u16_(data, at + 2)? as usize);
            let size_table = u32_(data, at + 4)? as usize;
            data.get(size_table..size_table + sizes * 4)?;
            for k in 0..tracks {
                let values = u16_(data, at + 8 + k * 8 + 6)? as usize;
                data.get(values..values + sizes * 2)?;
            }
        }
        Some(t)
    }

    /// The tracking of the normal track at `size` points, in font units.
    pub fn tracking(&self, size: f32) -> f32 {
        let at = self.horizontal;
        if at == 0 {
            return 0.0;
        }
        let d = self.data;
        let tracks = u16_(d, at).unwrap_or(0) as usize;
        let track = |k: usize| fixed(u32_(d, at + 8 + k * 8).unwrap_or(0));
        if tracks == 0 {
            return 0.0;
        }
        // The tracks around 0.
        let (mut i, mut j) = (0, tracks - 1);
        while i + 1 < tracks && track(i + 1) <= 0.0 {
            i += 1;
        }
        while j > 0 && track(j - 1) >= 0.0 {
            j -= 1;
        }
        let a = self.value(i, size);
        if i == j {
            return a.round();
        }
        let b = self.value(j, size);
        let (t0, t1) = (track(i), track(j));
        let v = if t0 == t1 { (a + b) / 2.0 } else { a + (0.0 - t0) / (t1 - t0) * (b - a) };
        v.round()
    }

    /// Track `k`'s value at `size`.
    fn value(&self, k: usize, size: f32) -> f32 {
        let d = self.data;
        let at = self.horizontal;
        let sizes = u16_(d, at + 2).unwrap_or(0) as usize;
        let size_table = u32_(d, at + 4).unwrap_or(0) as usize;
        let values = u16_(d, at + 8 + k * 8 + 6).unwrap_or(0) as usize;
        let s = |n: usize| fixed(u32_(d, size_table + n * 4).unwrap_or(0));
        let v = |n: usize| i16_(d, values + n * 2).unwrap_or(0) as f32;
        if sizes == 0 {
            return 0.0;
        }
        let Some(n) = (0..sizes).find(|&n| s(n) >= size) else { return v(sizes - 1) };
        if n == 0 || s(n) == size {
            return v(n);
        }
        let (mut s0, mut s1, mut v0, mut v1) = (s(n - 1), s(n), v(n - 1), v(n));
        if s1 < s0 {
            (s0, s1, v0, v1) = (s1, s0, v1, v0);
        }
        if size < s0 {
            v0
        } else if size > s1 {
            v1
        } else if s0 == s1 {
            (v0 + v1) / 2.0
        } else {
            v0 + (size - s0) / (s1 - s0) * (v1 - v0)
        }
    }
}
