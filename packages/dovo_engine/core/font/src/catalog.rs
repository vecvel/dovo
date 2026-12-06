//! The font catalog: every face Dovo can download or has installed, with what matching needs
//! (family, style, class, axes and a metrics summary), and the content-addressed store that holds
//! the files.
//!
//! The catalog is a UTF-8 text file, one face per line after a `dovo-font-catalog 1` header,
//! twelve tab-separated fields:
//!
//! ```text
//! sha256  bytes  face-index  file  postscript-name  family  subfamily
//! "weight width italic"  class  "ascent descent cap-height x-height italic-angle"
//! widths (65, of matching::PROBE)  axes ("tag:min:default:max …" or "-")
//! ```
//!
//! Metrics are in thousandths of an em. A file is stored under its SHA-256 (see [`store_path`]),
//! so one file serves every catalog line that names it and a download is checked by its name.

use crate::error::{Error, Result};
use crate::font::Font;
use crate::matching::{self, Class, Match, PROBE, PROBE_LEN, Request, Style, Summary};
use crate::parse::Tag;
use crate::tables::name;
use dovo_base::digest;

pub const HEADER: &str = "dovo-font-catalog 1";

/// Catalogs past this many faces are refused.
const MAX_ENTRIES: usize = 1 << 20;

/// A variation axis's range.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AxisRange {
    pub tag: Tag,
    pub min: f32,
    pub default: f32,
    pub max: f32,
}

/// One face of a font file.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub sha256: [u8; 32],
    /// The file's size.
    pub bytes: u64,
    /// The face's index in a collection, 0 otherwise.
    pub index: u32,
    /// The file's path at its source, such as `ofl/roboto/Roboto[wdth,wght].ttf`.
    pub file: String,
    pub postscript_name: String,
    pub family: String,
    pub subfamily: String,
    /// [`matching::family_key`] of `family`.
    pub family_key: String,
    /// The default instance's style for a variable face.
    pub style: Style,
    pub class: Class,
    pub axes: Vec<AxisRange>,
    pub summary: Summary,
}

impl Entry {
    /// The catalog entry of a parsed face; `file` is the file as stored (hashed and sized),
    /// `source_path` its path at its source, `class` overrides the class read from the font (the
    /// catalog source may know better).
    pub fn new(font: &Font, file: &[u8], index: u32, source_path: &str, class: Option<Class>) -> Entry {
        let m = font.metrics(&[]);
        let per_em = 1000.0 / m.units_per_em.max(1) as f32;
        let em = |v: f32| (v * per_em).round().clamp(-32768.0, 32767.0) as i16;
        let mut summary = Summary {
            ascent: em(m.ascent),
            descent: em(m.descent),
            cap_height: m.cap_height.map_or(0, em),
            x_height: m.x_height.map_or(0, em),
            italic_angle: m.italic_angle,
            widths: [0; PROBE_LEN],
        };
        summary.set_widths(PROBE.chars().filter_map(|c| {
            let g = font.glyph(c)?;
            Some((c, font.advance(g, &[]).ok()? * per_em))
        }));
        let family = font.name(name::TYPOGRAPHIC_FAMILY).or_else(|| font.name(name::FAMILY)).unwrap_or_default();
        let subfamily = font.name(name::TYPOGRAPHIC_SUBFAMILY).or_else(|| font.name(name::SUBFAMILY)).unwrap_or_default();
        Entry {
            sha256: digest::sha256(file),
            bytes: file.len() as u64,
            index,
            file: clean(source_path),
            postscript_name: clean(&font.name(name::POSTSCRIPT_NAME).unwrap_or_default()),
            family_key: matching::family_key(&family),
            family: clean(&family),
            subfamily: clean(&subfamily),
            style: Style { weight: m.weight.clamp(1, 1000), width: m.width.clamp(1, 9), italic: m.italic || m.italic_angle != 0.0 },
            // A fixed-pitch face is monospaced whatever its source calls it.
            class: if m.fixed_pitch { Class::Mono } else { class.unwrap_or_else(|| class_of(font, false, &m.panose)) },
            axes: font.axes().iter().map(|a| AxisRange { tag: a.tag, min: a.min, default: a.default, max: a.max }).collect(),
            summary,
        }
    }

