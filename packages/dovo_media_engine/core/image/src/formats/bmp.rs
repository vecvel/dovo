//! BMP and DIB: reading ([`read`], [`read_bands`], [`info`]) and writing ([`write`]).
//!
//! Every header version: OS/2 1.x (12 bytes), OS/2 2.x (16 to 64 bytes), Windows info (40) and
//! its 52- and 56-byte extensions, V4 (108) and V5 (124, with an embedded profile in the metadata;
//! linked profiles are never opened). Palettes of 1, 2, 4 and 8 bits; 16 and 32 bits with the
//! default layout or bit fields of any width (alpha too); 24 bits; 64 bits (linear, s2.13 fixed
//! point); RLE8, RLE4 and OS/2 RLE24; embedded JPEG and PNG pictures. Rows are bottom-up unless the
//! height is negative.
//!
//! Pictures come out as RGB (palette, 24-bit and default 16/32-bit files) or RGBA (bit fields with
//! an alpha mask, 64-bit files) at 8 bits per sample, or 16 when a bit field is wider than 8 bits.
//! Narrow fields are scaled to the full range (v * 255 / (2^n - 1), rounded). The top byte of a
//! 32-bit file without bit fields is unused, as the format documents. Pixels a run-length file
//! skips (with a delta or an early end of line or bitmap) come out transparent (RGBA, black).

use dovo_base::pixels::{Alpha, Format, Layout, Limits, Picture, PictureRef};

use crate::formats::{Band, Decoded, Error, Flow, check_size, fax, jpeg, png};
use crate::metadata::{Keep, Metadata};

/// How the pixels are stored.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Compression {
    Rgb,
    Rle8,
    Rle4,
    /// Masks give each channel's bits (16- and 32-bit pixels).
    Bitfields,
    /// The same with an alpha mask (BI_ALPHABITFIELDS).
    AlphaBitfields,
    /// OS/2 2.x: runs of 24-bit pixels.
    Rle24,
    /// OS/2 2.x: rows of CCITT modified Huffman code (fax Group 3, one-dimensional).
    Huffman1d,
    /// A whole JPEG file holds the picture.
    Jpeg,
    /// A whole PNG file holds the picture.
    Png,
}

/// What a file says about its picture.
#[derive(Clone, Debug)]
pub struct Info {
    /// Bytes of the info header: 12 (OS/2 1.x), 16-64 (OS/2 2.x), 40, 52, 56, 108 (V4), 124 (V5).
    pub header_size: u32,
    pub width: u32,
    pub height: u32,
    pub bits: u16,
    pub compression: Compression,
    /// Rows are stored top row first.
    pub top_down: bool,
    /// Pixels per metre across and down (0: not given).
    pub pixels_per_metre: (u32, u32),
    /// Colours in the palette (0: none).
    pub palette_len: usize,
    /// The format pictures are read into (RGB or RGBA; for run-length files, RGBA when pixels
    /// were skipped, known only after decoding).
    pub format: Format,
    pub metadata: Metadata,
}

/// One channel's bit field: where it starts, how many bits, and the scale to the output depth.
#[derive(Clone, Copy, Debug, Default)]
struct Field {
    shift: u32,
    bits: u32,
}

impl Field {
    /// The field of a mask; None when the mask's bits aren't contiguous.
    fn of(mask: u32) -> Option<Field> {
        if mask == 0 {
            return Some(Field::default());
        }
        let shift = mask.trailing_zeros();
        let bits = 32 - (mask >> shift).leading_zeros();
        ((mask >> shift).count_ones() == bits).then_some(Field { shift, bits })
    }
}

/// The parsed structure of a BMP file or a DIB.
#[derive(Clone, Debug)]
pub(crate) struct Dib<'a> {
    pub info: Info,
    palette: Vec<[u8; 3]>,
    /// Red, green, blue, alpha fields of 16- and 32-bit pixels.
    fields: [Field; 4],
    /// The pixel data, to the end of the file.
    pixels: &'a [u8],
    /// Where the pixel data starts in the bytes parsed.
    start: usize,
}

fn le16(d: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([d[at], d[at + 1]])
}

fn le32(d: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([d[at], d[at + 1], d[at + 2], d[at + 3]])
}

/// Bytes of one stored row of `width` pixels of `bits` bits (rows are padded to 4 bytes).
fn stride(width: usize, bits: usize) -> usize {
    (width * bits).div_ceil(32) * 4
}

/// What decoding a DIB is for: a BMP file, or an icon's image (its height counts the mask too;
/// 32-bit pixels carry alpha).
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Purpose {
    File,
    Icon,
}

