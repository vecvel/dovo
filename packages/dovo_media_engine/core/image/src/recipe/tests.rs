use std::sync::Mutex;
use std::sync::atomic::AtomicBool;

use super::*;
use crate::formats::detect::{ImageFormat, detect};
use crate::metadata::Metadata;
use dovo_base::pixels::{Format as PixelFormat, Layout, Limits, Picture, PictureRef};

/// Writes recipes as the platform layers do.
#[derive(Default)]
pub(crate) struct Writer {
    pub out: Vec<u8>,
}

impl Writer {
    pub fn new() -> Writer {
        let mut out = MAGIC.to_vec();
        out.extend_from_slice(&VERSION.to_le_bytes());
        out.extend_from_slice(&[0, 0]);
        Writer { out }
    }

    pub fn record(&mut self, tag: u8, body: &[u8]) -> &mut Writer {
        self.out.push(tag);
        self.out.extend_from_slice(&(body.len() as u32).to_le_bytes());
        self.out.extend_from_slice(body);
        self
    }

    pub fn input(&mut self, input: u16, frame: u32) -> &mut Writer {
        let mut b = vec![0];
        b.extend_from_slice(&input.to_le_bytes());
        b.extend_from_slice(&frame.to_le_bytes());
        self.record(0x01, &b)
    }

    pub fn canvas(&mut self, w: u32, h: u32, colour: [f32; 4], alpha: bool) -> &mut Writer {
        let mut b = vec![1];
        b.extend_from_slice(&w.to_le_bytes());
        b.extend_from_slice(&h.to_le_bytes());
        colour.iter().for_each(|c| b.extend_from_slice(&c.to_le_bytes()));
        b.push(alpha as u8);
        self.record(0x01, &b)
    }

    /// OUTPUT: format, quality, keep, frames; the rest at their defaults; colours and loops.
    #[allow(clippy::too_many_arguments)]
    pub fn output(&mut self, format: u8, quality: u8, keep: u8, frames: u8, colours: u16, loops: i32, icons: &[u16]) -> &mut Writer {
        let mut b = vec![format, quality, keep, frames, 0, 0, 1, 2, 1, 0];
        b.extend_from_slice(&colours.to_le_bytes());
        b.push(2);
        b.extend_from_slice(&loops.to_le_bytes());
        b.push(icons.len() as u8);
        icons.iter().for_each(|s| b.extend_from_slice(&s.to_le_bytes()));
        self.record(0x02, &b)
    }

    pub fn frames(&mut self, frames: &[(u16, u32, u32)]) -> &mut Writer {
        let mut b = (frames.len() as u32).to_le_bytes().to_vec();
        for &(i, f, d) in frames {
            b.extend_from_slice(&i.to_le_bytes());
            b.extend_from_slice(&f.to_le_bytes());
            b.extend_from_slice(&d.to_le_bytes());
        }
        self.record(0x03, &b)
    }

    pub fn u32s(&mut self, tag: u8, v: &[u32], tail: &[u8]) -> &mut Writer {
        let mut b: Vec<u8> = v.iter().flat_map(|x| x.to_le_bytes()).collect();
        b.extend_from_slice(tail);
        self.record(tag, &b)
    }

    pub fn shape(&mut self, colour: [f32; 4], rect: [f64; 4]) -> &mut Writer {
        let mut b = vec![0, 3];
        b.extend_from_slice(&1f32.to_le_bytes());
        colour.iter().for_each(|c| b.extend_from_slice(&c.to_le_bytes()));
        b.push(0);
        b.extend_from_slice(&0f64.to_le_bytes());
        b.extend_from_slice(&1u32.to_le_bytes());
        b.push(6);
        rect.iter().for_each(|v| b.extend_from_slice(&v.to_le_bytes()));
        self.record(0x20, &b)
    }

    pub fn layer(&mut self, input: u16, x: i32, y: i32, ops: &[u8]) -> &mut Writer {
        let mut b = input.to_le_bytes().to_vec();
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(&x.to_le_bytes());
        b.extend_from_slice(&y.to_le_bytes());
        b.extend_from_slice(&[0, 3]);
        b.extend_from_slice(&1f32.to_le_bytes());
        b.extend_from_slice(ops);
        self.record(0x22, &b)
    }

