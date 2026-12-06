//! TIFF: reading ([`info`], [`read`], [`read_page`], [`read_bands`]) and writing ([`write`], or one
//! page from bands with an [`Encoder`]).
//!
//! Read: TIFF 6.0 and BigTIFF, either byte order, every page (directory) of the main chain;
//! strips or tiles, planes contiguous or separate; no compression, PackBits, LZW (both bit
//! orders), Deflate (both tag values), JPEG (with shared tables) and CCITT fax (RLE, word-aligned
//! RLE, Group 3 one- and two-dimensional, Group 4); the horizontal and the floating-point
//! predictor (with LZW and Deflate, as the other codecs ignore it); fill order either way; 1 to 32-bit integer samples (unsigned or
//! signed) and 16, 32 and 64-bit floats; gray (either polarity), palette, RGB, CMYK and Y'CbCr
//! (subsampled 1, 2 or 4 each way), with the first extra sample as alpha (associated or not).
//! The ICC profile, XMP packet and descriptive tags (as an EXIF block) of each page come with it;
//! the orientation tag is reported, never applied.
//!
//! Pages come out as they are stored, widened where needed: 1, 2, 4 and 8-bit integer samples as
//! 8-bit, the rest (and floats, clamped to 0..1) as 16-bit; gray stored white-is-zero turned to
//! black-is-zero; palette pages as RGB from the colour map; Y'CbCr as 8-bit RGB (the 6.0
//! conversion with the page's coefficients and reference levels, chroma repeated over its block);
//! signed samples offset to unsigned; extra samples after the first alpha dropped.

mod decode;
mod lzw;
mod write;

use dovo_base::pixels::{Alpha, Format, Layout, Limits, Picture, PictureRef};

pub use self::write::{Compression, Encoder, Options, write};

use self::decode::Decoder;
use crate::formats::{Band, Decoded, Error, Flow, check_size, fax};
use crate::metadata::{Metadata, Orientation, exif};

/// Directories followed at most (a damaged chain can't make reading loop).
const MAX_PAGES: usize = 65_536;
/// Most samples a pixel may have.
const MAX_SAMPLES: u16 = 64;

// Tags read.
const NEW_SUBFILE_TYPE: u16 = 254;
const WIDTH: u16 = 256;
const HEIGHT: u16 = 257;
const BITS: u16 = 258;
const COMPRESSION: u16 = 259;
const PHOTOMETRIC: u16 = 262;
const FILL_ORDER: u16 = 266;
const STRIP_OFFSETS: u16 = 273;
const ORIENTATION: u16 = 274;
const SAMPLES: u16 = 277;
const ROWS_PER_STRIP: u16 = 278;
const STRIP_COUNTS: u16 = 279;
const PLANAR: u16 = 284;
const PREDICTOR: u16 = 317;
const COLOUR_MAP: u16 = 320;
const TILE_WIDTH: u16 = 322;
const TILE_HEIGHT: u16 = 323;
const TILE_OFFSETS: u16 = 324;
const TILE_COUNTS: u16 = 325;
const INK_SET: u16 = 332;
const EXTRA_SAMPLES: u16 = 338;
const SAMPLE_FORMAT: u16 = 339;
const JPEG_TABLES: u16 = 347;
const YCC_COEFFICIENTS: u16 = 529;
const YCC_SUBSAMPLING: u16 = 530;
const REFERENCE_LEVELS: u16 = 532;
const T4_OPTIONS: u16 = 292;
const XMP: u16 = 700;
const DATA_TYPE: u16 = 32996;
const ICC: u16 = 34675;

// Photometric interpretations.
const MIN_IS_WHITE: u16 = 0;
const MIN_IS_BLACK: u16 = 1;
const RGB: u16 = 2;
const PALETTE: u16 = 3;
const SEPARATED: u16 = 5;
const YCBCR: u16 = 6;

// Compression schemes.
const NONE: u16 = 1;
const FAX_RLE: u16 = 2;
const FAX_GROUP3: u16 = 3;
const FAX_GROUP4: u16 = 4;
const LZW: u16 = 5;
const JPEG: u16 = 7;
const DEFLATE: u16 = 8;
const FAX_RLE_WORD: u16 = 32771;
const PACKBITS: u16 = 32773;
const DEFLATE_OLD: u16 = 32946;

