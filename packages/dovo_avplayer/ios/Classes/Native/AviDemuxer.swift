// OWNER: NAT-07
//
// Dovo's own AVI reader (docs/v1.2/player/NATIVE_ENGINE.md, step 5a): RIFF AVI with the OpenDML
// extensions for files past 1 GB.
//
// - Header: `avih`, then one `strl` per stream with `strh` (type, scale / rate, start, sample size),
//   `strf` (BITMAPINFOHEADER or WAVEFORMATEX(TENSIBLE) with codec extra data), `strn` and the
//   OpenDML super index `indx`.
// - Data: `movi` chunks (`##dc`, `##db`, `##wb`), `rec ` lists, and further `RIFF AVIX` segments.
// - Times: video frames count on by scale / rate. H.264 and HEVC are stored in decode order, so
//   their presentation times come back from the picture order counts in the slice headers
//   (PictureOrderCounter, PresentationReorder; a sequence's leading pictures wait for its first
//   trailing picture). HDR SEI messages and Dolby Vision RPUs in the first frames fill the track's
//   colour (VideoStreamSignals). Audio
//   counts chunks (variable bitrate) or bytes over the sample size (constant bitrate); MP3, AC-3 and
//   DTS chunks need not hold whole frames, so they go through the frame splitter.
// - Video: Annex B H.264 / HEVC becomes length-prefixed with an avcC / hvcC built from the stream's
//   parameter sets; `avc1` with an avcC in its extra data passes through.
// - Seeking: the OpenDML standard indexes, else `idx1`, else one walk over the chunk headers, all
//   loaded on the first seek; each stream's chunk count and byte count at the keyframe give its
//   clock back. H.264 / HEVC order counts are rebuilt from the last IDR before the keyframe (slice
//   headers only), so a non-IDR keyframe gets the times continuous play gives it.
//
// Nothing is logged (rule 30).

import Foundation

final class AviDemuxer: MediaReader {
  let container = MediaContainer.avi
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private final class Stream {
    let index: Int
    var track = MediaTrack()
    var isVideo = false
    var scale: Int64 = 1
    var rate: Int64 = 1
    var start: Int64 = 0
    var sampleSize: Int64 = 0
    var length: Int64 = 0
    var video: RiffVideo?
    var counter: PictureOrderCounter?
    var reorder: PresentationReorder?
    /// Frames waiting for their display index, in decode order.
    var held: [(data: Data, keyframe: Bool)] = []
    var signals: VideoStreamSignals?
    var splitter: AudioFrameSplitter?
    var superIndex: [Int64] = []
    // The clock: chunks and bytes read so far.
    var chunks: Int64 = 0
    var bytes: Int64 = 0
    // The seek index: chunk header offsets and sizes (top bit: not a keyframe).
    var offsets: [Int64] = []
    var sizes: [UInt32] = []

    init(index: Int) { self.index = index }

    func ns(units: Int64) -> Int64 {
      rate > 0 ? Bytes.ns((Double(start + units) * Double(scale) / Double(rate) * 1_000_000_000).rounded()) : 0
    }

    func reset() {
      counter?.forget()
      reorder?.reset()
      held.removeAll(keepingCapacity: true)
      splitter?.reset()
    }
  }

  private let cursor: SourceCursor
  private var streams: [Stream] = []
  /// Where the first `movi` list's data starts (its "movi" fourcc) and ends.
  private var moviStart: Int64 = 0
  private var moviEnd: Int64 = 0
  private var idx1: (offset: Int64, size: Int64)?
  private var indexLoaded = false
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  private var flushed = false

