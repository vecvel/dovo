//! `image_recipe`: the recipe reader and runner (`../image/src/recipe`), as the C interface uses
//! them. The input is a recipe's records (the header is added). A recipe that reads is previewed
//! and, with an output, run and saved, over three small inputs (a turned camera JPEG, a GIF of
//! three frames, an RGBA PNG) and a platform that finds subjects and text and sets text. Saved files must
//! read back; a preview must keep to its size; a cancelled run must stop.

use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;

use dovo_base::pixels::{Format, Layout, Limits, Picture, PictureRef};
use dovo_image::compose::Path;
use dovo_image::formats::{self, Decoded, gif, jpeg, png};
use dovo_image::metadata::{Metadata, Orientation, exif};
use dovo_image::raster::OpError;
use dovo_image::recipe::{self, Error, Frames, Input, Job, Platform, TextAlign};

/// Small: a chain past them stops at once.
const LIMITS: Limits = Limits { max_width: 4096, max_height: 4096, max_pixels: 1 << 16, max_bytes: 4 << 20 };
const PREVIEW: usize = 1024;

struct Fake;

impl Platform for Fake {
    fn decode(&self, _: &[u8], _: usize) -> Result<Decoded, Error> {
        Err(Error::Unsupported("format"))
    }

    fn encode_heic(&self, picture: &PictureRef<'_>, _: &Metadata, _: u8) -> Result<Vec<u8>, Error> {
        assert!(matches!(picture.format.layout, Layout::Gray | Layout::GrayAlpha | Layout::Rgb | Layout::Rgba) && picture.format.bits == 8);
        Ok(b"HEIC".to_vec())
    }

    fn subject_matte(&self, picture: &PictureRef<'_>) -> Result<Picture, Error> {
        let (w, h) = (picture.width, picture.height);
        Ok(Picture::from_u8(w, h, Format::new(Layout::Gray, 8), (0..w * h).map(|i| ((i % w) * 255 / w) as u8).collect()).expect("matte"))
    }

    fn text_regions(&self, picture: &PictureRef<'_>) -> Result<Picture, Error> {
        // A line across the middle third.
        let (w, h) = (picture.width, picture.height);
        let line = |i: usize| (h / 3..h - h / 3).contains(&(i / w)) && (w / 6..w - w / 6).contains(&(i % w));
        Ok(Picture::from_u8(w, h, Format::new(Layout::Gray, 8), (0..w * h).map(|i| if line(i) { 255 } else { 0 }).collect()).expect("regions"))
    }

    fn text_path(&self, text: &str, _: &str, size: f64, _: f64, _: TextAlign) -> Result<Path, Error> {
        let mut p = Path::new();
        for i in 0..text.chars().count().min(64) {
            p.extend(&Path::rect(i as f64 * size * 0.6, 0.0, size * 0.5, size));
        }
        Ok(p)
    }
}

fn inputs() -> &'static [Vec<u8>; 3] {
    static INPUTS: OnceLock<[Vec<u8>; 3]> = OnceLock::new();
    INPUTS.get_or_init(|| {
        let rgb = Picture::from_u8(24, 16, Format::new(Layout::Rgb, 8), (0..24 * 16 * 3).map(|i| (i * 7 % 251) as u8).collect()).expect("rgb");
        let mut m = Metadata::default().with_exif(exif::only_orientation(Orientation::Rotate90));
        m.xmp = Some(b"<x:xmpmeta/>".to_vec());
        let camera = jpeg::write(&rgb.view(), &m, &Default::default()).expect("jpeg");
        let mut w = gif::Writer::new(12, 8, gif::Options { loops: Some(0), ..Default::default() }, &Limits::DEFAULT).expect("gif");
        for i in 0..3u8 {
            let f = Picture::from_u8(12, 8, Format::new(Layout::Rgb, 8), vec![i * 90; 12 * 8 * 3]).expect("frame");
            w.add(&f.view(), 5).expect("frame");
        }
        let anim = w.finish().expect("gif");
        let rgba = Picture::from_u8(16, 16, Format::new(Layout::Rgba, 8), (0..16 * 16 * 4).map(|i| (i * 3 % 256) as u8).collect()).expect("rgba");
        let png = png::write(&rgba.view(), &Metadata::default(), &Default::default()).expect("png");
        [camera, anim, png]
    })
}

pub fn fuzz_recipe(data: &[u8]) {
    let mut bytes = b"DVIR\x01\x00\x00\x00".to_vec();
    bytes.extend_from_slice(data);
    let _ = recipe::parse(data);
    let Ok(r) = recipe::parse(&bytes) else { return };
    let files = inputs();
    let list: Vec<Input<'_>> = files.iter().enumerate().map(|(i, d)| Input { data: d, id: i as u64 }).collect();
    let job = Job { limits: LIMITS, ..Default::default() };

    if let Ok((p, _)) = recipe::preview(&r, &list, PREVIEW, &Fake, &(), job) {
        assert!(p.width as u64 * p.height as u64 <= LIMITS.max_pixels, "a preview within the limits");
        let _ = recipe::rgba8(&p.view()).expect("a preview as RGBA");
    }
    let Some(output) = &r.output else { return };
    match recipe::run(&r, &list, &Fake, &(), job) {
        Ok(saved) => {
            assert!(!saved.is_empty() && (output.frames == Frames::Each || saved.len() == 1), "one file, or one per frame");
            for file in &saved {
                if file.as_slice() != b"HEIC" {
                    let d = formats::read(file, &Limits::DEFAULT).expect("a saved file reads back");
                    assert!(d.damage.is_none(), "a saved file is whole");
                }
            }
            // Cancelled first, it stops (or had nothing to check).
            let cancel = AtomicBool::new(true);
            match recipe::run(&r, &list, &Fake, &(), Job { cancel: Some(&cancel), ..job }) {
                Err(Error::Op(OpError::Cancelled)) | Ok(_) => {}
                Err(e) => panic!("a cancelled run failed otherwise: {e:?}"),
            }
        }
        Err(Error::Recipe(_) | Error::File(_) | Error::Op(_) | Error::Unsupported(_)) => {}
        Err(e) => panic!("{e:?}"),
    }
}