/// The file's byte order and layout, and reading its words.
#[derive(Clone, Copy, Debug)]
struct Order {
    be: bool,
    big: bool,
}

impl Order {
    fn u16(self, d: &[u8], at: usize) -> Option<u16> {
        let b: [u8; 2] = d.get(at..at.checked_add(2)?)?.try_into().ok()?;
        Some(if self.be { u16::from_be_bytes(b) } else { u16::from_le_bytes(b) })
    }

    fn u32(self, d: &[u8], at: usize) -> Option<u32> {
        let b: [u8; 4] = d.get(at..at.checked_add(4)?)?.try_into().ok()?;
        Some(if self.be { u32::from_be_bytes(b) } else { u32::from_le_bytes(b) })
    }

    fn u64(self, d: &[u8], at: usize) -> Option<u64> {
        let b: [u8; 8] = d.get(at..at.checked_add(8)?)?.try_into().ok()?;
        Some(if self.be { u64::from_be_bytes(b) } else { u64::from_le_bytes(b) })
    }

    /// An offset or count: 8 bytes in BigTIFF, else 4.
    fn word(self, d: &[u8], at: usize) -> Option<u64> {
        if self.big { self.u64(d, at) } else { self.u32(d, at).map(u64::from) }
    }
}

/// One entry of a directory: where its values are.
#[derive(Clone, Copy, Debug)]
struct Entry {
    tag: u16,
    kind: u16,
    count: u64,
    /// Where the values start in the file (in the entry itself when they fit there).
    at: usize,
}

fn kind_size(kind: u16) -> Option<usize> {
    Some(match kind {
        1 | 2 | 6 | 7 => 1,
        3 | 8 => 2,
        4 | 9 | 11 | 13 => 4,
        5 | 10 | 12 | 16..=18 => 8,
        _ => return None,
    })
}

/// A directory's entries and the offset of the next directory.
struct Directory {
    entries: Vec<Entry>,
    next: u64,
    /// The entry table runs past the end of the file (the entries in it are kept).
    cut: bool,
}

fn directory(d: &[u8], l: Order, at: usize) -> Result<Directory, Error> {
    let (count, first, size) =
        if l.big { (l.u64(d, at).ok_or(Error::Truncated)?, at + 8, 20) } else { (l.u16(d, at).ok_or(Error::Truncated)? as u64, at + 2, 12) };
    let inline = if l.big { 8 } else { 4 };
    let mut entries: Vec<Entry> = Vec::new();
    let mut cut = false;
    for i in 0..count {
        let Some(e) = usize::try_from(i).ok().and_then(|i| i.checked_mul(size)).and_then(|o| first.checked_add(o)).filter(|e| e + size <= d.len()) else {
            cut = true;
            break;
        };
        let tag = l.u16(d, e).expect("inside");
        let kind = l.u16(d, e + 2).expect("inside");
        let count = l.word(d, e + 4).expect("inside");
        let Some(len) = kind_size(kind).and_then(|s| count.checked_mul(s as u64)) else { continue };
        let value = e + size - inline;
        let at = if len <= inline as u64 { value } else { usize::try_from(l.word(d, value).expect("inside")).unwrap_or(usize::MAX) };
        // The first of repeated tags counts.
        if !entries.iter().any(|x| x.tag == tag) {
            entries.push(Entry { tag, kind, count, at });
        }
    }
    let next = if cut { 0 } else { l.word(d, first + size * count as usize).unwrap_or(0) };
    if entries.is_empty() && cut {
        return Err(Error::Truncated);
    }
    Ok(Directory { entries, next, cut })
}

impl Directory {
    fn get(&self, tag: u16) -> Option<&Entry> {
        self.entries.iter().find(|e| e.tag == tag)
    }
}

