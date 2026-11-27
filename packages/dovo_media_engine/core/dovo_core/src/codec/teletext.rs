//! Teletext subtitles in MPEG-TS (ETSI EN 300 472 for the PES carriage, ETS 300 706 for teletext
//! itself): the transport stream reader hands each teletext PES here and gets back the subtitle
//! pages that came complete, as plain text with SRT-style colour tags (track codec id
//! `S_TELETEXT`: each packet shows until the next one of its track, an empty one clears).
//!
//! - Data units: EBU teletext (sub)title units of 44 bytes, each one teletext packet: clock run-in
//!   and framing code, then the magazine / row address (Hamming 8/4) and 40 data bytes, all sent
//!   least significant bit first.
//! - Page header (row 0): page number, the erase (C4), subtitle (C6), serial mode (C11) and
//!   national option (C12–C14) control bits. A page ends when the next header of its magazine
//!   arrives (any header in serial mode).
//! - Rows 1–23: odd-parity 7-bit characters of the G0 Latin set with its national option subsets;
//!   subtitle text sits in boxes (Start Box / End Box), the alpha colour codes colour it.

use std::sync::OnceLock;

/// The codec id of teletext subtitle tracks (decoded to text by the reader).
pub const CODEC_ID: &str = "S_TELETEXT";

/// One page a teletext descriptor lists.
#[derive(Clone, Debug, PartialEq)]
pub struct PageAddress {
    /// 1–8.
    pub magazine: i64,
    /// Two BCD digits (0x00–0x99).
    pub page: i64,
    pub language: Option<String>,
    pub hearing_impaired: bool,
}

#[derive(Clone)]
struct Collecting {
    rows: Vec<Vec<u8>>,
    start_ns: i64,
    charset: usize,
    active: bool,
}

impl Collecting {
    fn new() -> Collecting {
        Collecting { rows: vec![Vec::new(); 24], start_ns: 0, charset: 0, active: false }
    }
}

/// One finished page: its index in the descriptor's list, its text ("" clears the screen) and the
/// time its header arrived.
pub struct Page {
    pub index: usize,
    pub text: String,
    pub pts_ns: i64,
}

pub struct TeletextDecoder {
    pages: Vec<PageAddress>,
    collecting: Vec<Collecting>,
    /// The page being transmitted in each magazine (index into `pages`, or -1 for another page).
    current: [i64; 9],
    last_text: Vec<Option<String>>,
    last_start_ns: Vec<i64>,
}

impl TeletextDecoder {
    pub fn new(pages: Vec<PageAddress>) -> TeletextDecoder {
        let n = pages.len();
        TeletextDecoder { pages, collecting: vec![Collecting::new(); n], current: [-1; 9], last_text: vec![None; n], last_start_ns: vec![0; n] }
    }

    pub fn reset(&mut self) {
        let n = self.pages.len();
        self.collecting = vec![Collecting::new(); n];
        self.current = [-1; 9];
        self.last_text = vec![None; n];
    }

    /// The pages one PES payload (data_identifier first) completes.
    pub fn decode(&mut self, payload: &[u8], pts_ns: i64) -> Vec<Page> {
        let mut out = Vec::new();
        if payload.len() <= 1 || !(0x10..=0x1F).contains(&payload[0]) {
            return out;
        }
        let reversed = &tables().0;
        let mut i = 1usize;
        while i + 2 <= payload.len() {
            let id = payload[i];
            let length = payload[i + 1] as usize;
            i += 2;
            if i + length > payload.len() {
                break;
            }
            if (id == 0x02 || id == 0x03) && length == 44 && payload[i + 1] == 0xE4 {
                let mut packet = [0u8; 42];
                for k in 0..42 {
                    packet[k] = reversed[payload[i + 2 + k] as usize];
                }
                self.handle(&packet, pts_ns, &mut out);
            }
            i += length;
        }
        out
    }

    fn handle(&mut self, p: &[u8; 42], pts_ns: i64, out: &mut Vec<Page>) {
        let hamming = &tables().1;
        let a = hamming[p[0] as usize];
        let b = hamming[p[1] as usize];
        if a == 0xFF || b == 0xFF {
            return;
        }
        let magazine = if a & 7 == 0 { 8 } else { (a & 7) as usize };
        let row = (a >> 3) as usize | (b as usize) << 1;
        if row == 0 {
            self.header(p, magazine, pts_ns, out);
        } else if row <= 23 {
            let index = self.current[magazine];
            if index < 0 || !self.collecting[index as usize].active {
                return;
            }
            self.collecting[index as usize].rows[row] = p[2..42].iter().map(|c| c & 0x7F).collect();
        }
    }

