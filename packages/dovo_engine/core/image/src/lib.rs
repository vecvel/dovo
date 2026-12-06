//! Still pictures: telling formats apart, reading and writing them, their metadata, and the
//! operations on them.
//!
//! Readers check every size a file gives against [`dovo_base::pixels::Limits`] before they
//! allocate, decode into the shared picture type ([`dovo_base::pixels::Picture`]) and hand rows
//! out in bands as they finish, so a later stage can work on a large picture a piece at a time.

pub mod color;
pub mod formats;
pub mod geometry;
mod kernels;
pub mod metadata;
pub mod pipeline;
pub mod raster;
pub mod recipe;
pub mod subject;

#[cfg(test)]
mod conformance;
#[cfg(test)]
mod draw_conformance;
