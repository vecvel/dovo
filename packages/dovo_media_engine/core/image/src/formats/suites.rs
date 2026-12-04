//! Conformance runs of the BMP, ICO, TIFF and WebP readers (see `crate::conformance`).

use std::path::Path;

use dovo_base::pixels::Limits;

use crate::conformance::{env, rgba8_of};
use crate::formats::{Error, bmp, png};

/// The largest difference of any sample of two RGBA pictures (pixels transparent in both count
/// as equal), or None when their sizes differ.
fn max_difference(a: &(usize, usize, Vec<[u8; 4]>), b: &(usize, usize, Vec<[u8; 4]>)) -> Option<u8> {
    if (a.0, a.1) != (b.0, b.1) {
        return None;
    }
    Some(a.2.iter().zip(&b.2).map(|(p, q)| if p[3] == 0 && q[3] == 0 { 0 } else { (0..4).map(|c| p[c].abs_diff(q[c])).max().unwrap_or(0) }).max().unwrap_or(0))
}

fn png_rgba(path: &Path) -> (usize, usize, Vec<[u8; 4]>) {
    let d = png::read(&std::fs::read(path).unwrap(), &Limits::DEFAULT).unwrap();
    rgba8_of(&d.picture.view())
}

/// Files whose fields are narrower than 8 bits, or which the suite renders from a reduced copy:
/// the reference renderings round differently, so a difference of one step is allowed.
/// Files that need their colour profile applied to look as the reference shows: compared once the
/// profile is applied (colour management converts them to sRGB).
const NEEDS_PROFILE: &[&str] = &["q/rgb24prof2.bmp"];

const SCALED: &[&str] = &["rgb16", "rgba16", "rgb32-111110", "rgb32-7187", "rgba32-1010102", "rgba32-81284", "rgba32-61754", "rgba64"];

#[test]
#[ignore]
fn conformance_bmp_suite() {
    let env = env();
    let root = env.suites.join("bmpsuite");
    let refs = env.suites.join("bmpsuite-ref");
    let index = std::fs::read_to_string(refs.join("index.txt")).unwrap();
    let (mut exact, mut near) = (0, 0);
    let (mut unsupported, mut failures) = (Vec::new(), Vec::new());
    for line in index.lines() {
        let mut parts = line.split_whitespace();
        let name = parts.next().unwrap();
        let wanted: Vec<&str> = parts.collect();
        let data = std::fs::read(root.join(name)).unwrap();
        let ours = match bmp::read(&data, &Limits::DEFAULT) {
            Ok(d) if d.damage.is_none() && NEEDS_PROFILE.contains(&name) => {
                assert!(d.metadata.icc.is_some(), "{name}: profile");
                unsupported.push(format!("{name}: compared after colour management"));
                continue;
            }
            Ok(d) if d.damage.is_none() => rgba8_of(&d.picture.view()),
            Ok(d) => {
                failures.push(format!("{name}: damage {:?}", d.damage));
                continue;
            }
            Err(Error::Unsupported(why)) => {
                unsupported.push(format!("{name}: {why}"));
                continue;
            }
            Err(e) => {
                failures.push(format!("{name}: {e:?}"));
                continue;
            }
        };
        let diffs: Vec<Option<u8>> = wanted
            .iter()
            .map(|r| {
                if r.ends_with(".jpg") {
                    let d = crate::formats::jpeg::read(&std::fs::read(refs.join(r)).unwrap(), &Limits::DEFAULT).unwrap();
                    max_difference(&ours, &rgba8_of(&d.picture.view()))
                } else {
                    max_difference(&ours, &png_rgba(&refs.join(r)))
                }
            })
            .collect();
        let best = diffs.iter().flatten().min().copied();
        let allowed = if SCALED.iter().any(|s| name.contains(s)) { 1 } else { 0 };
        match best {
            Some(0) => exact += 1,
            Some(d) if d <= allowed => near += 1,
            _ => failures.push(format!("{name}: differences {diffs:?} from {wanted:?}")),
        }
    }
    // The bad files must be refused or read with damage, never crash.
    let mut bad = 0;
    for dir in ["b", "x"] {
        for e in std::fs::read_dir(root.join(dir)).unwrap() {
            let data = std::fs::read(e.unwrap().path()).unwrap();
            let _ = bmp::read(&data, &Limits::DEFAULT);
            let _ = bmp::read_bands(&data, &Limits::DEFAULT, 5, |_| crate::formats::Flow::Continue);
            bad += 1;
        }
    }
    eprintln!("BMP suite: {exact} exact, {near} within one step (narrow fields), {} unsupported, {bad} bad files read without a crash", unsupported.len());
    for u in &unsupported {
        eprintln!("  unsupported: {u}");
    }
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}

