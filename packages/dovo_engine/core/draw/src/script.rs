//! Scenes as text, for the oracle and the speed bench (`tool/draw`): parsed once, then drawn onto
//! any band. CoreGraphics draws the same text (`apple/Bench/DrawScene.swift`), so both engines get
//! the same work. Built with the `script` feature only; never part of the app.
//!
//! One command a line (`#` starts a comment). Coordinates are the page's, y down.
//!
//! ```text
//! size W H                  the page, first
//! clear r g b a             set every pixel to a colour (straight, 0..1), whatever the clips
//! ctm a b c d e f           the transform for the paths that follow (PDF order)
//! m x y | l x y | q cx cy x y | c c1x c1y c2x c2y x y | z    path construction
//! fill nonzero|evenodd      fill the path with the paint, then start a new one
//! stroke width cap join miter-limit [phase dash...]   caps butt|round|square, joins
//!                           miter|round|bevel; width 0 is a hairline one device pixel wide
//! clip nonzero|evenodd      clip to the path (nested), then start a new one
//! unclip                    drop the last clip
//! rgba r g b a              paint a solid colour (straight, 0..1; the default is opaque black)
//! linear x0 y0 x1 y1 r g b a r g b a           paint a two-colour gradient, padded
//! radial x0 y0 r0 x1 y1 r1 r g b a r g b a     the same between two circles
//! picture x y w h           paint the bench picture (see `picture`) in that rectangle
//! alpha a                   the constant opacity of what is drawn next
//! blend Mode                the blend mode of what is drawn next (PDF's names)
//! group isolated knockout opacity   a transparency group (0 or 1 each), put down with the
//!                           blend mode in force; endgroup ends it
//! softmask x0 y0 x1 y1      a luminosity mask from black at (x0, y0) to white at (x1, y1) for
//!                           what is drawn next; nomask ends it
//! font file                 the font for the glyphs that follow (beside the scene)
//! glyph id size x y         a glyph of `size` pixels, its origin at (x, y), filled with the paint
//! ```

use crate::canvas::{Canvas, Group, MaskKind, SoftMask, Style, render_rgba8};
use crate::geom::{Point, Transform};
use crate::paint::{ColorRamp, ImageShader, LinearGradient, RadialGradient, Sampler, Shader, Solid, premultiply};
use crate::path::Path;
use crate::raster::FillRule;
use crate::stroke::{Cap, Dash, Join, Stroke};
use crate::Blend;

/// What fills and strokes are painted with.
#[derive(Clone, Debug)]
enum Paint {
    Solid([f32; 4]),
    Linear(Point, Point, [[f32; 4]; 2]),
    Radial(Point, f64, Point, f64, [[f32; 4]; 2]),
    Picture([f64; 4]),
}

#[derive(Clone, Debug)]
struct Look {
    paint: Paint,
    opacity: f32,
    blend: Blend,
    /// The mask's gradient, black to white.
    mask: Option<(Point, Point)>,
}

enum Op {
    Clear([f32; 4]),
    Fill(Path, Transform, FillRule, Look),
    Stroke(Path, Transform, Stroke, Look),
    Clip(Path, Transform, FillRule),
    Unclip,
    Group(Group),
    EndGroup,
}

/// A scene parsed once.
pub struct Script {
    pub width: usize,
    pub height: usize,
    ops: Vec<Op>,
}

/// The bench picture: 256 × 256 opaque pixels, red along x, green along y, blue their bits'
/// difference.
pub fn picture(x: usize, y: usize) -> [u8; 4] {
    [x as u8, y as u8, (x ^ y) as u8, 255]
}

struct Picture;

impl Sampler for Picture {
    fn sample(&self, u: f64, v: f64) -> [f32; 4] {
        // Nearest pixel; nothing outside the picture.
        if !(0.0..256.0).contains(&u) || !(0.0..256.0).contains(&v) {
            return [0.0; 4];
        }
        picture(u as usize, v as usize).map(|c| c as f32 / 255.0)
    }
}

