//! What can go wrong reading a font.

use std::fmt;

/// A font, or the part of one asked for, could not be read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The data ends before a structure it declares.
    Truncated,
    /// A structure breaks its specification (named).
    Malformed(&'static str),
    /// A valid feature this reader doesn't handle (named).
    Unsupported(&'static str),
    /// A size, count or nesting depth past the reader's limits.
    Limit(&'static str),
    /// A glyph id past the font's glyph count.
    NoGlyph,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Truncated => write!(f, "font data truncated"),
            Error::Malformed(what) => write!(f, "malformed font: {what}"),
            Error::Unsupported(what) => write!(f, "unsupported font feature: {what}"),
            Error::Limit(what) => write!(f, "font past limits: {what}"),
            Error::NoGlyph => write!(f, "no such glyph"),
        }
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;