/// The integer values of an entry (BYTE, SHORT, LONG, LONG8 and the signed kinds as stored).
fn ints(d: &[u8], l: Order, e: &Entry) -> Result<Vec<u64>, Error> {
    let size = kind_size(e.kind).ok_or(Error::Invalid("tag type"))?;
    if !matches!(e.kind, 1 | 3 | 4 | 6 | 8 | 9 | 13 | 16..=18) {
        return Err(Error::Invalid("tag type"));
    }
    let len = (e.count as usize).checked_mul(size).ok_or(Error::Truncated)?;
    let b = d.get(e.at..e.at.checked_add(len).ok_or(Error::Truncated)?).ok_or(Error::Truncated)?;
    Ok(b.chunks_exact(size)
        .map(|c| match size {
            1 => c[0] as u64,
            2 => l.u16(c, 0).expect("2 bytes") as u64,
            4 => l.u32(c, 0).expect("4 bytes") as u64,
            _ => l.u64(c, 0).expect("8 bytes"),
        })
        .collect())
}

fn first_int(d: &[u8], l: Order, dir: &Directory, tag: u16) -> Result<Option<u64>, Error> {
    match dir.get(tag) {
        None => Ok(None),
        Some(e) => ints(d, l, e)?.first().copied().map(Some).ok_or(Error::Invalid("empty tag")),
    }
}

/// The values of a RATIONAL entry as the reference reads them (single precision).
fn rationals(d: &[u8], l: Order, e: &Entry) -> Option<Vec<f32>> {
    if e.kind != 5 && e.kind != 10 {
        return None;
    }
    let b = d.get(e.at..e.at.checked_add((e.count as usize).checked_mul(8)?)?)?;
    Some(
        b.as_chunks::<8>()
            .0
            .iter()
            .map(|c| {
                let (n, m) = (l.u32(c, 0).expect("4 bytes"), l.u32(c, 4).expect("4 bytes"));
                let (n, m) = if e.kind == 10 { (n as i32 as f64, m as i32 as f64) } else { (n as f64, m as f64) };
                if m == 0.0 { 0.0 } else { (n / m) as f32 }
            })
            .collect(),
    )
}

fn bytes<'a>(d: &'a [u8], e: &Entry) -> Option<&'a [u8]> {
    let len = (e.count as usize).checked_mul(kind_size(e.kind)?)?;
    d.get(e.at..e.at.checked_add(len)?)
}

/// How a page's stored samples become the picture's.
#[derive(Clone, Debug)]
enum Mapping {
    /// Each output channel from one stored sample (index within the pixel), the colour channels
    /// inverted when the page is white-is-zero.
    Direct { from: Vec<usize>, invert: bool },
    /// RGB from the colour map; 8-bit when every entry is a whole multiple of 257.
    Palette { map: Vec<[u16; 3]> },
    /// 8-bit Y'CbCr, subsampled `sub` (horizontal, vertical), to RGB.
    YCbCr { sub: (usize, usize), tables: Box<decode::YccTables> },
}

/// How a page's pixels are stored.
#[derive(Clone, Debug)]
struct Storage {
    tiled: bool,
    /// Width and height of a chunk (a tile, or a strip: the page's width by its rows).
    chunk_width: u32,
    chunk_height: u32,
    /// Chunks across and down, and per plane.
    across: u32,
    down: u32,
    planes: u16,
    offsets: Vec<u64>,
    counts: Vec<u64>,
    predictor: u16,
    /// FillOrder 2: bits packed least significant first.
    lsb_first: bool,
    /// The JPEG tables shared by the chunks (an abbreviated stream).
    jpeg_tables: Option<(usize, usize)>,
    /// How fax-compressed rows are coded.
    fax: Option<fax::Coding>,
    mapping: Mapping,
}

/// One page (directory) of the file.
#[derive(Clone, Debug)]
pub struct Page {
    pub width: u32,
    pub height: u32,
    /// Samples per pixel.
    pub samples: u16,
    pub bits: u16,
    /// 1 unsigned, 2 signed integer, 3 floating point.
    pub sample_format: u16,
    /// The photometric interpretation as stored (0 white-is-zero, 1 black-is-zero, 2 RGB,
    /// 3 palette, 5 separated (CMYK), 6 Y'CbCr, others not read).
    pub photometric: u16,
    pub compression: u16,
    /// The first extra sample, when it is alpha: associated (premultiplied) or not.
    pub alpha: Option<Alpha>,
    pub orientation: Orientation,
    /// A reduced-resolution copy of another page (a thumbnail).
    pub reduced: bool,
    /// The format the page is read into, or why it can't be read.
    pub format: Result<Format, Error>,
    /// Where the page's directory starts.
    ifd: usize,
    /// What is wrong with the directory, when the page can still be read.
    damage: Option<Error>,
    storage: Option<Storage>,
}

