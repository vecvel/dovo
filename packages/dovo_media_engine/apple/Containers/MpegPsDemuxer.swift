// OWNER: NAT-08
//
// Dovo's own MPEG program stream reader (docs/v1.2/player/NATIVE_ENGINE.md, step 5): `.mpg` /
// `.mpeg` files (ISO/IEC 11172-1 system streams and ISO/IEC 13818-1 program streams) and DVD
// `.vob` files.
//
// - Packs: MPEG-1 and MPEG-2 pack headers, system headers, the program stream map (its stream
//   types decide what video and audio streams carry), padding and private stream 2 skipped;
//   damaged bytes are skipped up to the next start code.
// - Video (0xE0…0xEF): MPEG-1/2, MPEG-4 Part 2, H.264 or HEVC, told by the stream map or by the
//   first frame (VideoCodecSniffer). PES packets in a program stream don't line up with pictures,
//   so the elementary stream is cut into access units at picture boundaries, each taking the time
//   of the PES it starts in (ISO/IEC 13818-1 §2.4.3.7); missing times count on by the frame rate.
//   H.264 / HEVC become length-prefixed with an avcC / hvcC; MPEG-1/2 keep their sequence header
//   as the codec private data, MPEG-4 Part 2 its object layer headers.
// - Audio (0xC0…0xDF): MPEG audio, or ADTS / LATM AAC when the stream map says so.
// - DVD private stream 1 (0xBD) sub-streams: AC-3 / E-AC-3 (0x80…0x87, 0xC0…0xCF), DTS
//   (0x88…0x8F, 0x98…0x9F), LPCM (0xA0…0xA7; 20- and 24-bit sample groups unpacked to big-endian
//   24-bit) and subpictures (0x20…0x3F, gathered into whole units as `S_VOBSUB`).
// - Seeking: a bisection on the video stream's times, then a forward scan for the last pack that
//   starts a keyframe at or before the target. Duration: the last time near the end minus the first.
//
// - Clock jumps (VOB files of several cells) are stitched while reading in order.
// - DVD subpicture colours: the disc's palette from the title set's IFO file next to a VOB.
//
// Nothing is logged (rule 30).

import Foundation

final class MpegPsDemuxer: MediaReader {
  let container = MediaContainer.mpegPs
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private enum VideoCodec { case mpeg12, mpeg4, h264, hevc }

  private enum Kind {
    case video(VideoCodec)
    case framed(AudioFrameKind)
    case latm
    case lpcm
    case subpicture
  }

  private final class Stream {
    let key: Int
    let kind: Kind
    var track = MediaTrack()
    var splitter: AudioFrameSplitter?
    var latm: LatmFramer?
    var assembler: PsVideoAssembler?
    var params: VideoParameterSets?
    var seen = false
    var probeTimes: [Int64] = []
    var lastDtsNs: Int64?
    var sawB = false
    // LPCM: the sample-group remainder of the last packet and the format.
    var carry: [UInt8] = []
    var lpcmBits = 16
    // Subpictures: the unit being gathered.
    var spu: [UInt8] = []
    var spuPts: Int64?

    init(key: Int, kind: Kind) {
      self.key = key
      self.kind = kind
      track.number = key
      switch kind {
      case .video(let codec):
        track.kind = .video
        let codecs: [VideoCodec: PsVideoAssembler.Codec] = [.mpeg12: .mpeg12, .mpeg4: .mpeg4, .h264: .h264, .hevc: .hevc]
        assembler = PsVideoAssembler(codec: codecs[codec] ?? .mpeg12)
        if codec == .h264 { params = VideoParameterSets(codec: .h264) }
        if codec == .hevc { params = VideoParameterSets(codec: .hevc) }
      case .framed(let k):
        track.kind = .audio
        splitter = AudioFrameSplitter(kind: k)
      case .latm:
        track.kind = .audio
        latm = LatmFramer()
      case .lpcm:
        track.kind = .audio
        track.codecId = "A_PCM/INT/BIG"
      case .subpicture:
        track.kind = .subtitle
        track.codecId = "S_VOBSUB"
        track.isDefault = false
      }
    }

    func reset() {
      splitter?.reset()
      latm?.reset()
      assembler?.reset()
      lastDtsNs = nil
      carry.removeAll()
      spu.removeAll()
      spuPts = nil
    }

    var ready: Bool {
      switch kind {
      case .video: return track.width > 0 && probeTimes.count >= 2
      default: return seen
      }
    }
  }