    fn header(&mut self, p: &[u8; 42], magazine: usize, pts_ns: i64, out: &mut Vec<Page>) {
        let hamming = &tables().1;
        let mut nibbles = [0u8; 8];
        for k in 0..8 {
            let v = hamming[p[2 + k] as usize];
            if v == 0xFF {
                return;
            }
            nibbles[k] = v;
        }
        let page = (nibbles[1] as i64) << 4 | nibbles[0] as i64;
        let erase = nibbles[3] & 8 != 0;
        let serial = nibbles[7] & 1 != 0;
        // C12 C13 C14 (national option) with C12 as the high bit.
        let charset = (((nibbles[7] >> 1) & 1) as usize) << 2 | (((nibbles[7] >> 2) & 1) as usize) << 1 | ((nibbles[7] >> 3) & 1) as usize;
        // The header ends the page in transmission: in its magazine, or in every one in serial mode.
        let magazines: Vec<usize> = if serial { (1..=8).collect() } else { vec![magazine] };
        for m in magazines {
            if self.current[m] >= 0 {
                self.finish(self.current[m] as usize, out);
                self.current[m] = -1;
            }
        }
        if page == 0xFF {
            return;
        }
        let Some(index) = self.pages.iter().position(|a| a.magazine == magazine as i64 && a.page == page) else { return };
        self.current[magazine] = index as i64;
        let c = &mut self.collecting[index];
        if erase || !c.active {
            c.rows = vec![Vec::new(); 24];
        }
        c.active = true;
        c.start_ns = pts_ns;
        c.charset = charset;
    }

    fn finish(&mut self, index: usize, out: &mut Vec<Page>) {
        let c = &self.collecting[index];
        if !c.active {
            return;
        }
        let text = text(&c.rows, c.charset);
        // A page sent again unchanged keeps showing; it is handed out again only after a while, so
        // the subtitle's display limit doesn't cut a long one short.
        if self.last_text[index].as_deref() == Some(text.as_str()) && c.start_ns - self.last_start_ns[index] < 8_000_000_000 {
            return;
        }
        let start = c.start_ns;
        self.last_text[index] = Some(text.clone());
        self.last_start_ns[index] = start;
        out.push(Page { index, text, pts_ns: start });
    }
}

const COLOURS: [&str; 8] = ["#000000", "#FF0000", "#00FF00", "#FFFF00", "#0000FF", "#FF00FF", "#00FFFF", "#FFFFFF"];

/// The G0 Latin positions a national option subset replaces (ETS 300 706 table 36).
const NATIONAL_POSITIONS: [u8; 13] = [0x23, 0x24, 0x40, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x7B, 0x7C, 0x7D, 0x7E];

/// By C12 C13 C14: English, German, Swedish / Finnish / Hungarian, Italian, French,
/// Portuguese / Spanish, Czech / Slovak.
const NATIONAL_SUBSETS: [&str; 7] = [
    "£$@←½→↑#―¼‖¾÷",
    "#$§ÄÖÜ^_°äöüß",
    "#¤ÉÄÖÅÜ_éäöåü",
    "£$é°ç→↑#ùàòèì",
    "éïàëêùî#èâôûç",
    "ç$¡áéíóú¿üñèà",
    "#ůčťžýířéáěúš",
];

fn character(code: u8, charset: usize) -> char {
    if code == 0x7F {
        return '■';
    }
    if charset < NATIONAL_SUBSETS.len() {
        if let Some(k) = NATIONAL_POSITIONS.iter().position(|&p| p == code) {
            return NATIONAL_SUBSETS[charset].chars().nth(k).unwrap_or(' ');
        }
    }
    code as char
}

