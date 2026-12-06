//! JPEG: reading ([`read`], [`read_bands`], [`info`], at 1/2, 1/4 or 1/8 size with
//! [`read_scaled`] and [`read_bands_scaled`]) and writing ([`write`], or from bands with an
//! [`Encoder`]).
//!
//! Baseline, extended (8- and 12-bit) and progressive files, Huffman or arithmetic coded, every
//! whole-number chroma subsampling, restart markers, gray, Y'CbCr, RGB, CMYK and YCCK. Pictures come out
//! exactly as the reference decoder's default path gives them: accurate integer inverse DCT,
//! interpolated ("fancy") chroma upsampling, its colour conversion; gray as Gray, colour as RGB,
//! four components as CMYK (inverted when [`Info::cmyk_inverted`] says so, as Adobe software
//! writes them), 12-bit files as 12-bit samples. The EXIF orientation is reported in the
//! metadata, never applied.

mod arith;
pub(crate) mod colour;
mod decode;
#[cfg(test)]
pub(crate) mod fdct;
mod huffman;
pub(crate) mod idct;
mod parse;
pub(crate) mod tables;
mod trellis;
pub(crate) mod write;

use dovo_base::pixels::{Format, Layout, Limits, Picture};

pub use self::write::{Encoder, Options, Subsampling, Tuning, scaled_table, write};

use self::colour::Convert;
use self::idct::Sample;
use self::parse::{Event, Parser, Scan};
use crate::formats::{Band, Decoded, Error, Flow, check_size};
use crate::metadata::Metadata;

/// How the file is coded.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Coding {
    Baseline,
    /// Sequential, 12-bit or with more than two tables of a kind.
    Extended,
    Progressive,
}

/// What the file's components hold.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ColourModel {
    Gray,
    YCbCr,
    Rgb,
    Cmyk,
    /// Y'CbCr for the C, M and Y inks, with K kept as it is.
    Ycck,
}

/// What a file says about its picture, read without decoding it.
#[derive(Clone, Debug)]
pub struct Info {
    pub width: u32,
    pub height: u32,
    /// Bits per sample: 8 or 12.
    pub precision: u8,
    pub coding: Coding,
    /// Arithmetic coding (rather than Huffman).
    pub arithmetic: bool,
    pub colour: ColourModel,
    /// Horizontal and vertical sampling factors of each component.
    pub sampling: Vec<(u8, u8)>,
    /// The CMYK samples are stored inverted (0 is full ink), as Adobe software writes them.
    pub cmyk_inverted: bool,
    /// The format pictures are read into.
    pub format: Format,
    pub metadata: Metadata,
}

/// Reads markers up to the first scan; fails when the file ends before it.
fn first_scan(p: &mut Parser) -> Result<Scan, Error> {
    match p.next()? {
        Event::Scan(s) => Ok(s),
        Event::End => Err(Error::Invalid("no scan before the end of the image")),
    }
}

fn info_of(p: &Parser) -> Result<Info, Error> {
    let frame = p.frame.as_ref().ok_or(Error::Invalid("scan before the frame header"))?;
    let convert = decode::convert_for(p, frame)?;
    let (colour, layout) = match convert {
        Convert::Gray => (ColourModel::Gray, Layout::Gray),
        Convert::YccToRgb => (ColourModel::YCbCr, Layout::Rgb),
        Convert::Rgb => (ColourModel::Rgb, Layout::Rgb),
        Convert::Cmyk => (ColourModel::Cmyk, Layout::Cmyk),
        Convert::YcckToCmyk => (ColourModel::Ycck, Layout::Cmyk),
    };
    let coding = match frame.marker {
        0xC2 | 0xCA => Coding::Progressive,
        0xC0 => Coding::Baseline,
        _ => Coding::Extended,
    };
    let mut metadata = Metadata { xmp: p.xmp.map(<[u8]>::to_vec), icc: p.icc(), ..Metadata::default() };
    if let Some(exif) = p.exif {
        metadata = metadata.with_exif(exif.to_vec());
    }
    Ok(Info {
        width: frame.width as u32,
        height: frame.height as u32,
        precision: frame.precision,
        coding,
        arithmetic: frame.arithmetic(),
        colour,
        sampling: frame.comps.iter().map(|c| (c.h as u8, c.v as u8)).collect(),
        cmyk_inverted: layout == Layout::Cmyk && p.adobe.is_some(),
        format: Format::new(layout, frame.precision),
        metadata,
    })
}

