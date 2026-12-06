//! Pictures: the one in-memory picture type the image formats, the photo tools and the video
//! decoders share.
//!
//! A [`Picture`] is a width and height, a [`Format`] (sample layout, bits per sample, alpha
//! handling and, for Y'CbCr, the matrix and range) and one to four planes of samples. Packed
//! layouts (gray, gray + alpha, RGB, RGBA, BGR, BGRA, CMYK) keep every channel of a pixel together
//! in one plane; Y'CbCr layouts keep Y', Cb and Cr in three planes, with chroma at full, half
//! width, or half width and height. Samples are `u8` up to 8 bits and `u16` above. Rows are
//! `stride` samples apart, so a plane can be a window into a larger buffer.
//!
//! [`PlaneRef`] and [`PlaneMut`] are borrowed views of one plane (rows, and tiles: rectangles of
//! a plane); [`PictureRef`] is a borrowed picture, which is what the decoders' own plane storage
//! ([`PicturePlanes`]) and tiles of a [`Picture`] hand to code that works on any picture.

pub mod yuv;

pub use yuv::{Matrix, Range, YuvSpec};

/// How a picture's samples are arranged.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Layout {
    Gray,
    GrayAlpha,
    Rgb,
    Rgba,
    Bgr,
    Bgra,
    /// Cyan, magenta, yellow, black, packed. Stored as the file holds them (JPEG files from print
    /// software keep them inverted; the reader says so in its own metadata).
    Cmyk,
    /// Three planes, chroma at half width and half height.
    Yuv420,
    /// Three planes, chroma at half width.
    Yuv422,
    /// Three planes at full size.
    Yuv444,
}

impl Layout {
    /// Channels per pixel (packed layouts) or planes (Y'CbCr).
    pub const fn channels(self) -> usize {
        match self {
            Layout::Gray => 1,
            Layout::GrayAlpha => 2,
            Layout::Rgb | Layout::Bgr | Layout::Yuv420 | Layout::Yuv422 | Layout::Yuv444 => 3,
            Layout::Rgba | Layout::Bgra | Layout::Cmyk => 4,
        }
    }

    /// Planes the layout stores.
    pub const fn plane_count(self) -> usize {
        if self.is_yuv() { 3 } else { 1 }
    }

    pub const fn is_yuv(self) -> bool {
        matches!(self, Layout::Yuv420 | Layout::Yuv422 | Layout::Yuv444)
    }

    pub const fn has_alpha(self) -> bool {
        matches!(self, Layout::GrayAlpha | Layout::Rgba | Layout::Bgra)
    }

    /// Chroma subsampling as (horizontal, vertical) shifts; (0, 0) for packed layouts.
    pub const fn chroma_shift(self) -> (u8, u8) {
        match self {
            Layout::Yuv420 => (1, 1),
            Layout::Yuv422 => (1, 0),
            _ => (0, 0),
        }
    }

    /// The Y'CbCr layout with these chroma shifts, if there is one.
    pub const fn yuv_with_shift(x: u8, y: u8) -> Option<Layout> {
        match (x, y) {
            (0, 0) => Some(Layout::Yuv444),
            (1, 0) => Some(Layout::Yuv422),
            (1, 1) => Some(Layout::Yuv420),
            _ => None,
        }
    }
}

/// Whether colour samples are multiplied by alpha.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub enum Alpha {
    /// Colour as is; alpha says how much of it covers what is below (PNG, GIF, WebP files).
    #[default]
    Straight,
    /// Colour already multiplied by alpha (compositing and resizing work this way).
    Premultiplied,
}

/// What a picture's samples are.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Format {
    pub layout: Layout,
    /// Significant bits per sample, 1 to 16: stored in `u8` up to 8, `u16` above (in the low bits).
    pub bits: u8,
    pub alpha: Alpha,
    /// Matrix and range of Y'CbCr layouts (ignored for the others).
    pub yuv: YuvSpec,
}

impl Format {
    pub const fn new(layout: Layout, bits: u8) -> Format {
        Format { layout, bits, alpha: Alpha::Straight, yuv: YuvSpec::JPEG }
    }

    pub const fn yuv(layout: Layout, bits: u8, yuv: YuvSpec) -> Format {
        Format { layout, bits, alpha: Alpha::Straight, yuv }
    }

    /// Samples are `u16` (more than 8 bits).
    pub const fn wide(self) -> bool {
        self.bits > 8
    }

