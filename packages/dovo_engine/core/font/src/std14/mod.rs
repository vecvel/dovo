//! PDF's standard 14 fonts (ISO 32000-2, 9.6.2.2): their metrics, built-in encodings and kerning,
//! from Adobe's AFM files, for PDFs that name one of them without embedding it.

mod data;

use crate::glyph_names::PackedNames;

const NAMES: PackedNames = PackedNames::new(data::NAMES_TEXT, &data::NAME_ENDS);

/// One of the standard 14 fonts. Metrics are in 1/1000 em.
pub struct Std14Font {
    /// The PostScript name, such as `Helvetica-Bold`.
    pub name: &'static str,
    /// The family name, such as `Helvetica`.
    pub family: &'static str,
    /// 400 or 700.
    pub weight: u16,
    /// Degrees counter-clockwise from vertical (negative for a slant to the right).
    pub italic_angle: f32,
    /// Whether every glyph has the same width.
    pub fixed_pitch: bool,
    /// Left, bottom, right and top of the union of the glyphs' boxes.
    pub bbox: [i16; 4],
    /// 0 for Symbol and ZapfDingbats, whose files give none (also `x_height`, `ascender` and
    /// `descender`).
    pub cap_height: i16,
    pub x_height: i16,
    pub ascender: i16,
    pub descender: i16,
    pub underline_position: i16,
    pub underline_thickness: i16,
    /// The dominant vertical stem width.
    pub stem_v: i16,
    /// The dominant horizontal stem width.
    pub stem_h: i16,
    glyphs: &'static GlyphSet,
    widths: &'static [u16],
    /// Four numbers per glyph.
    boxes: &'static [i16],
    /// Where each left glyph's pairs start in `kern_right` and `kern_value`, one more than glyphs.
    kern_starts: &'static [u16],
    /// The glyphs that kern on the right, ascending; `kern_right` holds indexes into it.
    kern_right_glyphs: &'static [u16],
    kern_right: &'static [u8],
    kern_value: &'static [i16],
}

/// Glyphs in name order, shared by the fonts that have the same names and codes.
struct GlyphSet {
    /// Indexes into the shared name table, in name order.
    names: &'static [u16],
    /// The built-in code of each glyph, 0 for a glyph the encoding leaves out.
    codes: &'static [u8],
    /// The glyph for each code, `u16::MAX` for none.
    by_code: &'static [u16; 256],
}

impl Std14Font {
    /// The advance width of a glyph.
    pub fn width(&self, glyph_name: &str) -> Option<u16> {
        self.glyph(glyph_name).map(|g| self.widths[g])
    }

    /// The bounding box of a glyph: left, bottom, right, top.
    pub fn glyph_box(&self, glyph_name: &str) -> Option<[i16; 4]> {
        let g = self.glyph(glyph_name)?;
        let b = &self.boxes[g * 4..g * 4 + 4];
        Some([b[0], b[1], b[2], b[3]])
    }

    /// The glyph's code in the font's built-in encoding, if it has one.
    pub fn builtin_code(&self, glyph_name: &str) -> Option<u8> {
        self.glyph(glyph_name)
            .map(|g| self.glyphs.codes[g])
            .filter(|&c| c != 0)
    }

