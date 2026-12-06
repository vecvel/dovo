//! Arithmetic-coded JPEG data (ITU-T T.81 Annex D, F.1.4, F.2.4 and G.1.3).
//!
//! The binary decoder keeps the distance from the bottom of the current interval to the code
//! value (`c`, its top 16 bits compared with the interval size `a`) and renormalises one bit at a
//! time, taking a byte each eight bits. Bytes come from the same source as the Huffman decoder's
//! (stuffed zeros dropped, zeros supplied at a marker: the encoder leaves trailing zero bytes out,
//! so reaching the marker is normal here). Every exact implementation of the decoder makes the same
//! decisions from the same bytes, damaged data included.
//!
//! Each decision uses a context bin: an index into the probability estimation table (low 7 bits)
//! and the sense of the more probable symbol (bit 7). Bins start at zero and are reset at every
//! restart. Coefficient signs and refinement bits use a fixed estimate (Qe 0x5A1D, never adapted).
//! A code that runs past the block's last coefficient or past the largest magnitude leaves the rest
//! of the restart interval as it is, as the reference decoder does.

use super::huffman::Bits;
use super::tables::ZIGZAG;

/// The probability estimation table (T.81 Table D.2): Qe, the next index after a more probable
/// symbol, after a less probable one, and whether a less probable symbol swaps the senses.
#[rustfmt::skip]
const ESTIMATES: [(u16, u8, u8, bool); 113] = [
    (0x5A1D, 1, 1, true), (0x2586, 2, 14, false), (0x1114, 3, 16, false), (0x080B, 4, 18, false),
    (0x03D8, 5, 20, false), (0x01DA, 6, 23, false), (0x00E5, 7, 25, false), (0x006F, 8, 28, false),
    (0x0036, 9, 30, false), (0x001A, 10, 33, false), (0x000D, 11, 35, false), (0x0006, 12, 9, false),
    (0x0003, 13, 10, false), (0x0001, 13, 12, false), (0x5A7F, 15, 15, true), (0x3F25, 16, 36, false),
    (0x2CF2, 17, 38, false), (0x207C, 18, 39, false), (0x17B9, 19, 40, false), (0x1182, 20, 42, false),
    (0x0CEF, 21, 43, false), (0x09A1, 22, 45, false), (0x072F, 23, 46, false), (0x055C, 24, 48, false),
    (0x0406, 25, 49, false), (0x0303, 26, 51, false), (0x0240, 27, 52, false), (0x01B1, 28, 54, false),
    (0x0144, 29, 56, false), (0x00F5, 30, 57, false), (0x00B7, 31, 59, false), (0x008A, 32, 60, false),
    (0x0068, 33, 62, false), (0x004E, 34, 63, false), (0x003B, 35, 32, false), (0x002C, 9, 33, false),
    (0x5AE1, 37, 37, true), (0x484C, 38, 64, false), (0x3A0D, 39, 65, false), (0x2EF1, 40, 67, false),
    (0x261F, 41, 68, false), (0x1F33, 42, 69, false), (0x19A8, 43, 70, false), (0x1518, 44, 72, false),
    (0x1177, 45, 73, false), (0x0E74, 46, 74, false), (0x0BFB, 47, 75, false), (0x09F8, 48, 77, false),
    (0x0861, 49, 78, false), (0x0706, 50, 79, false), (0x05CD, 51, 48, false), (0x04DE, 52, 50, false),
    (0x040F, 53, 50, false), (0x0363, 54, 51, false), (0x02D4, 55, 52, false), (0x025C, 56, 53, false),
    (0x01F8, 57, 54, false), (0x01A4, 58, 55, false), (0x0160, 59, 56, false), (0x0125, 60, 57, false),
    (0x00F6, 61, 58, false), (0x00CB, 62, 59, false), (0x00AB, 63, 61, false), (0x008F, 32, 61, false),
    (0x5B12, 65, 65, true), (0x4D04, 66, 80, false), (0x412C, 67, 81, false), (0x37D8, 68, 82, false),
    (0x2FE8, 69, 83, false), (0x293C, 70, 84, false), (0x2379, 71, 86, false), (0x1EDF, 72, 87, false),
    (0x1AA9, 73, 87, false), (0x174E, 74, 72, false), (0x1424, 75, 72, false), (0x119C, 76, 74, false),
    (0x0F6B, 77, 74, false), (0x0D51, 78, 75, false), (0x0BB6, 79, 77, false), (0x0A40, 48, 77, false),
    (0x5832, 81, 80, true), (0x4D1C, 82, 88, false), (0x438E, 83, 89, false), (0x3BDD, 84, 90, false),
    (0x34EE, 85, 91, false), (0x2EAE, 86, 92, false), (0x299A, 87, 93, false), (0x2516, 71, 86, false),
    (0x5570, 89, 88, true), (0x4CA9, 90, 95, false), (0x44D9, 91, 96, false), (0x3E22, 92, 97, false),
    (0x3824, 93, 99, false), (0x32B4, 94, 99, false), (0x2E17, 86, 93, false), (0x56A8, 96, 95, true),
    (0x4F46, 97, 101, false), (0x47E5, 98, 102, false), (0x41CF, 99, 103, false), (0x3C3D, 100, 104, false),
    (0x375E, 93, 99, false), (0x5231, 102, 105, false), (0x4C0F, 103, 106, false), (0x4639, 104, 107, false),
    (0x415E, 99, 103, false), (0x5627, 106, 105, true), (0x50E7, 107, 108, false), (0x4B85, 103, 109, false),
    (0x5597, 109, 110, false), (0x504F, 107, 111, false), (0x5A10, 111, 110, true), (0x5522, 109, 112, false),
    (0x59EB, 111, 112, true),
];

