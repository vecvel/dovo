//! Matroska WebVTT cue conversion (`S_TEXT/WEBVTT`, `D_WEBVTT/*`) to the SRT/ASS-tag form the
//! engine's subtitle renderer takes, matching `SubtitleFiles.matroskaWebVtt`.

fn named_colour(s: &str) -> Option<u32> {
    Some(match s {
        "white" => 0xFFFFFF,
        "black" | "transparent" => 0x000000,
        "red" => 0xFF0000,
        "green" => 0x008000,
        "lime" => 0x00FF00,
        "blue" => 0x0000FF,
        "yellow" => 0xFFFF00,
        "cyan" | "aqua" => 0x00FFFF,
        "magenta" | "fuchsia" => 0xFF00FF,
        "silver" => 0xC0C0C0,
        "gray" | "grey" => 0x808080,
        "maroon" => 0x800000,
        "olive" => 0x808000,
        "navy" => 0x000080,
        "purple" => 0x800080,
        "teal" => 0x008080,
        "orange" => 0xFFA500,
        "pink" => 0xFFC0CB,
        "greenyellow" => 0xADFF2F,
        "gold" => 0xFFD700,
        "brown" => 0xA52A2A,
        "violet" => 0xEE82EE,
        _ => return None,
    })
}

fn trim_ws(s: &str) -> &str {
    s.trim_matches(|c: char| c == ' ' || c.is_whitespace())
}

pub fn colour_rgb(raw: &str) -> Option<u32> {
    let s = trim_ws(raw).to_ascii_lowercase();
    let s = s.trim_matches(|c| c == '"' || c == '\'');
    if let Some(v) = named_colour(s) {
        return Some(v);
    }
    if s.starts_with('#') || (s.len() == 6 && u32::from_str_radix(s, 16).is_ok()) {
        let hex = s.strip_prefix('#').unwrap_or(s);
        let v = u32::from_str_radix(hex, 16).ok()?;
        return match hex.len() {
            3 => Some(((v >> 8) & 0xF) * 0x110000 | ((v >> 4) & 0xF) * 0x1100 | (v & 0xF) * 0x11),
            6 => Some(v),
            8 => Some(v >> 8),
            _ => None,
        };
    }
    if s.starts_with("rgb") {
        let open = s.find('(')?;
        let close = s.find(')')?;
        if open >= close {
            return None;
        }
        let parts: Vec<&str> = s[open + 1..close].split(',').map(trim_ws).collect();
        if parts.len() < 3 {
            return None;
        }
        let mut c = [0u32; 3];
        for (i, p) in parts[..3].iter().enumerate() {
            c[i] = if let Some(pct) = p.strip_suffix('%') {
                let v = pct.parse::<f64>().unwrap_or(0.0) * 2.55;
                v.clamp(0.0, 255.0) as u32
            } else {
                p.parse::<i64>().unwrap_or(0).clamp(0, 255) as u32
            };
        }
        return Some(c[0] << 16 | c[1] << 8 | c[2]);
    }
    None
}

pub fn colour_ass(rgb: u32) -> String {
    format!("&H{:02X}{:02X}{:02X}&", rgb & 0xFF, (rgb >> 8) & 0xFF, (rgb >> 16) & 0xFF)
}

fn is_known_tag(name: &str) -> bool {
    matches!(
        name,
        "i" | "em"
            | "b"
            | "strong"
            | "u"
            | "s"
            | "strike"
            | "del"
            | "br"
            | "rt"
            | "rp"
            | "font"
            | "c"
            | "span"
            | "v"
            | "lang"
            | "ruby"
            | "p"
            | "div"
            | "small"
            | "big"
            | "sub"
            | "sup"
            | "a"
            | "center"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "h5"
            | "h6"
            | "html"
            | "body"
            | "head"
            | "title"
            | "sync"
            | "sami"
            | "ul"
            | "li"
            | "ol"
            | "q"
            | "tt"
            | "dfn"
            | "abbr"
            | "cite"
            | "code"
            | "kbd"
            | "samp"
            | "var"
            | "ins"
            | "mark"
    )
}

