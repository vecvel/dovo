//! Chains on real photographs: how close previews come to the export (see the module comment),
//! and the time and memory a 48 MP export takes, against decoding, operating and writing whole
//! pictures. Run alone (`--test-threads 1` or one test by name), as the heap is counted for the
//! whole test process:
//!
//!     DOVO_TEST_MEDIA=… DOVO_IMAGE_ORACLES=… cargo test --release -p dovo_image -- --ignored pipeline

use std::alloc::{GlobalAlloc, Layout as AllocLayout, System};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Instant;

use dovo_base::pixels::{Format, Limits, Picture};

use super::*;
use crate::compose::Blend;
use crate::conformance::env;
use crate::formats::jpeg;
use crate::geometry::resize::resize;
use crate::metadata::Metadata;

/// Heap bytes in use, and the most since the last reset.
static CURRENT: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

struct Counting;

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, l: AllocLayout) -> *mut u8 {
        let p = unsafe { System.alloc(l) };
        if !p.is_null() {
            let now = CURRENT.fetch_add(l.size(), Ordering::Relaxed) + l.size();
            PEAK.fetch_max(now, Ordering::Relaxed);
        }
        p
    }

    unsafe fn dealloc(&self, p: *mut u8, l: AllocLayout) {
        unsafe { System.dealloc(p, l) };
        CURRENT.fetch_sub(l.size(), Ordering::Relaxed);
    }

    unsafe fn realloc(&self, p: *mut u8, l: AllocLayout, size: usize) -> *mut u8 {
        let q = unsafe { System.realloc(p, l, size) };
        if !q.is_null() {
            // Counted as the new block taken before the old one is given back.
            let now = CURRENT.fetch_add(size, Ordering::Relaxed) + size;
            PEAK.fetch_max(now, Ordering::Relaxed);
            CURRENT.fetch_sub(l.size(), Ordering::Relaxed);
        }
        q
    }
}

#[global_allocator]
static HEAP: Counting = Counting;

/// Runs `f`; returns its result, the milliseconds it took and the most heap it held beyond what
/// was in use before.
fn measured<T>(f: impl FnOnce() -> T) -> (T, f64, usize) {
    let base = CURRENT.load(Ordering::Relaxed);
    PEAK.store(base, Ordering::Relaxed);
    let t = Instant::now();
    let out = f();
    let ms = t.elapsed().as_secs_f64() * 1e3;
    (out, ms, PEAK.load(Ordering::Relaxed) - base)
}

const MB: f64 = (1 << 20) as f64;

/// A JPEG file written from the chain's rows.
struct JpegSink {
    options: jpeg::Options,
    encoder: Option<jpeg::Encoder>,
}

impl Sink for JpegSink {
    fn begin(&mut self, width: usize, height: usize, format: Format) -> Result<(), Error> {
        self.encoder = Some(jpeg::Encoder::new(width, height, format, &Metadata::default(), &self.options)?);
        Ok(())
    }

    fn rows(&mut self, band: Band<'_>) -> Result<(), Error> {
        Ok(self.encoder.as_mut().expect("begun").push(&band.picture)?)
    }
}

fn cube() -> Arc<Cube> {
    // A warm look: red up, blue down, a little contrast.
    let mut text = String::from("LUT_3D_SIZE 17\n");
    for b in 0..17 {
        for g in 0..17 {
            for r in 0..17 {
                let c = |v: usize| v as f64 / 16.0;
                let s = |v: f64| (v + 0.12 * (v - 0.5) * (1.0 - (2.0 * v - 1.0).abs())).clamp(0.0, 1.0);
                text += &format!("{} {} {}\n", s(c(r) * 1.06).min(1.0), s(c(g)), s(c(b) * 0.92));
            }
        }
    }
    Arc::new(Cube::parse(&text).unwrap())
}

