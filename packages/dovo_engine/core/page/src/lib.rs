//! Dovo's page model: one format-neutral description of a page that every part reads (the
//! renderer, text copy, search and selection, the inspectors, redaction and the editor), so none
//! of them is written twice. A format's interpreter fills it through a [`Sink`]; the model holds
//! no type of any format: resources and sources are opaque ids the format's reader resolves.
//!
//! - [`model`]: the page, one arena of flat arrays;
//! - [`sink`]: what an interpreter calls, and what each sink wants from it;
//! - [`builder`]: the sink that stores a page;
//! - [`text`]: the sink that keeps only text.

pub mod builder;
pub mod model;
pub mod sink;
pub mod text;

pub use builder::ModelBuilder;
pub use model::{How, Item, ItemKind, Matrix, Page, Problem, ProblemKind, Source, SourceKind, SourceStream};
pub use sink::{Sink, Wants};
pub use text::{PageText, TextGlyph, TextSink};
