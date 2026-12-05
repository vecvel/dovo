//! Writing PNG files.
//!
//! Before encoding, the picture is looked at for lossless reductions: 16-bit samples that are
//! 8-bit values, an alpha channel that is all opaque, colour that is all gray, and pictures of
//! at most 256 colours (written as a palette, packed to 1, 2 or 4 bits when few enough). Rows are
//! then filtered (each with the filter whose output looks most compressible, or the same filter
//! for all rows when that compresses better) and streamed through the deflate encoder.

use std::collections::HashMap;

use dovo_base::compress::checksum::crc32;
use dovo_base::compress::deflate::Deflater;
use dovo_base::pixels::{Format, Layout, PictureRef, PlaneRef};

use super::filter::{self, filter};
use super::read::ColourInfo;
use super::{ADAM7, ColourType, SIGNATURE};
use crate::formats::Error;
use crate::metadata::{Keep, Metadata};

/// How hard the encoder works for a smaller file.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Effort {
    /// Fast compression, no reductions.
    Fast,
    /// Reductions, per-row adaptive filters, the default compression level.
    Default,
    /// Reductions, the best of several filter choices, the strongest compression.
    Best,
}

/// Writer settings.
#[derive(Clone, Debug)]
pub struct Options {
    pub effort: Effort,
    /// Which metadata the file keeps.
    pub keep: Keep,
    /// Colour chunks to write (gamma, chromaticities, sRGB intent); the profile comes from the
    /// metadata.
    pub colour: ColourInfo,
    /// Adam7 interlacing (larger files; pictures show coarse-to-fine while loading).
    pub interlaced: bool,
}

impl Default for Options {
    fn default() -> Options {
        Options { effort: Effort::Default, keep: Keep::All, colour: ColourInfo::default(), interlaced: false }
    }
}

/// Largest IDAT chunk written.
const IDAT_SIZE: usize = 1 << 20;
/// Above this many bytes of filtered data, best effort compresses at level 9, not the optimal
/// parse (which takes seconds per megabyte).
const OPTIMAL_LIMIT: usize = 32 << 20;
/// Rows best effort tries its filter choices on, at most (spread over the picture).
const SAMPLE_BYTES: usize = 2 << 20;

/// The picture's samples as `[c0, c1, ...]` per pixel, gray or RGB order, alpha last.
struct Source<'a> {
    width: usize,
    height: usize,
    /// Samples per pixel.
    channels: usize,
    has_alpha: bool,
    /// BGR(A) order in memory.
    swap: bool,
    rows8: Option<PlaneRef<'a, u8>>,
    rows16: Option<PlaneRef<'a, u16>>,
    /// Significant bits of 16-bit storage.
    bits: u8,
}

impl Source<'_> {
    /// Pixel x of row y as up to 4 samples widened to 16 bits (8-bit samples as they are).
    #[inline]
    fn pixel(&self, y: usize, x: usize) -> [u16; 4] {
        let c = self.channels;
        let mut px = [0u16; 4];
        if let Some(r) = &self.rows8 {
            let row = &r.row(y)[x * c..x * c + c];
            for k in 0..c {
                px[k] = row[k] as u16;
            }
        } else if let Some(r) = &self.rows16 {
            let row = &r.row(y)[x * c..x * c + c];
            for k in 0..c {
                px[k] = scale_to_16(row[k], self.bits);
            }
        }
        if self.swap {
            px.swap(0, 2);
        }
        px
    }
}

/// A sample of `bits` significant bits as 16 bits, by repeating its bits (exact for 16).
#[inline]
fn scale_to_16(v: u16, bits: u8) -> u16 {
    if bits >= 16 {
        return v;
    }
    let v = v as u32 & ((1 << bits) - 1);
    let mut out = 0u32;
    let mut have = 0;
    while have < 16 {
        out = out << bits | v;
        have += bits as u32;
    }
    (out >> (have - 16)) as u16
}

/// What the file stores.
struct Plan {
    colour: ColourType,
    depth: u8,
    /// Palette entries (RGBA) for indexed output.
    palette: Vec<[u8; 4]>,
    /// Pixel colour (packed RGBA 8-bit) to palette index.
    index: HashMap<u32, u8>,
    /// Significant bits when the source had fewer than its storage.
    sbit: Option<u8>,
}

#[inline]
fn pack(px: [u16; 4]) -> u32 {
    u32::from_le_bytes([px[0] as u8, px[1] as u8, px[2] as u8, px[3] as u8])
}

