//! Blu-ray and DVD disc readers (folders and UDF disc images).

pub mod bluray;
pub mod bluray_files;
pub mod dvd;
pub mod fs;
pub mod udf;

use std::path::Path;

use crate::io::Source;
use crate::media::Reader;

use bluray::{BluRayDisc, BluRayPlaylistReader};
use dvd::DvdDiscReader;
use fs::{DiscError, DiscKind, DiscLocation};

pub fn is_candidate(path: &Path) -> bool {
    let ext = path.extension().and_then(|s| s.to_str()).map(|s| s.to_ascii_lowercase()).unwrap_or_default();
    if matches!(ext.as_str(), "iso" | "bdmv" | "ifo") {
        return true;
    }
    path.is_dir()
}

pub fn open_location(location: &DiscLocation) -> Result<Box<dyn Reader>, DiscError> {
    match location.kind {
        DiscKind::BluRay => {
            let disc = BluRayDisc::open(location)?;
            let reader = BluRayPlaylistReader::open(disc, None)?;
            Ok(Box::new(reader))
        }
        DiscKind::Dvd => {
            let reader = DvdDiscReader::open(location)?;
            Ok(Box::new(reader))
        }
    }
}

pub fn open_path(path: &Path) -> Result<Box<dyn Reader>, DiscError> {
    let location = DiscLocation::find_path(path).ok_or(DiscError::NoTitle)?;
    open_location(&location)
}

pub fn open_iso(source: Source, key: String) -> Result<Box<dyn Reader>, DiscError> {
    let location = DiscLocation::find_iso(source, key).ok_or(DiscError::NoTitle)?;
    open_location(&location)
}
