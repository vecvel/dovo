// OWNER: NAT-07
//
// Raw video streams (docs/v1.2/player/NATIVE_ENGINE.md, raw streams; framework in
// ElementaryStreams.swift):
//
// - Start-code streams: Annex B H.264 (.h264 / .264 / .avc), HEVC (.hevc / .h265 / .265), VVC
//   (.vvc / .266), MPEG-1/2 video (.m2v / .mpv) and MPEG-4 Part 2 (.m4v / .cmp). Access units are
//   cut where the codec says a new picture starts (a slice that starts a picture, or a parameter
//   set, delimiter or SEI after one; a sequence, GOP or picture header; a VOP). H.264 and HEVC get
//   their avcC / hvcC from the parameter sets and presentation times from the picture order counts
//   (PictureOrderCounter / PresentationReorder, as AVI does); MPEG-1/2 times come from the GOP and
//   each picture's temporal reference; MPEG-4 times from the VOL time base and each VOP's time.
// - IVF (VP8, VP9, AV1): 32-byte header, 12-byte frame headers with their own times.
// - AV1 OBU streams (.obu, Section 5 low-overhead format): one temporal unit per packet, cut at the
//   temporal delimiters; the av1C record is built from the sequence header, whose timing info
//   (when present) gives the frame rate.
// - YUV4MPEG2 (.y4m): planar pictures, size and rate from the stream header.
// - Raw VC-1 (.vc1), VC-1 in RCV (.rcv) and H.263 (.h263 / .263): ElementaryVc1H263.swift.
//
// Without a frame rate in the stream: 25 fps (29.97 for 480-line pictures), or the user's choice.
// Nothing is logged (rule 30).

import Foundation

enum ElementaryVideo {
  static func open(_ source: MediaByteSource, head h: [UInt8], extension ext: String,
                   reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    if h.count >= 32, h.starts(with: Array("DKIF".utf8)) { return IvfStream.open(source, head: h, reopen: reopen) }
    if h.starts(with: Array("YUV4MPEG2 ".utf8)) { return Y4mStream.open(source, head: h) }
    if ["obu"].contains(ext) || Av1Obus.looksLikeStream(h) {
      if let reader = Av1ObuStream.open(source, reopen: reopen) { return reader }
    }
    if let rcv = RcvStream.header(h), ext == "rcv" || rcv.timed { return RcvStream.open(source, header: rcv, reopen: reopen) }
    if ext == "vc1" || Vc1Stream.looksLike(h), let reader = Vc1Stream.open(source, reopen: reopen) { return reader }
    if let codec = StartCodeVideo.detect(h, extension: ext) { return StartCodeVideo.open(source, codec: codec, reopen: reopen) }
    if ["h263", "263", "h263p"].contains(ext) || H263Stream.firstPicture(h) == 0 { return H263Stream.open(source, head: h, reopen: reopen) }
    return nil
  }
}

// MARK: - Start-code streams

enum StartCodeCodec {
  case h264, hevc, vvc, mpeg12, mpeg4
}

/// The timing a start-code framer needs from the stream headers.
struct StartCodeTiming {
  var frameNs: Int64 = 40_000_000
  /// MPEG-4: the VOL's time resolution and increment bits.
  var timeResolution = 0
  var incrementBits = 1
}

