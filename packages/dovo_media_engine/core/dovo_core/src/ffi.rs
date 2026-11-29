//! The C interface (include/dovo_core.h). Every entry point runs the core under a fault guard:
//! a trap in a reader ends that reader, is counted, and never unwinds into the caller.

use std::ffi::{CStr, c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Once};

use crate::containers;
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

/// Faults are recorded, never printed (nothing is logged).
fn install_fault_hook() {
    // Unit tests keep the default hook, so their own failures still print.
    if cfg!(test) {
        return;
    }
    QUIET.call_once(|| {
        std::panic::set_hook(Box::new(|info| {
            let at = info.location().map(|l| format!(" at {}:{}", l.file(), l.line())).unwrap_or_default();
            let what = info
                .payload()
                .downcast_ref::<&str>()
                .map(|s| s.to_string())
                .or_else(|| info.payload().downcast_ref::<String>().cloned())
                .unwrap_or_default();
            if let Ok(mut last) = LAST_FAULT.lock() {
                *last = format!("{what}{at}");
            }
        }));
    });
}

fn guard<T>(fallback: T, f: impl FnOnce() -> T) -> T {
    install_fault_hook();
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(v) => v,
        Err(_) => {
            FAULTS.fetch_add(1, Ordering::Relaxed);
            fallback
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn dovo_core_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr() as *const c_char
}

#[unsafe(no_mangle)]
pub extern "C" fn dovo_core_faults() -> u64 {
    FAULTS.load(Ordering::Relaxed)
}

/// # Safety
/// `out` must hold `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_core_last_fault(out: *mut c_char, cap: usize) -> usize {
    let last = LAST_FAULT.lock().map(|s| s.clone()).unwrap_or_default();
    if last.is_empty() || out.is_null() || cap == 0 {
        return 0;
    }
    let n = last.len().min(cap - 1);
    unsafe {
        ptr::copy_nonoverlapping(last.as_ptr(), out as *mut u8, n);
        *out.add(n) = 0;
    }
    n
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
    /// A fault ended the reader: no more packets.
    failed: bool,
    tracks_version: u64,
    tracks_seen: Vec<Track>,
    /// The last packet's new format, kept alive for the pointer handed out with it.
    format: Option<(Box<Track>, Box<DovoTrack>)>,
}

impl DovoReader {
    fn new(reader: Box<dyn Reader>) -> *mut DovoReader {
        let tracks_seen = reader.tracks().to_vec();
        Box::into_raw(Box::new(DovoReader { reader, failed: false, tracks_version: 1, tracks_seen, format: None }))
    }

    fn note_tracks(&mut self) {
        if self.reader.tracks() != self.tracks_seen.as_slice() {
            self.tracks_seen = self.reader.tracks().to_vec();
            self.tracks_version += 1;
        }
    }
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
    let source: Source = Arc::new(CallbackSource { callbacks: source, lock: Mutex::new(()) });
    let ext = extension(extension_);
    guard(ptr::null_mut(), move || {
        let Some(container) = Container::from_raw(container) else { return ptr::null_mut() };
        containers::open(source, container, &ext).map_or(ptr::null_mut(), DovoReader::new)
    })
}

/// # Safety
/// `path` and `extension` NULL or NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_open_file(path: *const c_char, container: i32, extension_: *const c_char) -> *mut DovoReader {
    if path.is_null() {
        return ptr::null_mut();
    }
    let path = unsafe { CStr::from_ptr(path) }.to_string_lossy().into_owned();
    let ext = extension(extension_);
    guard(ptr::null_mut(), move || {
        let Some(container) = Container::from_raw(container) else { return ptr::null_mut() };
        let Some(source) = FileSource::open(std::path::Path::new(&path)) else { return ptr::null_mut() };
        containers::open(Arc::new(source), container, &ext).map_or(ptr::null_mut(), DovoReader::new)
    })
}

