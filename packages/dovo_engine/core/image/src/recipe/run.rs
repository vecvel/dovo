//! Running a recipe: its inputs resolved (files the engine reads, files the platform decodes,
//! frames of animations), its operations made into a pipeline chain, and the result saved band by
//! band where the writer takes bands.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::Path as FsPath;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use dovo_base::pixels::{Format as PixelFormat, Layout, Limits, Picture, PictureRef};
use dovo_draw::Path;

use super::{Base, Format, FrameRef, Frames, Output, Recipe, Step};
use crate::color::{Profile, Space, Transform};
use crate::formats::detect::ImageFormat;
use crate::formats::probe::probe;
use crate::formats::{self, Band, Flow};
use crate::geometry::resize::{Filter, Options as ResizeOptions, fit};
use crate::geometry::warp::{Edge, Homography};
use crate::metadata::{Metadata, Orientation, exif};
use crate::pipeline::{self, Collect, Op, Pipeline, Report, Sink, Source};
use crate::raster::OpError;

/// Why a recipe couldn't run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The recipe asks for something its inputs don't have (a missing input or frame) or that
    /// can't go together (an animation saved as JPEG).
    Recipe(&'static str),
    /// An input couldn't be read, or the result couldn't be written.
    File(formats::Error),
    /// An operation couldn't run, or the job was cancelled (`OpError::Cancelled`).
    Op(OpError),
    /// The scratch folder couldn't be used.
    Scratch(std::io::ErrorKind),
    /// The platform has no way to do this (decode HEIF, find a subject, lay out text).
    Unsupported(&'static str),
    /// The platform tried and failed.
    Platform(&'static str),
}

impl From<formats::Error> for Error {
    fn from(e: formats::Error) -> Error {
        Error::File(e)
    }
}

impl From<OpError> for Error {
    fn from(e: OpError) -> Error {
        Error::Op(e)
    }
}

impl From<dovo_draw::Error> for Error {
    fn from(e: dovo_draw::Error) -> Error {
        Error::Op(e.into())
    }
}

impl From<pipeline::Error> for Error {
    fn from(e: pipeline::Error) -> Error {
        match e {
            pipeline::Error::File(e) => Error::File(e),
            pipeline::Error::Op(e) => Error::Op(e),
            pipeline::Error::Scratch(e) => Error::Scratch(e),
        }
    }
}

impl From<dovo_base::pixels::PictureError> for Error {
    fn from(e: dovo_base::pixels::PictureError) -> Error {
        Error::Op(OpError::TooLarge(e))
    }
}

/// How a text block's lines line up.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextAlign {
    Start,
    Centre,
    End,
}

/// What the platform does that the engine leaves to it: HEIF (hardware HEVC), finding a picture's
/// subject, and laying out text. Calls come from any thread.
pub trait Platform: Sync {
    /// Decodes a file the engine has no reader for, as stored (not turned upright): 8-bit RGBA,
    /// with the metadata whose orientation says how to show those pixels. `max_pixels` (0: full
    /// size) lets it decode a smaller copy for a preview.
    fn decode(&self, data: &[u8], max_pixels: usize) -> Result<formats::Decoded, Error>;
    /// A HEIC file of an 8-bit gray or RGB(A) picture, with `metadata` as it is to be kept.
    fn encode_heic(&self, picture: &PictureRef<'_>, metadata: &Metadata, quality: u8) -> Result<Vec<u8>, Error>;
    /// An 8-bit gray matte of the picture's subject, the picture's size: 255 on the subject.
    fn subject_matte(&self, picture: &PictureRef<'_>) -> Result<Picture, Error>;
    /// All of the picture's subject, then each thing in front on its own (a person, an animal, an
    /// object): 8-bit gray mattes of the picture's size.
    fn subject_things(&self, _picture: &PictureRef<'_>) -> Result<Vec<Picture>, Error> {
        Err(Error::Unsupported("finding things in front"))
    }
    /// Where the picture has text: an 8-bit gray matte of its size, 255 over each line found.
    fn text_regions(&self, _picture: &PictureRef<'_>) -> Result<Picture, Error> {
        Err(Error::Unsupported("finding text"))
    }
    /// The outlines of `text` set in `font` (a font file's path, or a font's name; empty: the
    /// system font) at `size` pixels, its first line's top at 0, lines broken at `max_width`
    /// (0: only at line breaks) and aligned within the widest line or `max_width`.
    fn text_path(&self, text: &str, font: &str, size: f64, max_width: f64, align: TextAlign) -> Result<Path, Error>;
}

/// No platform: HEIF, subjects and text are unsupported (tests, the Mac tools).
pub struct NoPlatform;

impl Platform for NoPlatform {
    fn decode(&self, _: &[u8], _: usize) -> Result<formats::Decoded, Error> {
        Err(Error::Unsupported("reading this format"))
    }
    fn encode_heic(&self, _: &PictureRef<'_>, _: &Metadata, _: u8) -> Result<Vec<u8>, Error> {
        Err(Error::Unsupported("writing HEIC"))
    }
    fn subject_matte(&self, _: &PictureRef<'_>) -> Result<Picture, Error> {
        Err(Error::Unsupported("finding the subject"))
    }
    fn text_path(&self, _: &str, _: &str, _: f64, _: f64, _: TextAlign) -> Result<Path, Error> {
        Err(Error::Unsupported("text"))
    }
}

/// Pictures worked out once and reused while a recipe is edited (a layer's picture, a subject's
/// matte), by a key of everything they depend on.
pub trait Cache: Sync {
    fn get(&self, key: u64) -> Option<Arc<Picture>>;
    fn put(&self, key: u64, picture: Arc<Picture>);
}

impl Cache for () {
    fn get(&self, _: u64) -> Option<Arc<Picture>> {
        None
    }
    fn put(&self, _: u64, _: Arc<Picture>) {}
}

/// A picture file handed to a recipe: its bytes and an identity for the cache (the same bytes
/// always under the same identity).
#[derive(Clone, Copy, Debug)]
pub struct Input<'a> {
    pub data: &'a [u8],
    pub id: u64,
}

/// How a recipe runs.
#[derive(Clone, Copy, Default)]
pub struct Job<'a> {
    pub limits: Limits,
    /// A folder for tiles of steps that read out of order.
    pub scratch: Option<&'a FsPath>,
    pub cancel: Option<&'a AtomicBool>,
    /// The share of the work done, 0 to 1.
    pub progress: Option<&'a (dyn Fn(f32) + Sync)>,
}

/// Largest picture the subject is looked for in: the platform's models work on much less.
const SUBJECT_PIXELS: usize = 2_000_000;

struct Ctx<'a> {
    inputs: &'a [Input<'a>],
    platform: &'a dyn Platform,
    cache: &'a dyn Cache,
    job: Job<'a>,
    /// The preview's size in pixels (None: export).
    preview: Option<usize>,
}

