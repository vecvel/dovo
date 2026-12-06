//! `hmtx` and `vmtx`: per-glyph advances and leading side bearings.

use crate::error::{Error, Result};
use crate::parse::{i16_at, u16_at};

/// One metrics table: `num_long` pairs of (advance, bearing), then bearings only; glyphs past the
/// pairs share the last advance.
#[derive(Clone, Copy, Debug)]
pub struct Metrics<'a> {
    data: &'a [u8],
    num_long: u16,
    num_glyphs: u16,
}

impl<'a> Metrics<'a> {
    pub fn parse(data: &'a [u8], num_long: u16, num_glyphs: u16) -> Result<Metrics<'a>> {
        if num_long == 0 {
            return Err(Error::Malformed("numberOfHMetrics is zero"));
        }
        let num_long = num_long.min(num_glyphs.max(1));
        // The pairs must be present; a short bearing-only tail reads as zero bearings.
        if data.len() < num_long as usize * 4 {
            return Err(Error::Truncated);
        }
        Ok(Metrics { data, num_long, num_glyphs })
    }

    pub fn advance(&self, glyph: u16) -> u16 {
        let i = glyph.min(self.num_long - 1) as usize;
        u16_at(self.data, i * 4).unwrap_or(0)
    }

    pub fn side_bearing(&self, glyph: u16) -> i16 {
        if glyph >= self.num_glyphs && glyph >= self.num_long {
            return 0;
        }
        if glyph < self.num_long {
            i16_at(self.data, glyph as usize * 4 + 2).unwrap_or(0)
        } else {
            let at = self.num_long as usize * 4 + (glyph - self.num_long) as usize * 2;
            i16_at(self.data, at).unwrap_or(0)
        }
    }

    pub fn num_long(&self) -> u16 {
        self.num_long
    }
}
