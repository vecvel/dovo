use std::collections::BTreeSet;
use std::ffi::CString;
use std::mem::{offset_of, size_of};

use super::*;
use dovo_image::formats::gif;

/// Writes recipes as the Dart layer does.
struct R(Vec<u8>);

impl R {
    fn new() -> R {
        R(b"DVIR\x01\x00\x00\x00".to_vec())
    }

    fn record(mut self, tag: u8, body: &[u8]) -> R {
        self.0.push(tag);
        self.0.extend_from_slice(&(body.len() as u32).to_le_bytes());
        self.0.extend_from_slice(body);
        self
    }

    fn input(self, frame: u32) -> R {
        let mut b = vec![0, 0, 0];
        b.extend_from_slice(&frame.to_le_bytes());
        self.record(0x01, &b)
    }

    fn upright(self) -> R {
        self.record(0x12, &[0])
    }

    fn resize(self, w: u32, h: u32) -> R {
        let mut b = w.to_le_bytes().to_vec();
        b.extend_from_slice(&h.to_le_bytes());
        b.extend_from_slice(&[4, 0]);
        self.record(0x11, &b)
    }

    fn subject(self) -> R {
        self.record(0x24, &[0])
    }

    fn text(self, text: &str) -> R {
        let mut b = Vec::new();
        [2.0f64, 3.0, 10.0, 0.0].iter().for_each(|v| b.extend_from_slice(&v.to_le_bytes()));
        b.push(0);
        [1f32, 0.0, 0.0, 1.0].iter().for_each(|c| b.extend_from_slice(&c.to_le_bytes()));
        b.extend_from_slice(&[0, 3]);
        b.extend_from_slice(&1f32.to_le_bytes());
        b.extend_from_slice(&0u16.to_le_bytes());
        b.extend_from_slice(&(text.len() as u32).to_le_bytes());
        b.extend_from_slice(text.as_bytes());
        self.record(0x25, &b)
    }

    /// format, quality, keep (0 all, 1 no location), frames (0 still, 2 each).
    fn output(self, format: u8, keep: u8, frames: u8) -> R {
        let mut b = vec![format, 90, keep, frames, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        b.extend_from_slice(&(-1i32).to_le_bytes());
        b.push(0);
        self.record(0x02, &b)
    }
}

fn camera_jpeg() -> Vec<u8> {
    let (w, h) = (64usize, 48usize);
    let data = (0..w * h).flat_map(|i| [(i % w * 4) as u8, (i / w * 5) as u8, 90]).collect();
    let p = Picture::from_u8(w, h, PixelFormat::new(Layout::Rgb, 8), data).unwrap();
    let m = Metadata::default().with_exif(exif::only_orientation(Orientation::Rotate90));
    jpeg::write(&p.view(), &m, &jpeg::Options { quality: 92, ..Default::default() }).unwrap()
}

fn gif3() -> Vec<u8> {
    let mut w = gif::Writer::new(20, 10, gif::Options { loops: Some(0), ..Default::default() }, &Limits::DEFAULT).unwrap();
    for i in 0..3u8 {
        let p = Picture::from_u8(20, 10, PixelFormat::new(Layout::Rgb, 8), vec![i * 100; 600]).unwrap();
        w.add(&p.view(), 4 + i as u16).unwrap();
    }
    w.finish().unwrap()
}

fn source(data: &[u8]) -> *mut DovoImgSource {
    let mut e = -1;
    let s = unsafe { dovo_img_open_memory(data.as_ptr(), data.len(), &mut e) };
    assert_eq!(e, OK);
    s
}

fn message(job: *const DovoImgJob) -> (i32, String) {
    let mut text = [0 as c_char; 256];
    let code = unsafe { dovo_img_job_error(job, text.as_mut_ptr(), text.len()) };
    (code, unsafe { CStr::from_ptr(text.as_ptr()) }.to_string_lossy().into_owned())
}

fn to_buffer(job: *const DovoImgJob, recipe: &R, sources: &[*mut DovoImgSource]) -> Result<Vec<u8>, (i32, String)> {
    let list: Vec<*const DovoImgSource> = sources.iter().map(|&s| s as *const _).collect();
    let mut out = DovoBuffer::from_vec(Vec::new());
    let code = unsafe { dovo_img_run_to_buffer(job, recipe.0.as_ptr(), recipe.0.len(), list.as_ptr(), list.len(), &mut out) };
    let bytes = unsafe { std::slice::from_raw_parts(out.ptr, out.len) }.to_vec();
    unsafe { dovo_buffer_free(out) };
    if code == OK { Ok(bytes) } else { Err(message(job)) }
}

/// The layouts include/dovo_core.h declares.
#[test]
fn layouts_match_the_header() {
    let word = size_of::<usize>();
    assert_eq!(size_of::<DovoImgPixels>(), 3 * word + 16);
    assert_eq!(offset_of!(DovoImgPixels, frames), 3 * word + 12);
    assert_eq!(size_of::<DovoImgPlatform>(), 6 * word);
}

/// Every dovo_img_ function the header declares is in the keep table, and only those.
#[test]
fn the_header_and_the_keep_table_name_the_same_functions() {
    let header = include_str!("../../../include/dovo_core.h");
    let declared: BTreeSet<&str> = header
        .match_indices("dovo_img_")
        .filter_map(|(at, _)| {
            let name = &header[at..];
            let end = name.find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))?;
            name[end..].starts_with('(').then(|| &name[..end])
        })
        .collect();
    let kept: BTreeSet<&str> = KEPT.iter().copied().filter(|n| n.starts_with("dovo_img_")).collect();
    assert_eq!(declared, kept);
    assert!(KEPT.contains(&"dovo_buffer_free"));
    assert_eq!(KEEP.0.len(), KEPT.len());
}

