//! Measurement and oracle-comparison commands for the image engine (tool/image/oracle.py drives
//! them):
//!
//!     imagetool deflate <file> <level> [out]   size and best-of-5 milliseconds, zlib framing
//!     imagetool inflate <file.z> [expected]    inflate (and compare), best-of-5 milliseconds
//!     imagetool decode <file> <out.pam>         the picture as PAM (GIF: every frame's canvas,
//!                                                concatenated, delays and disposals in
//!                                                <out.pam>.txt); exit 1 when unreadable, 3 when
//!                                                read with damage
//!     imagetool time-decode <file> <runs>       best-of milliseconds
//!     imagetool time-bands <file.jpg> <runs>    best-of milliseconds decoding in bands of 16
//!                                                rows, nothing kept (as a row-reading decoder)
//!     imagetool png-encode <in.pam> <out.png> fast|default|best
//!                                                size and best-of-3 milliseconds
//!     imagetool jpeg-encode <in.pam> <out.jpg> <quality> 444|422|420 base|base-std|prog std|perc
//!                                                size and best-of-3 milliseconds
//!     imagetool tiff-encode <in.pam> <out.tif> none|lzw|lzw-pred|deflate|deflate-pred
//!                                                size and best-of-3 milliseconds
//!     imagetool ssim <a.pam> <b.pam>            SSIM (11x11 Gaussian window) of Y', Cb and Cr
//!                                                (BT.601), weighted 6:1:1
//!     imagetool cutout <picture.pam> <subject.pam> <text.pam|-> <out.pam> [keep-text]
//!                                                the subject's matte as the cut-out makes it
//!                                                from the platform's subject matte and text
//!                                                lines (saved by scripts/cutout_bench), and
//!                                                milliseconds
use std::time::Instant;

use dovo_base::compress::{deflate, inflate};
use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef};
use dovo_image::compose::Path;
use dovo_image::formats::detect::{ImageFormat, detect};
use dovo_image::formats::{Decoded, Error, Flow, gif, jpeg, png, tiff};
use dovo_image::metadata::Metadata;
use dovo_image::recipe::{self, Platform, TextAlign};

fn decode(data: &[u8]) -> Result<Decoded, Error> {
    dovo_image::formats::read(data, &Limits::DEFAULT)
}

fn write_pam(path: &str, p: &PictureRef<'_>) {
    let (depth, tuple) = match p.format.layout {
        Layout::Gray => (1, "GRAYSCALE"),
        Layout::GrayAlpha => (2, "GRAYSCALE_ALPHA"),
        Layout::Rgb => (3, "RGB"),
        Layout::Rgba => (4, "RGB_ALPHA"),
        Layout::Cmyk => (4, "CMYK"),
        other => panic!("no PAM for {other:?}"),
    };
    let maxval = p.format.max_value();
    let mut out = format!("P7\nWIDTH {}\nHEIGHT {}\nDEPTH {depth}\nMAXVAL {maxval}\nTUPLTYPE {tuple}\nENDHDR\n", p.width, p.height).into_bytes();
    if let Some(plane) = p.plane_u8(0) {
        for row in plane.rows() {
            out.extend_from_slice(row);
        }
    } else if let Some(plane) = p.plane_u16(0) {
        for row in plane.rows() {
            out.extend(row.iter().flat_map(|v| v.to_be_bytes()));
        }
    }
    std::fs::write(path, out).expect("write PAM");
}

fn read_pam(path: &str) -> Picture {
    let data = std::fs::read(path).expect("read PAM");
    let end = data.windows(7).position(|w| w == b"ENDHDR\n").expect("PAM header") + 7;
    let head = std::str::from_utf8(&data[..end]).expect("PAM header text");
    let field = |name: &str| -> usize {
        let line = head.lines().find(|l| l.starts_with(name)).expect("PAM field");
        line[name.len()..].trim().parse().expect("PAM number")
    };
    let (w, h, depth, maxval) = (field("WIDTH"), field("HEIGHT"), field("DEPTH"), field("MAXVAL"));
    let layout = [Layout::Gray, Layout::GrayAlpha, Layout::Rgb, Layout::Rgba][depth - 1];
    let body = &data[end..];
    if maxval > 255 {
        let samples = body.as_chunks::<2>().0.iter().map(|&b| u16::from_be_bytes(b)).collect();
        Picture::from_u16(w, h, Format::new(layout, 16), samples).expect("PAM size")
    } else {
        Picture::from_u8(w, h, Format::new(layout, 8), body[..w * h * depth].to_vec()).expect("PAM size")
    }
}