impl Script {
    /// Parses `text`; `glyph(file, id)` gives a glyph's outline in ems (y up), None when it has
    /// none.
    pub fn parse(text: &str, glyph: &mut dyn FnMut(&str, u16) -> Option<Path>) -> Result<Script, String> {
        let mut size = None;
        let mut ops = Vec::new();
        let mut t = Transform::IDENTITY;
        let mut path = Path::new();
        let mut look = Look { paint: Paint::Solid([0.0, 0.0, 0.0, 1.0]), opacity: 1.0, blend: Blend::Normal, mask: None };
        let mut font = String::new();
        for (number, line) in text.lines().enumerate() {
            let line = line.split('#').next().unwrap_or("").trim();
            let mut words = line.split_whitespace();
            let Some(op) = words.next() else { continue };
            let rest: Vec<&str> = words.collect();
            let n: Vec<f64> = rest.iter().filter_map(|w| w.parse().ok()).collect();
            let bad = || format!("line {}: {line}", number + 1);
            // Exactly `k` numbers and nothing else.
            let need = |k: usize| if n.len() == k && rest.len() == k { Ok(()) } else { Err(bad()) };
            let colour = |i: usize| [n[i] as f32, n[i + 1] as f32, n[i + 2] as f32, n[i + 3] as f32];
            let rule = || match rest[..] {
                ["nonzero"] => Ok(FillRule::NonZero),
                ["evenodd"] => Ok(FillRule::EvenOdd),
                _ => Err(bad()),
            };
            match op {
                "size" => {
                    need(2)?;
                    size = Some((n[0] as usize, n[1] as usize));
                }
                "clear" => {
                    need(4)?;
                    ops.push(Op::Clear(premultiply(colour(0))));
                }
                "ctm" => {
                    need(6)?;
                    t = Transform::new(n[0], n[1], n[2], n[3], n[4], n[5]);
                }
                "m" => _ = need(2).map(|_| path.move_to(n[0], n[1]))?,
                "l" => _ = need(2).map(|_| path.line_to(n[0], n[1]))?,
                "q" => _ = need(4).map(|_| path.quad_to(n[0], n[1], n[2], n[3]))?,
                "c" => _ = need(6).map(|_| path.cubic_to(n[0], n[1], n[2], n[3], n[4], n[5]))?,
                "z" => _ = need(0).map(|_| path.close())?,
                "fill" => ops.push(Op::Fill(std::mem::take(&mut path), t, rule()?, look.clone())),
                "stroke" => {
                    if n.len() < 2 || n.len() + 2 != rest.len() {
                        return Err(bad());
                    }
                    let cap = match rest[1] {
                        "butt" => Cap::Butt,
                        "round" => Cap::Round,
                        "square" => Cap::Square,
                        _ => return Err(bad()),
                    };
                    let join = match rest[2] {
                        "miter" => Join::Miter,
                        "round" => Join::Round,
                        "bevel" => Join::Bevel,
                        _ => return Err(bad()),
                    };
                    // The numbers: width, miter limit, then the dash phase and array.
                    let dash = (n.len() > 2).then(|| Dash { phase: n[2], array: n[3..].to_vec() });
                    let stroke = Stroke { width: n[0], cap, join, miter_limit: n[1], dash };
                    ops.push(Op::Stroke(std::mem::take(&mut path), t, stroke, look.clone()));
                }
                "clip" => ops.push(Op::Clip(std::mem::take(&mut path), t, rule()?)),
                "unclip" => need(0).map(|_| ops.push(Op::Unclip))?,
                "rgba" => {
                    need(4)?;
                    look.paint = Paint::Solid(colour(0));
                }
                "linear" => {
                    need(12)?;
                    look.paint = Paint::Linear(Point::new(n[0], n[1]), Point::new(n[2], n[3]), [colour(4), colour(8)]);
                }
                "radial" => {
                    need(14)?;
                    look.paint = Paint::Radial(Point::new(n[0], n[1]), n[2], Point::new(n[3], n[4]), n[5], [colour(6), colour(10)]);
                }
                "picture" => {
                    need(4)?;
                    look.paint = Paint::Picture([n[0], n[1], n[2], n[3]]);
                }
                "alpha" => {
                    need(1)?;
                    look.opacity = n[0] as f32;
                }
                "blend" => {
                    let [name] = rest[..] else { return Err(bad()) };
                    look.blend = *Blend::ALL.iter().find(|b| format!("{b:?}") == name).ok_or_else(bad)?;
                }
                "group" => {
                    need(3)?;
                    let style = Style { blend: look.blend, opacity: n[2] as f32, soft_mask: None };
                    ops.push(Op::Group(Group { isolated: n[0] != 0.0, knockout: n[1] != 0.0, style }));
                }
                "endgroup" => need(0).map(|_| ops.push(Op::EndGroup))?,
                "softmask" => {
                    need(4)?;
                    look.mask = Some((Point::new(n[0], n[1]), Point::new(n[2], n[3])));
                }
                "nomask" => need(0).map(|_| look.mask = None)?,
                "font" => {
                    let [file] = rest[..] else { return Err(bad()) };
                    font = file.to_string();
                }
                "glyph" => {
                    need(4)?;
                    if let Some(outline) = glyph(&font, n[0] as u16) {
                        let at = Transform::new(n[1], 0.0, 0.0, -n[1], n[2], n[3]);
                        ops.push(Op::Fill(outline.transformed(&at), Transform::IDENTITY, FillRule::NonZero, look.clone()));
                    }
                }
                _ => return Err(bad()),
            }
        }
        let (width, height) = size.ok_or("size first")?;
        Ok(Script { width, height, ops })
    }

