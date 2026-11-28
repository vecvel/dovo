//! Timed text inside MP4 / 3GP / QuickTime files (`tx3g`, `wvtt`, and TTML `stpp`) converted to
//! the SRT-style UTF-8 text with ASS tags that the engine's subtitle pipeline uses.

use std::collections::{BTreeSet, HashMap};

use crate::codec::webvtt;

/// Defaults of a `tx3g` sample entry.
#[derive(Clone, Copy, Debug, Default)]
pub struct Tx3gDefaults {
    pub bold: bool,
    pub italic: bool,
    pub underline: bool,
    pub colour: Option<u32>,
    pub top: bool,
}

/// Parses a `tx3g` sample entry's body (`body` starts after the 8-byte box header).
pub fn tx3g_defaults(body: &[u8]) -> Option<Tx3gDefaults> {
    if body.len() < 38 {
        return None;
    }
    let flags = body[32];
    let rgb = ((body[34] as u32) << 16) | ((body[35] as u32) << 8) | (body[36] as u32);
    Some(Tx3gDefaults {
        top: (body[13] as i8) == 0,
        bold: flags & 1 != 0,
        italic: flags & 2 != 0,
        underline: flags & 4 != 0,
        colour: if rgb == 0xFF_FFFF { None } else { Some(rgb) },
    })
}

/// Converts one `tx3g` sample into SRT/ASS-tagged text.
pub fn tx3g(b: &[u8], defaults: Option<&Tx3gDefaults>) -> String {
    if b.len() < 2 {
        return String::new();
    }
    let length = (((b[0] as usize) << 8) | (b[1] as usize)).min(b.len() - 2);
    if length == 0 {
        return String::new();
    }
    let body = &b[2..2 + length];
    let text = if body.starts_with(&[0xFE, 0xFF]) {
        decode_utf16(&body[2..], true)
    } else if body.starts_with(&[0xFF, 0xFE]) {
        decode_utf16(&body[2..], false)
    } else {
        String::from_utf8_lossy(body).into_owned()
    };

    let mut runs: Vec<(usize, usize, u8, u32)> = Vec::new();
    let mut at = 2 + length;
    let mut boxes = 0usize;
    while at + 8 <= b.len() && boxes < 64 {
        boxes += 1;
        let size = u32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]) as usize;
        if size < 8 || size > b.len() - at {
            break;
        }
        if &b[at + 4..at + 8] == b"styl" && size >= 10 {
            let count = ((b[at + 8] as usize) << 8) | (b[at + 9] as usize);
            let mut e = at + 10;
            for _ in 0..count {
                if e + 12 > at + size {
                    break;
                }
                let start = ((b[e] as usize) << 8) | (b[e + 1] as usize);
                let end = ((b[e + 2] as usize) << 8) | (b[e + 3] as usize);
                let rgb = ((b[e + 8] as u32) << 16) | ((b[e + 9] as u32) << 8) | (b[e + 10] as u32);
                if end > start {
                    runs.push((start, end, b[e + 6], rgb));
                }
                e += 12;
            }
        }
        at += size;
    }

    let base = defaults.copied().unwrap_or_default();
    let mut out = if base.top { "{\\an8}".to_string() } else { String::new() };
    let mut state = (false, false, false, None::<u32>);
    let mut apply = |want: (bool, bool, bool, Option<u32>), dst: &mut String| {
        let mut tags = String::new();
        if want.0 != state.0 {
            tags.push_str(if want.0 { "\\b1" } else { "\\b0" });
        }
        if want.1 != state.1 {
            tags.push_str(if want.1 { "\\i1" } else { "\\i0" });
        }
        if want.2 != state.2 {
            tags.push_str(if want.2 { "\\u1" } else { "\\u0" });
        }
        if want.3 != state.3 {
            match want.3 {
                Some(c) => tags.push_str(&format!("\\c{}", webvtt::colour_ass(c))),
                None => tags.push_str("\\c"),
            }
        }
        if !tags.is_empty() {
            dst.push('{');
            dst.push_str(&tags);
            dst.push('}');
        }
        state = want;
    };

    for (k, ch) in text.chars().enumerate() {
        if let Some(run) = runs.iter().rfind(|r| r.0 <= k && k < r.1) {
            apply((run.2 & 1 != 0, run.2 & 2 != 0, run.2 & 4 != 0, if run.3 == 0xFF_FFFF { None } else { Some(run.3) }), &mut out);
        } else {
            apply((base.bold, base.italic, base.underline, base.colour), &mut out);
        }
        match ch {
            '\r' | '\n' | '\u{2028}' => out.push_str("\\N"),
            '{' => out.push('('),
            '}' => out.push(')'),
            c => out.push(c),
        }
    }
    out
}

