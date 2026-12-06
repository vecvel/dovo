//! Still-picture readers and writers (`../image`), the deflate codec and the Brotli decoder
//! (`../base`).
//!
//! - `image_png`, `image_gif`, `image_jpeg`: each input is a file. The driver reads it whole, in
//!   bands and (PNG, GIF) frame by frame, within small limits; the bands of an undamaged file must
//!   be the rows of the whole picture. Small undamaged pictures are written back out (PNG
//!   losslessly, every sample the same after reading; JPEG with settings the input picks).
//! - `image_bmp`: each input is a file, read whole and in bands (the bands of an undamaged file
//!   are the whole picture's rows); small undamaged pictures are written back (the depth the input
//!   picks) and must read back with the same pixels.
//! - `image_ico`: each input is a file; every entry of the directory (up to 16) is read; small
//!   undamaged ones are written back as an icon (DIB and PNG entries) and must read back the same.
//! - `image_tiff`: each input is a file; every page (up to 8) is read, the main page also in
//!   bands (an undamaged page's bands are its rows). Small undamaged pages are written back (the
//!   compression and predictor the input picks, as one file of one or two pages) and must read back
//!   with the same samples.
//! - `image_webp`: each input is a file, read whole, in bands (the whole picture's rows, damaged
//!   or not) and frame by frame (up to 48 frames); an undamaged file's still is its first frame
//!   (the same colours) with the same metadata.
//! - `image_metadata`: the first byte picks EXIF, XMP or ICC; the rest is the block. Stripping the
//!   location must leave none and keep the orientation.
//! - `image_ops`, `image_pipeline`, `image_icc`, `image_animation`: operations, chains, profiles
//!   and the animation writers on structured inputs (see [`crate::ops`]).
//! - `image_recipe`: recipes read, previewed and run (see [`crate::recipe`]).
//! - `compress_inflate`: the first byte picks the framing and the output limit; the rest is the
//!   compressed stream. Read in pieces, it must give what the one-call decoder gives.
//! - `compress_deflate`: the first byte picks the level and how the input is split; the rest is
//!   compressed (raw and zlib, in one call and in pieces) and must inflate back unchanged.
//! - `compress_brotli`: each input is a Brotli stream, decoded with a 1 MB limit; a stream that
//!   decodes must stay within it and decode the same again.

use dovo_base::compress::brotli;
use dovo_base::compress::deflate::{self, Deflater};
use dovo_base::compress::inflate::{self, Framing, Inflater};
use dovo_base::pixels::{Layout, Limits, Picture, PictureRef};
use dovo_image::formats::{Band, Decoded, Error, Flow, bmp, detect, gif, ico, jpeg, png, tiff, webp};
use dovo_image::metadata::{Keep, Metadata, Orientation, exif, icc, xmp};

/// The image targets.
#[rustfmt::skip]
pub const IMAGE_TARGETS: &[&str] = &[
    "image_png",
    "image_gif",
    "image_jpeg",
    "image_bmp",
    "image_ico",
    "image_tiff",
    "image_webp",
    "image_metadata",
    "image_ops",
    "image_pipeline",
    "image_icc",
    "image_animation",
    "image_recipe",
    "compress_inflate",
    "compress_deflate",
    "compress_brotli",
];

/// Small enough that a run stays quick and every allocation stays far below the fuzzer's limit;
/// larger sizes in a file must be refused before anything is allocated for them.
pub(crate) const LIMITS: Limits = Limits { max_width: 8192, max_height: 8192, max_pixels: 1 << 21, max_bytes: 32 << 20 };
/// Rows per band.
const BAND_ROWS: usize = 16;
/// Frames of an animation drawn per input.
const FRAMES: usize = 48;
/// Pictures up to this many pixels are written back out.
const WRITE_PIXELS: usize = 1 << 16;

