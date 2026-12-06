//! `post`: italic angle, underline, fixed pitch and glyph names.

use crate::error::{Error, Result};
use crate::parse::{Reader, u16_at};

/// The 258 glyph names of the standard Macintosh glyph order, which `post` versions 1 and 2 refer
/// to by index.
pub const MAC_GLYPH_NAMES: [&str; 258] = [
    ".notdef", ".null", "nonmarkingreturn", "space", "exclam", "quotedbl", "numbersign", "dollar",
    "percent", "ampersand", "quotesingle", "parenleft", "parenright", "asterisk", "plus", "comma",
    "hyphen", "period", "slash", "zero", "one", "two", "three", "four", "five", "six", "seven",
    "eight", "nine", "colon", "semicolon", "less", "equal", "greater", "question", "at", "A", "B",
    "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T", "U",
    "V", "W", "X", "Y", "Z", "bracketleft", "backslash", "bracketright", "asciicircum",
    "underscore", "grave", "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n",
    "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z", "braceleft", "bar", "braceright",
    "asciitilde", "Adieresis", "Aring", "Ccedilla", "Eacute", "Ntilde", "Odieresis", "Udieresis",
    "aacute", "agrave", "acircumflex", "adieresis", "atilde", "aring", "ccedilla", "eacute",
    "egrave", "ecircumflex", "edieresis", "iacute", "igrave", "icircumflex", "idieresis", "ntilde",
    "oacute", "ograve", "ocircumflex", "odieresis", "otilde", "uacute", "ugrave", "ucircumflex",
    "udieresis", "dagger", "degree", "cent", "sterling", "section", "bullet", "paragraph",
    "germandbls", "registered", "copyright", "trademark", "acute", "dieresis", "notequal", "AE",
    "Oslash", "infinity", "plusminus", "lessequal", "greaterequal", "yen", "mu", "partialdiff",
    "summation", "product", "pi", "integral", "ordfeminine", "ordmasculine", "Omega", "ae",
    "oslash", "questiondown", "exclamdown", "logicalnot", "radical", "florin", "approxequal",
    "Delta", "guillemotleft", "guillemotright", "ellipsis", "nonbreakingspace", "Agrave", "Atilde",
    "Otilde", "OE", "oe", "endash", "emdash", "quotedblleft", "quotedblright", "quoteleft",
    "quoteright", "divide", "lozenge", "ydieresis", "Ydieresis", "fraction", "currency",
    "guilsinglleft", "guilsinglright", "fi", "fl", "daggerdbl", "periodcentered", "quotesinglbase",
    "quotedblbase", "perthousand", "Acircumflex", "Ecircumflex", "Aacute", "Edieresis", "Egrave",
    "Iacute", "Icircumflex", "Idieresis", "Igrave", "Oacute", "Ocircumflex", "apple", "Ograve",
    "Uacute", "Ucircumflex", "Ugrave", "dotlessi", "circumflex", "tilde", "macron", "breve",
    "dotaccent", "ring", "cedilla", "hungarumlaut", "ogonek", "caron", "Lslash", "lslash",
    "Scaron", "scaron", "Zcaron", "zcaron", "brokenbar", "Eth", "eth", "Yacute", "yacute", "Thorn",
    "thorn", "minus", "multiply", "onesuperior", "twosuperior", "threesuperior", "onehalf",
    "onequarter", "threequarters", "franc", "Gbreve", "gbreve", "Idotaccent", "Scedilla",
    "scedilla", "Cacute", "cacute", "Ccaron", "ccaron", "dcroat",
];

#[derive(Clone, Debug)]
pub struct Post<'a> {
    /// 16.16 version: 1.0, 2.0, 2.5, 3.0.
    pub version: u32,
    pub italic_angle: f32,
    pub underline_position: i16,
    pub underline_thickness: i16,
    pub is_fixed_pitch: bool,
    names: Names<'a>,
}

#[derive(Clone, Debug)]
enum Names<'a> {
    None,
    /// Version 1: the Macintosh order.
    Standard,
    /// Version 2: an index per glyph (below 258 the Macintosh name, else one of the strings), and
    /// the start offset of every Pascal string.
    Indexed { indices: &'a [u8], strings: &'a [u8], starts: Vec<u32> },
}

impl<'a> Post<'a> {
    pub fn parse(data: &'a [u8]) -> Result<Post<'a>> {
        let mut r = Reader::new(data);
        let version = r.u32()?;
        let italic_angle = r.fixed()?;
        let underline_position = r.i16()?;
        let underline_thickness = r.i16()?;
        let is_fixed_pitch = r.u32()? != 0;
        r.skip(16)?; // memory usage hints
        let names = match version {
            0x0001_0000 => Names::Standard,
            0x0002_0000 => {
                let n = r.u16()? as usize;
                let indices = r.bytes(n * 2)?;
                let strings = &data[r.pos()..];
                let mut starts = Vec::new();
                let mut at = 0usize;
                // Bounded by the data: every string takes at least its length byte.
                while at < strings.len() {
                    starts.push(at as u32);
                    at += 1 + strings[at] as usize;
                }
                Names::Indexed { indices, strings, starts }
            }
            0x0002_5000 | 0x0003_0000 | 0x0004_0000 => Names::None,
            _ => return Err(Error::Malformed("post version")),
        };
        Ok(Post { version, italic_angle, underline_position, underline_thickness, is_fixed_pitch, names })
    }

    /// The glyph's name, if the table has names.
    pub fn glyph_name(&self, glyph: u16) -> Option<&'a str> {
        match &self.names {
            Names::None => None,
            Names::Standard => MAC_GLYPH_NAMES.get(glyph as usize).copied(),
            Names::Indexed { indices, strings, starts } => {
                let i = u16_at(indices, glyph as usize * 2).ok()? as usize;
                if i < 258 {
                    return Some(MAC_GLYPH_NAMES[i]);
                }
                let s = *starts.get(i - 258)? as usize;
                let len = strings[s] as usize;
                let bytes = strings.get(s + 1..s + 1 + len)?;
                std::str::from_utf8(bytes).ok()
            }
        }
    }

    /// Whether the table names its glyphs.
    pub fn has_names(&self) -> bool {
        !matches!(self.names, Names::None)
    }
}