/// The page's boxed text (or all of it when nothing is boxed), row by row.
fn text(rows: &[Vec<u8>], charset: usize) -> String {
    let boxed = rows.iter().any(|r| r.contains(&0x0B));
    let mut lines: Vec<String> = Vec::new();
    let mut skip_next = false;
    for row in rows.iter().skip(1) {
        if row.is_empty() {
            continue;
        }
        if skip_next {
            skip_next = false;
            continue;
        }
        let mut line = String::new();
        let mut open = !boxed;
        let mut colour = 7usize;
        let mut tag_open = false;
        let mut pending_space = false;
        for &code in row {
            match code {
                0x00..=0x07 => {
                    if colour != code as usize && tag_open {
                        line.push_str("</font>");
                        tag_open = false;
                    }
                    colour = code as usize;
                    pending_space = true;
                }
                0x0B => {
                    open = true;
                    pending_space = false;
                }
                0x0A => {
                    if boxed {
                        open = false;
                    }
                }
                0x0D => {
                    // Double height: the next row repeats this one's lower half.
                    skip_next = true;
                    pending_space = true;
                }
                0x00..=0x1F => pending_space = true,
                _ => {
                    if !open {
                        continue;
                    }
                    if pending_space && !line.is_empty() {
                        line.push(' ');
                    }
                    pending_space = false;
                    if colour != 7 && !tag_open {
                        line.push_str(&format!("<font color=\"{}\">", COLOURS[colour]));
                        tag_open = true;
                    }
                    line.push(character(code, charset));
                }
            }
        }
        if tag_open {
            line.push_str("</font>");
        }
        let trimmed = line.trim_matches(' ');
        if !trimmed.is_empty() && trimmed != "</font>" {
            lines.push(trimmed.to_string());
        }
    }
    lines.join("\n")
}

/// Bytes with their bit order reversed (teletext is sent least significant bit first), and
/// Hamming 8/4 decoding with single-bit correction (0xFF: two or more bits wrong; bits in
/// transmission order P1 D1 P2 D2 P3 D3 P4 D4, from bit 0).
fn tables() -> &'static ([u8; 256], [u8; 256]) {
    static TABLES: OnceLock<([u8; 256], [u8; 256])> = OnceLock::new();
    TABLES.get_or_init(|| {
        let mut reversed = [0u8; 256];
        for v in 0..256usize {
            let mut r = 0u8;
            for k in 0..8 {
                if v & (1 << k) != 0 {
                    r |= 0x80 >> k;
                }
            }
            reversed[v] = r;
        }
        let encode = |d: usize| -> usize {
            let (d1, d2, d3, d4) = (d & 1, (d >> 1) & 1, (d >> 2) & 1, (d >> 3) & 1);
            let p1 = 1 ^ d1 ^ d3 ^ d4;
            let p2 = 1 ^ d1 ^ d2 ^ d4;
            let p3 = 1 ^ d1 ^ d2 ^ d3;
            let p4 = 1 ^ p1 ^ d1 ^ p2 ^ d2 ^ p3 ^ d3 ^ d4;
            p1 | d1 << 1 | p2 << 2 | d2 << 3 | p3 << 4 | d3 << 5 | p4 << 6 | d4 << 7
        };
        let codes: Vec<usize> = (0..16).map(encode).collect();
        let mut hamming = [0xFFu8; 256];
        for byte in 0..256usize {
            if let Some(value) = codes.iter().position(|&c| (byte ^ c).count_ones() <= 1) {
                hamming[byte] = value as u8;
            }
        }
        (reversed, hamming)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hamming_corrects_one_bit() {
        let h = &tables().1;
        // 0x15 encodes 0; one flipped bit still decodes, two don't.
        assert_eq!(h[0x15], 0);
        assert_eq!(h[0x15 ^ 0x01], 0);
        assert_eq!(h[0x15 ^ 0x03], 0xFF);
    }

    #[test]
    fn boxed_coloured_text() {
        let mut rows = vec![Vec::new(); 24];
        let mut row = vec![0x20u8; 40];
        row[2] = 0x01; // red
        row[3] = 0x0B;
        row[4] = 0x0B;
        row[5..8].copy_from_slice(b"Hi!");
        row[8] = 0x0A;
        rows[22] = row;
        assert_eq!(text(&rows, 0), "<font color=\"#FF0000\">Hi!</font>");
        let mut rows = vec![Vec::new(); 24];
        rows[1] = b"x@#".to_vec();
        assert_eq!(text(&rows, 1), "x§#");
    }
}
