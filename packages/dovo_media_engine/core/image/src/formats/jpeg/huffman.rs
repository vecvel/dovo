//! Huffman decoding of JPEG entropy-coded data.
//!
//! The bit reader takes bytes from a scan's data, dropping the zero byte stuffed after each 0xFF
//! (and any 0xFF fill bytes before it). When it reaches a marker it stops and supplies zero bits
//! from then on; using one of those notes that the data ran out. The decoder then finishes the
//! unit it was in from the zeros and leaves the following units empty until the next restart,
//! which is what the reference decoder does with truncated and damaged files.

/// Bits looked up at once.
const LOOKAHEAD: u32 = 10;

/// A decoding table built from a DHT segment.
#[derive(Clone)]
pub struct Table {
    /// For each `LOOKAHEAD`-bit prefix: code length << 8 | symbol, or 0 when the code is longer.
    lookup: Box<[u16; 1 << LOOKAHEAD]>,
    /// For each prefix that holds a whole code and the magnitude bits after it: the value << 16 |
    /// symbol << 8 | bits used; 0 otherwise (and for AC end-of-block and zero-run symbols).
    fast: Box<[i32; 1 << LOOKAHEAD]>,
    /// Largest code of each length (-1: none); index 17 is a sentinel that ends every search.
    maxcode: [i32; 18],
    /// Symbol index of each length's first code, minus that code.
    valoffset: [i32; 18],
    values: [u8; 256],
}

impl Table {
    /// The table of `counts` (codes of each length 1..=16) and `values`; None when the codes
    /// don't fit their lengths (the all-ones code is reserved) or more values are counted than
    /// given. DC tables may only hold
    /// sizes 0..=15.
    pub fn new(counts: &[u8; 16], values: &[u8], dc: bool) -> Option<Table> {
        let total: usize = counts.iter().map(|&c| c as usize).sum();
        if total > 256 || total > values.len() {
            return None;
        }
        if dc && values[..total].iter().any(|&v| v > 15) {
            return None;
        }
        let mut t =
            Table { lookup: Box::new([0; 1 << LOOKAHEAD]), fast: Box::new([0; 1 << LOOKAHEAD]), maxcode: [-1; 18], valoffset: [0; 18], values: [0; 256] };
        t.values[..total].copy_from_slice(&values[..total]);
        let mut code = 0i32;
        let mut k = 0usize;
        for len in 1..=16usize {
            let n = counts[len - 1] as usize;
            // The codes of a length must fit in it, short of the all-ones code.
            if code as usize + n >= 1 << len {
                return None;
            }
            if n > 0 {
                t.valoffset[len] = k as i32 - code;
                for _ in 0..n {
                    if len as u32 <= LOOKAHEAD {
                        let shift = LOOKAHEAD - len as u32;
                        let first = (code as usize) << shift;
                        t.lookup[first..first + (1 << shift)].fill((len as u16) << 8 | t.values[k] as u16);
                    }
                    code += 1;
                    k += 1;
                }
                t.maxcode[len] = code - 1;
            }
            code <<= 1;
        }
        t.maxcode[17] = i32::MAX;
        for (prefix, &e) in t.lookup.iter().enumerate() {
            let (len, symbol) = ((e >> 8) as u32, (e & 0xFF) as u32);
            let size = symbol & 15;
            if e == 0 || (size == 0 && !dc) || len + size > LOOKAHEAD {
                continue;
            }
            let bits = (prefix as u32 >> (LOOKAHEAD - len - size)) & ((1 << size) - 1);
            t.fast[prefix] = extend(bits, size) << 16 | (symbol << 8 | (len + size)) as i32;
        }
        Some(t)
    }
}

/// `bits` (`size` of them) as the signed value of a JPEG magnitude category.
#[inline(always)]
fn extend(bits: u32, size: u32) -> i32 {
    let v = bits as i32;
    if size == 0 || v >= 1 << (size - 1) { v } else { v - (1 << size) + 1 }
}

/// Whether any byte of `w` is 0xFF.
#[inline(always)]
fn has_ff(w: u64) -> bool {
    let x = !w;
    (x.wrapping_sub(0x0101_0101_0101_0101) & !x & 0x8080_8080_8080_8080) != 0
}

/// Bits of a scan's entropy-coded data, most significant first. The hot loops work on a copy
/// held in registers and store it back after each unit, so the rare paths take and return the
/// state by value rather than through a pointer.
#[derive(Clone, Copy)]
pub struct Bits<'a> {
    data: &'a [u8],
    /// The next byte to read; at a marker, the marker's 0xFF.
    pub pos: usize,
    buf: u64,
    count: u32,
    /// Padding zeros at the bottom of the buffer. Using one leaves fewer bits buffered than this,
    /// and that stays so (padding only ever follows padding), which is how running out is found.
    pad: u32,
    /// A marker (or the end of the file) was reached: zeros are supplied from then on.
    pub at_marker: bool,
    /// Padding zeros were used before the last discard (reset at a restart).
    ran_out: bool,
    /// A code no table has, or a restart marker out of turn, was met.
    pub bad: bool,
}