    pub fn text(&mut self, text: &str, x: f64, y: f64) -> &mut Writer {
        let mut b = Vec::new();
        [x, y, 20.0, 0.0].iter().for_each(|v| b.extend_from_slice(&v.to_le_bytes()));
        b.push(0);
        [1f32, 1.0, 1.0, 1.0].iter().for_each(|c| b.extend_from_slice(&c.to_le_bytes()));
        b.extend_from_slice(&[0, 3]);
        b.extend_from_slice(&1f32.to_le_bytes());
        b.extend_from_slice(&0u16.to_le_bytes());
        b.extend_from_slice(&(text.len() as u32).to_le_bytes());
        b.extend_from_slice(text.as_bytes());
        self.record(0x25, &b)
    }
}

fn photo(w: usize, h: usize, seed: u8) -> Picture {
    let data = (0..w * h)
        .flat_map(|i| {
            let (x, y) = ((i % w) as f64, (i / w) as f64);
            [(128.0 + 90.0 * (x / 13.0).sin() * (y / 17.0).cos()) as u8 ^ seed, (x * 255.0 / w as f64) as u8, (y * 255.0 / h as f64) as u8]
        })
        .collect();
    Picture::from_u8(w, h, PixelFormat::new(Layout::Rgb, 8), data).unwrap()
}

/// A camera JPEG: turned a quarter (EXIF 6), with a GPS directory.
fn camera_jpeg() -> (Vec<u8>, Picture) {
    let p = photo(64, 48, 0);
    let exif = crate::metadata::exif::only_orientation(Orientation::Rotate90);
    let mut m = Metadata::default().with_exif(exif);
    m.xmp = Some(b"<x:xmpmeta/>".to_vec());
    let jpeg = crate::formats::jpeg::write(&p.view(), &m, &crate::formats::jpeg::Options { quality: 95, ..Default::default() }).unwrap();
    let decoded = crate::formats::read(&jpeg, &Limits::DEFAULT).unwrap().picture;
    (jpeg, decoded)
}

fn read(file: &[u8]) -> crate::formats::Decoded {
    crate::formats::read(file, &Limits::DEFAULT).unwrap()
}

/// A platform that decodes "FAKEHEIF" files to a 32 × 24 picture, encodes HEIC as a PNG with a
/// marker, finds the subject in the left half, and sets text as one box per character.
struct Fake {
    encoded: Mutex<Vec<(usize, usize, Metadata)>>,
}

impl Platform for Fake {
    fn decode(&self, data: &[u8], max_pixels: usize) -> Result<crate::formats::Decoded, Error> {
        if detect(data) != Some(ImageFormat::Heif) {
            return Err(Error::Unsupported("format"));
        }
        let p = if max_pixels > 0 && max_pixels < 32 * 24 { photo(16, 12, 0) } else { photo(32, 24, 0) };
        let rgba = Picture::from_u8(p.width, p.height, PixelFormat::new(Layout::Rgba, 8), crate::raster::rgba8(&p.view()).unwrap().concat()).unwrap();
        Ok(crate::formats::Decoded { picture: rgba, metadata: Metadata { orientation: Orientation::Rotate180, ..Default::default() }, damage: None })
    }

    fn encode_heic(&self, picture: &PictureRef<'_>, metadata: &Metadata, _quality: u8) -> Result<Vec<u8>, Error> {
        self.encoded.lock().unwrap().push((picture.width, picture.height, metadata.clone()));
        Ok(b"HEIC".to_vec())
    }

    fn subject_matte(&self, picture: &PictureRef<'_>) -> Result<Picture, Error> {
        let (w, h) = (picture.width, picture.height);
        Ok(Picture::from_u8(w, h, PixelFormat::new(Layout::Gray, 8), (0..w * h).map(|i| if i % w < w / 2 { 255 } else { 0 }).collect()).unwrap())
    }

    fn text_path(&self, text: &str, _font: &str, size: f64, _max_width: f64, _align: TextAlign) -> Result<crate::compose::Path, Error> {
        let mut p = crate::compose::Path::new();
        for i in 0..text.chars().count() {
            p.extend(&crate::compose::Path::rect(i as f64 * size, 0.0, size * 0.8, size));
        }
        Ok(p)
    }
}

fn fake() -> Fake {
    Fake { encoded: Mutex::new(Vec::new()) }
}