/// # Safety
/// `reader` from dovo_reader_open*, or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_free(reader: *mut DovoReader) {
    if !reader.is_null() {
        let reader = unsafe { Box::from_raw(reader) };
        guard((), move || drop(reader));
    }
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_container(reader: *const DovoReader) -> i32 {
    unsafe { &*reader }.reader.container() as i32
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_duration_ns(reader: *const DovoReader) -> i64 {
    let r = unsafe { &*reader };
    guard(0, || r.reader.duration_ns())
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_tracks_version(reader: *const DovoReader) -> u64 {
    unsafe { &*reader }.tracks_version
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_track_count(reader: *const DovoReader) -> usize {
    unsafe { &*reader }.tracks_seen.len()
}

/// # Safety
/// `reader` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_track(reader: *const DovoReader, index: usize, out: *mut DovoTrack) -> i32 {
    let r = unsafe { &*reader };
    match r.tracks_seen.get(index) {
        Some(t) => {
            unsafe { out.write(DovoTrack::of(t)) };
            1
        }
        None => 0,
    }
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_attachment_count(reader: *const DovoReader) -> usize {
    let r = unsafe { &*reader };
    guard(0, || r.reader.attachments().len())
}

/// # Safety
/// `reader` and the out pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_attachment(
    reader: *const DovoReader,
    index: usize,
    name: *mut DovoBytes,
    mime: *mut DovoBytes,
    data: *mut DovoBytes,
) -> i32 {
    let r = unsafe { &*reader };
    let Some(a) = r.reader.attachments().get(index) else { return 0 };
    unsafe {
        name.write(DovoBytes::of(a.name.as_bytes()));
        mime.write(DovoBytes::of(a.mime.as_bytes()));
        data.write(DovoBytes::of(&a.data));
    }
    1
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_seek(reader: *mut DovoReader, ns: i64, video_track: i64) {
    let r = unsafe { &mut *reader };
    if r.failed {
        return;
    }
    let video = (video_track != NONE).then_some(video_track);
    if !guard(false, || {
        r.reader.seek(ns, video);
        true
    }) {
        r.failed = true;
        return;
    }
    guard((), || r.note_tracks());
}

/// # Safety
/// `reader` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_next_packet(reader: *mut DovoReader, out: *mut DovoPacket) -> i32 {
    let r = unsafe { &mut *reader };
    r.format = None;
    if r.failed {
        return 0;
    }
    let packet: Option<Option<Packet>> = guard(None, || Some(r.reader.next_packet()));
    let Some(packet) = packet else {
        r.failed = true;
        return 0;
    };
    guard((), || r.note_tracks());
    let Some(mut p) = packet else { return 0 };
    let format = p.format.take().map(|f| {
        let c = Box::new(DovoTrack::of(&f));
        (f, c)
    });
    let format_ptr = format.as_ref().map_or(ptr::null(), |(_, c)| &**c as *const DovoTrack);
    r.format = format;
    unsafe { out.write(c_packet(p, format_ptr)) };
    1
}

/// # Safety
/// `reader` must be valid; `tracks` NULL to clear or `count` readable i64 values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_set_track_filter(reader: *mut DovoReader, tracks: *const i64, count: usize) {
    let r = unsafe { &mut *reader };
    if r.failed {
        return;
    }
    let filter = if tracks.is_null() {
        None
    } else {
        let slice = if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(tracks, count) } };
        Some(slice.iter().copied().collect())
    };
    if !guard(false, || {
        r.reader.set_track_filter(filter);
        true
    }) {
        r.failed = true;
    }
}

/// # Safety
/// `reader`, `out_times` and `out_offsets` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_cue_clusters(
    reader: *mut DovoReader,
    track: i64,
    from_ns: i64,
    to_ns: i64,
    out_times: *mut DovoTimes,
    out_offsets: *mut DovoTimes,
) -> i32 {
    let r = unsafe { &mut *reader };
    if r.failed {
        return 0;
    }
    let res = guard(None, || Some(r.reader.cue_clusters(track, from_ns, to_ns)));
    let Some(res) = res else {
        r.failed = true;
        return 0;
    };
    let Some((times, offsets)) = res else { return 0 };
    unsafe {
        out_times.write(DovoTimes::from_vec(times));
        out_offsets.write(DovoTimes::from_vec(offsets));
    }
    1
}

/// # Safety
/// `reader` and `out_offsets` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_cue_cluster_offsets(reader: *mut DovoReader, track: i64, out_offsets: *mut DovoTimes) -> i32 {
    let r = unsafe { &mut *reader };
    if r.failed {
        return 0;
    }
    let res = guard(None, || Some(r.reader.cue_cluster_offsets(track)));
    let Some(res) = res else {
        r.failed = true;
        return 0;
    };
    let Some(offsets) = res else { return 0 };
    unsafe { out_offsets.write(DovoTimes::from_vec(offsets)) };
    1
}

