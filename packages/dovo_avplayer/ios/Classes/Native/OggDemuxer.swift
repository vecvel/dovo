// OWNER: NAT-07
//
// Dovo's own Ogg reader (docs/v1.2/player/NATIVE_ENGINE.md, step 5a; RFC 3533 for the pages, and
// the Opus (RFC 7845), FLAC, Vorbis and Theora mappings):
//
// - Pages: capture pattern, header type (continued / first / last), granule position, serial
//   number and the lacing table; packets are rebuilt across pages per logical stream.
// - Streams are told by their first packet: Opus (OpusHead → codec private and pre-skip), FLAC
//   ("\x7FFLAC" → STREAMINFO), Vorbis and Theora (their three headers, kept in Xiph lacing as
//   Matroska stores them). Header packets are not handed out as media.
// - Times: a page's granule position is the end of its last packet; packets before it count back
//   by their own length (the Opus TOC, the FLAC frame header, the Vorbis block sizes of the
//   packet's mode and the previous one's, the Theora frame rate). On the last page the granule
//   ends the stream: what the final packets decode past it is marked as padding to cut.
// - Seeking: a bisection on page granules, with Opus pre-roll and the Theora keyframe the granule
//   names; the length comes from the last page's granule.
//
// Nothing is logged (rule 30).

import Foundation

final class OggDemuxer: MediaReader {
  let container = MediaContainer.ogg
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private enum Codec { case opus, flac, vorbis, theora, other }

  private final class Stream {
    let serial: UInt32
    var codec = Codec.other
    var track = MediaTrack()
    var headersLeft = 0
    var headers: [Data] = []
    var partial = Data()
    /// After a seek: a continued first page holds the tail of a packet that is dropped.
    var resync = false
    var rate: Double = 48000
    var keyframeShift = 0
    var frameNs: Int64 = 0
    var lastGranule: Int64 = -1
    /// Vorbis: the two block sizes, whether each mode uses the long one, the bits of a mode number,
    /// and the previous packet's block size (0: none yet, after the start or a seek).
    var vorbisBlocks = (short: 0, long: 0)
    var vorbisModeLong: [Bool] = []
    var vorbisModeBits = 0
    var previousBlock = 0

    init(serial: UInt32) { self.serial = serial }

    /// The time at granule [g] (for Theora, the time of the frame it names).
    func ns(granule g: Int64) -> Int64 {
      switch codec {
      case .theora:
        let frame = (g >> Int64(keyframeShift)) + (g & ((1 << Int64(keyframeShift)) - 1))
        return frame * frameNs
      default:
        // Opus pre-skip stays in: the player drops it as the track's codec delay, as for Matroska.
        return rate > 0 ? Int64(Double(g) / rate * 1_000_000_000) : 0
      }
    }

    /// A packet's length in samples (audio) or frames (Theora), when its codec tells.
    func length(_ p: Data) -> Int64? {
      guard let first = p.first else { return nil }
      switch codec {
      case .opus: return OggDemuxer.opusSamples(p)
      case .flac: return OggDemuxer.flacBlockSize(p)
      case .theora: return first & 0x80 == 0 ? 1 : nil
      case .vorbis: return vorbisLength(p)
      default: return nil
      }
    }

    /// The samples a Vorbis audio packet completes (section 4.3.8): from the previous block's
    /// centre to this one's, nothing for the first packet. Call once per packet, in order.
    private func vorbisLength(_ p: Data) -> Int64? {
      guard !vorbisModeLong.isEmpty, let first = p.first, first & 1 == 0 else { return nil }
      var mode = Int(first >> 1)
      if vorbisModeBits > 7, p.count > 1 { mode |= Int(p[p.startIndex + 1]) << 7 }
      mode &= (1 << vorbisModeBits) - 1
      guard mode < vorbisModeLong.count else { return nil }
      let block = vorbisModeLong[mode] ? vorbisBlocks.long : vorbisBlocks.short
      defer { previousBlock = block }
      return previousBlock == 0 ? 0 : Int64(previousBlock / 4 + block / 4)
    }

