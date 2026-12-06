//! The drawing engine from the command line, for the oracle and the speed bench
//! (`tool/draw/oracle.py`). Scenes are the text `dovo_draw::script` reads.
//!
//!     drawtool render <scene.txt> <out.pam> [tolerance]   the scene as RGBA PAM (the default
//!                                             paint is opaque black on a transparent page), curves
//!                                             flattened within `tolerance` device pixels
//!     drawtool time <scene.txt> [rounds]      microseconds the scene takes (drawn, then made 8-bit),
//!                                             the median of 5 runs of `rounds` (default 2 000)
//!     drawtool page <name|all> <dir> [font]   writes the bench pages (busy, text, lines, paint,
//!                                             transparency) into `dir`; the text page sets its
//!                                             glyphs in `font`, copied beside it as text.ttf
//!     drawtool bench <scene.txt> [threads] [repeats]   one JSON line: the first drawing's time,
//!                                             then `repeats` (default 3) timed drawings, whole on one
//!                                             thread (threads 0) or in bands of 64 rows on `threads`;
//!                                             the 8-bit page's hash, the allocations and peak heap of
//!                                             a warm drawing, and the stage times when built with
//!                                             `stage-times`

use std::alloc::{GlobalAlloc, Layout, System};
use std::collections::HashMap;
use std::fmt::Write as _;
use std::path::{Path as FsPath, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::Instant;

use dovo_draw::script::Script;
use dovo_draw::{Canvas, Path, Transform};

/// The allocator, counting: allocations, and the heap in use and its peak.
struct Counting;

static ALLOCATIONS: AtomicUsize = AtomicUsize::new(0);
static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOCATIONS.fetch_add(1, Relaxed);
        let live = LIVE.fetch_add(layout.size(), Relaxed) + layout.size();
        PEAK.fetch_max(live, Relaxed);
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size(), Relaxed);
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        ALLOCATIONS.fetch_add(1, Relaxed);
        if size >= layout.size() {
            let live = LIVE.fetch_add(size - layout.size(), Relaxed) + size - layout.size();
            PEAK.fetch_max(live, Relaxed);
        } else {
            LIVE.fetch_sub(layout.size() - size, Relaxed);
        }
        unsafe { System.realloc(ptr, layout, size) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let number = |i: usize, default: usize| args.get(i).map_or(default, |r| r.parse().expect("a number"));
    match args.get(1).map(String::as_str) {
        Some("render") if args.len() == 4 || args.len() == 5 => render(&args[2], &args[3], args.get(4).map(|t| t.parse().expect("tolerance"))),
        Some("time") if args.len() == 3 || args.len() == 4 => time(&args[2], number(3, 2000)),
        Some("page") if args.len() == 4 || args.len() == 5 => pages(&args[2], FsPath::new(&args[3]), args.get(4).map(PathBuf::from)),
        Some("bench") if (3..=5).contains(&args.len()) => bench(&args[2], number(3, 0), number(4, 3)),
        _ => {
            eprintln!(
                "usage: drawtool render <scene.txt> <out.pam> [tolerance] | drawtool time <scene.txt> [rounds] | \
                 drawtool page <name|all> <dir> [font] | drawtool bench <scene.txt> [threads] [repeats]"
            );
            std::process::exit(2);
        }
    }
}

/// Reads a scene, its glyphs from the fonts beside it.
fn load(scene: &str) -> Script {
    let text = std::fs::read_to_string(scene).expect("scene");
    let dir = FsPath::new(scene).parent().unwrap_or(FsPath::new(".")).to_path_buf();
    let mut fonts: HashMap<String, Vec<u8>> = HashMap::new();
    let mut glyph = |file: &str, id: u16| -> Option<Path> {
        let data = fonts.entry(file.to_string()).or_insert_with(|| std::fs::read(dir.join(file)).expect("font"));
        let font = dovo_font::Font::parse(data, 0).ok()?;
        let mut path = Path::new();
        font.outline(id, &[], &mut path).ok()?;
        let em = 1.0 / font.units_per_em() as f64;
        Some(path.transformed(&Transform::new(em, 0.0, 0.0, em, 0.0, 0.0)))
    };
    Script::parse(&text, &mut glyph).unwrap_or_else(|e| panic!("{scene}: {e}"))
}

fn render(scene: &str, out: &str, tolerance: Option<f64>) {
    let script = load(scene);
    let (w, h) = (script.width, script.height);
    let mut canvas = Canvas::new(w, 0, h);
    if let Some(t) = tolerance {
        canvas.set_tolerance(t);
    }
    script.draw(&mut canvas);
    let mut rgba = vec![0; w * h * 4];
    canvas.to_rgba8(&mut rgba);
    let mut pam = format!("P7\nWIDTH {w}\nHEIGHT {h}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n").into_bytes();
    pam.extend_from_slice(&rgba);
    std::fs::write(out, pam).expect("write");
}