#[test]
fn describes_previews_and_saves_a_camera_photo() {
    let jpeg = camera_jpeg();
    let s = source(&jpeg);
    let info = unsafe { dovo_img_info(s) };
    let json = String::from_utf8(unsafe { std::slice::from_raw_parts(info.ptr, info.len) }.to_vec()).unwrap();
    unsafe { dovo_buffer_free(info) };
    for part in ["\"format\":\"jpeg\"", "\"width\":64", "\"height\":48", "\"orientation\":6", "\"displayWidth\":48", "\"displayHeight\":64", "\"frames\":1", "\"loops\":null", "\"hasExif\":true", "\"make\":null"] {
        assert!(json.contains(part), "{part} in {json}");
    }

    let job = dovo_img_job_new();
    // A preview, upright and scaled.
    let r = R::new().input(0).upright();
    let mut px = DovoImgPixels::EMPTY;
    let list = [s as *const DovoImgSource];
    let code = unsafe { dovo_img_preview(job, r.0.as_ptr(), r.0.len(), list.as_ptr(), 1, 768, &mut px) };
    assert_eq!(code, OK, "{:?}", message(job));
    assert_eq!((px.width, px.height, px.channels, px.frames), (24, 32, 4, 1));
    assert_eq!(px.len, 24 * 32 * 4);
    assert_eq!(unsafe { dovo_img_job_progress(job) }, 1.0);
    unsafe { dovo_img_pixels_free(px) };

    // Saved as PNG, upright and smaller.
    let png = to_buffer(job, &R::new().input(0).upright().resize(24, 32).output(2, 1, 0), &[s]).unwrap();
    let p = probe(&png).unwrap();
    assert_eq!((p.format, p.width, p.height, p.metadata.orientation), (ImageFormat::Png, 24, 32, Orientation::Normal));

    // To a file, and one per frame of an animation.
    let dir = std::env::temp_dir().join(format!("dovo-img-ffi-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = CString::new(dir.join("out.jpg").to_str().unwrap()).unwrap();
    let r = R::new().input(0).output(1, 0, 0);
    assert_eq!(unsafe { dovo_img_run(job, r.0.as_ptr(), r.0.len(), list.as_ptr(), 1, path.as_ptr()) }, OK);
    let saved = std::fs::read(dir.join("out.jpg")).unwrap();
    assert_eq!(probe(&saved).unwrap().metadata.orientation, Orientation::Rotate90);
    assert!(!dir.join("out.jpg.part").exists());

    let anim = gif3();
    let a = source(&anim);
    let alist = [a as *const DovoImgSource];
    let r = R::new().input(0).output(2, 0, 2);
    let template = CString::new(dir.join("frame-{n}.png").to_str().unwrap()).unwrap();
    assert_eq!(unsafe { dovo_img_run(job, r.0.as_ptr(), r.0.len(), alist.as_ptr(), 1, template.as_ptr()) }, OK, "{:?}", message(job));
    for n in 1..=3 {
        assert!(dir.join(format!("frame-{n}.png")).exists());
    }
    let plain = CString::new(dir.join("frames.png").to_str().unwrap()).unwrap();
    assert_eq!(unsafe { dovo_img_run(job, r.0.as_ptr(), r.0.len(), alist.as_ptr(), 1, plain.as_ptr()) }, ARGUMENT);
    std::fs::remove_dir_all(&dir).unwrap();

    // Frames of the animation, smaller, with their delays.
    let mut delays = [0u32; 4];
    let mut px = DovoImgPixels::EMPTY;
    let code = unsafe { dovo_img_frames(job, a, 1, 4, 50, &mut px, delays.as_mut_ptr()) };
    assert_eq!(code, OK, "{:?}", message(job));
    assert_eq!((px.width, px.height, px.frames), (10, 5, 2));
    assert_eq!(delays, [50, 60, 0, 0]);
    unsafe { dovo_img_pixels_free(px) };

    unsafe {
        dovo_img_job_free(job);
        dovo_img_source_free(s);
        dovo_img_source_free(a);
    }
}

#[test]
fn errors_are_codes_and_messages() {
    let mut e = -1;
    assert!(unsafe { dovo_img_open_memory(b"nothing".as_ptr(), 7, &mut e) }.is_null());
    assert_eq!(e, INVALID);
    let missing = CString::new("/nonexistent/dovo.jpg").unwrap();
    assert!(unsafe { dovo_img_open_path(missing.as_ptr(), &mut e) }.is_null());
    assert_eq!(e, IO);
    assert!(unsafe { dovo_img_open_path(ptr::null(), &mut e) }.is_null());
    assert_eq!(e, ARGUMENT);

    let jpeg = camera_jpeg();
    let s = source(&jpeg);
    let job = dovo_img_job_new();
    assert_eq!(to_buffer(job, &R(b"DVIR\x09\x00\x00\x00".to_vec()), &[s]).unwrap_err().0, RECIPE);
    // No output: a recipe error, said in words.
    let (code, text) = to_buffer(job, &R::new().input(0), &[s]).unwrap_err();
    assert_eq!((code, text.as_str()), (RECIPE, "recipe: a recipe without an output"));
    // An input it wasn't given.
    assert_eq!(to_buffer(job, &R::new().input(0).output(2, 0, 0), &[]).unwrap_err().0, RECIPE);
    // Smaller limits than the picture.
    unsafe { dovo_img_job_set_limits(job, 1000, 0) };
    assert_eq!(to_buffer(job, &R::new().input(0).output(2, 0, 0), &[s]).unwrap_err().0, TOO_LARGE);
    unsafe { dovo_img_job_set_limits(job, 0, 0) };
    assert!(to_buffer(job, &R::new().input(0).output(2, 0, 0), &[s]).is_ok());
    assert_eq!(message(job), (OK, String::new()));
    // Frames of a still.
    let mut px = DovoImgPixels::EMPTY;
    assert_eq!(unsafe { dovo_img_frames(job, s, 0, 1, 0, &mut px, ptr::null_mut()) }, RECIPE);
    // Cancelled before it starts.
    unsafe { dovo_img_job_cancel(job) };
    assert_eq!(to_buffer(job, &R::new().input(0).output(2, 0, 0), &[s]).unwrap_err().0, CANCELLED);
    // NULL handles.
    assert_eq!(unsafe { dovo_img_run_to_buffer(ptr::null(), ptr::null(), 0, ptr::null(), 0, ptr::null_mut()) }, ARGUMENT);
    assert_eq!(unsafe { dovo_img_job_error(ptr::null(), ptr::null_mut(), 0) }, ARGUMENT);
    assert_eq!(unsafe { dovo_img_job_progress(ptr::null()) }, 0.0);
    assert_eq!(unsafe { dovo_img_info(ptr::null()) }.len, 0);
    unsafe {
        dovo_img_job_free(job);
        dovo_img_source_free(s);
    }
}

unsafe extern "C" fn left_half(picture: *const DovoImgPixels, out: *mut DovoImgPixels) -> i32 {
    let p = unsafe { &*picture };
    assert_eq!(p.channels, 4);
    let mut m = dovo_img_pixels_new(p.width, p.height, 1);
    let data = unsafe { std::slice::from_raw_parts_mut(m.ptr, m.len) };
    for (i, v) in data.iter_mut().enumerate() {
        *v = if (i as u32 % p.width) < p.width / 2 { 255 } else { 0 };
    }
    m.frames = 1;
    unsafe { out.write(m) };
    0
}

/// Two things in front: the left half and the right half; all of the subject first.
unsafe extern "C" fn halves(picture: *const DovoImgPixels, out: *mut DovoImgPixels) -> i32 {
    let p = unsafe { &*picture };
    assert_eq!(p.channels, 4);
    let (w, h) = (p.width as usize, p.height as usize);
    let m = dovo_img_pixels_new(p.width, p.height * 3, 1);
    let data = unsafe { std::slice::from_raw_parts_mut(m.ptr, m.len) };
    for (i, v) in data.iter_mut().enumerate() {
        let (x, frame) = (i % w, i / (w * h));
        *v = match frame {
            0 => 255,
            1 if x < w / 2 => 255,
            2 if x >= w / 2 => 255,
            _ => 0,
        };
    }
    unsafe { out.write(m) };
    0
}

/// A stack whose height isn't a whole number of pictures.
unsafe extern "C" fn torn(picture: *const DovoImgPixels, out: *mut DovoImgPixels) -> i32 {
    let p = unsafe { &*picture };
    unsafe { out.write(dovo_img_pixels_new(p.width, p.height + 1, 1)) };
    0
}

/// The things of a `w` x `h` picture, dark on the left half and light on the right.
fn instances(job: *mut DovoImgJob, w: u32, h: u32) -> (i32, DovoImgPixels) {
    let mut rgba: Vec<u8> = (0..w * h).flat_map(|i| if i % w < w / 2 { [20, 20, 20, 255] } else { [230, 230, 230, 255] }).collect();
    let picture = DovoImgPixels { ptr: rgba.as_mut_ptr(), len: rgba.len(), cap: 0, width: w, height: h, channels: 4, frames: 1 };
    let mut out = DovoImgPixels::EMPTY;
    let r = unsafe { dovo_img_subject_instances(job, &picture, 0, &mut out) };
    (r, out)
}

/// One 0.6 em box per character, as path commands.
unsafe extern "C" fn boxes(text: *const u8, len: usize, _font: *const u8, _font_len: usize, size: f64, _max: f64, _align: i32, out: *mut DovoBuffer) -> i32 {
    let text = std::str::from_utf8(unsafe { std::slice::from_raw_parts(text, len) }).unwrap();
    let n = text.chars().count();
    let mut b = (n as u32).to_le_bytes().to_vec();
    for i in 0..n {
        b.push(6);
        [i as f64 * size, 0.0, size * 0.6, size].iter().for_each(|v| b.extend_from_slice(&v.to_le_bytes()));
    }
    let buf = dovo_img_buffer_new(b.len());
    unsafe { std::slice::from_raw_parts_mut(buf.ptr, buf.len) }.copy_from_slice(&b);
    unsafe { out.write(buf) };
    0
}

unsafe extern "C" fn heic(picture: *const DovoImgPixels, _icc: *const u8, _icc_len: usize, carrier: *const u8, carrier_len: usize, quality: u8, out: *mut DovoBuffer) -> i32 {
    let p = unsafe { &*picture };
    // The carrier is a JPEG holding the kept EXIF (orientation reset, no location).
    let carrier = unsafe { std::slice::from_raw_parts(carrier, carrier_len) };
    let m = jpeg::info(carrier).unwrap().metadata;
    assert_eq!(m.orientation, Orientation::Normal);
    let text = format!("HEIC {}x{}x{} q{quality}", p.width, p.height, p.channels);
    let buf = dovo_img_buffer_new(text.len());
    unsafe { std::slice::from_raw_parts_mut(buf.ptr, buf.len) }.copy_from_slice(text.as_bytes());
    unsafe { out.write(buf) };
    0
}

#[test]
fn the_platform_table_supplies_heic_subjects_and_text() {
    let table = DovoImgPlatform { decode: None, encode_heic: Some(heic), subject_matte: Some(left_half), text_path: Some(boxes), subject_instances: Some(halves), text_regions: None };
    unsafe { dovo_img_set_platform(&table) };
    assert_eq!(dovo_img_features(), FEATURE_HEIC | FEATURE_SUBJECT | FEATURE_TEXT | FEATURE_INSTANCES);
    let finds_text = DovoImgPlatform { text_regions: Some(left_half), ..table };
    unsafe { dovo_img_set_platform(&finds_text) };
    assert_eq!(dovo_img_features() & FEATURE_FIND_TEXT, FEATURE_FIND_TEXT);
    unsafe { dovo_img_set_platform(&table) };

    let jpeg = camera_jpeg();
    let s = source(&jpeg);
    let job = dovo_img_job_new();
    let saved = to_buffer(job, &R::new().input(0).upright().output(7, 1, 0), &[s]).unwrap();
    assert_eq!(saved, b"HEIC 48x64x4 q90");

    // The subject kept, the rest cleared; then text over it.
    let png = to_buffer(job, &R::new().input(0).upright().subject().text("ab").output(2, 0, 0), &[s]).unwrap();
    let d = formats::read(&png, &Limits::DEFAULT).unwrap().picture;
    assert_eq!((d.width, d.height, d.format.layout), (48, 64, Layout::Rgba));
    let px = |x: usize, y: usize| {
        let row = d.plane_u8(0).unwrap().row(y);
        [row[x * 4], row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3]]
    };
    assert_eq!(px(40, 40)[3], 0);
    assert_eq!(px(5, 40)[3], 255);
    // Inside the first box (x 2..8, y 3..13): red.
    assert_eq!(px(4, 6), [255, 0, 0, 255]);

    // Each thing in front on its own, after all of the subject: three 6 x 4 mattes.
    let (r, m) = instances(job, 6, 4);
    assert_eq!((r, m.width, m.height, m.channels, m.frames, m.len), (OK, 6, 4, 1, 3, 72));
    let bytes = unsafe { std::slice::from_raw_parts(m.ptr, m.len) };
    assert_eq!(&bytes[..6], &[255; 6]);
    assert_eq!(&bytes[24..30], &[255, 255, 255, 0, 0, 0]);
    assert_eq!(&bytes[48..54], &[0, 0, 0, 255, 255, 255]);
    unsafe { dovo_img_pixels_free(m) };
    // A picture that isn't what it says, or mattes that aren't a whole stack, are refused.
    let mut bad = DovoImgPixels::EMPTY;
    assert_eq!(unsafe { dovo_img_subject_instances(job, ptr::null(), 0, &mut bad) }, ARGUMENT);
    let torn_table = DovoImgPlatform { subject_instances: Some(torn), ..table };
    unsafe { dovo_img_set_platform(&torn_table) };
    let (r, m) = instances(job, 6, 4);
    assert_eq!((r, m.ptr.is_null()), (PLATFORM, true));
    unsafe {
        dovo_img_set_platform(ptr::null());
    }
    assert_eq!(instances(job, 6, 4).0, UNSUPPORTED);
    unsafe {
        dovo_img_job_free(job);
        dovo_img_source_free(s);
    }
    assert_eq!(dovo_img_features(), 0);
}

#[test]
fn the_cache_keeps_to_its_size() {
    let mut c = Lru { budget: 3 * 512 * 512, used: 0, tick: 0, entries: Vec::new() };
    let p = |n: usize| Arc::new(Picture::from_u8(n, n, PixelFormat::new(Layout::Gray, 8), vec![0; n * n]).unwrap());
    c.put(1, p(512));
    c.put(2, p(512));
    assert!(c.get(1).is_some());
    c.put(3, p(512));
    c.put(3, p(512));
    assert_eq!(c.used, 3 * 512 * 512);
    c.put(4, p(512));
    // 2 was used least recently.
    assert!(c.get(2).is_none());
    assert!(c.get(1).is_some() && c.get(3).is_some() && c.get(4).is_some());
    c.put(5, p(2048));
    assert!(c.get(5).is_none());
    c.budget = 0;
    c.trim();
    assert_eq!((c.used, c.entries.len()), (0, 0));
}

#[test]
fn platform_buffers_are_bounded() {
    assert!(dovo_img_pixels_new(70_000, 1, 4).ptr.is_null());
    assert!(dovo_img_pixels_new(10, 10, 3).ptr.is_null());
    let p = dovo_img_pixels_new(10, 10, 4);
    assert_eq!((p.len, p.frames), (400, 1));
    unsafe { dovo_img_pixels_free(p) };
    assert_eq!(dovo_img_buffer_new(usize::MAX).cap, 0);
}
