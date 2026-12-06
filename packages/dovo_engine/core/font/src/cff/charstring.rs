//! Type 2 charstrings (Adobe Technical Note 5177) and their CFF2 form: path construction, hint
//! operators (counted, not applied: outlines are unhinted), subroutines, flex, the old
//! arithmetic and storage operators, `seac`-style accented `endchar`, and CFF2 `blend` and
//! `vsindex`.

use super::Cff;
use super::predefined::{STANDARD_ENCODING, STANDARD_STRINGS};
use crate::error::{Error, Result};
use dovo_base::outline::OutlineSink;

const MAX_STACK: usize = 513;
const MAX_CALL_DEPTH: usize = 10;
/// Operators one glyph may execute: subroutines can't loop, but they can fan out.
const MAX_OPS: u32 = 1 << 20;

/// The subroutine number bias for an INDEX of `count` subroutines.
pub fn bias(count: u32) -> i32 {
    if count < 1240 {
        107
    } else if count < 33900 {
        1131
    } else {
        32768
    }
}

struct Machine<'s> {
    stack: [f64; MAX_STACK],
    sp: usize,
    x: f64,
    y: f64,
    open: bool,
    stems: usize,
    width: Option<f64>,
    seen_clearing: bool,
    transient: [f64; 32],
    ops: u32,
    sink: Option<&'s mut dyn OutlineSink>,
    /// Offset added to every point (accent of an accented `endchar`).
    dx: f64,
    dy: f64,
    // CFF2 blending.
    vsindex: u16,
    scalars: Vec<f32>,
    scalars_for: Option<u16>,
    ended: bool,
}

impl<'s> Machine<'s> {
    fn push(&mut self, v: f64) -> Result<()> {
        if self.sp >= MAX_STACK {
            return Err(Error::Limit("charstring stack"));
        }
        self.stack[self.sp] = v;
        self.sp += 1;
        Ok(())
    }

    fn pop(&mut self) -> Result<f64> {
        if self.sp == 0 {
            return Err(Error::Malformed("charstring stack underflow"));
        }
        self.sp -= 1;
        Ok(self.stack[self.sp])
    }

    fn close(&mut self) {
        if self.open {
            if let Some(s) = self.sink.as_deref_mut() {
                s.close();
            }
            self.open = false;
        }
    }

    fn move_to(&mut self, dx: f64, dy: f64) {
        self.close();
        self.x += dx;
        self.y += dy;
        let (x, y) = ((self.x + self.dx) as f32, (self.y + self.dy) as f32);
        if let Some(s) = self.sink.as_deref_mut() {
            s.move_to(x, y);
        }
        self.open = true;
    }

    fn ensure_open(&mut self) {
        // Drawing before any moveto: the specification requires one; start at the current point.
        if !self.open {
            let (x, y) = ((self.x + self.dx) as f32, (self.y + self.dy) as f32);
            if let Some(s) = self.sink.as_deref_mut() {
                s.move_to(x, y);
            }
            self.open = true;
        }
    }

    fn line_to(&mut self, dx: f64, dy: f64) {
        self.ensure_open();
        self.x += dx;
        self.y += dy;
        let (x, y) = ((self.x + self.dx) as f32, (self.y + self.dy) as f32);
        if let Some(s) = self.sink.as_deref_mut() {
            s.line_to(x, y);
        }
    }

    fn curve_to(&mut self, d: [f64; 6]) {
        self.ensure_open();
        let x1 = self.x + d[0];
        let y1 = self.y + d[1];
        let x2 = x1 + d[2];
        let y2 = y1 + d[3];
        self.x = x2 + d[4];
        self.y = y2 + d[5];
        let (ox, oy) = (self.dx, self.dy);
        let (x, y) = (self.x, self.y);
        if let Some(s) = self.sink.as_deref_mut() {
            s.cubic_to(
                (x1 + ox) as f32,
                (y1 + oy) as f32,
                (x2 + ox) as f32,
                (y2 + oy) as f32,
                (x + ox) as f32,
                (y + oy) as f32,
            );
        }
    }