  init?(source: MediaByteSource) {
    cursor = SourceCursor(source)
    guard let riff = cursor.read(12), riff.starts(with: Array("RIFF".utf8)),
          String(bytes: riff[(riff.startIndex + 8)..<(riff.startIndex + 12)], encoding: .ascii) == "AVI " else { return nil }
    let riffEnd = min(Int64(Bytes.u32le(riff, 4)) + 8, cursor.size)
    var totalFrames: Int64 = 0
    var microsPerFrame: Int64 = 0
    // Top-level chunks of the first RIFF.
    while cursor.position + 8 <= riffEnd, let (id, size) = chunkHeader() {
      let dataStart = cursor.position
      if id == "LIST", let type = cursor.read(4).flatMap({ String(bytes: $0, encoding: .ascii) }) {
        switch type {
        case "hdrl": readHeaderList(end: dataStart + size, totalFrames: &totalFrames, microsPerFrame: &microsPerFrame)
        case "movi":
          moviStart = dataStart
          moviEnd = dataStart + size
        default: break
        }
      } else if id == "idx1" {
        idx1 = (dataStart, size)
      }
      cursor.seek(dataStart + size + (size & 1))
    }
    guard moviStart > 0 else { return nil }
    findParameterSets()
    tracks = streams.map(\.track).filter { $0.kind != .other }
    guard !tracks.isEmpty else { return nil }
    for s in streams where s.track.kind != .other {
      durationNs = max(durationNs, s.ns(units: s.length) - s.ns(units: 0))
    }
    if let video = streams.first(where: \.isVideo), totalFrames > video.length {
      durationNs = max(durationNs, video.ns(units: totalFrames) - video.ns(units: 0))
    }
    if durationNs == 0, microsPerFrame > 0 { durationNs = totalFrames * microsPerFrame * 1000 }
    cursor.seek(moviStart + 4)
  }

  // MARK: - Header

  /// The next chunk's fourcc and size (the cursor moves past the header).
  private func chunkHeader() -> (String, Int64)? {
    guard let h = cursor.read(8) else { return nil }
    return (String(bytes: h.prefix(4), encoding: .ascii) ?? "", Int64(Bytes.u32le(h, 4)))
  }

  private func readHeaderList(end: Int64, totalFrames: inout Int64, microsPerFrame: inout Int64) {
    while cursor.position + 8 <= end, let (id, size) = chunkHeader() {
      let dataStart = cursor.position
      if id == "avih", let d = cursor.read(Int(min(size, 56))), d.count >= 20 {
        microsPerFrame = Int64(Bytes.u32le(d, 0))
        totalFrames = Int64(Bytes.u32le(d, 16))
      } else if id == "LIST", let type = cursor.read(4).flatMap({ String(bytes: $0, encoding: .ascii) }) {
        if type == "strl" {
          readStreamList(end: dataStart + size)
        } else if type == "odml", let (dmlh, _) = chunkHeader(), dmlh == "dmlh", let total = cursor.u32le() {
          totalFrames = max(totalFrames, Int64(total))
        }
      }
      cursor.seek(dataStart + size + (size & 1))
    }
  }