/// Looks at every pixel for the reductions.
fn plan(src: &Source<'_>, effort: Effort) -> Plan {
    let wide = src.rows16.is_some();
    let colour_in = |alpha: bool, gray: bool| match (gray, alpha) {
        (true, false) => ColourType::Gray,
        (true, true) => ColourType::GrayAlpha,
        (false, false) => ColourType::Rgb,
        (false, true) => ColourType::Rgba,
    };
    let gray_in = src.channels <= 2;
    let sbit = (wide && src.bits < 16).then_some(src.bits);
    let unreduced = Plan {
        colour: colour_in(src.has_alpha, gray_in),
        depth: if wide { 16 } else { 8 },
        palette: Vec::new(),
        index: HashMap::new(),
        sbit,
    };
    if effort == Effort::Fast || sbit.is_some() {
        return unreduced;
    }
    let mut fits8 = true;
    let mut opaque = true;
    let mut gray = true;
    let mut colours: HashMap<u32, u8> = HashMap::new();
    let mut too_many = false;
    let mut last = None;
    for y in 0..src.height {
        for x in 0..src.width {
            let mut px = src.pixel(y, x);
            if !gray_in {
                gray &= px[0] == px[1] && px[1] == px[2];
            } else {
                px = [px[0], px[0], px[0], px[1]];
            }
            if !src.has_alpha {
                px[3] = if wide { 0xFFFF } else { 255 };
            }
            if wide {
                fits8 &= px.iter().all(|&v| v % 257 == 0);
                if !fits8 && !too_many {
                    too_many = true;
                    colours.clear();
                }
                px = px.map(|v| v / 257);
            }
            opaque &= px[3] == 255;
            if !too_many && last != Some(px) {
                last = Some(px);
                let n = colours.len();
                if n <= 256 {
                    colours.entry(pack(px)).or_insert(0);
                }
                too_many = colours.len() > 256;
            }
        }
        if too_many && !fits8 && !opaque && !gray {
            break;
        }
    }
    if wide && !fits8 {
        return Plan { colour: colour_in(src.has_alpha && !opaque, gray_in || gray), ..unreduced };
    }
    let alpha = src.has_alpha && !opaque;
    let gray = gray_in || gray;
    let direct = Plan { colour: colour_in(alpha, gray), depth: 8, ..unreduced };
    if too_many {
        return direct;
    }
    // Gray without alpha: fewer bits when every level is a multiple of the step.
    if gray && !alpha {
        let levels: Vec<u8> = colours.keys().map(|&c| c as u8).collect();
        for depth in [1u8, 2, 4] {
            let step = 255 / ((1u16 << depth) - 1) as u8;
            if levels.iter().all(|&v| v % step == 0) {
                return Plan { colour: ColourType::Gray, depth, ..direct };
            }
        }
        // Gray of more than 16 levels: 8-bit gray beats a palette.
        return direct;
    }
    // A palette: entries with alpha first (tRNS stops at the last one), then by frequency order
    // of first appearance (stable).
    let mut entries: Vec<u32> = colours.keys().copied().collect();
    entries.sort_by_key(|&c| (c >> 24 == 255, c));
    let n = entries.len();
    let depth = match n {
        0..=2 => 1,
        3..=4 => 2,
        5..=16 => 4,
        _ => 8,
    };
    // An 8-bit palette of RGB pixels only pays when it is a third the size of the pixels.
    if depth == 8 && gray && src.width * src.height < 1024 {
        return direct;
    }
    let palette: Vec<[u8; 4]> = entries.iter().map(|c| c.to_le_bytes()).collect();
    let index = entries.iter().enumerate().map(|(i, &c)| (c, i as u8)).collect();
    Plan { colour: ColourType::Indexed, depth, palette, index, sbit: None }
}

/// Writes row y (pixels x0, x0 + dx, ...) of the planned output into `out` (packed bytes).
fn raw_row(src: &Source<'_>, plan: &Plan, y: usize, x0: usize, dx: usize, out: &mut Vec<u8>) {
    out.clear();
    let gray_in = src.channels <= 2;
    let wide_out = plan.depth == 16;
    let wide_in = src.rows16.is_some();
    let narrow = |v: u16| if wide_in { (v / 257) as u8 } else { v as u8 };
    let mut acc = 0u8;
    let mut nbits = 0u8;
    let mut x = x0;
    while x < src.width {
        let mut px = src.pixel(y, x);
        if gray_in {
            px = [px[0], px[0], px[0], px[1]];
        } else if !src.has_alpha {
            px[3] = if wide_in { 0xFFFF } else { 255 };
        }
        if gray_in && !src.has_alpha {
            px[3] = if wide_in { 0xFFFF } else { 255 };
        }
        match plan.colour {
            ColourType::Indexed | ColourType::Gray if plan.depth < 8 => {
                let v = if plan.colour == ColourType::Indexed {
                    plan.index[&pack(px.map(narrow).map(u16::from))]
                } else {
                    narrow(px[0]) / (255 / ((1u16 << plan.depth) - 1) as u8)
                };
                acc |= v << (8 - plan.depth - nbits);
                nbits += plan.depth;
                if nbits == 8 {
                    out.push(acc);
                    acc = 0;
                    nbits = 0;
                }
            }
            ColourType::Indexed => out.push(plan.index[&pack(px.map(narrow).map(u16::from))]),
            colour => {
                let samples: &[usize] = match colour {
                    ColourType::Gray => &[0],
                    ColourType::GrayAlpha => &[0, 3],
                    ColourType::Rgb => &[0, 1, 2],
                    _ => &[0, 1, 2, 3],
                };
                for &k in samples {
                    if wide_out {
                        out.extend_from_slice(&px[k].to_be_bytes());
                    } else {
                        out.push(narrow(px[k]));
                    }
                }
            }
        }
        x += dx;
    }
    if nbits > 0 {
        out.push(acc);
    }
}

/// How rows are filtered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Filters {
    /// Each row's own choice: the smallest sum of its bytes taken as signed.
    Adaptive,
    /// The same filter for every row.
    All(u8),
}

/// Filters `row` (the row above: `prev`) into `out` (filter byte first).
fn filter_row(choice: Filters, bpp: usize, row: &[u8], prev: &[u8], out: &mut Vec<u8>, scratch: &mut [u8]) {
    out.clear();
    let n = row.len();
    match choice {
        Filters::All(kind) => {
            out.push(kind);
            out.resize(n + 1, 0);
            filter(kind, bpp, row, prev, &mut out[1..]);
        }
        Filters::Adaptive => {
            let cost = |b: &[u8]| b.iter().map(|&v| (v as i8).unsigned_abs() as u32).sum::<u32>();
            let mut best = (cost(row), filter::NONE);
            for kind in [filter::SUB, filter::UP, filter::AVERAGE, filter::PAETH] {
                filter(kind, bpp, row, prev, &mut scratch[..n]);
                let c = cost(&scratch[..n]);
                if c < best.0 {
                    best = (c, kind);
                }
            }
            out.push(best.1);
            out.resize(n + 1, 0);
            filter(best.1, bpp, row, prev, &mut out[1..]);
        }
    }
}

/// Every filtered row of the planned output, in file order, to `sink`.
fn filtered_rows(src: &Source<'_>, plan: &Plan, interlaced: bool, choice: Filters, rows: Option<&[usize]>, sink: &mut dyn FnMut(&[u8])) {
    let channels = match plan.colour {
        ColourType::Gray | ColourType::Indexed => 1,
        ColourType::GrayAlpha => 2,
        ColourType::Rgb => 3,
        ColourType::Rgba => 4,
    };
    let bpp = (channels * plan.depth as usize / 8).max(1);
    let choice = if plan.colour == ColourType::Indexed || plan.depth < 8 { Filters::All(filter::NONE) } else { choice };
    let passes: &[(usize, usize, usize, usize)] = if interlaced { &ADAM7 } else { &[(0, 0, 1, 1)] };
    let (mut cur, mut prev, mut out) = (Vec::new(), Vec::new(), Vec::new());
    let mut scratch = Vec::new();
    for &(x0, y0, dx, dy) in passes {
        if x0 >= src.width || y0 >= src.height {
            continue;
        }
        prev.clear();
        let ys: Box<dyn Iterator<Item = usize>> = match rows {
            Some(r) => Box::new(r.iter().copied()),
            None => Box::new((y0..src.height).step_by(dy)),
        };
        for y in ys {
            raw_row(src, plan, y, x0, dx, &mut cur);
            if prev.len() != cur.len() {
                prev.clear();
                prev.resize(cur.len(), 0);
                scratch.resize(cur.len(), 0);
            }
            filter_row(choice, bpp, &cur, &prev, &mut out, &mut scratch);
            sink(&out);
            std::mem::swap(&mut cur, &mut prev);
        }
    }
}

