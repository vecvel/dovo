//! Writer round trips and hand-made layouts the conformance suites don't cover.

use dovo_base::pixels::{Alpha, Format, Layout, Limits, Picture};

use super::*;
use crate::metadata::Keep;

fn picture(w: usize, h: usize, format: Format, seed: u32) -> Picture {
    let n = w * h * format.layout.channels();
    let mut x = seed;
    let mut next = move |i: usize| {
        x = x.wrapping_mul(1_103_515_245).wrapping_add(12345);
        // Smooth with some noise, so the predictor has something to do.
        ((i * 3) as u32 + (x >> 28)) as u16
    };
    if format.bits > 8 {
        Picture::from_u16(w, h, format, (0..n).map(|i| next(i).wrapping_mul(97)).collect()).unwrap()
    } else {
        Picture::from_u8(w, h, format, (0..n).map(|i| next(i) as u8).collect()).unwrap()
    }
}

#[test]
fn round_trips() {
    let formats = [
        Format::new(Layout::Gray, 8),
        Format::new(Layout::GrayAlpha, 16),
        Format::new(Layout::Rgb, 8),
        Format::new(Layout::Rgb, 16),
        Format::new(Layout::Rgba, 8),
        Format { alpha: Alpha::Premultiplied, ..Format::new(Layout::Rgba, 16) },
        Format::new(Layout::Cmyk, 8),
        Format::new(Layout::Cmyk, 16),
    ];
    for (i, &f) in formats.iter().enumerate() {
        // Wide enough for several strips.
        let p = picture(301, 97 + i * 40, f, i as u32);
        for compression in [Compression::None, Compression::Lzw, Compression::Deflate] {
            for predictor in [false, true] {
                let file = write(&[p.view()], &Metadata::default(), &Options { compression, predictor, keep: Keep::All }).unwrap();
                let d = read(&file, &Limits::DEFAULT).unwrap();
                assert!(d.damage.is_none());
                assert_eq!(d.picture, p, "{f:?} {compression:?} {predictor}");
                let joined = crate::conformance::joined_bands(p.width, p.height, |f| {
                    read_bands(&file, &Limits::DEFAULT, 13, f).unwrap();
                })
                .unwrap();
                assert_eq!(joined, p);
            }
        }
    }
}

#[test]
fn large_pages_on_all_cores() {
    // Big enough to be written and read on all cores: the same file and picture as one core
    // gives (strip by strip, through the bands).
    let p = picture(1400, 800, Format::new(Layout::Rgb, 8), 11);
    for compression in [Compression::Lzw, Compression::Deflate] {
        let file = write(&[p.view()], &Metadata::default(), &Options { compression, ..Options::default() }).unwrap();
        let d = read(&file, &Limits::DEFAULT).unwrap();
        assert!(d.damage.is_none());
        assert_eq!(d.picture, p);
        let joined = crate::conformance::joined_bands(p.width, p.height, |f| {
            read_bands(&file, &Limits::DEFAULT, 64, f).unwrap();
        })
        .unwrap();
        assert_eq!(joined, p);
        // A damaged copy reports the first damaged strip's damage, as one core does.
        let mut bad = file.clone();
        let mid = bad.len() / 2;
        bad[mid..mid + 64].fill(0xFF);
        let whole = read(&bad, &Limits::DEFAULT).unwrap();
        let (_, banded) = read_bands(&bad, &Limits::DEFAULT, 64, |_| Flow::Continue).unwrap();
        assert_eq!(whole.damage, banded);
    }
}

