//! Compositing (the draw crate's, on pictures) checked against the second reference (`magick … -compose <mode> -composite`,
//! 16-bit HDRI float): every blend mode and operator on random straight-alpha pictures and on
//! opaque ones, and a timing of 12 MP source-over against the first reference's
//! `alpha_composite` (see `crate::conformance` and the media folder's README).
//!
//! Everything agrees within one 16-bit step except where the reference departs from the W3C
//! formulas (our results are held to those in the unit tests' f64 model): its hue, saturation,
//! colour and luminosity modes use another colour model, and its difference mode also takes the
//! difference of the alphas. For some modes it writes premultiplied colour into a straight-alpha
//! file; those are read that way.

use std::process::Command;
use std::time::Instant;

use dovo_base::pixels::{Format, Layout, Picture};

use dovo_draw::{Blend, Operator, Paint, composite};
use crate::conformance::{compare, env, read_pam, temp_pam};

fn noise(w: usize, h: usize, ch: usize, seed: u32) -> Picture {
    let mut x = seed;
    let d = (0..w * h * ch)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            (x >> 8) as u16 * 257
        })
        .collect();
    Picture::from_u16(w, h, Format::new(if ch == 4 { Layout::Rgba } else { Layout::Rgb }, 16), d).unwrap()
}

fn blend_name(b: Blend) -> &'static str {
    match b {
        Blend::Normal => "Over",
        Blend::Multiply => "Multiply",
        Blend::Screen => "Screen",
        Blend::Overlay => "Overlay",
        Blend::Darken => "Darken",
        Blend::Lighten => "Lighten",
        Blend::ColorDodge => "ColorDodge",
        Blend::ColorBurn => "ColorBurn",
        Blend::HardLight => "HardLight",
        Blend::SoftLight => "SoftLight",
        Blend::Difference => "Difference",
        Blend::Exclusion => "Exclusion",
        Blend::Hue => "Hue",
        Blend::Saturation => "Saturate",
        Blend::Color => "Colorize",
        Blend::Luminosity => "Luminize",
    }
}

fn op_name(o: Operator) -> &'static str {
    match o {
        Operator::Clear => "Clear",
        Operator::Copy => "Src",
        Operator::Destination => "Dst",
        Operator::SourceOver => "Over",
        Operator::DestinationOver => "DstOver",
        Operator::SourceIn => "In",
        Operator::DestinationIn => "DstIn",
        Operator::SourceOut => "Out",
        Operator::DestinationOut => "DstOut",
        Operator::SourceAtop => "Atop",
        Operator::DestinationAtop => "DstAtop",
        Operator::Xor => "Xor",
        Operator::Lighter => "Plus",
    }
}

fn reference(dst: &std::path::Path, src: &std::path::Path, mode: &str) -> Picture {
    let out = dst.with_extension(format!("{mode}.pam"));
    let o = Command::new("magick").arg(dst).arg(src).args(["-compose", mode, "-composite", "-depth", "16"]).arg(&out).output().unwrap();
    assert!(o.status.success(), "{mode}: {}", String::from_utf8_lossy(&o.stderr));
    let p = read_pam(&std::fs::read(&out).unwrap()).unwrap();
    let _ = std::fs::remove_file(&out);
    p
}

/// Largest difference and PSNR of two 16-bit RGBA pictures compared premultiplied (colour
/// weighs as much as it shows); with `premultiplied`, the reference's colour is taken as
/// already multiplied by its alpha.
fn agreement(ours: &Picture, theirs: &Picture, premultiplied: bool) -> (u32, f64) {
    let (a, b) = (ours.plane_u16(0).unwrap(), theirs.plane_u16(0).unwrap());
    let (mut worst, mut se, mut n) = (0f64, 0f64, 0usize);
    for (p, q) in (0..ours.height).flat_map(|y| a.row(y).as_chunks::<4>().0.iter().zip(b.row(y).as_chunks::<4>().0)) {
        let (pa, qa) = (p[3] as f64 / 65535.0, q[3] as f64 / 65535.0);
        for c in 0..4 {
            let pv = if c < 3 { p[c] as f64 * pa } else { p[c] as f64 };
            let qv = if c < 3 && !premultiplied { q[c] as f64 * qa } else { q[c] as f64 };
            let d = (pv - qv).abs();
            worst = worst.max(d);
            se += d * d;
            n += 1;
        }
    }
    let mse = se / n.max(1) as f64;
    (worst.round() as u32, if mse == 0.0 { f64::INFINITY } else { 10.0 * (65535f64 * 65535.0 / mse).log10() })
}

