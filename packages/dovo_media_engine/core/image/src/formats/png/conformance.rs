//! PNG conformance runs (see `crate::conformance`): the PNG test suite and the Kodak pictures
//! against the reference library, the APNG test suite against its stated results.

use dovo_base::pixels::{Limits, PictureRef};

use super::{Dispose, read, read_bands, read_frames};
use crate::conformance::{env, files, first_difference, joined_bands, oracle_pam, pam};
use crate::formats::Flow;

#[test]
#[ignore]
fn conformance_png_suites() {
    let env = env();
    let mut paths = files(&env.suites.join("pngsuite"), &["png"]);
    paths.extend(files(&env.suites.join("kodak"), &["png"]));
    let (mut identical, mut rejected) = (0, 0);
    let mut failures = Vec::new();
    for path in &paths {
        let data = std::fs::read(path).unwrap();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let ours = read(&data, &Limits::DEFAULT);
        match oracle_pam(&env, "png_tool", &["decode"], path) {
            None => {
                // The reference rejects it: ours must fail or report damage, never pass it as good.
                if ours.as_ref().is_ok_and(|d| d.damage.is_none()) {
                    failures.push(format!("{name}: read without damage, the reference rejects it"));
                }
                rejected += 1;
            }
            Some(want) => match ours {
                Ok(d) if d.damage.is_none() => {
                    let got = pam(&d.picture.view());
                    if got != want {
                        failures.push(format!("{name}: {}", first_difference(&got, &want)));
                        continue;
                    }
                    // Bands of 7 rows give the same picture.
                    let (w, h) = (d.picture.width, d.picture.height);
                    let joined = joined_bands(w, h, |f| {
                        read_bands(&data, &Limits::DEFAULT, 7, f).unwrap();
                    })
                    .unwrap();
                    if pam(&joined.view()) != want {
                        failures.push(format!("{name}: bands differ from the whole picture"));
                        continue;
                    }
                    identical += 1;
                }
                other => failures.push(format!("{name}: {:?}", other.map(|d| d.damage))),
            },
        }
    }
    eprintln!("PNG: {identical} identical, {rejected} rejected by the reference (and failed or damaged here), {} files", paths.len());
    assert!(failures.is_empty(), "{failures:#?}");
}

fn rgba(p: &PictureRef<'_>, x: usize, y: usize) -> [u16; 4] {
    let ch = p.format.layout.channels();
    let px: Vec<u16> = match (p.plane_u8(0), p.plane_u16(0)) {
        (Some(pl), _) => pl.row(y)[x * ch..x * ch + ch].iter().map(|&v| v as u16 * 257).collect(),
        (_, Some(pl)) => pl.row(y)[x * ch..x * ch + ch].to_vec(),
        _ => unreachable!(),
    };
    if ch == 2 { [px[0], px[0], px[0], px[1]] } else { [px[0], px[1], px[2], px[3]] }
}

/// The last canvas of an animation (the default image for files that aren't).
fn last_canvas(data: &[u8]) -> Option<(dovo_base::pixels::Picture, Vec<(u32, Dispose)>)> {
    let mut last = None;
    let mut frames = Vec::new();
    match read_frames(data, &Limits::DEFAULT, |f| {
        frames.push((f.control.delay_ms(), f.control.dispose));
        last = Some(f.canvas.to_picture());
        Flow::Continue
    }) {
        Ok(_) => last.map(|l| (l, frames)),
        Err(_) => read(data, &Limits::DEFAULT).ok().map(|d| (d.picture, frames)),
    }
}

#[test]
#[ignore]
fn conformance_apng_suite() {
    let env = env();
    let dir = env.suites.join("apng");
    let green = [0, 0xFFFF, 0, 0xFFFF];
    let all = |p: &PictureRef<'_>, ok: &dyn Fn([u16; 4]) -> bool| (0..p.height).all(|y| (0..p.width).all(|x| ok(rgba(p, x, y))));
    let mut checked = 0;
    for path in files(&dir, &["png"]) {
        let n: usize = path.file_stem().unwrap().to_str().unwrap().parse().unwrap();
        let data = std::fs::read(&path).unwrap();
        let Some((canvas, frames)) = last_canvas(&data) else {
            // Broken files (39 onward) may fail; they must not panic.
            assert!(n >= 39, "{n:03}: unreadable");
            continue;
        };
        let c = canvas.view();
        let ok = match n {
            0..=7 | 9..=11 | 13 | 16 | 17 | 20 | 21 | 24 | 36 | 37 => all(&c, &|p| p == green),
            8 | 12 | 14 | 18 => all(&c, &|p| p[3] == 0),
            15 => all(&c, &|p| p == [0, 0, 0xFFFF, 0xFFFF] || p[3] == 0) && !all(&c, &|p| p[3] != 0),
            19 => all(&c, &|p| p[3] < 0x1000),
            // 22 and 23 look "slightly dark green" and "nearly black" through their gamma chunks,
            // which readers pass on rather than apply: the samples are 90 % green over green and
            // 90 % red over red.
            22 => all(&c, &|p| p[0] == 0 && p[2] == 0 && p[1] > 0xE000 && p[1] < 0xFFFF && p[3] == 0xFFFF),
            23 => all(&c, &|p| p[1] == 0 && p[2] == 0 && p[0] > 0xE000 && p[0] < 0xFFFF && p[3] == 0xFFFF),
            33 | 38 => all(&c, &|p| p[0] < 0x1000 && p[1] < 0x1000 && p[2] > 0x1000 && p[2] < 0xC000),
            34 => all(&c, &|p| p[0] == p[1] && p[1] == p[2] && p[3] == 0xFFFF),
            35 => all(&c, &|p| p[0] == p[1] && p[1] == p[2] && p[0] > 0x1000 && p[0] < 0xF000),
            25..=28 => !frames.is_empty() && frames.iter().enumerate().all(|(i, f)| f.0 == [500, 1000][i % 2]),
            29 => frames.first().map(|f| f.0) == Some(0),
            // acTL's frame count disagrees with the fcTL chunks: not an animation, the default
            // image (green) as a still, in the probe too.
            47..=49 => {
                let p = crate::formats::probe::probe(&data).unwrap();
                frames.is_empty() && (p.frames, p.animated) == (1, false) && all(&c, &|p| p == green)
            }
            _ => true,
        };
        assert!(ok, "{n:03}: last canvas or delays wrong ({frames:?})");
        checked += 1;
    }
    let plays: Vec<u32> = (30..=32).map(|n| read_frames(&std::fs::read(dir.join(format!("{n:03}.png"))).unwrap(), &Limits::DEFAULT, |_| Flow::Continue).unwrap().0.plays).collect();
    assert_eq!(plays, [0, 1, 2]);
    eprintln!("APNG: {checked} files checked");
}

