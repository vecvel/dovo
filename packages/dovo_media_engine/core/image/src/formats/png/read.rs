//! Reading PNG and APNG files.
//!
//! The file is walked once for its chunks (sizes checked, checksums verified: an ancillary chunk
//! that fails its checksum is ignored, a critical one is used and reported as damage); the image
//! data then streams through the inflater a row at a time, straight into the picture or into a
//! band, so nothing but the picture itself is ever held whole.

use dovo_base::compress::checksum::crc32;
use dovo_base::compress::inflate::{Framing, InflateError, Inflater};
use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef};

use super::filter::unfilter;
use super::{ADAM7, ColourType, Header, SIGNATURE, pass_len};
use crate::formats::{Band, Decoded, Error, Flow, check_size};
use crate::metadata::Metadata;

/// Largest profile or text chunk inflated (a profile is a few KB; this only stops a bomb).
const MAX_INFLATED_CHUNK: usize = 64 << 20;
/// APNG frames read at most.
const MAX_FRAMES: usize = 1 << 16;

/// The colour chunks, as stored (the picture's samples aren't changed by them).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ColourInfo {
    /// gAMA: the gamma times 100 000.
    pub gamma: Option<u32>,
    /// cHRM: white point x, y, then red, green and blue x, y, each times 100 000.
    pub chromaticities: Option<[u32; 8]>,
    /// sRGB: the rendering intent.
    pub srgb_intent: Option<u8>,
    /// iCCP: the profile's name (the profile itself is in [`Metadata::icc`]).
    pub icc_name: Option<Vec<u8>>,
    /// sBIT: significant bits per channel.
    pub significant_bits: Option<Vec<u8>>,
}

/// acTL: an animated PNG's frame count and loop count (0: forever).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AnimationInfo {
    pub frames: u32,
    pub plays: u32,
}

/// What a frame's area becomes before the next frame is drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dispose {
    /// Left as drawn.
    None,
    /// Cleared to transparent black.
    Background,
    /// Put back as it was before the frame.
    Previous,
}

/// How a frame is drawn over the canvas.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Blend {
    /// Replaces the area, alpha included.
    Source,
    /// Composited over it.
    Over,
}

/// fcTL: one frame's area, time and drawing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameControl {
    pub width: u32,
    pub height: u32,
    pub x: u32,
    pub y: u32,
    /// Seconds shown: `delay_num / delay_den` (a zero denominator means 100).
    pub delay_num: u16,
    pub delay_den: u16,
    pub dispose: Dispose,
    pub blend: Blend,
}

impl FrameControl {
    fn parse(d: &[u8]) -> Option<FrameControl> {
        if d.len() != 26 {
            return None;
        }
        let u = |at: usize| u32::from_be_bytes([d[at], d[at + 1], d[at + 2], d[at + 3]]);
        let dispose = match d[24] {
            0 => Dispose::None,
            1 => Dispose::Background,
            2 => Dispose::Previous,
            _ => return None,
        };
        let blend = match d[25] {
            0 => Blend::Source,
            1 => Blend::Over,
            _ => return None,
        };
        Some(FrameControl {
            width: u(4),
            height: u(8),
            x: u(12),
            y: u(16),
            delay_num: u16::from_be_bytes([d[20], d[21]]),
            delay_den: u16::from_be_bytes([d[22], d[23]]),
            dispose,
            blend,
        })
    }

    /// The delay in milliseconds, rounded.
    pub fn delay_ms(&self) -> u32 {
        let den = if self.delay_den == 0 { 100 } else { self.delay_den as u32 };
        (self.delay_num as u32 * 1000 + den / 2) / den
    }
}

/// What a file says about its picture, read without decoding it.
#[derive(Clone, Debug)]
pub struct Info {
    pub header: Header,
    /// The format pictures are read into.
    pub format: Format,
    pub colour: ColourInfo,
    pub metadata: Metadata,
    pub animation: Option<AnimationInfo>,
}

/// A frame of an animation: the whole canvas after the frame was drawn.
#[derive(Clone, Debug)]
pub struct Frame<'a> {
    pub index: usize,
    pub control: FrameControl,
    pub canvas: PictureRef<'a>,
}

struct Chunk<'a> {
    kind: [u8; 4],
    data: &'a [u8],
}