fn attribute<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
    let lower = tag.to_ascii_lowercase();
    if lower.len() != tag.len() {
        // Fallback if non-ASCII changed byte lengths.
        return attribute_chars(tag, name);
    }
    let mut search = 0usize;
    while let Some(rel) = lower[search..].find(name) {
        let start = search + rel;
        let end = start + name.len();
        search = end;
        if start > 0 {
            let before = lower.as_bytes()[start - 1];
            if !matches!(before, b' ' | b'\t' | b'\n') {
                continue;
            }
        }
        let mut j = end;
        while j < lower.len() && lower.as_bytes()[j] == b' ' {
            j += 1;
        }
        if j >= lower.len() || lower.as_bytes()[j] != b'=' {
            continue;
        }
        j += 1;
        while j < lower.len() && lower.as_bytes()[j] == b' ' {
            j += 1;
        }
        if j >= lower.len() {
            return Some("");
        }
        let rest = &tag[j..];
        let q = rest.as_bytes()[0];
        if q == b'"' || q == b'\'' {
            let inner = &rest[1..];
            let qchar = q as char;
            return Some(inner.split(qchar).next().unwrap_or(inner));
        }
        let end_val = rest.find([' ', '>', '\t']).unwrap_or(rest.len());
        return Some(&rest[..end_val]);
    }
    None
}

fn attribute_chars<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
    let bytes = tag.as_bytes();
    let nbytes = name.as_bytes();
    let mut i = 0;
    while i + nbytes.len() <= bytes.len() {
        let matches = bytes[i..i + nbytes.len()].iter().zip(nbytes).all(|(a, b)| a.to_ascii_lowercase() == *b);
        if !matches {
            i += 1;
            continue;
        }
        if i > 0 && !matches!(bytes[i - 1], b' ' | b'\t' | b'\n') {
            i += 1;
            continue;
        }
        let mut j = i + nbytes.len();
        while j < bytes.len() && bytes[j] == b' ' {
            j += 1;
        }
        if j >= bytes.len() || bytes[j] != b'=' {
            i += nbytes.len();
            continue;
        }
        j += 1;
        while j < bytes.len() && bytes[j] == b' ' {
            j += 1;
        }
        if j >= bytes.len() {
            return Some("");
        }
        let rest = &tag[j..];
        let q = bytes[j];
        if q == b'"' || q == b'\'' {
            let qchar = q as char;
            let inner = &rest[1..];
            return Some(inner.split(qchar).next().unwrap_or(inner));
        }
        let end_val = rest.find([' ', '>', '\t']).unwrap_or(rest.len());
        return Some(&rest[..end_val]);
    }
    None
}

fn css_value<'a>(css: &'a str, property: &str) -> Option<&'a str> {
    for part in css.split(';') {
        let (k, v) = part.split_once(':')?;
        if trim_ws(k).eq_ignore_ascii_case(property) {
            return Some(trim_ws(v));
        }
    }
    None
}

fn entity(name: &str) -> Option<String> {
    match name {
        "amp" => Some("&".to_string()),
        "lt" => Some("<".to_string()),
        "gt" => Some(">".to_string()),
        "quot" => Some("\"".to_string()),
        "apos" => Some("'".to_string()),
        "nbsp" => Some("\\h".to_string()),
        "lrm" => Some("\u{200E}".to_string()),
        "rlm" => Some("\u{200F}".to_string()),
        _ => {
            if let Some(hex) = name.strip_prefix("#x") {
                u32::from_str_radix(hex, 16).ok().and_then(char::from_u32).map(|c| c.to_string())
            } else if let Some(dec) = name.strip_prefix('#') {
                dec.parse::<u32>().ok().and_then(char::from_u32).map(|c| c.to_string())
            } else {
                None
            }
        }
    }
}