/// The APNG writer on the shared test animations: our reader and the first reference's APNG
/// reader must show exactly the source frames; size and time against the first reference's
/// writer (which also cuts frames to what changed).
#[test]
#[ignore = "needs DOVO_TEST_MEDIA and the first reference (python3 with the imaging library)"]
fn conformance_apng_write() {
    use std::process::Command;
    use std::time::Instant;

    use crate::conformance::animations;
    use crate::metadata::Metadata;

    let env = env();
    let mut failures = Vec::new();
    for (name, frames) in animations(&env) {
        let t = Instant::now();
        let mut w =
            super::AnimationWriter::new(frames[0].width, frames[0].height, 0, &Metadata::default(), &super::Options::default(), &Limits::DEFAULT).unwrap();
        for f in &frames {
            w.add(&f.view(), 70).unwrap();
        }
        let file = w.finish().unwrap();
        let ms = t.elapsed().as_secs_f64() * 1e3;
        let mut ours = Vec::new();
        read_frames(&file, &Limits::DEFAULT, |f| {
            ours.push(f.canvas.to_picture());
            Flow::Continue
        })
        .unwrap();
        if ours.len() != frames.len() || ours.iter().zip(&frames).any(|(a, b)| a.planes[0].data != b.planes[0].data) {
            failures.push(format!("{name}: our reader shows other frames"));
        }
        let path = std::env::temp_dir().join(format!("dovo-{}-{name}.png", std::process::id()));
        std::fs::write(&path, &file).unwrap();
        let raw = path.with_extension("rgba");
        // The source frames as raw RGBA, one after another.
        let want: Vec<u8> = frames.iter().flat_map(|f| f.plane_u8(0).unwrap().rows().flatten().copied().collect::<Vec<_>>()).collect();
        let input = path.with_extension("in.rgba");
        std::fs::write(&input, &want).unwrap();
        let theirs_file = path.with_extension("ref.png");
        let script = "import sys,time\nfrom PIL import Image\nim=Image.open(sys.argv[1])\nwith open(sys.argv[2],'wb') as o:\n  for i in range(im.n_frames):\n    im.seek(i); o.write(im.convert('RGBA').tobytes())\nw,h,n=int(sys.argv[5]),int(sys.argv[6]),int(sys.argv[7])\nd=open(sys.argv[4],'rb').read()\nfr=[Image.frombytes('RGBA',(w,h),d[i*w*h*4:(i+1)*w*h*4]) for i in range(n)]\nt=time.perf_counter()\nfr[0].save(sys.argv[3],save_all=True,append_images=fr[1:],duration=70,loop=0)\nprint((time.perf_counter()-t)*1e3)\n";
        let o = Command::new("python3")
            .args(["-P", "-E", "-c", script])
            .arg(&path)
            .arg(&raw)
            .arg(&theirs_file)
            .arg(&input)
            .args([frames[0].width.to_string(), frames[0].height.to_string(), frames.len().to_string()])
            .output()
            .unwrap();
        assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
        let decoded = std::fs::read(&raw).unwrap();
        if decoded != want {
            failures.push(format!("{name}: the reference reader shows other frames ({} bytes against {})", decoded.len(), want.len()));
        }
        let their_size = std::fs::metadata(&theirs_file).map(|m| m.len()).unwrap_or(0);
        println!(
            "{name}: {} bytes in {ms:.0} ms; the first reference's writer {their_size} bytes in {} ms",
            file.len(),
            String::from_utf8_lossy(&o.stdout).trim()
        );
        for p in [&path, &raw, &theirs_file, &input] {
            let _ = std::fs::remove_file(p);
        }
    }
    assert!(failures.is_empty(), "{failures:#?}");
}
