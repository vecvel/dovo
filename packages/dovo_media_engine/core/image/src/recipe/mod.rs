//! Recipes: a whole job on pictures (what to start from, the operations, how to save) as one
//! compact description the platform layers build without a call per operation, read here and run
//! by [`run`].
//!
//! The description is binary and versioned, little-endian throughout:
//!
//! ```text
//! "DVIR"  version: u16 (1)  reserved: u16 (0)
//! records, to the end: tag: u8  length: u32  body: length bytes
//! ```
//!
//! Exactly one BASE record says what the chain starts from; at most one OUTPUT record says how
//! the result is saved (a preview ignores it); at most one FRAMES record lists an animation's
//! frames. Every other record is an operation, in the order they apply. A body may be longer than
//! this version reads (a later version appends fields); a shorter one is refused. Inputs are the
//! pictures handed in with the recipe, by index.
//!
//! | tag | record | body |
//! |---|---|---|
//! | 0x01 | BASE | kind u8: 0 input (index u16, frame u32), 1 canvas (width u32, height u32, colour f32×4, alpha u8) |
//! | 0x02 | OUTPUT | format u8, quality u8, keep u8, frames u8, subsampling u8, progressive u8, effort u8, compression u8, predictor u8, bmp depth u8, colours u16, dither u8, loops i32, icon size count u8 + u16 each |
//! | 0x03 | FRAMES | count u32, each: input u16, frame u32, delay ms u32 |
//! | 0x10 | CROP | x, y, width, height: u32 |
//! | 0x11 | RESIZE | width, height: u32, filter u8, linear light u8 |
//! | 0x12 | ORIENT | orientation u8: 1-8 as EXIF, 0 the input's own |
//! | 0x13 | ROTATE | degrees f64, expand u8, sampling u8, edge |
//! | 0x14 | PERSPECTIVE | corners f64×8 (top left, top right, bottom right, bottom left), width, height: u32 (0: from the corners), sampling u8 |
//! | 0x15 | WARP | width, height: u32, map f64×9, sampling u8, edge |
//! | 0x16 | CONVERT | space u8, intent u8 |
//! | 0x17 | PROFILE | intent u8, the ICC profile (the rest) |
//! | 0x18 | LUT | the `.cube` text (the rest) |
//! | 0x20 | SHAPE | paint, colour f32×4, rule u8, stroke width f64 (0: filled), path |
//! | 0x21 | SHADOW | dx, dy: f64, sigma f32, colour f32×4, rule u8, path |
//! | 0x22 | LAYER | input u16, frame u32, x, y: i32, paint, then the layer's own operation records (the rest) |
//! | 0x23 | MATTE | input u16, source u8 (0 alpha, 1 luminance), invert u8 |
//! | 0x24 | SUBJECT | invert u8 |
//! | 0x25 | TEXT | x, y, size, max width: f64, align u8, colour f32×4, paint, font: u16 length + UTF-8, text: u32 length + UTF-8 |
//!
//! An edge is a kind u8 (0 the nearest pixel, 1 a colour) and a colour f32×4; a paint is blend
//! u8, operator u8 and opacity f32 (in the order of [`Blend::ALL`] and [`Operator::ALL`]). A path
//! is a command count u32, then each command's verb u8 and its f64 values: 0 move (x y), 1 line
//! (x y), 2 quadratic (cx cy x y), 3 cubic (c1x c1y c2x c2y x y), 4 close, 5 arc (cx cy rx ry
//! from to, radians), 6 rectangle (x y w h), 7 rounded rectangle (x y w h radius), 8 ellipse (cx
//! cy rx ry), 9 border (x y w h radius width).

pub mod run;

use std::sync::Arc;

use crate::color::{Cube, Intent, Space};
use crate::compose::path::MaskSource;
use crate::compose::{Blend, Colour, FillRule, Operator, Paint, Path};
use crate::geometry::resize::{Filter, Options as ResizeOptions};
use crate::geometry::warp::{Edge, Homography, Sampling};
use crate::metadata::{Keep, Orientation};

