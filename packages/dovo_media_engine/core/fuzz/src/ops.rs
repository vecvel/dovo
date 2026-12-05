//! Picture operations (`../image`), the operation pipeline, colour profiles and the animation
//! writers, on structured inputs: the bytes pick small pictures, their formats and the operations'
//! arguments (see [`crate::kernels::Input`]: past the end every read is zero).
//!
//! - `image_ops`: a picture (any packed layout, 1 to 16 bits, straight or premultiplied, up to
//!   48 × 48) goes through up to 8 whole-picture operations: resizes (every filter, in bands too:
//!   the bands must give the whole resize), orientations and quarter turns (undone exactly),
//!   crops and splits (the picture's own samples), warps, perspective and turns by any angle,
//!   `.cube` looks (fuzzed text or a fuzzed table), profile conversions, quantising, compositing
//!   (every blend and operator, masks, opacity), shapes, blurs and shadows. Sizes and layouts must
//!   be what each operation says.
//! - `image_pipeline`: a picture (up to 40 × 40, gray or RGB, alpha or not, 8 or 16 bits) and a
//!   chain of up to 6 operations of every kind. The chain run from the picture, from a PNG of it
//!   (read in bands), and with its tiles in a scratch folder must give the same picture, the size
//!   [`Pipeline::size`] says; a preview at least as large is the export, a smaller one is no larger
//!   than it. Previews from a JPEG of it (decoded at a smaller size) and runs from damaged files
//!   must not fail other than by an error.
//! - `image_icc`: the input is an ICC profile: parsed, its conversions run both ways on a few
//!   colours, converted to and from sRGB, and a display profile written back must read back
//!   converting the same.
//! - `image_animation`: up to 6 frames (up to 32 × 32, few colours or many) written as a GIF and
//!   as an animated PNG, then read back: the APNG gives every frame exactly; the GIF gives the
//!   frames that change something, with the delays adding up, and exactly the pixels (alpha cut
//!   at half) when a frame has few colours.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use dovo_base::pixels::{Alpha, Format, Layout, Limits, Picture};
use dovo_image::color::profile::Curve;
use dovo_image::color::quantize::{self, Dither};
use dovo_image::color::{Cube, Intent, Profile, Space, Transform};
use dovo_image::compose::path::MaskSource;
use dovo_image::compose::{self, Blend, FillRule, Mask, Operator, Paint, Path, drop_shadow};
use dovo_image::formats::{Flow, gif, jpeg, png};
use dovo_image::geometry::orient::inverse;
use dovo_image::geometry::resize::{Filter, Options as ResizeOptions, Resizer, resize};
use dovo_image::geometry::warp::{Edge, Homography, Sampling, perspective, rotate_by, warp};
use dovo_image::geometry::{crop, flip, grid, orient, rotate, split};
use dovo_image::metadata::{Metadata, Orientation};
use dovo_image::pipeline::{self, Collect, Op, Pipeline, Source};

use crate::image::{LIMITS, check_picture, rgba};
use crate::kernels::Input;

const LAYOUTS: [Layout; 7] = [Layout::Gray, Layout::GrayAlpha, Layout::Rgb, Layout::Rgba, Layout::Bgr, Layout::Bgra, Layout::Cmyk];
const FILTERS: [Filter; 6] = [Filter::Nearest, Filter::Bilinear, Filter::CatmullRom, Filter::Mitchell, Filter::Lanczos3, Filter::Area];
/// Warps, perspective and turns make pictures of at most 64 K pixels: a perspective's size comes
/// from its corners and a turn grows the picture, and at the run's limits a few of them in one
/// input took longer than the fuzzer's timeout under the sanitizers.
const WARP_LIMITS: Limits = Limits { max_pixels: 1 << 16, ..LIMITS };
const SAMPLINGS: [Sampling; 3] = [Sampling::Nearest, Sampling::Bilinear, Sampling::Bicubic];
const INTENTS: [Intent; 4] = [Intent::Perceptual, Intent::RelativeColorimetric, Intent::Saturation, Intent::AbsoluteColorimetric];
const SPACES: [Space; 6] = [Space::Srgb, Space::DisplayP3, Space::Rec2020, Space::LinearSrgb, Space::GraySrgb, Space::LinearGray];

