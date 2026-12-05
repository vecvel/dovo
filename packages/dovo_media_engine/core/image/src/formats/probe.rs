//! What a picture file says about itself, read without decoding its pictures (at most a GIF's or
//! WebP's first frame, for the metadata those keep at the start): the format, size, frames and
//! the metadata.

use dovo_base::pixels::{Format, Limits};

use super::detect::{ImageFormat, SNIFF_BYTES, detect};
use super::{Error, Flow, bmp, gif, heif, ico, jpeg, png, tiff, webp};
use crate::metadata::Metadata;

/// A file, described.
#[derive(Clone, Debug)]
pub struct Probe {
    pub format: ImageFormat,
    /// The stored size of the main picture (before its orientation turns it), or of an
    /// animation's canvas.
    pub width: u32,
    pub height: u32,
    /// Pictures the file holds: an animation's frames, a TIFF's pages, an icon's sizes (1 for
    /// a still).
    pub frames: u32,
    /// Whether the frames are an animation.
    pub animated: bool,
    /// Times an animation plays after the first (0 forever), None when it plays once.
    pub loops: Option<u32>,
    /// An animation's length.
    pub duration_ms: u64,
    pub has_alpha: Option<bool>,
    /// Bits per sample, when the file says.
    pub bits: Option<u8>,
    /// The format the main picture is read into, when known without decoding it.
    pub pixels: Option<Format>,
    pub metadata: Metadata,
}

impl Probe {
    fn still(format: ImageFormat, width: u32, height: u32, metadata: Metadata) -> Probe {
        Probe { format, width, height, frames: 1, animated: false, loops: None, duration_ms: 0, has_alpha: None, bits: None, pixels: None, metadata }
    }
}

/// Describes the file `data` holds.
pub fn probe(data: &[u8]) -> Result<Probe, Error> {
    let format = detect(&data[..data.len().min(SNIFF_BYTES)]).ok_or(Error::Invalid("not a picture file"))?;
    // Only the first frame of a GIF or WebP is decoded, within small limits for the canvas.
    let limits = Limits::DEFAULT;
    Ok(match format {
        ImageFormat::Jpeg => {
            let i = jpeg::info(data)?;
            Probe { has_alpha: Some(false), bits: Some(i.precision), pixels: Some(i.format), ..Probe::still(format, i.width, i.height, i.metadata) }
        }
        ImageFormat::Png | ImageFormat::Apng => {
            let i = png::info(data)?;
            let mut p = Probe::still(format, i.header.width, i.header.height, i.metadata);
            p.has_alpha = Some(i.format.layout.has_alpha());
            p.bits = Some(i.format.bits);
            p.pixels = Some(i.format);
            if let Some(a) = i.animation {
                p.frames = a.frames;
                p.animated = true;
                p.loops = plays_to_loops(a.plays);
                p.duration_ms = png_duration(data, &limits);
            }
            p
        }
        ImageFormat::Gif => {
            let (info, _) = gif::read_frames(data, &limits, |_| Flow::Stop)?;
            let (frames, duration_ms) = gif_frames(data);
            Probe {
                frames: frames.max(1),
                animated: frames > 1,
                loops: info.loops.map(u32::from),
                duration_ms,
                has_alpha: Some(true),
                bits: Some(8),
                ..Probe::still(format, info.width as u32, info.height as u32, info.metadata)
            }
        }
        ImageFormat::WebP => {
            let (info, _) = webp::read_frames(data, &limits, |_| Flow::Stop)?;
            let (frames, duration_ms) = if info.animated { webp_frames(data) } else { (1, 0) };
            Probe {
                frames: frames.max(1),
                animated: info.animated,
                loops: if info.animated { plays_to_loops(info.loop_count as u32) } else { None },
                duration_ms,
                bits: Some(8),
                ..Probe::still(format, info.width, info.height, info.metadata)
            }
        }
        ImageFormat::Bmp => {
            let i = bmp::info(data)?;
            Probe { has_alpha: Some(i.format.layout.has_alpha()), bits: Some(i.format.bits), pixels: Some(i.format), ..Probe::still(format, i.width, i.height, i.metadata) }
        }
        ImageFormat::Tiff => {
            let i = tiff::info(data)?;
            let main = tiff::main_page(&i);
            let page = i.pages.get(main).ok_or(Error::Invalid("a file without pages"))?;
            let metadata = tiff::metadata(data, &i, page);
            let full = i.pages.iter().filter(|p| !p.reduced).count() as u32;
            let mut p = Probe::still(format, page.width, page.height, metadata);
            p.frames = full.max(1);
            if let Ok(f) = page.format {
                p.has_alpha = Some(f.layout.has_alpha());
                p.bits = Some(f.bits);
                p.pixels = Some(f);
            }
            p
        }
        ImageFormat::Ico => {
            let i = ico::info(data)?;
            let largest = i.entries.iter().max_by_key(|e| e.width as u64 * e.height as u64).ok_or(Error::Invalid("an icon without entries"))?;
            Probe { frames: i.entries.len() as u32, has_alpha: Some(true), ..Probe::still(format, largest.width, largest.height, Metadata::default()) }
        }
        ImageFormat::Heif | ImageFormat::Avif => {
            let i = heif::info(data)?;
            Probe::still(format, i.width, i.height, i.metadata)
        }
        _ => return Err(Error::Unsupported("format")),
    })
}

