//! Colour conversions checked against the reference colour management system (`icc_tool`, see
//! `crate::conformance` and the media folder's README): exact float results, 8- and 16-bit
//! pictures, and timings, over the system's and the ICC's profiles (matrix and curves, v2
//! lookup tables, v4 lookups, CMYK).
//!
//! Exact means: through parametric curves and matrices, equal within float32 (the reference's
//! float precision). Sampled curves and lookup tables the reference evaluates at 16-bit
//! precision even in float (input rounded to 16 bits, result rounded to 16 bits), so there the
//! results differ by a 16-bit step times the slope of what follows: up to 2.5e-4, and 4e-3 into
//! the ICC's v4 sRGB profile, whose last curves rise 137 times as fast as their input near
//! black. The reference's own 8- and 16-bit runs resample the conversion onto a grid, so our
//! pictures are held to its exact float run.

use std::path::Path;
use std::process::Command;
use std::time::Instant;

use dovo_base::pixels::{Format, Layout, Limits, Picture};

use super::{Intent, Profile, Space, Transform};
use crate::conformance::{Env, compare, env, read_pam, temp_pam};

/// A profile argument: our profile and the reference's name for it.
struct Side {
    name: &'static str,
    profile: Profile,
    arg: String,
}

fn side(env: &Env, name: &'static str) -> Side {
    let (profile, arg) = match name {
        "srgb" => (Space::Srgb.profile(), "srgb".to_string()),
        "p3" => (Space::DisplayP3.profile(), "p3".to_string()),
        "rec2020" => (Space::Rec2020.profile(), "rec2020".to_string()),
        file => {
            let path = env.suites.join(format!("icc/{file}.icc"));
            (Profile::from_icc(&std::fs::read(&path).unwrap()).unwrap_or_else(|e| panic!("{file}: {e:?}")), path.display().to_string())
        }
    };
    Side { name, profile, arg }
}

fn intent_arg(i: Intent) -> &'static str {
    match i {
        Intent::Perceptual => "perceptual",
        Intent::RelativeColorimetric => "relative",
        Intent::Saturation => "saturation",
        Intent::AbsoluteColorimetric => "absolute",
    }
}

/// The reference's conversion: the PAM, the float samples (with `float`), and its time.
fn reference(env: &Env, input: &Path, src: &Side, dst: &Side, intent: Intent, depth: &str, runs: u32) -> (Picture, Vec<f32>, f64) {
    let out = input.with_extension(format!("ref-{}-{}-{depth}.pam", src.name, dst.name));
    let o = Command::new(env.oracles.join("icc_tool"))
        .args(["transform"])
        .arg(input)
        .arg(&out)
        .args([&src.arg, &dst.arg, intent_arg(intent), depth, "-time", &runs.to_string()])
        .output()
        .unwrap();
    assert!(o.status.success(), "{} -> {}: {}", src.name, dst.name, String::from_utf8_lossy(&o.stderr));
    let ms = String::from_utf8_lossy(&o.stdout).split_whitespace().last().and_then(|v| v.parse().ok()).unwrap_or(f64::NAN);
    let pam = read_pam(&std::fs::read(&out).unwrap()).unwrap();
    let f32s = std::fs::read(out.with_extension("pam.f32")).map(|b| b.as_chunks::<4>().0.iter().map(|&c| f32::from_le_bytes(c)).collect()).unwrap_or_default();
    let _ = std::fs::remove_file(&out);
    let _ = std::fs::remove_file(out.with_extension("pam.f32"));
    (pam, f32s, ms)
}

/// Every colour of a grid of `n` steps a channel (RGB, gray or CMYK), 16-bit.
fn grid_picture(layout: Layout, n: usize) -> Picture {
    let ch = layout.channels();
    let count = n.pow(ch as u32);
    let w = (count as f64).sqrt().ceil() as usize;
    let h = count.div_ceil(w);
    let mut d = Vec::with_capacity(w * h * ch);
    for i in 0..w * h {
        let mut idx = i.min(count - 1);
        let mut px = vec![0u16; ch];
        for c in (0..ch).rev() {
            px[c] = ((idx % n) * 65535 / (n - 1)) as u16;
            idx /= n;
        }
        d.extend(px);
    }
    Picture::from_u16(w, h, Format::new(layout, 16), d).unwrap()
}

