//! CCITT fax coding (ITU-T T.4 and T.6): the modified Huffman code of one-dimensional rows
//! (Group 3, and the byte- or word-aligned rows TIFF calls CCITT RLE) and the two-dimensional
//! READ code of Group 3 and Group 4. Rows come out packed, one bit a pixel, the first pixel in the
//! most significant bit: 0 in white runs, 1 in black ones.
//!
//! Damaged data reads as the reference TIFF reader reads it, so a damaged file looks the same
//! everywhere: a bad code ends its row, which is cut to the width or completed in white; data
//! that ends early is made up with zero bits while any are left; Group 3 looks for the next EOL
//! code before each row (and when the data has none, reads it again from the start without
//! them); a Group 4 block that ends early keeps the rows decoded so far.

use std::sync::OnceLock;

use super::Error;

/// How the rows are coded.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Coding {
    /// Modified Huffman rows without EOL codes, each starting on a byte boundary (`word`: a
    /// 16-bit word boundary, counted from the start of the file).
    Rle { word: bool },
    /// Group 3: each row after an EOL code; `two_d`: a bit after the EOL picks one- or
    /// two-dimensional coding for the row.
    Group3 { two_d: bool },
    /// Group 4: two-dimensional rows, the first against an all-white row.
    Group4,
}

// Code kinds.
const BAD: u8 = 0;
const EOL: u8 = 1;
const TERM: u8 = 2;
const MAKEUP: u8 = 3;
const PASS: u8 = 4;
const HORIZONTAL: u8 = 5;
const VERTICAL_RIGHT: u8 = 6;
const VERTICAL_LEFT: u8 = 7;
const EXTENSION: u8 = 8;

/// A table entry: the code at the front of the bits looked up, and its length.
#[derive(Clone, Copy)]
struct Code {
    kind: u8,
    len: u8,
    value: u16,
}

/// A table entry no code begins.
const NO_CODE: Code = Code { kind: BAD, len: 0, value: 0 };

/// Lookup tables indexed by the next 7 (modes), 12 (white runs) or 13 (black runs) bits.
struct Tables {
    modes: [Code; 128],
    white: Vec<Code>,
    black: Vec<Code>,
}