    /// Reads the block sizes and modes out of the identification and setup headers.
    func readVorbisModes() {
      guard headers.count == 3, let id = VorbisIdentification([UInt8](headers[0])),
            let setup = try? VorbisSetup([UInt8](headers[2]), identification: id), !setup.modes.isEmpty else { return }
      vorbisBlocks = (id.blocksize0, id.blocksize1)
      vorbisModeLong = setup.modes.map(\.long)
      vorbisModeBits = VorbisCodebook.ilog(setup.modes.count - 1)
    }
  }

  private struct Page {
    let offset: Int64
    let flags: UInt8
    let granule: Int64
    let serial: UInt32
    let lacing: [UInt8]
    let bodySize: Int
    var end: Int64 { offset + 27 + Int64(lacing.count) + Int64(bodySize) }
  }

  private let cursor: SourceCursor
  private var streams: [UInt32: Stream] = [:]
  private var mediaStart: Int64 = 0
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  /// After a seek the next page is found by its capture pattern.
  private var searchPage = false

  init?(source: MediaByteSource) {
    cursor = SourceCursor(source)
    guard cursor.peek(4) == Data("OggS".utf8) else { return nil }
    readHeaders()
    tracks = streams.values.filter { $0.codec != .other }.sorted { $0.serial < $1.serial }.map(\.track)
    guard !tracks.isEmpty else { return nil }
    readDuration()
    seekToStart()
  }

  // MARK: - Pages

  /// The page header at the cursor (the cursor moves to its body).
  private func readPage() -> Page? {
    let offset = cursor.position
    guard let h = cursor.read(27), h.starts(with: Array("OggS".utf8)), h[h.startIndex + 4] == 0 else { return nil }
    let count = Int(h[h.startIndex + 26])
    guard let lacing = cursor.read(count) else { return nil }
    let granule = Int64(bitPattern: Bytes.u64le(h, 6))
    return Page(offset: offset, flags: h[h.startIndex + 5], granule: granule, serial: Bytes.u32le(h, 14),
                lacing: [UInt8](lacing), bodySize: lacing.reduce(0) { $0 + Int($1) })
  }

  /// The next page at or after the cursor, searching for the capture pattern (after a seek).
  private func findPage(limit: Int64) -> Page? {
    while cursor.position < min(limit, cursor.size) {
      let start = cursor.position
      guard let window = cursor.peek(Int(min(65536, cursor.size - start))), window.count >= 27 else { return nil }
      let found: Int? = window.withUnsafeBytes { b in
        for i in 0...(b.count - 4) where b[i] == 0x4F && b[i + 1] == 0x67 && b[i + 2] == 0x67 && b[i + 3] == 0x53 {
          return i
        }
        return nil
      }
      guard let found else {
        cursor.seek(start + Int64(window.count) - 3)
        continue
      }
      cursor.seek(start + Int64(found))
      if let page = readPage() { return page }
      cursor.seek(start + Int64(found) + 1)
    }
    return nil
  }

  /// The packets a page completes (and the partial one it leaves, kept on the stream).
  private func packets(_ page: Page, _ s: Stream) -> [Data] {
    guard let body = cursor.read(page.bodySize) else { return [] }
    var out: [Data] = []
    var at = body.startIndex
    var size = 0
    var dropFirst = page.flags & 1 != 0 && s.resync
    s.resync = false
    if page.flags & 1 == 0 || dropFirst { s.partial.removeAll() }
    for lace in page.lacing {
      size += Int(lace)
      if lace < 255 {
        if !dropFirst {
          s.partial.append(body[at..<(at + size)])
          out.append(s.partial)
        }
        dropFirst = false
        s.partial = Data()
        at += size
        size = 0
      }
    }
    if size > 0, !dropFirst { s.partial.append(body[at..<(at + size)]) }
    return out
  }

  // MARK: - Headers

