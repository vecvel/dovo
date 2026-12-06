//! The C interface of the image engine (`dovo_img_*`): sources opened from a path or memory,
//! described without decoding; recipes (image/src/recipe) previewed or run into files; the frames
//! of animations; and the table of what the platform layer does itself (HEIC, subject masks, text).
//! Every entry runs under the fault guard (lib.rs).

use std::ffi::{CStr, c_char};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use dovo_base::pixels::{Format as PixelFormat, Layout, Limits, Picture, PictureRef, Plane, PlaneData, bytes_for};
use dovo_image::compose::Path as Outline;
use dovo_image::formats::detect::ImageFormat;
use dovo_image::formats::probe::{Probe, probe};
use dovo_image::formats::{self, Decoded, jpeg};
use dovo_image::metadata::{Metadata, Orientation, exif, icc};
use dovo_image::raster::OpError;
use dovo_image::recipe::{self, Cache, Error, Input, Job, Platform, TextAlign};
use dovo_image::subject;

use crate::av::{DovoBuffer, dovo_buffer_free};
use crate::{copy_text, guard, guarded, put};

// MARK: - Results

pub const OK: i32 = 0;
/// The recipe can't be read, or asks for something its inputs don't have.
pub const RECIPE: i32 = 1;
/// An input is damaged or isn't a picture.
pub const INVALID: i32 = 2;
/// A format or feature this engine (or this device) doesn't have.
pub const UNSUPPORTED: i32 = 3;
pub const TOO_LARGE: i32 = 4;
pub const CANCELLED: i32 = 5;
/// A file couldn't be read or written.
pub const IO: i32 = 6;
/// The platform tried and failed (HEIC, subject, text).
pub const PLATFORM: i32 = 7;
/// A fault in the engine's own code.
pub const FAULT: i32 = 8;
/// A NULL handle or an argument out of range.
pub const ARGUMENT: i32 = 9;

fn describe(e: &Error) -> (i32, String) {
    use formats::Error as F;
    match *e {
        Error::Recipe(m) => (RECIPE, format!("recipe: {m}")),
        Error::File(F::Invalid(m)) => (INVALID, format!("damaged or not a picture: {m}")),
        Error::File(F::Truncated) => (INVALID, "the file ends before the picture does".into()),
        Error::File(F::Unsupported(m)) | Error::Unsupported(m) => (UNSUPPORTED, format!("not supported: {m}")),
        Error::File(F::TooLarge(_)) | Error::Op(OpError::TooLarge(_)) => (TOO_LARGE, "larger than the limits allow".into()),
        Error::Op(OpError::Cancelled) => (CANCELLED, "cancelled".into()),
        Error::Op(OpError::Layout(m) | OpError::Invalid(m)) => (RECIPE, format!("an operation can't run: {m}")),
        Error::Scratch(kind) => (IO, format!("the scratch folder can't be used: {kind:?}")),
        Error::Platform(m) => (PLATFORM, format!("the system failed: {m}")),
    }
}

type Outcome = Result<(), (i32, String)>;

fn fail<T>(code: i32, message: &str) -> Result<T, (i32, String)> {
    Err((code, message.to_string()))
}

// MARK: - Pixels

/// Tightly packed 8-bit samples, `frames` pictures stacked top to bottom.
#[repr(C)]
pub struct DovoImgPixels {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
    pub width: u32,
    pub height: u32,
    /// 1 gray, 4 RGBA (straight alpha).
    pub channels: u32,
    pub frames: u32,
}

impl DovoImgPixels {
    const EMPTY: DovoImgPixels = DovoImgPixels { ptr: ptr::null_mut(), len: 0, cap: 0, width: 0, height: 0, channels: 0, frames: 0 };

    fn from_vec(v: Vec<u8>, width: usize, height: usize, channels: u32, frames: usize) -> DovoImgPixels {
        let mut v = std::mem::ManuallyDrop::new(v);
        DovoImgPixels { ptr: v.as_mut_ptr(), len: v.len(), cap: v.capacity(), width: width as u32, height: height as u32, channels, frames: frames as u32 }
    }

    /// Takes back pixels the platform filled (made by dovo_img_pixels_new): the picture, when
    /// they hold what they say.
    ///
    /// # Safety
    /// `self` must come from dovo_img_pixels_new (or be empty) and is consumed.
    unsafe fn take(self, layout: Layout) -> Option<Picture> {
        if self.ptr.is_null() || self.cap == 0 || self.len > self.cap {
            return None;
        }
        let v = unsafe { Vec::from_raw_parts(self.ptr, self.len, self.cap) };
        let want = (self.width as usize).checked_mul(self.height as usize)?.checked_mul(layout.channels())?;
        if self.frames != 1 || self.channels as usize != layout.channels() || v.len() != want {
            return None;
        }
        Picture::from_u8(self.width as usize, self.height as usize, PixelFormat::new(layout, 8), v)
    }
}

impl DovoImgPixels {
    /// Takes back gray mattes the platform stacked into one picture (made by
    /// dovo_img_pixels_new): as `frames` pictures of `width` x `height`, when they are that.
    ///
    /// # Safety
    /// `self` must come from dovo_img_pixels_new (or be empty) and is consumed.
    unsafe fn take_stack(self, width: usize, height: usize) -> Option<DovoImgPixels> {
        if self.ptr.is_null() || self.cap == 0 || self.len > self.cap {
            return None;
        }
        let v = unsafe { Vec::from_raw_parts(self.ptr, self.len, self.cap) };
        let (w, total) = (self.width as usize, self.height as usize);
        if self.channels != 1 || self.frames != 1 || w != width || total == 0 || total % height != 0 || v.len() != w.checked_mul(total)? {
            return None;
        }
        Some(DovoImgPixels::from_vec(v, width, height, 1, total / height))
    }
}

