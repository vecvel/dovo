//! Conformance runs: every picture of the image test suites in the test-media folder, decoded by
//! our readers and compared sample for sample with the reference decoders' output.
//!
//! The runs are `#[ignore]`d because they need the media and the reference tools (built from
//! their official sources as oracles; see the README in the media folder's `image/`):
//!
//!     DOVO_TEST_MEDIA=~/Desktop/vecvel/dovo-test-media \
//!     DOVO_IMAGE_ORACLES=~/Desktop/vecvel/dovo-test-media/image/tools \
//!         cargo test --release -p dovo_image -- --ignored conformance
//!
//! A run started without them fails, it never passes silently.

use std::path::{Path, PathBuf};
use std::process::Command;

use dovo_base::pixels::{Limits, Picture, PictureRef};

use crate::formats::Flow;

pub struct Env {
    pub suites: PathBuf,
    pub oracles: PathBuf,
}

pub fn env() -> Env {
    let media = std::env::var_os("DOVO_TEST_MEDIA").map(PathBuf::from).expect("DOVO_TEST_MEDIA must name the test-media folder for this run");
    let oracles = std::env::var_os("DOVO_IMAGE_ORACLES")
        .map(PathBuf::from)
        .expect("DOVO_IMAGE_ORACLES must name the folder of reference tools for this run");
    let suites = media.join("image/suites");
    assert!(suites.is_dir(), "{} is not a folder", suites.display());
    assert!(oracles.is_dir(), "DOVO_IMAGE_ORACLES {} is not a folder", oracles.display());
    Env { suites, oracles }
}

/// Files of a suite folder with one of `exts`, sorted.
pub fn files(dir: &Path, exts: &[&str]) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(dir)
        .unwrap_or_else(|_| panic!("read {}", dir.display()))
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().and_then(|e| e.to_str()).is_some_and(|e| exts.contains(&e.to_ascii_lowercase().as_str())))
        .collect();
    v.sort();
    assert!(!v.is_empty(), "no test files in {}", dir.display());
    v
}

/// A reference tool's PAM output for `path` (None when the reference rejects the file).
pub fn oracle_pam(env: &Env, tool: &str, args: &[&str], path: &Path) -> Option<Vec<u8>> {
    let out = std::env::temp_dir().join(format!("dovo-oracle-{}-{}.pam", std::process::id(), path.file_name()?.to_str()?));
    let status = Command::new(env.oracles.join(tool)).args(args).arg(path).arg(&out).status().expect("run the reference tool");
    let pam = status.success().then(|| std::fs::read(&out).expect("read the reference output"));
    let _ = std::fs::remove_file(&out);
    pam
}

/// The picture as the reference tools write it: a PAM header and samples (16-bit big-endian).
pub fn pam(p: &PictureRef<'_>) -> Vec<u8> {
    use dovo_base::pixels::Layout;
    let (depth, tuple) = match p.format.layout {
        Layout::Gray => (1, "GRAYSCALE"),
        Layout::GrayAlpha => (2, "GRAYSCALE_ALPHA"),
        Layout::Rgb => (3, "RGB"),
        Layout::Rgba => (4, "RGB_ALPHA"),
        Layout::Cmyk => (4, "CMYK"),
        other => panic!("no PAM for {other:?}"),
    };
    let mut out = format!("P7\nWIDTH {}\nHEIGHT {}\nDEPTH {depth}\nMAXVAL {}\nTUPLTYPE {tuple}\nENDHDR\n", p.width, p.height, p.format.max_value()).into_bytes();
    if let Some(plane) = p.plane_u8(0) {
        plane.rows().for_each(|r| out.extend_from_slice(r));
    } else if let Some(plane) = p.plane_u16(0) {
        plane.rows().for_each(|r| out.extend(r.iter().flat_map(|v| v.to_be_bytes())));
    }
    out
}

/// The first differing sample of two PAM files, for the failure message.
pub fn first_difference(a: &[u8], b: &[u8]) -> String {
    let at = a.iter().zip(b).position(|(x, y)| x != y).unwrap_or(a.len().min(b.len()));
    format!("{} vs {} bytes, first difference at byte {at}", a.len(), b.len())
}

/// Bands of a reader put back together.
pub fn joined_bands(width: usize, height: usize, read: impl FnOnce(&mut dyn FnMut(crate::formats::Band<'_>) -> Flow)) -> Option<Picture> {
    let mut whole: Option<Picture> = None;
    let mut next_y = 0;
    read(&mut |band| {
        assert_eq!(band.y, next_y, "bands in order");
        let w = whole.get_or_insert_with(|| Picture::new(width, height, band.picture.format, &Limits::DEFAULT).expect("picture"));
        let ch = band.picture.format.layout.channels();
        if let (Some(src), Some(mut dst)) = (band.picture.plane_u8(0), w.plane_u8_mut(0)) {
            for r in 0..band.picture.height {
                dst.row_mut(band.y + r)[..width * ch].copy_from_slice(&src.row(r)[..width * ch]);
            }
        } else if let (Some(src), Some(mut dst)) = (band.picture.plane_u16(0), w.plane_u16_mut(0)) {
            for r in 0..band.picture.height {
                dst.row_mut(band.y + r)[..width * ch].copy_from_slice(&src.row(r)[..width * ch]);
            }
        }
        next_y = band.y + band.picture.height;
        Flow::Continue
    });
    whole
}

/// A picture as 8-bit straight RGBA pixels, with its size.
pub fn rgba8_of(p: &PictureRef<'_>) -> (usize, usize, Vec<[u8; 4]>) {
    (p.width, p.height, crate::formats::bmp::rgba8(p).expect("a gray or RGB picture"))
}