  private let cursor: SourceCursor
  private var start: Int64 = 0
  private var streams: [Int: Stream] = [:]
  private var mapTypes: [Int: Int] = [:]
  private var base: Int64 = 0
  private var probing = true
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  private var flushed = false
  private static let ptsMask: Int64 = (1 << 33) - 1

  init?(source: MediaByteSource) {
    cursor = SourceCursor(source)
    guard let head = source.read(0, Int(min(source.size, 64 * 1024))) else { return nil }
    let b = [UInt8](head)
    guard let first = (0..<max(0, b.count - 4)).first(where: { b[$0] == 0 && b[$0 + 1] == 0 && b[$0 + 2] == 1 && b[$0 + 3] == 0xBA })
    else { return nil }
    start = Int64(first)
    cursor.seek(start)
    probe()
    guard !tracks.isEmpty else { return nil }
    probing = false
    readDuration()
    rewind(to: start)
  }

  // MARK: - Units

  private enum Unit {
    case pack(Int64)
    case pes(id: Int, bytes: [UInt8])
  }

  /// The next pack header or PES packet (everything else is skipped); nil at the end.
  private func nextUnit() -> Unit? {
    while true {
      guard let head = cursor.peek(6).map({ [UInt8]($0) }) else { return nil }
      guard head[0] == 0, head[1] == 0, head[2] == 1 else {
        guard resync() else { return nil }
        continue
      }
      let id = Int(head[3])
      switch id {
      case 0xBA:
        let offset = cursor.position
        guard let h = cursor.peek(14).map({ [UInt8]($0) }) else { return nil }
        if h[4] & 0xC0 == 0x40 {
          cursor.skip(14 + Int64(h[13] & 7))
          lastPackClock = Int64(h[4] & 0x38) << 27 | Int64(h[4] & 0x03) << 28 | Int64(h[5]) << 20
            | Int64(h[6] & 0xF8) << 12 | Int64(h[6] & 0x03) << 13 | Int64(h[7]) << 5 | Int64(h[8] >> 3)
        } else if h[4] & 0xF0 == 0x20 {
          cursor.skip(12)
          lastPackClock = Self.timestamp(h, 4)
        } else {
          cursor.skip(4)
          continue
        }
        return .pack(offset)
      case 0xB9:
        cursor.skip(4)
      case 0xBD, 0xC0...0xEF:
        let length = Int(head[4]) << 8 | Int(head[5])
        guard length > 0, let data = cursor.read(6 + length) else {
          cursor.skip(6)
          continue
        }
        return .pes(id: id, bytes: [UInt8](data))
      case 0xBB...0xFF:
        let length = Int(head[4]) << 8 | Int(head[5])
        if id == 0xBC, let map = cursor.peek(6 + length) { readStreamMap([UInt8](map)) }
        cursor.skip(6 + Int64(length))
      default:
        cursor.skip(3)
      }
    }
  }

  /// Moves past damage to the next system start code (0x000001B9…FF).
  private func resync() -> Bool {
    var from = cursor.position + 1
    while from + 4 < cursor.size {
      let count = Int(min(Int64(256 * 1024), cursor.size - from))
      guard count > 4, let data = cursor.source.read(from, count) else { return false }
      let found: Int? = data.withUnsafeBytes { b in
        for i in 0..<(count - 3) where b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && b[i + 3] >= 0xB9 { return i }
        return nil
      }
      if let found {
        cursor.seek(from + Int64(found))
        return true
      }
      from += Int64(count - 3)
    }
    return false
  }

  /// program_stream_map(): elementary stream id → stream_type.
  private func readStreamMap(_ b: [UInt8]) {
    guard b.count >= 16 else { return }
    let infoLength = Int(b[8]) << 8 | Int(b[9])
    var i = 10 + infoLength
    guard i + 2 <= b.count else { return }
    let mapLength = Int(b[i]) << 8 | Int(b[i + 1])
    i += 2
    let end = min(i + mapLength, b.count)
    while i + 4 <= end {
      let type = Int(b[i]), id = Int(b[i + 1])
      let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
      mapTypes[id] = type
      i += 4 + length
    }
  }