fn run1(recipe: &[u8], inputs: &[&[u8]]) -> Result<Vec<u8>, Error> {
    let r = parse(recipe).expect("a valid recipe");
    let inputs: Vec<Input<'_>> = inputs.iter().enumerate().map(|(i, d)| Input { data: d, id: i as u64 }).collect();
    run(&r, &inputs, &fake(), &(), Job::default()).map(|mut v| v.remove(0))
}

#[test]
fn reads_what_the_writer_writes_and_refuses_the_rest() {
    let mut w = Writer::new();
    w.input(0, 0).output(1, 90, 1, 0, 0, -1, &[]).record(0x12, &[0]).u32s(0x10, &[1, 2, 30, 20], &[]).u32s(0x11, &[15, 10], &[4, 0]);
    let r = parse(&w.out).unwrap();
    assert_eq!(r.base, Base::Input { input: 0, frame: 0 });
    let o = r.output.as_ref().unwrap();
    assert_eq!((o.format, o.quality, o.keep, o.frames, o.loops), (Format::Jpeg, 90, Keep::NoLocation, Frames::Still, None));
    assert_eq!(r.steps.len(), 3);
    assert_eq!(r.steps[0], Step::Orient(None));
    assert_eq!(r.steps[1], Step::Crop { x: 1, y: 2, width: 30, height: 20 });
    // Every cut and every changed byte is an error or a recipe, never a crash.
    for n in 0..w.out.len() {
        let _ = parse(&w.out[..n]);
        let mut bad = w.out.clone();
        bad[n] ^= 0xA5;
        let _ = parse(&bad);
    }
    assert!(parse(b"DVIR\x02\0\0\0").is_err());
    assert_eq!(parse(&Writer::new().out), Err(RecipeError("a recipe without a base")));
    // Two bases, an unknown operation, a zero-size crop.
    assert!(parse(&Writer::new().input(0, 0).input(0, 0).out).is_err());
    assert!(parse(&Writer::new().input(0, 0).record(0x7F, &[]).out).is_err());
    assert!(parse(&Writer::new().input(0, 0).u32s(0x10, &[0, 0, 0, 5], &[]).out).is_err());
    // A longer body (a later version's fields) is read; a shorter one isn't.
    assert!(parse(&Writer::new().input(0, 0).u32s(0x10, &[0, 0, 4, 5, 9], &[]).out).is_ok());
    assert!(parse(&Writer::new().input(0, 0).u32s(0x10, &[0, 0, 4], &[]).out).is_err());
}

/// The chain the Dart layer's encoder writes with every operation (dovo_render's shared fixture,
/// compared byte for byte there): read here as the Dart side means it.
#[test]
fn reads_the_dart_layers_chain_of_every_operation() {
    use crate::color::{Intent, Space};
    use crate::compose::{Blend, FillRule, Operator};
    let data = include_bytes!("../../../../../dovo_render/test_fixtures/image/chain_v1.dvir");
    let r = parse(data).unwrap();
    assert_eq!(r.base, Base::Input { input: 0, frame: 0 });
    let o = r.output.as_ref().unwrap();
    assert_eq!((o.format, o.quality, o.keep, o.frames, o.colours, o.loops), (Format::Png, 80, Keep::ColourOnly, Frames::Animation, 64, Some(0)));
    assert_eq!(o.icon_sizes, [16, 32]);
    assert_eq!(r.frames, [FrameRef { input: 0, frame: 0, delay_ms: 100 }, FrameRef { input: 1, frame: 3, delay_ms: 40 }]);
    let kinds: Vec<String> = r.steps.iter().map(|s| format!("{s:?}").split([' ', '(', '{']).next().unwrap_or_default().to_owned()).collect();
    assert_eq!(kinds, ["Orient", "Crop", "Resize", "Orient", "Rotate", "Perspective", "Warp", "Convert", "Profile", "Lut", "Shape", "Shadow", "Layer", "Matte", "Subject", "Text"]);
    assert_eq!(r.steps[1], Step::Crop { x: 2, y: 3, width: 100, height: 80 });
    assert_eq!(r.steps[3], Step::Orient(Some(Orientation::Rotate90)));
    assert!(matches!(r.steps[4], Step::Rotate { degrees: 12.5, expand: false, .. }));
    assert!(matches!(r.steps[5], Step::Perspective { size: Some((40, 30)), .. }));
    assert_eq!(r.steps[7], Step::Convert { space: Space::DisplayP3, intent: Intent::RelativeColorimetric });
    match &r.steps[10] {
        Step::Shape { colour, paint, .. } => {
            assert_eq!(*colour, [0.0, 0.5, 1.0, 1.0]);
            assert_eq!((paint.blend, paint.operator, paint.opacity), (Blend::Multiply, Operator::SourceOver, 0.5));
        }
        s => panic!("{s:?}"),
    }
    assert!(matches!(&r.steps[11], Step::Shadow { dx: 2.0, dy: 3.0, sigma: 4.0, rule: FillRule::NonZero, .. }));
    match &r.steps[12] {
        Step::Layer { input: 1, frame: 2, x: -3, y: 4, paint, steps } => {
            assert_eq!(paint.operator, Operator::SourceAtop);
            assert!(matches!(steps[..], [Step::Resize { width: 10, height: 10, .. }]));
        }
        s => panic!("{s:?}"),
    }
    assert!(matches!(r.steps[13], Step::Matte { input: 1, invert: true, .. }));
    assert_eq!(r.steps[14], Step::Subject { invert: true, text: true });
    match &r.steps[15] {
        Step::Text { text, font, size, x, y, max_width, align, .. } => {
            assert_eq!((text.as_str(), font.as_str(), *size, *x, *y, *max_width, *align), ("Dovo ÄÖ", "Figtree", 20.0, 4.0, 5.0, 100.0, TextAlign::Centre));
        }
        s => panic!("{s:?}"),
    }
}

