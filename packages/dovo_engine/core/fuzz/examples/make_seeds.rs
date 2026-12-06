//! Writes seed inputs for the fuzz targets.
//!
//!   make_seeds synth <out>            our own synthesized files and decoder configurations
//!   make_seeds media <media-dir> <out> local test media: small files (or the head of larger
//!                                      ones) for the readers, and each track's configuration
//!                                      and first packets for the decoders
//!
//! Every file is tried with every reader target; the first container reader that opens it also
//! yields the decoder seeds. Still pictures seed the image targets (and their metadata blocks
//! `image_metadata`), and the head of every file the deflate targets. Seeds land in
//! `<out>/<target>/<hash>`.

use std::collections::HashMap;
use std::fs;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};

use dovo_av::types::{Packet, Track};
use dovo_base::compress::deflate;
use dovo_base::pixels::{Format, Layout, Picture};
use dovo_core_fuzz::{
    DECODER_TARGETS, ELEMENTARY_EXTS, FONT_TARGETS, IMAGE_TARGETS, OP_DTS, OP_KEYFRAME, READER_TARGETS, encode_header, encode_packet, open_reader, takes_ext, variant_of,
};
use dovo_image::color::Space;
use dovo_image::formats::detect::{self, ImageFormat};
use dovo_image::formats::{bmp, ico, jpeg, png, tiff};
use dovo_image::metadata::{Metadata, Orientation, exif};

/// Reader seeds: whole files up to this size, the head of larger ones.
const READER_SEED_MAX: usize = 192 * 1024;
/// Decoder seeds stop adding packets past this size.
const DECODER_SEED_MAX: usize = 64 * 1024;
/// Media files larger than this are skipped.
const MEDIA_MAX: u64 = 32 << 20;
/// Deflate seeds: the head of each file.
const DEFLATE_SEED_MAX: usize = 4 * 1024;
/// JPEG seeds: whole files up to this size, the head of larger ones (a JPEG's every byte is
/// decoded, read whole, in bands and written back, so large seeds slow every run).
const JPEG_SEED_MAX: usize = 64 * 1024;
/// Seeds per target and source kind, so one large folder of one format doesn't swamp a corpus.
const SEEDS_PER_TARGET: usize = 120;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut out = Seeds::default();
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["synth", dir] => {
            out.root = PathBuf::from(dir);
            synth(&mut out);
        }
        ["media", media, dir] => {
            out.root = PathBuf::from(dir);
            let mut files = Vec::new();
            walk(Path::new(media), &mut files);
            files.sort();
            for f in files {
                let Ok(bytes) = fs::read(&f) else { continue };
                let ext = f.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
                out.add_file(&bytes, &ext, &f.display().to_string());
            }
        }
        _ => {
            eprintln!("usage: make_seeds synth <out> | make_seeds media <media-dir> <out>");
            std::process::exit(2);
        }
    }
    let mut counts: Vec<_> = out.counts.iter().collect();
    counts.sort();
    for (target, n) in counts {
        println!("{n:5}  {target}");
    }
    let all: Vec<&str> = READER_TARGETS
        .iter()
        .copied()
        .chain(DECODER_TARGETS.iter().map(|t| t.name))
        .chain(IMAGE_TARGETS.iter().copied())
        .chain(FONT_TARGETS.iter().copied())
        .collect();
    let missing: Vec<&str> = all.into_iter().filter(|t| !out.counts.contains_key(*t)).collect();
    if !missing.is_empty() {
        println!("no seeds: {}", missing.join(" "));
    }
}

fn walk(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for e in entries.flatten() {
        let p = e.path();
        let Ok(meta) = e.metadata() else { continue };
        if meta.is_dir() {
            walk(&p, out);
        } else if meta.len() > 0 && meta.len() <= MEDIA_MAX {
            out.push(p);
        }
    }
}

#[derive(Default)]
struct Seeds {
    root: PathBuf,
    counts: HashMap<String, usize>,
}

impl Seeds {
    fn write(&mut self, target: &str, data: &[u8]) {
        let n = self.counts.entry(target.to_string()).or_default();
        if *n >= SEEDS_PER_TARGET {
            return;
        }
        let dir = self.root.join(target);
        fs::create_dir_all(&dir).expect("seed folder");
        let path = dir.join(format!("{:016x}", fnv(data)));
        if !path.exists() {
            fs::write(path, data).expect("seed write");
            *n += 1;
        }
    }