/// The middle of a few numbers.
fn median(mut v: Vec<f64>) -> f64 {
    v.sort_by(f64::total_cmp);
    v[v.len() / 2]
}

/// Microseconds a scene takes, drawn on a cleared canvas and made 8-bit RGBA: the median of 5
/// runs of `rounds` drawings.
fn time(scene: &str, rounds: usize) {
    let script = load(scene);
    let (w, h) = (script.width, script.height);
    let mut canvas = Canvas::new(w, 0, h);
    let mut rgba = vec![0; w * h * 4];
    let runs = (0..5)
        .map(|_| {
            let start = Instant::now();
            for _ in 0..rounds {
                canvas.reset(0, h);
                script.draw(&mut canvas);
                canvas.to_rgba8(&mut rgba);
            }
            start.elapsed().as_secs_f64() / rounds as f64
        })
        .collect();
    println!("{:.2}", median(runs) * 1e6);
}

/// The page drawn into `rgba`: whole on one canvas (threads 0) or in bands of 64 rows.
fn draw(script: &Script, threads: usize, canvas: &mut Option<Canvas>, rgba: &mut [u8]) {
    if threads == 0 {
        let c = canvas.get_or_insert_with(|| Canvas::new(script.width, 0, script.height));
        c.reset(0, script.height);
        script.draw(c);
        c.to_rgba8(rgba);
    } else {
        script.render_rgba8(64, threads, rgba);
    }
}

fn bench(scene: &str, threads: usize, repeats: usize) {
    let script = load(scene);
    let mut rgba = vec![0u8; script.width * script.height * 4];
    let mut canvas = None;
    let timed = |rgba: &mut [u8], canvas: &mut Option<Canvas>| {
        let start = Instant::now();
        draw(&script, threads, canvas, rgba);
        start.elapsed().as_secs_f64() * 1e3
    };
    let cold = timed(&mut rgba, &mut canvas);
    let hash = rgba.iter().fold(0xcbf29ce484222325u64, |h, &b| (h ^ b as u64).wrapping_mul(0x100000001b3));
    _ = dovo_draw::stages::take();
    // A warm drawing, counted.
    let (allocations, live) = (ALLOCATIONS.load(Relaxed), LIVE.load(Relaxed));
    PEAK.store(live, Relaxed);
    let warm = timed(&mut rgba, &mut canvas);
    let allocations = ALLOCATIONS.load(Relaxed) - allocations;
    let heap = PEAK.load(Relaxed).saturating_sub(live);
    let stages = dovo_draw::stages::take();
    let mut runs = vec![warm];
    runs.extend((1..repeats).map(|_| timed(&mut rgba, &mut canvas)));
    let mut out = format!(
        "{{\"threads\": {threads}, \"cold_ms\": {cold:.3}, \"ms\": {:.3}, \"runs\": {runs:.3?}, \"hash\": \"{hash:016x}\", \"allocations\": {allocations}, \"heap_mb\": {:.2}",
        median(runs.clone()),
        heap as f64 / (1 << 20) as f64
    );
    if !stages.is_empty() {
        out.push_str(", \"stages_ms\": {");
        for (i, (name, seconds)) in stages.iter().enumerate() {
            _ = write!(out, "{}\"{name}\": {:.3}", if i > 0 { ", " } else { "" }, seconds * 1e3);
        }
        out.push('}');
    }
    println!("{out}}}");
}

/// A small deterministic generator, so every run writes the same pages.
struct Lcg(u64);

impl Lcg {
    fn next(&mut self) -> f64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (self.0 >> 11) as f64 / (1u64 << 53) as f64
    }

    fn below(&mut self, n: usize) -> usize {
        (self.next() * n as f64) as usize
    }
}

/// An A4 page at 150 dpi.
const PAGE: (f64, f64) = (1240.0, 1754.0);

/// Writes a page's scene after its size; the folder is where it goes.
type Page = fn(&mut String, &FsPath);

fn pages(name: &str, dir: &FsPath, font: Option<PathBuf>) {
    std::fs::create_dir_all(dir).expect("dir");
    let all: [(&str, Page); 5] =
        [("busy", busy), ("text", text), ("lines", lines), ("paint", paint), ("transparency", transparency)];
    let font = font.unwrap_or_else(|| {
        PathBuf::from(std::env::var("HOME").unwrap_or_default()).join("Desktop/vecvel/dovo-test-media/fonts/google/Lato-Regular.ttf")
    });
    for (page, write) in all.iter().filter(|(page, _)| name == "all" || name == *page) {
        if *page == "text" {
            std::fs::copy(&font, dir.join("text.ttf")).expect("font");
        }
        let mut s = format!("size {} {}\n", PAGE.0, PAGE.1);
        write(&mut s, dir);
        std::fs::write(dir.join(format!("{page}.txt")), s).expect("write");
    }
}