  private func readStreamList(end: Int64) {
    let s = Stream(index: streams.count)
    streams.append(s)
    var type = ""
    while cursor.position + 8 <= end, let (id, size) = chunkHeader() {
      let dataStart = cursor.position
      guard let d = cursor.read(Int(min(size, 1 << 20))) else { break }
      switch id {
      case "strh" where d.count >= 48:
        type = String(bytes: d.prefix(4), encoding: .ascii) ?? ""
        s.scale = Int64(max(Bytes.u32le(d, 20), 1))
        s.rate = Int64(Bytes.u32le(d, 24))
        s.start = Int64(Bytes.u32le(d, 28))
        s.length = Int64(Bytes.u32le(d, 32))
        s.sampleSize = Int64(Bytes.u32le(d, 44))
      case "strf" where type == "vids":
        guard var video = RiffFormats.video(d) else { break }
        if s.rate > 0 { video.track.defaultDurationNs = Bytes.ns(Double(s.scale) / Double(s.rate) * 1_000_000_000) }
        s.isVideo = true
        s.video = video
        s.track = video.track
      case "strf" where type == "auds":
        guard let (track, framing) = RiffFormats.audio(d) else { break }
        s.track = track
        s.splitter = framing.map { AudioFrameSplitter(kind: $0) }
        // Byte-counted streams time each chunk by its first byte: frames inside it by their place.
        if s.sampleSize > 0, s.rate > 0 { s.splitter?.byteRate = Double(s.sampleSize) * Double(s.rate) / Double(s.scale) }
      case "strn":
        let name = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
        if !name.isEmpty { s.track.name = name }
      case "indx" where d.count >= 24 && d[d.startIndex + 3] == 0:
        let entries = Int(Bytes.u32le(d, 4))
        for e in 0..<entries where 24 + e * 16 + 16 <= d.count {
          s.superIndex.append(Bytes.i64le(d, 24 + e * 16))
        }
      default: break
      }
      cursor.seek(dataStart + size + (size & 1))
    }
    s.track.number = s.index
    if s.track.kind == .video, streams.contains(where: { $0.isVideo && $0 !== s }) { s.track.isDefault = false }
    if s.track.kind == .audio, streams.contains(where: { $0.track.kind == .audio && $0 !== s }) { s.track.isDefault = false }
  }

  /// Annex B video without parameter sets in its header: the first frames carry them. The first
  /// keyframe's SEI messages and Dolby Vision units are read too.
  private func findParameterSets() {
    for s in streams where s.video?.framing.codec != nil { s.signals = VideoStreamSignals() }
    func waiting(_ s: Stream) -> Bool {
      if s.video?.needsSniff == true { return true }
      guard case .annexB? = s.video?.framing else { return false }
      return !(s.video?.params?.isComplete ?? true)
    }
    func scanning(_ s: Stream) -> Bool { s.signals.map { !$0.sawKeyframe } ?? false }
    var chunks = 0
    cursor.seek(moviStart + 4)
    while streams.contains(where: { waiting($0) || scanning($0) }), chunks < 400, let chunk = nextChunk() {
      chunks += 1
      guard let s = chunk.stream, waiting(s) || scanning(s), chunk.size > 0,
            let data = cursor.source.read(chunk.dataOffset, chunk.size) else { continue }
      // A tag the reader doesn't know: the first frame tells the codec (an H.264 / HEVC one is then
      // scanned like the others).
      if s.video?.needsSniff == true {
        s.video = s.video?.redetected(from: data)
        if s.signals == nil, s.video?.framing.codec != nil { s.signals = VideoStreamSignals() }
      }
      guard let framing = s.video?.framing else { continue }
      data.withUnsafeBytes { bytes in
        guard let (codec, units) = framing.units(bytes) else { return }
        if waiting(s) { _ = s.video?.params?.collect(bytes, units) }
        s.signals?.scan(bytes, units, codec: codec, keyframe: VideoFrames.isKeyframe(bytes, units, codec: codec))
      }
    }
    for s in streams {
      guard var video = s.video else { continue }
      video.finish()
      video.track.number = s.index
      video.track.isDefault = s.track.isDefault
      video.track.name = s.track.name
      s.signals?.apply(to: &video.track)
      s.signals = nil
      s.video = video
      s.track = video.track
      if let codec = video.framing.codec {
        s.counter = PictureOrderCounter(codec: codec, record: video.track.codecPrivate)
        s.reorder = PresentationReorder(codec: codec)
      }
    }
  }

  // MARK: - Chunks

  private struct Chunk {
    let stream: Stream?
    let headerOffset: Int64
    let dataOffset: Int64
    let size: Int
    /// Found by searching past damage: the chunks between were lost.
    var resynced = false
  }

