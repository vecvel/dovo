//! Type 1 charstrings: side bearing and width (`hsbw`, `sbw`), path operators, subroutines, the
//! flex and hint-replacement other-subroutines, `seac` accented characters, `div`, and
//! `setcurrentpoint`. Hints are read and ignored (outlines are unhinted).

use super::Type1;
use crate::cff::predefined::{STANDARD_ENCODING, STANDARD_STRINGS};
use crate::error::{Error, Result};
use dovo_base::outline::OutlineSink;

const MAX_STACK: usize = 64;
const MAX_DEPTH: usize = 10;
const MAX_OPS: u32 = 1 << 20;

struct Machine<'s> {
    stack: Vec<f64>,
    ps: Vec<f64>,
    x: f64,
    y: f64,
    open: bool,
    width: f64,
    flex: Option<Vec<(f64, f64)>>,
    ops: u32,
    sink: Option<&'s mut dyn OutlineSink>,
    /// Translation of the accent of a `seac`.
    dx: f64,
    dy: f64,
    ended: bool,
}

impl Machine<'_> {
    fn pop(&mut self) -> Result<f64> {
        self.stack.pop().ok_or(Error::Malformed("Type 1 stack underflow"))
    }
    fn args<const N: usize>(&mut self) -> Result<[f64; N]> {
        if self.stack.len() < N {
            return Err(Error::Malformed("Type 1 operator arguments"));
        }
        let mut a = [0.0; N];
        a.copy_from_slice(&self.stack[self.stack.len() - N..]);
        self.stack.clear();
        Ok(a)
    }
    fn point(&self) -> (f32, f32) {
        ((self.x + self.dx) as f32, (self.y + self.dy) as f32)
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
        self.x += dx;
        self.y += dy;
        if let Some(f) = &mut self.flex {
            // Inside flex, moves only collect the curve's points.
            f.push((self.x, self.y));
            return;
        }
        self.close();
        let (x, y) = self.point();
        if let Some(s) = self.sink.as_deref_mut() {
            s.move_to(x, y);
        }
        self.open = true;
    }
    fn ensure_open(&mut self) {
        if !self.open {
            let (x, y) = self.point();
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
        let (x, y) = self.point();
        if let Some(s) = self.sink.as_deref_mut() {
            s.line_to(x, y);
        }
    }
    fn curve_abs(&mut self, p1: (f64, f64), p2: (f64, f64), p3: (f64, f64)) {
        self.ensure_open();
        self.x = p3.0;
        self.y = p3.1;
        let (ox, oy) = (self.dx, self.dy);
        if let Some(s) = self.sink.as_deref_mut() {
            s.cubic_to(
                (p1.0 + ox) as f32,
                (p1.1 + oy) as f32,
                (p2.0 + ox) as f32,
                (p2.1 + oy) as f32,
                (p3.0 + ox) as f32,
                (p3.1 + oy) as f32,
            );
        }
    }
    fn curve(&mut self, d: [f64; 6]) {
        let p1 = (self.x + d[0], self.y + d[1]);
        let p2 = (p1.0 + d[2], p1.1 + d[3]);
        let p3 = (p2.0 + d[4], p2.1 + d[5]);
        self.curve_abs(p1, p2, p3);
    }
}

/// Runs glyph `glyph`'s charstring, drawing into `sink` if given; returns its advance width.
pub fn run(font: &Type1, glyph: u16, sink: Option<&mut dyn OutlineSink>) -> Result<f64> {
    let cs = &font.glyphs.get(glyph as usize).ok_or(Error::NoGlyph)?.1;
    let mut m = Machine {
        stack: Vec::with_capacity(MAX_STACK),
        ps: Vec::new(),
        x: 0.0,
        y: 0.0,
        open: false,
        width: 0.0,
        flex: None,
        ops: 0,
        sink,
        dx: 0.0,
        dy: 0.0,
        ended: false,
    };
    exec(font, cs, &mut m, 0)?;
    m.close();
    Ok(m.width)
}

