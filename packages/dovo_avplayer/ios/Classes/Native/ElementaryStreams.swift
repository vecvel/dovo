// OWNER: NAT-07
//
// Raw elementary streams and plain audio files as containers (docs/v1.2/player/NATIVE_ENGINE.md,
// raw streams): files that are one codec's bitstream with no container around it (Annex B H.264 /
// HEVC / VVC, MPEG-1/2 and MPEG-4 Part 2 video, IVF, AV1 OBU streams, YUV4MPEG, ADTS AAC, AC-3 /
// E-AC-3, DTS, MLP / TrueHD, MPEG audio, FLAC) and the PCM file formats (WAV, RF64, Wave64, AIFF,
// CAF; PcmFiles.swift).
//
// Every format is a framer: it walks the bytes from a start state and finds the next frame (its
// offset, length, time and whether decoding can start there). The reader reads each frame's bytes
// and turns them into a packet; a second framer of the same format runs on a background thread
// over the whole file and records seek points (ElementarySeekIndex), since none of these formats
// has an index of its own. A seek waits for the background pass to reach the target (a few
// seconds at most), then jumps to the last seek point before it. Formats whose frames have a
// fixed relation between bytes and time (PCM, constant bit rate) seek by arithmetic instead.
//
// Video timestamps come from the stream: the frame rate in the H.264 / HEVC VUI, the MPEG-1/2
// sequence header, the MPEG-4 VOL time base or the AV1 timing info, and the IVF and YUV4MPEG
// headers; without one, 25 fps (NTSC-sized pictures: 30000/1001), which a user override can
// replace later (ElementaryStreams.frameRateOverride). Nothing is logged (rule 30).

import Foundation

/// [v] as an Int64, clamped (times computed from damaged headers can be anything).
func clampedInt64(_ v: Double) -> Int64 {
  guard v.isFinite else { return 0 }
  if v >= 9.2e18 { return Int64.max / 2 }
  if v <= -9.2e18 { return Int64.min / 2 }
  return Int64(v)
}

/// The state at the start of a frame, enough to start reading again there.
struct ElementarySeekPoint {
  var offset: Int64
  /// The frame's presentation time.
  var ns: Int64
  /// Frames (or samples) before it, as the format counts them.
  var index: Int64 = 0
  /// Format state (the MPEG-2 GOP base, the MPEG-4 time bases).
  var aux: Int64 = 0
}

/// One frame a framer found.
struct ElementaryFrame {
  let offset: Int64
  let size: Int
  /// Presentation time (decode order for formats with reordering: the reader reorders).
  let ns: Int64
  let durationNs: Int64
  /// Decoding can start here.
  let key: Bool
  /// The state at this frame (a seek point when [key]).
  let point: ElementarySeekPoint
  /// Bytes at the start of the frame that the packet leaves out (an ADTS header).
  var strip = 0
}

/// A format's frame walker over its own source.
protocol ElementaryFramer: AnyObject {
  /// The next frame, or nil at the end of the stream.
  func next() -> ElementaryFrame?
  /// Starts again at [point].
  func restart(at point: ElementarySeekPoint)
}

/// Seek points found so far; shared between the reader and its background pass.
final class ElementarySeekIndex {
  private let lock = NSCondition()
  private var points: [ElementarySeekPoint] = []
  private var reachedNs: Int64 = -1
  private var reachedOffset: Int64 = 0
  private(set) var complete = false
  private var cancelled = false
  /// Points at least this far apart are kept (every key frame of a sparse stream).
  private let spacingNs: Int64

  init(spacingNs: Int64 = 400_000_000) { self.spacingNs = spacingNs }

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  func cancel() {
    lock.lock()
    cancelled = true
    lock.broadcast()
    lock.unlock()
  }

  /// A key frame at [point]; [reached] is how far the pass has read (time and bytes).
  func add(_ point: ElementarySeekPoint) {
    lock.lock()
    if let last = points.last {
      if point.offset > last.offset, point.ns >= last.ns + spacingNs { points.append(point) }
    } else {
      points.append(point)
    }
    lock.unlock()
  }

  func progress(ns: Int64, offset: Int64) {
    lock.lock()
    reachedNs = max(reachedNs, ns)
    reachedOffset = max(reachedOffset, offset)
    lock.broadcast()
    lock.unlock()
  }

  func finish(endNs: Int64) {
    lock.lock()
    complete = true
    reachedNs = max(reachedNs, endNs)
    lock.broadcast()
    lock.unlock()
  }

  /// The end time of a finished pass, else nil.
  var finalNs: Int64? {
    lock.lock()
    defer { lock.unlock() }
    return complete ? reachedNs : nil
  }

