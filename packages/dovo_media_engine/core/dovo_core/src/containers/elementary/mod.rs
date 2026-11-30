//! Raw elementary streams and plain audio files: shared framer, seek index, buffered forward
//! reader, and entry point delegating to PCM files, video streams, and audio streams.

pub mod audio;
pub mod iec61937;
pub mod pcm_files;
pub mod vc1_h263;
pub mod video;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use crate::io::{self, ByteSource, Source};
use crate::media::{Container, Packet, Reader, Track};

pub const SMALL_FILE: i64 = 24 << 20;

/// `v` as an `i64`, clamped (times computed from damaged headers can be anything).
pub fn clamped_i64(v: f64) -> i64 {
    if !v.is_finite() {
        return 0;
    }
    if v >= 9.2e18 {
        return i64::MAX / 2;
    }
    if v <= -9.2e18 {
        return i64::MIN / 2;
    }
    v as i64
}

/// Frame length for a rate, defaulting to 29.97 for 480-line pictures and 25 otherwise.
pub fn frame_ns(rate: Option<f64>, _width: i64, height: i64) -> i64 {
    if let Some(r) = rate
        && r > 1.0 && r < 1000.0 {
            return (1e9 / r).round() as i64;
        }
    if height == 480 || height == 486 { 33_366_667 } else { 40_000_000 }
}

/// State at the start of a frame, enough to start reading again there.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SeekPoint {
    pub offset: i64,
    pub ns: i64,
    pub index: i64,
    pub aux: i64,
}

impl SeekPoint {
    pub fn start() -> SeekPoint {
        SeekPoint { offset: -1, ns: 0, index: 0, aux: 0 }
    }
}

/// One frame a framer found.
#[derive(Clone, Copy, Debug)]
pub struct Frame {
    pub offset: i64,
    pub size: usize,
    pub ns: i64,
    pub duration_ns: i64,
    pub key: bool,
    pub point: SeekPoint,
    pub strip: usize,
}

pub trait Framer: Send {
    fn next_frame(&mut self) -> Option<Frame>;
    fn restart(&mut self, point: SeekPoint);
}

pub trait Packetizer: Send {
    fn packets(&mut self, frame: &Frame, track: i64) -> Vec<Packet>;
    fn flush(&mut self) -> Vec<Packet> {
        Vec::new()
    }
    fn reset(&mut self) {}
}

pub struct RawPacketizer {
    pub source: Source,
}

impl Packetizer for RawPacketizer {
    fn packets(&mut self, frame: &Frame, track: i64) -> Vec<Packet> {
        let size = frame.size.saturating_sub(frame.strip);
        if size == 0 || size >= (256 << 20) {
            return Vec::new();
        }
        let Some(data) = self.source.read(io::add(frame.offset, frame.strip as i64), size) else {
            return Vec::new();
        };
        vec![Packet { track, pts_ns: frame.ns, duration_ns: Some(frame.duration_ns), keyframe: frame.key, data, ..Default::default() }]
    }
}

struct SeekIndexState {
    points: Vec<SeekPoint>,
    reached_ns: i64,
    complete: bool,
}

/// Seek points found so far, shared between a reader and its background scan pass.
pub struct SeekIndex {
    spacing_ns: i64,
    cancelled: Arc<AtomicBool>,
    inner: Arc<(Mutex<SeekIndexState>, Condvar)>,
}

impl SeekIndex {
    pub fn new(spacing_ns: i64) -> SeekIndex {
        SeekIndex {
            spacing_ns,
            cancelled: Arc::new(AtomicBool::new(false)),
            inner: Arc::new((Mutex::new(SeekIndexState { points: Vec::new(), reached_ns: -1, complete: false }), Condvar::new())),
        }
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
        self.inner.1.notify_all();
    }

    pub fn add(&self, point: SeekPoint) {
        let Ok(mut state) = self.inner.0.lock() else { return };
        if let Some(&last) = state.points.last() {
            if point.offset > last.offset && point.ns >= io::add(last.ns, self.spacing_ns) {
                state.points.push(point);
            }
        } else {
            state.points.push(point);
        }
    }