#[test]
fn saves_a_camera_photo_upright_smaller_and_without_its_location() {
    let (jpeg, decoded) = camera_jpeg();
    let mut w = Writer::new();
    w.input(0, 0).output(2, 90, 1, 0, 0, -1, &[]).record(0x12, &[0]).u32s(0x11, &[24, 32], &[5, 0]);
    let png = run1(&w.out, &[&jpeg]).unwrap();
    assert_eq!(detect(&png), Some(ImageFormat::Png));
    let d = read(&png);
    assert_eq!((d.picture.width, d.picture.height), (24, 32));
    // The pixels are turned, so the file says upright, and keeps no location.
    assert_eq!(d.metadata.orientation, Orientation::Normal);
    assert!(!crate::metadata::exif::has_location(d.metadata.exif.as_deref().unwrap_or_default()));
    // The same as the operations by hand.
    let l = Limits::DEFAULT;
    let upright = crate::geometry::orient(&decoded.view(), Orientation::Rotate90, &l).unwrap();
    let want = crate::geometry::resize(&upright.view(), 24, 32, ResizeOptions { filter: Filter::Area, linear_light: false }, &l).unwrap();
    assert_eq!(d.picture, want);
    // Every output format.
    for (format, magic) in [(1u8, ImageFormat::Jpeg), (3, ImageFormat::Gif), (4, ImageFormat::Bmp), (5, ImageFormat::Tiff)] {
        let mut w = Writer::new();
        w.input(0, 0).output(format, 80, 2, 0, 0, -1, &[]).record(0x12, &[0]);
        let file = run1(&w.out, &[&jpeg]).unwrap();
        assert_eq!(detect(&file), Some(magic));
        let d = read(&file);
        assert_eq!((d.picture.width, d.picture.height), (48, 64), "{magic:?}");
        assert!(d.metadata.exif.is_none());
    }
    let mut w = Writer::new();
    w.input(0, 0).output(6, 80, 0, 0, 0, -1, &[16, 32]);
    let ico = run1(&w.out, &[&jpeg]).unwrap();
    assert_eq!(crate::formats::ico::info(&ico).unwrap().entries.len(), 2);
    // A palette of 8 colours.
    let mut w = Writer::new();
    w.input(0, 0).output(2, 80, 0, 0, 8, -1, &[]);
    let d = read(&run1(&w.out, &[&jpeg]).unwrap());
    let colours: std::collections::HashSet<[u8; 4]> = crate::raster::rgba8(&d.picture.view()).unwrap().into_iter().collect();
    assert!(colours.len() <= 8);
}

