// OWNER: NAT-07
//
// Dovo's own reader for Windows Recorded TV (.wtv) files (docs/v1.2/player/NATIVE_ENGINE.md,
// containers). DVR-MS, the older Media Center format, is ASF and goes through AsfDemuxer (its
// streams are DirectShow media types, DirectShowFormats).
//
// - The file is a small file system: 4 KB sectors, a root directory of named files, each with a
//   sector table one or two levels deep (4 KB or 256 KB sectors). WtvFileSource reads one of
//   those files as a plain byte source.
// - The "timeline" file is a sequence of 8-byte aligned chunks: a GUID, a length and a stream id.
//   Stream descriptor chunks carry a DirectShow media type; timestamp chunks give the time (100 ns
//   units) of the data chunks that follow; data chunks carry the stream's bytes, which are cut
//   into frames (PsVideoAssembler for MPEG-2 / H.264 video, AudioFrameSplitter for MPEG audio,
//   AC-3 and AAC). Language chunks name the stream's language.
// - Times count from the recording's first timestamp.
// - Seeking: the "table.0.entries.time" file (time to frame number) and the
//   "timeline.table.0.entries.Events" file (frame number to timeline position) when present, else
//   a bisection over the timeline's timestamp chunks; video restarts at a keyframe.
//
// Nothing is logged (rule 30).

import Foundation

/// One file of a WTV file system, as bytes.
final class WtvFileSource: MediaByteSource {
  private let parent: MediaByteSource
  private let sectors: [Int64]
  private let sectorSize: Int64
  let size: Int64

  init?(parent: MediaByteSource, firstSector: Int64, length: UInt64, depth: Int) {
    self.parent = parent
    sectorSize = length & (1 << 63) != 0 ? 4096 : 262_144
    func table(_ sector: Int64) -> [Int64] {
      guard let d = parent.read(sector * 4096, 4096) else { return [] }
      let b = [UInt8](d)
      return stride(from: 0, to: 4096, by: 4).map { Int64(Bytes.u32le(b, $0)) }.filter { $0 != 0 }
    }
    switch depth {
    case 0: sectors = [firstSector]
    case 1: sectors = table(firstSector)
    case 2: sectors = table(firstSector).prefix(1024).flatMap { table($0) }
    default: return nil
    }
    guard !sectors.isEmpty, Set(sectors).count == sectors.count else { return nil }
    let wanted = Int64(length & 0xFFFF_FFFF_FFFF)
    size = min(wanted, Int64(sectors.count) * sectorSize)
  }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset + Int64(count) <= size else { return nil }
    var out = Data(capacity: count)
    var at = offset
    let end = offset + Int64(count)
    while at < end {
      let k = Int(at / sectorSize)
      let within = at % sectorSize
      let take = min(sectorSize - within, end - at)
      guard k < sectors.count, let part = parent.read(sectors[k] * 4096 + within, Int(take)) else { return nil }
      out.append(part)
      at += take
    }
    return out
  }

  /// The file named [name] in a WTV root directory.
  static func open(_ name: String, root: [UInt8], parent: MediaByteSource) -> WtvFileSource? {
    var i = 0
    let wanted = Array(name.utf16)
    while i + 48 <= root.count {
      guard Array(root[i..<(i + 16)]) == WtvDemuxer.directoryEntry else { return nil }
      let entryLength = Bytes.u16le(root, i + 16)
      let length = UInt64(Bytes.u32le(root, i + 24)) | UInt64(Bytes.u32le(root, i + 28)) << 32
      let chars = Bytes.u32le(root, i + 32)
      guard entryLength > 0, i + 48 + 2 * chars <= root.count else { return nil }
      let utf16 = (0..<chars).map { UInt16(Bytes.u16le(root, i + 40 + 2 * $0)) }
      let nameChars = Array(utf16.prefix { $0 != 0 })
      if nameChars == wanted {
        let first = Int64(Bytes.u32le(root, i + 40 + 2 * chars))
        let depth = Bytes.u32le(root, i + 44 + 2 * chars)
        return WtvFileSource(parent: parent, firstSector: first, length: length, depth: depth)
      }
      i += entryLength
    }
    return nil
  }
}