    /// Largest sample value.
    pub const fn max_value(self) -> u16 {
        ((1u32 << self.bits) - 1) as u16
    }

    /// Samples per row of plane `index` for a picture `width` pixels wide.
    pub const fn plane_row_samples(self, index: usize, width: usize) -> usize {
        if self.layout.is_yuv() {
            if index == 0 { width } else { chroma_len(width, self.layout.chroma_shift().0) }
        } else {
            width * self.layout.channels()
        }
    }

    /// Rows of plane `index` for a picture `height` pixels tall.
    pub const fn plane_rows(self, index: usize, height: usize) -> usize {
        if self.layout.is_yuv() && index > 0 { chroma_len(height, self.layout.chroma_shift().1) } else { height }
    }
}

/// Samples of a chroma plane along an edge of `len` luma samples, subsampled by `2^shift`.
pub const fn chroma_len(len: usize, shift: u8) -> usize {
    (len + (1 << shift) - 1) >> shift
}

/// A sample type: `u8` (up to 8 bits) or `u16`.
pub trait Sample: Copy + Default + Send + Sync + PartialEq + 'static {
    fn to_f32(self) -> f32;
    /// `v` rounded to the nearest sample and clamped to `0 ..= max`.
    fn from_f32(v: f32, max: f32) -> Self;
    fn to_u32(self) -> u32;
    fn from_u32(v: u32) -> Self;
}

impl Sample for u8 {
    #[inline(always)]
    fn to_f32(self) -> f32 {
        self as f32
    }
    #[inline(always)]
    fn from_f32(v: f32, max: f32) -> u8 {
        (v + 0.5).clamp(0.0, max) as u8
    }
    #[inline(always)]
    fn to_u32(self) -> u32 {
        self as u32
    }
    #[inline(always)]
    fn from_u32(v: u32) -> u8 {
        v as u8
    }
}

impl Sample for u16 {
    #[inline(always)]
    fn to_f32(self) -> f32 {
        self as f32
    }
    #[inline(always)]
    fn from_f32(v: f32, max: f32) -> u16 {
        (v + 0.5).clamp(0.0, max) as u16
    }
    #[inline(always)]
    fn to_u32(self) -> u32 {
        self as u32
    }
    #[inline(always)]
    fn from_u32(v: u32) -> u16 {
        v as u16
    }
}

/// Index of the alpha channel within a pixel, if the layout has one.
pub const fn alpha_index(layout: Layout) -> Option<usize> {
    match layout {
        Layout::GrayAlpha => Some(1),
        Layout::Rgba | Layout::Bgra => Some(3),
        _ => None,
    }
}

/// Why a picture can't be made.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PictureError {
    /// Zero or over [`Limits`] width, height or pixel count.
    Size,
    /// More memory than the limits allow.
    Memory,
    /// Bits per sample outside 1 to 16, or alpha on a layout without it.
    Format,
}

/// Picture size limits, checked when a picture is made or a file says how big it is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Limits {
    pub max_width: u32,
    pub max_height: u32,
    pub max_pixels: u64,
    /// Bytes one picture's samples may take.
    pub max_bytes: u64,
}

impl Limits {
    /// Up to 65 535 pixels a side, 400 MP and 2 GB of samples: every camera's still and every
    /// panorama a phone makes, while a damaged header can't ask for more.
    pub const DEFAULT: Limits = Limits { max_width: 65_535, max_height: 65_535, max_pixels: 400_000_000, max_bytes: 2 << 30 };

    /// Whether a `width` × `height` picture in `format` fits.
    pub fn check(&self, width: usize, height: usize, format: Format) -> Result<(), PictureError> {
        if width == 0 || height == 0 || width as u64 > self.max_width as u64 || height as u64 > self.max_height as u64 {
            return Err(PictureError::Size);
        }
        if (width as u64) * (height as u64) > self.max_pixels {
            return Err(PictureError::Size);
        }
        if bytes_for(width, height, format) > self.max_bytes {
            return Err(PictureError::Memory);
        }
        Ok(())
    }
}

impl Default for Limits {
    fn default() -> Self {
        Limits::DEFAULT
    }
}

/// Bytes the samples of a tightly packed `width` × `height` picture take.
pub fn bytes_for(width: usize, height: usize, format: Format) -> u64 {
    let sample = if format.wide() { 2 } else { 1 };
    (0..format.layout.plane_count())
        .map(|i| format.plane_row_samples(i, width) as u64 * format.plane_rows(i, height) as u64 * sample)
        .sum()
}