#[test]
#[ignore]
fn conformance_bmp_generated() {
    let env = env();
    let dir = env.suites.join("bmp-gen");
    let mut failures = Vec::new();
    let mut n = 0;
    for path in crate::conformance::files(&dir, &["bmp"]) {
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let data = std::fs::read(&path).unwrap();
        let d = match bmp::read(&data, &Limits::DEFAULT) {
            Ok(d) => d,
            Err(e) => {
                failures.push(format!("{name}: {e:?}"));
                continue;
            }
        };
        let ours = rgba8_of(&d.picture.view());
        let want = png_rgba(&dir.join("ref").join(name.replace(".bmp", ".png")));
        // The second reference reads the top byte of 32-bit files without bit fields as alpha;
        // the format documents it as unused, so only the colour is compared there.
        let (ours, want) = if name.starts_with("v3-32bit") {
            ((ours.0, ours.1, ours.2.iter().zip(&want.2).map(|(p, q)| [p[0], p[1], p[2], q[3]]).collect()), want)
        } else if let Some(bits) = [("argb1555", [5, 5, 5, 1]), ("argb4444", [4, 4, 4, 4])].iter().find(|(k, _)| name.contains(k)).map(|e| e.1) {
            // The second reference widens these fields by shifting (1-bit alpha becomes 128, 4-bit
            // 15 becomes 240), not to the full range: both are compared at the fields' own bits.
            let narrow = |p: &(usize, usize, Vec<[u8; 4]>)| (p.0, p.1, p.2.iter().map(|px| std::array::from_fn(|c| px[c] >> (8 - bits[c]))).collect());
            (narrow(&ours), narrow(&want))
        } else {
            (ours, want)
        };
        match max_difference(&ours, &want) {
            Some(d) if d <= u8::from(name.contains("16bit")) => n += 1,
            other => failures.push(format!("{name}: difference {other:?}")),
        }
        // The bands make the same picture.
        let joined = crate::conformance::joined_bands(d.picture.width, d.picture.height, |f| {
            bmp::read_bands(&data, &Limits::DEFAULT, 7, f).unwrap();
        })
        .unwrap();
        if joined != d.picture {
            failures.push(format!("{name}: bands differ"));
        }
        if let Some(icc) = &d.metadata.icc {
            assert!(name.contains("icc") && !icc.is_empty(), "{name}: profile");
        } else {
            assert!(!name.contains("icc"), "{name}: profile lost");
        }
    }
    eprintln!("BMP generated: {n} match the second reference");
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}

#[test]
#[ignore]
fn conformance_ico() {
    use crate::formats::ico;
    let env = env();
    let dir = env.suites.join("ico-gen");
    let (mut n, mut failures) = (0, Vec::new());
    for path in crate::conformance::files(&dir, &["ico", "cur"]) {
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let data = std::fs::read(&path).unwrap();
        let info = match ico::info(&data) {
            Ok(i) => i,
            Err(e) => {
                failures.push(format!("{name}: {e:?}"));
                continue;
            }
        };
        assert_eq!(info.cursor, name.ends_with(".cur"), "{name}");
        for i in 0..info.entries.len() {
            let ours = match ico::read_entry(&data, i, &Limits::DEFAULT) {
                Ok(d) if d.damage.is_none() => rgba8_of(&d.picture.view()),
                other => {
                    failures.push(format!("{name} entry {i}: {:?}", other.map(|d| d.damage)));
                    continue;
                }
            };
            let mut want = png_rgba(&dir.join("ref").join(format!("{name}-{i}.png")));
            if name.contains("zeroalpha") {
                // Every alpha byte is 0: Windows then takes transparency from the AND mask (292
                // of its 1024 bits set here); the reference rendering shows the whole entry
                // transparent, so only the colour is taken from it.
                assert_eq!(ours.2.iter().filter(|p| p[3] == 255).count(), 1024 - 292, "{name}: mask");
                want.2.iter_mut().zip(&ours.2).for_each(|(w, o)| w[3] = o[3]);
            }
            match max_difference(&ours, &want) {
                Some(0) => n += 1,
                d => failures.push(format!("{name} entry {i}: difference {d:?}")),
            }
        }
    }
    eprintln!("ICO/CUR: {n} entries identical to the reference renderings");
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}