/// A random closed outline around (x, y) of about `size`, lines and curves: written, and its
/// bounds.
fn shape(s: &mut String, g: &mut Lcg, x: f64, y: f64, size: f64) -> [f64; 4] {
    let mut p = Path::new();
    p.move_to(x, y);
    _ = writeln!(s, "m {x} {y}");
    for _ in 0..(3 + (g.next() * 6.0) as usize) {
        let (a, b) = (x + (g.next() - 0.5) * size, y + (g.next() - 0.5) * size);
        if g.next() < 0.5 {
            let (c1x, c1y) = (x + (g.next() - 0.5) * size, y + (g.next() - 0.5) * size);
            let c2x = a + (g.next() - 0.5) * size;
            p.cubic_to(c1x, c1y, c2x, b, a, b);
            _ = writeln!(s, "c {c1x} {c1y} {c2x} {b} {a} {b}");
        } else {
            p.line_to(a, b);
            _ = writeln!(s, "l {a} {b}");
        }
    }
    s.push_str("z\n");
    p.bounds().unwrap_or([0.0; 4])
}

/// The busy page: 4 000 fills, 3 000 strokes of every cap, join and dash, 200 clips nested 4
/// deep, in colours with transparency, each slightly rotated.
fn busy(s: &mut String, _: &FsPath) {
    let mut g = Lcg(7);
    s.push_str("clear 1 1 1 1\n");
    let mut clips = 0;
    for i in 0..7_200 {
        let (x, y) = (g.next() * PAGE.0, g.next() * PAGE.1);
        let size = 4.0 + g.next() * 60.0;
        let mut path = String::new();
        let b = shape(&mut path, &mut g, x, y, size);
        let t = Transform::rotate(g.next() * 0.02);
        let colour = [g.next() as f32, g.next() as f32, g.next() as f32, 0.5 + 0.5 * g.next() as f32].map(f64::from);
        _ = writeln!(s, "ctm {} {} {} {} {} {}", t.a, t.b, t.c, t.d, t.e, t.f);
        if i % 36 == 35 {
            if clips == 4 {
                s.push_str("unclip\nunclip\nunclip\nunclip\n");
                clips = 0;
            }
            let (x, y) = (b[0] - 200.0, b[1] - 300.0);
            _ = writeln!(s, "m {x} {y}\nl {} {y}\nl {} {}\nl {x} {}\nz\nclip nonzero", x + 600.0, x + 600.0, y + 700.0, y + 700.0);
            clips += 1;
            continue;
        }
        s.push_str(&path);
        _ = writeln!(s, "rgba {} {} {} {}", colour[0], colour[1], colour[2], colour[3]);
        if i % 12 < 5 {
            let width = [0.0, 0.5, 1.0, 2.5, 6.0][i % 5];
            let cap = ["butt", "round", "square"][i % 3];
            let join = ["miter", "round", "bevel"][(i / 3) % 3];
            _ = writeln!(s, "stroke {width} {cap} {join} 10{}", if i % 7 == 0 { " 1 3 2" } else { "" });
        } else {
            s.push_str("fill nonzero\n");
        }
    }
}

/// The text page: 5 000 glyphs at 10 to 12 pt in lines of words, black on white.
fn text(s: &mut String, dir: &FsPath) {
    let data = std::fs::read(dir.join("text.ttf")).expect("font");
    let font = dovo_font::Font::parse(&data, 0).expect("font");
    let em = font.units_per_em() as f64;
    let advance = |c: char| font.glyph(c).map(|id| (id, font.advance(id, &[]).unwrap_or(0.0) as f64 / em));
    let letters: Vec<(u16, f64)> = ('a'..='z').chain('A'..='Z').filter_map(advance).collect();
    let space = advance(' ').map_or(0.25, |(_, a)| a);
    let mut g = Lcg(11);
    s.push_str("clear 1 1 1 1\nfont text.ttf\nrgba 0 0 0 1\n");
    let (margin, mut glyphs) = (40.0, 0);
    let mut y = margin;
    while glyphs < 5_000 {
        let size = [10.0, 11.0, 12.0][g.below(3)] * 150.0 / 72.0;
        y += size * 1.2;
        if y > PAGE.1 - margin {
            y = margin + size * 0.6;
        }
        let mut x = margin;
        while glyphs < 5_000 {
            let word: Vec<(u16, f64)> = (0..2 + g.below(8)).map(|_| letters[g.below(26) + if g.next() < 0.05 { 26 } else { 0 }]).collect();
            let width: f64 = word.iter().map(|w| w.1 * size).sum();
            if x + width > PAGE.0 - margin {
                break;
            }
            for (id, a) in word {
                _ = writeln!(s, "glyph {id} {size} {x} {y}");
                x += a * size;
                glyphs += 1;
            }
            x += space * size;
        }
    }
}