/// # Safety
/// `reader` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_packets_in_cluster(reader: *mut DovoReader, offset: i64, out: *mut DovoPacketList) -> i32 {
    let r = unsafe { &mut *reader };
    if r.failed {
        return 0;
    }
    let res = guard(None, || Some(r.reader.packets_in_cluster(offset)));
    let Some(res) = res else {
        r.failed = true;
        return 0;
    };
    let Some(packets) = res else { return 0 };
    let converted: Vec<DovoPacket> = packets.into_iter().map(|p| c_packet(p, ptr::null())).collect();
    unsafe { out.write(DovoPacketList::from_vec(converted)) };
    1
}

/// # Safety
/// `packets` from the core, released once (each packet's `data` is freed with `dovo_buffer_free`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_packets_free(packets: DovoPacketList) {
    if !packets.ptr.is_null() && packets.cap > 0 {
        drop(unsafe { Vec::from_raw_parts(packets.ptr, packets.len, packets.cap) });
    }
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_capabilities(reader: *const DovoReader) -> u32 {
    let r = unsafe { &*reader };
    guard(0, || r.reader.capabilities())
}

/// # Safety
/// `reader` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_chapter_count(reader: *const DovoReader) -> usize {
    let r = unsafe { &*reader };
    guard(0, || r.reader.chapters().len())
}

/// # Safety
/// `reader` and out pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_chapter(
    reader: *const DovoReader,
    index: usize,
    out_start_ns: *mut i64,
    out_title: *mut DovoBytes,
) -> i32 {
    let r = unsafe { &*reader };
    let Some(c) = r.reader.chapters().get(index) else { return 0 };
    unsafe {
        out_start_ns.write(c.start_ns);
        out_title.write(DovoBytes::opt(&c.title.as_ref().map(|s| s.as_bytes())));
    }
    1
}

/// # Safety
/// `reader` and out pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_disc_info(reader: *const DovoReader, out_name: *mut DovoBytes, out_bytes: *mut i64) -> i32 {
    let r = unsafe { &*reader };
    let Some((name, bytes)) = r.reader.disc_info() else { return 0 };
    unsafe {
        out_name.write(DovoBytes::of(name.as_bytes()));
        out_bytes.write(bytes);
    }
    1
}

/// # Safety
/// `reader` and out pointers must be valid.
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
    let r = unsafe { &mut *reader };
    if r.failed {
        return 0;
    }
    let res = guard(None, || {
        let mut cb = |pts_ns: i64, change: bool| -> bool { progress.is_none_or(|f| f(ctx, pts_ns, change as u8) != 0) };
        Some(r.reader.scan_keyframes(video_track, &mut cb))
    });
    let Some(res) = res else {
        r.failed = true;
        return 0;
    };
    let Some(scan) = res else { return 0 };
    unsafe {
        out_keys.write(DovoTimes::from_vec(scan.keys));
        out_changes.write(DovoTimes::from_vec(scan.changes));
        out_end_ns.write(scan.end_ns);
    }
    1
}

/// # Safety
/// `head` must hold `len` readable bytes; `out_size` and `out_start` may be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_ts_packet_layout(head: *const u8, len: usize, out_size: *mut i64, out_start: *mut i64) -> i32 {
    if head.is_null() || len == 0 {
        return 0;
    }
    let slice = unsafe { std::slice::from_raw_parts(head, len) };
    let Some((size, start)) = containers::mpeg_ts::MpegTsReader::packet_layout(slice) else { return 0 };
    if !out_size.is_null() {
        unsafe { out_size.write(size) };
    }
    if !out_start.is_null() {
        unsafe { out_start.write(start) };
    }
    1
}

/// # Safety
/// `path` must be valid UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_disc_is_candidate(path: *const c_char) -> i32 {
    if path.is_null() {
        return 0;
    }
    let p = unsafe { CStr::from_ptr(path) }.to_string_lossy();
    i32::from(containers::disc::is_candidate(std::path::Path::new(p.as_ref())))
}

fn disc_error_code(err: containers::disc::fs::DiscError) -> i32 {
    match err {
        containers::disc::fs::DiscError::Encrypted => 2,
        containers::disc::fs::DiscError::NoTitle => 3,
    }
}

