//! WebP reading (RFC 9649): lossy pictures (a VP8 key frame, with an optional alpha plane),
//! lossless pictures (VP8L), animations, and their ICC, EXIF and XMP chunks.
//!
//! A file is a RIFF container: a simple file holds one VP8 or VP8L chunk; an extended file starts
//! with a VP8X chunk (canvas size and feature flags), then optional chunks, then the picture
//! (ALPH + VP8, or VP8L), or for an animation ANIM (loop count, background colour) and one ANMF
//! chunk a frame. The container rules and the animation's compositing follow the format's
//! reference decoder, which the specification leaves to it in places: an animation's canvas
//! starts transparent (the background colour is only a hint), a frame is decoded over what the
//! previous frame left (after its disposal) and blended with straight alpha unless it covers the
//! canvas without needing to, and metadata chunks count only when their flags say so.
//!
//! Damaged files decode as far as they go: a file cut short gives what its complete chunks hold,
//! a damaged picture the rows decoded before the damage.

mod alpha;
mod lossless;
mod lossy;

use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef, PlaneRef, PlaneView};

use crate::formats::{Band, Decoded, Error, Flow, check_size};
use crate::metadata::Metadata;

/// Largest chunk payload a file can declare.
const MAX_CHUNK: u32 = u32::MAX - 9;
const FLAG_ANIMATION: u32 = 0x02;
const FLAG_XMP: u32 = 0x04;
const FLAG_EXIF: u32 = 0x08;
const FLAG_ALPHA: u32 = 0x10;
const FLAG_ICC: u32 = 0x20;
/// Frames read at most.
const MAX_FRAMES: usize = 1 << 16;

/// What a frame's area becomes before the next frame is drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dispose {
    Keep,
    /// Cleared to transparent.
    Background,
}

/// A frame's placement and timing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameInfo {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
    pub duration_ms: u32,
    pub dispose: Dispose,
    /// Blended over the canvas (else it replaces its rectangle).
    pub blend: bool,
}

/// The file's canvas and animation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Info {
    pub width: u32,
    pub height: u32,
    pub animated: bool,
    /// Times the animation plays; 0 forever.
    pub loop_count: u16,
    /// The background colour the file suggests (RGBA); the canvas starts transparent anyway.
    pub background: [u8; 4],
    pub metadata: Metadata,
}

/// The canvas after a frame was drawn.
#[derive(Clone, Debug)]
pub struct Frame<'a> {
    pub index: usize,
    pub info: FrameInfo,
    /// When the frame ends, from the start of the animation.
    pub end_ms: u64,
    pub canvas: PictureRef<'a>,
}

fn le16(d: &[u8], at: usize) -> u32 {
    u16::from_le_bytes([d[at], d[at + 1]]) as u32
}

fn le24(d: &[u8], at: usize) -> u32 {
    d[at] as u32 | (d[at + 1] as u32) << 8 | (d[at + 2] as u32) << 16
}

fn le32(d: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([d[at], d[at + 1], d[at + 2], d[at + 3]])
}

/// The RIFF header: the RIFF size, and the damage when the file is shorter than it says.
fn riff(d: &[u8]) -> Result<(u32, Option<Error>), Error> {
    if d.len() < 12 {
        return Err(Error::Truncated);
    }
    if &d[..4] != b"RIFF" || &d[8..12] != b"WEBP" {
        return Err(Error::Invalid("not a WebP file"));
    }
    let size = le32(d, 4);
    if !(12..=MAX_CHUNK).contains(&size) {
        return Err(Error::Invalid("RIFF size"));
    }
    Ok((size, (size as u64 > d.len() as u64 - 8).then_some(Error::Truncated)))
}

/// The VP8X chunk at 12: flags and canvas size.
struct Extended {
    flags: u32,
    width: u32,
    height: u32,
}

