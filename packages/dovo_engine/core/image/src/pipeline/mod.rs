//! Chains of operations run over a picture a band of rows at a time, so a large picture is never
//! whole in memory: the reader hands out rows as it decodes them, each step passes rows on as
//! soon as it can, and the end of the chain (a writer, say) takes rows top to bottom.
//!
//! Crops and resizes are one windowed resampling step; colour transforms, lookup tables, shapes
//! and overlays work on each band. Steps that read their input out of order (quarter turns that
//! aren't a left-right mirror, turns by any angle, warps) keep it in tiles ([`store`]), in a
//! scratch folder when one is given, and give their output a band of tiles at a time.
//!
//! A preview runs the same chain on a smaller picture (a JPEG decoded at 1/2, 1/4 or 1/8 size
//! when that is still large enough), every step's sizes and coordinates scaled alike, at twice
//! the size shown, then reduced by area averaging: it shows what the export will. "The same" is
//! defined and measured (`conformance`): the preview is the export's size times one factor
//! (rounded), and against the export reduced to the preview's size by area averaging it is
//! at least 38 dB PSNR on a 48 MP photo previewed at 2 MP, and 33 dB on every Kodak picture for
//! every chain tried (the worst: a turn by 3.5 degrees, which samples a smaller picture); a
//! preview at least as large as the export is the export.

pub mod store;

#[cfg(test)]
mod conformance;

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use dovo_base::pixels::{Format, Limits, Picture, PictureRef};
use dovo_draw::{Colour, FillRule, Paint, Path as Shape, Transform as Affine};

use crate::color::lut::Cube;
use crate::color::transform::Transform;
use crate::formats::{self, Band, Flow};
use crate::geometry::orient::{self, source_of};
use crate::geometry::resize::{Filter, Options as ResizeOptions, Resizer};
use crate::geometry::warp::{self, Edge, Homography, Region, Sampling};
use crate::geometry::{Rect, rotation_map};
use crate::metadata::Orientation;
use crate::raster::{OpError, new_like};
use store::{Store, TILE};

/// One operation of a chain. Sizes and coordinates are in pixels of the picture the operation
/// receives, at full size.
#[derive(Clone)]
pub enum Op {
    /// Keeps the `width` × `height` rectangle at `(x, y)`.
    Crop {
        x: usize,
        y: usize,
        width: usize,
        height: usize,
    },
    Resize {
        width: usize,
        height: usize,
        options: ResizeOptions,
    },
    /// Quarter turns and mirrors (as EXIF orientation shows a picture).
    Orient(Orientation),
    /// Turns by `degrees` clockwise about the centre; `expand` grows the picture to hold all of
    /// it (the corners filled by `edge`).
    Rotate {
        degrees: f64,
        expand: bool,
        sampling: Sampling,
        edge: Edge,
    },
    /// A `width` × `height` picture whose point p shows the input's point `map(p)`.
    Warp {
        width: usize,
        height: usize,
        map: Homography,
        sampling: Sampling,
        edge: Edge,
    },
    /// A colour conversion between profiles.
    Transform(Arc<Transform>),
    /// A 3D lookup table.
    Lut(Arc<Cube>),
    /// A filled path in a colour (shapes, borders, text as glyph outlines).
    Shape {
        path: Shape,
        rule: FillRule,
        colour: Colour,
        paint: Paint,
    },
    /// A picture put down with its top left at `(x, y)`.
    Overlay {
        picture: Arc<Picture>,
        x: isize,
        y: isize,
        paint: Paint,
    },
    /// The shadow of a filled path: its coverage blurred by a Gaussian of `sigma` pixels, moved
    /// by `(dx, dy)`, painted in `colour` (draw the shape itself after it).
    Shadow {
        path: Shape,
        rule: FillRule,
        dx: f64,
        dy: f64,
        sigma: f32,
        colour: Colour,
    },
    /// Every pixel's alpha times a matte's coverage: an 8-bit gray picture of any size stretched
    /// (bilinear) over the whole picture, `invert` taking 255 minus it. Pictures without alpha
    /// get an alpha channel (gray and RGB layouts only).
    Matte { matte: Arc<Picture>, invert: bool },
}

/// Why a chain couldn't run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The source file couldn't be read, or the end of the chain refused rows.
    File(formats::Error),
    /// An operation couldn't run (or the run was cancelled: `OpError::Cancelled`).
    Op(OpError),
    /// The scratch folder couldn't be written or read.
    Scratch(std::io::ErrorKind),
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

impl From<formats::Error> for Error {
    fn from(e: formats::Error) -> Error {
        Error::File(e)
    }
}

/// What the chain starts from.
#[derive(Clone, Debug)]
pub enum Source<'a> {
    /// A picture file in any format the engine reads (its first frame or main page).
    File(&'a [u8]),
    Picture(PictureRef<'a>),
    /// A smaller copy of a `width` × `height` picture (decoded small by another reader, for a
    /// preview): the chain's sizes and coordinates stay those of the full picture.
    Reduced { picture: PictureRef<'a>, width: usize, height: usize },
    /// A `width` × `height` picture of one colour (straight RGBA, 0..1), made a band at a time.
    Canvas { width: usize, height: usize, format: Format, colour: Colour },
}

/// How a chain runs.
#[derive(Clone, Copy, Default)]
pub struct Options<'a> {
    pub limits: Limits,
    /// A folder for the tiles of steps that read out of order; without one they stay in memory.
    pub scratch: Option<&'a Path>,
    /// Set from another thread to stop the run (it ends with `OpError::Cancelled`).
    pub cancel: Option<&'a AtomicBool>,
    /// Called with the share of the work done (0 to 1) as the run goes.
    pub progress: Option<&'a (dyn Fn(f32) + Sync)>,
}

/// What a run gave.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Report {
    pub width: usize,
    pub height: usize,
    pub format: Format,
    /// What was wrong with a damaged source file: rows it didn't reach went through the chain
    /// as zeros.
    pub damage: Option<formats::Error>,
}

/// Where a chain's rows go: told the result's size and format first, then given its rows top to
/// bottom in bands.
pub trait Sink {
    fn begin(&mut self, width: usize, height: usize, format: Format) -> Result<(), Error>;
    fn rows(&mut self, band: Band<'_>) -> Result<(), Error>;
}

/// A sink that keeps the whole result.
#[derive(Default)]
pub struct Collect {
    pub picture: Option<Picture>,
    limits: Limits,
}

impl Collect {
    pub fn new(limits: Limits) -> Collect {
        Collect { picture: None, limits }
    }
}

impl Sink for Collect {
    fn begin(&mut self, width: usize, height: usize, format: Format) -> Result<(), Error> {
        self.picture = Some(new_like(width, height, format, &self.limits)?);
        Ok(())
    }

    fn rows(&mut self, band: Band<'_>) -> Result<(), Error> {
        let p = self.picture.as_mut().ok_or(Error::Op(OpError::Invalid("rows before the picture")))?;
        store::paste(&band.picture, p, 0, band.y);
        Ok(())
    }
}

/// How much larger than shown a preview's chain runs (in each direction) before the result is
/// reduced by area averaging. Run at the size shown, a preview's resampling steps differ from
/// the export's enough to show (33-35 dB against the reduced export on a 48 MP photo, 28 dB at
/// worst on the Kodak set); at twice the size, 39-43 dB, for about 1.5 to 2 times the time.
const PREVIEW_OVERSAMPLE: f64 = 2.0;

/// Rows of the source handed out at a time.
const SOURCE_ROWS: usize = 64;

/// A chain of operations.
#[derive(Clone, Default)]
pub struct Pipeline {
    pub ops: Vec<Op>,
}

impl Pipeline {
    pub fn new(ops: Vec<Op>) -> Pipeline {
        Pipeline { ops }
    }

