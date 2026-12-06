//! PNG and APNG: chunk structure, reading ([`read`], [`read_bands`], [`read_frames`]) and
//! writing ([`write`]).
//!
//! Pictures come out as the file's samples widened only as far as needed to stand alone: palette
//! pictures as RGB (RGBA with a transparency chunk), gray of 1, 2 or 4 bits scaled to 8, a
//! transparency colour turned into an alpha channel, 16-bit samples kept at 16 bits.

pub mod filter;
mod read;
mod write;

pub use read::{AnimationInfo, Blend, ColourInfo, Dispose, Frame, FrameControl, Info, info, read, read_bands, read_frames};
pub use write::{AnimationWriter, Effort, Encoder, Options, write};

/// The 8 bytes every PNG file starts with.
pub const SIGNATURE: &[u8; 8] = b"\x89PNG\r\n\x1a\n";

/// The colour type of IHDR.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ColourType {
    Gray = 0,
    Rgb = 2,
    Indexed = 3,
    GrayAlpha = 4,
    Rgba = 6,
}

impl ColourType {
    fn from_byte(b: u8) -> Option<ColourType> {
        Some(match b {
            0 => ColourType::Gray,
            2 => ColourType::Rgb,
            3 => ColourType::Indexed,
            4 => ColourType::GrayAlpha,
            6 => ColourType::Rgba,
            _ => return None,
        })
    }

    pub fn channels(self) -> usize {
        match self {
            ColourType::Gray | ColourType::Indexed => 1,
            ColourType::GrayAlpha => 2,
            ColourType::Rgb => 3,
            ColourType::Rgba => 4,
        }
    }
}

/// The picture's IHDR.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Header {
    pub width: u32,
    pub height: u32,
    /// Bits per sample (per palette index for indexed pictures).
    pub depth: u8,
    pub colour: ColourType,
    /// Adam7 interlaced.
    pub interlaced: bool,
}

impl Header {
    fn parse(d: &[u8]) -> Option<Header> {
        if d.len() != 13 {
            return None;
        }
        let width = u32::from_be_bytes([d[0], d[1], d[2], d[3]]);
        let height = u32::from_be_bytes([d[4], d[5], d[6], d[7]]);
        let colour = ColourType::from_byte(d[9])?;
        let depth = d[8];
        let depth_ok = match colour {
            ColourType::Gray => matches!(depth, 1 | 2 | 4 | 8 | 16),
            ColourType::Indexed => matches!(depth, 1 | 2 | 4 | 8),
            _ => matches!(depth, 8 | 16),
        };
        let ok = depth_ok && width > 0 && height > 0 && width <= i32::MAX as u32 && height <= i32::MAX as u32;
        (ok && d[10] == 0 && d[11] == 0 && d[12] <= 1).then_some(Header { width, height, depth, colour, interlaced: d[12] == 1 })
    }

    fn pixel_bits(&self) -> usize {
        self.colour.channels() * self.depth as usize
    }

    /// Bytes of one filtered row (without its filter byte) `width` pixels wide.
    fn row_bytes(&self, width: usize) -> usize {
        (width * self.pixel_bits()).div_ceil(8)
    }

    /// The byte distance filters predict across: one pixel, at least one byte.
    fn filter_bpp(&self) -> usize {
        (self.pixel_bits() / 8).max(1)
    }
}

/// Adam7 passes: first column, first row, column step, row step.
const ADAM7: [(usize, usize, usize, usize); 7] = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)];

/// Pixels of a pass along an edge of `len` that starts at `first` and steps by `step`.
fn pass_len(len: usize, first: usize, step: usize) -> usize {
    if len > first { (len - first).div_ceil(step) } else { 0 }
}

#[cfg(test)]
mod conformance;