fn extended(d: &[u8]) -> Result<Option<Extended>, Error> {
    if d.len() < 20 {
        return Err(Error::Truncated);
    }
    if &d[12..16] != b"VP8X" {
        return Ok(None);
    }
    if le32(d, 16) != 10 {
        return Err(Error::Invalid("VP8X chunk size"));
    }
    if d.len() < 30 {
        return Err(Error::Truncated);
    }
    let (width, height) = (1 + le24(d, 24), 1 + le24(d, 27));
    if width as u64 * height as u64 >= 1 << 32 {
        return Err(Error::Invalid("canvas size"));
    }
    Ok(Some(Extended { flags: le32(d, 20), width, height }))
}

/// The coded picture of a still or a frame.
#[derive(Clone, Copy)]
struct Coded<'a> {
    /// The ALPH payload of a lossy picture.
    alpha: Option<&'a [u8]>,
    /// The VP8 or VP8L payload: to the end of the file for a still, to the end of the chunk
    /// (with its padding byte) for a frame.
    image: &'a [u8],
    lossless: bool,
    width: u32,
    height: u32,
}

/// Checks a VP8 or VP8L payload's header (`declared` is its chunk size) and gives its size and
/// the lossless stream's alpha hint.
fn bitstream(image: &[u8], declared: u32, lossless: bool) -> Result<(u32, u32, bool), Error> {
    if lossless {
        if image.len() < 5 {
            return Err(Error::Truncated);
        }
        let h = lossless::header(image).ok_or(Error::Invalid("lossless header"))?;
        Ok((h.width as u32, h.height as u32, h.alpha))
    } else {
        if image.len() < 10 {
            return Err(Error::Truncated);
        }
        let mut probe = [0u8; 10];
        probe.copy_from_slice(&image[..10]);
        let (w, h) = lossy::info(&probe, declared as usize).ok_or(Error::Invalid("lossy frame header"))?;
        Ok((w as u32, h as u32, false))
    }
}

/// A still picture's chunks, found as the reference decoder finds them.
struct Still<'a> {
    coded: Coded<'a>,
    /// RGBA (else RGB) output: the alpha flag (lossy) or the lossless stream's hint, or an ALPH
    /// chunk.
    has_alpha: bool,
    damage: Option<Error>,
}

fn still<'a>(d: &'a [u8], riff_size: u32, ext: Option<&Extended>, mut damage: Option<Error>) -> Result<Still<'a>, Error> {
    let mut at = 12;
    let mut alpha = None;
    if ext.is_some() {
        at = 30;
        let mut total: u64 = 22;
        loop {
            if d.len() - at < 8 {
                return Err(Error::Truncated);
            }
            let size = le32(d, at + 4);
            if size > MAX_CHUNK {
                return Err(Error::Invalid("chunk size"));
            }
            let disk = (8 + size as u64 + 1) & !1;
            total += disk;
            if total > riff_size as u64 {
                return Err(Error::Invalid("chunk past the RIFF size"));
            }
            let tag = &d[at..at + 4];
            if tag == b"VP8 " || tag == b"VP8L" {
                break;
            }
            if ((d.len() - at) as u64) < disk {
                return Err(Error::Truncated);
            }
            if tag == b"ALPH" {
                alpha = Some(&d[at + 8..at + 8 + size as usize]);
            }
            at += disk as usize;
        }
    }
    if d.len() - at < 8 {
        return Err(Error::Truncated);
    }
    let tag = &d[at..at + 4];
    let lossless = match tag {
        b"VP8 " => false,
        b"VP8L" => true,
        _ => return Err(Error::Invalid("no VP8 or VP8L chunk")),
    };
    let size = le32(d, at + 4);
    if size > riff_size - 12 {
        return Err(Error::Invalid("picture chunk past the RIFF size"));
    }
    let avail = d.len() - at - 8;
    if size as usize > avail {
        damage = Some(Error::Truncated);
    }
    // The decoders get everything from the chunk's payload to the end of the file, as the
    // reference's do: a chunk whose size is a little short still decodes.
    let image = &d[at + 8..];
    let (width, height, hint) = bitstream(image, size, lossless)?;
    if let Some(e) = ext
        && (e.width, e.height) != (width, height)
    {
        return Err(Error::Invalid("canvas and picture sizes differ"));
    }
    let flag = ext.is_some_and(|e| e.flags & FLAG_ALPHA != 0);
    let has_alpha = (if lossless { hint } else { flag }) || alpha.is_some();
    Ok(Still { coded: Coded { alpha, image, lossless, width, height }, has_alpha, damage })
}

