//! Two-dimensional drawing for every part of the engine: the PDF renderer, the photo tools'
//! shapes, text and shadows, and later office documents all draw through this one crate.
//!
//! It follows ISO 32000-2's rendering model (§8 graphics, §11 transparency):
//! - [`path`]: paths of lines and Bézier curves, the shapes built from them, flattening;
//! - [`stroke`]: strokes turned into outlines (width, caps, joins, miter limit, dashes, hairlines);
//! - [`raster`]: filling by exact area coverage (nonzero and even-odd), a window at a time, and
//!   coverage masks; [`blur`]: blurred masks for shadows;
//! - [`paint`]: what colour each pixel gets: solid, gradients, pictures, and any other [`Shader`];
//! - [`blend`]: the 16 blend modes and the Porter-Duff operators;
//! - [`canvas`]: one band of a page in premultiplied RGBA f32, with clips, groups (isolated and
//!   knockout) and soft masks; whole pages drawn in bands on all cores ([`render_rgba8`]);
//! - [`scene`]: a page recorded once (transformed, flattened, stroked, its edges in fixed
//!   point), then drawn in bands on all cores, each band reading only what reaches it;
//! - [`picture`]: drawing onto the shared picture type (the photo tools' compositing);
//! - [`stages`]: time per drawing stage for the speed bench (`stage-times` feature);
//!   `script` (feature `script`): scenes as text for the oracle and the bench (`tool/draw`).
//!
//! Glyph outlines arrive through [`dovo_base::outline::OutlineSink`], which [`Path`] implements.

pub mod blend;
pub mod blur;
pub mod canvas;
pub mod geom;
mod kernels;
pub mod paint;
pub mod path;
pub mod picture;
pub mod raster;
pub mod scene;
#[cfg(feature = "script")]
pub mod script;
pub mod stages;
pub mod stroke;

pub use blend::{Blend, Operator};
pub use canvas::{Canvas, Group, MaskKind, SoftMask, Style, render_rgba8};
pub use geom::{Point, Transform};
pub use paint::{ColorRamp, ImageShader, LinearGradient, RadialGradient, Sampler, Shader, Solid};
pub use path::Path;
pub use picture::{Colour, Paint, composite, drop_shadow, fill_mask};
pub use raster::{FillRule, Mask};
pub use scene::{Look, MaskId, Scene};
pub use stroke::{Cap, Dash, Join, Stroke};

use dovo_base::pixels::PictureError;

/// Why drawing couldn't run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The picture's layout or depth isn't one drawing takes.
    Layout(&'static str),
    /// A parameter outside what drawing accepts.
    Invalid(&'static str),
    /// The result would be larger than the limits allow.
    TooLarge(PictureError),
}

impl From<PictureError> for Error {
    fn from(e: PictureError) -> Error {
        Error::TooLarge(e)
    }
}