final class StartCodeFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let codec: StartCodeCodec
  private let timing: StartCodeTiming
  private var offset: Int64 = 0
  private var frameIndex: Int64 = 0
  // MPEG-1/2: the display index of the current GOP's first picture.
  private var gopBase: Int64 = 0
  private var sawGop = false
  // MPEG-4: seconds of the time base (and the one before the last anchor, for B-VOPs).
  private var timeBase: Int64 = 0
  private var lastTimeBase: Int64 = 0
  /// H.264: the first macroblock of the last slice seen (-1: none in this unit yet).
  private var lastFirstMb = -1
  /// H.264 field pictures: the second field of a frame joins the first in one packet, as
  /// containers store them (and as the hardware decoder wants them).
  private var fields: H264Fields

  init(source: MediaByteSource, codec: StartCodeCodec, timing: StartCodeTiming, record: Data? = nil) {
    bytes = ForwardBytes(source)
    self.codec = codec
    self.timing = timing
    fields = H264Fields(record: codec == .h264 ? record : nil)
  }

  /// MPEG-2: the picture structure of the picture header at [p], from the picture coding
  /// extension after it (3, a frame, without one: MPEG-1).
  private func pictureStructure(after p: Int64) -> Int {
    var at = p
    for _ in 0..<4 {
      guard let n = bytes.nextStartCode(from: at + 3) else { return 3 }
      let b = Array(bytes.bytes(n + 3, 4))
      guard b.count == 4 else { return 3 }
      if b[0] == 0xB5, b[1] >> 4 == 8 { return Int(b[3] & 3) }
      if b[0] <= 0xAF || b[0] == 0xB3 || b[0] == 0xB8 { return 3 } // a slice or the next header: none
      at = n
    }
    return 3
  }

  /// The next H.264 picture's first slice after the start code at [p] (header NAL units before it
  /// skipped): its offset and first bytes, or nil.
  private func upcomingSlice(after p: Int64) -> (offset: Int64, bytes: ArraySlice<UInt8>)? {
    var at = p
    for _ in 0..<32 {
      guard let n = bytes.nextStartCode(from: at + 3) else { return nil }
      let b = bytes.bytes(n + 3, 40)
      guard let first = b.first else { return nil }
      let type = Int(first & 0x1F)
      if type == 1 || type == 2 || type == 5 { return b.count > 1 && b[b.startIndex + 1] & 0x80 != 0 ? (n, b) : nil }
      at = n
    }
    return nil
  }

  func restart(at point: ElementarySeekPoint) {
    lastFirstMb = -1
    if point.offset < 0 {
      offset = 0
      frameIndex = 0
      gopBase = 0
      sawGop = false
      timeBase = 0
      lastTimeBase = 0
    } else {
      offset = point.offset
      frameIndex = point.index
      gopBase = point.aux
      timeBase = point.aux >> 32
      lastTimeBase = point.aux & 0xFFFF_FFFF
      if codec == .mpeg4 { gopBase = 0 }
    }
  }

  private enum Role {
    /// Ends the unit being gathered when it already holds a picture.
    case header
    /// A picture's first slice (or VOP / picture header): ends a unit that holds a picture.
    case picture
    /// More of the current picture.
    case inside
  }

  /// What the start code at [p] is, from the bytes after it.
  private func role(_ b: ArraySlice<UInt8>) -> Role {
    guard let first = b.first else { return .inside }
    let at = b.startIndex
    switch codec {
    case .h264:
      let type = Int(first & 0x1F)
      switch type {
      case 1, 2, 5:
        // A slice (or a data partition A, which carries the slice header) starts a picture when
        // its first macroblock doesn't come after the previous slice's: slice 0 of the next
        // picture, also when the slices before it came in arbitrary order or one was lost.
        var r = BitReader(AnnexB.rbsp(b.dropFirst().prefix(8)))
        guard let firstMb = r.ue() else { return .inside }
        defer { lastFirstMb = firstMb }
        return lastFirstMb < 0 || firstMb <= lastFirstMb ? .picture : .inside
      // MVC's prefix, subset parameter set and extension slices (14, 15, 20) belong to the access
      // unit of the base view's picture: a multi-slice picture has a prefix before each slice.
      case 6, 7, 8, 9:
        lastFirstMb = -1
        return .header
      default: return .inside
      }
    case .hevc:
      let type = Int((first >> 1) & 0x3F)
      // NAL units of the other layers (multiview, frame packing as two layers, scalable) go with
      // the base layer's access unit.
      if b.count > 1, (first & 1) << 5 | b[at + 1] >> 3 != 0 { return .inside }
      if type <= 31 { return b.count > 2 && b[at + 2] & 0x80 != 0 ? .picture : .inside }
      if (32...35).contains(type) || type == 39 || (41...44).contains(type) || (48...55).contains(type) { return .header }
      return .inside
    case .vvc:
      guard b.count > 1, first & 0x3F == 0 else { return .inside }
      let type = Int(b[at + 1] >> 3)
      if type <= 11 { return b.count > 2 && b[at + 2] & 0x80 != 0 ? .picture : .inside }
      if type == 19 { return .picture }
      if [12, 13, 14, 15, 16, 17, 20, 23].contains(type) { return .header }
      return .inside
    case .mpeg12:
      if first == 0x00 { return .picture }
      if first == 0xB3 || first == 0xB8 { return .header }
      return .inside
    case .mpeg4:
      if first == 0xB6 { return .picture }
      if first == 0xB0 || first == 0xB5 || first == 0xB3 || first <= 0x2F { return .header }
      return .inside
    }
  }

  /// Whether this unit can start decoding, from a start code's bytes.
  private func isKey(_ b: ArraySlice<UInt8>) -> Bool {
    guard let first = b.first else { return false }
    let at = b.startIndex
    switch codec {
    case .h264:
      let type = Int(first & 0x1F)
      if type == 5 { return true }
      if type == 1 || type == 2, b.count > 2 {
        var r = BitReader(AnnexB.rbsp(b.dropFirst()))
        _ = r.ue()
        if let sliceType = r.ue() { return sliceType % 5 == 2 }
      }
      return false
    case .hevc: return (16...23).contains(Int((first >> 1) & 0x3F))
    case .vvc: return b.count > 1 && (7...10).contains(Int(b[at + 1] >> 3))
    case .mpeg12: return first == 0 && b.count > 2 && (b[at + 2] >> 3) & 7 == 1
    case .mpeg4: return first == 0xB6 && b.count > 1 && b[at + 1] >> 6 == 0
    }
  }

  func next() -> ElementaryFrame? {
    guard offset < bytes.size, let start = bytes.nextStartCode(from: offset) else { return nil }
    let point = ElementarySeekPoint(offset: start, ns: 0, index: frameIndex,
                                    aux: codec == .mpeg4 ? timeBase << 32 | (lastTimeBase & 0xFFFF_FFFF) : gopBase)
    var p = start
    var sawPicture = false
    var key = false
    var end = bytes.size
    var pictureNs: Int64?
    // H.264: the unit's first picture when it is a field, and where its second field starts.
    var firstField: H264Fields.Field?
    var secondField: Int64?
    // MPEG-2: the unit's first picture structure (1 top field, 2 bottom, 3 frame), and whether its
    // second field joined it.
    var firstStructure = 3
    var fieldsPaired = false
    while true {
      let info = bytes.bytes(p + 3, codec == .h264 ? 64 : 24)
      var r = role(info)
      if codec == .mpeg12, r == .picture {
        let structure = pictureStructure(after: p)
        if sawPicture, !fieldsPaired, firstStructure != 3, structure != 3, structure != firstStructure {
          // The second field of the frame: one packet holds both, as containers store them.
          r = .inside
          fieldsPaired = true
        } else if !sawPicture {
          firstStructure = structure
        }
      }
      // Everything up to the second field's first slice (its delimiter, parameter sets, SEI) and
      // that slice itself stay in the frame.
      if let second = secondField, p <= second { r = .inside }
      if sawPicture, r != .inside {
        // The second field of the frame (this slice, or the one behind a delimiter or SEI) stays
        // in this unit.
        let next = r == .picture ? (offset: p, bytes: info) : upcomingSlice(after: p)
        if let first = firstField, secondField == nil, let next, let field = fields.field(next.bytes), field.pairs(with: first) {
          secondField = next.offset
          if r == .picture { r = .inside }
        } else {
          end = p
          break
        }
      }
      if r == .picture {
        sawPicture = true
        key = isKey(info)
        pictureNs = time(info)
        if codec == .h264 { firstField = fields.field(info) }
      }
      header(info)
      guard let n = bytes.nextStartCode(from: p + 3) else { break }
      p = n
    }
    guard sawPicture || end > start else { return nil }
    offset = end
    let ns = pictureNs ?? frameIndex * timing.frameNs
    var at = point
    at.ns = ns
    frameIndex += 1
    return ElementaryFrame(offset: start, size: Int(end - start), ns: ns, durationNs: timing.frameNs, key: key && sawPicture,
                           point: at)
  }

  /// State the headers before a picture change (GOP header, MPEG-4 GOV).
  private func header(_ b: ArraySlice<UInt8>) {
    guard let first = b.first else { return }
    let a = Array(b)
    switch codec {
    case .h264 where first & 0x1F == 7:
      fields.addSps(Array(b))
    case .mpeg12 where first == 0xB8:
      gopBase = frameIndex
      sawGop = true
    case .mpeg4 where first == 0xB3 && a.count >= 4:
      // GOV: time code hours, minutes, marker, seconds.
      let v = Int(a[1]) << 16 | Int(a[2]) << 8 | Int(a[3])
      let hours = v >> 19 & 31, minutes = v >> 13 & 63, seconds = v >> 6 & 63
      timeBase = Int64(hours * 3600 + minutes * 60 + seconds)
      lastTimeBase = timeBase
    default:
      break
    }
  }

  /// A picture's presentation time from its header, where the codec stores one.
  private func time(_ b: ArraySlice<UInt8>) -> Int64? {
    let a = Array(b)
    switch codec {
    case .mpeg12:
      guard a.count >= 3, sawGop else { return nil }
      let temporalReference = Int64(a[1]) << 2 | Int64(a[2] >> 6)
      return (gopBase + temporalReference) * timing.frameNs
    case .mpeg4:
      guard timing.timeResolution > 0, a.count >= 6 else { return nil }
      var r = BitReader(Array(a.dropFirst()))
      guard let type = r.read(2) else { return nil }
      var modulo: Int64 = 0
      while r.read(1) == 1 { modulo += 1 }
      _ = r.read(1)
      guard let increment = r.read(timing.incrementBits) else { return nil }
      let seconds: Int64
      if type == 2 {
        seconds = lastTimeBase + modulo
      } else {
        lastTimeBase = timeBase
        timeBase += modulo
        seconds = timeBase
      }
      return seconds * 1_000_000_000 + Int64(increment) * 1_000_000_000 / Int64(timing.timeResolution)
    default:
      return nil
    }
  }
}