  private func readHeaders() {
    var pages = 0
    while pages < 500, let page = readPage() {
      pages += 1
      if page.flags & 2 != 0, streams[page.serial] == nil { streams[page.serial] = Stream(serial: page.serial) }
      guard let s = streams[page.serial] else {
        cursor.skip(Int64(page.bodySize))
        continue
      }
      for p in packets(page, s) {
        if s.headers.isEmpty {
          identify(s, p)
        } else if s.headersLeft > 0 {
          s.headers.append(p)
        }
        if s.headersLeft > 0 { s.headersLeft -= 1 }
      }
      if streams.values.allSatisfy({ $0.headersLeft == 0 }) {
        mediaStart = page.end
        break
      }
    }
    for s in streams.values where s.codec == .vorbis || s.codec == .theora {
      s.track.codecPrivate = Self.xiphLaced(s.headers)
      if s.codec == .vorbis { s.readVorbisModes() }
    }
  }

  private func identify(_ s: Stream, _ p: Data) {
    let b = [UInt8](p.prefix(64))
    s.headers = [p]
    var t = MediaTrack()
    t.number = Int(s.serial)
    func starts(_ text: String, at offset: Int = 0) -> Bool {
      let bytes = Array(text.utf8)
      return b.count >= offset + bytes.count && Array(b[offset..<(offset + bytes.count)]) == bytes
    }
    if starts("OpusHead"), b.count >= 19 {
      s.codec = .opus
      s.headersLeft = 2 // OpusHead, OpusTags
      t.kind = .audio
      t.codecId = "A_OPUS"
      t.codecPrivate = p
      t.channels = Int(b[9])
      t.sampleRate = 48000
      t.codecDelayNs = Int64(Bytes.u16le(b, 10)) * 1_000_000_000 / 48000
    } else if b.count >= 51, b[0] == 0x7F, starts("FLAC", at: 1), starts("fLaC", at: 9) {
      s.codec = .flac
      s.headersLeft = 1 + Bytes.u16be(b, 7)
      t.kind = .audio
      t.codecId = "A_FLAC"
      t.codecPrivate = p.subdata(in: (p.startIndex + 9)..<(p.startIndex + 51))
      let info = Array(b[17..<51])
      s.rate = Double(Int(info[10]) << 12 | Int(info[11]) << 4 | Int(info[12]) >> 4)
      t.sampleRate = s.rate
      t.channels = Int((info[12] >> 1) & 7) + 1
      t.bitDepth = Int((info[12] & 1) << 4 | info[13] >> 4) + 1
    } else if b.count >= 30, b[0] == 1, starts("vorbis", at: 1) {
      s.codec = .vorbis
      s.headersLeft = 3
      t.kind = .audio
      t.codecId = "A_VORBIS"
      t.channels = Int(b[11])
      s.rate = Double(Bytes.u32le(b, 12))
      t.sampleRate = s.rate
    } else if b.count >= 42, b[0] == 0x80, starts("theora", at: 1) {
      s.codec = .theora
      s.headersLeft = 3
      t.kind = .video
      t.codecId = "V_THEORA"
      t.width = Int(b[14]) << 16 | Int(b[15]) << 8 | Int(b[16])
      t.height = Int(b[17]) << 16 | Int(b[18]) << 8 | Int(b[19])
      let num = Bytes.u32be(b, 22), den = Bytes.u32be(b, 26)
      if num > 0, den > 0 {
        s.frameNs = Int64(Double(den) / Double(num) * 1_000_000_000)
        t.defaultDurationNs = s.frameNs
      }
      s.keyframeShift = Int((b[40] & 3) << 3 | b[41] >> 5)
    } else {
      s.codec = .other
      s.headersLeft = 0
    }
    if t.kind == .audio, streams.values.contains(where: { $0 !== s && $0.track.kind == .audio }) { t.isDefault = false }
    s.track = t
  }

  /// Headers in Matroska's Xiph lacing (count − 1, then each size but the last as 255-runs).
  private static func xiphLaced(_ headers: [Data]) -> Data? {
    guard headers.count == 3 else { return nil }
    var out = Data([2])
    for h in headers.dropLast() {
      var n = h.count
      while n >= 255 {
        out.append(255)
        n -= 255
      }
      out.append(UInt8(n))
    }
    for h in headers { out.append(h) }
    return out
  }

