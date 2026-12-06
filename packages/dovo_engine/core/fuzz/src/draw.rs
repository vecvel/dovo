//! The vector drawing targets (`../draw`). Inputs are structured (see [`crate::kernels::Input`]:
//! past the end every read is zero).
//!
//! - `draw_path`: a path of any verbs (huge, tiny, degenerate and non-finite coordinates
//!   included), a transform (singular ones included) and a stroke (any width, caps, joins, miter
//!   limit and dash pattern), stroked for a page as the canvas strokes. Flattening, stroking and
//!   filling must not panic; the outline of a finite path under a finite transform must be finite; coverage must stay within 0..1 and be
//!   the same filled whole and in bands.
//! - `draw_canvas`: a series of canvas operations (fills, strokes, nested clips, transparency
//!   groups, soft masks, solid and gradient paints, every blend mode), drawn on the whole page and
//!   again band by band. Every pixel must be finite and premultiplied (colour at most alpha, alpha
//!   0..1), and each band must equal the same rows of the whole page.

use dovo_base::pixels::Limits;
use dovo_draw::raster::{Rasterizer, Window};
use dovo_draw::{Blend, Canvas, Cap, ColorRamp, Dash, FillRule, Group, Join, LinearGradient, MaskKind, Path, Point, RadialGradient, Shader, Solid, Stroke, Style, Transform};

use crate::kernels::Input;

/// The drawing targets; `gen-targets.sh` writes one fuzz target per entry.
pub const DRAW_TARGETS: &[&str] = &["draw_path", "draw_canvas"];

/// Largest page side; small so that every input stays quick.
const SIDE: i64 = 48;
/// Operations per canvas input.
const OPS: usize = 24;
const LIMITS: Limits = Limits { max_width: 4096, max_height: 4096, max_pixels: 1 << 20, max_bytes: 16 << 20 };

/// Runs one input of drawing target `name`.
pub fn fuzz_draw(name: &str, data: &[u8]) {
    match name {
        "draw_path" => fuzz_path(data),
        "draw_canvas" => fuzz_canvas(data),
        _ => panic!("unknown draw target {name}"),
    }
}

/// A coordinate: mostly on and around the page, sometimes far off, tiny or not finite.
fn coord(input: &mut Input) -> f64 {
    match input.u8() % 32 {
        0 => input.pick(&[f64::NAN, f64::INFINITY, -f64::INFINITY, 1e300, -1e300, 1e-300]),
        1 => input.edgy(-1 << 40, 1 << 40) as f64,
        2 => input.range(-1000, 1000) as f64 / 1e6,
        _ => input.range(-4 * SIDE, 8 * SIDE) as f64 / 4.0,
    }
}

fn path(input: &mut Input) -> Path {
    let mut p = Path::new();
    for _ in 0..input.range(1, 12) {
        let kind = input.u8() % 16;
        let mut c = || coord(input);
        match kind {
            0 | 1 => p.move_to(c(), c()),
            2..=5 => p.line_to(c(), c()),
            6 | 7 => p.quad_to(c(), c(), c(), c()),
            8..=10 => p.cubic_to(c(), c(), c(), c(), c(), c()),
            11 => p.arc(c(), c(), c().abs(), c().abs(), c() / 8.0, c() / 8.0),
            12 => p.close(),
            13 => p.extend(&Path::rect(c(), c(), c(), c())),
            14 => p.extend(&Path::rounded_rect(c(), c(), c().abs(), c().abs(), c().abs())),
            _ => p.extend(&Path::ellipse(c(), c(), c().abs(), c().abs())),
        };
    }
    if input.one_in(8) { p.reversed() } else { p }
}

fn transform(input: &mut Input) -> Transform {
    match input.u8() % 8 {
        0..=2 => Transform::IDENTITY,
        3 => Transform::translate(coord(input), coord(input)),
        4 => Transform::scale(input.range(-64, 64) as f64 / 16.0, input.range(-64, 64) as f64 / 16.0),
        5 => Transform::rotate(input.range(-628, 628) as f64 / 100.0).then(&Transform::translate(coord(input), coord(input))),
        _ => {
            let mut v = || input.range(-256, 256) as f64 / 64.0;
            Transform::new(v(), v(), v(), v(), coord(input), coord(input))
        }
    }
}