#[test]
fn composes_canvases_layers_shapes_text_and_subjects() {
    let (jpeg, _) = camera_jpeg();
    let small = photo(10, 10, 9);
    let png = crate::formats::png::write(&small.view(), &Metadata::default(), &Default::default()).unwrap();
    let mut layer_ops = Writer::new();
    layer_ops.out.clear();
    layer_ops.u32s(0x11, &[20, 20], &[4, 0]);
    let mut w = Writer::new();
    w.canvas(100, 80, [1.0, 1.0, 1.0, 1.0], false)
        .output(2, 90, 0, 0, 0, -1, &[])
        .layer(1, 5, 5, &layer_ops.out)
        .shape([1.0, 0.0, 0.0, 1.0], [60.0, 10.0, 20.0, 20.0])
        .text("ab", 10.0, 50.0);
    let d = read(&run1(&w.out, &[&jpeg, &png]).unwrap());
    assert_eq!((d.picture.width, d.picture.height, d.picture.format.layout), (100, 80, Layout::Rgb));
    let px = |x: usize, y: usize| d.picture.plane_u8(0).unwrap().row(y)[x * 3..x * 3 + 3].to_vec();
    assert_eq!(px(1, 1), [255, 255, 255]);
    assert_eq!(px(70, 20), [255, 0, 0]);
    assert_eq!(px(15, 60), [255, 255, 255]);
    assert_ne!(px(15, 15), [255, 255, 255]);
    // The subject keeps the left half; the background (inverted) the right.
    for (invert, left, right) in [(0u8, 255u8, 0u8), (1, 0, 255)] {
        let mut w = Writer::new();
        w.input(0, 0).output(2, 90, 0, 0, 0, -1, &[]).record(0x24, &[invert]);
        let d = read(&run1(&w.out, &[&jpeg]).unwrap());
        assert_eq!(d.picture.format.layout, Layout::Rgba);
        let a = |x: usize| d.picture.plane_u8(0).unwrap().row(20)[x * 4 + 3];
        assert_eq!((a(2), a(61)), (left, right));
    }
    // Without a platform, text and subjects are unsupported.
    let r = parse(&Writer::new().input(0, 0).output(2, 90, 0, 0, 0, -1, &[]).record(0x24, &[0]).out).unwrap();
    assert_eq!(run(&r, &[Input { data: &jpeg, id: 0 }], &NoPlatform, &(), Job::default()).err(), Some(Error::Unsupported("finding the subject")));
}

#[test]
fn makes_and_splits_animations() {
    let pngs: Vec<Vec<u8>> = (0..3).map(|i| crate::formats::png::write(&photo(30, 20, i * 40).view(), &Metadata::default(), &Default::default()).unwrap()).collect();
    let inputs: Vec<&[u8]> = pngs.iter().map(|v| v.as_slice()).collect();
    for format in [3u8, 2] {
        let mut w = Writer::new();
        w.input(0, 0).output(format, 90, 0, 1, 64, 0, &[]).frames(&[(0, 0, 100), (1, 0, 200), (2, 0, 300)]);
        let file = run1(&w.out, &inputs).unwrap();
        let p = crate::formats::probe::probe(&file).unwrap();
        assert_eq!((p.frames, p.animated, p.duration_ms, p.loops, p.width), (3, true, 600, Some(0), 30), "{format}");
        // Every frame of it in a file of its own, through the chain.
        let mut w = Writer::new();
        w.input(0, 0).output(2, 90, 0, 2, 0, -1, &[]).u32s(0x11, &[15, 10], &[4, 0]);
        let r = parse(&w.out).unwrap();
        let files = run(&r, &[Input { data: &file, id: 7 }], &NoPlatform, &(), Job::default()).unwrap();
        assert_eq!(files.len(), 3);
        assert!(files.iter().all(|f| (read(f).picture.width, read(f).picture.height) == (15, 10)));
        // A frame of it as the base.
        let mut w = Writer::new();
        w.input(0, 2).output(2, 90, 0, 0, 0, -1, &[]);
        let third = read(&run1(&w.out, &[&file]).unwrap()).picture;
        assert_eq!((third.width, third.height), (30, 20));
        assert!(run1(&Writer::new().input(0, 3).output(2, 90, 0, 0, 0, -1, &[]).out, &[&file]).is_err());
    }
    // Frames of other sizes are fitted into the first's.
    let big = crate::formats::png::write(&photo(60, 60, 1).view(), &Metadata::default(), &Default::default()).unwrap();
    let mut w = Writer::new();
    w.input(0, 0).output(3, 90, 0, 1, 0, -1, &[]).frames(&[(0, 0, 50), (1, 0, 50)]);
    let gif = run1(&w.out, &[&pngs[0], &big]).unwrap();
    assert_eq!(crate::formats::probe::probe(&gif).unwrap().frames, 2);
    // JPEG has no animations.
    assert!(run1(&Writer::new().input(0, 0).output(1, 90, 0, 1, 0, -1, &[]).frames(&[(0, 0, 50)]).out, &inputs).is_err());
}