fn exec(font: &Type1, cs: &[u8], m: &mut Machine, depth: usize) -> Result<()> {
    if depth > MAX_DEPTH {
        return Err(Error::Limit("Type 1 subroutine depth"));
    }
    let mut i = 0usize;
    while i < cs.len() {
        m.ops += 1;
        if m.ops > MAX_OPS {
            return Err(Error::Limit("Type 1 operators"));
        }
        let b0 = cs[i];
        i += 1;
        let value = match b0 {
            32..=246 => Some(b0 as f64 - 139.0),
            247..=250 => {
                let b1 = *cs.get(i).ok_or(Error::Truncated)? as f64;
                i += 1;
                Some((b0 as f64 - 247.0) * 256.0 + b1 + 108.0)
            }
            251..=254 => {
                let b1 = *cs.get(i).ok_or(Error::Truncated)? as f64;
                i += 1;
                Some(-(b0 as f64 - 251.0) * 256.0 - b1 - 108.0)
            }
            255 => {
                let b = cs.get(i..i + 4).ok_or(Error::Truncated)?;
                i += 4;
                Some(i32::from_be_bytes([b[0], b[1], b[2], b[3]]) as f64)
            }
            _ => None,
        };
        if let Some(v) = value {
            if m.stack.len() >= MAX_STACK {
                return Err(Error::Limit("Type 1 stack"));
            }
            m.stack.push(v);
            continue;
        }
        match b0 {
            1 | 3 => m.stack.clear(), // hstem, vstem
            4 => {
                let [d] = m.args()?;
                m.move_to(0.0, d);
            }
            5 => {
                let [dx, dy] = m.args()?;
                m.line_to(dx, dy);
            }
            6 => {
                let [d] = m.args()?;
                m.line_to(d, 0.0);
            }
            7 => {
                let [d] = m.args()?;
                m.line_to(0.0, d);
            }
            8 => {
                let d = m.args::<6>()?;
                m.curve(d);
            }
            9 => {
                m.close();
                m.stack.clear();
            }
            10 => {
                let n = m.pop()?;
                let body = (n >= 0.0).then(|| font.subrs.get(n as usize)).flatten().ok_or(Error::Malformed("Type 1 subroutine number"))?;
                exec(font, body, m, depth + 1)?;
                if m.ended {
                    return Ok(());
                }
            }
            11 => return Ok(()),
            13 => {
                let [sbx, wx] = m.args()?;
                m.width = wx;
                m.x = sbx;
                m.y = 0.0;
            }
            14 => {
                m.close();
                m.ended = true;
                return Ok(());
            }
            21 => {
                let [dx, dy] = m.args()?;
                m.move_to(dx, dy);
            }
            22 => {
                let [d] = m.args()?;
                m.move_to(d, 0.0);
            }
            30 => {
                let [dy1, dx2, dy2, dx3] = m.args()?;
                m.curve([0.0, dy1, dx2, dy2, dx3, 0.0]);
            }
            31 => {
                let [dx1, dx2, dy2, dy3] = m.args()?;
                m.curve([dx1, 0.0, dx2, dy2, 0.0, dy3]);
            }
            12 => {
                let b1 = *cs.get(i).ok_or(Error::Truncated)?;
                i += 1;
                match b1 {
                    0..=2 => m.stack.clear(), // dotsection, vstem3, hstem3
                    6 => {
                        let [asb, adx, ady, bchar, achar] = m.args()?;
                        seac(font, m, asb, adx, ady, bchar, achar, depth)?;
                        m.ended = true;
                        return Ok(());
                    }
                    7 => {
                        let [sbx, sby, wx, _wy] = m.args()?;
                                m.width = wx;
                        m.x = sbx;
                        m.y = sby;
                    }
                    12 => {
                        let b = m.pop()?;
                        let a = m.pop()?;
                        m.stack.push(if b == 0.0 { 0.0 } else { a / b });
                    }
                    16 => other_subr(m)?,
                    17 => {
                        // pop: a value an other-subroutine left on the PostScript stack.
                        let v = m.ps.pop().unwrap_or(0.0);
                        if m.stack.len() >= MAX_STACK {
                            return Err(Error::Limit("Type 1 stack"));
                        }
                        m.stack.push(v);
                    }
                    33 => {
                        let [x, y] = m.args()?;
                        m.x = x;
                        m.y = y;
                    }
                    _ => return Err(Error::Malformed("Type 1 escaped operator")),
                }
            }
            _ => return Err(Error::Malformed("Type 1 operator")),
        }
    }
    Ok(())
}

/// `callothersubr`: 0 ends flex (draws its two curves; the end point goes back for `pop pop
/// setcurrentpoint`), 1 starts it, 2 adds a point, 3 is hint replacement (its subroutine number
/// comes back through `pop`); any other returns its arguments.
fn other_subr(m: &mut Machine) -> Result<()> {
    let number = m.pop()?;
    let n = m.pop()?;
    if n < 0.0 || n as usize > m.stack.len() {
        return Err(Error::Malformed("callothersubr arguments"));
    }
    let args: Vec<f64> = m.stack.split_off(m.stack.len() - n as usize);
    match number as i32 {
        1 => m.flex = Some(Vec::with_capacity(7)),
        2 => {}
        0 => {
            let points = m.flex.take().unwrap_or_default();
            if points.len() < 7 || args.len() < 3 {
                return Err(Error::Malformed("flex"));
            }
            // Point 0 is the reference point; 1–3 and 4–6 are the two curves.
            m.curve_abs(points[1], points[2], points[3]);
            m.curve_abs(points[4], points[5], points[6]);
            m.ps.clear();
            m.ps.push(args[2]);
            m.ps.push(args[1]);
        }
        _ => {
            m.ps.clear();
            m.ps.extend(args.iter().rev());
        }
    }
    Ok(())
}

/// `seac`: the base character's glyph, then the accent's moved by (adx − asb, ady); both are
/// Standard Encoding codes.
#[allow(clippy::too_many_arguments)]
fn seac(font: &Type1, m: &mut Machine, asb: f64, adx: f64, ady: f64, bchar: f64, achar: f64, depth: usize) -> Result<()> {
    let glyph_for = |code: f64| -> Result<&[u8]> {
        let sid = *STANDARD_ENCODING.get(code as usize).ok_or(Error::Malformed("seac code"))?;
        if sid == 0 || code < 0.0 {
            return Err(Error::Malformed("seac code"));
        }
        let name = STANDARD_STRINGS[sid as usize];
        let g = font.glyph_by_name(name).ok_or(Error::Malformed("seac glyph missing"))?;
        Ok(&font.glyphs[g as usize].1)
    };
    let (base, accent) = (glyph_for(bchar)?, glyph_for(achar)?);
    let width = m.width;
    for (cs, ox, oy) in [(base, 0.0, 0.0), (accent, adx - asb, ady)] {
        m.close();
        m.stack.clear();
        m.x = 0.0;
        m.y = 0.0;
        m.dx = ox;
        m.dy = oy;
        m.ended = false;
        exec(font, cs, m, depth + 1)?;
    }
    m.dx = 0.0;
    m.dy = 0.0;
    m.width = width;
    Ok(())
}