fn stroke(input: &mut Input) -> Stroke {
    let width = match input.u8() % 8 {
        0 => 0.0,
        1 => input.pick(&[f64::NAN, -1.0, 1e9, 1e-9]),
        _ => input.range(0, 160) as f64 / 8.0,
    };
    let dash = input.one_in(3).then(|| {
        let n = input.range(0, 6) as usize;
        let array = (0..n).map(|_| if input.one_in(16) { -1.0 } else { input.range(0, 200) as f64 / 8.0 }).collect();
        Dash { array, phase: input.range(-400, 400) as f64 / 8.0 }
    });
    Stroke {
        width,
        cap: input.pick(&[Cap::Butt, Cap::Round, Cap::Square]),
        join: input.pick(&[Join::Miter, Join::Round, Join::Bevel]),
        miter_limit: input.range(-4, 400) as f64 / 8.0,
        dash,
    }
}

fn rule(input: &mut Input) -> FillRule {
    input.pick(&[FillRule::NonZero, FillRule::EvenOdd])
}

fn fuzz_path(data: &[u8]) {
    let mut input = Input::new(data);
    let p = path(&mut input);
    let t = transform(&mut input);
    let s = stroke(&mut input);
    let rule = rule(&mut input);
    let tolerance = input.pick(&[dovo_draw::path::TOLERANCE, 0.25, 1e-3]);
    let (w, h) = (input.range(1, SIDE) as usize, input.range(1, SIDE) as usize);

    let outline = s.outline_within(&p, &t, tolerance, Some([0.0, 0.0, w as f64, h as f64]));
    let finite = p.is_finite() && t.is_finite();
    assert!(!finite || outline.is_finite(), "a finite path stroked to a non-finite outline");
    let _ = p.fill(rule, w, h, &LIMITS);

    for shape in [p.flatten(&t, tolerance), outline.flatten(&Transform::IDENTITY, tolerance)] {
        if !finite {
            continue;
        }
        let mut r = Rasterizer::default();
        let mut whole = Vec::new();
        let Ok(Some(win)) = r.fill(&shape, rule, Window::new(0, 0, w, h), Some(&LIMITS), &mut whole) else { continue };
        assert!(whole.iter().all(|v| (0.0..=1.0).contains(v)), "coverage outside 0..1: {:?}", whole.iter().find(|v| !(0.0..=1.0).contains(*v)));
        let split = input.range(1, h as i64) as usize;
        let mut band = Vec::new();
        for (top, bottom) in [(0, split), (split, h)] {
            let Ok(Some(b)) = r.fill(&shape, rule, Window::new(0, top, w, bottom), Some(&LIMITS), &mut band) else { continue };
            for y in b.y0..b.y1 {
                for x in b.x0..b.x1 {
                    let got = band[(y - b.y0) * b.width() + x - b.x0];
                    let want = whole[(y - win.y0) * win.width() + x - win.x0];
                    assert_eq!(got, want, "band coverage differs at ({x}, {y})");
                }
            }
        }
    }
}

fn colour(input: &mut Input) -> [f32; 4] {
    let mut c = || input.range(0, 255) as f32 / 255.0;
    [c(), c(), c(), c()]
}

fn ramp(input: &mut Input) -> ColorRamp {
    let n = input.range(1, 4) as usize;
    let stops: Vec<_> = (0..n).map(|_| (input.range(-8, 72) as f64 / 64.0, colour(input))).collect();
    ColorRamp::from_stops(&stops).unwrap_or_else(|| ColorRamp::from_fn(2, |_| [0.0; 4]))
}

fn shader(input: &mut Input) -> Box<dyn Shader> {
    let extend = [input.bool(), input.bool()];
    let pt = |input: &mut Input| Point::new(coord(input), coord(input));
    match input.u8() % 4 {
        0 => {
            let (a, b, r) = (pt(input), pt(input), ramp(input));
            let t = transform(input);
            LinearGradient::new(a, b, r, extend, &t).map_or_else(|| Box::new(Solid([0.0; 4])) as Box<dyn Shader>, |g| Box::new(g))
        }
        1 => {
            let (a, ra, b, rb, r) = (pt(input), coord(input).abs(), pt(input), coord(input).abs(), ramp(input));
            let t = transform(input);
            RadialGradient::new(a, ra, b, rb, r, extend, &t).map_or_else(|| Box::new(Solid([0.0; 4])) as Box<dyn Shader>, |g| Box::new(g))
        }
        _ => Box::new(Solid::rgba(colour(input))),
    }
}

