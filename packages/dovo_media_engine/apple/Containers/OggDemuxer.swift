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
// - Chains (RFC 3533 §4: logical bitstream groups one after another, as internet radio dumps and
//   joined files have them): local files up to 1 GB and links up to 64 MB are walked page by page for
//   each link's start, end and length, so the duration covers them all and a seek lands in the
//   right one. A link's streams take over the first link's track numbers by kind and run on from
//   where the link before ended; a stream configured differently (another rate, channel count,
//   codec) brings a new format with its first packet. Larger files find their links while reading.
//
// Nothing is logged (rule 30).

import Foundation

final class OggDemuxer: MediaReader {
  let container = MediaContainer.ogg
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private enum Codec {
    case opus, flac, vorbis, theora, vp8, other

    /// Video: one picture per packet, timed in frames.
    var isVideo: Bool { self == .theora || self == .vp8 }
  }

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
    /// Whether a media page of this stream was timed since its start or the last seek.
    var mediaSeen = false
    /// Vorbis: the two block sizes, whether each mode uses the long one, the bits of a mode number,
    /// and the previous packet's block size (0: none yet, after the start or a seek).
    var vorbisBlocks = (short: 0, long: 0)
    var vorbisModeLong: [Bool] = []
    var vorbisModeBits = 0
    var previousBlock = 0
    /// A new configuration (the next link's) for the first packet.
    var format: MediaTrack?

    init(serial: UInt32) { self.serial = serial }

    func takeFormat() -> MediaTrack? {
      defer { format = nil }
      return format
    }

    /// The time at granule [g] (for Theora, the time of the frame it names).
    func ns(granule g: Int64) -> Int64 {
      switch codec {
      case .theora:
        let frame = (g >> Int64(keyframeShift)) + (g & ((1 << Int64(keyframeShift)) - 1))
        return Bytes.mul(frame, frameNs)
      case .vp8:
        // The VP8 mapping keeps in the granule's top 32 bits the frames shown up to the end of the
        // page's last frame: that frame starts one earlier.
        return Bytes.mul(max(0, (g >> 32) - 1), frameNs)
      default:
        // Opus pre-skip stays in: the player drops it as the track's codec delay, as for Matroska.
        return rate > 0 ? Bytes.ns(Double(g) / rate * 1_000_000_000) : 0
      }
    }

