//! WebP conformance runs (see `crate::conformance`): the format's test files and the generated
//! and damaged suites against the reference library: every still (whole and in bands) and every
//! composited animation frame sample for sample, the end times of frames, and the Y'CbCr planes
//! and alpha of lossy stills before conversion.

use std::path::Path;
use std::process::Command;

use dovo_base::pixels::Limits;

use super::{Flow, lossy, read, read_bands, read_frames};
use crate::conformance::{Env, env, files, first_difference, pam};

/// The reference's output for a file: the PAM bytes (frames concatenated) and the frames' end
/// times, or None when it rejects the file.
fn reference(env: &Env, path: &Path) -> Option<(Vec<u8>, Vec<u64>)> {
    let out = std::env::temp_dir().join(format!("dovo-webp-{}-{}.pam", std::process::id(), path.file_name()?.to_str()?));
    let txt = out.with_extension("pam.txt");
    let ok = Command::new(env.oracles.join("webp_tool")).arg("decode").arg(path).arg(&out).status().expect("run webp_tool").success();
    let result = ok.then(|| {
        let times = std::fs::read_to_string(&txt).map(|t| t.lines().map(|l| l.trim().parse().unwrap()).collect()).unwrap_or_default();
        (std::fs::read(&out).unwrap(), times)
    });
    let _ = std::fs::remove_file(&out);
    let _ = std::fs::remove_file(&txt);
    result
}

/// The reference's Y'CbCr planes (and alpha) of a lossy still.
fn reference_yuv(env: &Env, path: &Path) -> Option<Vec<u8>> {
    let out = std::env::temp_dir().join(format!("dovo-webp-{}-{}.yuv", std::process::id(), path.file_name()?.to_str()?));
    let ok = Command::new(env.oracles.join("webp_tool")).arg("yuv").arg(path).arg(&out).output().expect("run webp_tool").status.success();
    let r = ok.then(|| std::fs::read(&out).unwrap());
    let _ = std::fs::remove_file(&out);
    r
}

/// Our planes of a lossy still, as the reference tool writes them.
fn our_yuv(data: &[u8]) -> Option<Vec<u8>> {
    let (riff_size, _) = super::riff(data).ok()?;
    let ext = super::extended(data).ok()?;
    let s = super::still(data, riff_size, ext.as_ref(), None).ok()?;
    if s.coded.lossless {
        return None;
    }
    let (yuv, damage) = lossy::decode(s.coded.image).ok()?;
    if damage.is_some() {
        return None;
    }
    let mut out = Vec::new();
    for r in 0..yuv.height {
        out.extend_from_slice(&yuv.y[r * yuv.y_stride..r * yuv.y_stride + yuv.width]);
    }
    let (cw, ch) = (yuv.width.div_ceil(2), yuv.height.div_ceil(2));
    for plane in [&yuv.u, &yuv.v] {
        for r in 0..ch {
            out.extend_from_slice(&plane[r * yuv.c_stride..r * yuv.c_stride + cw]);
        }
    }
    if s.has_alpha {
        let mut a = vec![255u8; yuv.width * yuv.height];
        if let Some(chunk) = s.coded.alpha {
            super::alpha::decode(chunk, yuv.width, yuv.height, Limits::DEFAULT.max_bytes, &mut a).ok()?;
        }
        out.extend_from_slice(&a);
    }
    Some(out)
}

