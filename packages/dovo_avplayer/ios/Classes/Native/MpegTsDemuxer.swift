// OWNER: NAT-07
//
// Dovo's own MPEG transport stream reader (docs/v1.2/player/NATIVE_ENGINE.md, step 5a): broadcast
// and camera `.ts` / `.mts` files and Blu-ray `.m2ts` (ISO/IEC 13818-1; BDAV adds a 4-byte arrival
// time stamp before each 188-byte packet, so packets are 192 bytes; 204-byte packets with FEC
// bytes work too).
//
// - Programme: the PAT names the first programme's PMT; the PMT lists the elementary streams, typed
//   by stream_type and their descriptors (registration, AC-3 / E-AC-3 / DTS / AAC, language).
// - PES: payloads are reassembled per PID, with PTS / DTS (33-bit, 90 kHz) made relative to the
//   file's first time; a wrap past 2^33 is undone against that base.
// - Video: H.264 and HEVC access units are rewritten from Annex B to 4-byte length-prefixed NAL
//   units, and the avcC / hvcC record is built from the first parameter sets, so VideoToolbox and
//   the MP4 writer take them as they take Matroska's.
// - Audio: ADTS AAC, AC-3, E-AC-3 (Blu-ray: AC-3 core plus E-AC-3 extension), MPEG audio and DTS /
//   DTS-HD are split into frames (AudioFraming); TrueHD packets lose the AC-3 frames Blu-ray
//   interleaves with them; Blu-ray LPCM is unpacked to little-endian PCM; LATM / LOAS AAC becomes raw
//   AAC with its AudioSpecificConfig (LatmFraming).
// - Subtitles: PGS segments are gathered into display sets, one packet each, as Matroska stores them.
// - Seeking: a first guess from the average bitrate, a bisection on the video PID's times, then a
//   short forward scan for the last keyframe at or before the target.
// - Duration: the last time near the end of the file minus the first.
//
// Reads go through 96 KB chunks; nothing is mapped, so any size works. Nothing is logged (rule 30).

import Foundation

final class MpegTsDemuxer: MediaReader {
  let container = MediaContainer.mpegTs
  let source: MediaByteSource
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  /// Bytes per packet (188, 192 or 204) and where the 0x47 sync byte sits in one.
  private let packetSize: Int
  private let syncOffset: Int
  /// The first whole packet.
  private let firstPacket: Int64

  private enum Payload {
    case video(NalCodec)
    case otherVideo
    case framed(AudioFrameKind)
    case latm
    case trueHd
    case blurayPcm
    case pgs
    case raw
  }

  /// One elementary stream's reassembly state.
  private final class Stream {
    let pid: Int
    let payload: Payload
    var track: MediaTrack
    /// The PES being gathered (header included) and what its header said.
    var pes: [UInt8] = []
    var synced = false
    var headerParsed = false
    var payloadStart = 0
    var expected = 0
    var pts: Int64?
    var dts: Int64?
    // Video: the access unit before the current PES (a PES without a time continues it).
    var au: [UInt8] = []
    var auPts: Int64?
    var auDts: Int64?
    var params: VideoParameterSets?
    var lastVideoNs: Int64?
    var splitter: AudioFrameSplitter?
    var latm: LatmFramer?
    // PGS: the display set being gathered.
    var pgsSet: [UInt8] = []
    var pgsPts: Int64?
    /// Raw 90 kHz times of the first PES packets (probe).
    var seen = false
    var probeTimes: [Int64] = []

    init(pid: Int, payload: Payload, track: MediaTrack) {
      self.pid = pid
      self.payload = payload
      self.track = track
      if case .framed(let kind) = payload { splitter = AudioFrameSplitter(kind: kind) }
      if case .video(let codec) = payload { params = VideoParameterSets(codec: codec) }
      if case .latm = payload { latm = LatmFramer() }
    }

    func reset() {
      pes.removeAll(keepingCapacity: true)
      synced = false
      headerParsed = false
      au.removeAll(keepingCapacity: true)
      auPts = nil
      auDts = nil
      lastVideoNs = nil
      splitter?.reset()
      latm?.reset()
      pgsSet.removeAll(keepingCapacity: true)
      pgsPts = nil
    }
  }

  private var streams: [Int: Stream] = [:]
  /// The first PTS, 90 kHz: every time is relative to it.
  private var base: Int64 = 0
  private var probing = true