    /// A packet's length in samples (audio) or frames (Theora), when its codec tells.
    func length(_ p: Data) -> Int64? {
      guard let first = p.first else { return nil }
      switch codec {
      case .opus: return OggDemuxer.opusSamples(p)
      case .flac: return OggDemuxer.flacBlockSize(p)
      case .theora: return first & 0x80 == 0 ? 1 : nil
      case .vp8: return 1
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

  /// One logical bitstream group of a chained file: where it starts and ends, and its place on the
  /// timeline.
  private struct Link {
    let start: Int64
    let end: Int64
    let startNs: Int64
    let durationNs: Int64
  }

  private let cursor: SourceCursor
  /// The current link's streams.
  private var streams: [UInt32: Stream] = [:]
  /// Where the current link's media starts (after its headers).
  private var mediaStart: Int64 = 0
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  /// After a seek the next page is found by its capture pattern.
  private var searchPage = false

  // Chaining.
  /// The links of a chained file (empty for a single link, or when the file is a long link whose
  /// pages aren't walked; later links are then found while reading).
  private var links: [Link] = []
  private var currentLink = 0
  /// The current link's start on the timeline, added to every time.
  private var linkOffsetNs: Int64 = 0
  /// Where the current link ends (the file's end when unknown).
  private var linkEnd: Int64 = 0
  /// The end of the last packet handed out (a link found while reading starts there).
  private var lastEndNs: Int64 = 0
  /// Track numbers by kind, in the first link's order: later links' streams take them over.
  private var kindNumbers: [MediaTrack.Kind: [Int]] = [:]
  /// The configuration the player has for each track number.
  private var activeTracks: [Int: MediaTrack] = [:]
  /// Links are walked page by page at open for local files up to 1 GB and links up to 64 MB.
  private static let walkLimit: (file: Int64, link: Int64) = (1 << 30, 64 << 20)

  init?(source: MediaByteSource) {
    cursor = SourceCursor(source)
    guard cursor.peek(4) == Data("OggS".utf8) else { return nil }
    readHeaders()
    tracks = streams.values.filter { $0.codec != .other }.sorted { $0.serial < $1.serial }.map(\.track)
    guard !tracks.isEmpty else { return nil }
    for t in tracks {
      kindNumbers[t.kind, default: []].append(t.number)
      activeTracks[t.number] = t
    }
    linkEnd = cursor.size
    if isChained(), cursor.size <= (source is FileByteSource ? Self.walkLimit.file : Self.walkLimit.link) { walkLinks() }
    if links.count > 1, let last = links.last {
      durationNs = Bytes.add(last.startNs, last.durationNs)
      linkEnd = links[0].end
    } else {
      links = []
      readDuration()
    }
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

  /// Whether [page]'s CRC-32 (polynomial 0x04C11DB7, no reflection, over the whole page with its
  /// checksum field zeroed; RFC 3533 section 6) matches the one it carries.
  private func intact(_ page: Page) -> Bool {
    let length = 27 + page.lacing.count + page.bodySize
    guard let data = cursor.source.read(page.offset, length), data.count == length else { return false }
    return data.withUnsafeBytes { raw -> Bool in
      let b = raw.bindMemory(to: UInt8.self)
      let stored = UInt32(b[22]) | UInt32(b[23]) << 8 | UInt32(b[24]) << 16 | UInt32(b[25]) << 24
      var crc: UInt32 = 0
      for i in 0..<length {
        let byte = i >= 22 && i < 26 ? 0 : b[i]
        crc = crc << 8 ^ Self.crcTable[Int(UInt8(truncatingIfNeeded: crc >> 24) ^ byte)]
      }
      return crc == stored
    }
  }

  private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
    var r = UInt32(i) << 24
    for _ in 0..<8 { r = r & 0x8000_0000 != 0 ? r << 1 ^ 0x04C1_1DB7 : r << 1 }
    return r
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
      // The first media page when every stream's headers ended on a first page.
      if page.flags & 2 == 0, !streams.isEmpty, streams.values.allSatisfy({ $0.headersLeft == 0 }) {
        mediaStart = page.offset
        break
      }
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
      // Every stream's first page comes before any other page (RFC 3533 §4): a first page still
      // means more streams may follow (a VP8 stream needs one header, its audio three).
      if page.flags & 2 == 0, streams.values.allSatisfy({ $0.headersLeft == 0 }) {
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
        s.frameNs = Bytes.ns(Double(den) / Double(num) * 1_000_000_000)
        t.defaultDurationNs = s.frameNs
      }
      s.keyframeShift = Int((b[40] & 3) << 3 | b[41] >> 5)
    } else if b.count >= 26, b[0] == 0x4F, starts("VP80", at: 1), b[5] == 1 {
      // VP8 in Ogg: a stream header (size, aspect, frame rate); a comment header may follow.
      s.codec = .vp8
      s.headersLeft = 1
      t.kind = .video
      t.codecId = "V_VP8"
      t.width = Int(Bytes.u16be(b, 8))
      t.height = Int(Bytes.u16be(b, 10))
      let num = Bytes.u32be(b, 18), den = Bytes.u32be(b, 22)
      if num > 0, den > 0 {
        s.frameNs = Bytes.ns(Double(den) / Double(num) * 1_000_000_000)
        t.defaultDurationNs = s.frameNs
      }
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
    if currentLink != 0 { enterLink(at: 0) }
    resetReading()
    cursor.seek(mediaStart)
  }

  /// Forgets partial packets and pending output (before reading from a new place).
  private func resetReading() {
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    for s in streams.values {
      s.partial = Data()
      s.resync = false
      s.lastGranule = -1
      s.mediaSeen = false
      s.previousBlock = 0
    }
    searchPage = false
    lastEndNs = linkOffsetNs
  }

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      // A damaged page header: reading goes on at the next page (the partial packets of every
      // stream are dropped, as after a seek), as the reference reader does, instead of ending.
      let before = cursor.position
      var page = searchPage ? findPage(limit: cursor.size) : readPage()
      if page == nil, !searchPage {
        cursor.seek(before + 1)
        page = findPage(limit: cursor.size)
        if page != nil { for s in streams.values { s.resync = true } }
      }
      guard let page else { return nil }
      searchPage = false
      if page.flags & 2 != 0, streams[page.serial] == nil {
        // The next link of a chain: its own streams, headers and timeline from here.
        enterLink(at: page.offset)
        // A damaged first page whose stream the headers don't take would be entered again and
        // again: reading goes on after it instead.
        cursor.seek(streams[page.serial] != nil && mediaStart > page.offset ? mediaStart : page.end)
        continue
      }
      guard let s = streams[page.serial], s.codec != .other else {
        cursor.skip(Int64(page.bodySize))
        continue
      }
      // A page whose checksum fails carries damaged packets (decoded, they are noise): it is
      // dropped with the packet it continues and the one it leaves open.
      guard intact(page) else {
        cursor.skip(Int64(page.bodySize))
        s.partial.removeAll()
        s.resync = true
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
      case .vp8: return !(first == 0x4F && p.starts(with: Array("OVP80".utf8)))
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
    if page.granule >= 0, known, page.flags & 4 != 0, !s.codec.isVideo {
      // The last page: its granule ends the stream, so what the packets decode past it is encoder
      // padding (Vorbis I section A.2, RFC 7845 section 4.4). Times count forward from the previous
      // page, the padding comes off the last packets. When the stream is this one page (or a seek
      // landed on it), the packets end at the granule: one that is more than they hold starts the
      // stream later than zero (A.2), it doesn't add samples.
      let total = lengths.reduce(Int64(0)) { $0 + ($1 ?? 0) }
      var start = s.mediaSeen && s.lastGranule >= 0 ? s.lastGranule : max(0, page.granule - total)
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
        times[i] = s.codec.isVideo ? Bytes.add(s.ns(granule: page.granule), -Bytes.mul(Int64(media.count - 1 - i), s.frameNs)) : s.ns(granule: end)
      }
    } else if page.granule < 0, known, s.lastGranule >= 0, !s.codec.isVideo {
      // Packets end on a page without a granule (early Vorbis encoders wrote -1 there): they are
      // timed forward from where the last packet ended.
      var start = s.lastGranule
      for i in media.indices {
        times[i] = s.ns(granule: start)
        start = Bytes.add(start, lengths[i] ?? 0)
      }
      s.lastGranule = start
    } else if page.granule >= 0, s.lastGranule >= 0 {
      // Lengths unknown: spread the page's span evenly.
      let start = s.ns(granule: s.lastGranule), stop = s.ns(granule: page.granule)
      let span = Double(stop) - Double(start)
      for i in media.indices { times[i] = Bytes.add(start, Bytes.ns(span * Double(i) / Double(media.count))) }
    }
    if page.granule >= 0 { s.lastGranule = page.granule }
    s.mediaSeen = true
    for (i, p) in media.enumerated() {
      guard let pts = times[i] else { continue }
      let duration = lengths[i].map { s.codec.isVideo ? s.frameNs : Bytes.ns(Double($0) / s.rate * 1_000_000_000) }
      let keyframe: Bool
      switch s.codec {
      case .theora: keyframe = (p.first ?? 0) & 0x40 == 0
      case .vp8: keyframe = (p.first ?? 1) & 1 == 0
      default: keyframe = true
      }
      let at = Bytes.add(linkOffsetNs, max(0, pts))
      lastEndNs = max(lastEndNs, Bytes.add(at, duration ?? 0))
      var packet = MediaPacket(track: s.track.number, ptsNs: at, durationNs: duration, keyframe: keyframe, data: p,
                               format: s.takeFormat())
      if padding[i] > 0 { packet.discardPaddingNs = Bytes.ns(Double(padding[i]) / s.rate * 1_000_000_000) }
      // A later link's audio starts where the link before ended: its pre-skip is cut there.
      if linkOffsetNs > 0, !s.codec.isVideo { packet.trimBeforeNs = linkOffsetNs }
      pending.append(packet)
    }
  }

  // MARK: - Chains

  /// Whether the file's last page belongs to a stream the first link doesn't have.
  private func isChained() -> Bool {
    cursor.seek(max(0, cursor.size - 65536))
    var last: UInt32?
    while let page = findPage(limit: cursor.size) {
      last = page.serial
      cursor.skip(Int64(page.bodySize))
    }
    return last.map { streams[$0] == nil } ?? false
  }

  /// Walks every page header once: a group of BOS pages after other pages starts a link; each
  /// link's length is its main stream's last granule (Opus without its pre-skip).
  private func walkLinks() {
    var list: [Link] = []
    var start: Int64 = 0
    var identified: [UInt32: Stream] = [:]
    var last: [UInt32: Int64] = [:]
    var previousBos = false
    func close(at end: Int64) {
      let main = identified.values.filter { $0.codec != .other }
        .min { ($0.track.kind == .video ? 0 : 1, $0.serial) < ($1.track.kind == .video ? 0 : 1, $1.serial) }
      var length: Int64 = 0
      if let main, let g = last[main.serial] {
        length = max(0, Bytes.add(main.ns(granule: g), -(main.codec == .opus ? main.track.codecDelayNs : 0)))
      }
      let startNs = list.last.map { Bytes.add($0.startNs, $0.durationNs) } ?? 0
      list.append(Link(start: start, end: end, startNs: startNs, durationNs: length))
    }
    cursor.seek(0)
    while list.count < 4096 {
      guard let page = readPage() ?? findPage(limit: cursor.size) else { break }
      let bos = page.flags & 2 != 0
      if bos, !previousBos, page.offset > start {
        close(at: page.offset)
        start = page.offset
        identified.removeAll()
        last.removeAll()
      }
      if bos, let body = cursor.read(page.bodySize) {
        let s = Stream(serial: page.serial)
        identify(s, body)
        identified[page.serial] = s
      } else {
        cursor.skip(Int64(page.bodySize))
      }
      if page.granule >= 0 { last[page.serial] = page.granule }
      previousBos = bos
    }
    close(at: cursor.size)
    links = list
  }

  /// Makes the link whose first page is at [offset] the current one: its streams and headers, its
  /// place on the timeline, and the first link's track numbers for its streams (a stream whose
  /// configuration differs from what the player has brings a new format with its first packet).
  private func enterLink(at offset: Int64) {
    if let index = links.firstIndex(where: { $0.start == offset }) {
      currentLink = index
      linkOffsetNs = links[index].startNs
      linkEnd = links[index].end
    } else if offset == 0 {
      currentLink = 0
      linkOffsetNs = 0
      linkEnd = cursor.size
    } else {
      // Found while reading a file whose links weren't walked: it starts where the last one ended.
      currentLink = -1
      linkOffsetNs = lastEndNs
      linkEnd = cursor.size
    }
    streams.removeAll()
    cursor.seek(offset)
    readHeaders()
    var free = kindNumbers
    for s in streams.values.sorted(by: { $0.serial < $1.serial }) where s.codec != .other {
      guard let number = free[s.track.kind]?.first else {
        s.codec = .other // a kind the first link didn't have: no track for it
        continue
      }
      free[s.track.kind]?.removeFirst()
      let wasDefault = activeTracks[number]?.isDefault ?? s.track.isDefault
      s.track.number = number
      s.track.isDefault = wasDefault
      if let active = activeTracks[number], Self.differs(active, s.track) {
        s.format = s.track
        activeTracks[number] = s.track
      }
    }
  }

  private static func differs(_ a: MediaTrack, _ b: MediaTrack) -> Bool {
    a.codecId != b.codecId || a.codecPrivate != b.codecPrivate || a.sampleRate != b.sampleRate
      || a.channels != b.channels || a.width != b.width || a.height != b.height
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
    // A chained file whose links weren't walked: its last link's pages hold other serials, so the
    // walk back stops after 16 MB rather than reading the whole file.
    let floor = max(mediaStart, size - 16 * 1024 * 1024)
    while from >= floor {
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
      if from == floor { return }
      from = max(floor, from - 1_048_576)
    }
  }

  /// The first granule of [s] on a page starting at or after [offset], and that page's offset.
  private func granule(after offset: Int64, _ s: Stream) -> (granule: Int64, offset: Int64)? {
    cursor.seek(offset)
    let limit = min(offset + 4 * 1024 * 1024, linkEnd)
    while let page = findPage(limit: limit) {
      cursor.skip(Int64(page.bodySize))
      if page.serial == s.serial, page.granule >= 0 { return (page.granule, page.offset) }
    }
    return nil
  }

  /// The offset of the last page of [s] that ends before [target] ns.
  private func bisect(_ target: Int64, _ s: Stream) -> Int64 {
    var lo = mediaStart, hi = linkEnd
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
    // A chained file: the link the target falls in, then a bisection inside it.
    if !links.isEmpty, ns > 0 {
      let index = links.lastIndex { $0.startNs <= ns } ?? 0
      if index != currentLink { enterLink(at: links[index].start) }
    } else if currentLink != 0 {
      // Links found while reading: only the first one's place is known.
      enterLink(at: 0)
    }
    guard ns > 0, let main = mainStream else {
      seekToStart()
      return
    }
    var target = Bytes.add(ns, -linkOffsetNs)
    if main.codec == .opus { target -= 80_000_000 } // decoder pre-roll
    var offset = bisect(target, main)
    if main.codec == .theora, main.keyframeShift > 0, let found = granule(after: offset, main) {
      // Back to the keyframe the granule names.
      let keyframe = found.granule >> Int64(main.keyframeShift)
      offset = bisect(Bytes.mul(keyframe, main.frameNs), main)
    }
    resetReading()
    cursor.seek(offset)
    searchPage = true
    for s in streams.values { s.resync = true }
  }
}
