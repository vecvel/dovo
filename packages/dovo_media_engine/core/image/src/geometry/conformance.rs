//! Resizing and warping checked against two references (see `crate::conformance` and the
//! media folder's README: `resize_ref.py`/`warp_ref.py`, `resize_ref2.sh`/`warp_ref2.sh`), on Kodak
//! pictures, with timings. The first reference: its 16-bit float path and its 8-bit path (which
//! rounds and clamps between its two passes; its nearest rounds the source position differently,
//! so nearest is held to the second only). The second: 16-bit float; linear light, the Mitchell
//! filter and exact area averaging too.

use std::path::Path;
use std::process::Command;
use std::time::Instant;

use dovo_base::pixels::{Format, Layout, Limits, Picture};

use super::resize::{Filter, Options, resize};
use super::warp::{Edge, Homography, Sampling, rotation_map, warp};
use crate::conformance::{Env, compare, env, run_timed, temp_pam, widen};
use crate::formats::{jpeg, png};

fn kodak(env: &Env, n: u32) -> Picture {
    png::read(&std::fs::read(env.suites.join(format!("kodak/kodim{n:02}.png"))).unwrap(), &Limits::DEFAULT).unwrap().picture
}

/// Kodak picture with an alpha channel: opaque in the middle, fading out to the edges, with a
/// fully transparent band.
fn with_alpha(p: &Picture) -> Picture {
    let src = p.plane_u8(0).unwrap();
    let mut d = Vec::with_capacity(p.width * p.height * 4);
    for y in 0..p.height {
        for x in 0..p.width {
            let px = &src.row(y)[x * 3..x * 3 + 3];
            let a = if (100..140).contains(&y) { 0 } else { (255 * (x.min(p.width - 1 - x)) / (p.width / 4)).min(255) as u8 };
            d.extend_from_slice(&[px[0], px[1], px[2], a]);
        }
    }
    Picture::from_u8(p.width, p.height, Format::new(Layout::Rgba, 8), d).unwrap()
}

/// RGBA with colour multiplied by alpha (what is seen; a transparent pixel has no colour).
fn premultiplied(p: &Picture) -> Picture {
    let d = p.plane_u8(0).unwrap().rows().flatten().copied().collect::<Vec<_>>();
    let d =
        d.as_chunks::<4>().0.iter().flat_map(|px| [0, 1, 2].map(|c| ((px[c] as u32 * px[3] as u32 + 127) / 255) as u8).into_iter().chain([px[3]])).collect();
    Picture::from_u8(p.width, p.height, p.format, d).unwrap()
}

fn first(env: &Env, input: &Path, w: usize, h: usize, filter: &str, runs: u32) -> (Picture, f64) {
    let out = input.with_extension(format!("ref1-{w}x{h}-{filter}.pam"));
    run_timed(
        Command::new("python3").args(["-P", "-E"]).arg(env.oracles.join("resize_ref.py")).arg(input).arg(&out).args([
            &w.to_string(),
            &h.to_string(),
            filter,
            "-time",
            &runs.to_string(),
        ]),
        &out,
    )
}

fn second(env: &Env, input: &Path, w: usize, h: usize, filter: &str, linear: bool) -> (Picture, f64) {
    let out = input.with_extension(format!("ref2-{w}x{h}-{filter}.pam"));
    let mut cmd = Command::new("sh");
    cmd.arg(env.oracles.join("resize_ref2.sh")).arg(input).arg(&out).args([&w.to_string(), &h.to_string(), filter]);
    if linear {
        cmd.arg("linear");
    }
    run_timed(&mut cmd, &out)
}

fn ours(p: &Picture, w: usize, h: usize, filter: Filter, linear_light: bool, runs: u32) -> (Picture, f64) {
    let mut best = f64::INFINITY;
    let mut out = None;
    for _ in 0..runs.max(1) {
        let t = Instant::now();
        out = Some(resize(&p.view(), w, h, Options { filter, linear_light }, &Limits::DEFAULT).unwrap());
        best = best.min(t.elapsed().as_secs_f64() * 1e3);
    }
    (out.unwrap(), best)
}

const FILTERS: [(Filter, &str); 4] =
    [(Filter::Nearest, "nearest"), (Filter::Bilinear, "bilinear"), (Filter::CatmullRom, "bicubic"), (Filter::Lanczos3, "lanczos")];
const SIZES: [(usize, usize); 3] = [(301, 199), (192, 128), (1000, 700)];

