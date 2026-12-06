//! Variable fonts (OpenType font variations): the design axes and named instances (`fvar`),
//! axis value remapping (`avar`, versions 1 and 2), the item variation store shared by `HVAR`,
//! `VVAR`, `MVAR`, `avar` 2 and CFF2, and the glyph deltas of `gvar`.
//!
//! A position in the design space is held as normalized coordinates: one 2.14 value per axis,
//! -1 to 1 with 0 at the default, after `avar`. The default instance is an empty slice.

pub mod gvar;
pub mod store;

use crate::error::{Error, Result};
use crate::parse::{Reader, Tag, slice};
use store::{DeltaSetIndexMap, ItemVariationStore};

/// One design axis.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Axis {
    pub tag: Tag,
    pub min: f32,
    pub default: f32,
    pub max: f32,
    /// Bit 0: hidden from user interfaces.
    pub flags: u16,
    pub name_id: u16,
}

/// A named instance: a subfamily name and a position on every axis.
#[derive(Clone, Debug, PartialEq)]
pub struct NamedInstance {
    pub subfamily_name_id: u16,
    pub postscript_name_id: Option<u16>,
    pub coordinates: Vec<f32>,
}

const MAX_AXES: usize = 64;
const MAX_INSTANCES: usize = 4096;

/// `fvar`.
#[derive(Clone, Debug, Default)]
pub struct Fvar {
    pub axes: Vec<Axis>,
    pub instances: Vec<NamedInstance>,
}

impl Fvar {
    pub fn parse(data: &[u8]) -> Result<Fvar> {
        let mut r = Reader::new(data);
        if r.u16()? != 1 {
            return Err(Error::Malformed("fvar version"));
        }
        r.skip(2)?;
        let axes_at = r.u16()? as usize;
        r.skip(2)?;
        let axis_count = r.u16()? as usize;
        let axis_size = r.u16()? as usize;
        let instance_count = r.u16()? as usize;
        let instance_size = r.u16()? as usize;
        if axis_count > MAX_AXES {
            return Err(Error::Limit("axis count"));
        }
        if axis_size < 20 || instance_size < 4 + 4 * axis_count {
            return Err(Error::Malformed("fvar record sizes"));
        }
        let mut axes = Vec::with_capacity(axis_count);
        for i in 0..axis_count {
            let mut a = Reader::new(slice(data, axes_at + i * axis_size, 20)?);
            let tag = a.tag()?;
            let (min, default, max) = (a.fixed()?, a.fixed()?, a.fixed()?);
            let (flags, name_id) = (a.u16()?, a.u16()?);
            // The specification requires min <= default <= max; a broken axis is pinned to its
            // default so normalization can't divide by a negative range.
            let (min, max) = if min <= default && default <= max { (min, max) } else { (default, default) };
            axes.push(Axis { tag, min, default, max, flags, name_id });
        }
        let mut instances = Vec::new();
        let inst_at = axes_at + axis_count * axis_size;
        for i in 0..instance_count.min(MAX_INSTANCES) {
            let Ok(rec) = slice(data, inst_at + i * instance_size, instance_size) else { break };
            let mut a = Reader::new(rec);
            let subfamily_name_id = a.u16()?;
            a.skip(2)?;
            let coordinates = (0..axis_count).map(|_| a.fixed()).collect::<Result<Vec<_>>>()?;
            let postscript_name_id = if instance_size >= 6 + 4 * axis_count { Some(a.u16()?) } else { None };
            instances.push(NamedInstance { subfamily_name_id, postscript_name_id, coordinates });
        }
        Ok(Fvar { axes, instances })
    }
}

/// `avar`: per-axis piecewise-linear maps (version 1), and in version 2 a variation store that
/// moves each normalized coordinate by deltas depending on all of them.
#[derive(Clone, Debug, Default)]
pub struct Avar<'a> {
    /// Per axis: (from, to) pairs in 2.14 units, sorted by `from`.
    maps: Vec<Vec<(i16, i16)>>,
    v2: Option<(Option<DeltaSetIndexMap<'a>>, ItemVariationStore<'a>)>,
}

