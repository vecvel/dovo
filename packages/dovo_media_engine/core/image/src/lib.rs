//! Still pictures: telling formats apart, reading and writing them, and their metadata.
//!
//! Readers check every size a file gives against [`dovo_base::pixels::Limits`] before they
//! allocate, decode into the shared picture type ([`dovo_base::pixels::Picture`]) and hand rows
//! out in bands as they finish, so a later stage can work on a large picture a piece at a time.

pub mod formats;
mod kernels;
pub mod metadata;

#[cfg(test)]
mod conformance;