impl<'a> Bits<'a> {
    pub fn new(data: &'a [u8], pos: usize) -> Bits<'a> {
        Bits { data, pos, buf: 0, count: 0, pad: 0, at_marker: false, ran_out: false, bad: false }
    }

    /// Fills the buffer to more than 56 bits.
    #[inline(always)]
    fn fill(&mut self) {
        if !self.at_marker && self.pos + 8 <= self.data.len() {
            let w = u64::from_be_bytes(self.data[self.pos..self.pos + 8].try_into().expect("8 bytes"));
            if !has_ff(w) {
                let n = (64 - self.count) / 8;
                self.buf |= (w >> (64 - 8 * n)) << (64 - self.count - 8 * n);
                self.count += 8 * n;
                self.pos += n as usize;
                return;
            }
        }
        *self = self.fill_slow();
    }

    #[cold]
    #[inline(never)]
    fn fill_slow(mut self) -> Self {
        while self.count <= 56 {
            let (byte, real) = self.next_byte();
            self.buf |= (byte as u64) << (56 - self.count);
            self.count += 8;
            if !real {
                self.pad += 8;
            }
        }
        self
    }

    /// The next data byte, or a padding zero (false) at a marker.
    pub fn next_byte(&mut self) -> (u8, bool) {
        if self.at_marker || self.pos >= self.data.len() {
            self.at_marker = true;
            return (0, false);
        }
        let b = self.data[self.pos];
        if b != 0xFF {
            self.pos += 1;
            return (b, true);
        }
        // 0xFF: fill bytes may follow; then 0x00 makes it a data byte, anything else a marker
        // (left at `pos`, on its last 0xFF).
        let mut p = self.pos + 1;
        while p < self.data.len() && self.data[p] == 0xFF {
            p += 1;
        }
        match self.data.get(p) {
            Some(0) => {
                self.pos = p + 1;
                (0xFF, true)
            }
            Some(_) => {
                self.pos = p - 1;
                self.at_marker = true;
                (0, false)
            }
            None => {
                self.pos = self.data.len();
                self.at_marker = true;
                (0, false)
            }
        }
    }

    #[inline(always)]
    pub fn peek(&mut self, n: u32) -> u32 {
        if self.count < n {
            self.fill();
        }
        (self.buf >> (64 - n)) as u32
    }

    #[inline(always)]
    pub fn skip(&mut self, n: u32) {
        self.buf <<= n;
        self.count -= n;
    }

    /// Whether padding zeros were used (since the last restart).
    #[inline(always)]
    pub fn ran_out(&self) -> bool {
        self.ran_out || self.count < self.pad
    }

    /// `n` bits (0..=16) as a number.
    #[inline(always)]
    pub fn get(&mut self, n: u32) -> u32 {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n);
        self.skip(n);
        v
    }

    /// `n` bits as the signed value of a JPEG magnitude category.
    #[inline(always)]
    pub fn receive_extend(&mut self, n: u32) -> i32 {
        extend(self.get(n), n)
    }

    /// One symbol through `t` and the value of the magnitude bits after it (0 for none): from
    /// one lookup when both fit in it.
    #[inline(always)]
    pub fn symbol_value(&mut self, t: &Table) -> (u32, i32) {
        let f = self.lookup_fast(t);
        if f != 0 {
            self.skip((f & 0xFF) as u32);
            return (((f >> 8) & 0xFF) as u32, f >> 16);
        }
        self.symbol_value_slow(t)
    }

    /// The fast-table entry of the next bits (see [`Table`]; 0: not there), with at least 32 bits
    /// buffered. A code and its magnitude bits take at most 31, so nothing after it refills.
    #[inline(always)]
    pub fn lookup_fast(&mut self, t: &Table) -> i32 {
        if self.count < 32 {
            self.fill();
        }
        t.fast[(self.buf >> (64 - LOOKAHEAD)) as usize]
    }

    /// [`Bits::symbol_value`] for a code [`Bits::lookup_fast`] didn't have.
    #[inline(always)]
    pub fn symbol_value_slow(&mut self, t: &Table) -> (u32, i32) {
        let symbol = self.decode(t) as u32;
        (symbol, self.receive_extend(symbol & 15))
    }

    /// One symbol through `t`. A code no table entry has (damaged data) gives 0 after 17 bits.
    #[inline(always)]
    pub fn decode(&mut self, t: &Table) -> u8 {
        if self.count < 16 {
            self.fill();
        }
        let e = t.lookup[(self.buf >> (64 - LOOKAHEAD)) as usize];
        if e != 0 {
            self.skip((e >> 8) as u32);
            return e as u8;
        }
        let (bits, symbol) = self.decode_long(t);
        *self = bits;
        symbol
    }