/// # Safety
/// `path` must be valid UTF-8 C string; `out_error` may be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_disc_open_path(path: *const c_char, out_error: *mut i32) -> *mut DovoReader {
    let set_err = |code: i32| {
        if !out_error.is_null() {
            unsafe { out_error.write(code) };
        }
    };
    if path.is_null() {
        set_err(1);
        return ptr::null_mut();
    }
    let path_str = unsafe { CStr::from_ptr(path) }.to_string_lossy().into_owned();
    guard(
        {
            set_err(3);
            ptr::null_mut()
        },
        || {
            let Some(location) = containers::disc::fs::DiscLocation::find_path(std::path::Path::new(&path_str)) else {
                set_err(1);
                return ptr::null_mut();
            };
            match containers::disc::open_location(&location) {
                Ok(reader) => {
                    set_err(0);
                    DovoReader::new(reader)
                }
                Err(e) => {
                    set_err(disc_error_code(e));
                    ptr::null_mut()
                }
            }
        },
    )
}

/// # Safety
/// `source` must be valid (ownership transferred); `key` NULL or UTF-8 C string; `out_error` may be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_disc_open_iso(source: DovoSource, key: *const c_char, out_error: *mut i32) -> *mut DovoReader {
    let source: Source = Arc::new(CallbackSource { callbacks: source, lock: Mutex::new(()) });
    let key_str = if key.is_null() { String::new() } else { unsafe { CStr::from_ptr(key) }.to_string_lossy().into_owned() };
    let set_err = |code: i32| {
        if !out_error.is_null() {
            unsafe { out_error.write(code) };
        }
    };
    guard(
        {
            set_err(3);
            ptr::null_mut()
        },
        || {
            let Some(location) = containers::disc::fs::DiscLocation::find_iso(source, key_str) else {
                set_err(1);
                return ptr::null_mut();
            };
            match containers::disc::open_location(&location) {
                Ok(reader) => {
                    set_err(0);
                    DovoReader::new(reader)
                }
                Err(e) => {
                    set_err(disc_error_code(e));
                    ptr::null_mut()
                }
            }
        },
    )
}

/// # Safety
/// `iso_path`, `dir`, and `out_names` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_udf_entries(iso_path: *const c_char, dir: *const c_char, out_names: *mut DovoBuffer) -> i32 {
    if iso_path.is_null() || dir.is_null() || out_names.is_null() {
        return 0;
    }
    let path_str = unsafe { CStr::from_ptr(iso_path) }.to_string_lossy().into_owned();
    let dir_str = unsafe { CStr::from_ptr(dir) }.to_string_lossy().into_owned();
    guard(0, || {
        use containers::disc::fs::DiscFileSystem;
        let Some(src) = FileSource::open(std::path::Path::new(&path_str)) else { return 0 };
        let Some(udf) = containers::disc::udf::DiscUdf::open(Arc::new(src)) else { return 0 };
        let Some(entries) = udf.entries(&dir_str) else { return 0 };
        let mut names: Vec<String> = entries.into_iter().map(|e| e.name).collect();
        names.sort();
        unsafe { out_names.write(DovoBuffer::from_vec(names.join("\n").into_bytes())) };
        1
    })
}

/// # Safety
/// `path` and `out_lines` must be valid; `out_error` may be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_bluray_summary(path: *const c_char, out_error: *mut i32, out_lines: *mut DovoBuffer) -> i32 {
    let set_err = |code: i32| {
        if !out_error.is_null() {
            unsafe { out_error.write(code) };
        }
    };
    if path.is_null() || out_lines.is_null() {
        set_err(1);
        return 0;
    }
    let path_str = unsafe { CStr::from_ptr(path) }.to_string_lossy().into_owned();
    guard(0, || {
        use containers::disc::bluray::BluRayDisc;
        use containers::disc::bluray_files::BdStreamKind;
        use containers::disc::fs::{DiscKind, DiscLocation};
        let Some(loc) = DiscLocation::find_path(std::path::Path::new(&path_str)) else {
            set_err(1);
            return 0;
        };
        if loc.kind != DiscKind::BluRay {
            set_err(1);
            return 0;
        }
        let disc = match BluRayDisc::open(&loc) {
            Ok(d) => d,
            Err(e) => {
                set_err(disc_error_code(e));
                return 0;
            }
        };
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
        set_err(0);
        unsafe { out_lines.write(DovoBuffer::from_vec(out.into_bytes())) };
        1
    })
}