/// H.264 / HEVC access units rewritten to length-prefixed frames and put in presentation order.
final class NalVideoPacketizer: ElementaryPacketizer {
  private let codec: NalCodec
  private let frameNs: Int64
  private var current: MediaTrack
  private var counter: PictureOrderCounter
  private var reorder: PresentationReorder
  private var held: [(data: Data, key: Bool, format: MediaTrack?)] = []

  init(source: MediaByteSource, track: MediaTrack, codec: NalCodec, frameNs: Int64) {
    self.codec = codec
    self.frameNs = frameNs
    current = track
    counter = PictureOrderCounter(codec: codec, record: track.codecPrivate)
    reorder = PresentationReorder(codec: codec)
    super.init(source: source, track: track)
  }

  override func reset() {
    counter.forget()
    reorder.reset()
    held.removeAll()
  }

  override func packets(_ frame: ElementaryFrame, track number: Int) -> [MediaPacket] {
    guard frame.size > 0, frame.size < 256 << 20, let data = source.read(frame.offset, frame.size) else { return [] }
    let (out, key, picture, change) = data.withUnsafeBytes { raw -> (Data, Bool, PictureOrderCounter.Picture?, MediaTrack?) in
      let units = AnnexB.units(raw)
      var change: MediaTrack?
      if let c = VideoParameterSets.change(raw, units, codec: codec, current: current.codecPrivate) {
        current = current.reconfigured(record: c.record, info: c.info)
        if current.defaultDurationNs == nil { current.defaultDurationNs = frameNs }
        change = current
      }
      let picture = counter.picture(raw, units)
      return (AnnexB.lengthPrefixed(raw, units, codec: codec), VideoFrames.isKeyframe(raw, units, codec: codec), picture, change)
    }
    guard !out.isEmpty else { return [] }
    held.append((out, key, change))
    return release(reorder.push(picture, decodeIndex: frame.point.index), track: number)
  }

  override func flush() -> [MediaPacket] { release(reorder.flush(), track: current.number) }

  private func release(_ indexes: [Int64], track number: Int) -> [MediaPacket] {
    var out: [MediaPacket] = []
    for (frame, display) in zip(held, indexes) {
      var p = MediaPacket(track: number, ptsNs: Bytes.mul(display, frameNs), durationNs: frameNs, keyframe: frame.key, data: frame.data)
      p.format = frame.format
      out.append(p)
    }
    held.removeFirst(min(indexes.count, held.count))
    return out
  }
}