/// Qe of the fixed estimate used for signs and refinement bits.
const FIXED_QE: u32 = 0x5A1D;

/// Bins of a DC statistics area: five conditioning classes of four bins (zero, sign, positive and
/// negative first magnitude), then the magnitude categories X1..X15 at 20 and their bit
/// decisions 14 later.
const DC_BINS: usize = 64;
/// Bins of an AC statistics area: three per coefficient index 1..63, then the magnitude
/// categories from X2 at 189 (index up to Kx) or 217 (beyond) and their bit decisions 14 later.
const AC_BINS: usize = 256;

/// The interval and code registers of the binary decoder.
#[derive(Clone, Copy)]
struct Coder {
    /// Code value minus the interval's bottom: the top 16 bits are compared with `a`, the next
    /// `ct` bits are already read.
    c: u32,
    /// Interval size; at least 0x8000 between decisions (0x10000 at the start).
    a: u32,
    ct: u32,
}

impl Coder {
    fn start(bits: &mut Bits) -> Coder {
        let b0 = bits.next_byte().0 as u32;
        let b1 = bits.next_byte().0 as u32;
        Coder { c: b0 << 24 | b1 << 16, a: 0x10000, ct: 0 }
    }

    #[inline(always)]
    fn renormalise(&mut self, bits: &mut Bits) {
        while self.a < 0x8000 {
            if self.ct == 0 {
                self.c |= (bits.next_byte().0 as u32) << 8;
                self.ct = 8;
            }
            self.a <<= 1;
            self.c <<= 1;
            self.ct -= 1;
        }
    }

    /// One decision with an adaptive bin.
    #[inline(always)]
    fn decide(&mut self, bits: &mut Bits, bin: &mut u8) -> bool {
        let (qe, next_mps, next_lps, swap) = ESTIMATES[(*bin & 0x7F) as usize];
        let qe = qe as u32;
        let mps = *bin >> 7;
        self.a -= qe;
        let lps_taken = if (self.c >> 16) < self.a {
            if self.a >= 0x8000 {
                return mps != 0;
            }
            // The lower part, smaller than the upper one: the symbols swap places.
            self.a < qe
        } else {
            self.c -= self.a << 16;
            let swapped = self.a < qe;
            self.a = qe;
            !swapped
        };
        if lps_taken {
            *bin = next_lps | (mps ^ swap as u8) << 7;
        } else {
            *bin = next_mps | mps << 7;
        }
        self.renormalise(bits);
        (mps != 0) ^ lps_taken
    }

    /// One decision with the fixed estimate (more probable symbol 0).
    #[inline(always)]
    fn decide_fixed(&mut self, bits: &mut Bits) -> bool {
        self.a -= FIXED_QE;
        let lps_taken = if (self.c >> 16) < self.a {
            if self.a >= 0x8000 {
                return false;
            }
            self.a < FIXED_QE
        } else {
            self.c -= self.a << 16;
            let swapped = self.a < FIXED_QE;
            self.a = FIXED_QE;
            !swapped
        };
        self.renormalise(bits);
        lps_taken
    }
}