/// A picture of `layout` with `bits`, `w` × `h`, samples from the input (premultiplied colour no
/// more than alpha).
fn picture_of(input: &mut Input, layout: Layout, bits: u8, premultiplied: bool, w: usize, h: usize) -> Picture {
    let mut format = Format::new(layout, bits);
    if premultiplied && layout.has_alpha() {
        format.alpha = Alpha::Premultiplied;
    }
    let max = format.max_value() as i64;
    let ch = layout.channels();
    let mut px: Vec<u16> = (0..w * h * ch).map(|_| input.edgy(0, max) as u16).collect();
    if format.alpha == Alpha::Premultiplied {
        for p in px.chunks_exact_mut(ch) {
            let a = p[ch - 1];
            p[..ch - 1].iter_mut().for_each(|c| *c = (*c).min(a));
        }
    }
    let p = if bits > 8 { Picture::from_u16(w, h, format, px) } else { Picture::from_u8(w, h, format, px.into_iter().map(|v| v as u8).collect()) };
    p.expect("samples for the size")
}

fn any_picture(input: &mut Input, side: i64) -> Picture {
    let layout = input.pick(&LAYOUTS);
    let bits = input.pick(&[8u8, 8, 16, 16, 1, 5, 12]);
    let pre = input.one_in(4);
    let (w, h) = (input.range(1, side) as usize, input.range(1, side) as usize);
    picture_of(input, layout, bits, pre, w, h)
}

fn colour(input: &mut Input) -> [f32; 4] {
    std::array::from_fn(|_| input.edgy(0, 255) as f32 / 255.0)
}

/// A coordinate from -side to 2 side, in quarter pixels.
fn coord(input: &mut Input, side: usize) -> f64 {
    input.range(-4 * side as i64, 8 * side as i64) as f64 / 4.0
}

fn path(input: &mut Input, w: usize, h: usize) -> Path {
    let side = w.max(h);
    let mut c = || coord(input, side);
    let (x, y, a, b, r) = (c(), c(), c(), c(), c());
    match input.u8() % 6 {
        0 => Path::rect(x, y, a, b),
        1 => Path::rounded_rect(x, y, a.abs(), b.abs(), r.abs()),
        2 => Path::ellipse(x, y, a.abs(), b.abs()),
        3 => Path::border(x, y, a.abs(), b.abs(), r.abs(), input.range(0, 40) as f64 / 4.0),
        4 => Path::ellipse(x, y, a.abs(), b.abs()).stroke(input.range(0, 40) as f64 / 4.0),
        _ => {
            let mut p = Path::new();
            p.move_to(x, y);
            for _ in 0..input.range(1, 8) {
                let kind = input.u8() % 4;
                let mut c = || coord(input, side);
                match kind {
                    0 => p.line_to(c(), c()),
                    1 => p.quad_to(c(), c(), c(), c()),
                    2 => p.cubic_to(c(), c(), c(), c(), c(), c()),
                    _ => p.arc(c(), c(), c().abs(), c().abs(), c(), c()),
                };
            }
            p.close();
            p
        }
    }
}

fn paint(input: &mut Input) -> Paint {
    Paint { blend: input.pick(&Blend::ALL), operator: input.pick(&Operator::ALL), opacity: input.edgy(0, 100) as f32 / 100.0 }
}

fn cube(input: &mut Input) -> Option<Cube> {
    if input.one_in(3) {
        // Any text.
        let n = input.range(0, 300) as usize;
        let text: Vec<u8> = (0..n).map(|_| input.u8()).collect();
        return Cube::parse(&String::from_utf8_lossy(&text)).ok();
    }
    let size = input.range(2, 5) as usize;
    let mut text = if input.bool() { format!("LUT_3D_SIZE {size}\n") } else { format!("LUT_1D_SIZE {size}\n") };
    if input.one_in(4) {
        text += "DOMAIN_MIN -0.5 0 0\nDOMAIN_MAX 1 2 1\n";
    }
    let rows = if text.starts_with("LUT_3D") { size * size * size } else { size };
    for _ in 0..rows {
        let mut v = || input.edgy(-100, 1100) as f64 / 1000.0;
        text += &format!("{} {} {}\n", v(), v(), v());
    }
    Some(Cube::parse(&text).expect("a well-formed table parses"))
}