/// 8-bit gray or RGBA copies of pictures, stacked.
/// One 8-bit picture handed over without a copy when its rows are tightly packed.
fn hand_over(p: Picture) -> Result<DovoImgPixels, Error> {
    let channels = p.format.layout.channels();
    let (w, h) = (p.width, p.height);
    match <[Plane; 1]>::try_from(p.planes) {
        Ok([Plane { data: PlaneData::U8(v), stride }]) if stride == w * channels && v.len() == stride * h => {
            Ok(DovoImgPixels::from_vec(v, w, h, channels as u32, 1))
        }
        Ok([plane]) => pack(&[Picture { width: w, height: h, format: p.format, planes: vec![plane] }]),
        Err(_) => Err(Error::Op(OpError::Layout("pixels"))),
    }
}

fn pack(pictures: &[Picture]) -> Result<DovoImgPixels, Error> {
    let Some(first) = pictures.first() else { return Ok(DovoImgPixels::EMPTY) };
    let (w, h) = (first.width, first.height);
    let channels = first.format.layout.channels();
    let mut out = Vec::with_capacity(w * h * channels * pictures.len());
    for p in pictures {
        let plane = p.plane_u8(0).ok_or(Error::Op(OpError::Layout("pixels")))?;
        for row in plane.rows() {
            out.extend_from_slice(&row[..w * channels]);
        }
    }
    Ok(DovoImgPixels::from_vec(out, w, h, channels as u32, pictures.len()))
}

/// An 8-bit gray (1) or RGBA (4) copy for the platform.
fn gray_or_rgba(p: &PictureRef<'_>) -> Result<Picture, Error> {
    if p.format == PixelFormat::new(Layout::Gray, 8) {
        return Ok(p.to_picture());
    }
    recipe::rgba8(p)
}

/// Zeroed pixels for the platform to fill and hand back (released by the engine, or with
/// dovo_img_pixels_free): empty when too large.
#[unsafe(no_mangle)]
pub extern "C" fn dovo_img_pixels_new(width: u32, height: u32, channels: u32) -> DovoImgPixels {
    guard(DovoImgPixels::EMPTY, || {
        let layout = match channels {
            1 => Layout::Gray,
            4 => Layout::Rgba,
            _ => return DovoImgPixels::EMPTY,
        };
        if Limits::DEFAULT.check(width as usize, height as usize, PixelFormat::new(layout, 8)).is_err() {
            return DovoImgPixels::EMPTY;
        }
        DovoImgPixels::from_vec(vec![0; width as usize * height as usize * channels as usize], width as usize, height as usize, channels, 1)
    })
}

/// # Safety
/// `pixels` from the engine, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_pixels_free(pixels: DovoImgPixels) {
    guard((), || {
        if !pixels.ptr.is_null() && pixels.cap > 0 && pixels.len <= pixels.cap {
            drop(unsafe { Vec::from_raw_parts(pixels.ptr, pixels.len, pixels.cap) });
        }
    })
}

/// Zeroed bytes for the platform to fill and hand back (released by the engine, or with
/// dovo_buffer_free): empty past 1 GB.
#[unsafe(no_mangle)]
pub extern "C" fn dovo_img_buffer_new(len: usize) -> DovoBuffer {
    guard(DovoBuffer::from_vec(Vec::new()), || DovoBuffer::from_vec(if len <= 1 << 30 { vec![0; len] } else { Vec::new() }))
}

/// # Safety
/// `b` from dovo_img_buffer_new (or empty); consumed.
unsafe fn take_buffer(b: DovoBuffer) -> Option<Vec<u8>> {
    if b.ptr.is_null() || b.cap == 0 || b.len > b.cap {
        return None;
    }
    Some(unsafe { Vec::from_raw_parts(b.ptr, b.len, b.cap) })
}

// MARK: - The platform

