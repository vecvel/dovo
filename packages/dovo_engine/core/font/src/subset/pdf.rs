//! What a PDF font dictionary needs beside the font program: the widths (`/W` of a CID font,
//! `/FirstChar` `/LastChar` `/Widths` of a simple font) and the ToUnicode CMap. Widths are in PDF
//! glyph space (1000 units per em).

use std::collections::BTreeMap;
use std::fmt::Write;

/// One element of a CID font's `/W` array.
#[derive(Clone, Debug, PartialEq)]
pub enum WidthRun {
    /// `c [w1 w2 …]`: consecutive CIDs from `first`.
    List { first: u32, widths: Vec<f32> },
    /// `c_first c_last w`: a range of CIDs with one width.
    Range { first: u32, last: u32, width: f32 },
}

/// Font units to PDF glyph space, rounded to 1/1000 of a unit.
pub fn to_glyph_space(v: f32, units_per_em: u16) -> f32 {
    (v * 1000.0 / units_per_em as f32 * 1000.0).round() / 1000.0
}

/// A compact `/W` array from (CID, width) pairs: runs of three or more equal widths become
/// ranges, the rest lists of consecutive CIDs. CIDs whose width equals `default` (the font's
/// `/DW`) are left out.
pub fn cid_widths(widths: &[(u32, f32)], default: f32) -> Vec<WidthRun> {
    let mut w: Vec<(u32, f32)> = widths.iter().copied().filter(|&(_, x)| x != default).collect();
    w.sort_by_key(|p| p.0);
    w.dedup_by_key(|p| p.0);
    let mut runs: Vec<WidthRun> = Vec::new();
    let mut i = 0;
    while i < w.len() {
        // A range of equal widths over consecutive CIDs.
        let mut j = i;
        while j + 1 < w.len() && w[j + 1].0 == w[j].0 + 1 && w[j + 1].1 == w[i].1 {
            j += 1;
        }
        if j - i >= 2 {
            runs.push(WidthRun::Range { first: w[i].0, last: w[j].0, width: w[i].1 });
            i = j + 1;
            continue;
        }
        match runs.last_mut() {
            Some(WidthRun::List { first, widths }) if *first + widths.len() as u32 == w[i].0 => widths.push(w[i].1),
            _ => runs.push(WidthRun::List { first: w[i].0, widths: vec![w[i].1] }),
        }
        i += 1;
    }
    runs
}

fn number(out: &mut String, v: f32) {
    if v.fract() == 0.0 {
        let _ = write!(out, "{}", v as i64);
    } else {
        let s = format!("{v:.3}");
        out.push_str(s.trim_end_matches('0').trim_end_matches('.'));
    }
}

/// The `/W` array in PDF syntax.
pub fn write_w(runs: &[WidthRun]) -> String {
    let mut out = String::from("[");
    for (k, r) in runs.iter().enumerate() {
        if k > 0 {
            out.push(' ');
        }
        match r {
            WidthRun::List { first, widths } => {
                let _ = write!(out, "{first} [");
                for (i, w) in widths.iter().enumerate() {
                    if i > 0 {
                        out.push(' ');
                    }
                    number(&mut out, *w);
                }
                out.push(']');
            }
            WidthRun::Range { first, last, width } => {
                let _ = write!(out, "{first} {last} ");
                number(&mut out, *width);
            }
        }
    }
    out.push(']');
    out
}

/// A simple font's `/FirstChar`, `/LastChar` and `/Widths` (0 for codes between without a glyph).
pub fn simple_widths(widths: &[(u8, f32)]) -> Option<(u8, u8, Vec<f32>)> {
    let first = widths.iter().map(|w| w.0).min()?;
    let last = widths.iter().map(|w| w.0).max()?;
    let mut out = vec![0.0; (last - first) as usize + 1];
    for &(c, w) in widths {
        out[(c - first) as usize] = w;
    }
    Some((first, last, out))
}