/// The ICC, EXIF and XMP chunks of an extended file (the first of each whose flag is set).
fn metadata(d: &[u8], end: usize, flags: u32) -> Metadata {
    let mut m = Metadata::default();
    let mut at = 30;
    while at + 8 <= end {
        let size = le32(d, at + 4) as usize;
        let Some(payload) = d.get(at + 8..at + 8 + size) else { break };
        match &d[at..at + 4] {
            b"ICCP" if flags & FLAG_ICC != 0 && m.icc.is_none() => m.icc = Some(payload.to_vec()),
            b"EXIF" if flags & FLAG_EXIF != 0 && m.exif.is_none() => {
                let tiff = payload.strip_prefix(b"Exif\0\0").unwrap_or(payload);
                m = m.with_exif(tiff.to_vec());
            }
            b"XMP " if flags & FLAG_XMP != 0 && m.xmp.is_none() => m.xmp = Some(payload.to_vec()),
            _ => {}
        }
        at += 8 + size + (size & 1);
    }
    m
}

/// ARGB pixels (alpha highest) to RGB or RGBA samples.
fn argb_to_samples(argb: &[u32], out: &mut [u8], ch: usize) {
    if ch == 4 {
        for (o, &p) in out.as_chunks_mut::<4>().0.iter_mut().zip(argb) {
            *o = p.rotate_left(8).swap_bytes().to_le_bytes();
        }
    } else {
        for (o, &p) in out.as_chunks_mut::<3>().0.iter_mut().zip(argb) {
            let [_, r, g, b] = p.to_be_bytes();
            *o = [r, g, b];
        }
    }
}

/// Decodes a coded picture into `band` (8-bit RGB or RGBA, as wide as the picture) a band of
/// `band.height` rows at a time, top first, calling `f(y, band, rows)` after each until it says
/// stop; returns the damage. Rows a damaged picture doesn't reach are black (transparent in a
/// lossless picture, opaque in a lossy one with alpha).
fn decode_into(coded: &Coded<'_>, limits: &Limits, band: &mut Picture, mut f: impl FnMut(usize, &Picture, usize) -> Flow) -> Result<Option<Error>, Error> {
    let (w, h, rows) = (coded.width as usize, coded.height as usize, band.height);
    let ch = band.format.layout.channels();
    if coded.lossless {
        let (mut y0, mut filled, mut stopped) = (0, 0, false);
        let damage = lossless::decode(coded.image, limits.max_bytes, |y, argb| {
            argb_to_samples(argb, band.plane_u8_mut(0).expect("8-bit").row_mut(y - y0), ch);
            filled += 1;
            if filled < rows && y + 1 < h {
                return true;
            }
            stopped = f(y0, band, filled) == Flow::Stop;
            (y0, filled) = (y + 1, 0);
            !stopped
        })
        .err();
        while !stopped && y0 < h {
            let n = rows.min(h - y0);
            for r in filled..n {
                band.plane_u8_mut(0).expect("8-bit").row_mut(r).fill(0);
            }
            stopped = f(y0, band, n) == Flow::Stop;
            (y0, filled) = (y0 + n, 0);
        }
        return Ok(damage);
    }
    let (yuv, mut damage) = lossy::decode(coded.image)?;
    let mut alpha = None;
    if ch == 4 {
        let mut a = vec![255u8; w * h];
        if let Some(chunk) = coded.alpha
            && let Err(e) = alpha::decode(chunk, w, h, limits.max_bytes, &mut a)
        {
            damage = damage.or(Some(e));
        }
        alpha = Some(a);
    }
    for y0 in (0..h).step_by(rows) {
        let n = rows.min(h - y0);
        let mut plane = band.plane_u8_mut(0).expect("8-bit");
        let stride = plane.stride;
        yuv.to_rgb(y0, n, plane.data, stride, ch);
        if let Some(a) = &alpha {
            for r in 0..n {
                for (o, &v) in plane.row_mut(r).as_chunks_mut::<4>().0.iter_mut().zip(&a[(y0 + r) * w..]) {
                    o[3] = v;
                }
            }
        }
        if f(y0, band, n) == Flow::Stop {
            break;
        }
    }
    Ok(damage)
}