    /// The width argument of the first stack-clearing operator: present when the stack holds
    /// one more value than the operator takes (`expected_even`: the operator takes pairs).
    fn take_width(&mut self, cff2: bool, odd_means_width: bool, nominal: f64) {
        if self.seen_clearing || cff2 {
            self.seen_clearing = true;
            return;
        }
        self.seen_clearing = true;
        if odd_means_width && self.sp > 0 {
            self.width = Some(nominal + self.stack[0]);
            self.stack.copy_within(1..self.sp, 0);
            self.sp -= 1;
        }
    }
}

/// Runs glyph `glyph`'s charstring, drawing into `sink` if given; returns its advance width
/// (the Private DICT default when the charstring has none; 0 for CFF2).
pub fn run(cff: &Cff, glyph: u16, coords: &[i16], sink: Option<&mut dyn OutlineSink>) -> Result<f64> {
    let cs = cff.char_strings.get(glyph as u32).ok_or(Error::NoGlyph)?;
    let private = cff.private_for(glyph);
    let mut m = Machine {
        stack: [0.0; MAX_STACK],
        sp: 0,
        x: 0.0,
        y: 0.0,
        open: false,
        stems: 0,
        width: None,
        seen_clearing: false,
        transient: [0.0; 32],
        ops: 0,
        sink,
        dx: 0.0,
        dy: 0.0,
        vsindex: private.vsindex,
        scalars: Vec::new(),
        scalars_for: None,
        ended: false,
    };
    exec(cff, glyph, cs, coords, &mut m, 0)?;
    m.close();
    if cff.cff2 {
        return Ok(0.0);
    }
    Ok(m.width.unwrap_or(private.default_width))
}

