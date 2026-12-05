//! The GIF writer against the reference decoder (`gif_tool`, every frame drawn on the canvas)
//! and the second reference's encoder (`magick … -layers Optimize`): animations cut from Kodak
//! pictures, one panning (every pixel changes), one a sprite moving over a still background
//! with a transparent hole that moves (cropping, transparency and clearing). The reference
//! decoder must show exactly what our reader shows; quality is PSNR to the source frames over
//! their opaque pixels.

use std::process::Command;
use std::time::Instant;

use dovo_base::pixels::{Limits, Picture};

use super::{Options, Writer};
use crate::color::quantize::Dither;
use crate::conformance::{animations, env, read_pam, temp_pam};
use crate::formats::Flow;

/// The PAMs of a file of several, one after another.
fn pams(mut d: &[u8]) -> Vec<Picture> {
    let mut v = Vec::new();
    while !d.is_empty() {
        let p = read_pam(d).expect("a PAM");
        let head = d.windows(7).position(|w| w == b"ENDHDR\n").unwrap() + 7;
        d = &d[head + p.width * p.height * p.format.layout.channels()..];
        v.push(p);
    }
    v
}

fn ours_decoded(file: &[u8]) -> Vec<Picture> {
    let mut v = Vec::new();
    super::read_frames(file, &Limits::DEFAULT, |f| {
        v.push(f.canvas.to_picture());
        Flow::Continue
    })
    .unwrap();
    v
}

/// PSNR of the opaque pixels of `src` against `got` (RGBA both), and whether every transparent
/// source pixel came out transparent.
fn quality(src: &Picture, got: &Picture) -> (f64, bool) {
    let (a, b) = (src.plane_u8(0).unwrap(), got.plane_u8(0).unwrap());
    let (mut se, mut n, mut holes) = (0f64, 0usize, true);
    for y in 0..src.height {
        for (p, q) in a.row(y).as_chunks::<4>().0.iter().zip(b.row(y).as_chunks::<4>().0) {
            if p[3] < 128 {
                holes &= q[3] == 0;
            } else {
                se += (0..3).map(|c| (p[c] as f64 - q[c] as f64).powi(2)).sum::<f64>();
                n += 3;
            }
        }
    }
    (10.0 * (255.0f64 * 255.0 / (se / n.max(1) as f64)).log10(), holes)
}

#[test]
#[ignore = "needs DOVO_TEST_MEDIA, the reference decoder (DOVO_IMAGE_ORACLES) and the second reference on the PATH"]
fn conformance_gif_write() {
    let env = env();
    let mut failures = Vec::new();
    for (name, frames) in animations(&env) {
        for dither in [Dither::FloydSteinberg, Dither::Ordered, Dither::None] {
            let t = Instant::now();
            let mut w = Writer::new(frames[0].width, frames[0].height, Options { dither, ..Options::default() }, &Limits::DEFAULT).unwrap();
            for f in &frames {
                w.add(&f.view(), 7).unwrap();
            }
            let file = w.finish().unwrap();
            let ms = t.elapsed().as_secs_f64() * 1e3;
            let path = std::env::temp_dir().join(format!("dovo-{}-{name}.gif", std::process::id()));
            std::fs::write(&path, &file).unwrap();
            let out = path.with_extension("pam");
            let o = Command::new(env.oracles.join("gif_tool")).arg("decode").arg(&path).arg(&out).output().unwrap();
            assert!(o.status.success(), "{name}: the reference decoder refused our file");
            let theirs = pams(&std::fs::read(&out).unwrap());
            let delays = std::fs::read_to_string(out.with_extension("pam.txt")).unwrap();
            let ours = ours_decoded(&file);
            if theirs.len() != ours.len() || theirs.iter().zip(&ours).any(|(a, b)| a.planes[0].data != b.planes[0].data) {
                failures.push(format!("{name} {dither:?}: the reference decoder shows other pixels than our reader"));
            }
            let worst = frames.iter().zip(&ours).map(|(s, g)| quality(s, g)).fold((f64::INFINITY, true), |a, b| (a.0.min(b.0), a.1 && b.1));
            if !worst.1 {
                failures.push(format!("{name} {dither:?}: a transparent pixel shows"));
            }
            println!(
                "{name} {dither:?}: {} bytes, {} frames, worst frame {:.2} dB, {ms:.0} ms; delays {}",
                file.len(),
                ours.len(),
                worst.0,
                delays.lines().map(|l| l.split(' ').next().unwrap_or("")).collect::<Vec<_>>().join(",")
            );
            for p in [&path, &out, &out.with_extension("pam.txt")] {
                let _ = std::fs::remove_file(p);
            }
        }
        // The second reference's encoder on the same frames (its default dithering).
        let inputs: Vec<_> = frames.iter().enumerate().map(|(i, f)| temp_pam(&f.view(), &format!("{name}{i:02}"))).collect();
        let path = std::env::temp_dir().join(format!("dovo-{}-{name}-ref.gif", std::process::id()));
        let t = Instant::now();
        let o = Command::new("magick").args(["-delay", "7", "-dispose", "None"]).args(&inputs).args(["-layers", "Optimize"]).arg(&path).output().unwrap();
        let ms = t.elapsed().as_secs_f64() * 1e3;
        assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
        let file = std::fs::read(&path).unwrap();
        let got = ours_decoded(&file);
        let worst = frames.iter().zip(&got).map(|(s, g)| quality(s, g)).fold((f64::INFINITY, true), |a, b| (a.0.min(b.0), a.1 && b.1));
        println!(
            "{name} second reference: {} bytes, {} frames, worst frame {:.2} dB{}, {ms:.0} ms (whole process)",
            file.len(),
            got.len(),
            worst.0,
            if worst.1 { "" } else { ", transparent pixels lost" }
        );
        for p in inputs.iter().chain([&path]) {
            let _ = std::fs::remove_file(p);
        }
    }
    assert!(failures.is_empty(), "{failures:#?}");
}