enum StartCodeVideo {
  /// The codec of a start-code stream from its first start codes, with [ext] breaking ties.
  static func detect(_ h: [UInt8], extension ext: String) -> StartCodeCodec? {
    var codes: [Int] = []
    var i = 0
    while i + 4 < h.count, codes.count < 8 {
      if h[i] == 0, h[i + 1] == 0, h[i + 2] == 1 {
        codes.append(i + 3)
        i += 3
      } else {
        i += 1
      }
    }
    // A start-code stream begins with one (after leading zeros).
    guard let first = codes.first, h[0..<(first - 3)].allSatisfy({ $0 == 0 }) else { return nil }
    let c = h[first]
    switch ext {
    case "h264", "264", "avc", "jsv", "26l", "jvt": return .h264
    case "hevc", "h265", "265": return .hevc
    case "vvc", "266": return .vvc
    case "m2v", "mpv", "m1v": return .mpeg12
    case "m4v", "cmp": return c == 0xB0 || c == 0xB5 || c <= 0x2F || c == 0xB3 || c == 0xB6 ? .mpeg4 : nil
    default: break
    }
    if c == 0xB3 { return .mpeg12 }
    if c == 0xB0 || c == 0xB5 || (0x20...0x2F).contains(c) { return .mpeg4 }
    // NAL headers: forbidden bit clear; H.264 AUD / SPS, HEVC AUD / VPS.
    if c & 0x80 == 0 {
      if [9, 7].contains(Int(c & 0x1F)), c & 0x60 != 0 || c & 0x1F == 9 { return .h264 }
      if [35, 32].contains(Int((c >> 1) & 0x3F)), first + 1 < h.count, h[first + 1] == 1 { return .hevc }
    }
    return nil
  }

  static func open(_ source: MediaByteSource, codec: StartCodeCodec, reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    guard let head = source.read(0, Int(min(source.size, 4 << 20))) else { return nil }
    var track = MediaTrack()
    track.number = 1
    track.kind = .video
    var timing = StartCodeTiming()
    var nal: NalCodec?
    switch codec {
    case .h264, .hevc:
      let c: NalCodec = codec == .h264 ? .h264 : .hevc
      nal = c
      var sets = VideoParameterSets(codec: c)
      head.withUnsafeBytes { _ = sets.collect($0, AnnexB.units($0)) }
      guard let record = sets.record(), let info = sets.info else { return nil }
      track.codecId = c.codecId
      track.codecPrivate = record
      info.apply(to: &track)
      timing.frameNs = track.defaultDurationNs ?? ElementaryStreams.frameNs(rate: nil, width: track.width, height: track.height)
      if let o = ElementaryStreams.frameRateOverride, o > 1 { timing.frameNs = ElementaryStreams.frameNs(rate: o) }
    case .vvc:
      track.codecId = "V_VVC"
      timing.frameNs = ElementaryStreams.frameNs(rate: nil)
    case .mpeg12:
      guard let seq = mpegSequence([UInt8](head)) else { return nil }
      track.codecId = seq.mpeg2 ? "V_MPEG2" : "V_MPEG1"
      track.width = seq.width
      track.height = seq.height
      track.codecPrivate = seq.header
      if let dw = seq.displayWidth { track.displayWidth = dw; track.displayHeight = seq.height }
      timing.frameNs = ElementaryStreams.frameNs(rate: seq.rate, width: seq.width, height: seq.height)
    case .mpeg4:
      let b = [UInt8](head)
      guard let volAt = startCode(b, where: { (0x20...0x2F).contains($0) }) else { return nil }
      let buffer = M4vPacketBuffer()
      buffer.load(Data(b[(volAt + 1)..<min(b.count, volAt + 257)]))
      var r = M4vBitReader(buffer, from: 0)
      guard let vol = M4vVol.parse(&r) else { return nil }
      track.codecId = "V_MPEG4/ISO/ASP"
      track.width = vol.width
      track.height = vol.height
      if vol.parWidth != vol.parHeight, vol.width > 0 {
        track.displayWidth = vol.width * vol.parWidth / max(vol.parHeight, 1)
        track.displayHeight = vol.height
      }
      // Everything before the first VOP is the configuration.
      let firstVop = startCode(b, where: { $0 == 0xB6 }).map { $0 - 3 } ?? b.count
      track.codecPrivate = Data(b[0..<firstVop])
      timing.timeResolution = vol.timeResolution
      timing.incrementBits = vol.timeIncrementBits
      let rate = vol.fixedRate && vol.fixedIncrement > 0 ? Double(vol.timeResolution) / Double(vol.fixedIncrement) : nil
      timing.frameNs = ElementaryStreams.frameNs(rate: rate, width: vol.width, height: vol.height)
    }
    track.defaultDurationNs = timing.frameNs
    let (readSource, passSource) = ElementaryStreams.sources(source, reopen: reopen)
    let framer = StartCodeFramer(source: readSource, codec: codec, timing: timing, record: track.codecPrivate)
    let index = ElementarySeekIndex()
    let pass = StartCodeFramer(source: passSource, codec: codec, timing: timing, record: track.codecPrivate)
    var duration: Int64
    if source.size <= ElementaryStreams.smallFile {
      duration = index.buildNow(with: pass)
    } else {
      index.build(with: pass)
      // An estimate from the first frames until the pass is done.
      let probe = StartCodeFramer(source: readSource, codec: codec, timing: timing, record: track.codecPrivate)
      var frames = 0, bytes: Int64 = 0
      while frames < 120, let f = probe.next() {
        frames += 1
        bytes = f.offset + Int64(f.size)
      }
      duration = frames > 0 ? clampedInt64(Double(source.size) / Double(max(bytes, 1)) * Double(frames) * Double(timing.frameNs)) : 0
    }
    let packetizer: ElementaryPacketizer = nal.map {
      NalVideoPacketizer(source: readSource, track: track, codec: $0, frameNs: timing.frameNs)
    } ?? ElementaryPacketizer(source: readSource, track: track)
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: duration, framer: framer, index: index,
                                  packetizer: packetizer)
  }

  /// The offset of the byte after the first start code whose value passes [test].
  private static func startCode(_ b: [UInt8], where test: (UInt8) -> Bool) -> Int? {
    var i = 0
    while i + 3 < b.count {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
        if test(b[i + 3]) { return i + 3 }
        i += 3
      } else {
        i += 1
      }
    }
    return nil
  }

  struct MpegSequence {
    let width: Int
    let height: Int
    let rate: Double?
    let mpeg2: Bool
    let displayWidth: Int?
    /// The sequence header with its extensions (up to the first GOP or picture).
    let header: Data
  }

  /// The first MPEG-1/2 sequence header of [b].
  static func mpegSequence(_ b: [UInt8]) -> MpegSequence? {
    guard let at = startCode(b, where: { $0 == 0xB3 }), at + 8 <= b.count else { return nil }
    let width = Int(b[at + 1]) << 4 | Int(b[at + 2]) >> 4
    let height = Int(b[at + 2] & 0x0F) << 8 | Int(b[at + 3])
    let aspect = Int(b[at + 4] >> 4)
    let rateCode = Int(b[at + 4] & 0x0F)
    let rates: [Double] = [0, 24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60000.0 / 1001, 60]
    // The extension, if one follows: MPEG-2.
    var end = b.count
    var mpeg2 = false
    var i = at + 8
    while i + 3 < b.count {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
        let c = b[i + 3]
        if c == 0xB5, i + 4 < b.count, b[i + 4] >> 4 == 1 { mpeg2 = true }
        if c == 0xB8 || c == 0x00 {
          end = i
          break
        }
        i += 3
      } else {
        i += 1
      }
    }
    guard width > 0, height > 0 else { return nil }
    var displayWidth: Int?
    if mpeg2 {
      let ratio: Double? = [2: 4.0 / 3, 3: 16.0 / 9, 4: 2.21][aspect]
      if let ratio { displayWidth = Int((Double(height) * ratio).rounded()) }
    }
    if displayWidth == width { displayWidth = nil }
    return MpegSequence(width: width, height: height, rate: rateCode < rates.count && rateCode > 0 ? rates[rateCode] : nil,
                        mpeg2: mpeg2, displayWidth: displayWidth, header: Data(b[(at - 3)..<end]))
  }
}