// T.4 tables 2 and 3: terminating codes for runs 0 to 63, then make-up codes for 64 to 1728,
// then the make-up codes both colours share for 1792 to 2560.
const WHITE_TERMINATING: [&str; 64] = [
    "00110101", "000111", "0111", "1000", "1011", "1100", "1110", "1111", "10011", "10100", "00111", "01000", "001000", "000011", "110100", "110101", "101010",
    "101011", "0100111", "0001100", "0001000", "0010111", "0000011", "0000100", "0101000", "0101011", "0010011", "0100100", "0011000", "00000010", "00000011",
    "00011010", "00011011", "00010010", "00010011", "00010100", "00010101", "00010110", "00010111", "00101000", "00101001", "00101010", "00101011", "00101100",
    "00101101", "00000100", "00000101", "00001010", "00001011", "01010010", "01010011", "01010100", "01010101", "00100100", "00100101", "01011000", "01011001",
    "01011010", "01011011", "01001010", "01001011", "00110010", "00110011", "00110100",
];
const WHITE_MAKEUP: [&str; 27] = [
    "11011",
    "10010",
    "010111",
    "0110111",
    "00110110",
    "00110111",
    "01100100",
    "01100101",
    "01101000",
    "01100111",
    "011001100",
    "011001101",
    "011010010",
    "011010011",
    "011010100",
    "011010101",
    "011010110",
    "011010111",
    "011011000",
    "011011001",
    "011011010",
    "011011011",
    "010011000",
    "010011001",
    "010011010",
    "011000",
    "010011011",
];
const BLACK_TERMINATING: [&str; 64] = [
    "0000110111",
    "010",
    "11",
    "10",
    "011",
    "0011",
    "0010",
    "00011",
    "000101",
    "000100",
    "0000100",
    "0000101",
    "0000111",
    "00000100",
    "00000111",
    "000011000",
    "0000010111",
    "0000011000",
    "0000001000",
    "00001100111",
    "00001101000",
    "00001101100",
    "00000110111",
    "00000101000",
    "00000010111",
    "00000011000",
    "000011001010",
    "000011001011",
    "000011001100",
    "000011001101",
    "000001101000",
    "000001101001",
    "000001101010",
    "000001101011",
    "000011010010",
    "000011010011",
    "000011010100",
    "000011010101",
    "000011010110",
    "000011010111",
    "000001101100",
    "000001101101",
    "000011011010",
    "000011011011",
    "000001010100",
    "000001010101",
    "000001010110",
    "000001010111",
    "000001100100",
    "000001100101",
    "000001010010",
    "000001010011",
    "000000100100",
    "000000110111",
    "000000111000",
    "000000100111",
    "000000101000",
    "000001011000",
    "000001011001",
    "000000101011",
    "000000101100",
    "000001011010",
    "000001100110",
    "000001100111",
];
const BLACK_MAKEUP: [&str; 27] = [
    "0000001111",
    "000011001000",
    "000011001001",
    "000001011011",
    "000000110011",
    "000000110100",
    "000000110101",
    "0000001101100",
    "0000001101101",
    "0000001001010",
    "0000001001011",
    "0000001001100",
    "0000001001101",
    "0000001110010",
    "0000001110011",
    "0000001110100",
    "0000001110101",
    "0000001110110",
    "0000001110111",
    "0000001010010",
    "0000001010011",
    "0000001010100",
    "0000001010101",
    "0000001011010",
    "0000001011011",
    "0000001100100",
    "0000001100101",
];
const SHARED_MAKEUP: [&str; 13] = [
    "00000001000",
    "00000001100",
    "00000001101",
    "000000010010",
    "000000010011",
    "000000010100",
    "000000010101",
    "000000010110",
    "000000010111",
    "000000011100",
    "000000011101",
    "000000011110",
    "000000011111",
];
// T.4 table 4: the two-dimensional mode codes (vertical by -3 to 3, pass, horizontal, the
// extension that switches to uncompressed mode, and the start of an EOL).
const MODES: [(&str, u8, u16); 11] = [
    ("1", VERTICAL_RIGHT, 0),
    ("011", VERTICAL_RIGHT, 1),
    ("000011", VERTICAL_RIGHT, 2),
    ("0000011", VERTICAL_RIGHT, 3),
    ("010", VERTICAL_LEFT, 1),
    ("000010", VERTICAL_LEFT, 2),
    ("0000010", VERTICAL_LEFT, 3),
    ("0001", PASS, 0),
    ("001", HORIZONTAL, 0),
    ("0000001", EXTENSION, 0),
    ("0000000", EOL, 0),
];

/// Puts `code` (a string of bits) at every index of `table` (`bits` wide) it begins.
fn place(table: &mut [Code], bits: u32, code: &str, kind: u8, value: u16) {
    let len = code.len() as u32;
    let prefix = u32::from_str_radix(code, 2).expect("binary");
    let shift = bits - len;
    for rest in 0..1u32 << shift {
        table[(prefix << shift | rest) as usize] = Code { kind, len: len as u8, value };
    }
}

/// A run table: its codes, and EOL wherever the bits begin with 11 zeros (the rest is BAD).
fn runs(bits: u32, terminating: &[&str; 64], makeup: &[&str; 27]) -> Vec<Code> {
    let mut t = vec![NO_CODE; 1 << bits];
    for (n, code) in terminating.iter().enumerate() {
        place(&mut t, bits, code, TERM, n as u16);
    }
    for (n, code) in makeup.iter().chain(&SHARED_MAKEUP).enumerate() {
        place(&mut t, bits, code, MAKEUP, 64 * (n as u16 + 1));
    }
    place(&mut t, bits, "00000000000", EOL, 0);
    t
}