/// The file's header and metadata, without decoding the picture.
pub fn info(data: &[u8]) -> Result<Info, Error> {
    let mut p = Parser::new(data)?;
    first_scan(&mut p)?;
    info_of(&p)
}

/// Writing output rows into a picture of either sample size.
trait Store: Sample {
    fn put(p: &mut Picture, y: usize, row: &[Self]);
}

impl Store for u8 {
    fn put(p: &mut Picture, y: usize, row: &[u8]) {
        p.plane_u8_mut(0).expect("8-bit picture").row_mut(y).copy_from_slice(row);
    }
}

impl Store for u16 {
    fn put(p: &mut Picture, y: usize, row: &[u16]) {
        p.plane_u16_mut(0).expect("12-bit picture").row_mut(y).copy_from_slice(row);
    }
}

/// Parses up to the first scan and checks the picture's size: the parser, the scan and the info.
fn start<'a>(data: &'a [u8], limits: &Limits) -> Result<(Parser<'a>, Scan, Info), Error> {
    start_given(data, None, limits)
}

fn start_given<'a>(data: &'a [u8], given: Option<Convert>, limits: &Limits) -> Result<(Parser<'a>, Scan, Info), Error> {
    let mut p = Parser::new(data)?;
    p.given = given;
    let scan = first_scan(&mut p)?;
    let info = info_of(&p)?;
    check_size(limits, info.width as usize, info.height as usize, info.format)?;
    Ok((p, scan, info))
}

fn run<S: Store>(p: &mut Parser, scan: Scan, scale: Scale, limits: &Limits, mut emit: impl FnMut(usize, &[S]) -> Flow) -> Result<Option<Error>, Error> {
    decode::decode::<S>(p, scan, scale.eighths(), limits, &mut emit)
}

/// The size to decode at: the full picture or 1/2, 1/4 or 1/8 of it (rounded up), made by
/// smaller inverse transforms as the reference decoder does (`-scale`), so much faster than
/// decoding whole and resizing.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Scale {
    #[default]
    Full,
    Half,
    Quarter,
    Eighth,
}

impl Scale {
    /// Output samples an 8 × 8 block becomes, across.
    pub fn eighths(self) -> usize {
        match self {
            Scale::Full => 8,
            Scale::Half => 4,
            Scale::Quarter => 2,
            Scale::Eighth => 1,
        }
    }

    /// Samples a side of `full` samples becomes.
    pub fn len(self, full: usize) -> usize {
        decode::scaled_len(full, self.eighths())
    }

    /// The smallest scale whose output is still at least `width × height` for a picture of
    /// `full_width × full_height`.
    pub fn at_least(full_width: usize, full_height: usize, width: usize, height: usize) -> Scale {
        [Scale::Eighth, Scale::Quarter, Scale::Half]
            .into_iter()
            .find(|s| decode::scaled_len(full_width, s.eighths()) >= width && decode::scaled_len(full_height, s.eighths()) >= height)
            .unwrap_or(Scale::Full)
    }
}

/// Decodes the picture. A damaged file gives what could be decoded, with `damage` set (the
/// rest of the picture as the reference decoder fills it: flat gray where data is missing).
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    read_given(data, None, Scale::Full, limits)
}