// MARK: - IVF

final class IvfFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let headerSize: Int64
  private let scaleNs: Double
  private let keyTest: (ArraySlice<UInt8>) -> Bool
  private var offset: Int64
  private var index: Int64 = 0

  init(source: MediaByteSource, headerSize: Int64, scaleNs: Double, keyTest: @escaping (ArraySlice<UInt8>) -> Bool) {
    bytes = ForwardBytes(source)
    self.headerSize = headerSize
    self.scaleNs = scaleNs
    self.keyTest = keyTest
    offset = headerSize
  }

  func restart(at point: ElementarySeekPoint) {
    offset = point.offset < 0 ? headerSize : point.offset
    index = point.offset < 0 ? 0 : point.index
  }

  func next() -> ElementaryFrame? {
    guard offset + 12 <= bytes.size, let size = bytes.u32le(offset) else { return nil }
    let head = Array(bytes.bytes(offset + 4, 8))
    guard head.count == 8, size > 0, offset + 12 + Int64(size) <= bytes.size else { return nil }
    var pts: Int64 = 0
    for k in (0..<8).reversed() { pts = pts << 8 | Int64(head[k]) }
    let ns = clampedInt64(Double(pts) * scaleNs)
    // The next frame's time gives this one's length.
    var duration = clampedInt64(scaleNs)
    let after = offset + 12 + Int64(size)
    if after + 12 <= bytes.size {
      let n = Array(bytes.bytes(after + 4, 8))
      var nextPts: Int64 = 0
      for k in (0..<8).reversed() { nextPts = nextPts << 8 | Int64(n[k]) }
      if nextPts > pts { duration = clampedInt64(Double(nextPts) * scaleNs - Double(pts) * scaleNs) }
    }
    let key = keyTest(bytes.bytes(offset + 12, min(size, 256)))
    let point = ElementarySeekPoint(offset: offset, ns: ns, index: index)
    var f = ElementaryFrame(offset: offset, size: 12 + size, ns: ns, durationNs: duration, key: key, point: point)
    f.strip = 12
    offset = after
    index += 1
    return f
  }
}