fn tables() -> &'static Tables {
    static TABLES: OnceLock<Tables> = OnceLock::new();
    TABLES.get_or_init(|| {
        let mut modes = [NO_CODE; 128];
        for (code, kind, value) in MODES {
            place(&mut modes, 7, code, kind, value);
        }
        Tables { modes, white: runs(12, &WHITE_TERMINATING, &WHITE_MAKEUP), black: runs(13, &BLACK_TERMINATING, &BLACK_MAKEUP) }
    })
}

/// The decoder stops on the strip: it has more runs than a row can hold.
struct Overflow;

/// How a row's decoding ended.
#[derive(PartialEq)]
enum End {
    Row,
    /// The data ran out.
    Eof,
}

struct Decoder<'a> {
    tables: &'static Tables,
    // The bit reader: `avail` bits at the top of `acc`, then the data from `at`.
    src: &'a [u8],
    at: usize,
    acc: u32,
    avail: u32,
    /// Zeros were made up past the end of the data.
    padded: bool,
    width: i32,
    /// Runs a row can hold.
    cap: usize,
    /// Two rows of runs (white, black, white, ...): the row being decoded at `cur`, the
    /// reference row at `refs` (0 or `cap` each).
    runs: Vec<u32>,
    cur: usize,
    refs: usize,
    /// Runs in the row so far.
    n: usize,
    /// Where the row has got to, and the length of a run still being built.
    a0: i32,
    run: i32,
    /// The next changing element on the reference row, and the run it is read from next.
    b1: i32,
    pb: isize,
    /// An EOL was just read (Group 3 needn't look for one).
    eol: bool,
    /// A bad code or row length was met.
    bad: bool,
}

