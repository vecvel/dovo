//! Font matching: which face to draw with when a document names a font it doesn't embed.
//!
//! Names are normalized first (an `ABCDEF+` subset tag, separators, letter case, style words and
//! vendor suffixes such as `MT` or `PS` go), so `ABCDEF+TimesNewRomanPS-BoldItalicMT`,
//! `Times New Roman,BoldItalic` and the family `Times New Roman` with a bold italic style all
//! ask for the same face. Faces of the named family are ranked by style the way CSS font
//! matching does (italic, then width, then weight); when no face has the family, every face is
//! ranked by how close its metrics are: the widths of common characters, cap and x height, and
//! its class (serif, sans, monospaced, …).

use crate::catalog::Entry;
use crate::parse::Tag;

/// Weight (100–900), width class (1 ultra-condensed … 5 normal … 9 ultra-expanded) and slant.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Style {
    pub weight: u16,
    pub width: u16,
    pub italic: bool,
}

impl Default for Style {
    fn default() -> Style {
        Style { weight: 400, width: 5, italic: false }
    }
}

/// The broad design class of a face.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Class {
    #[default]
    Unknown,
    Serif,
    Sans,
    Mono,
    Script,
    Display,
    Symbol,
}

impl Class {
    pub fn as_str(self) -> &'static str {
        match self {
            Class::Unknown => "unknown",
            Class::Serif => "serif",
            Class::Sans => "sans",
            Class::Mono => "mono",
            Class::Script => "script",
            Class::Display => "display",
            Class::Symbol => "symbol",
        }
    }

    pub fn parse(s: &str) -> Option<Class> {
        Some(match s {
            "unknown" => Class::Unknown,
            "serif" => Class::Serif,
            "sans" => Class::Sans,
            "mono" => Class::Mono,
            "script" => Class::Script,
            "display" => Class::Display,
            "symbol" => Class::Symbol,
            _ => return None,
        })
    }
}

/// The characters whose widths describe a face for metric matching.
pub const PROBE: &str = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,";
pub const PROBE_LEN: usize = 65;

/// A face's metrics in thousandths of an em, for matching.
#[derive(Clone, Debug, PartialEq)]
pub struct Summary {
    pub ascent: i16,
    /// Negative below the baseline.
    pub descent: i16,
    /// 0 when unknown.
    pub cap_height: i16,
    /// 0 when unknown.
    pub x_height: i16,
    /// Degrees counter-clockwise from vertical.
    pub italic_angle: f32,
    /// The advance of each character of [`PROBE`], 0 for one the face lacks.
    pub widths: [u16; PROBE_LEN],
}

impl Default for Summary {
    fn default() -> Summary {
        Summary { ascent: 0, descent: 0, cap_height: 0, x_height: 0, italic_angle: 0.0, widths: [0; PROBE_LEN] }
    }
}

impl Summary {
    /// Widths from (character, width in thousandths of an em) pairs, such as a PDF font's
    /// `Widths` read through its encoding; characters outside [`PROBE`] are ignored.
    pub fn set_widths(&mut self, widths: impl IntoIterator<Item = (char, f32)>) {
        for (c, w) in widths {
            if let Some(i) = PROBE.chars().position(|p| p == c) {
                self.widths[i] = w.round().clamp(0.0, 65535.0) as u16;
            }
        }
    }

    /// How far apart two faces' metrics are: the mean relative difference of the widths both
    /// know, plus cap and x height differences in ems. `None` when they share no width.
    pub fn distance(&self, other: &Summary) -> Option<f32> {
        let mut diff = 0f32;
        let mut total = 0f32;
        for (&a, &b) in self.widths.iter().zip(&other.widths) {
            if a != 0 && b != 0 {
                diff += (a as f32 - b as f32).abs();
                total += a as f32;
            }
        }
        if total == 0.0 {
            return None;
        }
        let mut d = diff / total;
        for (a, b) in [(self.cap_height, other.cap_height), (self.x_height, other.x_height)] {
            if a != 0 && b != 0 {
                d += (a as f32 - b as f32).abs() / 1000.0;
            }
        }
        Some(d)
    }
}

