//! The drawing engine from the command line, for the oracle and for timing
//! (`tool/draw/oracle.py`):
//!
//!     drawtool render <scene.txt> <out.pam> [tolerance]   the scene's coverage (black on
//!                                             transparent) as RGBA PAM, curves flattened within
//!                                             `tolerance` device pixels (default the canvas's)
//!     drawtool bench [rows]                   a busy vector page, drawn whole and in bands of rows
//!
//! A scene is one command a line (`#` starts a comment):
//!
//!     size W H                 the page, first
//!     ctm a b c d e f          the transform for what follows (PDF order)
//!     m x y | l x y | q cx cy x y | c c1x c1y c2x c2y x y | z    path construction
//!     fill nonzero|evenodd     fill the path, then start a new one
//!     stroke width cap join miter-limit [phase dash...]   caps butt|round|square, joins
//!                              miter|round|bevel; a dash array after the phase
//!     clip nonzero|evenodd     clip to the path (nested), then start a new one
//!     unclip                   drop the last clip

use std::time::Instant;

use dovo_draw::{Canvas, Cap, Dash, FillRule, Join, Path, Solid, Stroke, Style, Transform};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("render") if args.len() == 4 || args.len() == 5 => render(&args[2], &args[3], args.get(4).map(|t| t.parse().expect("tolerance"))),
        Some("bench") => bench(args.get(2).map_or(0, |r| r.parse().expect("rows"))),
        _ => {
            eprintln!("usage: drawtool render <scene.txt> <out.pam> [tolerance] | drawtool bench [rows]");
            std::process::exit(2);
        }
    }
}

fn rule(word: &str) -> FillRule {
    match word {
        "evenodd" => FillRule::EvenOdd,
        _ => FillRule::NonZero,
    }
}

fn render(scene: &str, out: &str, tolerance: Option<f64>) {
    let text = std::fs::read_to_string(scene).expect("scene");
    let mut canvas: Option<Canvas> = None;
    let mut t = Transform::IDENTITY;
    let mut path = Path::new();
    let black = Solid([0.0, 0.0, 0.0, 1.0]);
    for line in text.lines() {
        let line = line.split('#').next().unwrap_or("").trim();
        let mut words = line.split_whitespace();
        let Some(op) = words.next() else { continue };
        let rest: Vec<&str> = words.collect();
        let n: Vec<f64> = rest.iter().filter_map(|w| w.parse().ok()).collect();
        match op {
            "size" => {
                let mut c = Canvas::new(n[0] as usize, 0, n[1] as usize);
                if let Some(t) = tolerance {
                    c.set_tolerance(t);
                }
                canvas = Some(c);
            }
            "ctm" => t = Transform::new(n[0], n[1], n[2], n[3], n[4], n[5]),
            "m" => _ = path.move_to(n[0], n[1]),
            "l" => _ = path.line_to(n[0], n[1]),
            "q" => _ = path.quad_to(n[0], n[1], n[2], n[3]),
            "c" => _ = path.cubic_to(n[0], n[1], n[2], n[3], n[4], n[5]),
            "z" => _ = path.close(),
            "fill" => {
                canvas.as_mut().expect("size first").fill(&path, &t, rule(rest[0]), &black, &Style::default());
                path = Path::new();
            }
            "stroke" => {
                let cap = match rest[1] {
                    "round" => Cap::Round,
                    "square" => Cap::Square,
                    _ => Cap::Butt,
                };
                let join = match rest[2] {
                    "round" => Join::Round,
                    "bevel" => Join::Bevel,
                    _ => Join::Miter,
                };
                // The numbers: width, miter limit, then the dash phase and array.
                let dash = (n.len() > 2).then(|| Dash { phase: n[2], array: n[3..].to_vec() });
                let s = Stroke { width: n[0], cap, join, miter_limit: n[1], dash };
                canvas.as_mut().unwrap().stroke(&path, &t, &s, &black, &Style::default());
                path = Path::new();
            }
            "clip" => {
                canvas.as_mut().expect("size first").push_clip(&path, &t, rule(rest[0]));
                path = Path::new();
            }
            "unclip" => canvas.as_mut().expect("size first").pop_clip(),
            _ => panic!("unknown command {op}"),
        }
    }
    let canvas = canvas.expect("size first");
    let (w, h) = (canvas.width(), canvas.rows());
    let mut rgba = vec![0; w * h * 4];
    canvas.to_rgba8(&mut rgba);
    let mut pam = format!("P7\nWIDTH {w}\nHEIGHT {h}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n").into_bytes();
    pam.extend_from_slice(&rgba);
    std::fs::write(out, pam).expect("write");
}