/// One plane's samples.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PlaneData {
    U8(Vec<u8>),
    U16(Vec<u16>),
}

impl PlaneData {
    pub fn len(&self) -> usize {
        match self {
            PlaneData::U8(v) => v.len(),
            PlaneData::U16(v) => v.len(),
        }
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

/// One stored plane: samples, `stride` samples from one row to the next.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Plane {
    pub data: PlaneData,
    pub stride: usize,
}

/// A picture that owns its samples.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Picture {
    pub width: usize,
    pub height: usize,
    pub format: Format,
    pub planes: Vec<Plane>,
}

impl Picture {
    /// A picture of zero samples, tightly packed, within `limits`.
    pub fn new(width: usize, height: usize, format: Format, limits: &Limits) -> Result<Picture, PictureError> {
        if format.bits == 0 || format.bits > 16 {
            return Err(PictureError::Format);
        }
        limits.check(width, height, format)?;
        let planes = (0..format.layout.plane_count())
            .map(|i| {
                let stride = format.plane_row_samples(i, width);
                let n = stride * format.plane_rows(i, height);
                let data = if format.wide() { PlaneData::U16(vec![0; n]) } else { PlaneData::U8(vec![0; n]) };
                Plane { data, stride }
            })
            .collect();
        Ok(Picture { width, height, format, planes })
    }

    /// A packed 8-bit picture over `data` (`width * channels` samples a row, tightly packed).
    pub fn from_u8(width: usize, height: usize, format: Format, data: Vec<u8>) -> Option<Picture> {
        if format.wide() || format.layout.is_yuv() {
            return None;
        }
        let stride = format.plane_row_samples(0, width);
        (stride.checked_mul(height)? == data.len()).then(|| Picture { width, height, format, planes: vec![Plane { data: PlaneData::U8(data), stride }] })
    }

    /// A packed 16-bit picture over `data`.
    pub fn from_u16(width: usize, height: usize, format: Format, data: Vec<u16>) -> Option<Picture> {
        if !format.wide() || format.layout.is_yuv() {
            return None;
        }
        let stride = format.plane_row_samples(0, width);
        (stride.checked_mul(height)? == data.len()).then(|| Picture { width, height, format, planes: vec![Plane { data: PlaneData::U16(data), stride }] })
    }

    /// A borrowed view of the whole picture.
    pub fn view(&self) -> PictureRef<'_> {
        let planes = self.planes.iter().enumerate().map(|(i, p)| self.plane_view(i, p)).collect();
        PictureRef { width: self.width, height: self.height, format: self.format, planes }
    }

    fn plane_view<'a>(&self, index: usize, p: &'a Plane) -> PlaneView<'a> {
        let width = self.format.plane_row_samples(index, self.width);
        let height = self.format.plane_rows(index, self.height);
        match &p.data {
            PlaneData::U8(d) => PlaneView::U8(PlaneRef { data: d, stride: p.stride, width, height }),
            PlaneData::U16(d) => PlaneView::U16(PlaneRef { data: d, stride: p.stride, width, height }),
        }
    }

    /// Plane `index` as 8-bit samples.
    pub fn plane_u8(&self, index: usize) -> Option<PlaneRef<'_, u8>> {
        match self.view().planes.into_iter().nth(index)? {
            PlaneView::U8(p) => Some(p),
            PlaneView::U16(_) => None,
        }
    }

    /// Plane `index` as 16-bit samples.
    pub fn plane_u16(&self, index: usize) -> Option<PlaneRef<'_, u16>> {
        match self.view().planes.into_iter().nth(index)? {
            PlaneView::U16(p) => Some(p),
            PlaneView::U8(_) => None,
        }
    }

    /// Plane `index` as writable 8-bit samples.
    pub fn plane_u8_mut(&mut self, index: usize) -> Option<PlaneMut<'_, u8>> {
        let width = self.format.plane_row_samples(index, self.width);
        let height = self.format.plane_rows(index, self.height);
        match self.planes.get_mut(index)? {
            Plane { data: PlaneData::U8(d), stride } => Some(PlaneMut { data: d, stride: *stride, width, height }),
            _ => None,
        }
    }

    /// Plane `index` as writable 16-bit samples.
    pub fn plane_u16_mut(&mut self, index: usize) -> Option<PlaneMut<'_, u16>> {
        let width = self.format.plane_row_samples(index, self.width);
        let height = self.format.plane_rows(index, self.height);
        match self.planes.get_mut(index)? {
            Plane { data: PlaneData::U16(d), stride } => Some(PlaneMut { data: d, stride: *stride, width, height }),
            _ => None,
        }
    }

    /// A rectangle of the picture, or None when it isn't inside it or doesn't start on a chroma
    /// sample (even x, and even y for 4:2:0).
    pub fn tile(&self, x: usize, y: usize, width: usize, height: usize) -> Option<PictureRef<'_>> {
        self.view().tile(x, y, width, height)
    }
}