  // MARK: - Packet lengths

  /// Samples (48 kHz) in an Opus packet, from its TOC byte (RFC 6716 §3.1).
  static func opusSamples(_ p: Data) -> Int64? {
    guard let toc = p.first else { return nil }
    let config = Int(toc >> 3)
    let frame: Int // in 1/400 s units of 48 kHz: 120 samples
    switch config {
    case 0..<12: frame = [480, 960, 1920, 2880][config & 3]
    case 12..<16: frame = [480, 960][config & 1]
    default: frame = [120, 240, 480, 960][config & 3]
    }
    let frames: Int
    switch toc & 3 {
    case 0: frames = 1
    case 1, 2: frames = 2
    default:
      guard p.count > 1 else { return nil }
      frames = Int(p[p.startIndex + 1] & 0x3F)
    }
    return Int64(frame * frames)
  }

  /// The block size of a FLAC frame from its header.
  static func flacBlockSize(_ p: Data) -> Int64? {
    let b = [UInt8](p.prefix(16))
    guard b.count >= 6, b[0] == 0xFF, b[1] & 0xFE == 0xF8 else { return nil }
    let code = Int(b[2] >> 4)
    switch code {
    case 1: return 192
    case 2...5: return Int64(576 << (code - 2))
    case 8...15: return Int64(256 << (code - 8))
    case 6, 7:
      // After the UTF-8 coded frame / sample number.
      var ones = 0
      while ones < 8, b[4] & (0x80 >> ones) != 0 { ones += 1 }
      let at = 4 + max(ones, 1)
      guard at + (code == 6 ? 1 : 2) <= b.count else { return nil }
      return code == 6 ? Int64(b[at]) + 1 : Int64(Bytes.u16be(b, at)) + 1
    default: return nil
    }
  }

  // MARK: - Reading