pub use run::{Cache, Error, Input, Job, NoPlatform, Platform, TextAlign, animation_frames, preview, rgba8, run};

pub const MAGIC: &[u8; 4] = b"DVIR";
pub const VERSION: u16 = 1;

/// Operations a recipe holds at most, nested layers' included; layers nest at most this deep.
const MAX_STEPS: usize = 1024;
const MAX_DEPTH: usize = 4;
/// Path commands a recipe holds at most, the points of its paths once curves are flattened, and
/// the largest path coordinate (pictures are at most 65 535 pixels a side).
const MAX_COMMANDS: usize = 1 << 16;
const MAX_POINTS: usize = 1 << 22;
const MAX_COORDINATE: f64 = 1e6;
/// Inputs a recipe refers to at most.
pub const MAX_INPUTS: usize = 256;

/// What the chain starts from.
#[derive(Clone, Debug, PartialEq)]
pub enum Base {
    /// An input's picture: an animation's frame, else the main picture (frame 0).
    Input { input: usize, frame: usize },
    /// A picture of one colour (straight RGBA), with an alpha channel or without.
    Canvas { width: usize, height: usize, colour: Colour, alpha: bool },
}

/// File formats a recipe saves to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Format {
    Jpeg,
    Png,
    Gif,
    Bmp,
    Tiff,
    Ico,
    /// Through the platform's encoder.
    Heic,
}

/// What of the input is saved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Frames {
    /// One picture.
    Still,
    /// An animation of the frames (FRAMES, or every frame of the base input).
    Animation,
    /// Every frame of the base input in a file of its own.
    Each,
}

/// How the result is saved.
#[derive(Clone, Debug, PartialEq)]
pub struct Output {
    pub format: Format,
    /// 1 to 100 (JPEG, HEIC).
    pub quality: u8,
    pub keep: Keep,
    pub frames: Frames,
    pub subsampling: crate::formats::jpeg::Subsampling,
    pub progressive: bool,
    pub effort: crate::formats::png::Effort,
    pub compression: crate::formats::tiff::Compression,
    pub predictor: bool,
    pub bmp_depth: crate::formats::bmp::Depth,
    /// Most colours (2 to 256), or 0 for every colour; GIF always has at most 256.
    pub colours: u16,
    pub dither: crate::color::quantize::Dither,
    /// Times an animation plays after the first (0 forever), None to play once.
    pub loops: Option<u32>,
    /// An icon's sizes (pixels a side); empty: the picture as it is.
    pub icon_sizes: Vec<usize>,
}

/// One frame of an animation being made.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameRef {
    pub input: usize,
    pub frame: usize,
    pub delay_ms: u32,
}

/// One operation, as described (resolved against the inputs when run).
#[derive(Clone, Debug, PartialEq)]
pub enum Step {
    Crop { x: usize, y: usize, width: usize, height: usize },
    Resize { width: usize, height: usize, options: ResizeOptions },
    /// Turned as an EXIF orientation says; None: the input's own orientation (shown upright).
    Orient(Option<Orientation>),
    Rotate { degrees: f64, expand: bool, sampling: Sampling, edge: Edge },
    Perspective { corners: [(f64, f64); 4], size: Option<(usize, usize)>, sampling: Sampling },
    Warp { width: usize, height: usize, map: Homography, sampling: Sampling, edge: Edge },
    /// To a standard colour space, from the input's profile (sRGB without one).
    Convert { space: Space, intent: Intent },
    /// To this ICC profile.
    Profile { icc: Arc<Vec<u8>>, intent: Intent },
    Lut(Arc<Cube>),
    Shape { path: Path, rule: FillRule, colour: Colour, paint: Paint },
    Shadow { path: Path, rule: FillRule, dx: f64, dy: f64, sigma: f32, colour: Colour },
    /// Another input (after its own operations) put down at `(x, y)`.
    Layer { input: usize, frame: usize, x: isize, y: isize, paint: Paint, steps: Vec<Step> },
    /// Alpha times another input's alpha or luminance, stretched over the picture.
    Matte { input: usize, source: MaskSource, invert: bool },
    /// Alpha times the matte of the picture's subject (`invert`: the background), with the text
    /// near it kept when `text`.
    Subject { invert: bool, text: bool },
    /// Text laid out by the platform, its top left at `(x, y)`.
    Text { text: String, font: String, size: f64, x: f64, y: f64, max_width: f64, align: TextAlign, colour: Colour, paint: Paint },
}