/// Runs one input of image target `name`.
pub fn fuzz_image(name: &str, data: &[u8]) {
    let _ = detect::detect(&data[..data.len().min(detect::SNIFF_BYTES)]);
    match name {
        "image_png" => fuzz_png(data),
        "image_gif" => fuzz_gif(data),
        "image_jpeg" => fuzz_jpeg(data),
        "image_bmp" => fuzz_bmp(data),
        "image_ico" => fuzz_ico(data),
        "image_tiff" => fuzz_tiff(data),
        "image_webp" => fuzz_webp(data),
        "image_metadata" => fuzz_metadata(data),
        "image_ops" => crate::ops::fuzz_ops(data),
        "image_pipeline" => crate::ops::fuzz_pipeline(data),
        "image_icc" => crate::ops::fuzz_icc(data),
        "image_animation" => crate::ops::fuzz_animation(data),
        "image_recipe" => crate::recipe::fuzz_recipe(data),
        "compress_inflate" => fuzz_inflate(data),
        "compress_deflate" => fuzz_deflate(data),
        "compress_brotli" => fuzz_brotli(data),
        _ => panic!("unknown image target {name}"),
    }
}

fn fuzz_png(data: &[u8]) {
    let _ = png::info(data);
    let whole = png::read(data, &LIMITS);
    if let Ok(d) = &whole {
        check_decoded(d);
    }
    let bands = read_bands(|f| png::read_bands(data, &LIMITS, BAND_ROWS, f));
    same_bands(&whole, &bands);
    let mut frames = 0;
    let _ = png::read_frames(data, &LIMITS, |f| {
        check_picture(&f.canvas);
        frames += 1;
        if frames < FRAMES { Flow::Continue } else { Flow::Stop }
    });

    // Lossless round trip of what was read.
    let Ok(d) = whole else { return };
    let p = &d.picture;
    if d.damage.is_some() || p.width * p.height > WRITE_PIXELS || !matches!(p.format.bits, 8 | 16) {
        return;
    }
    let options = png::Options { effort: png::Effort::Fast, interlaced: data.len() % 2 == 1, ..png::Options::default() };
    let Ok(file) = png::write(&p.view(), &d.metadata, &options) else { return };
    let back = png::read(&file, &LIMITS).expect("our own file reads back");
    assert!(back.damage.is_none(), "our own file reads back undamaged");
    assert_eq!(back.picture.view().to_picture(), p.view().to_picture(), "PNG round trip");
}

fn fuzz_gif(data: &[u8]) {
    if let Ok(d) = gif::read(data, &LIMITS) {
        check_decoded(&d);
    }
    let mut frames = 0;
    let _ = gif::read_frames(data, &LIMITS, |f| {
        check_picture(&f.canvas);
        frames += 1;
        if frames < FRAMES { Flow::Continue } else { Flow::Stop }
    });
}

fn fuzz_jpeg(data: &[u8]) {
    let _ = jpeg::info(data);
    let whole = jpeg::read(data, &LIMITS);
    if let Ok(d) = &whole {
        check_decoded(d);
    }
    let bands = read_bands(|f| jpeg::read_bands(data, &LIMITS, BAND_ROWS, f));
    same_bands(&whole, &bands);

    // Written back out with settings the input's last byte picks.
    let Ok(d) = whole else { return };
    let p = &d.picture;
    if p.width * p.height > WRITE_PIXELS || p.format.bits != 8 || !matches!(p.format.layout, Layout::Gray | Layout::Rgb) {
        return;
    }
    let pick = data.last().copied().unwrap_or(0) as usize;
    let options = jpeg::Options {
        quality: [1, 30, 75, 90, 100][pick % 5],
        subsampling: [jpeg::Subsampling::S444, jpeg::Subsampling::S422, jpeg::Subsampling::S420][pick / 5 % 3],
        progressive: pick & 0x10 != 0,
        optimize: pick & 0x20 != 0,
        tuning: if pick & 0xC0 == 0xC0 { jpeg::Tuning::Perceptual } else { jpeg::Tuning::Standard },
        keep: Keep::NoLocation,
    };
    let file = jpeg::write(&p.view(), &d.metadata, &options).expect("a gray or RGB picture writes");
    let back = jpeg::read(&file, &LIMITS).expect("our own file reads back");
    assert!(back.damage.is_none(), "our own file reads back undamaged");
    let q = &back.picture;
    assert_eq!((q.width, q.height, q.format.layout.channels()), (p.width, p.height, p.format.layout.channels()), "JPEG round trip");
    if let Some(e) = &back.metadata.exif {
        assert!(!exif::has_location(e), "location kept");
    }
}