    /// Draws the scene onto `canvas` (a band or the whole page).
    pub fn draw(&self, canvas: &mut Canvas) {
        let (w, h) = (self.width as f64, self.height as f64);
        for op in &self.ops {
            match op {
                Op::Clear(c) => canvas.clear(*c),
                Op::Fill(p, t, rule, look) => with_look(canvas, look, w, h, |c, paint, style| c.fill(p, t, *rule, paint, style)),
                Op::Stroke(p, t, s, look) => with_look(canvas, look, w, h, |c, paint, style| c.stroke(p, t, s, paint, style)),
                Op::Clip(p, t, rule) => canvas.push_clip(p, t, *rule),
                Op::Unclip => canvas.pop_clip(),
                Op::Group(g) => canvas.push_group(g.clone()),
                Op::EndGroup => canvas.pop_group(),
            }
        }
    }

    /// The page as 8-bit premultiplied RGBA, in bands of `rows` on `threads` threads.
    pub fn render_rgba8(&self, rows: usize, threads: usize, out: &mut [u8]) {
        render_rgba8(self.width, self.height, rows, threads, |c| self.draw(c), out);
    }
}

/// Draws one element with its look: the paint made for it, and its soft mask drawn first.
fn with_look(canvas: &mut Canvas, look: &Look, w: f64, h: f64, draw: impl FnOnce(&mut Canvas, &dyn Shader, &Style)) {
    let ramp = |c: &[[f32; 4]; 2]| ColorRamp::from_stops(&[(0.0, premultiply(c[0])), (1.0, premultiply(c[1]))]);
    let mask = look.mask.map(|(a, b)| soft_mask(canvas, a, b, w, h));
    let style = Style { blend: look.blend, opacity: look.opacity, soft_mask: mask };
    match &look.paint {
        Paint::Solid(c) => draw(canvas, &Solid::rgba(*c), &style),
        Paint::Linear(a, b, c) => match ramp(c).and_then(|r| LinearGradient::new(*a, *b, r, [true, true], &Transform::IDENTITY)) {
            Some(g) => draw(canvas, &g, &style),
            None => draw(canvas, &Solid([0.0; 4]), &style),
        },
        Paint::Radial(a, ra, b, rb, c) => match ramp(c).and_then(|r| RadialGradient::new(*a, *ra, *b, *rb, r, [true, true], &Transform::IDENTITY)) {
            Some(g) => draw(canvas, &g, &style),
            None => draw(canvas, &Solid([0.0; 4]), &style),
        },
        Paint::Picture([x, y, pw, ph]) => {
            let t = Transform::new(pw / 256.0, 0.0, 0.0, ph / 256.0, *x, *y);
            match ImageShader::new(&Picture, &t) {
                Some(s) => draw(canvas, &s, &style),
                None => draw(canvas, &Solid([0.0; 4]), &style),
            }
        }
    }
}