enum IvfStream {
  static func open(_ source: MediaByteSource, head h: [UInt8], reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    let headerSize = Int64(Bytes.u16le(h, 6))
    let fourCC = String(bytes: h[8..<12], encoding: .isoLatin1) ?? ""
    let rate = Bytes.u32le(h, 16), scale = Bytes.u32le(h, 20)
    guard headerSize >= 32, rate > 0, scale > 0 else { return nil }
    var track = MediaTrack()
    track.number = 1
    track.kind = .video
    track.width = Bytes.u16le(h, 12)
    track.height = Bytes.u16le(h, 14)
    let scaleNs = Double(scale) / Double(rate) * 1e9
    var keyTest: (ArraySlice<UInt8>) -> Bool
    switch fourCC.uppercased() {
    case "VP80":
      track.codecId = "V_VP8"
      keyTest = { $0.first.map { $0 & 1 == 0 } ?? false }
    case "VP90":
      track.codecId = "V_VP9"
      keyTest = { Vp9Header.isKeyframe(Array($0)) }
    case "AV01":
      track.codecId = "V_AV1"
      keyTest = { Av1Obus.isKeyTemporalUnit(Array($0)) }
    default:
      track.codecId = "V_MS/VFW/" + fourCC
      keyTest = { _ in true }
    }
    // The frame rate the header gives, as the default frame length.
    track.defaultDurationNs = clampedInt64(scaleNs)
    if let o = ElementaryStreams.frameRateOverride, o > 1 { track.defaultDurationNs = ElementaryStreams.frameNs(rate: o) }
    if track.codecId == "V_AV1", headerSize + 12 <= source.size,
       let size = source.read(headerSize, 4).map({ Bytes.u32le($0, 0) }), size > 0,
       let first = source.read(headerSize + 12, Int(min(Int64(size), source.size - headerSize - 12))) {
      if let seq = Av1Obus.sequenceHeader([UInt8](first)) {
        track.codecPrivate = seq.av1C
        if track.width == 0 { (track.width, track.height) = (seq.width, seq.height) }
      }
    }
    let (readSource, passSource) = ElementaryStreams.sources(source, reopen: reopen)
    let framer = IvfFramer(source: readSource, headerSize: headerSize, scaleNs: scaleNs, keyTest: keyTest)
    let index = ElementarySeekIndex()
    let pass = IvfFramer(source: passSource, headerSize: headerSize, scaleNs: scaleNs, keyTest: keyTest)
    var duration: Int64
    if source.size <= ElementaryStreams.smallFile {
      duration = index.buildNow(with: pass)
    } else {
      index.build(with: pass)
      duration = Int64(Bytes.u32le(h, 24)) &* clampedInt64(scaleNs)
    }
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: duration, framer: framer, index: index,
                                  packetizer: ElementaryPacketizer(source: readSource, track: track))
  }
}

/// The start of a VP9 uncompressed header.
enum Vp9Header {
  static func isKeyframe(_ b: [UInt8]) -> Bool {
    var r = BitReader(b)
    guard r.read(2) == 2, let low = r.read(1), let high = r.read(1) else { return false }
    if low == 1 && high == 1 { _ = r.read(1) }
    guard r.read(1) == 0 else { return false } // show_existing_frame
    return r.read(1) == 0
  }
}

// MARK: - AV1

/// AV1 OBUs (Section 5): headers, the sequence header and the av1C record.
enum Av1Obus {
  struct Obu {
    let type: Int
    /// Where the OBU (its header) starts.
    let start: Int
    /// The payload's range in the buffer.
    let payload: Range<Int>
  }

  /// The OBUs of a buffer in the low-overhead format (each with a size field); stops at the first
  /// one without.
  static func parse(_ b: [UInt8]) -> [Obu] {
    var out: [Obu] = []
    var i = 0
    while i < b.count {
      let h = b[i]
      guard h & 0x80 == 0 else { break }
      let type = Int(h >> 3 & 0x0F)
      let extended = h & 0x04 != 0, hasSize = h & 0x02 != 0
      var at = i + 1 + (extended ? 1 : 0)
      guard hasSize, let (size, used) = leb128(b, at) else { break }
      at += used
      guard at <= b.count else { break }
      // A cut-off last OBU keeps what there is of its payload (its header is enough to classify).
      out.append(Obu(type: type, start: i, payload: at..<min(at + size, b.count)))
      guard at + size <= b.count else { break }
      i = at + size
    }
    return out
  }

  static func leb128(_ b: [UInt8], _ at: Int) -> (Int, Int)? {
    var value = 0
    for k in 0..<8 {
      guard at + k < b.count else { return nil }
      value |= Int(b[at + k] & 0x7F) << (7 * k)
      if b[at + k] & 0x80 == 0 { return (value, k + 1) }
    }
    return nil
  }

  /// Whether [h] starts with a temporal delimiter OBU (an .obu stream).
  static func looksLikeStream(_ h: [UInt8]) -> Bool {
    h.count >= 2 && h[0] == 0x12 && h[1] == 0x00
  }

  /// A temporal unit holding a key frame (a sequence header and a key frame header).
  static func isKeyTemporalUnit(_ b: [UInt8]) -> Bool {
    let obus = parse(b)
    guard obus.contains(where: { $0.type == 1 }) else { return false }
    var reduced = false
    if let sequence = obus.first(where: { $0.type == 1 }), let first = b[sequence.payload].first { reduced = first & 0x08 != 0 }
    for o in obus where o.type == 3 || o.type == 6 {
      if reduced { return true }
      guard let first = b[o.payload].first else { return false }
      // show_existing_frame (1), frame_type (2): 0 is KEY_FRAME.
      return first & 0x80 == 0 && (first >> 5) & 3 == 0
    }
    return false
  }

  struct SequenceHeader {
    let av1C: Data
    let width: Int
    let height: Int
    /// From the timing info, when present.
    let frameRate: Double?
  }