/// The file's layout and pages.
#[derive(Clone, Debug)]
pub struct Info {
    pub big_endian: bool,
    pub bigtiff: bool,
    pub pages: Vec<Page>,
    /// The directory chain is damaged after the last page listed.
    pub damage: Option<Error>,
}

fn header(d: &[u8]) -> Result<(Order, u64), Error> {
    let be = match d.get(0..2) {
        Some(b"II") => false,
        Some(b"MM") => true,
        _ => return Err(Error::Invalid("not a TIFF file")),
    };
    let mut l = Order { be, big: false };
    match l.u16(d, 2).ok_or(Error::Truncated)? {
        42 => Ok((l, l.u32(d, 4).ok_or(Error::Truncated)? as u64)),
        43 => {
            l.big = true;
            if l.u16(d, 4) != Some(8) || l.u16(d, 6) != Some(0) {
                return Err(Error::Invalid("BigTIFF offset size"));
            }
            Ok((l, l.u64(d, 8).ok_or(Error::Truncated)?))
        }
        _ => Err(Error::Invalid("not a TIFF file")),
    }
}

/// The file's pages, without decoding them.
pub fn info(data: &[u8]) -> Result<Info, Error> {
    let (l, mut at) = header(data)?;
    let mut pages = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut damage = None;
    while at != 0 && pages.len() < MAX_PAGES {
        let Some(pos) = usize::try_from(at).ok().filter(|&p| p < data.len()) else {
            damage = Some(Error::Truncated);
            break;
        };
        if !seen.insert(pos) {
            damage = Some(Error::Invalid("directory chain loops"));
            break;
        }
        let dir = match directory(data, l, pos) {
            Ok(d) => d,
            Err(e) => {
                damage = Some(e);
                break;
            }
        };
        if dir.cut {
            damage = Some(Error::Truncated);
        }
        match page(data, l, &dir, pos) {
            Ok(p) => pages.push(p),
            Err(e) => {
                damage = Some(e);
                break;
            }
        }
        if dir.cut {
            break;
        }
        at = dir.next;
    }
    if pages.is_empty() {
        return Err(damage.unwrap_or(Error::Invalid("no pages")));
    }
    Ok(Info { big_endian: l.be, bigtiff: l.big, pages, damage })
}