impl<'a> Dib<'a> {
    /// Parses the info header at `at` and what follows it. `pixels_at` is where the pixel data
    /// starts when a file header says so.
    pub fn parse(data: &'a [u8], at: usize, pixels_at: Option<usize>, purpose: Purpose) -> Result<Dib<'a>, Error> {
        let d = data;
        if at + 4 > d.len() {
            return Err(Error::Truncated);
        }
        let size = le32(d, at) as usize;
        if !matches!(size, 12 | 16..=64 | 108 | 124) {
            return Err(Error::Invalid("BMP header size"));
        }
        if at + size > d.len() {
            return Err(Error::Truncated);
        }
        let h = &d[at..at + size];
        // OS/2 2.x headers are 16 to 64 bytes but not the Windows sizes (a 40-byte OS/2 header
        // can't be told apart from a Windows one, and is read as one).
        let os2 = size != 12 && !matches!(size, 40 | 52 | 56 | 108 | 124);
        let field = |off: usize| if off + 4 <= size { le32(h, off) } else { 0 };
        let (width, height, planes, bits) = if size == 12 {
            (le16(h, 4) as i64, le16(h, 6) as i16 as i64, le16(h, 8), le16(h, 10))
        } else {
            (le32(h, 4) as i32 as i64, le32(h, 8) as i32 as i64, le16(h, 12), le16(h, 14))
        };
        if planes != 1 {
            return Err(Error::Invalid("BMP planes"));
        }
        let code = field(16);
        let compression = match (code, os2) {
            (0, _) => Compression::Rgb,
            (1, _) => Compression::Rle8,
            (2, _) => Compression::Rle4,
            (3, false) => Compression::Bitfields,
            (3, true) => Compression::Huffman1d,
            (4, false) => Compression::Jpeg,
            (4, true) => Compression::Rle24,
            (5, false) => Compression::Png,
            (6, false) => Compression::AlphaBitfields,
            _ => return Err(Error::Unsupported("BMP compression")),
        };
        if width <= 0 || height == 0 || height == i32::MIN as i64 {
            return Err(Error::Invalid("BMP size"));
        }
        let top_down = height < 0;
        let mut height = height.unsigned_abs();
        if purpose == Purpose::Icon {
            // The colour rows, then as many mask rows.
            height /= 2;
            if height == 0 {
                return Err(Error::Invalid("icon size"));
            }
        }
        let run_length = matches!(compression, Compression::Rle8 | Compression::Rle4 | Compression::Rle24);
        if top_down && run_length {
            return Err(Error::Invalid("top-down run-length BMP"));
        }
        let bits_ok = match compression {
            Compression::Rgb => matches!(bits, 1 | 2 | 4 | 8 | 16 | 24 | 32 | 64),
            Compression::Rle8 => bits == 8,
            Compression::Rle4 => bits == 4,
            Compression::Rle24 => bits == 24,
            Compression::Bitfields | Compression::AlphaBitfields => matches!(bits, 16 | 32),
            Compression::Huffman1d => bits == 1,
            Compression::Jpeg | Compression::Png => true,
        };
        if !bits_ok {
            return Err(Error::Invalid("BMP bit depth"));
        }
        let mut end = at + size;
        // Masks: in the header from 52 bytes on, else after a 40-byte one.
        let masks: [u32; 4] = match compression {
            Compression::Bitfields | Compression::AlphaBitfields => {
                let n = if compression == Compression::AlphaBitfields { 4 } else { 3 };
                if size >= 52 {
                    [field(40), field(44), field(48), if size >= 56 { field(52) } else { 0 }]
                } else {
                    if end + 4 * n > d.len() {
                        return Err(Error::Truncated);
                    }
                    let m = [le32(d, end), le32(d, end + 4), le32(d, end + 8), if n == 4 { le32(d, end + 12) } else { 0 }];
                    end += 4 * n;
                    m
                }
            }
            _ if bits == 16 => [0x7C00, 0x3E0, 0x1F, 0],
            _ if bits == 32 && purpose == Purpose::Icon => [0xFF_0000, 0xFF00, 0xFF, 0xFF00_0000],
            _ => [0xFF_0000, 0xFF00, 0xFF, 0],
        };
        let valid = if bits == 16 { 0xFFFF } else { u32::MAX };
        let mut fields = [Field::default(); 4];
        for (f, m) in fields.iter_mut().zip(masks) {
            *f = Field::of(m & valid).ok_or(Error::Invalid("BMP bit fields"))?;
        }
        let has_alpha = fields[3].bits > 0 || bits == 64;
        let wide = bits == 64 || fields.iter().any(|f| f.bits > 8);

        // The palette: 3-byte entries after a 12-byte header, 4-byte otherwise. Its length is
        // the header's count (or 2^bits); OS/2 1.x files may hold fewer, up to the pixel data.
        let entry = if size == 12 { 3 } else { 4 };
        let declared = field(32) as usize;
        let mut count = if bits <= 8 { if declared == 0 || declared > 1 << bits { 1 << bits } else { declared } } else { declared.min(1 << 16) };
        if let Some(p) = pixels_at.filter(|&p| p > end) {
            count = count.min((p - end) / entry);
        }
        count = count.min(d.len().saturating_sub(end) / entry);
        let palette: Vec<[u8; 3]> = (0..count)
            .map(|i| {
                let e = &d[end + i * entry..];
                [e[2], e[1], e[0]]
            })
            .collect();
        end += count * entry;
        if bits <= 8 && compression != Compression::Huffman1d && !matches!(compression, Compression::Jpeg | Compression::Png) && palette.is_empty() {
            return Err(Error::Invalid("BMP palette"));
        }
        // The pixel data: where the file header says, unless that is inside the headers or past
        // the end (then right after the palette).
        let start = match pixels_at {
            Some(p) if p >= at + size && p < d.len() => p,
            _ => end,
        };
        if start > d.len() {
            return Err(Error::Truncated);
        }
        let mut metadata = Metadata::default();
        // V5: an embedded profile, its offset counted from the info header.
        if size == 124 && le32(h, 56) == u32::from_be_bytes(*b"MBED") {
            let (off, len) = (le32(h, 112) as usize, le32(h, 116) as usize);
            if let Some(p) = at.checked_add(off).and_then(|s| Some((s, s.checked_add(len)?))).and_then(|(s, e)| d.get(s..e)) {
                metadata.icc = Some(p.to_vec());
            }
        }
        let layout = if has_alpha || purpose == Purpose::Icon { Layout::Rgba } else { Layout::Rgb };
        let info = Info {
            header_size: size as u32,
            width: width as u32,
            height: height as u32,
            bits,
            compression,
            top_down,
            pixels_per_metre: (field(24), field(28)),
            palette_len: palette.len(),
            format: Format::new(layout, if wide { 16 } else { 8 }),
            metadata,
        };
        if info.width > i32::MAX as u32 || info.height > i32::MAX as u32 {
            return Err(Error::Invalid("BMP size"));
        }
        Ok(Dib { info, palette, fields, pixels: &d[start..], start })
    }

    fn width(&self) -> usize {
        self.info.width as usize
    }

    fn height(&self) -> usize {
        self.info.height as usize
    }

    /// Where the pixel data starts in the bytes parsed.
    pub fn pixel_offset(&self) -> usize {
        self.start
    }

    /// Bytes of a stored row.
    pub fn data_stride(&self) -> usize {
        self.stride()
    }

    /// Bytes of a stored row.
    fn stride(&self) -> usize {
        stride(self.width(), self.info.bits as usize)
    }

    /// Decodes stored row `r` (0 is the first in the file) into `out` (the output format's
    /// samples). Pixels past the data are left as they are.
    fn row8(&self, r: usize, out: &mut [u8]) {
        let st = self.stride();
        let Some(src) = self.pixels.get(r * st..) else { return };
        let src = &src[..st.min(src.len())];
        let w = self.width();
        let ch = self.info.format.layout.channels();
        let black = [0, 0, 0];
        match self.info.bits {
            1 | 2 | 4 | 8 => {
                let bits = self.info.bits as usize;
                let per = 8 / bits;
                let mask = (1u16 << bits) - 1;
                for (x, px) in out.chunks_exact_mut(ch).take((src.len() * per).min(w)).enumerate() {
                    let byte = src[x / per];
                    let i = (byte >> (8 - bits * (x % per + 1))) as u16 & mask;
                    px[..3].copy_from_slice(self.palette.get(i as usize).unwrap_or(&black));
                    if ch == 4 {
                        px[3] = 255;
                    }
                }
            }
            24 => {
                for (px, s) in out.chunks_exact_mut(ch).zip(src.as_chunks::<3>().0).take(w) {
                    px[..3].copy_from_slice(&[s[2], s[1], s[0]]);
                    if ch == 4 {
                        px[3] = 255;
                    }
                }
            }
            32 if self.is_plain32() => {
                for (px, s) in out.chunks_exact_mut(ch).zip(src.as_chunks::<4>().0).take(w) {
                    px[..3].copy_from_slice(&[s[2], s[1], s[0]]);
                    if ch == 4 {
                        px[3] = s[3];
                    }
                }
            }
            16 | 32 => {
                let tables = self.scale_tables8();
                let n = self.info.bits as usize / 8;
                for (px, s) in out.chunks_exact_mut(ch).zip(src.chunks_exact(n)).take(w) {
                    let v = if n == 2 { le16(s, 0) as u32 } else { le32(s, 0) };
                    for c in 0..ch {
                        let f = self.fields[c];
                        px[c] = if c == 3 && f.bits == 0 { 255 } else { tables[c][((v >> f.shift) & ((1u64 << f.bits) - 1) as u32) as usize] };
                    }
                }
            }
            _ => {}
        }
    }

    /// 32-bit pixels laid out B, G, R, X (or A) with 8-bit fields.
    fn is_plain32(&self) -> bool {
        let f = &self.fields;
        (f[0].shift, f[0].bits, f[1].shift, f[1].bits, f[2].shift, f[2].bits) == (16, 8, 8, 8, 0, 8) && (f[3].bits == 0 || (f[3].shift, f[3].bits) == (24, 8))
    }

    /// Per channel, every field value scaled to 8 bits (fields of up to 8 bits).
    fn scale_tables8(&self) -> [Vec<u8>; 4] {
        self.fields.map(|f| {
            let max = (1u32 << f.bits) - 1;
            (0..=max).map(|v| (v * 255 + max / 2).checked_div(max).unwrap_or(0) as u8).collect()
        })
    }

    /// Stored row `r` into 16-bit samples (fields wider than 8 bits, 64-bit pixels).
    fn row16(&self, r: usize, out: &mut [u16]) {
        let st = self.stride();
        let Some(src) = self.pixels.get(r * st..) else { return };
        let src = &src[..st.min(src.len())];
        let w = self.width();
        if self.info.bits == 64 {
            for (px, s) in out.as_chunks_mut::<4>().0.iter_mut().zip(src.as_chunks::<8>().0).take(w) {
                let v = |i: usize| (i16::from_le_bytes([s[2 * i], s[2 * i + 1]]) as f64 / 8192.0).clamp(0.0, 1.0);
                for (o, i) in [2, 1, 0].into_iter().enumerate() {
                    px[o] = (srgb_encode(v(i)) * 65535.0).round() as u16;
                }
                px[3] = (v(3) * 65535.0).round() as u16;
            }
            return;
        }
        let ch = self.info.format.layout.channels();
        let n = self.info.bits as usize / 8;
        for (px, s) in out.chunks_exact_mut(ch).zip(src.chunks_exact(n)).take(w) {
            let v = if n == 2 { le16(s, 0) as u32 } else { le32(s, 0) };
            for (c, (o, f)) in px.iter_mut().zip(self.fields).enumerate() {
                let max = (1u64 << f.bits) - 1;
                *o = if f.bits == 0 {
                    if c == 3 { 65535 } else { 0 }
                } else {
                    let x = (v as u64 >> f.shift) & max;
                    ((x * 65535 + max / 2) / max) as u16
                };
            }
        }
    }

    /// Decodes rows `y0..y0 + rows` of an uncompressed picture into the first rows of `band`
    /// (top row first). Returns false when the file ends before the last of those rows.
    fn rows_into(&self, band: &mut Picture, y0: usize, rows: usize) -> bool {
        let (h, st) = (self.height(), self.stride());
        let mut whole = true;
        for i in 0..rows {
            let y = y0 + i;
            let r = if self.info.top_down { y } else { h - 1 - y };
            whole &= (r + 1) * st <= self.pixels.len();
            if let Some(mut p) = band.plane_u8_mut(0) {
                self.row8(r, p.row_mut(i));
            } else if let Some(mut p) = band.plane_u16_mut(0) {
                self.row16(r, p.row_mut(i));
            }
        }
        whole
    }

    /// Decodes a run-length picture: RGBA, with alpha 0 where no pixel was set. Returns the
    /// picture and whether the data ended early.
    fn run_length(&self, limits: &Limits) -> Result<(Picture, Option<Error>), Error> {
        let (w, h) = (self.width(), self.height());
        let mut pic = Picture::new(w, h, Format::new(Layout::Rgba, 8), limits)?;
        let mut plane = pic.plane_u8_mut(0).expect("8-bit picture");
        let d = self.pixels;
        let (mut x, mut y, mut at) = (0usize, 0usize, 0usize);
        let black = [0u8; 3];
        let colour = |i: u8| *self.palette.get(i as usize).unwrap_or(&black);
        let put = |plane: &mut dovo_base::pixels::PlaneMut<'_, u8>, x: usize, y: usize, rgb: [u8; 3]| {
            if x < w && y < h {
                let row = plane.row_mut(h - 1 - y);
                row[4 * x..4 * x + 4].copy_from_slice(&[rgb[0], rgb[1], rgb[2], 255]);
            }
        };
        let bits = self.info.bits;
        let damage = loop {
            if y >= h {
                break None;
            }
            if at + 2 > d.len() {
                break Some(Error::Truncated);
            }
            let (n, v) = (d[at] as usize, d[at + 1]);
            at += 2;
            if n > 0 {
                // A run.
                match bits {
                    8 => (0..n).for_each(|i| put(&mut plane, x + i, y, colour(v))),
                    4 => (0..n).for_each(|i| put(&mut plane, x + i, y, colour(if i % 2 == 0 { v >> 4 } else { v & 15 }))),
                    _ => {
                        // RLE24: the count, then the pixel's three bytes (the second already read).
                        if at + 2 > d.len() {
                            break Some(Error::Truncated);
                        }
                        let rgb = [d[at + 1], d[at], v];
                        at += 2;
                        (0..n).for_each(|i| put(&mut plane, x + i, y, rgb));
                    }
                }
                x += n;
                continue;
            }
            match v {
                0 => {
                    x = 0;
                    y += 1;
                }
                1 => break None,
                2 => {
                    if at + 2 > d.len() {
                        break Some(Error::Truncated);
                    }
                    x += d[at] as usize;
                    y += d[at + 1] as usize;
                    at += 2;
                }
                n => {
                    // Literal pixels, padded to a 16-bit boundary.
                    let n = n as usize;
                    let len = match bits {
                        8 => n,
                        4 => n.div_ceil(2),
                        _ => 3 * n,
                    };
                    let Some(lit) = d.get(at..at + len) else { break Some(Error::Truncated) };
                    for i in 0..n {
                        let rgb = match bits {
                            8 => colour(lit[i]),
                            4 => colour(if i % 2 == 0 { lit[i / 2] >> 4 } else { lit[i / 2] & 15 }),
                            _ => [lit[3 * i + 2], lit[3 * i + 1], lit[3 * i]],
                        };
                        put(&mut plane, x + i, y, rgb);
                    }
                    x += n;
                    at += len + len % 2;
                }
            }
        };
        Ok((pic, damage))
    }

