//! What can go wrong reading or writing a PDF.

use std::fmt;

/// A document, or the part of one asked for, could not be read or written.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The data isn't a PDF file (no header, no objects).
    NotPdf,
    /// Syntax that breaks the specification where no repair applies (named).
    Malformed(&'static str),
    /// A valid feature this reader doesn't handle (named).
    Unsupported(&'static str),
    /// A size, count or nesting depth past the reader's limits (named).
    Limit(&'static str),
    /// The document is encrypted and the password given doesn't open it.
    Password,
    /// The operation needs a full rewrite (it changes the encryption, or there is no original
    /// file to append to).
    NeedsFullRewrite,
    /// The operation's arguments don't fit the document (a page index past the end, a cycle).
    Invalid(&'static str),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::NotPdf => write!(f, "not a PDF file"),
            Error::Malformed(what) => write!(f, "malformed PDF: {what}"),
            Error::Unsupported(what) => write!(f, "unsupported PDF feature: {what}"),
            Error::Limit(what) => write!(f, "PDF past limits: {what}"),
            Error::Password => write!(f, "wrong password"),
            Error::NeedsFullRewrite => write!(f, "this change needs a full rewrite"),
            Error::Invalid(what) => write!(f, "invalid operation: {what}"),
        }
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;