/// The line drawing: 20 000 hairlines of every direction and length, in a few colours.
fn lines(s: &mut String, _: &FsPath) {
    let mut g = Lcg(13);
    s.push_str("clear 1 1 1 1\n");
    for i in 0..20_000 {
        if i % 100 == 0 {
            _ = writeln!(s, "rgba {} {} {} 1", g.next() * 0.6, g.next() * 0.6, g.next() * 0.6);
        }
        let (x, y) = (g.next() * PAGE.0, g.next() * PAGE.1);
        let (length, angle) = (2.0 + g.next() * g.next() * 300.0, g.next() * std::f64::consts::TAU);
        _ = writeln!(s, "m {x} {y}\nl {} {}\nstroke 0 butt miter 10", x + length * angle.cos(), y + length * angle.sin());
    }
}

fn colour(g: &mut Lcg, alpha: f64) -> String {
    format!("{} {} {} {alpha}", g.next(), g.next(), g.next())
}

/// Gradients and pictures: 300 shapes in linear and radial gradients and 60 in the bench picture.
fn paint(s: &mut String, _: &FsPath) {
    let mut g = Lcg(17);
    s.push_str("clear 1 1 1 1\n");
    for i in 0..360 {
        let (x, y) = (g.next() * PAGE.0, g.next() * PAGE.1);
        let size = 40.0 + g.next() * 220.0;
        let (a, fade) = (colour(&mut g, 1.0), 0.6 + 0.4 * g.next());
        let b = colour(&mut g, fade);
        match i % 6 {
            0..=2 => _ = writeln!(s, "linear {} {} {} {} {a} {b}", x - size / 2.0, y, x + size / 2.0, y + (g.next() - 0.5) * size),
            3 | 4 => _ = writeln!(s, "radial {x} {y} 0 {x} {y} {} {a} {b}", size / 2.0),
            _ => _ = writeln!(s, "picture {} {} {size} {size}", x - size / 2.0, y - size / 2.0),
        }
        if i % 2 == 0 {
            shape(s, &mut g, x, y, size);
        } else {
            let (w, h) = (size * (0.5 + g.next() / 2.0), size * (0.5 + g.next() / 2.0));
            let (x, y) = (x - w / 2.0, y - h / 2.0);
            _ = writeln!(s, "m {x} {y}\nl {} {y}\nl {} {}\nl {x} {}\nz", x + w, x + w, y + h, y + h);
        }
        s.push_str("fill nonzero\n");
    }
}

/// Transparency: 300 shapes at partial opacity in every blend mode, 40 isolated groups of 6, and
/// 12 shapes under soft masks.
fn transparency(s: &mut String, _: &FsPath) {
    let mut g = Lcg(19);
    let blends = [
        "Normal", "Multiply", "Screen", "Overlay", "Darken", "Lighten", "ColorDodge", "ColorBurn", "HardLight", "SoftLight", "Difference",
        "Exclusion", "Hue", "Saturation", "Color", "Luminosity",
    ];
    s.push_str("clear 1 1 1 1\n");
    // A shape of `size` and up to twice it, somewhere on the page.
    fn put(s: &mut String, g: &mut Lcg, size: f64) {
        let size = size * (1.0 + g.next());
        let (x, y) = (g.next() * PAGE.0, g.next() * PAGE.1);
        _ = writeln!(s, "rgba {}", colour(g, 1.0));
        shape(s, g, x, y, size);
        s.push_str("fill nonzero\n");
    }
    for i in 0..300 {
        _ = writeln!(s, "alpha {}\nblend {}", 0.4 + 0.5 * g.next(), blends[i % 16]);
        put(s, &mut g, 40.0);
    }
    s.push_str("alpha 1\n");
    for i in 0..40 {
        _ = writeln!(s, "blend {}\ngroup 1 0 {}\nblend Normal", blends[i % 16], 0.5 + 0.5 * g.next());
        for _ in 0..6 {
            put(s, &mut g, 40.0);
        }
        s.push_str("endgroup\n");
    }
    for _ in 0..12 {
        let (x, y) = (g.next() * PAGE.0, g.next() * PAGE.1);
        _ = writeln!(s, "softmask {} {y} {} {y}", x - 150.0, x + 150.0);
        put(s, &mut g, 200.0);
        s.push_str("nomask\n");
    }
}