/// The page whose directory is `dir`; fails only when its size can't be read.
fn page(d: &[u8], l: Order, dir: &Directory, ifd: usize) -> Result<Page, Error> {
    let int = |tag| first_int(d, l, dir, tag);
    let width = int(WIDTH)?.ok_or(Error::Invalid("no width"))?;
    let height = int(HEIGHT)?.ok_or(Error::Invalid("no height"))?;
    let (width, height) = (u32::try_from(width).map_err(|_| Error::Invalid("width"))?, u32::try_from(height).map_err(|_| Error::Invalid("height"))?);
    let samples = int(SAMPLES)?.unwrap_or(1).min(u16::MAX as u64) as u16;
    let all_same = |tag: u16, default: u64| -> Result<u64, Error> {
        match dir.get(tag) {
            None => Ok(default),
            Some(e) => {
                let v = ints(d, l, e)?;
                let first = *v.first().ok_or(Error::Invalid("empty tag"))?;
                if v.iter().take(samples as usize).any(|&x| x != first) {
                    return Err(Error::Unsupported("samples of different sizes or kinds"));
                }
                Ok(first)
            }
        }
    };
    let bits = all_same(BITS, 1).unwrap_or(0).min(u16::MAX as u64) as u16;
    // Files from before 6.0 may give the sample kind in an older tag (0 void, 1 signed,
    // 2 unsigned, 3 float).
    let old_kind = match int(DATA_TYPE).ok().flatten() {
        Some(0) => 4,
        Some(1) => 2,
        Some(3) => 3,
        _ => 1,
    };
    let sample_format = all_same(SAMPLE_FORMAT, old_kind).unwrap_or(0).min(u16::MAX as u64) as u16;
    let mut photometric = int(PHOTOMETRIC).ok().flatten().map_or(if samples >= 3 { RGB } else { MIN_IS_BLACK }, |v| v.min(u16::MAX as u64) as u16);
    let mut damage = dir.cut.then_some(Error::Truncated);
    if photometric == PALETTE && bits >= 8 && dir.get(COLOUR_MAP).is_none_or(|e| ints(d, l, e).is_err()) {
        // A palette page without a readable colour map: read as gray (or RGB with three
        // samples), as the reference recovers it.
        photometric = if samples == 3 { RGB } else { MIN_IS_BLACK };
        damage.get_or_insert(Error::Invalid("palette without a colour map"));
    }
    let compression = int(COMPRESSION).ok().flatten().unwrap_or(1).min(u16::MAX as u64) as u16;
    let extra = dir.get(EXTRA_SAMPLES).and_then(|e| ints(d, l, e).ok()).and_then(|v| v.first().copied());
    let alpha = match extra {
        Some(1) => Some(Alpha::Premultiplied),
        Some(2) => Some(Alpha::Straight),
        _ => None,
    };
    let orientation = int(ORIENTATION).ok().flatten().and_then(|v| Orientation::from_exif(v.min(9) as u16)).unwrap_or_default();
    let reduced = int(NEW_SUBFILE_TYPE).ok().flatten().is_some_and(|v| v & 1 != 0);
    let mut p = Page {
        width,
        height,
        samples,
        bits,
        sample_format,
        photometric,
        compression,
        alpha,
        orientation,
        reduced,
        format: Err(Error::Invalid("")),
        ifd,
        damage,
        storage: None,
    };
    match storage(d, l, dir, &p) {
        Ok((format, s)) => {
            p.format = Ok(format);
            p.storage = Some(s);
        }
        Err(e) => p.format = Err(e),
    }
    Ok(p)
}