/// # Safety
/// `reader` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_keyframe_times(reader: *mut DovoReader, track: i64, out: *mut DovoTimes) -> i32 {
    let r = unsafe { &mut *reader };
    if r.failed {
        return 0;
    }
    let times = guard(None, || Some(r.reader.keyframe_times_ns(track)));
    let Some(times) = times else {
        r.failed = true;
        return 0;
    };
    let Some(times) = times else { return 0 };
    unsafe { out.write(DovoTimes::from_vec(times)) };
    1
}

/// # Safety
/// `times` from the core, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_times_free(times: DovoTimes) {
    if !times.ptr.is_null() && times.cap > 0 {
        drop(unsafe { Vec::from_raw_parts(times.ptr, times.len, times.cap) });
    }
}

/// # Safety
/// `buffer` from the core, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_buffer_free(buffer: DovoBuffer) {
    if !buffer.ptr.is_null() && buffer.cap > 0 {
        drop(unsafe { Vec::from_raw_parts(buffer.ptr, buffer.len, buffer.cap) });
    }
}

pub struct DovoFormatChanges(Vec<FormatChange>);

/// # Safety
/// `reader` must be valid; `audio_tracks` must be NULL or valid for `audio_count` items.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_reader_format_changes(
    reader: *mut DovoReader,
    video_track: i64,
    audio_tracks: *const i64,
    audio_count: usize,
) -> *mut DovoFormatChanges {
    let r = unsafe { &mut *reader };
    if r.failed {
        return ptr::null_mut();
    }
    let audio = if audio_tracks.is_null() || audio_count == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(audio_tracks, audio_count) }
    };
    let Some(list) = guard(None, || Some(r.reader.format_changes(video_track, audio))) else {
        r.failed = true;
        return ptr::null_mut();
    };
    if list.is_empty() {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(DovoFormatChanges(list)))
}

/// # Safety
/// `changes` must be NULL or from `dovo_reader_format_changes`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_count(changes: *const DovoFormatChanges) -> usize {
    if changes.is_null() {
        return 0;
    }
    unsafe { &*changes }.0.len()
}

/// # Safety
/// `changes` must be valid and `index < count`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_ns(changes: *const DovoFormatChanges, index: usize) -> i64 {
    if changes.is_null() {
        return 0;
    }
    unsafe { &*changes }.0.get(index).map_or(0, |c| c.ns)
}

/// # Safety
/// `changes` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_video(
    changes: *const DovoFormatChanges,
    index: usize,
    out: *mut DovoTrack,
) -> i32 {
    if changes.is_null() || out.is_null() {
        return 0;
    }
    let Some(track) = unsafe { &*changes }.0.get(index).and_then(|c| c.video.as_ref()) else {
        return 0;
    };
    unsafe { out.write(DovoTrack::of(track)) };
    1
}

/// # Safety
/// `changes` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_audio_count(changes: *const DovoFormatChanges, index: usize) -> usize {
    if changes.is_null() {
        return 0;
    }
    unsafe { &*changes }.0.get(index).map_or(0, |c| c.audio.len())
}

/// # Safety
/// `changes`, `out_track_number`, and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_audio(
    changes: *const DovoFormatChanges,
    index: usize,
    audio_index: usize,
    out_track_number: *mut i64,
    out: *mut DovoTrack,
) -> i32 {
    if changes.is_null() || out_track_number.is_null() || out.is_null() {
        return 0;
    }
    let Some((num, track)) = unsafe { &*changes }.0.get(index).and_then(|c| c.audio.get(audio_index)) else {
        return 0;
    };
    unsafe {
        *out_track_number = *num;
        out.write(DovoTrack::of(track));
    }
    1
}

/// # Safety
/// `changes` from `dovo_reader_format_changes`, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_format_changes_free(changes: *mut DovoFormatChanges) {
    if !changes.is_null() {
        drop(unsafe { Box::from_raw(changes) });
    }
}

// MARK: - Audio Decoders