/// The chains measured, for a `w` × `h` source.
fn chains(w: usize, h: usize) -> Vec<(&'static str, Pipeline)> {
    let (wf, hf) = (w as f64, h as f64);
    let badge = Shape::rounded_rect(wf * 0.05, hf * 0.05, wf * 0.3, hf * 0.12, hf * 0.03);
    let sticker = {
        let (sw, sh) = (w / 8, h / 8);
        let data = (0..sw * sh).flat_map(|i| [(i % sw * 255 / sw) as u8, 90, (i / sw * 255 / sh) as u8, 180]).collect();
        Arc::new(Picture::from_u8(sw, sh, Format::new(dovo_base::pixels::Layout::Rgba, 8), data).unwrap())
    };
    let (cw, ch) = (w * 9 / 10, h * 9 / 10);
    vec![
        ("none", Pipeline::default()),
        ("turn 90 + look", Pipeline::new(vec![Op::Orient(Orientation::Rotate90), Op::Lut(cube())])),
        (
            "crop + straighten 3.5 + resize",
            Pipeline::new(vec![
                Op::Crop { x: w / 20, y: h / 20, width: cw, height: ch },
                Op::Rotate { degrees: 3.5, expand: false, sampling: Sampling::Bicubic, edge: Edge::Clamp },
                Op::Resize { width: cw * 2 / 3, height: ch * 2 / 3, options: ResizeOptions::default() },
            ]),
        ),
        (
            "look + shape + sticker",
            Pipeline::new(vec![
                Op::Lut(cube()),
                Op::Shape { path: badge, rule: FillRule::NonZero, colour: [0.95, 0.9, 0.2, 0.8], paint: Paint { blend: Blend::Multiply, ..Paint::default() } },
                Op::Overlay { picture: sticker, x: (w / 2) as isize, y: (h / 3) as isize, paint: Paint::default() },
            ]),
        ),
    ]
}

fn psnr(a: &Picture, b: &Picture) -> f64 {
    let (x, y) = (a.plane_u8(0).unwrap(), b.plane_u8(0).unwrap());
    let (mut se, mut n) = (0f64, 0f64);
    for r in 0..a.height {
        for (p, q) in x.row(r).iter().zip(y.row(r)) {
            se += (*p as f64 - *q as f64).powi(2);
            n += 1.0;
        }
    }
    10.0 * (255.0f64 * 255.0 / (se / n).max(1e-9)).log10()
}

/// The preview against the export reduced to its size by area averaging.
fn preview_psnr(pipeline: &Pipeline, source: Source<'_>, max_pixels: usize) -> (f64, (usize, usize)) {
    let mut c = Collect::new(Limits::DEFAULT);
    pipeline.run(source.clone(), &Options::default(), &mut c).unwrap();
    let export = c.picture.unwrap();
    let (p, _) = pipeline.preview(source, max_pixels, &Options::default()).unwrap();
    let reduced = resize(&export.view(), p.width, p.height, ResizeOptions { filter: Filter::Area, linear_light: false }, &Limits::DEFAULT).unwrap();
    (psnr(&p, &reduced), (p.width, p.height))
}