/// What the platform layer does itself; a NULL entry is a feature this device doesn't have.
/// Each returns 0 on success. Outputs are made with dovo_img_pixels_new / dovo_img_buffer_new
/// and become the engine's, on failure too. Called from any thread.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct DovoImgPlatform {
    /// Decodes a file the engine has no reader for, as stored (not turned upright), into RGBA;
    /// `max_pixels` (0: full size) allows a smaller copy. Sets the EXIF orientation (1-8) and
    /// the ICC profile of the space it decoded into (left empty: sRGB).
    pub decode: Option<unsafe extern "C" fn(data: *const u8, len: usize, max_pixels: u64, out: *mut DovoImgPixels, orientation: *mut u32, icc: *mut DovoBuffer) -> i32>,
    /// Writes a HEIC file of a gray or RGBA picture in the space `icc` describes (empty: sRGB),
    /// with the EXIF and XMP of `carrier` (a tiny JPEG holding them; empty: none).
    pub encode_heic: Option<unsafe extern "C" fn(picture: *const DovoImgPixels, icc: *const u8, icc_len: usize, carrier: *const u8, carrier_len: usize, quality: u8, out: *mut DovoBuffer) -> i32>,
    /// A gray matte of the RGBA picture's subject, the picture's size: 255 on the subject.
    pub subject_matte: Option<unsafe extern "C" fn(picture: *const DovoImgPixels, out: *mut DovoImgPixels) -> i32>,
    /// The outlines of UTF-8 `text` in `font` (a font file's path or a font's name; empty: the
    /// system font) at `size` pixels, its first line's top at y = 0, y down, lines broken at
    /// `max_width` (0: only at line breaks), aligned 0 start, 1 centre, 2 end; written as a
    /// recipe path (count u32, then the commands).
    pub text_path: Option<unsafe extern "C" fn(text: *const u8, text_len: usize, font: *const u8, font_len: usize, size: f64, max_width: f64, align: i32, out: *mut DovoBuffer) -> i32>,
    /// The RGBA picture's subject as gray mattes stacked top to bottom, each the picture's size:
    /// all of it first, then each thing found in front (a person, an animal, an object) on its
    /// own; the first alone when nothing is found.
    pub subject_instances: Option<unsafe extern "C" fn(picture: *const DovoImgPixels, out: *mut DovoImgPixels) -> i32>,
    /// Where the RGBA picture has text: a gray matte of its size, 255 over each line found.
    pub text_regions: Option<unsafe extern "C" fn(picture: *const DovoImgPixels, out: *mut DovoImgPixels) -> i32>,
}

static TABLE: Mutex<Option<DovoImgPlatform>> = Mutex::new(None);

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Sets the platform's table (copied); NULL removes it.
///
/// # Safety
/// `table` must be NULL or valid; its functions must stay callable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_set_platform(table: *const DovoImgPlatform) {
    guard((), || *lock(&TABLE) = unsafe { table.as_ref() }.copied())
}

pub const FEATURE_DECODE: u32 = 1;
pub const FEATURE_HEIC: u32 = 2;
pub const FEATURE_SUBJECT: u32 = 4;
pub const FEATURE_TEXT: u32 = 8;
pub const FEATURE_INSTANCES: u32 = 16;
pub const FEATURE_FIND_TEXT: u32 = 32;

/// What the platform does: DOVO_IMG_FEATURE_* bits.
#[unsafe(no_mangle)]
pub extern "C" fn dovo_img_features() -> u32 {
    guard(0, || {
        lock(&TABLE).map_or(0, |t| {
            (t.decode.is_some() as u32 * FEATURE_DECODE)
                | (t.encode_heic.is_some() as u32 * FEATURE_HEIC)
                | (t.subject_matte.is_some() as u32 * FEATURE_SUBJECT)
                | (t.text_path.is_some() as u32 * FEATURE_TEXT)
                // Things come from the platform, or from the pieces of the subject's matte.
                | ((t.subject_instances.is_some() || t.subject_matte.is_some()) as u32 * FEATURE_INSTANCES)
                | ((t.subject_matte.is_some() && t.text_regions.is_some()) as u32 * FEATURE_FIND_TEXT)
        })
    })
}

struct Hooks(Option<DovoImgPlatform>);

impl Hooks {
    fn current() -> Hooks {
        Hooks(*lock(&TABLE))
    }
}

fn view(p: &Picture) -> DovoImgPixels {
    let plane = p.plane_u8(0);
    let (ptr, len) = plane.map_or((ptr::null_mut(), 0), |pl| (pl.row(0).as_ptr() as *mut u8, p.width * p.height * p.format.layout.channels()));
    DovoImgPixels { ptr, len, cap: 0, width: p.width as u32, height: p.height as u32, channels: p.format.layout.channels() as u32, frames: 1 }
}

impl Platform for Hooks {
    fn decode(&self, data: &[u8], max_pixels: usize) -> Result<Decoded, Error> {
        let f = self.0.and_then(|t| t.decode).ok_or(Error::Unsupported("reading this format"))?;
        let mut out = DovoImgPixels::EMPTY;
        let mut orientation = 1u32;
        let mut profile = DovoBuffer::from_vec(Vec::new());
        let r = unsafe { f(data.as_ptr(), data.len(), max_pixels as u64, &mut out, &mut orientation, &mut profile) };
        let picture = unsafe { out.take(Layout::Rgba) };
        let icc = unsafe { take_buffer(profile) }.filter(|b| !b.is_empty());
        if r != 0 {
            return Err(Error::Platform("decoding"));
        }
        let picture = picture.ok_or(Error::Platform("a decoded picture of the wrong size"))?;
        let orientation = u16::try_from(orientation).ok().and_then(Orientation::from_exif).unwrap_or_default();
        Ok(Decoded { picture, metadata: Metadata { icc, orientation, ..Default::default() }, damage: None })
    }

    fn encode_heic(&self, picture: &PictureRef<'_>, metadata: &Metadata, quality: u8) -> Result<Vec<u8>, Error> {
        let f = self.0.and_then(|t| t.encode_heic).ok_or(Error::Unsupported("writing HEIC"))?;
        let p = gray_or_rgba(picture)?;
        // EXIF and XMP travel in a one-pixel JPEG the platform reads them from.
        let carrier = if metadata.exif.is_some() || metadata.xmp.is_some() {
            let dot = Picture::from_u8(1, 1, PixelFormat::new(Layout::Gray, 8), vec![0]).ok_or(Error::Platform("carrier"))?;
            let m = Metadata { icc: None, ..metadata.clone() };
            jpeg::write(&dot.view(), &m, &Default::default())?
        } else {
            Vec::new()
        };
        let icc = metadata.icc.as_deref().unwrap_or_default();
        let mut out = DovoBuffer::from_vec(Vec::new());
        let r = unsafe { f(&view(&p), icc.as_ptr(), icc.len(), carrier.as_ptr(), carrier.len(), quality, &mut out) };
        let bytes = unsafe { take_buffer(out) };
        match (r, bytes) {
            (0, Some(b)) if !b.is_empty() => Ok(b),
            _ => Err(Error::Platform("writing HEIC")),
        }
    }

