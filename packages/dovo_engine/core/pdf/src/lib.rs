//! Dovo's PDF object layer, written from ISO 32000-2 (PDF 2.0, which covers 1.x) and its errata:
//! the lexer and parser, the cross-reference (tables, streams, hybrid files, update chains, object
//! streams and repair), stream filters, the standard security handler, the document model with
//! an edit overlay, page-tree operations, and the incremental and full writers. Every PDF tool
//! and the PDF editor sit on it.

pub mod cmap;
pub mod colour;
pub mod content;
pub mod crypt;
pub mod document;
pub mod error;
pub mod filter;
pub mod function;
pub mod import;
pub mod info;
pub mod lexer;
pub mod object;
pub mod pages;
pub mod parser;
pub mod text;
pub mod trees;
pub mod write;
pub mod xref;

pub use document::{Document, Limits};
pub use error::{Error, Result};
pub use import::Importer;
pub use info::{Date, EmbeddedFile, Info, OutlineItem};
pub use object::{Dict, Name, Object, Ref, Stream};
pub use pages::{BoxKind, Page, Rect};
pub use write::{Encryption, WriteOptions};
