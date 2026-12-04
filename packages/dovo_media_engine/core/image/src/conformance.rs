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
    let oracles = std::env::var_os("DOVO_IMAGE_ORACLES").map(PathBuf::from).expect("DOVO_IMAGE_ORACLES must name the folder of reference tools for this run");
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
    let mut out =
        format!("P7\nWIDTH {}\nHEIGHT {}\nDEPTH {depth}\nMAXVAL {}\nTUPLTYPE {tuple}\nENDHDR\n", p.width, p.height, p.format.max_value()).into_bytes();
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
    (p.width, p.height, crate::raster::rgba8(p).expect("a gray or RGB picture"))
}

/// A PAM file as the reference tools write it (8- or 16-bit, gray, gray + alpha, RGB, RGBA or
/// CMYK), or None when it isn't one.
pub fn read_pam(d: &[u8]) -> Option<Picture> {
    use dovo_base::pixels::{Format, Layout};
    let end = d.windows(7).position(|w| w == b"ENDHDR\n")? + 7;
    let head = std::str::from_utf8(&d[3..end - 7]).ok()?;
    let field = |k: &str| head.lines().find_map(|l| l.strip_prefix(k).map(|v| v.trim().to_string()));
    let (w, h): (usize, usize) = (field("WIDTH ")?.parse().ok()?, field("HEIGHT ")?.parse().ok()?);
    let depth: usize = field("DEPTH ")?.parse().ok()?;
    let max: u32 = field("MAXVAL ")?.parse().ok()?;
    let layout = match (depth, field("TUPLTYPE ").as_deref()) {
        (1, _) => Layout::Gray,
        (2, _) => Layout::GrayAlpha,
        (3, _) => Layout::Rgb,
        (4, Some("CMYK")) => Layout::Cmyk,
        (4, _) => Layout::Rgba,
        _ => return None,
    };
    let n = w * h * depth;
    if max <= 255 {
        Picture::from_u8(w, h, Format::new(layout, 8), d.get(end..end + n)?.to_vec())
    } else {
        let s = d.get(end..end + 2 * n)?;
        Picture::from_u16(w, h, Format::new(layout, 16), s.as_chunks::<2>().0.iter().map(|&b| u16::from_be_bytes(b)).collect())
    }
}

/// Runs a reference tool that prints its best time in milliseconds; its output file read as a
/// PAM.
pub fn run_timed(cmd: &mut Command, out: &Path) -> (Picture, f64) {
    let o = cmd.output().expect("run the reference tool");
    assert!(o.status.success(), "{cmd:?}: {}", String::from_utf8_lossy(&o.stderr));
    let ms = String::from_utf8_lossy(&o.stdout).trim().lines().last().and_then(|l| l.split_whitespace().last()?.parse().ok()).unwrap_or(f64::NAN);
    let p = read_pam(&std::fs::read(out).expect("reference output")).expect("a PAM");
    let _ = std::fs::remove_file(out);
    (p, ms)
}

/// Largest sample difference and PSNR (dB, on the samples' own scale) of two packed pictures of
/// the same size and layout.
pub fn compare(a: &Picture, b: &Picture) -> (u32, f64) {
    assert_eq!((a.width, a.height, a.format.layout), (b.width, b.height, b.format.layout), "same size");
    let samples = |p: &Picture| -> Vec<u32> {
        match &p.planes[0].data {
            dovo_base::pixels::PlaneData::U8(d) => d.iter().map(|&v| v as u32).collect(),
            dovo_base::pixels::PlaneData::U16(d) => d.iter().map(|&v| v as u32).collect(),
        }
    };
    let (x, y) = (samples(a), samples(b));
    let max = a.format.max_value().max(b.format.max_value()) as f64;
    let (mut worst, mut se) = (0, 0f64);
    for (&p, &q) in x.iter().zip(&y) {
        let d = p.abs_diff(q);
        worst = worst.max(d);
        se += (d as f64) * (d as f64);
    }
    let mse = se / x.len() as f64;
    (worst, if mse == 0.0 { f64::INFINITY } else { 10.0 * (max * max / mse).log10() })
}

/// Writes a picture as a PAM to a temporary file and gives its path.
pub fn temp_pam(p: &PictureRef<'_>, name: &str) -> PathBuf {
    let path = std::env::temp_dir().join(format!("dovo-{}-{name}.pam", std::process::id()));
    std::fs::write(&path, pam(p)).expect("write a temporary PAM");
    path
}

/// The same picture at 16 bits (each 8-bit sample times 257).
pub fn widen(p: &Picture) -> Picture {
    use dovo_base::pixels::Format;
    let d = p.plane_u8(0).expect("8-bit").rows().flatten().map(|&v| v as u16 * 257).collect();
    Picture::from_u16(p.width, p.height, Format { bits: 16, ..p.format }, d).expect("same size")
}

/// Two 12-frame 320 × 240 RGBA animations cut from Kodak pictures: "pan", a window moving 8
/// pixels a frame (every pixel changes), and "sprite", a block moving over a still background
/// with a transparent disc moving the other way.
pub fn animations(env: &Env) -> Vec<(&'static str, Vec<Picture>)> {
    use dovo_base::pixels::{Format, Layout};
    let read =
        |n: u32| crate::formats::png::read(&std::fs::read(env.suites.join(format!("kodak/kodim{n:02}.png"))).unwrap(), &Limits::DEFAULT).unwrap().picture;
    let (a, b) = (read(23), read(5));
    let (w, h) = (320, 240);
    // Pan: a window moving 8 pixels a frame over kodim23.
    let pan = (0..12)
        .map(|t| {
            let s = a.plane_u8(0).unwrap();
            let d = (0..h).flat_map(|y| (0..w).map(move |x| (x, y))).flat_map(|(x, y)| {
                let px = &s.row(100 + y)[(t * 8 + x) * 3..][..3];
                [px[0], px[1], px[2], 255]
            });
            Picture::from_u8(w, h, Format::new(Layout::Rgba, 8), d.collect()).unwrap()
        })
        .collect();
    // Sprite: a 48 × 48 block of kodim05 moving over a still kodim23, and a transparent disc
    // moving the other way.
    let sprite = (0..12)
        .map(|t| {
            let (s, k) = (a.plane_u8(0).unwrap(), b.plane_u8(0).unwrap());
            let (sx, sy) = (20 + t * 20, 40 + t * 10);
            let (cx, cy) = (280.0 - t as f64 * 18.0, 160.0);
            let d = (0..h).flat_map(|y| (0..w).map(move |x| (x, y))).flat_map(|(x, y)| {
                if ((x as f64 - cx).powi(2) + (y as f64 - cy).powi(2)).sqrt() < 30.0 {
                    return [0, 0, 0, 0];
                }
                let px = if (sx..sx + 48).contains(&x) && (sy..sy + 48).contains(&y) {
                    &k.row(200 + y - sy)[(300 + x - sx) * 3..][..3]
                } else {
                    &s.row(50 + y)[(200 + x) * 3..][..3]
                };
                [px[0], px[1], px[2], 255]
            });
            Picture::from_u8(w, h, Format::new(Layout::Rgba, 8), d.collect()).unwrap()
        })
        .collect();
    vec![("pan", pan), ("sprite", sprite)]
}