/// The platform's answers read from files, for the cut-out run off the device.
struct Saved {
    subject: Picture,
    text: Option<Picture>,
}

impl Platform for Saved {
    fn decode(&self, _: &[u8], _: usize) -> Result<Decoded, recipe::Error> {
        Err(recipe::Error::Unsupported("reading this format"))
    }
    fn encode_heic(&self, _: &PictureRef<'_>, _: &Metadata, _: u8) -> Result<Vec<u8>, recipe::Error> {
        Err(recipe::Error::Unsupported("writing HEIC"))
    }
    fn subject_matte(&self, _: &PictureRef<'_>) -> Result<Picture, recipe::Error> {
        Ok(self.subject.clone())
    }
    fn text_regions(&self, _: &PictureRef<'_>) -> Result<Picture, recipe::Error> {
        self.text.clone().ok_or(recipe::Error::Unsupported("finding text"))
    }
    fn text_path(&self, _: &str, _: &str, _: f64, _: f64, _: TextAlign) -> Result<Path, recipe::Error> {
        Err(recipe::Error::Unsupported("text"))
    }
}

fn best_of<T>(runs: usize, mut f: impl FnMut() -> T) -> (T, f64) {
    let mut best = f64::MAX;
    let mut out = None;
    for _ in 0..runs {
        let t = Instant::now();
        let v = f();
        best = best.min(t.elapsed().as_secs_f64() * 1e3);
        out = Some(v);
    }
    (out.expect("one run"), best)
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let arg = |i: usize| args.get(i).map(String::as_str).unwrap_or_else(|| usage());
    match arg(0) {
        "deflate" => {
            let data = std::fs::read(arg(1)).expect("read input");
            let level: u8 = arg(2).parse().expect("level");
            let (z, ms) = best_of(5, || deflate::deflate_zlib(&data, level));
            println!("{} {:.3}", z.len(), ms);
            if let Some(out) = args.get(3) {
                std::fs::write(out, &z).expect("write output");
            }
        }
        "inflate" => {
            let z = std::fs::read(arg(1)).expect("read input");
            let run = || {
                let mut inf = inflate::Inflater::new(&z, inflate::Framing::Zlib, u64::MAX);
                let mut out = Vec::new();
                let mut piece = vec![0u8; 1 << 20];
                loop {
                    let n = inf.read(&mut piece).expect("valid stream");
                    if n == 0 {
                        break;
                    }
                    out.extend_from_slice(&piece[..n]);
                }
                (out, inf.finished())
            };
            let ((out, finished), ms) = best_of(5, run);
            if let Some(expected) = args.get(2) {
                let want = std::fs::read(expected).expect("read expected");
                if out != want || !finished {
                    println!("differs");
                    std::process::exit(1);
                }
            }
            println!("{:.3}", ms);
        }
        "decode" if detect(&std::fs::read(arg(1)).expect("read input")) == Some(ImageFormat::Gif) => {
            let data = std::fs::read(arg(1)).expect("read input");
            let mut pam = Vec::new();
            let mut txt = String::new();
            let result = gif::read_frames(&data, &Limits::DEFAULT, |f| {
                let tmp = std::env::temp_dir().join(format!("imagetool-{}.pam", std::process::id()));
                write_pam(tmp.to_str().expect("path"), &f.canvas);
                pam.extend(std::fs::read(&tmp).expect("read back"));
                let _ = std::fs::remove_file(tmp);
                let dispose = match f.info.dispose {
                    gif::Dispose::Keep => 0,
                    gif::Dispose::Background => 1,
                    gif::Dispose::Previous => 2,
                };
                txt += &format!("{} {} {}\n", f.info.delay_cs, dispose, f.info.transparent.map_or(-1, i32::from));
                Flow::Continue
            });
            match result {
                Ok((_, damage)) => {
                    std::fs::write(arg(2), pam).expect("write PAM");
                    std::fs::write(format!("{}.txt", arg(2)), txt).expect("write frame list");
                    if let Some(e) = damage {
                        eprintln!("damaged: {e:?}");
                        std::process::exit(3);
                    }
                }
                Err(e) => {
                    eprintln!("error: {e:?}");
                    std::process::exit(1);
                }
            }
        }
        "decode" => {
            let data = std::fs::read(arg(1)).expect("read input");
            match decode(&data) {
                Ok(d) => {
                    write_pam(arg(2), &d.picture.view());
                    if let Some(e) = d.damage {
                        eprintln!("damaged: {e:?}");
                        std::process::exit(3);
                    }
                }
                Err(e) => {
                    eprintln!("error: {e:?}");
                    std::process::exit(1);
                }
            }
        }
        "time-decode" => {
            let data = std::fs::read(arg(1)).expect("read input");
            let runs: usize = arg(2).parse().expect("runs");
            let (_, ms) = best_of(runs, || decode(&data).expect("readable"));
            println!("{ms:.3}");
        }
        "time-bands" => {
            let data = std::fs::read(arg(1)).expect("read input");
            let runs: usize = arg(2).parse().expect("runs");
            let (_, ms) = best_of(runs, || jpeg::read_bands(&data, &Limits::DEFAULT, 16, |_| Flow::Continue).expect("readable"));
            println!("{ms:.3}");
        }
        "png-encode" => {
            let p = read_pam(arg(1));
            let effort = match arg(3) {
                "fast" => png::Effort::Fast,
                "default" => png::Effort::Default,
                "best" => png::Effort::Best,
                _ => usage(),
            };
            let options = png::Options { effort, ..png::Options::default() };
            let runs = if effort == png::Effort::Best { 1 } else { 3 };
            let (file, ms) = best_of(runs, || png::write(&p.view(), &Metadata::default(), &options).expect("writable"));
            std::fs::write(arg(2), &file).expect("write output");
            println!("{} {ms:.3}", file.len());
        }
        "tiff-encode" => {
            let p = read_pam(arg(1));
            let (compression, predictor) = match arg(3) {
                "none" => (tiff::Compression::None, false),
                "lzw" => (tiff::Compression::Lzw, false),
                "lzw-pred" => (tiff::Compression::Lzw, true),
                "deflate" => (tiff::Compression::Deflate, false),
                "deflate-pred" => (tiff::Compression::Deflate, true),
                _ => usage(),
            };
            let options = tiff::Options { compression, predictor, ..tiff::Options::default() };
            let (out, ms) = best_of(3, || tiff::write(&[p.view()], &Metadata::default(), &options).expect("encode"));
            std::fs::write(arg(2), &out).expect("write output");
            println!("{} {:.3}", out.len(), ms);
        }
        "jpeg-encode" => {
            let p = read_pam(arg(1));
            let subsampling = match arg(4) {
                "444" => jpeg::Subsampling::S444,
                "422" => jpeg::Subsampling::S422,
                "420" => jpeg::Subsampling::S420,
                _ => usage(),
            };
            let (progressive, optimize) = match arg(5) {
                "base" => (false, true),
                "base-std" => (false, false),
                "prog" => (true, true),
                _ => usage(),
            };
            let tuning = if arg(6) == "perc" { jpeg::Tuning::Perceptual } else { jpeg::Tuning::Standard };
            let quality: u8 = arg(3).parse().expect("quality");
            let options = jpeg::Options { quality, subsampling, progressive, optimize, tuning, ..jpeg::Options::default() };
            let (file, ms) = best_of(3, || jpeg::write(&p.view(), &Metadata::default(), &options).expect("writable"));
            std::fs::write(arg(2), &file).expect("write output");
            println!("{} {ms:.3}", file.len());
        }
        "cutout" => {
            let picture = read_pam(arg(1));
            let saved = Saved { subject: read_pam(arg(2)), text: (arg(3) != "-").then(|| read_pam(arg(3))) };
            let keep_text = args.get(5).is_some_and(|a| a == "keep-text");
            let t = Instant::now();
            let matte = dovo_image::subject::matte(&saved, &picture, keep_text).expect("cut-out");
            println!("{:.1}", t.elapsed().as_secs_f64() * 1e3);
            write_pam(arg(4), &matte.view());
        }
        "ssim" => println!("{:.6}", ssim(&read_pam(arg(1)), &read_pam(arg(2)))),
        _ => usage(),
    }
}