    /// Decodes the whole picture (icons: before their mask is applied).
    pub fn decode(&self, data_limits: &Limits) -> Result<Decoded, Error> {
        let (w, h) = (self.width(), self.height());
        match self.info.compression {
            Compression::Jpeg | Compression::Png => {
                let len = self.pixels.len();
                let mut d = if self.info.compression == Compression::Jpeg {
                    jpeg::read(&self.pixels[..len], data_limits)?
                } else {
                    png::read(&self.pixels[..len], data_limits)?
                };
                if d.metadata.icc.is_none() {
                    d.metadata.icc = self.info.metadata.icc.clone();
                }
                Ok(d)
            }
            Compression::Huffman1d => {
                // Decoded to packed rows in the file's order, then read as an uncompressed
                // 1-bit picture.
                let st = self.stride();
                let mut rows = vec![0u8; st * h];
                let coding = fax::Coding::Group3 { two_d: false };
                let (_, damage) = fax::decode(self.pixels, false, coding, &mut fax::Carry::default(), w, h, st, &mut rows);
                let plain = Dib { info: Info { compression: Compression::Rgb, ..self.info.clone() }, pixels: &rows, ..self.clone() };
                let mut picture = Picture::new(w, h, self.info.format, data_limits)?;
                plain.rows_into(&mut picture, 0, h);
                Ok(Decoded { picture, metadata: self.info.metadata.clone(), damage })
            }
            Compression::Rle8 | Compression::Rle4 | Compression::Rle24 => {
                check_size(data_limits, w, h, Format::new(Layout::Rgba, 8))?;
                let (pic, damage) = self.run_length(data_limits)?;
                let opaque = pic.plane_u8(0).expect("8-bit").rows().all(|r| r.as_chunks::<4>().0.iter().all(|p| p[3] == 255));
                let picture = if opaque { rgba_to_rgb(&pic) } else { pic };
                Ok(Decoded { picture, metadata: self.info.metadata.clone(), damage })
            }
            _ => {
                let mut picture = Picture::new(w, h, self.info.format, data_limits)?;
                let whole = self.rows_into(&mut picture, 0, h);
                Ok(Decoded { picture, metadata: self.info.metadata.clone(), damage: (!whole).then_some(Error::Truncated) })
            }
        }
    }
}

