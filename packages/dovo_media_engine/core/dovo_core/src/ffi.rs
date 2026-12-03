//! The C interface (include/dovo_core.h). Every entry point runs the core under a fault guard:
//! a trap ends the reader or decoder it happened in, is counted, and never unwinds into the
//! caller.

use std::any::Any;
use std::cell::RefCell;
use std::ffi::{CStr, c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Once, OnceLock};

use crate::containers;
use crate::decoders::audio::{AudioDecoder, DynamicRange};
use crate::decoders::video::{PicturePlanes, VideoDecoder, VideoPicture};
use crate::io::{ByteSource, FileSource, Source, in_bounds};
use crate::media::{Colour, Container, FormatChange, Packet, Reader, Track, TrackKind};

pub const NONE: i64 = i64::MIN;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct DovoBytes {
    pub ptr: *const u8,
    pub len: usize,
}

impl DovoBytes {
    const ABSENT: DovoBytes = DovoBytes { ptr: ptr::null(), len: 0 };

    fn of(bytes: &[u8]) -> DovoBytes {
        // A present empty value still gets a non-null pointer.
        DovoBytes { ptr: if bytes.is_empty() { ptr::NonNull::dangling().as_ptr() } else { bytes.as_ptr() }, len: bytes.len() }
    }

    fn opt<T: AsRef<[u8]>>(v: &Option<T>) -> DovoBytes {
        v.as_ref().map_or(DovoBytes::ABSENT, |b| DovoBytes::of(b.as_ref()))
    }
}

#[repr(C)]
pub struct DovoBuffer {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

impl DovoBuffer {
    fn from_vec(v: Vec<u8>) -> DovoBuffer {
        let mut v = std::mem::ManuallyDrop::new(v);
        DovoBuffer { ptr: v.as_mut_ptr(), len: v.len(), cap: v.capacity() }
    }
}

/// Times handed to the caller: release with dovo_times_free.
#[repr(C)]
pub struct DovoTimes {
    pub ptr: *mut i64,
    pub len: usize,
    pub cap: usize,
}

impl DovoTimes {
    fn from_vec(v: Vec<i64>) -> DovoTimes {
        let mut v = std::mem::ManuallyDrop::new(v);
        DovoTimes { ptr: v.as_mut_ptr(), len: v.len(), cap: v.capacity() }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct DovoSource {
    pub context: *mut c_void,
    pub size: i64,
    pub read: Option<unsafe extern "C" fn(*mut c_void, i64, *mut u8, usize) -> i32>,
    pub reopen: Option<unsafe extern "C" fn(*mut c_void, *mut DovoSource) -> i32>,
    pub release: Option<unsafe extern "C" fn(*mut c_void)>,
}

#[repr(C)]
pub struct DovoTrack {
    pub number: i64,
    pub kind: i32,
    pub is_default: u8,
    pub is_forced: u8,
    pub is_enabled: u8,
    pub unsupported_encoding: u8,
    pub codec_id: DovoBytes,
    pub codec_private: DovoBytes,
    pub four_cc: DovoBytes,
    pub language: DovoBytes,
    pub name: DovoBytes,
    pub default_duration_ns: i64,
    pub width: i64,
    pub height: i64,
    pub display_width: i64,
    pub display_height: i64,
    pub interlaced: i64,
    pub field_order: i64,
    pub sample_rate: f64,
    pub output_sample_rate: f64,
    pub channels: i64,
    pub bit_depth: i64,
    pub stripped_header: DovoBytes,
    pub codec_delay_ns: i64,
    pub colour_matrix: i64,
    pub colour_transfer: i64,
    pub colour_primaries: i64,
    pub max_cll: i64,
    pub max_fall: i64,
    pub full_range: u8,
    pub mastering: *const f64,
    pub mastering_len: usize,
    pub dolby_vision_type: DovoBytes,
    pub dolby_vision_record: DovoBytes,
}

impl DovoTrack {
    fn of(t: &Track) -> DovoTrack {
        let o = |v: Option<i64>| v.unwrap_or(NONE);
        DovoTrack {
            number: t.number,
            kind: t.kind as i32,
            is_default: t.is_default as u8,
            is_forced: t.is_forced as u8,
            is_enabled: t.is_enabled as u8,
            unsupported_encoding: t.unsupported_encoding as u8,
            codec_id: DovoBytes::of(t.codec_id.as_bytes()),
            codec_private: DovoBytes::opt(&t.codec_private),
            four_cc: DovoBytes::opt(&t.four_cc),
            language: DovoBytes::opt(&t.language),
            name: DovoBytes::opt(&t.name),
            default_duration_ns: o(t.default_duration_ns),
            width: t.width,
            height: t.height,
            display_width: o(t.display_width),
            display_height: o(t.display_height),
            interlaced: t.interlaced,
            field_order: t.field_order,
            sample_rate: t.sample_rate,
            output_sample_rate: t.output_sample_rate.unwrap_or(f64::NAN),
            channels: t.channels,
            bit_depth: o(t.bit_depth),
            stripped_header: DovoBytes::opt(&t.stripped_header),
            codec_delay_ns: t.codec_delay_ns,
            colour_matrix: o(t.colour.matrix),
            colour_transfer: o(t.colour.transfer),
            colour_primaries: o(t.colour.primaries),
            max_cll: o(t.colour.max_cll),
            max_fall: o(t.colour.max_fall),
            full_range: t.colour.full_range as u8,
            mastering: t.colour.mastering.as_ref().map_or(ptr::null(), |m| m.as_ptr()),
            mastering_len: t.colour.mastering.as_ref().map_or(0, |m| m.len()),
            dolby_vision_type: t.dolby_vision.as_ref().map_or(DovoBytes::ABSENT, |d| DovoBytes::of(d.0.as_bytes())),
            dolby_vision_record: t.dolby_vision.as_ref().map_or(DovoBytes::ABSENT, |d| DovoBytes::of(&d.1)),
        }
    }

    unsafe fn to_track(&self) -> Option<Track> {
        let bytes = |b: DovoBytes| -> Option<Vec<u8>> {
            if b.ptr.is_null() {
                None
            } else if b.len == 0 {
                Some(Vec::new())
            } else {
                Some(unsafe { std::slice::from_raw_parts(b.ptr, b.len) }.to_vec())
            }
        };
        let utf8 = |b: DovoBytes| -> Option<String> {
            bytes(b).and_then(|v| String::from_utf8(v).ok())
        };
        let codec_id = utf8(self.codec_id).filter(|s| !s.is_empty())?;
        let opt = |v: i64| (v != NONE).then_some(v);
        let kind = match self.kind {
            1 => TrackKind::Video,
            2 => TrackKind::Audio,
            17 => TrackKind::Subtitle,
            _ => TrackKind::Other,
        };
        let mastering = if !self.mastering.is_null() && self.mastering_len > 0 {
            Some(unsafe { std::slice::from_raw_parts(self.mastering, self.mastering_len) }.to_vec())
        } else {
            None
        };
        let dolby_vision = match (utf8(self.dolby_vision_type), bytes(self.dolby_vision_record)) {
            (Some(t), Some(r)) => Some((t, r)),
            _ => None,
        };
        Some(Track {
            number: self.number,
            kind,
            codec_id,
            codec_private: bytes(self.codec_private),
            four_cc: utf8(self.four_cc),
            language: utf8(self.language),
            name: utf8(self.name),
            is_default: self.is_default != 0,
            is_forced: self.is_forced != 0,
            is_enabled: self.is_enabled != 0,
            default_duration_ns: opt(self.default_duration_ns),
            width: self.width,
            height: self.height,
            display_width: opt(self.display_width),
            display_height: opt(self.display_height),
            interlaced: self.interlaced,
            field_order: self.field_order,
            sample_rate: self.sample_rate,
            output_sample_rate: (!self.output_sample_rate.is_nan()).then_some(self.output_sample_rate),
            channels: self.channels,
            bit_depth: opt(self.bit_depth),
            stripped_header: bytes(self.stripped_header),
            unsupported_encoding: self.unsupported_encoding != 0,
            codec_delay_ns: self.codec_delay_ns,
            colour: Colour {
                matrix: opt(self.colour_matrix),
                transfer: opt(self.colour_transfer),
                primaries: opt(self.colour_primaries),
                full_range: self.full_range != 0,
                max_cll: opt(self.max_cll),
                max_fall: opt(self.max_fall),
                mastering,
            },
            dolby_vision,
        })
    }
}

#[repr(C)]
pub struct DovoPacket {
    pub track: i64,
    pub pts_ns: i64,
    pub duration_ns: i64,
    pub dts_ns: i64,
    pub discard_padding_ns: i64,
    pub trim_before_ns: i64,
    pub stated_ns: i64,
    pub stated_precision_ns: i64,
    pub keyframe: u8,
    pub decode_only: u8,
    pub data: DovoBuffer,
    pub format: *const DovoTrack,
}

#[repr(C)]
pub struct DovoPacketList {
    pub ptr: *mut DovoPacket,
    pub len: usize,
    pub cap: usize,
}

impl DovoPacketList {
    fn from_vec(v: Vec<DovoPacket>) -> DovoPacketList {
        let mut v = std::mem::ManuallyDrop::new(v);
        DovoPacketList { ptr: v.as_mut_ptr(), len: v.len(), cap: v.capacity() }
    }
}

fn c_packet(p: Packet, format: *const DovoTrack) -> DovoPacket {
    let o = |v: Option<i64>| v.unwrap_or(NONE);
    DovoPacket {
        track: p.track,
        pts_ns: p.pts_ns,
        duration_ns: o(p.duration_ns),
        dts_ns: o(p.dts_ns),
        discard_padding_ns: p.discard_padding_ns,
        trim_before_ns: o(p.trim_before_ns),
        stated_ns: o(p.stated_duration.map(|s| s.0)),
        stated_precision_ns: o(p.stated_duration.map(|s| s.1)),
        keyframe: p.keyframe as u8,
        decode_only: p.decode_only as u8,
        data: DovoBuffer::from_vec(p.data),
        format,
    }
}

// MARK: - Faults

static FAULTS: AtomicU64 = AtomicU64::new(0);
static LAST_FAULT: Mutex<String> = Mutex::new(String::new());
static QUIET: Once = Once::new();

thread_local! {
    /// The description of the fault this thread is unwinding from, taken by the guard that
    /// catches it.
    static THIS_FAULT: RefCell<String> = const { RefCell::new(String::new()) };
}

fn payload_text(payload: &(dyn Any + Send)) -> String {
    payload
        .downcast_ref::<&str>()
        .map(|s| s.to_string())
        .or_else(|| payload.downcast_ref::<String>().cloned())
        .unwrap_or_default()
}

/// Faults are recorded, never printed (nothing is logged).
fn install_fault_hook() {
    // Unit tests keep the default hook, so their own failures still print.
    if cfg!(test) {
        return;
    }
    QUIET.call_once(|| {
        std::panic::set_hook(Box::new(|info| {
            let at = info.location().map(|l| format!(" at {}:{}", l.file(), l.line())).unwrap_or_default();
            let text = format!("{}{at}", payload_text(info.payload()));
            let _ = THIS_FAULT.try_with(|t| t.replace(text.clone()));
            if let Ok(mut last) = LAST_FAULT.lock() {
                *last = text;
            }
        }));
    });
}

/// Runs `f` under the fault guard: its value, or the description of the fault that ended it
/// (never empty). Each call answers for its own work only, whatever other threads meet meanwhile.
pub(crate) fn guarded<T>(f: impl FnOnce() -> T) -> Result<T, String> {
    install_fault_hook();
    let _ = THIS_FAULT.try_with(|t| t.borrow_mut().clear());
    catch_unwind(AssertUnwindSafe(f)).map_err(|payload| {
        FAULTS.fetch_add(1, Ordering::Relaxed);
        let mut text = THIS_FAULT.try_with(|t| t.take()).unwrap_or_default();
        if text.is_empty() {
            text = payload_text(&*payload);
        }
        if text.is_empty() {
            text = "fault".to_string();
        }
        text
    })
}

/// `f`'s value, or `fallback` when it faults.
fn guard<T>(fallback: T, f: impl FnOnce() -> T) -> T {
    guarded(f).unwrap_or(fallback)
}

#[unsafe(no_mangle)]
pub extern "C" fn dovo_core_version() -> *const c_char {
    guard(ptr::null(), || concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr() as *const c_char)
}

#[unsafe(no_mangle)]
pub extern "C" fn dovo_core_faults() -> u64 {
    guard(0, || FAULTS.load(Ordering::Relaxed))
}

/// Copies `text` NUL-terminated into `out` (at most `cap` bytes): the length copied.
///
/// # Safety
/// `out` must be NULL or hold `cap` writable bytes.
unsafe fn copy_text(text: &str, out: *mut c_char, cap: usize) -> usize {
    if text.is_empty() || out.is_null() || cap == 0 {
        return 0;
    }
    let n = text.len().min(cap - 1);
    unsafe {
        ptr::copy_nonoverlapping(text.as_ptr(), out as *mut u8, n);
        *out.add(n) = 0;
    }
    n
}

/// Writes `value` through `out` unless it is NULL.
///
/// # Safety
/// `out` must be NULL or valid for a write.
unsafe fn put<T>(out: *mut T, value: T) {
    if !out.is_null() {
        unsafe { out.write(value) };
    }
}

/// # Safety
/// `out` must hold `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_core_last_fault(out: *mut c_char, cap: usize) -> usize {
    guard(0, || {
        let last = LAST_FAULT.lock().map(|s| s.clone()).unwrap_or_default();
        unsafe { copy_text(&last, out, cap) }
    })
}

// MARK: - Sources

/// The platform's source behind its callbacks; calls are serialised, as the platform's sources
/// belong to one thread at a time.
struct CallbackSource {
    callbacks: DovoSource,
    lock: Mutex<()>,
}

// The platform promises its callbacks may be called from any one thread at a time.
unsafe impl Send for CallbackSource {}
unsafe impl Sync for CallbackSource {}

impl Drop for CallbackSource {
    fn drop(&mut self) {
        if let Some(release) = self.callbacks.release {
            unsafe { release(self.callbacks.context) };
        }
    }
}

impl ByteSource for CallbackSource {
    fn size(&self) -> i64 {
        self.callbacks.size
    }

    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        if !in_bounds(self.callbacks.size, offset, count) {
            return None;
        }
        let read = self.callbacks.read?;
        let mut out = vec![0u8; count];
        let _held = self.lock.lock().ok()?;
        let ok = unsafe { read(self.callbacks.context, offset, out.as_mut_ptr(), count) };
        (ok == 1).then_some(out)
    }