pub struct DovoAudioDecoder {
    inner: Box<dyn crate::decoders::audio::AudioDecoder>,
    last_out: Vec<f32>,
    failed: bool,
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
    if codec_id.is_null() || codec_id_len == 0 {
        return ptr::null_mut();
    }
    let cid = unsafe { std::slice::from_raw_parts(codec_id, codec_id_len) }.to_vec();
    let priv_bytes = if !codec_private.is_null() && codec_private_len > 0 {
        Some(unsafe { std::slice::from_raw_parts(codec_private, codec_private_len) }.to_vec())
    } else {
        None
    };
    guard(ptr::null_mut(), move || {
        let Ok(codec_str) = String::from_utf8(cid) else {
            return ptr::null_mut();
        };
        let track = Track {
            codec_id: codec_str,
            codec_private: priv_bytes,
            sample_rate,
            channels,
            bit_depth: (bit_depth != NONE).then_some(bit_depth),
            codec_delay_ns,
            ..Default::default()
        };
        let Some(inner) = crate::decoders::audio::open(&track) else {
            return ptr::null_mut();
        };
        Box::into_raw(Box::new(DovoAudioDecoder { inner, last_out: Vec::new(), failed: false }))
    })
}

/// # Safety
/// `decoder` must be valid from `dovo_audio_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_sample_rate(decoder: *const DovoAudioDecoder) -> f64 {
    if decoder.is_null() {
        return 0.0;
    }
    unsafe { &*decoder }.inner.sample_rate()
}

/// # Safety
/// `decoder` must be valid from `dovo_audio_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_channels(decoder: *const DovoAudioDecoder) -> i32 {
    if decoder.is_null() {
        return 0;
    }
    unsafe { &*decoder }.inner.channels() as i32
}

/// # Safety
/// `decoder` must be valid; `out` may be NULL if `cap == 0`, else must hold `cap` `uint32_t` elements.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_speakers(
    decoder: *const DovoAudioDecoder,
    out: *mut u32,
    cap: i32,
) -> i32 {
    if decoder.is_null() {
        return 0;
    }
    let sp = unsafe { &*decoder }.inner.speakers();
    let total = sp.len() as i32;
    if !out.is_null() && cap > 0 {
        let n = sp.len().min(cap as usize);
        unsafe { ptr::copy_nonoverlapping(sp.as_ptr(), out, n) };
    }
    total
}

/// # Safety
/// `decoder` must be valid from `dovo_audio_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_frames_per_packet(decoder: *const DovoAudioDecoder) -> usize {
    if decoder.is_null() {
        return 0;
    }
    unsafe { &*decoder }.inner.frames_per_packet()
}

/// # Safety
/// `decoder` must be valid from `dovo_audio_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_pre_roll_ns(decoder: *const DovoAudioDecoder) -> i64 {
    if decoder.is_null() {
        return 0;
    }
    unsafe { &*decoder }.inner.pre_roll_ns()
}

/// # Safety
/// `decoder` must be valid from `dovo_audio_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_output_pts_ns(
    decoder: *mut DovoAudioDecoder,
    input_pts_ns: i64,
    frames: usize,
) -> i64 {
    if decoder.is_null() {
        return input_pts_ns;
    }
    let d = unsafe { &mut *decoder };
    if d.failed {
        return input_pts_ns;
    }
    guard(input_pts_ns, || d.inner.output_pts_ns(input_pts_ns, frames))
}

/// # Safety
/// `decoder`, `data` (or `len == 0`), and `out_frames` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_decode(
    decoder: *mut DovoAudioDecoder,
    data: *const u8,
    len: usize,
    out_frames: *mut usize,
) -> *const f32 {
    if !out_frames.is_null() {
        unsafe { *out_frames = 0 };
    }
    if decoder.is_null() || out_frames.is_null() || (len > 0 && data.is_null()) {
        return ptr::null();
    }
    let d = unsafe { &mut *decoder };
    if d.failed {
        return ptr::null();
    }
    let pkt = if len > 0 { unsafe { std::slice::from_raw_parts(data, len) } } else { &[] };
    let before = dovo_core_faults();
    d.failed = true;
    let ptr_out = guard(ptr::null(), || {
        d.last_out.clear();
        if let Some(samples) = d.inner.decode(pkt) {
            d.last_out.extend_from_slice(samples);
        }
        let ch = d.inner.channels().max(1);
        let frames = d.last_out.len() / ch;
        if frames > 0 {
            d.last_out.truncate(frames * ch);
            unsafe { *out_frames = frames };
            return d.last_out.as_ptr();
        }
        ptr::null()
    });
    if dovo_core_faults() == before {
        d.failed = false;
    }
    ptr_out
}