fn exec(cff: &Cff, glyph: u16, cs: &[u8], coords: &[i16], m: &mut Machine, depth: usize) -> Result<()> {
    if depth > MAX_CALL_DEPTH {
        return Err(Error::Limit("subroutine depth"));
    }
    let private = cff.private_for(glyph);
    let nominal = private.nominal_width;
    let cff2 = cff.cff2;
    let mut i = 0usize;
    while i < cs.len() {
        m.ops += 1;
        if m.ops > MAX_OPS {
            return Err(Error::Limit("charstring operators"));
        }
        let b0 = cs[i];
        i += 1;
        match b0 {
            32..=246 => m.push(b0 as f64 - 139.0)?,
            247..=250 => {
                let b1 = *cs.get(i).ok_or(Error::Truncated)? as f64;
                i += 1;
                m.push((b0 as f64 - 247.0) * 256.0 + b1 + 108.0)?;
            }
            251..=254 => {
                let b1 = *cs.get(i).ok_or(Error::Truncated)? as f64;
                i += 1;
                m.push(-(b0 as f64 - 251.0) * 256.0 - b1 - 108.0)?;
            }
            28 => {
                let b = cs.get(i..i + 2).ok_or(Error::Truncated)?;
                i += 2;
                m.push(i16::from_be_bytes([b[0], b[1]]) as f64)?;
            }
            255 => {
                let b = cs.get(i..i + 4).ok_or(Error::Truncated)?;
                i += 4;
                m.push(i32::from_be_bytes([b[0], b[1], b[2], b[3]]) as f64 / 65536.0)?;
            }
            // Stem hints: pairs, counted for the hint mask size.
            1 | 3 | 18 | 23 => {
                m.take_width(cff2, m.sp % 2 == 1, nominal);
                m.stems += m.sp / 2;
                m.sp = 0;
            }
            19 | 20 => {
                // hintmask / cntrmask: pending arguments are an implicit vstem.
                m.take_width(cff2, m.sp % 2 == 1, nominal);
                m.stems += m.sp / 2;
                m.sp = 0;
                i += m.stems.div_ceil(8);
                if i > cs.len() {
                    return Err(Error::Truncated);
                }
            }
            21 => {
                m.take_width(cff2, m.sp > 2, nominal);
                if m.sp < 2 {
                    return Err(Error::Malformed("rmoveto"));
                }
                let (dx, dy) = (m.stack[m.sp - 2], m.stack[m.sp - 1]);
                m.sp = 0;
                m.move_to(dx, dy);
            }
            22 | 4 => {
                m.take_width(cff2, m.sp > 1, nominal);
                if m.sp < 1 {
                    return Err(Error::Malformed("hmoveto/vmoveto"));
                }
                let d = m.stack[m.sp - 1];
                m.sp = 0;
                if b0 == 22 { m.move_to(d, 0.0) } else { m.move_to(0.0, d) }
            }
            5 => {
                let mut k = 0;
                while k + 2 <= m.sp {
                    let (dx, dy) = (m.stack[k], m.stack[k + 1]);
                    m.line_to(dx, dy);
                    k += 2;
                }
                m.sp = 0;
            }
            6 | 7 => {
                let mut horizontal = b0 == 6;
                for k in 0..m.sp {
                    let d = m.stack[k];
                    if horizontal { m.line_to(d, 0.0) } else { m.line_to(0.0, d) }
                    horizontal = !horizontal;
                }
                m.sp = 0;
            }
            8 => {
                let mut k = 0;
                while k + 6 <= m.sp {
                    let d = six(&m.stack[k..k + 6]);
                    m.curve_to(d);
                    k += 6;
                }
                m.sp = 0;
            }
            24 => {
                // rcurveline: curves, then one line.
                if m.sp < 8 {
                    return Err(Error::Malformed("rcurveline"));
                }
                let mut k = 0;
                while k + 6 <= m.sp - 2 {
                    let d = six(&m.stack[k..k + 6]);
                    m.curve_to(d);
                    k += 6;
                }
                let (dx, dy) = (m.stack[k], m.stack[k + 1]);
                m.line_to(dx, dy);
                m.sp = 0;
            }
            25 => {
                // rlinecurve: lines, then one curve.
                if m.sp < 8 {
                    return Err(Error::Malformed("rlinecurve"));
                }
                let mut k = 0;
                while k + 2 <= m.sp - 6 {
                    let (dx, dy) = (m.stack[k], m.stack[k + 1]);
                    m.line_to(dx, dy);
                    k += 2;
                }
                let d = six(&m.stack[k..k + 6]);
                m.curve_to(d);
                m.sp = 0;
            }
            26 => {
                // vvcurveto: dx1? {dya dxb dyb dyc}+
                let mut k = 0;
                let mut dx1 = 0.0;
                if m.sp % 2 == 1 {
                    dx1 = m.stack[0];
                    k = 1;
                }
                while k + 4 <= m.sp {
                    let s = &m.stack[k..k + 4];
                    let d = [dx1, s[0], s[1], s[2], 0.0, s[3]];
                    m.curve_to(d);
                    dx1 = 0.0;
                    k += 4;
                }
                m.sp = 0;
            }
            27 => {
                // hhcurveto: dy1? {dxa dxb dyb dxc}+
                let mut k = 0;
                let mut dy1 = 0.0;
                if m.sp % 2 == 1 {
                    dy1 = m.stack[0];
                    k = 1;
                }
                while k + 4 <= m.sp {
                    let s = &m.stack[k..k + 4];
                    let d = [s[0], dy1, s[1], s[2], s[3], 0.0];
                    m.curve_to(d);
                    dy1 = 0.0;
                    k += 4;
                }
                m.sp = 0;
            }
            30 | 31 => {
                // vhcurveto / hvcurveto: curves alternating between starting vertical and
                // horizontal; a last odd argument ends the final curve off its axis.
                let mut horizontal = b0 == 31;
                let mut k = 0;
                while k + 4 <= m.sp {
                    let s = &m.stack[k..k + 4];
                    let last = if m.sp - k == 5 { m.stack[k + 4] } else { 0.0 };
                    let d = if horizontal {
                        [s[0], 0.0, s[1], s[2], last, s[3]]
                    } else {
                        [0.0, s[0], s[1], s[2], s[3], last]
                    };
                    m.curve_to(d);
                    horizontal = !horizontal;
                    k += 4;
                }
                m.sp = 0;
            }
            10 | 29 => {
                let n = m.pop()? as i32;
                let subrs = if b0 == 10 { &cff.private_for(glyph).subrs } else { &cff.global_subrs };
                let index = n + bias(subrs.len());
                let body = u32::try_from(index).ok().and_then(|i| subrs.get(i)).ok_or(Error::Malformed("subroutine number"))?;
                exec(cff, glyph, body, coords, m, depth + 1)?;
                if m.ended {
                    return Ok(());
                }
            }
            11 => return Ok(()),
            14 => {
                if cff2 {
                    return Err(Error::Malformed("endchar in CFF2"));
                }
                m.take_width(cff2, m.sp == 1 || m.sp == 5, nominal);
                if m.sp >= 4 {
                    let (adx, ady, bchar, achar) = (m.stack[m.sp - 4], m.stack[m.sp - 3], m.stack[m.sp - 2], m.stack[m.sp - 1]);
                    m.sp = 0;
                    accented(cff, coords, m, adx, ady, bchar, achar, depth)?;
                }
                m.close();
                m.ended = true;
                return Ok(());
            }
            15 if cff2 => {
                m.vsindex = m.pop()? as u16;
                m.scalars_for = None;
            }
            16 if cff2 => blend(cff, coords, m)?,
            12 => {
                let b1 = *cs.get(i).ok_or(Error::Truncated)?;
                i += 1;
                escaped(b1, m)?;
            }
            _ => return Err(Error::Malformed("charstring operator")),
        }
    }
    // A CFF2 charstring (and a subroutine of one) ends at its end; a CFF one must use endchar
    // or return, but a truncated one keeps what it drew.
    Ok(())
}