    /// The size of the result for a `width` × `height` source, at full size.
    pub fn size(&self, width: usize, height: usize) -> Result<(usize, usize), OpError> {
        let mut size = (width, height);
        for op in &self.ops {
            size = op_size(op, size)?;
        }
        Ok(size)
    }

    /// Runs the chain at full size into `sink`.
    pub fn run(&self, source: Source<'_>, options: &Options<'_>, sink: &mut dyn Sink) -> Result<Report, Error> {
        self.execute(source, None, options, sink)
    }

    /// The result at most `max_pixels` large (never larger than the export): the same chain run
    /// on a smaller picture.
    pub fn preview(&self, source: Source<'_>, max_pixels: usize, options: &Options<'_>) -> Result<(Picture, Report), Error> {
        let mut c = Collect::new(options.limits);
        let report = self.execute(source, Some(max_pixels.max(1)), options, &mut c)?;
        Ok((c.picture.ok_or(Error::Op(OpError::Invalid("an empty picture")))?, report))
    }

    fn execute(&self, source: Source<'_>, preview: Option<usize>, options: &Options<'_>, sink: &mut dyn Sink) -> Result<Report, Error> {
        let mut input = Input::open(source, &options.limits)?;
        let (w, h) = input.size();
        let (ew, eh) = self.size(w, h)?;
        let s = preview.map_or(1.0, |max| (max as f64 / (ew as f64 * eh as f64)).sqrt().min(1.0));
        // A preview runs the chain larger than it shows, then reduces the result.
        let shown = ((ew as f64 * s).round().max(1.0) as usize, (eh as f64 * s).round().max(1.0) as usize);
        let s = (s * PREVIEW_OVERSAMPLE).min(1.0);
        let scale = match input {
            Input::Jpeg(..) if s < 1.0 => formats::jpeg::Scale::at_least(w, h, (w as f64 * s).ceil() as usize, (h as f64 * s).ceil() as usize),
            _ => formats::jpeg::Scale::Full,
        };
        // A canvas for a preview is made at the size the preview's chain runs at.
        if let Input::Canvas { made, .. } = &mut input {
            *made = (((w as f64 * s).ceil() as usize).clamp(1, w), ((h as f64 * s).ceil() as usize).clamp(1, h));
        }
        let (decoded, f) = match &input {
            Input::Reduced(p, _) => ((p.width, p.height), (p.width as f64 / w as f64, p.height as f64 / h as f64)),
            Input::Canvas { made, .. } => (*made, (made.0 as f64 / w as f64, made.1 as f64 / h as f64)),
            _ => {
                let k = scale.eighths() as f64 / 8.0;
                ((scale.len(w), scale.len(h)), (k, k))
            }
        };
        let mut plan = plan(&self.ops, (w, h), decoded, f, s, &options.limits)?;
        if preview.is_some() && plan.size != shown {
            let (aw, ah) = plan.size;
            plan.steps.push(Step::Window {
                window: [0.0, 0.0, aw as f64, ah as f64],
                width: shown.0,
                height: shown.1,
                options: ResizeOptions { filter: Filter::Area, linear_light: false },
            });
            plan.size = shown;
        }
        let mut meter = Meter { cancel: options.cancel, progress: options.progress, done: 0, total: plan.work.max(1) };

        let mut chain: Option<(Vec<Box<dyn Stage>>, Format)> = None;
        let mut source_format = None;
        let mut failed: Option<Error> = None;
        let mut rows = 0;
        let mut source_band = |band: Band<'_>, chain: &mut Option<(Vec<Box<dyn Stage>>, Format)>| -> Result<(), Error> {
            if chain.is_none() {
                source_format = Some(band.picture.format);
                let (stages, format) = build(&plan, band.picture.format, options)?;
                sink.begin(plan.size.0, plan.size.1, format)?;
                *chain = Some((stages, format));
            }
            meter.rows(band.picture.height)?;
            rows += band.picture.height;
            let (stages, _) = chain.as_mut().expect("built");
            feed(stages, band, &mut |b| sink.rows(b))
        };
        let damage = input.decode(scale, &options.limits, &mut |band| match source_band(band, &mut chain) {
            Ok(()) => Flow::Continue,
            Err(e) => {
                failed = Some(e);
                Flow::Stop
            }
        });
        if let Some(e) = failed {
            return Err(e);
        }
        let damage = damage?;
        let Some((mut stages, format)) = chain else { return Err(Error::File(damage.unwrap_or(formats::Error::Truncated))) };
        // Rows a damaged file didn't reach go through as zeros.
        if rows < decoded.1 {
            let fill = new_like(decoded.0, SOURCE_ROWS.min(decoded.1 - rows), source_format.unwrap_or(format), &options.limits)?;
            while rows < decoded.1 {
                let n = SOURCE_ROWS.min(decoded.1 - rows);
                meter.rows(n)?;
                feed(&mut stages, Band { y: rows, picture: fill.tile(0, 0, decoded.0, n).expect("inside") }, &mut |b| sink.rows(b))?;
                rows += n;
            }
        }
        finish(&mut stages, &mut meter, &mut |b| sink.rows(b))?;
        Ok(Report { width: plan.size.0, height: plan.size.1, format, damage })
    }
}