/// # Safety
/// `decoder` and `out_frames` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_drain(
    decoder: *mut DovoAudioDecoder,
    out_frames: *mut usize,
) -> *const f32 {
    if !out_frames.is_null() {
        unsafe { *out_frames = 0 };
    }
    if decoder.is_null() || out_frames.is_null() {
        return ptr::null();
    }
    let d = unsafe { &mut *decoder };
    if d.failed {
        return ptr::null();
    }
    let before = dovo_core_faults();
    d.failed = true;
    let ptr_out = guard(ptr::null(), || {
        d.last_out.clear();
        if let Some(samples) = d.inner.drain() {
            d.last_out.extend_from_slice(samples);
        }
        let ch = d.inner.channels().max(1);
        let frames = d.last_out.len() / ch;
        if frames > 0 {
            d.last_out.truncate(frames * ch);
            unsafe { *out_frames = frames };
            return d.last_out.as_ptr();
        }
        ptr::null()
    });
    if dovo_core_faults() == before {
        d.failed = false;
    }
    ptr_out
}

/// # Safety
/// `decoder` must be valid from `dovo_audio_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_reset(decoder: *mut DovoAudioDecoder) {
    if decoder.is_null() {
        return;
    }
    let d = unsafe { &mut *decoder };
    if d.failed {
        return;
    }
    d.last_out.clear();
    guard((), || d.inner.reset());
}

/// # Safety
/// `decoder` from `dovo_audio_decoder_open`, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_audio_decoder_free(decoder: *mut DovoAudioDecoder) {
    if !decoder.is_null() {
        drop(unsafe { Box::from_raw(decoder) });
    }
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

impl DovoVideoPicture {
    fn of(p: &VideoPicture) -> DovoVideoPicture {
        let (y, cb, cr, y_stride, c_stride, is_u16) = match &p.planes {
            PicturePlanes::U8 { y, cb, cr, y_stride, c_stride } => (
                if y.is_empty() { ptr::null() } else { y.as_ptr() as *const c_void },
                if cb.is_empty() { ptr::null() } else { cb.as_ptr() as *const c_void },
                if cr.is_empty() { ptr::null() } else { cr.as_ptr() as *const c_void },
                *y_stride,
                *c_stride,
                0u8,
            ),
            PicturePlanes::U16 { y, cb, cr, y_stride, c_stride } => (
                if y.is_empty() { ptr::null() } else { y.as_ptr() as *const c_void },
                if cb.is_empty() { ptr::null() } else { cb.as_ptr() as *const c_void },
                if cr.is_empty() { ptr::null() } else { cr.as_ptr() as *const c_void },
                *y_stride,
                *c_stride,
                1u8,
            ),
        };
        let (sar_h, sar_v) = p.sar.unwrap_or((0, 0));
        DovoVideoPicture {
            pts_ns: p.pts_ns,
            duration_ns: p.duration_ns.unwrap_or(NONE),
            colour_primaries: p.colour.primaries.map_or(NONE, i64::from),
            colour_transfer: p.colour.transfer.map_or(NONE, i64::from),
            colour_matrix: p.colour.matrix.map_or(NONE, i64::from),
            y,
            cb,
            cr,
            y_stride,
            c_stride,
            width: p.width,
            height: p.height,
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
        }
    }
}

pub struct DovoVideoDecoder {
    inner: Box<dyn VideoDecoder>,
    last_out: Vec<VideoPicture>,
    failed: bool,
}

/// # Safety
/// `track` must be valid for the duration of the call; borrowed buffers are copied if retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_open(track: *const DovoTrack) -> *mut DovoVideoDecoder {
    if track.is_null() {
        return ptr::null_mut();
    }
    let Some(rust_track) = (unsafe { (*track).to_track() }) else {
        return ptr::null_mut();
    };
    guard(ptr::null_mut(), move || {
        let Some(inner) = crate::decoders::video::open(&rust_track) else {
            return ptr::null_mut();
        };
        Box::into_raw(Box::new(DovoVideoDecoder {
            inner,
            last_out: Vec::new(),
            failed: false,
        }))
    })
}

/// # Safety
/// `decoder` must be valid from `dovo_video_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_width(decoder: *const DovoVideoDecoder) -> usize {
    if decoder.is_null() {
        return 0;
    }
    let d = unsafe { &*decoder };
    if d.failed {
        return 0;
    }
    guard(0, || d.inner.width())
}