fn profile(input: &mut Input) -> Profile {
    if input.one_in(4) {
        let g = input.range(1, 40) as f64 / 10.0;
        let m: [f64; 9] = std::array::from_fn(|_| input.edgy(-200, 1200) as f64 / 1000.0);
        let curve = Curve::Gamma(g);
        return Profile::from_matrix(m, [curve.clone(), curve.clone(), curve]);
    }
    input.pick(&SPACES).profile()
}

// ---------------------------------------------------------------------------------------------
// image_ops

pub fn fuzz_ops(data: &[u8]) {
    let mut input = Input::new(data);
    let mut p = any_picture(&mut input, 48);
    for _ in 0..8 {
        if input.done() {
            break;
        }
        check_picture(&p.view());
        if let Some(next) = op(&mut input, &p) {
            p = next;
        }
    }
}

/// One whole-picture operation on `p`; the new picture, if it changed.
fn op(input: &mut Input, p: &Picture) -> Option<Picture> {
    let v = p.view();
    let (w, h, layout) = (p.width, p.height, p.format.layout);
    match input.u8() % 14 {
        0 => {
            let (nw, nh) = (input.range(1, 96) as usize, input.range(1, 96) as usize);
            let options = ResizeOptions { filter: input.pick(&FILTERS), linear_light: input.bool() };
            let r = resize(&v, nw, nh, options, &LIMITS).ok()?;
            assert_eq!((r.width, r.height, r.format), (nw, nh, p.format), "resize size and format");
            // In bands: the same rows.
            let mut rs = Resizer::new(w, h, p.format, nw, nh, options, &LIMITS).expect("the resize ran");
            let mut got = Picture::new(nw, nh, p.format, &LIMITS).expect("the resize ran");
            let mut y = 0;
            while y < h {
                let n = (input.range(1, 20) as usize).min(h - y);
                rs.push(&v.tile(0, y, w, n).expect("inside"), &mut |b| {
                    paste(&b.picture, &mut got, b.y);
                    Flow::Continue
                })
                .expect("bands of the picture");
                y += n;
            }
            assert_eq!(got, r, "resize in bands");
            Some(r)
        }
        1 => {
            let o = Orientation::from_exif(input.range(1, 8) as u16).expect("1 to 8");
            let r = orient(&v, o, &LIMITS).ok()?;
            let turned = matches!(o, Orientation::Transpose | Orientation::Rotate90 | Orientation::Transverse | Orientation::Rotate270);
            assert_eq!((r.width, r.height), if turned { (h, w) } else { (w, h) }, "orientation size");
            assert_eq!(&orient(&r.view(), inverse(o), &LIMITS).expect("the same size"), p, "orientation undone");
            Some(r)
        }
        2 => {
            let q = input.range(-5, 5) as i32;
            let r = rotate(&v, q, &LIMITS).ok()?;
            assert_eq!(&rotate(&r.view(), -q, &LIMITS).expect("the same size"), p, "quarter turns undone");
            let across = input.bool();
            let f = flip(&r.view(), across, &LIMITS).expect("the same size");
            assert_eq!(flip(&f.view(), across, &LIMITS).expect("the same size"), r, "flip undone");
            Some(f)
        }
        3 => {
            let (x, y) = (input.range(0, w as i64) as usize, input.range(0, h as i64) as usize);
            let (cw, ch) = (input.range(0, w as i64 + 2) as usize, input.range(0, h as i64 + 2) as usize);
            // Clipped to the picture.
            let r = crop(&v, x, y, cw, ch);
            assert_eq!(r.is_some(), cw > 0 && ch > 0 && x < w && y < h, "crop of something");
            let r = r?;
            assert_eq!(r, v.tile(x, y, cw.min(w - x), ch.min(h - y)).expect("inside").to_picture(), "crop samples");
            Some(r)
        }
        4 => {
            let (cols, rows) = (input.range(0, 5) as usize, input.range(0, 5) as usize);
            let rects = grid(w, h, cols, rows);
            let pieces = split(&v, cols, rows);
            if let Some(pieces) = &pieces {
                assert_eq!(pieces.len(), rects.len(), "a piece per rectangle");
                for (piece, r) in pieces.iter().zip(&rects) {
                    assert_eq!(piece, &v.tile(r.x, r.y, r.width, r.height).expect("inside").to_picture(), "split samples");
                }
                let none = cols == 0 || rows == 0 || cols > w || rows > h;
                assert_eq!(rects.iter().map(|r| r.width * r.height).sum::<usize>(), if none { 0 } else { w * h }, "pieces cover the picture");
            }
            None
        }
        5 => {
            let (nw, nh) = (input.range(1, 64) as usize, input.range(1, 64) as usize);
            let side = w.max(h);
            let mut pt = || (coord(input, side), coord(input, side));
            let corners = [pt(), pt(), pt(), pt()];
            let sampling = input.pick(&SAMPLINGS);
            let edge = if input.bool() { Edge::Clamp } else { Edge::Colour(colour(input)) };
            match input.u8() % 3 {
                0 => {
                    let map = Homography::from_points([(0.0, 0.0), (nw as f64, 0.0), (nw as f64, nh as f64), (0.0, nh as f64)], corners)?;
                    let r = warp(&v, nw, nh, &map, sampling, edge, &WARP_LIMITS).ok()?;
                    assert_eq!((r.width, r.height, r.format), (nw, nh, p.format), "warp size");
                    Some(r)
                }
                1 => perspective(&v, corners, input.bool().then_some((nw, nh)), sampling, &WARP_LIMITS).ok(),
                _ => {
                    let degrees = input.edgy(-7200, 7200) as f64 / 10.0;
                    let r = rotate_by(&v, degrees, input.bool(), sampling, edge, &WARP_LIMITS).ok()?;
                    assert_eq!(r.format, p.format, "turn format");
                    Some(r)
                }
            }
        }
        6 => {
            let c = cube(input)?;
            let r = c.apply(&v, &LIMITS);
            if matches!(layout, Layout::Rgb | Layout::Rgba | Layout::Bgr | Layout::Bgra) {
                let r = r.ok()?;
                assert_eq!((r.width, r.height, r.format), (w, h, p.format), "look size");
                Some(r)
            } else {
                None
            }
        }
        7 => {
            let (src, dst) = (profile(input), profile(input));
            let t = Transform::new(&src, &dst, input.pick(&INTENTS)).ok()?;
            let r = t.apply(&v, &LIMITS).ok()?;
            assert_eq!((r.width, r.height, r.format.layout, r.format.bits), (w, h, t.output_layout(layout), p.format.bits), "conversion size");
            Some(r)
        }
        8 => {
            let options = quantize::Options { colours: input.range(0, 300) as usize, passes: input.range(0, 12) as usize };
            let dither = input.pick(&[Dither::None, Dither::Ordered, Dither::FloydSteinberg]);
            let (r, pal, idx) = quantize::quantize(&v, options, dither, &LIMITS).ok()?;
            assert!(pal.colours.len() <= options.colours.clamp(2, 256) && !pal.colours.is_empty(), "palette size");
            assert!(idx.len() == w * h && idx.iter().all(|&i| (i as usize) < pal.colours.len()), "indices");
            let count = input.range(0, 20) as usize;
            let d = quantize::dominant(&v, count).expect("the picture quantised");
            assert!(d.len() <= count.max(2), "dominant colours");
            Some(r)
        }
        9 => {
            let mut dst = p.clone();
            let src = any_picture(input, 32);
            let mask = input.bool().then(|| path(input, w, h).fill(input.pick(&[FillRule::NonZero, FillRule::EvenOdd]), w, h, &LIMITS)).and_then(Result::ok);
            let (x, y) = (input.range(-40, 60) as isize, input.range(-40, 60) as isize);
            compose::composite(&mut dst, &src.view(), x, y, mask.as_ref(), paint(input)).ok()?;
            assert_eq!((dst.width, dst.height, dst.format), (w, h, p.format), "composite size");
            Some(dst)
        }
        10 => {
            let mut dst = p.clone();
            let m = path(input, w, h).fill(input.pick(&[FillRule::NonZero, FillRule::EvenOdd]), w, h, &LIMITS).ok()?;
            assert!(m.data.len() == m.width * m.height, "mask size");
            let m = if input.bool() { m.blur(input.range(0, 400) as f32 / 10.0, &LIMITS).ok()? } else { m };
            compose::fill_mask(&mut dst, &m, colour(input), paint(input)).ok()?;
            Some(dst)
        }
        11 => {
            let mut dst = p.clone();
            let m = path(input, w, h).fill(FillRule::NonZero, w, h, &LIMITS).ok()?;
            let (dx, dy) = (input.range(-20, 20) as isize, input.range(-20, 20) as isize);
            drop_shadow(&mut dst, &m, dx, dy, input.range(0, 300) as f32 / 10.0, colour(input), &LIMITS).ok()?;
            Some(dst)
        }
        12 => {
            let m = Mask::from_picture(&v, input.pick(&[MaskSource::Alpha, MaskSource::Luminance])).ok()?;
            assert_eq!((m.width, m.height, m.data.len()), (w, h, w * h), "mask of a picture");
            None
        }
        _ => {
            // A window of the picture resized in bands: its rows of the whole resize when the window
            // is the whole picture.
            let (nw, nh) = (input.range(1, 64) as usize, input.range(1, 64) as usize);
            let options = ResizeOptions { filter: input.pick(&FILTERS), linear_light: input.bool() };
            let x0 = input.range(0, 4 * w as i64) as f64 / 4.0;
            let y0 = input.range(0, 4 * h as i64) as f64 / 4.0;
            let x1 = x0 + input.range(1, 4 * w as i64) as f64 / 4.0;
            let y1 = y0 + input.range(1, 4 * h as i64) as f64 / 4.0;
            let mut rs = Resizer::window(w, h, p.format, [x0, y0, x1, y1], nw, nh, options, &LIMITS).ok()?;
            let mut got = Picture::new(nw, nh, p.format, &LIMITS).expect("the window's size");
            let mut rows = 0;
            rs.push(&v, &mut |b| {
                rows += b.picture.height;
                paste(&b.picture, &mut got, b.y);
                Flow::Continue
            })
            .expect("the whole picture");
            assert_eq!(rows, nh, "every row of the window");
            Some(got)
        }
    }
}