    /// Adds `bytes` (a file with extension `ext`) to every reader target that opens it, and its
    /// tracks to the decoder targets.
    fn add_file(&mut self, bytes: &[u8], ext: &str, name: &str) {
        let head = &bytes[..bytes.len().min(READER_SEED_MAX)];
        self.add_font(bytes);
        self.add_image(bytes);
        self.add_pdf(bytes);
        let ext_byte = ELEMENTARY_EXTS.iter().position(|e| *e == ext).unwrap_or(0) as u8;
        let mut decoded = false;
        for &target in READER_TARGETS {
            let input = |data: &[u8]| -> Vec<u8> { if takes_ext(target) { [&[ext_byte][..], data].concat() } else { data.to_vec() } };
            let full = input(bytes);
            let opened = catch_unwind(AssertUnwindSafe(|| {
                let mut reader = open_reader(target, &full)?;
                let tracks = reader.tracks().to_vec();
                let mut packets = Vec::new();
                if !decoded {
                    while packets.len() < 4000 {
                        let Some(p) = reader.next_packet() else { break };
                        packets.push(p);
                    }
                }
                Some((tracks, packets))
            }));
            match opened {
                Ok(Some((tracks, packets))) => {
                    self.write(target, &input(head));
                    if !decoded {
                        decoded = true;
                        self.add_tracks(&tracks, &packets);
                    }
                }
                Ok(None) => {}
                Err(_) => eprintln!("{target} panicked reading {name}"),
            }
        }
    }

    /// A font file (whole, up to the reader seed size) to the font target of its kind.
    fn add_font(&mut self, bytes: &[u8]) {
        use dovo_font::container::{Kind, detect};
        if bytes.len() > READER_SEED_MAX {
            return;
        }
        match detect(bytes) {
            Some(Kind::TrueType | Kind::OpenTypeCff | Kind::Collection | Kind::Woff) => self.write("font_sfnt", bytes),
            Some(Kind::Woff2) => self.write("font_woff2", bytes),
            Some(Kind::Cff) => self.write("font_cff", &[&[0u8][..], bytes].concat()),
            Some(Kind::Type1) => self.write("font_type1", bytes),
            None => {}
        }
    }

    /// A still picture (the head of a large one) to its format's target, and its metadata blocks
    /// to `image_metadata`; the head of any file to the deflate targets, compressed at a level its
    /// hash picks for `compress_inflate`.
    /// A small PDF to the PDF targets, and its first streams (with their filter picked) to
    /// `pdf_filters`.
    fn add_pdf(&mut self, bytes: &[u8]) {
        if bytes.len() > READER_SEED_MAX || dovo_pdf::xref::header_offset(&bytes[..bytes.len().min(1024)]).is_none() {
            return;
        }
        let Ok(doc) = dovo_pdf::Document::open(bytes.to_vec(), "") else {
            // Encrypted with a password we don't know, or past repair: still a reader seed.
            self.write("pdf_xref", bytes);
            self.write("pdf_crypt", &[&[0u8][..], bytes].concat());
            return;
        };
        self.write("pdf_xref", bytes);
        self.write("pdf_parser", bytes);
        self.write("pdf_write", &[bytes, &[(fnv(bytes) & 0xFF) as u8]].concat());
        if doc.security().is_some() {
            self.write("pdf_crypt", &[&[0u8][..], bytes].concat());
        }
        let names: [&[u8]; 5] = [b"FlateDecode", b"LZWDecode", b"ASCIIHexDecode", b"ASCII85Decode", b"RunLengthDecode"];
        for n in doc.object_numbers().into_iter().take(200) {
            let Ok(o) = doc.get(dovo_pdf::Ref::new(n, 0)) else { continue };
            let dovo_pdf::Object::Stream(st) = &*o else { continue };
            let Some(f) = st.dict.get_name(b"Filter") else { continue };
            let Some(pick) = names.iter().position(|x| *x == dovo_pdf::filter::full_name(f)) else { continue };
            let parms = st.dict.get_dict(b"DecodeParms");
            let int = |k: &[u8]| parms.and_then(|d| d.get_int(k));
            // The target's predictor list is [2, 10, 11, 12, 13, 14, 15].
            let colors = ((int(b"Colors").unwrap_or(1) - 1).clamp(0, 3) as u8) << 3;
            let a = match int(b"Predictor") {
                Some(p @ 10..=15) => 0x80 | (p - 9) as u8 | colors,
                Some(2) => 0x80 | colors,
                _ => 0,
            };
            let b = [1, 2, 4, 8, 16].iter().position(|&x| Some(x) == int(b"BitsPerComponent")).unwrap_or(3) as u8;
            let c = (int(b"Columns").unwrap_or(1) - 1).clamp(0, 255) as u8;
            let raw: &[u8] = &st.data;
            self.write("pdf_filters", &[&[pick as u8, a, b, c][..], &raw[..raw.len().min(READER_SEED_MAX)]].concat());
        }
    }