    /// The glyph a code of the built-in encoding selects.
    pub fn name_for_code(&self, code: u8) -> Option<&'static str> {
        let g = self.glyphs.by_code[code as usize];
        (g != u16::MAX).then(|| self.glyph_name(g as usize))
    }

    /// The kerning between two glyphs, 0 if the font does not kern them.
    pub fn kerning(&self, left: &str, right: &str) -> i16 {
        if self.kern_starts.is_empty() {
            return 0;
        }
        let (Some(l), Some(r)) = (self.glyph(left), self.glyph(right)) else {
            return 0;
        };
        let Ok(slot) = self.kern_right_glyphs.binary_search(&(r as u16)) else {
            return 0;
        };
        let (start, end) = (
            self.kern_starts[l] as usize,
            self.kern_starts[l + 1] as usize,
        );
        match self.kern_right[start..end].binary_search(&(slot as u8)) {
            Ok(i) => self.kern_value[start + i],
            Err(_) => 0,
        }
    }

    /// The font's glyph names, in byte order.
    pub fn glyph_names(&self) -> impl Iterator<Item = &'static str> {
        self.glyphs.names.iter().map(|&n| NAMES.get(n as usize))
    }

    fn glyph_name(&self, glyph: usize) -> &'static str {
        NAMES.get(self.glyphs.names[glyph] as usize)
    }

    /// The glyph's position in the font's glyph set, by bisection over its names.
    fn glyph(&self, name: &str) -> Option<usize> {
        let names = self.glyphs.names;
        let (mut lo, mut hi) = (0, names.len());
        while lo < hi {
            let mid = (lo + hi) / 2;
            match NAMES.get(names[mid] as usize).cmp(name) {
                core::cmp::Ordering::Less => lo = mid + 1,
                core::cmp::Ordering::Greater => hi = mid,
                core::cmp::Ordering::Equal => return Some(mid),
            }
        }
        None
    }
}

/// Names PDF readers take for the standard fonts besides their own: the Windows TrueType names
/// and the `Name,Style` forms writers use for them.
const ALIASES: [(&str, &str); 54] = [
    ("CourierNew", "Courier"),
    ("CourierNewPSMT", "Courier"),
    ("Courier,Bold", "Courier-Bold"),
    ("CourierNew,Bold", "Courier-Bold"),
    ("CourierNew-Bold", "Courier-Bold"),
    ("CourierNewPS-BoldMT", "Courier-Bold"),
    ("Courier,Italic", "Courier-Oblique"),
    ("CourierNew,Italic", "Courier-Oblique"),
    ("CourierNew-Italic", "Courier-Oblique"),
    ("CourierNewPS-ItalicMT", "Courier-Oblique"),
    ("Courier,BoldItalic", "Courier-BoldOblique"),
    ("CourierNew,BoldItalic", "Courier-BoldOblique"),
    ("CourierNew-BoldItalic", "Courier-BoldOblique"),
    ("CourierNewPS-BoldItalicMT", "Courier-BoldOblique"),
    ("Arial", "Helvetica"),
    ("ArialMT", "Helvetica"),
    ("Arial,Bold", "Helvetica-Bold"),
    ("Arial-Bold", "Helvetica-Bold"),
    ("Arial-BoldMT", "Helvetica-Bold"),
    ("Helvetica,Bold", "Helvetica-Bold"),
    ("Arial,Italic", "Helvetica-Oblique"),
    ("Arial-Italic", "Helvetica-Oblique"),
    ("Arial-ItalicMT", "Helvetica-Oblique"),
    ("Helvetica,Italic", "Helvetica-Oblique"),
    ("Helvetica-Italic", "Helvetica-Oblique"),
    ("Arial,BoldItalic", "Helvetica-BoldOblique"),
    ("Arial-BoldItalic", "Helvetica-BoldOblique"),
    ("Arial-BoldItalicMT", "Helvetica-BoldOblique"),
    ("Helvetica,BoldItalic", "Helvetica-BoldOblique"),
    ("Helvetica-BoldItalic", "Helvetica-BoldOblique"),
    ("TimesNewRoman", "Times-Roman"),
    ("TimesNewRomanPS", "Times-Roman"),
    ("TimesNewRomanPSMT", "Times-Roman"),
    ("TimesNewRoman,Bold", "Times-Bold"),
    ("TimesNewRoman-Bold", "Times-Bold"),
    ("TimesNewRomanPS-Bold", "Times-Bold"),
    ("TimesNewRomanPS-BoldMT", "Times-Bold"),
    ("TimesNewRoman,Italic", "Times-Italic"),
    ("TimesNewRoman-Italic", "Times-Italic"),
    ("TimesNewRomanPS-Italic", "Times-Italic"),
    ("TimesNewRomanPS-ItalicMT", "Times-Italic"),
    ("TimesNewRoman,BoldItalic", "Times-BoldItalic"),
    ("TimesNewRoman-BoldItalic", "Times-BoldItalic"),
    ("TimesNewRomanPS-BoldItalic", "Times-BoldItalic"),
    ("TimesNewRomanPS-BoldItalicMT", "Times-BoldItalic"),
    ("Symbol,Bold", "Symbol"),
    ("Symbol,BoldItalic", "Symbol"),
    ("Symbol,Italic", "Symbol"),
    ("SymbolMT", "Symbol"),
    ("SymbolMT,Bold", "Symbol"),
    ("SymbolMT,BoldItalic", "Symbol"),
    ("SymbolMT,Italic", "Symbol"),
    ("ZapfDingbatsITC", "ZapfDingbats"),
    ("Dingbats", "ZapfDingbats"),
];