/// Decodes the picture at `scale`.
pub fn read_scaled(data: &[u8], scale: Scale, limits: &Limits) -> Result<Decoded, Error> {
    read_given(data, None, scale, limits)
}

/// Decodes a JPEG stream kept inside another format, whose colour model that format gives
/// (`Gray`, `YCbCr` turned to RGB, `Rgb` or `Cmyk` as stored) instead of the stream's markers.
pub(crate) fn read_embedded(data: &[u8], colour: ColourModel, limits: &Limits) -> Result<Decoded, Error> {
    let given = match colour {
        ColourModel::Gray => Convert::Gray,
        ColourModel::YCbCr => Convert::YccToRgb,
        ColourModel::Rgb => Convert::Rgb,
        ColourModel::Cmyk => Convert::Cmyk,
        ColourModel::Ycck => Convert::YcckToCmyk,
    };
    read_given(data, Some(given), Scale::Full, limits)
}

fn read_given(data: &[u8], given: Option<Convert>, scale: Scale, limits: &Limits) -> Result<Decoded, Error> {
    let (mut p, scan, info) = start_given(data, given, limits)?;
    let (width, height) = (decode::scaled_len(info.width as usize, scale.eighths()), decode::scaled_len(info.height as usize, scale.eighths()));
    let mut picture = Picture::new(width, height, info.format, limits)?;
    let damage = if info.precision == 8 {
        run::<u8>(&mut p, scan, scale, limits, |y, row| {
            u8::put(&mut picture, y, row);
            Flow::Continue
        })?
    } else {
        run::<u16>(&mut p, scan, scale, limits, |y, row| {
            u16::put(&mut picture, y, row);
            Flow::Continue
        })?
    };
    Ok(Decoded { picture, metadata: info.metadata, damage })
}

/// Decodes the picture in bands of `band_rows` rows, handing each to `f` until it says stop. A
/// file of one interleaved scan (most files) is decoded as it goes, holding only a few rows; a
/// progressive or multi-scan file needs the coefficients of the whole picture first. Returns the
/// file's information and what was wrong with it, if anything.
pub fn read_bands(data: &[u8], limits: &Limits, band_rows: usize, f: impl FnMut(Band<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    read_bands_scaled(data, Scale::Full, limits, band_rows, f)
}

/// As [`read_bands`], at `scale` (bands of the scaled picture; the info keeps the file's size).
pub fn read_bands_scaled(
    data: &[u8],
    scale: Scale,
    limits: &Limits,
    band_rows: usize,
    mut f: impl FnMut(Band<'_>) -> Flow,
) -> Result<(Info, Option<Error>), Error> {
    let (mut p, scan, info) = start(data, limits)?;
    let (width, height) = (decode::scaled_len(info.width as usize, scale.eighths()), decode::scaled_len(info.height as usize, scale.eighths()));
    let band_rows = band_rows.clamp(1, height);
    let mut band = Picture::new(width, band_rows, info.format, limits)?;
    let mut y0 = 0;
    let mut row_done = |band: &mut Picture, y: usize| -> Flow {
        let n = y + 1 - y0;
        if n < band_rows && y + 1 < height {
            return Flow::Continue;
        }
        let flow = f(Band { y: y0, picture: band.tile(0, 0, width, n).expect("band inside the picture") });
        y0 = y + 1;
        flow
    };
    let damage = if info.precision == 8 {
        run::<u8>(&mut p, scan, scale, limits, |y, row| {
            u8::put(&mut band, y - y0_of(y, band_rows), row);
            row_done(&mut band, y)
        })?
    } else {
        run::<u16>(&mut p, scan, scale, limits, |y, row| {
            u16::put(&mut band, y - y0_of(y, band_rows), row);
            row_done(&mut band, y)
        })?
    };
    Ok((info, damage))
}

/// The first row of the band holding row `y`.
fn y0_of(y: usize, band_rows: usize) -> usize {
    y / band_rows * band_rows
}

#[cfg(test)]
mod conformance;