  /// The last seek point at or before [ns], waiting up to [wait] seconds for the pass to get there.
  func point(atOrBefore ns: Int64, wait: TimeInterval = 4) -> ElementarySeekPoint? {
    lock.lock()
    defer { lock.unlock() }
    let deadline = Date().addingTimeInterval(wait)
    while !complete, !cancelled, reachedNs < ns {
      if !lock.wait(until: deadline) { break }
    }
    var lo = 0, hi = points.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if points[mid].ns <= ns { lo = mid + 1 } else { hi = mid }
    }
    return lo > 0 ? points[lo - 1] : points.first
  }

  /// Runs [framer] over the whole stream on a background thread, recording its key frames.
  func build(with framer: ElementaryFramer) {
    let thread = Thread { [weak self] in
      var lastNs: Int64 = 0
      var count = 0
      while let frame = framer.next() {
        guard let self, !self.isCancelled else { return }
        if frame.key { self.add(frame.point) }
        lastNs = max(lastNs, Bytes.add(frame.ns, frame.durationNs))
        count += 1
        if count & 63 == 0 { self.progress(ns: frame.ns, offset: frame.offset) }
      }
      self?.finish(endNs: lastNs)
    }
    thread.qualityOfService = .utility
    thread.start()
  }

  /// Builds the index on the calling thread (small files: an exact length at once).
  func buildNow(with framer: ElementaryFramer) -> Int64 {
    var lastNs: Int64 = 0
    while let frame = framer.next() {
      if frame.key { add(frame.point) }
      lastNs = max(lastNs, Bytes.add(frame.ns, frame.durationNs))
    }
    finish(endNs: lastNs)
    return lastNs
  }
}

/// A source shared by the reader and its background pass: reads one at a time.
final class LockedByteSource: MediaByteSource {
  private let inner: MediaByteSource
  private let lock = NSLock()

  init(_ inner: MediaByteSource) { self.inner = inner }

  var size: Int64 { inner.size }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return inner.read(offset, count)
  }
}

/// Forward reads over a source through a large buffer, for framers that look at every byte.
final class ForwardBytes {
  let source: MediaByteSource
  private var buffer: [UInt8] = []
  private var bufferStart: Int64 = 0
  private let chunk: Int

  init(_ source: MediaByteSource, chunk: Int = 1 << 20) {
    self.source = source
    self.chunk = chunk
  }

  var size: Int64 { source.size }

  /// [count] bytes at [offset] (fewer at the end of the source; empty past it).
  func bytes(_ offset: Int64, _ count: Int) -> ArraySlice<UInt8> {
    guard offset >= 0, offset < source.size, count > 0 else { return [] }
    let want = Int(min(Int64(count), source.size - offset))
    if offset < bufferStart || offset + Int64(want) > bufferStart + Int64(buffer.count) {
      let length = Int(min(Int64(max(chunk, want)), source.size - offset))
      guard let data = source.read(offset, length) else { return [] }
      buffer = [UInt8](data)
      bufferStart = offset
    }
    let start = Int(offset - bufferStart)
    return buffer[start..<(start + min(want, buffer.count - start))]
  }

  /// The offset of the next `00 00 01` at or after [offset] (the first zero), or nil.
  func nextStartCode(from offset: Int64) -> Int64? {
    var at = offset
    while at + 3 <= source.size {
      let window = bytes(at, chunk)
      guard window.count >= 3 else { return nil }
      let found: Int? = window.withUnsafeBufferPointer { b in
        var i = 0
        let n = b.count
        while i + 2 < n {
          let c = b[i + 2]
          if c > 1 {
            i += 3
          } else if c == 1, b[i] == 0, b[i + 1] == 0 {
            return i
          } else {
            i += 1
          }
        }
        return nil
      }
      if let found { return at + Int64(found) }
      if window.count < 3 || at + Int64(window.count) >= source.size { return nil }
      at += Int64(window.count - 2)
    }
    return nil
  }

  func u8(_ offset: Int64) -> UInt8? { bytes(offset, 1).first }

  func u16be(_ offset: Int64) -> Int? {
    let b = bytes(offset, 2)
    return b.count == 2 ? Int(b[b.startIndex]) << 8 | Int(b[b.startIndex + 1]) : nil
  }

  func u32be(_ offset: Int64) -> Int? {
    let b = bytes(offset, 4)
    return b.count == 4 ? Bytes.u32be(Array(b), 0) : nil
  }

  func u32le(_ offset: Int64) -> Int? {
    let b = bytes(offset, 4)
    return b.count == 4 ? Bytes.u32le(Array(b), 0) : nil
  }
}

/// A reader over one framer: one track, packets in file order.
final class ElementaryStreamReader: MediaReader {
  let container: MediaContainer
  private(set) var tracks: [MediaTrack]
  private(set) var durationNs: Int64
  private let framer: ElementaryFramer
  private let index: ElementarySeekIndex?
  /// Seeking by arithmetic (PCM, constant bit rate): the point for a time.
  private let directSeek: ((Int64) -> ElementarySeekPoint)?
  private let packetizer: ElementaryPacketizer
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  private var ended = false