impl<'a> Avar<'a> {
    pub fn parse(data: &'a [u8], axis_count: usize) -> Result<Avar<'a>> {
        let mut r = Reader::new(data);
        let major = r.u16()?;
        r.skip(4)?; // minor, reserved
        if major != 1 && major != 2 {
            return Err(Error::Malformed("avar version"));
        }
        let n = r.u16()? as usize;
        let mut maps = Vec::with_capacity(n.min(MAX_AXES));
        for _ in 0..n.min(MAX_AXES) {
            let count = r.u16()? as usize;
            let mut m = Vec::with_capacity(count);
            for _ in 0..count {
                m.push((r.i16()?, r.i16()?));
            }
            // A map that isn't sorted, or doesn't hold the three fixed points, is ignored as the
            // specification says.
            let sorted = m.windows(2).all(|w| w[0].0 <= w[1].0);
            let fixed = [(-16384, -16384), (0, 0), (16384, 16384)].iter().all(|p| m.contains(p));
            maps.push(if sorted && fixed { m } else { Vec::new() });
        }
        maps.resize(axis_count, Vec::new());
        let v2 = if major == 2 {
            let map_at = r.u32()? as usize;
            let store_at = r.u32()? as usize;
            let map = if map_at != 0 { Some(DeltaSetIndexMap::parse(crate::parse::tail(data, map_at)?)?) } else { None };
            if store_at == 0 {
                None
            } else {
                Some((map, ItemVariationStore::parse(crate::parse::tail(data, store_at)?)?))
            }
        } else {
            None
        };
        Ok(Avar { maps, v2 })
    }

    /// Applies the maps to default-normalized coordinates, in place.
    pub fn apply(&self, coords: &mut [i16]) {
        for (c, m) in coords.iter_mut().zip(&self.maps) {
            if m.len() < 3 {
                continue;
            }
            let v = *c;
            let i = m.iter().position(|&(from, _)| from >= v).unwrap_or(m.len() - 1);
            if m[i].0 == v || i == 0 {
                *c = m[i].1;
                continue;
            }
            let (f0, t0) = (m[i - 1].0 as i64, m[i - 1].1 as i64);
            let (f1, t1) = (m[i].0 as i64, m[i].1 as i64);
            // Interpolated in 16.16 as the specification does it, then back to 2.14.
            let num = (v as i64 - f0) * (t1 - t0);
            let den = f1 - f0;
            *c = (t0 + div_round(num, den)).clamp(-16384, 16384) as i16;
        }
        if let Some((map, store)) = &self.v2 {
            let before = coords.to_vec();
            for (i, c) in coords.iter_mut().enumerate() {
                let (outer, inner) = match map {
                    Some(m) => m.get(i as u32),
                    None => (0, i as u16),
                };
                let delta = store.delta(outer, inner, &before);
                *c = (*c as f32 + delta).round().clamp(-16384.0, 16384.0) as i16;
            }
        }
    }
}

fn div_round(num: i64, den: i64) -> i64 {
    if den == 0 {
        return 0;
    }
    let q = (num.abs() * 2 + den.abs()) / (den.abs() * 2);
    if (num < 0) != (den < 0) { -q } else { q }
}

/// Default-normalizes a user-space value on `axis` to 2.14 (before `avar`).
pub fn normalize(axis: &Axis, value: f32) -> i16 {
    let v = value.clamp(axis.min, axis.max);
    let n = if v < axis.default {
        if axis.default == axis.min { 0.0 } else { (v - axis.default) / (axis.default - axis.min) }
    } else if v > axis.default {
        if axis.max == axis.default { 0.0 } else { (v - axis.default) / (axis.max - axis.default) }
    } else {
        0.0
    };
    // 16.16 first, then 2.14 with rounding, as the specification's steps give.
    let fixed = (n as f64 * 65536.0).round() as i64;
    ((fixed + 2) >> 2).clamp(-16384, 16384) as i16
}

/// The scalar of a region (`start`, `peak`, `end` per axis) at `coords`; axes past `coords` are
/// at their default.
pub fn region_scalar(axes: impl Iterator<Item = (i16, i16, i16)>, coords: &[i16]) -> f64 {
    let mut scalar = 1.0f64;
    for (i, (start, peak, end)) in axes.enumerate() {
        if peak == 0 || start > peak || peak > end || (start < 0 && end > 0) {
            continue;
        }
        let c = coords.get(i).copied().unwrap_or(0);
        if c == peak {
            continue;
        }
        if c <= start || c >= end {
            return 0.0;
        }
        scalar *= if c < peak {
            (c - start) as f64 / (peak - start) as f64
        } else {
            (end - c) as f64 / (end - peak) as f64
        };
    }
    scalar
}

/// `HVAR` or `VVAR`: advance and side-bearing deltas through optional index maps.
#[derive(Clone, Debug)]
pub struct MetricsVariations<'a> {
    store: ItemVariationStore<'a>,
    advance: Option<DeltaSetIndexMap<'a>>,
    leading: Option<DeltaSetIndexMap<'a>>,
}