fn fuzz_bmp(data: &[u8]) {
    let _ = bmp::info(data);
    let whole = bmp::read(data, &LIMITS);
    if let Ok(d) = &whole {
        check_decoded(d);
    }
    let bands = read_bands(|f| bmp::read_bands(data, &LIMITS, BAND_ROWS, f));
    same_bands(&whole, &bands);

    // Written back out at the depth the input's last byte picks: the same pixels read back.
    let Ok(d) = whole else { return };
    let p = &d.picture;
    if d.damage.is_some() || p.width * p.height > WRITE_PIXELS || p.format.bits != 8 {
        return;
    }
    let depth = [bmp::Depth::Auto, bmp::Depth::Palette, bmp::Depth::Rgb24, bmp::Depth::Rgba32][data.last().copied().unwrap_or(0) as usize % 4];
    let opaque = !p.format.layout.has_alpha() || p.plane_u8(0).expect("8-bit").rows().all(|r| r.as_chunks::<4>().0.iter().all(|px| px[3] == 255));
    let file = match bmp::write(&p.view(), &d.metadata, &bmp::Options { depth, ..bmp::Options::default() }) {
        Ok(f) => f,
        Err(Error::Unsupported(_)) if depth == bmp::Depth::Palette => return,
        Err(e) => panic!("BMP write: {e:?}"),
    };
    let back = bmp::read(&file, &LIMITS).expect("our own file reads back");
    assert!(back.damage.is_none(), "our own file reads back undamaged");
    let (q, r) = (rgba(&p.view()), rgba(&back.picture.view()));
    if depth == bmp::Depth::Rgb24 || (!opaque && depth == bmp::Depth::Palette) {
        assert!(q.iter().zip(&r).all(|(a, b)| a[..3] == b[..3]), "BMP round trip (colour)");
    } else {
        assert_eq!(q, r, "BMP round trip");
    }
}

fn fuzz_ico(data: &[u8]) {
    let Ok(info) = ico::info(data) else { return };
    let mut pictures = Vec::new();
    for i in 0..info.entries.len().min(16) {
        if let Ok(d) = ico::read_entry(data, i, &LIMITS) {
            check_decoded(&d);
            let p = d.picture;
            assert_eq!(p.format.layout, Layout::Rgba, "icon entries are RGBA");
            if d.damage.is_none() && p.width <= 256 && p.height <= 256 && pictures.len() < 3 {
                pictures.push(p);
            }
        }
    }
    let _ = ico::read(data, &LIMITS);
    if pictures.is_empty() {
        return;
    }
    let images: Vec<ico::Image> = pictures.iter().map(|p| ico::Image { picture: p.view(), hotspot: (1, 2) }).collect();
    let options = ico::Options { cursor: info.cursor, all_png: data.len() % 2 == 1 };
    let file = ico::write(&images, &options).expect("entries up to 256 pixels write");
    for (i, p) in pictures.iter().enumerate() {
        let back = ico::read_entry(&file, i, &LIMITS).expect("our own file reads back");
        assert!(back.damage.is_none(), "our own file reads back undamaged");
        let (a, b) = (rgba(&p.view()), rgba(&back.picture.view()));
        assert!(a.iter().zip(&b).all(|(x, y)| x == y || (x[3] == 0 && y[3] == 0)), "icon round trip");
    }
}