fn narrow(p: &Picture) -> Picture {
    let d = p.plane_u16(0).unwrap().rows().flatten().map(|&v| ((v as u32 * 255 + 32767) / 65535) as u8).collect();
    Picture::from_u8(p.width, p.height, Format { bits: 8, ..p.format }, d).unwrap()
}

/// Float tolerances (see the module comment).
const PARAMETRIC: f64 = 1e-6;
const TABLES: f64 = 2.5e-4;
const STEEP: f64 = 4e-3;

const PAIRS: &[(&str, &str, Layout, Intent, f64)] = &[
    ("srgb", "p3", Layout::Rgb, Intent::RelativeColorimetric, PARAMETRIC),
    ("p3", "srgb", Layout::Rgb, Intent::RelativeColorimetric, PARAMETRIC),
    ("srgb", "rec2020", Layout::Rgb, Intent::Perceptual, PARAMETRIC),
    ("rec2020", "srgb", Layout::Rgb, Intent::Perceptual, PARAMETRIC),
    ("apple-display-p3", "srgb", Layout::Rgb, Intent::Perceptual, PARAMETRIC),
    ("apple-srgb", "apple-adobergb1998", Layout::Rgb, Intent::Perceptual, TABLES),
    ("apple-generic-rgb", "apple-itu-709", Layout::Rgb, Intent::RelativeColorimetric, PARAMETRIC),
    ("apple-itu-2020", "colororg-srgb2014-v2", Layout::Rgb, Intent::RelativeColorimetric, TABLES),
    ("apple-srgb", "apple-display-p3", Layout::Rgb, Intent::AbsoluteColorimetric, TABLES),
    ("apple-generic-gray", "srgb", Layout::Gray, Intent::Perceptual, PARAMETRIC),
    ("srgb", "apple-generic-gray-gamma22", Layout::Rgb, Intent::Perceptual, TABLES),
    ("colororg-srgb-v4-preference", "p3", Layout::Rgb, Intent::RelativeColorimetric, TABLES),
    ("srgb", "colororg-srgb-v4-preference", Layout::Rgb, Intent::RelativeColorimetric, STEEP),
    ("srgb", "colororg-coated-fogra39l-vigc-300", Layout::Rgb, Intent::RelativeColorimetric, TABLES),
    ("srgb", "colororg-coated-fogra39l-vigc-300", Layout::Rgb, Intent::Perceptual, TABLES),
    ("colororg-coated-fogra39l-vigc-300", "srgb", Layout::Cmyk, Intent::RelativeColorimetric, TABLES),
    ("colororg-coated-fogra39l-vigc-300", "apple-display-p3", Layout::Cmyk, Intent::Perceptual, TABLES),
    ("apple-generic-cmyk", "srgb", Layout::Cmyk, Intent::Perceptual, TABLES),
    ("srgb", "apple-generic-cmyk", Layout::Rgb, Intent::RelativeColorimetric, TABLES),
    ("apple-generic-cmyk", "colororg-coated-fogra39l-vigc-300", Layout::Cmyk, Intent::RelativeColorimetric, TABLES),
];