fn chunk(file: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
    file.extend_from_slice(&(data.len() as u32).to_be_bytes());
    let start = file.len();
    file.extend_from_slice(kind);
    file.extend_from_slice(data);
    let crc = crc32(0, &file[start..]);
    file.extend_from_slice(&crc.to_be_bytes());
}

fn zlib(data: &[u8], level: u8) -> Vec<u8> {
    dovo_base::compress::deflate::deflate_zlib(data, level)
}

/// Channels, whether there is alpha and whether colour is in BGR order, for a picture of
/// `format`, or why it can't be written.
fn shape(format: Format, width: usize, height: usize) -> Result<(usize, bool, bool), Error> {
    let shape = match format.layout {
        Layout::Gray => (1, false, false),
        Layout::GrayAlpha => (2, true, false),
        Layout::Rgb => (3, false, false),
        Layout::Rgba => (4, true, false),
        Layout::Bgr => (3, false, true),
        Layout::Bgra => (4, true, true),
        _ => return Err(Error::Unsupported("layout")),
    };
    if format.alpha == dovo_base::pixels::Alpha::Premultiplied && shape.1 {
        return Err(Error::Unsupported("premultiplied alpha"));
    }
    if width == 0 || height == 0 || width > i32::MAX as usize || height > i32::MAX as usize {
        return Err(Error::Invalid("size"));
    }
    if !format.wide() && format.bits != 8 {
        return Err(Error::Unsupported("sample depth"));
    }
    Ok(shape)
}

/// The samples of `picture` (of a format [`shape`] took).
fn source<'a>(picture: &PictureRef<'a>, (channels, has_alpha, swap): (usize, bool, bool)) -> Result<Source<'a>, Error> {
    let f = picture.format;
    let src = Source {
        width: picture.width,
        height: picture.height,
        channels,
        has_alpha,
        swap,
        rows8: if f.wide() { None } else { picture.plane_u8(0) },
        rows16: if f.wide() { picture.plane_u16(0) } else { None },
        bits: f.bits,
    };
    if src.rows8.is_none() && src.rows16.is_none() {
        return Err(Error::Invalid("picture planes"));
    }
    Ok(src)
}

/// The signature and every chunk before the pixels.
fn head(width: usize, height: usize, plan: &Plan, metadata: &Metadata, options: &Options) -> Vec<u8> {
    let mut file = SIGNATURE.to_vec();
    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&(width as u32).to_be_bytes());
    ihdr.extend_from_slice(&(height as u32).to_be_bytes());
    ihdr.extend_from_slice(&[plan.depth, plan.colour as u8, 0, 0, options.interlaced as u8]);
    chunk(&mut file, b"IHDR", &ihdr);

    metadata_chunks(&mut file, metadata, options);
    if let Some(bits) = plan.sbit {
        let n = match plan.colour {
            ColourType::Gray => 1,
            ColourType::GrayAlpha => 2,
            ColourType::Rgb => 3,
            _ => 4,
        };
        chunk(&mut file, b"sBIT", &vec![bits; n]);
    }
    if plan.colour == ColourType::Indexed {
        let rgb: Vec<u8> = plan.palette.iter().flat_map(|e| [e[0], e[1], e[2]]).collect();
        chunk(&mut file, b"PLTE", &rgb);
        let alphas = plan.palette.iter().rposition(|e| e[3] != 255).map_or(0, |i| i + 1);
        if alphas > 0 {
            let t: Vec<u8> = plan.palette[..alphas].iter().map(|e| e[3]).collect();
            chunk(&mut file, b"tRNS", &t);
        }
    }
    file
}

/// The picture as a PNG file. Layouts: gray, RGB and BGR, with or without alpha, at any depth up
/// to 16 bits (depths other than 8 and 16 are stored at 16 bits with an sBIT chunk). Straight
/// alpha only.
pub fn write(picture: &PictureRef<'_>, metadata: &Metadata, options: &Options) -> Result<Vec<u8>, Error> {
    let src = source(picture, shape(picture.format, picture.width, picture.height)?)?;
    let plan = plan(&src, options.effort);
    let mut file = head(src.width, src.height, &plan, metadata, options);
    compressed(&src, &plan, options.effort, options.interlaced, &mut |piece| chunk(&mut file, b"IDAT", piece));
    chunk(&mut file, b"IEND", &[]);
    Ok(file)
}

/// A PNG file written from rows given top to bottom in bands ([`Encoder::push`]), holding only
/// the row above and the compressed data. Without the whole picture there are no palette or depth
/// reductions and no interlacing (as [`write`] with [`Effort::Fast`]); the effort sets the
/// compression level. An alpha channel is left out while every row so far is opaque: the file
/// keeps its compressed rows back until the end, and the first row that isn't opaque rewrites
/// them with alpha once (an opaque picture, a rendered page say, costs no alpha bytes).
pub struct Encoder {
    width: usize,
    height: usize,
    format: Format,
    shape: (usize, bool, bool),
    plan: Plan,
    level: u8,
    file: Vec<u8>,
    deflater: Deflater,
    z: Vec<u8>,
    rows: [Vec<u8>; 4],
    next_y: usize,
    /// While alpha is left out: the plan with alpha and the file's head for it.
    with_alpha: Option<(Plan, Vec<u8>)>,
}

/// The plan of a banded file: the source's channels at its depth, with or without alpha.
fn banded_plan(gray: bool, alpha: bool, format: Format) -> Plan {
    Plan {
        colour: match (gray, alpha) {
            (true, false) => ColourType::Gray,
            (true, true) => ColourType::GrayAlpha,
            (false, false) => ColourType::Rgb,
            (false, true) => ColourType::Rgba,
        },
        depth: if format.wide() { 16 } else { 8 },
        palette: Vec::new(),
        index: HashMap::new(),
        sbit: (format.wide() && format.bits < 16).then_some(format.bits),
    }
}

