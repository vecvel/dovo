//! `OS/2`: weight, width, style, PANOSE and the typographic metrics PDF and layout use.

use crate::error::Result;
use crate::parse::Reader;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Os2 {
    pub version: u16,
    pub avg_char_width: i16,
    pub weight_class: u16,
    pub width_class: u16,
    /// Embedding permissions.
    pub fs_type: u16,
    pub subscript: [i16; 4],
    pub superscript: [i16; 4],
    pub strikeout_size: i16,
    pub strikeout_position: i16,
    pub family_class: i16,
    pub panose: [u8; 10],
    pub unicode_range: [u32; 4],
    pub vendor_id: [u8; 4],
    /// Bit 0 italic, 5 bold, 6 regular, 7 use typo metrics, 9 oblique, …
    pub fs_selection: u16,
    pub first_char: u16,
    pub last_char: u16,
    pub typo_ascender: i16,
    pub typo_descender: i16,
    pub typo_line_gap: i16,
    pub win_ascent: u16,
    pub win_descent: u16,
    pub code_page_range: [u32; 2],
    pub x_height: i16,
    pub cap_height: i16,
    pub default_char: u16,
    pub break_char: u16,
    pub max_context: u16,
}

impl Os2 {
    /// Reads every field the table's version (0 to 5) has; later fields stay zero. Version 0
    /// tables from old Apple fonts end after `usWinDescent` or even before the typographic
    /// metrics, which read as zero too.
    pub fn parse(data: &[u8]) -> Result<Os2> {
        let mut r = Reader::new(data);
        let mut o = Os2 { version: r.u16()?, avg_char_width: r.i16()?, ..Os2::default() };
        o.weight_class = r.u16()?;
        o.width_class = r.u16()?;
        o.fs_type = r.u16()?;
        for v in o.subscript.iter_mut() {
            *v = r.i16()?;
        }
        for v in o.superscript.iter_mut() {
            *v = r.i16()?;
        }
        o.strikeout_size = r.i16()?;
        o.strikeout_position = r.i16()?;
        o.family_class = r.i16()?;
        o.panose.copy_from_slice(r.bytes(10)?);
        for v in o.unicode_range.iter_mut() {
            *v = r.u32()?;
        }
        o.vendor_id.copy_from_slice(r.bytes(4)?);
        o.fs_selection = r.u16()?;
        o.first_char = r.u16()?;
        o.last_char = r.u16()?;
        let rest = (|| -> Result<()> {
            o.typo_ascender = r.i16()?;
            o.typo_descender = r.i16()?;
            o.typo_line_gap = r.i16()?;
            o.win_ascent = r.u16()?;
            o.win_descent = r.u16()?;
            if o.version >= 1 {
                o.code_page_range = [r.u32()?, r.u32()?];
            }
            if o.version >= 2 {
                o.x_height = r.i16()?;
                o.cap_height = r.i16()?;
                o.default_char = r.u16()?;
                o.break_char = r.u16()?;
                o.max_context = r.u16()?;
            }
            Ok(())
        })();
        // A short version-0 table is common and harmless; later versions must be whole.
        if rest.is_err() && o.version > 0 {
            rest?;
        }
        Ok(o)
    }

    pub fn is_italic(&self) -> bool {
        self.fs_selection & 1 != 0
    }
    pub fn is_bold(&self) -> bool {
        self.fs_selection & 0x20 != 0
    }
    pub fn is_oblique(&self) -> bool {
        self.fs_selection & 0x200 != 0
    }
    pub fn use_typo_metrics(&self) -> bool {
        self.fs_selection & 0x80 != 0
    }
}