/// Y', Cb and Cr (BT.601, full range) of an 8-bit gray or RGB picture, as floats (gray: Y' only).
fn planes(p: &Picture) -> Vec<Vec<f64>> {
    let plane = p.plane_u8(0).expect("8-bit picture");
    let ch = p.format.layout.channels();
    let mut out = vec![Vec::with_capacity(p.width * p.height); if ch < 3 { 1 } else { 3 }];
    for y in 0..p.height {
        for px in plane.row(y)[..p.width * ch].chunks_exact(ch) {
            if ch < 3 {
                out[0].push(px[0] as f64);
                continue;
            }
            let (r, g, b) = (px[0] as f64, px[1] as f64, px[2] as f64);
            out[0].push(0.299 * r + 0.587 * g + 0.114 * b);
            out[1].push(128.0 - 0.168736 * r - 0.331264 * g + 0.5 * b);
            out[2].push(128.0 + 0.5 * r - 0.418688 * g - 0.081312 * b);
        }
    }
    out
}

/// Structural similarity of two pictures: per plane, the mean over 11x11 Gaussian windows (sigma
/// 1.5) at every position where the window fits (K1 0.01, K2 0.03); planes weighted 6:1:1.
fn ssim(a: &Picture, b: &Picture) -> f64 {
    assert_eq!((a.width, a.height), (b.width, b.height), "same size");
    let (pa, pb) = (planes(a), planes(b));
    if pa.len() == 1 {
        return plane_ssim(&pa[0], &pb[0], a.width, a.height);
    }
    let s: Vec<f64> = (0..3).map(|i| plane_ssim(&pa[i], &pb[i], a.width, a.height)).collect();
    (6.0 * s[0] + s[1] + s[2]) / 8.0
}