/// Each frame `wanted` names (input, frame) of `inputs` saved through the chain as a PNG of its own,
/// in one recipe, and the same frames saved one recipe each (the frame as the base).
/// Resized to 15 × 10 when `small`, else at full size.
fn frames_both_ways(inputs: &[&[u8]], wanted: &[(u16, u32)], small: bool) -> (Vec<Vec<u8>>, Vec<Vec<u8>>) {
    let chain = |w: &mut Writer| {
        if small {
            w.u32s(0x11, &[15, 10], &[4, 0]);
        }
    };
    let list: Vec<(u16, u32, u32)> = wanted.iter().map(|&(i, f)| (i, f, 100)).collect();
    let mut w = Writer::new();
    w.input(0, 0).output(2, 90, 0, 2, 0, -1, &[]);
    chain(&mut w);
    w.frames(&list);
    let r = parse(&w.out).unwrap();
    let ins: Vec<Input<'_>> = inputs.iter().enumerate().map(|(i, d)| Input { data: d, id: i as u64 }).collect();
    let together = run(&r, &ins, &NoPlatform, &(), Job::default()).unwrap();
    let alone = wanted
        .iter()
        .map(|&(i, f)| {
            let mut w = Writer::new();
            w.input(i, f).output(2, 90, 0, 0, 0, -1, &[]);
            chain(&mut w);
            run(&parse(&w.out).unwrap(), &ins, &NoPlatform, &(), Job::default()).unwrap().remove(0)
        })
        .collect();
    (together, alone)
}

#[test]
fn picked_frames_of_an_animation_come_from_one_pass_and_match_each_frame_alone() {
    // Two animations whose frames differ in part only, so each frame is drawn over the last.
    let stills: Vec<Vec<u8>> = (0..7)
        .map(|i| {
            let data = (0..30 * 20)
                .flat_map(|k| {
                    let (x, y) = (k % 30, k / 30);
                    let square = (2..8).contains(&y) && (3 * i as usize..3 * i as usize + 6).contains(&x);
                    if square { [255, 40 * i, 0] } else { [(x * 8) as u8, (y * 12) as u8, 90] }
                })
                .collect();
            let p = Picture::from_u8(30, 20, PixelFormat::new(Layout::Rgb, 8), data).unwrap();
            crate::formats::png::write(&p.view(), &Metadata::default(), &Default::default()).unwrap()
        })
        .collect();
    let refs: Vec<&[u8]> = stills.iter().map(|v| v.as_slice()).collect();
    let animation = |format: u8| {
        let mut w = Writer::new();
        w.input(0, 0).output(format, 90, 0, 1, 0, 0, &[]).frames(&(0..7).map(|i| (i, 0, 50)).collect::<Vec<_>>());
        run1(&w.out, &refs).unwrap()
    };
    let (gif, apng) = (animation(3), animation(2));
    assert_eq!(detect(&apng), Some(ImageFormat::Apng));
    for (name, file) in [("gif", &gif), ("apng", &apng)] {
        for wanted in [
            vec![(0, 0), (0, 2), (0, 4), (0, 6)],
            vec![(0, 1), (0, 4)],
            vec![(0, 2), (0, 3), (0, 4)],
            (0..7).map(|f| (0, f)).collect(),
            // Two inputs one after the other, then back to the first (three runs).
            vec![(0, 1), (0, 5), (1, 0), (1, 6), (0, 3)],
            // Out of order: a run each.
            vec![(0, 5), (0, 2), (0, 2)],
        ] {
            let (together, alone) = frames_both_ways(&[file, file], &wanted, true);
            assert_eq!(together.len(), wanted.len(), "{name} {wanted:?}");
            for (k, (a, b)) in together.iter().zip(&alone).enumerate() {
                assert!(a == b, "{name} {wanted:?}: frame {k} differs");
            }
        }
        // A frame past the end is refused.
        let mut w = Writer::new();
        w.input(0, 0).output(2, 90, 0, 2, 0, -1, &[]).frames(&[(0, 2, 100), (0, 9, 100)]);
        assert!(run(&parse(&w.out).unwrap(), &[Input { data: file, id: 0 }], &NoPlatform, &(), Job::default()).is_err(), "{name}");
    }
}