    fn subject_matte(&self, picture: &PictureRef<'_>) -> Result<Picture, Error> {
        let f = self.0.and_then(|t| t.subject_matte).ok_or(Error::Unsupported("finding the subject"))?;
        let p = recipe::rgba8(picture)?;
        let mut out = DovoImgPixels::EMPTY;
        let r = unsafe { f(&view(&p), &mut out) };
        let matte = unsafe { out.take(Layout::Gray) };
        if r != 0 {
            return Err(Error::Platform("finding the subject"));
        }
        matte.filter(|m| (m.width, m.height) == (p.width, p.height)).ok_or(Error::Platform("a matte of the wrong size"))
    }

    fn subject_things(&self, picture: &PictureRef<'_>) -> Result<Vec<Picture>, Error> {
        let f = self.0.and_then(|t| t.subject_instances).ok_or(Error::Unsupported("finding things in front"))?;
        let p = recipe::rgba8(picture)?;
        let mut out = DovoImgPixels::EMPTY;
        let r = unsafe { f(&view(&p), &mut out) };
        let stack = unsafe { out.take_stack(p.width, p.height) };
        if r != 0 {
            return Err(Error::Platform("finding things in front"));
        }
        let stack = stack.ok_or(Error::Platform("mattes of the wrong size"))?;
        let bytes = unsafe { std::slice::from_raw_parts(stack.ptr, stack.len) };
        let one = p.width * p.height;
        let pictures = (0..stack.frames as usize)
            .map(|i| Picture::from_u8(p.width, p.height, PixelFormat::new(Layout::Gray, 8), bytes[i * one..(i + 1) * one].to_vec()).ok_or(Error::Platform("mattes")))
            .collect();
        unsafe { dovo_img_pixels_free(stack) };
        pictures
    }

    fn text_regions(&self, picture: &PictureRef<'_>) -> Result<Picture, Error> {
        let f = self.0.and_then(|t| t.text_regions).ok_or(Error::Unsupported("finding text"))?;
        let p = recipe::rgba8(picture)?;
        let mut out = DovoImgPixels::EMPTY;
        let r = unsafe { f(&view(&p), &mut out) };
        let regions = unsafe { out.take(Layout::Gray) };
        if r != 0 {
            return Err(Error::Platform("finding text"));
        }
        regions.filter(|m| (m.width, m.height) == (p.width, p.height)).ok_or(Error::Platform("a text matte of the wrong size"))
    }

    fn text_path(&self, text: &str, font: &str, size: f64, max_width: f64, align: TextAlign) -> Result<Outline, Error> {
        let f = self.0.and_then(|t| t.text_path).ok_or(Error::Unsupported("text"))?;
        let align = match align {
            TextAlign::Start => 0,
            TextAlign::Centre => 1,
            TextAlign::End => 2,
        };
        let mut out = DovoBuffer::from_vec(Vec::new());
        let r = unsafe { f(text.as_ptr(), text.len(), font.as_ptr(), font.len(), size, max_width, align, &mut out) };
        let bytes = unsafe { take_buffer(out) };
        if r != 0 {
            return Err(Error::Platform("laying out text"));
        }
        // No outlines (blank text) is an empty path.
        match bytes {
            None => Ok(Outline::new()),
            Some(b) => recipe::parse_path(&b).map_err(|_| Error::Platform("text outlines")),
        }
    }
}

// MARK: - The cache

/// Pictures reused while a recipe is edited, least recently used dropped first.
struct Lru {
    budget: usize,
    used: usize,
    tick: u64,
    entries: Vec<(u64, Arc<Picture>, usize, u64)>,
}

/// 96 MB: a few layers and mattes at screen size.
const CACHE_BYTES: usize = 96 << 20;

static CACHE: Mutex<Lru> = Mutex::new(Lru { budget: CACHE_BYTES, used: 0, tick: 0, entries: Vec::new() });

impl Lru {
    fn trim(&mut self) {
        while self.used > self.budget {
            let Some(i) = self.entries.iter().enumerate().min_by_key(|(_, e)| e.3).map(|(i, _)| i) else { break };
            self.used -= self.entries.swap_remove(i).2;
        }
    }

    fn get(&mut self, key: u64) -> Option<Arc<Picture>> {
        self.tick += 1;
        let tick = self.tick;
        let e = self.entries.iter_mut().find(|e| e.0 == key)?;
        e.3 = tick;
        Some(e.1.clone())
    }

    fn put(&mut self, key: u64, picture: Arc<Picture>) {
        let bytes = bytes_for(picture.width, picture.height, picture.format) as usize;
        if bytes > self.budget {
            return;
        }
        if let Some(i) = self.entries.iter().position(|e| e.0 == key) {
            self.used -= self.entries.swap_remove(i).2;
        }
        self.tick += 1;
        self.entries.push((key, picture, bytes, self.tick));
        self.used += bytes;
        self.trim();
    }
}

