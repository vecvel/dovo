//! Raw elementary streams and plain audio files: shared framer, seek index, buffered forward
//! reader, and entry point delegating to PCM files, video streams, and audio streams.

pub mod audio;
pub mod iec61937;
pub mod oma;
pub mod pcm_files;
pub mod vc1_h263;
pub mod video;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use dovo_base::io::{self, ByteSource, Source};
use crate::types::{Container, Packet, Reader, Track};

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
    /// The latest frame time the scan has passed.
    reached_ns: i64,
    /// The end of the last frame scanned.
    end_ns: i64,
    complete: bool,
    /// The scan faulted: the points found before the fault are all there will be.
    failed: bool,
}

impl SeekIndexState {
    fn add(&mut self, point: SeekPoint, spacing_ns: i64) {
        match self.points.last() {
            Some(last) if point.offset <= last.offset || point.ns < io::add(last.ns, spacing_ns) => {}
            _ => self.points.push(point),
        }
    }

    fn finished(&self) -> bool {
        self.complete || self.failed
    }
}

struct SeekIndexShared {
    spacing_ns: i64,
    state: Mutex<SeekIndexState>,
    /// The scan still to run: advanced by the background thread, and by a seek that needs
    /// points the scan hasn't reached yet.
    scan: Mutex<Option<Box<dyn Framer>>>,
}

impl SeekIndexShared {
    /// Scans up to `frames` more frames: false once the scan is over.
    fn step(&self, frames: usize) -> bool {
        let Ok(mut scan) = self.scan.lock() else { return false };
        let Some(framer) = scan.as_mut() else { return false };
        let mut found = Vec::new();
        let mut reached = i64::MIN;
        let mut end = 0i64;
        let walked = dovo_base::faults::guarded(|| {
            for _ in 0..frames {
                let Some(frame) = framer.next_frame() else { return false };
                if frame.key {
                    found.push(frame.point);
                }
                reached = reached.max(frame.ns);
                end = end.max(io::add(frame.ns, frame.duration_ns));
            }
            true
        });
        let Ok(mut state) = self.state.lock() else { return false };
        for point in found {
            state.add(point, self.spacing_ns);
        }
        state.reached_ns = state.reached_ns.max(reached);
        state.end_ns = state.end_ns.max(end);
        match walked {
            Ok(true) => return true,
            Ok(false) => {
                state.complete = true;
                state.reached_ns = state.reached_ns.max(state.end_ns);
            }
            Err(_) => state.failed = true,
        }
        *scan = None;
        false
    }
}

/// Seek points of a stream without an index, found by one scan pass that runs on a background
/// thread and that a seek drives itself when it needs points the pass hasn't reached: answers
/// never depend on timing or thread scheduling.
pub struct SeekIndex {
    cancelled: Arc<AtomicBool>,
    shared: Arc<SeekIndexShared>,
}

impl SeekIndex {
    pub fn new(spacing_ns: i64) -> SeekIndex {
        let state = SeekIndexState { points: Vec::new(), reached_ns: -1, end_ns: 0, complete: false, failed: false };
        SeekIndex {
            cancelled: Arc::new(AtomicBool::new(false)),
            shared: Arc::new(SeekIndexShared { spacing_ns, state: Mutex::new(state), scan: Mutex::new(None) }),
        }
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }

    pub fn add(&self, point: SeekPoint) {
        if let Ok(mut state) = self.shared.state.lock() {
            state.add(point, self.shared.spacing_ns);
        }
    }

    pub fn finish(&self, end_ns: i64) {
        let Ok(mut state) = self.shared.state.lock() else { return };
        state.complete = true;
        state.reached_ns = state.reached_ns.max(end_ns);
    }

    pub fn final_ns(&self) -> Option<i64> {
        let state = self.shared.state.lock().ok()?;
        state.complete.then_some(state.reached_ns)
    }