/// A walked file: its chunks sorted into what reading needs.
struct Parsed<'a> {
    header: Header,
    /// Palette as RGBA (alpha from tRNS), padded to 256 entries with opaque black.
    palette: Option<Box<[[u8; 4]; 256]>>,
    palette_len: usize,
    /// tRNS of gray and RGB pictures: the transparent colour's samples.
    trns_colour: Option<[u16; 3]>,
    has_trns_alpha: bool,
    colour: ColourInfo,
    metadata: Metadata,
    animation: Option<AnimationInfo>,
    idat: Vec<&'a [u8]>,
    /// The first frame is the default image.
    default_is_frame: bool,
    frames: Vec<(FrameControl, Vec<&'a [u8]>)>,
    damage: Option<Error>,
}

fn chunks(data: &[u8]) -> impl Iterator<Item = Result<(Chunk<'_>, bool), Error>> + '_ {
    let mut at = SIGNATURE.len();
    let mut done = false;
    std::iter::from_fn(move || {
        if done {
            return None;
        }
        if at + 12 > data.len() {
            done = true;
            return Some(Err(Error::Truncated));
        }
        let len = u32::from_be_bytes([data[at], data[at + 1], data[at + 2], data[at + 3]]) as usize;
        let kind = [data[at + 4], data[at + 5], data[at + 6], data[at + 7]];
        if len > i32::MAX as usize {
            done = true;
            return Some(Err(Error::Invalid("chunk length")));
        }
        let end = at + 8 + len;
        if end + 4 > data.len() {
            done = true;
            return Some(Err(Error::Truncated));
        }
        let crc = u32::from_be_bytes([data[end], data[end + 1], data[end + 2], data[end + 3]]);
        let crc_ok = crc32(0, &data[at + 4..end]) == crc;
        let chunk = Chunk { kind, data: &data[at + 8..end] };
        at = end + 4;
        if &kind == b"IEND" {
            done = true;
        }
        Some(Ok((chunk, crc_ok)))
    })
}

/// A zlib-compressed chunk field, inflated.
fn inflate_field(z: &[u8]) -> Option<Vec<u8>> {
    let mut inf = Inflater::new(z, Framing::Zlib, MAX_INFLATED_CHUNK as u64);
    let mut out = Vec::new();
    let mut buf = vec![0u8; 64 << 10];
    loop {
        match inf.read(&mut buf) {
            Ok(0) => return Some(out),
            Ok(n) => out.extend_from_slice(&buf[..n]),
            // A profile whose trailer is off is still the profile.
            Err(InflateError::Checksum) => return Some(out),
            Err(_) => return None,
        }
    }
}

/// The XMP packet of an iTXt chunk with the XMP keyword.
fn itxt_xmp(d: &[u8]) -> Option<Vec<u8>> {
    let key_end = d.iter().position(|&b| b == 0)?;
    if &d[..key_end] != b"XML:com.adobe.xmp" || d.len() < key_end + 3 {
        return None;
    }
    let compressed = d[key_end + 1] == 1;
    let rest = &d[key_end + 3..];
    let lang_end = rest.iter().position(|&b| b == 0)?;
    let rest = &rest[lang_end + 1..];
    let trans_end = rest.iter().position(|&b| b == 0)?;
    let text = &rest[trans_end + 1..];
    if compressed { inflate_field(text) } else { Some(text.to_vec()) }
}

fn parse(data: &[u8]) -> Result<Parsed<'_>, Error> {
    if !data.starts_with(SIGNATURE) {
        return Err(Error::Invalid("not a PNG file"));
    }
    let mut it = chunks(data);
    let (first, first_ok) = it.next().ok_or(Error::Truncated)??;
    if &first.kind != b"IHDR" {
        return Err(Error::Invalid("no header"));
    }
    let header = Header::parse(first.data).ok_or(Error::Invalid("header"))?;
    let mut p = Parsed {
        header,
        palette: None,
        palette_len: 0,
        trns_colour: None,
        has_trns_alpha: false,
        colour: ColourInfo::default(),
        metadata: Metadata::default(),
        animation: None,
        idat: Vec::new(),
        default_is_frame: false,
        frames: Vec::new(),
        damage: (!first_ok).then_some(Error::Invalid("chunk checksum")),
    };
    let mut trns: Option<&[u8]> = None;
    let mut seen_idat = false;
    let mut idat_done = false;
    let mut seen_iend = false;
    // Every fcTL, past MAX_FRAMES too, to check acTL's count against (one may come before acTL),
    // and whether one was unreadable.
    let mut controls = 0u64;
    let mut bad_control = false;
    for item in it {
        let (c, crc_ok) = match item {
            Ok(c) => c,
            Err(e) => {
                p.damage.get_or_insert(e);
                break;
            }
        };
        let critical = c.kind[0].is_ascii_uppercase();
        if !crc_ok {
            if !critical {
                continue;
            }
            p.damage.get_or_insert(Error::Invalid("chunk checksum"));
        }
        if &c.kind != b"IDAT" && seen_idat {
            idat_done = true;
        }
        match &c.kind {
            b"IDAT" => {
                if idat_done {
                    // Image data after other chunks: not part of the picture.
                    p.damage.get_or_insert(Error::Invalid("image data split by other chunks"));
                    continue;
                }
                seen_idat = true;
                p.idat.push(c.data);
            }
            b"PLTE" => {
                if seen_idat || p.palette.is_some() || c.data.len() % 3 != 0 || c.data.is_empty() || c.data.len() > 768 {
                    if header.colour == ColourType::Indexed {
                        return Err(Error::Invalid("palette"));
                    }
                    continue;
                }
                let mut pal = Box::new([[0u8, 0, 0, 255]; 256]);
                for (e, rgb) in pal.iter_mut().zip(c.data.as_chunks::<3>().0) {
                    e[..3].copy_from_slice(rgb);
                }
                p.palette_len = c.data.len() / 3;
                p.palette = Some(pal);
            }
            b"tRNS" if !seen_idat && trns.is_none() => trns = Some(c.data),
            b"gAMA" if c.data.len() == 4 => p.colour.gamma = Some(u32::from_be_bytes([c.data[0], c.data[1], c.data[2], c.data[3]])),
            b"cHRM" if c.data.len() == 32 => {
                let mut v = [0u32; 8];
                for (x, b) in v.iter_mut().zip(c.data.as_chunks::<4>().0) {
                    *x = u32::from_be_bytes(*b);
                }
                p.colour.chromaticities = Some(v);
            }
            b"sRGB" if c.data.len() == 1 => p.colour.srgb_intent = Some(c.data[0]),
            b"sBIT" => p.colour.significant_bits = Some(c.data.to_vec()),
            b"iCCP" if p.metadata.icc.is_none() => {
                if let Some(name_end) = c.data.iter().position(|&b| b == 0)
                    && c.data.get(name_end + 1) == Some(&0)
                    && let Some(profile) = inflate_field(&c.data[name_end + 2..])
                {
                    p.colour.icc_name = Some(c.data[..name_end].to_vec());
                    p.metadata.icc = Some(profile);
                }
            }
            b"eXIf" if p.metadata.exif.is_none() => p.metadata = std::mem::take(&mut p.metadata).with_exif(c.data.to_vec()),
            b"iTXt" if p.metadata.xmp.is_none() => p.metadata.xmp = itxt_xmp(c.data),
            b"acTL" if !seen_idat && c.data.len() == 8 => {
                let frames = u32::from_be_bytes([c.data[0], c.data[1], c.data[2], c.data[3]]);
                let plays = u32::from_be_bytes([c.data[4], c.data[5], c.data[6], c.data[7]]);
                if frames > 0 {
                    p.animation = Some(AnimationInfo { frames, plays });
                }
            }
            b"fcTL" if p.frames.len() >= MAX_FRAMES => controls += 1,
            b"fcTL" => match FrameControl::parse(c.data) {
                Some(fc) => {
                    controls += 1;
                    if !seen_idat && p.frames.is_empty() {
                        p.default_is_frame = true;
                    }
                    p.frames.push((fc, Vec::new()));
                }
                None => bad_control = true,
            },
            b"fdAT" => {
                if let Some((_, pieces)) = p.frames.last_mut()
                    && c.data.len() > 4
                {
                    pieces.push(&c.data[4..]);
                }
            }
            b"IEND" => seen_iend = true,
            k if k[0].is_ascii_uppercase() && !matches!(k, b"IDAT" | b"PLTE" | b"IHDR") && k != b"IEND" => {
                return Err(Error::Unsupported("unknown critical chunk"));
            }
            _ => {}
        }
    }
    if p.idat.is_empty() {
        return Err(p.damage.unwrap_or(Error::Invalid("no image data")));
    }
    if !seen_iend && p.damage.is_none() {
        p.damage = Some(Error::Truncated);
    }
    match header.colour {
        ColourType::Indexed => {
            let Some(pal) = p.palette.as_mut() else { return Err(Error::Invalid("no palette")) };
            if let Some(t) = trns
                && !t.is_empty()
                && t.len() <= p.palette_len
            {
                for (e, &a) in pal.iter_mut().zip(t) {
                    e[3] = a;
                }
                p.has_trns_alpha = true;
            }
        }
        ColourType::Gray => {
            if let Some(t) = trns
                && t.len() == 2
            {
                let g = u16::from_be_bytes([t[0], t[1]]);
                p.trns_colour = Some([g, g, g]);
            }
        }
        ColourType::Rgb => {
            if let Some(t) = trns
                && t.len() == 6
            {
                let s = |i: usize| u16::from_be_bytes([t[2 * i], t[2 * i + 1]]);
                p.trns_colour = Some([s(0), s(1), s(2)]);
            }
        }
        _ => {}
    }
    // acTL's frame count must equal the number of fcTL chunks, or the animation is an error and
    // the file shows its default image, which is whole, as a still. A file cut short keeps the
    // frames it holds.
    if bad_control || p.animation.is_some_and(|a| seen_iend && u64::from(a.frames) != controls) {
        p.animation = None;
    }
    if p.animation.is_none() || p.frames.is_empty() {
        p.animation = None;
        p.frames.clear();
        p.default_is_frame = false;
    }
    Ok(p)
}

