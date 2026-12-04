//! Deflate (RFC 1951), raw or in zlib framing (RFC 1950), at levels from 0 (stored) to 12.
//!
//! Matches are found through hash chains of 3-byte prefixes over a 32 KB window. Levels 1-3 take
//! the longest match at each position (greedy); 4-9 look one position ahead before taking a
//! match (lazy), searching longer chains as the level rises; 10-12 parse each block for the
//! fewest bits: every position's matches are collected, then a shortest path through the block
//! picks literals and matches by their cost under the block's own codes, refined over a few
//! passes. Blocks end where the statistics of the data change (or at a size cap), and each is
//! written stored, with the fixed codes or with its own codes, whichever is smallest; code
//! lengths are optimal for their length limit (package-merge).
//!
//! [`Deflater`] takes its input in pieces, so a picture can be compressed row by row.

use super::checksum::adler32;

const WSIZE: usize = 32 * 1024;
const WMASK: usize = WSIZE - 1;
const MIN_MATCH: usize = 3;
const MAX_MATCH: usize = 258;
/// Bytes past a position needed before searching from it (until the input ends).
const LOOKAHEAD: usize = MAX_MATCH + MIN_MATCH + 1;
const HASH_BITS: u32 = 15;
/// Window buffer size before older bytes are dropped.
const BUFFER: usize = 256 * 1024;
/// A length-3 match further back than this costs more than its three literals.
const TOO_FAR: usize = 4096;

/// What to spend on finding matches.
#[derive(Clone, Copy, Debug)]
struct Params {
    /// Chain length is quartered once a match this long is in hand.
    good: usize,
    /// Greedy levels: insert every position of matches up to this long. Lazy levels: don't look
    /// ahead past a match this long.
    lazy: usize,
    /// Stop searching at a match this long.
    nice: usize,
    /// Chain positions searched.
    chain: usize,
    mode: Mode,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Stored,
    Greedy,
    Lazy,
    /// Shortest-path parsing with this many refinement passes.
    Optimal(u8),
}

const LEVELS: [Params; 13] = [
    Params { good: 0, lazy: 0, nice: 0, chain: 0, mode: Mode::Stored },
    Params { good: 4, lazy: 4, nice: 8, chain: 4, mode: Mode::Greedy },
    Params { good: 4, lazy: 5, nice: 16, chain: 8, mode: Mode::Greedy },
    Params { good: 4, lazy: 6, nice: 32, chain: 32, mode: Mode::Greedy },
    Params { good: 4, lazy: 4, nice: 16, chain: 16, mode: Mode::Lazy },
    Params { good: 8, lazy: 16, nice: 32, chain: 32, mode: Mode::Lazy },
    Params { good: 8, lazy: 16, nice: 128, chain: 128, mode: Mode::Lazy },
    Params { good: 8, lazy: 32, nice: 128, chain: 256, mode: Mode::Lazy },
    Params { good: 32, lazy: 128, nice: 258, chain: 1024, mode: Mode::Lazy },
    Params { good: 32, lazy: 258, nice: 258, chain: 1024, mode: Mode::Lazy },
    Params { good: 32, lazy: 258, nice: 128, chain: 128, mode: Mode::Optimal(1) },
    Params { good: 32, lazy: 258, nice: 258, chain: 512, mode: Mode::Optimal(2) },
    Params { good: 32, lazy: 258, nice: 258, chain: 4096, mode: Mode::Optimal(4) },
];

/// The highest level.
pub const BEST: u8 = 12;
/// The default: zlib's level 6 trade-off.
pub const DEFAULT: u8 = 6;