/// A font name taken apart.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ParsedName {
    /// The family key: lower-case letters and digits, style words and vendor suffixes removed.
    pub family: String,
    /// The whole name's key, style words kept (`Arial Black` stays `arialblack`, its family key
    /// is `arial` with a black weight).
    pub full: String,
    pub style: Style,
    /// Whether the name said anything about the style.
    pub styled: bool,
}

/// The name without a PDF subset tag (six capital letters and `+`).
pub fn strip_subset_tag(name: &str) -> &str {
    match name.split_once('+') {
        Some((tag, rest)) if tag.len() == 6 && tag.bytes().all(|b| b.is_ascii_uppercase()) => rest,
        _ => name,
    }
}

/// The lookup key of a family name: lower-case letters and digits only, with any trailing vendor
/// suffix removed.
pub fn family_key(family: &str) -> String {
    let words = words(family);
    let mut keep = words.len();
    while keep > 1 && VENDOR.contains(&words[keep - 1].as_str()) {
        keep -= 1;
    }
    words[..keep].concat()
}

/// Suffixes foundries add to family or PostScript names that don't change the design.
const VENDOR: &[&str] = &["mt", "ps", "psmt", "std", "pro", "lt", "ot", "com"];

/// Splits a name into lower-case words at separators, case changes and digit runs
/// (`TimesNewRomanPS-BoldMT` → times new roman ps bold mt).
fn words(name: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let chars: Vec<char> = name.chars().collect();
    let mut cur = String::new();
    for (i, &c) in chars.iter().enumerate() {
        if !c.is_alphanumeric() {
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur));
            }
            continue;
        }
        if !cur.is_empty() {
            let p = chars[i - 1];
            let next_lower = chars.get(i + 1).is_some_and(|n| n.is_lowercase());
            let boundary = (p.is_lowercase() && c.is_uppercase())
                || (p.is_uppercase() && c.is_uppercase() && next_lower)
                || (p.is_ascii_digit() != c.is_ascii_digit());
            if boundary {
                out.push(std::mem::take(&mut cur));
            }
        }
        cur.extend(c.to_lowercase());
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

enum StyleWord {
    Weight(u16),
    Width(u16),
    Italic,
    /// Regular, Normal, Roman, Book, Plain: says the style is the default.
    Plain,
}

fn style_word(w: &str) -> Option<StyleWord> {
    use StyleWord::*;
    Some(match w {
        "thin" | "hairline" => Weight(100),
        "extralight" | "ultralight" => Weight(200),
        "light" => Weight(300),
        "regular" | "normal" | "roman" | "book" | "plain" | "upright" => Plain,
        "medium" => Weight(500),
        "semibold" | "demibold" | "demi" => Weight(600),
        "bold" | "bd" => Weight(700),
        "extrabold" | "ultrabold" => Weight(800),
        "black" | "heavy" | "ultra" => Weight(900),
        "ultracondensed" => Width(1),
        "extracondensed" => Width(2),
        "condensed" | "cond" | "narrow" | "compressed" => Width(3),
        "semicondensed" => Width(4),
        "semiexpanded" => Width(6),
        "expanded" | "extended" | "wide" => Width(7),
        "extraexpanded" => Width(8),
        "ultraexpanded" => Width(9),
        "italic" | "oblique" | "it" | "slanted" | "inclined" | "kursiv" => Italic,
        // Concatenated styles of lower-case names.
        "bolditalic" | "boldoblique" => return Some(Weight(700)),
        _ => return None,
    })
}