  /// The payload offset, PTS and DTS of a PES packet (MPEG-2 or MPEG-1 syntax).
  private static func pesHeader(_ d: [UInt8]) -> (start: Int, pts: Int64?, dts: Int64?)? {
    guard d.count >= 9 else { return nil }
    if d[6] & 0xC0 == 0x80 {
      let start = 9 + Int(d[8])
      guard start <= d.count else { return nil }
      let flags = d[7]
      let pts = flags & 0x80 != 0 && d.count >= 14 ? timestamp(d, 9) : nil
      let dts = flags & 0x40 != 0 && d.count >= 19 ? timestamp(d, 14) : nil
      return (start, pts, dts)
    }
    var i = 6
    while i < d.count, d[i] == 0xFF, i < 6 + 16 { i += 1 }
    guard i < d.count else { return nil }
    if d[i] & 0xC0 == 0x40 { i += 2 }
    guard i < d.count else { return nil }
    var pts: Int64?, dts: Int64?
    if d[i] & 0xF0 == 0x20, i + 5 <= d.count {
      pts = timestamp(d, i)
      i += 5
    } else if d[i] & 0xF0 == 0x30, i + 10 <= d.count {
      pts = timestamp(d, i)
      dts = timestamp(d, i + 5)
      i += 10
    } else if d[i] == 0x0F {
      i += 1
    }
    return (i, pts, dts)
  }

  private static func timestamp(_ b: [UInt8], _ i: Int) -> Int64 {
    Int64((b[i] >> 1) & 7) << 30 | Int64(b[i + 1]) << 22 | Int64(b[i + 2] >> 1) << 15 | Int64(b[i + 3]) << 7
      | Int64(b[i + 4] >> 1)
  }

  private static func signedDelta(_ raw: Int64, _ reference: Int64) -> Int64 {
    let d = (raw - reference) & ptsMask
    return d >= (1 << 32) ? d - (1 << 33) : d
  }

  private func ns(_ raw: Int64) -> Int64 { Self.signedDelta(raw + clockOffset, base) * 100_000 / 9 }

  // Discontinuities: DVD files made of several cells restart or jump their clocks; while reading
  // in order, a jump in the pack clock shifts every later time so playback stays continuous.
  private var lastPackClock: Int64 = 0
  private var previousPackClock: Int64?
  private var clockOffset: Int64 = 0

  private func followPackClock() {
    defer { previousPackClock = lastPackClock }
    guard let previous = previousPackClock else { return }
    let step = Self.signedDelta(lastPackClock, previous)
    // Packs are milliseconds apart: a step back, or one of more than two seconds, is a new clock.
    if step < -9000 || step > 180_000 {
      clockOffset += previous + 3600 - lastPackClock
    }
  }

  /// The stream key of a PES (private stream 1 sub-streams are separate streams) and where its
  /// elementary data starts after any sub-stream header.
  private static func key(_ id: Int, _ payload: ArraySlice<UInt8>) -> (key: Int, skip: Int)? {
    guard id == 0xBD else { return (id, 0) }
    guard let sub = payload.first.map(Int.init) else { return nil }
    switch sub {
    case 0x20...0x3F: return (0xBD00 | sub, 1)
    case 0x80...0x8F, 0x98...0x9F, 0xC0...0xCF: return (0xBD00 | sub, 4)
    case 0xA0...0xA7: return (0xBD00 | sub, 7)
    default: return nil
    }
  }

  /// A stream seen for the first time: what it carries.
  private func makeStream(_ id: Int, key: Int, payload: ArraySlice<UInt8>) -> Stream? {
    let type = mapTypes[id]
    switch id {
    case 0xE0...0xEF:
      let codec: VideoCodec
      switch type {
      case 0x01?, 0x02?: codec = .mpeg12
      case 0x10?: codec = .mpeg4
      case 0x1B?: codec = .h264
      case 0x24?: codec = .hevc
      default:
        switch VideoCodecSniffer.detect(Data(payload)) {
        case .mpeg4?: codec = .mpeg4
        case .h264?: codec = .h264
        case .hevc?: codec = .hevc
        default: codec = .mpeg12
        }
      }
      return Stream(key: key, kind: .video(codec))
    case 0xC0...0xDF:
      switch type {
      case 0x0F?: return Stream(key: key, kind: .framed(.adts))
      case 0x11?: return Stream(key: key, kind: .latm)
      default: return Stream(key: key, kind: .framed(.mpeg))
      }
    default:
      let sub = key & 0xFF
      switch sub {
      case 0x20...0x3F: return Stream(key: key, kind: .subpicture)
      case 0x80...0x87, 0xC0...0xCF: return Stream(key: key, kind: .framed(.ac3))
      case 0x88...0x8F, 0x98...0x9F: return Stream(key: key, kind: .framed(.dts))
      default: return Stream(key: key, kind: .lpcm)
      }
    }
  }

  // MARK: - Probe and duration