/// The source, opened.
enum Input<'a> {
    /// A JPEG file (it decodes at reduced sizes) and its size.
    Jpeg(&'a [u8], (usize, usize)),
    /// A file whose reader gives bands.
    Bands(&'a [u8], formats::detect::ImageFormat, (usize, usize)),
    /// A file decoded whole, and what was wrong with it.
    Whole(Picture, Option<formats::Error>),
    Picture(PictureRef<'a>),
    /// A smaller copy and the full size.
    Reduced(PictureRef<'a>, (usize, usize)),
    /// A canvas: its format, colour, full size and the size it is made at (smaller for a
    /// preview).
    Canvas { format: Format, colour: Colour, full: (usize, usize), made: (usize, usize) },
}

impl<'a> Input<'a> {
    fn open(source: Source<'a>, limits: &Limits) -> Result<Input<'a>, Error> {
        use formats::detect::ImageFormat as F;
        let data = match source {
            Source::Picture(p) => return Ok(Input::Picture(p)),
            Source::Reduced { picture, width, height } => {
                if width == 0 || height == 0 || picture.width == 0 || picture.height == 0 {
                    return Err(Error::Op(OpError::Invalid("an empty picture")));
                }
                return Ok(Input::Reduced(picture, (width, height)));
            }
            Source::Canvas { width, height, format, colour } => {
                if width == 0 || height == 0 {
                    return Err(Error::Op(OpError::Invalid("an empty picture")));
                }
                limits.check(width, height, format).map_err(|e| Error::Op(OpError::TooLarge(e)))?;
                return Ok(Input::Canvas { format, colour, full: (width, height), made: (width, height) });
            }
            Source::File(d) => d,
        };
        let size = |w: u32, h: u32| (w as usize, h as usize);
        Ok(match formats::detect::detect(&data[..data.len().min(formats::detect::SNIFF_BYTES)]) {
            Some(F::Jpeg) => {
                let i = formats::jpeg::info(data)?;
                Input::Jpeg(data, size(i.width, i.height))
            }
            Some(f @ (F::Png | F::Apng)) => {
                let i = formats::png::info(data)?;
                Input::Bands(data, f, size(i.header.width, i.header.height))
            }
            Some(F::Tiff) => {
                let i = formats::tiff::info(data)?;
                let page = i.pages.get(formats::tiff::main_page(&i)).ok_or(formats::Error::Invalid("a file without pages"))?;
                Input::Bands(data, F::Tiff, size(page.width, page.height))
            }
            Some(F::Bmp) => {
                let i = formats::bmp::info(data)?;
                Input::Bands(data, F::Bmp, size(i.width, i.height))
            }
            _ => {
                let d = formats::read(data, limits)?;
                Input::Whole(d.picture, d.damage)
            }
        })
    }

    fn size(&self) -> (usize, usize) {
        match self {
            Input::Jpeg(_, s) | Input::Bands(_, _, s) => *s,
            Input::Whole(p, _) => (p.width, p.height),
            Input::Picture(p) => (p.width, p.height),
            Input::Reduced(_, s) | Input::Canvas { full: s, .. } => *s,
        }
    }

    /// Hands out the rows (a JPEG's at `scale`) in bands; returns what was wrong with a damaged
    /// file.
    fn decode(&self, scale: formats::jpeg::Scale, limits: &Limits, f: &mut dyn FnMut(Band<'_>) -> Flow) -> Result<Option<formats::Error>, formats::Error> {
        use formats::detect::ImageFormat as F;
        let whole = |p: &PictureRef<'_>, f: &mut dyn FnMut(Band<'_>) -> Flow| {
            for y in (0..p.height).step_by(SOURCE_ROWS) {
                if f(Band { y, picture: p.tile(0, y, p.width, SOURCE_ROWS.min(p.height - y)).expect("inside") }) == Flow::Stop {
                    break;
                }
            }
        };
        Ok(match self {
            Input::Jpeg(d, _) => formats::jpeg::read_bands_scaled(d, scale, limits, SOURCE_ROWS, f)?.1,
            Input::Bands(d, F::Tiff, _) => formats::tiff::read_bands(d, limits, SOURCE_ROWS, f)?.1,
            Input::Bands(d, F::Bmp, _) => formats::bmp::read_bands(d, limits, SOURCE_ROWS, f)?.1,
            Input::Bands(d, _, _) => formats::png::read_bands(d, limits, SOURCE_ROWS, f)?.1,
            Input::Whole(p, damage) => {
                whole(&p.view(), f);
                *damage
            }
            Input::Picture(p) | Input::Reduced(p, _) => {
                whole(p, f);
                None
            }
            &Input::Canvas { format, colour, made: (w, h), .. } => {
                let band = canvas_band(w, h.min(SOURCE_ROWS), format, colour, limits).map_err(|e| match e {
                    Error::File(e) => e,
                    Error::Op(e) => e.into(),
                    Error::Scratch(_) => formats::Error::Invalid("canvas"),
                })?;
                for y in (0..h).step_by(SOURCE_ROWS) {
                    if f(Band { y, picture: band.tile(0, 0, band.width, SOURCE_ROWS.min(h - y)).expect("inside") }) == Flow::Stop {
                        break;
                    }
                }
                None
            }
        })
    }
}

/// Counts the work done, reports it, and stops a cancelled run.
struct Meter<'a> {
    cancel: Option<&'a AtomicBool>,
    progress: Option<&'a (dyn Fn(f32) + Sync)>,
    done: u64,
    total: u64,
}

impl Meter<'_> {
    fn rows(&mut self, n: usize) -> Result<(), Error> {
        if self.cancel.is_some_and(|c| c.load(Ordering::Relaxed)) {
            return Err(Error::Op(OpError::Cancelled));
        }
        self.done += n as u64;
        if let Some(p) = self.progress {
            p((self.done as f64 / self.total as f64).min(1.0) as f32);
        }
        Ok(())
    }
}

/// One step of a planned chain, at the size it runs at.
#[derive(Clone)]
enum Step {
    /// The window of the input resampled to `width` × `height`.
    Window {
        window: [f64; 4],
        width: usize,
        height: usize,
        options: ResizeOptions,
    },
    /// Exactly the rectangle.
    Crop {
        x: usize,
        y: usize,
        width: usize,
        height: usize,
    },
    /// Mirrored left to right (row by row).
    Mirror,
    /// Read out of order through the tile store.
    Remap {
        width: usize,
        height: usize,
        how: Remap,
    },
    Transform(Arc<Transform>),
    Lut(Arc<Cube>),
    Shape {
        path: Shape,
        rule: FillRule,
        colour: Colour,
        paint: Paint,
    },
    Overlay {
        picture: Arc<Picture>,
        x: isize,
        y: isize,
        paint: Paint,
    },
    Shadow {
        path: Shape,
        rule: FillRule,
        dx: f64,
        dy: f64,
        sigma: f32,
        colour: Colour,
    },
    Matte {
        matte: Arc<Picture>,
        invert: bool,
    },
}

#[derive(Clone, Copy, Debug)]
enum Remap {
    Orient(Orientation),
    Warp { map: Homography, sampling: Sampling, edge: Edge },
}

struct Plan {
    steps: Vec<Step>,
    /// The decoded source's size, and the result's.
    input: (usize, usize),
    size: (usize, usize),
    /// Rows to count for progress: the source's and every out-of-order step's.
    work: u64,
}

/// The steps for `ops` on a `full` source decoded at `decoded` (`f` decoded pixels per source
/// pixel, across and down), every size scaled by `s` (1: full size; then every step is exact).
fn plan(ops: &[Op], full: (usize, usize), decoded: (usize, usize), f: (f64, f64), s: f64, limits: &Limits) -> Result<Plan, Error> {
    let target = |d: (usize, usize)| if s >= 1.0 { d } else { (((d.0 as f64 * s).round() as usize).max(1), ((d.1 as f64 * s).round() as usize).max(1)) };
    let area = ResizeOptions { filter: Filter::Area, linear_light: false };
    let mut steps = Vec::new();
    let mut full = full;
    let mut act = decoded;
    let mut fx = f;
    let mut work = decoded.1 as u64;
    let mut i = 0;
    // A crop at the start (and a resize after it) is one window.
    let crop_resize = |i: &mut usize, x: usize, y: usize, w: usize, h: usize, fx: (f64, f64)| {
        let window = [x as f64 * fx.0, y as f64 * fx.1, (x + w) as f64 * fx.0, (y + h) as f64 * fx.1];
        *i += 1;
        match ops.get(*i) {
            Some(&Op::Resize { width, height, options }) => {
                *i += 1;
                (window, (width, height), options)
            }
            _ => (window, (w, h), area),
        }
    };
    if s < 1.0 || act != full {
        let (window, out_full, options) = match ops.first() {
            Some(&Op::Crop { x, y, width, height }) => {
                op_size(&ops[0], full)?;
                crop_resize(&mut i, x, y, width, height, fx)
            }
            _ => ([0.0, 0.0, full.0 as f64 * fx.0, full.1 as f64 * fx.1], full, area),
        };
        let window = [window[0], window[1], window[2].min(act.0 as f64), window[3].min(act.1 as f64)];
        full = out_full;
        act = target(full);
        steps.push(Step::Window { window, width: act.0, height: act.1, options });
        fx = (act.0 as f64 / full.0 as f64, act.1 as f64 / full.1 as f64);
    }
    while i < ops.len() {
        let op = &ops[i];
        let next_full = op_size(op, full)?;
        let mut next_act = target(next_full);
        match op {
            &Op::Crop { x, y, width, height } => {
                if s >= 1.0 && !matches!(ops.get(i + 1), Some(Op::Resize { .. })) {
                    steps.push(Step::Crop { x, y, width, height });
                    i += 1;
                } else {
                    let (window, out_full, options) = crop_resize(&mut i, x, y, width, height, fx);
                    let window = [window[0], window[1], window[2].min(act.0 as f64), window[3].min(act.1 as f64)];
                    full = op_size(&Op::Resize { width: out_full.0, height: out_full.1, options }, out_full)?;
                    act = target(full);
                    steps.push(Step::Window { window, width: act.0, height: act.1, options });
                    fx = (act.0 as f64 / full.0 as f64, act.1 as f64 / full.1 as f64);
                    continue;
                }
            }
            &Op::Resize { options, .. } => {
                if next_act != act {
                    steps.push(Step::Window { window: [0.0, 0.0, act.0 as f64, act.1 as f64], width: next_act.0, height: next_act.1, options });
                }
                i += 1;
            }
            &Op::Orient(o) => {
                next_act = if o.swaps_sides() { (act.1, act.0) } else { act };
                match o {
                    Orientation::Normal => {}
                    Orientation::FlipHorizontal => steps.push(Step::Mirror),
                    _ => {
                        steps.push(Step::Remap { width: next_act.0, height: next_act.1, how: Remap::Orient(o) });
                        work += next_act.1 as u64;
                    }
                }
                i += 1;
            }
            &Op::Rotate { degrees, expand, sampling, edge } => {
                let (_, _, map) = rotation_map(full.0, full.1, degrees, expand);
                steps.push(Step::Remap {
                    width: next_act.0,
                    height: next_act.1,
                    how: Remap::Warp { map: rescaled(map, fx, next_full, next_act), sampling, edge },
                });
                work += next_act.1 as u64;
                i += 1;
            }
            &Op::Warp { map, sampling, edge, .. } => {
                steps.push(Step::Remap {
                    width: next_act.0,
                    height: next_act.1,
                    how: Remap::Warp { map: rescaled(map, fx, next_full, next_act), sampling, edge },
                });
                work += next_act.1 as u64;
                i += 1;
            }
            Op::Transform(t) => {
                steps.push(Step::Transform(t.clone()));
                i += 1;
            }
            Op::Lut(c) => {
                steps.push(Step::Lut(c.clone()));
                i += 1;
            }
            Op::Shape { path, rule, colour, paint } => {
                let path = if fx == (1.0, 1.0) { path.clone() } else { path.transformed(&Affine::scale(fx.0, fx.1)) };
                steps.push(Step::Shape { path, rule: *rule, colour: *colour, paint: *paint });
                i += 1;
            }
            Op::Overlay { picture, x, y, paint } => {
                if fx == (1.0, 1.0) {
                    steps.push(Step::Overlay { picture: picture.clone(), x: *x, y: *y, paint: *paint });
                } else {
                    let (w, h) = ((picture.width as f64 * fx.0).round() as usize, (picture.height as f64 * fx.1).round() as usize);
                    if w > 0 && h > 0 {
                        let small = crate::geometry::resize(&picture.view(), w, h, area, limits)?;
                        let (x, y) = ((*x as f64 * fx.0).round() as isize, (*y as f64 * fx.1).round() as isize);
                        steps.push(Step::Overlay { picture: Arc::new(small), x, y, paint: *paint });
                    }
                }
                i += 1;
            }
            Op::Shadow { path, rule, dx, dy, sigma, colour } => {
                let path = if fx == (1.0, 1.0) { path.clone() } else { path.transformed(&Affine::scale(fx.0, fx.1)) };
                let sigma = (*sigma as f64 * (fx.0 * fx.1).sqrt()) as f32;
                steps.push(Step::Shadow { path, rule: *rule, dx: dx * fx.0, dy: dy * fx.1, sigma, colour: *colour });
                i += 1;
            }
            Op::Matte { matte, invert } => {
                steps.push(Step::Matte { matte: matte.clone(), invert: *invert });
                i += 1;
            }
        }
        full = next_full;
        act = next_act;
        fx = (act.0 as f64 / full.0 as f64, act.1 as f64 / full.1 as f64);
    }
    Ok(Plan { steps, input: decoded, size: act, work })
}

/// A map between full-size pictures as one between the pictures actually run: output pixels
/// at `out_act / out_full` per full pixel, input at `fx`.
fn rescaled(map: Homography, fx: (f64, f64), out_full: (usize, usize), out_act: (usize, usize)) -> Homography {
    let gx = out_act.0 as f64 / out_full.0 as f64;
    let gy = out_act.1 as f64 / out_full.1 as f64;
    if fx == (1.0, 1.0) && (gx, gy) == (1.0, 1.0) {
        return map;
    }
    // diag(fx) · map · diag(1 / g).
    let m = map.0;
    Homography([fx.0 * m[0] / gx, fx.0 * m[1] / gy, fx.0 * m[2], fx.1 * m[3] / gx, fx.1 * m[4] / gy, fx.1 * m[5], m[6] / gx, m[7] / gy, m[8]])
}

/// What a step does with the rows it's given.
trait Stage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error>;
    /// After the last rows: steps that read out of order give all their rows here.
    fn finish(&mut self, _meter: &mut Meter<'_>, _next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        Ok(())
    }
}

fn feed(stages: &mut [Box<dyn Stage>], band: Band<'_>, out: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
    match stages.split_first_mut() {
        None => out(band),
        Some((first, rest)) => first.push(band, &mut |b| feed(rest, b, out)),
    }
}

fn finish(stages: &mut [Box<dyn Stage>], meter: &mut Meter<'_>, out: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
    match stages.split_first_mut() {
        None => Ok(()),
        Some((first, rest)) => {
            first.finish(meter, &mut |b| feed(rest, b, out))?;
            finish(rest, meter, out)
        }
    }
}

/// The stages of `plan` for a source in `format`, and the result's format.
fn build(plan: &Plan, format: Format, options: &Options<'_>) -> Result<(Vec<Box<dyn Stage>>, Format), Error> {
    let limits = options.limits;
    let mut format = format;
    let mut stages: Vec<Box<dyn Stage>> = Vec::with_capacity(plan.steps.len());
    // The size each step receives.
    let (mut w, mut h) = plan.input;
    for step in &plan.steps {
        let stage: Box<dyn Stage> = match step {
            &Step::Window { window, width, height, options } => {
                let r = Resizer::window(w, h, format, window, width, height, options, &limits)?;
                (w, h) = (width, height);
                Box::new(WindowStage(r))
            }
            &Step::Crop { x, y, width, height } => {
                (w, h) = (width, height);
                Box::new(CropStage { x, y, width, height })
            }
            Step::Mirror => Box::new(MirrorStage { limits }),
            &Step::Remap { width, height, how } => {
                let store = Store::new(w, h, format, options.scratch, &limits)?;
                (w, h) = (width, height);
                Box::new(RemapStage { store, width, height, how, limits })
            }
            Step::Transform(t) => {
                format = Format { layout: t.output_layout(format.layout), ..format };
                Box::new(TransformStage { t: t.clone(), limits })
            }
            Step::Lut(c) => Box::new(LutStage { c: c.clone(), limits }),
            Step::Shape { path, rule, colour, paint } => {
                Box::new(ShapeStage { bounds: path.bounds(), path: path.clone(), rule: *rule, colour: *colour, paint: *paint, width: w, limits })
            }
            Step::Overlay { picture, x, y, paint } => Box::new(OverlayStage { picture: picture.clone(), x: *x, y: *y, paint: *paint }),
            Step::Shadow { path, rule, dx, dy, sigma, colour } => {
                let shape = path.fill(*rule, w, h, &limits)?;
                let mask = shape.blur(*sigma, &limits)?.offset(dx.round() as isize, dy.round() as isize);
                Box::new(ShadowStage { mask, colour: *colour })
            }
            Step::Matte { matte, invert } => {
                let stage = MatteStage::new(matte.clone(), *invert, format, (w, h))?;
                format = stage.output;
                Box::new(stage)
            }
        };
        stages.push(stage);
    }
    Ok((stages, format))
}

/// Calls `next` from inside a callback that can only say stop: the error is kept for after.
fn passing<'n>(next: &'n mut dyn FnMut(Band<'_>) -> Result<(), Error>, failed: &'n mut Option<Error>) -> impl FnMut(Band<'_>) -> Flow + 'n {
    move |b| match next(b) {
        Ok(()) => Flow::Continue,
        Err(e) => {
            *failed = Some(e);
            Flow::Stop
        }
    }
}

struct WindowStage(Resizer);

impl Stage for WindowStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let mut failed = None;
        self.0.push(&band.picture, &mut passing(next, &mut failed))?;
        failed.map_or(Ok(()), Err)
    }
}