fn plane_ssim(x: &[f64], y: &[f64], w: usize, h: usize) -> f64 {
    let g: Vec<f64> = (0..11).map(|i| (-((i as f64 - 5.0).powi(2)) / (2.0 * 1.5 * 1.5)).exp()).collect();
    let sum: f64 = g.iter().sum();
    let g: Vec<f64> = g.iter().map(|v| v / sum).collect();
    // Separable blur over the positions where the window fits.
    let blur = |src: &[f64]| -> Vec<f64> {
        let (ow, oh) = (w.saturating_sub(10), h.saturating_sub(10));
        let mut tmp = vec![0.0; ow * h];
        for r in 0..h {
            for c in 0..ow {
                tmp[r * ow + c] = (0..11).map(|k| g[k] * src[r * w + c + k]).sum();
            }
        }
        let mut out = vec![0.0; ow * oh];
        for r in 0..oh {
            for c in 0..ow {
                out[r * ow + c] = (0..11).map(|k| g[k] * tmp[(r + k) * ow + c]).sum();
            }
        }
        out
    };
    let prod = |p: &[f64], q: &[f64]| p.iter().zip(q).map(|(a, b)| a * b).collect::<Vec<f64>>();
    let (mx, my) = (blur(x), blur(y));
    let (sxx, syy, sxy) = (blur(&prod(x, x)), blur(&prod(y, y)), blur(&prod(x, y)));
    let (c1, c2) = ((0.01f64 * 255.0).powi(2), (0.03f64 * 255.0).powi(2));
    let n = mx.len().max(1) as f64;
    (0..mx.len())
        .map(|i| {
            let (vx, vy, cxy) = (sxx[i] - mx[i] * mx[i], syy[i] - my[i] * my[i], sxy[i] - mx[i] * my[i]);
            ((2.0 * mx[i] * my[i] + c1) * (2.0 * cxy + c2)) / ((mx[i] * mx[i] + my[i] * my[i] + c1) * (vx + vy + c2))
        })
        .sum::<f64>()
        / n
}

fn usage() -> ! {
    eprintln!("usage: imagetool deflate|inflate|decode|time-decode|png-encode|jpeg-encode|cutout|ssim ...");
    std::process::exit(2)
}