/// The 8-bit RGB or RGBA format a picture decodes to.
fn format(rgba: bool) -> Format {
    Format::new(if rgba { Layout::Rgba } else { Layout::Rgb }, 8)
}

/// Decodes a coded picture whole.
fn decode(coded: &Coded<'_>, rgba: bool, limits: &Limits) -> Result<(Picture, Option<Error>), Error> {
    let (w, h) = (coded.width as usize, coded.height as usize);
    let mut picture = Picture::new(w, h, format(rgba), limits)?;
    let damage = decode_into(coded, limits, &mut picture, |_, _, _| Flow::Continue)?;
    Ok((picture, damage))
}

/// Reads a still picture, or an animation's first frame on its canvas (RGBA).
pub fn read(data: &[u8], limits: &Limits) -> Result<Decoded, Error> {
    let (riff_size, damage) = riff(data)?;
    let ext = extended(data)?;
    if let Some(e) = &ext
        && e.flags & FLAG_ANIMATION != 0
    {
        let mut first = None;
        let (info, damage) = animation(data, riff_size, e, damage, limits, &mut |f| {
            first = Some(f.canvas.to_picture());
            Flow::Stop
        })?;
        let picture = first.ok_or(damage.unwrap_or(Error::Invalid("animation without frames")))?;
        return Ok(Decoded { picture, metadata: info.metadata, damage });
    }
    let s = still(data, riff_size, ext.as_ref(), damage)?;
    let (picture, damage) = decode(&s.coded, s.has_alpha, limits)?;
    let metadata = ext.map_or_else(Metadata::default, |e| metadata(data, data.len().min(riff_size as usize + 8), e.flags));
    Ok(Decoded { picture, metadata, damage: s.damage.or(damage) })
}