impl<'a> Decoder<'a> {
    fn new(src: &'a [u8], width: usize, two_d: bool, mut runs: Vec<u32>) -> Decoder<'a> {
        let cap = (width + 1).div_ceil(32) * 32 * if two_d { 2 } else { 1 };
        if runs.len() != 2 * cap {
            runs = vec![0; 2 * cap];
        }
        // The reference row before the first is white.
        (runs[cap], runs[cap + 1]) = (width as u32, 0);
        Decoder {
            tables: tables(),
            src,
            at: 0,
            acc: 0,
            avail: 0,
            padded: false,
            width: width as i32,
            cap,
            runs,
            cur: 0,
            refs: cap,
            n: 0,
            a0: 0,
            run: 0,
            b1: 0,
            pb: 0,
            eol: false,
            bad: false,
        }
    }

    fn restart(&mut self) {
        (self.at, self.acc, self.avail, self.eol) = (0, 0, 0, false);
    }

    /// Makes `n` (at most 16) bits available. At the end of the data, zeros make up the rest
    /// while any bits are left; false when none are.
    fn need(&mut self, n: u32) -> bool {
        while self.avail < n {
            match self.src.get(self.at) {
                Some(&b) => {
                    self.acc |= (b as u32) << (24 - self.avail);
                    self.avail += 8;
                    self.at += 1;
                }
                None if self.avail == 0 => return false,
                None => {
                    self.avail = n;
                    self.padded = true;
                }
            }
        }
        true
    }

    fn peek(&self, n: u32) -> u32 {
        self.acc >> (32 - n)
    }

    fn skip(&mut self, n: u32) {
        self.acc = self.acc.checked_shl(n).unwrap_or(0);
        self.avail -= n;
    }

    /// The code at the front of the bits (`bits` looked up in `table`), taken off; None at the
    /// end of the data.
    fn code(&mut self, table: &[Code], bits: u32) -> Option<Code> {
        if !self.need(bits) {
            return None;
        }
        let c = table[self.peek(bits) as usize];
        self.skip(c.len as u32);
        Some(c)
    }

    fn start_row(&mut self) {
        (self.a0, self.run, self.n) = (0, 0, 0);
        self.pb = 0;
        self.b1 = self.reference(0).unwrap_or(0) as i32;
        self.pb = 1;
    }

    /// Run `i` of the reference row; None before the run arrays.
    fn reference(&self, i: isize) -> Option<u32> {
        usize::try_from(self.refs as isize + i).ok().and_then(|i| self.runs.get(i).copied())
    }

    /// Ends the current run at `a0 + x`.
    fn set(&mut self, x: u32) -> Result<(), Overflow> {
        if self.n >= self.cap {
            return Err(Overflow);
        }
        self.runs[self.cur + self.n] = (self.run as u32).wrapping_add(x);
        self.n += 1;
        self.a0 = self.a0.wrapping_add(x as i32);
        self.run = 0;
        Ok(())
    }

    /// Closes the row: a run in progress ends, runs past the width are dropped, and a short
    /// row is completed in white.
    fn close(&mut self) -> Result<(), Overflow> {
        if self.run != 0 {
            self.set(0)?;
        }
        if self.a0 != self.width {
            self.bad = true;
            while self.a0 > self.width && self.n > 0 {
                self.n -= 1;
                self.a0 = self.a0.wrapping_sub(self.runs[self.cur + self.n] as i32);
            }
            if self.a0 < self.width {
                self.a0 = self.a0.max(0);
                if self.n % 2 == 1 {
                    self.set(0)?;
                }
                self.set((self.width - self.a0) as u32)?;
            } else if self.a0 > self.width {
                self.set(self.width as u32)?;
                self.set(0)?;
            }
        }
        Ok(())
    }

    fn done(&mut self) -> Result<End, Overflow> {
        self.close()?;
        Ok(End::Row)
    }

    fn eof(&mut self) -> Result<End, Overflow> {
        self.close()?;
        Ok(End::Eof)
    }

    /// One run of `black` or white pixels (make-up codes and a terminating code); false on a
    /// bad code or EOL, None at the end of the data.
    fn colour_run(&mut self, black: bool) -> Result<Option<bool>, Overflow> {
        let (table, bits) = if black { (&self.tables.black, 13) } else { (&self.tables.white, 12) };
        loop {
            let Some(c) = self.code(table, bits) else { return Ok(None) };
            match c.kind {
                TERM => {
                    self.set(c.value as u32)?;
                    return Ok(Some(true));
                }
                MAKEUP => {
                    self.a0 = self.a0.wrapping_add(c.value as i32);
                    self.run = self.run.wrapping_add(c.value as i32);
                }
                _ => return Ok(Some(false)),
            }
        }
    }

    /// A one-dimensional row.
    fn row_1d(&mut self) -> Result<End, Overflow> {
        loop {
            for black in [false, true] {
                let (table, bits) = if black { (&self.tables.black, 13) } else { (&self.tables.white, 12) };
                loop {
                    let Some(c) = self.code(table, bits) else { return self.eof() };
                    match c.kind {
                        TERM => {
                            self.set(c.value as u32)?;
                            break;
                        }
                        MAKEUP => {
                            self.a0 = self.a0.wrapping_add(c.value as i32);
                            self.run = self.run.wrapping_add(c.value as i32);
                        }
                        EOL => {
                            self.eol = true;
                            return self.done();
                        }
                        _ => {
                            self.bad = true;
                            return self.done();
                        }
                    }
                }
                if self.a0 >= self.width {
                    return self.done();
                }
            }
            // A white and a black run of nothing say nothing.
            let at = self.cur + self.n;
            if self.runs[at - 1] == 0 && self.runs[at - 2] == 0 {
                self.n -= 2;
            }
        }
    }

    /// Moves `b1` to the first changing element of the reference row right of `a0` with the
    /// colour opposite the one at `a0`.
    fn find_b1(&mut self) -> Result<(), Overflow> {
        if self.n != 0 {
            while self.b1 <= self.a0 && self.b1 < self.width {
                if self.pb + 1 >= self.cap as isize {
                    return Err(Overflow);
                }
                let (Some(x), Some(y)) = (self.reference(self.pb), self.reference(self.pb + 1)) else { return Err(Overflow) };
                self.b1 = self.b1.wrapping_add(x.wrapping_add(y) as i32);
                self.pb += 2;
            }
        }
        Ok(())
    }

    /// A two-dimensional row, against the reference row.
    fn row_2d(&mut self) -> Result<End, Overflow> {
        while self.a0 < self.width {
            if self.n >= self.cap {
                return Err(Overflow);
            }
            let Some(c) = self.code(&self.tables.modes, 7) else { return self.eof() };
            match c.kind {
                PASS => {
                    self.find_b1()?;
                    if self.pb + 1 >= self.cap as isize {
                        return Err(Overflow);
                    }
                    let (Some(x), Some(y)) = (self.reference(self.pb), self.reference(self.pb + 1)) else { return Err(Overflow) };
                    self.b1 = self.b1.wrapping_add(x as i32);
                    self.run = self.run.wrapping_add(self.b1.wrapping_sub(self.a0));
                    self.a0 = self.b1;
                    self.b1 = self.b1.wrapping_add(y as i32);
                    self.pb += 2;
                }
                HORIZONTAL => {
                    // Two runs, starting with the colour at a0.
                    let black = self.n % 2 == 1;
                    for colour in [black, !black] {
                        match self.colour_run(colour)? {
                            None => return self.eof(),
                            Some(false) => {
                                self.bad = true;
                                return self.done();
                            }
                            Some(true) => {}
                        }
                    }
                    self.find_b1()?;
                }
                VERTICAL_RIGHT => {
                    self.find_b1()?;
                    self.set(self.b1.wrapping_sub(self.a0).wrapping_add(c.value as i32) as u32)?;
                    if self.pb >= self.cap as isize {
                        return Err(Overflow);
                    }
                    let Some(x) = self.reference(self.pb) else { return Err(Overflow) };
                    self.b1 = self.b1.wrapping_add(x as i32);
                    self.pb += 1;
                }
                VERTICAL_LEFT => {
                    self.find_b1()?;
                    if self.b1 < self.a0.wrapping_add(c.value as i32) {
                        self.bad = true;
                        return self.done();
                    }
                    self.set(self.b1.wrapping_sub(self.a0).wrapping_sub(c.value as i32) as u32)?;
                    self.pb -= 1;
                    let Some(x) = self.reference(self.pb) else {
                        self.bad = true;
                        return self.done();
                    };
                    self.b1 = self.b1.wrapping_sub(x as i32);
                }
                EXTENSION | EOL => {
                    // Uncompressed mode isn't decoded; an EOL ends the row (and, in Group 4,
                    // the block).
                    self.runs[self.cur + self.n] = self.width.wrapping_sub(self.a0) as u32;
                    self.n += 1;
                    if c.kind == EXTENSION {
                        self.bad = true;
                        return self.done();
                    }
                    if !self.need(4) {
                        return self.eof();
                    }
                    if self.peek(4) != 0 {
                        self.bad = true;
                    }
                    self.skip(4);
                    self.eol = true;
                    return self.done();
                }
                _ => unreachable!("every mode code is in the table"),
            }
        }
        if self.run != 0 {
            // A pass ending short of the width must be followed by a vertical 0.
            if self.run.wrapping_add(self.a0) < self.width {
                if !self.need(1) {
                    return self.eof();
                }
                if self.peek(1) == 0 {
                    self.bad = true;
                    return self.done();
                }
                self.skip(1);
            }
            self.set(0)?;
        }
        self.done()
    }

    /// Draws the row's runs into `row` (zeroed first). Runs past the width are cut, in the
    /// run arrays too (the next row refers to them).
    fn fill(&mut self, row: &mut [u8]) {
        row.fill(0);
        let mut n = self.n;
        if n % 2 == 1 {
            if let Some(r) = self.runs.get_mut(self.cur + n) {
                *r = 0;
            }
            n += 1;
        }
        let width = self.width as u32;
        let mut x = 0u32;
        for i in 0..n {
            let Some(r) = self.runs.get_mut(self.cur + i) else { break };
            if x as u64 + *r as u64 > width as u64 {
                *r = width - x;
            }
            let run = *r;
            if i % 2 == 1 && run != 0 {
                set_ones(row, x as usize, (x + run) as usize);
            }
            x += run;
        }
    }

    /// The finished row becomes the reference for the next (with an end run of nothing).
    fn next_reference(&mut self, always: bool) -> Result<(), Overflow> {
        if always || self.n < self.cap {
            self.set(0)?;
        }
        std::mem::swap(&mut self.cur, &mut self.refs);
        Ok(())
    }

    /// Before a Group 3 row: skips to just past the next EOL code. False when the data ends
    /// before one (None) or holds no further EOL (Some(false)).
    fn sync(&mut self) -> Option<bool> {
        if !self.eol {
            loop {
                if !self.need(11) {
                    return None;
                }
                if self.peek(11) == 0 {
                    break;
                }
                self.skip(1);
            }
        }
        loop {
            if !self.need(8) {
                return Some(false);
            }
            if self.peek(8) != 0 {
                break;
            }
            self.skip(8);
        }
        while self.peek(1) == 0 {
            self.skip(1);
        }
        self.skip(1);
        self.eol = false;
        Some(true)
    }
}

/// Sets bits `from..to` of a packed row.
fn set_ones(row: &mut [u8], from: usize, to: usize) {
    let (first, last) = (from / 8, (to - 1) / 8);
    let head = 0xFFu8 >> (from % 8);
    let tail = 0xFFu8 << (7 - (to - 1) % 8);
    if first == last {
        row[first] |= head & tail;
        return;
    }
    row[first] |= head;
    row[first + 1..last].fill(0xFF);
    row[last] |= tail;
}

/// What the chunks of a page carry from one to the next, as the reference reader carries it:
/// whether Group 3 rows still follow EOL codes, and the run arrays (a damaged row can reach past
/// the end of its reference row into runs an earlier row left there). A page's chunks are
/// decoded in order with one of these.
#[derive(Clone, Debug)]
pub(crate) struct Carry {
    eol_codes: bool,
    runs: Vec<u32>,
}

impl Default for Carry {
    fn default() -> Carry {
        Carry { eol_codes: true, runs: Vec::new() }
    }
}

/// Decodes `rows` rows of `width` pixels from `src` into `out`, each `stride` bytes (at least
/// `width` bits). `odd`: the data starts at an odd offset in its file. `carry`: the page's state
/// after its previous chunk. Returns the rows written (a row the data ends in is written as far
/// as it goes) and what was wrong, if anything.
#[allow(clippy::too_many_arguments)]
pub(crate) fn decode(
    src: &[u8],
    odd: bool,
    coding: Coding,
    carry: &mut Carry,
    width: usize,
    rows: usize,
    stride: usize,
    out: &mut [u8],
) -> (usize, Option<Error>) {
    if width == 0 || width > i32::MAX as usize / 2 || stride < width.div_ceil(8) || out.len() < rows.saturating_mul(stride) {
        return (0, Some(Error::Invalid("fax row size")));
    }
    let two_d = matches!(coding, Coding::Group3 { two_d: true } | Coding::Group4);
    let mut d = Decoder::new(src, width, two_d, std::mem::take(&mut carry.runs));
    let result = decode_rows(&mut d, odd, coding, &mut carry.eol_codes, rows, stride, out);
    carry.runs = d.runs;
    result
}

fn decode_rows(d: &mut Decoder, odd: bool, coding: Coding, eol_codes: &mut bool, rows: usize, stride: usize, out: &mut [u8]) -> (usize, Option<Error>) {
    let overflow = Some(Error::Invalid("more fax runs than a row holds"));
    let mut row = 0;
    'restart: loop {
        while row < rows {
            let line = &mut out[row * stride..(row + 1) * stride];
            d.start_row();
            let end = match coding {
                Coding::Rle { .. } => d.row_1d(),
                Coding::Group4 => d.row_2d(),
                Coding::Group3 { two_d } => {
                    let synced = if *eol_codes { d.sync() } else { Some(true) };
                    match synced {
                        Some(false) => {
                            *eol_codes = false;
                            d.restart();
                            continue 'restart;
                        }
                        None => d.eof(),
                        Some(true) if !two_d => d.row_1d(),
                        Some(true) => {
                            if d.need(1) {
                                let one_d = d.peek(1) == 1;
                                d.skip(1);
                                if one_d { d.row_1d() } else { d.row_2d() }
                            } else {
                                d.eof()
                            }
                        }
                    }
                }
            };
            let Ok(end) = end else { return (row, overflow) };
            d.fill(line);
            if end == End::Eof || coding == Coding::Group4 && d.eol {
                return (row + 1, Some(Error::Truncated));
            }
            match coding {
                Coding::Rle { word: false } => {
                    // The next row starts at the next byte.
                    d.skip(d.avail % 8);
                }
                Coding::Rle { word: true } => {
                    // The next row starts at the next 16-bit word of the file. (The reference
                    // reader aligns its bit buffer instead, and loses its place whenever a row
                    // ends with 8 or more bits buffered: it can't read these files back.)
                    let mut next = if d.padded { d.src.len() } else { (d.at * 8 - d.avail as usize).div_ceil(8) };
                    if (next + odd as usize) % 2 == 1 {
                        next += 1;
                    }
                    (d.at, d.acc, d.avail) = (next, 0, 0);
                }
                Coding::Group4 => {
                    if d.next_reference(true).is_err() {
                        return (row + 1, overflow);
                    }
                }
                Coding::Group3 { two_d: true } => {
                    let _ = d.next_reference(false);
                }
                Coding::Group3 { two_d: false } => {}
            }
            row += 1;
        }
        break;
    }
    (rows, d.bad.then_some(Error::Invalid("bad fax code or row length")))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Packs a string of bits ('0'/'1', spaces ignored) MSB first, zero-padded.
    fn pack(bits: &str) -> Vec<u8> {
        let bits: Vec<u8> = bits.bytes().filter(|b| !b.is_ascii_whitespace()).map(|b| b - b'0').collect();
        bits.chunks(8).map(|c| c.iter().enumerate().fold(0u8, |a, (i, &b)| a | b << (7 - i))).collect()
    }