/// How the page is stored and the format it is read into, or why it can't be read.
fn storage(d: &[u8], l: Order, dir: &Directory, p: &Page) -> Result<(Format, Storage), Error> {
    let int = |tag| first_int(d, l, dir, tag);
    if p.width == 0 || p.height == 0 {
        return Err(Error::Invalid("empty picture"));
    }
    if p.samples == 0 || p.samples > MAX_SAMPLES {
        return Err(Error::Unsupported("samples per pixel"));
    }
    let float = match p.sample_format {
        1 | 4 => false,
        2 => false,
        3 => true,
        _ => return Err(Error::Unsupported("sample format")),
    };
    match (float, p.bits) {
        (false, 1..=32) | (true, 16 | 32 | 64) => {}
        _ => return Err(Error::Unsupported("bits per sample")),
    }
    let planar = int(PLANAR)?.unwrap_or(1) == 2 && p.samples > 1;
    let planes = if planar { p.samples } else { 1 };
    let compression = p.compression;
    let fax = match compression {
        FAX_RLE => Some(fax::Coding::Rle { word: false }),
        FAX_RLE_WORD => Some(fax::Coding::Rle { word: true }),
        FAX_GROUP3 => Some(fax::Coding::Group3 { two_d: int(T4_OPTIONS)?.unwrap_or(0) & 1 != 0 }),
        FAX_GROUP4 => Some(fax::Coding::Group4),
        NONE | LZW | JPEG | DEFLATE | PACKBITS | DEFLATE_OLD => None,
        6 => return Err(Error::Unsupported("old-style JPEG compression")),
        34676 | 34677 => return Err(Error::Unsupported("LogLuv compression")),
        _ => return Err(Error::Unsupported("compression")),
    };
    if fax.is_some() && (p.bits != 1 || float || planes == 1 && p.samples != 1) {
        return Err(Error::Invalid("fax compression of more than one bit a pixel"));
    }
    // Only the LZW and Deflate codecs take a predictor; others ignore the tag.
    let predictor = if matches!(compression, LZW | DEFLATE | DEFLATE_OLD) { int(PREDICTOR)?.unwrap_or(1).min(u16::MAX as u64) as u16 } else { 1 };
    match (predictor, float) {
        (1, _) => {}
        (2, false) if matches!(p.bits, 8 | 16 | 32) => {}
        (3, true) => {}
        _ => return Err(Error::Unsupported("predictor")),
    }
    // What the samples become.
    let colour = match p.photometric {
        MIN_IS_WHITE | MIN_IS_BLACK | PALETTE => 1,
        RGB | YCBCR => 3,
        SEPARATED => {
            if int(INK_SET)?.unwrap_or(1) != 1 || p.samples < 4 {
                return Err(Error::Unsupported("inks other than CMYK"));
            }
            4
        }
        _ => return Err(Error::Unsupported("photometric interpretation")),
    };
    let alpha = p.alpha.filter(|_| !matches!(p.photometric, PALETTE | SEPARATED | YCBCR));
    if p.samples < colour + u16::from(p.alpha.is_some()) {
        return Err(Error::Invalid("too few samples"));
    }
    let wide = !(matches!(p.bits, 1 | 2 | 4 | 8) && !float);
    let mut bits_out = if wide { 16 } else { 8 };
    let mut layout = match (colour, alpha.is_some()) {
        (1, false) => Layout::Gray,
        (1, true) => Layout::GrayAlpha,
        (3, false) => Layout::Rgb,
        (3, true) => Layout::Rgba,
        _ => Layout::Cmyk,
    };
    let mut jpeg_tables = None;
    let mapping = match p.photometric {
        PALETTE => {
            if float || p.bits > 16 {
                return Err(Error::Unsupported("palette sample size"));
            }
            let e = dir.get(COLOUR_MAP).ok_or(Error::Invalid("palette without a colour map"))?;
            let v = ints(d, l, e)?;
            let n = 1usize << p.bits;
            if v.len() < 3 * n {
                return Err(Error::Invalid("colour map too short"));
            }
            let map: Vec<[u16; 3]> = (0..n).map(|i| [v[i] as u16, v[n + i] as u16, v[2 * n + i] as u16]).collect();
            layout = Layout::Rgb;
            bits_out = if map.iter().flatten().all(|&c| c % 257 == 0) { 8 } else { 16 };
            Mapping::Palette { map }
        }
        YCBCR if compression == JPEG => {
            if planar || p.bits != 8 {
                return Err(Error::Unsupported("JPEG Y'CbCr layout"));
            }
            layout = Layout::Rgb;
            bits_out = 8;
            Mapping::Direct { from: vec![0, 1, 2], invert: false }
        }
        YCBCR => {
            if p.bits != 8 || float || planar {
                return Err(Error::Unsupported("Y'CbCr layout"));
            }
            let sub = match dir.get(YCC_SUBSAMPLING).map(|e| ints(d, l, e)).transpose()? {
                Some(v) if v.len() >= 2 => (v[0] as usize, v[1] as usize),
                _ => (2, 2),
            };
            if !matches!(sub.0, 1 | 2 | 4) || !matches!(sub.1, 1 | 2 | 4) || sub.1 > sub.0 {
                return Err(Error::Unsupported("Y'CbCr subsampling"));
            }
            if sub != (1, 1) && predictor != 1 {
                return Err(Error::Unsupported("predictor with subsampled Y'CbCr"));
            }
            if (p.width as usize) < sub.0 || (p.height as usize) < sub.1 {
                return Err(Error::Invalid("picture smaller than a Y'CbCr block"));
            }
            let luma =
                dir.get(YCC_COEFFICIENTS).and_then(|e| rationals(d, l, e)).filter(|v| v.len() >= 3).map_or([0.299, 0.587, 0.114], |v| [v[0], v[1], v[2]]);
            let levels = dir
                .get(REFERENCE_LEVELS)
                .and_then(|e| rationals(d, l, e))
                .filter(|v| v.len() >= 6)
                .map_or([0.0, 255.0, 128.0, 255.0, 128.0, 255.0], |v| [v[0], v[1], v[2], v[3], v[4], v[5]]);
            let tables = decode::YccTables::new(luma, levels).ok_or(Error::Invalid("Y'CbCr coefficients"))?;
            layout = Layout::Rgb;
            bits_out = 8;
            Mapping::YCbCr { sub, tables: Box::new(tables) }
        }
        _ => {
            let mut from: Vec<usize> = (0..colour as usize).collect();
            if alpha.is_some() {
                from.push(colour as usize);
            }
            Mapping::Direct { from, invert: p.photometric == MIN_IS_WHITE }
        }
    };
    if compression == JPEG {
        if float || !matches!(p.bits, 8 | 12) || (!planar && p.samples != colour) {
            return Err(Error::Unsupported("JPEG sample layout"));
        }
        jpeg_tables = dir.get(JPEG_TABLES).and_then(|e| bytes(d, e).map(|b| (e.at, b.len())));
    }
    // Chunks.
    // Old writers give tile offsets and counts in the strip tags.
    let tiled = dir.get(TILE_WIDTH).is_some() && dir.get(TILE_HEIGHT).is_some();
    let (cw, ch) = if tiled {
        let tw = int(TILE_WIDTH)?.unwrap_or(0);
        let th = int(TILE_HEIGHT)?.unwrap_or(0);
        if tw == 0 || th == 0 || tw > u32::MAX as u64 || th > u32::MAX as u64 {
            return Err(Error::Invalid("tile size"));
        }
        (tw as u32, th as u32)
    } else {
        let rps = int(ROWS_PER_STRIP)?.unwrap_or(u32::MAX as u64);
        (p.width, if rps == 0 || rps > p.height as u64 { p.height } else { rps as u32 })
    };
    if let Mapping::YCbCr { sub, .. } = mapping
        && (!(ch as usize).is_multiple_of(sub.1) && ch < p.height || tiled && !(cw as usize).is_multiple_of(sub.0))
    {
        return Err(Error::Unsupported("chunks not whole Y'CbCr blocks"));
    }
    let across = p.width.div_ceil(cw);
    let down = p.height.div_ceil(ch);
    let either = |a: u16, b: u16| if tiled { dir.get(a).or(dir.get(b)) } else { dir.get(b) };
    let offsets = ints(d, l, either(TILE_OFFSETS, STRIP_OFFSETS).ok_or(Error::Invalid("no strip offsets"))?)?;
    let mut counts = match either(TILE_COUNTS, STRIP_COUNTS) {
        Some(e) => ints(d, l, e)?,
        None if offsets.len() == 1 => vec![0],
        None => return Err(Error::Invalid("no strip byte counts")),
    };
    // A single strip whose byte count is missing, zero, or (uncompressed) not its size: writers
    // that didn't know it leave it so. The strip runs to the end of the file, or (uncompressed)
    // is as long as its rows.
    if !tiled && offsets.len() == 1 && counts.len() == 1 {
        let room = (d.len() as u64).saturating_sub(offsets[0]);
        let size = decode::chunk_bytes(p, &mapping, false, cw, ch).unwrap_or(0);
        if compression == NONE && counts[0] != size {
            counts[0] = size;
        } else if counts[0] == 0 && offsets[0] != 0 {
            counts[0] = room;
        }
    }
    // The chunk's stored bytes: rows of whole bytes, or Y'CbCr blocks.
    decode::chunk_bytes(p, &mapping, planar, cw, ch).ok_or(Error::TooLarge(dovo_base::pixels::PictureError::Size))?;
    let alpha_kind = alpha.unwrap_or(Alpha::Straight);
    let format = Format { alpha: alpha_kind, ..Format::new(layout, bits_out) };
    let storage = Storage {
        tiled,
        chunk_width: cw,
        chunk_height: ch,
        across,
        down,
        planes,
        offsets,
        counts,
        predictor,
        lsb_first: int(FILL_ORDER)?.unwrap_or(1) == 2,
        jpeg_tables,
        fax,
        mapping,
    };
    Ok((format, storage))
}