struct CropStage {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
}

impl Stage for CropStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let (a, b) = (band.y.max(self.y), (band.y + band.picture.height).min(self.y + self.height));
        if a >= b {
            return Ok(());
        }
        let picture = band.picture.tile(self.x, a - band.y, self.width, b - a).ok_or(OpError::Invalid("a crop outside the picture"))?;
        next(Band { y: a - self.y, picture })
    }
}

struct MirrorStage {
    limits: Limits,
}

impl Stage for MirrorStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let p = orient::orient(&band.picture, Orientation::FlipHorizontal, &self.limits)?;
        next(Band { y: band.y, picture: p.view() })
    }
}

struct TransformStage {
    t: Arc<Transform>,
    limits: Limits,
}

impl Stage for TransformStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let p = self.t.apply(&band.picture, &self.limits)?;
        next(Band { y: band.y, picture: p.view() })
    }
}

struct LutStage {
    c: Arc<Cube>,
    limits: Limits,
}

impl Stage for LutStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let p = self.c.apply(&band.picture, &self.limits)?;
        next(Band { y: band.y, picture: p.view() })
    }
}

struct ShapeStage {
    path: Shape,
    bounds: Option<[f64; 4]>,
    rule: FillRule,
    colour: Colour,
    paint: Paint,
    width: usize,
    limits: Limits,
}