impl<'a> MetricsVariations<'a> {
    pub fn parse(data: &'a [u8]) -> Result<MetricsVariations<'a>> {
        let mut r = Reader::new(data);
        if r.u16()? != 1 {
            return Err(Error::Malformed("HVAR/VVAR version"));
        }
        r.skip(2)?;
        let store_at = r.u32()? as usize;
        let adv_at = r.u32()? as usize;
        let lead_at = r.u32()? as usize;
        let map = |at: usize| -> Result<Option<DeltaSetIndexMap<'a>>> {
            if at == 0 { Ok(None) } else { Ok(Some(DeltaSetIndexMap::parse(crate::parse::tail(data, at)?)?)) }
        };
        Ok(MetricsVariations {
            store: ItemVariationStore::parse(crate::parse::tail(data, store_at)?)?,
            advance: map(adv_at)?,
            leading: map(lead_at)?,
        })
    }

    pub fn advance_delta(&self, glyph: u16, coords: &[i16]) -> f32 {
        let (outer, inner) = match &self.advance {
            Some(m) => m.get(glyph as u32),
            None => (0, glyph),
        };
        self.store.delta(outer, inner, coords)
    }

    /// The side-bearing delta, when the table has a map for it.
    pub fn side_bearing_delta(&self, glyph: u16, coords: &[i16]) -> Option<f32> {
        let (outer, inner) = self.leading.as_ref()?.get(glyph as u32);
        Some(self.store.delta(outer, inner, coords))
    }
}

/// `MVAR`: deltas for font-wide metrics by tag (`hasc`, `xhgt`, `cpht`, `undo`, …).
#[derive(Clone, Debug)]
pub struct Mvar<'a> {
    store: ItemVariationStore<'a>,
    records: Vec<(Tag, u16, u16)>,
}

impl<'a> Mvar<'a> {
    pub fn parse(data: &'a [u8]) -> Result<Mvar<'a>> {
        let mut r = Reader::new(data);
        if r.u16()? != 1 {
            return Err(Error::Malformed("MVAR version"));
        }
        r.skip(4)?;
        let size = r.u16()? as usize;
        let count = r.u16()? as usize;
        let store_at = r.u16()? as usize;
        if size < 8 {
            return Err(Error::Malformed("MVAR record size"));
        }
        let mut records = Vec::with_capacity(count.min(256));
        for i in 0..count.min(256) {
            let mut v = Reader::new(slice(data, 12 + i * size, 8)?);
            records.push((v.tag()?, v.u16()?, v.u16()?));
        }
        if store_at == 0 {
            return Err(Error::Malformed("MVAR without a store"));
        }
        Ok(Mvar { store: ItemVariationStore::parse(crate::parse::tail(data, store_at)?)?, records })
    }

    pub fn delta(&self, tag: Tag, coords: &[i16]) -> f32 {
        self.records
            .iter()
            .find(|r| r.0 == tag)
            .map(|&(_, outer, inner)| self.store.delta(outer, inner, coords))
            .unwrap_or(0.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_like_the_specification() {
        let wght = Axis { tag: Tag(*b"wght"), min: 100.0, default: 400.0, max: 900.0, flags: 0, name_id: 0 };
        assert_eq!(normalize(&wght, 400.0), 0);
        assert_eq!(normalize(&wght, 900.0), 16384);
        assert_eq!(normalize(&wght, 100.0), -16384);
        assert_eq!(normalize(&wght, 650.0), 8192);
        assert_eq!(normalize(&wght, 2000.0), 16384);
    }

    #[test]
    fn avar_interpolates() {
        let avar = Avar {
            maps: vec![vec![(-16384, -16384), (0, 0), (8192, 4096), (16384, 16384)]],
            v2: None,
        };
        let mut c = [4096i16];
        avar.apply(&mut c);
        assert_eq!(c[0], 2048);
        let mut c = [12288i16];
        avar.apply(&mut c);
        assert_eq!(c[0], 10240);
    }

    #[test]
    fn region_scalars() {
        let r = [(0i16, 16384i16, 16384i16)];
        assert_eq!(region_scalar(r.iter().copied(), &[8192]), 0.5);
        assert_eq!(region_scalar(r.iter().copied(), &[-8192]), 0.0);
        assert_eq!(region_scalar(r.iter().copied(), &[]), 0.0);
        assert_eq!(region_scalar(r.iter().copied(), &[16384]), 1.0);
    }
}