  /// The first sequence header among [b]'s OBUs.
  static func sequenceHeader(_ b: [UInt8]) -> SequenceHeader? {
    guard let obu = parse(b).first(where: { $0.type == 1 }) else { return nil }
    let payload = Array(b[obu.payload])
    var r = BitReader(payload)
    func bits(_ n: Int) -> Int { r.read(n) ?? 0 }
    let profile = bits(3)
    _ = bits(1) // still_picture
    let reduced = bits(1) == 1
    var level = 0, tier = 0
    var rate: Double?
    if reduced {
      level = bits(5)
    } else {
      let timing = bits(1) == 1
      var decoderModel = false
      var bufferDelayLength = 0
      if timing {
        let units = bits(32), scale = bits(32)
        if bits(1) == 1 { _ = uvlc(&r) }
        if units > 0, scale > 0 { rate = Double(scale) / Double(units) }
        decoderModel = bits(1) == 1
        if decoderModel {
          bufferDelayLength = bits(5) + 1
          _ = bits(32)
          _ = bits(5)
          _ = bits(5)
        }
      }
      let displayDelay = bits(1) == 1
      let points = bits(5) + 1
      for k in 0..<points {
        _ = bits(12)
        let l = bits(5)
        let t = l > 7 ? bits(1) : 0
        if k == 0 { (level, tier) = (l, t) }
        if decoderModel, bits(1) == 1 {
          _ = bits(bufferDelayLength)
          _ = bits(bufferDelayLength)
          _ = bits(1)
        }
        if displayDelay, bits(1) == 1 { _ = bits(4) }
      }
    }
    let widthBits = bits(4) + 1, heightBits = bits(4) + 1
    let width = bits(widthBits) + 1, height = bits(heightBits) + 1
    var orderHint = false
    if !reduced, bits(1) == 1 { _ = bits(4); _ = bits(3) }
    _ = bits(3) // 128x128, filter intra, intra edge
    if !reduced {
      _ = bits(4) // interintra, masked, warped, dual filter
      orderHint = bits(1) == 1
      if orderHint { _ = bits(2) }
      var screen = 2
      if bits(1) == 0 { screen = bits(1) }
      if screen > 0, bits(1) == 0 { _ = bits(1) }
      if orderHint { _ = bits(3) }
    }
    _ = bits(3) // superres, cdef, restoration
    // color_config
    let high = bits(1) == 1
    var twelve = false
    if profile == 2, high { twelve = bits(1) == 1 }
    let mono = profile == 1 ? false : bits(1) == 1
    var primaries = 2, transfer = 2, matrix = 2
    if bits(1) == 1 {
      primaries = bits(8)
      transfer = bits(8)
      matrix = bits(8)
    }
    var subX = 1, subY = 1, position = 0
    if mono {
      _ = bits(1)
    } else if primaries == 1, transfer == 13, matrix == 0 {
      subX = 0
      subY = 0
    } else {
      _ = bits(1) // color_range
      switch profile {
      case 0: (subX, subY) = (1, 1)
      case 1: (subX, subY) = (0, 0)
      default:
        if twelve {
          subX = bits(1)
          subY = subX == 1 ? bits(1) : 0
        } else {
          (subX, subY) = (1, 0)
        }
      }
      if subX == 1, subY == 1 { position = bits(2) }
    }
    var record: [UInt8] = [0x81, UInt8(profile << 5 | level & 0x1F)]
    record.append(UInt8(tier << 7 | (high ? 1 : 0) << 6 | (twelve ? 1 : 0) << 5 | (mono ? 1 : 0) << 4 | subX << 3 | subY << 2 | position))
    record.append(0)
    // The sequence header OBU itself as the configOBUs, with its size field.
    record += Array(b[obu.start..<obu.payload.upperBound])
    return SequenceHeader(av1C: Data(record), width: width, height: height, frameRate: rate)
  }

  private static func uvlc(_ r: inout BitReader) -> Int {
    var zeros = 0
    while r.read(1) == 0, zeros < 32 { zeros += 1 }
    guard zeros < 32 else { return 0 }
    return (1 << zeros) - 1 + (r.read(zeros) ?? 0)
  }
}

/// Temporal units of a low-overhead OBU stream, cut at the temporal delimiters.
final class Av1ObuFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let frameNs: Int64
  private var offset: Int64 = 0
  private var index: Int64 = 0

  init(source: MediaByteSource, frameNs: Int64) {
    bytes = ForwardBytes(source)
    self.frameNs = frameNs
  }

  func restart(at point: ElementarySeekPoint) {
    offset = max(point.offset, 0)
    index = point.offset < 0 ? 0 : point.index
  }

  /// The OBU header at [at]: type and total length.
  private func obu(at at: Int64) -> (type: Int, length: Int64)? {
    let h = Array(bytes.bytes(at, 10))
    guard let first = h.first, first & 0x80 == 0, first & 0x02 != 0 else { return nil }
    let header = first & 0x04 != 0 ? 2 : 1
    guard let (size, used) = Av1Obus.leb128(h, header) else { return nil }
    return (Int(first >> 3 & 0x0F), Int64(header + used + size))
  }

  func next() -> ElementaryFrame? {
    let start = offset
    guard start < bytes.size else { return nil }
    var at = start
    var first = true
    while at < bytes.size, let o = obu(at: at) {
      if o.type == 2, !first { break }
      first = false
      at += o.length
    }
    guard at > start else { return nil }
    offset = min(at, bytes.size)
    let size = Int(offset - start)
    let key = Av1Obus.isKeyTemporalUnit(Array(bytes.bytes(start, min(size, 4096))))
    let ns = index * frameNs
    let point = ElementarySeekPoint(offset: start, ns: ns, index: index)
    index += 1
    return ElementaryFrame(offset: start, size: size, ns: ns, durationNs: frameNs, key: key, point: point)
  }
}