/// A parsed recipe.
#[derive(Clone, Debug, PartialEq)]
pub struct Recipe {
    pub base: Base,
    pub output: Option<Output>,
    pub frames: Vec<FrameRef>,
    pub steps: Vec<Step>,
}

/// Why a recipe can't be read: what was wrong.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RecipeError(pub &'static str);

struct Reader<'a> {
    d: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], RecipeError> {
        let end = self.at.checked_add(n).filter(|&e| e <= self.d.len()).ok_or(RecipeError("a record shorter than its fields"))?;
        let s = &self.d[self.at..end];
        self.at = end;
        Ok(s)
    }

    fn rest(&mut self) -> &'a [u8] {
        let s = &self.d[self.at..];
        self.at = self.d.len();
        s
    }

    fn u8(&mut self) -> Result<u8, RecipeError> {
        Ok(self.take(1)?[0])
    }

    fn u16(&mut self) -> Result<u16, RecipeError> {
        Ok(u16::from_le_bytes(self.take(2)?.try_into().expect("2 bytes")))
    }

    fn u32(&mut self) -> Result<u32, RecipeError> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().expect("4 bytes")))
    }

    fn i32(&mut self) -> Result<i32, RecipeError> {
        Ok(i32::from_le_bytes(self.take(4)?.try_into().expect("4 bytes")))
    }

    fn f32(&mut self) -> Result<f32, RecipeError> {
        let v = f32::from_le_bytes(self.take(4)?.try_into().expect("4 bytes"));
        if v.is_finite() { Ok(v) } else { Err(RecipeError("a number that isn't finite")) }
    }

    fn f64(&mut self) -> Result<f64, RecipeError> {
        let v = f64::from_le_bytes(self.take(8)?.try_into().expect("8 bytes"));
        if v.is_finite() { Ok(v) } else { Err(RecipeError("a number that isn't finite")) }
    }

    fn bool(&mut self) -> Result<bool, RecipeError> {
        match self.u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(RecipeError("a flag other than 0 or 1")),
        }
    }

    /// A size: 1 to 65 535 × 65 535 is checked later against the limits; here only nonzero.
    fn size(&mut self) -> Result<usize, RecipeError> {
        match self.u32()? {
            0 => Err(RecipeError("a size of 0")),
            v => Ok(v as usize),
        }
    }

    fn input(&mut self) -> Result<usize, RecipeError> {
        let i = self.u16()? as usize;
        if i < MAX_INPUTS { Ok(i) } else { Err(RecipeError("an input index past the inputs")) }
    }

    fn colour(&mut self) -> Result<Colour, RecipeError> {
        let c = [self.f32()?, self.f32()?, self.f32()?, self.f32()?];
        if c.iter().all(|v| (0.0..=1.0).contains(v)) { Ok(c) } else { Err(RecipeError("a colour outside 0 to 1")) }
    }

    fn paint(&mut self) -> Result<Paint, RecipeError> {
        let blend = *Blend::ALL.get(self.u8()? as usize).ok_or(RecipeError("blend mode"))?;
        let operator = *Operator::ALL.get(self.u8()? as usize).ok_or(RecipeError("compositing operator"))?;
        let opacity = self.f32()?;
        if !(0.0..=1.0).contains(&opacity) {
            return Err(RecipeError("an opacity outside 0 to 1"));
        }
        Ok(Paint { blend, operator, opacity })
    }

    fn sampling(&mut self) -> Result<Sampling, RecipeError> {
        Ok(match self.u8()? {
            0 => Sampling::Nearest,
            1 => Sampling::Bilinear,
            2 => Sampling::Bicubic,
            _ => return Err(RecipeError("sampling")),
        })
    }

    fn edge(&mut self) -> Result<Edge, RecipeError> {
        let kind = self.u8()?;
        let colour = self.colour()?;
        match kind {
            0 => Ok(Edge::Clamp),
            1 => Ok(Edge::Colour(colour)),
            _ => Err(RecipeError("edge")),
        }
    }

    fn rule(&mut self) -> Result<FillRule, RecipeError> {
        match self.u8()? {
            0 => Ok(FillRule::NonZero),
            1 => Ok(FillRule::EvenOdd),
            _ => Err(RecipeError("fill rule")),
        }
    }

    fn intent(&mut self) -> Result<Intent, RecipeError> {
        Ok(match self.u8()? {
            0 => Intent::Perceptual,
            1 => Intent::RelativeColorimetric,
            2 => Intent::Saturation,
            3 => Intent::AbsoluteColorimetric,
            _ => return Err(RecipeError("rendering intent")),
        })
    }

    fn text(&mut self, n: usize) -> Result<String, RecipeError> {
        String::from_utf8(self.take(n)?.to_vec()).map_err(|_| RecipeError("text that isn't UTF-8"))
    }

    fn path(&mut self, commands: &mut usize, points: &mut usize) -> Result<Path, RecipeError> {
        let n = self.u32()? as usize;
        *commands += n;
        if *commands > MAX_COMMANDS {
            return Err(RecipeError("too many path commands"));
        }
        let mut p = Path::new();
        for _ in 0..n {
            let verb = self.u8()?;
            let count = [2, 2, 4, 6, 0, 6, 4, 5, 4, 6].get(verb as usize).copied().ok_or(RecipeError("path command"))?;
            let mut v = [0f64; 6];
            for x in v.iter_mut().take(count) {
                *x = self.f64()?;
            }
            if v.iter().any(|x| x.abs() > MAX_COORDINATE) {
                return Err(RecipeError("a path coordinate too far out"));
            }
            match verb {
                0 => {
                    p.move_to(v[0], v[1]);
                }
                1 => {
                    p.line_to(v[0], v[1]);
                }
                2 => {
                    p.quad_to(v[0], v[1], v[2], v[3]);
                }
                3 => {
                    p.cubic_to(v[0], v[1], v[2], v[3], v[4], v[5]);
                }
                4 => {
                    p.close();
                }
                5 => {
                    // Arcs longer than a few turns are refused (each turn is points to fill).
                    if (v[5] - v[4]).abs() > 8.0 * std::f64::consts::TAU {
                        return Err(RecipeError("an arc of many turns"));
                    }
                    p.arc(v[0], v[1], v[2], v[3], v[4], v[5]);
                }
                6 => {
                    p.extend(&Path::rect(v[0], v[1], v[2], v[3]));
                }
                7 => {
                    p.extend(&Path::rounded_rect(v[0], v[1], v[2], v[3], v[4]));
                }
                8 => {
                    p.extend(&Path::ellipse(v[0], v[1], v[2], v[3]));
                }
                _ => {
                    p.extend(&Path::border(v[0], v[1], v[2], v[3], v[4], v[5]));
                }
            }
            if *points + p.points() > MAX_POINTS {
                return Err(RecipeError("paths with too many points"));
            }
        }
        *points += p.points();
        Ok(p)
    }
}

