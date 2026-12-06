//! The drawing engine from the command line, for the oracle and for timing
//! (`tool/draw/oracle.py`):
//!
//!     drawtool render <scene.txt> <out.pam> [tolerance]   the scene's coverage (black on
//!                                             transparent) as RGBA PAM, curves flattened within
//!                                             `tolerance` device pixels (default the canvas's)
//!     drawtool time <scene.txt> [rounds]      microseconds the scene takes (drawn, then made 8-bit),
//!                                             the best of 5 runs of `rounds` (default 2 000)
//!     drawtool bench [rows] [rounds] [threads]   a busy vector page made 8-bit: drawn whole, in
//!                                             bands of `rows`, or in bands on `threads` threads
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

use dovo_draw::{Canvas, Cap, Dash, FillRule, Join, Path, Solid, Stroke, Style, Transform, render_rgba8};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("render") if args.len() == 4 || args.len() == 5 => render(&args[2], &args[3], args.get(4).map(|t| t.parse().expect("tolerance"))),
        Some("bench") => bench(
            args.get(2).map_or(0, |r| r.parse().expect("rows")),
            args.get(3).map_or(5, |r| r.parse().expect("rounds")),
            args.get(4).map_or(0, |r| r.parse().expect("threads")),
        ),
        Some("time") if args.len() == 3 || args.len() == 4 => time(&args[2], args.get(3).map_or(2000, |r| r.parse().expect("rounds"))),
        _ => {
            eprintln!("usage: drawtool render <scene.txt> <out.pam> [tolerance] | drawtool time <scene.txt> [rounds] | drawtool bench [rows] [rounds] [threads]");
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

/// A scene's drawing, parsed once.
enum Op {
    Fill(Path, Transform, FillRule),
    Stroke(Path, Transform, Stroke),
    Clip(Path, Transform, FillRule),
    Unclip,
}

/// A scene: its page size and drawing.
fn parse(scene: &str) -> (usize, usize, Vec<Op>) {
    let text = std::fs::read_to_string(scene).expect("scene");
    let mut size = None;
    let mut ops = Vec::new();
    let mut t = Transform::IDENTITY;
    let mut path = Path::new();
    for line in text.lines() {
        let line = line.split('#').next().unwrap_or("").trim();
        let mut words = line.split_whitespace();
        let Some(op) = words.next() else { continue };
        let rest: Vec<&str> = words.collect();
        let n: Vec<f64> = rest.iter().filter_map(|w| w.parse().ok()).collect();
        match op {
            "size" => size = Some((n[0] as usize, n[1] as usize)),
            "ctm" => t = Transform::new(n[0], n[1], n[2], n[3], n[4], n[5]),
            "m" => _ = path.move_to(n[0], n[1]),
            "l" => _ = path.line_to(n[0], n[1]),
            "q" => _ = path.quad_to(n[0], n[1], n[2], n[3]),
            "c" => _ = path.cubic_to(n[0], n[1], n[2], n[3], n[4], n[5]),
            "z" => _ = path.close(),
            "fill" => ops.push(Op::Fill(std::mem::take(&mut path), t, rule(rest[0]))),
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
                ops.push(Op::Stroke(std::mem::take(&mut path), t, Stroke { width: n[0], cap, join, miter_limit: n[1], dash }));
            }
            "clip" => ops.push(Op::Clip(std::mem::take(&mut path), t, rule(rest[0]))),
            "unclip" => ops.push(Op::Unclip),
            _ => panic!("unknown command {op}"),
        }
    }
    let (w, h) = size.expect("size first");
    (w, h, ops)
}

/// Draws a scene's ops in black onto a transparent canvas.
fn replay(canvas: &mut Canvas, ops: &[Op]) {
    let black = Solid([0.0, 0.0, 0.0, 1.0]);
    let style = Style::default();
    for op in ops {
        match op {
            Op::Fill(p, t, r) => canvas.fill(p, t, *r, &black, &style),
            Op::Stroke(p, t, s) => canvas.stroke(p, t, s, &black, &style),
            Op::Clip(p, t, r) => canvas.push_clip(p, t, *r),
            Op::Unclip => canvas.pop_clip(),
        }
    }
}

fn render(scene: &str, out: &str, tolerance: Option<f64>) {
    let (w, h, ops) = parse(scene);
    let mut canvas = Canvas::new(w, 0, h);
    if let Some(t) = tolerance {
        canvas.set_tolerance(t);
    }
    replay(&mut canvas, &ops);
    let mut rgba = vec![0; w * h * 4];
    canvas.to_rgba8(&mut rgba);
    let mut pam = format!("P7\nWIDTH {w}\nHEIGHT {h}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n").into_bytes();
    pam.extend_from_slice(&rgba);
    std::fs::write(out, pam).expect("write");
}

/// Microseconds a scene takes, drawn on a cleared canvas and turned into 8-bit RGBA, the best
/// of 5 rounds of `rounds` drawings.
fn time(scene: &str, rounds: usize) {
    let (w, h, ops) = parse(scene);
    let mut canvas = Canvas::new(w, 0, h);
    let mut rgba = vec![0; w * h * 4];
    let mut best = f64::MAX;
    for _ in 0..5 {
        let start = Instant::now();
        for _ in 0..rounds {
            canvas.reset(0, h);
            replay(&mut canvas, &ops);
            canvas.to_rgba8(&mut rgba);
        }
        best = best.min(start.elapsed().as_secs_f64() / rounds as f64);
    }
    println!("{:.2}", best * 1e6);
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
fn bench(rows: usize, rounds: usize, threads: usize) {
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
    // The page's bits, hashed (FNV-1a): the f32 pixels when bands are drawn in turn, and the
    // 8-bit page; bands and threads must give the whole page's.
    let (mut pixels, mut bytes) = (FNV, FNV);
    let mut rgba = vec![0u8; w * h * 4];
    for round in 0..rounds {
        let start = Instant::now();
        if threads > 0 {
            render_rgba8(w, h, rows.max(1), threads, draw, &mut rgba);
        } else {
            let band = if rows == 0 { h } else { rows };
            let mut c = Canvas::new(w, 0, band);
            for top in (0..h).step_by(band) {
                c.reset(top, band.min(h - top));
                draw(&mut c);
                c.to_rgba8(&mut rgba[top * w * 4..]);
                if round == 0 {
                    hash_into(&mut pixels, c.pixels().iter().flatten().flat_map(|v| v.to_bits().to_le_bytes()));
                }
            }
        }
        best = best.min(start.elapsed().as_secs_f64());
        if round == 0 {
            hash_into(&mut bytes, rgba.iter().copied());
        }
    }
    let how = match (rows, threads) {
        (0, 0) => "whole".to_string(),
        (_, 0) => format!("bands of {rows} rows"),
        _ => format!("bands of {} rows on {threads} threads", rows.max(1)),
    };
    let pixels = if threads > 0 { String::new() } else { format!(", pixels {pixels:016x}") };
    println!("{how}: best of {rounds} {:.1} ms{pixels}, bytes {bytes:016x}", best * 1e3);
}

/// FNV-1a's start.
const FNV: u64 = 0xcbf29ce484222325;

fn hash_into(hash: &mut u64, bytes: impl Iterator<Item = u8>) {
    for b in bytes {
        *hash = (*hash ^ b as u64).wrapping_mul(0x100000001b3);
    }
}