/// Every frame drawn on the canvas (RGBA), in order, until `f` says stop. A still is one frame
/// covering the canvas.
pub fn read_frames(data: &[u8], limits: &Limits, mut f: impl FnMut(Frame<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    let (riff_size, damage) = riff(data)?;
    let ext = extended(data)?;
    if let Some(e) = &ext
        && e.flags & FLAG_ANIMATION != 0
    {
        return animation(data, riff_size, e, damage, limits, &mut f);
    }
    let s = still(data, riff_size, ext.as_ref(), damage)?;
    let (picture, damage) = decode(&s.coded, true, limits)?;
    let metadata = ext.as_ref().map_or_else(Metadata::default, |e| metadata(data, data.len().min(riff_size as usize + 8), e.flags));
    let (width, height) = (s.coded.width, s.coded.height);
    let info = FrameInfo { x: 0, y: 0, width, height, duration_ms: 0, dispose: Dispose::Keep, blend: false };
    f(Frame { index: 0, info, end_ms: 0, canvas: picture.view() });
    Ok((Info { width, height, animated: false, loop_count: 0, background: [0; 4], metadata }, s.damage.or(damage)))
}

/// Decodes a still, or an animation's first frame on its canvas, in bands of `band_rows` rows,
/// top first, handing each to `f` until it says stop. A lossless picture is handed out as its rows
/// decode, a lossy one converted a band at a time from its decoded planes (an animation's frame
/// is drawn whole first).
pub fn read_bands(data: &[u8], limits: &Limits, band_rows: usize, mut f: impl FnMut(Band<'_>) -> Flow) -> Result<(Info, Option<Error>), Error> {
    let (riff_size, damage) = riff(data)?;
    let ext = extended(data)?;
    if let Some(e) = &ext
        && e.flags & FLAG_ANIMATION != 0
    {
        let mut first = None;
        let (info, damage) = animation(data, riff_size, e, damage, limits, &mut |f| {
            first = Some(f.canvas.to_picture());
            Flow::Stop
        })?;
        let picture = first.ok_or(damage.unwrap_or(Error::Invalid("animation without frames")))?;
        let (w, h) = (picture.width, picture.height);
        for y in (0..h).step_by(band_rows.clamp(1, h)) {
            let band = picture.tile(0, y, w, band_rows.clamp(1, h).min(h - y)).expect("band inside the picture");
            if f(Band { y, picture: band }) == Flow::Stop {
                break;
            }
        }
        return Ok((info, damage));
    }
    let s = still(data, riff_size, ext.as_ref(), damage)?;
    let (width, height) = (s.coded.width, s.coded.height);
    let (w, h) = (width as usize, height as usize);
    check_size(limits, w, h, format(s.has_alpha))?;
    let mut band = Picture::new(w, band_rows.clamp(1, h), format(s.has_alpha), limits)?;
    let damage = decode_into(&s.coded, limits, &mut band, |y, band, rows| f(Band { y, picture: band.tile(0, 0, w, rows).expect("band inside the picture") }))?;
    let metadata = ext.as_ref().map_or_else(Metadata::default, |e| metadata(data, data.len().min(riff_size as usize + 8), e.flags));
    Ok((Info { width, height, animated: false, loop_count: 0, background: [0; 4], metadata }, s.damage.or(damage)))
}

/// One ANMF chunk, as the reference demultiplexer reads it.
struct AnimFrame<'a> {
    info: FrameInfo,
    coded: Coded<'a>,
    has_alpha: bool,
    /// Offsets of the ALPH and picture chunks (the alpha must come first).
    alpha_at: usize,
    image_at: usize,
    /// The picture chunk is all there.
    complete: bool,
}

/// Why the chunk walk stopped early.
enum Stop {
    /// The file ends inside it.
    More,
    Invalid(&'static str),
}

/// Reads the picture chunks of a frame from `*at` (after the ANMF header): an optional ALPH,
/// then VP8 or VP8L; stops at any other chunk, which the walk then reads as a top-level chunk.
fn frame_chunks<'a>(
    d: &'a [u8],
    at: &mut usize,
    end: usize,
    riff_end: usize,
    min: usize,
    frame: &mut Option<AnimFrame<'a>>,
    info: FrameInfo,
) -> Result<(), Stop> {
    if end - *at < 8 || end - *at < min {
        return Err(Stop::More);
    }
    let mut alpha: Option<(usize, &'a [u8])> = None;
    let mut status = Ok(());
    loop {
        let start = *at;
        let tag = &d[start..start + 4];
        let size = le32(d, start + 4);
        if size > MAX_CHUNK {
            return Err(Stop::Invalid("chunk size"));
        }
        let padded = size as usize + (size as usize & 1);
        if padded > riff_end - (start + 8) {
            return Err(Stop::Invalid("chunk past the RIFF size"));
        }
        let avail = end - (start + 8);
        let take = padded.min(avail);
        if padded > avail {
            status = Err(Stop::More);
        }
        match tag {
            b"ALPH" if alpha.is_none() && frame.is_none() => {
                alpha = Some((start, &d[start + 8..start + 8 + (size as usize).min(avail)]));
                *at = start + 8 + take;
            }
            b"VP8 " | b"VP8L" if frame.is_none() => {
                let lossless = tag == b"VP8L";
                if lossless && alpha.is_some() {
                    return Err(Stop::Invalid("alpha chunk before a lossless frame"));
                }
                let image = &d[start + 8..start + 8 + take];
                let (width, height, hint) = match bitstream(image, size, lossless) {
                    Ok(v) => v,
                    Err(Error::Truncated) if status.is_err() => return Err(Stop::More),
                    Err(Error::Truncated) => return Err(Stop::Invalid("frame picture too short")),
                    Err(_) => return Err(Stop::Invalid("frame picture header")),
                };
                let (alpha_at, alpha_data) = alpha.map_or((0, None), |(a, p)| (a, Some(p)));
                *frame = Some(AnimFrame {
                    info: FrameInfo { width, height, ..info },
                    coded: Coded { alpha: alpha_data, image, lossless, width, height },
                    has_alpha: hint || alpha_data.is_some(),
                    alpha_at,
                    image_at: start,
                    complete: status.is_ok(),
                });
                *at = start + 8 + take;
            }
            _ => break,
        }
        if *at == riff_end {
            break;
        }
        if end - *at < 8 {
            status = Err(Stop::More);
        }
        if status.is_err() {
            break;
        }
    }
    if let (Some((a, _)), None) = (alpha, &frame) {
        // An ALPH chunk without a picture: the frame is there but has nothing to show.
        *frame = Some(AnimFrame {
            info,
            coded: Coded { alpha: None, image: &[], lossless: false, width: 0, height: 0 },
            has_alpha: true,
            alpha_at: a,
            image_at: 0,
            complete: status.is_ok(),
        });
    }
    status
}

/// The frames, loop count, background and metadata of an animation, checked as the reference
/// demultiplexer checks them.
struct Anim<'a> {
    frames: Vec<AnimFrame<'a>>,
    loop_count: u16,
    background: u32,
    metadata: Metadata,
    damage: Option<Error>,
}

fn demux<'a>(d: &'a [u8], riff_size: u32, flags: u32) -> Result<Anim<'a>, Error> {
    if d.len() < 20 {
        return Err(Error::Truncated);
    }
    let riff_end = riff_size as usize + 8;
    let end = d.len().min(riff_end);
    let partial = d.len() < riff_end;
    if flags & !(FLAG_ANIMATION | FLAG_XMP | FLAG_EXIF | FLAG_ALPHA | FLAG_ICC) != 0 {
        return Err(Error::Invalid("reserved VP8X flags"));
    }
    // VP8X (its size was checked) and then the chunks.
    let mut at = 30;
    let mut anim = Anim { frames: Vec::new(), loop_count: 1, background: 0xffffffff, metadata: Metadata::default(), damage: None };
    let mut seen_anim = false;
    let more = |anim: Anim<'a>| if partial { Ok(Anim { damage: Some(Error::Truncated), ..anim }) } else { Err(Error::Invalid("chunk past the end")) };
    if riff_end < at + 8 {
        return Err(Error::Invalid("RIFF size"));
    }
    if end < at + 8 {
        return more(anim);
    }
    loop {
        let start = at;
        let tag: [u8; 4] = d[start..start + 4].try_into().unwrap();
        let size = le32(d, start + 4);
        if size > MAX_CHUNK {
            return Err(Error::Invalid("chunk size"));
        }
        let padded = size as usize + (size as usize & 1);
        if padded > riff_end - (start + 8) {
            return Err(Error::Invalid("chunk past the RIFF size"));
        }
        let avail = end - (start + 8);
        at = start + 8;
        match &tag {
            b"VP8X" => return Err(Error::Invalid("second VP8X chunk")),
            b"ALPH" | b"VP8 " | b"VP8L" => return Err(Error::Invalid("picture outside a frame")),
            b"ANIM" => {
                if padded < 6 {
                    return Err(Error::Invalid("ANIM chunk size"));
                }
                if avail < padded {
                    return more(anim);
                }
                if !seen_anim {
                    seen_anim = true;
                    anim.background = le32(d, at);
                    anim.loop_count = le16(d, at + 4) as u16;
                }
                at += padded;
            }
            b"ANMF" => {
                if !seen_anim {
                    return Err(Error::Invalid("frame before the ANIM chunk"));
                }
                if padded < 16 {
                    return Err(Error::Invalid("ANMF chunk size"));
                }
                if avail < 16 {
                    return more(anim);
                }
                let bits = d[at + 15];
                let info = FrameInfo {
                    x: 2 * le24(d, at),
                    y: 2 * le24(d, at + 3),
                    width: 1 + le24(d, at + 6),
                    height: 1 + le24(d, at + 9),
                    duration_ms: le24(d, at + 12),
                    dispose: if bits & 1 != 0 { Dispose::Background } else { Dispose::Keep },
                    blend: bits & 2 == 0,
                };
                if info.width as u64 * info.height as u64 >= 1 << 32 {
                    return Err(Error::Invalid("frame size"));
                }
                at += 16;
                let payload = padded - 16;
                let begin = at;
                let mut frame = None;
                let status = frame_chunks(d, &mut at, end, riff_end, payload, &mut frame, info);
                if let Err(Stop::Invalid(why)) = status {
                    return Err(Error::Invalid(why));
                }
                if at - begin > payload {
                    return Err(Error::Invalid("frame chunks past the ANMF chunk"));
                }
                if let Some(frame) = frame {
                    if anim.frames.last().is_some_and(|f| !f.complete) {
                        return Err(Error::Invalid("frame after an incomplete one"));
                    }
                    if anim.frames.len() == MAX_FRAMES {
                        return Err(Error::Unsupported("more than 65536 frames"));
                    }
                    anim.frames.push(frame);
                }
                if status.is_err() {
                    return more(anim);
                }
            }
            _ => {
                if padded > avail {
                    return more(anim);
                }
                let payload = &d[at..at + size as usize];
                match &tag {
                    b"ICCP" if flags & FLAG_ICC != 0 && anim.metadata.icc.is_none() => anim.metadata.icc = Some(payload.to_vec()),
                    b"EXIF" if flags & FLAG_EXIF != 0 && anim.metadata.exif.is_none() => {
                        let tiff = payload.strip_prefix(b"Exif\0\0").unwrap_or(payload);
                        anim.metadata = std::mem::take(&mut anim.metadata).with_exif(tiff.to_vec());
                    }
                    b"XMP " if flags & FLAG_XMP != 0 && anim.metadata.xmp.is_none() => anim.metadata.xmp = Some(payload.to_vec()),
                    _ => {}
                }
                at += padded;
            }
        }
        if at == riff_end {
            break;
        }
        if end - at < 8 {
            return more(anim);
        }
    }
    Ok(anim)
}