impl Parsed<'_> {
    fn format(&self) -> Format {
        let h = &self.header;
        let alpha = self.trns_colour.is_some() || self.has_trns_alpha;
        let layout = match h.colour {
            ColourType::Gray if alpha => Layout::GrayAlpha,
            ColourType::Gray => Layout::Gray,
            ColourType::GrayAlpha => Layout::GrayAlpha,
            ColourType::Rgb if alpha => Layout::Rgba,
            ColourType::Rgb => Layout::Rgb,
            ColourType::Indexed if alpha => Layout::Rgba,
            ColourType::Indexed => Layout::Rgb,
            ColourType::Rgba => Layout::Rgba,
        };
        Format::new(layout, if h.depth == 16 { 16 } else { 8 })
    }

    fn info(&self) -> Info {
        Info { header: self.header, format: self.format(), colour: self.colour.clone(), metadata: self.metadata.clone(), animation: self.animation }
    }
}

/// Turns unfiltered rows into output samples.
struct Expand<'p> {
    header: Header,
    palette: Option<&'p [[u8; 4]; 256]>,
    /// The transparent colour, as the samples are compared (masked to the depth).
    trns: Option<[u16; 3]>,
    channels_out: usize,
}

impl<'p> Expand<'p> {
    fn new(p: &'p Parsed<'_>) -> Expand<'p> {
        let h = p.header;
        let mask = if h.depth == 16 { 0xFFFF } else { (1u16 << h.depth) - 1 };
        Expand {
            header: h,
            palette: p.palette.as_deref(),
            trns: p.trns_colour.map(|t| t.map(|v| v & mask)),
            channels_out: p.format().layout.channels(),
        }
    }

    /// One row of `width` pixels from unfiltered `src`.
    fn row_u8(&self, src: &[u8], width: usize, out: &mut [u8]) {
        let h = &self.header;
        let out = &mut out[..width * self.channels_out];
        match h.colour {
            ColourType::Indexed => {
                let pal = self.palette.expect("indexed pictures have a palette");
                if self.channels_out == 4 {
                    for (x, o) in out.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                        o.copy_from_slice(&pal[unpack(src, x, h.depth) as usize]);
                    }
                } else {
                    for (x, o) in out.as_chunks_mut::<3>().0.iter_mut().enumerate() {
                        o.copy_from_slice(&pal[unpack(src, x, h.depth) as usize][..3]);
                    }
                }
            }
            ColourType::Gray => {
                let scale = 255 / ((1u16 << h.depth) - 1) as u8;
                match self.trns {
                    Some([t, ..]) => {
                        for (x, o) in out.as_chunks_mut::<2>().0.iter_mut().enumerate() {
                            let v = unpack(src, x, h.depth);
                            o[0] = v * scale;
                            o[1] = if v as u16 == t { 0 } else { 255 };
                        }
                    }
                    None if h.depth == 8 => out.copy_from_slice(&src[..width]),
                    None => {
                        for (x, o) in out.iter_mut().enumerate() {
                            *o = unpack(src, x, h.depth) * scale;
                        }
                    }
                }
            }
            ColourType::Rgb => match self.trns {
                Some(t) => {
                    for (s, o) in src.as_chunks::<3>().0.iter().zip(out.as_chunks_mut::<4>().0.iter_mut()) {
                        o[..3].copy_from_slice(s);
                        o[3] = if s[0] as u16 == t[0] && s[1] as u16 == t[1] && s[2] as u16 == t[2] { 0 } else { 255 };
                    }
                }
                None => out.copy_from_slice(&src[..width * 3]),
            },
            ColourType::GrayAlpha | ColourType::Rgba => out.copy_from_slice(&src[..out.len()]),
        }
    }

    fn row_u16(&self, src: &[u8], width: usize, out: &mut [u16]) {
        let h = &self.header;
        let out = &mut out[..width * self.channels_out];
        let channels_in = h.colour.channels();
        let s = |i: usize| u16::from_be_bytes([src[2 * i], src[2 * i + 1]]);
        match self.trns {
            Some(t) if matches!(h.colour, ColourType::Gray | ColourType::Rgb) => {
                for (x, o) in out.chunks_exact_mut(channels_in + 1).enumerate() {
                    let mut opaque = false;
                    for c in 0..channels_in {
                        let v = s(x * channels_in + c);
                        o[c] = v;
                        opaque |= v != t[c];
                    }
                    o[channels_in] = if opaque { 0xFFFF } else { 0 };
                }
            }
            _ => {
                for (i, o) in out.iter_mut().enumerate() {
                    *o = s(i);
                }
            }
        }
    }
}