/// Repeats after the first play for a file's play count (0: forever).
fn plays_to_loops(plays: u32) -> Option<u32> {
    match plays {
        0 => Some(0),
        1 => None,
        n => Some(n - 1),
    }
}

/// An APNG's frames' total delay.
fn png_duration(data: &[u8], limits: &Limits) -> u64 {
    let mut total = 0u64;
    // Reading the controls means decoding the frames; files too large to read give 0.
    let _ = png::read_frames(data, limits, |f| {
        total += f.control.delay_ms() as u64;
        Flow::Continue
    });
    total
}

/// A GIF's image count and total delay, walking its blocks without decoding them.
fn gif_frames(d: &[u8]) -> (u32, u64) {
    let (mut frames, mut total) = (0u32, 0u64);
    let mut delay = 0u16;
    let Some(&flags) = d.get(10) else { return (0, 0) };
    let mut at = 13 + if flags & 0x80 != 0 { 3 * (2usize << (flags & 7)) } else { 0 };
    let skip_blocks = |mut at: usize| -> Option<usize> {
        loop {
            let n = *d.get(at)? as usize;
            at += 1 + n;
            if n == 0 {
                return Some(at);
            }
        }
    };
    while let Some(&kind) = d.get(at) {
        at += 1;
        match kind {
            0x21 => {
                let Some(&label) = d.get(at) else { break };
                if label == 0xF9 && d.get(at + 1) == Some(&4) {
                    delay = d.get(at + 3..at + 5).map_or(0, |b| u16::from_le_bytes([b[0], b[1]]));
                }
                let Some(next) = skip_blocks(at + 1) else { break };
                at = next;
            }
            0x2C => {
                let Some(&f) = d.get(at + 8) else { break };
                at += 9 + if f & 0x80 != 0 { 3 * (2usize << (f & 7)) } else { 0 };
                // The LZW minimum code size, then the data blocks.
                let Some(next) = skip_blocks(at + 1) else { break };
                at = next;
                frames += 1;
                total += delay as u64 * 10;
                delay = 0;
            }
            _ => break,
        }
    }
    (frames, total)
}

/// An animated WebP's frame count and total duration, from its ANMF chunk headers.
fn webp_frames(d: &[u8]) -> (u32, u64) {
    let (mut frames, mut total) = (0u32, 0u64);
    let mut at = 12;
    while let Some(head) = d.get(at..at + 8) {
        let size = u32::from_le_bytes([head[4], head[5], head[6], head[7]]) as usize;
        if &head[..4] == b"ANMF" {
            if let Some(b) = d.get(at + 8 + 12..at + 8 + 15) {
                total += (b[0] as u32 | (b[1] as u32) << 8 | (b[2] as u32) << 16) as u64;
            }
            frames += 1;
        }
        let Some(next) = at.checked_add(8 + size + (size & 1)) else { break };
        at = next;
    }
    (frames, total)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::formats::gif::{Options as GifOptions, Writer};
    use dovo_base::pixels::{Layout, Picture};

    #[test]
    fn describes_stills_and_animations_without_decoding_them() {
        let rgb = Picture::from_u8(40, 30, Format::new(Layout::Rgb, 8), (0..40 * 30 * 3).map(|i| (i * 7) as u8).collect()).unwrap();
        let jpeg = jpeg::write(&rgb.view(), &Metadata::default(), &Default::default()).unwrap();
        let p = probe(&jpeg).unwrap();
        assert_eq!((p.format, p.width, p.height, p.frames, p.animated, p.has_alpha), (ImageFormat::Jpeg, 40, 30, 1, false, Some(false)));
        let png = png::write(&rgb.view(), &Metadata::default(), &Default::default()).unwrap();
        assert_eq!(probe(&png).unwrap().format, ImageFormat::Png);
        let mut w = Writer::new(40, 30, GifOptions { loops: Some(2), ..Default::default() }, &Limits::DEFAULT).unwrap();
        for i in 0..3u8 {
            let p = Picture::from_u8(40, 30, Format::new(Layout::Rgb, 8), vec![i * 80; 40 * 30 * 3]).unwrap();
            w.add(&p.view(), 7).unwrap();
        }
        let gif = w.finish().unwrap();
        let p = probe(&gif).unwrap();
        assert_eq!((p.format, p.frames, p.animated, p.loops, p.duration_ms), (ImageFormat::Gif, 3, true, Some(2), 210));
        assert!(probe(b"nothing").is_err());
        for n in 0..gif.len() {
            let _ = probe(&gif[..n]);
        }
    }
}