    fn reopen(&self) -> Option<Source> {
        let reopen = self.callbacks.reopen?;
        let mut fresh = DovoSource { context: ptr::null_mut(), size: 0, read: None, reopen: None, release: None };
        let _held = self.lock.lock().ok()?;
        if unsafe { reopen(self.callbacks.context, &mut fresh) } != 1 {
            return None;
        }
        Some(Arc::new(CallbackSource { callbacks: fresh, lock: Mutex::new(()) }))
    }
}

// MARK: - Readers

pub struct DovoReader {
    reader: Box<dyn Reader>,
    /// The fault that ended the reader: no more packets.
    fault: OnceLock<String>,
    tracks_version: u64,
    tracks_seen: Vec<Track>,
    /// The last packet's new format, kept alive for the pointer handed out with it.
    format: Option<(Box<Track>, Box<DovoTrack>)>,
}

impl DovoReader {
    fn new(reader: Box<dyn Reader>) -> *mut DovoReader {
        let tracks_seen = reader.tracks().to_vec();
        Box::into_raw(Box::new(DovoReader { reader, fault: OnceLock::new(), tracks_version: 1, tracks_seen, format: None }))
    }

    fn note_tracks(&mut self) {
        if self.reader.tracks() != self.tracks_seen.as_slice() {
            self.tracks_seen = self.reader.tracks().to_vec();
            self.tracks_version += 1;
        }
    }

    /// `result`'s value, or `fallback` when it is a fault, which ends the reader.
    fn settle<T>(&self, result: Result<T, String>, fallback: T) -> T {
        result.unwrap_or_else(|fault| {
            let _ = self.fault.set(fault);
            fallback
        })
    }
}

/// `f` on a live reader under the guard; `fallback` when `reader` is NULL or ended, or when `f`
/// faults (which ends it).
///
/// # Safety
/// `reader` must be NULL or valid.
unsafe fn with_reader<T>(reader: *const DovoReader, fallback: T, f: impl FnOnce(&DovoReader) -> T) -> T {
    let Some(r) = (unsafe { reader.as_ref() }) else { return fallback };
    if r.fault.get().is_some() {
        return fallback;
    }
    let result = guarded(|| f(r));
    r.settle(result, fallback)
}

/// [with_reader] for calls that move the reader.
///
/// # Safety
/// `reader` must be NULL or valid.
unsafe fn with_reader_mut<T>(reader: *mut DovoReader, fallback: T, f: impl FnOnce(&mut DovoReader) -> T) -> T {
    let Some(r) = (unsafe { reader.as_mut() }) else { return fallback };
    if r.fault.get().is_some() {
        return fallback;
    }
    let result = guarded(|| f(&mut *r));
    r.settle(result, fallback)
}

fn extension(ext: *const c_char) -> String {
    if ext.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ext) }.to_string_lossy().to_lowercase()
}