/// Sample `x` of a packed row of `depth`-bit samples (depth 8: the byte).
#[inline(always)]
fn unpack(src: &[u8], x: usize, depth: u8) -> u8 {
    match depth {
        8 => src[x],
        4 => (src[x >> 1] >> (4 - 4 * (x & 1))) & 0x0F,
        2 => (src[x >> 2] >> (6 - 2 * (x & 3))) & 0x03,
        _ => (src[x >> 3] >> (7 - (x & 7))) & 0x01,
    }
}

fn inflate_error(e: InflateError) -> Error {
    match e {
        InflateError::Truncated => Error::Truncated,
        _ => Error::Invalid("compressed image data"),
    }
}

/// Unfiltered rows out of an image's compressed data.
struct Rows<'a> {
    inflater: Inflater<'a>,
    bpp: usize,
    cur: Vec<u8>,
    prev: Vec<u8>,
}

impl<'a> Rows<'a> {
    fn new(header: &Header, width: usize, pieces: Vec<&'a [u8]>) -> Rows<'a> {
        let n = header.row_bytes(width) + 1;
        Rows { inflater: Inflater::with_pieces(pieces.into_iter(), Framing::Zlib, u64::MAX), bpp: header.filter_bpp(), cur: vec![0; n], prev: vec![0; n] }
    }

    /// Starts a pass whose rows are `bytes` long: the row above the first is zeros.
    fn start_pass(&mut self, bytes: usize) {
        // `next` swaps the buffers first: `cur` becomes the row above.
        for b in [&mut self.cur, &mut self.prev] {
            b.clear();
            b.resize(bytes + 1, 0);
        }
    }

    /// The next row, unfiltered (without its filter byte).
    fn next(&mut self) -> Result<&[u8], Error> {
        std::mem::swap(&mut self.cur, &mut self.prev);
        let mut got = 0;
        while got < self.cur.len() {
            match self.inflater.read(&mut self.cur[got..]) {
                Ok(0) => return Err(Error::Truncated),
                Ok(n) => got += n,
                Err(e) => return Err(inflate_error(e)),
            }
        }
        let kind = self.cur[0];
        if !unfilter(kind, self.bpp, &mut self.cur[1..], &self.prev[1..]) {
            return Err(Error::Invalid("filter type"));
        }
        Ok(&self.cur[1..])
    }
}

/// Decodes an image `width` x `height` (the whole picture or an animation frame) into `picture`,
/// interlaced or not. A non-interlaced image may go into a shorter picture, a band whose rows are
/// reused: row y goes to row `y % picture.height`, and `rows_done` is told after every row how
/// many are done (interlaced images: once, at the end). The first error stops decoding.
fn decode_image(
    p: &Parsed<'_>,
    pieces: Vec<&[u8]>,
    (width, height): (usize, usize),
    picture: &mut Picture,
    mut rows_done: impl FnMut(&mut Picture, usize) -> Flow,
) -> Result<(), Error> {
    let h = p.header;
    let band = picture.height;
    let ex = Expand::new(p);
    let mut rows = Rows::new(&h, width, pieces);
    let ch = ex.channels_out;
    let wide = h.depth == 16;
    if !h.interlaced {
        rows.start_pass(h.row_bytes(width));
        for y in 0..height {
            let src = rows.next()?;
            if wide {
                ex.row_u16(src, width, picture.plane_u16_mut(0).expect("wide picture").row_mut(y % band));
            } else {
                ex.row_u8(src, width, picture.plane_u8_mut(0).expect("narrow picture").row_mut(y % band));
            }
            if rows_done(picture, y + 1) == Flow::Stop {
                return Ok(());
            }
        }
        return Ok(());
    }
    let mut line8 = if wide { Vec::new() } else { vec![0u8; width * ch] };
    let mut line16 = if wide { vec![0u16; width * ch] } else { Vec::new() };
    for &(x0, y0, dx, dy) in &ADAM7 {
        let pw = pass_len(width, x0, dx);
        let ph = pass_len(height, y0, dy);
        if pw == 0 || ph == 0 {
            continue;
        }
        rows.start_pass(h.row_bytes(pw));
        for r in 0..ph {
            let src = rows.next()?;
            let y = y0 + r * dy;
            if wide {
                ex.row_u16(src, pw, &mut line16);
                let mut plane = picture.plane_u16_mut(0).expect("wide picture");
                scatter(&line16[..pw * ch], plane.row_mut(y), x0, dx, ch);
            } else {
                ex.row_u8(src, pw, &mut line8);
                let mut plane = picture.plane_u8_mut(0).expect("narrow picture");
                scatter(&line8[..pw * ch], plane.row_mut(y), x0, dx, ch);
            }
        }
    }
    rows_done(picture, height);
    Ok(())
}

fn scatter<T: Copy>(pass: &[T], row: &mut [T], x0: usize, dx: usize, ch: usize) {
    for (i, px) in pass.chunks_exact(ch).enumerate() {
        let at = (x0 + i * dx) * ch;
        row[at..at + ch].copy_from_slice(px);
    }
}

/// The file's header and metadata, without decoding the picture.
pub fn info(data: &[u8]) -> Result<Info, Error> {
    Ok(parse(data)?.info())
}

/// Decodes the picture (an animated file's default image). A damaged file gives what could be
/// decoded, with `damage` set; it fails only when nothing could be.
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    let p = parse(data)?;
    let size = (p.header.width as usize, p.header.height as usize);
    let mut picture = Picture::new(size.0, size.1, p.format(), limits)?;
    let mut done = 0;
    let result = decode_image(&p, p.idat.clone(), size, &mut picture, |_, n| {
        done = n;
        Flow::Continue
    });
    let damage = match result {
        Ok(()) => p.damage,
        Err(e) if done == 0 && !p.header.interlaced => return Err(e),
        Err(e) => Some(e),
    };
    Ok(Decoded { picture, metadata: p.metadata, damage })
}