fn decode_utf16(bytes: &[u8], big_endian: bool) -> String {
    let units: Vec<u16> = bytes
        .chunks_exact(2)
        .map(|c| if big_endian { u16::from_be_bytes([c[0], c[1]]) } else { u16::from_le_bytes([c[0], c[1]]) })
        .collect();
    String::from_utf16_lossy(&units)
}

/// Extracts and converts each `vttc` cue in a WebVTT-in-MP4 sample.
pub fn wvtt(b: &[u8]) -> Vec<String> {
    let mut cues = Vec::new();
    for (ctype, body) in mp4_boxes(b) {
        if ctype != *b"vttc" {
            continue;
        }
        let mut payload = String::new();
        let mut settings = String::new();
        for (child_type, child_body) in mp4_boxes(body) {
            let text = String::from_utf8_lossy(child_body);
            if child_type == *b"payl" {
                payload = text.into_owned();
            } else if child_type == *b"sttg" {
                settings = text.into_owned();
            }
        }
        let markup = webvtt::vtt_text(&payload, &settings);
        if !markup.is_empty() {
            cues.push(markup);
        }
    }
    cues
}

fn mp4_boxes(b: &[u8]) -> Vec<([u8; 4], &[u8])> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i + 8 <= b.len() && out.len() < 4096 {
        let size = u32::from_be_bytes([b[i], b[i + 1], b[i + 2], b[i + 3]]) as usize;
        if size < 8 || size > b.len() - i {
            break;
        }
        let kind: [u8; 4] = b[i + 4..i + 8].try_into().unwrap();
        out.push((kind, &b[i + 8..i + size]));
        i += size;
    }
    out
}

// MARK: - TTML (`stpp`)

const FOREVER: i64 = i64::MAX / 2;

enum XmlNode {
    Element(XmlElem),
    Text(String),
}

struct XmlElem {
    name: String,
    attributes: Vec<(String, String)>,
    children: Vec<XmlNode>,
}

impl XmlElem {
    fn local(&self) -> &str {
        self.name.rsplit(':').next().unwrap_or(&self.name)
    }

    fn attribute(&self, local: &str) -> Option<&str> {
        for (k, v) in &self.attributes {
            if k == local {
                return Some(v.as_str());
            }
        }
        let suffix = format!(":{local}");
        for (k, v) in &self.attributes {
            if k.ends_with(&suffix) {
                return Some(v.as_str());
            }
        }
        None
    }

    fn elements(&self) -> impl Iterator<Item = &XmlElem> {
        self.children.iter().filter_map(|n| match n {
            XmlNode::Element(e) => Some(e),
            XmlNode::Text(_) => None,
        })
    }
}

fn unescape_xml(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp + 1..];
        let limit = rest.len().min(12);
        if let Some(semi) = rest[..limit].find(';') {
            let ent = &rest[..semi];
            let decoded = match ent {
                "amp" => Some('&'),
                "lt" => Some('<'),
                "gt" => Some('>'),
                "quot" => Some('"'),
                "apos" => Some('\''),
                _ => {
                    if let Some(hex) = ent.strip_prefix("#x").or_else(|| ent.strip_prefix("#X")) {
                        u32::from_str_radix(hex, 16).ok().and_then(char::from_u32)
                    } else if let Some(dec) = ent.strip_prefix('#') {
                        dec.parse::<u32>().ok().and_then(char::from_u32)
                    } else {
                        None
                    }
                }
            };
            if let Some(ch) = decoded {
                out.push(ch);
                rest = &rest[semi + 1..];
                continue;
            }
        }
        out.push('&');
    }
    out.push_str(rest);
    out
}