/// A borrowed plane of samples of type `T`: `height` rows of `width` samples, `stride` apart.
#[derive(Clone, Copy, Debug)]
pub struct PlaneRef<'a, T> {
    pub data: &'a [T],
    pub stride: usize,
    pub width: usize,
    pub height: usize,
}

impl<'a, T> PlaneRef<'a, T> {
    /// A view of `data`, or None when it doesn't hold `height` rows of `width` samples `stride`
    /// apart.
    pub fn new(data: &'a [T], stride: usize, width: usize, height: usize) -> Option<Self> {
        fits(data.len(), stride, width, height).then_some(PlaneRef { data, stride, width, height })
    }

    /// Row `y` (`width` samples).
    #[inline]
    pub fn row(&self, y: usize) -> &'a [T] {
        let start = y * self.stride;
        &self.data[start..start + self.width]
    }

    /// Every row, top to bottom.
    pub fn rows(&self) -> impl Iterator<Item = &'a [T]> + '_ {
        (0..self.height).map(move |y| self.row(y))
    }

    /// The rectangle at sample `x`, row `y`, or None when it isn't inside the plane.
    pub fn tile(&self, x: usize, y: usize, width: usize, height: usize) -> Option<PlaneRef<'a, T>> {
        if x.checked_add(width)? > self.width || y.checked_add(height)? > self.height {
            return None;
        }
        if width == 0 || height == 0 {
            return Some(PlaneRef { data: &[], stride: self.stride, width, height });
        }
        let start = y * self.stride + x;
        let end = start + (height - 1) * self.stride + width;
        Some(PlaneRef { data: &self.data[start..end], stride: self.stride, width, height })
    }
}

/// A writable plane of samples.
#[derive(Debug)]
pub struct PlaneMut<'a, T> {
    pub data: &'a mut [T],
    pub stride: usize,
    pub width: usize,
    pub height: usize,
}

impl<'a, T> PlaneMut<'a, T> {
    pub fn new(data: &'a mut [T], stride: usize, width: usize, height: usize) -> Option<Self> {
        fits(data.len(), stride, width, height).then_some(PlaneMut { data, stride, width, height })
    }

    #[inline]
    pub fn row(&self, y: usize) -> &[T] {
        let start = y * self.stride;
        &self.data[start..start + self.width]
    }

    #[inline]
    pub fn row_mut(&mut self, y: usize) -> &mut [T] {
        let start = y * self.stride;
        &mut self.data[start..start + self.width]
    }

    /// Every row, top to bottom, writable.
    pub fn rows_mut(&mut self) -> impl Iterator<Item = &mut [T]> + '_ {
        let (stride, width) = (self.stride.max(1), self.width);
        self.data.chunks_mut(stride).take(self.height).map(move |r| &mut r[..width])
    }

    pub fn as_ref(&self) -> PlaneRef<'_, T> {
        PlaneRef { data: self.data, stride: self.stride, width: self.width, height: self.height }
    }

    /// The writable rectangle at sample `x`, row `y`.
    pub fn tile_mut(&mut self, x: usize, y: usize, width: usize, height: usize) -> Option<PlaneMut<'_, T>> {
        if x.checked_add(width)? > self.width || y.checked_add(height)? > self.height {
            return None;
        }
        if width == 0 || height == 0 {
            return Some(PlaneMut { data: &mut [], stride: self.stride, width, height });
        }
        let start = y * self.stride + x;
        let end = start + (height - 1) * self.stride + width;
        Some(PlaneMut { data: &mut self.data[start..end], stride: self.stride, width, height })
    }
}

/// Whether `len` samples hold `height` rows of `width` samples `stride` apart.
pub fn fits(len: usize, stride: usize, width: usize, height: usize) -> bool {
    if width == 0 || height == 0 {
        return true;
    }
    stride >= width
        && (height - 1).checked_mul(stride).and_then(|n| n.checked_add(width)).is_some_and(|need| need <= len)
}

