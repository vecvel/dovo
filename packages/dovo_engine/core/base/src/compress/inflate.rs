//! Inflate: RFC 1951 deflate streams, raw or in RFC 1950 zlib framing.
//!
//! Prefix codes decode through two-level lookup tables (a 9-bit first level for literals and
//! lengths, 6 bits for distances, a second level for longer codes) from a 64-bit bit buffer. The
//! first levels are kept small because every block builds its tables anew: PDF files hold
//! thousands of streams of a few kilobytes each, where building took longer than decoding.
//! [`Inflater`] hands its output out in pieces of any size, keeping only the 32 KB window the
//! format can refer back to plus what it has decoded ahead, so a large picture's rows can be
//! unfiltered as they come; [`inflate_zlib`] and [`inflate_raw`] give the whole output at once.

use super::checksum::adler32;

/// Why a stream stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InflateError {
    /// The input ended before the last block did.
    Truncated,
    /// Bits that no valid stream holds (a bad header, block type, code or distance).
    Invalid,
    /// The output grew past the limit.
    TooLarge,
    /// The zlib trailer's checksum doesn't match the output.
    Checksum,
}

/// How the deflate stream is wrapped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Framing {
    /// A bare deflate stream.
    Raw,
    /// A 2-byte zlib header, the deflate stream and an Adler-32 of the output.
    Zlib,
}

const WINDOW: usize = 32 * 1024;
/// Bits looked up at once in the first table level.
const LIT_ROOT: u32 = 9;
const DIST_ROOT: u32 = 6;

// A table entry: bits 0..8 the code's length (or, for a link, the second level's index bits),
// bits 8..16 the kind, bits 16..32 the value (literal byte, length or distance base, or the
// second level's offset).
const KIND_LITERAL: u32 = 0;
const KIND_LENGTH: u32 = 1; // + extra bits << 4
const KIND_END: u32 = 2;
const KIND_LINK: u32 = 3;
const KIND_INVALID: u32 = 15;