fn six(s: &[f64]) -> [f64; 6] {
    [s[0], s[1], s[2], s[3], s[4], s[5]]
}

fn escaped(b1: u8, m: &mut Machine) -> Result<()> {
    match b1 {
        0 => m.sp = 0, // dotsection, deprecated
        34 => {
            // hflex: dx1 dx2 dy2 dx3 dx4 dx5 dx6
            if m.sp < 7 {
                return Err(Error::Malformed("hflex"));
            }
            let s = m.stack;
            m.curve_to([s[0], 0.0, s[1], s[2], s[3], 0.0]);
            m.curve_to([s[4], 0.0, s[5], -s[2], s[6], 0.0]);
            m.sp = 0;
        }
        35 => {
            if m.sp < 13 {
                return Err(Error::Malformed("flex"));
            }
            let s = m.stack;
            m.curve_to(six(&s[0..6]));
            m.curve_to(six(&s[6..12]));
            m.sp = 0;
        }
        36 => {
            // hflex1: dx1 dy1 dx2 dy2 dx3 dx4 dx5 dy5 dx6
            if m.sp < 9 {
                return Err(Error::Malformed("hflex1"));
            }
            let s = m.stack;
            m.curve_to([s[0], s[1], s[2], s[3], s[4], 0.0]);
            m.curve_to([s[5], 0.0, s[6], s[7], s[8], -(s[1] + s[3] + s[7])]);
            m.sp = 0;
        }
        37 => {
            // flex1: five points, the sixth on the longer axis only.
            if m.sp < 11 {
                return Err(Error::Malformed("flex1"));
            }
            let s = m.stack;
            let dx: f64 = s[0] + s[2] + s[4] + s[6] + s[8];
            let dy: f64 = s[1] + s[3] + s[5] + s[7] + s[9];
            let (x6, y6) = if dx.abs() > dy.abs() { (s[10], -dy) } else { (-dx, s[10]) };
            m.curve_to(six(&s[0..6]));
            m.curve_to([s[6], s[7], s[8], s[9], x6, y6]);
            m.sp = 0;
        }
        // Arithmetic and storage (in the original specification, dropped by later fonts).
        3 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push(((a != 0.0) && (b != 0.0)) as u8 as f64)?;
        }
        4 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push(((a != 0.0) || (b != 0.0)) as u8 as f64)?;
        }
        5 => {
            let a = m.pop()?;
            m.push((a == 0.0) as u8 as f64)?;
        }
        9 => {
            let a = m.pop()?;
            m.push(a.abs())?;
        }
        10 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push(a + b)?;
        }
        11 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push(a - b)?;
        }
        12 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push(if b == 0.0 { 0.0 } else { a / b })?;
        }
        14 => {
            let a = m.pop()?;
            m.push(-a)?;
        }
        15 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push((a == b) as u8 as f64)?;
        }
        18 => {
            m.pop()?;
        }
        20 => {
            let (i, v) = (m.pop()?, m.pop()?);
            if let Some(slot) = m.transient.get_mut(i as usize) {
                *slot = v;
            }
        }
        21 => {
            let i = m.pop()?;
            let v = m.transient.get(i as usize).copied().unwrap_or(0.0);
            m.push(v)?;
        }
        22 => {
            let (v2, v1, s2, s1) = (m.pop()?, m.pop()?, m.pop()?, m.pop()?);
            m.push(if v1 <= v2 { s1 } else { s2 })?;
        }
        // random: a fixed value in (0, 1], so output never depends on anything but the font.
        23 => m.push(0.5)?,
        24 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push(a * b)?;
        }
        26 => {
            let a = m.pop()?;
            m.push(if a > 0.0 { a.sqrt() } else { 0.0 })?;
        }
        27 => {
            let a = m.pop()?;
            m.push(a)?;
            m.push(a)?;
        }
        28 => {
            let (b, a) = (m.pop()?, m.pop()?);
            m.push(b)?;
            m.push(a)?;
        }
        29 => {
            let i = m.pop()?;
            if m.sp == 0 {
                return Err(Error::Malformed("index"));
            }
            let i = if i < 0.0 { 0 } else { (i as usize).min(m.sp - 1) };
            let v = m.stack[m.sp - 1 - i];
            m.push(v)?;
        }
        30 => {
            let (j, n) = (m.pop()?, m.pop()?);
            let n = n as i64;
            if n <= 0 || n as usize > m.sp {
                return Err(Error::Malformed("roll"));
            }
            let n = n as usize;
            let base = m.sp - n;
            let j = (j as i64).rem_euclid(n as i64) as usize;
            m.stack[base..m.sp].rotate_right(j);
        }
        _ => return Err(Error::Malformed("escaped charstring operator")),
    }
    Ok(())
}