/// A borrowed plane of either sample type.
#[derive(Clone, Copy, Debug)]
pub enum PlaneView<'a> {
    U8(PlaneRef<'a, u8>),
    U16(PlaneRef<'a, u16>),
}

impl<'a> PlaneView<'a> {
    pub fn width(&self) -> usize {
        match self {
            PlaneView::U8(p) => p.width,
            PlaneView::U16(p) => p.width,
        }
    }

    pub fn height(&self) -> usize {
        match self {
            PlaneView::U8(p) => p.height,
            PlaneView::U16(p) => p.height,
        }
    }

    fn tile(&self, x: usize, y: usize, w: usize, h: usize) -> Option<PlaneView<'a>> {
        Some(match self {
            PlaneView::U8(p) => PlaneView::U8(p.tile(x, y, w, h)?),
            PlaneView::U16(p) => PlaneView::U16(p.tile(x, y, w, h)?),
        })
    }
}

/// A borrowed picture.
#[derive(Clone, Debug)]
pub struct PictureRef<'a> {
    pub width: usize,
    pub height: usize,
    pub format: Format,
    pub planes: Vec<PlaneView<'a>>,
}

impl<'a> PictureRef<'a> {
    /// A rectangle of the picture (see [`Picture::tile`]).
    pub fn tile(&self, x: usize, y: usize, width: usize, height: usize) -> Option<PictureRef<'a>> {
        if x.checked_add(width)? > self.width || y.checked_add(height)? > self.height {
            return None;
        }
        let (sx, sy) = self.format.layout.chroma_shift();
        if x & ((1 << sx) - 1) != 0 || y & ((1 << sy) - 1) != 0 {
            return None;
        }
        let planes = self
            .planes
            .iter()
            .enumerate()
            .map(|(i, p)| {
                let channels = if self.format.layout.is_yuv() { 1 } else { self.format.layout.channels() };
                if self.format.layout.is_yuv() && i > 0 {
                    let px = x >> sx;
                    let py = y >> sy;
                    let pw = (chroma_len(x + width, sx) - px).min(p.width() - px);
                    let ph = (chroma_len(y + height, sy) - py).min(p.height() - py);
                    p.tile(px, py, pw, ph)
                } else {
                    p.tile(x * channels, y, width * channels, height)
                }
            })
            .collect::<Option<Vec<_>>>()?;
        Some(PictureRef { width, height, format: self.format, planes })
    }

    /// Plane `index` as 8-bit samples.
    pub fn plane_u8(&self, index: usize) -> Option<PlaneRef<'a, u8>> {
        match self.planes.get(index)? {
            PlaneView::U8(p) => Some(*p),
            PlaneView::U16(_) => None,
        }
    }

    /// Plane `index` as 16-bit samples.
    pub fn plane_u16(&self, index: usize) -> Option<PlaneRef<'a, u16>> {
        match self.planes.get(index)? {
            PlaneView::U16(p) => Some(*p),
            PlaneView::U8(_) => None,
        }
    }

    /// An owned, tightly packed copy.
    pub fn to_picture(&self) -> Picture {
        let planes = self
            .planes
            .iter()
            .map(|p| match p {
                PlaneView::U8(p) => Plane { data: PlaneData::U8(p.rows().flatten().copied().collect()), stride: p.width },
                PlaneView::U16(p) => Plane { data: PlaneData::U16(p.rows().flatten().copied().collect()), stride: p.width },
            })
            .collect();
        Picture { width: self.width, height: self.height, format: self.format, planes }
    }
}

/// The samples of a decoded video picture: Y', Cb and Cr planes (G, B and R for RGB video) of 8
/// or 16-bit samples, luma rows `y_stride` apart and chroma rows `c_stride` apart. The video
/// decoders fill these; [`PicturePlanes::view`] hands them to code that takes any picture.
#[derive(Clone, Debug)]
pub enum PicturePlanes {
    U8 {
        y: Vec<u8>,
        cb: Vec<u8>,
        cr: Vec<u8>,
        y_stride: usize,
        c_stride: usize,
    },
    U16 {
        y: Vec<u16>,
        cb: Vec<u16>,
        cr: Vec<u16>,
        y_stride: usize,
        c_stride: usize,
    },
}