final class WtvDemuxer: MediaReader {
  let container = MediaContainer.wtv
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  static let signature = AsfDemuxer.guid("2000D8B7-4937-11DA-A64E-0007E95EAD8D")
  static let directoryEntry = AsfDemuxer.guid("9174B792-7059-4470-88DF-063B82CC213D")
  private static let timestampChunk = AsfDemuxer.guid("1BE6055B-A997-4349-8817-1A655A298A97")
  private static let dataChunk = AsfDemuxer.guid("C2D2C395-9A7E-11DA-8BF7-0007E95EAD8D")
  private static let descriptorChunk = AsfDemuxer.guid("2313A4ED-BF2D-454F-AD8A-D95BA7F91FEE")
  private static let streamChunk = AsfDemuxer.guid("C2D2C3A2-9A7E-11DA-8BF7-0007E95EAD8D")
  private static let languageChunk = AsfDemuxer.guid("E292666D-9C02-448D-AA8D-781A93FDC395")

  private final class Stream {
    var track: MediaTrack
    var video: PsVideoAssembler?
    var framing: NalFraming?
    var splitter: AudioFrameSplitter?
    var awaitKeyframe = false
    var sentFormat = false
    var lastPtsNs: Int64?

    init(track: MediaTrack) { self.track = track }
  }

  private let timeline: WtvFileSource
  private let cursor: SourceCursor
  private var streams: [Int: Stream] = [:]
  private var epoch: Int64?
  /// Each stream's pending timestamp (100 ns, from the epoch; nil: the recorder had none), used
  /// by its next data chunk.
  private var stamps: [Int: Int64?] = [:]
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  /// Reading starts at the timeline's beginning: the timestamps before the first data matter.
  private let dataStart: Int64 = 0
  /// Seek index: time (100 ns from the epoch) to timeline position.
  private var index: [(time: Int64, position: Int64)] = []

  init?(source: MediaByteSource) {
    guard let head = source.read(0, 0x40), Array(head.prefix(16)) == Self.signature else { return nil }
    let h = [UInt8](head)
    let rootSize = Bytes.u32le(h, 0x30)
    let rootSector = Int64(Bytes.u32le(h, 0x38))
    guard rootSize > 0, rootSize <= 4096, let rootData = source.read(rootSector * 4096, rootSize) else { return nil }
    let root = [UInt8](rootData)
    guard let timeline = WtvFileSource.open("timeline", root: root, parent: source) else { return nil }
    self.timeline = timeline
    cursor = SourceCursor(timeline, chunk: 256 * 1024)
    // The streams are described before the first data chunk; their formats need the first frames.
    describeStreams()
    guard !streams.isEmpty else { return nil }
    tracks = streams.keys.sorted().compactMap { streams[$0]?.track }
    readIndex(root: root, source: source)
    durationNs = estimateDuration()
    seek(toNs: 0, videoTrack: nil)
  }

  // MARK: - Chunks

  private struct Chunk {
    let guid: [UInt8]
    let stream: Int
    let offset: Int64
    let length: Int
    var payload: Int64 { offset + 32 }
    var next: Int64 { offset + Int64((length + 7) & ~7) }
  }

  private func chunk(at: Int64) -> Chunk? {
    guard let h = timeline.read(at, 24) else { return nil }
    let b = [UInt8](h)
    let length = Bytes.u32le(b, 16)
    guard length >= 32, length < 64 << 20 else { return nil }
    return Chunk(guid: Array(b[0..<16]), stream: Bytes.u32le(b, 20) & 0x7FFF, offset: at, length: length)
  }

