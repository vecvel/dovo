//! Conformance runs of the BMP, ICO, TIFF and WebP readers (see `crate::conformance`).

use std::path::Path;

use dovo_base::pixels::Limits;

use crate::color::profile::Curve;
use crate::color::transfer::linear_to_srgb;
use crate::color::{Intent, Profile, Space, Transform};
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
/// Files that need their colour profile applied to look as the reference shows (see where they
/// are compared).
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
                // Its profile swaps the red and green colorants, on a power 2.2 curve. The reference
                // rendering only swaps the channels (taking the curve for sRGB's); the conversion also
                // maps the curve onto sRGB's, so it is compared with the reference's samples put
                // through that curve change, within one step.
                let profile = Profile::from_icc(d.metadata.icc.as_deref().expect("a profile")).unwrap();
                let t = Transform::new(&profile, &Space::Srgb.profile(), Intent::Perceptual).unwrap();
                let ours = rgba8_of(&t.apply(&d.picture.view(), &Limits::DEFAULT).unwrap().view());
                let Some((_, [Curve::Gamma(g), ..])) = profile.matrix() else { panic!("{name}: a power curve") };
                let mut want = png_rgba(&refs.join(wanted[0]));
                for p in &mut want.2 {
                    for v in &mut p[..3] {
                        *v = (linear_to_srgb((*v as f32 / 255.0).powf(*g as f32)) * 255.0).round() as u8;
                    }
                }
                match max_difference(&ours, &want) {
                    Some(d) if d <= 1 => near += 1,
                    d => failures.push(format!("{name}: converted by its profile, {d:?} from the reference's swap")),
                }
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
    eprintln!(
        "BMP suite: {exact} exact, {near} within one step (narrow fields, a profile), {} unsupported, {bad} bad files read without a crash",
        unsupported.len()
    );
    for u in &unsupported {
        eprintln!("  unsupported: {u}");
    }
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}

/// The reference reads 4x4-subsampled Y'CbCr through rows of a whole number of bytes: with 25
/// blocks of 18 bytes for 4 rows, a row is 112.5 bytes, rounded down, so each 16-row strip is read
/// 8 bytes short and the last block of each strip loses its last Y samples and both chroma
/// samples (it comes out green). True when that block is the only difference.
fn s44_short_strips(ours: &Pam, reference: &Pam) -> bool {
    let w = ours.width;
    (0..ours.samples.len()).filter(|&i| ours.samples[i] != reference.samples[i]).all(|i| {
        let (x, y) = (i / 3 % w, i / 3 / w);
        x >= w / 4 * 4 && (y % 16 >= 12 || y >= ours.height / 4 * 4)
    })
}

/// The reference loses its place in word-aligned CCITT rows (compression 32771) whenever a row
/// ends with 8 or more bits in its bit buffer, so it can't read the files its own writer makes.
/// True when our page equals the reference's reading of the same picture written with
/// byte-aligned rows (the generated `-rle` twin), which it reads right.
fn rlew_as_rle(env: &crate::conformance::Env, path: &std::path::Path, ours: &Pam) -> bool {
    let twin = path.with_file_name(path.file_name().unwrap().to_str().unwrap().replace("-rlew", "-rle"));
    let out = std::env::temp_dir().join(format!("dovo-tiff-rle-{}.pam", std::process::id()));
    let ok = std::process::Command::new(env.oracles.join("tiff_tool")).arg("decode").arg(&twin).arg(&out).status().is_ok_and(|s| s.success());
    let want = pams(&std::fs::read(&out).unwrap_or_default());
    let _ = std::fs::remove_file(&out);
    let _ = std::fs::remove_file(out.with_extension("pam.txt"));
    ok && want.first() == Some(ours)
}