fn fuzz_tiff(data: &[u8]) {
    let Ok(info) = tiff::info(data) else { return };
    for i in 0..info.pages.len().min(8) {
        if let Ok(d) = tiff::read_page(data, i, &LIMITS) {
            check_decoded(&d);
        }
    }
    let whole = tiff::read(data, &LIMITS);
    if let Ok(d) = &whole {
        check_decoded(d);
    }
    let bands = read_bands(|f| tiff::read_bands(data, &LIMITS, BAND_ROWS, f));
    same_bands(&whole, &bands);

    // Written back with the compression the input's last byte picks: the same samples.
    let Ok(d) = whole else { return };
    let p = &d.picture;
    if d.damage.is_some() || p.width * p.height > WRITE_PIXELS {
        return;
    }
    let pick = data.last().copied().unwrap_or(0) as usize;
    let compression = [tiff::Compression::None, tiff::Compression::Lzw, tiff::Compression::Deflate][pick % 3];
    let options = tiff::Options { compression, predictor: pick & 4 != 0, keep: Keep::NoLocation };
    let pages = if pick & 8 != 0 { vec![p.view(), p.view()] } else { vec![p.view()] };
    let file = tiff::write(&pages, &d.metadata, &options).expect("a page we read writes");
    for i in 0..pages.len() {
        let back = tiff::read_page(&file, i, &LIMITS).expect("our own file reads back");
        assert!(back.damage.is_none(), "our own file reads back undamaged");
        assert_eq!(&back.picture, p, "TIFF round trip");
        assert_eq!(back.metadata.icc, d.metadata.icc, "profile kept");
    }
}

fn fuzz_webp(data: &[u8]) {
    let whole = webp::read(data, &LIMITS);
    if let Ok(d) = &whole {
        check_decoded(d);
    }
    // Bands are the whole picture's rows, damaged or not, with the same damage.
    let bands = read_bands(|f| webp::read_bands(data, &LIMITS, BAND_ROWS, f));
    if let (Ok(d), Some((bands, damage))) = (&whole, &bands) {
        assert_eq!(&d.damage, damage, "bands and whole agree on damage");
        let mut y = 0;
        for b in bands {
            assert_eq!(&d.picture.tile(0, y, d.picture.width, b.height).expect("bands inside the picture").to_picture(), b, "band at row {y}");
            y += b.height;
        }
        assert_eq!(y, d.picture.height, "bands cover the picture");
    }
    let mut frames = 0;
    let mut first = None;
    let framed = webp::read_frames(data, &LIMITS, |f| {
        check_picture(&f.canvas);
        assert!(f.end_ms >= f.info.duration_ms as u64, "end times add up");
        if frames == 0 {
            first = Some(rgba(&f.canvas));
        }
        frames += 1;
        if frames < FRAMES { Flow::Continue } else { Flow::Stop }
    });
    // The still of an undamaged file is its first frame: the same colours (a still without alpha
    // reads as RGB) and metadata.
    if let (Ok(d), Ok((info, None)), Some(first)) = (&whole, &framed, &first)
        && d.damage.is_none()
    {
        let still = rgba(&d.picture.view());
        assert!(still.iter().zip(first).all(|(a, b)| a[..3] == b[..3]) && still.len() == first.len(), "still and first frame");
        assert_eq!(d.metadata, info.metadata, "still and frame metadata");
    }
}

/// 8-bit RGBA pixels of an 8-bit gray, RGB or RGBA picture.
pub(crate) fn rgba(p: &PictureRef<'_>) -> Vec<[u8; 4]> {
    let ch = p.format.layout.channels();
    let plane = p.plane_u8(0).expect("8-bit");
    plane
        .rows()
        .flat_map(|r| r.chunks_exact(ch))
        .map(|px| match ch {
            1 => [px[0], px[0], px[0], 255],
            2 => [px[0], px[0], px[0], px[1]],
            3 => [px[0], px[1], px[2], 255],
            _ => [px[0], px[1], px[2], px[3]],
        })
        .collect()
}