/// The standard font a PDF `BaseFont` names, after any `ABCDEF+` subset tag; spaces are ignored
/// (`Times New Roman,Bold`).
pub fn find(pdf_base_font: &str) -> Option<&'static Std14Font> {
    let mut name = pdf_base_font;
    if let Some((tag, rest)) = name.split_once('+')
        && tag.len() == 6
        && tag.bytes().all(|b| b.is_ascii_uppercase())
    {
        name = rest;
    }
    let compact: String;
    if name.contains(' ') {
        compact = name.chars().filter(|&c| c != ' ').collect();
        name = &compact;
    }
    let name = ALIASES
        .iter()
        .find(|(alias, _)| *alias == name)
        .map_or(name, |&(_, font)| font);
    data::FONTS.iter().find(|f| f.name == name)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn font(name: &str) -> &'static Std14Font {
        find(name).unwrap()
    }

    #[test]
    fn widths_and_boxes() {
        let helvetica = font("Helvetica");
        assert_eq!(helvetica.width("A"), Some(667));
        assert_eq!(helvetica.width("space"), Some(278));
        assert_eq!(helvetica.glyph_box("A"), Some([14, 0, 654, 718]));
        assert_eq!(helvetica.width("Aacute"), Some(667));
        assert_eq!(helvetica.width("nosuchglyph"), None);
        assert_eq!(font("Times-Roman").width("space"), Some(250));
        assert_eq!(font("Times-Roman").width("A"), Some(722));
        assert_eq!(font("Symbol").width("alpha"), Some(631));
        assert_eq!(font("ZapfDingbats").width("a1"), Some(974));
    }

    #[test]
    fn courier_is_fixed_pitch() {
        for name in [
            "Courier",
            "Courier-Bold",
            "Courier-Oblique",
            "Courier-BoldOblique",
        ] {
            let f = font(name);
            assert!(f.fixed_pitch);
            assert_eq!(f.glyph_names().count(), 315);
            assert!(f.glyph_names().all(|g| f.width(g) == Some(600)), "{name}");
        }
    }

    #[test]
    fn global_metrics() {
        let f = font("Times-Italic");
        assert_eq!((f.family, f.weight, f.italic_angle), ("Times", 400, -15.5));
        assert_eq!(f.bbox, [-169, -217, 1010, 883]);
        assert_eq!(
            (f.cap_height, f.x_height, f.ascender, f.descender),
            (653, 441, 683, -217)
        );
        assert_eq!((f.underline_position, f.underline_thickness), (-100, 50));
        assert_eq!((f.stem_v, f.stem_h), (76, 32));
        assert_eq!(font("Helvetica-BoldOblique").weight, 700);
        assert_eq!(font("Symbol").cap_height, 0);
    }

    #[test]
    fn builtin_encodings() {
        let helvetica = font("Helvetica");
        assert_eq!(helvetica.builtin_code("A"), Some(65));
        assert_eq!(helvetica.builtin_code("quoteright"), Some(39));
        assert_eq!(helvetica.builtin_code("Aacute"), None);
        assert_eq!(helvetica.name_for_code(39), Some("quoteright"));
        assert_eq!(helvetica.name_for_code(0), None);
        let symbol = font("Symbol");
        assert_eq!(symbol.builtin_code("alpha"), Some(97));
        assert_eq!(symbol.builtin_code("Alpha"), Some(65));
        assert_eq!(symbol.builtin_code("apple"), None);
        assert_eq!(symbol.name_for_code(160), Some("Euro"));
        assert_eq!(symbol.name_for_code(32), Some("space"));
        let dingbats = font("ZapfDingbats");
        assert_eq!(dingbats.builtin_code("a1"), Some(33));
        assert_eq!(dingbats.name_for_code(254), Some("a191"));
        assert_eq!(dingbats.name_for_code(32), Some("space"));
        for f in &data::FONTS {
            for g in f.glyph_names() {
                if let Some(code) = f.builtin_code(g) {
                    assert_eq!(f.name_for_code(code), Some(g), "{} {g}", f.name);
                }
            }
        }
    }

    #[test]
    fn kerning_pairs() {
        let helvetica = font("Helvetica");
        assert_eq!(helvetica.kerning("A", "V"), -70);
        assert_eq!(helvetica.kerning("V", "A"), -80);
        assert_eq!(helvetica.kerning("T", "o"), -120);
        assert_eq!(helvetica.kerning("A", "A"), 0);
        assert_eq!(font("Helvetica-Oblique").kerning("A", "V"), -70);
        assert_eq!(font("Times-Roman").kerning("A", "V"), -135);
        assert_eq!(font("Courier").kerning("A", "V"), 0);
        assert_eq!(font("Symbol").kerning("A", "V"), 0);
    }

    #[test]
    fn glyph_names_are_sorted_and_found() {
        for f in &data::FONTS {
            let names: Vec<_> = f.glyph_names().collect();
            assert!(names.windows(2).all(|w| w[0] < w[1]), "{}", f.name);
            for (i, g) in names.iter().enumerate() {
                assert_eq!(f.glyph(g), Some(i));
            }
        }
    }

    #[test]
    fn names_and_aliases() {
        for f in &data::FONTS {
            assert!(core::ptr::eq(font(f.name), f));
        }
        assert_eq!(font("Arial").name, "Helvetica");
        assert_eq!(font("Arial,Bold").name, "Helvetica-Bold");
        assert_eq!(font("Arial-BoldMT").name, "Helvetica-Bold");
        assert_eq!(font("Arial-ItalicMT").name, "Helvetica-Oblique");
        assert_eq!(font("Arial-BoldItalicMT").name, "Helvetica-BoldOblique");
        assert_eq!(font("TimesNewRoman").name, "Times-Roman");
        assert_eq!(font("TimesNewRomanPSMT").name, "Times-Roman");
        assert_eq!(font("TimesNewRoman,Bold").name, "Times-Bold");
        assert_eq!(font("TimesNewRomanPS-BoldMT").name, "Times-Bold");
        assert_eq!(font("TimesNewRomanPS-ItalicMT").name, "Times-Italic");
        assert_eq!(
            font("TimesNewRomanPS-BoldItalicMT").name,
            "Times-BoldItalic"
        );
        assert_eq!(font("CourierNew").name, "Courier");
        assert_eq!(font("CourierNewPSMT").name, "Courier");
        assert_eq!(font("CourierNewPS-BoldMT").name, "Courier-Bold");
        assert_eq!(font("CourierNewPS-ItalicMT").name, "Courier-Oblique");
        assert_eq!(
            font("CourierNewPS-BoldItalicMT").name,
            "Courier-BoldOblique"
        );
        assert_eq!(font("SymbolMT").name, "Symbol");
        assert_eq!(font("ZapfDingbats").name, "ZapfDingbats");
        assert_eq!(font("ABCDEF+Helvetica").name, "Helvetica");
        assert_eq!(font("XYZABC+Arial,Bold").name, "Helvetica-Bold");
        assert_eq!(font("Times New Roman,Bold").name, "Times-Bold");
        assert!(find("abcdef+Helvetica").is_none());
        assert!(find("ABCDE+Helvetica").is_none());
        assert!(find("Helvetica-Light").is_none());
        assert!(find("").is_none());
        for (alias, target) in ALIASES {
            assert_eq!(font(alias).name, target);
        }
    }
}