/// The sRGB transfer function of a linear value in 0..=1.
fn srgb_encode(v: f64) -> f64 {
    if v <= 0.003_130_8 { 12.92 * v } else { 1.055 * v.powf(1.0 / 2.4) - 0.055 }
}

fn rgba_to_rgb(p: &Picture) -> Picture {
    let src = p.plane_u8(0).expect("8-bit");
    let data = src.rows().flat_map(|r| r.as_chunks::<4>().0.iter().flat_map(|px| [px[0], px[1], px[2]])).collect();
    Picture::from_u8(p.width, p.height, Format::new(Layout::Rgb, 8), data).expect("size")
}

/// The file header: "BM", then where the pixels start.
fn parse_file(data: &[u8]) -> Result<Dib<'_>, Error> {
    if data.len() < 18 || !data.starts_with(b"BM") {
        return Err(Error::Invalid("not a BMP file"));
    }
    let offset = le32(data, 10) as usize;
    Dib::parse(data, 14, Some(offset), Purpose::File)
}

/// The file's header and metadata, without decoding the picture.
pub fn info(data: &[u8]) -> Result<Info, Error> {
    Ok(parse_file(data)?.info)
}

/// Decodes the picture. A damaged file gives what could be decoded, with `damage` set.
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    let dib = parse_file(data)?;
    check_size(limits, dib.width(), dib.height(), dib.info.format)?;
    dib.decode(limits)
}