#[test]
fn bands_write_the_same_file_as_the_whole() {
    let meta = Metadata { icc: Some(crate::metadata::icc::sample(b"RGB ")), xmp: Some(b"<x/>".to_vec()), ..Metadata::default() };
    for (w, h, f) in [(1400, 800, Format::new(Layout::Rgb, 8)), (301, 97, Format::new(Layout::Bgra, 16))] {
        let p = picture(w, h, f, 5);
        for compression in [Compression::None, Compression::Deflate] {
            let o = Options { compression, ..Options::default() };
            let whole = write(&[p.view()], &meta, &o).unwrap();
            for band in [1, 37, 512] {
                let mut e = Encoder::new(w, h, f, &meta, &o).unwrap();
                for y in (0..h).step_by(band) {
                    e.push(&p.tile(0, y, w, band.min(h - y)).unwrap()).unwrap();
                }
                assert!(e.finish().unwrap() == whole, "{f:?} {compression:?} bands of {band}");
            }
        }
    }
    let e = Encoder::new(10, 10, Format::new(Layout::Gray, 8), &meta, &Options::default()).unwrap();
    assert_eq!(e.finish(), Err(Error::Truncated));
}

#[test]
fn pages_and_metadata() {
    let a = picture(40, 30, Format::new(Layout::Rgb, 8), 1);
    let b = picture(17, 9, Format::new(Layout::Gray, 16), 2);
    let c = picture(5, 70, Format::new(Layout::Rgba, 8), 3);
    let exif_be = {
        // A big-endian block with a camera name and an orientation: the file follows its order.
        let le = crate::metadata::exif::only_orientation(Orientation::Rotate90);
        let mut block = b"MM\0*\0\0\0\x08\0\x02".to_vec();
        block.extend_from_slice(&[0x01, 0x0F, 0, 2, 0, 0, 0, 4, b'C', b'a', b'm', 0]);
        block.extend_from_slice(&[0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0]);
        block.extend_from_slice(&[0, 0, 0, 0]);
        assert_eq!(crate::metadata::exif::orientation(&le), Some(Orientation::Rotate90));
        block
    };
    let meta = Metadata { icc: Some(vec![1, 2, 3, 4, 5, 6]), xmp: Some(b"<x:xmpmeta/>".to_vec()), ..Metadata::default() }.with_exif(exif_be);
    assert_eq!(meta.orientation, Orientation::Rotate90);
    let file = write(&[a.view(), b.view(), c.view()], &meta, &Options::default()).unwrap();
    assert!(file.starts_with(b"MM"));
    let i = info(&file).unwrap();
    assert_eq!(i.pages.len(), 3);
    assert!(i.big_endian && i.damage.is_none());
    for (n, p) in [&a, &b, &c].iter().enumerate() {
        let d = read_page(&file, n, &Limits::DEFAULT).unwrap();
        assert_eq!(&d.picture, *p, "page {n}");
        assert_eq!(d.metadata.icc, meta.icc);
        if n == 0 {
            assert_eq!(d.metadata.xmp, meta.xmp);
            assert_eq!(d.metadata.orientation, Orientation::Rotate90);
            let exif = d.metadata.exif.unwrap();
            assert!(exif.windows(4).any(|w| w == b"Cam\0"));
            assert_eq!(crate::metadata::exif::orientation(&exif), Some(Orientation::Rotate90));
        } else {
            assert_eq!(d.metadata.xmp, None);
            assert_eq!(d.metadata.orientation, Orientation::Normal);
        }
    }
    // Only the colour profile kept.
    let file = write(&[a.view()], &meta, &Options { keep: Keep::ColourOnly, ..Options::default() }).unwrap();
    let d = read(&file, &Limits::DEFAULT).unwrap();
    assert_eq!((d.metadata.exif, d.metadata.xmp, d.metadata.orientation), (None, None, Orientation::Normal));
    assert_eq!(d.metadata.icc, meta.icc);
}