/// Bytes of one unfiltered row of `width` pixels under `plan`, and bytes per pixel.
fn row_size(width: usize, plan: &Plan) -> (usize, usize) {
    let bpp = plan.colour.channels() * plan.depth as usize / 8;
    (width * bpp, bpp.max(1))
}

/// Whether every pixel of row `y` is fully opaque.
fn opaque_row(src: &Source<'_>, y: usize) -> bool {
    let c = src.channels;
    if let Some(r) = &src.rows8 {
        r.row(y)[..src.width * c].iter().skip(c - 1).step_by(c).all(|&a| a == u8::MAX)
    } else if let Some(r) = &src.rows16 {
        r.row(y)[..src.width * c].iter().skip(c - 1).step_by(c).all(|&a| scale_to_16(a, src.bits) == u16::MAX)
    } else {
        false
    }
}

impl Encoder {
    pub fn new(width: usize, height: usize, format: Format, metadata: &Metadata, options: &Options) -> Result<Encoder, Error> {
        let shape = shape(format, width, height)?;
        let gray = shape.0 <= 2;
        let options = Options { interlaced: false, ..options.clone() };
        let plan = banded_plan(gray, false, format);
        let with_alpha = shape.1.then(|| {
            let alpha = banded_plan(gray, true, format);
            let head = head(width, height, &alpha, metadata, &options);
            (alpha, head)
        });
        let file = head(width, height, &plan, metadata, &options);
        let level = match options.effort {
            Effort::Fast => 2,
            Effort::Default => 6,
            Effort::Best => 9,
        };
        let row_bytes = width * shape.0 * if format.wide() { 2 } else { 1 };
        let rows = [Vec::new(), vec![0; row_size(width, &plan).0], Vec::new(), vec![0; row_bytes]];
        Ok(Encoder { width, height, format, shape, plan, level, file, deflater: Deflater::zlib(level), z: Vec::new(), rows, next_y: 0, with_alpha })
    }

    /// Takes the next rows of the picture (the band must continue the rows given so far).
    pub fn push(&mut self, band: &PictureRef<'_>) -> Result<(), Error> {
        if band.width != self.width || band.format != self.format || self.next_y + band.height > self.height {
            return Err(Error::Invalid("rows that don't continue the picture"));
        }
        let src = source(band, self.shape)?;
        for y in 0..band.height {
            if self.with_alpha.is_some() && !opaque_row(&src, y) {
                self.add_alpha(self.next_y + y)?;
            }
            let bpp = row_size(self.width, &self.plan).1;
            let [cur, prev, out, scratch] = &mut self.rows;
            raw_row(&src, &self.plan, y, 0, 1, cur);
            filter_row(Filters::Adaptive, bpp, cur, prev, out, scratch);
            self.deflater.write(out, &mut self.z);
            if self.with_alpha.is_none() && self.z.len() >= IDAT_SIZE {
                chunk(&mut self.file, b"IDAT", &self.z);
                self.z.clear();
            }
            std::mem::swap(cur, prev);
        }
        self.next_y += band.height;
        Ok(())
    }

    /// Switches the file to alpha: the `rows` written so far (all opaque) are read back from the
    /// compressed data and written again with opaque alpha.
    fn add_alpha(&mut self, rows: usize) -> Result<(), Error> {
        let Some((plan, head)) = self.with_alpha.take() else { return Ok(()) };
        let (old_row, old_bpp) = row_size(self.width, &self.plan);
        let (new_row, new_bpp) = row_size(self.width, &plan);
        let sample = plan.depth as usize / 8;
        let channels = self.plan.colour.channels();
        std::mem::replace(&mut self.deflater, Deflater::zlib(self.level)).finish(&mut self.z);
        let raw = dovo_base::compress::inflate::inflate_zlib(&self.z, rows * (old_row + 1)).ok_or(Error::Invalid("the rows written so far"))?;
        if raw.len() != rows * (old_row + 1) {
            return Err(Error::Invalid("the rows written so far"));
        }
        self.z.clear();
        self.file = head;
        let (mut prev_old, mut row) = (vec![0u8; old_row], vec![0u8; old_row]);
        let (mut prev, mut cur, mut out, mut scratch) = (vec![0u8; new_row], Vec::with_capacity(new_row), Vec::new(), vec![0u8; new_row]);
        for line in raw.chunks_exact(old_row + 1) {
            row.copy_from_slice(&line[1..]);
            if !filter::unfilter(line[0], old_bpp, &mut row, &prev_old) {
                return Err(Error::Invalid("the rows written so far"));
            }
            cur.clear();
            for px in row.chunks_exact(channels * sample) {
                cur.extend_from_slice(px);
                cur.extend(std::iter::repeat_n(u8::MAX, sample));
            }
            filter_row(Filters::Adaptive, new_bpp, &cur, &prev, &mut out, &mut scratch);
            self.deflater.write(&out, &mut self.z);
            std::mem::swap(&mut row, &mut prev_old);
            std::mem::swap(&mut cur, &mut prev);
        }
        self.plan = plan;
        self.rows = [cur, prev, out, scratch];
        Ok(())
    }

    /// The file. Rows not given are an error.
    pub fn finish(mut self) -> Result<Vec<u8>, Error> {
        if self.next_y != self.height {
            return Err(Error::Truncated);
        }
        self.deflater.finish(&mut self.z);
        for piece in self.z.chunks(IDAT_SIZE) {
            chunk(&mut self.file, b"IDAT", piece);
        }
        chunk(&mut self.file, b"IEND", &[]);
        Ok(self.file)
    }
}