  /// The next chunk at or after [at]; after damage, the next 8-byte aligned known GUID.
  private func chunk(from at: Int64) -> Chunk? {
    if let c = chunk(at: at) { return c }
    var probe = (at + 7) & ~7
    let limit = min(timeline.size, at + 8 << 20)
    while probe + 32 <= limit {
      if let c = chunk(at: probe), [Self.dataChunk, Self.timestampChunk, Self.streamChunk].contains(c.guid) { return c }
      probe += 8
    }
    return nil
  }

  private func describeStreams() {
    var at: Int64 = 0
    var hops = 0
    while at + 32 <= timeline.size, hops < 200_000, let c = chunk(from: at) {
      hops += 1
      if c.guid == Self.descriptorChunk || c.guid == Self.streamChunk {
        describe(c)
      } else if c.guid == Self.languageChunk, let s = streams[c.stream], let l = timeline.read(c.payload + 12, 3) {
        let code = String(decoding: l, as: UTF8.self).lowercased()
        if code.allSatisfy({ $0.isLetter }), code.count == 3 { s.track.language = code }
      } else if c.guid == Self.timestampChunk, epoch == nil, streams[c.stream] != nil,
                let t = timeline.read(c.payload + 8, 8) {
        let v = Int64(bitPattern: Bytes.u64le(t, 0))
        if v != -1 { epoch = v }
      } else if c.guid == Self.dataChunk, streams[c.stream] != nil {
        // Formats from the first frames: H.264 parameter sets.
        if let s = streams[c.stream], s.framing?.codec != nil, s.track.codecPrivate == nil,
           let data = timeline.read(c.payload, c.length - 32) {
          var sets = VideoParameterSets(codec: s.framing!.codec!)
          data.withUnsafeBytes { _ = sets.collect($0, AnnexB.units($0)) }
          if let record = sets.record(), let info = sets.info {
            s.track.codecPrivate = record
            let rate = s.track.defaultDurationNs
            info.apply(to: &s.track)
            s.track.defaultDurationNs = rate ?? s.track.defaultDurationNs
          }
        }
        if let s = streams[c.stream], s.track.codecId.hasPrefix("V_MPEG"), s.track.codecPrivate == nil,
           let data = timeline.read(c.payload, c.length - 32), let seq = StartCodeVideo.mpegSequence([UInt8](data)) {
          s.track.codecPrivate = seq.header
          s.track.width = seq.width
          s.track.height = seq.height
          if !seq.mpeg2 { s.track.codecId = "V_MPEG1" }
          if let dw = seq.displayWidth { (s.track.displayWidth, s.track.displayHeight) = (dw, seq.height) }
        }
        let videos = streams.values.filter { $0.track.kind == .video }
        if hops > 20_000 || at > 16 << 20 || (!videos.isEmpty && videos.allSatisfy { $0.track.codecPrivate != nil } && hops > 64) { break }
      }
      at = c.next
    }
  }

  private func describe(_ c: Chunk) {
    guard streams[c.stream] == nil, let body = timeline.read(c.payload, min(c.length - 32, 1 << 20)) else { return }
    let b = [UInt8](body)
    // Stream descriptor events carry 28 bytes before the media type, stream chunks 12.
    let at = c.guid == Self.descriptorChunk ? 28 : 12
    guard at + 64 <= b.count else { return }
    let size = Bytes.u32le(b, at + 60)
    guard at + 64 + size <= b.count else { return }
    let parsed = DirectShowFormats.stream(major: Array(b[at..<(at + 16)]), subtype: Array(b[(at + 16)..<(at + 32)]),
                                          formatType: Array(b[(at + 44)..<(at + 60)]), format: Data(b[(at + 64)..<(at + 64 + size)]))
    var s: Stream
    switch parsed {
    case .video(let v)?:
      s = Stream(track: v.track)
      switch v.track.codecId {
      case "V_MPEG2", "V_MPEG1": s.video = PsVideoAssembler(codec: .mpeg12)
      case NalCodec.h264.codecId: s.video = PsVideoAssembler(codec: .h264); s.framing = .annexB(.h264)
      case NalCodec.hevc.codecId: s.video = PsVideoAssembler(codec: .hevc); s.framing = .annexB(.hevc)
      case "V_MPEG4/ISO/ASP": s.video = PsVideoAssembler(codec: .mpeg4)
      default: break
      }
    case .audio(let t, let framing)?:
      s = Stream(track: t)
      s.splitter = framing.map { AudioFrameSplitter(kind: $0) }
    case .subtitle(let t)?:
      s = Stream(track: t)
    case nil:
      return
    }
    s.track.number = c.stream
    s.track.isDefault = !streams.values.contains { $0.track.kind == s.track.kind }
    streams[c.stream] = s
  }