/// Reads a path written as in a SHAPE record (count u32, then the commands): the outlines a
/// platform layer hands back for text.
pub fn parse_path(data: &[u8]) -> Result<Path, RecipeError> {
    let mut r = Reader { d: data, at: 0 };
    r.path(&mut 0, &mut 0)
}

/// Reads a recipe.
pub fn parse(data: &[u8]) -> Result<Recipe, RecipeError> {
    if data.len() < 8 || &data[..4] != MAGIC {
        return Err(RecipeError("not a recipe"));
    }
    let version = u16::from_le_bytes([data[4], data[5]]);
    if version != VERSION {
        return Err(RecipeError("a recipe version this engine doesn't read"));
    }
    let mut base = None;
    let mut output = None;
    let mut frames = None;
    let mut counts = Counts::default();
    let steps = records(&data[8..], 0, &mut counts, &mut |tag, r| {
        match tag {
            0x01 if base.is_none() => base = Some(read_base(r)?),
            0x02 if output.is_none() => output = Some(read_output(r)?),
            0x03 if frames.is_none() => frames = Some(read_frames(r)?),
            0x01..=0x03 => return Err(RecipeError("a record given twice")),
            _ => return Ok(false),
        }
        Ok(true)
    })?;
    Ok(Recipe { base: base.ok_or(RecipeError("a recipe without a base"))?, output, frames: frames.unwrap_or_default(), steps })
}