  private func seekToStart() {
    cursor.seek(mediaStart)
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    for s in streams.values {
      s.partial = Data()
      s.resync = false
      s.lastGranule = -1
      s.previousBlock = 0
    }
    searchPage = false
  }

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      guard let page = searchPage ? findPage(limit: cursor.size) : readPage() else { return nil }
      searchPage = false
      guard let s = streams[page.serial], s.codec != .other else {
        cursor.skip(Int64(page.bodySize))
        continue
      }
      timePackets(packets(page, s), page, s)
    }
    let p = pending[pendingHead]
    pendingHead += 1
    return p
  }

  /// Times the packets a page completes: back from its granule by each packet's length.
  private func timePackets(_ list: [Data], _ page: Page, _ s: Stream) {
    let media = list.filter { p in
      guard let first = p.first else { return false }
      switch s.codec {
      case .vorbis: return first & 1 == 0
      case .theora: return first & 0x80 == 0
      case .opus: return !p.starts(with: Array("Opus".utf8))
      case .flac: return first == 0xFF
      case .other: return false
      }
    }
    guard !media.isEmpty else { return }
    let lengths = media.map { s.length($0) }
    var times = [Int64?](repeating: nil, count: media.count)
    var padding = [Int64](repeating: 0, count: media.count)
    let known = lengths.allSatisfy { $0 != nil }
    if page.granule >= 0, known, page.flags & 4 != 0, s.codec != .theora, s.lastGranule >= 0 {
      // The last page: its granule ends the stream, so what the packets decode past it is encoder
      // padding (Vorbis I section A.2, RFC 7845 section 4.4). Times count forward from the previous
      // page, the padding comes off the last packets.
      var start = s.lastGranule
      for i in media.indices {
        times[i] = s.ns(granule: start)
        start += lengths[i] ?? 0
      }
      var excess = start - page.granule
      for i in stride(from: media.count - 1, through: 0, by: -1) where excess > 0 {
        let cut = min(excess, lengths[i] ?? 0)
        padding[i] = cut
        excess -= cut
      }
    } else if page.granule >= 0, known {
      var end = page.granule
      for i in stride(from: media.count - 1, through: 0, by: -1) {
        end -= lengths[i] ?? 0
        times[i] = s.codec == .theora ? (s.ns(granule: page.granule) - Int64(media.count - 1 - i) * s.frameNs) : s.ns(granule: end)
      }
    } else if page.granule >= 0, s.lastGranule >= 0 {
      // Lengths unknown: spread the page's span evenly.
      let start = s.ns(granule: s.lastGranule), stop = s.ns(granule: page.granule)
      for i in media.indices { times[i] = start + (stop - start) * Int64(i) / Int64(media.count) }
    }
    if page.granule >= 0 { s.lastGranule = page.granule }
    for (i, p) in media.enumerated() {
      guard let pts = times[i] else { continue }
      let duration = lengths[i].map { s.codec == .theora ? s.frameNs : Int64(Double($0) / s.rate * 1_000_000_000) }
      let keyframe = s.codec == .theora ? (p.first ?? 0) & 0x40 == 0 : true
      var packet = MediaPacket(track: Int(s.serial), ptsNs: max(0, pts), durationNs: duration, keyframe: keyframe, data: p)
      if padding[i] > 0 { packet.discardPaddingNs = Int64(Double(padding[i]) / s.rate * 1_000_000_000) }
      pending.append(packet)
    }
  }

  // MARK: - Seeking and length

  /// The main stream: the video if there is one, else the first audio.
  private var mainStream: Stream? {
    streams.values.filter { $0.codec != .other }.sorted { ($0.track.kind == .video ? 0 : 1, $0.serial) < ($1.track.kind == .video ? 0 : 1, $1.serial) }.first
  }

  private func readDuration() {
    guard let main = mainStream else { return }
    let size = cursor.size
    var from = max(mediaStart, size - 65536)
    while from >= mediaStart {
      cursor.seek(from)
      var last: Int64?
      while let page = findPage(limit: size) {
        if page.serial == main.serial, page.granule >= 0 { last = page.granule }
        cursor.skip(Int64(page.bodySize))
      }
      if let last {
        durationNs = max(0, main.ns(granule: last))
        return
      }
      if from == mediaStart { return }
      from = max(mediaStart, from - 1_048_576)
    }
  }

  /// The first granule of [s] on a page starting at or after [offset], and that page's offset.
  private func granule(after offset: Int64, _ s: Stream) -> (granule: Int64, offset: Int64)? {
    cursor.seek(offset)
    let limit = offset + 4 * 1024 * 1024
    while let page = findPage(limit: limit) {
      cursor.skip(Int64(page.bodySize))
      if page.serial == s.serial, page.granule >= 0 { return (page.granule, page.offset) }
    }
    return nil
  }

  /// The offset of the last page of [s] that ends before [target] ns.
  private func bisect(_ target: Int64, _ s: Stream) -> Int64 {
    var lo = mediaStart, hi = cursor.size
    var best = mediaStart
    var steps = 0
    while hi - lo > 8192, steps < 48 {
      steps += 1
      let mid = lo + (hi - lo) / 2
      guard let found = granule(after: mid, s), found.offset < hi else {
        hi = mid
        continue
      }
      if s.ns(granule: found.granule) < target {
        lo = mid
        best = found.offset
      } else {
        hi = mid
      }
    }
    return best
  }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    guard ns > 0, let main = mainStream else {
      seekToStart()
      return
    }
    var target = ns
    if main.codec == .opus { target -= 80_000_000 } // decoder pre-roll
    var offset = bisect(target, main)
    if main.codec == .theora, main.keyframeShift > 0, let found = granule(after: offset, main) {
      // Back to the keyframe the granule names.
      let keyframe = found.granule >> Int64(main.keyframeShift)
      offset = bisect(keyframe * main.frameNs, main)
    }
    seekToStart()
    cursor.seek(offset)
    searchPage = true
    for s in streams.values { s.resync = true }
  }
}