/// Conditioning of each table slot, from DAC segments: the DC bounds L and U, the AC split Kx.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Conditioning {
    pub dc_l: [u8; 4],
    pub dc_u: [u8; 4],
    pub ac_k: [u8; 4],
}

impl Default for Conditioning {
    fn default() -> Self {
        Conditioning { dc_l: [0; 4], dc_u: [1; 4], ac_k: [5; 4] }
    }
}

/// One component of an arithmetic-coded scan.
#[derive(Clone, Copy)]
pub struct ArithComp {
    pub dc: usize,
    pub ac: usize,
    /// The DC conditioning class of the previous block (0, 4, 8, 12 or 16).
    context: usize,
}

impl ArithComp {
    pub fn new(dc: usize, ac: usize) -> ArithComp {
        ArithComp { dc, ac, context: 0 }
    }
}

/// The arithmetic decoder of one scan: registers and statistics areas.
pub struct Arith {
    coder: Coder,
    dc: [[u8; DC_BINS]; 4],
    ac: [[u8; AC_BINS]; 4],
    pub cond: Conditioning,
    pub comps: Vec<ArithComp>,
    /// A code past the block or the largest magnitude was met: the rest of the restart interval
    /// is left as it is.
    pub skipping: bool,
    /// `skipping` happened at some point of the scan.
    pub damaged: bool,
}

impl Arith {
    pub fn new(bits: &mut Bits, cond: Conditioning, comps: Vec<ArithComp>) -> Arith {
        Arith { coder: Coder::start(bits), dc: [[0; DC_BINS]; 4], ac: [[0; AC_BINS]; 4], cond, comps, skipping: false, damaged: false }
    }

    /// Starts over after a restart marker: statistics of the tables the scan uses (DC ones only
    /// when the scan codes DC values, AC ones only when it codes AC values), conditioning classes
    /// and the registers.
    pub fn restart(&mut self, bits: &mut Bits, dc_coded: bool, ac_coded: bool) {
        for c in &mut self.comps {
            if dc_coded {
                self.dc[c.dc] = [0; DC_BINS];
                c.context = 0;
            }
            if ac_coded {
                self.ac[c.ac] = [0; AC_BINS];
            }
        }
        self.coder = Coder::start(bits);
        self.skipping = false;
    }

    fn stop(&mut self) {
        self.skipping = true;
        self.damaged = true;
    }

    /// A DC difference (F.2.4.1): zero, or sign, magnitude category and magnitude bits, coded in
    /// the bins of the previous block's conditioning class. None when the category runs past the
    /// largest (the rest of the interval is then skipped).
    #[inline(always)]
    pub fn dc_diff(&mut self, bits: &mut Bits, i: usize) -> Option<i32> {
        let ArithComp { dc: tbl, context, .. } = self.comps[i];
        let s = &mut self.dc[tbl];
        let co = &mut self.coder;
        if !co.decide(bits, &mut s[context]) {
            self.comps[i].context = 0;
            return Some(0);
        }
        let negative = co.decide(bits, &mut s[context + 1]);
        let mut st = context + 2 + negative as usize;
        let mut m: i32 = 0;
        if co.decide(bits, &mut s[st]) {
            m = 1;
            st = 20;
            while co.decide(bits, &mut s[st]) {
                m <<= 1;
                if m == 0x8000 {
                    self.stop();
                    return None;
                }
                st += 1;
            }
        }
        let (l, u) = (self.cond.dc_l[tbl], self.cond.dc_u[tbl]);
        self.comps[i].context = if m < (1 << l) >> 1 {
            0
        } else if m > (1 << u) >> 1 {
            12 + 4 * negative as usize
        } else {
            4 + 4 * negative as usize
        };
        let mut v = m;
        st += 14;
        let mut bit = m >> 1;
        while bit != 0 {
            if co.decide(bits, &mut s[st]) {
                v |= bit;
            }
            bit >>= 1;
        }
        v += 1;
        Some(if negative { -v } else { v })
    }