    #[cold]
    #[inline(never)]
    fn decode_long(mut self, t: &Table) -> (Self, u8) {
        let mut len = LOOKAHEAD + 1;
        let mut code = self.peek(len) as i32;
        while code > t.maxcode[len as usize] {
            len += 1;
            code = self.peek(len) as i32;
        }
        self.skip(len);
        if len > 16 {
            self.bad = true;
            return (self, 0);
        }
        (self, t.values[((code + t.valoffset[len as usize]) & 0xFF) as usize])
    }

    /// Drops the buffered bits (at a restart). Bytes read ahead never hold a marker, so the
    /// search for the next one can start at `pos`.
    pub fn discard(&mut self) {
        self.ran_out = self.ran_out();
        self.buf = 0;
        self.count = 0;
        self.pad = 0;
    }

    /// Steps over a restart marker: finds the next marker (skipping any bytes before it) and,
    /// when it's the expected restart, consumes it and clears `ran_out`. Otherwise it decides as
    /// the reference does: a marker for one of the next two restarts or any other marker is left
    /// for later (the coming segment reads as empty), an earlier restart is skipped and the
    /// search goes on, anything else is consumed.
    pub fn restart(&mut self, expected: u8) {
        self.discard();
        self.at_marker = false;
        let Some(mut at) = next_marker(self.data, self.pos) else {
            self.pos = self.data.len();
            self.at_marker = true;
            return;
        };
        let rst = |k: u8| 0xD0 + (k & 7);
        if self.data[at + 1] != rst(expected) {
            self.bad = true;
        }
        loop {
            let m = self.data[at + 1];
            let action = if m < 0xC0 {
                2
            } else if !(0xD0..=0xD7).contains(&m) || m == rst(expected.wrapping_add(1)) || m == rst(expected.wrapping_add(2)) {
                3
            } else if m == rst(expected.wrapping_sub(1)) || m == rst(expected.wrapping_sub(2)) {
                2
            } else {
                1
            };
            match action {
                1 => {
                    self.pos = at + 2;
                    self.ran_out = false;
                    return;
                }
                2 => match next_marker(self.data, at + 2) {
                    Some(a) => at = a,
                    None => {
                        self.pos = self.data.len();
                        self.at_marker = true;
                        return;
                    }
                },
                _ => {
                    self.pos = at;
                    self.at_marker = true;
                    return;
                }
            }
        }
    }
}

/// The position of the next marker's 0xFF at or after `from` (fill bytes skipped, stuffed 0xFF00
/// pairs passed over).
pub fn next_marker(data: &[u8], mut from: usize) -> Option<usize> {
    loop {
        let ff = from + data.get(from..)?.iter().position(|&b| b == 0xFF)?;
        let mut p = ff + 1;
        while p < data.len() && data[p] == 0xFF {
            p += 1;
        }
        match data.get(p)? {
            0 => from = p + 1,
            _ => return Some(p - 1),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tables_and_bits() {
        // Codes: a=0 (1 bit), b=10, c=110, d=1110, e = 1111 0000 0000 (12 bits)
        let mut counts = [0u8; 16];
        counts[0] = 1;
        counts[1] = 1;
        counts[2] = 1;
        counts[3] = 1;
        counts[11] = 1;
        let t = Table::new(&counts, b"abcde", false).unwrap();
        // a b c d e, then 0xFF stuffed, then a marker.
        // 0 10 110 1110 111100000000 -> 0101 1011 1011 1100 0000 00.. pad with 1s
        let data = [0b0101_1011, 0b1011_1100, 0b0000_0011, 0xFF, 0x00, 0xFF, 0xD9];
        let mut b = Bits::new(&data, 0);
        let got: Vec<u8> = (0..5).map(|_| b.decode(&t)).collect();
        assert_eq!(got, b"abcde");
        assert_eq!(b.get(2), 0b11);
        assert_eq!(b.get(8), 0xFF);
        assert!(!b.ran_out());
        assert_eq!(b.get(1), 0);
        assert!(b.ran_out() && b.at_marker && b.pos == 5);
        assert_eq!(Bits::new(&[0b0010_0000], 0).receive_extend(3), -6);
        assert_eq!(Bits::new(&[0b1101_0000], 0).receive_extend(3), 6);
        // Overfull counts are rejected; DC tables hold sizes up to 15.
        let mut over = [0u8; 16];
        over[0] = 3;
        assert!(Table::new(&over, b"abc", false).is_none());
        assert!(Table::new(&counts, &[0, 1, 2, 3, 16], true).is_none());
        assert_eq!(next_marker(&[1, 0xFF, 0, 0xFF, 0xFF, 0xD3], 0), Some(4));
    }
}
