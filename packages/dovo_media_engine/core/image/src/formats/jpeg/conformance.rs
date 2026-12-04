//! JPEG conformance runs (see `crate::conformance`): every file of the generated JPEG suite, its
//! truncated and corrupted copies and the EXIF orientation set against the reference decoder's
//! default output.

use dovo_base::pixels::Limits;

use super::{info, read, read_bands};
use crate::conformance::{env, files, first_difference, joined_bands, oracle_pam, pam};
use crate::formats::Error;
use crate::metadata::Orientation;

#[test]
#[ignore]
fn conformance_jpeg_suites() {
    let env = env();
    let mut paths = files(&env.suites.join("jpeg-gen"), &["jpg"]);
    paths.extend(files(&env.suites.join("exif-orientation"), &["jpg"]));
    paths.extend(files(&env.suites.join("jpeg-damaged"), &["jpg"]));
    let (mut identical, mut damaged, mut rejected) = (0, 0, 0);
    let mut unsupported = Vec::new();
    let mut plain_path = Vec::new();
    let mut failures = Vec::new();
    for path in &paths {
        let data = std::fs::read(path).unwrap();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let ours = read(&data, &Limits::DEFAULT);
        let want = oracle_pam(&env, "jpeg_dump", &[], path);
        match (ours, want) {
            (Err(Error::Unsupported(why)), _) => unsupported.push(format!("{name}: {why}")),
            (ours, None) => {
                // The reference rejects it: ours must fail or report damage, never pass it as good.
                if ours.as_ref().is_ok_and(|d| d.damage.is_none()) {
                    failures.push(format!("{name}: read without damage, the reference rejects it"));
                }
                rejected += 1;
            }
            (Err(e), Some(_)) => failures.push(format!("{name}: {e:?}, the reference reads it")),
            (Ok(d), Some(want)) => {
                let got = pam(&d.picture.view());
                if got != want {
                    // On corrupt data (valid in syntax or not) the reference's vector code can overflow where its plain C
                    // code (the defined arithmetic) doesn't; the picture must then match the latter.
                    let plain = oracle_pam(&env, "jpeg_dump_nosimd", &[], path);
                    if plain.as_ref() == Some(&got) {
                        plain_path.push(name);
                        continue;
                    }
                    failures.push(format!("{name}: {} (damage {:?})", first_difference(&got, &want), d.damage));
                    continue;
                }
                let (w, h) = (d.picture.width, d.picture.height);
                let joined = joined_bands(w, h, |f| {
                    read_bands(&data, &Limits::DEFAULT, 7, f).unwrap();
                })
                .unwrap();
                if pam(&joined.view()) != want {
                    failures.push(format!("{name}: bands differ from the whole picture"));
                    continue;
                }
                if d.damage.is_some() {
                    damaged += 1;
                } else {
                    identical += 1;
                }
            }
        }
    }
    eprintln!(
        "JPEG: {identical} identical, {damaged} identical with damage reported, {} identical to the reference's plain C path (its vector path overflows on their corrupt data), {rejected} rejected by the reference, {} unsupported here, {} files",
        plain_path.len(),
        unsupported.len(),
        paths.len()
    );
    for u in &unsupported {
        eprintln!("  unsupported: {u}");
    }
    for p in &plain_path {
        eprintln!("  plain C path: {p}");
    }
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}

#[test]
#[ignore]
fn conformance_jpeg_orientation() {
    let env = env();
    for path in files(&env.suites.join("exif-orientation"), &["jpg"]) {
        let stem = path.file_stem().unwrap().to_str().unwrap().to_owned();
        let n: u16 = stem.rsplit('_').next().unwrap().parse().unwrap();
        let i = info(&std::fs::read(&path).unwrap()).unwrap();
        let want = Orientation::from_exif(n).unwrap_or_default();
        assert_eq!(i.metadata.orientation, want, "{stem}");
    }
}