#[test]
#[ignore]
fn conformance_icc() {
    let env = env();
    let mut failures = Vec::new();
    for &(s, d, layout, intent, tolerance) in PAIRS {
        let (src, dst) = (side(&env, s), side(&env, d));
        let input16 = grid_picture(
            layout,
            if layout == Layout::Cmyk {
                9
            } else if layout == Layout::Gray {
                4096
            } else {
                33
            },
        );
        let in16 = temp_pam(&input16.view(), &format!("icc-{s}-{d}-16"));
        let t = Transform::new(&src.profile, &dst.profile, intent).unwrap();
        // Exact: our float maths against the reference's float transform.
        let (exact16, want, _) = reference(&env, &in16, &src, &dst, intent, "float", 1);
        let cin = layout.channels();
        let cout = dst.profile.channels();
        let mut worst = 0f64;
        let mut out = [0f64; 4];
        for (i, px) in input16.plane_u16(0).unwrap().rows().flatten().copied().collect::<Vec<_>>().chunks(cin).enumerate() {
            t.eval(&px.iter().map(|&v| v as f64 / 65535.0).collect::<Vec<_>>(), &mut out);
            for c in 0..cout {
                worst = worst.max((out[c] - (want[i * cout + c] as f64).clamp(0.0, 1.0)).abs());
            }
        }
        // Pictures: 16 and 8 bits.
        let got16 = t.apply(&input16.view(), &Limits::DEFAULT).unwrap();
        // The reference's own 16-bit run resamples onto a grid; its float run is the exact one.
        let (ref16, _, _) = reference(&env, &in16, &src, &dst, intent, "16", 1);
        let (d16, _) = compare(&got16, &exact16);
        let (r16, _) = compare(&ref16, &exact16);
        let input8 = narrow(&input16);
        let in8 = temp_pam(&input8.view(), &format!("icc-{s}-{d}-8"));
        let got8 = t.apply(&input8.view(), &Limits::DEFAULT).unwrap();
        let (ref8, _, _) = reference(&env, &in8, &src, &dst, intent, "8", 1);
        let (exact8, _, _) = reference(&env, &in8, &src, &dst, intent, "float", 1);
        let (d8, _) = compare(&got8, &narrow(&exact8));
        let (r8, _) = compare(&ref8, &narrow(&exact8));
        eprintln!(
            "{s} -> {d} ({}): float max {:.2e} ({:.3} steps of 16 bits); 16-bit max {d16} from exact (the reference's 16-bit run {r16}); 8-bit max {d8} from exact (the reference's 8-bit run {r8})",
            intent_arg(intent),
            worst,
            worst * 65535.0
        );
        if worst > tolerance {
            failures.push(format!("{s} -> {d}: float differs by {worst:.2e}"));
        }
        // Pictures: within a step of exact (plus the reference's own float error) through the
        // matrix form; the device link's interpolation adds a little where the conversion
        // bends (the reference's own 8-bit runs are off by up to 17 here).
        let lut = !src.profile.is_matrix_shaper() || !dst.profile.is_matrix_shaper();
        let slack = (tolerance * 65535.0).ceil() as u32;
        if d8 > if lut { 3 } else { 1 } || d16 > if lut { 64 + slack } else { 1 + slack } {
            failures.push(format!("{s} -> {d}: 8-bit {d8}, 16-bit {d16} from exact"));
        }
        let _ = std::fs::remove_file(in16);
        let _ = std::fs::remove_file(in8);
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

/// A 12 MP picture from sRGB to Display P3 and to CMYK, 8-bit: our time against the reference's
/// (its transform call alone).
#[test]
#[ignore]
fn speed_icc_12mp() {
    let env = env();
    let big = env.suites.parent().unwrap().join("large/tiles48mp-s2v2-base.jpg");
    let p = crate::formats::jpeg::read(&std::fs::read(big).unwrap(), &Limits::DEFAULT).unwrap().picture;
    let p = p.tile(0, 0, 4000, 3000).unwrap().to_picture();
    let input = temp_pam(&p.view(), "icc-12mp");
    for (s, d) in [("srgb", "p3"), ("srgb", "colororg-coated-fogra39l-vigc-300"), ("apple-srgb", "colororg-srgb-v4-preference")] {
        let (src, dst) = (side(&env, s), side(&env, d));
        let t0 = Instant::now();
        let t = Transform::new(&src.profile, &dst.profile, Intent::RelativeColorimetric).unwrap();
        let setup = t0.elapsed().as_secs_f64() * 1e3;
        let mut best = f64::INFINITY;
        let mut got = None;
        for _ in 0..3 {
            let t1 = Instant::now();
            got = Some(t.apply(&p.view(), &Limits::DEFAULT).unwrap());
            best = best.min(t1.elapsed().as_secs_f64() * 1e3);
        }
        let (r, _, ms) = reference(&env, &input, &src, &dst, Intent::RelativeColorimetric, "8", 3);
        let (dmax, psnr) = compare(&got.unwrap(), &r);
        eprintln!("12 MP {s} -> {d}: ours {best:.0} ms (+{setup:.0} ms setup), reference {ms:.0} ms; max {dmax}, {psnr:.1} dB");
    }
    let _ = std::fs::remove_file(input);
}

/// Low-passed with a 3 × 3 box (what the eye averages over a dither pattern), RGB 8-bit.
fn low_pass(p: &Picture) -> Picture {
    let (w, h) = (p.width, p.height);
    let s = p.plane_u8(0).unwrap();
    let mut d = vec![0u8; w * h * 3];
    for y in 0..h {
        for x in 0..w {
            for c in 0..3 {
                let mut sum = 0u32;
                for dy in [-1isize, 0, 1] {
                    for dx in [-1isize, 0, 1] {
                        let (xx, yy) = ((x as isize + dx).clamp(0, w as isize - 1) as usize, (y as isize + dy).clamp(0, h as isize - 1) as usize);
                        sum += s.row(yy)[xx * 3 + c] as u32;
                    }
                }
                d[(y * w + x) * 3 + c] = ((sum + 4) / 9) as u8;
            }
        }
    }
    Picture::from_u8(w, h, Format::new(Layout::Rgb, 8), d).unwrap()
}

/// Palettes of 256, 64 and 16 colours for Kodak pictures against the reference quantiser:
/// PSNR to the source (plain mapping; with dithering also after a 3 × 3 low pass, which is what
/// a dither pattern is meant to look like from a distance) and time, ours on all cores against
/// the reference's (`quant_tool`, single-threaded quantise + remap; our error diffusion runs on
/// one core). Ours must be at least as
/// close as the reference's, less 0.5 dB.
#[test]
#[ignore = "needs DOVO_TEST_MEDIA and the reference quantiser (DOVO_IMAGE_ORACLES)"]
fn conformance_quantize() {
    use super::quantize::{Dither, Options, quantize};
    let env = env();
    let mut failures = Vec::new();
    let (mut ours_ms, mut ref_ms) = (0.0, 0.0);
    for n in [3, 5, 14, 23] {
        let src = crate::formats::png::read(&std::fs::read(env.suites.join(format!("kodak/kodim{n:02}.png"))).unwrap(), &Limits::DEFAULT).unwrap().picture;
        let input = temp_pam(&src.view(), &format!("q{n}"));
        let low = low_pass(&src);
        for colours in [256, 64, 16] {
            for dither in [Dither::None, Dither::FloydSteinberg, Dither::Ordered] {
                let t = Instant::now();
                let mut got = None;
                let runs = 3;
                for _ in 0..runs {
                    got = Some(quantize(&src.view(), Options { colours, passes: 10 }, dither, &Limits::DEFAULT).unwrap());
                }
                let ms = t.elapsed().as_secs_f64() * 1e3 / runs as f64;
                let (pic, pal, _) = got.unwrap();
                assert!(pal.colours.len() <= colours);
                let ours = compare(&pic, &src).1;
                let ours_low = compare(&low_pass(&pic), &low).1;
                let line = if dither == Dither::Ordered {
                    format!("kodim{n:02} {colours:3} ordered: ours {ours:.2} dB (low-passed {ours_low:.2}) {ms:.1} ms")
                } else {
                    let out = input.with_extension(format!("q{colours}.pam"));
                    let d = if dither == Dither::None { "0" } else { "1" };
                    let (r, rms) = crate::conformance::run_timed(
                        Command::new(env.oracles.join("quant_tool")).arg(&input).arg(&out).args([&colours.to_string(), d, "-time", &runs.to_string()]),
                        &out,
                    );
                    let _ = std::fs::remove_file(out.with_extension("pam.pal.txt"));
                    let theirs = compare(&r, &src).1;
                    let theirs_low = compare(&low_pass(&r), &low).1;
                    ours_ms += ms;
                    ref_ms += rms;
                    let (a, b) = if dither == Dither::None { (ours, theirs) } else { (ours_low, theirs_low) };
                    if a < b - 0.5 {
                        failures.push(format!("kodim{n:02} {colours} {dither:?}: {a:.2} dB against the reference's {b:.2}"));
                    }
                    format!(
                        "kodim{n:02} {colours:3} {}: ours {ours:.2} dB (low-passed {ours_low:.2}) {ms:.1} ms, reference {theirs:.2} dB (low-passed {theirs_low:.2}) {rms:.1} ms",
                        if dither == Dither::None { "plain" } else { "diffused" }
                    )
                };
                println!("{line}");
            }
        }
        let _ = std::fs::remove_file(&input);
    }
    println!("total: ours {ours_ms:.0} ms, reference {ref_ms:.0} ms");
    assert!(failures.is_empty(), "{failures:#?}");
}