  /// Whether a chunk id can be one: four printable characters (damage reads as zeros or noise), or
  /// a stream number with a zeroed type (some capture tools write `00\0\0` for every frame).
  private static func plausible(_ id: [UInt8]) -> Bool {
    guard id.count == 4 else { return false }
    if digit(id[0]) != nil, digit(id[1]) != nil, id[2] == 0, id[3] == 0 { return true }
    return id.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
  }

  /// The next media chunk header at or after [from] whose size fits the file and whose following
  /// chunk header is plausible too (or the file ends there), or nil: where reading picks up after
  /// damage, as the reference reader does, instead of ending the file.
  private func resync(from: Int64) -> Int64? {
    let block = 1 << 16
    var at = from
    while at + 8 <= cursor.size {
      guard let data = cursor.source.read(at, Int(min(Int64(block + 7), cursor.size - at))) else { return nil }
      let b = [UInt8](data)
      var i = 0
      while i + 8 <= b.count {
        if let tens = Self.digit(b[i]), let ones = Self.digit(b[i + 1]), tens * 10 + ones < streams.count,
           (0x61...0x7A).contains(b[i + 2]) && (0x61...0x7A).contains(b[i + 3]) || b[i + 2] == 0 && b[i + 3] == 0 {
          let size = Int64(Bytes.u32le(b, i + 4))
          let start = at + Int64(i)
          let next = start + 8 + size + (size & 1)
          if size < 64 << 20, next <= cursor.size {
            if next + 8 > cursor.size { return start }
            if let h = cursor.source.read(next, 4), Self.plausible([UInt8](h)) { return start }
          }
        }
        i += 1
      }
      at += Int64(block)
    }
    return nil
  }

  /// The next data chunk from the cursor (lists entered, everything else skipped past); nil at the end.
  private func nextChunk() -> Chunk? {
    var resynced = false
    while cursor.position + 8 <= cursor.size {
      let header = cursor.position
      guard let (id, size) = chunkHeader() else { return nil }
      let dataStart = cursor.position
      // A header that can't be one, or a size past the end: damage. Reading goes on at the next
      // chunk that looks whole.
      if !Self.plausible(Array(id.utf8)) || (dataStart + size > cursor.size && id != "LIST" && id != "RIFF") {
        guard let next = resync(from: header + 1) else { return nil }
        cursor.seek(next)
        resynced = true
        continue
      }
      if id == "LIST" || id == "RIFF" {
        // Enter `movi`, `rec ` and `AVIX` segments; skip the others.
        let type = cursor.read(4).flatMap { String(bytes: $0, encoding: .ascii) } ?? ""
        if ["movi", "rec ", "AVIX"].contains(type) { continue }
        cursor.seek(dataStart + size + (size & 1))
        continue
      }
      cursor.seek(dataStart + size + (size & 1))
      guard size < 64 << 20 else { continue } // no media chunk is this large: damage
      let bytes = Array(id.utf8)
      guard bytes.count == 4, let tens = Self.digit(bytes[0]), let ones = Self.digit(bytes[1]) else { continue }
      let index = tens * 10 + ones
      guard index < streams.count, !id.hasPrefix("ix") else { continue }
      return Chunk(stream: streams[index], headerOffset: header, dataOffset: dataStart, size: Int(size), resynced: resynced)
    }
    return nil
  }

  private static func digit(_ c: UInt8) -> Int? { c >= 48 && c <= 57 ? Int(c - 48) : nil }