enum Av1ObuStream {
  static func open(_ source: MediaByteSource, reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    guard let head = source.read(0, Int(min(source.size, 1 << 20))) else { return nil }
    guard let seq = Av1Obus.sequenceHeader([UInt8](head)) else { return nil }
    var track = MediaTrack()
    track.number = 1
    track.kind = .video
    track.codecId = "V_AV1"
    track.codecPrivate = seq.av1C
    track.width = seq.width
    track.height = seq.height
    let frameNs = ElementaryStreams.frameNs(rate: seq.frameRate, width: seq.width, height: seq.height)
    track.defaultDurationNs = frameNs
    let (readSource, passSource) = ElementaryStreams.sources(source, reopen: reopen)
    let index = ElementarySeekIndex()
    let pass = Av1ObuFramer(source: passSource, frameNs: frameNs)
    var duration: Int64 = 0
    if source.size <= ElementaryStreams.smallFile { duration = index.buildNow(with: pass) } else { index.build(with: pass) }
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: duration,
                                  framer: Av1ObuFramer(source: readSource, frameNs: frameNs), index: index,
                                  packetizer: ElementaryPacketizer(source: readSource, track: track))
  }
}

// MARK: - YUV4MPEG2

final class Y4mFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let start: Int64
  private let frameBytes: Int
  private let frameNs: Int64
  private var offset: Int64
  private var index: Int64 = 0

  init(source: MediaByteSource, start: Int64, frameBytes: Int, frameNs: Int64) {
    bytes = ForwardBytes(source, chunk: max(1 << 20, frameBytes + 256))
    self.start = start
    self.frameBytes = frameBytes
    self.frameNs = frameNs
    offset = start
  }

  /// Frames have a fixed size once their "FRAME" line (usually without parameters) is known.
  func point(atNs ns: Int64, firstLine: Int) -> ElementarySeekPoint {
    let k = max(0, ns / max(frameNs, 1))
    return ElementarySeekPoint(offset: start + k * Int64(frameBytes + firstLine), ns: k * frameNs, index: k)
  }

  func restart(at point: ElementarySeekPoint) {
    offset = point.offset < 0 ? start : point.offset
    index = point.offset < 0 ? 0 : point.index
  }

  func next() -> ElementaryFrame? {
    let line = Array(bytes.bytes(offset, 256))
    guard line.starts(with: Array("FRAME".utf8)), let newline = line.firstIndex(of: 0x0A) else { return nil }
    let data = offset + Int64(newline + 1)
    guard data + Int64(frameBytes) <= bytes.size else { return nil }
    let ns = index * frameNs
    let point = ElementarySeekPoint(offset: offset, ns: ns, index: index)
    var f = ElementaryFrame(offset: offset, size: newline + 1 + frameBytes, ns: ns, durationNs: frameNs, key: true, point: point)
    f.strip = newline + 1
    offset = data + Int64(frameBytes)
    index += 1
    return f
  }
}

enum Y4mStream {
  static func open(_ source: MediaByteSource, head h: [UInt8]) -> MediaReader? {
    guard let newline = h.firstIndex(of: 0x0A) else { return nil }
    let fields = String(decoding: h[10..<newline], as: UTF8.self).split(separator: " ")
    var width = 0, height = 0
    var rate: Double?
    var colour = "420jpeg"
    var aspect: (Int, Int)?
    var interlace = "p"
    for f in fields {
      guard let tag = f.first else { continue }
      let value = String(f.dropFirst())
      switch tag {
      case "W": width = Int(value) ?? 0
      case "H": height = Int(value) ?? 0
      case "F":
        let p = value.split(separator: ":").compactMap { Double($0) }
        if p.count == 2, p[1] > 0 { rate = p[0] / p[1] }
      case "C": colour = value
      case "A":
        let p = value.split(separator: ":").compactMap { Int($0) }
        if p.count == 2, p[0] > 0, p[1] > 0 { aspect = (p[0], p[1]) }
      case "I": interlace = value
      default: break
      }
    }
    guard width > 0, height > 0 else { return nil }
    // Bytes per picture for the chroma layout (and 16-bit samples for the "p10" and the like).
    let wide = colour.contains("p") && !colour.hasPrefix("420jpeg") && !colour.hasPrefix("420mpeg2") && !colour.hasPrefix("420paldv")
    let sample = wide ? 2 : 1
    let luma = width * height
    let chroma: Int
    if colour.hasPrefix("444") {
      chroma = 2 * luma
    } else if colour.hasPrefix("422") {
      chroma = 2 * ((width + 1) / 2) * height
    } else if colour.hasPrefix("mono") {
      chroma = 0
    } else if colour.hasPrefix("411") {
      chroma = 2 * ((width + 3) / 4) * height
    } else {
      chroma = 2 * ((width + 1) / 2) * ((height + 1) / 2)
    }
    let frameBytes = (luma + chroma) * sample
    var track = MediaTrack()
    track.number = 1
    track.kind = .video
    track.codecId = "V_UNCOMPRESSED/Y4M"
    track.codecPrivate = Data(colour.utf8)
    track.width = width
    track.height = height
    track.interlaced = interlace == "p" ? 2 : (interlace == "t" || interlace == "b" ? 1 : 0)
    track.fieldOrder = interlace == "t" ? 1 : (interlace == "b" ? 6 : 0)
    if let (n, d) = aspect, n != d {
      track.displayWidth = width * n / d
      track.displayHeight = height
    }
    let frameNs = ElementaryStreams.frameNs(rate: rate, width: width, height: height)
    track.defaultDurationNs = frameNs
    let start = Int64(newline + 1)
    let framer = Y4mFramer(source: source, start: start, frameBytes: frameBytes, frameNs: frameNs)
    let lineLength = 6
    let frames = (source.size - start) / Int64(frameBytes + lineLength)
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: frames * frameNs, framer: framer, index: nil,
                                  directSeek: { framer.point(atNs: $0, firstLine: lineLength) },
                                  packetizer: ElementaryPacketizer(source: source, track: track))
  }
}