  private func probe() {
    let limit = start + 16 * 1024 * 1024
    var units = 0
    while cursor.position < min(limit, cursor.size) {
      guard step() else { break }
      units += 1
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      if units > 64, !streams.isEmpty, streams.values.allSatisfy(\.ready) { break }
    }
    // A video stream whose first picture is still being gathered (a DVD still frame: one picture
    // in the whole file, no start code after it): its headers are in what has arrived.
    for s in streams.values where s.track.width == 0 {
      guard case .video(let codec) = s.kind, let gathered = s.assembler?.gathered, !gathered.isEmpty else { continue }
      describe(s, codec, gathered)
      if s.track.width > 0 { s.seen = true }
    }
    let firsts = streams.values.compactMap { $0.probeTimes.first }
    if let reference = firsts.first {
      base = firsts.map { reference + Self.signedDelta($0, reference) }.min() ?? reference
    }
    let video = streams.values.first { if case .video = $0.kind { return $0.track.width > 0 } else { return false } }
    var list: [MediaTrack] = []
    for s in streams.values.sorted(by: { $0.key < $1.key }) {
      if case .video = s.kind, s.track.width == 0 { continue }
      if case .subpicture = s.kind {
        let w = video?.track.width ?? 720, h = video?.track.height ?? 576
        s.track.codecPrivate = Data("size: \(w)x\(h)\n".utf8)
      } else if !s.seen {
        continue
      }
      list.append(s.track)
    }
    var audioSeen = false, videoSeen = false
    for i in list.indices {
      switch list[i].kind {
      case .audio:
        list[i].isDefault = !audioSeen
        audioSeen = true
      case .video:
        list[i].isDefault = !videoSeen
        videoSeen = true
      default:
        list[i].isDefault = false
      }
    }
    let order: (MediaTrack.Kind) -> Int = { $0 == .video ? 0 : ($0 == .audio ? 1 : 2) }
    tracks = list.sorted { order($0.kind) < order($1.kind) || (order($0.kind) == order($1.kind) && $0.number < $1.number) }
    let known = Set(tracks.map(\.number))
    streams = streams.filter { known.contains($0.key) }
  }

  private func readDuration() {
    let window: Int64 = 4 * 1024 * 1024
    cursor.seek(max(start, cursor.size - window))
    var last: Int64?
    while let unit = nextUnit() {
      guard case .pes(let id, let bytes) = unit, let header = Self.pesHeader(bytes), let pts = header.pts,
            let (key, _) = Self.key(id, bytes[min(header.start, bytes.count)...]), streams[key] != nil else { continue }
      last = max(last ?? .min, ns(pts))
    }
    guard let last, last > 0 else { return }
    durationNs = last + (tracks.first { $0.kind == .video }?.defaultDurationNs ?? 0)
  }