/// The animated GIFs, APNGs and WebPs of the test media: every other frame, every third and the
/// middle third, each from one pass, match each frame saved alone, at full size.
///
///     DOVO_TEST_MEDIA=~/Desktop/vecvel/dovo-test-media cargo test --release -p dovo_image -- --ignored picked_frames_of_real
#[test]
#[ignore = "needs DOVO_TEST_MEDIA"]
fn picked_frames_of_real_animations_match_each_frame_alone() {
    let suites = std::path::PathBuf::from(std::env::var_os("DOVO_TEST_MEDIA").expect("DOVO_TEST_MEDIA")).join("image/suites");
    let mut checked = Vec::new();
    for dir in ["gif", "apng", "webp-gen", "webp-testdata"] {
        let Ok(entries) = std::fs::read_dir(suites.join(dir)) else { continue };
        let mut paths: Vec<_> = entries.filter_map(|e| e.ok().map(|e| e.path())).collect();
        paths.sort();
        for path in paths {
            let Ok(data) = std::fs::read(&path) else { continue };
            let Ok(p) = crate::formats::probe::probe(&data) else { continue };
            if !p.animated || p.frames < 3 {
                continue;
            }
            // A damaged or refused file is the readers' concern, not this one's.
            if crate::formats::read(&data, &Limits::DEFAULT).is_err() {
                continue;
            }
            // The probe counts the frames the reader gives.
            let Ok(held) = animation_frames(&data, 0, usize::MAX, 1, Job::default()) else { continue };
            assert_eq!(held.len(), p.frames as usize, "{}: frames", path.display());
            let n = p.frames.min(60);
            for wanted in [(0..n).step_by(2).collect::<Vec<_>>(), (1..n).step_by(3).collect(), (n / 3..2 * n / 3).collect()] {
                let wanted: Vec<(u16, u32)> = wanted.into_iter().map(|f| (0, f)).collect();
                let (together, alone) = frames_both_ways(&[&data], &wanted, false);
                for (k, (a, b)) in together.iter().zip(&alone).enumerate() {
                    assert!(a == b, "{}: frame {:?} differs", path.display(), wanted[k]);
                }
            }
            checked.push(p.format);
        }
    }
    for format in [ImageFormat::Gif, ImageFormat::Apng, ImageFormat::WebP] {
        let count = checked.iter().filter(|&&f| f == format).count();
        eprintln!("{format:?}: {count} animations checked");
        assert!(count > 0, "no {format:?} animations in {}", suites.display());
    }
}

/// Every other frame of a long animation (300 frames of 480 × 270 made here, or `DOVO_LONG_GIF`):
/// one pass against decoding from the start for each frame (how picked frames were read before).
///
///     cargo test --release -p dovo_image -- --ignored picked_frames_speed --nocapture
#[test]
#[ignore = "a timing"]
fn picked_frames_speed() {
    let (data, path) = match std::env::var_os("DOVO_LONG_GIF") {
        Some(path) => (std::fs::read(&path).unwrap(), path.to_string_lossy().into_owned()),
        None => {
            let (w, h) = (480, 270);
            let mut g = crate::formats::gif::Writer::new(w, h, crate::formats::gif::Options { colours: 256, loops: Some(0), ..Default::default() }, &Limits::DEFAULT).unwrap();
            for t in 0..300 {
                let d = (0..w * h).flat_map(|k| {
                    let (x, y) = (k % w, k / w);
                    let square = (x + 1000 - 3 * t) % 160 < 40 && (y + t) % 90 < 30;
                    if square { [250, 200, 30, 255] } else { [(x / 2) as u8, (y * 255 / h) as u8, 120, 255] }
                });
                g.add(&Picture::from_u8(w, h, PixelFormat::new(Layout::Rgba, 8), d.collect()).unwrap().view(), 4).unwrap();
            }
            (g.finish().unwrap(), "300 frames made here".to_string())
        }
    };
    let p = crate::formats::probe::probe(&data).unwrap();
    let wanted: Vec<(u16, u32)> = (0..p.frames).step_by(2).map(|f| (0, f)).collect();
    let t = std::time::Instant::now();
    let (together, alone) = frames_both_ways(&[&data], &wanted, true);
    let both = t.elapsed();
    assert_eq!(together, alone);
    let list: Vec<(u16, u32, u32)> = wanted.iter().map(|&(i, f)| (i, f, 100)).collect();
    let mut w = Writer::new();
    w.input(0, 0).output(2, 90, 0, 2, 0, -1, &[]).u32s(0x11, &[15, 10], &[4, 0]).frames(&list);
    let r = parse(&w.out).unwrap();
    let t = std::time::Instant::now();
    run(&r, &[Input { data: &data, id: 0 }], &NoPlatform, &(), Job::default()).unwrap();
    let one_pass = t.elapsed();
    eprintln!(
        "{}: {} frames, {}x{}, every other frame ({}): one pass {:.1} ms, each from the start {:.1} ms",
        path,
        p.frames,
        p.width,
        p.height,
        wanted.len(),
        one_pass.as_secs_f64() * 1e3,
        (both.saturating_sub(one_pass)).as_secs_f64() * 1e3
    );
}