    #[test]
    fn tables_are_prefix_codes() {
        // Each code owns all the indices it begins (no code is a prefix of another), every
        // length has its code, and only the region of zeros that isn't EOL is BAD.
        let t = tables();
        for (table, bits, bad) in [(&t.white, 12u32, 14), (&t.black, 13, 28)] {
            let mut owned = std::collections::BTreeMap::new();
            for c in table.iter().filter(|c| matches!(c.kind, TERM | MAKEUP)) {
                *owned.entry((c.kind, c.value, c.len)).or_insert(0u32) += 1;
            }
            assert_eq!(owned.len(), 64 + 27 + 13);
            assert!(owned.iter().all(|(&(_, _, len), &n)| n == 1 << (bits - len as u32)));
            assert_eq!(table.iter().filter(|c| c.kind == BAD).count(), bad);
            assert_eq!(table.iter().filter(|c| c.kind == EOL).count(), 1 << (bits - 11));
        }
        assert!(t.modes.iter().all(|c| c.len > 0));
    }

    #[test]
    fn one_dimensional_rows() {
        // Width 20: white 3 black 2 white 15; then white 0 black 20 (a make-up-less row);
        // byte-aligned rows.
        let w3 = "1000";
        let b2 = "11";
        let w15 = "110101";
        let w0 = "00110101";
        let b20 = "00001101000";
        let mut bits = String::new();
        let row1 = format!("{w3}{b2}{w15}");
        bits += &row1;
        bits += &"0".repeat((8 - row1.len() % 8) % 8);
        bits += &format!("{w0}{b20}");
        let data = pack(&bits);
        let mut out = vec![0u8; 6];
        let (rows, damage) = decode(&data, false, Coding::Rle { word: false }, &mut Carry::default(), 20, 2, 3, &mut out);
        assert_eq!((rows, damage), (2, None));
        assert_eq!(out, [0b0001_1000, 0, 0, 0xFF, 0xFF, 0xF0]);
        // The same rows as Group 3, after EOL codes (with fill bits before the second).
        let eol = "000000000001";
        let g3 = pack(&format!("{eol}{row1}0000{eol}{w0}{b20}{eol}{eol}"));
        let mut out2 = vec![0u8; 6];
        assert_eq!(decode(&g3, false, Coding::Group3 { two_d: false }, &mut Carry::default(), 20, 2, 3, &mut out2), (2, None));
        assert_eq!(out2, out);
        // Word-aligned rows: row 1 ends 12 bits into the data with 12 more bits buffered; row 2
        // starts at the second word (reading on from the buffer's end would miss it).
        let rlew = pack(&format!("{row1}0000{w0}{b20}"));
        let mut out3 = vec![0u8; 6];
        assert_eq!(decode(&rlew, false, Coding::Rle { word: true }, &mut Carry::default(), 20, 2, 3, &mut out3), (2, None));
        assert_eq!(out3, out);
        // From an odd file offset the first word boundary is a byte in.
        let rlew_odd = pack(&format!("{row1}000000000000{w0}{b20}"));
        let mut out4 = vec![0u8; 6];
        assert_eq!(decode(&rlew_odd, true, Coding::Rle { word: true }, &mut Carry::default(), 20, 2, 3, &mut out4), (2, None));
        assert_eq!(out4, out);
    }