/// A small deterministic generator, so every run draws the same page.
struct Lcg(u64);

impl Lcg {
    fn next(&mut self) -> f64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (self.0 >> 11) as f64 / (1u64 << 53) as f64
    }
}

/// A busy page: an A4 page at 150 dpi with 4 000 filled shapes (curves, polygons, text-sized
/// glyph-like outlines), 3 000 strokes of every cap, join and dash, and 200 nested clips,
/// in solid colours with transparency.
fn bench(rows: usize) {
    let (w, h) = (1240usize, 1754usize);
    let mut g = Lcg(7);
    let mut ops: Vec<(u8, Path, Transform, Stroke, [f32; 4])> = Vec::new();
    for i in 0..7_200 {
        let (x, y) = (g.next() * w as f64, g.next() * h as f64);
        let s = 4.0 + g.next() * 60.0;
        let mut p = Path::new();
        p.move_to(x, y);
        for _ in 0..(3 + (g.next() * 6.0) as usize) {
            let (a, b) = (x + (g.next() - 0.5) * s, y + (g.next() - 0.5) * s);
            if g.next() < 0.5 {
                p.cubic_to(x + (g.next() - 0.5) * s, y + (g.next() - 0.5) * s, a + (g.next() - 0.5) * s, b, a, b);
            } else {
                p.line_to(a, b);
            }
        }
        p.close();
        let t = Transform::rotate(g.next() * 0.02);
        let colour = [g.next() as f32, g.next() as f32, g.next() as f32, 0.5 + 0.5 * g.next() as f32];
        let kind = if i % 36 == 35 { 2 } else if i % 12 < 5 { 1 } else { 0 };
        let stroke = Stroke {
            width: [0.0, 0.5, 1.0, 2.5, 6.0][i % 5],
            cap: [Cap::Butt, Cap::Round, Cap::Square][i % 3],
            join: [Join::Miter, Join::Round, Join::Bevel][(i / 3) % 3],
            miter_limit: 10.0,
            dash: (i % 7 == 0).then(|| Dash { array: vec![3.0, 2.0], phase: 1.0 }),
        };
        ops.push((kind, p, t, stroke, colour));
    }
    let draw = |c: &mut Canvas| {
        c.clear([1.0; 4]);
        let mut clips = 0;
        for (kind, p, t, s, colour) in &ops {
            let paint = Solid(dovo_draw::paint::premultiply(*colour));
            match kind {
                0 => c.fill(p, t, FillRule::NonZero, &paint, &Style::default()),
                1 => c.stroke(p, t, s, &paint, &Style::default()),
                _ => {
                    if clips == 4 {
                        for _ in 0..4 {
                            c.pop_clip();
                        }
                        clips = 0;
                    }
                    let b = p.bounds().unwrap_or([0.0; 4]);
                    c.push_clip(&Path::rect(b[0] - 200.0, b[1] - 300.0, 600.0, 700.0), t, FillRule::NonZero);
                    clips += 1;
                }
            }
        }
    };
    let (fills, strokes, clips) = ops.iter().fold((0, 0, 0), |n, o| match o.0 {
        0 => (n.0 + 1, n.1, n.2),
        1 => (n.0, n.1 + 1, n.2),
        _ => (n.0, n.1, n.2 + 1),
    });
    println!("page {w} x {h}: {fills} fills, {strokes} strokes, {clips} clips");
    let mut best = f64::MAX;
    for _ in 0..5 {
        let start = Instant::now();
        if rows == 0 {
            let mut c = Canvas::new(w, 0, h);
            draw(&mut c);
        } else {
            let mut c = Canvas::new(w, 0, rows);
            for top in (0..h).step_by(rows) {
                c.reset(top, rows.min(h - top));
                draw(&mut c);
            }
        }
        best = best.min(start.elapsed().as_secs_f64());
    }
    let how = if rows == 0 { "whole".to_string() } else { format!("bands of {rows} rows") };
    println!("{how}: best of 5 {:.1} ms", best * 1e3);
}