  // MARK: - Reading

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      guard let chunk = nextChunk() else {
        guard !flushed else { return nil }
        flushed = true
        for s in streams {
          drain(s, final: true)
          if let indexes = s.reorder?.flush() { release(s, indexes) }
        }
        if pending.isEmpty { return nil }
        break
      }
      guard let s = chunk.stream, s.track.kind != .other else { continue }
      if chunk.resynced { recount(at: chunk.headerOffset) }
      let units = s.isVideo ? s.chunks : (s.sampleSize > 0 ? s.bytes / s.sampleSize : s.chunks)
      s.chunks += 1
      s.bytes += Int64(chunk.size)
      guard chunk.size > 0, let data = cursor.source.read(chunk.dataOffset, chunk.size) else { continue }
      if s.isVideo {
        video(s, data, decodeIndex: units)
      } else {
        audio(s, data, ptsNs: s.ns(units: units) - s.ns(units: 0))
      }
    }
    let p = pending[pendingHead]
    pendingHead += 1
    return p
  }

  private func video(_ s: Stream, _ data: Data, decodeIndex: Int64) {
    guard let framing = s.video?.framing else { return }
    let (out, keyframe) = framing.frame(data, opaqueKeyframe: indexKeyframe(s, decodeIndex) ?? (decodeIndex == 0))
    guard !out.isEmpty else { return }
    guard s.reorder != nil else {
      pending.append(MediaPacket(track: s.index, ptsNs: s.ns(units: decodeIndex) - s.ns(units: 0),
                                 durationNs: s.track.defaultDurationNs, keyframe: keyframe, data: out))
      return
    }
    // The order counts come from the rewritten (length-prefixed) frame.
    let picture = out.withUnsafeBytes { s.counter?.picture($0, AnnexB.lengthPrefixedUnits($0, lengthSize: framing.lengthSize)) }
    s.held.append((out, keyframe))
    if let indexes = s.reorder?.push(picture, decodeIndex: decodeIndex) { release(s, indexes) }
  }

  /// Hands out the oldest held frames of [s] at [indexes].
  private func release(_ s: Stream, _ indexes: [Int64]) {
    guard !indexes.isEmpty else { return }
    for (frame, display) in zip(s.held, indexes) {
      pending.append(MediaPacket(track: s.index, ptsNs: s.ns(units: display) - s.ns(units: 0),
                                 durationNs: s.track.defaultDurationNs, keyframe: frame.keyframe, data: frame.data))
    }
    s.held.removeFirst(min(indexes.count, s.held.count))
  }

  private func indexKeyframe(_ s: Stream, _ chunk: Int64) -> Bool? {
    guard indexLoaded, chunk < s.sizes.count else { return nil }
    return s.sizes[Int(chunk)] & 0x8000_0000 == 0
  }

  private func audio(_ s: Stream, _ data: Data, ptsNs: Int64) {
    guard let splitter = s.splitter else {
      pending.append(MediaPacket(track: s.index, ptsNs: ptsNs, durationNs: nil, keyframe: true, data: data))
      return
    }
    splitter.push(data, ptsNs: ptsNs)
    drain(s, final: false)
  }

  private func drain(_ s: Stream, final: Bool) {
    guard let splitter = s.splitter else { return }
    while let frame = splitter.next(final: final) {
      guard let pts = frame.ptsNs else { continue }
      pending.append(MediaPacket(track: s.index, ptsNs: pts, durationNs: frame.header.durationNs, keyframe: true,
                                 data: frame.data))
    }
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    flushed = false
    for s in streams { s.reset() }
    if !indexLoaded { loadIndex() }
    let anchor = streams.first { $0.index == videoTrack } ?? streams.first { $0.isVideo }
      ?? streams.first { $0.track.kind == .audio }
    guard ns > 0, let anchor, !anchor.offsets.isEmpty else { return restart() }
    // The anchor stream's last keyframe at or before the target.
    var chosen = 0
    var bytes: Int64 = 0
    var bytesAtChosen: Int64 = 0
    for k in 0..<anchor.offsets.count {
      let units = anchor.isVideo || anchor.sampleSize == 0 ? Int64(k) : bytes / anchor.sampleSize
      if anchor.ns(units: units) - anchor.ns(units: 0) > ns { break }
      if anchor.sizes[k] & 0x8000_0000 == 0 {
        chosen = k
        bytesAtChosen = bytes
      }
      bytes += Int64(anchor.sizes[k] & 0x7FFF_FFFF)
    }
    let offset = anchor.offsets[chosen]
    if anchor.reorder != nil { primeOrder(anchor, upTo: chosen) }
    // Every stream's clock at that offset.
    for s in streams {
      if s === anchor {
        s.chunks = Int64(chosen)
        s.bytes = bytesAtChosen
        continue
      }
      let count = Self.countBefore(offset, s.offsets)
      s.chunks = Int64(count)
      s.bytes = s.sizes.prefix(count).reduce(Int64(0)) { $0 + Int64($1 & 0x7FFF_FFFF) }
    }
    cursor.seek(offset)
  }

  /// Rebuilds [s]'s order counts as continuous play has them at frame [target]: from the last IDR
  /// (or the first frame) before it, the slice headers of the frames in between are fed through.
  private func primeOrder(_ s: Stream, upTo target: Int) {
    guard let framing = s.video?.framing, let codec = framing.codec else { return }
    var start: Int?
    for k in stride(from: target, through: max(0, target - 3000), by: -1) where s.sizes[k] & 0x8000_0000 == 0 {
      if k == 0 || isRestart(s, k, framing: framing, codec: codec) {
        start = k
        break
      }
    }
    guard let start, start < target else { return }
    for k in start..<target {
      let size = Int(s.sizes[k] & 0x7FFF_FFFF)
      guard size > 0 else { continue }
      var picture: PictureOrderCounter.Picture?
      for limit in [4096, 1 << 20] {
        guard let head = cursor.source.read(s.offsets[k] + 8, min(size, limit)) else { break }
        picture = head.withUnsafeBytes { bytes in framing.units(bytes).flatMap { s.counter?.picture(bytes, $0.1) } }
        if picture != nil || size <= limit { break }
      }
      s.reorder?.prime(picture, decodeIndex: Int64(k))
    }
  }

  /// Whether frame [k] of [s] restarts the order counts (H.264 IDR; HEVC IDR or BLA).
  private func isRestart(_ s: Stream, _ k: Int, framing: NalFraming, codec: NalCodec) -> Bool {
    let size = Int(s.sizes[k] & 0x7FFF_FFFF)
    guard size > 0, let head = cursor.source.read(s.offsets[k] + 8, min(size, 4096)) else { return false }
    return head.withUnsafeBytes { bytes in
      guard let (_, units) = framing.units(bytes) else { return false }
      for u in units {
        let type = codec.type(bytes[u.lowerBound])
        switch codec {
        case .h264:
          if type == 5 { return true }
          if type == 1 { return false }
        case .hevc:
          if (16...20).contains(type) { return true }
          if type < 32 { return false }
        }
      }
      return false
    }
  }

  private func restart() {
    for s in streams {
      s.chunks = 0
      s.bytes = 0
    }
    cursor.seek(moviStart + 4)
  }

  /// After chunks were lost to damage: every stream's clock at [offset] from the index, so the
  /// pictures and sound after the damage keep their times.
  private func recount(at offset: Int64) {
    if !indexLoaded {
      let saved = cursor.position
      loadIndex()
      cursor.seek(saved)
    }
    for s in streams where !s.offsets.isEmpty {
      let count = Self.countBefore(offset, s.offsets)
      // The index must know this chunk's neighbourhood; a stream it says nothing about keeps counting.
      guard count > 0 || offset <= s.offsets[0] else { continue }
      s.chunks = Int64(count)
      s.bytes = s.sizes.prefix(count).reduce(Int64(0)) { $0 + Int64($1 & 0x7FFF_FFFF) }
    }
  }

  /// How many of the sorted [offsets] lie before [offset].
  private static func countBefore(_ offset: Int64, _ offsets: [Int64]) -> Int {
    var lo = 0, hi = offsets.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if offsets[mid] < offset { lo = mid + 1 } else { hi = mid }
    }
    return lo
  }

  /// The chunk index: OpenDML standard indexes, else idx1, else a walk over the chunk headers.
  private func loadIndex() {
    indexLoaded = true
    if streams.contains(where: { !$0.superIndex.isEmpty }) {
      for s in streams { readStandardIndexes(s) }
    } else if let idx1 {
      readIdx1(idx1)
    }
    if streams.allSatisfy({ $0.offsets.isEmpty }) { scanChunks() }
  }

  private func readStandardIndexes(_ s: Stream) {
    for at in s.superIndex {
      guard let head = cursor.source.read(at, 32), head.count == 32,
            String(bytes: head.prefix(2), encoding: .ascii) == "ix" else { continue }
      let longs = Int(Bytes.u16le(head, 8))
      let entries = Int(Bytes.u32le(head, 12))
      let base = Bytes.i64le(head, 20)
      guard longs == 2, entries > 0, let body = cursor.source.read(at + 32, entries * 8) else { continue }
      s.offsets.reserveCapacity(s.offsets.count + entries)
      for e in 0..<entries {
        s.offsets.append(base + Int64(Bytes.u32le(body, e * 8)) - 8)
        s.sizes.append(Bytes.u32le(body, e * 8 + 4))
      }
    }
  }

  private func readIdx1(_ idx1: (offset: Int64, size: Int64)) {
    let count = Int(idx1.size / 16)
    guard count > 0, let body = cursor.source.read(idx1.offset, count * 16) else { return }
    // Offsets count from the "movi" fourcc, or (some muxers) from the file start.
    let firstOffset = Int64(Bytes.u32le(body, 8))
    let firstId = body.prefix(4)
    let relative = cursor.source.read(moviStart + firstOffset, 4) == firstId
    let base = relative ? moviStart : 0
    for e in 0..<count {
      let entry = e * 16
      let id = Array(body[(body.startIndex + entry)..<(body.startIndex + entry + 2)])
      guard let tens = Self.digit(id[0]), let ones = Self.digit(id[1]), tens * 10 + ones < streams.count else { continue }
      let s = streams[tens * 10 + ones]
      let key = Bytes.u32le(body, entry + 4) & 0x10 != 0
      s.offsets.append(base + Int64(Bytes.u32le(body, entry + 8)))
      s.sizes.append(Bytes.u32le(body, entry + 12) & 0x7FFF_FFFF | (key ? 0 : 0x8000_0000))
    }
  }

  /// No index: one walk over the chunk headers (keyframes found from the bitstream where it can tell).
  private func scanChunks() {
    let saved = cursor.position
    cursor.seek(moviStart + 4)
    while let chunk = nextChunk() {
      guard let s = chunk.stream else { continue }
      var key = true
      if s.isVideo, let head = cursor.source.read(chunk.dataOffset, min(chunk.size, 4096)) {
        key = s.video?.framing.isKeyframe(head) ?? s.offsets.isEmpty
      }
      s.offsets.append(chunk.headerOffset)
      s.sizes.append(UInt32(truncatingIfNeeded: chunk.size) & 0x7FFF_FFFF | (key ? 0 : 0x8000_0000))
    }
    cursor.seek(saved)
  }
}

/// The keyframes of the `idx1` / OpenDML index, for the AirPlay packager's VOD playlists. Only for
/// video whose chunks come in presentation order: with B-frames packed in decode order the index
/// times aren't the pictures' times, and the packager scans instead.
extension AviDemuxer: MediaKeyframeIndex {
  func keyframeTimesNs(track: Int) -> [Int64] {
    if !indexLoaded { loadIndex() }
    guard let s = streams.first(where: { $0.index == track && $0.isVideo }), s.reorder == nil, !s.sizes.isEmpty else { return [] }
    var out: [Int64] = []
    for k in 0..<s.sizes.count where s.sizes[k] & 0x8000_0000 == 0 {
      out.append(s.ns(units: Int64(k)) - s.ns(units: 0))
    }
    return out
  }
}