/// The page's metadata: ICC profile, XMP packet, descriptive tags as an EXIF block, orientation.
pub fn metadata(d: &[u8], info: &Info, page: &Page) -> Metadata {
    let l = Order { be: info.big_endian, big: info.bigtiff };
    let dir = directory(d, l, page.ifd).ok();
    let blob = |tag| dir.as_ref().and_then(|dir| dir.get(tag)).and_then(|e| bytes(d, e)).filter(|b| !b.is_empty()).map(<[u8]>::to_vec);
    Metadata { exif: exif::from_tiff(d, info.big_endian, info.bigtiff, page.ifd), xmp: blob(XMP), icc: blob(ICC), orientation: page.orientation }
}

/// The page [`read`] gives: the first full-size one.
pub fn main_page(info: &Info) -> usize {
    info.pages.iter().position(|p| !p.reduced).unwrap_or(0)
}

/// Decodes the main page ([`main_page`]).
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    let info = info(data)?;
    read_from(data, &info, main_page(&info), limits)
}

/// Decodes page `index`. A damaged page gives what could be decoded (chunks that can't be read
/// stay zero), with `damage` set.
pub fn read_page(data: &[u8], index: usize, limits: &Limits) -> Result<Decoded, Error> {
    let info = info(data)?;
    read_from(data, &info, index, limits)
}