  init(container: MediaContainer, track: MediaTrack, durationNs: Int64, framer: ElementaryFramer,
       index: ElementarySeekIndex?, directSeek: ((Int64) -> ElementarySeekPoint)? = nil,
       packetizer: ElementaryPacketizer) {
    self.container = container
    var t = track
    t.isDefault = true
    tracks = [t]
    self.durationNs = durationNs
    self.framer = framer
    self.index = index
    self.directSeek = directSeek
    self.packetizer = packetizer
  }

  deinit { index?.cancel() }

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      guard !ended else { return nil }
      guard let frame = framer.next() else {
        ended = true
        pending = packetizer.flush()
        if let last = pending.last { durationNs = max(durationNs, last.ptsNs + (last.durationNs ?? 0)) }
        continue
      }
      pending = packetizer.packets(frame, track: tracks[0].number)
    }
    let p = pending[pendingHead]
    pendingHead += 1
    if let format = p.format { tracks[0] = format }
    return p
  }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    ended = false
    packetizer.reset()
    let start = ElementarySeekPoint(offset: -1, ns: 0)
    let point: ElementarySeekPoint
    if ns <= 0 {
      point = start
    } else if let directSeek {
      point = directSeek(ns)
    } else {
      point = index?.point(atOrBefore: ns) ?? start
    }
    framer.restart(at: point)
  }
}

/// Turns frames into packets (the codec's own rewriting and reordering).
class ElementaryPacketizer {
  let source: MediaByteSource
  let track: MediaTrack

  init(source: MediaByteSource, track: MediaTrack) {
    self.source = source
    self.track = track
  }

  func packets(_ frame: ElementaryFrame, track number: Int) -> [MediaPacket] {
    let size = frame.size - frame.strip
    guard size > 0, size < 256 << 20, let data = source.read(frame.offset + Int64(frame.strip), size) else { return [] }
    return [MediaPacket(track: number, ptsNs: frame.ns, durationNs: frame.durationNs, keyframe: frame.key, data: data)]
  }

  func flush() -> [MediaPacket] { [] }

  func reset() {}
}

/// Opens raw streams and plain audio files.
enum ElementaryStreams {
  /// The frame rate a user chose for raw video without one (nil: the stream's, else the default).
  static var frameRateOverride: Double?

  static let videoExtensions: Set<String> = [
    "h264", "264", "avc", "h265", "hevc", "265", "vvc", "266", "ivf", "obu", "y4m", "m2v", "mpv", "m4v", "cmp",
    "vc1", "rcv", "h263", "263",
  ]
  static let audioExtensions: Set<String> = ["aac", "adts", "ac3", "eac3", "ec3", "dts", "dtshd", "mlp", "thd", "mp3", "mp2", "flac"]
  static let fileExtensions: Set<String> = ["wav", "wave", "rf64", "bw64", "w64", "aif", "aiff", "aifc", "caf"]

  /// The reader for [source] when its first bytes (or, for headerless streams, [ext]) say it is
  /// one of these formats.
  static func open(_ source: MediaByteSource, extension ext: String, reopen: (() -> MediaByteSource?)? = nil) -> MediaReader? {
    guard let head = source.read(0, Int(min(source.size, 4096))) else { return nil }
    let h = [UInt8](head)
    if let reader = PcmFiles.open(source, head: h) { return reader }
    if let reader = ElementaryVideo.open(source, head: h, extension: ext, reopen: reopen) { return reader }
    return ElementaryAudio.open(source, head: h, extension: ext, reopen: reopen)
  }

  /// The second source for a background pass: a fresh one when the file can be reopened, else
  /// the reader's own behind a lock.
  static func sources(_ source: MediaByteSource, reopen: (() -> MediaByteSource?)?) -> (reader: MediaByteSource, pass: MediaByteSource) {
    if let second = reopen?() { return (source, second) }
    let shared = LockedByteSource(source)
    return (shared, shared)
  }

  /// Frame length for a rate, with the user's override first.
  static func frameNs(rate: Double?, width: Int = 0, height: Int = 0) -> Int64 {
    if let o = frameRateOverride, o > 1, o < 1000 { return Int64((1e9 / o).rounded()) }
    if let rate, rate > 1, rate < 1000 { return Int64((1e9 / rate).rounded()) }
    // NTSC-sized pictures default to 29.97, everything else to 25.
    if height == 480 || height == 486 { return 33_366_667 }
    return 40_000_000
  }

  /// Files up to this size get their seek index (and exact length) built at open.
  static let smallFile: Int64 = 24 << 20
}