    /// The magnitude category and bits of a nonzero AC value at index `k`, its bins starting at
    /// `st` (the value's sign is decoded by the caller).
    #[inline(always)]
    fn ac_magnitude(&mut self, bits: &mut Bits, tbl: usize, k: usize, mut st: usize) -> Option<i32> {
        let s = &mut self.ac[tbl];
        let co = &mut self.coder;
        let mut m: i32 = 0;
        if co.decide(bits, &mut s[st]) {
            m = 1;
            if co.decide(bits, &mut s[st]) {
                m = 2;
                st = if k <= self.cond.ac_k[tbl] as usize { 189 } else { 217 };
                while co.decide(bits, &mut s[st]) {
                    m <<= 1;
                    if m == 0x8000 {
                        return None;
                    }
                    st += 1;
                }
            }
        }
        let mut v = m;
        st += 14;
        let mut bit = m >> 1;
        while bit != 0 {
            if co.decide(bits, &mut s[st]) {
                v |= bit;
            }
            bit >>= 1;
        }
        Some(v + 1)
    }

    /// AC coefficients `ss..=se` of a block not coded before (sequential scans and first
    /// progressive AC scans, F.2.4.2 and G.1.3.2), shifted left by `al`.
    #[inline(always)]
    pub fn ac_first(&mut self, bits: &mut Bits, i: usize, ss: usize, se: usize, al: u32, blk: &mut [i16; 64]) {
        let tbl = self.comps[i].ac;
        let mut k = ss;
        while k <= se {
            let mut st = 3 * (k - 1);
            if self.coder.decide(bits, &mut self.ac[tbl][st]) {
                return; // end of block
            }
            while !self.coder.decide(bits, &mut self.ac[tbl][st + 1]) {
                st += 3;
                k += 1;
                if k > se {
                    self.stop();
                    return;
                }
            }
            let negative = self.coder.decide_fixed(bits);
            let Some(v) = self.ac_magnitude(bits, tbl, k, st + 2) else {
                self.stop();
                return;
            };
            let v = if negative { -v } else { v };
            blk[ZIGZAG[k] & 63] = v.wrapping_shl(al) as i16;
            k += 1;
        }
    }

    /// A DC refinement bit (G.1.3.1).
    #[inline(always)]
    pub fn dc_refine(&mut self, bits: &mut Bits, al: u32, blk: &mut [i16; 64]) {
        if self.coder.decide_fixed(bits) {
            blk[0] |= 1 << al;
        }
    }