#[test]
#[ignore]
fn conformance_webp() {
    let env = env();
    let mut paths = files(&env.suites.join("webp-testdata"), &["webp"]);
    paths.extend(files(&env.suites.join("webp-gen"), &["webp"]));
    paths.extend(files(&env.suites.join("webp-damaged"), &["webp"]));
    let (mut stills, mut frames, mut animations, mut rejected, mut yuv_checked) = (0, 0, 0, 0, 0);
    let mut failures = Vec::new();
    for path in &paths {
        let data = std::fs::read(path).unwrap();
        let name = format!("{}/{}", path.parent().unwrap().file_name().unwrap().to_string_lossy(), path.file_name().unwrap().to_string_lossy());
        let animated = super::extended(&data).ok().flatten().is_some_and(|e| e.flags & super::FLAG_ANIMATION != 0);
        let Some((want, times)) = reference(&env, path) else {
            // The reference rejects it: ours must fail or report damage, never pass it as good.
            let ours =
                if animated { read_frames(&data, &Limits::DEFAULT, |_| Flow::Continue).map(|r| r.1) } else { read(&data, &Limits::DEFAULT).map(|d| d.damage) };
            if let Ok(None) = ours {
                failures.push(format!("{name}: read without damage, the reference rejects it"));
            }
            rejected += 1;
            continue;
        };
        if animated {
            let mut got = Vec::new();
            let mut ends = Vec::new();
            match read_frames(&data, &Limits::DEFAULT, |f| {
                got.extend(pam(&f.canvas));
                ends.push(f.end_ms);
                Flow::Continue
            }) {
                Ok((_, None)) if got == want && ends == times => {
                    animations += 1;
                    frames += ends.len();
                }
                Ok((_, None)) if got == want => failures.push(format!("{name}: end times {ends:?}, the reference {times:?}")),
                Ok((_, None)) => failures.push(format!("{name}: {} frames, {}", ends.len(), first_difference(&got, &want))),
                other => failures.push(format!("{name}: {:?}", other.map(|r| r.1))),
            }
            continue;
        }
        match read(&data, &Limits::DEFAULT) {
            Ok(d) if d.damage.is_none() => {
                let got = pam(&d.picture.view());
                if got != want {
                    failures.push(format!("{name}: {}", first_difference(&got, &want)));
                    continue;
                }
                // Read in bands of 7 rows, the same rows.
                let mut y = 0;
                let banded = read_bands(&data, &Limits::DEFAULT, 7, |b| {
                    let same = d.picture.tile(0, b.y, b.picture.width, b.picture.height).is_some_and(|t| t.to_picture() == b.picture.to_picture());
                    y += if same && b.y == y { b.picture.height } else { usize::MAX / 2 };
                    Flow::Continue
                });
                if !matches!(banded, Ok((_, None))) || y != d.picture.height {
                    failures.push(format!("{name}: bands differ from the whole picture"));
                    continue;
                }
                stills += 1;
            }
            other => {
                failures.push(format!("{name}: {:?}, the reference reads it", other.map(|d| d.damage)));
                continue;
            }
        }
        let lossy = super::riff(&data)
            .ok()
            .and_then(|(r, _)| super::still(&data, r, super::extended(&data).ok()?.as_ref(), None).ok())
            .is_some_and(|s| !s.coded.lossless);
        if lossy && let Some(want) = reference_yuv(&env, path) {
            match our_yuv(&data) {
                Some(got) if got == want => yuv_checked += 1,
                Some(got) => failures.push(format!("{name}: planes {}", first_difference(&got, &want))),
                None => failures.push(format!("{name}: no planes")),
            }
        }
    }
    eprintln!(
        "WebP: {stills} stills identical ({yuv_checked} lossy with identical planes), {animations} animations identical ({frames} frames), {rejected} rejected by the reference (and failed or damaged here), {} files",
        paths.len()
    );
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}

/// What the reference muxer extracts of one metadata chunk (`what`: icc, exif or xmp).
fn reference_chunk(env: &Env, path: &Path, what: &str) -> Option<Vec<u8>> {
    let out = std::env::temp_dir().join(format!("dovo-webp-{}-{}.{what}", std::process::id(), path.file_name()?.to_str()?));
    let muxer = env.oracles.parent()?.join("ref/bin/webpmux");
    let ok = Command::new(muxer).arg("-get").arg(what).arg(path).arg("-o").arg(&out).output().expect("run webpmux").status.success();
    let r = ok.then(|| std::fs::read(&out).unwrap());
    let _ = std::fs::remove_file(&out);
    r
}

#[test]
#[ignore]
fn conformance_webp_metadata() {
    let env = env();
    let mut checked = 0;
    for path in files(&env.suites.join("webp-gen"), &["webp"]) {
        let data = std::fs::read(&path).unwrap();
        let m = match read_frames(&data, &Limits::DEFAULT, |_| Flow::Stop) {
            Ok((info, None)) => info.metadata,
            other => panic!("{}: {:?}", path.display(), other.map(|r| r.1)),
        };
        assert_eq!(read(&data, &Limits::DEFAULT).unwrap().metadata, m, "{}: still and frame metadata", path.display());
        for (what, ours) in [("icc", &m.icc), ("exif", &m.exif), ("xmp", &m.xmp)] {
            assert_eq!(ours, &reference_chunk(&env, &path, what), "{}: {what}", path.display());
            checked += ours.is_some() as usize;
        }
    }
    assert!(checked >= 10, "{checked} chunks");
    eprintln!("WebP metadata: {checked} chunks identical");
}