#[test]
#[ignore = "needs the second reference on the PATH"]
fn conformance_compose() {
    let _ = env();
    let departs = |name: &str, ch: usize| matches!(name, "Hue" | "Saturate" | "Colorize" | "Luminize") || (ch == 4 && name == "Difference");
    let mut failures = Vec::new();
    for ch in [3, 4] {
        let (src, dst) = (noise(256, 256, ch, 11), noise(256, 256, ch, 23));
        let (sp, dp) = (temp_pam(&src.view(), &format!("cs{ch}")), temp_pam(&dst.view(), &format!("cd{ch}")));
        let cases: Vec<(String, Paint)> = Blend::ALL
            .iter()
            .map(|&b| (blend_name(b).to_string(), Paint { blend: b, ..Paint::default() }))
            .chain(Operator::ALL.iter().filter(|&&o| o != Operator::SourceOver).map(|&o| (op_name(o).to_string(), Paint { operator: o, ..Paint::default() })))
            .collect();
        for (name, paint) in cases {
            let mut ours = dst.clone();
            composite(&mut ours, &src.view(), 0, 0, None, paint).unwrap();
            let r = reference(&dp, &sp, &name);
            if ch == 3 {
                let (max, psnr) = compare(&ours, &r);
                println!("rgb  {name}: max {max} ({psnr:.1} dB)");
                if max > 1 && !departs(&name, ch) {
                    failures.push(format!("rgb {name}: {max}"));
                }
                continue;
            }
            // Compared premultiplied; for some modes the reference writes the premultiplied
            // colour into its straight-alpha output, so both readings are tried.
            let (straight, pre) = (agreement(&ours, &r, false), agreement(&ours, &r, true));
            let (max, psnr, how) = if pre.0 < straight.0 { (pre.0, pre.1, " (reference colour premultiplied)") } else { (straight.0, straight.1, "") };
            println!("rgba {name}: max {max} ({psnr:.1} dB){how}");
            if max > 1 && !departs(&name, ch) {
                failures.push(format!("rgba {name}: {max}"));
            }
        }
        let _ = std::fs::remove_file(&sp);
        let _ = std::fs::remove_file(&dp);
    }
    assert!(failures.is_empty(), "{failures:#?}");
}

#[test]
#[ignore = "timing; needs the first reference (python3 with the imaging library)"]
fn speed_compose_12mp() {
    let (w, h) = (4000, 3000);
    let mk = |seed: u32| {
        let p = noise(w, h, 4, seed);
        let d = p.plane_u16(0).unwrap().rows().flatten().map(|&v| (v >> 8) as u8).collect();
        Picture::from_u8(w, h, Format::new(Layout::Rgba, 8), d).unwrap()
    };
    let (src, dst) = (mk(5), mk(6));
    let mut best = f64::INFINITY;
    for _ in 0..5 {
        let mut d = dst.clone();
        let t = Instant::now();
        composite(&mut d, &src.view(), 0, 0, None, Paint::default()).unwrap();
        best = best.min(t.elapsed().as_secs_f64() * 1e3);
    }
    // One core: a band below the size that is split across cores.
    let (bs, bd) = (src.tile(0, 0, w, 60).unwrap().to_picture(), dst.tile(0, 0, w, 60).unwrap().to_picture());
    let mut one = f64::INFINITY;
    for _ in 0..20 {
        let mut d = bd.clone();
        let t = Instant::now();
        composite(&mut d, &bs.view(), 0, 0, None, Paint::default()).unwrap();
        one = one.min(t.elapsed().as_secs_f64() * 1e9 / (w * 60) as f64);
    }
    println!("one core: {one:.2} ns a pixel");
    let script = "import time,sys\nfrom PIL import Image\na=Image.frombytes('RGBA',(4000,3000),bytes(range(256))*187500)\nb=Image.frombytes('RGBA',(4000,3000),bytes(reversed(range(256)))*187500)\nt=[]\nfor i in range(5):\n  s=time.perf_counter(); Image.alpha_composite(a,b); t.append((time.perf_counter()-s)*1e3)\nprint(min(t))\n";
    let o = Command::new("python3").args(["-P", "-E", "-c", script]).output().unwrap();
    println!("12 MP RGBA source-over: ours {best:.1} ms, first reference {} ms", String::from_utf8_lossy(&o.stdout).trim());
}