/// Takes a PostScript, PDF or family name apart into a family key and style.
pub fn parse_name(name: &str) -> ParsedName {
    let name = strip_subset_tag(name.trim());
    // PostScript and PDF names put the style after the first `-` or `,`.
    let (head, tail) = match name.find([',', '-']) {
        Some(p) => (&name[..p], &name[p + 1..]),
        None => (name, ""),
    };
    let mut style = Style::default();
    let mut styled = false;
    let mut family: Vec<String> = Vec::new();
    let mut full: Vec<String> = Vec::new();
    for (part, in_head) in [(head, true), (tail, false)] {
        let words = words(part);
        let mut i = 0;
        while i < words.len() {
            let w = words[i].as_str();
            // Two-word styles: Semi Bold, Extra Light, Ultra Condensed, …
            let pair = words.get(i + 1).filter(|_| matches!(w, "semi" | "demi" | "extra" | "ultra")).map(|n| format!("{w}{n}"));
            let (found, used) = match pair.as_deref().and_then(style_word) {
                Some(s) => (Some(s), 2),
                // A name's first word is always the family's (Light in a family named Light), and
                // Regular, Roman, Book … before the separator are too (Times New Roman).
                None => match style_word(w) {
                    _ if in_head && i == 0 => (None, 1),
                    Some(StyleWord::Plain) if in_head => (None, 1),
                    s => (s, 1),
                },
            };
            match found {
                Some(s) => {
                    styled = true;
                    match s {
                        StyleWord::Weight(x) => style.weight = x,
                        StyleWord::Width(x) => style.width = x,
                        StyleWord::Italic => style.italic = true,
                        StyleWord::Plain => {}
                    }
                    if w == "bolditalic" || w == "boldoblique" {
                        style.italic = true;
                    }
                    // Style words before the separator also belong to the full name.
                    if in_head {
                        full.extend(words[i..i + used].iter().cloned());
                    }
                }
                None => {
                    family.push(w.to_string());
                    full.push(w.to_string());
                }
            }
            i += used;
        }
    }
    let trim = |v: &mut Vec<String>| {
        while v.len() > 1 && v.last().is_some_and(|w| VENDOR.contains(&w.as_str())) {
            v.pop();
        }
    };
    trim(&mut family);
    trim(&mut full);
    ParsedName { family: family.concat(), full: full.concat(), style, styled }
}

/// What a document asks for.
#[derive(Clone, Debug, Default)]
pub struct Request {
    pub name: ParsedName,
    pub style: Style,
    pub class: Class,
    /// The document's own metrics for the font, when it has them (a PDF's widths and
    /// descriptor, or a standard font's AFM data).
    pub summary: Option<Summary>,
}

impl Request {
    /// A request for a PostScript, PDF or family name, with the style the name gives.
    pub fn new(name: &str) -> Request {
        let name = parse_name(name);
        let style = name.style;
        Request { name, style, class: Class::Unknown, summary: None }
    }

    /// A request for a standard 14 font: its family, style, class and AFM metrics.
    pub fn for_std14(font: &crate::std14::Std14Font) -> Request {
        let mut r = Request::new(font.name);
        r.style = Style { weight: font.weight, width: 5, italic: font.italic_angle != 0.0 };
        r.class = match font.family {
            "Times" => Class::Serif,
            "Helvetica" => Class::Sans,
            "Courier" => Class::Mono,
            _ => Class::Symbol,
        };
        let mut s = Summary {
            ascent: font.ascender,
            descent: font.descender,
            cap_height: font.cap_height,
            x_height: font.x_height,
            italic_angle: font.italic_angle,
            widths: [0; PROBE_LEN],
        };
        s.set_widths(PROBE.chars().filter_map(|c| {
            let name = crate::glyph_names::from_unicode(c)?;
            Some((c, font.width(name)? as f32))
        }));
        r.summary = Some(s);
        r
    }
}

/// Axis settings of a variable face.
pub type Axes = Vec<(Tag, f32)>;

/// The face chosen for a request.
#[derive(Clone, Debug)]
pub struct Match<'e> {
    pub entry: &'e Entry,
    /// Axis values for a variable face (weight, width, italic and slant as requested, within
    /// the axes' ranges); empty for a static one.
    pub axes: Axes,
    /// Whether the face has the requested family (otherwise it was chosen by metrics).
    pub same_family: bool,
}