/// CFF2 `blend`: n values, each its default plus its deltas weighted by the region scalars of
/// the current `vsindex`.
fn blend(cff: &Cff, coords: &[i16], m: &mut Machine) -> Result<()> {
    let n = m.pop()?;
    if n < 0.0 {
        return Err(Error::Malformed("blend count"));
    }
    let n = n as usize;
    if m.scalars_for != Some(m.vsindex) {
        m.scalars.clear();
        if let Some(store) = &cff.var_store {
            let regions = store.subtable_regions(m.vsindex).ok_or(Error::Malformed("vsindex"))?;
            for r in regions {
                m.scalars.push(store.region_scalar(r as usize, coords) as f32);
            }
        }
        m.scalars_for = Some(m.vsindex);
    }
    let k = m.scalars.len();
    let total = n.checked_mul(k + 1).ok_or(Error::Malformed("blend"))?;
    if total > m.sp {
        return Err(Error::Malformed("blend operands"));
    }
    let base = m.sp - total;
    for v in 0..n {
        let mut value = m.stack[base + v];
        for (r, &s) in m.scalars.iter().enumerate() {
            value += m.stack[base + n + v * k + r] * s as f64;
        }
        m.stack[base + v] = value;
    }
    m.sp = base + n;
    Ok(())
}

/// The accented form of `endchar`: the base character's glyph, then the accent's moved by
/// (adx, ady); both are Standard Encoding codes.
#[allow(clippy::too_many_arguments)]
fn accented(cff: &Cff, coords: &[i16], m: &mut Machine, adx: f64, ady: f64, bchar: f64, achar: f64, depth: usize) -> Result<()> {
    let glyph_for = |code: f64| -> Result<u16> {
        let code = code as usize;
        let sid = *STANDARD_ENCODING.get(code).ok_or(Error::Malformed("seac code"))?;
        let name = STANDARD_STRINGS.get(sid as usize).ok_or(Error::Malformed("seac code"))?;
        if sid == 0 {
            return Err(Error::Malformed("seac code"));
        }
        cff.glyph_by_name(name).ok_or(Error::Malformed("seac glyph missing"))
    };
    let (base, accent) = (glyph_for(bchar)?, glyph_for(achar)?);
    for (g, ox, oy) in [(base, 0.0, 0.0), (accent, adx, ady)] {
        let cs = cff.char_strings.get(g as u32).ok_or(Error::NoGlyph)?;
        m.close();
        m.x = 0.0;
        m.y = 0.0;
        m.dx = ox;
        m.dy = oy;
        m.sp = 0;
        m.stems = 0;
        m.ended = false;
        // The components' own widths don't count.
        let (width, seen) = (m.width, m.seen_clearing);
        m.seen_clearing = true;
        exec(cff, g, cs, coords, m, depth + 1)?;
        m.width = width;
        m.seen_clearing = seen;
    }
    m.dx = 0.0;
    m.dy = 0.0;
    Ok(())
}
