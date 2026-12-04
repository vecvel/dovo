//! Colour: transfer curves, colour spaces, ICC profiles and conversions between them, lookup
//! tables and looks.

pub mod lut;
pub mod profile;
pub mod spaces;
pub mod transfer;
pub mod transform;

pub use lut::{Cube, Grid};
pub use profile::{Intent, Profile};
pub use spaces::Space;
pub use transform::Transform;

#[cfg(test)]
mod conformance;