const LEN_BASE: [u16; 29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
const LEN_EXTRA: [u8; 29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const DIST_EXTRA: [u8; 30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
const CL_ORDER: [usize; 19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

/// Length code (0..29) of every match length 3..=258.
const LEN_CODE: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut code = 0;
    while code < 29 {
        let mut l = LEN_BASE[code] as usize;
        let end = if code == 28 { 259 } else { LEN_BASE[code + 1] as usize };
        while l < end {
            t[l - 3] = code as u8;
            l += 1;
        }
        code += 1;
    }
    // 258 has its own code, not 227 + 31.
    t[255] = 28;
    t
};

#[inline]
fn dist_code(d: usize) -> usize {
    // Distances 1..=32768: two codes per power of two above 4.
    if d <= 4 {
        d - 1
    } else {
        let b = usize::BITS - 1 - (d - 1).leading_zeros(); // floor(log2(d-1))
        2 * b as usize + (((d - 1) >> (b - 1)) & 1)
    }
}

/// Bytes `i` and `i + 1` of `s`.
#[inline(always)]
fn pair(s: &[u8], i: usize) -> u16 {
    u16::from_le_bytes(s[i..i + 2].try_into().unwrap())
}

/// Length of the common prefix of two equally long slices.
#[inline(always)]
fn common_prefix(a: &[u8], b: &[u8]) -> usize {
    let mut n = 0;
    for (x, y) in a.as_chunks::<8>().0.iter().zip(b.as_chunks::<8>().0) {
        let d = u64::from_le_bytes(*x) ^ u64::from_le_bytes(*y);
        if d != 0 {
            return n + (d.trailing_zeros() / 8) as usize;
        }
        n += 8;
    }
    n + a[n..].iter().zip(&b[n..]).take_while(|(x, y)| x == y).count()
}

/// Least-significant-bit-first writer.
struct BitWriter {
    out: Vec<u8>,
    acc: u64,
    count: u32,
}

impl BitWriter {
    #[inline]
    fn put(&mut self, value: u32, bits: u32) {
        self.acc |= (value as u64) << self.count;
        self.count += bits;
        if self.count >= 32 {
            self.out.extend_from_slice(&(self.acc as u32).to_le_bytes());
            self.acc >>= 32;
            self.count -= 32;
        }
    }

    fn align(&mut self) {
        while self.count > 0 {
            self.out.push(self.acc as u8);
            self.acc >>= 8;
            self.count = self.count.saturating_sub(8);
        }
        self.acc = 0;
    }

    fn bits_written(&self) -> u64 {
        self.out.len() as u64 * 8 + self.count as u64
    }
}

/// Optimal code lengths for `freq` no longer than `max_len` (package-merge). Unused symbols get 0;
/// a lone used symbol gets 1.
fn code_lengths(freq: &[u32], max_len: u32, lengths: &mut [u8]) {
    lengths.iter_mut().for_each(|l| *l = 0);
    let mut leaves: Vec<(u64, usize)> = freq.iter().enumerate().filter(|(_, f)| **f > 0).map(|(i, &f)| (f as u64, i)).collect();
    match leaves.len() {
        0 => return,
        1 => {
            lengths[leaves[0].1] = 1;
            return;
        }
        _ => {}
    }
    leaves.sort_unstable();
    let n = leaves.len();
    // Each level's list in order of weight: true for a leaf, false for a package of two items of
    // the level below.
    let mut levels: Vec<Vec<bool>> = Vec::with_capacity(max_len as usize);
    let mut weights: Vec<u64> = leaves.iter().map(|l| l.0).collect();
    levels.push(vec![true; n]);
    let mut merged = Vec::with_capacity(2 * n);
    let mut flags = Vec::with_capacity(2 * n);
    for _ in 1..max_len {
        let packages: Vec<u64> = weights.as_chunks::<2>().0.iter().map(|p| p[0] + p[1]).collect();
        merged.clear();
        flags.clear();
        let (mut i, mut j) = (0, 0);
        while i < n || j < packages.len() {
            if j >= packages.len() || (i < n && leaves[i].0 <= packages[j]) {
                merged.push(leaves[i].0);
                flags.push(true);
                i += 1;
            } else {
                merged.push(packages[j]);
                flags.push(false);
                j += 1;
            }
        }
        std::mem::swap(&mut weights, &mut merged);
        levels.push(flags.clone());
    }
    let mut count = 2 * n - 2;
    let mut depth = vec![0u8; n];
    for level in levels.iter().rev() {
        let chosen = &level[..count.min(level.len())];
        let leaves_taken = chosen.iter().filter(|&&f| f).count();
        for d in &mut depth[..leaves_taken] {
            *d += 1;
        }
        count = 2 * (chosen.len() - leaves_taken);
        if count == 0 {
            break;
        }
    }
    for (k, &(_, sym)) in leaves.iter().enumerate() {
        lengths[sym] = depth[k];
    }
}

/// Canonical codes (bit-reversed for LSB-first writing) of `lengths`.
fn canonical_codes(lengths: &[u8], codes: &mut [u16]) {
    let mut count = [0u16; 16];
    for &l in lengths {
        count[l as usize] += 1;
    }
    count[0] = 0;
    let mut next = [0u16; 16];
    let mut code = 0u16;
    for len in 1..16 {
        code = (code + count[len - 1]) << 1;
        next[len] = code;
    }
    for (i, &l) in lengths.iter().enumerate() {
        if l > 0 {
            codes[i] = next[l as usize].reverse_bits() >> (16 - l);
            next[l as usize] += 1;
        }
    }
}

/// A block's symbols: a literal (`dist == 0`, `len_or_lit` the byte) or a match.
#[derive(Clone, Copy)]
struct Sym {
    len_or_lit: u16,
    dist: u16,
}

/// Symbol statistics for deciding where blocks end: literals bucketed by value, matches by
/// length, compared every so often against the block so far.
struct Splitter {
    block: [u32; 10],
    recent: [u32; 10],
    block_count: u32,
    recent_count: u32,
}

impl Splitter {
    const NEW: Splitter = Splitter { block: [0; 10], recent: [0; 10], block_count: 0, recent_count: 0 };
    const CHECK_EVERY: u32 = 512;
    const MIN_BLOCK: u32 = 4096;

    #[inline]
    fn literal(&mut self, b: u8) {
        self.recent[(b >> 5) as usize] += 1;
        self.recent_count += 1;
    }

    #[inline]
    fn matched(&mut self, len: usize) {
        self.recent[if len < 9 { 8 } else { 9 }] += 1;
        self.recent_count += 1;
    }

    /// Whether the recent symbols differ enough from the block's to start a new block.
    fn should_split(&mut self) -> bool {
        if self.recent_count < Self::CHECK_EVERY {
            return false;
        }
        let mut split = false;
        if self.block_count >= Self::MIN_BLOCK {
            // Total variation between the two distributions (0 to 2, here scaled by both counts
            // and 1024): split above about 0.3, more readily the longer the block (measured on
            // text, binaries and image data).
            let (n_block, n_recent) = (self.block_count as u64, self.recent_count as u64);
            let diff: u64 = self.block.iter().zip(&self.recent).map(|(&b, &r)| (b as u64 * n_recent).abs_diff(r as u64 * n_block)).sum();
            let threshold = 300 + 200 * 4096 / (n_block + 4096);
            split = diff * 1024 > n_block * n_recent * threshold;
        }
        if !split {
            for (b, r) in self.block.iter_mut().zip(&mut self.recent) {
                *b += *r;
                *r = 0;
            }
            self.block_count += self.recent_count;
            self.recent_count = 0;
        }
        split
    }

    /// Starts a new block with the recent symbols.
    fn restart(&mut self) {
        self.block = self.recent;
        self.block_count = self.recent_count;
        self.recent = [0; 10];
        self.recent_count = 0;
    }
}

/// A deflate stream written in pieces.
pub struct Deflater {
    params: Params,
    zlib: bool,
    header_written: bool,
    /// Input bytes; `window[0]` is stream byte `base`.
    window: Vec<u8>,
    base: u64,
    /// Next position to code (index into `window`).
    pos: usize,
    /// Positions whose hash is in the chains (index into `window`).
    inserted: usize,
    /// First stream byte of the block being gathered, and the bytes its symbols cover.
    block_start: u64,
    block_bytes: u64,
    head: Box<[u32; 1 << HASH_BITS]>,
    /// Per position (by its window slot): how far back the previous position of its chain is,
    /// 0 for none. Distances need no updating when the window moves, and half the room.
    prev: Box<[u16; WSIZE]>,
    syms: Vec<Sym>,
    lit_freq: [u32; 286],
    dist_freq: [u32; 30],
    splitter: Splitter,
    /// Lazy matching carried over: a match found at the previous position, not yet taken.
    pending: Option<(usize, usize)>,
    pending_literal: bool,
    bits: BitWriter,
    adler: u32,
    max_block: usize,
    /// Optimal parsing's per-position matches.
    optimal: Option<Box<optimal::State>>,
}

impl Deflater {
    /// A raw deflate stream at `level` (0 to [`BEST`]; higher levels are clamped).
    pub fn new(level: u8) -> Deflater {
        Self::with_framing(level, false)
    }

    /// A zlib stream (header, deflate stream, Adler-32) at `level`.
    pub fn zlib(level: u8) -> Deflater {
        Self::with_framing(level, true)
    }

    fn with_framing(level: u8, zlib: bool) -> Deflater {
        let params = LEVELS[level.min(BEST) as usize];
        let optimal = matches!(params.mode, Mode::Optimal(_)).then(|| Box::new(optimal::State::new()));
        Deflater {
            params,
            zlib,
            header_written: false,
            window: Vec::with_capacity(BUFFER + LOOKAHEAD),
            base: 0,
            pos: 0,
            inserted: 0,
            block_start: 0,
            block_bytes: 0,
            head: vec![0; 1 << HASH_BITS].into_boxed_slice().try_into().expect("hash heads"),
            prev: vec![0; WSIZE].into_boxed_slice().try_into().expect("chain links"),
            syms: Vec::with_capacity(16 * 1024),
            lit_freq: [0; 286],
            dist_freq: [0; 30],
            splitter: Splitter::NEW,
            pending: None,
            pending_literal: false,
            bits: BitWriter { out: Vec::new(), acc: 0, count: 0 },
            adler: 1,
            max_block: if matches!(params.mode, Mode::Optimal(_)) { 32 * 1024 } else { 16 * 1024 },
            optimal,
        }
    }

    /// Compresses `data`, appending finished output to `out`.
    pub fn write(&mut self, mut data: &[u8], out: &mut Vec<u8>) {
        self.header();
        if self.zlib {
            self.adler = adler32(self.adler, data);
        }
        while !data.is_empty() {
            if self.window.len() >= BUFFER + LOOKAHEAD {
                self.slide();
            }
            let room = BUFFER + LOOKAHEAD - self.window.len();
            let n = room.min(data.len());
            self.window.extend_from_slice(&data[..n]);
            data = &data[n..];
            self.compress(false);
        }
        out.append(&mut self.bits.out);
    }

    /// Ends the stream, appending the rest of the output to `out`.
    pub fn finish(mut self, out: &mut Vec<u8>) {
        self.header();
        self.compress(true);
        self.flush_block(true);
        self.bits.align();
        if self.zlib {
            self.bits.out.extend_from_slice(&self.adler.to_be_bytes());
        }
        out.append(&mut self.bits.out);
    }

    fn header(&mut self) {
        if self.zlib && !self.header_written {
            // 32 KB window, deflate; the level hint in the top two bits.
            let hint: u16 = match self.params.mode {
                Mode::Stored => 0,
                Mode::Greedy => 1,
                Mode::Lazy if self.params.chain <= 128 => 2,
                _ => 3,
            };
            let mut h: u16 = 0x7800 | (hint << 6);
            h += 31 - h % 31;
            self.bits.out.extend_from_slice(&h.to_be_bytes());
        }
        self.header_written = true;
    }

    /// Drops window bytes no match or pending block can need, a multiple of the window size at a
    /// time so every position keeps its chain slot.
    fn slide(&mut self) {
        let needed = self.pos.min(self.inserted).saturating_sub(WSIZE);
        // The block's bytes stay while it could still be stored.
        let block_at = self.block_start.saturating_sub(self.base) as usize;
        let mut n = needed.min(block_at) & !WMASK;
        if n == 0 {
            // The block holds the whole buffer: end it so the buffer can move.
            if let Some(mut state) = self.optimal.take() {
                state.parse(self, false);
                self.optimal = Some(state);
            } else {
                self.flush_block(false);
            }
            n = needed & !WMASK;
        }
        if n > 0 {
            self.drop_front(n);
        }
    }

    fn drop_front(&mut self, n: usize) {
        self.window.drain(..n);
        self.base += n as u64;
        self.pos -= n;
        self.inserted -= n;
        let n = n as u32;
        for h in self.head.iter_mut() {
            *h = h.saturating_sub(n);
        }
        if let Some(o) = self.optimal.as_mut() {
            o.shift(n as usize);
        }
    }

    #[inline]
    fn hash(&self, p: usize) -> usize {
        let w = &self.window[p..p + 3];
        let v = w[0] as u32 | (w[1] as u32) << 8 | (w[2] as u32) << 16;
        (v.wrapping_mul(0x9E37_79B1) >> (32 - HASH_BITS)) as usize
    }

    /// Adds position `p` to its chain; the chain's previous head (as position + 1, 0 for none).
    #[inline]
    fn insert(&mut self, p: usize) -> usize {
        let h = self.hash(p);
        let head = self.head[h];
        let back = p + 1 - head as usize;
        self.prev[p & WMASK] = if head != 0 && back < WSIZE { back as u16 } else { 0 };
        self.head[h] = p as u32 + 1;
        head as usize
    }

    /// Inserts positions up to `to` (exclusive), as far as the window has 3 bytes.
    fn insert_up_to(&mut self, to: usize) {
        let end = to.min(self.window.len().saturating_sub(MIN_MATCH - 1));
        while self.inserted < end {
            self.insert(self.inserted);
            self.inserted += 1;
        }
        self.inserted = self.inserted.max(to);
    }

    /// Length of the common prefix of the window at `a` and `b`, up to `max`.
    #[inline]
    fn match_len(&self, a: usize, b: usize, max: usize) -> usize {
        common_prefix(&self.window[a..a + max], &self.window[b..b + max])
    }

    /// The longest match for position `p` along the chain from `cand` (position + 1), longer
    /// than `best`: (length, distance), length 0 when there is none.
    fn longest(&self, p: usize, mut cand: usize, best: usize) -> (usize, usize) {
        let w = &self.window[..];
        let max = MAX_MATCH.min(w.len() - p);
        let mut best_len = best.max(MIN_MATCH - 1);
        if max < MIN_MATCH || best_len >= max {
            return (0, 0);
        }
        let mut chain = if best >= self.params.good { self.params.chain >> 2 } else { self.params.chain };
        let nice = self.params.nice.min(max);
        let limit = p.saturating_sub(WSIZE);
        let mut best_dist = 0;
        let cur = &w[p..p + max];
        let start = pair(cur, 0);
        // The two bytes ending at the best length so far: a candidate must match them to be longer.
        let mut end = pair(cur, best_len - 1);
        // Candidates before `p` (chains only lead back), so `c + max` stays inside the window.
        let w = &w[..p + max];
        while cand > limit && chain > 0 {
            let c = cand - 1;
            let m = &w[c..];
            if pair(m, best_len - 1) == end && pair(m, 0) == start {
                let len = common_prefix(&m[..max], cur);
                if len > best_len {
                    best_len = len;
                    best_dist = p - c;
                    if len >= nice {
                        break;
                    }
                    end = pair(cur, best_len - 1);
                }
            }
            let back = self.prev[c & WMASK] as usize;
            if back == 0 || back >= cand {
                break;
            }
            cand -= back;
            chain -= 1;
        }
        if best_dist == 0 { (0, 0) } else { (best_len, best_dist) }
    }

    #[inline]
    fn literal(&mut self, b: u8) {
        self.syms.push(Sym { len_or_lit: b as u16, dist: 0 });
        self.lit_freq[b as usize] += 1;
        self.block_bytes += 1;
        self.splitter.literal(b);
    }

    #[inline]
    fn matched(&mut self, len: usize, dist: usize) {
        self.syms.push(Sym { len_or_lit: len as u16, dist: dist as u16 });
        self.lit_freq[257 + LEN_CODE[len - 3] as usize] += 1;
        self.dist_freq[dist_code(dist)] += 1;
        self.block_bytes += len as u64;
        self.splitter.matched(len);
    }

    /// Codes positions while enough input is ahead (all of it when `last`).
    fn compress(&mut self, last: bool) {
        let end = if last { self.window.len() } else { self.window.len().saturating_sub(LOOKAHEAD) };
        match self.params.mode {
            Mode::Stored => {
                self.pos = end;
                self.inserted = end;
                if self.window.len() as u64 + self.base - self.block_start >= 65535 * 4 {
                    self.flush_block(false);
                }
            }
            Mode::Greedy => self.greedy(end),
            Mode::Lazy => self.lazy(end, last),
            Mode::Optimal(_) => self.optimal_parse(end, last),
        }
    }

    /// Ends the block when it is full or the data changed.
    #[inline]
    fn block_check(&mut self) {
        if self.syms.len() >= self.max_block || (self.splitter.recent_count >= Splitter::CHECK_EVERY && self.splitter.should_split()) {
            self.flush_block(false);
            self.splitter.restart();
        }
    }

    fn greedy(&mut self, end: usize) {
        while self.pos < end {
            let p = self.pos;
            let (len, dist) = if p + MIN_MATCH <= self.window.len() {
                let cand = self.insert(p);
                self.inserted = p + 1;
                self.longest(p, cand, 0)
            } else {
                (0, 0)
            };
            if len >= MIN_MATCH {
                self.matched(len, dist);
                if len <= self.params.lazy {
                    self.insert_up_to(p + len);
                } else {
                    self.inserted = p + len;
                }
                self.pos = p + len;
            } else {
                self.literal(self.window[p]);
                self.pos = p + 1;
            }
            self.block_check();
        }
    }

    fn lazy(&mut self, end: usize, last: bool) {
        while self.pos < end {
            let p = self.pos;
            let (prev_len, prev_dist) = self.pending.unwrap_or((0, 0));
            let (mut len, mut dist) = (0, 0);
            if p + MIN_MATCH <= self.window.len() {
                let cand = self.insert(p);
                self.inserted = self.inserted.max(p + 1);
                if prev_len < self.params.lazy {
                    (len, dist) = self.longest(p, cand, prev_len);
                    if len == MIN_MATCH && dist > TOO_FAR {
                        len = 0;
                    }
                }
            }
            if prev_len >= MIN_MATCH && len <= prev_len {
                // The match from the previous position is at least as good: take it.
                self.matched(prev_len, prev_dist);
                let stop = p - 1 + prev_len;
                self.insert_up_to(stop);
                self.pos = stop;
                self.pending = None;
                self.pending_literal = false;
            } else {
                if self.pending_literal {
                    self.literal(self.window[p - 1]);
                }
                self.pending = (len >= MIN_MATCH).then_some((len, dist));
                self.pending_literal = true;
                self.pos = p + 1;
            }
            self.block_check();
        }
        if last && self.pending_literal {
            if let Some((len, dist)) = self.pending.take() {
                self.matched(len, dist);
                self.pos = self.pos - 1 + len;
            } else {
                self.literal(self.window[self.pos - 1]);
            }
            self.pending_literal = false;
        }
    }

    fn optimal_parse(&mut self, end: usize, last: bool) {
        let mut state = self.optimal.take().expect("optimal state");
        // Gather a block's worth of positions, then parse them together.
        while self.pos < end {
            let p = self.pos;
            state.collect(self, p);
            self.pos = p + 1;
            if state.positions() >= self.max_block {
                state.parse(self, false);
            }
        }
        if last {
            state.parse(self, true);
        }
        self.optimal = Some(state);
    }

    /// Writes the gathered symbols as one block (the smallest of stored, fixed and own codes).
    fn flush_block(&mut self, last: bool) {
        if self.params.mode == Mode::Stored || !self.syms.is_empty() || last {
            self.write_block(last);
        }
    }

    fn write_block(&mut self, last: bool) {
        let block_end = if self.params.mode == Mode::Stored { self.base + self.pos as u64 } else { self.block_start + self.block_bytes };
        let stored_len = (block_end - self.block_start) as usize;
        let stored_available = self.block_start >= self.base;
        if self.params.mode == Mode::Stored {
            let from = (self.block_start - self.base) as usize;
            self.write_stored(from, stored_len, last);
            self.block_start = block_end;
            self.block_bytes = 0;
            return;
        }
        let mut lit_freq = self.lit_freq;
        lit_freq[256] = 1;
        let mut lit_len = [0u8; 286];
        let mut dist_len = [0u8; 30];
        code_lengths(&lit_freq, 15, &mut lit_len);
        code_lengths(&self.dist_freq, 15, &mut dist_len);
        if dist_len.iter().all(|&l| l == 0) {
            dist_len[0] = 1;
        }
        let header = DynamicHeader::new(&lit_len, &dist_len);
        let extra_bits: u64 = (0..29).map(|i| self.lit_freq[257 + i] as u64 * LEN_EXTRA[i] as u64).sum::<u64>()
            + (0..30).map(|i| self.dist_freq[i] as u64 * DIST_EXTRA[i] as u64).sum::<u64>();
        let dyn_bits = 3 + header.bits() + cost(&lit_freq, &lit_len) + cost(&self.dist_freq, &dist_len) + extra_bits;
        let fixed_bits = 3 + cost(&lit_freq, &FIXED_LIT) + cost(&self.dist_freq, &[5u8; 30]) + extra_bits;
        let pad = (8 - (self.bits.bits_written() + 3) % 8) % 8;
        let stored_bits = if stored_available { 3 + pad + (stored_len as u64).div_ceil(65535).max(1) * 32 + stored_len as u64 * 8 } else { u64::MAX };
        if stored_bits <= dyn_bits.min(fixed_bits) {
            let from = (self.block_start - self.base) as usize;
            self.write_stored(from, stored_len, last);
        } else if fixed_bits <= dyn_bits {
            self.bits.put(last as u32 | 1 << 1, 3);
            let mut lc = [0u16; 288];
            canonical_codes(&FIXED_LIT, &mut lc);
            let mut dc = [0u16; 30];
            canonical_codes(&[5u8; 30], &mut dc);
            self.write_symbols(&FIXED_LIT, &lc, &[5u8; 30], &dc);
        } else {
            self.bits.put(last as u32 | 2 << 1, 3);
            header.write(&mut self.bits);
            let mut lc = [0u16; 286];
            canonical_codes(&lit_len, &mut lc);
            let mut dc = [0u16; 30];
            canonical_codes(&dist_len, &mut dc);
            self.write_symbols(&lit_len, &lc, &dist_len, &dc);
        }
        self.syms.clear();
        self.lit_freq = [0; 286];
        self.dist_freq = [0; 30];
        self.block_start = block_end;
        self.block_bytes = 0;
    }

    fn write_stored(&mut self, from: usize, len: usize, last: bool) {
        let mut at = from;
        let mut left = len;
        loop {
            let n = left.min(65535);
            let final_piece = last && n == left;
            self.bits.put(final_piece as u32, 3);
            self.bits.align();
            self.bits.out.extend_from_slice(&(n as u16).to_le_bytes());
            self.bits.out.extend_from_slice(&(!(n as u16)).to_le_bytes());
            self.bits.out.extend_from_slice(&self.window[at..at + n]);
            at += n;
            left -= n;
            if left == 0 {
                break;
            }
        }
        self.syms.clear();
        self.lit_freq = [0; 286];
        self.dist_freq = [0; 30];
    }

    fn write_symbols(&mut self, lit_len: &[u8], lit_code: &[u16], dist_len: &[u8], dist_code_: &[u16]) {
        let syms = std::mem::take(&mut self.syms);
        let b = &mut self.bits;
        for s in &syms {
            if s.dist == 0 {
                let l = s.len_or_lit as usize;
                b.put(lit_code[l] as u32, lit_len[l] as u32);
            } else {
                let len = s.len_or_lit as usize;
                let lc = LEN_CODE[len - 3] as usize;
                b.put(lit_code[257 + lc] as u32, lit_len[257 + lc] as u32);
                let e = LEN_EXTRA[lc] as u32;
                if e > 0 {
                    b.put((len - LEN_BASE[lc] as usize) as u32, e);
                }
                let d = s.dist as usize;
                let dc = dist_code(d);
                b.put(dist_code_[dc] as u32, dist_len[dc] as u32);
                let e = DIST_EXTRA[dc] as u32;
                if e > 0 {
                    b.put((d - DIST_BASE[dc] as usize) as u32, e);
                }
            }
        }
        b.put(lit_code[256] as u32, lit_len[256] as u32);
        self.syms = syms;
        self.syms.clear();
    }
}

const FIXED_LIT: [u8; 288] = {
    let mut t = [8u8; 288];
    let mut i = 144;
    while i < 256 {
        t[i] = 9;
        i += 1;
    }
    while i < 280 {
        t[i] = 7;
        i += 1;
    }
    t
};

fn cost(freq: &[u32], lengths: &[u8]) -> u64 {
    freq.iter().zip(lengths).map(|(&f, &l)| f as u64 * l as u64).sum()
}

/// A dynamic block's code description: the run-length coded code lengths and the code that
/// codes them.
struct DynamicHeader {
    hlit: usize,
    hdist: usize,
    /// (symbol 0..18, extra value)
    runs: Vec<(u8, u8)>,
    cl_len: [u8; 19],
    hclen: usize,
}

impl DynamicHeader {
    fn new(lit_len: &[u8], dist_len: &[u8]) -> DynamicHeader {
        let hlit = 257.max(lit_len.iter().rposition(|&l| l > 0).map_or(0, |i| i + 1));
        let hdist = 1.max(dist_len.iter().rposition(|&l| l > 0).map_or(0, |i| i + 1));
        let all: Vec<u8> = lit_len[..hlit].iter().chain(&dist_len[..hdist]).copied().collect();
        let mut runs = Vec::new();
        let mut i = 0;
        while i < all.len() {
            let v = all[i];
            let mut n = 1;
            while i + n < all.len() && all[i + n] == v {
                n += 1;
            }
            let mut left = n;
            if v == 0 {
                while left >= 11 {
                    let k = left.min(138);
                    runs.push((18, (k - 11) as u8));
                    left -= k;
                }
                if left >= 3 {
                    runs.push((17, (left - 3) as u8));
                    left = 0;
                }
            } else {
                runs.push((v, 0));
                left -= 1;
                while left >= 3 {
                    let k = left.min(6);
                    runs.push((16, (k - 3) as u8));
                    left -= k;
                }
            }
            for _ in 0..left {
                runs.push((v, 0));
            }
            i += n;
        }
        let mut freq = [0u32; 19];
        for &(s, _) in &runs {
            freq[s as usize] += 1;
        }
        let mut cl_len = [0u8; 19];
        code_lengths(&freq, 7, &mut cl_len);
        // Decoders want a complete code-length code: a lone symbol gets a partner.
        if cl_len.iter().filter(|&&l| l > 0).count() == 1 {
            let other = if cl_len[0] == 0 { 0 } else { 1 };
            cl_len[other] = 1;
        }
        let hclen = 4.max(CL_ORDER.iter().rposition(|&s| cl_len[s] > 0).map_or(0, |i| i + 1));
        DynamicHeader { hlit, hdist, runs, cl_len, hclen }
    }

    fn bits(&self) -> u64 {
        let mut b = 5 + 5 + 4 + 3 * self.hclen as u64;
        for &(s, _) in &self.runs {
            b += self.cl_len[s as usize] as u64 + [2, 3, 7].get((s as usize).wrapping_sub(16)).copied().unwrap_or(0);
        }
        b
    }

    fn write(&self, w: &mut BitWriter) {
        w.put((self.hlit - 257) as u32, 5);
        w.put((self.hdist - 1) as u32, 5);
        w.put((self.hclen - 4) as u32, 4);
        for &s in &CL_ORDER[..self.hclen] {
            w.put(self.cl_len[s] as u32, 3);
        }
        let mut codes = [0u16; 19];
        canonical_codes(&self.cl_len, &mut codes);
        for &(s, extra) in &self.runs {
            w.put(codes[s as usize] as u32, self.cl_len[s as usize] as u32);
            match s {
                16 => w.put(extra as u32, 2),
                17 => w.put(extra as u32, 3),
                18 => w.put(extra as u32, 7),
                _ => {}
            }
        }
    }
}

/// Shortest-path parsing for the highest levels.
mod optimal {
    use super::*;

    /// Matches kept per position (the longest at each distinct length step).
    const MAX_CANDIDATES: usize = 8;

    pub(super) struct State {
        /// Window index of the first gathered position.
        start: usize,
        /// Per gathered position: range into `matches`.
        spans: Vec<(u32, u8)>,
        /// (length, distance) candidates, longest last per position.
        matches: Vec<(u16, u16)>,
    }

    impl State {
        pub(super) fn new() -> State {
            State { start: 0, spans: Vec::new(), matches: Vec::new() }
        }

        pub(super) fn positions(&self) -> usize {
            self.spans.len()
        }

        pub(super) fn shift(&mut self, n: usize) {
            self.start = self.start.saturating_sub(n);
        }

        /// Records the matches at window position `p` (inserting it into the chains).
        pub(super) fn collect(&mut self, d: &mut Deflater, p: usize) {
            if self.spans.is_empty() {
                self.start = p;
            }
            let first = self.matches.len() as u32;
            if p + MIN_MATCH <= d.window.len() && p >= d.inserted {
                let cand = d.insert(p);
                d.inserted = p + 1;
                self.find(d, p, cand);
            } else if p + MIN_MATCH <= d.window.len() {
                // Inside a long match skipped by the search: no candidates.
            }
            let count = (self.matches.len() as u32 - first) as u8;
            self.spans.push((first, count));
        }

        /// Every improving match along the chain: each longer than the last found.
        fn find(&mut self, d: &mut Deflater, p: usize, mut cand: usize) {
            let max = MAX_MATCH.min(d.window.len() - p);
            if max < MIN_MATCH {
                return;
            }
            let limit = p.saturating_sub(WSIZE);
            let mut chain = d.params.chain;
            let mut best = MIN_MATCH - 1;
            let found_from = self.matches.len();
            while cand > limit && chain > 0 {
                let c = cand - 1;
                if c >= p {
                    break;
                }
                let w = &d.window;
                if w[c + best.min(max - 1)] == w[p + best.min(max - 1)] {
                    let len = d.match_len(c, p, max);
                    if len > best {
                        best = len;
                        let dist = p - c;
                        if !(len == MIN_MATCH && dist > TOO_FAR) {
                            self.matches.push((len as u16, dist as u16));
                        }
                        if len >= d.params.nice.min(max) {
                            break;
                        }
                    }
                }
                let back = d.prev[c & WMASK] as usize;
                if back == 0 || back >= cand {
                    break;
                }
                cand -= back;
                chain -= 1;
            }
            // Keep the longest few.
            let found = self.matches.len() - found_from;
            if found > MAX_CANDIDATES {
                self.matches.drain(found_from..found_from + found - MAX_CANDIDATES);
            }
            // A very long match: skip searching inside it (its positions get the match's tail).
            if best >= d.params.nice.min(max) && best > 32 {
                let stop = p + best;
                d.insert_up_to(stop.min(d.window.len()));
            }
        }

        /// Chooses literals and matches for the gathered positions and emits them as one block.
        pub(super) fn parse(&mut self, d: &mut Deflater, last: bool) {
            let n = self.spans.len();
            if n == 0 {
                return;
            }
            let Mode::Optimal(passes) = d.params.mode else { return };
            let base = self.start;
            // First costs: from a greedy parse's statistics, as bit lengths.
            let mut lit_cost = [8u32 * 16; 286];
            let mut dist_cost = [5u32 * 16; 30];
            self.estimate(d, base, &mut lit_cost, &mut dist_cost);
            let mut choice = vec![(0u16, 0u16); n + 1];
            let mut best_cost = vec![u32::MAX; n + 1];
            for pass in 0..passes.max(1) {
                self.shortest(d, base, &lit_cost, &dist_cost, &mut best_cost, &mut choice);
                if pass + 1 < passes {
                    // New costs from this parse's own statistics.
                    let (lf, df) = self.trace_stats(d, base, &choice);
                    costs_from(&lf, &df, &mut lit_cost, &mut dist_cost);
                }
            }
            // Emit along the path.
            let mut steps = Vec::new();
            let mut i = n;
            while i > 0 {
                let (len, dist) = choice[i];
                steps.push((len, dist));
                i -= len.max(1) as usize;
            }
            for &(len, dist) in steps.iter().rev() {
                if dist == 0 {
                    d.literal(d.window[base + i]);
                    i += 1;
                } else {
                    d.matched(len as usize, dist as usize);
                    i += len as usize;
                }
            }
            // The last block is written by `finish`.
            if !last {
                d.flush_block(false);
            }
            d.splitter.restart();
            self.spans.clear();
            self.matches.clear();
        }

        /// Costs (1/16 bits) from a greedy pass over the candidates.
        fn estimate(&self, d: &Deflater, base: usize, lit_cost: &mut [u32; 286], dist_cost: &mut [u32; 30]) {
            let mut lf = [0u32; 286];
            let mut df = [0u32; 30];
            let mut i = 0;
            while i < self.spans.len() {
                let (first, count) = self.spans[i];
                if count > 0 {
                    let (len, dist) = self.matches[(first + count as u32 - 1) as usize];
                    let len = (len as usize).min(self.spans.len() - i);
                    if len >= MIN_MATCH {
                        lf[257 + LEN_CODE[len - 3] as usize] += 1;
                        df[dist_code(dist as usize)] += 1;
                        i += len;
                        continue;
                    }
                }
                lf[d.window[base + i] as usize] += 1;
                i += 1;
            }
            costs_from(&lf, &df, lit_cost, dist_cost);
        }

        fn trace_stats(&self, d: &Deflater, base: usize, choice: &[(u16, u16)]) -> ([u32; 286], [u32; 30]) {
            let mut lf = [0u32; 286];
            let mut df = [0u32; 30];
            let mut i = self.spans.len();
            while i > 0 {
                let (len, dist) = choice[i];
                if dist == 0 {
                    lf[d.window[base + i - 1] as usize] += 1;
                    i -= 1;
                } else {
                    lf[257 + LEN_CODE[len as usize - 3] as usize] += 1;
                    df[dist_code(dist as usize)] += 1;
                    i -= len as usize;
                }
            }
            (lf, df)
        }

        /// Fills `best[i]`, the cheapest cost of the first `i` bytes, and `choice[i]`, the step
        /// that ends there.
        fn shortest(&self, d: &Deflater, base: usize, lit_cost: &[u32; 286], dist_cost: &[u32; 30], best: &mut [u32], choice: &mut [(u16, u16)]) {
            let n = self.spans.len();
            best.iter_mut().for_each(|b| *b = u32::MAX);
            best[0] = 0;
            let mut len_cost = [0u32; MAX_MATCH + 1];
            for (l, c) in len_cost.iter_mut().enumerate().skip(MIN_MATCH) {
                let code = LEN_CODE[l - 3] as usize;
                *c = lit_cost[257 + code] + 16 * LEN_EXTRA[code] as u32;
            }
            for i in 0..n {
                let here = best[i];
                if here == u32::MAX {
                    continue;
                }
                let lit = here + lit_cost[d.window[base + i] as usize];
                if lit < best[i + 1] {
                    best[i + 1] = lit;
                    choice[i + 1] = (1, 0);
                }
                let (first, count) = self.spans[i];
                let mut shorter = MIN_MATCH;
                for k in 0..count as u32 {
                    let (len, dist) = self.matches[(first + k) as usize];
                    let dc = dist_code(dist as usize);
                    let dcost = here + dist_cost[dc] + 16 * DIST_EXTRA[dc] as u32;
                    let len = (len as usize).min(n - i);
                    // Every length from just past the previous candidate's up to this one is
                    // available at this distance.
                    for l in shorter..=len {
                        let c = dcost + len_cost[l];
                        if c < best[i + l] {
                            best[i + l] = c;
                            choice[i + l] = (l as u16, dist);
                        }
                    }
                    shorter = shorter.max(len + 1);
                }
            }
        }
    }

    /// Bit costs (1/16 bits) of codes built for these statistics; unseen symbols cost a little
    /// more than the rarest seen.
    fn costs_from(lf: &[u32; 286], df: &[u32; 30], lit_cost: &mut [u32; 286], dist_cost: &mut [u32; 30]) {
        let mut lf = *lf;
        lf[256] = 1;
        let mut ll = [0u8; 286];
        code_lengths(&lf, 15, &mut ll);
        let mut dl = [0u8; 30];
        code_lengths(df, 15, &mut dl);
        let max_l = ll.iter().copied().max().unwrap_or(8).max(8) as u32;
        let max_d = dl.iter().copied().max().unwrap_or(5).max(5) as u32;
        for (c, &l) in lit_cost.iter_mut().zip(&ll) {
            *c = 16 * if l == 0 { max_l + 1 } else { l as u32 };
        }
        for (c, &l) in dist_cost.iter_mut().zip(&dl) {
            *c = 16 * if l == 0 { max_d + 1 } else { l as u32 };
        }
    }
}

/// `data` as a raw deflate stream at `level`.
pub fn deflate(data: &[u8], level: u8) -> Vec<u8> {
    let mut out = Vec::new();
    let mut d = Deflater::new(level);
    d.write(data, &mut out);
    d.finish(&mut out);
    out
}

/// `data` as a zlib stream at `level`.
pub fn deflate_zlib(data: &[u8], level: u8) -> Vec<u8> {
    let mut out = Vec::new();
    let mut d = Deflater::zlib(level);
    d.write(data, &mut out);
    d.finish(&mut out);
    out
}

#[cfg(test)]
mod tests {
    use super::super::inflate::{Framing, Inflater, inflate_raw};
    use super::*;

    fn samples() -> Vec<Vec<u8>> {
        let mut rng = 0x1234_5678u32;
        let mut next = move || {
            rng ^= rng << 13;
            rng ^= rng >> 17;
            rng ^= rng << 5;
            rng
        };
        let text = b"the quick brown fox jumps over the lazy dog; ".repeat(400);
        let random: Vec<u8> = (0..70_000).map(|_| next() as u8).collect();
        let mut mixed = Vec::new();
        for i in 0..300_000u32 {
            mixed.push(if i % 1000 < 500 { (i % 7) as u8 } else { next() as u8 & 0x0F });
        }
        let runs = vec![0u8; 200_000];
        vec![Vec::new(), vec![42], b"ab".to_vec(), text, random, mixed, runs, (0..=255u8).cycle().take(100_000).collect()]
    }

    #[test]
    fn dist_codes() {
        for d in 1..=32768usize {
            let c = dist_code(d);
            assert!(DIST_BASE[c] as usize <= d && d < DIST_BASE[c] as usize + (1 << DIST_EXTRA[c]), "{d}");
        }
        for l in 3..=258usize {
            let c = LEN_CODE[l - 3] as usize;
            assert!(LEN_BASE[c] as usize <= l && (l < LEN_BASE[c] as usize + (1 << LEN_EXTRA[c]) || l == 258), "{l}");
        }
    }

    #[test]
    fn code_lengths_are_optimal_and_limited() {
        let freq = [1u32, 1, 2, 3, 5, 8, 13, 21, 34, 55, 89, 144, 233, 377, 610, 987, 1597, 2584, 4181, 6765];
        let mut len = [0u8; 20];
        code_lengths(&freq, 7, &mut len);
        assert!(len.iter().all(|&l| (1..=7).contains(&l)));
        let kraft: f64 = len.iter().map(|&l| 0.5f64.powi(l as i32)).sum();
        assert!((kraft - 1.0).abs() < 1e-12);
        code_lengths(&freq, 15, &mut len);
        assert_eq!(len.iter().copied().max(), Some(15));
    }

    #[test]
    fn round_trips_every_level() {
        for data in samples() {
            for level in 0..=BEST {
                let z = deflate_zlib(&data, level);
                let mut inf = Inflater::new(&z, Framing::Zlib, u64::MAX);
                let mut back = vec![0u8; data.len() + 1];
                let n = inf.read(&mut back).unwrap();
                assert_eq!(n, data.len(), "level {level} len {}", data.len());
                assert!(back[..n] == data[..], "level {level}");
                assert!(inf.finished());
                let raw = deflate(&data, level);
                assert_eq!(inflate_raw(&raw, usize::MAX).unwrap(), data);
            }
        }
    }

    #[test]
    fn pieces_give_the_same_stream() {
        for data in samples() {
            for level in [1, 4, 6, 9, 11, 12] {
                for size in [1, 3, 38, 777] {
                    let mut out = Vec::new();
                    let mut d = Deflater::new(level);
                    for piece in data.chunks(size) {
                        d.write(piece, &mut out);
                    }
                    d.finish(&mut out);
                    assert!(inflate_raw(&out, usize::MAX).unwrap() == data, "level {level} pieces of {size}, {} bytes", data.len());
                }
            }
        }
        let data = &samples()[5];
        for level in [1, 6, 9, 11] {
            let whole = deflate(data, level);
            let mut out = Vec::new();
            let mut d = Deflater::new(level);
            for piece in data.chunks(777) {
                d.write(piece, &mut out);
            }
            d.finish(&mut out);
            // Same blocks, so close in size.
            assert!(out.len().abs_diff(whole.len()) * 100 < whole.len().max(100), "level {level}: {} vs {}", out.len(), whole.len());
        }
    }

    #[test]
    fn levels_get_smaller() {
        let data = &samples()[5];
        let sizes: Vec<usize> = [1, 6, 9, 12].iter().map(|&l| deflate(data, l).len()).collect();
        assert!(sizes.windows(2).all(|w| w[1] <= w[0]), "{sizes:?}");
        // Incompressible data costs at most the stored overhead.
        let random = &samples()[4];
        assert!(deflate(random, 9).len() <= random.len() + 5 * random.len().div_ceil(16 * 1024) + 5);
    }
}