impl Stage for ShapeStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let (y0, y1) = (band.y as f64, (band.y + band.picture.height) as f64);
        if self.bounds.is_none_or(|b| b[3] <= y0 || b[1] >= y1) {
            return next(band);
        }
        let mask = self.path.transformed(&Affine::translate(0.0, -y0)).fill(self.rule, self.width, band.picture.height, &self.limits)?;
        let mut p = band.picture.to_picture();
        dovo_draw::fill_mask(&mut p, &mask, self.colour, self.paint)?;
        next(Band { y: band.y, picture: p.view() })
    }
}

struct OverlayStage {
    picture: Arc<Picture>,
    x: isize,
    y: isize,
    paint: Paint,
}

impl Stage for OverlayStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let (y0, y1) = (band.y as isize, (band.y + band.picture.height) as isize);
        if self.y + self.picture.height as isize <= y0 || self.y >= y1 {
            return next(band);
        }
        let mut p = band.picture.to_picture();
        dovo_draw::composite(&mut p, &self.picture.view(), self.x, self.y - y0, None, self.paint)?;
        next(Band { y: band.y, picture: p.view() })
    }
}

/// A step that reads its input out of order: the input goes into tiles, and the output is made a
/// band of tiles at a time, the tiles of a band on all cores.
struct RemapStage {
    store: Store,
    width: usize,
    height: usize,
    how: Remap,
    limits: Limits,
}

impl RemapStage {
    /// The input rectangle output rectangle `r` reads.
    fn source(&self, r: Rect) -> Rect {
        let (sw, sh) = (self.store.width, self.store.height);
        match self.how {
            Remap::Orient(o) => {
                let (a, b) = source_of(o, sw, sh, r.x, r.y);
                let (c, d) = source_of(o, sw, sh, r.x + r.width - 1, r.y + r.height - 1);
                Rect { x: a.min(c), y: b.min(d), width: a.abs_diff(c) + 1, height: b.abs_diff(d) + 1 }
            }
            Remap::Warp { map, .. } => warp::source_rect(&map, r, sw, sh),
        }
    }

    /// Output rectangle `r`.
    fn render(&self, r: Rect) -> Result<Picture, Error> {
        let src = self.source(r);
        let piece = self.store.region(src, &self.limits)?;
        Ok(match self.how {
            Remap::Orient(o) => orient::orient(&piece.view(), o, &self.limits)?,
            Remap::Warp { map, sampling, edge } => {
                let mut out = new_like(r.width, r.height, self.store.format, &self.limits)?;
                let region = Region { x: src.x, y: src.y, width: self.store.width, height: self.store.height };
                warp::warp_region(&piece.view(), region, &mut out, (r.x, r.y), &map, sampling, edge)?;
                out
            }
        })
    }
}

impl Stage for RemapStage {
    fn push(&mut self, band: Band<'_>, _next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        self.store.push(&band.picture)
    }

    fn finish(&mut self, meter: &mut Meter<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        if !self.store.complete() {
            return Err(Error::Op(OpError::Invalid("rows missing before a turn")));
        }
        let threads = dovo_base::threads::cores();
        for y in (0..self.height).step_by(TILE) {
            let rows = TILE.min(self.height - y);
            let tiles: Vec<Rect> = (0..self.width).step_by(TILE).map(|x| Rect { x, y, width: TILE.min(self.width - x), height: rows }).collect();
            let mut needed: Vec<usize> = tiles.iter().flat_map(|&t| self.store.tiles_of(self.source(t)).collect::<Vec<_>>()).collect();
            needed.sort_unstable();
            needed.dedup();
            self.store.load(&needed)?;
            let done: Vec<std::sync::Mutex<Option<Result<Picture, Error>>>> = tiles.iter().map(|_| std::sync::Mutex::new(None)).collect();
            let this = &*self;
            dovo_base::threads::pipeline(tiles.len(), threads, |i, _| *done[i].lock().expect("one job each") = Some(this.render(tiles[i])));
            let mut band = new_like(self.width, rows, self.store.format, &self.limits)?;
            for (t, d) in tiles.iter().zip(done) {
                let tile = d.into_inner().expect("done").expect("rendered")?;
                store::paste(&tile.view(), &mut band, t.x, 0);
            }
            next(Band { y, picture: band.view() })?;
            meter.rows(rows)?;
        }
        Ok(())
    }
}
/// Paints a blurred shape's coverage, a band at a time.
struct ShadowStage {
    mask: dovo_draw::Mask,
    colour: Colour,
}