/// An input resolved to what a chain starts from.
enum Start<'a> {
    File(&'a [u8]),
    View(PictureRef<'a>),
    Picture(Picture),
    Reduced(Picture, (usize, usize)),
    Canvas { width: usize, height: usize, format: PixelFormat, colour: [f32; 4] },
}

impl Start<'_> {
    fn source(&self) -> Source<'_> {
        match self {
            Start::File(d) => Source::File(d),
            Start::View(p) => Source::Picture(p.clone()),
            Start::Picture(p) => Source::Picture(p.view()),
            Start::Reduced(p, (w, h)) => Source::Reduced { picture: p.view(), width: *w, height: *h },
            &Start::Canvas { width, height, format, colour } => Source::Canvas { width, height, format, colour },
        }
    }
}

/// What a chain starts from, and what the input says about itself.
struct Resolved<'a> {
    start: Start<'a>,
    metadata: Metadata,
    /// The source's layout, when known before decoding.
    layout: Option<Layout>,
}

impl<'a> Ctx<'a> {
    fn input(&self, i: usize) -> Result<Input<'a>, Error> {
        self.inputs.get(i).copied().ok_or(Error::Recipe("an input the recipe wasn't given"))
    }

    fn check(&self) -> Result<(), Error> {
        if self.job.cancel.is_some_and(|c| c.load(Ordering::Relaxed)) { Err(Error::Op(OpError::Cancelled)) } else { Ok(()) }
    }

    fn options(&self) -> pipeline::Options<'a> {
        pipeline::Options { limits: self.job.limits, scratch: self.job.scratch, cancel: self.job.cancel, progress: None }
    }

    /// Input `i`'s frame `frame`.
    fn resolve(&self, i: usize, frame: usize) -> Result<Resolved<'a>, Error> {
        let input = self.input(i)?;
        let p = probe(input.data)?;
        let layout = p.pixels.map(|f| f.layout);
        if frame > 0 || (p.animated && frame_reader(p.format).is_some()) {
            if frame >= p.frames as usize {
                return Err(Error::Recipe("a frame the input doesn't have"));
            }
            let mut picture = None;
            for_frames(input.data, p.format, &self.job.limits, |index, canvas, _| {
                if index == frame {
                    picture = Some(canvas.to_picture());
                    return Flow::Stop;
                }
                Flow::Continue
            })?;
            let picture = picture.ok_or(Error::Recipe("a frame the input doesn't have"))?;
            return Ok(Resolved { start: Start::Picture(picture), metadata: p.metadata, layout: Some(Layout::Rgba) });
        }
        if native(p.format) {
            return Ok(Resolved { start: Start::File(input.data), metadata: p.metadata, layout });
        }
        // The platform decodes it, smaller for a preview (twice the preview's sides, as the
        // pipeline runs previews).
        let hint = self.preview.map_or(0, |n| n.saturating_mul(4));
        let decoded = self.platform.decode(input.data, hint)?;
        let mut metadata = p.metadata;
        metadata.orientation = decoded.metadata.orientation;
        // The platform says which space it decoded into; the file's own profile otherwise.
        if decoded.metadata.icc.is_some() {
            metadata.icc = decoded.metadata.icc;
        }
        let full = (p.width as usize, p.height as usize);
        let pic = decoded.picture;
        let start = if (pic.width, pic.height) != full && pic.width < full.0 { Start::Reduced(pic, full) } else { Start::Picture(pic) };
        Ok(Resolved { start, metadata, layout: Some(Layout::Rgba) })
    }

    fn base(&self, base: &Base) -> Result<Resolved<'a>, Error> {
        match *base {
            Base::Input { input, frame } => self.resolve(input, frame),
            Base::Canvas { width, height, colour, alpha } => Ok(Resolved {
                start: Start::Canvas { width, height, format: PixelFormat::new(if alpha { Layout::Rgba } else { Layout::Rgb }, 8), colour },
                metadata: Metadata::default(),
                layout: Some(if alpha { Layout::Rgba } else { Layout::Rgb }),
            }),
        }
    }

    /// The pipeline operations of `steps` for a source described by `r`.
    fn ops(&self, steps: &[Step], r: &Resolved<'_>, input_key: u64) -> Result<Vec<Op>, Error> {
        let mut ops = Vec::with_capacity(steps.len());
        // The colour profile the picture is in at each step.
        let gray = r.layout.is_some_and(|l| matches!(l, Layout::Gray | Layout::GrayAlpha));
        let mut profile: Option<Profile> = None;
        for (i, step) in steps.iter().enumerate() {
            self.check()?;
            let op = match step {
                &Step::Crop { x, y, width, height } => Op::Crop { x, y, width, height },
                &Step::Resize { width, height, options } => Op::Resize { width, height, options },
                &Step::Orient(o) => Op::Orient(o.unwrap_or(r.metadata.orientation)),
                &Step::Rotate { degrees, expand, sampling, edge } => Op::Rotate { degrees, expand, sampling, edge },
                &Step::Perspective { corners, size, sampling } => {
                    // The picture's size here, for corners given without one.
                    let len = |a: (f64, f64), b: (f64, f64)| (a.0 - b.0).hypot(a.1 - b.1);
                    let (w, h) = size.unwrap_or_else(|| {
                        let w = len(corners[0], corners[1]).max(len(corners[3], corners[2])).round().max(1.0);
                        let h = len(corners[0], corners[3]).max(len(corners[1], corners[2])).round().max(1.0);
                        (w as usize, h as usize)
                    });
                    let (wf, hf) = (w as f64, h as f64);
                    let map = Homography::from_points([(0.0, 0.0), (wf, 0.0), (wf, hf), (0.0, hf)], corners)
                        .ok_or(Error::Op(OpError::Invalid("corners on one line")))?;
                    Op::Warp { width: w, height: h, map, sampling, edge: Edge::Clamp }
                }
                &Step::Warp { width, height, map, sampling, edge } => Op::Warp { width, height, map, sampling, edge },
                Step::Convert { space, intent } => {
                    let from = self.profile_of(&profile, r, gray)?;
                    let to = space.profile();
                    let t = Transform::new(&from, &to, *intent)?;
                    profile = Some(to);
                    Op::Transform(Arc::new(t))
                }
                Step::Profile { icc, intent } => {
                    let from = self.profile_of(&profile, r, gray)?;
                    let to = Profile::from_icc(icc)?;
                    let t = Transform::new(&from, &to, *intent)?;
                    profile = Some(to);
                    Op::Transform(Arc::new(t))
                }
                Step::Lut(c) => Op::Lut(c.clone()),
                Step::Shape { path, rule, colour, paint } => Op::Shape { path: path.clone(), rule: *rule, colour: *colour, paint: *paint },
                Step::Shadow { path, rule, dx, dy, sigma, colour } => {
                    Op::Shadow { path: path.clone(), rule: *rule, dx: *dx, dy: *dy, sigma: *sigma, colour: *colour }
                }
                Step::Layer { input, frame, x, y, paint, steps } => {
                    let picture = self.layer(*input, *frame, steps)?;
                    Op::Overlay { picture, x: *x, y: *y, paint: *paint }
                }
                Step::Matte { input, source, invert } => {
                    let key = key(&(self.input(*input)?.id, "matte", format!("{source:?}")));
                    let matte = match self.cache.get(key) {
                        Some(m) => m,
                        None => {
                            let whole = self.layer(*input, 0, &[])?;
                            let mask = crate::raster::mask_of(&whole.view(), *source)?;
                            let m = Arc::new(Picture::from_u8(mask.width, mask.height, PixelFormat::new(Layout::Gray, 8), mask.data).ok_or(OpError::Invalid("matte"))?);
                            self.cache.put(key, m.clone());
                            m
                        }
                    };
                    Op::Matte { matte, invert: *invert }
                }
                Step::Subject { invert, text } => {
                    // The subject of the picture as the steps before leave it, found in a copy
                    // small enough for the platform's model (its edge fitted to that copy, text
                    // kept with it when asked), stretched back over it.
                    let key = key(&(input_key, "subject", *text, format!("{:?}", &steps[..i])));
                    let matte = match self.cache.get(key) {
                        Some(m) => m,
                        None => {
                            let small = self.with_source(r, |source| Pipeline::new(ops.clone()).preview(source, SUBJECT_PIXELS, &self.options()))?;
                            let m = crate::subject::matte(self.platform, &rgba8(&small.0.view())?, *text)?;
                            let m = Arc::new(m);
                            self.cache.put(key, m.clone());
                            m
                        }
                    };
                    Op::Matte { matte, invert: *invert }
                }
                Step::Text { text, font, size, x, y, max_width, align, colour, paint } => {
                    let path = self.platform.text_path(text, font, *size, *max_width, *align)?;
                    Op::Shape { path: path.transformed(&dovo_draw::Transform::translate(*x, *y)), rule: dovo_draw::FillRule::NonZero, colour: *colour, paint: *paint }
                }
            };
            ops.push(op);
        }
        Ok(ops)
    }

    /// The profile the picture is in: the last conversion's, else the input's, else sRGB.
    fn profile_of(&self, current: &Option<Profile>, r: &Resolved<'_>, gray: bool) -> Result<Profile, Error> {
        if let Some(p) = current {
            return Ok(p.clone());
        }
        if let Some(icc) = &r.metadata.icc
            && let Ok(p) = Profile::from_icc(icc)
        {
            return Ok(p);
        }
        Ok(if gray { Space::GraySrgb } else { Space::Srgb }.profile())
    }

    fn with_source<T>(&self, r: &Resolved<'_>, f: impl FnOnce(Source<'_>) -> Result<T, pipeline::Error>) -> Result<T, Error> {
        Ok(f(r.start.source())?)
    }

    /// Input `input`'s frame `frame` after `steps`, whole (cached).
    fn layer(&self, input: usize, frame: usize, steps: &[Step]) -> Result<Arc<Picture>, Error> {
        let id = self.input(input)?.id;
        let k = key(&(id, frame, format!("{steps:?}")));
        if let Some(p) = self.cache.get(k) {
            return Ok(p);
        }
        // A layer is worked out at full size: the chain scales it with everything else.
        let sub = Ctx { preview: None, ..*self };
        let r = sub.resolve(input, frame)?;
        let ops = sub.ops(steps, &r, k)?;
        let mut c = Collect::new(self.job.limits);
        sub.with_source(&r, |s| Pipeline::new(ops).run(s, &self.options(), &mut c))?;
        let p = Arc::new(c.picture.ok_or(Error::Op(OpError::Invalid("an empty picture")))?);
        self.cache.put(k, p.clone());
        Ok(p)
    }
}