struct Shared;

impl Cache for Shared {
    fn get(&self, key: u64) -> Option<Arc<Picture>> {
        lock(&CACHE).get(key)
    }

    fn put(&self, key: u64, picture: Arc<Picture>) {
        lock(&CACHE).put(key, picture)
    }
}

/// Sets the cache's size in bytes (0 empties it and keeps nothing more).
#[unsafe(no_mangle)]
pub extern "C" fn dovo_img_cache_limit(bytes: u64) {
    guard((), || {
        let mut c = lock(&CACHE);
        c.budget = bytes.min(usize::MAX as u64) as usize;
        c.trim();
    })
}

// MARK: - Sources

/// A picture file opened for the engine: its bytes, described.
pub struct DovoImgSource {
    data: Vec<u8>,
    id: u64,
    probe: Probe,
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

fn open(data: Vec<u8>) -> Result<Box<DovoImgSource>, i32> {
    let probe = probe(&data).map_err(|e| describe(&Error::File(e)).0)?;
    Ok(Box::new(DovoImgSource { data, id: NEXT_ID.fetch_add(1, Ordering::Relaxed), probe }))
}

fn opened(r: Option<Result<Box<DovoImgSource>, i32>>, error: *mut i32) -> *mut DovoImgSource {
    let (source, code) = match r {
        Some(Ok(s)) => (Box::into_raw(s), OK),
        Some(Err(code)) => (ptr::null_mut(), code),
        None => (ptr::null_mut(), FAULT),
    };
    unsafe { put(error, code) };
    source
}

/// Opens the picture file at `path` (UTF-8): NULL with `*error` set when it can't be read or
/// isn't a picture the engine knows.
///
/// # Safety
/// `path` must be NULL or a NUL-terminated string; `error` NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_open_path(path: *const c_char, error: *mut i32) -> *mut DovoImgSource {
    let r = guarded(|| {
        let path = unsafe { text(path) }.ok_or(ARGUMENT)?;
        let data = std::fs::read(path).map_err(|_| IO)?;
        open(data)
    });
    opened(r.ok(), error)
}

/// Opens a picture file held in memory (copied).
///
/// # Safety
/// `data` must hold `len` readable bytes; `error` NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_open_memory(data: *const u8, len: usize, error: *mut i32) -> *mut DovoImgSource {
    let r = guarded(|| {
        if data.is_null() {
            return Err(ARGUMENT);
        }
        open(unsafe { std::slice::from_raw_parts(data, len) }.to_vec())
    });
    opened(r.ok(), error)
}

/// # Safety
/// `source` must be NULL or from dovo_img_open_*, released once, with no call using it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_source_free(source: *mut DovoImgSource) {
    guard((), || {
        if !source.is_null() {
            drop(unsafe { Box::from_raw(source) });
        }
    })
}

fn format_name(f: ImageFormat) -> &'static str {
    match f {
        ImageFormat::Jpeg => "jpeg",
        ImageFormat::Png => "png",
        ImageFormat::Apng => "apng",
        ImageFormat::Gif => "gif",
        ImageFormat::WebP => "webp",
        ImageFormat::Bmp => "bmp",
        ImageFormat::Tiff => "tiff",
        ImageFormat::Ico => "ico",
        ImageFormat::Heif => "heif",
        ImageFormat::Avif => "avif",
        ImageFormat::JpegXl => "jxl",
        ImageFormat::Psd => "psd",
        ImageFormat::Tga => "tga",
        ImageFormat::Svg => "svg",
    }
}

/// `s` as a JSON string.
fn json_text(out: &mut String, s: &str) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if (c as u32) < 0x20 => drop(write!(out, "\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn json_opt(out: &mut String, s: Option<&str>) {
    match s {
        Some(s) => json_text(out, s.trim_end_matches(['\0', ' '])),
        None => out.push_str("null"),
    }
}

/// The description of a source as JSON (UTF-8).
fn info_json(s: &DovoImgSource) -> String {
    let p = &s.probe;
    let m = &p.metadata;
    let turned = matches!(m.orientation, Orientation::Transpose | Orientation::Rotate90 | Orientation::Transverse | Orientation::Rotate270);
    let (dw, dh) = if turned { (p.height, p.width) } else { (p.width, p.height) };
    let summary = m.exif.as_deref().map(exif::summary).unwrap_or_default();
    let profile = m.icc.as_deref().and_then(icc::description);
    let mut o = String::with_capacity(512);
    let _ = write!(
        o,
        "{{\"format\":\"{}\",\"width\":{},\"height\":{},\"orientation\":{},\"displayWidth\":{dw},\"displayHeight\":{dh},\"frames\":{},\"animated\":{},\"loops\":{},\"durationMs\":{},\"hasAlpha\":{},\"bits\":{},\"bytes\":{},",
        format_name(p.format),
        p.width,
        p.height,
        m.orientation as u8,
        p.frames,
        p.animated,
        p.loops.map_or("null".into(), |l| l.to_string()),
        p.duration_ms,
        p.has_alpha.map_or("null", |a| if a { "true" } else { "false" }),
        p.bits.map_or("null".into(), |b| b.to_string()),
        s.data.len(),
    );
    let _ = write!(o, "\"hasProfile\":{},\"hasExif\":{},\"hasXmp\":{},\"hasLocation\":{},\"profile\":", m.icc.is_some(), m.exif.is_some(), m.xmp.is_some(), summary.location);
    json_opt(&mut o, profile.as_deref());
    o.push_str(",\"make\":");
    json_opt(&mut o, summary.make.as_deref());
    o.push_str(",\"model\":");
    json_opt(&mut o, summary.model.as_deref());
    o.push_str(",\"taken\":");
    json_opt(&mut o, summary.taken.as_deref());
    o.push('}');
    o
}

/// What the file says about itself, as a JSON object (release with dovo_buffer_free): format,
/// width, height (as stored), orientation (1-8), displayWidth, displayHeight (upright), frames,
/// animated, loops (null: plays once; 0: forever), durationMs, hasAlpha, bits, bytes,
/// hasProfile, hasExif, hasXmp, hasLocation, profile, make, model, taken (null when absent).
///
/// # Safety
/// `source` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_info(source: *const DovoImgSource) -> DovoBuffer {
    guard(DovoBuffer::from_vec(Vec::new()), || {
        let Some(s) = (unsafe { source.as_ref() }) else { return DovoBuffer::from_vec(Vec::new()) };
        DovoBuffer::from_vec(info_json(s).into_bytes())
    })
}