/// # Safety
/// `source` must be a valid source; `extension` NULL or NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_open(source: DovoSource, container: i32, extension_: *const c_char) -> *mut DovoReader {
    guard(ptr::null_mut(), move || {
        // Taken first, so it is released whatever happens next.
        let source: Source = Arc::new(CallbackSource { callbacks: source, lock: Mutex::new(()) });
        let ext = extension(extension_);
        let Some(container) = Container::from_raw(container) else { return ptr::null_mut() };
        containers::open(source, container, &ext).map_or(ptr::null_mut(), DovoReader::new)
    })
}

/// # Safety
/// `path` and `extension` NULL or NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_open_file(path: *const c_char, container: i32, extension_: *const c_char) -> *mut DovoReader {
    guard(ptr::null_mut(), move || {
        if path.is_null() {
            return ptr::null_mut();
        }
        let path = unsafe { CStr::from_ptr(path) }.to_string_lossy().into_owned();
        let ext = extension(extension_);
        let Some(container) = Container::from_raw(container) else { return ptr::null_mut() };
        let Some(source) = FileSource::open(std::path::Path::new(&path)) else { return ptr::null_mut() };
        containers::open(Arc::new(source), container, &ext).map_or(ptr::null_mut(), DovoReader::new)
    })
}

/// # Safety
/// `reader` from dovo_reader_open*, or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_free(reader: *mut DovoReader) {
    guard((), || {
        if !reader.is_null() {
            drop(unsafe { Box::from_raw(reader) });
        }
    })
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_fault(reader: *const DovoReader, out: *mut c_char, cap: usize) -> usize {
    guard(0, || {
        let Some(r) = (unsafe { reader.as_ref() }) else { return 0 };
        let Some(fault) = r.fault.get() else { return 0 };
        unsafe { copy_text(fault, out, cap) }
    })
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_container(reader: *const DovoReader) -> i32 {
    unsafe { with_reader(reader, -1, |r| r.reader.container() as i32) }
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_duration_ns(reader: *const DovoReader) -> i64 {
    unsafe { with_reader(reader, 0, |r| r.reader.duration_ns()) }
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_tracks_version(reader: *const DovoReader) -> u64 {
    guard(0, || unsafe { reader.as_ref() }.map_or(0, |r| r.tracks_version))
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_track_count(reader: *const DovoReader) -> usize {
    guard(0, || unsafe { reader.as_ref() }.map_or(0, |r| r.tracks_seen.len()))
}

/// # Safety
/// `reader` must be NULL or valid; `out` NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_track(reader: *const DovoReader, index: usize, out: *mut DovoTrack) -> i32 {
    guard(0, || {
        let Some(r) = (unsafe { reader.as_ref() }) else { return 0 };
        match r.tracks_seen.get(index) {
            Some(t) if !out.is_null() => {
                unsafe { out.write(DovoTrack::of(t)) };
                1
            }
            _ => 0,
        }
    })
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_attachment_count(reader: *const DovoReader) -> usize {
    unsafe { with_reader(reader, 0, |r| r.reader.attachments().len()) }
}

/// # Safety
/// `reader` must be NULL or valid; the out pointers valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_attachment(
    reader: *const DovoReader,
    index: usize,
    name: *mut DovoBytes,
    mime: *mut DovoBytes,
    data: *mut DovoBytes,
) -> i32 {
    if name.is_null() || mime.is_null() || data.is_null() {
        return 0;
    }
    unsafe {
        with_reader(reader, 0, |r| {
            let Some(a) = r.reader.attachments().get(index) else { return 0 };
            name.write(DovoBytes::of(a.name.as_bytes()));
            mime.write(DovoBytes::of(a.mime.as_bytes()));
            data.write(DovoBytes::of(&a.data));
            1
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_seek(reader: *mut DovoReader, ns: i64, video_track: i64) {
    let video = (video_track != NONE).then_some(video_track);
    unsafe {
        with_reader_mut(reader, (), |r| {
            r.reader.seek(ns, video);
            r.note_tracks();
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid; `out` valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_next_packet(reader: *mut DovoReader, out: *mut DovoPacket) -> i32 {
    if out.is_null() {
        return 0;
    }
    unsafe {
        with_reader_mut(reader, 0, |r| {
            r.format = None;
            let packet = r.reader.next_packet();
            r.note_tracks();
            let Some(mut p) = packet else { return 0 };
            let format = p.format.take().map(|f| {
                let c = Box::new(DovoTrack::of(&f));
                (f, c)
            });
            let format_ptr = format.as_ref().map_or(ptr::null(), |(_, c)| &**c as *const DovoTrack);
            r.format = format;
            out.write(c_packet(p, format_ptr));
            1
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid; `tracks` NULL to clear or `count` readable i64 values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_set_track_filter(reader: *mut DovoReader, tracks: *const i64, count: usize) {
    unsafe {
        with_reader_mut(reader, (), |r| {
            let filter = if tracks.is_null() {
                None
            } else {
                let slice = if count == 0 { &[] } else { std::slice::from_raw_parts(tracks, count) };
                Some(slice.iter().copied().collect())
            };
            r.reader.set_track_filter(filter);
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid; `out_times` and `out_offsets` valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_cue_clusters(
    reader: *mut DovoReader,
    track: i64,
    from_ns: i64,
    to_ns: i64,
    out_times: *mut DovoTimes,
    out_offsets: *mut DovoTimes,
) -> i32 {
    if out_times.is_null() || out_offsets.is_null() {
        return 0;
    }
    unsafe {
        with_reader_mut(reader, 0, |r| {
            let Some((times, offsets)) = r.reader.cue_clusters(track, from_ns, to_ns) else { return 0 };
            out_times.write(DovoTimes::from_vec(times));
            out_offsets.write(DovoTimes::from_vec(offsets));
            1
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid; `out_offsets` valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_cue_cluster_offsets(reader: *mut DovoReader, track: i64, out_offsets: *mut DovoTimes) -> i32 {
    if out_offsets.is_null() {
        return 0;
    }
    unsafe {
        with_reader_mut(reader, 0, |r| {
            let Some(offsets) = r.reader.cue_cluster_offsets(track) else { return 0 };
            out_offsets.write(DovoTimes::from_vec(offsets));
            1
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid; `out` valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_packets_in_cluster(reader: *mut DovoReader, offset: i64, out: *mut DovoPacketList) -> i32 {
    if out.is_null() {
        return 0;
    }
    unsafe {
        with_reader_mut(reader, 0, |r| {
            let Some(packets) = r.reader.packets_in_cluster(offset) else { return 0 };
            let converted: Vec<DovoPacket> = packets.into_iter().map(|p| c_packet(p, ptr::null())).collect();
            out.write(DovoPacketList::from_vec(converted));
            1
        })
    }
}

/// # Safety
/// `packets` from the core, released once (each packet's `data` is freed with `dovo_buffer_free`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_packets_free(packets: DovoPacketList) {
    guard((), || {
        if !packets.ptr.is_null() && packets.cap > 0 {
            drop(unsafe { Vec::from_raw_parts(packets.ptr, packets.len, packets.cap) });
        }
    })
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_capabilities(reader: *const DovoReader) -> u32 {
    unsafe { with_reader(reader, 0, |r| r.reader.capabilities()) }
}

/// # Safety
/// `reader` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_chapter_count(reader: *const DovoReader) -> usize {
    unsafe { with_reader(reader, 0, |r| r.reader.chapters().len()) }
}

/// # Safety
/// `reader` must be NULL or valid; the out pointers valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_chapter(
    reader: *const DovoReader,
    index: usize,
    out_start_ns: *mut i64,
    out_title: *mut DovoBytes,
) -> i32 {
    if out_start_ns.is_null() || out_title.is_null() {
        return 0;
    }
    unsafe {
        with_reader(reader, 0, |r| {
            let Some(c) = r.reader.chapters().get(index) else { return 0 };
            out_start_ns.write(c.start_ns);
            out_title.write(DovoBytes::opt(&c.title.as_ref().map(|s| s.as_bytes())));
            1
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid; the out pointers valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_disc_info(reader: *const DovoReader, out_name: *mut DovoBytes, out_bytes: *mut i64) -> i32 {
    if out_name.is_null() || out_bytes.is_null() {
        return 0;
    }
    unsafe {
        with_reader(reader, 0, |r| {
            let Some((name, bytes)) = r.reader.disc_info() else { return 0 };
            out_name.write(DovoBytes::of(name.as_bytes()));
            out_bytes.write(bytes);
            1
        })
    }
}

/// # Safety
/// `reader` must be NULL or valid; the out pointers valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_scan_keyframes(
    reader: *mut DovoReader,
    video_track: i64,
    progress: Option<extern "C" fn(*mut c_void, i64, u8) -> u8>,
    ctx: *mut c_void,
    out_keys: *mut DovoTimes,
    out_changes: *mut DovoTimes,
    out_end_ns: *mut i64,
) -> i32 {
    if out_keys.is_null() || out_changes.is_null() || out_end_ns.is_null() {
        return 0;
    }
    unsafe {
        with_reader_mut(reader, 0, |r| {
            let mut cb = |pts_ns: i64, change: bool| -> bool { progress.is_none_or(|f| f(ctx, pts_ns, change as u8) != 0) };
            let Some(scan) = r.reader.scan_keyframes(video_track, &mut cb) else { return 0 };
            out_keys.write(DovoTimes::from_vec(scan.keys));
            out_changes.write(DovoTimes::from_vec(scan.changes));
            out_end_ns.write(scan.end_ns);
            1
        })
    }
}

/// # Safety
/// `head` must hold `len` readable bytes; `out_size` and `out_start` NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_ts_packet_layout(head: *const u8, len: usize, out_size: *mut i64, out_start: *mut i64) -> i32 {
    guard(0, || {
        if head.is_null() || len == 0 {
            return 0;
        }
        let slice = unsafe { std::slice::from_raw_parts(head, len) };
        let Some((size, start)) = containers::mpeg_ts::MpegTsReader::packet_layout(slice) else { return 0 };
        unsafe {
            put(out_size, size);
            put(out_start, start);
        }
        1
    })
}

/// # Safety
/// `path` must be NULL or a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_disc_is_candidate(path: *const c_char) -> i32 {
    guard(0, || {
        if path.is_null() {
            return 0;
        }
        let p = unsafe { CStr::from_ptr(path) }.to_string_lossy();
        i32::from(containers::disc::is_candidate(std::path::Path::new(p.as_ref())))
    })
}

const DISC_OK: i32 = 0;
const DISC_NOT_DISC: i32 = 1;
const DISC_NO_TITLE: i32 = 3;

fn disc_error_code(err: containers::disc::fs::DiscError) -> i32 {
    match err {
        containers::disc::fs::DiscError::Encrypted => 2,
        containers::disc::fs::DiscError::NoTitle => DISC_NO_TITLE,
    }
}

/// The reader of the disc at `location`, with its DOVO_DISC_* status.
fn open_disc(location: Option<containers::disc::fs::DiscLocation>) -> (*mut DovoReader, i32) {
    let Some(location) = location else { return (ptr::null_mut(), DISC_NOT_DISC) };
    match containers::disc::open_location(&location) {
        Ok(reader) => (DovoReader::new(reader), DISC_OK),
        Err(e) => (ptr::null_mut(), disc_error_code(e)),
    }
}

/// # Safety
/// `path` must be NULL or a NUL-terminated UTF-8 string; `out_error` NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_disc_open_path(path: *const c_char, out_error: *mut i32) -> *mut DovoReader {
    let (reader, status) = guarded(|| {
        if path.is_null() {
            return (ptr::null_mut(), DISC_NOT_DISC);
        }
        let path = unsafe { CStr::from_ptr(path) }.to_string_lossy().into_owned();
        open_disc(containers::disc::fs::DiscLocation::find_path(std::path::Path::new(&path)))
    })
    .unwrap_or((ptr::null_mut(), DISC_NO_TITLE));
    unsafe { put(out_error, status) };
    reader
}

/// # Safety
/// `source` must be valid (ownership transferred); `key` NULL or a UTF-8 C string; `out_error`
/// NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_disc_open_iso(source: DovoSource, key: *const c_char, out_error: *mut i32) -> *mut DovoReader {
    let (reader, status) = guarded(move || {
        // Taken first, so it is released whatever happens next.
        let source: Source = Arc::new(CallbackSource { callbacks: source, lock: Mutex::new(()) });
        let key = if key.is_null() { String::new() } else { unsafe { CStr::from_ptr(key) }.to_string_lossy().into_owned() };
        open_disc(containers::disc::fs::DiscLocation::find_iso(source, key))
    })
    .unwrap_or((ptr::null_mut(), DISC_NO_TITLE));
    unsafe { put(out_error, status) };
    reader
}

/// # Safety
/// `iso_path` and `dir` must be NULL or NUL-terminated; `out_names` NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_udf_entries(iso_path: *const c_char, dir: *const c_char, out_names: *mut DovoBuffer) -> i32 {
    guard(0, || {
        if iso_path.is_null() || dir.is_null() || out_names.is_null() {
            return 0;
        }
        use containers::disc::fs::DiscFileSystem;
        let path = unsafe { CStr::from_ptr(iso_path) }.to_string_lossy().into_owned();
        let dir = unsafe { CStr::from_ptr(dir) }.to_string_lossy().into_owned();
        let Some(src) = FileSource::open(std::path::Path::new(&path)) else { return 0 };
        let Some(udf) = containers::disc::udf::DiscUdf::open(Arc::new(src)) else { return 0 };
        let Some(entries) = udf.entries(&dir) else { return 0 };
        let mut names: Vec<String> = entries.into_iter().map(|e| e.name).collect();
        names.sort();
        unsafe { out_names.write(DovoBuffer::from_vec(names.join("\n").into_bytes())) };
        1
    })
}

/// The lines of dovo_bluray_summary, with its DOVO_DISC_* status.
fn bluray_summary(path: &str) -> Result<String, i32> {
    use containers::disc::bluray::BluRayDisc;
    use containers::disc::bluray_files::BdStreamKind;
    use containers::disc::fs::{DiscKind, DiscLocation};
    let Some(loc) = DiscLocation::find_path(std::path::Path::new(path)) else { return Err(DISC_NOT_DISC) };
    if loc.kind != DiscKind::BluRay {
        return Err(DISC_NOT_DISC);
    }
    let disc = BluRayDisc::open(&loc).map_err(disc_error_code)?;
    let mut out = String::new();
    for t in &disc.titles {
        out.push_str(&format!("T\t{}\t{}\t{}\t{}\t{}\n", t.playlist, t.duration_ns, t.chapters, t.angles, t.clips.join(",")));
    }
    for (hidden, of) in &disc.duplicates {
        out.push_str(&format!("D\t{hidden}\t{of}\n"));
    }
    for s in &disc.main_title().streams {
        let kind = match s.kind {
            BdStreamKind::Video => "video",
            BdStreamKind::Audio => "audio",
            BdStreamKind::Subtitle => "subtitle",
            BdStreamKind::TextSubtitle => "textSubtitle",
            BdStreamKind::Interactive => "interactive",
            BdStreamKind::SecondaryAudio => "secondaryAudio",
            BdStreamKind::SecondaryVideo => "secondaryVideo",
        };
        let pid = s.pid.map(|p| p.to_string()).unwrap_or_else(|| "-".to_string());
        let lang = s.language.as_deref().unwrap_or("-");
        out.push_str(&format!("S\t{kind}\t{pid}\t{}\t{lang}\n", s.coding_type));
    }
    Ok(out)
}

/// # Safety
/// `path` must be NULL or NUL-terminated; `out_lines` NULL or valid for a write; `out_error` NULL
/// or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_bluray_summary(path: *const c_char, out_error: *mut i32, out_lines: *mut DovoBuffer) -> i32 {
    let (written, status) = guarded(|| {
        if path.is_null() || out_lines.is_null() {
            return (0, DISC_NOT_DISC);
        }
        let path = unsafe { CStr::from_ptr(path) }.to_string_lossy().into_owned();
        match bluray_summary(&path) {
            Ok(lines) => {
                unsafe { out_lines.write(DovoBuffer::from_vec(lines.into_bytes())) };
                (1, DISC_OK)
            }
            Err(status) => (0, status),
        }
    })
    .unwrap_or((0, DISC_NO_TITLE));
    unsafe { put(out_error, status) };
    written
}

/// # Safety
/// `reader` must be NULL or valid; `out` valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_keyframe_times(reader: *mut DovoReader, track: i64, out: *mut DovoTimes) -> i32 {
    if out.is_null() {
        return 0;
    }
    unsafe {
        with_reader_mut(reader, 0, |r| {
            let Some(times) = r.reader.keyframe_times_ns(track) else { return 0 };
            out.write(DovoTimes::from_vec(times));
            1
        })
    }
}

/// # Safety
/// `times` from the core, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_times_free(times: DovoTimes) {
    guard((), || {
        if !times.ptr.is_null() && times.cap > 0 {
            drop(unsafe { Vec::from_raw_parts(times.ptr, times.len, times.cap) });
        }
    })
}

/// # Safety
/// `buffer` from the core, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_buffer_free(buffer: DovoBuffer) {
    guard((), || {
        if !buffer.ptr.is_null() && buffer.cap > 0 {
            drop(unsafe { Vec::from_raw_parts(buffer.ptr, buffer.len, buffer.cap) });
        }
    })
}

pub struct DovoFormatChanges(Vec<FormatChange>);

/// # Safety
/// `reader` must be NULL or valid; `audio_tracks` must be NULL or valid for `audio_count` items.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_format_changes(
    reader: *mut DovoReader,
    video_track: i64,
    audio_tracks: *const i64,
    audio_count: usize,
) -> *mut DovoFormatChanges {
    unsafe {
        with_reader_mut(reader, ptr::null_mut(), |r| {
            let audio = if audio_tracks.is_null() || audio_count == 0 {
                &[]
            } else {
                std::slice::from_raw_parts(audio_tracks, audio_count)
            };
            let list = r.reader.format_changes(video_track, audio);
            if list.is_empty() {
                return ptr::null_mut();
            }
            Box::into_raw(Box::new(DovoFormatChanges(list)))
        })
    }
}

/// `f` on the changes under the guard; `fallback` when they are NULL or `f` faults.
///
/// # Safety
/// `changes` must be NULL or from `dovo_reader_format_changes`.
unsafe fn with_changes<T>(changes: *const DovoFormatChanges, fallback: T, f: impl FnOnce(&[FormatChange]) -> T) -> T {
    let Some(c) = (unsafe { changes.as_ref() }) else { return fallback };
    guarded(|| f(&c.0)).unwrap_or(fallback)
}

/// # Safety
/// `changes` must be NULL or from `dovo_reader_format_changes`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_count(changes: *const DovoFormatChanges) -> usize {
    unsafe { with_changes(changes, 0, |c| c.len()) }
}

/// # Safety
/// `changes` must be NULL or from `dovo_reader_format_changes`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_ns(changes: *const DovoFormatChanges, index: usize) -> i64 {
    unsafe { with_changes(changes, 0, |c| c.get(index).map_or(0, |c| c.ns)) }
}

/// # Safety
/// `changes` must be NULL or from `dovo_reader_format_changes`; `out` NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_video(
    changes: *const DovoFormatChanges,
    index: usize,
    out: *mut DovoTrack,
) -> i32 {
    if out.is_null() {
        return 0;
    }
    unsafe {
        with_changes(changes, 0, |c| {
            let Some(track) = c.get(index).and_then(|c| c.video.as_ref()) else { return 0 };
            out.write(DovoTrack::of(track));
            1
        })
    }
}

/// # Safety
/// `changes` must be NULL or from `dovo_reader_format_changes`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_audio_count(changes: *const DovoFormatChanges, index: usize) -> usize {
    unsafe { with_changes(changes, 0, |c| c.get(index).map_or(0, |c| c.audio.len())) }
}

/// # Safety
/// `changes` must be NULL or from `dovo_reader_format_changes`; `out_track_number` and `out`
/// NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_audio(
    changes: *const DovoFormatChanges,
    index: usize,
    audio_index: usize,
    out_track_number: *mut i64,
    out: *mut DovoTrack,
) -> i32 {
    if out_track_number.is_null() || out.is_null() {
        return 0;
    }
    unsafe {
        with_changes(changes, 0, |c| {
            let Some((num, track)) = c.get(index).and_then(|c| c.audio.get(audio_index)) else { return 0 };
            out_track_number.write(*num);
            out.write(DovoTrack::of(track));
            1
        })
    }
}

/// # Safety
/// `changes` from `dovo_reader_format_changes`, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_free(changes: *mut DovoFormatChanges) {
    guard((), || {
        if !changes.is_null() {
            drop(unsafe { Box::from_raw(changes) });
        }
    })
}

// MARK: - Audio Decoders

pub struct DovoAudioDecoder {
    inner: Box<dyn AudioDecoder>,
    last_out: Vec<f32>,
    last_ints: Vec<i32>,
    /// A fault stopped the decoder; a reset starts it again.
    failed: bool,
}

impl DovoAudioDecoder {
    /// `f` under the guard; `fallback` while the decoder is stopped, or when `f` faults (which
    /// stops it).
    fn run<T>(&mut self, fallback: T, f: impl FnOnce(&mut DovoAudioDecoder) -> T) -> T {
        if self.failed {
            return fallback;
        }
        match guarded(|| f(&mut *self)) {
            Ok(v) => v,
            Err(_) => {
                self.failed = true;
                fallback
            }
        }
    }
}

/// Hands out `samples` as whole frames of `channels` (pointer valid until the next call on the
/// decoder), with the frame and channel counts the caller slices them by.
///
/// # Safety
/// `out_frames` and `out_channels` must be valid for a write.
unsafe fn hand_out<T>(samples: &mut Vec<T>, channels: usize, out_frames: *mut usize, out_channels: *mut usize) -> *const T {
    let frames = samples.len().checked_div(channels).unwrap_or(0);
    if frames == 0 {
        return ptr::null();
    }
    samples.truncate(frames * channels);
    unsafe {
        out_frames.write(frames);
        out_channels.write(channels);
    }
    samples.as_ptr()
}

/// The decoder and packet of a decode call, after clearing the outputs; None when the
/// arguments are unusable.
///
/// # Safety
/// As `dovo_audio_decoder_decode`.
unsafe fn audio_call<'a>(
    decoder: *mut DovoAudioDecoder,
    data: *const u8,
    len: usize,
    out_frames: *mut usize,
    out_channels: *mut usize,
) -> Option<(&'a mut DovoAudioDecoder, &'a [u8])> {
    unsafe {
        put(out_frames, 0);
        put(out_channels, 0);
    }
    if out_frames.is_null() || out_channels.is_null() || (len > 0 && data.is_null()) {
        return None;
    }
    let d = unsafe { decoder.as_mut() }?;
    let pkt = if len > 0 { unsafe { std::slice::from_raw_parts(data, len) } } else { &[] };
    Some((d, pkt))
}

/// # Safety
/// `codec_id` must point to `codec_id_len` valid bytes; `codec_private` may be NULL if `codec_private_len == 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_open(
    codec_id: *const u8,
    codec_id_len: usize,
    codec_private: *const u8,
    codec_private_len: usize,
    sample_rate: f64,
    channels: i64,
    bit_depth: i64,
    codec_delay_ns: i64,
) -> *mut DovoAudioDecoder {
    guard(ptr::null_mut(), move || {
        if codec_id.is_null() || codec_id_len == 0 {
            return ptr::null_mut();
        }
        let cid = unsafe { std::slice::from_raw_parts(codec_id, codec_id_len) }.to_vec();
        let codec_private = (!codec_private.is_null() && codec_private_len > 0)
            .then(|| unsafe { std::slice::from_raw_parts(codec_private, codec_private_len) }.to_vec());
        let Ok(codec_id) = String::from_utf8(cid) else {
            return ptr::null_mut();
        };
        let track = Track {
            codec_id,
            codec_private,
            sample_rate,
            channels,
            bit_depth: (bit_depth != NONE).then_some(bit_depth),
            codec_delay_ns,
            ..Default::default()
        };
        let Some(inner) = crate::decoders::audio::open(&track) else {
            return ptr::null_mut();
        };
        Box::into_raw(Box::new(DovoAudioDecoder { inner, last_out: Vec::new(), last_ints: Vec::new(), failed: false }))
    })
}

/// `f` on the decoder under the guard; `fallback` when it is NULL or `f` faults.
///
/// # Safety
/// `decoder` must be NULL or valid.
unsafe fn with_audio<T>(decoder: *const DovoAudioDecoder, fallback: T, f: impl FnOnce(&dyn AudioDecoder) -> T) -> T {
    let Some(d) = (unsafe { decoder.as_ref() }) else { return fallback };
    guarded(|| f(&*d.inner)).unwrap_or(fallback)
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_sample_rate(decoder: *const DovoAudioDecoder) -> f64 {
    unsafe { with_audio(decoder, 0.0, |d| d.sample_rate()) }
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_channels(decoder: *const DovoAudioDecoder) -> i32 {
    unsafe { with_audio(decoder, 0, |d| i32::try_from(d.channels()).unwrap_or(0)) }
}

/// # Safety
/// `decoder` must be NULL or valid; `out` may be NULL if `cap == 0`, else must hold `cap` `uint32_t` elements.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_speakers(
    decoder: *const DovoAudioDecoder,
    out: *mut u32,
    cap: i32,
) -> i32 {
    unsafe {
        with_audio(decoder, 0, |d| {
            let sp = d.speakers();
            if !out.is_null() && cap > 0 {
                let n = sp.len().min(cap as usize);
                ptr::copy_nonoverlapping(sp.as_ptr(), out, n);
            }
            i32::try_from(sp.len()).unwrap_or(0)
        })
    }
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_frames_per_packet(decoder: *const DovoAudioDecoder) -> usize {
    unsafe { with_audio(decoder, 0, |d| d.frames_per_packet()) }
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_pre_roll_ns(decoder: *const DovoAudioDecoder) -> i64 {
    unsafe { with_audio(decoder, 0, |d| d.pre_roll_ns()) }
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_integer_bits(decoder: *const DovoAudioDecoder) -> i32 {
    unsafe { with_audio(decoder, 0, |d| d.integer_bits().filter(|b| (1..=32).contains(b)).map_or(0, |b| b as i32)) }
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_output_pts_ns(
    decoder: *mut DovoAudioDecoder,
    input_pts_ns: i64,
    frames: usize,
) -> i64 {
    guard(input_pts_ns, || {
        let Some(d) = (unsafe { decoder.as_mut() }) else { return input_pts_ns };
        d.run(input_pts_ns, |d| d.inner.output_pts_ns(input_pts_ns, frames))
    })
}

/// # Safety
/// `decoder` NULL or valid, `data` (or `len == 0`), `out_frames` and `out_channels` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_decode(
    decoder: *mut DovoAudioDecoder,
    data: *const u8,
    len: usize,
    out_frames: *mut usize,
    out_channels: *mut usize,
) -> *const f32 {
    guard(ptr::null(), || {
        let Some((d, pkt)) = (unsafe { audio_call(decoder, data, len, out_frames, out_channels) }) else {
            return ptr::null();
        };
        d.run(ptr::null(), |d| {
            d.last_out.clear();
            if let Some(samples) = d.inner.decode(pkt) {
                d.last_out.extend_from_slice(samples);
            }
            unsafe { hand_out(&mut d.last_out, d.inner.channels(), out_frames, out_channels) }
        })
    })
}

/// # Safety
/// `decoder` NULL or valid; `out_frames` and `out_channels` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_drain(
    decoder: *mut DovoAudioDecoder,
    out_frames: *mut usize,
    out_channels: *mut usize,
) -> *const f32 {
    guard(ptr::null(), || {
        let Some((d, _)) = (unsafe { audio_call(decoder, ptr::null(), 0, out_frames, out_channels) }) else {
            return ptr::null();
        };
        d.run(ptr::null(), |d| {
            d.last_out.clear();
            if let Some(samples) = d.inner.drain() {
                d.last_out.extend_from_slice(samples);
            }
            unsafe { hand_out(&mut d.last_out, d.inner.channels(), out_frames, out_channels) }
        })
    })
}

/// Keeps `samples` (right-justified to the decoder's integer bits) left-justified in `out`.
fn left_justified(out: &mut Vec<i32>, samples: &[i32], bits: u32) {
    let shift = 32 - bits;
    out.extend(samples.iter().map(|&s| s << shift));
}

/// # Safety
/// As `dovo_audio_decoder_decode`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_decode_i32(
    decoder: *mut DovoAudioDecoder,
    data: *const u8,
    len: usize,
    out_frames: *mut usize,
    out_channels: *mut usize,
) -> *const i32 {
    guard(ptr::null(), || {
        let Some((d, pkt)) = (unsafe { audio_call(decoder, data, len, out_frames, out_channels) }) else {
            return ptr::null();
        };
        d.run(ptr::null(), |d| {
            d.last_ints.clear();
            let Some(bits) = d.inner.integer_bits().filter(|b| (1..=32).contains(b)) else { return ptr::null() };
            if let Some(samples) = d.inner.decode_i32(pkt) {
                left_justified(&mut d.last_ints, samples, bits);
            }
            unsafe { hand_out(&mut d.last_ints, d.inner.channels(), out_frames, out_channels) }
        })
    })
}

/// # Safety
/// As `dovo_audio_decoder_drain`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_drain_i32(
    decoder: *mut DovoAudioDecoder,
    out_frames: *mut usize,
    out_channels: *mut usize,
) -> *const i32 {
    guard(ptr::null(), || {
        let Some((d, _)) = (unsafe { audio_call(decoder, ptr::null(), 0, out_frames, out_channels) }) else {
            return ptr::null();
        };
        d.run(ptr::null(), |d| {
            d.last_ints.clear();
            let Some(bits) = d.inner.integer_bits().filter(|b| (1..=32).contains(b)) else { return ptr::null() };
            if let Some(samples) = d.inner.drain_i32() {
                left_justified(&mut d.last_ints, samples, bits);
            }
            unsafe { hand_out(&mut d.last_ints, d.inner.channels(), out_frames, out_channels) }
        })
    })
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_stated_loudness(decoder: *const DovoAudioDecoder) -> f64 {
    unsafe { with_audio(decoder, f64::NAN, |d| d.stated_loudness_lkfs().map_or(f64::NAN, f64::from)) }
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_set_loudness(
    decoder: *mut DovoAudioDecoder,
    target_lkfs: f64,
    dynamic_range: i32,
) {
    guard((), || {
        let Some(d) = (unsafe { decoder.as_mut() }) else { return };
        let target = target_lkfs.is_finite().then_some(target_lkfs as f32);
        let profile = match dynamic_range {
            0 => Some(DynamicRange::Low),
            1 => Some(DynamicRange::Medium),
            2 => Some(DynamicRange::High),
            _ => None,
        };
        d.run((), |d| d.inner.set_loudness(target, profile));
    })
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_reset(decoder: *mut DovoAudioDecoder) {
    guard((), || {
        let Some(d) = (unsafe { decoder.as_mut() }) else { return };
        d.last_out.clear();
        d.last_ints.clear();
        d.failed = guarded(|| d.inner.reset()).is_err();
    })
}

/// # Safety
/// `decoder` from `dovo_audio_decoder_open`, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_free(decoder: *mut DovoAudioDecoder) {
    guard((), || {
        if !decoder.is_null() {
            drop(unsafe { Box::from_raw(decoder) });
        }
    })
}

// MARK: - Video Decoders

#[repr(C)]
pub struct DovoVideoPicture {
    pub pts_ns: i64,
    pub duration_ns: i64,
    pub colour_primaries: i64,
    pub colour_transfer: i64,
    pub colour_matrix: i64,
    pub y: *const c_void,
    pub cb: *const c_void,
    pub cr: *const c_void,
    pub y_len: usize,
    pub c_len: usize,
    pub y_stride: usize,
    pub c_stride: usize,
    pub width: usize,
    pub height: usize,
    pub sar_h: u32,
    pub sar_v: u32,
    pub bit_depth: u8,
    pub is_u16: u8,
    pub chroma_shift_x: u8,
    pub chroma_shift_y: u8,
    pub is_rgb: u8,
    pub field_order: u8,
    pub repeat_first_field: u8,
    pub full_range: u8,
    pub chroma_siting: u8,
}

/// Whether a plane of `len` samples holds `rows` rows of `row` samples `stride` apart.
fn plane_fits(len: usize, stride: usize, rows: usize, row: usize) -> bool {
    stride >= row
        && rows.checked_sub(1).and_then(|r| r.checked_mul(stride)).and_then(|n| n.checked_add(row)).is_some_and(|need| need <= len)
}

impl DovoVideoPicture {
    /// The picture's C view, or None when its planes don't hold what its size and chroma
    /// subsampling promise (the caller copies exactly that much).
    fn of(p: &VideoPicture) -> Option<DovoVideoPicture> {
        fn view<T>(y: &[T], cb: &[T], cr: &[T]) -> (*const c_void, *const c_void, *const c_void, usize, usize) {
            (y.as_ptr() as *const c_void, cb.as_ptr() as *const c_void, cr.as_ptr() as *const c_void, y.len(), cb.len().min(cr.len()))
        }
        let (y, cb, cr, y_len, c_len, y_stride, c_stride, is_u16) = match &p.planes {
            PicturePlanes::U8 { y, cb, cr, y_stride, c_stride } => {
                let (y, cb, cr, yl, cl) = view(y, cb, cr);
                (y, cb, cr, yl, cl, *y_stride, *c_stride, 0u8)
            }
            PicturePlanes::U16 { y, cb, cr, y_stride, c_stride } => {
                let (y, cb, cr, yl, cl) = view(y, cb, cr);
                (y, cb, cr, yl, cl, *y_stride, *c_stride, 1u8)
            }
        };
        let (w, h) = (p.width, p.height);
        let (sx, sy) = (p.chroma_shift_x as usize, p.chroma_shift_y as usize);
        // Chroma is full, half-width, or half-width-and-height (RGB planes are all full size).
        let shifts_ok = sx <= 1 && sy <= 1 && !(p.is_rgb && (sx, sy) != (0, 0));
        if w == 0
            || h == 0
            || !shifts_ok
            || !plane_fits(y_len, y_stride, h, w)
            || !plane_fits(c_len, c_stride, (h + sy) >> sy, (w + sx) >> sx)
        {
            return None;
        }
        let (sar_h, sar_v) = p.sar.unwrap_or((0, 0));
        Some(DovoVideoPicture {
            pts_ns: p.pts_ns,
            duration_ns: p.duration_ns.unwrap_or(NONE),
            colour_primaries: p.colour.primaries.map_or(NONE, i64::from),
            colour_transfer: p.colour.transfer.map_or(NONE, i64::from),
            colour_matrix: p.colour.matrix.map_or(NONE, i64::from),
            y,
            cb,
            cr,
            y_len,
            c_len,
            y_stride,
            c_stride,
            width: w,
            height: h,
            sar_h,
            sar_v,
            bit_depth: p.bit_depth,
            is_u16,
            chroma_shift_x: p.chroma_shift_x,
            chroma_shift_y: p.chroma_shift_y,
            is_rgb: p.is_rgb as u8,
            field_order: p.field_order as u8,
            repeat_first_field: p.repeat_first_field as u8,
            full_range: p.colour.full_range as u8,
            chroma_siting: p.chroma_siting as u8,
        })
    }
}

pub struct DovoVideoDecoder {
    inner: Box<dyn VideoDecoder>,
    last_out: Vec<VideoPicture>,
    /// A fault stopped the decoder; a reset starts it again.
    failed: bool,
}

impl DovoVideoDecoder {
    /// `f` under the guard; `fallback` while the decoder is stopped, or when `f` faults (which
    /// stops it).
    fn run<T>(&mut self, fallback: T, f: impl FnOnce(&mut DovoVideoDecoder) -> T) -> T {
        if self.failed {
            return fallback;
        }
        match guarded(|| f(&mut *self)) {
            Ok(v) => v,
            Err(_) => {
                self.failed = true;
                fallback
            }
        }
    }
}

/// # Safety
/// `track` must be NULL or valid for the duration of the call; borrowed buffers are copied if retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_open(track: *const DovoTrack) -> *mut DovoVideoDecoder {
    guard(ptr::null_mut(), || {
        let Some(track) = (unsafe { track.as_ref() }) else { return ptr::null_mut() };
        let Some(track) = (unsafe { track.to_track() }) else { return ptr::null_mut() };
        let Some(inner) = crate::decoders::video::open(&track) else { return ptr::null_mut() };
        Box::into_raw(Box::new(DovoVideoDecoder { inner, last_out: Vec::new(), failed: false }))
    })
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_width(decoder: *const DovoVideoDecoder) -> usize {
    guard(0, || {
        let Some(d) = (unsafe { decoder.as_ref() }) else { return 0 };
        if d.failed { 0 } else { guard(0, || d.inner.width()) }
    })
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_height(decoder: *const DovoVideoDecoder) -> usize {
    guard(0, || {
        let Some(d) = (unsafe { decoder.as_ref() }) else { return 0 };
        if d.failed { 0 } else { guard(0, || d.inner.height()) }
    })
}

/// # Safety
/// `decoder` NULL or valid; `data` (or `len == 0`) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_decode(
    decoder: *mut DovoVideoDecoder,
    data: *const u8,
    len: usize,
    pts_ns: i64,
    dts_ns: i64,
    keyframe: u8,
) -> usize {
    guard(0, || {
        if len > 0 && data.is_null() {
            return 0;
        }
        let Some(d) = (unsafe { decoder.as_mut() }) else { return 0 };
        let pkt = if len > 0 { unsafe { std::slice::from_raw_parts(data, len) } } else { &[] };
        let dts = (dts_ns != NONE).then_some(dts_ns);
        d.last_out.clear();
        d.run(0, |d| {
            d.last_out = d.inner.decode(pkt, pts_ns, dts, keyframe != 0);
            d.last_out.len()
        })
    })
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_flush(decoder: *mut DovoVideoDecoder) -> usize {
    guard(0, || {
        let Some(d) = (unsafe { decoder.as_mut() }) else { return 0 };
        d.last_out.clear();
        d.run(0, |d| {
            d.last_out = d.inner.flush();
            d.last_out.len()
        })
    })
}

/// # Safety
/// `decoder` NULL or valid; `out` NULL or valid for a write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_picture(
    decoder: *const DovoVideoDecoder,
    index: usize,
    out: *mut DovoVideoPicture,
) -> i32 {
    guard(0, || {
        let Some(d) = (unsafe { decoder.as_ref() }) else { return 0 };
        if d.failed || out.is_null() {
            return 0;
        }
        let Some(picture) = d.last_out.get(index).and_then(DovoVideoPicture::of) else { return 0 };
        unsafe { out.write(picture) };
        1
    })
}

/// # Safety
/// `decoder` must be NULL or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_reset(decoder: *mut DovoVideoDecoder) {
    guard((), || {
        let Some(d) = (unsafe { decoder.as_mut() }) else { return };
        d.last_out.clear();
        d.failed = guarded(|| d.inner.reset()).is_err();
    })
}

/// # Safety
/// `decoder` from `dovo_video_decoder_open`, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_free(decoder: *mut DovoVideoDecoder) {
    guard((), || {
        if !decoder.is_null() {
            drop(unsafe { Box::from_raw(decoder) });
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::{ChromaSiting, FieldOrder, VideoColour};
    use std::mem::{offset_of, size_of};

    /// The layouts include/dovo_core.h declares (LP64 and ILP32 alike, by construction).
    #[test]
    fn layouts_match_the_header() {
        let word = size_of::<usize>();
        assert_eq!(size_of::<DovoBytes>(), 2 * word);
        assert_eq!(size_of::<DovoBuffer>(), 3 * word);
        assert_eq!(size_of::<DovoPacketList>(), 3 * word);
        assert_eq!(offset_of!(DovoTrack, codec_id), 16);
        assert_eq!(offset_of!(DovoPacket, keyframe), 64);
        assert_eq!(offset_of!(DovoSource, size), 8.max(word));
        assert_eq!(offset_of!(DovoVideoPicture, y), 40);
        assert_eq!(offset_of!(DovoVideoPicture, y_len), 40 + 3 * word);
        assert_eq!(offset_of!(DovoVideoPicture, y_stride), 40 + 5 * word);
        assert_eq!(offset_of!(DovoVideoPicture, sar_h), 40 + 9 * word);
        assert_eq!(offset_of!(DovoVideoPicture, bit_depth), 40 + 9 * word + 8);
    }

    fn trap() -> u8 {
        let v: Vec<u8> = Vec::new();
        v[std::hint::black_box(3)]
    }

    struct TrapReader;

    impl Reader for TrapReader {
        fn container(&self) -> Container {
            Container::Flv
        }
        fn tracks(&self) -> &[Track] {
            &[]
        }
        fn duration_ns(&self) -> i64 {
            7
        }
        fn seek(&mut self, _: i64, _: Option<i64>) {}
        fn next_packet(&mut self) -> Option<Packet> {
            Some(Packet { data: vec![trap()], ..Default::default() })
        }
    }

    #[test]
    fn a_fault_ends_that_reader_quietly() {
        let r = DovoReader::new(Box::new(TrapReader));
        let mut out = std::mem::MaybeUninit::<DovoPacket>::uninit();
        let mut text = [0 as c_char; 256];
        unsafe {
            assert_eq!(dovo_reader_duration_ns(r), 7);
            assert_eq!(dovo_reader_fault(r, text.as_mut_ptr(), text.len()), 0);
            assert_eq!(dovo_reader_next_packet(r, out.as_mut_ptr()), 0);
            assert!(dovo_reader_fault(r, text.as_mut_ptr(), text.len()) > 0);
            // Ended: no more calls into it.
            assert_eq!(dovo_reader_next_packet(r, out.as_mut_ptr()), 0);
            assert_eq!(dovo_reader_duration_ns(r), 0);
            dovo_reader_free(r);
        }
    }

    #[test]
    fn null_handles_and_outputs_are_refused() {
        let mut out = std::mem::MaybeUninit::<DovoPacket>::uninit();
        unsafe {
            assert_eq!(dovo_reader_next_packet(ptr::null_mut(), out.as_mut_ptr()), 0);
            assert_eq!(dovo_reader_track(ptr::null(), 0, ptr::null_mut()), 0);
            assert_eq!(dovo_reader_container(ptr::null()), -1);
            let r = DovoReader::new(Box::new(TrapReader));
            assert_eq!(dovo_reader_next_packet(r, ptr::null_mut()), 0);
            assert_eq!(dovo_reader_fault(r, ptr::null_mut(), 0), 0);
            dovo_reader_free(r);
            dovo_reader_free(ptr::null_mut());
            dovo_audio_decoder_free(ptr::null_mut());
            dovo_video_decoder_free(ptr::null_mut());
        }
    }

    #[test]
    fn disc_status_is_set_on_every_path() {
        let mut status = -1;
        let missing = c"/nonexistent/dovo/disc";
        unsafe {
            assert!(dovo_disc_open_path(missing.as_ptr(), &mut status).is_null());
            assert_eq!(status, DISC_NOT_DISC);
            status = -1;
            assert!(dovo_disc_open_path(ptr::null(), &mut status).is_null());
            assert_eq!(status, DISC_NOT_DISC);
            status = -1;
            let mut lines = DovoBuffer { ptr: ptr::null_mut(), len: 0, cap: 0 };
            assert_eq!(dovo_bluray_summary(missing.as_ptr(), &mut status, &mut lines), 0);
            assert_eq!(status, DISC_NOT_DISC);
        }
    }

    /// Stereo for its first packet, then 5.1 (a layout change mid-stream); traps on a 0xFF packet.
    /// States as its loudness the target it was last set to, with the profile's value added.
    struct LayoutChange {
        channels: usize,
        out: Vec<f32>,
        ints: Vec<i32>,
        loudness: Option<f32>,
    }

    impl AudioDecoder for LayoutChange {
        fn sample_rate(&self) -> f64 {
            48_000.0
        }
        fn channels(&self) -> usize {
            self.channels
        }
        fn speakers(&self) -> &[u32] {
            &[1, 2, 3, 4, 5, 6][..self.channels]
        }
        fn integer_bits(&self) -> Option<u32> {
            Some(24)
        }
        fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
            if packet == [0xFF] {
                trap();
            }
            self.out = vec![0.5; 4 * self.channels];
            self.channels = 6;
            Some(&self.out)
        }
        fn decode_i32(&mut self, _packet: &[u8]) -> Option<&[i32]> {
            self.ints = vec![-1; 3 * self.channels];
            Some(&self.ints)
        }
        fn reset(&mut self) {}
        fn stated_loudness_lkfs(&self) -> Option<f32> {
            self.loudness
        }
        fn set_loudness(&mut self, target_lkfs: Option<f32>, profile: Option<DynamicRange>) {
            self.loudness = target_lkfs.map(|t| t + profile.map_or(0.0, |p| p as i32 as f32));
        }
    }

    fn layout_change() -> *mut DovoAudioDecoder {
        let inner = Box::new(LayoutChange { channels: 2, out: Vec::new(), ints: Vec::new(), loudness: None });
        Box::into_raw(Box::new(DovoAudioDecoder { inner, last_out: Vec::new(), last_ints: Vec::new(), failed: false }))
    }

    #[test]
    fn audio_buffers_carry_their_own_channel_count() {
        let d = layout_change();
        let (mut frames, mut channels) = (0usize, 0usize);
        unsafe {
            // Eight samples decoded while the decoder was stereo; it reports 5.1 afterwards: the
            // buffer is sliced by the channel count it was handed out with.
            let p = dovo_audio_decoder_decode(d, [1u8].as_ptr(), 1, &mut frames, &mut channels);
            assert!(!p.is_null());
            assert_eq!((frames, channels), (1, 6));
            let p = dovo_audio_decoder_decode(d, [1u8].as_ptr(), 1, &mut frames, &mut channels);
            assert!(!p.is_null());
            assert_eq!((frames, channels), (4, 6));
            assert_eq!(dovo_audio_decoder_integer_bits(d), 24);
            let p = dovo_audio_decoder_decode_i32(d, [1u8].as_ptr(), 1, &mut frames, &mut channels);
            assert_eq!((frames, channels), (3, 6));
            assert_eq!(*p, -1 << 8);
            dovo_audio_decoder_free(d);
        }
    }

    #[test]
    fn loudness_passes_through_with_nan_and_negative_for_off() {
        let d = layout_change();
        unsafe {
            assert!(dovo_audio_decoder_stated_loudness(d).is_nan());
            assert!(dovo_audio_decoder_stated_loudness(ptr::null()).is_nan());
            dovo_audio_decoder_set_loudness(d, -24.0, 2);
            assert_eq!(dovo_audio_decoder_stated_loudness(d), -22.0);
            dovo_audio_decoder_set_loudness(d, -24.0, -1);
            assert_eq!(dovo_audio_decoder_stated_loudness(d), -24.0);
            dovo_audio_decoder_set_loudness(d, f64::NAN, 0);
            assert!(dovo_audio_decoder_stated_loudness(d).is_nan());
            dovo_audio_decoder_set_loudness(ptr::null_mut(), -24.0, 0);
            dovo_audio_decoder_free(d);
        }
    }

    #[test]
    fn a_decoder_judges_only_its_own_faults_and_a_reset_restarts_it() {
        let d = layout_change();
        let (mut frames, mut channels) = (0usize, 0usize);
        unsafe {
            // A fault on another thread leaves this decoder alone.
            let other = std::thread::spawn(|| guarded(trap).is_err());
            assert!(other.join().unwrap());
            assert!(!dovo_audio_decoder_decode(d, [1u8].as_ptr(), 1, &mut frames, &mut channels).is_null());
            // Its own fault stops it until a reset.
            assert!(dovo_audio_decoder_decode(d, [0xFFu8].as_ptr(), 1, &mut frames, &mut channels).is_null());
            assert!(dovo_audio_decoder_decode(d, [1u8].as_ptr(), 1, &mut frames, &mut channels).is_null());
            dovo_audio_decoder_reset(d);
            assert!(!dovo_audio_decoder_decode(d, [1u8].as_ptr(), 1, &mut frames, &mut channels).is_null());
            dovo_audio_decoder_free(d);
        }
    }

    fn picture(w: usize, h: usize, sx: u8, sy: u8, y_len: usize, c_len: usize) -> VideoPicture {
        VideoPicture {
            planes: PicturePlanes::U8 {
                y: vec![0; y_len],
                cb: vec![0; c_len],
                cr: vec![0; c_len],
                y_stride: w,
                c_stride: (w + sx as usize) >> sx,
            },
            width: w,
            height: h,
            bit_depth: 8,
            chroma_shift_x: sx,
            chroma_shift_y: sy,
            is_rgb: false,
            pts_ns: 0,
            duration_ns: None,
            field_order: FieldOrder::Progressive,
            repeat_first_field: false,
            colour: VideoColour::default(),
            chroma_siting: ChromaSiting::Left,
            sar: None,
        }
    }

    #[test]
    fn pictures_must_hold_what_they_promise() {
        // 5x3 at 4:2:0: chroma is 3x2.
        let fits = DovoVideoPicture::of(&picture(5, 3, 1, 1, 15, 6)).expect("whole picture");
        assert_eq!((fits.y_len, fits.c_len), (15, 6));
        assert!(DovoVideoPicture::of(&picture(5, 3, 1, 1, 14, 6)).is_none(), "short luma");
        assert!(DovoVideoPicture::of(&picture(5, 3, 1, 1, 15, 3)).is_none(), "chroma rows floored");
        assert!(DovoVideoPicture::of(&picture(5, 3, 2, 0, 15, 6)).is_none(), "4:1:1 is not handed out");
        assert!(DovoVideoPicture::of(&picture(0, 3, 1, 1, 0, 0)).is_none(), "empty");
    }
}