/// The colour and metadata chunks the options keep.
fn metadata_chunks(file: &mut Vec<u8>, metadata: &Metadata, options: &Options) {
    let meta = metadata.kept(options.keep);
    let c = &options.colour;
    if let Some(icc) = &meta.icc {
        let mut d = c.icc_name.clone().filter(|n| !n.is_empty() && n.len() < 80 && !n.contains(&0)).unwrap_or_else(|| b"ICC profile".to_vec());
        d.extend_from_slice(&[0, 0]);
        d.extend_from_slice(&zlib(icc, 9));
        chunk(file, b"iCCP", &d);
    } else if let Some(intent) = c.srgb_intent {
        chunk(file, b"sRGB", &[intent]);
    }
    if let Some(g) = c.gamma {
        chunk(file, b"gAMA", &g.to_be_bytes());
    }
    if let Some(ch) = c.chromaticities {
        let d: Vec<u8> = ch.iter().flat_map(|v| v.to_be_bytes()).collect();
        chunk(file, b"cHRM", &d);
    }
    if let Some(exif) = &meta.exif {
        chunk(file, b"eXIf", exif);
    }
    if let Some(xmp) = &meta.xmp {
        let mut d = b"XML:com.adobe.xmp\0\0\0\0\0".to_vec();
        d.extend_from_slice(xmp);
        chunk(file, b"iTXt", &d);
    }
}

/// The zlib stream of the planned rows, to `emit` in pieces of about `IDAT_SIZE` bytes.
fn compressed(src: &Source<'_>, plan: &Plan, effort: Effort, interlaced: bool, emit: &mut dyn FnMut(&[u8])) {
    let (choice, level) = match effort {
        Effort::Fast => (Filters::Adaptive, 2),
        Effort::Default => (Filters::Adaptive, 6),
        Effort::Best => (best_filters(src, plan, interlaced), 0),
    };
    let level = if effort == Effort::Best {
        let row_bytes = (src.width * plan.depth as usize * channel_count(plan.colour)).div_ceil(8) + 1;
        if row_bytes * src.height <= OPTIMAL_LIMIT { dovo_base::compress::deflate::BEST } else { 9 }
    } else {
        level
    };
    let mut deflater = Deflater::zlib(level);
    let mut z = Vec::new();
    filtered_rows(src, plan, interlaced, choice, None, &mut |row| {
        deflater.write(row, &mut z);
        if z.len() >= IDAT_SIZE {
            emit(&z);
            z.clear();
        }
    });
    deflater.finish(&mut z);
    z.chunks(IDAT_SIZE).for_each(emit);
}

fn channel_count(c: ColourType) -> usize {
    c.channels()
}

/// Best effort's filter choice: each candidate compresses a sample of the rows, the smallest
/// wins.
fn best_filters(src: &Source<'_>, plan: &Plan, interlaced: bool) -> Filters {
    if plan.colour == ColourType::Indexed || plan.depth < 8 {
        return Filters::All(filter::NONE);
    }
    let row_bytes = (src.width * plan.depth as usize * plan.colour.channels()).div_ceil(8) + 1;
    // Sampled rows: runs of 16 consecutive rows spread evenly (filters look at the row above).
    let wanted = (SAMPLE_BYTES / row_bytes).max(16);
    let rows: Option<Vec<usize>> = (!interlaced && wanted < src.height).then(|| {
        let runs = wanted / 16;
        let gap = src.height / runs.max(1);
        (0..runs).flat_map(|r| (r * gap..(r * gap + 16).min(src.height)).collect::<Vec<_>>()).collect()
    });
    let mut best = (usize::MAX, Filters::Adaptive);
    for choice in [Filters::Adaptive, Filters::All(0), Filters::All(1), Filters::All(2), Filters::All(3), Filters::All(4)] {
        let mut d = Deflater::zlib(6);
        let mut z = Vec::new();
        filtered_rows(src, plan, interlaced, choice, rows.as_deref(), &mut |row| d.write(row, &mut z));
        d.finish(&mut z);
        if z.len() < best.0 {
            best = (z.len(), choice);
        }
    }
    best.1
}

/// A frame placed and held back until the next is known.
struct PendingFrame {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    /// RGBA samples of the rectangle.
    pixels: Vec<u8>,
    blend: super::Blend,
    delay_ms: u32,
}

/// An animated PNG being written (8-bit RGBA): add frames, then finish.
///
/// Each frame after the first is cut to the rectangle of pixels that changed. When every changed
/// pixel is opaque the frame is composited over what is shown and its unchanged pixels are
/// written transparent (they compress to nearly nothing); otherwise it replaces its rectangle.
/// A frame that changes nothing lengthens the one before.
pub struct AnimationWriter {
    file: Vec<u8>,
    width: usize,
    height: usize,
    effort: Effort,
    /// Where acTL's data starts (its frame count is filled in at the end).
    actl: usize,
    sequence: u32,
    frames: u32,
    shown: Vec<[u8; 4]>,
    pending: Option<PendingFrame>,
}

impl AnimationWriter {
    /// A writer for a `width × height` animation played `plays` times (0: forever), with the
    /// colour chunks and metadata of `options` and `metadata`.
    pub fn new(
        width: usize,
        height: usize,
        plays: u32,
        metadata: &Metadata,
        options: &Options,
        limits: &dovo_base::pixels::Limits,
    ) -> Result<AnimationWriter, Error> {
        if width == 0 || height == 0 || width > i32::MAX as usize || height > i32::MAX as usize {
            return Err(Error::Invalid("size"));
        }
        limits.check(width, height, dovo_base::pixels::Format::new(Layout::Rgba, 16))?;
        let mut file = SIGNATURE.to_vec();
        let mut ihdr = Vec::with_capacity(13);
        ihdr.extend_from_slice(&(width as u32).to_be_bytes());
        ihdr.extend_from_slice(&(height as u32).to_be_bytes());
        ihdr.extend_from_slice(&[8, ColourType::Rgba as u8, 0, 0, 0]);
        chunk(&mut file, b"IHDR", &ihdr);
        let actl = file.len() + 8;
        let mut d = 0u32.to_be_bytes().to_vec();
        d.extend_from_slice(&plays.to_be_bytes());
        chunk(&mut file, b"acTL", &d);
        metadata_chunks(&mut file, metadata, options);
        Ok(AnimationWriter { file, width, height, effort: options.effort, actl, sequence: 0, frames: 0, shown: vec![[0; 4]; width * height], pending: None })
    }