// MARK: - Jobs

/// One piece of work at a time: its limits, scratch folder, cancel flag, progress and result.
/// The calls that do the work block; cancel, progress and error may come from another thread.
pub struct DovoImgJob {
    cancel: AtomicBool,
    /// f32 bits.
    progress: AtomicU32,
    limits: Mutex<Limits>,
    scratch: Mutex<Option<PathBuf>>,
    error: Mutex<(i32, String)>,
}

#[unsafe(no_mangle)]
pub extern "C" fn dovo_img_job_new() -> *mut DovoImgJob {
    guard(ptr::null_mut(), || {
        Box::into_raw(Box::new(DovoImgJob {
            cancel: AtomicBool::new(false),
            progress: AtomicU32::new(0),
            limits: Mutex::new(Limits::DEFAULT),
            scratch: Mutex::new(None),
            error: Mutex::new((OK, String::new())),
        }))
    })
}

/// # Safety
/// `job` must be NULL or from dovo_img_job_new, released once, after its work returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_job_free(job: *mut DovoImgJob) {
    guard((), || {
        if !job.is_null() {
            drop(unsafe { Box::from_raw(job) });
        }
    })
}

/// Caps the pictures the job makes or reads: pixels and bytes of samples (0: the default,
/// 400 MP and 2 GB).
///
/// # Safety
/// `job` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_job_set_limits(job: *mut DovoImgJob, max_pixels: u64, max_bytes: u64) {
    guard((), || {
        if let Some(j) = unsafe { job.as_ref() } {
            let d = Limits::DEFAULT;
            *lock(&j.limits) = Limits {
                max_pixels: if max_pixels == 0 { d.max_pixels } else { max_pixels.min(d.max_pixels) },
                max_bytes: if max_bytes == 0 { d.max_bytes } else { max_bytes },
                ..d
            };
        }
    })
}

/// A folder for tiles of steps that read out of order (rotations, perspective); NULL: none, and
/// those steps keep the picture in memory.
///
/// # Safety
/// `job` must be NULL or valid; `path` NULL or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_job_set_scratch(job: *mut DovoImgJob, path: *const c_char) {
    guard((), || {
        if let Some(j) = unsafe { job.as_ref() } {
            *lock(&j.scratch) = unsafe { text(path) }.map(PathBuf::from);
        }
    })
}

/// Stops the job's work at its next check (it returns DOVO_IMG_CANCELLED); stays set.
///
/// # Safety
/// `job` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_job_cancel(job: *const DovoImgJob) {
    guard((), || {
        if let Some(j) = unsafe { job.as_ref() } {
            j.cancel.store(true, Ordering::Relaxed);
        }
    })
}

/// The share of the current work done, 0 to 1.
///
/// # Safety
/// `job` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_job_progress(job: *const DovoImgJob) -> f32 {
    guard(0.0, || unsafe { job.as_ref() }.map_or(0.0, |j| f32::from_bits(j.progress.load(Ordering::Relaxed))))
}

/// The last work's result (DOVO_IMG_OK or an error), its message copied NUL-terminated into
/// `out` (at most `cap` bytes).
///
/// # Safety
/// `job` must be NULL or valid; `out` NULL or `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_job_error(job: *const DovoImgJob, out: *mut c_char, cap: usize) -> i32 {
    guard(FAULT, || {
        let Some(j) = (unsafe { job.as_ref() }) else { return ARGUMENT };
        let e = lock(&j.error);
        unsafe { copy_text(&e.1, out, cap) };
        e.0
    })
}

/// Runs `f` as the job's work: its limits and flags in a [`Job`], the result recorded.
fn work(job: *const DovoImgJob, f: impl FnOnce(Job<'_>) -> Outcome) -> i32 {
    let Some(j) = (unsafe { job.as_ref() }) else { return ARGUMENT };
    j.progress.store(0, Ordering::Relaxed);
    let limits = *lock(&j.limits);
    let scratch = lock(&j.scratch).clone();
    let progress = |v: f32| j.progress.store(v.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed);
    let r = guarded(|| f(Job { limits, scratch: scratch.as_deref(), cancel: Some(&j.cancel), progress: Some(&progress) }));
    let (code, message) = match r {
        Ok(Ok(())) => {
            progress(1.0);
            (OK, String::new())
        }
        Ok(Err(e)) => e,
        Err(fault) => (FAULT, fault),
    };
    *lock(&j.error) = (code, message);
    code
}

/// # Safety
/// `p` must be NULL or a NUL-terminated string.
unsafe fn text<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok()
}