/// Whether each JPEG chunk of the page decodes here exactly as the reference JPEG library's
/// plain-C build gives it (its SIMD build, which the TIFF reference uses, decodes some damaged
/// data differently).
fn jpeg_plain_c(env: &crate::conformance::Env, data: &[u8], page: &crate::formats::tiff::Page) -> bool {
    use crate::formats::jpeg::{self, ColourModel};
    let colour = if page.photometric == 6 { ColourModel::YCbCr } else { ColourModel::Rgb };
    let streams = crate::formats::tiff::jpeg_streams(data, page);
    !streams.is_empty()
        && streams.iter().enumerate().all(|(i, s)| {
            let path = std::env::temp_dir().join(format!("dovo-tiff-jpeg-{}-{i}.jpg", std::process::id()));
            std::fs::write(&path, s).unwrap();
            let want = crate::conformance::oracle_pam(env, "jpeg_dump_nosimd", &[], &path);
            let _ = std::fs::remove_file(&path);
            let ours = jpeg::read_embedded(s, colour, &Limits::DEFAULT).ok().map(|d| crate::conformance::pam(&d.picture.view()));
            want.is_some() && want == ours
        })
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

/// One picture of a PAM file (several may follow each other), samples widened to 16 bits.
#[derive(Debug, PartialEq, Eq)]
struct Pam {
    width: usize,
    height: usize,
    tuple: String,
    maxval: u32,
    samples: Vec<u16>,
}

/// The pictures of concatenated PAM files.
fn pams(mut b: &[u8]) -> Vec<Pam> {
    let mut out = Vec::new();
    while !b.is_empty() {
        let end = b.windows(7).position(|w| w == b"ENDHDR\n").expect("PAM header") + 7;
        let head = std::str::from_utf8(&b[..end]).unwrap();
        let field = |k: &str| head.lines().find_map(|l| l.strip_prefix(k).map(|v| v.trim().to_string())).unwrap();
        let (width, height, depth): (usize, usize, usize) =
            (field("WIDTH ").parse().unwrap(), field("HEIGHT ").parse().unwrap(), field("DEPTH ").parse().unwrap());
        let maxval: u32 = field("MAXVAL ").parse().unwrap();
        let n = width * height * depth;
        let body = &b[end..];
        let samples = if maxval > 255 {
            body[..2 * n].as_chunks::<2>().0.iter().map(|&c| u16::from_be_bytes(c)).collect()
        } else {
            body[..n].iter().map(|&v| v as u16).collect()
        };
        out.push(Pam { width, height, tuple: field("TUPLTYPE "), maxval, samples });
        b = &body[if maxval > 255 { 2 * n } else { n }..];
    }
    out
}

/// Our picture as the TIFF reference tool writes it. Palette pages come out 8-bit here when the
/// colour map allows it; the tool always gives them 16-bit (each 8-bit value times 257).
fn tiff_pam(p: &dovo_base::pixels::PictureRef<'_>, wide: bool) -> Pam {
    let mut pam = pams(&crate::conformance::pam(p)).remove(0);
    if wide && pam.maxval == 255 {
        pam.maxval = 65535;
        pam.samples.iter_mut().for_each(|v| *v *= 257);
    }
    pam
}

#[test]
#[ignore]
fn conformance_tiff() {
    use crate::formats::tiff;
    let env = env();
    let mut paths = crate::conformance::files(&env.suites.join("tiff-gen"), &["tif"]);
    paths.extend(crate::conformance::files(&env.suites.join("tiff-pics/libtiffpic"), &["tif"]));
    paths.extend(crate::conformance::files(&env.suites.join("tiff-pics/libtiffpic/depth"), &["tif"]));
    paths.extend(crate::conformance::files(&env.suites.join("tiff-fax"), &["tif"]));
    let mut damaged = crate::conformance::files(&env.suites.join("tiff-damaged"), &["tif"]);
    damaged.extend(crate::conformance::files(&env.suites.join("tiff-fax-damaged"), &["tif"]));
    let n_good = paths.len();
    paths.extend(damaged);
    let (mut pages_identical, mut files_identical, mut rejected, mut damaged_same) = (0, 0, 0, 0);
    let (mut unsupported, mut failures, mut known) = (Vec::new(), Vec::new(), Vec::new());
    let out = std::env::temp_dir().join(format!("dovo-tiff-{}.pam", std::process::id()));
    let txt = out.with_extension("pam.txt");
    for (i, path) in paths.iter().enumerate() {
        let name = path.strip_prefix(&env.suites).unwrap().display().to_string();
        let data = std::fs::read(path).unwrap();
        let _ = std::fs::remove_file(&out);
        let _ = std::fs::remove_file(&txt);
        let status = std::process::Command::new(env.oracles.join("tiff_tool")).arg("decode").arg(path).arg(&out).status().unwrap();
        let code = status.code().unwrap_or(-1);
        let want = pams(&std::fs::read(&out).unwrap_or_default());
        let lines: Vec<Vec<u64>> =
            std::fs::read_to_string(&txt).unwrap_or_default().lines().map(|l| l.split_whitespace().map(|v| v.parse().unwrap()).collect()).collect();
        let info = tiff::info(&data);
        let mut file_ok = code == 0;
        for (n, line) in lines.iter().enumerate() {
            let page_written = n < want.len();
            let ours = info.as_ref().ok().and_then(|i| i.pages.get(n));
            let Some(page) = ours else {
                if page_written {
                    failures.push(format!("{name} page {n}: not found ({:?})", info.as_ref().err()));
                }
                file_ok = false;
                continue;
            };
            let stored = [page.width as u64, page.height as u64, page.samples as u64, page.bits as u64, page.sample_format as u64, page.photometric as u64];
            if stored[..] != line[..6] {
                failures.push(format!("{name} page {n}: fields {stored:?}, the reference {line:?}"));
            }
            let decoded = tiff::read_page(&data, n, &Limits::DEFAULT);
            if !page_written {
                // The reference rejects the page (exit 1) or doesn't convert its kind (exit 3).
                match (&decoded, code) {
                    (Err(Error::Unsupported(why)), 3) => unsupported.push(format!("{name}: {why}")),
                    (Ok(d), 1)
                        if page.compression == 32771 && i < n_good && d.damage.is_none() && rlew_as_rle(&env, path, &tiff_pam(&d.picture.view(), false)) =>
                    {
                        known.push(format!("{name}: the reference's word alignment (it rejects the file)"))
                    }
                    (Ok(d), 1) if d.damage.is_some() => {}
                    (Err(_), 1) => {}
                    (Ok(d), _) if d.damage.is_none() && code == 1 && i >= n_good => {
                        failures.push(format!("{name} page {n}: read without damage, the reference rejects it"))
                    }
                    (other, _) => failures.push(format!("{name} page {n}: exit {code}, ours {:?}", other.as_ref().map(|d| d.damage))),
                }
                continue;
            }
            let alpha = match page.alpha {
                Some(dovo_base::pixels::Alpha::Premultiplied) => 1,
                Some(dovo_base::pixels::Alpha::Straight) => 2,
                None => 0,
            };
            if (alpha, page.orientation as u64) != (line[6], line[7].clamp(1, 8)) {
                failures.push(format!("{name} page {n}: alpha/orientation {alpha} {:?}, the reference {line:?}", page.orientation));
            }
            match decoded {
                Ok(d) => {
                    let got = tiff_pam(&d.picture.view(), want[n].maxval > 255);
                    if got != want[n] && name.ends_with("k03-ycbcr-s44.tif") && s44_short_strips(&got, &want[n]) {
                        known.push(format!("{name}: the reference's last block of each strip"));
                        continue;
                    }
                    if got != want[n] && page.compression == 32771 && i < n_good && rlew_as_rle(&env, path, &got) && d.damage.is_none() {
                        known.push(format!("{name}: the reference's word alignment"));
                        continue;
                    }
                    if got != want[n] && page.compression == 7 && jpeg_plain_c(&env, &data, page) {
                        known.push(format!("{name}: identical to the reference JPEG library's plain-C path"));
                        continue;
                    }
                    if got != want[n] {
                        let at = got.samples.iter().zip(&want[n].samples).position(|(a, b)| a != b);
                        failures.push(format!(
                            "{name} page {n}: {}x{} {} max {} vs {}x{} {} max {}, first difference at sample {at:?}",
                            got.width, got.height, got.tuple, got.maxval, want[n].width, want[n].height, want[n].tuple, want[n].maxval
                        ));
                        file_ok = false;
                        continue;
                    }
                    if d.damage.is_some() {
                        if i < n_good {
                            failures.push(format!("{name} page {n}: damage {:?} in a file the reference reads", d.damage));
                        }
                        damaged_same += 1;
                        file_ok = false;
                    } else {
                        pages_identical += 1;
                    }
                }
                Err(Error::Unsupported(why)) => {
                    unsupported.push(format!("{name}: {why}"));
                    file_ok = false;
                }
                Err(e) => {
                    failures.push(format!("{name} page {n}: {e:?}"));
                    file_ok = false;
                }
            }
        }
        if code != 0 {
            rejected += 1;
        }
        if lines.is_empty() && info.as_ref().is_ok_and(|i| i.pages.iter().any(|p| p.format.is_ok())) && i < n_good {
            failures.push(format!("{name}: the reference reads no page"));
        }
        if file_ok {
            files_identical += 1;
            // The main page in bands of 7 rows is the same picture.
            let main = tiff::read(&data, &Limits::DEFAULT).unwrap();
            let joined = crate::conformance::joined_bands(main.picture.width, main.picture.height, |f| {
                tiff::read_bands(&data, &Limits::DEFAULT, 7, f).unwrap();
            })
            .unwrap();
            if joined != main.picture {
                failures.push(format!("{name}: bands differ"));
            }
        }
    }
    let _ = std::fs::remove_file(&out);
    let _ = std::fs::remove_file(&txt);
    // Metadata: the profile, packet and tags as the generator wrote them, kept through our writer.
    let data = std::fs::read(env.suites.join("tiff-gen/k03-meta-icc-xmp-exif.tif")).unwrap();
    let d = tiff::read(&data, &Limits::DEFAULT).unwrap();
    let m = &d.metadata;
    let icc = m.icc.as_ref().expect("profile");
    assert_eq!((icc.len(), u32::from_be_bytes([icc[0], icc[1], icc[2], icc[3]]) as usize, &icc[36..40]), (3144, 3144, &b"acsp"[..]));
    assert!(m.xmp.as_ref().expect("packet").starts_with(b"<?xpacket begin="));
    let exif = m.exif.as_ref().expect("tags");
    let has = |b: &[u8], what: &[u8]| b.windows(what.len()).filter(|w| *w == what).count();
    assert_eq!((has(exif, b"2026:12:04 12:00:00"), has(exif, b"generated test picture"), has(exif, b"0232")), (2, 1, 1), "EXIF tags");
    let again = tiff::read(&tiff::write(&[d.picture.view()], m, &tiff::Options::default()).unwrap(), &Limits::DEFAULT).unwrap();
    assert_eq!((&again.metadata.icc, &again.metadata.xmp), (&m.icc, &m.xmp));
    let exif2 = again.metadata.exif.unwrap();
    assert_eq!((has(&exif2, b"2026:12:04 12:00:00"), has(&exif2, b"generated test picture"), has(&exif2, b"0232")), (2, 1, 1), "EXIF tags written back");
    assert_eq!(again.picture, d.picture);
    eprintln!(
        "TIFF conformance: {} files, {files_identical} identical in every page ({pages_identical} pages), {damaged_same} damaged pages identical as far as the reference goes, {rejected} rejected or partly rejected by the reference",
        paths.len()
    );
    for k in &known {
        eprintln!("  known reference difference: {k}");
    }
    for u in &unsupported {
        eprintln!("  unsupported: {u}");
    }
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}

/// Pictures for the writer runs: Kodak pictures as gray, RGB and RGBA at 8 and 16 bits.
fn writer_pictures(env: &crate::conformance::Env) -> Vec<(String, dovo_base::pixels::Picture)> {
    use dovo_base::pixels::{Format, Layout, Picture};
    let mut out = Vec::new();
    for k in ["kodim01", "kodim05", "kodim13", "kodim23"] {
        let d = png::read(&std::fs::read(env.suites.join(format!("kodak/{k}.png"))).unwrap(), &Limits::DEFAULT).unwrap();
        let src = d.picture.plane_u8(0).unwrap();
        let (w, h) = (d.picture.width, d.picture.height);
        let rgb: Vec<u8> = (0..h).flat_map(|y| src.row(y)[..w * 3].to_vec()).collect();
        let px = |x: usize, y: usize, c: usize| rgb[(y * w + x) * 3 + c];
        for (layout, bits) in [(Layout::Gray, 8), (Layout::Rgb, 8), (Layout::Rgba, 8), (Layout::Gray, 16), (Layout::Rgb, 16), (Layout::Rgba, 16)] {
            let ch = layout.channels();
            // 16-bit: the 8-bit value widened, plus a little fine detail the 8-bit one hasn't.
            let sample = |x: usize, y: usize, c: usize| -> u16 {
                let v = match (layout, c) {
                    (Layout::Gray, _) => ((px(x, y, 0) as u32 * 77 + px(x, y, 1) as u32 * 150 + px(x, y, 2) as u32 * 29) >> 8) as u8,
                    (_, 3) => px(x, y, 1) ^ px(x, y, 2),
                    _ => px(x, y, c),
                };
                if bits == 8 { v as u16 } else { (v as u16 * 257) ^ ((x * 7 + y * 3 + c) % 61) as u16 }
            };
            let samples: Vec<u16> = (0..h).flat_map(|y| (0..w).flat_map(move |x| (0..ch).map(move |c| (x, y, c)))).map(|(x, y, c)| sample(x, y, c)).collect();
            let f = Format::new(layout, bits);
            let p =
                if bits == 8 { Picture::from_u8(w, h, f, samples.iter().map(|&v| v as u8).collect()) } else { Picture::from_u16(w, h, f, samples) }.unwrap();
            out.push((format!("{k}-{layout:?}{bits}"), p));
        }
    }
    out
}

/// Our TIFF writer against the reference library: every file we write reads back there exactly,
/// every file it writes reads here exactly, and the sizes side by side.
#[test]
#[ignore]
fn conformance_tiff_writer() {
    use crate::formats::tiff::{self, Compression, Options};
    let env = env();
    let dir = std::env::temp_dir().join(format!("dovo-tiff-writer-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut failures = Vec::new();
    let modes = [
        ("none", Compression::None, false),
        ("lzw", Compression::Lzw, false),
        ("lzw-pred", Compression::Lzw, true),
        ("deflate", Compression::Deflate, false),
        ("deflate-pred", Compression::Deflate, true),
    ];
    let mut sizes = vec![(0usize, 0usize); modes.len()];
    let mut n = 0;
    for (name, p) in writer_pictures(&env) {
        let source = crate::conformance::pam(&p.view());
        let pam_path = dir.join("in.pam");
        std::fs::write(&pam_path, &source).unwrap();
        for (m, &(mode, compression, predictor)) in modes.iter().enumerate() {
            // Ours, read by the reference.
            let ours = tiff::write(&[p.view()], &crate::metadata::Metadata::default(), &Options { compression, predictor, ..Options::default() }).unwrap();
            let ours_path = dir.join("ours.tif");
            std::fs::write(&ours_path, &ours).unwrap();
            match crate::conformance::oracle_pam(&env, "tiff_tool", &["decode"], &ours_path) {
                Some(back) if back == source => {}
                other => failures.push(format!(
                    "{name} {mode}: the reference reads ours {}",
                    other.map_or("as damaged".into(), |b| crate::conformance::first_difference(&b, &source))
                )),
            }
            // Theirs, read by us.
            let theirs_path = dir.join("theirs.tif");
            let status =
                std::process::Command::new(env.oracles.join("tiff_tool")).args(["encode"]).arg(&pam_path).arg(&theirs_path).arg(mode).output().unwrap();
            assert!(status.status.success(), "{name} {mode}: reference encode");
            let theirs = std::fs::read(&theirs_path).unwrap();
            match tiff::read(&theirs, &Limits::DEFAULT) {
                Ok(d) if d.damage.is_none() && d.picture == p => {}
                other => failures.push(format!("{name} {mode}: ours reads the reference's file as {:?}", other.map(|d| (d.damage, d.picture == p)))),
            }
            sizes[m].0 += ours.len();
            sizes[m].1 += theirs.len();
        }
        n += 1;
    }
    let _ = std::fs::remove_dir_all(&dir);
    eprintln!("TIFF writer: {n} pictures, each mode read back exactly both ways; total sizes (ours / reference):");
    for ((mode, _, _), (a, b)) in modes.iter().zip(&sizes) {
        eprintln!("  {mode:13} {a:>10} / {b:>10} ({:+.1} %)", (*a as f64 / *b as f64 - 1.0) * 100.0);
    }
    assert!(failures.is_empty(), "{} failures: {failures:#?}", failures.len());
}