    /// Adds a frame the size of the canvas (gray or RGB, any depth, rounded to 8 bits), shown
    /// for `delay_ms` milliseconds.
    pub fn add(&mut self, picture: &PictureRef<'_>, delay_ms: u32) -> Result<(), Error> {
        if (picture.width, picture.height) != (self.width, self.height) {
            return Err(Error::Invalid("frame size"));
        }
        if self.frames == u32::MAX {
            return Err(Error::Unsupported("frame count"));
        }
        let target = crate::raster::rgba8(picture)?;
        let w = self.width;
        let first = self.pending.is_none() && self.frames == 0;
        let (x0, y0, x1, y1) = if first {
            (0, 0, w, self.height)
        } else {
            let mut b: Option<(usize, usize, usize, usize)> = None;
            for y in 0..self.height {
                let row = y * w;
                let Some(l) = (0..w).find(|&x| target[row + x] != self.shown[row + x]) else { continue };
                let r = (l..w).rev().find(|&x| target[row + x] != self.shown[row + x]).unwrap_or(l);
                b = Some(b.map_or((l, y, r + 1, y + 1), |b| (b.0.min(l), b.1, b.2.max(r + 1), y + 1)));
            }
            match b {
                Some(b) => b,
                None => {
                    if let Some(p) = &mut self.pending {
                        p.delay_ms = p.delay_ms.saturating_add(delay_ms);
                    }
                    return Ok(());
                }
            }
        };
        let changed = |i: usize| target[i] != self.shown[i];
        let over = !first && (y0..y1).all(|y| (x0..x1).all(|x| !changed(y * w + x) || target[y * w + x][3] == 255));
        let mut pixels = Vec::with_capacity((x1 - x0) * (y1 - y0) * 4);
        for y in y0..y1 {
            let start = y * w + x0;
            for (k, px) in target[start..y * w + x1].iter().enumerate() {
                pixels.extend_from_slice(&if over && !changed(start + k) { [0; 4] } else { *px });
            }
        }
        self.flush();
        let blend = if over { super::Blend::Over } else { super::Blend::Source };
        self.pending = Some(PendingFrame { x: x0, y: y0, width: x1 - x0, height: y1 - y0, pixels, blend, delay_ms });
        self.shown = target;
        self.frames += 1;
        Ok(())
    }

    fn flush(&mut self) {
        let Some(p) = self.pending.take() else { return };
        let mut fc = self.sequence.to_be_bytes().to_vec();
        self.sequence += 1;
        for v in [p.width, p.height, p.x, p.y] {
            fc.extend_from_slice(&(v as u32).to_be_bytes());
        }
        let (num, den) = if p.delay_ms <= u16::MAX as u32 { (p.delay_ms as u16, 1000u16) } else { (p.delay_ms.div_ceil(10).min(u16::MAX as u32) as u16, 100) };
        fc.extend_from_slice(&num.to_be_bytes());
        fc.extend_from_slice(&den.to_be_bytes());
        fc.extend_from_slice(&[0, (p.blend == super::Blend::Over) as u8]);
        chunk(&mut self.file, b"fcTL", &fc);
        let src = Source {
            width: p.width,
            height: p.height,
            channels: 4,
            has_alpha: true,
            swap: false,
            rows8: PlaneRef::new(&p.pixels, p.width * 4, p.width * 4, p.height),
            rows16: None,
            bits: 8,
        };
        let plan = Plan { colour: ColourType::Rgba, depth: 8, palette: Vec::new(), index: HashMap::new(), sbit: None };
        let default_image = self.sequence == 1;
        let (file, sequence) = (&mut self.file, &mut self.sequence);
        compressed(&src, &plan, self.effort, false, &mut |piece| {
            if default_image {
                chunk(file, b"IDAT", piece);
            } else {
                let mut d = sequence.to_be_bytes().to_vec();
                *sequence += 1;
                d.extend_from_slice(piece);
                chunk(file, b"fdAT", &d);
            }
        });
    }

    /// The finished file.
    pub fn finish(mut self) -> Result<Vec<u8>, Error> {
        if self.frames == 0 {
            return Err(Error::Invalid("no frames"));
        }
        self.flush();
        self.file[self.actl..self.actl + 4].copy_from_slice(&self.frames.to_be_bytes());
        let crc = crc32(0, &self.file[self.actl - 4..self.actl + 8]);
        self.file[self.actl + 8..self.actl + 12].copy_from_slice(&crc.to_be_bytes());
        chunk(&mut self.file, b"IEND", &[]);
        Ok(self.file)
    }
}

#[cfg(test)]
mod tests {
    use super::super::read::{info, read};
    use super::*;
    use dovo_base::pixels::{Format, Limits, Picture};

    fn picture(layout: Layout, bits: u8, w: usize, h: usize, f: impl Fn(usize, usize, usize) -> u16) -> Picture {
        let format = Format::new(layout, bits);
        let mut p = Picture::new(w, h, format, &Limits::DEFAULT).unwrap();
        let ch = layout.channels();
        if bits > 8 {
            let mut plane = p.plane_u16_mut(0).unwrap();
            for y in 0..h {
                for (i, v) in plane.row_mut(y).iter_mut().enumerate() {
                    *v = f(i / ch, y, i % ch);
                }
            }
        } else {
            let mut plane = p.plane_u8_mut(0).unwrap();
            for y in 0..h {
                for (i, v) in plane.row_mut(y).iter_mut().enumerate() {
                    *v = f(i / ch, y, i % ch) as u8;
                }
            }
        }
        p
    }

    fn round_trip(p: &Picture, effort: Effort, interlaced: bool) -> (Picture, ColourType, u8) {
        let file = write(&p.view(), &Metadata::default(), &Options { effort, interlaced, ..Options::default() }).unwrap();
        let i = info(&file).unwrap();
        (read(&file, &Limits::DEFAULT).unwrap().picture, i.header.colour, i.header.depth)
    }