impl Stage for ShadowStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let m = &self.mask;
        let (y0, y1) = (band.y as isize, (band.y + band.picture.height) as isize);
        let (a, b) = (m.y.max(y0), (m.y + m.height as isize).min(y1));
        if a >= b || m.width == 0 {
            return next(band);
        }
        let rows = &m.data[(a - m.y) as usize * m.width..(b - m.y) as usize * m.width];
        let slice = dovo_draw::Mask::new(m.x, a - y0, m.width, (b - a) as usize, rows.to_vec()).ok_or(OpError::Invalid("shadow"))?;
        let mut p = band.picture.to_picture();
        dovo_draw::fill_mask(&mut p, &slice, self.colour, Paint::default())?;
        next(Band { y: band.y, picture: p.view() })
    }
}

/// Multiplies alpha by a stretched matte, adding an alpha channel where there is none.
struct MatteStage {
    matte: Arc<Picture>,
    invert: bool,
    /// The picture's size at this step.
    size: (usize, usize),
    input: Format,
    output: Format,
    /// Per output column: the matte columns sampled and the weight of the second.
    columns: Vec<(usize, usize, f32)>,
}

impl MatteStage {
    fn new(matte: Arc<Picture>, invert: bool, input: Format, size: (usize, usize)) -> Result<MatteStage, OpError> {
        if matte.format.layout != dovo_base::pixels::Layout::Gray || matte.format.wide() || matte.width == 0 || matte.height == 0 {
            return Err(OpError::Layout("an 8-bit gray matte"));
        }
        use dovo_base::pixels::Layout as L;
        let layout = match input.layout {
            L::Gray | L::GrayAlpha => L::GrayAlpha,
            L::Rgb | L::Rgba => L::Rgba,
            L::Bgr | L::Bgra => L::Bgra,
            _ => return Err(OpError::Layout("gray or RGB pictures")),
        };
        let columns = (0..size.0).map(|x| sample_at(x, size.0, matte.width)).collect();
        Ok(MatteStage { matte, invert, size, input, output: Format { layout, ..input }, columns })
    }

    /// The matte's coverage (0..1) along row `y` of the picture.
    fn row(&self, y: usize, out: &mut [f32]) {
        let (r0, r1, t) = sample_at(y, self.size.1, self.matte.height);
        let plane = self.matte.plane_u8(0).expect("an 8-bit matte");
        let (a, b) = (plane.row(r0), plane.row(r1));
        for (o, &(c0, c1, u)) in out.iter_mut().zip(&self.columns) {
            let top = a[c0] as f32 + (a[c1] as f32 - a[c0] as f32) * u;
            let bottom = b[c0] as f32 + (b[c1] as f32 - b[c0] as f32) * u;
            let v = (top + (bottom - top) * t) / 255.0;
            *o = if self.invert { 1.0 - v } else { v };
        }
    }
}

/// Where output sample `i` of `n` falls in `m` source samples: the two neighbours and the weight
/// of the second (pixel centres aligned).
fn sample_at(i: usize, n: usize, m: usize) -> (usize, usize, f32) {
    let p = ((i as f64 + 0.5) * m as f64 / n as f64 - 0.5).clamp(0.0, (m - 1) as f64);
    let a = p.floor() as usize;
    (a, (a + 1).min(m - 1), (p - a as f64) as f32)
}

impl Stage for MatteStage {
    fn push(&mut self, band: Band<'_>, next: &mut dyn FnMut(Band<'_>) -> Result<(), Error>) -> Result<(), Error> {
        let src = &band.picture;
        let (w, h) = (src.width, src.height);
        let (ci, co) = (self.input.layout.channels(), self.output.layout.channels());
        let has_alpha = ci == co;
        let premultiplied = self.input.alpha == dovo_base::pixels::Alpha::Premultiplied;
        let max = self.input.max_value() as f32;
        let mut out = Picture::new(w, h, self.output, &Limits::DEFAULT).map_err(OpError::from)?;
        let mut cover = vec![0f32; w];
        macro_rules! run {
            ($s:expr, $d:expr) => {{
                let (s, mut d) = ($s, $d);
                for y in 0..h {
                    self.row(band.y + y, &mut cover);
                    let (srow, drow) = (s.row(y), d.row_mut(y));
                    for ((sp, dp), &m) in srow.chunks_exact(ci).zip(drow.chunks_exact_mut(co)).zip(&cover) {
                        let colours = co - 1;
                        if has_alpha {
                            let k = if premultiplied { m } else { 1.0 };
                            for c in 0..colours {
                                dp[c] = dovo_base::pixels::Sample::from_f32(dovo_base::pixels::Sample::to_f32(sp[c]) * k, max);
                            }
                            dp[colours] = dovo_base::pixels::Sample::from_f32(dovo_base::pixels::Sample::to_f32(sp[colours]) * m, max);
                        } else {
                            dp[..colours].copy_from_slice(&sp[..colours]);
                            dp[colours] = dovo_base::pixels::Sample::from_f32(max * m, max);
                        }
                    }
                }
            }};
        }
        if self.input.wide() {
            run!(src.plane_u16(0).ok_or(OpError::Layout("a picture without samples"))?, out.plane_u16_mut(0).expect("made wide"));
        } else {
            run!(src.plane_u8(0).ok_or(OpError::Layout("a picture without samples"))?, out.plane_u8_mut(0).expect("made 8-bit"));
        }
        next(Band { y: band.y, picture: out.view() })
    }
}

/// A `width` × `rows` picture of `colour`.
fn canvas_band(width: usize, rows: usize, format: Format, colour: Colour, limits: &Limits) -> Result<Picture, Error> {
    use dovo_base::pixels::Layout as L;
    let mut p = new_like(width, rows.max(1), format, limits)?;
    let c = colour.map(|v| v.clamp(0.0, 1.0));
    let gray = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
    let px: Vec<f32> = match format.layout {
        L::Gray => vec![gray],
        L::GrayAlpha => vec![gray, c[3]],
        L::Rgb => vec![c[0], c[1], c[2]],
        L::Rgba => vec![c[0], c[1], c[2], c[3]],
        L::Bgr => vec![c[2], c[1], c[0]],
        L::Bgra => vec![c[2], c[1], c[0], c[3]],
        _ => return Err(Error::Op(OpError::Layout("gray or RGB canvases"))),
    };
    let max = format.max_value() as f32;
    match crate::raster::packed_mut(&mut p)? {
        crate::raster::PackedMut::U8(mut plane) => {
            let v: Vec<u8> = px.iter().map(|&s| dovo_base::pixels::Sample::from_f32(s * max, max)).collect();
            plane.rows_mut().for_each(|r| r.chunks_exact_mut(v.len()).for_each(|o| o.copy_from_slice(&v)));
        }
        crate::raster::PackedMut::U16(mut plane) => {
            let v: Vec<u16> = px.iter().map(|&s| dovo_base::pixels::Sample::from_f32(s * max, max)).collect();
            plane.rows_mut().for_each(|r| r.chunks_exact_mut(v.len()).for_each(|o| o.copy_from_slice(&v)));
        }
    }
    Ok(p)
}