fn read_from(data: &[u8], info: &Info, index: usize, limits: &Limits) -> Result<Decoded, Error> {
    let page = info.pages.get(index).ok_or(Error::Invalid("no such page"))?;
    let format = page.format?;
    let (w, h) = (page.width as usize, page.height as usize);
    check_size(limits, w, h, format)?;
    let mut picture = Picture::new(w, h, format, limits)?;
    let damage = Decoder::new(data, info, page, limits)?.run_into(&mut picture)?;
    Ok(Decoded { picture, metadata: metadata(data, info, page), damage: page.damage.or(damage) })
}

/// Decodes the main page in bands of `band_rows` rows, handing each to `f` until it says stop.
/// A strip or a row of tiles is decoded at a time. Returns the file's information and what was
/// wrong with the page, if anything.
pub fn read_bands(data: &[u8], limits: &Limits, band_rows: usize, mut f: impl FnMut(Band<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    let info = info(data)?;
    let page = &info.pages[main_page(&info)];
    let format = page.format?;
    let (w, h) = (page.width as usize, page.height as usize);
    check_size(limits, w, h, format)?;
    let band_rows = band_rows.clamp(1, h);
    let mut band = Picture::new(w, band_rows, format, limits)?;
    let (mut y0, mut filled) = (0, 0);
    let damage = Decoder::new(data, &info, page, limits)?.run(&mut |_, rows| {
        let mut done = 0;
        while done < rows.height {
            let n = (rows.height - done).min(band_rows - filled);
            copy_rows(&rows.tile(0, done, rows.width, n).expect("inside"), &mut band, filled);
            filled += n;
            done += n;
            if filled == band_rows || y0 + filled == h {
                let flow = f(Band { y: y0, picture: band.tile(0, 0, w, filled).expect("inside") });
                y0 += filled;
                filled = 0;
                if flow == Flow::Stop {
                    return Flow::Stop;
                }
            }
        }
        Flow::Continue
    })?;
    let damage = page.damage.or(damage);
    Ok((info, damage))
}

/// Copies all rows of `src` into `dst` from row `y` (same width and format).
fn copy_rows(src: &PictureRef<'_>, dst: &mut Picture, y: usize) {
    if let (Some(s), Some(mut d)) = (src.plane_u8(0), dst.plane_u8_mut(0)) {
        for r in 0..src.height {
            d.row_mut(y + r).copy_from_slice(s.row(r));
        }
    } else if let (Some(s), Some(mut d)) = (src.plane_u16(0), dst.plane_u16_mut(0)) {
        for r in 0..src.height {
            d.row_mut(y + r).copy_from_slice(s.row(r));
        }
    }
}

/// The JPEG streams of a JPEG-compressed page's chunks, each with the shared tables put in front
/// (for checking against a reference JPEG decoder).
#[cfg(test)]
pub(crate) fn jpeg_streams(data: &[u8], page: &Page) -> Vec<Vec<u8>> {
    let Some(s) = page.storage.as_ref().filter(|_| page.compression == JPEG) else { return Vec::new() };
    s.offsets
        .iter()
        .zip(&s.counts)
        .filter_map(|(&o, &c)| data.get(o as usize..(o + c) as usize))
        .map(|chunk| match s.jpeg_tables {
            Some((at, len)) if len > 4 && chunk.len() > 2 => [&data[at..at + len - 2], &chunk[2..]].concat(),
            _ => chunk.to_vec(),
        })
        .collect()
}

#[cfg(test)]
mod tests;
