//! Image file formats: telling them apart ([`detect`]), reading and writing them.
//!
//! Every reader checks the sizes a file gives against [`Limits`] before it allocates, and
//! decodes damaged files as far as they go: a [`Decoded`] picture says what was wrong with the
//! file in `damage`, with the rows it couldn't reach left as the reader filled them. Readers that
//! produce rows in order also hand them out in bands ([`Band`]) as they finish, so a large
//! picture can be processed without holding it whole.

use dovo_base::pixels::{Limits, Picture, PictureError, PictureRef};

use crate::metadata::Metadata;

pub mod bmp;
pub mod detect;
mod fax;
pub mod gif;
pub mod heif;
pub mod ico;
pub mod jpeg;
pub mod png;
pub mod probe;
pub mod tiff;
pub mod webp;

#[cfg(test)]
mod suites;

/// Why a file couldn't be read (or was read only in part).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// Not this format, or a structure no valid file has.
    Invalid(&'static str),
    /// Valid, but a feature this reader doesn't decode.
    Unsupported(&'static str),
    /// The file ends before the picture does.
    Truncated,
    /// The picture is larger than the limits allow.
    TooLarge(PictureError),
}

impl From<PictureError> for Error {
    fn from(e: PictureError) -> Error {
        Error::TooLarge(e)
    }
}

impl From<crate::raster::OpError> for Error {
    fn from(e: crate::raster::OpError) -> Error {
        use crate::raster::OpError;
        match e {
            OpError::Layout(what) => Error::Unsupported(what),
            OpError::Invalid(what) => Error::Invalid(what),
            OpError::TooLarge(e) => Error::TooLarge(e),
            OpError::Cancelled => Error::Invalid("cancelled"),
        }
    }
}

/// A decoded still picture.
#[derive(Clone, Debug)]
pub struct Decoded {
    pub picture: Picture,
    pub metadata: Metadata,
    /// What was wrong with a damaged file; the picture holds everything decoded before it.
    pub damage: Option<Error>,
}

/// Rows `y .. y + picture.height` of a picture being decoded.
#[derive(Clone, Debug)]
pub struct Band<'a> {
    pub y: usize,
    pub picture: PictureRef<'a>,
}

/// Whether a reader should go on after a band.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Flow {
    Continue,
    Stop,
}

/// Decodes a picture in any format the engine reads (an animation's first frame or default
/// picture), telling the format from its bytes.
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    use detect::ImageFormat;
    match detect::detect(&data[..data.len().min(detect::SNIFF_BYTES)]) {
        Some(ImageFormat::Jpeg) => jpeg::read(data, limits),
        Some(ImageFormat::Png | ImageFormat::Apng) => png::read(data, limits),
        Some(ImageFormat::Gif) => gif::read(data, limits),
        Some(ImageFormat::Bmp) => bmp::read(data, limits),
        Some(ImageFormat::Ico) => ico::read(data, limits),
        Some(ImageFormat::Tiff) => tiff::read(data, limits),
        Some(ImageFormat::WebP) => webp::read(data, limits),
        Some(_) => Err(Error::Unsupported("format")),
        None => Err(Error::Invalid("not a picture file")),
    }
}

/// Checks a size a file gives before anything is allocated for it.
pub(crate) fn check_size(limits: &Limits, width: usize, height: usize, format: dovo_base::pixels::Format) -> Result<(), Error> {
    limits.check(width, height, format).map_err(Error::TooLarge)
}

/// Pictures from this many pixels on are worked on all cores, a band of rows or a strip each.
pub(crate) const PARALLEL_PIXELS: usize = 1 << 20;

/// Calls `f(y, row)` for each `stride`-byte row of `out`, on all cores in bands of rows when the
/// picture has `PARALLEL_PIXELS` or more (`pixels`).
pub(crate) fn for_rows(out: &mut [u8], stride: usize, pixels: usize, f: impl Fn(usize, &mut [u8]) + Sync) {
    if stride == 0 {
        return;
    }
    let rows = out.len() / stride;
    let threads = if pixels >= PARALLEL_PIXELS { dovo_base::threads::cores().min(rows) } else { 1 };
    if threads <= 1 {
        for (y, row) in out.chunks_exact_mut(stride).enumerate() {
            f(y, row);
        }
        return;
    }
    let band = rows.div_ceil(threads);
    std::thread::scope(|scope| {
        for (i, rows) in out.chunks_mut(band * stride).enumerate() {
            let f = &f;
            scope.spawn(move || {
                for (y, row) in rows.chunks_exact_mut(stride).enumerate() {
                    f(i * band + y, row);
                }
            });
        }
    });
}