/// Checks the frames as the reference does before it shows any: each holds a picture (after its
/// alpha) inside the canvas.
fn check_frames(anim: &Anim<'_>, width: u32, height: u32) -> Result<(), Error> {
    if anim.damage.is_none() && anim.frames.is_empty() {
        return Err(Error::Invalid("animation without frames"));
    }
    for f in &anim.frames {
        if f.coded.image.is_empty() && f.image_at == 0 {
            return Err(Error::Invalid("frame without a picture"));
        }
        if f.coded.alpha.is_some() && f.alpha_at > f.image_at {
            return Err(Error::Invalid("alpha after the picture"));
        }
        let i = &f.info;
        if i.x as u64 + i.width as u64 > width as u64 || i.y as u64 + i.height as u64 > height as u64 {
            return Err(Error::Invalid("frame outside the canvas"));
        }
    }
    Ok(())
}

/// A straight-alpha "over": `src` over `dst`, both RGBA, in the reference's fixed point.
#[inline]
fn blend(src: [u8; 4], dst: [u8; 4]) -> [u8; 4] {
    let sa = src[3] as u32;
    if sa == 0 {
        return dst;
    }
    let dst_factor = (dst[3] as u32 * (256 - sa)) >> 8;
    let a = sa + dst_factor;
    let scale = (1u32 << 24) / a;
    let c = |i: usize| (((src[i] as u32 * sa + dst[i] as u32 * dst_factor) * scale) >> 24) as u8;
    [c(0), c(1), c(2), a as u8]
}