    #[test]
    fn reductions_round_trip() {
        let noise = |x: usize, y: usize, c: usize| (((x * 73_856_093) ^ (y * 19_349_663) ^ (c * 83_492_791)).wrapping_mul(2_654_435_761) >> 13) as u16;
        let cases: Vec<(Picture, ColourType, u8)> = vec![
            (picture(Layout::Rgb, 8, 37, 21, |x, y, c| noise(x, y, c) & 0xFF), ColourType::Rgb, 8),
            (picture(Layout::Rgba, 8, 37, 21, |x, y, c| if c == 3 { 255 } else { noise(x, y, c) & 0xFF }), ColourType::Rgb, 8),
            (picture(Layout::Rgba, 8, 37, 21, |x, y, c| noise(x, y, c) & 0xFF), ColourType::Rgba, 8),
            (picture(Layout::Rgb, 8, 37, 21, |x, y, _| noise(x, y, 0) & 0xFF), ColourType::Gray, 8),
            (picture(Layout::Gray, 8, 37, 21, |x, y, _| if (x + y) % 3 == 0 { 255 } else { 0 }), ColourType::Gray, 1),
            (picture(Layout::Gray, 8, 37, 21, |x, y, _| ((x + y) % 4 * 85) as u16), ColourType::Gray, 2),
            (picture(Layout::Rgb, 8, 37, 21, |x, _, c| [[255, 0, 0], [0, 9, 200], [1, 2, 3]][x % 3][c]), ColourType::Indexed, 2),
            (picture(Layout::Rgba, 8, 40, 40, |x, y, c| [[255, 0, 0, 128], [0, 9, 200, 255], [7, 7, 7, 0]][(x + y) % 3][c]), ColourType::Indexed, 2),
            (picture(Layout::Rgb, 16, 19, 9, |x, y, c| noise(x, y, c).wrapping_mul(977)), ColourType::Rgb, 16),
            (picture(Layout::Rgb, 16, 37, 21, |x, y, c| (noise(x, y, c) & 0xFF) * 257), ColourType::Rgb, 8),
            (picture(Layout::GrayAlpha, 16, 19, 9, |x, y, c| if c == 1 { 0xFFFF } else { noise(x, y, c).wrapping_mul(511) }), ColourType::Gray, 16),
        ];
        for (p, colour, depth) in cases {
            for effort in [Effort::Fast, Effort::Default, Effort::Best] {
                for interlaced in [false, true] {
                    let (back, c, d) = round_trip(&p, effort, interlaced);
                    if effort != Effort::Fast {
                        assert_eq!((c, d), (colour, depth), "{:?} {effort:?}", p.format.layout);
                    }
                    // Same pixels; reductions may drop an opaque alpha or widen gray to RGB.
                    for y in 0..p.height {
                        for x in 0..p.width {
                            let a = Source::of(&p.view()).pixel(y, x);
                            let b = Source::of(&back.view()).pixel(y, x);
                            let norm = |s: &Source, mut px: [u16; 4]| {
                                if s.channels <= 2 {
                                    px = [px[0], px[0], px[0], px[1]];
                                }
                                if !s.has_alpha {
                                    px[3] = if s.rows16.is_some() { 0xFFFF } else { 255 };
                                }
                                if s.rows16.is_some() { px } else { px.map(|v| v * 257) }
                            };
                            assert_eq!(
                                norm(&Source::of(&p.view()), a),
                                norm(&Source::of(&back.view()), b),
                                "{:?} {effort:?} {interlaced} at {x},{y}",
                                p.format.layout
                            );
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn odd_depths_and_metadata() {
        let p = picture(Layout::Gray, 10, 5, 3, |x, y, _| (x * 200 + y) as u16);
        let meta = Metadata { icc: Some(crate::metadata::icc::sample(b"GRAY")), xmp: Some(b"<x/>".to_vec()), ..Metadata::default() }
            .with_exif(crate::metadata::exif::only_orientation(crate::metadata::Orientation::Rotate90));
        let file = write(&p.view(), &meta, &Options::default()).unwrap();
        let i = info(&file).unwrap();
        assert_eq!(i.header.depth, 16);
        assert_eq!(i.colour.significant_bits.as_deref(), Some(&[10u8][..]));
        assert_eq!(i.metadata, meta);
        let back = read(&file, &Limits::DEFAULT).unwrap().picture;
        assert_eq!(back.plane_u16(0).unwrap().row(0)[1], scale_to_16(200, 10));
        assert_eq!(scale_to_16(1023, 10), 0xFFFF);
        assert_eq!(scale_to_16(0x2AB, 10), 0xAAEA);
        let stripped = write(&p.view(), &meta, &Options { keep: Keep::ColourOnly, ..Options::default() }).unwrap();
        let m = info(&stripped).unwrap().metadata;
        assert!(m.exif.is_none() && m.xmp.is_none() && m.icc.is_some());
    }

    impl<'a> Source<'a> {
        fn of(p: &PictureRef<'a>) -> Source<'a> {
            let l = p.format.layout;
            Source {
                width: p.width,
                height: p.height,
                channels: l.channels(),
                has_alpha: l.has_alpha(),
                swap: matches!(l, Layout::Bgr | Layout::Bgra),
                rows8: p.plane_u8(0),
                rows16: p.plane_u16(0),
                bits: p.format.bits,
            }
        }
    }

    #[test]
    fn animations_round_trip_with_cropping() {
        let (w, h) = (20, 12);
        let frame = |t: usize| {
            picture(Layout::Rgba, 8, w, h, |x, y, c| {
                let hole = (x + t).is_multiple_of(7) && y > 5;
                match c {
                    3 => {
                        if hole {
                            0
                        } else if x == t {
                            128
                        } else {
                            255
                        }
                    }
                    _ if hole => 0,
                    _ => ((x / 3 + y + c + if x > 10 { t } else { 0 }) * 37 % 256) as u16,
                }
            })
        };
        let frames: Vec<Picture> = [0, 1, 1, 2, 3, 4].iter().map(|&t| frame(t)).collect();
        let mut wr = AnimationWriter::new(w, h, 3, &Metadata::default(), &Options::default(), &Limits::DEFAULT).unwrap();
        for f in &frames {
            wr.add(&f.view(), 40).unwrap();
        }
        let file = wr.finish().unwrap();
        let mut got = Vec::new();
        let (anim, damage) = super::super::read::read_frames(&file, &Limits::DEFAULT, |f| {
            got.push((f.control.delay_ms(), f.canvas.to_picture()));
            crate::formats::Flow::Continue
        })
        .unwrap();
        assert_eq!((anim.frames, anim.plays, damage), (5, 3, None));
        let want = [0, 1, 3, 4, 5];
        for (k, (delay, p)) in got.iter().enumerate() {
            assert_eq!(*delay, if k == 1 { 80 } else { 40 });
            assert_eq!(p.planes[0].data, frames[want[k]].planes[0].data, "frame {k}");
        }
        // The first frame is the still picture readers without animation show.
        assert_eq!(read(&file, &Limits::DEFAULT).unwrap().picture.planes[0].data, frames[0].planes[0].data);
    }

    #[test]
    fn an_animation_whose_frame_count_is_wrong_is_its_default_image() {
        let frames: Vec<Picture> = (0..4).map(|t| picture(Layout::Rgba, 8, 8, 6, |x, y, c| if c == 3 { 255 } else { ((x + y * 3 + c + t * 50) * 29 % 256) as u16 })).collect();
        let mut wr = AnimationWriter::new(8, 6, 0, &Metadata::default(), &Options::default(), &Limits::DEFAULT).unwrap();
        for f in &frames {
            wr.add(&f.view(), 40).unwrap();
        }
        let file = wr.finish().unwrap();
        let at = file.windows(4).position(|k| k == b"acTL").unwrap() + 4;
        let with_count = |n: u32| {
            let mut f = file.clone();
            f[at..at + 4].copy_from_slice(&n.to_be_bytes());
            let crc = crc32(0, &f[at - 4..at + 8]);
            f[at + 8..at + 12].copy_from_slice(&crc.to_be_bytes());
            f
        };
        let probe = |f: &[u8]| {
            let p = crate::formats::probe::probe(f).unwrap();
            (p.frames, p.animated)
        };
        assert_eq!(probe(&with_count(4)), (4, true));
        // One too few and one too many (as the APNG test suite's 47 and 48): not an animation; the
        // default image, whole, as a still.
        for n in [3, 5] {
            let f = with_count(n);
            assert_eq!(probe(&f), (1, false), "{n}");
            assert!(super::super::read::read_frames(&f, &Limits::DEFAULT, |_| crate::formats::Flow::Continue).is_err(), "{n}");
            let d = read(&f, &Limits::DEFAULT).unwrap();
            assert_eq!((d.picture.planes[0].data == frames[0].planes[0].data, d.damage), (true, None), "{n}");
        }
        // Cut short before its end, it keeps the frames it holds.
        let cut = &with_count(4)[..file.len() - 12];
        let mut held = 0;
        let (_, damage) = super::super::read::read_frames(cut, &Limits::DEFAULT, |_| {
            held += 1;
            crate::formats::Flow::Continue
        })
        .unwrap();
        assert_eq!((held, damage), (4, Some(Error::Truncated)));
    }

    #[test]
    fn bands_write_the_same_file_as_the_whole() {
        // Many colours, alpha not all opaque: nothing for the whole-picture writer to reduce.
        let rgba = picture(Layout::Rgba, 8, 300, 220, |x, y, c| ((x * (c + 3) + y * (7 - c) + x * y / 5) % 256) as u16);
        let wide = picture(Layout::Bgr, 16, 90, 31, |x, y, c| ((x * 977 + y * 131 + c * 4099) % 65536) as u16);
        for p in [&rgba, &wide] {
            for effort in [Effort::Fast, Effort::Default] {
                let o = Options { effort, ..Options::default() };
                let whole = write(&p.view(), &Metadata::default(), &o).unwrap();
                for band in [1, 7, 64] {
                    let mut e = Encoder::new(p.width, p.height, p.format, &Metadata::default(), &o).unwrap();
                    for y in (0..p.height).step_by(band) {
                        e.push(&p.tile(0, y, p.width, band.min(p.height - y)).unwrap()).unwrap();
                    }
                    assert_eq!(e.finish().unwrap(), whole, "{:?} {effort:?} bands of {band}", p.format);
                }
            }
        }
        let e = Encoder::new(300, 220, rgba.format, &Metadata::default(), &Options::default()).unwrap();
        assert_eq!(e.finish(), Err(Error::Truncated));
    }

    #[test]
    fn bands_leave_out_opaque_alpha_and_add_it_back_at_the_first_clear_row() {
        let banded = |p: &Picture, band: usize| {
            let mut e = Encoder::new(p.width, p.height, p.format, &Metadata::default(), &Options::default()).unwrap();
            for y in (0..p.height).step_by(band) {
                e.push(&p.tile(0, y, p.width, band.min(p.height - y)).unwrap()).unwrap();
            }
            let file = e.finish().unwrap();
            (info(&file).unwrap().header.colour, read(&file, &Limits::DEFAULT).unwrap().picture)
        };
        let colour = |x: usize, y: usize, c: usize| ((x * (c + 3) + y * (7 - c) + x * y / 5) % 256) as u16;
        // All opaque (a rendered page): RGB, the same colours.
        let opaque = picture(Layout::Rgba, 8, 120, 90, |x, y, c| if c == 3 { 255 } else { colour(x, y, c) });
        let rgb = picture(Layout::Rgb, 8, 120, 90, colour);
        let wide = picture(Layout::Rgba, 16, 40, 30, |x, y, c| if c == 3 { 65535 } else { colour(x, y, c) * 257 });
        for band in [1, 7, 90] {
            let (kind, got) = banded(&opaque, band);
            assert_eq!(kind, ColourType::Rgb, "bands of {band}");
            assert_eq!(got.planes[0].data, rgb.planes[0].data, "bands of {band}");
        }
        assert_eq!(banded(&wide, 8).0, ColourType::Rgb);
        // Clear from row 50 on: RGBA, every pixel as given, the opaque rows before it included.
        for (layout, bits) in [(Layout::Rgba, 8), (Layout::GrayAlpha, 8), (Layout::Bgra, 16)] {
            let max = if bits > 8 { 65535 } else { 255 };
            let ch = layout.channels();
            let p = picture(layout, bits, 120, 90, |x, y, c| if c == ch - 1 { if y < 50 { max } else { (x * 2) as u16 } } else { colour(x, y, c) * if bits > 8 { 257 } else { 1 } });
            for band in [1, 7, 64] {
                let (kind, got) = banded(&p, band);
                assert_eq!(kind, if ch == 2 { ColourType::GrayAlpha } else { ColourType::Rgba }, "{layout:?} bands of {band}");
                let whole = read(&write(&p.view(), &Metadata::default(), &Options::default()).unwrap(), &Limits::DEFAULT).unwrap().picture;
                assert_eq!(got.planes[0].data, whole.planes[0].data, "{layout:?} bands of {band}");
            }
        }
    }
}
