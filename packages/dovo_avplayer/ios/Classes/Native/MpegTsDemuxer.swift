// OWNER: NAT-07
//
// Dovo's own MPEG transport stream reader (docs/v1.2/player/NATIVE_ENGINE.md, step 5a): broadcast
// and camera `.ts` / `.mts` files and Blu-ray `.m2ts` (ISO/IEC 13818-1; BDAV adds a 4-byte arrival
// time stamp before each 188-byte packet, so packets are 192 bytes; 204-byte packets with FEC
// bytes work too).
//
// - Programme: the PAT names the first programme's PMT; the PMT lists the elementary streams, typed
//   by stream_type and their descriptors (registration, AC-3 / E-AC-3 / DTS / AAC, language, Dolby
//   Vision, DVB subtitling, teletext). Both tables are watched while reading: a new PMT version or
//   stream list (a broadcast's next programme, joined recordings) keeps the streams it still lists, and a stream on a new PID takes
//   over the track of a vanished one of the same kind; its configuration goes out as a new format
//   with its first packet. Every PMT version is kept with where it started, so a seek reads the
//   programme that was on air there.
// - PES: payloads are reassembled per PID, with PTS / DTS (33-bit, 90 kHz) made relative to the
//   file's first time; wraps past 2^33 are undone against the time read before (reading on) or the
//   byte position's predicted time (after a jump), so recordings of any length keep counting up.
// - Video: H.264 and HEVC access units are rewritten from Annex B to 4-byte length-prefixed NAL
//   units, and the avcC / hvcC record is built from the first parameter sets, so VideoToolbox and
//   the MP4 writer take them as they take Matroska's. A keyframe whose SPS is new (another
//   resolution) brings a new format. HDR SEI messages and Dolby Vision RPUs of the first frames
//   fill the track's colour (VideoStreamSignals).
// - Audio: ADTS AAC, AC-3, E-AC-3 (Blu-ray: AC-3 core plus E-AC-3 extension), MPEG audio and DTS /
//   DTS-HD are split into frames (AudioFraming); a lasting change of rate, channels or AAC config
//   brings a new format. TrueHD packets lose the AC-3 frames Blu-ray interleaves with them; Blu-ray
//   LPCM is unpacked to little-endian PCM; LATM / LOAS AAC becomes raw AAC with its
//   AudioSpecificConfig (LatmFraming).
// - Subtitles: PGS segments are gathered into display sets, one packet each, as Matroska stores
//   them; DVB subtitle PES packets (ETSI EN 300 743) pass whole to NativeDvbSubtitleDecoder;
//   teletext subtitle pages (ETSI EN 300 472 / ETS 300 706) are decoded here into UTF-8 text, one
//   track per page the teletext descriptor lists, each packet showing until the next.
// - Probe: PAT and PMT, then the start of the file until every audio and video stream has shown
//   its format (4 MB at most); a stream still silent is looked for with 1 MB ranged reads further
//   in, so a link costs a few small requests rather than one long one.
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
    case dvbSubtitle
    case teletext([TeletextSubtitleDecoder.PageAddress])
    /// Opus access units, each behind its control header.
    case opus
    case raw
  }

  /// One elementary stream as a PMT lists it.
  private struct Entry {
    let pid: Int
    let payload: Payload
    var track: MediaTrack
    /// Teletext: the tracks of the pages after the first.
    var extraTracks: [MediaTrack] = []
  }

  /// One elementary stream's reassembly state.
  private final class Stream {
    let pid: Int
    var payload: Payload
    var track: MediaTrack
    var extraTracks: [MediaTrack]
    /// The codec id the PMT gave (the track's may be refined by the first frame).
    let declaredCodec: String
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
    var signals: VideoStreamSignals?
    /// The time of the last picture and the latest time any picture had (with B-pictures the last
    /// one in stream order is often not the latest): an untimed picture comes after the latest.
    var lastVideoNs: Int64?
    var latestVideoNs: Int64?
    var splitter: AudioFrameSplitter?
    var latm: LatmFramer?
    // PGS: the display set being gathered.
    var pgsSet: [UInt8] = []
    var pgsPts: Int64?
    var teletext: TeletextSubtitleDecoder?
    /// Raw 90 kHz times of the first PES packets (probe).
    var seen = false
    var probeTimes: [Int64] = []
    /// What the player had for this track before this stream took it over (a new PMT): a format
    /// goes out once this stream's own configuration is known and differs.
    var previous: MediaTrack?
    /// A new configuration for the next packet.
    var format: MediaTrack?
    /// Consecutive audio frames whose header differs from the track's.
    var changedFrames = 0

    init(_ entry: Entry) {
      pid = entry.pid
      payload = entry.payload
      track = entry.track
      extraTracks = entry.extraTracks
      declaredCodec = entry.track.codecId
      switch entry.payload {
      case .framed(let kind): splitter = AudioFrameSplitter(kind: kind)
      case .video(let codec): params = VideoParameterSets(codec: codec)
      case .latm: latm = LatmFramer()
      case .teletext(let pages): teletext = TeletextSubtitleDecoder(pages: pages)
      default: break
      }
    }

    /// Opus: where the next access unit starts, and units of PES without a time waiting for one.
    var opusNextNs: Int64?
    var opusHeld: [(data: Data, samples: Int, padding: Int64)] = []

    func reset() {
      opusNextNs = nil
      opusHeld.removeAll()
      pes.removeAll(keepingCapacity: true)
      synced = false
      headerParsed = false
      au.removeAll(keepingCapacity: true)
      auPts = nil
      auDts = nil
      lastVideoNs = nil
      latestVideoNs = nil
      splitter?.reset()
      latm?.reset()
      pgsSet.removeAll(keepingCapacity: true)
      pgsPts = nil
      teletext?.reset()
      changedFrames = 0
    }

    /// The pending format, handed out once.
    func takeFormat() -> MediaTrack? {
      defer { format = nil }
      return format
    }

    /// The track number of teletext page [index].
    func pageTrack(_ index: Int) -> Int { index == 0 ? track.number : extraTracks[index - 1].number }
  }

  private var streams: [Int: Stream] = [:]
  /// The first PTS, 90 kHz: every time is relative to it.
  private var base: Int64 = 0
  private var probing = true

  // Programme tables.
  private var pmtPid = -1
  private var pmtIdentity = -1
  private var sections: [Int: [UInt8]] = [:]
  /// Every PMT version seen, with the offset where it took over (the first at the file start).
  private var programs: [(offset: Int64, identity: Int, entries: [Entry])] = []
  /// The PIDs that ever carried each track number, and what each PID carried (seeking).
  private var trackPids: [Int: Set<Int>] = [:]
  private var pidPayloads: [Int: Payload] = [:]

  // Reading.
  private var position: Int64
  private var chunk = Data()
  private var chunkStart: Int64 = 0
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  private var flushed = false

  private static let chunkPackets = 512
  private static let ptsMask: Int64 = (1 << 33) - 1
  /// The 90 kHz clock wraps every 2^33 ticks (26.5 hours).
  private static let wrapTicks: Int64 = 1 << 33

  /// Bytes per 90 kHz tick, measured while probing (0: unknown); picks the wrap after a jump.
  private var bytesPerTick: Double = 0
  private var probeFirst: (offset: Int64, raw: Int64)?
  private var probeLast: (offset: Int64, raw: Int64)?
  /// The last time read and its unwrapped value (ticks since the base): reading on, each time is
  /// unwrapped against the one before, so recordings longer than 13 hours keep counting up.
  private var lastTime: (raw: Int64, ticks: Int64)?
  /// Where the read position jumped (a seek, the tail, a bisection step): the time the byte
  /// position predicts, which picks the wrap of the first time read there.
  private var expectedTicks: Int64?
  private static let probeStart: Int64 = 4 * 1024 * 1024
  private static let probeWindow: Int64 = 1024 * 1024
  private static let teletextShownNs: Int64 = 12_000_000_000
  /// The codec id of a private data stream whose frames are still to tell what it is.
  private static let privateCodec = "A_PRIVATE"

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
    // The probe filled the first programme's tracks: later restores of it start from them.
    if !programs.isEmpty {
      programs[0].entries = programs[0].entries.map { e in
        guard let s = streams[e.pid] else { return e }
        var copy = e
        copy.track = s.track
        return copy
      }
    }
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

  /// The PSI section that ends in this packet of [h]'s PID, when one does.
  private func section(_ h: Header, _ p: UnsafeRawBufferPointer) -> [UInt8]? {
    var bytes = UnsafeRawBufferPointer(rebasing: p[h.payload])
    if h.start {
      let pointer = Int(bytes[0])
      guard pointer + 1 < bytes.count else {
        sections[h.pid] = nil
        return nil
      }
      bytes = UnsafeRawBufferPointer(rebasing: bytes[(1 + pointer)...])
      sections[h.pid] = [UInt8](bytes)
    } else if sections[h.pid] != nil {
      sections[h.pid]?.append(contentsOf: bytes)
    } else {
      return nil
    }
    guard let s = sections[h.pid], s.count >= 3 else { return nil }
    let length = 3 + (Int(s[1] & 0x0F) << 8 | Int(s[2]))
    guard s.count >= length else {
      if s.count > 4096 { sections[h.pid] = nil }
      return nil
    }
    sections[h.pid] = nil
    return Array(s[0..<length])
  }

  /// Reads the PAT and the first programme's PMT from the start of the file.
  private func readProgram() -> Bool {
    var packets = 0
    while packets < 50_000 {
      packets += 1
      let done: Bool? = withNextPacket { p in
        let h = Self.header(p)
        guard h.pid == 0 || h.pid == pmtPid, !h.payload.isEmpty, let table = section(h, p) else { return false }
        if h.pid == 0 {
          if let pid = Self.parsePat(table) { pmtPid = pid }
          return false
        }
        guard let (identity, entries) = pmtEntries(table), !entries.isEmpty else { return false }
        pmtIdentity = identity
        programs = [(firstPacket, identity, entries)]
        for e in entries { streams[e.pid] = Stream(e) }
        noteTracks()
        return true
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

  /// The PMT's identity (its version and stream list) and its streams (numbered by PID, as at open).
  private func pmtEntries(_ s: [UInt8]) -> (Int, [Entry])? {
    guard s.count >= 16, s[0] == 0x02 else { return nil }
    let version = Int(s[5] >> 1) & 0x1F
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
    var entries: [Entry] = []
    var audioCount = 0
    while i + 5 <= s.count - 4 {
      let type = Int(s[i])
      let pid = Int(s[i + 1] & 0x1F) << 8 | Int(s[i + 2])
      let infoLength = Int(s[i + 3] & 0x0F) << 8 | Int(s[i + 4])
      let descriptors = Array(s[(i + 5)..<min(i + 5 + infoLength, s.count - 4)])
      i += 5 + infoLength
      guard !entries.contains(where: { $0.pid == pid }),
            let (payload, kind, codecId) = Self.classify(type, descriptors, hdmv: hdmv) else { continue }
      var t = MediaTrack()
      t.number = pid
      t.kind = kind
      t.codecId = codecId
      t.language = Self.language(descriptors)
      var extra: [MediaTrack] = []
      if kind == .audio {
        t.isDefault = audioCount == 0
        audioCount += 1
      }
      switch payload {
      case .video(.hevc):
        t.dolbyVision = Self.dolbyVision(descriptors, track: t)
      case .opus:
        guard let head = Self.opusHead(descriptors) else { continue }
        t.codecPrivate = Data(head)
        t.channels = Int(head[9])
        t.sampleRate = 48000
      case .dvbSubtitle:
        // The first language's composition and ancillary pages, as Matroska's S_DVBSUB keeps them.
        if let body = Self.descriptorTags(descriptors).first(where: { $0.tag == 0x59 })?.body, body.count >= 8 {
          let b = Array(body)
          t.language = Self.languageCode(b[0..<3]) ?? t.language
          t.codecPrivate = Data([b[4], b[5], b[6], b[7], b[3]])
        }
        t.isDefault = false
      case .teletext(let pages):
        guard !pages.isEmpty else { continue }
        t.isDefault = false
        t.language = pages[0].language ?? t.language
        t.name = pages[0].hearingImpaired ? "SDH" : nil
        for (k, page) in pages.enumerated().dropFirst() {
          var extraTrack = t
          extraTrack.number = pid | k << 13
          extraTrack.language = page.language
          extraTrack.name = page.hearingImpaired ? "SDH" : nil
          extra.append(extraTrack)
        }
      default:
        if kind == .subtitle { t.isDefault = false }
      }
      entries.append(Entry(pid: pid, payload: payload, track: t, extraTracks: extra))
    }
    // The version and the streams: joined recordings repeat version numbers with other streams.
    var identity = Hasher()
    identity.combine(version)
    for e in entries {
      identity.combine(e.pid)
      identity.combine(e.track.codecId)
    }
    return (identity.finalize(), entries)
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

  private static func languageCode(_ bytes: ArraySlice<UInt8>) -> String? {
    guard bytes.count >= 3, let code = String(bytes: bytes.prefix(3), encoding: .ascii), code != "und",
          code.allSatisfy({ $0.isLetter }) else { return nil }
    return code.lowercased()
  }

  private static func language(_ d: [UInt8]) -> String? {
    descriptorTags(d).first(where: { $0.tag == 0x0A }).flatMap { languageCode($0.body) }
  }

  /// The Dolby Vision video stream descriptor (tag 0xB0) as a configuration record, for a stream
  /// whose base layer is in this PID and that has no enhancement layer (profile 7 plays its base).
  private static func dolbyVision(_ d: [UInt8], track: MediaTrack) -> (type: String, record: Data)? {
    guard let body = descriptorTags(d).first(where: { $0.tag == 0xB0 })?.body, body.count >= 4 else { return nil }
    let b = Array(body)
    let bits = Int(b[2]) << 8 | Int(b[3])
    let profile = bits >> 9, level = (bits >> 3) & 0x3F
    let rpu = bits & 4 != 0, el = bits & 2 != 0, bl = bits & 1 != 0
    guard rpu, bl, !el else { return nil }
    let compatibility = b.count >= 5 ? Int(b[4] >> 4) : 0
    return (profile > 7 ? "dvvC" : "dvcC",
            DolbyVisionRecords.record(profile: profile, level: level, compatibility: compatibility))
  }

  /// Teletext subtitle pages of a teletext descriptor (tag 0x56, or 0x46 for VBI teletext).
  private static func teletextPages(_ d: [UInt8]) -> [TeletextSubtitleDecoder.PageAddress] {
    var pages: [TeletextSubtitleDecoder.PageAddress] = []
    for (tag, body) in descriptorTags(d) where tag == 0x56 || tag == 0x46 {
      let b = Array(body)
      var i = 0
      while i + 5 <= b.count {
        let type = Int(b[i + 3] >> 3)
        let magazine = Int(b[i + 3] & 7)
        if type == 2 || type == 5 {
          pages.append(TeletextSubtitleDecoder.PageAddress(magazine: magazine == 0 ? 8 : magazine, page: Int(b[i + 4]),
                                                          language: languageCode(b[i..<(i + 3)]),
                                                          hearingImpaired: type == 5))
        }
        i += 5
      }
    }
    return pages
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
        case 0x59: return (.dvbSubtitle, .subtitle, "S_DVBSUB")
        case 0x56, 0x46: return (.teletext(teletextPages(d)), .subtitle, TeletextSubtitleDecoder.codecId)
        case 0x05:
          switch String(bytes: body.prefix(4), encoding: .ascii) ?? "" {
          case "AC-3": return (.framed(.ac3), .audio, "A_AC3")
          case "EAC3": return (.framed(.ac3), .audio, "A_EAC3")
          case "DTS1", "DTS2", "DTS3": return (.framed(.dts), .audio, "A_DTS")
          case "Opus": return (.opus, .audio, "A_OPUS")
          case "HEVC": return (.video(.hevc), .video, NalCodec.hevc.codecId)
          default: continue
          }
        default: continue
        }
      }
      // Private data without a descriptor saying what it is: audio frames are looked for (the
      // first PES decides between AC-3 and DTS); a stream that shows neither never becomes a track,
      // and it doesn't keep the probe reading.
      return (.framed(.ac3), .audio, Self.privateCodec)
    default:
      return nil
    }
  }

  /// The OpusHead of an Opus stream from its extension descriptor (tag 0x7F, extension 0x80: the
  /// channel configuration): 1-2 channels as family 0, 3-8 as family 1 with the default streams
  /// and Vorbis-order mapping of RFC 7845 §5.1.1.2, 0 as dual mono (two mono streams, family 255).
  /// Without the descriptor: stereo.
  static func opusHead(_ d: [UInt8]) -> [UInt8]? {
    var config = 2
    for (tag, body) in descriptorTags(d) where tag == 0x7F && body.count >= 2 && body.first == 0x80 {
      config = Int(body[body.startIndex + 1])
    }
    guard config <= 8 else { return nil }
    let channels = config == 0 ? 2 : config
    // Version, channels, pre-skip (the access units' start trim gives it), 48 kHz, gain, family.
    var head = Array("OpusHead".utf8) + [1, UInt8(channels), 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0]
    if config == 0 {
      head[18] = 255
      head += [2, 0, 0, 1]
    } else if channels > 2 {
      // Streams, coupled streams and each output channel's decoded channel, by channel count.
      let layouts: [Int: (Int, Int, [UInt8])] = [
        3: (2, 1, [0, 2, 1]), 4: (2, 2, [0, 1, 2, 3]), 5: (3, 2, [0, 4, 1, 2, 3]), 6: (4, 2, [0, 4, 1, 2, 3, 5]),
        7: (5, 2, [0, 4, 1, 2, 3, 5, 6]), 8: (5, 3, [0, 6, 1, 2, 3, 4, 5, 7]),
      ]
      guard let (streams, coupled, map) = layouts[channels] else { return nil }
      head[18] = 1
      head += [UInt8(streams), UInt8(coupled)] + map
    }
    return head
  }

  /// Splits an Opus PES payload into its access units (a control header each: the 11-bit prefix
  /// 0x3FF, trim and extension flags, the size in 255-runs, the trims, the extension), timed from
  /// the PES time by the samples before them. The end trim becomes the packet's padding; the
  /// start trim of the stream's first unit its codec delay.
  private func emitOpus(_ s: Stream, _ payload: UnsafeRawBufferPointer) {
    // A PES without a time continues where the last unit ended (before the first time is known,
    // its units wait and are timed back from it).
    let pts = s.pts.map(ns) ?? s.opusNextNs
    var at = 0
    var offsetSamples = 0
    while at + 2 <= payload.count, payload[at] == 0x7F, payload[at + 1] & 0xE0 == 0xE0 {
      let flags = payload[at + 1]
      at += 2
      var size = 0
      while at < payload.count {
        let b = Int(payload[at])
        at += 1
        size += b
        if b != 255 { break }
      }
      var startTrim = 0, endTrim = 0
      if flags & 0x10 != 0, at + 2 <= payload.count {
        startTrim = Int(payload[at] & 0x1F) << 8 | Int(payload[at + 1])
        at += 2
      }
      if flags & 0x08 != 0, at + 2 <= payload.count {
        endTrim = Int(payload[at] & 0x1F) << 8 | Int(payload[at + 1])
        at += 2
      }
      if flags & 0x04 != 0, at < payload.count { at += 1 + Int(payload[at]) }
      guard size > 0, at + size <= payload.count else { return }
      let unit = Data(bytes: payload.baseAddress! + at, count: size)
      at += size
      let samples = unit.withUnsafeBytes { raw -> Int in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress,
              let packet = OpusDecoder.Packet(base, count: raw.count, selfDelimited: false) else { return 0 }
        return packet.samples
      }
      if !s.seen {
        s.seen = true
        if startTrim > 0 { s.track.codecDelayNs = Int64(startTrim) * 1_000_000_000 / 48000 }
        if !probing { announce(s) }
      }
      let padding = Int64(endTrim) * 1_000_000_000 / 48000
      guard let pts else {
        if s.opusHeld.count < 64 { s.opusHeld.append((unit, samples, padding)) }
        continue
      }
      let start = pts + Int64(offsetSamples) * 1_000_000_000 / 48000
      if !s.opusHeld.isEmpty {
        // The stream starts with the waiting units: its first time is theirs.
        if probing, let raw = s.pts, offsetSamples == 0, let first = s.probeTimes.first, first == raw {
          s.probeTimes[0] = raw - Int64(s.opusHeld.reduce(0) { $0 + $1.samples }) * 15 / 8
        }
        var t = start - Int64(s.opusHeld.reduce(0) { $0 + $1.samples }) * 1_000_000_000 / 48000
        for held in s.opusHeld {
          emitOpusUnit(s, held.data, at: t, samples: held.samples, padding: held.padding)
          t += Int64(held.samples) * 1_000_000_000 / 48000
        }
        s.opusHeld.removeAll()
      }
      emitOpusUnit(s, unit, at: start, samples: samples, padding: padding)
      offsetSamples += samples
    }
    if let pts { s.opusNextNs = pts + Int64(offsetSamples) * 1_000_000_000 / 48000 }
  }

  private func emitOpusUnit(_ s: Stream, _ unit: Data, at ptsNs: Int64, samples: Int, padding: Int64) {
    var packet = MediaPacket(track: s.track.number, ptsNs: ptsNs, durationNs: Int64(samples) * 1_000_000_000 / 48000,
                             keyframe: true, data: unit, format: probing ? nil : s.takeFormat())
    if padding > 0 { packet.discardPaddingNs = padding }
    emit(packet)
  }

  /// Records which PIDs carry which track numbers (seeking follows a track across PMT versions).
  private func noteTracks() {
    for s in streams.values {
      trackPids[s.track.number, default: []].insert(s.pid)
      pidPayloads[s.pid] = s.payload
    }
  }

  /// A PAT or PMT section met while reading.
  private func programTable(_ table: [UInt8], pid: Int) {
    if pid == 0 {
      if let pmt = Self.parsePat(table), pmt != pmtPid {
        pmtPid = pmt
        pmtIdentity = -1
      }
      return
    }
    guard !probing, let (identity, entries) = pmtEntries(table), identity != pmtIdentity, !entries.isEmpty else { return }
    pmtIdentity = identity
    let at = position - Int64(packetSize)
    if let last = programs.last, at > last.offset { programs.append((at, identity, entries)) }
    switchProgram(to: entries, playing: true)
  }

  /// Takes the streams of [entries] in place of the current ones: a stream on the same PID with the
  /// same codec goes on as it is; one on a new PID takes over the track of a vanished stream of the
  /// same kind (in PID order), so the player keeps its track numbers.
  private func switchProgram(to entries: [Entry], playing: Bool = false) {
    var next: [Int: Stream] = [:]
    for e in entries {
      if let s = streams[e.pid], s.declaredCodec == e.track.codecId { next[e.pid] = s }
    }
    var freed: [MediaTrack.Kind: [MediaTrack]] = [:]
    for s in streams.values.sorted(by: { $0.pid < $1.pid }) where next[s.pid] == nil {
      freed[s.track.kind, default: []].append(s.track)
      // What the leaving stream still holds (a PES without a length, the last audio frame) plays
      // when reading meets the change (after a seek it belongs to another place).
      if playing { flush(s) }
    }
    for var e in entries where next[e.pid] == nil {
      let previous = freed[e.track.kind]?.isEmpty == false ? freed[e.track.kind]?.removeFirst() : nil
      if let previous {
        e.track.number = previous.number
        e.track.isDefault = previous.isDefault
      }
      let s = Stream(e)
      s.previous = previous
      // A restored programme's video already knows its configuration.
      if case .video = s.payload, s.track.codecPrivate != nil { announce(s) }
      next[e.pid] = s
    }
    streams = next
    noteTracks()
  }

  /// Notes which tracks the new PIDs of a later PMT will carry (as switchProgram will map them).
  private func noteLaterProgramme(_ entries: [Entry]) {
    var freed: [MediaTrack.Kind: [Int]] = [:]
    let listed = Set(entries.map(\.pid))
    for s in streams.values.sorted(by: { $0.pid < $1.pid }) where !listed.contains(s.pid) {
      freed[s.track.kind, default: []].append(s.track.number)
    }
    for e in entries where streams[e.pid] == nil {
      guard let number = freed[e.track.kind]?.first else { continue }
      freed[e.track.kind]?.removeFirst()
      trackPids[number, default: []].insert(e.pid)
      pidPayloads[e.pid] = e.payload
    }
  }

  /// When [s] took over a track from another stream: a format once its own configuration differs.
  private func announce(_ s: Stream) {
    guard let previous = s.previous else { return }
    s.previous = nil
    let t = s.track
    if previous.codecId != t.codecId || previous.codecPrivate != t.codecPrivate || previous.sampleRate != t.sampleRate
      || previous.channels != t.channels || previous.width != t.width || previous.height != t.height {
      s.format = t
    }
  }

  // MARK: - Probe and duration

  /// Whether [s] still has to show its format (parameter sets, the first frame, the frame length).
  private static func isOpen(_ s: Stream) -> Bool {
    switch s.payload {
    case .video:
      return s.track.codecPrivate == nil || (s.track.defaultDurationNs == nil && s.probeTimes.count < 12)
        || (s.signals?.sawKeyframe == false && s.probeTimes.count < 12)
    case .framed, .latm, .trueHd, .blurayPcm: return !s.seen && s.declaredCodec != privateCodec
    case .opus: return !s.seen || s.probeTimes.isEmpty
    default: return false
    }
  }

  /// Reads until every stream has told its format: the first [probeStart] bytes in order, then
  /// [probeWindow] reads further in for streams still silent. The earliest first time sets the base.
  private func probe() {
    for s in streams.values { if case .video = s.payload { s.signals = VideoStreamSignals() } }
    // From the start of the file, not from the programme table: a recording cut in the middle of
    // a broadcast can carry its first PAT/PMT long after the first packets of its streams.
    position = firstPacket
    chunk = Data()
    scan(until: firstPacket + Self.probeStart, includingPrivate: true)
    var offset = firstPacket + 2 * Self.probeStart
    while streams.values.contains(where: Self.isOpen), offset < source.size {
      for s in streams.values { s.reset() }
      position = aligned(offset)
      chunk = Data()
      scan(until: position + Self.probeWindow)
      offset *= 2
    }
    // The base: the earliest first time among the streams (wrap-aware, against the first one).
    let firsts = streams.values.compactMap { $0.probeTimes.first }
    if let reference = firsts.first {
      base = firsts.map { reference + Self.signedDelta($0, reference) }.min() ?? reference
    }
    // The average byte rate over the probed span (a second or more), for picking wraps later.
    if let a = probeFirst, let b = probeLast {
      let ticks = Self.signedDelta(b.raw, a.raw)
      if ticks > 90_000, b.offset > a.offset { bytesPerTick = Double(b.offset - a.offset) / Double(ticks) }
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
        s.signals?.apply(to: &t)
        s.signals = nil
      case .framed, .latm, .trueHd, .blurayPcm:
        guard s.seen else { continue } // declared but silent: leave it out
      default:
        break
      }
      s.track = t
      list.append(t)
      list.append(contentsOf: s.extraTracks)
    }
    tracks = list.sorted { $0.kind.sortOrder < $1.kind.sortOrder || ($0.kind == $1.kind && $0.number < $1.number) }
    if !tracks.contains(where: { $0.kind == .audio && $0.isDefault }),
       let first = tracks.firstIndex(where: { $0.kind == .audio }) {
      tracks[first].isDefault = true
    }
  }

  /// Steps through packets up to [limit] while a stream is open.
  private func scan(until limit: Int64, includingPrivate: Bool = false) {
    func open(_ s: Stream) -> Bool {
      Self.isOpen(s) || (includingPrivate && !s.seen && s.declaredCodec == Self.privateCodec)
    }
    while position < min(limit, source.size), streams.values.contains(where: open) {
      guard step() else { break }
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
    }
    // A stream whose few frames all arrived but whose PES (unbounded) or last frame waits for what
    // follows it (a short file, a sparse commentary track): its whole frames tell the format.
    for s in streams.values where !s.seen {
      guard case .framed = s.payload else { continue }
      if s.synced {
        finishPes(s)
        s.synced = false
      }
      drainAudio(s, final: true)
    }
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
  }

  /// [raw] − [reference] in 90 kHz ticks, wrap-aware (within ±13 hours).
  private static func signedDelta(_ raw: Int64, _ reference: Int64) -> Int64 {
    let d = (raw - reference) & ptsMask
    return d >= (1 << 32) ? d - (1 << 33) : d
  }

  private func ns(_ raw: Int64) -> Int64 { unwrap(raw) * 100_000 / 9 }

  /// [raw] in ticks since the base, unwrapped: against the time read just before when reading on,
  /// against the byte position's predicted time right after a jump, else against the base.
  private func unwrap(_ raw: Int64) -> Int64 {
    let ticks: Int64
    if let expected = expectedTicks {
      let near = Self.signedDelta(raw, base)
      let wraps = (Double(expected - near) / Double(Self.wrapTicks)).rounded()
      ticks = near + Int64(wraps) * Self.wrapTicks
      expectedTicks = nil
    } else if let last = lastTime {
      ticks = last.ticks + Self.signedDelta(raw, last.raw)
    } else {
      ticks = Self.signedDelta(raw, base)
    }
    lastTime = (raw, ticks)
    return ticks
  }

  /// The read position moved to [offset] other than by reading on.
  private func jumped(to offset: Int64) {
    lastTime = nil
    expectedTicks = bytesPerTick > 0 ? Int64(Double(max(0, offset - firstPacket)) / bytesPerTick) : nil
  }

  /// The duration from the last times near the end of the file: the last 512 KB first, 4 MB when
  /// those hold no time.
  /// A programme the end of the file has on other PIDs (joined recordings, a channel's later
  /// show) is noted too, so the duration and seeking follow its streams before reading reaches it.
  private func readDuration() {
    var last: Int64?
    for window: Int64 in [512 * 1024, 4 * 1024 * 1024] {
      position = aligned(source.size - window)
      jumped(to: position)
      chunk = Data()
      sections.removeAll()
      var tailPmt = pmtPid
      var times: [Int: Int64] = [:]
      while let _ = withNextPacket({ p in
        let h = Self.header(p)
        guard !h.payload.isEmpty else { return }
        if h.pid == 0 || h.pid == tailPmt {
          guard let table = section(h, p) else { return }
          if h.pid == 0 {
            tailPmt = Self.parsePat(table) ?? tailPmt
          } else if let (identity, entries) = pmtEntries(table), identity != pmtIdentity {
            noteLaterProgramme(entries)
          }
          return
        }
        guard h.start, let pts = Self.pesTimes(UnsafeRawBufferPointer(rebasing: p[h.payload]))?.pts else { return }
        times[h.pid] = max(times[h.pid] ?? .min, ns(pts))
      }) {}
      let pids = trackPids.values.reduce(into: Set<Int>()) { $0.formUnion($1) }
      last = times.filter { pids.contains($0.key) }.values.max()
      if last != nil || window >= source.size { break }
    }
    sections.removeAll()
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
      guard !h.payload.isEmpty else { return }
      if h.pid == 0 || h.pid == pmtPid {
        if let table = section(h, p) { programTable(table, pid: h.pid) }
        return
      }
      guard let s = streams[h.pid] else { return }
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
    if probing, let pts = s.pts {
      if probeFirst == nil { probeFirst = (position, pts) }
      probeLast = (position, pts)
    }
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
      case .framed(let kind):
        // Broadcast recordings label streams wrongly (MPEG audio over AC-3 frames, ADTS over
        // LATM): the frames the first PES starts with decide.
        if !s.seen, payload.count >= 3 {
          if kind == .mpeg, case .frame = AudioFrameParser.header(.ac3, payload, 0) {
            s.payload = .framed(.ac3)
            s.splitter = AudioFrameSplitter(kind: .ac3)
            pidPayloads[s.pid] = s.payload
          } else if kind == .ac3, case .frame = AudioFrameParser.header(.dts, payload, 0) {
            s.payload = .framed(.dts)
            s.splitter = AudioFrameSplitter(kind: .dts)
            pidPayloads[s.pid] = s.payload
          } else if kind == .adts, payload[0] == 0x56, payload[1] & 0xE0 == 0xE0 {
            s.payload = .latm
            s.splitter = nil
            s.latm = LatmFramer()
            pidPayloads[s.pid] = s.payload
            s.latm?.push(payload, ptsNs: s.pts.map(ns))
            drainLatm(s)
            break
          }
        }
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
      case .dvbSubtitle:
        guard let pts = s.pts, !probing else { return }
        emit(MediaPacket(track: s.track.number, ptsNs: ns(pts), durationNs: nil, keyframe: true, data: Data(payload)))
      case .teletext:
        guard let pts = s.pts, !probing, let decoder = s.teletext else { return }
        for page in decoder.decode(payload, ptsNs: ns(pts)) {
          emit(MediaPacket(track: s.pageTrack(page.index), ptsNs: page.ptsNs, durationNs: Self.teletextShownNs,
                           keyframe: true, data: Data(page.text.utf8)))
        }
      case .otherVideo:
        // A picture larger than one PES goes on in PES without times: they belong to it (they
        // used to be dropped, which cut every large picture short). A PES without times that
        // starts with a sequence, GOP or picture header starts a picture of its own (a stream's
        // first PES often has no time).
        // The second field of a field-coded frame belongs to its frame too, in a PES of its own
        // and with a time of its own or not: a packet holds whole frames (as the reference
        // reader's do), timed by the first field.
        if !s.au.isEmpty, (s.pts == nil && !Self.startsPicture(payload)) || Self.awaitsSecondField(s.au, payload) {
          s.au.append(contentsOf: payload)
        } else {
          emitOtherVideo(s, nextNs: (s.dts ?? s.pts).map(ns))
          guard s.pts != nil || Self.startsPicture(payload) else { return }
          s.au.removeAll(keepingCapacity: true)
          s.au.append(contentsOf: payload)
          s.auPts = s.pts
          s.auDts = s.dts
          s.seen = true
        }
      case .opus:
        emitOpus(s, payload)
      case .raw:
        guard let pts = s.pts else { return }
        s.seen = true
        // A stream that took over a track (a new programme): its configuration goes out with its
        // first packet, as for NAL video and audio.
        if !probing { announce(s) }
        emit(MediaPacket(track: s.track.number, ptsNs: ns(pts), durationNs: nil, keyframe: Self.hasSequenceHeader(payload),
                         data: Data(payload), dtsNs: s.dts.map(ns), format: probing ? nil : s.takeFormat()))
      }
    }
  }

  /// The gathered picture(s) of an MPEG-1/2 or VC-1 stream.
  private func emitOtherVideo(_ s: Stream, nextNs: Int64?) {
    guard !s.au.isEmpty else { return }
    // An untimed picture: one frame before the next timed one, else one after the last.
    let frameNs = s.track.defaultDurationNs ?? 40_000_000
    guard let pts = s.auPts.map(ns) ?? nextNs.map({ $0 - frameNs }) ?? s.latestVideoNs.map({ $0 + frameNs }) else {
      s.au.removeAll(keepingCapacity: true)
      return
    }
    s.seen = true
    s.lastVideoNs = pts
    s.latestVideoNs = max(s.latestVideoNs ?? pts, pts)
    // A stream that took over a track (a new programme): its configuration goes out with its
    // first packet, as for NAL video and audio.
    if !probing { announce(s) }
    let keyframe = s.au.withUnsafeBytes { Self.hasSequenceHeader($0) }
    emit(MediaPacket(track: s.track.number, ptsNs: pts, durationNs: nil, keyframe: keyframe, data: Data(s.au),
                     dtsNs: s.auPts == nil ? pts : s.auDts.map(ns), format: probing ? nil : s.takeFormat()))
    s.au.removeAll(keepingCapacity: true)
    s.auPts = nil
    s.auDts = nil
  }

  /// Whether a PES payload starts with a sequence, GOP or picture header (MPEG-1/2) or a VC-1
  /// sequence, entry point or frame header.
  private static func startsPicture(_ b: UnsafeRawBufferPointer) -> Bool {
    guard b.count >= 4, b[0] == 0, b[1] == 0, b[2] == 1 else { return false }
    return [0xB3, 0xB8, 0x00, 0x0F, 0x0E, 0x0D].contains(b[3])
  }

  /// Whether [au] ends with the first field of an MPEG-2 field-coded frame and [next] starts with
  /// a picture header (its second field): the picture_structure of each picture coding extension
  /// (1 top, 2 bottom, 3 frame) counted from the last frame picture.
  private static func awaitsSecondField(_ au: [UInt8], _ next: UnsafeRawBufferPointer) -> Bool {
    guard next.count >= 4, next[0] == 0, next[1] == 0, next[2] == 1, next[3] == 0x00 else { return false }
    var fields = 0
    var i = 0
    let n = au.count
    while i + 6 < n {
      if au[i] == 0, au[i + 1] == 0, au[i + 2] == 1 {
        // Picture coding extension: extension id 8, picture_structure in the low bits of byte 2.
        if au[i + 3] == 0xB5, au[i + 4] >> 4 == 8 {
          fields = au[i + 6] & 3 == 3 ? 0 : fields + 1
        }
        i += 4
      } else {
        i += 1
      }
    }
    return fields % 2 == 1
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
    let packets: [MediaPacket] = s.au.withUnsafeBytes { bytes in
      let all = AnnexB.units(bytes)
      guard !all.isEmpty else { return [] }
      // One packet per picture; pictures after the first in a PES have no time of their own.
      var out: [MediaPacket] = []
      for (index, group) in AnnexB.accessUnits(bytes, all, codec: codec).enumerated() {
        if let packet = videoPacket(s, bytes, Array(group), codec: codec, timed: index == 0, frameNs: frameNs) {
          out.append(packet)
        }
      }
      return out
    }
    for packet in packets { emit(packet) }
  }

  /// The packet of one access unit ([units] of [bytes]); [timed]: the PES times are its own.
  private func videoPacket(_ s: Stream, _ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>], codec: NalCodec, timed: Bool,
                           frameNs: Int64) -> MediaPacket? {
    let keyframe = VideoFrames.isKeyframe(bytes, units, codec: codec)
    if s.track.codecPrivate == nil {
      // The first parameter sets (at open, or of a stream a new PMT brought).
      if s.params?.collect(bytes, units) == true, let record = s.params?.record() {
        s.track.codecPrivate = record
        s.params?.info?.apply(to: &s.track)
        if !probing { announce(s) }
      }
    } else if !probing, keyframe,
              let change = VideoParameterSets.change(bytes, units, codec: codec, current: s.track.codecPrivate) {
      s.track = s.track.reconfigured(record: change.record, info: change.info)
      s.format = s.track
    }
    if probing, s.signals?.sawKeyframe == false { s.signals?.scan(bytes, units, codec: codec, keyframe: keyframe) }
    guard !probing, s.track.codecPrivate != nil else { return nil }
    let ownPts = timed ? s.auPts.map(ns) : nil
    // Untimed: after the latest picture so far (the last one in stream order may be an earlier
    // B-picture, and its time plus a frame would repeat a later picture's time).
    let pts = ownPts ?? (s.latestVideoNs.map { $0 + frameNs } ?? 0)
    s.lastVideoNs = pts
    s.latestVideoNs = max(s.latestVideoNs ?? pts, pts)
    let dts = timed ? s.auDts.map(ns) ?? pts : pts
    return MediaPacket(track: s.track.number, ptsNs: pts, durationNs: s.track.defaultDurationNs, keyframe: keyframe,
                       data: AnnexB.lengthPrefixed(bytes, units, codec: codec), dtsNs: dts, format: s.takeFormat())
  }

  private func drainAudio(_ s: Stream, final: Bool) {
    guard let splitter = s.splitter else { return }
    while let frame = splitter.next(final: final) {
      let h = frame.header
      if !s.seen {
        s.seen = true
        takeAudioHeader(s, h)
        if !probing { announce(s) }
      } else if !probing {
        // A lasting change (two frames running) of the format: another programme's audio.
        let t = s.track
        let changed = h.sampleRate != t.sampleRate || h.channels != t.channels
          || (t.codecId != "A_EAC3" && h.codecId != t.codecId) || (h.config != nil && h.config != t.codecPrivate)
        s.changedFrames = changed ? s.changedFrames + 1 : 0
        if s.changedFrames >= 2 {
          s.changedFrames = 0
          takeAudioHeader(s, h)
          s.format = s.track
        }
      }
      guard let pts = frame.ptsNs else { continue }
      emit(MediaPacket(track: s.track.number, ptsNs: pts, durationNs: h.durationNs, keyframe: true, data: frame.data,
                       format: probing ? nil : s.takeFormat()))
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
        if !probing { announce(s) }
      }
      guard let pts = frame.ptsNs else { continue }
      emit(MediaPacket(track: s.track.number, ptsNs: pts, durationNs: frame.durationNs, keyframe: true, data: frame.data,
                       format: probing ? nil : s.takeFormat()))
    }
  }

  private func takeAudioHeader(_ s: Stream, _ h: AudioFrameHeader) {
    // Blu-ray E-AC-3 starts with its AC-3 core frame: the stream type keeps it E-AC-3.
    if s.track.codecId != "A_EAC3" { s.track.codecId = h.codecId }
    s.track.sampleRate = h.sampleRate
    s.track.channels = h.channels
    s.track.codecPrivate = h.config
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
      if !probing { announce(s) }
    }
    guard let pts = s.pts else { return }
    emit(MediaPacket(track: s.track.number, ptsNs: ns(pts), durationNs: nil, keyframe: true, data: Data(rest),
                     format: probing ? nil : s.takeFormat()))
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
      if !probing { announce(s) }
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
    let duration = Bytes.ns(Double(frames) / rate * 1_000_000_000)
    emit(MediaPacket(track: s.track.number, ptsNs: ns(pts), durationNs: duration, keyframe: true, data: out,
                     format: probing ? nil : s.takeFormat()))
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
        emit(MediaPacket(track: s.track.number, ptsNs: ns(pts), durationNs: nil, keyframe: true, data: Data(s.pgsSet)))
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
    if case .otherVideo = s.payload { emitOtherVideo(s, nextNs: nil) }
    drainAudio(s, final: true)
  }

  // MARK: - Seeking

  private func rewind(to offset: Int64) {
    position = offset
    jumped(to: offset)
    chunk = Data()
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    flushed = false
    // The programme on air at [offset]: one seen there before, else the next PMT after it (a
    // programme reading hasn't reached yet), so the keyframe there isn't dropped as unknown.
    sections.removeAll()
    var program = programs.last(where: { $0.offset <= offset }) ?? programs.first
    if offset > (programs.last?.offset ?? 0), let ahead = programmeAhead(of: offset) { program = (offset, ahead.0, ahead.1) }
    if let program, program.identity != pmtIdentity {
      pmtIdentity = program.identity
      switchProgram(to: program.entries)
    }
    position = offset
    chunk = Data()
    sections.removeAll()
    for s in streams.values { s.reset() }
  }

  /// The first PMT within 512 KB after [offset].
  private func programmeAhead(of offset: Int64) -> (Int, [Entry])? {
    guard !probing else { return nil }
    position = offset
    chunk = Data()
    let limit = offset + 512 * 1024
    var pmt = pmtPid
    while position < limit {
      guard let found = withNextPacket({ p -> (Int, [Entry])? in
        let h = Self.header(p)
        guard h.pid == 0 || h.pid == pmt, !h.payload.isEmpty, let table = section(h, p) else { return nil }
        if h.pid == 0 {
          pmt = Self.parsePat(table) ?? pmt
          return nil
        }
        return pmtEntries(table)
      }) else { return nil }
      if let found, !found.1.isEmpty { return found }
    }
    return nil
  }

  private func aligned(_ offset: Int64) -> Int64 {
    let clamped = max(firstPacket, min(offset, source.size - Int64(packetSize)))
    return firstPacket + (clamped - firstPacket) / Int64(packetSize) * Int64(packetSize)
  }

  /// The file's first time on the 90 kHz clock: every packet time is counted from it (a Blu-ray
  /// playlist maps clip times through it).
  var startPts90k: Int64 { base }

  /// Moves to the packet at byte [offset] (a Blu-ray EP map's entry point, which starts a
  /// keyframe's PES packet).
  func seek(toByteOffset offset: Int64) { rewind(to: aligned(offset)) }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    let video = videoTrack ?? tracks.first { $0.kind == .video }?.number
    let number = video ?? tracks.first?.number ?? -1
    let pids = trackPids[number] ?? [number]
    guard ns > 0, durationNs > 0, number >= 0 else {
      rewind(to: firstPacket)
      return
    }
    // A first guess from the average bitrate, then a bisection on the PID's times.
    let span = source.size - firstPacket
    var lo = firstPacket, hi = source.size
    let guess = aligned(firstPacket + Bytes.ns(Double(span) * Double(ns) / Double(durationNs)))
    if let t = firstTime(after: guess, pids: pids) {
      if t.ns <= ns { lo = guess } else { hi = guess }
    }
    var steps = 0
    while hi - lo > Int64(packetSize) * 512, steps < 40 {
      steps += 1
      let mid = aligned(lo + (hi - lo) / 2)
      guard let t = firstTime(after: mid, pids: pids), t.offset < hi else {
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
      if let key = lastKeyframe(from: from, upTo: ns, pids: pids) {
        rewind(to: key)
        return
      }
      if from == firstPacket { break }
      back *= 2
    }
    rewind(to: aligned(lo))
  }

  /// The first PES start with a time on one of [pids] at or after [offset] (within 2 MB).
  private func firstTime(after offset: Int64, pids: Set<Int>) -> (ns: Int64, offset: Int64)? {
    position = aligned(offset)
    jumped(to: position)
    chunk = Data()
    let limit = position + 2 * 1024 * 1024
    while position < limit {
      let at = position
      guard let found = withNextPacket({ p -> Int64? in
        let h = Self.header(p)
        guard pids.contains(h.pid), h.start, !h.payload.isEmpty else { return nil }
        return Self.pesTimes(UnsafeRawBufferPointer(rebasing: p[h.payload]))?.pts
      }) else { return nil }
      if let found { return (ns(found), at) }
    }
    return nil
  }

  /// The offset of the last keyframe access unit on [pids] whose time is at or before [target],
  /// scanning from [from] until times pass the target.
  private func lastKeyframe(from: Int64, upTo target: Int64, pids: Set<Int>) -> Int64? {
    var codecs: [Int: NalCodec] = [:]
    for pid in pids { if case .video(let codec)? = pidPayloads[pid] { codecs[pid] = codec } }
    guard !codecs.isEmpty else { return nil }
    position = from
    jumped(to: from)
    chunk = Data()
    var best: Int64?
    var candidate: (offset: Int64, ns: Int64, codec: NalCodec)?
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
        return VideoFrames.isKeyframe(body, AnnexB.units(body), codec: c.codec)
      }
      if key, c.ns <= target { best = c.offset }
    }
    while position < limit {
      let at = position
      var passed = false
      let more: Void? = withNextPacket { p in
        let h = Self.header(p)
        guard let codec = codecs[h.pid], !h.payload.isEmpty else { return }
        let payload = UnsafeRawBufferPointer(rebasing: p[h.payload])
        if h.start, let times = Self.pesTimes(payload) {
          decide()
          let t = ns(times.pts)
          if t > target {
            passed = true
            return
          }
          candidate = (at, t, codec)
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

// MARK: - Keyframe pre-scan (AirPlay)

/// A fast pass over the whole file for the HLS packager (NativeHlsScan): only packet headers, PSI
/// sections and the PES headers of the video PID are looked at, plus the first bytes of each video
/// access unit until its first slice (or picture) header shows whether it is a keyframe; payload is
/// never reassembled. Once the stream has flagged its first keyframes with the adaptation field's
/// random_access_indicator, access units without the flag are not looked into at all. A new PMT
/// (another programme) or a keyframe whose parameter sets differ from the last ones marks a
/// possible configuration change at that keyframe; the caller asks a fresh reader what it is.
extension MpegTsDemuxer: MediaKeyframeScanning {
  func scanKeyframes(videoTrack: Int, progress: (Int64, Bool) -> Bool) -> (keys: [Int64], changes: [Int64], endNs: Int64)? {
    // A stream that flags some keyframes but not others is caught by the sampled checks: the pass
    // then runs again looking into every access unit.
    guard let fast = keyframePass(videoTrack: videoTrack, useFlags: true, progress: progress) else { return nil }
    if !fast.flagsLie { return (fast.keys, fast.changes, fast.endNs) }
    guard let full = keyframePass(videoTrack: videoTrack, useFlags: false, progress: progress) else { return nil }
    return (full.keys, full.changes, full.endNs)
  }

  private func keyframePass(videoTrack: Int, useFlags: Bool,
                            progress: (Int64, Bool) -> Bool) -> (keys: [Int64], changes: [Int64], endNs: Int64, flagsLie: Bool)? {
    // The video PID and codec on air (the first programme's to start with).
    var videoPid = -1
    var codec: NalCodec?
    func adopt(_ entries: [Entry]) {
      guard let e = entries.first(where: { $0.track.kind == .video }) else { return }
      videoPid = e.pid
      if case .video(let c) = e.payload { codec = c } else { codec = nil }
    }
    if let first = programs.first { adopt(first.entries) }
    guard videoPid >= 0 else { return nil }
    var patPmt = pmtPid
    var identity = pmtIdentity
    sections.removeAll()

    var keys: [Int64] = []
    var changes: [Int64] = []
    var pendingChange = false
    var lastParams: [UInt8]?
    var endNs: Int64 = 0
    // The access unit being looked into: its time, its first bytes, and whether its PES carried
    // the random access flag.
    var unit: (ns: Int64, prefix: [UInt8], rai: Bool)?
    var flaggedKeys = 0
    var unflaggedKeys = 0
    var stop = false
    // Unflagged units skipped while the flags are trusted; every eighth is looked into anyway.
    var skipped = 0
    var flagsLie = false

    /// Decides [unit] once its first bytes show its kind (or when it ends, [final]).
    func decide(final: Bool) {
      guard let u = unit else { return }
      var key = false
      var params: [UInt8] = []
      var decided = final
      u.prefix.withUnsafeBytes { bytes in
        if let codec {
          let units = AnnexB.units(bytes)
          let vcl = units.first { u in
            let type = codec.type(bytes[u.lowerBound])
            return codec == .h264 ? (1...5).contains(type) : type < 32
          }
          if let vcl, vcl.count >= 16 || final { decided = true }
          guard decided else { return }
          key = VideoFrames.isKeyframe(bytes, units, codec: codec)
          for r in units {
            let type = codec.type(bytes[r.lowerBound])
            if codec == .h264 ? (type == 7 || type == 8) : (32...34).contains(type) { params += bytes[r] }
          }
        } else {
          // MPEG-1/2 and VC-1: a picture that starts with a sequence header.
          let n = bytes.count
          var picture = false
          var i = 0
          while i + 3 < n {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
              let code = bytes[i + 3]
              if code == 0xB3 || code == 0x0F {
                key = true
                params = Array(bytes[(i + 4)..<min(n, i + 12)])
              }
              if code == 0x00 || code == 0x0D {
                picture = true
                break
              }
            }
            i += 1
          }
          if picture || n >= 512 { decided = true }
        }
      }
      guard decided else { return }
      unit = nil
      guard key else { return }
      if !u.rai, useFlags, flaggedKeys >= 3, unflaggedKeys == 0 {
        // A keyframe the flags didn't announce: the skipped units may have held more.
        flagsLie = true
        stop = true
        return
      }
      if u.rai { flaggedKeys += 1 } else { unflaggedKeys += 1 }
      if u.ns > (keys.last ?? .min) {
        keys.append(u.ns)
        if let last = lastParams, !params.isEmpty, params != last { pendingChange = true }
        let change = pendingChange && keys.count > 1
        if change { changes.append(u.ns) }
        pendingChange = false
        if !params.isEmpty { lastParams = params }
        if !progress(u.ns, change) { stop = true }
      }
    }

    let chunkPackets = 16_384
    var offset = firstPacket
    let size = source.size
    while !stop, offset + Int64(packetSize) <= size {
      let count = Int(min(Int64(chunkPackets * packetSize), (size - offset) / Int64(packetSize) * Int64(packetSize)))
      guard count > 0, let data = source.read(offset, count) else { break }
      var consumed = 0
      data.withUnsafeBytes { raw in
        var i = 0
        let step = packetSize
        while i + step <= raw.count {
          let p = i + syncOffset
          guard raw[p] == 0x47 else {
            // Lost sync: the next place with two sync bytes a packet apart.
            i += 1
            while i + 2 * step <= raw.count, !(raw[i + syncOffset] == 0x47 && raw[i + syncOffset + step] == 0x47) { i += 1 }
            continue
          }
          let pid = Int(raw[p + 1] & 0x1F) << 8 | Int(raw[p + 2])
          if pid == videoPid {
            let packet = UnsafeRawBufferPointer(rebasing: raw[p..<(p + 188)])
            let h = Self.header(packet)
            if h.start {
              decide(final: true)
              let control = (raw[p + 3] >> 4) & 3
              let rai = control & 2 != 0 && raw[p + 4] > 0 && raw[p + 5] & 0x40 != 0
              let payload = UnsafeRawBufferPointer(rebasing: packet[h.payload])
              if let times = Self.pesTimes(payload) {
                let t = ns(times.pts)
                endNs = max(endNs, t)
                // A stream that flags its keyframes: an unflagged unit isn't one.
                let trusted = useFlags && flaggedKeys >= 3 && unflaggedKeys == 0
                var look = !trusted || rai
                if !look {
                  skipped += 1
                  look = skipped % 8 == 0
                }
                if look {
                  let headerLength = 9 + Int(payload[8])
                  unit = (t, headerLength < payload.count ? Array(payload[headerLength...]) : [], rai)
                  decide(final: false)
                }
              }
            } else if unit != nil, !h.payload.isEmpty {
              unit?.prefix += UnsafeRawBufferPointer(rebasing: packet[h.payload])
              decide(final: (unit?.prefix.count ?? 0) >= 16 * 1024)
            }
          } else if pid == 0 || pid == patPmt {
            let packet = UnsafeRawBufferPointer(rebasing: raw[p..<(p + 188)])
            let h = Self.header(packet)
            if !h.payload.isEmpty, let table = section(h, packet) {
              if pid == 0 {
                if let next = Self.parsePat(table) { patPmt = next }
              } else if let (id, entries) = pmtEntries(table), !entries.isEmpty, id != identity {
                // Another programme: its first keyframe may bring another configuration.
                identity = id
                adopt(entries)
                unit = nil
                pendingChange = true
              }
            }
          }
          i += step
          if stop { break }
        }
        consumed = i
      }
      if consumed <= 0 { break }
      offset += Int64(consumed)
    }
    if !stop { decide(final: true) }
    sections.removeAll()
    rewind(to: firstPacket)
    if flagsLie { return ([], [], 0, true) }
    guard !stop else { return nil }
    let frame = tracks.first { $0.number == videoTrack }?.defaultDurationNs ?? 40_000_000
    return (keys, changes, max(durationNs, endNs + frame), false)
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