#[derive(Default)]
struct Counts {
    steps: usize,
    commands: usize,
    points: usize,
}

/// The operations of `data`'s records; `other` takes the records that aren't operations (true:
/// taken) at the top level.
fn records(
    data: &[u8],
    depth: usize,
    counts: &mut Counts,
    other: &mut dyn FnMut(u8, &mut Reader<'_>) -> Result<bool, RecipeError>,
) -> Result<Vec<Step>, RecipeError> {
    if depth > MAX_DEPTH {
        return Err(RecipeError("layers nested too deep"));
    }
    let mut r = Reader { d: data, at: 0 };
    let mut steps = Vec::new();
    while r.at < data.len() {
        let tag = r.u8()?;
        let len = r.u32()? as usize;
        let body = r.take(len)?;
        let mut b = Reader { d: body, at: 0 };
        if depth == 0 && other(tag, &mut b)? {
            continue;
        }
        counts.steps += 1;
        if counts.steps > MAX_STEPS {
            return Err(RecipeError("too many operations"));
        }
        steps.push(step(tag, &mut b, depth, counts)?);
    }
    Ok(steps)
}

fn step(tag: u8, r: &mut Reader<'_>, depth: usize, counts: &mut Counts) -> Result<Step, RecipeError> {
    Ok(match tag {
        0x10 => Step::Crop { x: r.u32()? as usize, y: r.u32()? as usize, width: r.size()?, height: r.size()? },
        0x11 => {
            let (width, height) = (r.size()?, r.size()?);
            let filter = match r.u8()? {
                0 => Filter::Nearest,
                1 => Filter::Bilinear,
                2 => Filter::CatmullRom,
                3 => Filter::Mitchell,
                4 => Filter::Lanczos3,
                5 => Filter::Area,
                _ => return Err(RecipeError("resize filter")),
            };
            Step::Resize { width, height, options: ResizeOptions { filter, linear_light: r.bool()? } }
        }
        0x12 => match r.u8()? {
            0 => Step::Orient(None),
            v => Step::Orient(Some(Orientation::from_exif(v as u16).ok_or(RecipeError("orientation"))?)),
        },
        0x13 => {
            let degrees = r.f64()?;
            Step::Rotate { degrees, expand: r.bool()?, sampling: r.sampling()?, edge: r.edge()? }
        }
        0x14 => {
            let mut corners = [(0.0, 0.0); 4];
            for c in &mut corners {
                *c = (r.f64()?, r.f64()?);
            }
            let (w, h) = (r.u32()? as usize, r.u32()? as usize);
            let size = match (w, h) {
                (0, 0) => None,
                (0, _) | (_, 0) => return Err(RecipeError("a size of 0")),
                s => Some(s),
            };
            Step::Perspective { corners, size, sampling: r.sampling()? }
        }
        0x15 => {
            let (width, height) = (r.size()?, r.size()?);
            let mut m = [0f64; 9];
            for v in &mut m {
                *v = r.f64()?;
            }
            Step::Warp { width, height, map: Homography(m), sampling: r.sampling()?, edge: r.edge()? }
        }
        0x16 => {
            let space = match r.u8()? {
                0 => Space::Srgb,
                1 => Space::DisplayP3,
                2 => Space::Rec2020,
                3 => Space::LinearSrgb,
                4 => Space::GraySrgb,
                5 => Space::LinearGray,
                _ => return Err(RecipeError("colour space")),
            };
            Step::Convert { space, intent: r.intent()? }
        }
        0x17 => {
            let intent = r.intent()?;
            Step::Profile { icc: Arc::new(r.rest().to_vec()), intent }
        }
        0x18 => {
            let text = std::str::from_utf8(r.rest()).map_err(|_| RecipeError("a look that isn't UTF-8"))?;
            Step::Lut(Arc::new(Cube::parse(text).map_err(|_| RecipeError("a look file this engine doesn't read"))?))
        }
        0x20 => {
            let paint = r.paint()?;
            let colour = r.colour()?;
            let rule = r.rule()?;
            let stroke = r.f64()?;
            let path = r.path(&mut counts.commands, &mut counts.points)?;
            if !(0.0..=1e6).contains(&stroke) {
                return Err(RecipeError("stroke width"));
            }
            // A stroke's outline is filled with the nonzero rule.
            let (path, rule) = if stroke > 0.0 { (path.stroke(stroke), FillRule::NonZero) } else { (path, rule) };
            Step::Shape { path, rule, colour, paint }
        }
        0x21 => {
            let (dx, dy, sigma) = (r.f64()?, r.f64()?, r.f32()?);
            if !(0.0..=500.0).contains(&sigma) {
                return Err(RecipeError("shadow blur"));
            }
            let colour = r.colour()?;
            let rule = r.rule()?;
            Step::Shadow { path: r.path(&mut counts.commands, &mut counts.points)?, rule, dx, dy, sigma, colour }
        }
        0x22 => {
            let (input, frame) = (r.input()?, r.u32()? as usize);
            let (x, y) = (r.i32()? as isize, r.i32()? as isize);
            let paint = r.paint()?;
            let steps = records(r.rest(), depth + 1, counts, &mut |_, _| Ok(false))?;
            Step::Layer { input, frame, x, y, paint, steps }
        }
        0x23 => {
            let input = r.input()?;
            let source = match r.u8()? {
                0 => MaskSource::Alpha,
                1 => MaskSource::Luminance,
                _ => return Err(RecipeError("matte source")),
            };
            Step::Matte { input, source, invert: r.bool()? }
        }
        0x24 => {
            // Bit 0 inverts, bit 1 keeps text.
            let flags = r.u8()?;
            if flags > 3 {
                return Err(RecipeError("subject flags"));
            }
            Step::Subject { invert: flags & 1 != 0, text: flags & 2 != 0 }
        }
        0x25 => {
            let (x, y, size, max_width) = (r.f64()?, r.f64()?, r.f64()?, r.f64()?);
            if !(0.0..=10_000.0).contains(&size) || !(0.0..=1e6).contains(&max_width) {
                return Err(RecipeError("text size"));
            }
            let align = match r.u8()? {
                0 => TextAlign::Start,
                1 => TextAlign::Centre,
                2 => TextAlign::End,
                _ => return Err(RecipeError("text alignment")),
            };
            let colour = r.colour()?;
            let paint = r.paint()?;
            let n = r.u16()? as usize;
            let font = r.text(n)?;
            let n = r.u32()? as usize;
            let text = r.text(n)?;
            Step::Text { text, font, size, x, y, max_width, align, colour, paint }
        }
        _ => return Err(RecipeError("an operation this engine doesn't know")),
    })
}

fn read_base(r: &mut Reader<'_>) -> Result<Base, RecipeError> {
    match r.u8()? {
        0 => Ok(Base::Input { input: r.input()?, frame: r.u32()? as usize }),
        1 => {
            let (width, height) = (r.size()?, r.size()?);
            Ok(Base::Canvas { width, height, colour: r.colour()?, alpha: r.bool()? })
        }
        _ => Err(RecipeError("base")),
    }
}

fn read_output(r: &mut Reader<'_>) -> Result<Output, RecipeError> {
    use crate::color::quantize::Dither;
    use crate::formats::{bmp::Depth, jpeg::Subsampling, png::Effort, tiff::Compression};
    let format = match r.u8()? {
        1 => Format::Jpeg,
        2 => Format::Png,
        3 => Format::Gif,
        4 => Format::Bmp,
        5 => Format::Tiff,
        6 => Format::Ico,
        7 => Format::Heic,
        _ => return Err(RecipeError("output format")),
    };
    let quality = r.u8()?;
    if !(1..=100).contains(&quality) {
        return Err(RecipeError("quality"));
    }
    let keep = match r.u8()? {
        0 => Keep::All,
        1 => Keep::NoLocation,
        2 => Keep::ColourOnly,
        _ => return Err(RecipeError("metadata choice")),
    };
    let frames = match r.u8()? {
        0 => Frames::Still,
        1 => Frames::Animation,
        2 => Frames::Each,
        _ => return Err(RecipeError("frames")),
    };
    let subsampling = match r.u8()? {
        0 => Subsampling::S420,
        1 => Subsampling::S422,
        2 => Subsampling::S444,
        _ => return Err(RecipeError("subsampling")),
    };
    let progressive = r.bool()?;
    let effort = match r.u8()? {
        0 => Effort::Fast,
        1 => Effort::Default,
        2 => Effort::Best,
        _ => return Err(RecipeError("effort")),
    };
    let compression = match r.u8()? {
        0 => Compression::None,
        1 => Compression::Lzw,
        2 => Compression::Deflate,
        _ => return Err(RecipeError("compression")),
    };
    let predictor = r.bool()?;
    let bmp_depth = match r.u8()? {
        0 => Depth::Auto,
        1 => Depth::Palette,
        2 => Depth::Rgb24,
        3 => Depth::Rgba32,
        _ => return Err(RecipeError("BMP depth")),
    };
    let colours = r.u16()?;
    if colours == 1 || colours > 256 {
        return Err(RecipeError("colour count"));
    }
    let dither = match r.u8()? {
        0 => Dither::None,
        1 => Dither::Ordered,
        2 => Dither::FloydSteinberg,
        _ => return Err(RecipeError("dither")),
    };
    let loops = match r.i32()? {
        -1 => None,
        n if n >= 0 => Some(n as u32),
        _ => return Err(RecipeError("loop count")),
    };
    let n = r.u8()? as usize;
    let mut icon_sizes = Vec::with_capacity(n);
    for _ in 0..n {
        let s = r.u16()? as usize;
        if !(1..=256).contains(&s) {
            return Err(RecipeError("icon size"));
        }
        icon_sizes.push(s);
    }
    Ok(Output { format, quality, keep, frames, subsampling, progressive, effort, compression, predictor, bmp_depth, colours, dither, loops, icon_sizes })
}

fn read_frames(r: &mut Reader<'_>) -> Result<Vec<FrameRef>, RecipeError> {
    let n = r.u32()? as usize;
    if n > 1 << 16 {
        return Err(RecipeError("too many frames"));
    }
    (0..n).map(|_| Ok(FrameRef { input: r.input()?, frame: r.u32()? as usize, delay_ms: r.u32()? })).collect()
}

#[cfg(test)]
mod tests;