#[test]
#[ignore]
fn conformance_resize() {
    let env = env();
    let mut failures = Vec::new();
    for n in [3, 23] {
        let rgb = kodak(&env, n);
        let rgb16 = widen(&rgb);
        let rgba = with_alpha(&rgb);
        let (in8, in16, in_a) =
            (temp_pam(&rgb.view(), &format!("k{n}")), temp_pam(&rgb16.view(), &format!("k{n}-16")), temp_pam(&rgba.view(), &format!("k{n}-a")));
        for (w, h) in SIZES {
            for (filter, name) in FILTERS {
                // 16-bit: the float path of both references.
                let (got, _) = ours(&rgb16, w, h, filter, false, 1);
                let (r1, _) = first(&env, &in16, w, h, name, 1);
                let (r2, _) = second(&env, &in16, w, h, name, false);
                let (dp, pp) = compare(&got, &r1);
                let (di, pi) = compare(&got, &r2);
                // 8-bit: the reference's 8-bit path rounds and clamps between its two passes.
                let (got8, _) = ours(&rgb, w, h, filter, false, 1);
                let (r1_8, _) = first(&env, &in8, w, h, name, 1);
                let (d8, p8) = compare(&got8, &r1_8);
                let (gota, _) = ours(&rgba, w, h, filter, false, 1);
                let (r1_a, _) = first(&env, &in_a, w, h, name, 1);
                let (da, pa) = compare(&premultiplied(&gota), &premultiplied(&r1_a));
                eprintln!(
                    "kodim{n:02} {w}x{h} {name:8}: 16-bit vs ref1 max {dp} ({pp:.1} dB), vs ref2 max {di} ({pi:.1} dB); 8-bit vs ref1 max {d8} ({p8:.1} dB); RGBA (premultiplied) vs ref1 max {da} ({pa:.1} dB)"
                );
                if (filter != Filter::Nearest && dp > 1) || di > 1 {
                    failures.push(format!("kodim{n:02} {w}x{h} {name}: 16-bit differs by {dp}/{di}"));
                }
            }
            for (filter, name, linear) in [(Filter::Mitchell, "mitchell", false), (Filter::Lanczos3, "lanczos", true), (Filter::CatmullRom, "bicubic", true)] {
                let (got, _) = ours(&rgb16, w, h, filter, linear, 1);
                let (r2, _) = second(&env, &in16, w, h, name, linear);
                let (d, p) = compare(&got, &r2);
                eprintln!("kodim{n:02} {w}x{h} {name:8}{}: 16-bit vs ref2 max {d} ({p:.1} dB)", if linear { " linear" } else { "" });
                if d > 2 {
                    failures.push(format!("kodim{n:02} {w}x{h} {name} linear {linear}: differs by {d}"));
                }
            }
            let (got, _) = ours(&rgb16, w, h, Filter::Area, false, 1);
            let (d, p) = compare(&got, &second(&env, &in16, w, h, "area", false).0);
            eprintln!("kodim{n:02} {w}x{h} area    : 16-bit vs ref2 max {d} ({p:.1} dB)");
            if d > 1 {
                failures.push(format!("kodim{n:02} {w}x{h} area: differs by {d}"));
            }
        }
        for p in [in8, in16, in_a] {
            let _ = std::fs::remove_file(p);
        }
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

/// 48 MP to a 2 MP preview: our time against the references' (the first: its resize call alone;
/// the second: the whole process, reading and writing the PAM included).
#[test]
#[ignore]
fn speed_resize_48mp() {
    let env = env();
    let big = env.suites.parent().unwrap().join("large/tiles48mp-s2v2-base.jpg");
    let p = jpeg::read(&std::fs::read(big).unwrap(), &Limits::DEFAULT).unwrap().picture;
    let input = temp_pam(&p.view(), "48mp");
    let (w, h) = (1680, 1260);
    for (filter, name) in [(Filter::Bilinear, "bilinear"), (Filter::CatmullRom, "bicubic"), (Filter::Lanczos3, "lanczos")] {
        let (got, ms) = ours(&p, w, h, filter, false, 3);
        let (r1, pms) = first(&env, &input, w, h, name, 2);
        let (_, ims) = second(&env, &input, w, h, name, false);
        let (d, psnr) = compare(&got, &r1);
        eprintln!("48 MP -> {w}x{h} {name:8}: ours {ms:.0} ms, ref1 {pms:.0} ms (vs ours max {d}, {psnr:.1} dB), ref2 {ims:.0} ms (process)");
    }
    let (_, ms) = ours(&p, w, h, Filter::Lanczos3, true, 3);
    eprintln!("48 MP -> {w}x{h} lanczos linear light: ours {ms:.0} ms");
    let _ = std::fs::remove_file(input);
}

fn warp_first(env: &Env, input: &Path, w: usize, h: usize, map: &Homography, sampling: &str, runs: u32) -> (Picture, f64) {
    let out = input.with_extension(format!("ref1-warp-{w}x{h}-{sampling}.pam"));
    let coeffs: Vec<String> = map.0[..8].iter().map(|v| format!("{v:.12}")).collect();
    run_timed(
        Command::new("python3")
            .args(["-P", "-E"])
            .arg(env.oracles.join("warp_ref.py"))
            .arg(input)
            .arg(&out)
            .args([w.to_string(), h.to_string()])
            .args(&coeffs)
            .args([sampling, "-time", &runs.to_string()]),
        &out,
    )
}

fn warp_second(env: &Env, input: &Path, w: usize, h: usize, map: &Homography, sampling: &str) -> (Picture, f64) {
    let out = input.with_extension(format!("ref2-warp-{w}x{h}-{sampling}.pam"));
    let corners = [(0.0, 0.0), (w as f64, 0.0), (w as f64, h as f64), (0.0, h as f64)];
    let pairs: Vec<String> = corners
        .iter()
        .map(|&(x, y)| {
            let (sx, sy) = map.map(x, y).unwrap();
            format!("{sx:.9},{sy:.9} {x},{y}")
        })
        .collect();
    run_timed(
        Command::new("sh").arg(env.oracles.join("warp_ref2.sh")).arg(input).arg(&out).args([
            w.to_string(),
            h.to_string(),
            pairs.join(" "),
            sampling.to_string(),
        ]),
        &out,
    )
}

fn ours_warp(p: &Picture, w: usize, h: usize, map: &Homography, sampling: Sampling, edge: Edge, runs: u32) -> (Picture, f64) {
    let mut best = f64::INFINITY;
    let mut out = None;
    for _ in 0..runs.max(1) {
        let t = Instant::now();
        out = Some(warp(&p.view(), w, h, map, sampling, edge, &Limits::DEFAULT).unwrap());
        best = best.min(t.elapsed().as_secs_f64() * 1e3);
    }
    (out.unwrap(), best)
}

/// The ideal result of a warp: the warp at 4 times the size (where the source is no longer
/// shrunk) averaged down by area.
fn ideal(p: &Picture, w: usize, h: usize, map: &Homography) -> Picture {
    let m = &map.0;
    let up = Homography([m[0] / 4.0, m[1] / 4.0, m[2], m[3] / 4.0, m[4] / 4.0, m[5], m[6] / 4.0, m[7] / 4.0, m[8]]);
    let big = warp(&p.view(), 4 * w, 4 * h, &up, Sampling::Bicubic, Edge::Clamp, &Limits::DEFAULT).unwrap();
    resize(&big.view(), w, h, Options { filter: Filter::Area, linear_light: false }, &Limits::DEFAULT).unwrap()
}

#[test]
#[ignore]
fn conformance_warp() {
    let env = env();
    let mut failures = Vec::new();
    let quad = [(60.0, 40.0), (700.0, 20.0), (740.0, 490.0), (30.0, 470.0)];
    for n in [3, 23] {
        let rgb16 = widen(&kodak(&env, n));
        let input = temp_pam(&rgb16.view(), &format!("k{n}-16w"));
        // About one source pixel an output pixel, a quarter, and a turn of 17 degrees.
        let (rw, rh, turn) = rotation_map(rgb16.width, rgb16.height, 17.0, false);
        let cases = [
            ("perspective 1:1", 680, 460, Homography::from_points([(0.0, 0.0), (680.0, 0.0), (680.0, 460.0), (0.0, 460.0)], quad).unwrap()),
            ("perspective 1:4", 170, 115, Homography::from_points([(0.0, 0.0), (170.0, 0.0), (170.0, 115.0), (0.0, 115.0)], quad).unwrap()),
            ("turn 17", rw, rh, turn),
        ];
        for (name, w, h, map) in cases {
            for (sampling, sname) in [(Sampling::Nearest, "nearest"), (Sampling::Bilinear, "bilinear"), (Sampling::Bicubic, "bicubic")] {
                let (got, _) = ours_warp(&rgb16, w, h, &map, sampling, Edge::Clamp, 1);
                let (r2, _) = warp_second(&env, &input, w, h, &map, sname);
                let (r1, _) = warp_first(&env, &input, w, h, &map, sname, 1);
                let truth = ideal(&rgb16, w, h, &map);
                let (d2, p2) = compare(&got, &r2);
                let (q, q1, q2) = (compare(&got, &truth).1, compare(&r1, &truth).1, compare(&r2, &truth).1);
                eprintln!(
                    "kodim{n:02} {name:16} {sname:8}: vs ref2 max {d2} ({p2:.1} dB); against the ideal: ours {q:.1} dB, ref1 {q1:.1} dB, ref2 {q2:.1} dB"
                );
                // Where the source isn't shrunk the same sampling gives the same picture; ours
                // must never be further from the ideal than the references.
                if name != "perspective 1:4" && sampling != Sampling::Nearest && p2 < 70.0 {
                    failures.push(format!("kodim{n:02} {name} {sname}: {p2:.1} dB from ref2"));
                }
                if q + 0.05 < q1.max(q2) {
                    failures.push(format!("kodim{n:02} {name} {sname}: {q:.1} dB from the ideal, references {q1:.1}/{q2:.1}"));
                }
            }
        }
        let _ = std::fs::remove_file(input);
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

/// A perspective correction of a 12 MP picture: our time against the references'.
#[test]
#[ignore]
fn speed_warp_12mp() {
    let env = env();
    let big = env.suites.parent().unwrap().join("large/tiles48mp-s2v2-base.jpg");
    let p = jpeg::read(&std::fs::read(big).unwrap(), &Limits::DEFAULT).unwrap().picture;
    let p = p.tile(0, 0, 4000, 3000).unwrap().to_picture();
    let input = temp_pam(&p.view(), "12mp");
    let quad = [(150.0, 90.0), (3900.0, 40.0), (3960.0, 2950.0), (60.0, 2900.0)];
    let (w, h) = (3800, 2850);
    let map = Homography::from_points([(0.0, 0.0), (w as f64, 0.0), (w as f64, h as f64), (0.0, h as f64)], quad).unwrap();
    for (sampling, name) in [(Sampling::Bilinear, "bilinear"), (Sampling::Bicubic, "bicubic")] {
        let (_, ms) = ours_warp(&p, w, h, &map, sampling, Edge::Clamp, 3);
        let (_, ms1) = warp_first(&env, &input, w, h, &map, name, 2);
        let (_, ms2) = warp_second(&env, &input, w, h, &map, name);
        eprintln!("12 MP perspective {name:8}: ours {ms:.0} ms, ref1 {ms1:.0} ms, ref2 {ms2:.0} ms (process)");
    }
    let _ = std::fs::remove_file(input);
}

/// The EXIF orientation examples: each file's stored pixels shown with its orientation tag look
/// like the untagged file (each was saved separately, so about 25 dB), and far better than with
/// any other orientation.
#[test]
#[ignore]
fn conformance_exif_orientation() {
    use super::orient::orient;
    use crate::metadata::Orientation;
    let env = env();
    let all = (1..=8).map(|v| Orientation::from_exif(v).unwrap()).collect::<Vec<_>>();
    for kind in ["Landscape", "Portrait"] {
        let read = |n: u32| jpeg::read(&std::fs::read(env.suites.join(format!("exif-orientation/{kind}_{n}.jpg"))).unwrap(), &Limits::DEFAULT).unwrap();
        let upright = read(0).picture;
        for n in 1..=8 {
            let d = read(n);
            assert_eq!(d.metadata.orientation as u32, n, "{kind}_{n}: tag");
            let score = |o: Orientation| {
                let p = orient(&d.picture.view(), o, &Limits::DEFAULT).unwrap();
                if (p.width, p.height) == (upright.width, upright.height) { compare(&p, &upright).1 } else { 0.0 }
            };
            let tagged = score(d.metadata.orientation);
            let best_other = all.iter().filter(|&&o| o != d.metadata.orientation).map(|&o| score(o)).fold(0.0, f64::max);
            eprintln!("{kind}_{n}: {tagged:.1} dB upright, best other orientation {best_other:.1} dB");
            assert!(tagged > 20.0 && tagged > best_other + 6.0, "{kind}_{n}");
        }
    }
}
