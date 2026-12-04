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
//!     imagetool png-encode <in.pam> <out.png> fast|default|best
//!                                                size and best-of-3 milliseconds
use std::time::Instant;

use dovo_base::compress::{deflate, inflate};
use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef};
use dovo_image::formats::detect::{ImageFormat, detect};
use dovo_image::formats::{Decoded, Error, Flow, gif, jpeg, png};
use dovo_image::metadata::Metadata;

fn decode(data: &[u8]) -> Result<Decoded, Error> {
    match detect(data) {
        Some(ImageFormat::Png | ImageFormat::Apng) => png::read(data, &Limits::DEFAULT),
        Some(ImageFormat::Gif) => gif::read(data, &Limits::DEFAULT),
        Some(ImageFormat::Jpeg) => jpeg::read(data, &Limits::DEFAULT),
        _ => Err(Error::Unsupported("format")),
    }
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
        _ => usage(),
    }
}

fn usage() -> ! {
    eprintln!("usage: imagetool deflate|inflate|decode|time-decode|png-encode ...");
    std::process::exit(2)
}