/// Decodes the picture in bands of `band_rows` rows, top first, handing each to `f` until it says
/// stop. Uncompressed files are read band by band (from either end of the file); run-length and
/// embedded pictures are decoded whole first.
pub fn read_bands(data: &[u8], limits: &Limits, band_rows: usize, mut f: impl FnMut(Band<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    let dib = parse_file(data)?;
    let (w, h) = (dib.width(), dib.height());
    check_size(limits, w, h, dib.info.format)?;
    let band_rows = band_rows.clamp(1, h);
    if !matches!(dib.info.compression, Compression::Rgb | Compression::Bitfields | Compression::AlphaBitfields) {
        let d = dib.decode(limits)?;
        let mut info = dib.info.clone();
        info.format = d.picture.format;
        for y in (0..h).step_by(band_rows) {
            if f(Band { y, picture: d.picture.tile(0, y, w, band_rows.min(h - y)).expect("band inside the picture") }) == Flow::Stop {
                break;
            }
        }
        return Ok((info, d.damage));
    }
    let mut band = Picture::new(w, band_rows, dib.info.format, limits)?;
    let mut whole = true;
    for y in (0..h).step_by(band_rows) {
        let n = band_rows.min(h - y);
        whole &= dib.rows_into(&mut band, y, n);
        if f(Band { y, picture: band.tile(0, 0, w, n).expect("band inside the picture") }) == Flow::Stop {
            break;
        }
    }
    Ok((dib.info, (!whole).then_some(Error::Truncated)))
}

/// How [`write`] stores the pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Depth {
    /// A palette of 1, 4 or 8 bits when the picture has at most 256 colours and no transparency,
    /// else 24 bits, or 32 bits with alpha when some pixel isn't opaque.
    #[default]
    Auto,
    /// A palette (the picture must have at most 256 colours and no transparency).
    Palette,
    Rgb24,
    /// 32 bits with an alpha channel (V5 header with bit fields).
    Rgba32,
}