/// A luminosity mask over the page from black at `a` to white at `b`.
fn soft_mask(canvas: &mut Canvas, a: Point, b: Point, w: f64, h: f64) -> SoftMask {
    canvas.begin_soft_mask();
    if let Some(g) = ColorRamp::from_stops(&[(0.0, [0.0, 0.0, 0.0, 1.0]), (1.0, [1.0; 4])]).and_then(|r| LinearGradient::new(a, b, r, [true, true], &Transform::IDENTITY)) {
        canvas.fill(&Path::rect(0.0, 0.0, w, h), &Transform::IDENTITY, FillRule::NonZero, &g, &Style::default());
    }
    canvas.end_soft_mask(MaskKind::Luminosity([0.0; 3]), None)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SCENE: &str = "size 64 48
clear 1 1 1 1
ctm 1 0.1 -0.1 1 4 2
m 4 4
l 40 6
c 50 20 30 40 10 30
z
rgba 0.2 0.4 0.6 0.8
fill nonzero
ctm 1 0 0 1 0 0
linear 0 0 64 0 1 0 0 1 0 0 1 0.5
m 8 8
l 56 8
l 56 40
l 8 40
z
m 20 16
l 44 16
l 44 32
l 20 32
z
fill evenodd
radial 32 24 0 32 24 20 1 1 0 1 0 0 0 1
m 30 2
q 40 20 34 46
stroke 3 round round 4 1 4 2
picture 10 10 30 30
m 12 12
l 38 14
l 30 36
z
fill nonzero
alpha 0.5
blend Multiply
group 1 0 0.7
blend Normal
rgba 1 0 0 1
m 0 20
l 64 22
l 64 30
l 0 28
z
fill nonzero
endgroup
alpha 1
softmask 0 0 64 0
m 5 5
l 60 5
l 60 44
l 5 44
z
clip nonzero
rgba 0 0.5 0 1
m 2 2
l 62 46
stroke 0 butt miter 10
unclip
nomask
";

    fn page(rows: usize, threads: usize) -> Vec<u8> {
        let script = Script::parse(SCENE, &mut |_, _| None).unwrap();
        let mut out = vec![0; script.width * script.height * 4];
        if rows == 0 {
            let mut c = Canvas::new(script.width, 0, script.height);
            script.draw(&mut c);
            c.to_rgba8(&mut out);
        } else {
            script.render_rgba8(rows, threads, &mut out);
        }
        out
    }

    #[test]
    fn bands_and_threads_give_the_whole_page() {
        let whole = page(0, 0);
        assert!(whole.chunks(4).any(|p| p != [255, 255, 255, 255]));
        for (rows, threads) in [(1, 1), (7, 1), (16, 3), (48, 2)] {
            assert!(page(rows, threads) == whole, "bands of {rows} on {threads} threads");
        }
    }

    #[test]
    fn bad_lines_are_errors() {
        assert!(Script::parse("m 1 1", &mut |_, _| None).is_err());
        assert!(Script::parse("size 4 4\nl 1", &mut |_, _| None).is_err());
        assert!(Script::parse("size 4 4\nblend Nothing", &mut |_, _| None).is_err());
        assert!(Script::parse("size 4 4\nwobble", &mut |_, _| None).is_err());
        assert!(Script::parse("size 4 4\nm 1 1 l 2 2", &mut |_, _| None).is_err());
        assert!(Script::parse("size 4 4\nfill", &mut |_, _| None).is_err());
        assert!(Script::parse("size 4 4\nstroke 1 butt miter", &mut |_, _| None).is_err());
        assert!(Script::parse("size 4 4\nm 1 1\nl 3 1\nl 1 3\nz\nfill evenodd\nstroke 1 butt miter 4 0 1 1", &mut |_, _| None).is_ok());
    }
}