/// A key for the cache.
fn key(v: &impl Hash) -> u64 {
    let mut h = DefaultHasher::new();
    v.hash(&mut h);
    h.finish()
}

/// Formats the engine reads itself.
fn native(f: ImageFormat) -> bool {
    use ImageFormat as F;
    matches!(f, F::Jpeg | F::Png | F::Apng | F::Gif | F::WebP | F::Bmp | F::Tiff | F::Ico)
}

/// Formats whose frames are read one by one.
fn frame_reader(f: ImageFormat) -> Option<()> {
    matches!(f, ImageFormat::Gif | ImageFormat::Apng | ImageFormat::WebP).then_some(())
}

/// Calls `f(index, canvas, delay_ms)` for each frame of an animation until it says stop.
fn for_frames(data: &[u8], format: ImageFormat, limits: &Limits, mut f: impl FnMut(usize, PictureRef<'_>, u32) -> Flow) -> Result<(), Error> {
    match format {
        ImageFormat::Gif => drop(formats::gif::read_frames(data, limits, |fr| f(fr.index, fr.canvas, fr.info.delay_cs as u32 * 10))?),
        ImageFormat::Apng => drop(formats::png::read_frames(data, limits, |fr| f(fr.index, fr.canvas, fr.control.delay_ms()))?),
        ImageFormat::WebP => drop(formats::webp::read_frames(data, limits, |fr| f(fr.index, fr.canvas, fr.info.duration_ms))?),
        _ => return Err(Error::Recipe("frames of a file that isn't an animation")),
    }
    Ok(())
}

/// Frames `first ..` (at most `count`) of an animation as 8-bit RGBA, each fitted into
/// `max_pixels` (0: full size), with their delays in milliseconds.
pub fn animation_frames(data: &[u8], first: usize, count: usize, max_pixels: usize, job: Job<'_>) -> Result<Vec<(Picture, u32)>, Error> {
    let format = probe(data)?.format;
    frame_reader(format).ok_or(Error::Recipe("frames of a file that isn't an animation"))?;
    let mut out = Vec::new();
    let mut failed = None;
    for_frames(data, format, &job.limits, |index, canvas, delay| {
        if job.cancel.is_some_and(|c| c.load(Ordering::Relaxed)) {
            failed = Some(Error::Op(OpError::Cancelled));
            return Flow::Stop;
        }
        if index < first {
            return Flow::Continue;
        }
        let (w, h) = scaled_to(canvas.width, canvas.height, max_pixels);
        let frame = if (w, h) == (canvas.width, canvas.height) {
            rgba8(&canvas)
        } else {
            crate::geometry::resize(&canvas, w, h, ResizeOptions { filter: Filter::Area, linear_light: false }, &job.limits).map_err(Error::from).and_then(|p| rgba8(&p.view()))
        };
        match frame {
            Ok(p) => out.push((p, delay)),
            Err(e) => {
                failed = Some(e);
                return Flow::Stop;
            }
        }
        part_progress(&job, out.len(), count);
        if out.len() >= count { Flow::Stop } else { Flow::Continue }
    })?;
    match failed {
        Some(e) => Err(e),
        None if out.is_empty() && count > 0 => Err(Error::Recipe("a frame the input doesn't have")),
        None => Ok(out),
    }
}

/// A `width` × `height` picture's size scaled down to at most `max_pixels` (0: as it is).
fn scaled_to(width: usize, height: usize, max_pixels: usize) -> (usize, usize) {
    let area = width as f64 * height as f64;
    if max_pixels == 0 || area <= max_pixels as f64 {
        return (width, height);
    }
    let s = (max_pixels as f64 / area).sqrt();
    (((width as f64 * s).floor() as usize).max(1), ((height as f64 * s).floor() as usize).max(1))
}

/// `p` as 8-bit RGBA with straight alpha (CMYK turned to RGB without a profile).
pub fn rgba8(p: &PictureRef<'_>) -> Result<Picture, Error> {
    convert(p, PixelFormat::new(Layout::Rgba, 8))
}

/// The recipe's result at most `max_pixels` large, as the export would be (the output settings
/// are ignored: the first frame of an animation).
pub fn preview(recipe: &Recipe, inputs: &[Input<'_>], max_pixels: usize, platform: &dyn Platform, cache: &dyn Cache, job: Job<'_>) -> Result<(Picture, Report), Error> {
    let ctx = Ctx { inputs, platform, cache, job, preview: Some(max_pixels.max(1)) };
    let r = ctx.base(&recipe.base)?;
    let ops = ctx.ops(&recipe.steps, &r, base_key(&ctx, &recipe.base))?;
    let options = pipeline::Options { progress: job.progress, ..ctx.options() };
    ctx.with_source(&r, |s| Pipeline::new(ops).preview(s, max_pixels.max(1), &options))
}

fn base_key(ctx: &Ctx<'_>, base: &Base) -> u64 {
    match *base {
        Base::Input { input, frame } => key(&(ctx.inputs.get(input).map_or(0, |i| i.id), frame)),
        Base::Canvas { width, height, .. } => key(&("canvas", width, height)),
    }
}

/// Runs the recipe and saves it as its OUTPUT says: one file, or one per frame.
pub fn run(recipe: &Recipe, inputs: &[Input<'_>], platform: &dyn Platform, cache: &dyn Cache, job: Job<'_>) -> Result<Vec<Vec<u8>>, Error> {
    let output = recipe.output.as_ref().ok_or(Error::Recipe("a recipe without an output"))?;
    let ctx = Ctx { inputs, platform, cache, job, preview: None };
    match output.frames {
        Frames::Still => {
            let r = ctx.base(&recipe.base)?;
            let ops = ctx.ops(&recipe.steps, &r, base_key(&ctx, &recipe.base))?;
            let metadata = saved_metadata(&r.metadata, &recipe.steps);
            let mut sink = FileSink::new(output, metadata, platform, job.limits);
            let options = pipeline::Options { progress: job.progress, ..ctx.options() };
            ctx.with_source(&r, |s| Pipeline::new(ops).run(s, &options, &mut sink).map(drop))?;
            Ok(vec![sink.finish()?])
        }
        Frames::Animation => Ok(vec![animate(&ctx, recipe, output)?]),
        Frames::Each => each_frame(&ctx, recipe, output),
    }
}

/// The metadata a saved file starts from: the input's, upright when the steps turned it so, with
/// the profile of the last colour conversion.
fn saved_metadata(m: &Metadata, steps: &[Step]) -> Metadata {
    let mut m = m.clone();
    if steps.iter().any(|s| matches!(s, Step::Orient(None))) && m.orientation != Orientation::Normal {
        m.orientation = Orientation::Normal;
        m.exif = m.exif.as_deref().and_then(|e| exif::with_orientation(e, Orientation::Normal));
    }
    for s in steps {
        match s {
            Step::Convert { space, .. } => m.icc = Some(space.icc()),
            Step::Profile { icc, .. } => m.icc = Some(icc.to_vec()),
            _ => {}
        }
    }
    m
}

/// Splits progress over `n` parts.
fn part_progress(job: &Job<'_>, i: usize, n: usize) {
    if let Some(p) = job.progress {
        p((i as f32 / n.max(1) as f32).min(1.0));
    }
}

/// The frames an animation or a frame-by-frame save is made of.
fn frame_list(ctx: &Ctx<'_>, recipe: &Recipe) -> Result<(Vec<FrameRef>, Option<u32>), Error> {
    if !recipe.frames.is_empty() {
        return Ok((recipe.frames.clone(), None));
    }
    let Base::Input { input, .. } = recipe.base else { return Err(Error::Recipe("an animation without frames")) };
    let data = ctx.input(input)?.data;
    let p = probe(data)?;
    if frame_reader(p.format).is_none() {
        return Ok((vec![FrameRef { input, frame: 0, delay_ms: 100 }], p.loops));
    }
    let mut frames = Vec::new();
    for_frames(data, p.format, &ctx.job.limits, |index, _, delay_ms| {
        frames.push(FrameRef { input, frame: index, delay_ms });
        Flow::Continue
    })?;
    Ok((frames, p.loops))
}

/// Runs the chain on every frame of the list, in order, handing each result to `f`. Each run of
/// frames from one animated input, every frame later than the one before (the whole animation,
/// every other frame, a range), comes from one pass through its reader.
fn chain_frames(ctx: &Ctx<'_>, recipe: &Recipe, frames: &[FrameRef], mut f: impl FnMut(usize, &FrameRef, Picture, &Metadata) -> Result<(), Error>) -> Result<(), Error> {
    let n = frames.len();
    if n == 0 {
        return Err(Error::Recipe("an animation without frames"));
    }
    let run_one = |r: &Resolved<'_>, k: u64| -> Result<Picture, Error> {
        let ops = ctx.ops(&recipe.steps, r, k)?;
        let mut c = Collect::new(ctx.job.limits);
        Pipeline::new(ops).run(r.start.source(), &ctx.options(), &mut c)?;
        c.picture.ok_or(Error::Op(OpError::Invalid("an empty picture")))
    };
    let mut i = 0;
    while i < n {
        ctx.check()?;
        let input = ctx.input(frames[i].input)?;
        let p = probe(input.data)?;
        let mut end = i + 1;
        while end < n && frames[end].input == frames[i].input && frames[end].frame > frames[end - 1].frame {
            end += 1;
        }
        if !(p.animated && frame_reader(p.format).is_some()) {
            // A still (or a format read whole): each frame on its own.
            for (j, fr) in frames.iter().enumerate().take(end).skip(i) {
                ctx.check()?;
                let r = ctx.resolve(fr.input, fr.frame)?;
                let pic = run_one(&r, key(&(input.id, fr.frame)))?;
                f(j, fr, pic, &r.metadata)?;
                part_progress(&ctx.job, j + 1, n);
            }
            i = end;
            continue;
        }
        let run = &frames[i..end];
        let (mut next, mut failed) = (0, None);
        for_frames(input.data, p.format, &ctx.job.limits, |index, canvas, _| {
            // Frames before the next wanted one only build up the canvas.
            if index < run[next].frame {
                return Flow::Continue;
            }
            let r = Resolved { start: Start::View(canvas), metadata: p.metadata.clone(), layout: Some(Layout::Rgba) };
            let result = ctx.check().and_then(|()| run_one(&r, key(&(input.id, index)))).and_then(|pic| f(i + next, &run[next], pic, &p.metadata));
            next += 1;
            part_progress(&ctx.job, i + next, n);
            match result {
                Ok(()) if next < run.len() => Flow::Continue,
                Ok(()) => Flow::Stop,
                Err(e) => {
                    failed = Some(e);
                    Flow::Stop
                }
            }
        })?;
        if let Some(e) = failed {
            return Err(e);
        }
        if next < run.len() {
            return Err(Error::Recipe("a frame the input doesn't have"));
        }
        i = end;
    }
    Ok(())
}

/// `p` letterboxed into a `w` × `h` transparent canvas (resized to fit when its size differs).
fn fitted(p: Picture, (w, h): (usize, usize), limits: &Limits) -> Result<Picture, Error> {
    if (p.width, p.height) == (w, h) {
        return Ok(p);
    }
    let (fw, fh) = fit(p.width, p.height, w, h);
    let r = crate::geometry::resize(&p.view(), fw.max(1), fh.max(1), ResizeOptions { filter: Filter::Lanczos3, linear_light: false }, limits)?;
    let rgba = Picture::from_u8(r.width, r.height, PixelFormat::new(Layout::Rgba, 8), crate::raster::rgba8(&r.view())?.into_flattened()).ok_or(OpError::Invalid("frame"))?;
    let mut out = Picture::new(w, h, PixelFormat::new(Layout::Rgba, 8), limits)?;
    dovo_draw::composite(&mut out, &rgba.view(), ((w - fw) / 2) as isize, ((h - fh) / 2) as isize, None, Default::default())?;
    Ok(out)
}

fn animate(ctx: &Ctx<'_>, recipe: &Recipe, output: &Output) -> Result<Vec<u8>, Error> {
    let (frames, file_loops) = frame_list(ctx, recipe)?;
    let loops = output.loops.or(file_loops);
    enum W {
        Gif(formats::gif::Writer),
        Png(formats::png::AnimationWriter),
    }
    let mut writer: Option<(W, (usize, usize))> = None;
    chain_frames(ctx, recipe, &frames, |_, fr, pic, meta| {
        if writer.is_none() {
            let size = (pic.width, pic.height);
            let w = match output.format {
                Format::Gif => W::Gif(formats::gif::Writer::new(
                    size.0,
                    size.1,
                    formats::gif::Options {
                        colours: if output.colours == 0 { 256 } else { output.colours as usize },
                        dither: output.dither,
                        loops: loops.map(|l| l.min(u16::MAX as u32) as u16),
                    },
                    &ctx.job.limits,
                )?),
                Format::Png => {
                    let plays = loops.map_or(1, |l| if l == 0 { 0 } else { l.saturating_add(1) });
                    let options = formats::png::Options { effort: output.effort, keep: output.keep, ..Default::default() };
                    W::Png(formats::png::AnimationWriter::new(size.0, size.1, plays, &saved_metadata(meta, &recipe.steps).kept(output.keep), &options, &ctx.job.limits)?)
                }
                _ => return Err(Error::Recipe("an animation saved in a format without animations")),
            };
            writer = Some((w, size));
        }
        let (w, size) = writer.as_mut().expect("made");
        let pic = fitted(pic, *size, &ctx.job.limits)?;
        match w {
            W::Gif(g) => g.add(&pic.view(), (fr.delay_ms.div_ceil(10)).min(u16::MAX as u32) as u16)?,
            W::Png(a) => a.add(&pic.view(), fr.delay_ms)?,
        }
        Ok(())
    })?;
    match writer {
        Some((W::Gif(g), _)) => Ok(g.finish()?),
        Some((W::Png(a), _)) => Ok(a.finish()?),
        None => Err(Error::Recipe("an animation without frames")),
    }
}

fn each_frame(ctx: &Ctx<'_>, recipe: &Recipe, output: &Output) -> Result<Vec<Vec<u8>>, Error> {
    let (frames, _) = frame_list(ctx, recipe)?;
    let mut files = Vec::with_capacity(frames.len());
    let still = Output { frames: Frames::Still, ..output.clone() };
    chain_frames(ctx, recipe, &frames, |_, _, pic, meta| {
        let mut sink = FileSink::new(&still, saved_metadata(meta, &recipe.steps), ctx.platform, ctx.job.limits);
        sink.begin(pic.width, pic.height, pic.format)?;
        sink.rows(Band { y: 0, picture: pic.view() })?;
        files.push(sink.finish()?);
        Ok(())
    })?;
    Ok(files)
}

/// A file being written from a chain's rows: band by band where the writer takes bands, else
/// gathered whole first.
struct FileSink<'a> {
    output: Output,
    metadata: Metadata,
    platform: &'a dyn Platform,
    limits: Limits,
    writer: Writer,
}

enum Writer {
    None,
    Jpeg(Box<formats::jpeg::Encoder>),
    Png(Box<formats::png::Encoder>),
    Tiff(Box<formats::tiff::Encoder>),
    Whole(Collect),
}

impl<'a> FileSink<'a> {
    fn new(output: &Output, metadata: Metadata, platform: &'a dyn Platform, limits: Limits) -> FileSink<'a> {
        FileSink { output: output.clone(), metadata, platform, limits, writer: Writer::None }
    }

    fn finish(self) -> Result<Vec<u8>, Error> {
        let o = &self.output;
        let m = &self.metadata;
        Ok(match self.writer {
            Writer::None => return Err(Error::Op(OpError::Invalid("an empty picture"))),
            Writer::Jpeg(e) => e.finish()?,
            Writer::Png(e) => e.finish()?,
            Writer::Tiff(e) => e.finish()?,
            Writer::Whole(c) => {
                let mut p = c.picture.ok_or(Error::Op(OpError::Invalid("an empty picture")))?;
                if o.colours > 0 && matches!(o.format, Format::Png | Format::Bmp | Format::Tiff) {
                    p = crate::color::quantize::quantize(&p.view(), crate::color::quantize::Options { colours: o.colours as usize, ..Default::default() }, o.dither, &self.limits)?.0;
                }
                let v = p.view();
                match o.format {
                    Format::Jpeg => formats::jpeg::write(&v, m, &jpeg_options(o))?,
                    Format::Png => formats::png::write(&v, m, &formats::png::Options { effort: o.effort, keep: o.keep, ..Default::default() })?,
                    Format::Tiff => formats::tiff::write(&[v], m, &formats::tiff::Options { compression: o.compression, predictor: o.predictor, keep: o.keep })?,
                    Format::Bmp => formats::bmp::write(&v, m, &formats::bmp::Options { depth: o.bmp_depth, keep: o.keep, ..Default::default() })?,
                    Format::Gif => formats::gif::write(
                        &v,
                        &formats::gif::Options { colours: if o.colours == 0 { 256 } else { o.colours as usize }, dither: o.dither, loops: None },
                        &self.limits,
                    )?,
                    Format::Ico => {
                        if o.icon_sizes.is_empty() {
                            if p.width > 256 || p.height > 256 {
                                return Err(Error::Recipe("an icon larger than 256 pixels (give its sizes)"));
                            }
                            formats::ico::write(&[formats::ico::Image { picture: v, hotspot: (0, 0) }], &Default::default())?
                        } else {
                            formats::ico::write_sizes(&v, &o.icon_sizes, &Default::default(), &self.limits)?
                        }
                    }
                    Format::Heic => {
                        let rgba = eight_bit(&v, &self.limits)?;
                        self.platform.encode_heic(&rgba.view(), &m.kept(o.keep), o.quality)?
                    }
                }
            }
        })
    }
}

fn jpeg_options(o: &Output) -> formats::jpeg::Options {
    formats::jpeg::Options { quality: o.quality, subsampling: o.subsampling, progressive: o.progressive, keep: o.keep, ..Default::default() }
}

/// The format a writer is given rows in: JPEG and HEIC take 8-bit gray or RGB(A); every writer
/// takes gray or RGB(A) (CMYK is turned to RGB).
fn writable(format: PixelFormat, to: Format) -> PixelFormat {
    let eight = matches!(to, Format::Jpeg | Format::Heic);
    match format.layout {
        Layout::Gray | Layout::GrayAlpha | Layout::Rgb | Layout::Rgba if !(eight && format.wide()) && !(to == Format::Jpeg && format.layout == Layout::GrayAlpha) => format,
        l => {
            let alpha = l.has_alpha() && !(to == Format::Jpeg);
            let layout = match (matches!(l, Layout::Gray | Layout::GrayAlpha), alpha) {
                (true, false) => Layout::Gray,
                (true, true) => Layout::GrayAlpha,
                (false, false) => Layout::Rgb,
                (false, true) => Layout::Rgba,
            };
            PixelFormat::new(layout, 8)
        }
    }
}

/// `p` in `to` (made by [`writable`]): 8-bit, without alpha or BGR order, CMYK as RGB.
fn convert(p: &PictureRef<'_>, to: PixelFormat) -> Result<Picture, Error> {
    if p.format == to {
        return Ok(p.to_picture());
    }
    let px: Vec<[u8; 4]> = if p.format.layout == Layout::Cmyk {
        cmyk_to_rgba(p)?
    } else {
        crate::raster::rgba8(p)?
    };
    if to.layout == Layout::Rgba {
        // Already the samples, in place.
        return Ok(Picture::from_u8(p.width, p.height, to, px.into_flattened()).ok_or(OpError::Invalid("picture"))?);
    }
    let ch = to.layout.channels();
    let mut out = Vec::with_capacity(px.len() * ch);
    for c in px {
        let gray = || ((c[0] as u32 * 54 + c[1] as u32 * 183 + c[2] as u32 * 19 + 128) >> 8) as u8;
        match to.layout {
            Layout::Gray => out.push(gray()),
            Layout::GrayAlpha => out.extend_from_slice(&[gray(), c[3]]),
            Layout::Rgb => out.extend_from_slice(&c[..3]),
            _ => out.extend_from_slice(&c),
        }
    }
    Ok(Picture::from_u8(p.width, p.height, to, out).ok_or(OpError::Invalid("picture"))?)
}

/// CMYK (0: no ink) to RGB, without a profile.
fn cmyk_to_rgba(p: &PictureRef<'_>) -> Result<Vec<[u8; 4]>, Error> {
    let mut out = Vec::with_capacity(p.width * p.height);
    let max = p.format.max_value() as u32;
    let ink = |c: u32, k: u32| (((max - c) * (max - k) / max) * 255 / max) as u8;
    if let Some(plane) = p.plane_u8(0) {
        for row in plane.rows() {
            out.extend(row.as_chunks::<4>().0.iter().map(|s| [ink(s[0] as u32, s[3] as u32), ink(s[1] as u32, s[3] as u32), ink(s[2] as u32, s[3] as u32), 255]));
        }
    } else if let Some(plane) = p.plane_u16(0) {
        for row in plane.rows() {
            out.extend(row.as_chunks::<4>().0.iter().map(|s| [ink(s[0] as u32, s[3] as u32), ink(s[1] as u32, s[3] as u32), ink(s[2] as u32, s[3] as u32), 255]));
        }
    } else {
        return Err(Error::Op(OpError::Layout("a picture without samples")));
    }
    Ok(out)
}

/// An 8-bit gray or RGB(A) copy, for the platform's encoder.
fn eight_bit(p: &PictureRef<'_>, _limits: &Limits) -> Result<Picture, Error> {
    convert(p, writable(p.format, Format::Heic))
}

impl Sink for FileSink<'_> {
    fn begin(&mut self, width: usize, height: usize, format: PixelFormat) -> Result<(), pipeline::Error> {
        let o = &self.output;
        let to = writable(format, o.format);
        let banded = o.colours == 0 || o.format == Format::Jpeg;
        let e = |e: formats::Error| pipeline::Error::File(e);
        self.writer = match o.format {
            Format::Jpeg if banded && !o.progressive => Writer::Jpeg(Box::new(formats::jpeg::Encoder::new(width, height, to, &self.metadata, &jpeg_options(o)).map_err(e)?)),
            Format::Png if banded => {
                Writer::Png(Box::new(
                    formats::png::Encoder::new(width, height, to, &self.metadata, &formats::png::Options { effort: o.effort, keep: o.keep, ..Default::default() }).map_err(e)?,
                ))
            }
            Format::Tiff if banded => Writer::Tiff(Box::new(
                formats::tiff::Encoder::new(width, height, to, &self.metadata, &formats::tiff::Options { compression: o.compression, predictor: o.predictor, keep: o.keep })
                    .map_err(e)?,
            )),
            _ => {
                let mut c = Collect::new(self.limits);
                c.begin(width, height, to)?;
                Writer::Whole(c)
            }
        };
        Ok(())
    }

    fn rows(&mut self, band: Band<'_>) -> Result<(), pipeline::Error> {
        let to = writable(band.picture.format, self.output.format);
        let converted;
        let picture = if band.picture.format == to {
            band.picture
        } else {
            converted = convert(&band.picture, to).map_err(|e| match e {
                Error::Op(e) => pipeline::Error::Op(e),
                _ => pipeline::Error::Op(OpError::Invalid("picture")),
            })?;
            converted.view()
        };
        let e = |e: formats::Error| pipeline::Error::File(e);
        match &mut self.writer {
            Writer::None => Err(pipeline::Error::Op(OpError::Invalid("rows before the picture"))),
            Writer::Jpeg(w) => w.push(&picture).map_err(e),
            Writer::Png(w) => w.push(&picture).map_err(e),
            Writer::Tiff(w) => w.push(&picture).map_err(e),
            Writer::Whole(c) => c.rows(Band { y: band.y, picture }),
        }
    }
}