/// A ToUnicode CMap: each code (of `code_bytes` bytes: 1 for simple fonts, 2 for Identity-H CID
/// fonts) to its text. Consecutive codes whose single-character texts are consecutive become
/// ranges; blocks hold at most 100 entries, as the CMap format requires.
pub fn to_unicode_cmap(map: &BTreeMap<u32, String>, code_bytes: u8) -> Vec<u8> {
    let hex_code = |c: u32| -> String {
        if code_bytes == 1 { format!("<{:02X}>", c & 0xFF) } else { format!("<{:04X}>", c & 0xFFFF) }
    };
    let hex_text = |s: &str| -> String {
        let mut h = String::from("<");
        for u in s.encode_utf16() {
            let _ = write!(h, "{u:04X}");
        }
        h.push('>');
        h
    };
    // Ranges: consecutive codes with consecutive single-unit texts, not crossing a 256 boundary.
    let entries: Vec<(u32, &String)> = map.iter().filter(|(_, s)| !s.is_empty()).map(|(c, s)| (*c, s)).collect();
    let mut ranges: Vec<(u32, u32, String)> = Vec::new();
    let mut chars: Vec<(u32, String)> = Vec::new();
    let mut i = 0;
    while i < entries.len() {
        let unit = |s: &str| -> Option<u16> {
            let mut it = s.encode_utf16();
            let u = it.next()?;
            it.next().is_none().then_some(u)
        };
        let mut j = i;
        if let Some(u0) = unit(entries[i].1) {
            while j + 1 < entries.len()
                && entries[j + 1].0 == entries[j].0 + 1
                && entries[j + 1].0 & !0xFF == entries[i].0 & !0xFF
                && unit(entries[j + 1].1) == Some(u0.wrapping_add((j + 1 - i) as u16))
            {
                j += 1;
            }
        }
        if j > i {
            ranges.push((entries[i].0, entries[j].0, hex_text(entries[i].1)));
        } else {
            chars.push((entries[i].0, hex_text(entries[i].1)));
        }
        i = j + 1;
    }
    let mut out = String::new();
    out.push_str("/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n");
    out.push_str("/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n");
    out.push_str("/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n");
    out.push_str("1 begincodespacerange\n");
    out.push_str(if code_bytes == 1 { "<00> <FF>\n" } else { "<0000> <FFFF>\n" });
    out.push_str("endcodespacerange\n");
    for block in chars.chunks(100) {
        let _ = writeln!(out, "{} beginbfchar", block.len());
        for (c, t) in block {
            let _ = writeln!(out, "{} {t}", hex_code(*c));
        }
        out.push_str("endbfchar\n");
    }
    for block in ranges.chunks(100) {
        let _ = writeln!(out, "{} beginbfrange", block.len());
        for (a, b, t) in block {
            let _ = writeln!(out, "{} {} {t}", hex_code(*a), hex_code(*b));
        }
        out.push_str("endbfrange\n");
    }
    out.push_str("endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n");
    out.into_bytes()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn w_array_ranges_and_lists() {
        let w = [(1, 500.0), (2, 500.0), (3, 500.0), (4, 250.0), (5, 333.5), (10, 600.0), (11, 1000.0)];
        let runs = cid_widths(&w, 1000.0);
        assert_eq!(write_w(&runs), "[1 3 500 4 [250 333.5] 10 [600]]");
    }

    #[test]
    fn to_unicode_blocks() {
        let mut m = BTreeMap::new();
        for (c, ch) in [(0x41u32, "A"), (0x42, "B"), (0x43, "C"), (0x50, "ffi"), (0x51, "\u{1F600}")] {
            m.insert(c, ch.to_string());
        }
        let s = String::from_utf8(to_unicode_cmap(&m, 1)).unwrap();
        assert!(s.contains("1 beginbfrange\n<41> <43> <0041>\nendbfrange"));
        assert!(s.contains("<50> <006600660069>"));
        assert!(s.contains("<51> <D83DDE00>"));
    }
}