  // MARK: - Index

  private func readIndex(root: [UInt8], source: MediaByteSource) {
    guard let times = WtvFileSource.open("table.0.entries.time", root: root, parent: source),
          let events = WtvFileSource.open("timeline.table.0.entries.Events", root: root, parent: source),
          times.size >= 16, times.size < 64 << 20, events.size < 64 << 20,
          let t = times.read(0, Int(times.size)), let e = events.read(0, Int(events.size)) else { return }
    let tb = [UInt8](t), eb = [UInt8](e)
    func i64(_ b: [UInt8], _ i: Int) -> Int64 { Int64(Bytes.u32le(b, i)) | Int64(Bytes.u32le(b, i + 4)) << 32 }
    var framesToPosition: [(frame: Int64, position: Int64)] = []
    for k in stride(from: 0, to: eb.count - 15, by: 16) { framesToPosition.append((i64(eb, k), i64(eb, k + 8))) }
    guard !framesToPosition.isEmpty else { return }
    var j = 0
    var last: Int64 = 0
    for k in stride(from: 0, to: tb.count - 15, by: 16) {
      let time = i64(tb, k), frame = i64(tb, k + 8)
      while j < framesToPosition.count, framesToPosition[j].frame <= frame {
        last = framesToPosition[j].position
        j += 1
      }
      index.append((time, last))
    }
  }

  private func estimateDuration() -> Int64 {
    if let last = index.last, last.time > 0 { return last.time &* 100 }
    // The last timestamp in the timeline's final megabytes.
    var at = max(0, timeline.size - 4 << 20) & ~7
    var latest: Int64?
    while at + 32 <= timeline.size, let c = chunk(from: at) {
      if c.guid == Self.timestampChunk, let t = timeline.read(c.payload + 8, 8) {
        let v = Int64(bitPattern: Bytes.u64le(t, 0))
        if v != -1, let epoch { latest = max(latest ?? 0, v &- epoch) }
      }
      at = c.next
    }
    return (latest ?? 0) &* 100
  }