    fn add_image(&mut self, bytes: &[u8]) {
        let head = &bytes[..bytes.len().min(READER_SEED_MAX)];
        let metadata = match detect::detect(&bytes[..bytes.len().min(detect::SNIFF_BYTES)]) {
            Some(ImageFormat::Png | ImageFormat::Apng) => {
                self.write("image_png", head);
                png::info(bytes).ok().map(|i| i.metadata)
            }
            Some(ImageFormat::Jpeg) => {
                self.write("image_jpeg", &bytes[..bytes.len().min(JPEG_SEED_MAX)]);
                jpeg::info(bytes).ok().map(|i| i.metadata)
            }
            Some(ImageFormat::Gif) => {
                self.write("image_gif", head);
                None
            }
            Some(ImageFormat::WebP) => {
                self.write("image_webp", head);
                None
            }
            Some(ImageFormat::Ico) => {
                self.write("image_ico", head);
                None
            }
            Some(ImageFormat::Bmp) => {
                self.write("image_bmp", head);
                bmp::info(bytes).ok().map(|i| i.metadata)
            }
            Some(ImageFormat::Tiff) => {
                self.write("image_tiff", head);
                tiff::read(bytes, &dovo_base::pixels::Limits::DEFAULT).ok().map(|d| d.metadata)
            }
            _ => None,
        };
        if let Some(m) = metadata {
            self.add_metadata(&m);
        }
        let head = &bytes[..bytes.len().min(DEFLATE_SEED_MAX)];
        let pick = fnv(head) as u8;
        let level = pick % (deflate::BEST + 1);
        self.write("compress_deflate", &[&[pick][..], head].concat());
        let (framing, stream) = if pick & 1 != 0 { (0x80, deflate::deflate_zlib(head, level)) } else { (0, deflate::deflate(head, level)) };
        // A limit that holds the whole output (the target picks it by the low 3 bits).
        self.write("compress_inflate", &[&[framing | 5][..], &stream].concat());
    }

    fn add_metadata(&mut self, m: &Metadata) {
        for (which, block) in [(0u8, &m.exif), (1, &m.xmp), (2, &m.icc)] {
            if let Some(b) = block {
                self.write("image_metadata", &[&[which][..], b].concat());
                if which == 2 {
                    self.write("image_icc", b);
                }
            }
        }
    }

    fn add_tracks(&mut self, tracks: &[Track], packets: &[Packet]) {
        for track in tracks {
            for target in DECODER_TARGETS {
                let Some(variant) = variant_of(target, track) else { continue };
                let mut seed = Vec::new();
                encode_header(&mut seed, variant, track);
                for p in packets.iter().filter(|p| p.track == track.number) {
                    if seed.len() + p.data.len() > DECODER_SEED_MAX && seed.len() > 64 {
                        break;
                    }
                    let mut op = 0;
                    if p.keyframe {
                        op |= OP_KEYFRAME;
                    }
                    if p.dts_ns.is_some() {
                        op |= OP_DTS;
                    }
                    encode_packet(&mut seed, op, &p.data);
                }
                self.write(target.name, &seed);
            }
        }
    }
}

fn fnv(data: &[u8]) -> u64 {
    data.iter().fold(0xcbf2_9ce4_8422_2325u64, |h, &b| (h ^ b as u64).wrapping_mul(0x0100_0000_01b3))
}

/// A deterministic byte pattern standing in for coded data.
fn noise(len: usize, seed: u32) -> Vec<u8> {
    let mut x = seed.wrapping_mul(2_654_435_761).max(1);
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            x as u8
        })
        .collect()
}

fn sine16(frames: usize, channels: usize) -> Vec<i16> {
    (0..frames * channels).map(|i| ((i / channels) as f64 * 0.07).sin().mul_add(12000.0, 0.0) as i16).collect()
}

// ---------------------------------------------------------------------------------------------
// Our own synthesized seeds