  // Reading.
  private var position: Int64
  private var chunk = Data()
  private var chunkStart: Int64 = 0
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  private var flushed = false

  private static let chunkPackets = 512
  private static let ptsMask: Int64 = (1 << 33) - 1

  /// The packet size and the offset of the first whole packet in [head], or nil when [head] isn't
  /// a transport stream.
  static func packetLayout(_ head: [UInt8]) -> (size: Int, start: Int)? {
    for size in [192, 188, 204] {
      for p in 0..<size where p + 3 * size < head.count {
        guard (0..<4).allSatisfy({ head[p + $0 * size] == 0x47 }) else { continue }
        let sync = size == 192 ? 4 : 0
        return (size, p >= sync ? p - sync : p - sync + size)
      }
    }
    return nil
  }

  init?(source: MediaByteSource) {
    self.source = source
    guard let head = source.read(0, Int(min(source.size, 64 * 1024))),
          let layout = Self.packetLayout([UInt8](head)) else { return nil }
    packetSize = layout.size
    syncOffset = layout.size == 192 ? 4 : 0
    firstPacket = Int64(layout.start)
    position = firstPacket
    guard readProgram() else { return nil }
    probe()
    guard !tracks.isEmpty else { return nil }
    probing = false
    readDuration()
    rewind(to: firstPacket)
  }

  // MARK: - Packets