    /// The last seek point at or before `ns` (the first point when none is), exactly as the
    /// whole index would answer: when the scan hasn't passed `ns` yet, this call scans on from
    /// where it is until it has.
    pub fn point_at_or_before(&self, ns: i64) -> Option<SeekPoint> {
        loop {
            let state = self.shared.state.lock().ok()?;
            if state.finished() || state.reached_ns > ns {
                break;
            }
            drop(state);
            if !self.shared.step(64) {
                break;
            }
        }
        let state = self.shared.state.lock().ok()?;
        let after = state.points.partition_point(|p| p.ns <= ns);
        if after > 0 { Some(state.points[after - 1]) } else { state.points.first().copied() }
    }

    pub fn build_now(&self, framer: Box<dyn Framer>) -> i64 {
        if let Ok(mut scan) = self.shared.scan.lock() {
            *scan = Some(framer);
        }
        while self.shared.step(usize::MAX) {}
        self.shared.state.lock().map_or(0, |s| s.end_ns)
    }

    /// Runs the scan on a background thread (when the system gives one; a seek scans what it
    /// needs either way).
    pub fn build_background(&self, framer: Box<dyn Framer>) {
        if let Ok(mut scan) = self.shared.scan.lock() {
            *scan = Some(framer);
        }
        let cancelled = Arc::clone(&self.cancelled);
        let shared = Arc::clone(&self.shared);
        let _ = std::thread::Builder::new().name("dovo-seek-index".into()).spawn(move || {
            while !cancelled.load(Ordering::Relaxed) && shared.step(64) {}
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
    if let Some(reader) = oma::open(source.clone(), &head) {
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

#[cfg(test)]
mod tests {
    use super::*;

    /// `count` frames of 10 ms, a keyframe every 50; traps at frame `trap_at`.
    struct Frames {
        next: i64,
        count: i64,
        trap_at: i64,
    }

    impl Framer for Frames {
        fn next_frame(&mut self) -> Option<Frame> {
            let i = self.next;
            if i >= self.count {
                return None;
            }
            if i == self.trap_at {
                let empty: [u8; 0] = [];
                let _ = empty[std::hint::black_box(i as usize)];
            }
            self.next += 1;
            let ns = i * 10_000_000;
            let point = SeekPoint { offset: i * 100, ns, index: i, aux: 0 };
            Some(Frame { offset: i * 100, size: 100, ns, duration_ns: 10_000_000, key: i % 50 == 0, point, strip: 0 })
        }

        fn restart(&mut self, point: SeekPoint) {
            self.next = point.index;
        }
    }

    fn frames(count: i64, trap_at: i64) -> Box<dyn Framer> {
        Box::new(Frames { next: 0, count, trap_at })
    }

    #[test]
    fn seeks_answer_as_the_whole_index_does_whenever_they_ask() {
        let whole = SeekIndex::new(400_000_000);
        assert_eq!(whole.build_now(frames(20_000, -1)), 200_000_000_000);
        for target in [0, 1, 499_999_999, 500_000_000, 123_456_789_012, 199_990_000_000, 400_000_000_000] {
            let racing = SeekIndex::new(400_000_000);
            racing.build_background(frames(20_000, -1));
            assert_eq!(racing.point_at_or_before(target), whole.point_at_or_before(target), "seek to {target}");
        }
        let lone = SeekIndex::new(400_000_000);
        if let Ok(mut scan) = lone.shared.scan.lock() {
            *scan = Some(frames(20_000, -1));
        }
        assert_eq!(lone.point_at_or_before(150_000_000_000), whole.point_at_or_before(150_000_000_000));
        assert_eq!(lone.final_ns(), None, "a seek scans only as far as it needs");
    }

    #[test]
    fn a_fault_in_the_scan_marks_the_index_failed_not_pending() {
        let index = SeekIndex::new(0);
        index.build_background(frames(1_000, 120));
        // Points before the fault stay; the answer never waits for a scan that will not come.
        assert_eq!(index.point_at_or_before(5_000_000_000).map(|p| p.index), Some(100));
        assert_eq!(index.final_ns(), None);
        let now = SeekIndex::new(0);
        assert_eq!(now.build_now(frames(1_000, 120)), 1_200_000_000);
        assert_eq!(now.point_at_or_before(i64::MAX).map(|p| p.index), Some(100));
    }
}