fn op_size(op: &Op, (w, h): (usize, usize)) -> Result<(usize, usize), OpError> {
    let size = match *op {
        Op::Crop { x, y, width, height } => {
            if width == 0 || height == 0 || x.checked_add(width).is_none_or(|e| e > w) || y.checked_add(height).is_none_or(|e| e > h) {
                return Err(OpError::Invalid("a crop outside the picture"));
            }
            (width, height)
        }
        Op::Resize { width, height, .. } | Op::Warp { width, height, .. } => (width, height),
        Op::Orient(o) => {
            if o.swaps_sides() {
                (h, w)
            } else {
                (w, h)
            }
        }
        Op::Rotate { degrees, expand, .. } => {
            if !degrees.is_finite() {
                return Err(OpError::Invalid("rotation angle"));
            }
            let (w, h, _) = rotation_map(w, h, degrees, expand);
            (w, h)
        }
        Op::Transform(_) | Op::Lut(_) | Op::Shape { .. } | Op::Overlay { .. } | Op::Shadow { .. } | Op::Matte { .. } => (w, h),
    };
    if size.0 == 0 || size.1 == 0 {
        return Err(OpError::Invalid("an empty picture"));
    }
    Ok(size)
}

#[cfg(test)]
mod tests {
    use super::*;
    use dovo_draw::Blend;
    use crate::geometry::{crop, resize::resize};
    use dovo_base::pixels::Layout;

    fn photo(w: usize, h: usize) -> Picture {
        let data = (0..w * h)
            .flat_map(|i| {
                let (x, y) = ((i % w) as f64, (i / w) as f64);
                [(128.0 + 90.0 * (x / 23.0).sin() * (y / 31.0).cos()) as u8, (x * 255.0 / w as f64) as u8, (y * 255.0 / h as f64) as u8]
            })
            .collect();
        Picture::from_u8(w, h, Format::new(Layout::Rgb, 8), data).unwrap()
    }

    fn cube() -> Arc<Cube> {
        // Red and blue swapped, green darkened.
        let mut text = String::from("LUT_3D_SIZE 2\n");
        for b in 0..2 {
            for g in 0..2 {
                for r in 0..2 {
                    text += &format!("{b} {} {r}\n", g as f64 * 0.8);
                }
            }
        }
        Arc::new(Cube::parse(&text).unwrap())
    }

    fn overlay() -> Arc<Picture> {
        let data = (0..40 * 30).flat_map(|i| [255, (i % 40 * 6) as u8, 0, if i % 7 == 0 { 0 } else { 200 }]).collect();
        Arc::new(Picture::from_u8(40, 30, Format::new(Layout::Rgba, 8), data).unwrap())
    }

    fn ops() -> Vec<Op> {
        let disc = Shape::ellipse(60.0, 50.0, 30.0, 20.0);
        let paint = Paint { blend: Blend::Multiply, ..Paint::default() };
        vec![
            Op::Crop { x: 13, y: 7, width: 270, height: 180 },
            Op::Orient(Orientation::Rotate90),
            Op::Lut(cube()),
            Op::Rotate { degrees: 7.5, expand: true, sampling: Sampling::Bicubic, edge: Edge::Colour([0.1, 0.2, 0.3, 1.0]) },
            Op::Shape { path: disc, rule: FillRule::NonZero, colour: [0.9, 0.1, 0.1, 0.7], paint },
            Op::Overlay { picture: overlay(), x: -5, y: 120, paint: Paint::default() },
            Op::Orient(Orientation::FlipHorizontal),
            Op::Resize { width: 150, height: 170, options: ResizeOptions::default() },
            Op::Orient(Orientation::Transverse),
        ]
    }

    /// The operations one after another on whole pictures.
    fn by_hand(p: &Picture) -> Picture {
        let l = Limits::DEFAULT;
        let mut p = crop(&p.view(), 13, 7, 270, 180).unwrap();
        p = orient::orient(&p.view(), Orientation::Rotate90, &l).unwrap();
        p = cube().apply(&p.view(), &l).unwrap();
        p = crate::geometry::rotate_by(&p.view(), 7.5, true, Sampling::Bicubic, Edge::Colour([0.1, 0.2, 0.3, 1.0]), &l).unwrap();
        let mask = Shape::ellipse(60.0, 50.0, 30.0, 20.0).fill(FillRule::NonZero, p.width, p.height, &l).unwrap();
        dovo_draw::fill_mask(&mut p, &mask, [0.9, 0.1, 0.1, 0.7], Paint { blend: Blend::Multiply, ..Paint::default() }).unwrap();
        dovo_draw::composite(&mut p, &overlay().view(), -5, 120, None, Paint::default()).unwrap();
        p = orient::orient(&p.view(), Orientation::FlipHorizontal, &l).unwrap();
        p = resize(&p.view(), 150, 170, ResizeOptions::default(), &l).unwrap();
        orient::orient(&p.view(), Orientation::Transverse, &l).unwrap()
    }

    #[test]
    fn a_chain_in_bands_is_the_operations_on_whole_pictures() {
        let src = photo(300, 200);
        let want = by_hand(&src);
        let pipeline = Pipeline::new(ops());
        assert_eq!(pipeline.size(300, 200).unwrap(), (want.width, want.height));
        let dir = std::env::temp_dir();
        for scratch in [None, Some(dir.as_path())] {
            let mut c = Collect::new(Limits::DEFAULT);
            let r = pipeline.run(Source::Picture(src.view()), &Options { scratch, ..Options::default() }, &mut c).unwrap();
            assert_eq!((r.width, r.height, r.damage), (want.width, want.height, None));
            assert_eq!(c.picture.unwrap(), want, "scratch {scratch:?}");
        }
        // From a file, as decoding it whole and running the operations.
        let file = formats::png::write(&src.view(), &Default::default(), &Default::default()).unwrap();
        let mut c = Collect::new(Limits::DEFAULT);
        pipeline.run(Source::File(&file), &Options::default(), &mut c).unwrap();
        assert_eq!(c.picture.unwrap(), want);
    }

    #[test]
    fn progress_counts_to_one_and_cancel_stops() {
        let src = photo(300, 200);
        let pipeline = Pipeline::new(ops());
        let seen = std::sync::Mutex::new(Vec::new());
        let progress = |f: f32| seen.lock().unwrap().push(f);
        let o = Options { progress: Some(&progress), ..Options::default() };
        pipeline.run(Source::Picture(src.view()), &o, &mut Collect::new(Limits::DEFAULT)).unwrap();
        let seen = seen.into_inner().unwrap();
        assert!(seen.windows(2).all(|w| w[0] <= w[1]) && seen.last() == Some(&1.0), "{seen:?}");
        let cancel = AtomicBool::new(true);
        let o = Options { cancel: Some(&cancel), ..Options::default() };
        assert_eq!(pipeline.run(Source::Picture(src.view()), &o, &mut Collect::new(Limits::DEFAULT)).err(), Some(Error::Op(OpError::Cancelled)));
        // Limits hold for every step.
        let small = Options { limits: Limits { max_pixels: 30_000, ..Limits::DEFAULT }, ..Options::default() };
        assert!(
            Pipeline::new(vec![Op::Resize { width: 400, height: 400, options: ResizeOptions::default() }])
                .run(Source::Picture(src.view()), &small, &mut Collect::new(Limits::DEFAULT))
                .is_err()
        );
        assert!(Pipeline::new(vec![Op::Crop { x: 10, y: 10, width: 300, height: 10 }]).size(300, 200).is_err());
    }