/// Writer settings.
#[derive(Clone, Copy, Debug)]
pub struct Options {
    pub depth: Depth,
    /// Which metadata the file keeps (BMP holds only a colour profile).
    pub keep: Keep,
    /// Pixels per metre written (2835 is 72 dots per inch).
    pub pixels_per_metre: u32,
}

impl Default for Options {
    fn default() -> Options {
        Options { depth: Depth::Auto, keep: Keep::All, pixels_per_metre: 2835 }
    }
}

/// An 8-bit straight-alpha RGBA copy of a gray, RGB or BGR picture (with or without alpha, any
/// depth up to 16 bits).
pub(crate) fn rgba8(p: &PictureRef<'_>) -> Result<Vec<[u8; 4]>, Error> {
    let f = p.format;
    let (ch, order): (usize, [usize; 3]) = match f.layout {
        Layout::Gray | Layout::GrayAlpha => (f.layout.channels(), [0, 0, 0]),
        Layout::Rgb | Layout::Rgba => (f.layout.channels(), [0, 1, 2]),
        Layout::Bgr | Layout::Bgra => (f.layout.channels(), [2, 1, 0]),
        _ => return Err(Error::Unsupported("layout")),
    };
    let alpha = f.layout.has_alpha().then_some(ch - 1);
    let max = f.max_value() as u32;
    let to8 = |v: u32| ((v * 255 + max / 2) / max) as u8;
    let mut out = Vec::with_capacity(p.width * p.height);
    let mut push = |s: &[u32]| {
        let a = alpha.map_or(255, |i| to8(s[i]));
        let mut px = [to8(s[order[0]]), to8(s[order[1]]), to8(s[order[2]]), a];
        if f.alpha == Alpha::Premultiplied && a > 0 && a < 255 {
            for c in &mut px[..3] {
                *c = ((*c as u32 * 255 + a as u32 / 2) / a as u32).min(255) as u8;
            }
        }
        out.push(px);
    };
    let mut s = [0u32; 4];
    if let Some(plane) = p.plane_u8(0) {
        for row in plane.rows() {
            for px in row.chunks_exact(ch) {
                px.iter().zip(&mut s).for_each(|(&v, o)| *o = v as u32);
                push(&s[..ch]);
            }
        }
    } else if let Some(plane) = p.plane_u16(0) {
        for row in plane.rows() {
            for px in row.chunks_exact(ch) {
                px.iter().zip(&mut s).for_each(|(&v, o)| *o = v as u32);
                push(&s[..ch]);
            }
        }
    } else {
        return Err(Error::Invalid("picture planes"));
    }
    Ok(out)
}

/// The palette of a picture of at most 256 opaque colours, and each pixel's index.
pub(crate) fn palette_of(px: &[[u8; 4]]) -> Option<(Vec<[u8; 3]>, Vec<u8>)> {
    let mut map: std::collections::HashMap<[u8; 3], u8> = std::collections::HashMap::new();
    let mut palette = Vec::new();
    let mut indices = Vec::with_capacity(px.len());
    for p in px {
        if p[3] != 255 {
            return None;
        }
        let rgb = [p[0], p[1], p[2]];
        let i = match map.get(&rgb) {
            Some(&i) => i,
            None => {
                if palette.len() == 256 {
                    return None;
                }
                palette.push(rgb);
                map.insert(rgb, (palette.len() - 1) as u8);
                (palette.len() - 1) as u8
            }
        };
        indices.push(i);
    }
    Some((palette, indices))
}

/// The bits a palette of `n` colours is stored in.
pub(crate) fn palette_bits(n: usize) -> u16 {
    match n {
        0..=2 => 1,
        3..=16 => 4,
        _ => 8,
    }
}

/// Encoded pixels of a DIB: header fields and the rows, bottom row first.
pub(crate) struct DibPixels {
    pub bits: u16,
    pub palette: Vec<[u8; 3]>,
    pub rows: Vec<u8>,
    /// Bit fields with alpha (32 bits).
    pub alpha: bool,
}