    /// Where the file lives in a store (see [`store_path`]).
    pub fn store_path(&self) -> String {
        let ext = self.file.rsplit_once('.').map_or("bin", |(_, e)| e);
        store_path(&self.sha256, ext)
    }

    /// The entry's catalog line, line break included.
    pub fn line(&self) -> String {
        use std::fmt::Write;
        let mut out = String::new();
        let s = &self.summary;
        let _ = write!(
            out,
            "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{} {} {}\t{}\t{} {} {} {} {}\t",
            digest::hex(&self.sha256),
            self.bytes,
            self.index,
            self.file,
            self.postscript_name,
            self.family,
            self.subfamily,
            self.style.weight,
            self.style.width,
            self.style.italic as u8,
            self.class.as_str(),
            s.ascent,
            s.descent,
            s.cap_height,
            s.x_height,
            s.italic_angle,
        );
        for (i, w) in s.widths.iter().enumerate() {
            let _ = write!(out, "{}{w}", if i == 0 { "" } else { " " });
        }
        out.push('\t');
        if self.axes.is_empty() {
            out.push('-');
        }
        for (i, a) in self.axes.iter().enumerate() {
            let _ = write!(out, "{}{}:{}:{}:{}", if i == 0 { "" } else { " " }, a.tag, a.min, a.default, a.max);
        }
        out.push('\n');
        out
    }

    fn read(line: &str) -> Result<Entry> {
        let bad = |what: &'static str| Error::Malformed(what);
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() != 12 {
            return Err(bad("catalog line fields"));
        }
        let sha = unhex(f[0]).ok_or(bad("catalog sha256"))?;
        let nums = |s: &str, n: usize| -> Option<Vec<f32>> {
            let v: Vec<f32> = s.split(' ').map(|x| x.parse().ok()).collect::<Option<_>>()?;
            (v.len() == n && v.iter().all(|x| x.is_finite())).then_some(v)
        };
        let st = nums(f[7], 3).ok_or(bad("catalog style"))?;
        let mt = nums(f[9], 5).ok_or(bad("catalog metrics"))?;
        let wd = nums(f[10], PROBE_LEN).ok_or(bad("catalog widths"))?;
        let mut widths = [0u16; PROBE_LEN];
        for (w, v) in widths.iter_mut().zip(&wd) {
            *w = v.clamp(0.0, 65535.0) as u16;
        }
        let i16_of = |v: f32| v.clamp(-32768.0, 32767.0) as i16;
        let mut axes = Vec::new();
        if f[11] != "-" {
            for a in f[11].split(' ') {
                let p: Vec<&str> = a.split(':').collect();
                let v: Option<Vec<f32>> = p.get(1..4).and_then(|r| r.iter().map(|x| x.parse().ok()).collect());
                match (p.len(), v) {
                    (4, Some(v)) if v.iter().all(|x: &f32| x.is_finite()) && v[0] <= v[1] && v[1] <= v[2] => {
                        axes.push(AxisRange { tag: Tag::from_str_lossy(p[0]), min: v[0], default: v[1], max: v[2] })
                    }
                    _ => return Err(bad("catalog axes")),
                }
            }
        }
        Ok(Entry {
            sha256: sha,
            bytes: f[1].parse().map_err(|_| bad("catalog size"))?,
            index: f[2].parse().map_err(|_| bad("catalog face index"))?,
            file: f[3].to_string(),
            postscript_name: f[4].to_string(),
            family: f[5].to_string(),
            subfamily: f[6].to_string(),
            family_key: matching::family_key(f[5]),
            style: Style { weight: st[0].clamp(1.0, 1000.0) as u16, width: st[1].clamp(1.0, 9.0) as u16, italic: st[2] != 0.0 },
            class: Class::parse(f[8]).ok_or(bad("catalog class"))?,
            axes,
            summary: Summary {
                ascent: i16_of(mt[0]),
                descent: i16_of(mt[1]),
                cap_height: i16_of(mt[2]),
                x_height: i16_of(mt[3]),
                italic_angle: mt[4],
                widths,
            },
        })
    }
}