#[test]
fn heif_goes_through_the_platform_both_ways() {
    // A 32 × 24 HEIF turned a quarter anticlockwise and mirrored; the platform says its pixels
    // are turned half round (the platform's word on its pixels is taken).
    let heif = crate::formats::heif::tests::sample_sized(32, 24);
    let mut w = Writer::new();
    w.input(0, 0).output(2, 80, 0, 0, 0, -1, &[]).record(0x12, &[0]);
    let d = read(&run1(&w.out, &[&heif]).unwrap());
    let want = crate::geometry::orient(&photo(32, 24, 0).view(), Orientation::Rotate180, &Limits::DEFAULT).unwrap();
    assert_eq!(crate::raster::rgba8(&d.picture.view()).unwrap(), crate::raster::rgba8(&want.view()).unwrap());
    // A preview asks for a smaller copy and gets the same picture, smaller.
    let r = parse(&w.out).unwrap();
    let (p, _) = preview(&r, &[Input { data: &heif, id: 0 }], 150, &fake(), &(), Job::default()).unwrap();
    assert!(p.width * p.height <= 160);
    assert!(run1(&w.out, &[b"not a picture"]).is_err());
    let (jpeg, _) = camera_jpeg();
    let platform = fake();
    let r = parse(&Writer::new().input(0, 0).output(7, 80, 1, 0, 0, -1, &[]).record(0x12, &[0]).out).unwrap();
    let out = run(&r, &[Input { data: &jpeg, id: 0 }], &platform, &(), Job::default()).unwrap();
    assert_eq!(out, vec![b"HEIC".to_vec()]);
    let encoded = platform.encoded.lock().unwrap();
    assert_eq!((encoded[0].0, encoded[0].1), (48, 64));
    assert!(!crate::metadata::exif::has_location(encoded[0].2.exif.as_deref().unwrap_or_default()));
}

#[test]
fn previews_and_cancels() {
    let (jpeg, _) = camera_jpeg();
    let r = parse(&Writer::new().input(0, 0).record(0x12, &[0]).out).unwrap();
    let inputs = [Input { data: &jpeg, id: 0 }];
    let (p, report) = preview(&r, &inputs, 300, &NoPlatform, &(), Job::default()).unwrap();
    assert_eq!((p.width, p.height), (report.width, report.height));
    assert!(p.width * p.height <= 320 && p.height > p.width);
    // A preview needs no output; a run does.
    assert_eq!(run(&r, &inputs, &NoPlatform, &(), Job::default()).err(), Some(Error::Recipe("a recipe without an output")));
    let cancel = AtomicBool::new(true);
    let r = parse(&Writer::new().input(0, 0).output(2, 90, 0, 0, 0, -1, &[]).out).unwrap();
    let job = Job { cancel: Some(&cancel), ..Job::default() };
    assert_eq!(run(&r, &inputs, &NoPlatform, &(), job).err(), Some(Error::Op(crate::raster::OpError::Cancelled)));
    // Inputs the recipe names but wasn't given.
    let r = parse(&Writer::new().input(3, 0).output(2, 90, 0, 0, 0, -1, &[]).out).unwrap();
    assert!(matches!(run(&r, &inputs, &NoPlatform, &(), Job::default()), Err(Error::Recipe(_))));
}