pub fn to_ass(input: &str, newlines: bool) -> String {
    let mut out = String::new();
    let mut colours: Vec<Option<String>> = Vec::new();
    let mut skip_depth = 0usize;
    let mut i = 0usize;
    while i < input.len() {
        let rest = &input[i..];
        let ch = rest.chars().next().unwrap();
        if ch == '<' {
            // Up to 512 scalars (or bytes within 512 scalars) matching Swift `prefix(512).firstIndex(of: ">")`.
            let prefix_len: usize = rest.chars().take(512).map(|c| c.len_utf8()).sum();
            let window = &rest[..prefix_len];
            if let Some(close) = window.find('>') {
                let raw = &window[1..close];
                if !raw.contains('<') {
                    i += close + 1;
                    let mut tag = raw.trim_matches(|c: char| c.is_whitespace());
                    let closing = tag.starts_with('/');
                    if closing {
                        tag = &tag[1..];
                    }
                    if tag.ends_with('/') {
                        tag = &tag[..tag.len() - 1];
                    }
                    let name_end = tag.find([' ', '.', '\t']).unwrap_or(tag.len());
                    let name = tag[..name_end].to_lowercase();
                    if name.chars().next().is_some_and(|c| c.is_numeric()) {
                        continue;
                    }
                    if !is_known_tag(&name) {
                        if skip_depth == 0 {
                            out.push('<');
                            out.push_str(raw);
                            out.push('>');
                        }
                        continue;
                    }
                    if skip_depth > 0 {
                        if name == "rt" || name == "rp" {
                            if closing {
                                skip_depth -= 1;
                            } else {
                                skip_depth += 1;
                            }
                        }
                        continue;
                    }
                    match name.as_str() {
                        "i" | "em" => out.push_str(if closing { "{\\i0}" } else { "{\\i1}" }),
                        "b" | "strong" => out.push_str(if closing { "{\\b0}" } else { "{\\b1}" }),
                        "u" => out.push_str(if closing { "{\\u0}" } else { "{\\u1}" }),
                        "s" | "strike" | "del" => out.push_str(if closing { "{\\s0}" } else { "{\\s1}" }),
                        "br" => out.push_str("\\N"),
                        "rt" | "rp" => {
                            if !closing {
                                skip_depth = 1;
                            }
                        }
                        "font" | "c" | "span" => {
                            if closing {
                                if !colours.is_empty() {
                                    colours.pop();
                                    if let Some(Some(prev)) = colours.last() {
                                        out.push_str(&format!("{{\\c{prev}}}"));
                                    } else {
                                        out.push_str("{\\c}");
                                    }
                                }
                                continue;
                            }
                            let mut colour: Option<String> = None;
                            if name == "c" || name == "span" {
                                for part in tag.split('.').skip(1) {
                                    let c = part.split(' ').next().unwrap_or("").to_lowercase();
                                    if let Some(rgb) = colour_rgb(&c) {
                                        colour = Some(colour_ass(rgb));
                                    }
                                }
                            }
                            if let Some(val) = attribute(tag, "color").and_then(colour_rgb) {
                                colour = Some(colour_ass(val));
                            }
                            if let Some(val) = attribute(tag, "style").and_then(|s| css_value(s, "color")).and_then(colour_rgb) {
                                colour = Some(colour_ass(val));
                            }
                            let pushed = colour.clone().or_else(|| colours.last().cloned().flatten());
                            colours.push(pushed);
                            if let Some(c) = colour {
                                out.push_str(&format!("{{\\c{c}}}"));
                            }
                        }
                        _ => {}
                    }
                    continue;
                }
            }
        }
        if skip_depth > 0 {
            i += ch.len_utf8();
            continue;
        }
        if ch == '&' {
            let prefix_len: usize = rest.chars().take(10).map(|c| c.len_utf8()).sum();
            let window = &rest[..prefix_len];
            if let Some(semi) = window.find(';') {
                let name = window[1..semi].to_lowercase();
                if let Some(text) = entity(&name) {
                    out.push_str(&text);
                    i += semi + 1;
                    continue;
                }
            }
        }
        if rest.starts_with("\r\n") {
            out.push_str(if newlines { "\\N" } else { " " });
            i += 2;
        } else if ch == '\n' {
            out.push_str(if newlines { "\\N" } else { " " });
            i += 1;
        } else {
            if ch != '\r' {
                out.push(ch);
            }
            i += ch.len_utf8();
        }
    }
    out
}