/// Blends canvas pixels `x0 .. x1` of row `y` that aren't opaque over the previous canvas.
fn blend_span(canvas: &mut [u8], prev: &[u8], stride: usize, y: usize, x0: usize, x1: usize) {
    let row = &mut canvas[y * stride + x0 * 4..y * stride + x1 * 4];
    let under = &prev[y * stride + x0 * 4..y * stride + x1 * 4];
    for (p, u) in row.as_chunks_mut::<4>().0.iter_mut().zip(under.as_chunks::<4>().0) {
        if p[3] != 255 {
            *p = blend(*p, *u);
        }
    }
}

fn animation(
    d: &[u8],
    riff_size: u32,
    ext: &Extended,
    damage: Option<Error>,
    limits: &Limits,
    f: &mut dyn FnMut(Frame<'_>) -> Flow,
) -> Result<(Info, Option<Error>), Error> {
    let anim = demux(d, riff_size, ext.flags)?;
    let (w, h) = (ext.width, ext.height);
    check_frames(&anim, w, h)?;
    let format = Format::new(Layout::Rgba, 8);
    check_size(limits, w as usize, h as usize, format)?;
    let bg = anim.background;
    let info = Info {
        width: w,
        height: h,
        animated: true,
        loop_count: anim.loop_count,
        background: [(bg >> 16) as u8, (bg >> 8) as u8, bg as u8, (bg >> 24) as u8],
        metadata: anim.metadata,
    };
    let mut damage = damage.or(anim.damage);
    let (cw, ch) = (w as usize, h as usize);
    let stride = cw * 4;
    let mut canvas = vec![0u8; stride * ch];
    let mut prev = vec![0u8; stride * ch];
    let mut end_ms = 0u64;
    // The previous frame and whether it was a key frame.
    let mut prev_frame: Option<(FrameInfo, bool)> = None;
    let full = |i: &FrameInfo| i.width == w && i.height == h;
    for (index, frame) in anim.frames.iter().enumerate() {
        let i = frame.info;
        end_ms += i.duration_ms as u64;
        let key = match prev_frame {
            None => true,
            Some(_) if (!frame.has_alpha || !i.blend) && full(&i) => true,
            Some((p, p_key)) => p.dispose == Dispose::Background && (full(&p) || p_key),
        };
        // Start from transparent (a key frame) or the previous canvas after its disposal.
        if key {
            canvas.fill(0);
        } else {
            canvas.copy_from_slice(&prev);
        }
        let (x0, y0, fw, fh) = (i.x as usize, i.y as usize, i.width as usize, i.height as usize);
        let decoded = if frame.complete { decode(&frame.coded, true, limits) } else { Err(Error::Truncated) };
        let failed = match decoded {
            Ok((picture, frame_damage)) => {
                for (y, src) in picture.plane_u8(0).expect("8-bit").rows().enumerate() {
                    canvas[(y0 + y) * stride + x0 * 4..(y0 + y) * stride + (x0 + fw) * 4].copy_from_slice(src);
                }
                damage = damage.or(frame_damage);
                frame_damage.is_some()
            }
            Err(e) => {
                damage = damage.or(Some(e));
                true
            }
        };
        if let Some((p, _)) = prev_frame.filter(|_| i.blend && !key) {
            for y in y0..y0 + fh {
                let (px0, px1, py0, py1) = (p.x as usize, (p.x + p.width) as usize, p.y as usize, (p.y + p.height) as usize);
                if p.dispose == Dispose::Keep || y < py0 || y >= py1 || x0 >= px1 || x0 + fw <= px0 {
                    blend_span(&mut canvas, &prev, stride, y, x0, x0 + fw);
                    continue;
                }
                // Inside the previous frame's cleared rectangle the canvas was transparent, which
                // a blend leaves as is: blend only the parts outside it.
                if x0 < px0 {
                    blend_span(&mut canvas, &prev, stride, y, x0, px0);
                }
                if x0 + fw > px1 {
                    blend_span(&mut canvas, &prev, stride, y, px1, x0 + fw);
                }
            }
        }
        let view = PictureRef { width: cw, height: ch, format, planes: vec![PlaneView::U8(PlaneRef::new(&canvas, stride, stride, ch).expect("canvas rows"))] };
        if f(Frame { index, info: i, end_ms, canvas: view }) == Flow::Stop || failed {
            break;
        }
        // The next frame starts from this canvas, with this frame's rectangle cleared if it says so.
        prev.copy_from_slice(&canvas);
        if i.dispose == Dispose::Background {
            for y in y0..y0 + fh {
                prev[y * stride + x0 * 4..y * stride + (x0 + fw) * 4].fill(0);
            }
        }
        prev_frame = Some((i, key));
    }
    Ok((info, damage))
}

#[cfg(test)]
mod conformance;