    pub fn progress(&self, ns: i64) {
        let Ok(mut state) = self.inner.0.lock() else { return };
        state.reached_ns = state.reached_ns.max(ns);
        self.inner.1.notify_all();
    }

    pub fn finish(&self, end_ns: i64) {
        let Ok(mut state) = self.inner.0.lock() else { return };
        state.complete = true;
        state.reached_ns = state.reached_ns.max(end_ns);
        self.inner.1.notify_all();
    }

    pub fn final_ns(&self) -> Option<i64> {
        let state = self.inner.0.lock().ok()?;
        state.complete.then_some(state.reached_ns)
    }

    pub fn point_at_or_before(&self, ns: i64) -> Option<SeekPoint> {
        let Ok(mut state) = self.inner.0.lock() else { return None };
        let deadline = Instant::now() + Duration::from_secs(4);
        while !state.complete && !self.cancelled.load(Ordering::Relaxed) && state.reached_ns < ns {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else { break };
            let Ok((guard, wait_res)) = self.inner.1.wait_timeout(state, remaining) else { return None };
            state = guard;
            if wait_res.timed_out() {
                break;
            }
        }
        let (mut lo, mut hi) = (0usize, state.points.len());
        while lo < hi {
            let mid = (lo + hi) / 2;
            if state.points[mid].ns <= ns {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if lo > 0 { Some(state.points[lo - 1]) } else { state.points.first().copied() }
    }

    pub fn build_now(&self, mut framer: Box<dyn Framer>) -> i64 {
        let mut last_ns = 0i64;
        while let Some(frame) = framer.next_frame() {
            if frame.key {
                self.add(frame.point);
            }
            last_ns = last_ns.max(io::add(frame.ns, frame.duration_ns));
        }
        self.finish(last_ns);
        last_ns
    }

    pub fn build_background(&self, mut framer: Box<dyn Framer>) {
        let cancelled = Arc::clone(&self.cancelled);
        let inner = Arc::clone(&self.inner);
        let spacing_ns = self.spacing_ns;
        std::thread::spawn(move || {
            let mut last_ns = 0i64;
            let mut count = 0usize;
            while let Some(frame) = framer.next_frame() {
                if cancelled.load(Ordering::Relaxed) {
                    return;
                }
                if frame.key
                    && let Ok(mut state) = inner.0.lock() {
                        if let Some(&last) = state.points.last() {
                            if frame.point.offset > last.offset && frame.point.ns >= io::add(last.ns, spacing_ns) {
                                state.points.push(frame.point);
                            }
                        } else {
                            state.points.push(frame.point);
                        }
                    }
                last_ns = last_ns.max(io::add(frame.ns, frame.duration_ns));
                count += 1;
                if count & 63 == 0
                    && let Ok(mut state) = inner.0.lock() {
                        state.reached_ns = state.reached_ns.max(frame.ns);
                        inner.1.notify_all();
                    }
            }
            if let Ok(mut state) = inner.0.lock() {
                state.complete = true;
                state.reached_ns = state.reached_ns.max(last_ns);
                inner.1.notify_all();
            }
        });
    }
}

impl Drop for SeekIndex {
    fn drop(&mut self) {
        self.cancel();
    }
}

/// Serializes reads over a non-reopenable source shared with a background scan thread.
pub struct LockedSource {
    inner: Source,
    lock: Mutex<()>,
}

impl LockedSource {
    pub fn new(inner: Source) -> LockedSource {
        LockedSource { inner, lock: Mutex::new(()) }
    }
}

impl ByteSource for LockedSource {
    fn size(&self) -> i64 {
        self.inner.size()
    }

    fn read(&self, offset: i64, count: usize) -> Option<Vec<u8>> {
        let _guard = self.lock.lock().ok()?;
        self.inner.read(offset, count)
    }

    fn reopen(&self) -> Option<Source> {
        self.inner.reopen()
    }
}

pub fn shared_sources(source: Source) -> (Source, Source) {
    if let Some(second) = source.reopen() {
        return (source, second);
    }
    let locked: Source = Arc::new(LockedSource::new(source));
    (locked.clone(), locked)
}

/// Forward buffered reads over a `Source`, for framers that walk every byte.
pub struct ForwardBytes {
    pub source: Source,
    buffer: Vec<u8>,
    buffer_start: i64,
    chunk: usize,
}

impl ForwardBytes {
    pub fn new(source: Source) -> ForwardBytes {
        Self::with_chunk(source, 1 << 20)
    }

    pub fn with_chunk(source: Source, chunk: usize) -> ForwardBytes {
        ForwardBytes { source, buffer: Vec::new(), buffer_start: 0, chunk }
    }

    pub fn size(&self) -> i64 {
        self.source.size()
    }

    pub fn bytes(&mut self, offset: i64, count: usize) -> &[u8] {
        let size = self.source.size();
        if offset < 0 || offset >= size || count == 0 {
            return &[];
        }
        let want = (count as i64).min(size - offset) as usize;
        let buf_end = self.buffer_start + self.buffer.len() as i64;
        if offset < self.buffer_start || offset + want as i64 > buf_end {
            let length = (self.chunk.max(want) as i64).min(size - offset) as usize;
            let Some(data) = self.source.read(offset, length) else {
                self.buffer.clear();
                self.buffer_start = 0;
                return &[];
            };
            self.buffer = data;
            self.buffer_start = offset;
        }
        let start = (offset - self.buffer_start) as usize;
        let available = self.buffer.len().saturating_sub(start).min(want);
        &self.buffer[start..start + available]
    }

    pub fn next_start_code(&mut self, from: i64) -> Option<i64> {
        let mut at = from;
        let size = self.source.size();
        let chunk = self.chunk;
        while at + 3 <= size {
            let b = self.bytes(at, chunk);
            let n = b.len();
            if n < 3 {
                return None;
            }
            let mut i = 0usize;
            while i + 2 < n {
                let c = b[i + 2];
                if c > 1 {
                    i += 3;
                } else if c == 1 && b[i] == 0 && b[i + 1] == 0 {
                    return Some(at + i as i64);
                } else {
                    i += 1;
                }
            }
            if at + n as i64 >= size {
                return None;
            }
            at += (n - 2) as i64;
        }
        None
    }

    pub fn u8(&mut self, offset: i64) -> Option<u8> {
        self.bytes(offset, 1).first().copied()
    }

    pub fn u32le(&mut self, offset: i64) -> Option<u32> {
        let b = self.bytes(offset, 4);
        (b.len() == 4).then(|| io::u32_le(b, 0))
    }
}

pub type DirectSeek = Box<dyn Fn(i64) -> SeekPoint + Send>;

pub struct ElementaryStreamReader {
    container: Container,
    tracks: Vec<Track>,
    duration_ns: i64,
    framer: Box<dyn Framer>,
    index: Option<Arc<SeekIndex>>,
    direct_seek: Option<DirectSeek>,
    packetizer: Box<dyn Packetizer>,
    pending: Vec<Packet>,
    pending_head: usize,
    ended: bool,
}

impl ElementaryStreamReader {
    pub fn new(
        container: Container,
        mut track: Track,
        duration_ns: i64,
        framer: Box<dyn Framer>,
        index: Option<Arc<SeekIndex>>,
        direct_seek: Option<DirectSeek>,
        packetizer: Box<dyn Packetizer>,
    ) -> ElementaryStreamReader {
        track.is_default = true;
        ElementaryStreamReader {
            container,
            tracks: vec![track],
            duration_ns,
            framer,
            index,
            direct_seek,
            packetizer,
            pending: Vec::new(),
            pending_head: 0,
            ended: false,
        }
    }

    pub fn from_framer(
        source: Source,
        track: Track,
        make: impl Fn(Source) -> Box<dyn Framer>,
    ) -> Option<Box<dyn Reader>> {
        let (read_source, pass_source) = shared_sources(source.clone());
        let mut framer = make(read_source.clone());
        let first = framer.next_frame()?;
        framer.restart(SeekPoint::start());
        let index = Arc::new(SeekIndex::new(400_000_000));
        let duration = if source.size() <= SMALL_FILE {
            index.build_now(make(pass_source))
        } else {
            index.build_background(make(pass_source));
            let mut probe = make(read_source.clone());
            let mut frames = 0;
            let mut end = first.offset;
            let mut last_ns = 0i64;
            while frames < 120 {
                let Some(f) = probe.next_frame() else { break };
                frames += 1;
                end = f.offset + f.size as i64;
                last_ns = io::add(f.ns, f.duration_ns);
            }
            if end > 0 { clamped_i64(source.size() as f64 / end as f64 * last_ns as f64) } else { 0 }
        };
        let packetizer = Box::new(RawPacketizer { source: read_source });
        Some(Box::new(ElementaryStreamReader::new(
            Container::Elementary,
            track,
            duration,
            framer,
            Some(index),
            None,
            packetizer,
        )))
    }
}

impl Drop for ElementaryStreamReader {
    fn drop(&mut self) {
        if let Some(index) = &self.index {
            index.cancel();
        }
    }
}

impl Reader for ElementaryStreamReader {
    fn container(&self) -> Container {
        self.container
    }

    fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    fn duration_ns(&self) -> i64 {
        self.duration_ns
    }

    fn seek(&mut self, ns: i64, _video_track: Option<i64>) {
        self.pending.clear();
        self.pending_head = 0;
        self.ended = false;
        self.packetizer.reset();
        let point = if ns <= 0 {
            SeekPoint::start()
        } else if let Some(direct) = &self.direct_seek {
            direct(ns)
        } else if let Some(index) = &self.index {
            index.point_at_or_before(ns).unwrap_or_else(SeekPoint::start)
        } else {
            SeekPoint::start()
        };
        self.framer.restart(point);
    }

    fn next_packet(&mut self) -> Option<Packet> {
        while self.pending_head >= self.pending.len() {
            self.pending.clear();
            self.pending_head = 0;
            if self.ended {
                return None;
            }
            let Some(frame) = self.framer.next_frame() else {
                self.ended = true;
                self.pending = self.packetizer.flush();
                if let Some(last) = self.pending.last() {
                    self.duration_ns = self.duration_ns.max(io::add(last.pts_ns, last.duration_ns.unwrap_or(0)));
                }
                continue;
            };
            self.pending = self.packetizer.packets(&frame, self.tracks[0].number);
        }
        let p = std::mem::take(&mut self.pending[self.pending_head]);
        self.pending_head += 1;
        if let Some(format) = &p.format {
            self.tracks[0] = (**format).clone();
        }
        Some(p)
    }
}

/// Opens a raw elementary stream or plain audio file (`WAV`, `AIFF`, `CAF`, raw codecs).
pub fn open(source: Source, ext: &str) -> Option<Box<dyn Reader>> {
    let head_len = source.size().min(4096) as usize;
    let head = source.read(0, head_len)?;
    if let Some(reader) = crate::containers::bink::BinkReader::open(source.clone(), ext) {
        return Some(Box::new(reader));
    }
    if let Some(reader) = crate::containers::smacker::SmackerReader::open(source.clone(), ext) {
        return Some(Box::new(reader));
    }
    if let Some(reader) = crate::decoders::audio::amr::open_reader(source.clone(), ext) {
        return Some(reader);
    }
    if let Some(reader) = crate::decoders::audio::ape::open_reader(source.clone(), ext) {
        return Some(reader);
    }
    if let Some(reader) = crate::decoders::audio::tta::open_reader(source.clone(), ext) {
        return Some(reader);
    }
    if let Some(reader) = crate::containers::wavpack::WavPackReader::open(source.clone()) {
        return Some(Box::new(reader));
    }
    if let Some(reader) = crate::containers::musepack::MusepackReader::open(source.clone()) {
        return Some(Box::new(reader));
    }
    if let Some(reader) = crate::decoders::audio::dsd::open_reader(source.clone(), ext) {
        return Some(reader);
    }
    if let Some(reader) = pcm_files::open(source.clone(), &head) {
        return Some(reader);
    }
    if let Some(reader) = crate::containers::dv::DvReader::open(source.clone(), ext) {
        return Some(Box::new(reader));
    }
    if let Some(reader) = video::open(source.clone(), &head, ext) {
        return Some(reader);
    }
    audio::open(source, &head, ext)
}
