//! Colour: transfer curves, colour spaces, ICC profiles and conversions between them, lookup
//! tables and looks, palettes and dithering.

pub mod lut;
pub mod profile;
pub mod quantize;
pub mod spaces;
pub mod transfer;
pub mod transform;

pub use lut::{Cube, Grid, Table};
pub use profile::{Intent, Profile};
pub use spaces::Space;
pub use transform::Transform;

#[cfg(test)]
mod conformance;
