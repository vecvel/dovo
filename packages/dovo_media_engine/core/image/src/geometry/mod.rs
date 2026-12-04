//! Geometry: resizing, turning, mirroring, cropping, perspective and splitting into tiles.

pub mod orient;
pub mod resize;
pub mod split;
pub mod warp;

pub use orient::{crop, flip, orient, rotate};
pub use resize::{Filter, Resizer, resize};
pub use split::{Rect, grid, split};
pub use warp::{Edge, Homography, Sampling, perspective, rotate_by, rotation_map, warp};

#[cfg(test)]
mod conformance;