/// # Safety
/// `sources` must hold `count` pointers.
unsafe fn inputs<'a>(sources: *const *const DovoImgSource, count: usize) -> Result<Vec<Input<'a>>, (i32, String)> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if sources.is_null() || count > 256 {
        return fail(ARGUMENT, "inputs");
    }
    unsafe { std::slice::from_raw_parts(sources, count) }
        .iter()
        .map(|&s| unsafe { s.as_ref() }.map(|s| Input { data: &s.data, id: s.id }).ok_or((ARGUMENT, "a NULL input".to_string())))
        .collect()
}

/// # Safety
/// `data` must hold `len` readable bytes.
unsafe fn read_recipe(data: *const u8, len: usize) -> Result<recipe::Recipe, (i32, String)> {
    if data.is_null() {
        return fail(ARGUMENT, "recipe");
    }
    recipe::parse(unsafe { std::slice::from_raw_parts(data, len) }).map_err(|e| (RECIPE, format!("recipe: {}", e.0)))
}

fn engine<T>(r: Result<T, Error>) -> Result<T, (i32, String)> {
    r.map_err(|e| describe(&e))
}

/// The recipe's result at most `max_pixels` large, as RGBA in the picture's own colour space
/// (release with dovo_img_pixels_free): the result code (see dovo_img_job_error).
///
/// # Safety
/// `job` valid; `recipe` `recipe_len` bytes; `sources` `count` valid sources; `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_preview(
    job: *const DovoImgJob,
    recipe: *const u8,
    recipe_len: usize,
    sources: *const *const DovoImgSource,
    count: usize,
    max_pixels: u64,
    out: *mut DovoImgPixels,
) -> i32 {
    unsafe { put(out, DovoImgPixels::EMPTY) };
    work(job, |j| {
        let r = unsafe { read_recipe(recipe, recipe_len) }?;
        let inputs = unsafe { inputs(sources, count) }?;
        if out.is_null() {
            return fail(ARGUMENT, "out");
        }
        // The result is converted (or kept, when RGBA already) and handed over as it is: a
        // full-size preview of a 48 MP photo holds two copies at most, not four.
        let rgba = {
            let (picture, _) = engine(recipe::preview(&r, &inputs, max_pixels.clamp(1, 1 << 28) as usize, &Hooks::current(), &Shared, j))?;
            if picture.format == PixelFormat::new(Layout::Rgba, 8) { picture } else { engine(recipe::rgba8(&picture.view()))? }
        };
        let pixels = engine(hand_over(rgba))?;
        unsafe { put(out, pixels) };
        Ok(())
    })
}

/// The subject of an 8-bit RGBA `picture` (straight alpha, as a preview hands it out) as gray
/// mattes stacked top to bottom in `out` (release with dovo_img_pixels_free), each the picture's
/// size, `out.frames` of them: all of the subject first (its edge fitted to the picture, and with
/// `flags` bit 0 the text near it kept), then each thing in front on its own, then (bit 0) each
/// block of text on its own (DOVO_IMG_FEATURE_INSTANCES). A tap picks a thing by its matte; the
/// result code (see dovo_img_job_error).
///
/// # Safety
/// `job` valid; `picture` NULL or valid, its `len` bytes readable; `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_subject_instances(job: *const DovoImgJob, picture: *const DovoImgPixels, flags: u32, out: *mut DovoImgPixels) -> i32 {
    unsafe { put(out, DovoImgPixels::EMPTY) };
    work(job, |_| {
        if out.is_null() || flags > 1 {
            return fail(ARGUMENT, "out");
        }
        let Some(p) = (unsafe { picture.as_ref() }) else { return fail(ARGUMENT, "picture") };
        let (w, h) = (p.width as usize, p.height as usize);
        if p.ptr.is_null() || p.channels != 4 || p.frames != 1 || w == 0 || h == 0 || w.checked_mul(h).and_then(|n| n.checked_mul(4)) != Some(p.len) {
            return fail(ARGUMENT, "picture");
        }
        let bytes = unsafe { std::slice::from_raw_parts(p.ptr, p.len) }.to_vec();
        let Some(rgba) = Picture::from_u8(w, h, PixelFormat::new(Layout::Rgba, 8), bytes) else { return fail(ARGUMENT, "picture") };
        let mattes = match subject::things(&Hooks::current(), &rgba, flags & 1 != 0) {
            Ok(m) => m,
            Err(Error::Unsupported(_)) => return fail(UNSUPPORTED, "not supported: finding the subject"),
            Err(Error::Platform(_)) => return fail(PLATFORM, "the system failed: finding things in front"),
            Err(e) => return engine(Err(e)),
        };
        unsafe { put(out, engine(pack(&mattes))?) };
        Ok(())
    })
}