  // MARK: - Reading

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      guard cursor.position + 32 <= timeline.size, let c = chunk(from: cursor.position) else {
        guard flush() else { return nil }
        continue
      }
      cursor.seek(c.next)
      if c.guid == Self.timestampChunk, let t = timeline.read(c.payload + 8, 8) {
        let v = Int64(bitPattern: Bytes.u64le(t, 0))
        if v != -1, epoch == nil { epoch = v }
        // A timestamp belongs to the stream it names; -1 says the next chunk has none.
        stamps[c.stream] = .some(v == -1 ? nil : v &- (epoch ?? v))
      } else if c.guid == Self.dataChunk, let s = streams[c.stream], c.length > 32,
                let data = timeline.read(c.payload, c.length - 32) {
        let pts = stamps[c.stream].flatMap { $0 }.map { $0 &* 100 }
        stamps[c.stream] = nil
        deliver(s, data, ptsNs: pts)
      }
    }
    let p = pending[pendingHead]
    pendingHead += 1
    return p
  }

  private var flushed = false

  private func flush() -> Bool {
    guard !flushed else { return false }
    flushed = true
    for s in streams.values {
      if let unit = s.video?.flush() { video(s, unit) }
      if let splitter = s.splitter { drain(s, splitter, final: true) }
    }
    return !pending.isEmpty
  }

  private func deliver(_ s: Stream, _ data: Data, ptsNs: Int64?) {
    if let assembler = s.video {
      for unit in assembler.push(ArraySlice([UInt8](data)), pts: ptsNs, dts: nil) { video(s, unit) }
    } else if let splitter = s.splitter {
      splitter.push(data, ptsNs: ptsNs)
      drain(s, splitter, final: false)
    } else if let time = ptsNs ?? s.lastPtsNs {
      // Subtitle chunks without a time of their own continue the one before.
      s.lastPtsNs = time
      pending.append(MediaPacket(track: s.track.number, ptsNs: time, durationNs: nil, keyframe: true, data: data))
    }
  }

  private func video(_ s: Stream, _ unit: PsVideoAssembler.AccessUnit) {
    let data = Data(unit.bytes)
    var out = data
    var key: Bool
    if let framing = s.framing {
      (out, key) = framing.frame(data, opaqueKeyframe: false)
    } else {
      key = Self.isMpegKeyframe(unit.bytes, codec: s.track.codecId)
    }
    if s.awaitKeyframe {
      guard key else { return }
      s.awaitKeyframe = false
    }
    guard let pts = unit.pts, !out.isEmpty else { return }
    pending.append(MediaPacket(track: s.track.number, ptsNs: pts, durationNs: s.track.defaultDurationNs, keyframe: key, data: out,
                               dtsNs: unit.dts))
  }

  private static func isMpegKeyframe(_ b: [UInt8], codec: String) -> Bool {
    var i = 0
    while i + 5 < b.count {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
        if b[i + 3] == 0x00 { return (b[i + 5] >> 3) & 7 == 1 }
        if b[i + 3] == 0xB6 { return b[i + 4] >> 6 == 0 }
        i += 3
      } else {
        i += 1
      }
    }
    return false
  }

  private func drain(_ s: Stream, _ splitter: AudioFrameSplitter, final: Bool) {
    while let frame = splitter.next(final: final) {
      guard let pts = frame.ptsNs else { continue }
      if !s.sentFormat {
        s.sentFormat = true
        s.track.sampleRate = frame.header.sampleRate
        s.track.channels = frame.header.channels
        if s.track.codecId == "A_AAC" { s.track.codecPrivate = frame.header.config }
      }
      pending.append(MediaPacket(track: s.track.number, ptsNs: pts, durationNs: frame.header.durationNs, keyframe: true,
                                 data: frame.data))
    }
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    flushed = false
    stamps.removeAll()
    for s in streams.values {
      s.video?.reset()
      s.splitter?.reset()
      s.awaitKeyframe = s.track.kind == .video
      s.lastPtsNs = nil
    }
    guard ns > 0 else {
      cursor.seek(dataStart)
      for s in streams.values { s.awaitKeyframe = false }
      return
    }
    let target = ns / 100
    // A little before the target, so the keyframe before it is read.
    let early = max(0, target - 20_000_000)
    if let entry = index.last(where: { $0.time <= early }) {
      cursor.seek(entry.position)
      return
    }
    // Bisection on the timestamps in the timeline.
    var lo = dataStart, hi = timeline.size
    for _ in 0..<40 where hi - lo > 1 << 20 {
      let mid = ((lo + hi) / 2) & ~7
      guard let t = firstTimestamp(from: mid) else { hi = mid; continue }
      if t < early { lo = mid } else { hi = mid }
    }
    cursor.seek(lo)
  }

  /// The first timestamp (from the epoch) in the timeline at or after [at].
  private func firstTimestamp(from at: Int64) -> Int64? {
    var p = at
    var hops = 0
    while hops < 4096, let c = chunk(from: p) {
      hops += 1
      if c.guid == Self.timestampChunk, let t = timeline.read(c.payload + 8, 8) {
        let v = Int64(bitPattern: Bytes.u64le(t, 0))
        if v != -1 { return v &- (epoch ?? v) }
      }
      p = c.next
    }
    return nil
  }
}