fn synth(out: &mut Seeds) {
    let pcm = sine16(512, 2);
    let le: Vec<u8> = pcm.iter().flat_map(|s| s.to_le_bytes()).collect();
    let be: Vec<u8> = pcm.iter().flat_map(|s| s.to_be_bytes()).collect();

    out.add_file(&wav(&le, 2, 44100, 16), "wav", "synth wav");
    out.add_file(&aiff(&be, 2, 44100, 16), "aiff", "synth aiff");
    out.add_file(&au(&be, 2, 8000), "au", "synth au");
    out.add_file(&dsf(2, 2_822_400, &noise(4096 * 2, 1)), "dsf", "synth dsf");
    out.add_file(&dff(2_822_400, &noise(4096, 2)), "dff", "synth dff");
    out.add_file(&amr(false), "amr", "synth amr");
    out.add_file(&amr(true), "awb", "synth awb");
    out.add_file(&tta(), "tta", "synth tta");
    out.add_file(&wavpack(), "wv", "synth wv");
    synth_images(out);
    for (target, input) in dovo_core_fuzz::font::synth_seeds() {
        out.write(target, &input);
    }
    let (inputs, files) = dovo_core_fuzz::pdf::synth_seeds();
    for (target, input) in inputs {
        out.write(target, &input);
    }
    for file in files {
        out.add_pdf(&file);
    }

    // Decoders whose configuration lives only in the track: RealAudio headers and DTS-UHD.
    let real = |four_cc: &str, interleaver: &str, rate: u16, channels: u16, frame: u16, sub: u16, config: &[u8]| Track {
        codec_private: Some(real_audio_header(four_cc, interleaver, rate, channels, frame, sub, config)),
        sample_rate: rate as f64,
        channels: channels as i64,
        ..Track::default()
    };
    let configs = [
        ("audio_ra144", "A_REAL/14_4", real("lpcJ", "Int0", 8000, 1, 20, 20, &[]), 20),
        ("audio_ra288", "A_REAL/28_8", real("28_8", "Int4", 8000, 1, 228, 38, &[]), 38),
        ("audio_cook", "A_REAL/COOK", real("cook", "genr", 44100, 2, 256, 256, &[1, 0, 0, 0, 0, 0, 0, 0]), 256),
        ("audio_sipro", "A_REAL/SIPR", real("sipr", "sipr", 8000, 1, 232, 29, &[]), 29),
        (
            "audio_dts_uhd",
            "A_DTS/UHD",
            Track {
                // 512-sample frames, one presentation, stereo mask, 48 kHz.
                codec_private: Some(vec![0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x00, 0x00]),
                sample_rate: 48000.0,
                channels: 2,
                ..Track::default()
            },
            512,
        ),
        ("audio_wmavoice", "A_MS/ACM", Track { codec_private: Some(wave_format(0x0a, 1, 16000, 640, &noise(46, 3))), ..Track::default() }, 640),
        (
            "audio_opus",
            "A_OPUS",
            Track {
                codec_private: Some(b"OpusHead\x01\x02\x38\x01\x80\xbb\x00\x00\x00\x00\x00".to_vec()),
                sample_rate: 48000.0,
                channels: 2,
                ..Track::default()
            },
            120,
        ),
    ];
    for (target, codec_id, mut track, packet) in configs {
        track.codec_id = codec_id.to_string();
        track.kind = dovo_av::types::TrackKind::Audio;
        let packets: Vec<Packet> = (0..6)
            .map(|i| {
                let mut data = noise(packet, i + 10);
                if codec_id == "A_DTS/UHD" {
                    data[..4].copy_from_slice(&[0x40, 0x41, 0x1b, 0xf2]);
                }
                Packet { track: 0, keyframe: true, data, ..Packet::default() }
            })
            .collect();
        let before = out.counts.get(target).copied();
        out.add_tracks(&[track], &packets);
        assert_ne!(out.counts.get(target).copied(), before, "{target}: synthesized config not mapped");
    }
}