fn style(input: &mut Input) -> Style {
    Style { blend: input.pick(&Blend::ALL), opacity: input.range(0, 16) as f32 / 16.0, soft_mask: None }
}

/// One canvas operation, decided once and replayed on every band.
enum Op {
    Fill(Path, Transform, FillRule, Box<dyn Shader>, Style),
    Stroke(Path, Transform, Stroke, Box<dyn Shader>, Style),
    PushClip(Path, Transform, FillRule),
    PopClip,
    PushGroup(Group),
    PopGroup,
    BeginMask,
    /// Ends the soft mask and fills the next shape through it.
    EndMask(MaskKind, bool, Path, Box<dyn Shader>),
}

fn draw(c: &mut Canvas, ops: &[Op]) {
    for op in ops {
        match op {
            Op::Fill(p, t, r, s, st) => c.fill(p, t, *r, s.as_ref(), st),
            Op::Stroke(p, t, k, s, st) => c.stroke(p, t, k, s.as_ref(), st),
            Op::PushClip(p, t, r) => c.push_clip(p, t, *r),
            Op::PopClip => c.pop_clip(),
            Op::PushGroup(g) => c.push_group(g.clone()),
            Op::PopGroup => c.pop_group(),
            Op::BeginMask => c.begin_soft_mask(),
            Op::EndMask(kind, transfer, p, s) => {
                let invert = |v: f32| 1.0 - v;
                let m = c.end_soft_mask(*kind, transfer.then_some(&invert as &dyn Fn(f32) -> f32));
                c.fill(p, &Transform::IDENTITY, FillRule::NonZero, s.as_ref(), &Style { soft_mask: Some(m), ..Style::default() });
            }
        }
    }
}

fn fuzz_canvas(data: &[u8]) {
    let mut input = Input::new(data);
    let (w, h) = (input.range(1, SIDE) as usize, input.range(1, SIDE) as usize);
    let backdrop = if input.bool() { [0.0; 4] } else { dovo_draw::paint::premultiply(colour(&mut input)) };
    let mut ops = Vec::new();
    let mut masks = 0;
    for _ in 0..OPS {
        if input.done() {
            break;
        }
        ops.push(match input.u8() % 10 {
            0..=2 => Op::Fill(path(&mut input), transform(&mut input), rule(&mut input), shader(&mut input), style(&mut input)),
            3 | 4 => Op::Stroke(path(&mut input), transform(&mut input), stroke(&mut input), shader(&mut input), style(&mut input)),
            5 => Op::PushClip(path(&mut input), transform(&mut input), rule(&mut input)),
            6 => Op::PopClip,
            7 => Op::PushGroup(Group { isolated: input.bool(), knockout: input.bool(), style: style(&mut input) }),
            8 => Op::PopGroup,
            _ if masks == 0 => {
                masks += 1;
                Op::BeginMask
            }
            _ => {
                masks -= 1;
                let kind = if input.bool() { MaskKind::Alpha } else { MaskKind::Luminosity([colour(&mut input)[0]; 3]) };
                Op::EndMask(kind, input.bool(), path(&mut input), shader(&mut input))
            }
        });
    }
    if masks > 0 {
        ops.push(Op::EndMask(MaskKind::Alpha, false, Path::rect(0.0, 0.0, w as f64, h as f64), Box::new(Solid([1.0; 4]))));
    }

    let mut whole = Canvas::new(w, 0, h);
    whole.clear(backdrop);
    draw(&mut whole, &ops);
    for p in whole.pixels() {
        assert!(p.iter().all(|v| v.is_finite()), "pixel not finite: {p:?}");
        assert!((0.0..=1.0 + 1e-4).contains(&p[3]), "alpha outside 0..1: {p:?}");
        assert!(p[..3].iter().all(|&v| v >= -1e-4 && v <= p[3] + 1e-4), "not premultiplied: {p:?}");
    }
    let rows = input.range(1, h as i64) as usize;
    let mut band = Canvas::new(w, 0, 1);
    for top in (0..h).step_by(rows) {
        let n = rows.min(h - top);
        band.reset(top, n);
        band.clear(backdrop);
        draw(&mut band, &ops);
        assert_eq!(band.pixels(), &whole.pixels()[top * w..(top + n) * w], "band at row {top} differs");
    }
}
