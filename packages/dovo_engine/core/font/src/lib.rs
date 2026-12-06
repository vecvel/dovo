//! Dovo's font engine: one reader for every font a document can carry or a user can download,
//! written from the OpenType specification (ISO/IEC 14496-22), Adobe's CFF, CFF2 and Type 1
//! specifications and the AFM format.

pub mod catalog;
pub mod cff;
pub mod container;
pub mod encoding;
pub mod error;
pub mod font;
pub mod glyf;
pub mod glyph_names;
pub mod matching;
pub mod metrics;
pub mod parse;
pub mod sfnt;
pub mod shape;
pub mod std14;
pub mod subset;
pub mod tables;
pub mod type1;
pub mod var;
mod woff2;

pub use error::{Error, Result};
pub use font::Font;
pub use parse::Tag;