/// Decodes the picture in bands of `band_rows` rows (an interlaced picture is decoded whole
/// first, since its passes cover every row), handing each to `f` until it says stop; a damaged
/// file's last band holds the rows decoded before the damage. Returns the file's information and
/// what was wrong with it, if anything.
pub fn read_bands(data: &[u8], limits: &Limits, band_rows: usize, mut f: impl FnMut(Band<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    let p = parse(data)?;
    let size @ (width, height) = (p.header.width as usize, p.header.height as usize);
    let format = p.format();
    check_size(limits, width, height, format)?;
    let band_rows = band_rows.clamp(1, height);
    if p.header.interlaced {
        let mut picture = Picture::new(width, height, format, limits)?;
        let result = decode_image(&p, p.idat.clone(), size, &mut picture, |_, _| Flow::Continue);
        for y in (0..height).step_by(band_rows) {
            let band = picture.tile(0, y, width, band_rows.min(height - y)).expect("band inside the picture");
            if f(Band { y, picture: band }) == Flow::Stop {
                break;
            }
        }
        return Ok((p.info(), result.err().or(p.damage)));
    }
    let mut picture = Picture::new(width, band_rows, format, limits)?;
    let (mut y0, mut done) = (0, 0);
    let result = decode_image(&p, p.idat.clone(), size, &mut picture, |pic, n| {
        done = n;
        if n - y0 < band_rows && n < height {
            return Flow::Continue;
        }
        let flow = f(Band { y: y0, picture: pic.tile(0, 0, width, n - y0).expect("band inside the picture") });
        y0 = n;
        flow
    });
    if result.is_err() && done > y0 {
        f(Band { y: y0, picture: picture.tile(0, 0, width, done - y0).expect("band inside the picture") });
    }
    Ok((p.info(), result.err().or(p.damage)))
}

/// Decodes an animated PNG's frames in order, each drawn on the canvas as the format says, and
/// hands the canvas to `f` after every frame until it says stop. The canvas has an alpha channel
/// (RGBA, or gray + alpha for gray files). Fails with Invalid when the file isn't animated.
pub fn read_frames(data: &[u8], limits: &Limits, mut f: impl FnMut(Frame<'_>) -> Flow) -> Result<(AnimationInfo, Option<Error>), Error> {
    let p = parse(data)?;
    let anim = p.animation.ok_or(Error::Invalid("not animated"))?;
    let (cw, ch) = (p.header.width as usize, p.header.height as usize);
    let frame_format = p.format();
    let canvas_layout = match frame_format.layout {
        Layout::Gray | Layout::GrayAlpha => Layout::GrayAlpha,
        _ => Layout::Rgba,
    };
    let canvas_format = Format::new(canvas_layout, frame_format.bits);
    let mut canvas = Picture::new(cw, ch, canvas_format, limits)?;
    let mut saved: Option<Picture> = None;
    let mut damage = p.damage;
    let frames = p.frames.iter().take(anim.frames as usize);
    for (index, (fc, pieces)) in frames.enumerate() {
        let (fx, fy, fw, fh) = (fc.x as usize, fc.y as usize, fc.width as usize, fc.height as usize);
        if fw == 0 || fh == 0 || fx.checked_add(fw).is_none_or(|e| e > cw) || fy.checked_add(fh).is_none_or(|e| e > ch) {
            damage.get_or_insert(Error::Invalid("frame outside the canvas"));
            break;
        }
        if index == 0 && p.default_is_frame && (fx, fy, fw, fh) != (0, 0, cw, ch) {
            damage.get_or_insert(Error::Invalid("first frame must cover the canvas"));
            break;
        }
        let mut sub = Picture::new(fw, fh, frame_format, limits)?;
        let src = if index == 0 && p.default_is_frame { p.idat.clone() } else { pieces.clone() };
        let result = decode_image(&p, src, (fw, fh), &mut sub, |_, _| Flow::Continue);
        let dispose = if index == 0 && fc.dispose == Dispose::Previous { Dispose::Background } else { fc.dispose };
        if dispose == Dispose::Previous {
            saved = Some(canvas.tile(fx, fy, fw, fh).expect("frame inside the canvas").to_picture());
        }
        draw(&mut canvas, &sub, fx, fy, if index == 0 { Blend::Source } else { fc.blend });
        let flow = f(Frame { index, control: *fc, canvas: canvas.view() });
        if let Err(e) = result {
            damage.get_or_insert(e);
            break;
        }
        if flow == Flow::Stop {
            break;
        }
        match dispose {
            Dispose::None => {}
            Dispose::Background => clear(&mut canvas, fx, fy, fw, fh),
            Dispose::Previous => {
                if let Some(prev) = saved.take() {
                    put(&mut canvas, &prev, fx, fy);
                }
            }
        }
    }
    Ok((anim, damage))
}

fn clear(canvas: &mut Picture, x: usize, y: usize, w: usize, h: usize) {
    let ch = canvas.format.layout.channels();
    if let Some(mut plane) = canvas.plane_u8_mut(0) {
        for r in y..y + h {
            plane.row_mut(r)[x * ch..(x + w) * ch].fill(0);
        }
    } else if let Some(mut plane) = canvas.plane_u16_mut(0) {
        for r in y..y + h {
            plane.row_mut(r)[x * ch..(x + w) * ch].fill(0);
        }
    }
}

/// Copies `src` (same format as the canvas) onto the canvas at x, y.
fn put(canvas: &mut Picture, src: &Picture, x: usize, y: usize) {
    let ch = canvas.format.layout.channels();
    let n = src.width * ch;
    if let (Some(s), Some(mut d)) = (src.plane_u8(0), canvas.plane_u8_mut(0)) {
        for r in 0..src.height {
            d.row_mut(y + r)[x * ch..x * ch + n].copy_from_slice(&s.row(r)[..n]);
        }
    } else if let (Some(s), Some(mut d)) = (src.plane_u16(0), canvas.plane_u16_mut(0)) {
        for r in 0..src.height {
            d.row_mut(y + r)[x * ch..x * ch + n].copy_from_slice(&s.row(r)[..n]);
        }
    }
}

/// Draws a frame (the file's format, alpha or not) onto the canvas (with alpha).
fn draw(canvas: &mut Picture, sub: &Picture, x: usize, y: usize, blend: Blend) {
    let cc = canvas.format.layout.channels();
    let sc = sub.format.layout.channels();
    let has_alpha = sc == cc;
    if let (Some(s), Some(mut d)) = (sub.plane_u8(0), canvas.plane_u8_mut(0)) {
        for r in 0..sub.height {
            let drow = &mut d.row_mut(y + r)[x * cc..(x + sub.width) * cc];
            for (sp, dp) in s.row(r).chunks_exact(sc).zip(drow.chunks_exact_mut(cc)) {
                let a = if has_alpha { sp[sc - 1] } else { 255 };
                let colour = &sp[..cc - 1];
                over8(colour, a, dp, blend);
            }
        }
    } else if let (Some(s), Some(mut d)) = (sub.plane_u16(0), canvas.plane_u16_mut(0)) {
        for r in 0..sub.height {
            let drow = &mut d.row_mut(y + r)[x * cc..(x + sub.width) * cc];
            for (sp, dp) in s.row(r).chunks_exact(sc).zip(drow.chunks_exact_mut(cc)) {
                let a = if has_alpha { sp[sc - 1] } else { 0xFFFF };
                over16(&sp[..cc - 1], a, dp, blend);
            }
        }
    }
}

/// One pixel drawn: replaced, or composited over (straight alpha, in integers).
#[inline]
fn over8(colour: &[u8], a: u8, d: &mut [u8], blend: Blend) {
    let n = d.len() - 1;
    if blend == Blend::Source || a == 255 || d[n] == 0 {
        if blend == Blend::Over && a == 0 {
            return;
        }
        d[..n].copy_from_slice(colour);
        d[n] = a;
        return;
    }
    if a == 0 {
        return;
    }
    let u = a as u32 * 255;
    let v = (255 - a as u32) * d[n] as u32;
    let al = u + v;
    for k in 0..n {
        d[k] = ((colour[k] as u32 * u + d[k] as u32 * v) / al) as u8;
    }
    d[n] = (al / 255) as u8;
}

#[inline]
fn over16(colour: &[u16], a: u16, d: &mut [u16], blend: Blend) {
    let n = d.len() - 1;
    if blend == Blend::Source || a == 0xFFFF || d[n] == 0 {
        if blend == Blend::Over && a == 0 {
            return;
        }
        d[..n].copy_from_slice(colour);
        d[n] = a;
        return;
    }
    if a == 0 {
        return;
    }
    let u = a as u64 * 0xFFFF;
    let v = (0xFFFF - a as u64) * d[n] as u64;
    let al = u + v;
    for k in 0..n {
        d[k] = ((colour[k] as u64 * u + d[k] as u64 * v) / al) as u16;
    }
    d[n] = (al / 0xFFFF) as u16;
}