/// Small pictures in our own writers' variants, a hand-made GIF, and metadata blocks.
fn synth_images(out: &mut Seeds) {
    let picture = |layout: Layout, bits: u8, w: usize, h: usize| {
        let n = w * h * layout.channels();
        let data = noise(n * if bits > 8 { 2 } else { 1 }, (w * 31 + h) as u32);
        let format = Format::new(layout, bits);
        if bits > 8 {
            let samples = data.chunks(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
            Picture::from_u16(w, h, format, samples)
        } else {
            // Smooth enough to compress, with some noise.
            let samples = (0..n).map(|i| ((i % (w * layout.channels())) as u8).wrapping_mul(3) ^ (data[i] & 7)).collect();
            Picture::from_u8(w, h, format, samples)
        }
        .expect("a picture")
    };
    let meta = Metadata { xmp: Some(b"<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".to_vec()), ..Metadata::default() }
        .with_exif(exif::only_orientation(Orientation::Rotate90));
    for (layout, bits, w, h) in [(Layout::Gray, 8, 17, 9), (Layout::Rgb, 8, 33, 20), (Layout::Rgba, 16, 9, 7), (Layout::GrayAlpha, 8, 5, 40)] {
        let p = picture(layout, bits, w, h);
        for (effort, interlaced) in [(png::Effort::Fast, false), (png::Effort::Default, true), (png::Effort::Best, false)] {
            let options = png::Options { effort, interlaced, ..png::Options::default() };
            out.add_image(&png::write(&p.view(), &meta, &options).expect("png"));
        }
        if bits == 8 && matches!(layout, Layout::Gray | Layout::Rgb) {
            for (subsampling, progressive) in [(jpeg::Subsampling::S420, false), (jpeg::Subsampling::S444, true), (jpeg::Subsampling::S422, false)] {
                let options = jpeg::Options { subsampling, progressive, quality: 80, ..jpeg::Options::default() };
                out.add_image(&jpeg::write(&p.view(), &meta, &options).expect("jpeg"));
            }
        }
    }
    // BMP: our writer's depths (a profile in the V5 one), and hand-made layouts it doesn't write.
    for (layout, w, h) in [(Layout::Rgb, 21, 6), (Layout::Rgba, 7, 5), (Layout::Gray, 9, 9)] {
        let p = picture(layout, 8, w, h);
        for depth in [bmp::Depth::Auto, bmp::Depth::Rgb24, bmp::Depth::Rgba32] {
            let icc = Metadata { icc: Some(noise(160, 9)), ..Metadata::default() };
            out.add_image(&bmp::write(&p.view(), &icc, &bmp::Options { depth, ..bmp::Options::default() }).expect("bmp"));
        }
    }
    let two = Picture::from_u8(6, 3, Format::new(Layout::Gray, 8), [0, 255].repeat(9)).expect("a picture");
    out.add_image(&bmp::write(&two.view(), &Metadata::default(), &bmp::Options::default()).expect("bmp"));
    // Icons and cursors: DIB and PNG entries.
    let icons = [picture(Layout::Rgba, 8, 16, 16), picture(Layout::Rgba, 8, 7, 5), picture(Layout::Rgba, 8, 32, 32)];
    let images: Vec<ico::Image> = icons.iter().map(|p| ico::Image { picture: p.view(), hotspot: (3, 4) }).collect();
    for (cursor, all_png) in [(false, false), (true, false), (false, true)] {
        out.add_image(&ico::write(&images, &ico::Options { cursor, all_png }).expect("ico"));
    }
    // TIFF: our writer's compressions and predictor, two pages, metadata in either byte order.
    let be =
        Metadata { icc: Some(noise(132, 3)), ..Metadata::default() }.with_exif(b"MM\0*\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x03\0\0\0\0\0\0".to_vec());
    let pages = [picture(Layout::Rgb, 8, 19, 11), picture(Layout::Gray, 16, 7, 5), picture(Layout::Cmyk, 8, 6, 6)];
    for (i, compression) in [tiff::Compression::None, tiff::Compression::Lzw, tiff::Compression::Deflate].into_iter().enumerate() {
        let options = tiff::Options { compression, predictor: i > 0, ..tiff::Options::default() };
        let m = if i == 1 { &be } else { &meta };
        out.add_image(&tiff::write(&[pages[i].view(), pages[(i + 1) % 3].view()], m, &options).expect("tiff"));
    }
    let palette = [[0u8, 0, 255, 0], [0, 255, 0, 0], [255, 0, 0, 0], [9, 9, 9, 0]].concat();
    // RLE8 and RLE4 with runs, literals, a delta and early ends of line; then bit fields.
    let rle8 = [3, 1, 0, 3, 2, 0, 1, 0, 0, 2, 1, 1, 0, 0, 2, 3, 0, 1];
    out.add_image(&bmp_file(40, 5, 3, 8, 1, &[], &palette, &rle8));
    let rle4 = [5, 0x12, 0, 4, 0x30, 0x12, 0, 0, 0, 2, 2, 0, 3, 0x21, 0, 1];
    out.add_image(&bmp_file(40, 7, 3, 4, 2, &[], &palette, &rle4));
    let px16: Vec<u8> = (0u16..24).flat_map(|i| (i.wrapping_mul(2741)).to_le_bytes()).collect();
    out.add_image(&bmp_file(40, 4, 3, 16, 3, &[0xF800, 0x7E0, 0x1F], &[], &px16));
    out.add_image(&bmp_file(56, 4, 3, 16, 3, &[0xF00, 0xF0, 0xF, 0xF000], &[], &px16));
    out.add_image(&bmp_file(124, 2, 3, 32, 3, &[0x3FF0_0000, 0xF_FC00, 0x3FF, 0xC000_0000], &[], &noise(24, 4)));
    out.add_image(&bmp_file(12, 5, 2, 4, 0, &[], &palette[..12], &noise(8, 5)));

    // Structured inputs (any bytes are one): noise of a few lengths; the standard profiles.
    for (i, len) in [64, 300, 1000, 2500].into_iter().enumerate() {
        for target in ["image_ops", "image_pipeline", "image_animation"] {
            out.write(target, &noise(len, 77 + i as u32));
        }
    }
    for space in [Space::Srgb, Space::DisplayP3, Space::Rec2020, Space::LinearSrgb, Space::GraySrgb, Space::LinearGray] {
        out.write("image_icc", &space.icc());
    }

    // A 2x2 GIF89a: two-colour table, one frame with a graphic control, LZW codes of 2 bits.
    let gif: &[u8] = &[
        b'G', b'I', b'F', b'8', b'9', b'a', 2, 0, 2, 0, 0x80, 0, 0, 0xFF, 0, 0, 0, 0, 0xFF, // header, screen, table
        0x21, 0xF9, 4, 0, 10, 0, 0, 0, // graphic control: 10 cs
        0x2C, 0, 0, 0, 0, 2, 0, 2, 0, 0, // image descriptor
        2, 3, 0x44, 0x02, 0x05, 0, // LZW: clear, 0, 1, 1 (3 bits), 0, end (4 bits)
        0x3B,
    ];
    out.add_image(gif);
}

/// A BMP file: info header of `size` bytes (12 is OS/2 1.x), bit fields (in the header from 52
/// bytes on, else after it), palette (4 bytes an entry, 3 for OS/2 1.x) and pixel data.
#[allow(clippy::too_many_arguments)]
fn bmp_file(size: u32, w: i32, h: i32, bits: u16, compression: u32, masks: &[u32], palette: &[u8], pixels: &[u8]) -> Vec<u8> {
    let mut hdr = Vec::new();
    hdr.extend_from_slice(&size.to_le_bytes());
    if size == 12 {
        hdr.extend_from_slice(&(w as u16).to_le_bytes());
        hdr.extend_from_slice(&(h as u16).to_le_bytes());
    } else {
        hdr.extend_from_slice(&w.to_le_bytes());
        hdr.extend_from_slice(&h.to_le_bytes());
    }
    hdr.extend_from_slice(&1u16.to_le_bytes());
    hdr.extend_from_slice(&bits.to_le_bytes());
    if size > 12 {
        for v in [compression, pixels.len() as u32, 2835, 2835, (palette.len() / 4) as u32, 0] {
            hdr.extend_from_slice(&v.to_le_bytes());
        }
        let in_header = if size >= 52 { masks.len().min(if size >= 56 { 4 } else { 3 }) } else { 0 };
        masks[..in_header].iter().for_each(|m| hdr.extend_from_slice(&m.to_le_bytes()));
        hdr.resize(size as usize, 0);
        masks[in_header..].iter().for_each(|m| hdr.extend_from_slice(&m.to_le_bytes()));
    }
    hdr.extend_from_slice(palette);
    let offset = 14 + hdr.len() as u32;
    let mut f = b"BM".to_vec();
    f.extend_from_slice(&(offset + pixels.len() as u32).to_le_bytes());
    f.extend_from_slice(&[0; 4]);
    f.extend_from_slice(&offset.to_le_bytes());
    f.extend_from_slice(&hdr);
    f.extend_from_slice(pixels);
    f
}

fn wav(data: &[u8], channels: u16, rate: u32, bits: u16) -> Vec<u8> {
    let mut f = b"RIFF".to_vec();
    f.extend_from_slice(&(36 + data.len() as u32).to_le_bytes());
    f.extend_from_slice(b"WAVEfmt ");
    f.extend_from_slice(&16u32.to_le_bytes());
    f.extend_from_slice(&wave_format(1, channels, rate, channels * bits / 8, &[])[..16]);
    f[34..36].copy_from_slice(&bits.to_le_bytes());
    f.extend_from_slice(b"data");
    f.extend_from_slice(&(data.len() as u32).to_le_bytes());
    f.extend_from_slice(data);
    f
}

/// A WAVEFORMATEX with `extra` after it.
fn wave_format(tag: u16, channels: u16, rate: u32, block_align: u16, extra: &[u8]) -> Vec<u8> {
    let mut f = Vec::new();
    f.extend_from_slice(&tag.to_le_bytes());
    f.extend_from_slice(&channels.to_le_bytes());
    f.extend_from_slice(&rate.to_le_bytes());
    f.extend_from_slice(&(rate * block_align as u32).to_le_bytes());
    f.extend_from_slice(&block_align.to_le_bytes());
    f.extend_from_slice(&16u16.to_le_bytes());
    f.extend_from_slice(&(extra.len() as u16).to_le_bytes());
    f.extend_from_slice(extra);
    f
}

fn aiff(data: &[u8], channels: u16, rate: u32, bits: u16) -> Vec<u8> {
    let frames = data.len() as u32 / (channels as u32 * bits as u32 / 8);
    let mut comm = Vec::new();
    comm.extend_from_slice(&channels.to_be_bytes());
    comm.extend_from_slice(&frames.to_be_bytes());
    comm.extend_from_slice(&bits.to_be_bytes());
    // 80-bit extended sample rate.
    let exponent = 16383 + 31 - rate.leading_zeros() as u16;
    comm.extend_from_slice(&exponent.to_be_bytes());
    comm.extend_from_slice(&((rate as u64) << (rate.leading_zeros() + 32)).to_be_bytes());
    let mut ssnd = vec![0u8; 8];
    ssnd.extend_from_slice(data);
    let mut body = b"AIFF".to_vec();
    for (id, chunk) in [(b"COMM", comm), (b"SSND", ssnd)] {
        body.extend_from_slice(id);
        body.extend_from_slice(&(chunk.len() as u32).to_be_bytes());
        body.extend_from_slice(&chunk);
    }
    let mut f = b"FORM".to_vec();
    f.extend_from_slice(&(body.len() as u32).to_be_bytes());
    f.extend_from_slice(&body);
    f
}

fn au(data: &[u8], channels: u32, rate: u32) -> Vec<u8> {
    let mut f = b".snd".to_vec();
    for v in [24, data.len() as u32, 3, rate, channels] {
        f.extend_from_slice(&v.to_be_bytes());
    }
    f.extend_from_slice(data);
    f
}

fn dsf(channels: u32, rate: u32, data: &[u8]) -> Vec<u8> {
    let block = 4096u32;
    let mut f = b"DSD ".to_vec();
    f.extend_from_slice(&28u64.to_le_bytes());
    f.extend_from_slice(&0u64.to_le_bytes());
    f.extend_from_slice(&0u64.to_le_bytes());
    f.extend_from_slice(b"fmt ");
    f.extend_from_slice(&52u64.to_le_bytes());
    for v in [1u32, 0, 2, channels, rate, 1] {
        f.extend_from_slice(&v.to_le_bytes());
    }
    f.extend_from_slice(&((data.len() as u64 / channels as u64) * 8).to_le_bytes());
    f.extend_from_slice(&block.to_le_bytes());
    f.extend_from_slice(&0u32.to_le_bytes());
    f.extend_from_slice(b"data");
    f.extend_from_slice(&(12 + data.len() as u64).to_le_bytes());
    f.extend_from_slice(data);
    let total = f.len() as u64;
    f[12..20].copy_from_slice(&total.to_le_bytes());
    f
}

fn iff_chunk(id: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let mut c = id.to_vec();
    c.extend_from_slice(&(body.len() as u64).to_be_bytes());
    c.extend_from_slice(body);
    if body.len() % 2 == 1 {
        c.push(0);
    }
    c
}

fn dff(rate: u32, data: &[u8]) -> Vec<u8> {
    let mut prop = b"SND ".to_vec();
    prop.extend(iff_chunk(b"FS  ", &rate.to_be_bytes()));
    prop.extend(iff_chunk(b"CHNL", &[0, 2, b'S', b'L', b'F', b'T', b'S', b'R', b'G', b'T']));
    prop.extend(iff_chunk(b"CMPR", b"DSD \x0enot compressed\x00"));
    let mut form = b"DSD ".to_vec();
    form.extend(iff_chunk(b"FVER", &0x0105_0000u32.to_be_bytes()));
    form.extend(iff_chunk(b"PROP", &prop));
    form.extend(iff_chunk(b"DSD ", data));
    iff_chunk(b"FRM8", &form)
}

/// AMR storage: the magic, then frames with a mode byte and the mode's payload size.
fn amr(wideband: bool) -> Vec<u8> {
    let (magic, sizes): (&[u8], &[usize]) =
        if wideband { (b"#!AMR-WB\n", &[17, 23, 32, 36, 40, 46, 50, 58, 60]) } else { (b"#!AMR\n", &[12, 13, 15, 17, 19, 20, 26, 31]) };
    let mut f = magic.to_vec();
    for i in 0..24usize {
        let mode = i % sizes.len();
        f.push(((mode as u8) << 3) | 0x04);
        f.extend(noise(sizes[mode], i as u32));
        if i % 7 == 6 {
            f.push(0x7c); // no data
        }
    }
    f
}

fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0u32, |crc, &b| (0..8).fold(crc ^ b as u32, |c, _| if c & 1 != 0 { (c >> 1) ^ 0xedb8_8320 } else { c >> 1 }))
}