#[test]
#[ignore]
fn conformance_pipeline_preview() {
    let env = env();
    // The Kodak set (768 × 512) previewed at a sixteenth of the export's area (a quarter would
    // run the chain at full size), from the PNG (decoded whole, area-reduced) and from a JPEG
    // of it (decoded at a smaller size).
    // (chain, worst PSNR, the least taken as the same picture)
    let mut worst: Vec<(String, f64, f64)> = Vec::new();
    for (name, _) in chains(768, 512) {
        let mut all = Vec::new();
        for n in 1..=24 {
            let png = std::fs::read(env.suites.join(format!("kodak/kodim{n:02}.png"))).unwrap();
            let p = crate::formats::png::read(&png, &Limits::DEFAULT).unwrap().picture;
            let pipeline = chains(p.width, p.height).into_iter().find(|c| c.0 == name).unwrap().1;
            let max = pipeline.size(p.width, p.height).map(|(w, h)| w * h / 16).unwrap();
            let jpg = jpeg::write(&p.view(), &Metadata::default(), &jpeg::Options { quality: 92, ..Default::default() }).unwrap();
            for (kind, source) in [("png", Source::File(&png)), ("jpeg", Source::File(&jpg))] {
                let (q, _) = preview_psnr(&pipeline, source, max);
                all.push(q);
                if q < 35.0 {
                    eprintln!("  kodim{n:02} {name} from {kind}: {q:.1} dB");
                }
            }
        }
        let min = all.iter().copied().fold(f64::INFINITY, f64::min);
        let mean = all.iter().sum::<f64>() / all.len() as f64;
        eprintln!("Kodak, {name}: preview vs export reduced, min {min:.1} dB, mean {mean:.1} dB");
        worst.push((name.to_string(), min, 33.0));
    }
    // A 48 MP photo previewed at 2 MP.
    let big = std::fs::read(env.suites.parent().unwrap().join("large/tiles48mp-s2v2-base.jpg")).unwrap();
    let i = jpeg::info(&big).unwrap();
    for (name, pipeline) in chains(i.width as usize, i.height as usize) {
        let (q, size) = preview_psnr(&pipeline, Source::File(&big), 2_000_000);
        eprintln!("48 MP, {name}: {}x{} preview vs export reduced {q:.1} dB", size.0, size.1);
        worst.push((format!("48 MP {name}"), q, 38.0));
    }
    for (name, q, least) in worst {
        assert!(q >= least, "{name}: {q:.1} dB");
    }
}

#[test]
#[ignore]
fn speed_pipeline_48mp() {
    let env = env();
    let path = env.suites.parent().unwrap().join("large/tiles48mp-s2v2-base.jpg");
    let data = std::fs::read(&path).unwrap();
    let i = jpeg::info(&data).unwrap();
    let (w, h) = (i.width as usize, i.height as usize);
    let scratch = std::env::temp_dir();
    let options = jpeg::Options { quality: 90, ..Default::default() };
    eprintln!("{} ({w}x{h}, {:.1} MB), written as JPEG quality 90 with optimised tables:", path.file_name().unwrap().to_str().unwrap(), data.len() as f64 / MB);
    for (name, pipeline) in chains(w, h) {
        // Whole pictures: decode, every operation, write.
        let (whole, ms_whole, peak_whole) = measured(|| {
            let mut c = Collect::new(Limits::DEFAULT);
            pipeline.run(Source::Picture(jpeg::read(&data, &Limits::DEFAULT).unwrap().picture.view()), &Options::default(), &mut c).unwrap();
            let p = c.picture.unwrap();
            jpeg::write(&p.view(), &Metadata::default(), &options).unwrap()
        });
        for (store, scratch) in [("memory", None), ("scratch", Some(scratch.as_path()))] {
            let (file, ms, peak) = measured(|| {
                let mut sink = JpegSink { options, encoder: None };
                pipeline.run(Source::File(&data), &Options { scratch, ..Options::default() }, &mut sink).unwrap();
                sink.encoder.unwrap().finish().unwrap()
            });
            assert_eq!(file, whole, "{name}: the same file both ways");
            eprintln!(
                "  {name:32} bands, tiles in {store:7}: {ms:5.0} ms, peak heap {:6.1} MB (whole pictures: {ms_whole:5.0} ms, {:6.1} MB); file {:.1} MB",
                peak as f64 / MB,
                peak_whole as f64 / MB,
                file.len() as f64 / MB
            );
        }
        let ((p, _), ms, peak) = measured(|| pipeline.preview(Source::File(&data), 2_000_000, &Options::default()).unwrap());
        eprintln!("  {name:32} preview {}x{}: {ms:5.0} ms, peak heap {:6.1} MB", p.width, p.height, peak as f64 / MB);
    }
}
