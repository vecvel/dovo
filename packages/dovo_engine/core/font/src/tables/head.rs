//! `head` (font header), `maxp` (glyph count) and `hhea`/`vhea` (line metrics).

use crate::error::{Error, Result};
use crate::parse::Reader;

/// The font header.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Head {
    pub font_revision: f32,
    pub flags: u16,
    pub units_per_em: u16,
    pub created: i64,
    pub modified: i64,
    pub x_min: i16,
    pub y_min: i16,
    pub x_max: i16,
    pub y_max: i16,
    /// Bit 0 bold, bit 1 italic, … (Macintosh style bits).
    pub mac_style: u16,
    pub lowest_rec_ppem: u16,
    /// 0: `loca` holds 16-bit offsets (halved); 1: 32-bit offsets.
    pub index_to_loc_format: i16,
}

impl Head {
    pub fn parse(data: &[u8]) -> Result<Head> {
        let mut r = Reader::new(data);
        let major = r.u16()?;
        r.skip(2)?;
        if major != 1 {
            return Err(Error::Malformed("head version"));
        }
        let font_revision = r.fixed()?;
        r.skip(4)?; // checksum adjustment
        if r.u32()? != 0x5F0F_3CF5 {
            return Err(Error::Malformed("head magic"));
        }
        let flags = r.u16()?;
        let units_per_em = r.u16()?;
        // The specification allows 16 to 16384; anything else can't scale a glyph.
        if !(16..=16384).contains(&units_per_em) {
            return Err(Error::Malformed("unitsPerEm"));
        }
        let created = ((r.u32()? as i64) << 32) | r.u32()? as i64;
        let modified = ((r.u32()? as i64) << 32) | r.u32()? as i64;
        let (x_min, y_min, x_max, y_max) = (r.i16()?, r.i16()?, r.i16()?, r.i16()?);
        let mac_style = r.u16()?;
        let lowest_rec_ppem = r.u16()?;
        r.skip(2)?; // font direction hint, deprecated
        let index_to_loc_format = r.i16()?;
        Ok(Head {
            font_revision,
            flags,
            units_per_em,
            created,
            modified,
            x_min,
            y_min,
            x_max,
            y_max,
            mac_style,
            lowest_rec_ppem,
            index_to_loc_format,
        })
    }
}

/// The number of glyphs (`maxp`), the one field every outline format needs.
pub fn num_glyphs(maxp: &[u8]) -> Result<u16> {
    let mut r = Reader::new(maxp);
    let version = r.u32()?;
    if version != 0x0000_5000 && version != 0x0001_0000 {
        return Err(Error::Malformed("maxp version"));
    }
    r.u16()
}

/// Horizontal (`hhea`) or vertical (`vhea`) line metrics; the two tables share one layout.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct LineMetrics {
    /// Ascender (vertical: half the vertical advance, by convention).
    pub ascender: i16,
    pub descender: i16,
    pub line_gap: i16,
    pub advance_max: u16,
    pub min_leading_bearing: i16,
    pub min_trailing_bearing: i16,
    pub max_extent: i16,
    pub caret_slope_rise: i16,
    pub caret_slope_run: i16,
    pub caret_offset: i16,
    /// Entries of the metrics table holding both an advance and a bearing.
    pub num_long_metrics: u16,
}

impl LineMetrics {
    pub fn parse(data: &[u8]) -> Result<LineMetrics> {
        let mut r = Reader::new(data);
        let major = r.u16()?;
        r.skip(2)?;
        if major != 1 {
            return Err(Error::Malformed("hhea/vhea version"));
        }
        let m = LineMetrics {
            ascender: r.i16()?,
            descender: r.i16()?,
            line_gap: r.i16()?,
            advance_max: r.u16()?,
            min_leading_bearing: r.i16()?,
            min_trailing_bearing: r.i16()?,
            max_extent: r.i16()?,
            caret_slope_rise: r.i16()?,
            caret_slope_run: r.i16()?,
            caret_offset: r.i16()?,
            num_long_metrics: {
                r.skip(10)?; // four reserved, metric data format
                r.u16()?
            },
        };
        Ok(m)
    }
}