/// A TTA1 file: header, seek table, and frames of coded bytes.
fn tta() -> Vec<u8> {
    let (rate, channels, samples) = (8000u32, 1u16, 8000u32 * 3);
    let mut f = b"TTA1".to_vec();
    f.extend_from_slice(&1u16.to_le_bytes());
    f.extend_from_slice(&channels.to_le_bytes());
    f.extend_from_slice(&16u16.to_le_bytes());
    f.extend_from_slice(&rate.to_le_bytes());
    f.extend_from_slice(&samples.to_le_bytes());
    let crc = crc32(&f);
    f.extend_from_slice(&crc.to_le_bytes());
    // Frames are 256/245 seconds long: three frames here.
    let frames: Vec<Vec<u8>> = (0..3)
        .map(|i| {
            let mut b = noise(600, 20 + i);
            let crc = crc32(&b);
            b.extend_from_slice(&crc.to_le_bytes());
            b
        })
        .collect();
    let mut table = Vec::new();
    for fr in &frames {
        table.extend_from_slice(&(fr.len() as u32).to_le_bytes());
    }
    let crc = crc32(&table);
    f.extend(table);
    f.extend_from_slice(&crc.to_le_bytes());
    for fr in frames {
        f.extend(fr);
    }
    f
}

/// WavPack blocks: a stereo 16-bit stream with sample-rate and channel metadata.
fn wavpack() -> Vec<u8> {
    let mut f = Vec::new();
    let block_samples = 1024u32;
    for i in 0..3u32 {
        let mut subs = Vec::new();
        // Channel info (2 channels, front left/right) and decorrelation terms.
        subs.extend_from_slice(&[0x0d | 0x40, 2, 2, 0x03, 0x00, 0x00]);
        subs.extend_from_slice(&[0x02, 1, 0x11, 0x12]);
        // Bitstream: coded bytes.
        let bits = noise(256, 30 + i);
        subs.push(0x0a);
        subs.push((bits.len() / 2) as u8);
        subs.extend(bits);
        // 16-bit, stereo, 44.1 kHz (rate index 9), final block.
        let flags = 1u32 | (9 << 23) | (1 << 11) | (1 << 12);
        f.extend_from_slice(b"wvpk");
        f.extend_from_slice(&((24 + subs.len()) as u32).to_le_bytes());
        f.extend_from_slice(&0x0410u16.to_le_bytes());
        f.extend_from_slice(&[0, 0]);
        for v in [block_samples * 3, block_samples * i, block_samples, flags, 0] {
            f.extend_from_slice(&v.to_le_bytes());
        }
        f.extend(subs);
    }
    f
}