/// Frames `first ..` (at most `count`) of an animated GIF, PNG or WebP, each fitted into
/// `max_pixels` (0: full size), as RGBA stacked top to bottom in `out` (release with
/// dovo_img_pixels_free), and their delays in `delays_ms` (`count` entries; NULL: not wanted).
///
/// # Safety
/// `job` and `source` valid; `out` writable; `delays_ms` NULL or `count` writable entries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_frames(
    job: *const DovoImgJob,
    source: *const DovoImgSource,
    first: u32,
    count: u32,
    max_pixels: u64,
    out: *mut DovoImgPixels,
    delays_ms: *mut u32,
) -> i32 {
    unsafe { put(out, DovoImgPixels::EMPTY) };
    work(job, |j| {
        let Some(s) = (unsafe { source.as_ref() }) else { return fail(ARGUMENT, "source") };
        if out.is_null() || count == 0 {
            return fail(ARGUMENT, "out");
        }
        let frames = engine(recipe::animation_frames(&s.data, first as usize, count as usize, max_pixels.min(1 << 28) as usize, j))?;
        let pictures: Vec<Picture> = frames.iter().map(|f| f.0.clone()).collect();
        if !delays_ms.is_null() {
            let delays = unsafe { std::slice::from_raw_parts_mut(delays_ms, count as usize) };
            for (d, f) in delays.iter_mut().zip(&frames) {
                *d = f.1;
            }
        }
        unsafe { put(out, engine(pack(&pictures))?) };
        Ok(())
    })
}

/// Runs the recipe and saves it as its OUTPUT says into `path` (UTF-8). A recipe that saves one
/// file per frame needs `{n}` in the path, replaced by each frame's number from 1 (zero-padded
/// to the same width). Files are written beside their path and moved into place when complete.
///
/// # Safety
/// `job` valid; `recipe` `recipe_len` bytes; `sources` `count` valid sources; `path` a
/// NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_run(job: *const DovoImgJob, recipe: *const u8, recipe_len: usize, sources: *const *const DovoImgSource, count: usize, path: *const c_char) -> i32 {
    work(job, |j| {
        let r = unsafe { read_recipe(recipe, recipe_len) }?;
        let inputs = unsafe { inputs(sources, count) }?;
        let Some(path) = (unsafe { text(path) }) else { return fail(ARGUMENT, "path") };
        let files = engine(recipe::run(&r, &inputs, &Hooks::current(), &Shared, j))?;
        if files.len() > 1 && !path.contains("{n}") {
            return fail(ARGUMENT, "a path without {n} for one file per frame");
        }
        let digits = files.len().to_string().len();
        for (i, file) in files.iter().enumerate() {
            let target = if files.len() > 1 { path.replace("{n}", &format!("{:0digits$}", i + 1)) } else { path.to_string() };
            save(Path::new(&target), file).map_err(|e| (IO, format!("writing {target}: {e}")))?;
        }
        Ok(())
    })
}

/// Writes `data` next to `path`, then moves it into place.
fn save(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let mut part = path.as_os_str().to_owned();
    part.push(".part");
    let part = PathBuf::from(part);
    let r = std::fs::write(&part, data).and_then(|()| std::fs::rename(&part, path));
    if r.is_err() {
        let _ = std::fs::remove_file(&part);
    }
    r
}

/// Runs a recipe that saves one file into `out` (release with dovo_buffer_free).
///
/// # Safety
/// As dovo_img_run; `out` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_img_run_to_buffer(job: *const DovoImgJob, recipe: *const u8, recipe_len: usize, sources: *const *const DovoImgSource, count: usize, out: *mut DovoBuffer) -> i32 {
    unsafe { put(out, DovoBuffer::from_vec(Vec::new())) };
    work(job, |j| {
        let r = unsafe { read_recipe(recipe, recipe_len) }?;
        let inputs = unsafe { inputs(sources, count) }?;
        if out.is_null() {
            return fail(ARGUMENT, "out");
        }
        let mut files = engine(recipe::run(&r, &inputs, &Hooks::current(), &Shared, j))?;
        if files.len() != 1 {
            return fail(ARGUMENT, "a recipe that saves several files");
        }
        unsafe { put(out, DovoBuffer::from_vec(files.remove(0))) };
        Ok(())
    })
}

// MARK: - Kept in release builds

/// Lists every entry so a release build's dead-code stripping keeps them all: the Dart layer
/// finds them by name at run time, and nothing else may reference them.
macro_rules! keep {
    ($($f:ident),* $(,)?) => {
        // Read by the linker, not by code.
        #[cfg_attr(not(test), allow(dead_code))]
        struct Keep([*const (); [$(stringify!($f)),*].len()]);
        // Only addresses, never called through.
        unsafe impl Sync for Keep {}
        #[used]
        static KEEP: Keep = Keep([$($f as *const ()),*]);
        #[cfg(test)]
        const KEPT: &[&str] = &[$(stringify!($f)),*];
    };
}

keep!(
    dovo_img_pixels_new,
    dovo_img_pixels_free,
    dovo_img_buffer_new,
    dovo_img_set_platform,
    dovo_img_features,
    dovo_img_cache_limit,
    dovo_img_open_path,
    dovo_img_open_memory,
    dovo_img_source_free,
    dovo_img_info,
    dovo_img_job_new,
    dovo_img_job_free,
    dovo_img_job_set_limits,
    dovo_img_job_set_scratch,
    dovo_img_job_cancel,
    dovo_img_job_progress,
    dovo_img_job_error,
    dovo_img_preview,
    dovo_img_frames,
    dovo_img_run,
    dovo_img_subject_instances,
    dovo_img_run_to_buffer,
    dovo_buffer_free,
);

#[cfg(test)]
mod tests;