const LEN_BASE: [u16; 29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
const LEN_EXTRA: [u8; 29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const DIST_EXTRA: [u8; 30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
const CL_ORDER: [usize; 19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

#[inline]
const fn entry(len: u32, kind: u32, value: u32) -> u32 {
    len | (kind << 8) | (value << 16)
}

/// Fills `table` with a two-level decoding table for the code of `lengths` (0 = unused), symbols
/// mapped to entries by `entry_of`. False when the code is over-subscribed. An incomplete code
/// decodes what it has; the missing codes are invalid entries.
fn build_table(table: &mut Vec<u32>, lengths: &[u8], root: u32, entry_of: impl Fn(usize, u32) -> u32) -> bool {
    let mut counts = [0u16; 16];
    for &l in lengths {
        counts[l as usize] += 1;
    }
    counts[0] = 0;
    let mut left = 1i32;
    for &c in &counts[1..] {
        left = (left << 1) - c as i32;
        if left < 0 {
            return false;
        }
    }
    // Canonical codes, first of each length.
    let mut next = [0u32; 16];
    let mut code = 0u32;
    for len in 1..16 {
        code = (code + counts[len - 1] as u32) << 1;
        next[len] = code;
    }
    debug_assert!(root <= LIT_ROOT && lengths.len() <= 288);
    let size = 1usize << root;
    table.clear();
    table.resize(size, entry(0, KIND_INVALID, 0));
    // Second-level sizes: for each root prefix, the longest code under it (roots are at most 10
    // bits, alphabets at most 288 symbols).
    let mut longest = [0u8; 1 << LIT_ROOT];
    let longest = &mut longest[..size];
    let mut codes = [0u32; 288];
    for (sym, &len) in lengths.iter().enumerate() {
        if len == 0 {
            continue;
        }
        let c = next[len as usize];
        next[len as usize] += 1;
        let rev = c.reverse_bits() >> (32 - len as u32);
        codes[sym] = rev;
        if len as u32 > root {
            let prefix = (rev & (size as u32 - 1)) as usize;
            longest[prefix] = longest[prefix].max(len);
        }
    }
    for (prefix, &long) in longest.iter().enumerate() {
        if long == 0 {
            continue;
        }
        let bits = long as u32 - root;
        let offset = table.len() as u32;
        table[prefix] = entry(bits, KIND_LINK, offset);
        table.resize(table.len() + (1 << bits), entry(0, KIND_INVALID, 0));
    }
    for (sym, &len) in lengths.iter().enumerate() {
        if len == 0 {
            continue;
        }
        let len = len as u32;
        let rev = codes[sym];
        if len <= root {
            let e = entry_of(sym, len);
            let mut i = rev as usize;
            while i < size {
                table[i] = e;
                i += 1 << len;
            }
        } else {
            let link = table[(rev & (size as u32 - 1)) as usize];
            let (bits, offset) = (link & 0xFF, (link >> 16) as usize);
            let sub_len = len - root;
            let e = entry_of(sym, sub_len);
            let mut i = (rev >> root) as usize;
            while i < 1 << bits {
                table[offset + i] = e;
                i += 1 << sub_len;
            }
        }
    }
    true
}

fn lit_entry(sym: usize, len: u32) -> u32 {
    match sym {
        0..=255 => entry(len, KIND_LITERAL, sym as u32),
        256 => entry(len, KIND_END, 0),
        257..=285 => {
            let i = sym - 257;
            entry(len, KIND_LENGTH | ((LEN_EXTRA[i] as u32) << 4), LEN_BASE[i] as u32)
        }
        _ => entry(len, KIND_INVALID, 0),
    }
}

fn dist_entry(sym: usize, len: u32) -> u32 {
    if sym < 30 { entry(len, (DIST_EXTRA[sym] as u32) << 4, DIST_BASE[sym] as u32) } else { entry(len, KIND_INVALID, 0) }
}

fn code_len_entry(sym: usize, len: u32) -> u32 {
    entry(len, 0, sym as u32)
}

/// The rest of the input after the current piece (PNG splits one stream over many chunks).
type Pieces<'a> = Box<dyn Iterator<Item = &'a [u8]> + 'a>;

/// Least-significant-bit-first reader over the input, which may come in pieces; reading past the
/// end gives zeros and counts them, so a stream that needed them is reported truncated.
struct Bits<'a> {
    src: &'a [u8],
    pos: usize,
    buf: u64,
    count: u32,
    /// Zero bytes put in past the end.
    padded: u32,
    /// Bytes of the pieces before `src`.
    base: usize,
    more: Pieces<'a>,
}

impl<'a> Bits<'a> {
    #[inline]
    fn refill(&mut self) {
        if self.count > 56 {
            return;
        }
        if self.pos + 8 <= self.src.len() {
            let mut w = [0u8; 8];
            w.copy_from_slice(&self.src[self.pos..self.pos + 8]);
            self.buf |= u64::from_le_bytes(w) << self.count;
            let taken = (63 - self.count) >> 3;
            self.pos += taken as usize;
            self.count += taken << 3;
        } else {
            self.refill_slow();
        }
    }

    #[cold]
    fn refill_slow(&mut self) {
        while self.count <= 56 {
            if self.pos < self.src.len() || self.next_piece() {
                self.buf |= (self.src[self.pos] as u64) << self.count;
                self.pos += 1;
            } else {
                self.padded += 1;
            }
            self.count += 8;
        }
    }

    /// Moves to the next non-empty piece of input; false at the end.
    fn next_piece(&mut self) -> bool {
        if self.padded != 0 {
            return false;
        }
        for piece in self.more.by_ref() {
            if !piece.is_empty() {
                self.base += self.src.len();
                self.src = piece;
                self.pos = 0;
                return true;
            }
        }
        false
    }

    #[inline]
    fn peek(&self, n: u32) -> u32 {
        (self.buf & ((1u64 << n) - 1)) as u32
    }

    #[inline]
    fn consume(&mut self, n: u32) {
        self.buf >>= n;
        self.count -= n;
    }

    #[inline]
    fn take(&mut self, n: u32) -> u32 {
        self.refill();
        let v = self.peek(n);
        self.consume(n);
        v
    }

    /// Whether bits past the end of the input were used.
    #[inline]
    fn overran(&self) -> bool {
        self.count < 8 * self.padded
    }

    fn align(&mut self) {
        self.consume(self.count & 7);
    }

    /// Bytes of input used: through the next unread bit's byte.
    fn byte_pos(&self) -> usize {
        (self.base + self.pos + self.padded as usize).saturating_sub((self.count / 8) as usize)
    }

    /// Copies up to `n` whole bytes (the reader is at a byte boundary) to `out`: the count, less
    /// than `n` only at the end of the input.
    fn copy_bytes(&mut self, n: usize, out: &mut Vec<u8>) -> usize {
        let mut copied = 0;
        // Bytes already in the bit buffer first.
        while copied < n && self.count >= 8 {
            let b = self.peek(8) as u8;
            self.consume(8);
            if self.overran() {
                return copied;
            }
            out.push(b);
            copied += 1;
        }
        // The buffer is empty, but a fast refill may have left the next bytes above its count:
        // they are about to be copied directly.
        if copied < n {
            self.buf = 0;
        }
        while copied < n {
            if self.pos == self.src.len() && !self.next_piece() {
                break;
            }
            let k = (n - copied).min(self.src.len() - self.pos);
            out.extend_from_slice(&self.src[self.pos..self.pos + k]);
            self.pos += k;
            copied += k;
        }
        copied
    }

    /// One symbol through `table` (first level `root` bits).
    #[inline]
    fn decode(&mut self, table: &[u32], root: u32) -> u32 {
        self.refill();
        let mut e = table[self.peek(root) as usize];
        if (e >> 8) & 0xFF == KIND_LINK {
            let bits = e & 0xFF;
            let offset = (e >> 16) as usize;
            let sub = (self.buf >> root) as u32 & ((1 << bits) - 1);
            self.consume(root);
            e = table[offset + sub as usize];
        }
        self.consume(e & 0xFF);
        e
    }
}

/// How a run of [`fast_codes`] ended.
enum Step {
    Stopped,
    End,
    Failed(InflateError),
}

const MAX_MATCH: usize = 258;

/// Decodes symbols into `buf` from index `i` until `stop` is reached (a match may run up to 258
/// bytes past it, and copies may write 7 bytes beyond that: `buf` has the room), the block ends
/// or the stream is bad. Every symbol's bits fit in one refill: a code (15 bits) and its extra
/// bits (5), a distance code (15) and its extra bits (13) are 48 of the 56 a refill guarantees.
fn fast_codes(bits: &mut Bits<'_>, lit: &[u32], dist: &[u32], buf: &mut [u8], mut i: usize, stop: usize) -> (Step, usize) {
    while i < stop {
        // A symbol read with bits past the end of the input is damage: it isn't handed out.
        let before = i;
        bits.refill();
        let mut e = lit[bits.peek(LIT_ROOT) as usize];
        if (e >> 8) & 0xFF == KIND_LINK {
            let sub = (bits.buf >> LIT_ROOT) as u32 & ((1 << (e & 0xFF)) - 1);
            bits.consume(LIT_ROOT);
            e = lit[(e >> 16) as usize + sub as usize];
        }
        bits.consume(e & 0xFF);
        let kind = (e >> 8) & 0x0F;
        if kind == KIND_LITERAL {
            buf[i] = (e >> 16) as u8;
            i += 1;
            // Literals are at most 15 bits: two more fit in what the refill left (at least 41).
            let e2 = lit[bits.peek(LIT_ROOT) as usize];
            if (e2 >> 8) & 0xFF == KIND_LITERAL {
                bits.consume(e2 & 0xFF);
                buf[i] = (e2 >> 16) as u8;
                i += 1;
                let e3 = lit[bits.peek(LIT_ROOT) as usize];
                if (e3 >> 8) & 0xFF == KIND_LITERAL {
                    bits.consume(e3 & 0xFF);
                    buf[i] = (e3 >> 16) as u8;
                    i += 1;
                }
            }
        } else if kind == KIND_LENGTH {
            let extra = (e >> 12) & 0x0F;
            let length = (e >> 16) as usize + bits.peek(extra) as usize;
            bits.consume(extra);
            let mut d = dist[bits.peek(DIST_ROOT) as usize];
            if (d >> 8) & 0xFF == KIND_LINK {
                let sub = (bits.buf >> DIST_ROOT) as u32 & ((1 << (d & 0xFF)) - 1);
                bits.consume(DIST_ROOT);
                d = dist[(d >> 16) as usize + sub as usize];
            }
            bits.consume(d & 0xFF);
            if (d >> 8) & 0x0F == KIND_INVALID {
                return if bits.overran() { (Step::Failed(InflateError::Truncated), before) } else { (Step::Failed(InflateError::Invalid), i) };
            }
            let dextra = (d >> 12) & 0x0F;
            let distance = (d >> 16) as usize + bits.peek(dextra) as usize;
            bits.consume(dextra);
            if distance > i {
                return if bits.overran() { (Step::Failed(InflateError::Truncated), before) } else { (Step::Failed(InflateError::Invalid), i) };
            }
            copy_match(buf, i, distance, length);
            i += length;
        } else if kind == KIND_END {
            if bits.overran() {
                return (Step::Failed(InflateError::Truncated), before);
            }
            return (Step::End, i);
        } else {
            return if bits.overran() { (Step::Failed(InflateError::Truncated), before) } else { (Step::Failed(InflateError::Invalid), i) };
        }
        if bits.padded != 0 && bits.overran() {
            return (Step::Failed(InflateError::Truncated), before);
        }
    }
    (Step::Stopped, i)
}

/// Copies `len` bytes from `distance` back to `i`, as deflate defines it (an overlapping copy
/// repeats the pattern); may write up to 7 bytes past the end.
#[inline(always)]
fn copy_match(buf: &mut [u8], i: usize, distance: usize, len: usize) {
    let src = i - distance;
    if distance >= 8 {
        let mut k = 0;
        while k < len {
            let v: [u8; 8] = buf[src + k..src + k + 8].try_into().unwrap();
            buf[i + k..i + k + 8].copy_from_slice(&v);
            k += 8;
        }
    } else if distance == 1 {
        let b = buf[src];
        buf[i..i + len].fill(b);
    } else {
        for k in 0..len {
            buf[i + k] = buf[src + k];
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Block {
    /// Next is a block header (or, after the last block, the trailer).
    Header,
    Stored(usize),
    Codes,
    Done,
}

/// A deflate stream decoded in pieces: [`Inflater::read`] fills a buffer, as `std::io::Read`
/// does.
pub struct Inflater<'a> {
    bits: Bits<'a>,
    framing: Framing,
    block: Block,
    last: bool,
    lit: Vec<u32>,
    dist: Vec<u32>,
    /// Decoded bytes: the window already handed out, then what hasn't been.
    out: Vec<u8>,
    handed: usize,
    total: u64,
    limit: u64,
    adler: u32,
    trailer_checked: bool,
    error: Option<InflateError>,
}

impl<'a> Inflater<'a> {
    /// A decoder over the whole compressed `input`, giving at most `limit` bytes.
    pub fn new(input: &'a [u8], framing: Framing, limit: u64) -> Inflater<'a> {
        Inflater::with_pieces(std::iter::once(input), framing, limit)
    }

    /// A decoder over compressed input that comes in pieces (PNG's data chunks), read as they're
    /// needed.
    pub fn with_pieces(pieces: impl Iterator<Item = &'a [u8]> + 'a, framing: Framing, limit: u64) -> Inflater<'a> {
        let mut inf = Inflater {
            bits: Bits { src: &[], pos: 0, buf: 0, count: 0, padded: 0, base: 0, more: Box::new(pieces) },
            framing,
            block: Block::Header,
            last: false,
            lit: Vec::new(),
            dist: Vec::new(),
            out: Vec::new(),
            handed: 0,
            total: 0,
            limit,
            adler: 1,
            trailer_checked: false,
            error: None,
        };
        if framing == Framing::Zlib {
            let (cmf, flg) = (inf.bits.take(8), inf.bits.take(8));
            if inf.bits.overran() {
                inf.error = Some(InflateError::Truncated);
            } else if cmf & 0x0F != 8 || cmf >> 4 > 7 || !(cmf << 8 | flg).is_multiple_of(31) || flg & 0x20 != 0 {
                inf.error = Some(InflateError::Invalid);
            }
        }
        inf
    }

    /// Fills `dst` as far as the stream goes: the count, which is less than `dst.len()` only at
    /// the end of the stream. An error comes once everything before it has been handed out.
    pub fn read(&mut self, dst: &mut [u8]) -> Result<usize, InflateError> {
        let mut filled = 0;
        while filled < dst.len() {
            if self.handed == self.out.len() {
                if let Some(e) = self.error {
                    if filled > 0 {
                        break;
                    }
                    return Err(e);
                }
                if self.block == Block::Done {
                    if self.framing == Framing::Zlib && !self.trailer_checked {
                        self.trailer_checked = true;
                        self.check_trailer();
                        continue;
                    }
                    break;
                }
                // Keep the window, drop what is older.
                if self.out.len() > 4 * WINDOW {
                    let drop = self.out.len() - WINDOW;
                    self.out.drain(..drop);
                    self.handed -= drop;
                }
                let want = self.out.len() + (dst.len() - filled).clamp(WINDOW, 1 << 20);
                if let Err(e) = self.run(want, None) {
                    self.error = Some(e);
                }
                continue;
            }
            let n = (self.out.len() - self.handed).min(dst.len() - filled);
            let piece = &self.out[self.handed..self.handed + n];
            dst[filled..filled + n].copy_from_slice(piece);
            if self.framing == Framing::Zlib {
                self.adler = adler32(self.adler, piece);
            }
            self.handed += n;
            filled += n;
        }
        Ok(filled)
    }

    /// Whether the whole stream (and its trailer) has been decoded and handed out.
    pub fn finished(&self) -> bool {
        self.block == Block::Done
            && self.handed == self.out.len()
            && self.error.is_none()
            && (self.framing == Framing::Raw || self.trailer_checked)
    }

    /// Bytes of input used so far (all of it at the end of the stream and its trailer).
    pub fn input_used(&self) -> usize {
        self.bits.byte_pos().min(self.bits.base + self.bits.pos)
    }

    fn check_trailer(&mut self) {
        self.bits.align();
        let mut stored = 0u32;
        for _ in 0..4 {
            stored = stored << 8 | self.bits.take(8);
        }
        if self.bits.overran() {
            self.error = Some(InflateError::Truncated);
        } else if stored != self.adler {
            self.error = Some(InflateError::Checksum);
        }
    }

    /// Decodes until `out` holds at least `want` bytes or the stream ends. `checks` emulates the
    /// whole-output functions' limit rule: (limit, next 64 KB mark).
    fn run(&mut self, want: usize, mut checks: Option<(usize, usize)>) -> Result<(), InflateError> {
        loop {
            match self.block {
                Block::Done => return Ok(()),
                Block::Header => {
                    if self.last {
                        self.block = Block::Done;
                        return Ok(());
                    }
                    let h = self.bits.take(3);
                    if self.bits.overran() {
                        return Err(InflateError::Truncated);
                    }
                    self.last = h & 1 == 1;
                    match h >> 1 {
                        0 => {
                            self.bits.align();
                            let len = self.bits.take(16);
                            let nlen = self.bits.take(16);
                            if self.bits.overran() {
                                return Err(InflateError::Truncated);
                            }
                            if len != !nlen & 0xFFFF {
                                return Err(InflateError::Invalid);
                            }
                            self.block = Block::Stored(len as usize);
                        }
                        1 => {
                            self.fixed_tables();
                            self.block = Block::Codes;
                        }
                        2 => {
                            self.dynamic_tables()?;
                            self.block = Block::Codes;
                        }
                        _ => return Err(InflateError::Invalid),
                    }
                }
                Block::Stored(left) => {
                    let room = want.saturating_sub(self.out.len()).max(1);
                    let n = left.min(room);
                    self.grow(n, &mut checks)?;
                    if self.bits.copy_bytes(n, &mut self.out) < n {
                        return Err(InflateError::Truncated);
                    }
                    self.block = if left == n { Block::Header } else { Block::Stored(left - n) };
                    if let Some((limit, mark)) = checks.as_mut()
                        && self.out.len() >= *mark
                    {
                        if self.out.len() > *limit {
                            return Err(InflateError::TooLarge);
                        }
                        *mark = (self.out.len() / 65536 + 1) * 65536;
                    }
                    if self.out.len() >= want {
                        return Ok(());
                    }
                }
                Block::Codes => {
                    if self.codes(want, &mut checks)? {
                        self.block = Block::Header;
                    } else {
                        return Ok(());
                    }
                }
            }
        }
    }

    /// Room for `n` more bytes under the limit.
    #[inline]
    fn grow(&mut self, n: usize, checks: &mut Option<(usize, usize)>) -> Result<(), InflateError> {
        self.total += n as u64;
        let cap = match checks {
            Some((limit, _)) => limit.saturating_add(65536) as u64,
            None => self.limit,
        };
        if self.total > cap { Err(InflateError::TooLarge) } else { Ok(()) }
    }

    /// Decodes symbols of the current block: true at its end, false when `want` is reached.
    fn codes(&mut self, want: usize, checks: &mut Option<(usize, usize)>) -> Result<bool, InflateError> {
        let lit = std::mem::take(&mut self.lit);
        let dist = std::mem::take(&mut self.dist);
        let result = self.codes_with(&lit, &dist, want, checks);
        self.lit = lit;
        self.dist = dist;
        result
    }

    fn codes_with(&mut self, lit: &[u32], dist: &[u32], want: usize, checks: &mut Option<(usize, usize)>) -> Result<bool, InflateError> {
        loop {
            let len = self.out.len();
            // Where this run stops: the caller's want, the next 64 KB mark (whole-output rule) or
            // just past the limit.
            let stop = match checks {
                Some((limit, mark)) => {
                    if len >= *mark {
                        if len > *limit {
                            return Err(InflateError::TooLarge);
                        }
                        *mark = (len / 65536 + 1) * 65536;
                    }
                    want.min(*mark)
                }
                None => {
                    if self.total > self.limit {
                        return Err(InflateError::TooLarge);
                    }
                    let room = (self.limit - self.total).min(usize::MAX as u64 / 2) as usize;
                    want.min(len + room + 1)
                }
            };
            if len >= want {
                return Ok(false);
            }
            self.out.resize(stop + MAX_MATCH + 8, 0);
            let (step, end) = fast_codes(&mut self.bits, lit, dist, &mut self.out, len, stop);
            self.out.truncate(end);
            self.total += (end - len) as u64;
            // A match can run past the limit: what is past it is never handed out.
            if checks.is_none() && self.total > self.limit {
                let past = (self.total - self.limit) as usize;
                self.out.truncate(end - past);
                return Err(InflateError::TooLarge);
            }
            match step {
                Step::Stopped => {}
                Step::End => return Ok(true),
                Step::Failed(e) => return Err(e),
            }
        }
    }

    fn fixed_tables(&mut self) {
        let mut lengths = [0u8; 288];
        lengths[..144].fill(8);
        lengths[144..256].fill(9);
        lengths[256..280].fill(7);
        lengths[280..].fill(8);
        build_table(&mut self.lit, &lengths, LIT_ROOT, lit_entry);
        build_table(&mut self.dist, &[5u8; 32], DIST_ROOT, dist_entry);
    }

    fn dynamic_tables(&mut self) -> Result<(), InflateError> {
        let b = &mut self.bits;
        let hlit = b.take(5) as usize + 257;
        let hdist = b.take(5) as usize + 1;
        let hclen = b.take(4) as usize + 4;
        if hlit > 286 || hdist > 30 {
            return Err(InflateError::Invalid);
        }
        let mut cl = [0u8; 19];
        for &i in &CL_ORDER[..hclen] {
            cl[i] = b.take(3) as u8;
        }
        if b.overran() {
            return Err(InflateError::Truncated);
        }
        let mut cl_table = Vec::new();
        if !build_table(&mut cl_table, &cl, 7, code_len_entry) {
            return Err(InflateError::Invalid);
        }
        let total = hlit + hdist;
        let mut lengths = [0u8; 316];
        let mut n = 0;
        while n < total {
            let e = b.decode(&cl_table, 7);
            if (e >> 8) & 0x0F == KIND_INVALID {
                return Err(if b.overran() { InflateError::Truncated } else { InflateError::Invalid });
            }
            let sym = e >> 16;
            if sym < 16 {
                lengths[n] = sym as u8;
                n += 1;
                continue;
            }
            let (value, extra, base) = match sym {
                16 if n > 0 => (lengths[n - 1], 2, 3),
                17 => (0, 3, 3),
                18 => (0, 7, 11),
                _ => return Err(InflateError::Invalid),
            };
            let repeat = b.take(extra) as usize + base;
            if n + repeat > total {
                return Err(InflateError::Invalid);
            }
            lengths[n..n + repeat].fill(value);
            n += repeat;
        }
        if b.overran() {
            return Err(InflateError::Truncated);
        }
        if !build_table(&mut self.lit, &lengths[..hlit], LIT_ROOT, lit_entry)
            || !build_table(&mut self.dist, &lengths[hlit..total], DIST_ROOT, dist_entry)
        {
            return Err(InflateError::Invalid);
        }
        Ok(())
    }

    /// Everything at once, under the whole-output limit rule.
    fn run_all(mut self, limit: usize) -> Option<Vec<u8>> {
        if self.error.is_some() {
            return None;
        }
        self.run(usize::MAX, Some((limit, 65536))).ok()?;
        Some(self.out)
    }
}

/// `data` (a zlib stream: 2-byte header, raw deflate stream, Adler-32) inflated, or None when it
/// isn't a valid stream or grows past `limit`. The header's check bits and the trailer aren't
/// verified (files in the wild get them wrong); [`Inflater`] verifies both.
pub fn inflate_zlib(data: &[u8], limit: usize) -> Option<Vec<u8>> {
    if data.len() <= 2 || data[0] & 0x0F != 8 {
        return None;
    }
    inflate_raw(&data[2..], limit)
}

/// Raw RFC 1951 deflate decompression, or None when the stream is invalid or truncated, or grows
/// past `limit`: the size is checked at every 64 KB of output, and never runs more than 64 KB
/// past the limit.
pub fn inflate_raw(raw: &[u8], limit: usize) -> Option<Vec<u8>> {
    Inflater::new(raw, Framing::Raw, u64::MAX).run_all(limit)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A stream cut anywhere hands out only bytes of the real output, then reports truncation.
    #[test]
    fn truncated_streams_give_a_prefix() {
        let text: Vec<u8> = (0..20_000u32).map(|i| (i * 7 % 251) as u8 ^ (i / 997) as u8).collect();
        let z = crate::compress::deflate::deflate(&text, 6);
        for cut in (1..z.len()).step_by(7) {
            let mut inf = Inflater::new(&z[..cut], Framing::Raw, u64::MAX);
            let mut out = Vec::new();
            let mut buf = [0u8; 4096];
            while let Ok(n) = inf.read(&mut buf) {
                if n == 0 {
                    break;
                }
                out.extend_from_slice(&buf[..n]);
            }
            assert!(text.starts_with(&out), "cut at {cut}: {} bytes", out.len());
        }
    }

    #[test]
    fn stored_and_fixed_blocks() {
        // zlib header 0x78 0x9C + stored block "hello" + dummy trailer
        let stored = [0x78, 0x9C, 0x01, 0x05, 0x00, 0xFA, 0xFF, b'h', b'e', b'l', b'l', b'o', 0, 0, 0, 0];
        assert_eq!(inflate_zlib(&stored, 1024).unwrap(), b"hello");

        // Fixed Huffman encoding of "hello"
        let fixed = [0x78, 0x9C, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x06, 0x2C, 0x02, 0x15];
        assert_eq!(inflate_zlib(&fixed, 1024).unwrap(), b"hello");
        let mut inf = Inflater::new(&fixed, Framing::Zlib, 1024);
        let mut buf = [0u8; 16];
        assert_eq!(inf.read(&mut buf), Ok(5));
        assert!(inf.finished());
        assert_eq!(inf.input_used(), fixed.len());
        let mut bad = fixed;
        bad[12] ^= 1;
        let mut inf = Inflater::new(&bad, Framing::Zlib, 1024);
        assert_eq!(inf.read(&mut buf), Ok(5));
        assert_eq!(inf.read(&mut buf), Err(InflateError::Checksum));
    }

    #[test]
    fn rejects_over_limit() {
        let mut raw = vec![0x78, 0x9C];
        // Two 64 KB stored blocks = 128 KB
        for bfinal in [0u8, 1u8] {
            raw.push(bfinal);
            raw.extend_from_slice(&0xFFFFu16.to_le_bytes());
            raw.extend_from_slice(&(!0xFFFFu16).to_le_bytes());
            raw.extend(std::iter::repeat_n(b'a', 0xFFFF));
        }
        assert!(inflate_zlib(&raw, 32 * 1024).is_none());
        assert_eq!(inflate_zlib(&raw, 128 * 1024).unwrap().len(), 2 * 0xFFFF);
        // The whole-output rule checks at 64 KB marks: 100 bytes over a 50-byte limit pass.
        let small = [0x01, 100, 0, !100, 0xFF].iter().copied().chain(std::iter::repeat_n(7u8, 100)).collect::<Vec<_>>();
        assert_eq!(inflate_raw(&small, 50).map(|v| v.len()), Some(100));
        let mut inf = Inflater::new(&small, Framing::Raw, 50);
        let mut buf = vec![0u8; 200];
        assert_eq!(inf.read(&mut buf), Err(InflateError::TooLarge));
        // A long match past the limit: the bytes up to it are handed out, no more.
        let runs = super::super::deflate::deflate(&[b'a'; 300], 6);
        for limit in [1, 10, 299] {
            let mut inf = Inflater::new(&runs, Framing::Raw, limit);
            let mut buf = [0u8; 400];
            assert_eq!(inf.read(&mut buf), Ok(limit as usize));
            assert_eq!(inf.read(&mut buf), Err(InflateError::TooLarge));
        }
    }

    #[test]
    fn input_in_pieces() {
        let data: Vec<u8> = (0..200_000u32).map(|i| (i * 7 / 13 % 251) as u8 ^ (i >> 9) as u8).collect();
        for level in [0, 1, 6] {
            let z = super::super::deflate::deflate_zlib(&data, level);
            for size in [1, 3, 8, 13, 4096] {
                let mut pieces: Vec<&[u8]> = z.chunks(size).collect();
                pieces.insert(1, &[]);
                let mut inf = Inflater::with_pieces(pieces.into_iter(), Framing::Zlib, u64::MAX);
                let mut out = vec![0u8; data.len() + 10];
                let mut got = 0;
                loop {
                    let n = inf.read(&mut out[got..got + 777.min(data.len() + 10 - got)]).unwrap();
                    if n == 0 {
                        break;
                    }
                    got += n;
                }
                assert_eq!(&out[..got], &data[..], "level {level} pieces of {size}");
                assert!(inf.finished());
                assert_eq!(inf.input_used(), z.len());
                // Cut short: truncated, never a panic.
                let cut = &z[..z.len() - 5];
                let mut inf = Inflater::with_pieces(cut.chunks(size), Framing::Zlib, u64::MAX);
                let mut sink = vec![0u8; 1 << 16];
                let err = loop {
                    match inf.read(&mut sink) {
                        Ok(0) => break None,
                        Ok(_) => {}
                        Err(e) => break Some(e),
                    }
                };
                assert_eq!(err, Some(InflateError::Truncated), "level {level} pieces of {size}");
            }
        }
    }

    #[test]
    fn truncated_and_invalid() {
        let fixed = [0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00];
        for cut in 0..fixed.len() {
            assert!(inflate_raw(&fixed[..cut], 1024).is_none(), "cut {cut}");
        }
        assert!(inflate_raw(&[0x07], 1024).is_none(), "block type 3");
    }
}