/// The bands a reader hands out, put together into a picture, and how the read ended.
fn read_bands<I>(read: impl FnOnce(&mut dyn FnMut(Band<'_>) -> Flow) -> Result<(I, Option<Error>), Error>) -> Option<(Vec<Picture>, Option<Error>)> {
    let mut bands = Vec::new();
    let mut next = 0;
    let result = read(&mut |b: Band<'_>| {
        assert_eq!(b.y, next, "bands in order");
        assert!(b.picture.height > 0, "an empty band");
        check_picture(&b.picture);
        next += b.picture.height;
        bands.push(b.picture.to_picture());
        Flow::Continue
    });
    let (_, damage) = result.ok()?;
    Some((bands, damage))
}

/// An undamaged file's bands are the whole picture's rows.
fn same_bands(whole: &Result<Decoded, Error>, bands: &Option<(Vec<Picture>, Option<Error>)>) {
    let (Ok(d), Some((bands, None))) = (whole, bands) else { return };
    if d.damage.is_some() {
        return;
    }
    let view = d.picture.view();
    let mut y = 0;
    for b in bands {
        let rows = view.tile(0, y, view.width, b.height).expect("bands inside the picture").to_picture();
        assert_eq!(&rows, b, "band at row {y}");
        y += b.height;
    }
    assert_eq!(y, view.height, "bands cover the picture");
}

fn check_decoded(d: &Decoded) {
    check_picture(&d.picture.view());
    let _ = d.metadata.kept(Keep::NoLocation);
}

/// Every plane holds the rows its format says it has.
pub(crate) fn check_picture(p: &PictureRef<'_>) {
    assert!(p.width <= LIMITS.max_width as usize && p.height <= LIMITS.max_height as usize, "past the limits");
    assert_eq!(p.planes.len(), p.format.layout.plane_count(), "plane count");
    for (i, plane) in p.planes.iter().enumerate() {
        assert_eq!(plane.height(), p.format.plane_rows(i, p.height), "plane {i} rows");
        assert_eq!(plane.width(), p.format.plane_row_samples(i, p.width), "plane {i} row samples");
    }
}

fn fuzz_metadata(data: &[u8]) {
    let Some((&which, block)) = data.split_first() else { return };
    match which % 4 {
        0 => {
            let o = exif::orientation(block);
            let _ = exif::has_location(block);
            if let Some(clean) = exif::without_location(block) {
                assert!(!exif::has_location(&clean), "location kept");
                assert_eq!(exif::orientation(&clean), o, "orientation lost");
            }
            let set = Orientation::from_exif(which as u16 / 4 % 8 + 1).expect("orientations 1 to 8");
            if let Some(turned) = exif::with_orientation(block, set) {
                assert_eq!(exif::orientation(&turned), Some(set), "orientation not set");
            }
        }
        1 => {
            let clean = xmp::without_location(block);
            let _ = xmp::without_location(&clean);
        }
        2 => {
            if let Some(h) = icc::header(block) {
                for channels in 1..=4 {
                    let _ = h.fits(channels);
                }
            }
        }
        _ => {
            let third = block.len() / 3;
            let m = Metadata {
                exif: Some(block[..third].to_vec()),
                xmp: Some(block[third..2 * third].to_vec()),
                icc: Some(block[2 * third..].to_vec()),
                ..Metadata::default()
            };
            for keep in [Keep::All, Keep::NoLocation, Keep::ColourOnly] {
                let _ = m.kept(keep);
            }
        }
    }
}

fn fuzz_inflate(data: &[u8]) {
    let Some((&pick, stream)) = data.split_first() else { return };
    let limit = [0usize, 1, 100, 4096, 70_000, 1 << 20, 1 << 20, 1 << 20][pick as usize & 7];
    let framing = if pick & 0x80 != 0 { Framing::Zlib } else { Framing::Raw };

    let whole = match framing {
        Framing::Raw => inflate::inflate_raw(stream, limit),
        Framing::Zlib => inflate::inflate_zlib(stream, limit),
    };
    if let Some(out) = &whole {
        // At most 64 KB past the limit (it is checked at every 64 KB of output).
        assert!(out.len() <= limit + 65_536, "{} bytes past a limit of {limit}", out.len());
    }

    // In pieces of varying size, the input split in two, up to the limit.
    let split = stream.len() * (pick as usize >> 3 & 7) / 8;
    let mut inf = Inflater::with_pieces([&stream[..split], &stream[split..]].into_iter(), framing, limit as u64);
    let mut got = Vec::new();
    let mut buf = vec![0u8; 1 + (pick as usize * 97) % 5000];
    let ended = loop {
        match inf.read(&mut buf) {
            Ok(0) => break Ok(()),
            Ok(n) => got.extend_from_slice(&buf[..n]),
            Err(e) => break Err(e),
        }
        assert!(got.len() as u64 <= limit as u64, "{} bytes past a limit of {limit}", got.len());
    };
    assert!(inf.input_used() <= stream.len(), "used more input than there is");
    // The one-call decoder skips the zlib checks the pieces verify; otherwise the two agree.
    if ended.is_ok()
        && inf.finished()
        && framing == Framing::Raw
        && let Some(out) = &whole
    {
        assert_eq!(&got, out, "pieces and one call differ");
    }
}

fn fuzz_deflate(data: &[u8]) {
    let Some((&pick, input)) = data.split_first() else { return };
    let level = pick % (deflate::BEST + 1);
    let raw = deflate::deflate(input, level);
    assert_eq!(inflate::inflate_raw(&raw, input.len()).as_deref(), Some(input), "raw round trip at level {level}");
    let zlib = deflate::deflate_zlib(input, level);
    assert_eq!(read_all(&zlib, Framing::Zlib, input.len()), Some(input.to_vec()), "zlib round trip at level {level}");

    // Written in pieces: the same stream back.
    let mut d = if pick & 0x80 != 0 { Deflater::zlib(level) } else { Deflater::new(level) };
    let framing = if pick & 0x80 != 0 { Framing::Zlib } else { Framing::Raw };
    let mut out = Vec::new();
    let step = 1 + input.len() * (pick as usize >> 4 & 7) / 8;
    for piece in input.chunks(step) {
        d.write(piece, &mut out);
    }
    d.finish(&mut out);
    assert_eq!(read_all(&out, framing, input.len()), Some(input.to_vec()), "pieces round trip at level {level}");
}

fn fuzz_brotli(data: &[u8]) {
    const LIMIT: usize = 1 << 20;
    if let Ok(out) = brotli::decompress(data, LIMIT) {
        assert!(out.len() <= LIMIT, "{} bytes past a limit of {LIMIT}", out.len());
        assert_eq!(brotli::decompress(data, LIMIT).as_deref(), Ok(&out[..]), "a second decode differs");
    }
}

/// Everything a stream gives, checked to the end (zlib trailer too), or None on an error.
fn read_all(stream: &[u8], framing: Framing, limit: usize) -> Option<Vec<u8>> {
    let mut inf = Inflater::new(stream, framing, limit as u64);
    let mut out = vec![0u8; limit + 1];
    let mut n = 0;
    while n < out.len() {
        match inf.read(&mut out[n..]).ok()? {
            0 => break,
            k => n += k,
        }
    }
    out.truncate(n);
    inf.finished().then_some(out)
}

#[cfg(test)]
mod tests {
    /// The committed seeds replay clean (here without sanitizers), and our own synthesized
    /// pictures read undamaged.
    #[test]
    fn committed_image_seeds_replay() {
        let seeds = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("seeds");
        let limits = super::LIMITS;
        for name in super::IMAGE_TARGETS {
            let Ok(dir) = std::fs::read_dir(seeds.join(name)) else { continue };
            for file in dir {
                let path = file.unwrap().path();
                let data = std::fs::read(&path).unwrap();
                super::fuzz_image(name, &data);
                let read = match *name {
                    "image_png" => super::png::read(&data, &limits),
                    "image_gif" => super::gif::read(&data, &limits),
                    "image_jpeg" => super::jpeg::read(&data, &limits),
                    "image_bmp" => super::bmp::read(&data, &limits),
                    "image_ico" => super::ico::read(&data, &limits),
                    "image_tiff" => super::tiff::read(&data, &limits),
                    "image_webp" => super::webp::read(&data, &limits),
                    _ => continue,
                };
                assert!(read.as_ref().is_ok_and(|d| d.damage.is_none()), "{} damaged: {:?}", path.display(), read.map(|d| d.damage));
            }
        }
    }
}