impl PicturePlanes {
    /// The planes as a Y'CbCr picture of `width` × `height` with chroma shifted by
    /// (`shift_x`, `shift_y`) and samples of `bits` bits, or None when the planes don't hold that
    /// much or the subsampling isn't 4:4:4, 4:2:2 or 4:2:0.
    pub fn view(&self, width: usize, height: usize, shift_x: u8, shift_y: u8, bits: u8, yuv: YuvSpec) -> Option<PictureRef<'_>> {
        let layout = Layout::yuv_with_shift(shift_x, shift_y)?;
        let format = Format::yuv(layout, bits, yuv);
        let (cw, ch) = (chroma_len(width, shift_x), chroma_len(height, shift_y));
        let planes = match self {
            PicturePlanes::U8 { y, cb, cr, y_stride, c_stride } if bits <= 8 => vec![
                PlaneView::U8(PlaneRef::new(y, *y_stride, width, height)?),
                PlaneView::U8(PlaneRef::new(cb, *c_stride, cw, ch)?),
                PlaneView::U8(PlaneRef::new(cr, *c_stride, cw, ch)?),
            ],
            PicturePlanes::U16 { y, cb, cr, y_stride, c_stride } if bits > 8 => vec![
                PlaneView::U16(PlaneRef::new(y, *y_stride, width, height)?),
                PlaneView::U16(PlaneRef::new(cb, *c_stride, cw, ch)?),
                PlaneView::U16(PlaneRef::new(cr, *c_stride, cw, ch)?),
            ],
            _ => return None,
        };
        Some(PictureRef { width, height, format, planes })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_and_limits() {
        let f = Format::new(Layout::Rgba, 8);
        assert_eq!(bytes_for(3, 2, f), 24);
        let y = Format::yuv(Layout::Yuv420, 10, YuvSpec::BT709_LIMITED);
        // 5x3 luma, 3x2 chroma, two bytes a sample.
        assert_eq!(bytes_for(5, 3, y), (15 + 6 + 6) * 2);
        assert_eq!(Limits::DEFAULT.check(0, 1, f), Err(PictureError::Size));
        assert_eq!(Limits::DEFAULT.check(70_000, 1, f), Err(PictureError::Size));
        let tight = Limits { max_bytes: 23, ..Limits::DEFAULT };
        assert_eq!(tight.check(3, 2, f), Err(PictureError::Memory));
        assert!(Picture::new(8000, 6000, f, &Limits::DEFAULT).is_ok());
        assert_eq!(Picture::new(4, 4, Format::new(Layout::Rgb, 17), &Limits::DEFAULT), Err(PictureError::Format));
    }

    #[test]
    fn rows_and_tiles() {
        let data: Vec<u8> = (0..30).collect();
        let pic = Picture::from_u8(5, 2, Format::new(Layout::Rgb, 8), data).unwrap();
        let p = pic.plane_u8(0).unwrap();
        assert_eq!(p.row(1)[0], 15);
        let t = pic.tile(1, 1, 2, 1).unwrap();
        assert_eq!(t.plane_u8(0).unwrap().row(0), &[18, 19, 20, 21, 22, 23]);
        assert!(pic.tile(4, 0, 2, 1).is_none());

        let mut yuv = Picture::new(6, 4, Format::yuv(Layout::Yuv420, 8, YuvSpec::JPEG), &Limits::DEFAULT).unwrap();
        for (i, v) in yuv.plane_u8_mut(1).unwrap().rows_mut().flatten().enumerate() {
            *v = i as u8;
        }
        let t = yuv.tile(2, 2, 4, 2).unwrap();
        assert_eq!(t.planes[1].width(), 2);
        assert_eq!(t.plane_u8(1).unwrap().row(0), &[4, 5]);
        assert!(yuv.tile(1, 0, 2, 2).is_none(), "odd x splits a chroma sample");
        assert_eq!(t.to_picture().planes[1].data, PlaneData::U8(vec![4, 5]));
    }

    #[test]
    fn video_planes_view() {
        let planes = PicturePlanes::U8 { y: vec![1; 8 * 3], cb: vec![2; 4 * 2], cr: vec![3; 4 * 2], y_stride: 8, c_stride: 4 };
        let v = planes.view(7, 3, 1, 1, 8, YuvSpec::BT601_LIMITED).unwrap();
        assert_eq!(v.format.layout, Layout::Yuv420);
        assert_eq!(v.plane_u8(2).unwrap().row(1), &[3, 3, 3, 3]);
        assert!(planes.view(9, 3, 1, 1, 8, YuvSpec::BT601_LIMITED).is_none());
        assert!(planes.view(7, 3, 2, 0, 8, YuvSpec::BT601_LIMITED).is_none());
    }
}