const WGHT: Tag = Tag(*b"wght");
const WDTH: Tag = Tag(*b"wdth");
const ITAL: Tag = Tag(*b"ital");
const SLNT: Tag = Tag(*b"slnt");

/// `wdth` axis percentages for the width classes 1 to 9.
const WIDTH_PERCENT: [f32; 9] = [50.0, 62.5, 75.0, 87.5, 100.0, 112.5, 125.0, 150.0, 200.0];

/// The closest a face can come to the wanted style: (its style, axis values to use).
fn reach(entry: &Entry, want: Style) -> (Style, Axes) {
    let mut got = entry.style;
    let mut axes = Vec::new();
    for a in &entry.axes {
        if a.tag == WGHT {
            let v = (want.weight as f32).clamp(a.min, a.max);
            got.weight = v.round() as u16;
            axes.push((a.tag, v));
        } else if a.tag == WDTH {
            let v = WIDTH_PERCENT[(want.width.clamp(1, 9) - 1) as usize].clamp(a.min, a.max);
            got.width = WIDTH_PERCENT.iter().position(|&p| p >= v).map_or(9, |i| i as u16 + 1);
            axes.push((a.tag, v));
        } else if a.tag == ITAL {
            let v = (if want.italic { 1f32 } else { 0.0 }).clamp(a.min, a.max);
            got.italic = v >= 0.5;
            axes.push((a.tag, v));
        } else if a.tag == SLNT && want.italic != entry.style.italic {
            // Slant is counter-clockwise: a right-leaning italic is negative.
            let v = if want.italic { (-12f32).clamp(a.min, a.max) } else { 0f32.clamp(a.min, a.max) };
            got.italic = v != 0.0;
            axes.push((a.tag, v));
        }
    }
    (got, axes)
}

/// How far a weight is from the wanted one, in the order CSS font matching tries them.
fn weight_distance(want: u16, have: u16) -> u32 {
    let (w, h) = (want as i32, have as i32);
    let d = if w > 500 {
        if h >= w { h - w } else { 1000 + w - h }
    } else if w < 400 {
        if h <= w { w - h } else { 1000 + h - w }
    } else if h >= w && h <= 500 {
        h - w
    } else if h < w {
        1000 + w - h
    } else {
        2000 + h - 500
    };
    d as u32
}

/// How far a width class is from the wanted one: narrower first for normal or narrower
/// requests, wider first for wide ones.
fn width_distance(want: u16, have: u16) -> u32 {
    let (w, h) = (want as i32, have as i32);
    let d = if w <= 5 {
        if h <= w { 2 * (w - h) } else { 2 * (h - w) + 1 }
    } else if h >= w {
        2 * (h - w)
    } else {
        2 * (w - h) + 1
    };
    d as u32
}

fn style_score(want: Style, have: Style) -> u64 {
    (want.italic != have.italic) as u64 * 1_000_000 + width_distance(want.width, have.width) as u64 * 10_000 + weight_distance(want.weight, have.weight) as u64
}