  /// The TS packet at [position] (188 bytes from its sync byte), resyncing past damaged bytes;
  /// nil at the end.
  private func withNextPacket<T>(_ body: (UnsafeRawBufferPointer) -> T) -> T? {
    while true {
      let end = chunkStart + Int64(chunk.count)
      if position < chunkStart || position + Int64(packetSize) > end {
        let remaining = source.size - position
        guard remaining >= Int64(packetSize) else { return nil }
        let count = Int(min(Int64(Self.chunkPackets * packetSize), remaining / Int64(packetSize) * Int64(packetSize)))
        guard let data = source.read(position, count) else { return nil }
        chunk = data
        chunkStart = position
      }
      let offset = Int(position - chunkStart) + syncOffset
      let synced: T? = chunk.withUnsafeBytes { raw in
        guard raw[offset] == 0x47 else { return nil }
        return body(UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 188)]))
      }
      if let synced {
        position += Int64(packetSize)
        return synced
      }
      guard resync() else { return nil }
    }
  }

  /// Moves [position] to the next place where three packets in a row start with the sync byte.
  private func resync() -> Bool {
    var from = position + 1
    while from < source.size {
      let count = Int(min(Int64(256 * 1024), source.size - from))
      guard count > 3 * packetSize, let data = source.read(from, count) else { return false }
      let found: Int? = data.withUnsafeBytes { raw in
        for i in 0..<(count - 3 * packetSize) {
          let s = i + syncOffset
          if raw[s] == 0x47, raw[s + packetSize] == 0x47, raw[s + 2 * packetSize] == 0x47 { return i }
        }
        return nil
      }
      if let found {
        position = from + Int64(found)
        chunk = Data()
        return true
      }
      from += Int64(count - 3 * packetSize)
    }
    return false
  }

  private struct Header {
    let pid: Int
    let start: Bool
    /// The payload's range within the 188 bytes (empty when there is none).
    let payload: Range<Int>
  }

  private static func header(_ p: UnsafeRawBufferPointer) -> Header {
    let pid = Int(p[1] & 0x1F) << 8 | Int(p[2])
    let start = p[1] & 0x40 != 0
    let control = (p[3] >> 4) & 3
    var at = 4
    if control & 2 != 0 { at += 1 + Int(p[4]) }
    guard control & 1 != 0, at < 188 else { return Header(pid: pid, start: start, payload: 188..<188) }
    return Header(pid: pid, start: start, payload: at..<188)
  }

  // MARK: - Programme

  /// Reads the PAT and the first programme's PMT from the start of the file.
  private func readProgram() -> Bool {
    var pmtPid: Int?
    var section: [UInt8] = []
    var sectionPid = -1
    var packets = 0
    while packets < 50_000 {
      packets += 1
      let done: Bool? = withNextPacket { p in
        let h = Self.header(p)
        let wanted = pmtPid ?? 0
        guard h.pid == wanted, !h.payload.isEmpty else { return false }
        var bytes = UnsafeRawBufferPointer(rebasing: p[h.payload])
        if h.start {
          let pointer = Int(bytes[0])
          guard pointer + 1 < bytes.count else { return false }
          bytes = UnsafeRawBufferPointer(rebasing: bytes[(1 + pointer)...])
          section = [UInt8](bytes)
          sectionPid = h.pid
        } else if sectionPid == h.pid, !section.isEmpty {
          section.append(contentsOf: bytes)
        } else {
          return false
        }
        guard section.count >= 3 else { return false }
        let length = 3 + (Int(section[1] & 0x0F) << 8 | Int(section[2]))
        guard section.count >= length else { return false }
        let table = Array(section[0..<length])
        section.removeAll()
        if wanted == 0 {
          pmtPid = Self.parsePat(table)
          return false
        }
        return parsePmt(table)
      }
      guard let done else { return false }
      if done { return true }
    }
    return false
  }

  private static func parsePat(_ s: [UInt8]) -> Int? {
    guard s.count >= 12, s[0] == 0x00 else { return nil }
    var i = 8
    while i + 4 <= s.count - 4 {
      let program = Int(s[i]) << 8 | Int(s[i + 1])
      let pid = Int(s[i + 2] & 0x1F) << 8 | Int(s[i + 3])
      if program != 0 { return pid }
      i += 4
    }
    return nil
  }

  private func parsePmt(_ s: [UInt8]) -> Bool {
    guard s.count >= 16, s[0] == 0x02 else { return false }
    let programInfo = Int(s[10] & 0x0F) << 8 | Int(s[11])
    var hdmv = packetSize == 192
    var i = 12
    let programEnd = min(12 + programInfo, s.count - 4)
    while i + 2 <= programEnd {
      let tag = s[i], len = Int(s[i + 1])
      if tag == 0x05, i + 6 <= s.count, String(bytes: s[(i + 2)..<(i + 6)], encoding: .ascii) == "HDMV" { hdmv = true }
      i += 2 + len
    }
    i = 12 + programInfo
    var audioCount = 0
    while i + 5 <= s.count - 4 {
      let type = Int(s[i])
      let pid = Int(s[i + 1] & 0x1F) << 8 | Int(s[i + 2])
      let infoLength = Int(s[i + 3] & 0x0F) << 8 | Int(s[i + 4])
      let descriptors = Array(s[(i + 5)..<min(i + 5 + infoLength, s.count - 4)])
      i += 5 + infoLength
      guard streams[pid] == nil, let (payload, kind, codecId) = Self.classify(type, descriptors, hdmv: hdmv) else { continue }
      var t = MediaTrack()
      t.number = pid
      t.kind = kind
      t.codecId = codecId
      t.language = Self.language(descriptors)
      if kind == .audio {
        t.isDefault = audioCount == 0
        audioCount += 1
      } else if kind == .subtitle {
        t.isDefault = false
      }
      streams[pid] = Stream(pid: pid, payload: payload, track: t)
    }
    return !streams.isEmpty
  }

  private static func descriptorTags(_ d: [UInt8]) -> [(tag: UInt8, body: ArraySlice<UInt8>)] {
    var out: [(UInt8, ArraySlice<UInt8>)] = []
    var i = 0
    while i + 2 <= d.count {
      let len = Int(d[i + 1])
      guard i + 2 + len <= d.count else { break }
      out.append((d[i], d[(i + 2)..<(i + 2 + len)]))
      i += 2 + len
    }
    return out
  }

  private static func language(_ d: [UInt8]) -> String? {
    guard let body = descriptorTags(d).first(where: { $0.tag == 0x0A })?.body, body.count >= 3,
          let code = String(bytes: body.prefix(3), encoding: .ascii), code != "und",
          code.allSatisfy({ $0.isLetter }) else { return nil }
    return code.lowercased()
  }

  /// What a stream_type (and its descriptors) carries.
  private static func classify(_ type: Int, _ d: [UInt8], hdmv: Bool) -> (Payload, MediaTrack.Kind, String)? {
    switch type {
    case 0x1B: return (.video(.h264), .video, NalCodec.h264.codecId)
    case 0x24: return (.video(.hevc), .video, NalCodec.hevc.codecId)
    case 0x01: return (.otherVideo, .video, "V_MPEG1")
    case 0x02: return (.otherVideo, .video, "V_MPEG2")
    case 0x10: return (.otherVideo, .video, "V_MPEG4/ISO/ASP")
    case 0xEA: return (.otherVideo, .video, "V_VC1")
    case 0x33: return (.otherVideo, .video, "V_VVC")
    case 0x03, 0x04: return (.framed(.mpeg), .audio, "A_MPEG/L3")
    case 0x0F: return (.framed(.adts), .audio, "A_AAC")
    case 0x11: return (.latm, .audio, "A_AAC")
    case 0x81: return (.framed(.ac3), .audio, "A_AC3")
    case 0x84, 0x87, 0xA1: return (.framed(.ac3), .audio, "A_EAC3")
    case 0x82, 0x85, 0x86, 0x8A, 0xA2: return (.framed(.dts), .audio, "A_DTS")
    case 0x83: return (.trueHd, .audio, "A_TRUEHD")
    case 0x80 where hdmv: return (.blurayPcm, .audio, "A_PCM/INT/LIT")
    case 0x90: return (.pgs, .subtitle, "S_HDMV/PGS")
    case 0x92: return (.raw, .subtitle, "S_HDMV/TEXTST")
    case 0x06:
      for (tag, body) in descriptorTags(d) {
        switch tag {
        case 0x6A: return (.framed(.ac3), .audio, "A_AC3")
        case 0x7A: return (.framed(.ac3), .audio, "A_EAC3")
        case 0x7B: return (.framed(.dts), .audio, "A_DTS")
        case 0x7C: return (.framed(.adts), .audio, "A_AAC")
        case 0x59: return (.raw, .subtitle, "S_DVBSUB")
        case 0x05:
          switch String(bytes: body.prefix(4), encoding: .ascii) ?? "" {
          case "AC-3": return (.framed(.ac3), .audio, "A_AC3")
          case "EAC3": return (.framed(.ac3), .audio, "A_EAC3")
          case "DTS1", "DTS2", "DTS3": return (.framed(.dts), .audio, "A_DTS")
          case "Opus": return (.raw, .audio, "A_OPUS/TS")
          case "HEVC": return (.video(.hevc), .video, NalCodec.hevc.codecId)
          default: continue
          }
        default: continue
        }
      }
      return nil
    default:
      return nil
    }
  }

  // MARK: - Probe and duration

  /// Reads from the start until every stream has told its format (or 24 MB): parameter sets, the
  /// first audio frame, and the first times, which set the base.
  private func probe() {
    let limit = firstPacket + 24 * 1024 * 1024
    while position < min(limit, source.size) {
      let open = streams.values.contains { s in
        switch s.payload {
        case .video: return s.track.codecPrivate == nil || s.probeTimes.count < 24
        case .framed, .latm, .trueHd, .blurayPcm: return !s.seen
        default: return false
        }
      }
      guard open else { break }
      guard step() else { break }
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
    }
    // The base: the earliest first time among the streams (wrap-aware, against the first one).
    let firsts = streams.values.compactMap { $0.probeTimes.first }
    if let reference = firsts.first {
      base = firsts.map { reference + Self.signedDelta($0, reference) }.min() ?? reference
    }
    var list: [MediaTrack] = []
    for s in streams.values.sorted(by: { $0.pid < $1.pid }) {
      var t = s.track
      switch s.payload {
      case .video:
        // The frame length from the smallest step between the first times when the SPS has none.
        if t.defaultDurationNs == nil {
          let sorted = s.probeTimes.sorted()
          let steps = zip(sorted.dropFirst(), sorted).map { $0 - $1 }.filter { $0 > 0 }
          if let step = steps.min() { t.defaultDurationNs = step * 100_000 / 9 }
        }
      case .framed, .latm, .trueHd, .blurayPcm:
        guard s.seen else { continue } // declared but silent: leave it out
      default:
        break
      }
      s.track = t
      list.append(t)
    }
    tracks = list.sorted { $0.kind.sortOrder < $1.kind.sortOrder || ($0.kind == $1.kind && $0.number < $1.number) }
    if !tracks.contains(where: { $0.kind == .audio && $0.isDefault }),
       let first = tracks.firstIndex(where: { $0.kind == .audio }) {
      tracks[first].isDefault = true
    }
  }

  /// [raw] − [reference] in 90 kHz ticks, wrap-aware (within ±13 hours).
  private static func signedDelta(_ raw: Int64, _ reference: Int64) -> Int64 {
    let d = (raw - reference) & ptsMask
    return d >= (1 << 32) ? d - (1 << 33) : d
  }

  private func ns(_ raw: Int64) -> Int64 { Self.signedDelta(raw, base) * 100_000 / 9 }

  /// The duration from the last times near the end of the file.
  private func readDuration() {
    let window: Int64 = 4 * 1024 * 1024
    let pids = Set(tracks.map(\.number))
    var start = max(firstPacket, source.size - window)
    start = firstPacket + (start - firstPacket) / Int64(packetSize) * Int64(packetSize)
    position = start
    chunk = Data()
    var last: Int64?
    while let time = withNextPacket({ p -> Int64? in
      let h = Self.header(p)
      guard h.start, pids.contains(h.pid), !h.payload.isEmpty else { return nil }
      return Self.pesTimes(UnsafeRawBufferPointer(rebasing: p[h.payload]))?.pts
    }) {
      if let time { last = max(last ?? .min, ns(time)) }
    }
    guard let last, last > 0 else { return }
    let frame = tracks.first { $0.kind == .video }?.defaultDurationNs ?? 0
    durationNs = last + frame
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

  /// Reads one TS packet into its stream; false at the end.
  private func step() -> Bool {
    let read: Void? = withNextPacket { p in
      let h = Self.header(p)
      guard let s = streams[h.pid], !h.payload.isEmpty else { return }
      if h.start {
        if s.synced { finishPes(s) }
        s.synced = true
        s.pes.removeAll(keepingCapacity: true)
        s.headerParsed = false
      }
      guard s.synced else { return }
      s.pes.append(contentsOf: UnsafeRawBufferPointer(rebasing: p[h.payload]))
      if !s.headerParsed { parsePesHeader(s) }
      if s.headerParsed, s.expected > 0, s.pes.count >= s.expected {
        finishPes(s)
        s.synced = false
      }
    }
    return read != nil
  }

  /// PTS and DTS of a PES header at the start of [b], when it has one.
  private static func pesTimes(_ b: UnsafeRawBufferPointer) -> (pts: Int64, dts: Int64?)? {
    guard b.count >= 14, b[0] == 0, b[1] == 0, b[2] == 1, b[7] & 0x80 != 0 else { return nil }
    let pts = timestamp(b, 9)
    let dts = b[7] & 0x40 != 0 && b.count >= 19 ? timestamp(b, 14) : nil
    return (pts, dts)
  }

  private static func timestamp(_ b: UnsafeRawBufferPointer, _ i: Int) -> Int64 {
    Int64((b[i] >> 1) & 7) << 30 | Int64(b[i + 1]) << 22 | Int64(b[i + 2] >> 1) << 15 | Int64(b[i + 3]) << 7
      | Int64(b[i + 4] >> 1)
  }

  private func parsePesHeader(_ s: Stream) {
    let p = s.pes
    guard p.count >= 9 else { return }
    guard p[0] == 0, p[1] == 0, p[2] == 1 else {
      s.synced = false
      return
    }
    let length = Int(p[4]) << 8 | Int(p[5])
    let id = p[3]
    if [0xBC, 0xBE, 0xBF, 0xF0, 0xF1, 0xF2, 0xF8, 0xFF].contains(id) {
      s.payloadStart = 6
      s.pts = nil
      s.dts = nil
    } else {
      let headerLength = Int(p[8])
      guard p.count >= 9 + headerLength else { return }
      s.payloadStart = 9 + headerLength
      let times = p.withUnsafeBytes { Self.pesTimes($0) }
      s.pts = times?.pts
      s.dts = times?.dts
    }
    s.expected = length > 0 ? 6 + length : 0
    s.headerParsed = true
  }

  private func emit(_ packet: MediaPacket) {
    if !probing { pending.append(packet) }
  }

  /// One whole PES of [s].
  private func finishPes(_ s: Stream) {
    if !s.headerParsed { parsePesHeader(s) }
    guard s.headerParsed, s.payloadStart <= s.pes.count else { return }
    let end = s.expected > 0 ? min(s.expected, s.pes.count) : s.pes.count
    guard end > s.payloadStart else { return }
    if probing, let pts = s.pts, s.probeTimes.count < 24 { s.probeTimes.append(pts) }
    s.pes.withUnsafeBytes { all in
      let payload = UnsafeRawBufferPointer(rebasing: all[s.payloadStart..<end])
      switch s.payload {
      case .video:
        if s.pts == nil, !s.au.isEmpty {
          s.au.append(contentsOf: payload)
        } else {
          emitVideo(s)
          s.au.removeAll(keepingCapacity: true)
          s.au.append(contentsOf: payload)
          s.auPts = s.pts
          s.auDts = s.dts
        }
      case .framed:
        s.splitter?.push(payload, ptsNs: s.pts.map(ns))
        drainAudio(s, final: false)
      case .latm:
        s.latm?.push(payload, ptsNs: s.pts.map(ns))
        drainLatm(s)
      case .trueHd:
        emitTrueHd(s, payload)
      case .blurayPcm:
        emitBlurayPcm(s, payload)
      case .pgs:
        gatherPgs(s, payload)
      case .otherVideo, .raw:
        guard let pts = s.pts else { return }
        s.seen = true
        emit(MediaPacket(track: s.pid, ptsNs: ns(pts), durationNs: nil, keyframe: Self.hasSequenceHeader(payload),
                         data: Data(payload), dtsNs: s.dts.map(ns)))
      }
    }
  }

  /// MPEG-1/2 and VC-1 pictures that start with a sequence header are where decoding can start.
  private static func hasSequenceHeader(_ b: UnsafeRawBufferPointer) -> Bool {
    let n = min(b.count - 3, 512)
    guard n > 0 else { return false }
    for i in 0..<n where b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && (b[i + 3] == 0xB3 || b[i + 3] == 0x0F) {
      return true
    }
    return false
  }

  /// The gathered access unit of a video stream.
  private func emitVideo(_ s: Stream) {
    guard !s.au.isEmpty, case .video(let codec) = s.payload else { return }
    let frameNs = s.track.defaultDurationNs ?? 41_708_333
    let packet: MediaPacket? = s.au.withUnsafeBytes { bytes in
      let units = AnnexB.units(bytes)
      guard !units.isEmpty else { return nil }
      if probing, s.track.codecPrivate == nil, s.params?.collect(bytes, units) == true,
         let record = s.params?.record() {
        s.track.codecPrivate = record
        s.params?.info?.apply(to: &s.track)
      }
      guard !probing else { return nil }
      let pts = s.auPts.map(ns) ?? (s.lastVideoNs.map { $0 + frameNs } ?? 0)
      s.lastVideoNs = pts
      return MediaPacket(track: s.pid, ptsNs: pts, durationNs: s.track.defaultDurationNs,
                         keyframe: VideoFrames.isKeyframe(bytes, units, codec: codec),
                         data: AnnexB.lengthPrefixed(bytes, units, codec: codec), dtsNs: s.auDts.map(ns) ?? pts)
    }
    if let packet { emit(packet) }
  }

  private func drainAudio(_ s: Stream, final: Bool) {
    guard let splitter = s.splitter else { return }
    while let frame = splitter.next(final: final) {
      if !s.seen {
        s.seen = true
        let h = frame.header
        // Blu-ray E-AC-3 starts with its AC-3 core frame: the stream type keeps it E-AC-3.
        if s.track.codecId != "A_EAC3" { s.track.codecId = h.codecId }
        s.track.sampleRate = h.sampleRate
        s.track.channels = h.channels
        s.track.codecPrivate = h.config
      }
      guard let pts = frame.ptsNs else { continue }
      emit(MediaPacket(track: s.pid, ptsNs: pts, durationNs: frame.header.durationNs, keyframe: true, data: frame.data))
    }
  }

  /// LATM / LOAS AAC: raw access units with the stream's AudioSpecificConfig.
  private func drainLatm(_ s: Stream) {
    while let frame = s.latm?.next() {
      if !s.seen {
        s.seen = true
        s.track.sampleRate = frame.sampleRate
        s.track.channels = frame.channels
        s.track.codecPrivate = frame.config
      }
      guard let pts = frame.ptsNs else { continue }
      emit(MediaPacket(track: s.pid, ptsNs: pts, durationNs: frame.durationNs, keyframe: true, data: frame.data))
    }
  }

  /// A TrueHD PES: the AC-3 frames Blu-ray interleaves for older players are dropped.
  private func emitTrueHd(_ s: Stream, _ payload: UnsafeRawBufferPointer) {
    var at = 0
    while case .frame(let h) = AudioFrameParser.header(.ac3, payload, at), at + h.length <= payload.count { at += h.length }
    guard at + 8 <= payload.count else { return }
    let rest = UnsafeRawBufferPointer(rebasing: payload[at...])
    if !s.seen {
      guard let major = TrueHdMajorSync.parse(Data(rest.prefix(64)), at: 4) else { return }
      s.seen = true
      s.track.sampleRate = Double(major.sampleRate)
      s.track.channels = min(major.bestSpeakers.count, 8)
    }
    guard let pts = s.pts else { return }
    emit(MediaPacket(track: s.pid, ptsNs: ns(pts), durationNs: nil, keyframe: true, data: Data(rest)))
  }

  /// A Blu-ray LPCM PES: its 4-byte header, then big-endian samples with odd channel counts padded
  /// to even; handed out as little-endian interleaved PCM of the real channels.
  private func emitBlurayPcm(_ s: Stream, _ payload: UnsafeRawBufferPointer) {
    guard payload.count > 4 else { return }
    let channelTable = [0, 1, 0, 2, 3, 3, 4, 4, 5, 6, 7, 8]
    let assignment = Int(payload[2] >> 4)
    let rateCode = Int(payload[2] & 0x0F)
    let bitsCode = Int(payload[3] >> 6)
    guard assignment < channelTable.count, channelTable[assignment] > 0, bitsCode >= 1 else { return }
    let channels = channelTable[assignment]
    let coded = (channels + 1) & ~1
    let bytes = bitsCode == 1 ? 2 : 3
    let rate: Double = rateCode == 4 ? 96000 : (rateCode == 5 ? 192000 : 48000)
    if !s.seen {
      s.seen = true
      s.track.sampleRate = rate
      s.track.channels = channels
      s.track.bitDepth = bytes * 8
    }
    let frames = (payload.count - 4) / (coded * bytes)
    guard frames > 0, let pts = s.pts else { return }
    var out = Data(count: frames * channels * bytes)
    out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
      var o = 0
      for f in 0..<frames {
        let frame = 4 + f * coded * bytes
        for c in 0..<channels {
          let sample = frame + c * bytes
          for k in 0..<bytes { dst[o + k] = payload[sample + bytes - 1 - k] }
          o += bytes
        }
      }
    }
    let duration = Int64(Double(frames) / rate * 1_000_000_000)
    emit(MediaPacket(track: s.pid, ptsNs: ns(pts), durationNs: duration, keyframe: true, data: out))
  }

  /// PGS segments: a presentation composition starts a display set, END closes it.
  private func gatherPgs(_ s: Stream, _ payload: UnsafeRawBufferPointer) {
    var i = 0
    while i + 3 <= payload.count {
      let type = payload[i]
      let size = Int(payload[i + 1]) << 8 | Int(payload[i + 2])
      let end = min(i + 3 + size, payload.count)
      if type == 0x16 {
        s.pgsSet.removeAll(keepingCapacity: true)
        s.pgsPts = s.pts
      }
      if s.pgsPts != nil { s.pgsSet.append(contentsOf: UnsafeRawBufferPointer(rebasing: payload[i..<end])) }
      if type == 0x80, let pts = s.pgsPts {
        emit(MediaPacket(track: s.pid, ptsNs: ns(pts), durationNs: nil, keyframe: true, data: Data(s.pgsSet)))
        s.pgsSet.removeAll(keepingCapacity: true)
        s.pgsPts = nil
      }
      i = end
    }
  }

  /// What is left of [s] at the end of the file.
  private func flush(_ s: Stream) {
    if s.synced {
      finishPes(s)
      s.synced = false
    }
    if case .video = s.payload {
      emitVideo(s)
      s.au.removeAll(keepingCapacity: true)
    }
    drainAudio(s, final: true)
  }

  // MARK: - Seeking

  private func rewind(to offset: Int64) {
    position = offset
    chunk = Data()
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    flushed = false
    for s in streams.values { s.reset() }
  }

  private func aligned(_ offset: Int64) -> Int64 {
    let clamped = max(firstPacket, min(offset, source.size - Int64(packetSize)))
    return firstPacket + (clamped - firstPacket) / Int64(packetSize) * Int64(packetSize)
  }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    let video = videoTrack ?? tracks.first { $0.kind == .video }?.number
    let pid = video ?? tracks.first?.number ?? -1
    guard ns > 0, durationNs > 0, pid >= 0 else {
      rewind(to: firstPacket)
      return
    }
    // A first guess from the average bitrate, then a bisection on the PID's times.
    let span = source.size - firstPacket
    var lo = firstPacket, hi = source.size
    let guess = aligned(firstPacket + Int64(Double(span) * Double(ns) / Double(durationNs)))
    if let t = firstTime(after: guess, pid: pid) {
      if t.ns <= ns { lo = guess } else { hi = guess }
    }
    var steps = 0
    while hi - lo > Int64(packetSize) * 512, steps < 40 {
      steps += 1
      let mid = aligned(lo + (hi - lo) / 2)
      guard let t = firstTime(after: mid, pid: pid), t.offset < hi else {
        hi = mid
        continue
      }
      if t.ns <= ns { lo = mid } else { hi = mid }
    }
    guard video != nil else {
      rewind(to: aligned(lo))
      return
    }
    // The last keyframe at or before the target: scan forward from a little before it, wider
    // until one turns up.
    let bytesPerSecond = Double(span) / (Double(durationNs) / 1_000_000_000)
    var back = Int64(max(bytesPerSecond * 3, 1_048_576))
    for _ in 0..<5 {
      let from = aligned(lo - back)
      if let key = lastKeyframe(from: from, upTo: ns, pid: pid) {
        rewind(to: key)
        return
      }
      if from == firstPacket { break }
      back *= 2
    }
    rewind(to: aligned(lo))
  }

  /// The first PES start with a time on [pid] at or after [offset] (within 2 MB).
  private func firstTime(after offset: Int64, pid: Int) -> (ns: Int64, offset: Int64)? {
    position = aligned(offset)
    chunk = Data()
    let limit = position + 2 * 1024 * 1024
    while position < limit {
      let at = position
      guard let found = withNextPacket({ p -> Int64? in
        let h = Self.header(p)
        guard h.pid == pid, h.start, !h.payload.isEmpty else { return nil }
        return Self.pesTimes(UnsafeRawBufferPointer(rebasing: p[h.payload]))?.pts
      }) else { return nil }
      if let found { return (ns(found), at) }
    }
    return nil
  }

  /// The offset of the last keyframe access unit of [pid] whose time is at or before [target],
  /// scanning from [from] until times pass the target.
  private func lastKeyframe(from: Int64, upTo target: Int64, pid: Int) -> Int64? {
    guard let s = streams[pid], case .video(let codec) = s.payload else { return nil }
    position = from
    chunk = Data()
    var best: Int64?
    var candidate: (offset: Int64, ns: Int64)?
    var prefix: [UInt8] = []
    var decided = true
    let limit = from + 256 * 1024 * 1024
    func decide() {
      guard let c = candidate, !decided else { return }
      decided = true
      let start = prefix.count > 9 ? 9 + Int(prefix[8]) : prefix.count
      guard start < prefix.count else { return }
      let key = prefix.withUnsafeBytes { all -> Bool in
        let body = UnsafeRawBufferPointer(rebasing: all[start...])
        return VideoFrames.isKeyframe(body, AnnexB.units(body), codec: codec)
      }
      if key, c.ns <= target { best = c.offset }
    }
    while position < limit {
      let at = position
      var passed = false
      let more: Void? = withNextPacket { p in
        let h = Self.header(p)
        guard h.pid == pid, !h.payload.isEmpty else { return }
        let payload = UnsafeRawBufferPointer(rebasing: p[h.payload])
        if h.start, let times = Self.pesTimes(payload) {
          decide()
          let t = ns(times.pts)
          if t > target {
            passed = true
            return
          }
          candidate = (at, t)
          prefix.removeAll(keepingCapacity: true)
          decided = false
        }
        if !decided {
          prefix.append(contentsOf: payload)
          if prefix.count >= 16 * 1024 { decide() }
        }
      }
      if more == nil || passed { break }
    }
    decide()
    return best
  }
}

private extension MediaTrack.Kind {
  var sortOrder: Int {
    switch self {
    case .video: return 0
    case .audio: return 1
    case .subtitle: return 2
    case .other: return 3
    }
  }
}