/// Copies `band` into `dst` at row `y`.
fn paste(band: &dovo_base::pixels::PictureRef<'_>, dst: &mut Picture, y: usize) {
    let w = dst.width;
    let ch = band.format.layout.channels();
    if band.format.wide() {
        let (s, mut d) = (band.plane_u16(0).expect("wide"), dst.plane_u16_mut(0).expect("wide"));
        for r in 0..band.height {
            d.row_mut(y + r)[..w * ch].copy_from_slice(&s.row(r)[..w * ch]);
        }
    } else {
        let (s, mut d) = (band.plane_u8(0).expect("8-bit"), dst.plane_u8_mut(0).expect("8-bit"));
        for r in 0..band.height {
            d.row_mut(y + r)[..w * ch].copy_from_slice(&s.row(r)[..w * ch]);
        }
    }
}

// ---------------------------------------------------------------------------------------------
// image_pipeline

pub fn fuzz_pipeline(data: &[u8]) {
    let mut input = Input::new(data);
    let layout = input.pick(&[Layout::Gray, Layout::GrayAlpha, Layout::Rgb, Layout::Rgba]);
    let bits = input.pick(&[8u8, 8, 8, 16]);
    let (w, h) = (input.range(1, 40) as usize, input.range(1, 40) as usize);
    let p = picture_of(&mut input, layout, bits, false, w, h);
    let mut ops = Vec::new();
    let mut size = (w, h);
    for _ in 0..input.range(0, 6) {
        let op = pipeline_op(&mut input, size, layout);
        let mut next = Pipeline::new(ops.clone());
        next.ops.push(op.clone());
        match next.size(w, h) {
            Ok(s) if s.0 * s.1 <= 1 << 14 => {
                size = s;
                ops.push(op);
            }
            _ => {}
        }
    }
    let chain = Pipeline::new(ops);
    let options = pipeline::Options { limits: LIMITS, ..pipeline::Options::default() };

    // From the picture.
    let mut c = Collect::new(LIMITS);
    let Ok(report) = chain.run(Source::Picture(p.view()), &options, &mut c) else { return };
    let export = c.picture.expect("rows for a finished run");
    assert_eq!((export.width, export.height), size, "the size the chain says");
    assert_eq!((report.width, report.height, report.format, report.damage), (size.0, size.1, export.format, None), "report");
    check_picture(&export.view());

    // From a PNG of it (in bands), and with tiles in a scratch folder: the same.
    let file = png::write(&p.view(), &Metadata::default(), &png::Options { effort: png::Effort::Fast, ..png::Options::default() }).expect("gray or RGB writes");
    let mut c = Collect::new(LIMITS);
    chain.run(Source::File(&file), &options, &mut c).expect("the same chain from the file");
    assert_eq!(c.picture.as_ref(), Some(&export), "from the file");
    if input.one_in(8) {
        let dir = std::env::temp_dir().join(format!("dovo-fuzz-pipeline-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a scratch folder");
        let mut c = Collect::new(LIMITS);
        chain.run(Source::Picture(p.view()), &pipeline::Options { scratch: Some(&dir), ..options }, &mut c).expect("the same chain with a scratch folder");
        assert_eq!(c.picture.as_ref(), Some(&export), "tiles in a scratch folder");
    }

    // Progress rises to 1; a cancel stops the run.
    let cancel = AtomicBool::new(false);
    let last = std::sync::Mutex::new(0f32);
    let stop = input.bool();
    let progress = |f: f32| {
        let mut l = last.lock().expect("one run");
        assert!((0.0..=1.0).contains(&f) && f >= *l, "progress {f} after {}", *l);
        *l = f;
        if stop {
            cancel.store(true, Ordering::Relaxed);
        }
    };
    let mut c = Collect::new(LIMITS);
    let r = chain.run(Source::Picture(p.view()), &pipeline::Options { cancel: Some(&cancel), progress: Some(&progress), ..options }, &mut c);
    if !stop {
        assert!(r.is_ok(), "the run without a cancel");
    }

    // Previews.
    let area = size.0 * size.1;
    let (q, _) = chain.preview(Source::Picture(p.view()), area + input.range(0, 100) as usize, &options).expect("a preview as large as the export");
    assert_eq!(q, export, "a preview as large as the export");
    let max = input.range(1, area as i64) as usize;
    let (q, _) = chain.preview(Source::Picture(p.view()), max, &options).expect("a smaller preview");
    assert!(q.width <= size.0 && q.height <= size.1, "a preview no larger than the export");
    if layout == Layout::Gray || layout == Layout::Rgb {
        let options8 = jpeg::Options { quality: 90, ..jpeg::Options::default() };
        if let Ok(j) = jpeg::write(&p.view(), &Metadata::default(), &options8)
            && let Ok((q, _)) = chain.preview(Source::File(&j), max, &options)
        {
            assert!(q.width <= size.0 && q.height <= size.1, "a preview from a JPEG");
            check_picture(&q.view());
        }
    }

    // A damaged file: an error or a picture of the chain's size.
    let mut bad = file;
    for _ in 0..input.range(1, 4) {
        let at = input.range(0, bad.len() as i64 - 1) as usize;
        match input.u8() % 3 {
            0 => bad[at] ^= input.u8() | 1,
            1 => bad.truncate(at.max(8)),
            _ => bad[at] = 0,
        }
    }
    let mut c = Collect::new(LIMITS);
    if let Ok(r) = chain.run(Source::File(&bad), &options, &mut c) {
        assert_eq!((r.width, r.height), (c.picture.as_ref().map_or(0, |p| p.width), c.picture.as_ref().map_or(0, |p| p.height)), "a damaged file's report");
    }
}

/// An operation for a picture of `size` (its arguments mostly sensible, sometimes not).
fn pipeline_op(input: &mut Input, (w, h): (usize, usize), layout: Layout) -> Op {
    let side = w.max(h);
    match input.u8() % 9 {
        0 => {
            let (x, y) = (input.range(0, w as i64) as usize, input.range(0, h as i64) as usize);
            Op::Crop { x, y, width: input.range(0, (w - x.min(w)) as i64 + 1) as usize, height: input.range(0, (h - y.min(h)) as i64 + 1) as usize }
        }
        1 => Op::Resize {
            width: input.range(1, 80) as usize,
            height: input.range(1, 80) as usize,
            options: ResizeOptions { filter: input.pick(&FILTERS), linear_light: input.one_in(4) },
        },
        2 => Op::Orient(Orientation::from_exif(input.range(1, 8) as u16).expect("1 to 8")),
        3 => Op::Rotate {
            degrees: input.edgy(-3600, 3600) as f64 / 10.0,
            expand: input.bool(),
            sampling: input.pick(&SAMPLINGS),
            edge: if input.bool() { Edge::Clamp } else { Edge::Colour(colour(input)) },
        },
        4 => {
            let (nw, nh) = (input.range(1, 64) as usize, input.range(1, 64) as usize);
            let mut pt = || (coord(input, side), coord(input, side));
            let corners = [pt(), pt(), pt(), pt()];
            let map = Homography::from_points([(0.0, 0.0), (nw as f64, 0.0), (nw as f64, nh as f64), (0.0, nh as f64)], corners)
                .unwrap_or(Homography([1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0]));
            Op::Warp { width: nw, height: nh, map, sampling: input.pick(&SAMPLINGS), edge: Edge::Clamp }
        }
        5 => match cube(input) {
            Some(c) => Op::Lut(Arc::new(c)),
            None => Op::Orient(Orientation::Normal),
        },
        6 => {
            let gray = matches!(layout, Layout::Gray | Layout::GrayAlpha);
            let src = if gray { Space::GraySrgb } else { Space::Srgb }.profile();
            let dst = if gray { input.pick(&[Space::GraySrgb, Space::LinearGray]) } else { input.pick(&[Space::DisplayP3, Space::Rec2020, Space::LinearSrgb]) }
                .profile();
            Op::Transform(Arc::new(Transform::new(&src, &dst, input.pick(&INTENTS)).expect("standard spaces convert")))
        }
        7 => Op::Shape { path: path(input, w, h), rule: input.pick(&[FillRule::NonZero, FillRule::EvenOdd]), colour: colour(input), paint: paint(input) },
        _ => {
            let (ow, oh) = (input.range(1, 24) as usize, input.range(1, 24) as usize);
            let layout = input.pick(&[Layout::Rgba, Layout::Rgb, Layout::GrayAlpha]);
            let o = picture_of(input, layout, 8, false, ow, oh);
            Op::Overlay { picture: Arc::new(o), x: input.range(-20, side as i64) as isize, y: input.range(-20, side as i64) as isize, paint: paint(input) }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// image_icc

pub fn fuzz_icc(data: &[u8]) {
    let Ok(profile) = Profile::from_icc(data) else { return };
    let ch = profile.channels();
    let tail = &data[data.len().saturating_sub(64)..];
    let mut input = Input::new(tail);
    let values: Vec<Vec<f64>> = (0..4).map(|_| (0..ch).map(|_| input.edgy(0, 1000) as f64 / 1000.0).collect()).collect();
    for intent in INTENTS {
        for v in &values {
            if let Some(pcs) = profile.to_pcs(intent, v) {
                let mut out = vec![0f64; ch.max(16)];
                let _ = profile.from_pcs(intent, pcs, &mut out);
            }
        }
    }
    // Converted to and from the standard spaces, a picture too.
    let srgb = if ch == 1 { Space::GraySrgb } else { Space::Srgb }.profile();
    for (a, b) in [(&profile, &srgb), (&srgb, &profile)] {
        let Ok(t) = Transform::new(a, b, input.pick(&INTENTS)) else { continue };
        for v in &values {
            let mut out = vec![0f64; 16];
            let n = a.channels();
            if v.len() >= n {
                t.eval(&v[..n], &mut out);
                assert!(out.iter().all(|x| x.is_finite()), "conversion of {v:?} gave {out:?}");
            }
        }
        let layout = match a.channels() {
            1 => Layout::Gray,
            3 => Layout::Rgb,
            4 => Layout::Cmyk,
            _ => continue,
        };
        let mut pin = Input::new(tail);
        let p = picture_of(&mut pin, layout, 8, false, 7, 3);
        if let Ok(r) = t.apply(&p.view(), &LIMITS) {
            assert_eq!((r.width, r.height, r.format.layout), (7, 3, t.output_layout(layout)), "converted picture");
        }
    }
    // A display profile written back reads back converting the same.
    if let Some(icc) = profile.to_icc("fuzz") {
        let back = Profile::from_icc(&icc).expect("our own profile reads back");
        assert_eq!(back.channels(), ch, "channels kept");
        for v in &values {
            let (a, b) = (profile.to_pcs(Intent::Perceptual, v), back.to_pcs(Intent::Perceptual, v));
            if let (Some(a), Some(b)) = (a, b) {
                let finite = a.iter().all(|x| x.is_finite() && x.abs() < 1e6);
                assert!(!finite || a.iter().zip(&b).all(|(x, y)| (x - y).abs() <= 2e-3 * x.abs().max(1.0)), "written back: {a:?} against {b:?}");
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// image_animation

pub fn fuzz_animation(data: &[u8]) {
    let mut input = Input::new(data);
    let (w, h) = (input.range(1, 32) as usize, input.range(1, 32) as usize);
    let few = !input.one_in(4);
    let palette: Vec<[u8; 4]> = (0..input.range(1, 12)).map(|_| std::array::from_fn(|_| input.edgy(0, 255) as u8)).collect();
    let n = input.range(1, 6) as usize;
    let mut frames = Vec::new();
    let mut delays = Vec::new();
    for _ in 0..n {
        let layout = input.pick(&[Layout::Rgba, Layout::Rgba, Layout::Rgb, Layout::Gray, Layout::GrayAlpha]);
        let ch = layout.channels();
        let repeat = !frames.is_empty() && input.one_in(4);
        let p = if repeat {
            let last: &Picture = frames.last().expect("a frame before");
            last.clone()
        } else {
            let mut px = Vec::with_capacity(w * h * ch);
            for _ in 0..w * h {
                let c = if few { palette[input.u8() as usize % palette.len()] } else { std::array::from_fn(|_| input.u8()) };
                match ch {
                    1 => px.push(c[0]),
                    2 => px.extend_from_slice(&[c[0], c[3]]),
                    3 => px.extend_from_slice(&c[..3]),
                    _ => px.extend_from_slice(&c),
                }
            }
            Picture::from_u8(w, h, Format::new(layout, 8), px).expect("samples for the size")
        };
        frames.push(p);
        delays.push(input.range(0, 300) as u16);
    }

    // Animated PNG: every frame exactly; frames that change nothing are merged.
    let mut a = png::AnimationWriter::new(w, h, 0, &Metadata::default(), &png::Options { effort: png::Effort::Fast, ..png::Options::default() }, &LIMITS)
        .expect("a small canvas");
    for (f, &d) in frames.iter().zip(&delays) {
        a.add(&f.view(), d as u32 * 10).expect("a frame of the canvas size");
    }
    let file = a.finish().expect("frames");
    let want: Vec<Vec<[u8; 4]>> = dedup(frames.iter().map(|f| rgba(&f.view())));
    let mut got = Vec::new();
    let (_, damage) = png::read_frames(&file, &LIMITS, |f| {
        got.push(rgba(&f.canvas));
        Flow::Continue
    })
    .expect("our own animation reads back");
    assert!(damage.is_none(), "our own animation reads back undamaged");
    assert_eq!(got, want, "APNG frames");

    // GIF: alpha cut at half; the frames that change something, exact when they have few colours.
    let cut = |f: &Picture| -> Vec<[u8; 4]> { rgba(&f.view()).into_iter().map(|p| if p[3] < 128 { [0; 4] } else { [p[0], p[1], p[2], 255] }).collect() };
    let dither = input.pick(&[Dither::None, Dither::Ordered, Dither::FloydSteinberg]);
    let mut g = gif::Writer::new(w, h, gif::Options { colours: 256, dither, loops: Some(0) }, &LIMITS).expect("a small canvas");
    for (f, &d) in frames.iter().zip(&delays) {
        g.add(&f.view(), d).expect("a frame of the canvas size");
    }
    let file = g.finish().expect("frames");
    let want: Vec<Vec<[u8; 4]>> = dedup(frames.iter().map(cut));
    let (mut got, mut total) = (Vec::new(), 0u32);
    let (_, damage) = gif::read_frames(&file, &LIMITS, |f| {
        got.push(rgba(&f.canvas));
        total += f.info.delay_cs as u32;
        Flow::Continue
    })
    .expect("our own GIF reads back");
    assert!(damage.is_none(), "our own GIF reads back undamaged");
    assert_eq!(got.len(), want.len(), "GIF frames");
    assert_eq!(total, delays.iter().map(|&d| d as u32).sum::<u32>(), "GIF delays");
    for (k, (g, e)) in got.iter().zip(&want).enumerate() {
        assert!(g.iter().zip(e).all(|(a, b)| (a[3] == 0) == (b[3] == 0)), "GIF frame {k}: transparency");
        if few {
            assert_eq!(g, e, "GIF frame {k}");
        }
    }
}

/// Consecutive equal frames as one.
fn dedup(frames: impl Iterator<Item = Vec<[u8; 4]>>) -> Vec<Vec<[u8; 4]>> {
    let mut v: Vec<Vec<[u8; 4]>> = Vec::new();
    for f in frames {
        if v.last() != Some(&f) {
            v.push(f);
        }
    }
    v
}