fn parse_xml(xml: &str) -> Option<XmlElem> {
    let mut root: Option<XmlElem> = None;
    let mut stack: Vec<XmlElem> = Vec::new();
    let mut nodes = 0usize;
    let b = xml.as_bytes();
    let mut i = 0usize;

    let push_text = |text: String, stack: &mut Vec<XmlElem>| {
        if text.is_empty() {
            return;
        }
        if let Some(parent) = stack.last_mut() {
            if let Some(XmlNode::Text(prev)) = parent.children.last_mut() {
                prev.push_str(&text);
            } else {
                parent.children.push(XmlNode::Text(text));
            }
        }
    };

    while i < b.len() {
        if b[i] == b'<' {
            if xml[i..].starts_with("<!--") {
                let Some(end) = xml[i + 4..].find("-->") else { break };
                i += 4 + end + 3;
                continue;
            }
            if xml[i..].starts_with("<![CDATA[") {
                let Some(end) = xml[i + 9..].find("]]>") else { break };
                push_text(xml[i + 9..i + 9 + end].to_string(), &mut stack);
                i += 9 + end + 3;
                continue;
            }
            if xml[i..].starts_with("<?") {
                let Some(end) = xml[i + 2..].find("?>") else { break };
                i += 2 + end + 2;
                continue;
            }
            if xml[i..].starts_with("<!") {
                let Some(end) = xml[i + 2..].find('>') else { break };
                i += 2 + end + 1;
                continue;
            }
            let Some((tag_end, self_closing)) = find_tag_end(b, i + 1) else { break };
            let raw = xml[i + 1..tag_end].trim();
            i = tag_end + 1;
            if let Some(name) = raw.strip_prefix('/') {
                let close_name = name.trim();
                while let Some(elem) = stack.pop() {
                    let matches = elem.name == close_name;
                    if let Some(parent) = stack.last_mut() {
                        parent.children.push(XmlNode::Element(elem));
                    } else if root.is_none() {
                        root = Some(elem);
                    }
                    if matches {
                        break;
                    }
                }
                continue;
            }
            let body = raw.strip_suffix('/').unwrap_or(raw).trim();
            let (name, attrs) = parse_open_tag(body);
            if name.is_empty() {
                continue;
            }
            nodes += 1;
            if nodes >= 200_000 || stack.len() >= 64 {
                break;
            }
            let elem = XmlElem { name, attributes: attrs, children: Vec::new() };
            if self_closing {
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(XmlNode::Element(elem));
                } else if root.is_none() {
                    root = Some(elem);
                }
            } else {
                stack.push(elem);
            }
        } else {
            let next = xml[i..].find('<').map_or(b.len(), |n| i + n);
            push_text(unescape_xml(&xml[i..next]), &mut stack);
            i = next;
        }
    }
    while let Some(elem) = stack.pop() {
        if let Some(parent) = stack.last_mut() {
            parent.children.push(XmlNode::Element(elem));
        } else if root.is_none() {
            root = Some(elem);
        }
    }
    root
}

fn find_tag_end(b: &[u8], mut i: usize) -> Option<(usize, bool)> {
    let mut quote = 0u8;
    while i < b.len() {
        let ch = b[i];
        if quote != 0 {
            if ch == quote {
                quote = 0;
            }
        } else if ch == b'"' || ch == b'\'' {
            quote = ch;
        } else if ch == b'>' {
            let mut j = i;
            while j > 0 && b[j - 1].is_ascii_whitespace() {
                j -= 1;
            }
            return Some((i, j > 0 && b[j - 1] == b'/'));
        }
        i += 1;
    }
    None
}