/// Cuts a video elementary stream into access units at picture boundaries until WTV moves to Rust.
private final class PsVideoAssembler {
  struct AccessUnit {
    let bytes: [UInt8]
    let pts: Int64?
    let dts: Int64?
  }

  enum Codec { case mpeg12, mpeg4, h264, hevc }

  private let codec: Codec
  private var buffer: [UInt8] = []
  private var marks: [(offset: Int, pts: Int64, dts: Int64?)] = []
  private var auStart: Int?
  private var auPts: Int64?
  private var auDts: Int64?
  private var hasPicture = false
  private var scanFrom = 0

  init(codec: Codec) { self.codec = codec }

  func reset() {
    buffer.removeAll(keepingCapacity: true)
    marks.removeAll()
    auStart = nil
    hasPicture = false
    scanFrom = 0
  }

  func push(_ bytes: ArraySlice<UInt8>, pts: Int64?, dts: Int64?) -> [AccessUnit] {
    if let pts { marks.append((buffer.count, pts, dts)) }
    buffer += bytes
    var out: [AccessUnit] = []
    var i = max(scanFrom, 0)
    while i + 5 < buffer.count {
      guard buffer[i] == 0, buffer[i + 1] == 0, buffer[i + 2] == 1 else {
        i += 1
        continue
      }
      let code = buffer[i + 3]
      var boundary = false
      var picture = false
      switch codec {
      case .mpeg12:
        boundary = code == 0xB3 || code == 0xB8 || code == 0x00
        picture = code == 0x00
      case .mpeg4:
        boundary = code == 0xB0 || code == 0xB5 || code == 0xB3 || code == 0xB6 || code <= 0x2F
        picture = code == 0xB6
      case .h264:
        let type = code & 0x1F
        if [6, 7, 8, 9].contains(type) { boundary = true }
        if type == 1 || type == 2 || type == 5 {
          picture = true
          boundary = buffer[i + 4] & 0x80 != 0
        }
      case .hevc:
        let type = (code >> 1) & 0x3F
        if (code & 1) << 5 | buffer[i + 4] >> 3 != 0 { break }
        if (32...35).contains(type) || type == 39 { boundary = true }
        if type <= 31 {
          picture = true
          boundary = buffer[i + 5] & 0x80 != 0
        }
      }
      if boundary, hasPicture, let s = auStart {
        let cut = (codec == .h264 || codec == .hevc) && i > s && buffer[i - 1] == 0 ? i - 1 : i
        out.append(AccessUnit(bytes: Array(buffer[s..<cut]), pts: auPts, dts: auDts))
        startUnit(at: cut)
      } else if auStart == nil {
        startUnit(at: i)
      }
      if picture { hasPicture = true }
      i += 3
    }
    scanFrom = i
    if let s = auStart, s > 1 << 16 {
      buffer.removeFirst(s)
      scanFrom -= s
      marks = marks.map { ($0.offset - s, $0.pts, $0.dts) }
      auStart = 0
    }
    return out
  }

  private func startUnit(at offset: Int) {
    auStart = offset
    hasPicture = false
    auPts = nil
    auDts = nil
    while let first = marks.first, first.offset <= offset + 3 {
      auPts = first.pts
      auDts = first.dts
      marks.removeFirst()
    }
  }

  func flush() -> AccessUnit? {
    guard let s = auStart, hasPicture, s < buffer.count else { return nil }
    let unit = AccessUnit(bytes: Array(buffer[s...]), pts: auPts, dts: auDts)
    reset()
    return unit
  }
}