/// The class a font gives itself: monospaced from `post`, else PANOSE, else the `OS/2` family
/// class.
fn class_of(font: &Font, fixed_pitch: bool, panose: &[u8; 10]) -> Class {
    if fixed_pitch || (panose[0] == 2 && panose[3] == 9) {
        return Class::Mono;
    }
    match panose[0] {
        2 => match panose[1] {
            2..=10 => return Class::Serif,
            11..=15 => return Class::Sans,
            _ => {}
        },
        3 => return Class::Script,
        4 => return Class::Display,
        5 => return Class::Symbol,
        _ => {}
    }
    match font.os2.map_or(0, |o| o.family_class >> 8) {
        1..=5 | 7 => Class::Serif,
        8 => Class::Sans,
        9 => Class::Display,
        10 => Class::Script,
        12 => Class::Symbol,
        _ => Class::Unknown,
    }
}

/// A store's path for a file: the first two hex digits of its SHA-256 as a directory, then the
/// whole digest and the file's extension (`3f/3fa4…e1.ttf`).
pub fn store_path(sha256: &[u8; 32], ext: &str) -> String {
    let h = digest::hex(sha256);
    let ext: String = ext.chars().filter(|c| c.is_ascii_alphanumeric()).map(|c| c.to_ascii_lowercase()).collect();
    format!("{}/{h}.{ext}", &h[..2])
}

/// A name without tabs or line breaks, which would break the catalog's lines.
fn clean(s: &str) -> String {
    s.chars().map(|c| if c.is_control() { ' ' } else { c }).collect::<String>().trim().to_string()
}

fn unhex(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, o) in out.iter_mut().enumerate() {
        *o = u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()?;
    }
    Some(out)
}

/// A list of faces.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Catalog {
    pub entries: Vec<Entry>,
}

impl Catalog {
    pub fn parse(text: &str) -> Result<Catalog> {
        let mut lines = text.lines();
        if lines.next().map(str::trim_end) != Some(HEADER) {
            return Err(Error::Unsupported("not a font catalog"));
        }
        let mut entries = Vec::new();
        for line in lines.filter(|l| !l.is_empty()) {
            if entries.len() == MAX_ENTRIES {
                return Err(Error::Limit("catalog entries"));
            }
            entries.push(Entry::read(line)?);
        }
        Ok(Catalog { entries })
    }

    /// The catalog's text, entries in their order.
    pub fn write(&self) -> String {
        let mut out = format!("{HEADER}\n");
        for e in &self.entries {
            out.push_str(&e.line());
        }
        out
    }

    /// The best face for a request (see [`matching::best`]).
    pub fn best(&self, request: &Request) -> Option<Match<'_>> {
        matching::best(request, &self.entries)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(family: &str, ps: &str, style: Style, class: Class, widths: &[(char, f32)]) -> Entry {
        let mut summary = Summary { ascent: 900, descent: -200, cap_height: 700, x_height: 500, ..Default::default() };
        summary.set_widths(widths.iter().copied());
        Entry {
            sha256: digest::sha256(ps.as_bytes()),
            bytes: 1000,
            index: 0,
            file: format!("{ps}.ttf"),
            postscript_name: ps.into(),
            family: family.into(),
            subfamily: "Regular".into(),
            family_key: matching::family_key(family),
            style,
            class,
            axes: Vec::new(),
            summary,
        }
    }

    fn style(weight: u16, italic: bool) -> Style {
        Style { weight, width: 5, italic }
    }

    #[test]
    fn writes_and_reads_back() {
        let mut e = entry("Some Sans", "SomeSans-Bold", style(700, false), Class::Sans, &[('a', 556.0), (' ', 278.0)]);
        e.axes.push(AxisRange { tag: Tag(*b"wght"), min: 100.0, default: 400.0, max: 900.0 });
        let c = Catalog { entries: vec![e, entry("Other", "Other-Italic", style(400, true), Class::Serif, &[])] };
        let text = c.write();
        assert!(text.starts_with("dovo-font-catalog 1\n"));
        assert_eq!(Catalog::parse(&text).unwrap(), c);
        assert!(Catalog::parse("something else\n").is_err());
        assert!(Catalog::parse(&text.replace("sans\t", "sans\tx\t")).is_err());
    }

    #[test]
    fn store_paths() {
        let sha = digest::sha256(b"abc");
        assert_eq!(store_path(&sha, "TTF"), "ba/ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad.ttf");
    }