/// A RealAudio version 4 stream header as RealMedia stores it in the codec configuration.
fn real_audio_header(four_cc: &str, interleaver: &str, rate: u16, channels: u16, frame: u16, sub: u16, config: &[u8]) -> Vec<u8> {
    let coded = if interleaver == "Int4" { frame / 6 * 2 } else { sub };
    let height = if interleaver == "Int4" { 6 } else { (frame / sub).max(1) * 2 };
    let mut h = Vec::new();
    h.extend_from_slice(&0x2e72_61fdu32.to_be_bytes());
    h.extend_from_slice(&4u16.to_be_bytes());
    h.extend_from_slice(&[0, 0]);
    h.extend_from_slice(b".ra4");
    h.extend_from_slice(&0u32.to_be_bytes());
    h.extend_from_slice(&4u16.to_be_bytes());
    h.extend_from_slice(&0u32.to_be_bytes());
    h.extend_from_slice(&0u16.to_be_bytes()); // flavor
    h.extend_from_slice(&(coded as u32).to_be_bytes());
    h.extend_from_slice(&[0; 12]);
    h.extend_from_slice(&height.to_be_bytes());
    h.extend_from_slice(&(frame * if interleaver == "Int4" { 1 } else { height / 2 }).to_be_bytes());
    h.extend_from_slice(&sub.to_be_bytes());
    h.extend_from_slice(&[0, 0]);
    h.extend_from_slice(&rate.to_be_bytes());
    h.extend_from_slice(&[0, 0]);
    h.extend_from_slice(&16u16.to_be_bytes());
    h.extend_from_slice(&channels.to_be_bytes());
    for s in [interleaver, four_cc] {
        h.push(s.len() as u8);
        h.extend_from_slice(s.as_bytes());
    }
    h.extend_from_slice(&[0, 0, 0]);
    h.extend_from_slice(&(config.len() as u32).to_be_bytes());
    h.extend_from_slice(config);
    h
}