/// Packs pixels for a DIB of `width` × `height` at the chosen depth.
pub(crate) fn pack(px: &[[u8; 4]], width: usize, height: usize, depth: Depth) -> Result<DibPixels, Error> {
    let opaque = px.iter().all(|p| p[3] == 255);
    let indexed = match depth {
        Depth::Auto if opaque => palette_of(px),
        Depth::Palette => Some(palette_of(px).ok_or(Error::Unsupported("more than 256 colours or transparency for a palette"))?),
        _ => None,
    };
    if let Some((palette, idx)) = indexed {
        let bits = palette_bits(palette.len());
        let st = stride(width, bits as usize);
        let mut rows = vec![0u8; st * height];
        for y in 0..height {
            let dst = &mut rows[(height - 1 - y) * st..][..st];
            for x in 0..width {
                let i = idx[y * width + x];
                let b = bits as usize;
                dst[x * b / 8] |= i << (8 - b - (x * b) % 8);
            }
        }
        return Ok(DibPixels { bits, palette, rows, alpha: false });
    }
    let alpha = depth == Depth::Rgba32 || (depth == Depth::Auto && !opaque);
    let bits = if alpha { 32 } else { 24 };
    let st = stride(width, bits as usize);
    let mut rows = vec![0u8; st * height];
    for y in 0..height {
        let dst = &mut rows[(height - 1 - y) * st..][..st];
        for (x, p) in px[y * width..(y + 1) * width].iter().enumerate() {
            if alpha {
                dst[4 * x..4 * x + 4].copy_from_slice(&[p[2], p[1], p[0], p[3]]);
            } else {
                dst[3 * x..3 * x + 3].copy_from_slice(&[p[2], p[1], p[0]]);
            }
        }
    }
    Ok(DibPixels { bits, palette: Vec::new(), rows, alpha })
}

/// The info header (40 bytes, or V5 with alpha bit fields or a profile) and palette of a DIB.
/// `height` is the height to record (icons record twice theirs). The profile, when given, is
/// placed `profile_at` bytes after the header's start.
pub(crate) fn dib_header(p: &DibPixels, width: usize, height: i32, ppm: u32, profile: Option<(&[u8], usize)>) -> Vec<u8> {
    let v5 = p.alpha || profile.is_some();
    let mut h = Vec::with_capacity(124 + 4 * p.palette.len());
    h.extend_from_slice(&(if v5 { 124u32 } else { 40 }).to_le_bytes());
    h.extend_from_slice(&(width as i32).to_le_bytes());
    h.extend_from_slice(&height.to_le_bytes());
    h.extend_from_slice(&1u16.to_le_bytes());
    h.extend_from_slice(&p.bits.to_le_bytes());
    h.extend_from_slice(&(if p.alpha { 3u32 } else { 0 }).to_le_bytes());
    h.extend_from_slice(&(p.rows.len() as u32).to_le_bytes());
    h.extend_from_slice(&ppm.to_le_bytes());
    h.extend_from_slice(&ppm.to_le_bytes());
    h.extend_from_slice(&(p.palette.len() as u32).to_le_bytes());
    h.extend_from_slice(&0u32.to_le_bytes());
    if v5 {
        let masks: [u32; 4] = if p.alpha { [0xFF_0000, 0xFF00, 0xFF, 0xFF00_0000] } else { [0; 4] };
        masks.iter().for_each(|m| h.extend_from_slice(&m.to_le_bytes()));
        let cs = if profile.is_some() { *b"MBED" } else { *b"sRGB" };
        h.extend_from_slice(&u32::from_be_bytes(cs).to_le_bytes());
        h.extend_from_slice(&[0; 36 + 12]);
        // Intent: perceptual (LCS_GM_IMAGES).
        h.extend_from_slice(&4u32.to_le_bytes());
        let (off, len) = profile.map_or((0, 0), |(icc, at)| (at as u32, icc.len() as u32));
        h.extend_from_slice(&off.to_le_bytes());
        h.extend_from_slice(&len.to_le_bytes());
        h.extend_from_slice(&0u32.to_le_bytes());
    }
    for c in &p.palette {
        h.extend_from_slice(&[c[2], c[1], c[0], 0]);
    }
    h
}