    /// An AC refinement scan's band of a block (G.1.3.3): correction bits for coefficients
    /// already nonzero, new coefficients of magnitude 1 << al, end of block only past the last
    /// coefficient an earlier scan made nonzero.
    pub fn ac_refine(&mut self, bits: &mut Bits, i: usize, ss: usize, se: usize, al: u32, blk: &mut [i16; 64]) {
        let tbl = self.comps[i].ac;
        let (p1, m1) = (1i16 << al, (-1i16).wrapping_shl(al));
        let mut last = se;
        while last > 0 && blk[ZIGZAG[last] & 63] == 0 {
            last -= 1;
        }
        let mut k = ss;
        while k <= se {
            let mut st = 3 * (k - 1);
            if k > last && self.coder.decide(bits, &mut self.ac[tbl][st]) {
                return; // end of block
            }
            loop {
                let c = &mut blk[ZIGZAG[k] & 63];
                if *c != 0 {
                    if self.coder.decide(bits, &mut self.ac[tbl][st + 2]) {
                        *c = c.wrapping_add(if *c < 0 { m1 } else { p1 });
                    }
                    break;
                }
                if self.coder.decide(bits, &mut self.ac[tbl][st + 1]) {
                    *c = if self.coder.decide_fixed(bits) { m1 } else { p1 };
                    break;
                }
                st += 3;
                k += 1;
                if k > se {
                    self.stop();
                    return;
                }
            }
            k += 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The table's transitions stay inside it, and every swapping entry is one whose estimate is
    /// near one half.
    #[test]
    fn estimates_are_consistent() {
        for (i, &(qe, nm, nl, swap)) in ESTIMATES.iter().enumerate() {
            assert!((nm as usize) < ESTIMATES.len() && (nl as usize) < ESTIMATES.len(), "entry {i}");
            assert!(qe > 0 && qe < 0x8000);
            if swap {
                assert!(qe >= 0x5000, "entry {i} swaps at Qe {qe:#x}");
            }
        }
    }

    /// A decision stream encoded by a plain implementation of the T.81 encoder (D.1) decodes back.
    #[test]
    fn decodes_what_the_encoder_codes() {
        // Encoder registers (D.1): C, A, CT, the byte waiting, stacked 0xFF bytes.
        struct Enc {
            c: u32,
            a: u32,
            ct: i32,
            buffer: i32,
            stacked: u32,
            zeros: u32,
            out: Vec<u8>,
        }
        impl Enc {
            fn byte(&mut self, b: u8) {
                self.out.push(b);
                if b == 0xFF {
                    self.out.push(0);
                }
            }
            fn emit(&mut self, b: u8) {
                // Zero bytes are held back and dropped at the end.
                if b == 0 {
                    self.zeros += 1;
                    return;
                }
                while self.zeros > 0 {
                    self.byte(0);
                    self.zeros -= 1;
                }
                self.byte(b);
            }
            fn byte_out(&mut self) {
                let temp = self.c >> 19;
                if temp > 0xFF {
                    if self.buffer >= 0 {
                        self.emit((self.buffer + 1) as u8);
                    }
                    while self.stacked > 0 {
                        self.emit(0);
                        self.stacked -= 1;
                    }
                    self.buffer = (temp & 0xFF) as i32;
                } else if temp == 0xFF {
                    self.stacked += 1;
                } else {
                    if self.buffer >= 0 {
                        self.emit(self.buffer as u8);
                    }
                    while self.stacked > 0 {
                        self.emit(0xFF);
                        self.stacked -= 1;
                    }
                    self.buffer = temp as i32;
                }
                self.c &= 0x7FFFF;
                self.ct += 8;
            }
            fn renorm(&mut self) {
                while self.a < 0x8000 {
                    self.a <<= 1;
                    self.c <<= 1;
                    self.ct -= 1;
                    if self.ct == 0 {
                        self.byte_out();
                    }
                }
            }
            fn code(&mut self, bin: &mut u8, d: bool) {
                let (qe, nm, nl, swap) = ESTIMATES[(*bin & 0x7F) as usize];
                let qe = qe as u32;
                let mps = *bin >> 7 != 0;
                self.a -= qe;
                if d == mps {
                    if self.a >= 0x8000 {
                        return;
                    }
                    if self.a < qe {
                        self.c += self.a;
                        self.a = qe;
                    }
                    *bin = nm | (mps as u8) << 7;
                } else {
                    if self.a >= qe {
                        self.c += self.a;
                        self.a = qe;
                    }
                    *bin = nl | ((mps ^ swap) as u8) << 7;
                }
                self.renorm();
            }
            fn finish(mut self) -> Vec<u8> {
                let t = (self.c + self.a - 1) & 0xFFFF0000;
                self.c = if t < self.c { t + 0x8000 } else { t };
                self.c <<= self.ct;
                self.byte_out();
                self.c <<= 8;
                self.byte_out();
                self.c <<= 8;
                self.byte_out();
                if self.buffer >= 0 {
                    self.emit(self.buffer as u8);
                }
                self.out
            }
        }
        let mut enc = Enc { c: 0, a: 0x10000, ct: 11, buffer: -1, stacked: 0, zeros: 0, out: Vec::new() };
        let mut x: u32 = 12345;
        let mut decisions = Vec::new();
        let mut bins = [0u8; 4];
        for i in 0..20_000 {
            x = x.wrapping_mul(1_103_515_245).wrapping_add(12345);
            let which = i % 4;
            // Skewed sources so the estimates move through the table.
            let d = (x >> 16).is_multiple_of(2 + 7 * which as u32);
            enc.code(&mut bins[which], d);
            decisions.push((which, d));
        }
        let mut data = enc.finish();
        data.extend_from_slice(&[0xFF, 0xD9]);
        let mut bits = Bits::new(&data, 0);
        let mut coder = Coder::start(&mut bits);
        let mut bins = [0u8; 4];
        for (n, &(which, d)) in decisions.iter().enumerate() {
            assert_eq!(coder.decide(&mut bits, &mut bins[which]), d, "decision {n}");
        }
    }
}