    #[test]
    fn matches_by_family_then_style() {
        let c = Catalog {
            entries: vec![
                entry("Arial", "ArialMT", style(400, false), Class::Sans, &[]),
                entry("Arial", "Arial-BoldMT", style(700, false), Class::Sans, &[]),
                entry("Arial", "Arial-ItalicMT", style(400, true), Class::Sans, &[]),
                entry("Arial Black", "Arial-Black", style(900, false), Class::Sans, &[]),
                entry("Times New Roman", "TimesNewRomanPSMT", style(400, false), Class::Serif, &[]),
            ],
        };
        let ps = |name: &str| c.best(&Request::new(name)).map(|m| m.entry.postscript_name.as_str());
        assert_eq!(ps("ABCDEF+Arial,Bold"), Some("Arial-BoldMT"));
        assert_eq!(ps("Arial-BoldItalicMT"), Some("Arial-ItalicMT"));
        assert_eq!(ps("Arial Black"), Some("Arial-Black"));
        assert_eq!(ps("TimesNewRomanPS-BoldMT"), Some("TimesNewRomanPSMT"));
        let m = c.best(&Request::new("Arial")).unwrap();
        assert!(m.same_family);
    }

    #[test]
    fn variable_faces_get_axis_values() {
        let mut e = entry("Some Sans", "SomeSans-Regular", style(400, false), Class::Sans, &[]);
        e.axes.push(AxisRange { tag: Tag(*b"wght"), min: 100.0, default: 400.0, max: 800.0 });
        e.axes.push(AxisRange { tag: Tag(*b"wdth"), min: 75.0, default: 100.0, max: 100.0 });
        let c = Catalog { entries: vec![e] };
        let m = c.best(&Request::new("SomeSans-CondensedBlack")).unwrap();
        assert_eq!(m.axes, vec![(Tag(*b"wght"), 800.0), (Tag(*b"wdth"), 75.0)]);
    }

    #[test]
    fn standard_fonts_match_by_metrics() {
        // Without the family, Helvetica's widths pick the sans face whose widths are closest.
        let helvetica = crate::std14::find("Helvetica-Bold").unwrap();
        let widths = |f: &crate::std14::Std14Font, scale: f32| -> Vec<(char, f32)> {
            PROBE.chars().filter_map(|c| Some((c, f.width(crate::glyph_names::from_unicode(c)?)? as f32 * scale))).collect()
        };
        let times = crate::std14::find("Times-Bold").unwrap();
        let c = Catalog {
            entries: vec![
                entry("Like Helvetica", "LikeHelvetica-Bold", style(700, false), Class::Sans, &widths(helvetica, 1.0)),
                entry("Wide Sans", "WideSans-Bold", style(700, false), Class::Sans, &widths(helvetica, 1.15)),
                entry("Like Times", "LikeTimes-Bold", style(700, false), Class::Serif, &widths(times, 1.0)),
            ],
        };
        let m = c.best(&Request::for_std14(helvetica)).unwrap();
        assert_eq!(m.entry.postscript_name, "LikeHelvetica-Bold");
        assert!(!m.same_family);
        let m = c.best(&Request::for_std14(times)).unwrap();
        assert_eq!(m.entry.postscript_name, "LikeTimes-Bold");
    }

    #[test]
    fn standard_fonts_find_their_stand_ins_in_the_google_catalog() {
        // The checked-in catalog (tool/font/gen_catalog.py): by metrics alone, each standard
        // font picks its metric-compatible family, in the right style.
        let c = Catalog::parse(include_str!("../data/google_fonts.catalog")).unwrap();
        let pick = |name: &str| {
            let m = c.best(&Request::for_std14(crate::std14::find(name).unwrap())).unwrap();
            assert!(!m.same_family);
            let weight = m.axes.iter().find(|a| a.0 == Tag(*b"wght")).map_or(m.entry.style.weight, |a| a.1 as u16);
            (m.entry.postscript_name.clone(), weight)
        };
        assert_eq!(pick("Helvetica"), ("Arimo-Regular".into(), 400));
        assert_eq!(pick("Helvetica-Bold"), ("Arimo-Regular".into(), 700));
        assert_eq!(pick("Helvetica-BoldOblique"), ("Arimo-Italic".into(), 700));
        assert_eq!(pick("Times-Roman"), ("Tinos-Regular".into(), 400));
        assert_eq!(pick("Times-BoldItalic"), ("Tinos-BoldItalic".into(), 700));
        assert_eq!(pick("Courier"), ("Cousine-Regular".into(), 400));
        assert_eq!(pick("Courier-Oblique"), ("Cousine-Italic".into(), 400));
    }
}