/// The picture as a BMP file. Layouts: gray, RGB and BGR, with or without alpha, up to 16 bits a
/// sample (written at 8). A colour profile in the metadata is embedded (V5 header).
pub fn write(picture: &PictureRef<'_>, metadata: &Metadata, options: &Options) -> Result<Vec<u8>, Error> {
    let (w, h) = (picture.width, picture.height);
    if w == 0 || h == 0 || w > i32::MAX as usize || h > i32::MAX as usize {
        return Err(Error::Invalid("size"));
    }
    let px = rgba8(picture)?;
    let p = pack(&px, w, h, options.depth)?;
    let icc = metadata.kept(options.keep).icc;
    // Header and palette first; the profile goes after the pixels.
    let header_len = dib_header(&p, w, h as i32, options.pixels_per_metre, icc.as_deref().map(|i| (i, 0))).len();
    let profile = icc.as_deref().map(|i| (i, header_len + p.rows.len()));
    let header = dib_header(&p, w, h as i32, options.pixels_per_metre, profile);
    let total = 14 + header.len() + p.rows.len() + icc.as_ref().map_or(0, Vec::len);
    if total > u32::MAX as usize {
        return Err(Error::TooLarge(dovo_base::pixels::PictureError::Memory));
    }
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&(total as u32).to_le_bytes());
    out.extend_from_slice(&[0; 4]);
    out.extend_from_slice(&((14 + header.len()) as u32).to_le_bytes());
    out.extend_from_slice(&header);
    out.extend_from_slice(&p.rows);
    if let Some(icc) = &icc {
        out.extend_from_slice(icc);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn picture(layout: Layout, w: usize, h: usize, f: impl Fn(usize, usize, usize) -> u8) -> Picture {
        let ch = layout.channels();
        let data = (0..h).flat_map(|y| (0..w).flat_map(move |x| (0..ch).map(move |c| (x, y, c)))).map(|(x, y, c)| f(x, y, c)).collect();
        Picture::from_u8(w, h, Format::new(layout, 8), data).unwrap()
    }

    #[test]
    fn round_trips() {
        let rgb = picture(Layout::Rgb, 13, 7, |x, y, c| (x * 19 + y * 7 + c * 61) as u8);
        let rgba = picture(Layout::Rgba, 5, 9, |x, y, c| if c == 3 { (x * 50) as u8 } else { (x * 3 + y * 11 + c) as u8 });
        let few = picture(Layout::Rgb, 17, 3, |x, _, c| [10, 200, 30, 77, 1][(x + c) % 5]);
        let two = picture(Layout::Rgb, 9, 4, |x, y, _| if (x + y) % 2 == 0 { 0 } else { 255 });
        for (p, depth, bits) in [
            (&rgb, Depth::Rgb24, 24),
            (&rgb, Depth::Auto, 8),
            (&rgba, Depth::Auto, 32),
            (&few, Depth::Auto, 4),
            (&two, Depth::Auto, 1),
            (&rgb, Depth::Rgba32, 32),
            (&few, Depth::Rgb24, 24),
        ] {
            let file = write(&p.view(), &Metadata::default(), &Options { depth, ..Options::default() }).unwrap();
            let i = info(&file).unwrap();
            assert_eq!(i.bits, bits);
            let back = read(&file, &Limits::DEFAULT).unwrap();
            assert!(back.damage.is_none());
            let want = if back.picture.format.layout == Layout::Rgba && p.format.layout == Layout::Rgb {
                picture(Layout::Rgba, p.width, p.height, |x, y, c| if c == 3 { 255 } else { p.plane_u8(0).unwrap().row(y)[x * 3 + c] })
            } else {
                p.clone()
            };
            assert_eq!(back.picture, want, "{depth:?}");
        }
        let meta = Metadata { icc: Some(vec![7; 300]), ..Metadata::default() };
        let file = write(&rgb.view(), &meta, &Options::default()).unwrap();
        assert_eq!(info(&file).unwrap().metadata.icc, meta.icc);
        assert_eq!(read(&file, &Limits::DEFAULT).unwrap().picture, rgb);
    }

    #[test]
    fn run_length_with_skips() {
        // 4x3 RLE8: row 0 (bottom): run of 2 colour 1, delta (1, 1); row 1: literal 3 pixels, end
        // of line; row 2: run 4 of colour 0; end of bitmap.
        let mut f = b"BM".to_vec();
        let rle: &[u8] = &[2, 1, 0, 2, 1, 1, 0, 3, 1, 0, 1, 0, 0, 0, 4, 0, 0, 1];
        let off = 14 + 40 + 8;
        f.extend_from_slice(&((off + rle.len()) as u32).to_le_bytes());
        f.extend_from_slice(&[0; 4]);
        f.extend_from_slice(&(off as u32).to_le_bytes());
        for v in [40u32, 4, 3] {
            f.extend_from_slice(&v.to_le_bytes());
        }
        f.extend_from_slice(&1u16.to_le_bytes());
        f.extend_from_slice(&8u16.to_le_bytes());
        for v in [1u32, rle.len() as u32, 0, 0, 2, 0] {
            f.extend_from_slice(&v.to_le_bytes());
        }
        f.extend_from_slice(&[0, 0, 255, 0, 255, 0, 0, 0]);
        f.extend_from_slice(rle);
        let d = read(&f, &Limits::DEFAULT).unwrap();
        assert!(d.damage.is_none());
        let p = d.picture.plane_u8(0).unwrap();
        let (red, blue, none) = ([255, 0, 0, 255], [0, 0, 255, 255], [0, 0, 0, 0]);
        assert_eq!(p.row(2), [blue, blue, none, none].concat());
        // The delta moved to (3, 1), then the literal runs past the row's end and is clipped.
        assert_eq!(p.row(1), [none, none, none, blue].concat());
        assert_eq!(p.row(0), [red, red, red, red].concat());
    }
}