/// # Safety
/// `decoder` must be valid from `dovo_video_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_height(decoder: *const DovoVideoDecoder) -> usize {
    if decoder.is_null() {
        return 0;
    }
    let d = unsafe { &*decoder };
    if d.failed {
        return 0;
    }
    guard(0, || d.inner.height())
}

/// # Safety
/// `decoder` and `data` (or `len == 0`) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_decode(
    decoder: *mut DovoVideoDecoder,
    data: *const u8,
    len: usize,
    pts_ns: i64,
    dts_ns: i64,
    keyframe: u8,
) -> usize {
    if decoder.is_null() || (len > 0 && data.is_null()) {
        return 0;
    }
    let d = unsafe { &mut *decoder };
    if d.failed {
        return 0;
    }
    let pkt = if len > 0 { unsafe { std::slice::from_raw_parts(data, len) } } else { &[] };
    let dts = (dts_ns != NONE).then_some(dts_ns);
    let before = dovo_core_faults();
    d.failed = true;
    let count = guard(0, || {
        d.last_out.clear();
        d.last_out = d.inner.decode(pkt, pts_ns, dts, keyframe != 0);
        d.last_out.len()
    });
    if dovo_core_faults() == before {
        d.failed = false;
    }
    count
}

/// # Safety
/// `decoder` must be valid from `dovo_video_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_flush(decoder: *mut DovoVideoDecoder) -> usize {
    if decoder.is_null() {
        return 0;
    }
    let d = unsafe { &mut *decoder };
    if d.failed {
        return 0;
    }
    let before = dovo_core_faults();
    d.failed = true;
    let count = guard(0, || {
        d.last_out.clear();
        d.last_out = d.inner.flush();
        d.last_out.len()
    });
    if dovo_core_faults() == before {
        d.failed = false;
    }
    count
}

/// # Safety
/// `decoder` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_picture(
    decoder: *const DovoVideoDecoder,
    index: usize,
    out: *mut DovoVideoPicture,
) -> i32 {
    if decoder.is_null() || out.is_null() {
        return 0;
    }
    let d = unsafe { &*decoder };
    if d.failed {
        return 0;
    }
    let Some(pic) = d.last_out.get(index) else {
        return 0;
    };
    unsafe { out.write(DovoVideoPicture::of(pic)) };
    1
}

/// # Safety
/// `decoder` must be valid from `dovo_video_decoder_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_reset(decoder: *mut DovoVideoDecoder) {
    if decoder.is_null() {
        return;
    }
    let d = unsafe { &mut *decoder };
    if d.failed {
        return;
    }
    d.last_out.clear();
    let before = dovo_core_faults();
    d.failed = true;
    guard((), || d.inner.reset());
    if dovo_core_faults() == before {
        d.failed = false;
    }
}

/// # Safety
/// `decoder` from `dovo_video_decoder_open`, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_video_decoder_free(decoder: *mut DovoVideoDecoder) {
    if !decoder.is_null() {
        drop(unsafe { Box::from_raw(decoder) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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
        assert_eq!(offset_of!(DovoVideoPicture, y_stride), 40 + 3 * word);
        assert_eq!(offset_of!(DovoVideoPicture, sar_h), 40 + 7 * word);
        assert_eq!(offset_of!(DovoVideoPicture, bit_depth), 40 + 7 * word + 8);
    }

    #[test]
    fn a_fault_ends_the_reader_quietly() {
        struct Trap;
        impl Reader for Trap {
            fn container(&self) -> Container {
                Container::Flv
            }
            fn tracks(&self) -> &[Track] {
                &[]
            }
            fn duration_ns(&self) -> i64 {
                0
            }
            fn seek(&mut self, _: i64, _: Option<i64>) {}
            fn next_packet(&mut self) -> Option<Packet> {
                let v: Vec<u8> = Vec::new();
                Some(Packet { data: vec![v[3]], ..Default::default() })
            }
        }
        let before = dovo_core_faults();
        let r = DovoReader::new(Box::new(Trap));
        let mut out = std::mem::MaybeUninit::<DovoPacket>::uninit();
        unsafe {
            assert_eq!(dovo_reader_next_packet(r, out.as_mut_ptr()), 0);
            assert_eq!(dovo_reader_next_packet(r, out.as_mut_ptr()), 0);
            dovo_reader_free(r);
        }
        assert_eq!(dovo_core_faults(), before + 1);
    }
}