/// A little-endian file of one page with `tags` (tag, type, values) and `data` after the header.
fn file(tags: &[(u16, u16, Vec<u32>)], data: &[u8]) -> Vec<u8> {
    let mut f = b"II*\0".to_vec();
    let ifd = 8 + data.len().next_multiple_of(2);
    f.extend_from_slice(&(ifd as u32).to_le_bytes());
    f.extend_from_slice(data);
    f.resize(ifd, 0);
    let mut extra = Vec::new();
    let extra_at = ifd + 2 + 12 * tags.len() + 4;
    f.extend_from_slice(&(tags.len() as u16).to_le_bytes());
    for (tag, kind, values) in tags {
        f.extend_from_slice(&tag.to_le_bytes());
        f.extend_from_slice(&kind.to_le_bytes());
        f.extend_from_slice(&(values.len() as u32).to_le_bytes());
        let bytes: Vec<u8> = values.iter().flat_map(|&v| if *kind == 3 { (v as u16).to_le_bytes().to_vec() } else { v.to_le_bytes().to_vec() }).collect();
        if bytes.len() <= 4 {
            let mut b = bytes;
            b.resize(4, 0);
            f.extend_from_slice(&b);
        } else {
            f.extend_from_slice(&((extra_at + extra.len()) as u32).to_le_bytes());
            extra.extend_from_slice(&bytes);
        }
    }
    f.extend_from_slice(&[0; 4]);
    f.extend_from_slice(&extra);
    f
}

#[test]
fn tiles_planes_and_packing() {
    // 3x2 RGB, separate planes, 16x16 tiles (one tile a plane), 4-bit samples.
    let planes: [[u8; 2]; 3] = [[0x12, 0x30], [0x45, 0x60], [0x78, 0x90]];
    let mut data = Vec::new();
    for p in &planes {
        // Tile rows of 16 pixels at 4 bits: 8 bytes, 16 rows.
        let mut tile = vec![0u8; 8 * 16];
        tile[0] = p[0];
        tile[1] = p[1] & 0xF0;
        tile[8] = p[1] << 4 | p[0] >> 4;
        tile[9] = p[0] << 4;
        data.extend_from_slice(&tile);
    }
    let f = file(
        &[
            (256, 3, vec![3]),
            (257, 3, vec![2]),
            (258, 3, vec![4, 4, 4]),
            (259, 3, vec![1]),
            (262, 3, vec![2]),
            (277, 3, vec![3]),
            (284, 3, vec![2]),
            (322, 3, vec![16]),
            (323, 3, vec![16]),
            (324, 4, vec![8, 8 + 128, 8 + 256]),
            (325, 4, vec![128, 128, 128]),
        ],
        &data,
    );
    let d = read(&f, &Limits::DEFAULT).unwrap();
    assert!(d.damage.is_none());
    assert_eq!(d.picture.format, Format::new(Layout::Rgb, 8));
    let s = |v: u8| v * 17;
    let px = d.picture.plane_u8(0).unwrap();
    assert_eq!(&px.row(0)[..9], &[s(1), s(4), s(7), s(2), s(5), s(8), s(3), s(6), s(9)]);
    assert_eq!(&px.row(1)[..3], &[s(0), s(0), s(0)]);
}

#[test]
fn damaged_files() {
    let p = picture(64, 64, Format::new(Layout::Rgb, 8), 7);
    let good = write(&[p.view()], &Metadata::default(), &Options { compression: Compression::Lzw, ..Options::default() }).unwrap();
    for cut in (0..good.len()).step_by(97) {
        // Never silently wrong: what reads without damage is the picture.
        if let Ok(d) = read(&good[..cut], &Limits::DEFAULT) {
            assert!(d.damage.is_some() || d.picture == p, "cut {cut}");
        }
    }
    let mut flipped = good.clone();
    for i in (8..flipped.len()).step_by(13) {
        flipped[i] ^= 0x5A;
        let _ = read(&flipped, &Limits::DEFAULT);
    }
    // Limits are checked before anything is allocated.
    let small = Limits { max_pixels: 1000, ..Limits::DEFAULT };
    assert!(matches!(read(&good, &small), Err(Error::TooLarge(_))));
    // In bands too, though a band would fit: a header can't ask for billions of rows.
    assert!(matches!(read_bands(&good, &small, 1, |_| Flow::Continue), Err(Error::TooLarge(_))));
}