fn is_swift_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{000B}' | '\u{000C}' | '\u{0085}' | '\u{2028}' | '\u{2029}')
}

fn strip_braces(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '{' {
            let mut buf = String::new();
            let mut closed = false;
            for n in chars.by_ref() {
                if n == '}' {
                    closed = true;
                    break;
                }
                buf.push(n);
            }
            if !closed {
                out.push('{');
                out.push_str(&buf);
            }
        } else {
            out.push(c);
        }
    }
    out
}

pub fn vtt_text(payload: &str, settings: &str) -> String {
    let mut line_value: Option<String> = None;
    let mut position_value: Option<String> = None;
    let mut align: Option<String> = None;
    for setting in settings.split(|c| c == ' ' || c == '\t' || c == '\n') {
        if setting.is_empty() {
            continue;
        }
        let Some((k, v)) = setting.split_once(':') else { continue };
        let value = v.split(',').next().unwrap_or(v).to_string();
        match k {
            "line" => line_value = Some(value),
            "position" => position_value = Some(value),
            "align" => align = Some(value),
            _ => {}
        }
    }
    let column = match align.as_deref() {
        Some("start" | "left") => 1,
        Some("end" | "right") => 3,
        _ => 2,
    };
    let percent = |v: Option<&str>| -> Option<f64> {
        let s = v?.strip_suffix('%')?;
        let n = s.parse::<f64>().ok()?;
        Some(n.clamp(0.0, 100.0))
    };
    let mut prefix = String::new();
    if let Some(y) = percent(line_value.as_deref()) {
        let x = percent(position_value.as_deref()).unwrap_or(match column {
            1 => 10.0,
            3 => 90.0,
            _ => 50.0,
        });
        let row = if y < 50.0 { 6 } else { 0 };
        prefix = format!("{{\\an{}\\pos({:.0},{:.0})}}", column + row, x * 3.84, y * 2.88);
    } else if let Some(n) = line_value.as_deref().and_then(|s| s.parse::<i64>().ok()) {
        prefix = if n >= 0 {
            format!("{{\\an{}}}", column + 6)
        } else if column == 2 {
            String::new()
        } else {
            format!("{{\\an{column}}}")
        };
    } else if let Some(x) = percent(position_value.as_deref()) {
        prefix = format!("{{\\an{column}\\pos({:.0},274)}}", x * 3.84);
    } else if column != 2 {
        prefix = format!("{{\\an{column}}}");
    }
    let trimmed = payload.trim_matches(is_swift_newline);
    let body = to_ass(trimmed, true);
    let visible = strip_braces(&body.replace("\\N", "").replace("\\h", ""));
    if visible.trim().is_empty() {
        return String::new();
    }
    format!("{prefix}{body}")
}

/// Converts a Matroska `S_TEXT/WEBVTT` / `D_WEBVTT/*` block and optional BlockAdditional into
/// SRT-style text with ASS tags.
pub fn matroska_webvtt(block: &[u8], additional: Option<&[u8]>) -> Vec<u8> {
    let mut settings = String::new();
    if let Some(add) = additional {
        let keys = ["line:", "position:", "align:", "size:", "vertical:", "region:"];
        let add_str = String::from_utf8_lossy(add);
        for line in add_str.split(is_swift_newline) {
            if !line.is_empty() && keys.iter().any(|k| line.contains(k)) {
                settings = line.to_string();
                break;
            }
        }
    }
    let payload = String::from_utf8_lossy(block);
    vtt_text(&payload, &settings).into_bytes()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_webvtt_cue_and_settings() {
        let out = matroska_webvtt(b"<i>Hello</i>\n<c.yellow>world</c>", Some(b"cue1\nline:10% align:start\n"));
        assert_eq!(String::from_utf8(out).unwrap(), "{\\an7\\pos(38,29)}{\\i1}Hello{\\i0}\\N{\\c&H00FFFF&}world{\\c}");
    }
}