    #[test]
    fn two_dimensional_rows() {
        // Width 16. Row 1 (against white): horizontal white 4 black 4, then V0 to the end
        // (b1 is the width). Row 2: V0 (b1 = 4), VR1 (b1 = 8 -> 9), V0 to the end.
        let row1 = "001 1011 011 1";
        let row2 = "1 011 1";
        let data = pack(&format!("{row1} {row2}"));
        let mut out = vec![0u8; 4];
        assert_eq!(decode(&data, false, Coding::Group4, &mut Carry::default(), 16, 2, 2, &mut out), (2, None));
        assert_eq!(out, [0x0F, 0x00, 0x0F, 0x80]);
        // Group 3 with 2D rows: EOL + 1, row 1 one-dimensional (white 4, black 4, white 8);
        // EOL + 0, row 2 as above.
        let eol = "000000000001";
        let g3 = pack(&format!("{eol}1 1011 011 10011 {eol}0 {row2}"));
        let mut out2 = vec![0u8; 4];
        assert_eq!(decode(&g3, false, Coding::Group3 { two_d: true }, &mut Carry::default(), 16, 2, 2, &mut out2), (2, None));
        assert_eq!(out2, out);
    }

    #[test]
    fn damaged_rows() {
        // A bad code ends the row in white; the data ending early keeps what was decoded.
        let data = pack("1000 11 0000000011");
        let mut out = vec![0u8; 3];
        let (rows, damage) = decode(&data, false, Coding::Rle { word: false }, &mut Carry::default(), 20, 1, 3, &mut out);
        assert_eq!((rows, damage), (1, Some(Error::Invalid("bad fax code or row length"))));
        assert_eq!(out, [0b0001_1000, 0, 0]);
        // One row, then zero bits: an EOL, and the block ends with the data.
        let (rows, damage) = decode(&pack("1"), false, Coding::Group4, &mut Carry::default(), 16, 3, 2, &mut [0u8; 6]);
        assert_eq!((rows, damage), (2, Some(Error::Truncated)));
        assert_eq!(decode(&[], false, Coding::Rle { word: true }, &mut Carry::default(), 8, 1, 1, &mut [0u8; 1]).1, Some(Error::Truncated));
    }
}