/// The best face in `entries` for a request, or `None` when there are no entries.
pub fn best<'e>(request: &Request, entries: &'e [Entry]) -> Option<Match<'e>> {
    let key = &request.name;
    let family_of = |e: &Entry| -> u8 {
        // 2: the full name is the family (Arial Black); 1: the family without style words is.
        if !key.full.is_empty() && (e.family_key == key.full || parse_name(&e.postscript_name).full == key.full) {
            2
        } else if !key.family.is_empty() && (e.family_key == key.family || parse_name(&e.postscript_name).family == key.family) {
            1
        } else {
            0
        }
    };
    let tiers: Vec<u8> = entries.iter().map(family_of).collect();
    let top = tiers.iter().copied().max()?;
    // (score, entry, axis settings)
    let mut best: Option<(u64, usize, Axes)> = None;
    for (i, e) in entries.iter().enumerate() {
        if tiers[i] != top {
            continue;
        }
        // A full-name match already carries the style the name gave (Arial Black is black);
        // ask only for what the request adds.
        let mut want = request.style;
        if top == 2 && key.full != key.family {
            if key.style.weight == want.weight {
                want.weight = e.style.weight;
            }
            if key.style.width == want.width {
                want.width = e.style.width;
            }
        }
        let (got, axes) = reach(e, want);
        let mut score = style_score(want, got);
        if top == 0 {
            // No family: metrics decide, then class, then style.
            let metric = match (&request.summary, &e.summary) {
                (Some(a), b) => a.distance(b).unwrap_or(1.0),
                (None, _) => 1.0,
            };
            let class = request.class != Class::Unknown && e.class != Class::Unknown && request.class != e.class;
            score = (want.italic != got.italic) as u64 * 1_000_000
                + class as u64 * 300_000
                + (metric * 1_000_000.0) as u64
                + width_distance(want.width, got.width) as u64 * 1_000
                + weight_distance(want.weight, got.weight) as u64 * 10;
        }
        if best.as_ref().is_none_or(|b| score < b.0) {
            best = Some((score, i, axes));
        }
    }
    best.map(|(_, i, axes)| Match { entry: &entries[i], axes, same_family: top > 0 })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(name: &str) -> (String, String, Style) {
        let p = parse_name(name);
        (p.family, p.full, p.style)
    }

    fn style(weight: u16, width: u16, italic: bool) -> Style {
        Style { weight, width, italic }
    }

    #[test]
    fn names() {
        assert_eq!(parsed("ABCDEF+TimesNewRomanPS-BoldItalicMT"), ("timesnewroman".into(), "timesnewroman".into(), style(700, 5, true)));
        assert_eq!(parsed("Times New Roman,BoldItalic"), ("timesnewroman".into(), "timesnewroman".into(), style(700, 5, true)));
        assert_eq!(parsed("ArialMT"), ("arial".into(), "arial".into(), style(400, 5, false)));
        assert_eq!(parsed("Arial-BoldMT").2, style(700, 5, false));
        assert_eq!(parsed("Arial Black"), ("arial".into(), "arialblack".into(), style(900, 5, false)));
        assert_eq!(parsed("HelveticaNeue-CondensedBold"), ("helveticaneue".into(), "helveticaneue".into(), style(700, 3, false)));
        assert_eq!(parsed("OpenSans-SemiBoldItalic"), ("opensans".into(), "opensans".into(), style(600, 5, true)));
        assert_eq!(parsed("Roboto_Condensed-ExtraLight").2, style(200, 3, false));
        assert_eq!(parsed("SourceSansPro-It"), ("sourcesans".into(), "sourcesans".into(), style(400, 5, true)));
        assert_eq!(parsed("Helvetica-Oblique").2, style(400, 5, true));
        assert_eq!(parsed("Calibri").0, "calibri");
        assert_eq!(parsed("Source Sans 3").0, "sourcesans3");
        // A subset tag must be exactly six capitals.
        assert_eq!(parsed("ABC+Foo").0, "abcfoo");
        assert_eq!(family_key("Times New Roman PS MT"), "timesnewroman");
        assert_eq!(family_key("Myriad Pro"), "myriad");
    }

    #[test]
    fn weights_follow_css_order() {
        // Bold asked: heavier first, then lighter.
        assert!(weight_distance(700, 800) < weight_distance(700, 600));
        // Light asked: lighter first.
        assert!(weight_distance(300, 200) < weight_distance(300, 400));
        // Regular asked: 500 before lighter, lighter before heavier than 500.
        assert!(weight_distance(400, 500) < weight_distance(400, 300));
        assert!(weight_distance(400, 300) < weight_distance(400, 600));
        assert!(width_distance(5, 4) < width_distance(5, 6));
        assert!(width_distance(7, 8) < width_distance(7, 6));
    }
}