fn parse_open_tag(s: &str) -> (String, Vec<(String, String)>) {
    let b = s.as_bytes();
    let mut i = 0usize;
    while i < b.len() && !b[i].is_ascii_whitespace() {
        i += 1;
    }
    let name = s[..i].to_string();
    let mut attrs = Vec::new();
    while i < b.len() {
        while i < b.len() && b[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= b.len() {
            break;
        }
        let k_start = i;
        while i < b.len() && b[i] != b'=' && !b[i].is_ascii_whitespace() {
            i += 1;
        }
        let key = s[k_start..i].to_string();
        while i < b.len() && b[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= b.len() || b[i] != b'=' {
            continue;
        }
        i += 1;
        while i < b.len() && b[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= b.len() {
            break;
        }
        let val = if b[i] == b'"' || b[i] == b'\'' {
            let q = b[i];
            i += 1;
            let v_start = i;
            while i < b.len() && b[i] != q {
                i += 1;
            }
            let v = unescape_xml(&s[v_start..i]);
            if i < b.len() {
                i += 1;
            }
            v
        } else {
            let v_start = i;
            while i < b.len() && !b[i].is_ascii_whitespace() {
                i += 1;
            }
            unescape_xml(&s[v_start..i])
        };
        if !key.is_empty() {
            attrs.push((key, val));
        }
    }
    (name, attrs)
}

#[derive(Clone, Default)]
struct TtmlStyle {
    italic: Option<bool>,
    bold: Option<bool>,
    underline: Option<bool>,
    colour: Option<u32>,
    text_align: Option<String>,
    display_align: Option<String>,
    origin: Option<(f64, f64)>,
    extent: Option<(f64, f64)>,
}

impl TtmlStyle {
    fn merge(&mut self, o: &TtmlStyle) {
        if o.italic.is_some() {
            self.italic = o.italic;
        }
        if o.bold.is_some() {
            self.bold = o.bold;
        }
        if o.underline.is_some() {
            self.underline = o.underline;
        }
        if o.colour.is_some() {
            self.colour = o.colour;
        }
        if o.text_align.is_some() {
            self.text_align = o.text_align.clone();
        }
        if o.display_align.is_some() {
            self.display_align = o.display_align.clone();
        }
        if o.origin.is_some() {
            self.origin = o.origin;
        }
        if o.extent.is_some() {
            self.extent = o.extent;
        }
    }
}

struct Run {
    text: Option<String>,
    begin: i64,
    end: i64,
    style: TtmlStyle,
}

struct TtmlCue {
    start_ns: i64,
    end_ns: i64,
    text: String,
}

struct TtmlReader<'a> {
    root: &'a XmlElem,
    tick_rate: f64,
    frame_rate: f64,
    sub_frame_rate: f64,
    styles: HashMap<String, (TtmlStyle, Vec<String>)>,
    regions: HashMap<String, TtmlStyle>,
}

impl<'a> TtmlReader<'a> {
    fn new(root: &'a XmlElem) -> TtmlReader<'a> {
        let mut frame_rate = root.attribute("frameRate").and_then(|s| s.parse::<f64>().ok()).filter(|&v| v > 0.0).unwrap_or(30.0);
        if let Some(m) = root.attribute("frameRateMultiplier") {
            let p: Vec<f64> = m.split_whitespace().filter_map(|s| s.parse().ok()).collect();
            if p.len() == 2 && p[1] > 0.0 {
                frame_rate = frame_rate * p[0] / p[1];
            }
        }
        let sub_frame_rate = root.attribute("subFrameRate").and_then(|s| s.parse::<f64>().ok()).filter(|&v| v > 0.0).unwrap_or(1.0);
        let tick_rate = root
            .attribute("tickRate")
            .and_then(|s| s.parse::<f64>().ok())
            .unwrap_or_else(|| if root.attribute("frameRate").is_some() { frame_rate * sub_frame_rate } else { 1.0 });
        TtmlReader { root, tick_rate, frame_rate, sub_frame_rate, styles: HashMap::new(), regions: HashMap::new() }
    }

    fn read(&mut self) -> Vec<TtmlCue> {
        if let Some(head) = self.root.elements().find(|e| e.local() == "head") {
            for section in head.elements() {
                for e in section.elements() {
                    let Some(id) = e.attribute("id") else { continue };
                    if e.local() == "style" {
                        self.styles.insert(id.to_string(), (Self::own(e), Self::refs(e)));
                    } else if e.local() == "region" {
                        let mut s = TtmlStyle::default();
                        for r in Self::refs(e) {
                            s.merge(&self.resolve(&r, 0));
                        }
                        for inner in e.elements().filter(|c| c.local() == "style") {
                            s.merge(&Self::own(inner));
                        }
                        s.merge(&Self::own(e));
                        self.regions.insert(id.to_string(), s);
                    }
                }
            }
        }
        let Some(body) = self.root.elements().find(|e| e.local() == "body") else {
            return Vec::new();
        };
        let mut cues = Vec::new();
        self.walk(body, 0, FOREVER, &TtmlStyle::default(), None, &mut cues);
        cues.sort_by_key(|c| c.start_ns);
        cues
    }

    fn refs(e: &XmlElem) -> Vec<String> {
        e.attribute("style").unwrap_or("").split_whitespace().map(str::to_string).collect()
    }

    fn resolve(&self, id: &str, depth: usize) -> TtmlStyle {
        if depth >= 8 {
            return TtmlStyle::default();
        }
        let Some((own, refs)) = self.styles.get(id) else {
            return TtmlStyle::default();
        };
        let mut s = TtmlStyle::default();
        for r in refs {
            s.merge(&self.resolve(r, depth + 1));
        }
        s.merge(own);
        s
    }

    fn own(e: &XmlElem) -> TtmlStyle {
        let mut s = TtmlStyle::default();
        if let Some(v) = e.attribute("fontStyle") {
            s.italic = Some(v == "italic" || v == "oblique");
        }
        if let Some(v) = e.attribute("fontWeight") {
            s.bold = Some(v == "bold");
        }
        if let Some(v) = e.attribute("textDecoration") {
            if v.contains("noUnderline") {
                s.underline = Some(false);
            } else if v.contains("underline") {
                s.underline = Some(true);
            }
        }
        if let Some(v) = e.attribute("color") {
            s.colour = webvtt::colour_rgb(v);
        }
        if let Some(v) = e.attribute("textAlign") {
            s.text_align = Some(v.to_string());
        }
        if let Some(v) = e.attribute("displayAlign") {
            s.display_align = Some(v.to_string());
        }
        if let Some(v) = e.attribute("origin") {
            s.origin = Self::pair(v);
        }
        if let Some(v) = e.attribute("extent") {
            s.extent = Self::pair(v);
        }
        s
    }

    fn pair(v: &str) -> Option<(f64, f64)> {
        let mut p = v.split_whitespace();
        let p0 = p.next()?;
        let p1 = p.next()?;
        if p.next().is_some() {
            return None;
        }
        let one = |s: &str, full: f64| -> Option<f64> {
            if let Some(pct) = s.strip_suffix('%') {
                pct.parse::<f64>().ok()
            } else if let Some(px) = s.strip_suffix("px") {
                px.parse::<f64>().ok().map(|v| v / full * 100.0)
            } else {
                None
            }
        };
        Some((one(p0, 1920.0)?, one(p1, 1080.0)?))
    }

    fn time(&self, raw: Option<&str>) -> Option<i64> {
        let s = raw?.trim();
        if s.is_empty() {
            return None;
        }
        let parts: Vec<&str> = s.split(':').collect();
        if parts.len() >= 3 {
            let h = parts[0].parse::<f64>().ok()?;
            let m = parts[1].parse::<f64>().ok()?;
            let mut seconds = h * 3600.0 + m * 60.0;
            if parts.len() == 4 {
                let sec = parts[2].parse::<f64>().ok()?;
                let mut fp = parts[3].split('.');
                let frames = fp.next().and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0);
                let sub = fp.next().and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0);
                seconds += sec + (frames + sub / self.sub_frame_rate) / self.frame_rate;
            } else {
                let sec = parts[2].parse::<f64>().ok()?;
                seconds += sec;
            }
            return Some((seconds * 1e9) as i64);
        }
        let units = [
            ("ms", 0.001),
            ("h", 3600.0),
            ("m", 60.0),
            ("s", 1.0),
            ("f", 1.0 / self.frame_rate),
            ("t", if self.tick_rate > 0.0 { 1.0 / self.tick_rate } else { 1.0 }),
        ];
        for (suffix, scale) in units {
            if let Some(num) = s.strip_suffix(suffix) {
                if let Ok(v) = num.parse::<f64>() {
                    return Some((v * scale * 1e9) as i64);
                }
            }
        }
        s.parse::<f64>().ok().map(|v| (v * 1e9) as i64)
    }

    fn walk(&self, e: &XmlElem, parent_begin: i64, parent_end: i64, inherited: &TtmlStyle, inherited_region: Option<&str>, cues: &mut Vec<TtmlCue>) {
        let mut style = inherited.clone();
        let region_attr = e.attribute("region");
        let region = region_attr.or(inherited_region);
        if region_attr.is_some() {
            if let Some(r) = region.and_then(|id| self.regions.get(id)) {
                style.merge(r);
            }
        }
        for r in Self::refs(e) {
            style.merge(&self.resolve(&r, 0));
        }
        style.merge(&Self::own(e));
        let (begin, end) = self.span(e, parent_begin, parent_end);
        if end <= begin && end != FOREVER {
            return;
        }
        if e.local() == "p" {
            let mut runs = Vec::new();
            self.collect(&e.children, begin, end, &style, &mut runs);
            Self::emit(&runs, begin, end, &style, cues);
            return;
        }
        for child in e.elements() {
            if matches!(child.local(), "div" | "p" | "body") {
                self.walk(child, begin, end, &style, region, cues);
            }
        }
    }

    fn span(&self, e: &XmlElem, parent_begin: i64, parent_end: i64) -> (i64, i64) {
        let begin = parent_begin.saturating_add(self.time(e.attribute("begin")).unwrap_or(0));
        let mut end = parent_end;
        if let Some(t) = self.time(e.attribute("end")) {
            end = end.min(parent_begin.saturating_add(t));
        }
        if let Some(d) = self.time(e.attribute("dur")) {
            end = end.min(begin.saturating_add(d));
        }
        (begin, end)
    }

    fn collect(&self, nodes: &[XmlNode], begin: i64, end: i64, style: &TtmlStyle, runs: &mut Vec<Run>) {
        for node in nodes {
            match node {
                XmlNode::Text(raw) => {
                    let collapsed = collapse_ws(raw);
                    if !collapsed.is_empty() {
                        runs.push(Run { text: Some(collapsed), begin, end, style: style.clone() });
                    }
                }
                XmlNode::Element(child) => {
                    if child.local() == "br" {
                        runs.push(Run { text: None, begin, end, style: style.clone() });
                        continue;
                    }
                    if !matches!(child.local(), "span" | "p") {
                        continue;
                    }
                    let mut s = style.clone();
                    for r in Self::refs(child) {
                        s.merge(&self.resolve(&r, 0));
                    }
                    s.merge(&Self::own(child));
                    let (b, e) = self.span(child, begin, end);
                    if e > b {
                        self.collect(&child.children, b, e, &s, runs);
                    }
                }
            }
        }
    }

    fn emit(runs: &[Run], begin: i64, end: i64, style: &TtmlStyle, cues: &mut Vec<TtmlCue>) {
        if runs.is_empty() {
            return;
        }
        let mut points = BTreeSet::new();
        points.insert(begin);
        for r in runs {
            if r.begin > begin && r.begin < end {
                points.insert(r.begin);
            }
            if r.end > begin && r.end < end {
                points.insert(r.end);
            }
        }
        let sorted: Vec<i64> = points.into_iter().collect();
        for (k, &start) in sorted.iter().enumerate() {
            let stop = if k + 1 < sorted.len() { sorted[k + 1] } else { end };
            let active: Vec<&Run> = runs.iter().filter(|r| r.begin <= start && r.end > start).collect();
            let text = Self::markup(&active, style);
            if text.is_empty() {
                continue;
            }
            if let Some(last) = cues.last_mut() {
                if last.end_ns == start && last.text == text {
                    last.end_ns = stop;
                    continue;
                }
            }
            cues.push(TtmlCue { start_ns: start, end_ns: stop, text });
        }
    }

    fn markup(runs: &[&Run], paragraph: &TtmlStyle) -> String {
        let mut lines: Vec<String> = vec![String::new()];
        for r in runs {
            let Some(text) = &r.text else {
                lines.push(String::new());
                continue;
            };
            let mut tags = String::new();
            if r.style.italic == Some(true) {
                tags.push_str("\\i1");
            }
            if r.style.bold == Some(true) {
                tags.push_str("\\b1");
            }
            if r.style.underline == Some(true) {
                tags.push_str("\\u1");
            }
            if let Some(c) = r.style.colour {
                if c != 0xFF_FFFF {
                    tags.push_str(&format!("\\c{}", webvtt::colour_ass(c)));
                }
            }
            let last = lines.last_mut().unwrap();
            if !tags.is_empty() {
                last.push('{');
                last.push_str(&tags);
                last.push('}');
            }
            for ch in text.chars() {
                match ch {
                    '{' => last.push('('),
                    '}' => last.push(')'),
                    c => last.push(c),
                }
            }
            if !tags.is_empty() {
                last.push_str("{\\r}");
            }
        }
        let cleaned: Vec<String> = lines
            .into_iter()
            .map(|l| {
                let mut s = l.trim_matches(' ');
                while let Some(stripped) = s.strip_suffix("{\\r}") {
                    s = stripped;
                }
                s.to_string()
            })
            .collect();
        let mut body = cleaned.join("\\N");
        while let Some(s) = body.strip_prefix("\\N") {
            body = s.to_string();
        }
        while let Some(s) = body.strip_suffix("\\N") {
            body = s.to_string();
        }
        let mut visible = String::with_capacity(body.len());
        let mut in_brace = false;
        for ch in body.chars() {
            if ch == '{' {
                in_brace = true;
            } else if ch == '}' && in_brace {
                in_brace = false;
            } else if !in_brace {
                visible.push(ch);
            }
        }
        if visible.replace("\\N", "").trim().is_empty() {
            return String::new();
        }
        format!("{}{body}", Self::placement(paragraph))
    }

    fn placement(s: &TtmlStyle) -> String {
        let column = match s.text_align.as_deref() {
            Some("left" | "start") => 1,
            Some("right" | "end") => 3,
            _ => 2,
        };
        let mut row = 0;
        if let Some(origin) = s.origin {
            let height = s.extent.map_or(0.0, |e| e.1);
            let y = match s.display_align.as_deref() {
                Some("after") => origin.1 + height,
                Some("center") => origin.1 + height / 2.0,
                _ => origin.1,
            };
            if y < 33.0 {
                row = 6;
            } else if y < 66.0 && (s.display_align.as_deref() == Some("center") || height < 50.0) {
                row = 3;
            }
        } else if s.display_align.as_deref() == Some("before") {
            row = 6;
        }
        let an = column + row;
        if an == 2 { String::new() } else { format!("{{\\an{an}}}") }
    }
}

fn collapse_ws(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut in_ws = false;
    for ch in s.chars() {
        if matches!(ch, ' ' | '\t' | '\r' | '\n') {
            if !in_ws {
                out.push(' ');
                in_ws = true;
            }
        } else {
            out.push(ch);
            in_ws = false;
        }
    }
    out
}

/// Paragraphs of a TTML document (`stpp` sample) spanning `[sample_start_ns, sample_end_ns)`.
pub fn ttml_sample(xml: &str, sample_start_ns: i64, sample_end_ns: i64) -> Vec<(i64, i64, String)> {
    let Some(root) = parse_xml(xml) else { return Vec::new() };
    if root.local() != "tt" {
        return Vec::new();
    }
    let mut reader = TtmlReader::new(&root);
    let cues = reader.read();
    let mut out = Vec::with_capacity(cues.len());
    for cue in cues {
        let mut start = cue.start_ns;
        let mut end = cue.end_ns;
        if end >= i64::MAX / 4 {
            end = sample_end_ns;
        }
        if start < sample_start_ns - 1_000_000 || start > sample_end_ns {
            let length = (end - start).max(0);
            start = sample_start_ns.saturating_add(start.max(0));
            end = start.saturating_add(length);
            if start > sample_end_ns {
                start = sample_start_ns;
                end = sample_end_ns;
            }
        }
        out.push((start, end.max(start), cue.text));
    }
    out
}
