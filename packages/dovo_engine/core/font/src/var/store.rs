//! The item variation store and delta-set index maps (OpenType "Common Table Formats").

use crate::error::{Error, Result};
use crate::parse::{Reader, i16_at, slice, tail, u16_at, u32_at};

#[derive(Clone, Debug)]
pub struct ItemVariationStore<'a> {
    data: &'a [u8],
    /// Region list: axis count, region count, then (start, peak, end) per axis per region.
    regions: &'a [u8],
    axis_count: usize,
    region_count: usize,
    /// Offsets of the item variation data subtables.
    subtables: Vec<usize>,
}

const MAX_SUBTABLES: usize = 65535;

impl<'a> ItemVariationStore<'a> {
    pub fn parse(data: &'a [u8]) -> Result<ItemVariationStore<'a>> {
        let mut r = Reader::new(data);
        if r.u16()? != 1 {
            return Err(Error::Malformed("item variation store format"));
        }
        let regions_at = r.u32()? as usize;
        let n = r.u16()? as usize;
        let regions = tail(data, regions_at)?;
        let axis_count = u16_at(regions, 0)? as usize;
        let region_count = u16_at(regions, 2)? as usize;
        slice(regions, 4, axis_count * region_count * 6)?;
        let mut subtables = Vec::with_capacity(n.min(MAX_SUBTABLES));
        for _ in 0..n {
            let at = r.u32()? as usize;
            // Each subtable's rows must lie inside the data.
            let item_count = u16_at(data, at)? as usize;
            let word = u16_at(data, at + 2)?;
            let region_index_count = u16_at(data, at + 4)? as usize;
            let row = row_size(word, region_index_count);
            slice(data, at + 6, region_index_count * 2 + item_count * row)?;
            subtables.push(at);
        }
        Ok(ItemVariationStore { data, regions, axis_count, region_count, subtables })
    }

    /// The delta for (outer, inner) at `coords`, unrounded. Unknown indexes give 0.
    pub fn delta(&self, outer: u16, inner: u16, coords: &[i16]) -> f32 {
        self.try_delta(outer, inner, coords).unwrap_or(0.0)
    }

    fn try_delta(&self, outer: u16, inner: u16, coords: &[i16]) -> Option<f32> {
        if coords.iter().all(|&c| c == 0) {
            return Some(0.0);
        }
        let at = *self.subtables.get(outer as usize)?;
        let d = self.data;
        let item_count = u16_at(d, at).ok()?;
        if inner >= item_count {
            return None;
        }
        let word = u16_at(d, at + 2).ok()?;
        let long = word & 0x8000 != 0;
        let word_count = (word & 0x7FFF) as usize;
        let n = u16_at(d, at + 4).ok()? as usize;
        let row = row_size(word, n);
        let row_at = at + 6 + n * 2 + inner as usize * row;
        let mut total = 0.0f64;
        let mut pos = row_at;
        for k in 0..n {
            let region = u16_at(d, at + 6 + k * 2).ok()? as usize;
            let (delta, size) = if k < word_count {
                if long { (u32_at(d, pos).ok()? as i32, 4) } else { (i16_at(d, pos).ok()? as i32, 2) }
            } else if long {
                (i16_at(d, pos).ok()? as i32, 2)
            } else {
                (*d.get(pos)? as i8 as i32, 1)
            };
            pos += size;
            if delta == 0 || region >= self.region_count {
                continue;
            }
            let s = self.region_scalar(region, coords);
            total += s * delta as f64;
        }
        Some(total as f32)
    }

    pub fn region_scalar(&self, region: usize, coords: &[i16]) -> f64 {
        let base = 4 + region * self.axis_count * 6;
        let axes = (0..self.axis_count).map(|a| {
            let at = base + a * 6;
            (
                i16_at(self.regions, at).unwrap_or(0),
                i16_at(self.regions, at + 2).unwrap_or(0),
                i16_at(self.regions, at + 4).unwrap_or(0),
            )
        });
        super::region_scalar(axes, coords)
    }

    pub fn region_count(&self) -> usize {
        self.region_count
    }

    /// The region indexes of item variation data `outer`, in order: the regions a CFF2 `blend`
    /// with that `vsindex` takes one delta for each.
    pub fn subtable_regions(&self, outer: u16) -> Option<Vec<u16>> {
        let at = *self.subtables.get(outer as usize)?;
        let n = u16_at(self.data, at + 4).ok()? as usize;
        (0..n).map(|k| u16_at(self.data, at + 6 + k * 2).ok()).collect()
    }
}

fn row_size(word: u16, region_index_count: usize) -> usize {
    let long = word & 0x8000 != 0;
    let words = ((word & 0x7FFF) as usize).min(region_index_count);
    if long { words * 4 + (region_index_count - words) * 2 } else { words * 2 + (region_index_count - words) }
}

/// A map from an item (glyph id, axis) to (outer, inner) store indexes.
#[derive(Clone, Copy, Debug)]
pub struct DeltaSetIndexMap<'a> {
    entries: &'a [u8],
    count: u32,
    entry_size: usize,
    inner_bits: u32,
}

impl<'a> DeltaSetIndexMap<'a> {
    pub fn parse(data: &'a [u8]) -> Result<DeltaSetIndexMap<'a>> {
        let mut r = Reader::new(data);
        let format = r.u8()?;
        let entry_format = r.u8()?;
        let count = match format {
            0 => r.u16()? as u32,
            1 => r.u32()?,
            _ => return Err(Error::Malformed("delta-set index map format")),
        };
        let entry_size = ((entry_format >> 4) & 3) as usize + 1;
        let inner_bits = (entry_format & 0xF) as u32 + 1;
        let entries = r.bytes(count as usize * entry_size)?;
        Ok(DeltaSetIndexMap { entries, count, entry_size, inner_bits })
    }

    /// (outer, inner) for `item`; items past the map use its last entry.
    pub fn get(&self, item: u32) -> (u16, u16) {
        if self.count == 0 {
            return (0, item as u16);
        }
        let i = item.min(self.count - 1) as usize;
        let mut v = 0u32;
        for b in &self.entries[i * self.entry_size..(i + 1) * self.entry_size] {
            v = (v << 8) | *b as u32;
        }
        ((v >> self.inner_bits) as u16, (v & ((1 << self.inner_bits) - 1)) as u16)
    }
}