    /// PSNR of `a` against `b` (same size).
    fn psnr(a: &Picture, b: &Picture) -> f64 {
        let (x, y) = (a.plane_u8(0).unwrap(), b.plane_u8(0).unwrap());
        let mut se = 0f64;
        let mut n = 0f64;
        for r in 0..a.height {
            for (p, q) in x.row(r).iter().zip(y.row(r)) {
                se += (*p as f64 - *q as f64).powi(2);
                n += 1.0;
            }
        }
        10.0 * (255.0f64 * 255.0 / (se / n).max(1e-9)).log10()
    }

    #[test]
    fn previews_show_the_export_smaller() {
        let src = photo(900, 640);
        let file = formats::jpeg::write(&src.view(), &Default::default(), &formats::jpeg::Options { quality: 95, ..Default::default() }).unwrap();
        let pipeline = Pipeline::new(
            ops()
                .into_iter()
                .map(|op| match op {
                    Op::Crop { .. } => Op::Crop { x: 40, y: 21, width: 810, height: 540 },
                    Op::Resize { .. } => Op::Resize { width: 450, height: 510, options: ResizeOptions::default() },
                    op => op,
                })
                .collect(),
        );
        for source in [Source::Picture(src.view()), Source::File(&file)] {
            let mut c = Collect::new(Limits::DEFAULT);
            pipeline.run(source.clone(), &Options::default(), &mut c).unwrap();
            let export = c.picture.unwrap();
            let (p, report) = pipeline.preview(source.clone(), 50_000, &Options::default()).unwrap();
            let s = (50_000.0 / (export.width * export.height) as f64).sqrt();
            assert_eq!((p.width, p.height), ((export.width as f64 * s).round() as usize, (export.height as f64 * s).round() as usize));
            assert_eq!((report.width, report.height), (p.width, p.height));
            assert!(p.width * p.height <= 51_000);
            let reduced = resize(&export.view(), p.width, p.height, ResizeOptions { filter: Filter::Area, linear_light: false }, &Limits::DEFAULT).unwrap();
            let q = psnr(&p, &reduced);
            eprintln!("preview {}: {q:.1} dB", matches!(source, Source::File(_)));
            assert!(q > 40.0, "{q:.1} dB");
            // Large enough, the preview is the export.
            let (whole, _) = pipeline.preview(source, usize::MAX, &Options::default()).unwrap();
            assert_eq!(whole, export);
        }
    }

    #[test]
    fn canvases_shadows_and_mattes_are_the_operations_on_whole_pictures() {
        let l = Limits::DEFAULT;
        let rgba = Format::new(Layout::Rgba, 8);
        let colour = [0.2, 0.4, 0.6, 1.0];
        let disc = Shape::ellipse(70.0, 60.0, 40.0, 30.0);
        let matte = Picture::from_u8(5, 4, Format::new(Layout::Gray, 8), (0..20).map(|i| (i * 13) as u8).collect()).unwrap();
        let ops = vec![
            Op::Shadow { path: disc.clone(), rule: FillRule::NonZero, dx: 6.0, dy: 4.0, sigma: 3.0, colour: [0.0, 0.0, 0.0, 0.5] },
            Op::Shape { path: disc.clone(), rule: FillRule::NonZero, colour: [1.0, 1.0, 1.0, 1.0], paint: Paint::default() },
            Op::Matte { matte: Arc::new(matte.clone()), invert: true },
        ];
        // By hand on a whole canvas.
        let mut want = canvas_band(160, 130, rgba, colour, &l).unwrap();
        let shape = disc.fill(FillRule::NonZero, 160, 130, &l).unwrap();
        dovo_draw::drop_shadow(&mut want, &shape, 6, 4, 3.0, [0.0, 0.0, 0.0, 0.5], &l).unwrap();
        dovo_draw::fill_mask(&mut want, &shape, [1.0, 1.0, 1.0, 1.0], Paint::default()).unwrap();
        let mut stage = MatteStage::new(Arc::new(matte), true, rgba, (160, 130)).unwrap();
        let mut matted = None;
        stage.push(Band { y: 0, picture: want.view() }, &mut |b| {
            matted = Some(b.picture.to_picture());
            Ok(())
        }).unwrap();
        let want = matted.unwrap();
        let mut c = Collect::new(l);
        let canvas = Source::Canvas { width: 160, height: 130, format: rgba, colour };
        Pipeline::new(ops.clone()).run(canvas.clone(), &Options::default(), &mut c).unwrap();
        assert_eq!(c.picture.unwrap(), want);
        // The matte gives an RGB picture alpha; full coverage where the matte is white.
        let rgb = photo(40, 30);
        let white = Picture::from_u8(1, 1, Format::new(Layout::Gray, 8), vec![255]).unwrap();
        let mut c = Collect::new(l);
        Pipeline::new(vec![Op::Matte { matte: Arc::new(white), invert: false }]).run(Source::Picture(rgb.view()), &Options::default(), &mut c).unwrap();
        let out = c.picture.unwrap();
        assert_eq!(out.format.layout, Layout::Rgba);
        let (a, b) = (rgb.plane_u8(0).unwrap(), out.plane_u8(0).unwrap());
        assert!((0..30).all(|y| a.row(y).as_chunks::<3>().0.iter().zip(b.row(y).as_chunks::<4>().0).all(|(p, q)| p[..] == q[..3] && q[3] == 255)));
        // A canvas previews as the export, smaller.
        let mut c = Collect::new(l);
        Pipeline::new(ops.clone()).run(canvas.clone(), &Options::default(), &mut c).unwrap();
        let (p, _) = Pipeline::new(ops).preview(canvas, 2_000, &Options::default()).unwrap();
        let reduced = resize(&c.picture.unwrap().view(), p.width, p.height, ResizeOptions { filter: Filter::Area, linear_light: false }, &l).unwrap();
        assert!(psnr(&p, &reduced) > 30.0);
    }

    #[test]
    fn a_reduced_source_runs_the_chain_in_full_size_coordinates() {
        let l = Limits::DEFAULT;
        let src = photo(400, 300);
        let small = resize(&src.view(), 100, 75, ResizeOptions { filter: Filter::Area, linear_light: false }, &l).unwrap();
        let pipeline = Pipeline::new(vec![Op::Crop { x: 40, y: 20, width: 200, height: 160 }, Op::Orient(Orientation::Rotate90)]);
        let mut c = Collect::new(l);
        pipeline.run(Source::Picture(src.view()), &Options::default(), &mut c).unwrap();
        let export = c.picture.unwrap();
        let (p, r) = pipeline.preview(Source::Reduced { picture: small.view(), width: 400, height: 300 }, 4_000, &Options::default()).unwrap();
        assert_eq!((r.width, r.height), (p.width, p.height));
        let reduced = resize(&export.view(), p.width, p.height, ResizeOptions { filter: Filter::Area, linear_light: false }, &l).unwrap();
        assert!(psnr(&p, &reduced) > 30.0, "{:.1}", psnr(&p, &reduced));
    }

    #[test]
    fn damaged_files_run_with_their_damage_reported() {
        let src = photo(200, 150);
        let file = formats::jpeg::write(&src.view(), &Default::default(), &Default::default()).unwrap();
        let cut = &file[..file.len() / 2];
        let mut c = Collect::new(Limits::DEFAULT);
        let r = Pipeline::new(vec![Op::Orient(Orientation::Rotate270)]).run(Source::File(cut), &Options::default(), &mut c).unwrap();
        assert_eq!((r.width, r.height), (150, 200));
        assert!(r.damage.is_some());
        assert!(Pipeline::default().run(Source::File(b"not a picture"), &Options::default(), &mut c).is_err());
    }
}