  // MARK: - Reading

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      if !step() {
        guard !flushed else { return nil }
        flushed = true
        for s in streams.values { flush(s) }
        if pending.isEmpty { return nil }
      }
    }
    let p = pending[pendingHead]
    pendingHead += 1
    return p
  }

  /// Reads one unit into its stream; false at the end.
  private func step() -> Bool {
    guard let unit = nextUnit() else { return false }
    if case .pack = unit, !probing { followPackClock() }
    guard case .pes(let id, let bytes) = unit, let header = Self.pesHeader(bytes), header.start < bytes.count else {
      return true
    }
    let body = bytes[header.start...]
    guard let (key, skip) = Self.key(id, body), skip < body.count else { return true }
    let payload = body.dropFirst(skip)
    var stream = streams[key]
    if stream == nil, probing, let made = makeStream(id, key: key, payload: payload) {
      streams[key] = made
      stream = made
    }
    guard let s = stream else { return true }
    if probing, let pts = header.pts, s.probeTimes.count < 24 { s.probeTimes.append(pts) }
    switch s.kind {
    case .video:
      for au in s.assembler?.push(payload, pts: header.pts, dts: header.dts) ?? [] { video(s, au) }
    case .framed:
      payload.withUnsafeBytes { s.splitter?.push($0, ptsNs: header.pts.map(ns)) }
      drainAudio(s, final: false)
    case .latm:
      payload.withUnsafeBytes { s.latm?.push($0, ptsNs: header.pts.map(ns)) }
      drainLatm(s)
    case .lpcm:
      lpcm(s, body, pts: header.pts)
    case .subpicture:
      subpicture(s, payload, pts: header.pts)
    }
    return true
  }

  private func emit(_ packet: MediaPacket) {
    if !probing { pending.append(packet) }
  }

  // MARK: Video

  private func video(_ s: Stream, _ au: PsVideoAssembler.AccessUnit) {
    guard case .video(let codec) = s.kind else { return }
    let bytes = au.bytes
    if s.track.codecId.isEmpty || s.track.width == 0 { describe(s, codec, bytes) }
    // A video stream counts as found once its picture size is known (the track list keeps only
    // streams that were seen; without this every program stream lost its video).
    if s.track.width > 0 { s.seen = true }
    guard !probing, s.track.width > 0 else { return }
    let frame = s.track.defaultDurationNs ?? 40_000_000
    var keyframe = false
    var isB = false
    var data = Data(bytes)
    switch codec {
    case .mpeg12:
      for c in Self.codes(bytes) {
        if bytes[c] == 0xB3 { keyframe = true }
        if bytes[c] == 0x00, c + 2 < bytes.count {
          let type = (bytes[c + 2] >> 3) & 7
          if type == 1 { keyframe = true }
          isB = type == 3
          break
        }
      }
    case .mpeg4:
      for c in Self.codes(bytes) where bytes[c] == 0xB6 && c + 1 < bytes.count {
        let type = bytes[c + 1] >> 6
        keyframe = type == 0
        isB = type == 2
        break
      }
    case .h264, .hevc:
      let nal: NalCodec = codec == .h264 ? .h264 : .hevc
      let converted: (Data, Bool)? = bytes.withUnsafeBytes { raw in
        let units = AnnexB.units(raw)
        guard !units.isEmpty else { return nil }
        return (AnnexB.lengthPrefixed(raw, units, codec: nal), VideoFrames.isKeyframe(raw, units, codec: nal))
      }
      guard let converted else { return }
      data = converted.0
      keyframe = converted.1
    }
    if isB { s.sawB = true }
    var pts = au.pts.map(ns)
    var dts = au.dts.map(ns)
    if dts == nil {
      if let pts, isB || !s.sawB { dts = pts } else { dts = s.lastDtsNs.map { $0 + frame } ?? pts ?? 0 }
    }
    if pts == nil { pts = isB || !s.sawB ? dts : dts.map { $0 + frame } }
    s.lastDtsNs = dts
    emit(MediaPacket(track: s.key, ptsNs: pts ?? 0, durationNs: s.track.defaultDurationNs, keyframe: keyframe,
                     data: data, dtsNs: dts))
  }

  /// Offsets of the code bytes after each 00 00 01 in [b].
  private static func codes(_ b: [UInt8]) -> [Int] {
    var out: [Int] = []
    var i = 0
    while i + 3 < b.count {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
        out.append(i + 3)
        i += 3
      } else {
        i += 1
      }
    }
    return out
  }

  /// The track's codec, size, rate and configuration from its first access units.
  private func describe(_ s: Stream, _ codec: VideoCodec, _ bytes: [UInt8]) {
    switch codec {
    case .mpeg12:
      let codes = Self.codes(bytes)
      guard let seq = codes.first(where: { bytes[$0] == 0xB3 }), seq + 8 <= bytes.count else { return }
      let w = Int(bytes[seq + 1]) << 4 | Int(bytes[seq + 2] >> 4)
      let h = Int(bytes[seq + 2] & 0x0F) << 8 | Int(bytes[seq + 3])
      let aspect = Int(bytes[seq + 4] >> 4)
      let rateCode = Int(bytes[seq + 4] & 0x0F)
      let mpeg2 = codes.contains { bytes[$0] == 0xB5 && $0 + 1 < bytes.count && bytes[$0 + 1] >> 4 == 1 }
      s.track.codecId = mpeg2 ? "V_MPEG2" : "V_MPEG1"
      s.track.width = w
      s.track.height = h
      let rates: [Double] = [0, 24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60000.0 / 1001, 60]
      if rateCode > 0, rateCode < rates.count { s.track.defaultDurationNs = Int64(1_000_000_000 / rates[rateCode]) }
      if mpeg2, let ratio = [2: 4.0 / 3, 3: 16.0 / 9, 4: 2.21][aspect], h > 0 {
        s.track.displayWidth = Bytes.int((Double(h) * ratio).rounded())
        s.track.displayHeight = h
      }
      let end = codes.first { $0 > seq && (bytes[$0] == 0xB8 || bytes[$0] == 0x00) } ?? bytes.count
      s.track.codecPrivate = Data(bytes[(seq - 3)..<max(seq - 3, min(end - 3, bytes.count))])
    case .mpeg4:
      guard case .mpeg4(let config)? = VideoCodecSniffer.detect(Data(bytes)), let config,
            let vol = Mpeg4VisualDecoder.layer(config) else { return }
      s.track.codecId = "V_MPEG4/ISO/ASP"
      s.track.codecPrivate = config
      s.track.width = vol.width
      s.track.height = vol.height
      if vol.fixedRate, vol.fixedIncrement > 0, vol.timeResolution > 0 {
        s.track.defaultDurationNs = Int64(vol.fixedIncrement) * 1_000_000_000 / Int64(vol.timeResolution)
      }
    case .h264, .hevc:
      bytes.withUnsafeBytes { raw in
        let units = AnnexB.units(raw)
        guard s.params?.collect(raw, units) == true, let record = s.params?.record() else { return }
        s.track.codecId = (codec == .h264 ? NalCodec.h264 : NalCodec.hevc).codecId
        s.track.codecPrivate = record
        s.params?.info?.apply(to: &s.track)
      }
    }
    if s.track.defaultDurationNs == nil, s.track.width > 0 {
      let sorted = s.probeTimes.sorted()
      if let step = zip(sorted.dropFirst(), sorted).map({ $0 - $1 }).filter({ $0 > 0 }).min() {
        s.track.defaultDurationNs = step * 100_000 / 9
      }
    }
  }

  // MARK: Audio

  private func drainAudio(_ s: Stream, final: Bool) {
    guard let splitter = s.splitter else { return }
    while let frame = splitter.next(final: final) {
      if !s.seen {
        s.seen = true
        let h = frame.header
        s.track.codecId = h.codecId
        s.track.sampleRate = h.sampleRate
        s.track.channels = h.channels
        s.track.codecPrivate = h.config
      }
      guard let pts = frame.ptsNs else { continue }
      emit(MediaPacket(track: s.key, ptsNs: pts, durationNs: frame.header.durationNs, keyframe: true, data: frame.data))
    }
  }

  private func drainLatm(_ s: Stream) {
    while let frame = s.latm?.next() {
      if !s.seen {
        s.seen = true
        s.track.codecId = "A_AAC"
        s.track.sampleRate = frame.sampleRate
        s.track.channels = frame.channels
        s.track.codecPrivate = frame.config
      }
      guard let pts = frame.ptsNs else { continue }
      emit(MediaPacket(track: s.key, ptsNs: pts, durationNs: frame.durationNs, keyframe: true, data: frame.data))
    }
  }

  /// DVD LPCM: a 7-byte header (with the format), then big-endian samples; 20- and 24-bit audio
  /// comes in groups of two samples per channel (their top 16 bits first, then the low bits).
  private func lpcm(_ s: Stream, _ body: ArraySlice<UInt8>, pts: Int64?) {
    guard body.count > 7 else { return }
    let b = Array(body)
    let bits = [16, 20, 24, 0][Int(b[5] >> 6)]
    let rate: Double = b[5] & 0x30 == 0x10 ? 96000 : 48000
    let channels = Int(b[5] & 7) + 1
    guard bits > 0 else { return }
    if !s.seen {
      s.seen = true
      s.track.sampleRate = rate
      s.track.channels = channels
      s.track.bitDepth = bits == 16 ? 16 : 24
      s.lpcmBits = bits
    }
    let group = bits == 16 ? 2 * channels : (bits == 20 ? 5 * channels : 6 * channels)
    let carried = s.carry.count
    let data = s.carry + b[7...]
    let whole = data.count / group * group
    s.carry = Array(data[whole...])
    guard whole > 0, let pts else { return }
    var out: [UInt8]
    if bits == 16 {
      out = Array(data[0..<whole])
    } else {
      out = []
      out.reserveCapacity(whole / group * 2 * channels * 3)
      var g = 0
      while g < whole {
        for k in 0..<(2 * channels) {
          let hi = Int(data[g + 2 * k]), mid = Int(data[g + 2 * k + 1])
          let low: Int
          if bits == 24 {
            low = Int(data[g + 4 * channels + k])
          } else {
            let nibbles = Int(data[g + 4 * channels + k / 2])
            low = (k & 1 == 0 ? nibbles >> 4 : nibbles & 0x0F) << 4
          }
          out += [UInt8(hi), UInt8(mid), UInt8(low)]
        }
        g += group
      }
    }
    let bytesPerFrame = channels * (bits == 16 ? 2 : 3)
    let frames = out.count / bytesPerFrame
    let carriedNs = Bytes.ns(Double(carried / max(group, 1) * 2) / rate * 1_000_000_000)
    let duration = Bytes.ns(Double(frames) / rate * 1_000_000_000)
    emit(MediaPacket(track: s.key, ptsNs: ns(pts) - carriedNs, durationNs: duration, keyframe: true, data: Data(out)))
  }

  // MARK: Subpictures

  /// Gathers a subpicture unit (its first two bytes give its size) over PES packets.
  private func subpicture(_ s: Stream, _ payload: ArraySlice<UInt8>, pts: Int64?) {
    if s.spu.isEmpty {
      guard let pts else { return }
      s.spuPts = pts
    }
    s.spu += payload
    s.seen = true
    guard s.spu.count >= 2 else { return }
    let size = Int(s.spu[0]) << 8 | Int(s.spu[1])
    guard size > 4 else {
      s.spu.removeAll()
      return
    }
    guard s.spu.count >= size else { return }
    if let start = s.spuPts {
      emit(MediaPacket(track: s.key, ptsNs: ns(start), durationNs: nil, keyframe: true, data: Data(s.spu[0..<size])))
    }
    s.spu.removeAll()
    s.spuPts = nil
  }

  private func flush(_ s: Stream) {
    if let last = s.assembler?.flush() { video(s, last) }
    drainAudio(s, final: true)
  }

  // MARK: - DVD palette

  /// Gives the subpicture tracks the disc's 16-colour palette (RGB) as `.idx`-style private data.
  func useDiscPalette(_ rgb: [UInt32]) {
    guard rgb.count == 16 else { return }
    let line = "palette: " + rgb.map { String(format: "%06x", $0 & 0xFFFFFF) }.joined(separator: ", ") + "\n"
    for i in tracks.indices where tracks[i].codecId == "S_VOBSUB" {
      let size = tracks[i].codecPrivate.flatMap { String(data: $0, encoding: .utf8) } ?? ""
      tracks[i].codecPrivate = Data((size + line).utf8)
    }
  }

  /// The palette of the title set a VOB belongs to (`VTS_nn_k.VOB` → `VTS_nn_0.IFO`): the first
  /// programme chain's colour lookup table, converted from Y Cr Cb to RGB.
  static func discPalette(forVob url: URL) -> [UInt32]? {
    guard url.isFileURL else { return nil }
    let name = url.deletingPathExtension().lastPathComponent
    guard let underscore = name.lastIndex(of: "_") else { return nil }
    let stem = String(name[..<underscore]) + "_0"
    let folder = url.deletingLastPathComponent()
    let candidates = ["IFO", "ifo", "BUP", "bup"].map { folder.appendingPathComponent(stem).appendingPathExtension($0) }
    guard let ifo = candidates.lazy.compactMap({ try? Data(contentsOf: $0, options: .mappedIfSafe) }).first else { return nil }
    return discPalette(ifo: ifo)
  }

  /// The palette in a title set's IFO file: its first programme chain's colour lookup table.
  static func discPalette(ifo: Data) -> [UInt32]? {
    guard ifo.count > 0x100, ifo.prefix(12) == Data("DVDVIDEO-VTS".utf8) else { return nil }
    let b = [UInt8](ifo)
    func u32(_ i: Int) -> Int { i + 4 <= b.count ? Bytes.u32be(b, i) : -1 }
    let table = u32(0xCC) * 2048
    guard table > 0, table + 16 <= b.count else { return nil }
    let chain = table + u32(table + 12)
    let colours = chain + 0xA4
    guard chain > table, colours + 64 <= b.count else { return nil }
    return (0..<16).map { i in
      let y = Double(b[colours + i * 4 + 1]), cr = Double(b[colours + i * 4 + 2]) - 128, cb = Double(b[colours + i * 4 + 3]) - 128
      func c(_ v: Double) -> UInt32 { UInt32(max(0, min(255, v.rounded()))) }
      return c(y + 1.402 * cr) << 16 | c(y - 0.344 * cb - 0.714 * cr) << 8 | c(y + 1.772 * cb)
    }
  }

  // MARK: - Seeking

  private func rewind(to offset: Int64) {
    cursor.seek(offset)
    previousPackClock = nil
    clockOffset = 0
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    flushed = false
    for s in streams.values { s.reset() }
  }

  func seek(toNs target: Int64, videoTrack: Int?) {
    clockOffset = 0
    previousPackClock = nil
    let key = videoTrack ?? tracks.first { $0.kind == .video }?.number ?? tracks.first?.number
    guard target > 0, durationNs > 0, let key else { return rewind(to: start) }
    let span = cursor.size - start
    var lo = start, hi = cursor.size
    let guess = start + Bytes.ns(Double(span) * Double(target) / Double(durationNs))
    if let t = firstTime(after: guess, key: key) {
      if t.ns <= target { lo = t.offset } else { hi = guess }
    }
    var steps = 0
    while hi - lo > 256 * 1024, steps < 40 {
      steps += 1
      let mid = lo + (hi - lo) / 2
      guard let t = firstTime(after: mid, key: key), t.offset < hi else {
        hi = mid
        continue
      }
      if t.ns <= target { lo = t.offset } else { hi = mid }
    }
    guard let s = streams[key], case .video(let codec) = s.kind else { return rewind(to: lo) }
    let bytesPerSecond = Double(span) / (Double(durationNs) / 1_000_000_000)
    var back = Int64(max(bytesPerSecond * 3, 1_048_576))
    for _ in 0..<5 {
      let from = max(start, lo - back)
      if let key = lastKeyframe(from: from, upTo: target, key: key, codec: codec) { return rewind(to: key) }
      if from == start { break }
      back *= 2
    }
    rewind(to: lo)
  }

  /// The first time of [key] after [offset] (within 2 MB) and the pack it is in.
  private func firstTime(after offset: Int64, key: Int) -> (ns: Int64, offset: Int64)? {
    cursor.seek(max(start, offset))
    guard resyncToPack() else { return nil }
    let limit = cursor.position + 2 * 1024 * 1024
    var pack = cursor.position
    while cursor.position < limit, let unit = nextUnit() {
      switch unit {
      case .pack(let at): pack = at
      case .pes(let id, let bytes):
        guard let header = Self.pesHeader(bytes), let pts = header.pts, header.start < bytes.count,
              Self.key(id, bytes[header.start...])?.key == key else { continue }
        return (ns(pts), pack)
      }
    }
    return nil
  }

  private func resyncToPack() -> Bool {
    var from = cursor.position
    while from + 4 < cursor.size {
      let count = Int(min(Int64(256 * 1024), cursor.size - from))
      guard count > 4, let data = cursor.source.read(from, count) else { return false }
      let found: Int? = data.withUnsafeBytes { b in
        for i in 0..<(count - 3) where b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && b[i + 3] == 0xBA { return i }
        return nil
      }
      if let found {
        cursor.seek(from + Int64(found))
        return true
      }
      from += Int64(count - 3)
    }
    return false
  }

  /// The last pack at or after [from] whose video PES starts a keyframe at or before [target].
  private func lastKeyframe(from: Int64, upTo target: Int64, key: Int, codec: VideoCodec) -> Int64? {
    cursor.seek(from)
    guard resyncToPack() else { return nil }
    var pack = cursor.position
    var best: Int64?
    let limit = from + 64 * 1024 * 1024
    while cursor.position < limit, let unit = nextUnit() {
      switch unit {
      case .pack(let at): pack = at
      case .pes(let id, let bytes):
        guard let header = Self.pesHeader(bytes), let pts = header.pts, header.start < bytes.count,
              Self.key(id, bytes[header.start...])?.key == key else { continue }
        if ns(pts) > target { return best }
        if Self.startsKeyframe(Array(bytes[header.start...]), codec) { best = pack }
      }
    }
    return best
  }

  private static func startsKeyframe(_ b: [UInt8], _ codec: VideoCodec) -> Bool {
    for c in codes(b) where c < b.count {
      let v = b[c]
      switch codec {
      case .mpeg12: if v == 0xB3 || v == 0xB8 { return true }
      case .mpeg4:
        if v == 0xB3 || (0x20...0x2F).contains(v) { return true }
        if v == 0xB6, c + 1 < b.count { return b[c + 1] >> 6 == 0 }
      case .h264: if v & 0x80 == 0, [5, 7].contains(v & 0x1F) { return true }
      case .hevc: if (16...21).contains((v >> 1) & 0x3F) || (32...34).contains((v >> 1) & 0x3F) { return true }
      }
    }
    return false
  }
}

/// Cuts a video elementary stream into access units at picture boundaries; each unit takes the
/// times of the PES packet it starts in.
final class PsVideoAssembler {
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
          boundary = buffer[i + 4] & 0x80 != 0 // first_mb_in_slice == 0
        }
      case .hevc:
        let type = (code >> 1) & 0x3F
        // Other layers' NAL units belong to the base layer's access unit.
        if (code & 1) << 5 | buffer[i + 4] >> 3 != 0 { break }
        if (32...35).contains(type) || type == 39 { boundary = true }
        if type <= 31 {
          picture = true
          boundary = buffer[i + 5] & 0x80 != 0 // first_slice_segment_in_pic_flag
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
    // Drop what every unit has passed.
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

  /// The bytes of the unit being gathered so far.
  var gathered: [UInt8]? { auStart.map { Array(buffer[$0...]) } }

  /// The unit still being gathered (end of stream).
  func flush() -> AccessUnit? {
    guard let s = auStart, hasPicture, s < buffer.count else { return nil }
    let unit = AccessUnit(bytes: Array(buffer[s...]), pts: auPts, dts: auDts)
    reset()
    return unit
  }
}
