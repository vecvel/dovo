// OWNER: NAT-01
//
// Dovo's own Matroska / WebM reader (docs/v1.2/player/NATIVE_ENGINE.md): EBML parsing of the
// header, Info, Tracks (colour, Dolby Vision mappings), Attachments (fonts), Cues and Clusters,
// read from any MediaByteSource (a local file or an http(s) link). It hands out compressed frames
// with their presentation time through the MediaReader interface; Apple's decoders do the rest. Lacing (Xiph, EBML, fixed) and
// header-stripping, zlib and LZO compression are handled; any other content encoding marks the track
// unusable. A damaged stretch is skipped to the next cluster (see `nextCluster`).
// RealAudio tracks (Cook, ATRAC3, Sipro, 28.8) store interleave rows as blocks: they leave as
// whole codec frames through RealAudioDeinterleaver, or are marked unusable when their geometry
// is unknown.
//
// One reader belongs to one queue at a time (the native player's demux queue, or the snapshot's).
// Nothing is logged, least of all a path or a title (rule 30).

import Compression
import Foundation

/// One element: its id, where its data starts and its size (nil: unknown size).
struct MkvElement {
  let id: UInt32
  let headerStart: Int64
  let dataStart: Int64
  let size: Int64?

  var end: Int64? { size.map { dataStart + $0 } }
}

/// A Matroska / WebM file: its tracks, length and frames in storage order.
final class MkvDemuxer: MediaReader, MediaTrackFiltering {
  // Element ids.
  private enum Id {
    static let ebml: UInt32 = 0x1A45_DFA3
    static let docType: UInt32 = 0x4282
    static let segment: UInt32 = 0x1853_8067
    static let seekHead: UInt32 = 0x114D_9B74
    static let seek: UInt32 = 0x4DBB
    static let seekId: UInt32 = 0x53AB
    static let seekPosition: UInt32 = 0x53AC
    static let info: UInt32 = 0x1549_A966
    static let timestampScale: UInt32 = 0x2AD7B1
    static let duration: UInt32 = 0x4489
    static let tracks: UInt32 = 0x1654_AE6B
    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackType: UInt32 = 0x83
    static let flagEnabled: UInt32 = 0xB9
    static let flagDefault: UInt32 = 0x88
    static let flagForced: UInt32 = 0x55AA
    static let codecId: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let language: UInt32 = 0x22B59C
    static let languageBcp47: UInt32 = 0x22B59D
    static let name: UInt32 = 0x536E
    static let defaultDuration: UInt32 = 0x23E383
    static let video: UInt32 = 0xE0
    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let displayWidth: UInt32 = 0x54B0
    static let displayHeight: UInt32 = 0x54BA
    static let flagInterlaced: UInt32 = 0x9A
    static let fieldOrder: UInt32 = 0x9D
    static let audio: UInt32 = 0xE1
    static let samplingFrequency: UInt32 = 0xB5
    static let outputSamplingFrequency: UInt32 = 0x78B5
    static let channels: UInt32 = 0x9F
    static let bitDepth: UInt32 = 0x6264
    static let contentEncodings: UInt32 = 0x6D80
    static let contentEncoding: UInt32 = 0x6240
    static let contentCompression: UInt32 = 0x5034
    static let contentCompAlgo: UInt32 = 0x4254
    static let contentCompSettings: UInt32 = 0x4255
    static let contentEncryption: UInt32 = 0x5035
    static let cluster: UInt32 = 0x1F43_B675
    static let clusterTimestamp: UInt32 = 0xE7
    static let simpleBlock: UInt32 = 0xA3
    static let blockGroup: UInt32 = 0xA0
    static let block: UInt32 = 0xA1
    static let blockDuration: UInt32 = 0x9B
    static let referenceBlock: UInt32 = 0xFB
    static let discardPadding: UInt32 = 0x75A2
    static let blockAdditions: UInt32 = 0x75A1
    static let blockMore: UInt32 = 0xA6
    static let blockAdditional: UInt32 = 0xA5
    static let codecDelay: UInt32 = 0x56AA
    static let colour: UInt32 = 0x55B0
    static let matrixCoefficients: UInt32 = 0x55B1
    static let range: UInt32 = 0x55B9
    static let transferCharacteristics: UInt32 = 0x55BA
    static let primaries: UInt32 = 0x55BB
    static let maxCll: UInt32 = 0x55BC
    static let maxFall: UInt32 = 0x55BD
    static let masteringMetadata: UInt32 = 0x55D0
    static let blockAdditionMapping: UInt32 = 0x41E4
    static let blockAddIdType: UInt32 = 0x41E7
    static let blockAddIdExtraData: UInt32 = 0x41ED
    static let attachments: UInt32 = 0x1941_A469
    static let attachedFile: UInt32 = 0x61A7
    static let fileName: UInt32 = 0x466E
    static let fileMimeType: UInt32 = 0x4660
    static let fileData: UInt32 = 0x465C
    static let cues: UInt32 = 0x1C53_BB6B
    static let cuePoint: UInt32 = 0xBB
    static let cueTime: UInt32 = 0xB3
    static let cueTrackPositions: UInt32 = 0xB7
    static let cueTrack: UInt32 = 0xF7
    static let cueClusterPosition: UInt32 = 0xF1
  }

  private struct CuePoint {
    let timeNs: Int64
    let track: Int
    let clusterOffset: Int64
  }

  let container = MediaContainer.matroska
  let source: MediaByteSource
  private(set) var docType = ""
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0
  private var timestampScale: Int64 = 1_000_000
  private var segmentStart: Int64 = 0
  private var segmentEnd: Int64 = 0
  private var firstCluster: Int64?
  private var cuesOffset: Int64?
  /// Where the SeekHead says the Tracks element is (it may come after the first cluster).
  private var tracksOffset: Int64?
  private var cues: [CuePoint] = []
  private var cuesLoaded = false
  private var attachmentsOffset: Int64?
  private var attachmentsLoaded = false
  private var attachmentList: [MediaAttachment] = []

  // The reading position and the cluster being read.
  private var position: Int64 = 0
  private var clusterTimestamp: Int64 = 0
  /// Where the cluster being read ends (nil: unknown size, or between clusters).
  private var clusterEnd: Int64?
  private var pending: [MediaPacket] = []
  private var trackIndex: [Int: Int] = [:]
  /// Tracks whose frames are zlib-compressed (ContentCompAlgo 0), by number.
  private var deflated: Set<Int> = []
  /// Tracks whose frames are LZO1X-compressed (ContentCompAlgo 2), by number.
  private var lzoCompressed: Set<Int> = []
  /// RealAudio tracks whose blocks are interleave rows (RealAudioInterleave), by track number.
  private var realAudio: [Int: RealAudioDeinterleaver] = [:]
  /// Only these tracks' blocks are read whole (MediaTrackFiltering); the others are skipped after
  /// their track number.
  var trackFilter: Set<Int>?

  /// Opens [url] (a file or an http(s) link) and reads everything before the first cluster; nil
  /// when it isn't Matroska.
  convenience init?(url: URL) {
    guard let source = ByteSources.open(url) else { return nil }
    self.init(source: source)
  }

  init?(source: MediaByteSource) {
    self.source = source
    guard parseHeader() else { return nil }
    completeConfigRecords()
  }

  /// AVC / HEVC tracks whose CodecPrivate carries no parameter sets (the encoder put them in the
  /// stream): the sets from the track's first keyframe make a complete record, so the hardware
  /// decoder can start and the colours and bit depth are known. Reads from the first cluster and
  /// comes back to it.
  private func completeConfigRecords() {
    var left = Set(tracks.filter(ConfigRecords.lacksParameterSets).map(\.number))
    guard !left.isEmpty else { return }
    let saved = (position, clusterTimestamp, clusterEnd)
    var read = 0
    while !left.isEmpty, read < 2000, let p = nextPacket() {
      read += 1
      guard left.contains(p.track), p.keyframe, let index = trackIndex[p.track],
            let record = ConfigRecords.completed(tracks[index], frame: p.data) else { continue }
      tracks[index].codecPrivate = record
      left.remove(p.track)
    }
    pending.removeAll()
    for number in realAudio.keys { realAudio[number]?.reset() }
    (position, clusterTimestamp, clusterEnd) = saved
  }

  func track(_ number: Int) -> MediaTrack? { trackIndex[number].map { tracks[$0] } }

  // MARK: - EBML primitives

  /// An element id (marker bits kept) at [offset] and its byte length.
  private func readId(_ offset: Int64) -> (UInt32, Int)? {
    guard let first = source.read(offset, 1)?.first, first != 0 else { return nil }
    var length = 1
    var mask: UInt8 = 0x80
    while first & mask == 0 && length < 4 {
      mask >>= 1
      length += 1
    }
    guard first & mask != 0, let bytes = source.read(offset, length) else { return nil }
    var value: UInt32 = 0
    for b in bytes { value = value << 8 | UInt32(b) }
    return (value, length)
  }

  /// A size (marker removed) at [offset] and its byte length; nil value: unknown size.
  private func readSize(_ offset: Int64) -> (Int64?, Int)? {
    guard let first = source.read(offset, 1)?.first, first != 0 else { return nil }
    var length = 1
    var mask: UInt8 = 0x80
    while first & mask == 0 {
      mask >>= 1
      length += 1
    }
    guard let bytes = source.read(offset, length) else { return nil }
    var value = UInt64(first & (mask &- 1))
    var allOnes = value == UInt64(mask &- 1)
    for b in bytes.dropFirst() {
      value = value << 8 | UInt64(b)
      if b != 0xFF { allOnes = false }
    }
    return (allOnes ? nil : Int64(value), length)
  }

  private func element(at offset: Int64) -> MkvElement? {
    guard let (id, idLength) = readId(offset),
          let (size, sizeLength) = readSize(offset + Int64(idLength)) else { return nil }
    return MkvElement(id: id, headerStart: offset, dataStart: offset + Int64(idLength + sizeLength), size: size)
  }

  /// The children of the bytes [start, end), in order (stops at the first unreadable one).
  private func children(_ start: Int64, _ end: Int64, _ body: (MkvElement) -> Void) {
    var offset = start
    while offset < end, let child = element(at: offset), let childEnd = child.end, childEnd <= end {
      body(child)
      offset = childEnd
    }
  }

  /// An unsigned integer element, capped at 2^60 (so it converts to a signed value and adds
  /// without overflow whatever a damaged file holds).
  private func uint(_ e: MkvElement) -> UInt64 {
    guard let size = e.size, size > 0, size <= 8, let bytes = source.read(e.dataStart, Int(size)) else { return 0 }
    return min(bytes.reduce(0) { $0 << 8 | UInt64($1) }, 1 << 60)
  }

  private func int(_ e: MkvElement) -> Int64 {
    guard let size = e.size, size > 0, size <= 8 else { return 0 }
    guard let bytes = source.read(e.dataStart, Int(size)) else { return 0 }
    let raw = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    let shift = UInt64(64 - 8 * size)
    return Int64(bitPattern: raw << shift) >> Int64(shift)
  }

  private func float(_ e: MkvElement) -> Double {
    guard let size = e.size, let bytes = source.read(e.dataStart, Int(size)) else { return 0 }
    let bits = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    switch size {
    case 4: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits)))
    case 8: return Double(bitPattern: bits)
    default: return 0
    }
  }

  private func string(_ e: MkvElement) -> String {
    guard let size = e.size, size < 4096, let bytes = source.read(e.dataStart, Int(size)) else { return "" }
    let trimmed = bytes.prefix { $0 != 0 }
    return String(decoding: trimmed, as: UTF8.self)
  }

  private func binary(_ e: MkvElement) -> Data? {
    guard let size = e.size, size < 16 * 1024 * 1024 else { return nil }
    return source.read(e.dataStart, Int(size))
  }

  // MARK: - Header

  private func parseHeader() -> Bool {
    guard let ebml = element(at: 0), ebml.id == Id.ebml, let ebmlEnd = ebml.end else { return false }
    children(ebml.dataStart, ebmlEnd) { if $0.id == Id.docType { docType = string($0) } }
    guard docType == "matroska" || docType == "webm" else { return false }
    // The first segment (files with several segments play the first).
    var offset = ebmlEnd
    var segment: MkvElement?
    while offset < source.size, let e = element(at: offset) {
      if e.id == Id.segment {
        segment = e
        break
      }
      guard let end = e.end else { return false }
      offset = end
    }
    guard let segment else { return false }
    segmentStart = segment.dataStart
    segmentEnd = min(segment.end ?? source.size, source.size)
    offset = segment.dataStart
    while offset < segmentEnd {
      guard let e = element(at: offset), let end = e.id == Id.cluster ? e.dataStart : e.end, end <= segmentEnd else {
        // A damaged element before the clusters: the tracks read so far still play.
        firstCluster = nextCluster(after: offset)
        break
      }
      if e.id == Id.cluster {
        firstCluster = e.headerStart
        break
      }
      switch e.id {
      case Id.info: parseInfo(e)
      case Id.tracks: parseTracks(e)
      case Id.seekHead: parseSeekHead(e)
      case Id.cues: parseCues(e)
      case Id.attachments: parseAttachments(e)
      default: break
      }
      offset = end
    }
    if tracks.isEmpty, firstCluster != nil, let at = tracksOffset ?? findTracks(after: firstCluster!),
       let e = element(at: at), e.id == Id.tracks {
      // Tracks after the first cluster (allowed when a SeekHead points at them).
      parseTracks(e)
    }
    guard firstCluster != nil, !tracks.isEmpty else { return false }
    position = firstCluster ?? segmentStart
    alignPreSkip()
    return true
  }

  /// Opus tracks whose delay came from the OpusHead (no CodecDelay element).
  private var preSkipFromHead: Set<Int> = []

  /// Writers that leave out CodecDelay start the track at its first kept sample (the first block
  /// a little after zero) rather than before zero by the pre-skip: the pre-skip is counted from
  /// that first block, so what the decoder makes before it is cut as the reference decoder does.
  private func alignPreSkip() {
    guard !preSkipFromHead.isEmpty else { return }
    var first: [Int: Int64] = [:]
    var read = 0
    while read < 500, first.count < preSkipFromHead.count, let p = nextPacket() {
      read += 1
      if preSkipFromHead.contains(p.track), first[p.track] == nil { first[p.track] = p.ptsNs }
    }
    for i in tracks.indices {
      guard let start = first[tracks[i].number], start > 0, start <= tracks[i].codecDelayNs + 1_000_000 else { continue }
      tracks[i].codecDelayNs += start
    }
    pending.removeAll()
    for number in realAudio.keys { realAudio[number]?.reset() }
    clusterTimestamp = 0
    clusterEnd = nil
    position = firstCluster ?? segmentStart
  }

  private func parseInfo(_ e: MkvElement) {
    guard let end = e.end else { return }
    var rawDuration: Double = 0
    children(e.dataStart, end) { child in
      switch child.id {
      case Id.timestampScale: timestampScale = Int64(min(max(uint(child), 1), 1_000_000_000_000))
      case Id.duration: rawDuration = float(child)
      default: break
      }
    }
    if rawDuration > 0 { durationNs = Bytes.ns(rawDuration * Double(timestampScale)) }
  }

  private func parseSeekHead(_ e: MkvElement) {
    guard let end = e.end else { return }
    children(e.dataStart, end) { seek in
      guard seek.id == Id.seek, let seekEnd = seek.end else { return }
      var id: UInt32 = 0
      var where_: Int64?
      children(seek.dataStart, seekEnd) { child in
        if child.id == Id.seekId, let raw = binary(child) {
          id = raw.reduce(0) { $0 << 8 | UInt32($1) }
        } else if child.id == Id.seekPosition {
          where_ = Int64(uint(child))
        }
      }
      if id == Id.cues, let where_ { cuesOffset = Bytes.add(segmentStart, where_) }
      if id == Id.tracks, let where_ { tracksOffset = Bytes.add(segmentStart, where_) }
      if id == Id.attachments, let where_ { attachmentsOffset = Bytes.add(segmentStart, where_) }
    }
  }

  private func parseTracks(_ e: MkvElement) {
    guard let end = e.end else { return }
    children(e.dataStart, end) { entry in
      guard entry.id == Id.trackEntry, let entryEnd = entry.end else { return }
      var t = MediaTrack()
      // Matroska spec default: TrackEntry omits Language (0x22B59C) when it is English.
      t.language = "eng"
      var bcp47: String?
      children(entry.dataStart, entryEnd) { c in
        switch c.id {
        case Id.trackNumber: t.number = Int(uint(c))
        case Id.trackType: t.kind = MediaTrack.Kind(rawValue: Int(uint(c))) ?? .other
        case Id.flagEnabled: t.isEnabled = uint(c) != 0
        case Id.flagDefault: t.isDefault = uint(c) != 0
        case Id.flagForced: t.isForced = uint(c) != 0
        case Id.codecId: t.codecId = string(c)
        case Id.codecPrivate: t.codecPrivate = binary(c)
        case Id.language: t.language = string(c)
        case Id.languageBcp47: bcp47 = string(c)
        case Id.name: t.name = string(c)
        case Id.defaultDuration: t.defaultDurationNs = Int64(min(uint(c), 3_600_000_000_000))
        case Id.video: parseVideo(c, into: &t)
        case Id.audio: parseAudio(c, into: &t)
        case Id.contentEncodings: parseEncodings(c, into: &t)
        case Id.codecDelay: t.codecDelayNs = Int64(uint(c))
        case Id.blockAdditionMapping: parseBlockAddition(c, into: &t)
        default: break
        }
      }
      if let bcp47, !bcp47.isEmpty { t.language = bcp47 }
      if let primary = t.language?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased(),
         ["und", "mul", "zxx", "mis"].contains(primary) {
        t.language = nil
      }
      // Opus without a CodecDelay element: the OpusHead's pre-skip is the delay (RFC 7845 §4.2),
      // counted from the track's first block (see open).
      if t.codecId == "A_OPUS", t.codecDelayNs == 0, let head = t.codecPrivate, head.count >= 19,
         head.starts(with: Array("OpusHead".utf8)), Bytes.u16le(head, 10) > 0 {
        t.codecDelayNs = Int64(Bytes.u16le(head, 10)) * 1_000_000_000 / 48000
        preSkipFromHead.insert(t.number)
      }
      if let scope = pendingDeflateScope {
        pendingDeflateScope = nil
        if scope & 1 != 0 {
          if pendingLzo { lzoCompressed.insert(t.number) } else { deflated.insert(t.number) }
        }
        if scope & 2 != 0, let config = t.codecPrivate {
          let plain = pendingLzo ? NativeLzo.decompress(config) : Self.inflate(config)
          if let plain { t.codecPrivate = plain } else { t.unsupportedEncoding = true }
        }
      }
      if t.kind == .audio, ["A_REAL/COOK", "A_REAL/ATRC", "A_REAL/SIPR", "A_REAL/28_8"].contains(t.codecId) {
        // Interleaved RealAudio: held back unless its geometry is known and sound.
        if let header = RealAudioHeader.matroska(codecId: t.codecId, codecPrivate: t.codecPrivate),
           let interleave = RealAudioDeinterleaver(header: header) {
          realAudio[t.number] = interleave
        } else {
          t.unsupportedEncoding = true
        }
      }
      if t.number > 0, t.kind != .other {
        trackIndex[t.number] = tracks.count
        tracks.append(t)
      }
    }
  }

  private func parseVideo(_ e: MkvElement, into t: inout MediaTrack) {
    guard let end = e.end else { return }
    children(e.dataStart, end) { c in
      switch c.id {
      case Id.pixelWidth: t.width = Int(uint(c))
      case Id.pixelHeight: t.height = Int(uint(c))
      case Id.displayWidth: t.displayWidth = Int(uint(c))
      case Id.displayHeight: t.displayHeight = Int(uint(c))
      case Id.flagInterlaced: t.interlaced = Int(uint(c))
      case Id.fieldOrder: t.fieldOrder = Int(uint(c))
      case Id.colour: parseColour(c, into: &t.colour)
      default: break
      }
    }
  }

  private func parseColour(_ e: MkvElement, into colour: inout MediaColour) {
    guard let end = e.end else { return }
    children(e.dataStart, end) { c in
      switch c.id {
      case Id.matrixCoefficients: colour.matrix = Int(uint(c))
      case Id.transferCharacteristics: colour.transfer = Int(uint(c))
      case Id.primaries: colour.primaries = Int(uint(c))
      case Id.range: colour.fullRange = uint(c) == 2
      case Id.maxCll: colour.maxCll = Int(uint(c))
      case Id.maxFall: colour.maxFall = Int(uint(c))
      case Id.masteringMetadata:
        // PrimaryR x/y, G x/y, B x/y, WhitePoint x/y, LuminanceMax, LuminanceMin.
        guard let mEnd = c.end else { return }
        var values = [Double](repeating: 0, count: 10)
        children(c.dataStart, mEnd) { m in
          let index = Int(m.id) - 0x55D1
          if (0..<10).contains(index) { values[index] = float(m) }
        }
        if values[0] > 0 { colour.mastering = values }
      default: break
      }
    }
  }

  private func parseBlockAddition(_ e: MkvElement, into t: inout MediaTrack) {
    guard let end = e.end else { return }
    var type: UInt64 = 0
    var extra: Data?
    children(e.dataStart, end) { c in
      if c.id == Id.blockAddIdType { type = uint(c) }
      if c.id == Id.blockAddIdExtraData { extra = binary(c) }
    }
    let fourCC = String(bytes: (0..<4).map { UInt8(truncatingIfNeeded: type >> (24 - 8 * $0)) }, encoding: .ascii) ?? ""
    if (fourCC == "dvcC" || fourCC == "dvvC"), let extra, extra.count >= 4 { t.dolbyVision = (fourCC, extra) }
  }

  /// The font files attached to the file (read once; a few MB at most).
  var attachments: [MediaAttachment] {
    if !attachmentsLoaded {
      attachmentsLoaded = true
      if let attachmentsOffset, let e = element(at: attachmentsOffset), e.id == Id.attachments { parseAttachments(e) }
    }
    return attachmentList
  }

  private func parseAttachments(_ e: MkvElement) {
    guard let end = e.end else { return }
    attachmentsLoaded = true
    children(e.dataStart, end) { file in
      guard file.id == Id.attachedFile, let fileEnd = file.end else { return }
      var name = ""
      var mime = ""
      var data: Data?
      children(file.dataStart, fileEnd) { c in
        switch c.id {
        case Id.fileName: name = string(c)
        case Id.fileMimeType: mime = string(c)
        case Id.fileData:
          if let size = c.size, size < 32 * 1024 * 1024 { data = source.read(c.dataStart, Int(size)) }
        default: break
        }
      }
      if let data, Self.isFont(name: name, mime: mime) { attachmentList.append(MediaAttachment(name: name, mime: mime, data: data)) }
    }
  }

  private static func isFont(name: String, mime: String) -> Bool {
    let ext = (name as NSString).pathExtension.lowercased()
    return mime.contains("font") || mime.contains("opentype") || mime.contains("truetype") || ["ttf", "otf", "ttc"].contains(ext)
  }

  private func parseAudio(_ e: MkvElement, into t: inout MediaTrack) {
    guard let end = e.end else { return }
    t.sampleRate = 8000
    t.channels = 1
    children(e.dataStart, end) { c in
      switch c.id {
      case Id.samplingFrequency: t.sampleRate = float(c)
      case Id.outputSamplingFrequency: t.outputSampleRate = float(c)
      case Id.channels: t.channels = Int(uint(c))
      case Id.bitDepth: t.bitDepth = Int(uint(c))
      default: break
      }
    }
  }

  private func parseEncodings(_ e: MkvElement, into t: inout MediaTrack) {
    guard let end = e.end else { return }
    children(e.dataStart, end) { enc in
      guard enc.id == Id.contentEncoding, let encEnd = enc.end else { return }
      var scope: UInt64 = 1
      children(enc.dataStart, encEnd) { c in
        if c.id == 0x5032 { scope = uint(c) }
      }
      children(enc.dataStart, encEnd) { c in
        if c.id == Id.contentEncryption {
          t.unsupportedEncoding = true
        } else if c.id == Id.contentCompression, let compEnd = c.end {
          var algo: UInt64 = 0
          var settings: Data?
          children(c.dataStart, compEnd) { s in
            if s.id == Id.contentCompAlgo { algo = uint(s) }
            if s.id == Id.contentCompSettings { settings = binary(s) }
          }
          if algo == 3 {
            t.strippedHeader = settings
          } else if algo == 0 || algo == 2 {
            pendingDeflateScope = scope
            pendingLzo = algo == 2
          } else {
            t.unsupportedEncoding = true
          }
        }
      }
    }
  }

  /// The scope (1: frames, 2: codec private) of the zlib or LZO encoding of the track being parsed.
  private var pendingDeflateScope: UInt64?
  /// Whether that encoding is LZO rather than zlib.
  private var pendingLzo = false

  /// [data] (a zlib stream) inflated, or nil when it isn't one or grows past [limit].
  static func inflate(_ data: Data, limit: Int = 32 << 20) -> Data? {
    // A zlib stream: two header bytes, raw deflate data, a checksum.
    guard data.count > 2, data[data.startIndex] & 0x0F == 8 else { return nil }
    let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    defer { stream.deallocate() }
    guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
    defer { compression_stream_destroy(stream) }
    let chunk = 64 * 1024
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
    defer { buffer.deallocate() }
    var out = Data()
    let ok: Bool = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
      stream.pointee.src_ptr = base + 2
      stream.pointee.src_size = raw.count - 2
      while true {
        stream.pointee.dst_ptr = buffer
        stream.pointee.dst_size = chunk
        let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
        let made = chunk - stream.pointee.dst_size
        if made > 0 { out.append(buffer, count: made) }
        if status == COMPRESSION_STATUS_END { return true }
        // No progress or too much output: not a stream to trust.
        guard status == COMPRESSION_STATUS_OK, made > 0, out.count <= limit else { return false }
      }
    }
    return ok ? out : nil
  }

  private func parseCues(_ e: MkvElement) {
    guard let end = e.end else { return }
    var points: [CuePoint] = []
    children(e.dataStart, end) { point in
      guard point.id == Id.cuePoint, let pointEnd = point.end else { return }
      var time: Int64 = 0
      var positions: [(Int, Int64)] = []
      children(point.dataStart, pointEnd) { c in
        if c.id == Id.cueTime { time = Int64(uint(c)) }
        if c.id == Id.cueTrackPositions, let posEnd = c.end {
          var track = 0
          var cluster: Int64 = -1
          children(c.dataStart, posEnd) { p in
            if p.id == Id.cueTrack { track = Int(uint(p)) }
            if p.id == Id.cueClusterPosition { cluster = Int64(uint(p)) }
          }
          if cluster >= 0 { positions.append((track, cluster)) }
        }
      }
      for (track, cluster) in positions {
        points.append(CuePoint(timeNs: Bytes.mul(time, timestampScale), track: track, clusterOffset: Bytes.add(segmentStart, cluster)))
      }
    }
    cues = points.sorted { $0.timeNs < $1.timeNs }
    cuesLoaded = true
  }

  /// Finds the Cues when the header didn't list them: through the SeekHead, else by walking the
  /// top-level elements after the clusters (each cluster is skipped by its size).
  private func loadCuesIfNeeded() {
    guard !cuesLoaded else { return }
    cuesLoaded = true
    if let cuesOffset, let e = element(at: cuesOffset), e.id == Id.cues {
      parseCues(e)
      return
    }
    var offset = firstCluster ?? segmentStart
    var steps = 0
    while offset < segmentEnd, steps < 200_000, let e = element(at: offset), let end = e.end {
      if e.id == Id.cues {
        parseCues(e)
        return
      }
      offset = end
      steps += 1
    }
  }

  /// The indexed keyframe times of [track] in ns, ascending (empty when the file has no Cues for it).
  func cueTimesNs(track: Int) -> [Int64] {
    loadCuesIfNeeded()
    var out: [Int64] = []
    for cue in cues where cue.track == track && out.last != cue.timeNs { out.append(cue.timeNs) }
    return out
  }

  /// The clusters the Cues name for [track], in file order (empty without Cues for it).
  /// The clusters [track]'s Cues place between [fromNs] and [toNs], earliest first.
  func cueClusters(track: Int, fromNs: Int64, toNs: Int64) -> [(timeNs: Int64, offset: Int64)] {
    loadCuesIfNeeded()
    var seen = Set<Int64>()
    return cues.filter { $0.track == track && $0.timeNs >= fromNs && $0.timeNs <= toNs }
      .filter { seen.insert($0.clusterOffset).inserted }
      .map { ($0.timeNs, $0.clusterOffset) }
      .sorted { $0.timeNs < $1.timeNs }
  }

  func cueClusterOffsets(track: Int) -> [Int64] {
    loadCuesIfNeeded()
    var seen = Set<Int64>()
    return cues.filter { $0.track == track }.map(\.clusterOffset).filter { seen.insert($0).inserted }.sorted()
  }

  /// The frames of the cluster at [offset] (only the filtered tracks' when a filter is set). The
  /// reading position is left as it was.
  func packets(inClusterAt offset: Int64) -> [MediaPacket] {
    guard let cluster = element(at: offset), cluster.id == Id.cluster else { return [] }
    let saved = (position, clusterTimestamp, pending, realAudio)
    defer { (position, clusterTimestamp, pending, realAudio) = saved }
    pending.removeAll()
    clusterTimestamp = 0
    let end = cluster.end ?? segmentEnd
    var at = cluster.dataStart
    var out: [MediaPacket] = []
    while at < end, let e = element(at: at) {
      // An unknown-size cluster ends where the next one starts.
      if e.id == Id.cluster || e.id == Id.cues { break }
      switch e.id {
      case Id.clusterTimestamp: clusterTimestamp = Int64(uint(e))
      case Id.simpleBlock:
        if let size = e.size { readBlock(at: e.dataStart, size: size, simple: true, keyframeHint: nil, durationTicks: nil) }
      case Id.blockGroup: readBlockGroup(e)
      default: break
      }
      out += pending
      pending.removeAll()
      guard let next = e.end else { break }
      at = next
    }
    return out
  }

  // MARK: - Reading

  /// Moves to the cluster holding the last cue at or before [ns] (for [videoTrack] when it has
  /// cues), or the start when there are none.
  func seek(toNs ns: Int64, videoTrack: Int?) {
    pending.removeAll()
    for number in realAudio.keys { realAudio[number]?.reset() }
    clusterTimestamp = 0
    clusterEnd = nil
    loadCuesIfNeeded()
    let forVideo = videoTrack.map { v in cues.filter { $0.track == v } } ?? []
    let points = forVideo.isEmpty ? cues : forVideo
    if let cue = points.last(where: { $0.timeNs <= ns }) {
      position = cue.clusterOffset
    } else {
      position = firstCluster ?? segmentStart
    }
  }

  /// The next frame in storage order, or nil at the end of the file.
  func nextPacket() -> MediaPacket? {
    if !pending.isEmpty { return pending.removeFirst() }
    while position < segmentEnd {
      if let end = clusterEnd, position >= end { clusterEnd = nil }
      guard let e = element(at: position), isPlausible(e) else {
        // Damage (an id or size that can't be, bytes that are no element, a child running past
        // its cluster): on to the next cluster. What the segment said about its length no longer
        // counts: frames may lie past it.
        guard let next = nextCluster(after: position) else { return nil }
        segmentEnd = source.size
        clusterEnd = nil
        position = next
        continue
      }
      switch e.id {
      case Id.cluster:
        // Into the cluster: its children follow (an unknown-size cluster ends at the next one).
        clusterTimestamp = 0
        clusterEnd = e.end.map { min($0, source.size) }
        position = e.dataStart
        continue
      case Id.clusterTimestamp:
        clusterTimestamp = Int64(uint(e))
      case Id.simpleBlock:
        if let size = e.size { readBlock(at: e.dataStart, size: size, simple: true, keyframeHint: nil, durationTicks: nil) }
      case Id.blockGroup:
        readBlockGroup(e)
      default:
        break
      }
      guard let end = e.end else { return nil }
      position = end
      if !pending.isEmpty { return pending.removeFirst() }
    }
    return nil
  }

  /// Whether [e] can be the next element of the stream. Inside a cluster of known size, any
  /// element that ends within it (an unknown one is skipped, as EBML intends); elsewhere the
  /// elements a segment's body is made of, or a small unknown one. A cluster may start anywhere
  /// (the one before may have been cut short).
  private func isPlausible(_ e: MkvElement) -> Bool {
    // A cluster running past the end of the file is a cut file: read what it holds.
    if e.id == Id.cluster { return true }
    guard let end = e.end, end <= source.size else { return false }
    if let clusterEnd { return end <= clusterEnd }
    return Self.streamIds.contains(e.id) || (e.size ?? 0) <= 64 * 1024
  }

  /// The elements a segment's body is made of once its clusters begin (clusters and their
  /// children, the top-level elements that may follow, Void and CRC-32); anything else there is
  /// damage.
  private static let streamIds: Set<UInt32> = [
    Id.cluster, Id.clusterTimestamp, Id.simpleBlock, Id.blockGroup, Id.cues, Id.seekHead, Id.info, Id.tracks,
    Id.attachments, 0xA7, 0xAB, 0xEC, 0xBF, 0xAF, 0x5854, 0x1254_C367, 0x1043_A770,
  ]

  /// A Tracks element within the 4 MB after [offset] (a file without a SeekHead that writes its
  /// tracks after a cluster).
  private func findTracks(after offset: Int64) -> Int64? {
    let count = Int(min(Int64(4 << 20), source.size - offset))
    guard count >= 4, let chunk = source.read(offset, count) else { return nil }
    let found: Int? = chunk.withUnsafeBytes { raw in
      for i in 0...(raw.count - 4) where raw[i] == 0x16 && raw[i + 1] == 0x54 && raw[i + 2] == 0xAE && raw[i + 3] == 0x6B {
        return i
      }
      return nil
    }
    return found.map { offset + Int64($0) }
  }

  /// Where the next cluster starts after [offset]: its id followed by a size that can be one, or
  /// nil when none is found (the scan gives up after 64 MB, a file's worth of damage).
  private func nextCluster(after offset: Int64) -> Int64? {
    let marker: [UInt8] = [0x1F, 0x43, 0xB6, 0x75]
    var at = max(offset + 1, 0)
    let limit = min(source.size, at + (64 << 20))
    while at + 5 <= limit {
      let count = Int(min(Int64(256 * 1024), source.size - at))
      guard let chunk = source.read(at, count) else { return nil }
      let found: Int? = chunk.withUnsafeBytes { raw in
        guard raw.count >= 4 else { return nil }
        for i in 0...(raw.count - 4) where raw[i] == marker[0] && raw[i + 1] == marker[1] && raw[i + 2] == marker[2] && raw[i + 3] == marker[3] {
          return i
        }
        return nil
      }
      if let found {
        let candidate = at + Int64(found)
        if let e = element(at: candidate), e.size.map({ $0 > 0 }) ?? true { return candidate }
        at = candidate + 1
      } else {
        // The marker may straddle two chunks.
        at += Int64(max(count - 3, 1))
      }
    }
    return nil
  }

  private func readBlockGroup(_ group: MkvElement) {
    guard let end = group.end else { return }
    var block: MkvElement?
    var durationTicks: Int64?
    var discardPaddingNs: Int64 = 0
    var referenced = false
    var additional: Data?
    children(group.dataStart, end) { c in
      switch c.id {
      case Id.block: block = c
      case Id.blockDuration: durationTicks = Int64(uint(c))
      case Id.discardPadding: discardPaddingNs = int(c)
      case Id.referenceBlock: referenced = true
      case Id.blockAdditions:
        // WebVTT cue settings ride in a BlockAdditional.
        guard let end = c.end else { break }
        children(c.dataStart, end) { more in
          guard more.id == Id.blockMore, let moreEnd = more.end else { return }
          children(more.dataStart, moreEnd) { if $0.id == Id.blockAdditional { additional = binary($0) } }
        }
      default: break
      }
    }
    guard let block, let size = block.size else { return }
    readBlock(at: block.dataStart, size: size, simple: false, keyframeHint: !referenced, durationTicks: durationTicks,
              discardPaddingNs: discardPaddingNs, additional: additional)
  }

  private func readBlock(at start: Int64, size: Int64, simple: Bool, keyframeHint: Bool?, durationTicks: Int64?,
                         discardPaddingNs: Int64 = 0, additional: Data? = nil) {
    if let filter = trackFilter, let head = source.read(start, Int(min(size, 8))), let first = head.first {
      // The track number alone decides whether the block is read.
      var length = 1
      var mask: UInt8 = 0x80
      while first & mask == 0 && length < 8 {
        mask >>= 1
        length += 1
      }
      guard head.count >= length else { return }
      var number = Int(first & (mask &- 1))
      for i in 1..<length { number = number << 8 | Int(head[head.startIndex + i]) }
      guard filter.contains(number) else { return }
    }
    guard size > 4, size < 64 * 1024 * 1024, let raw = source.read(start, Int(size)) else { return }
    let bytes = [UInt8](raw)
    // Track number (an EBML size), relative timestamp (signed 16-bit), flags.
    let first = bytes[0]
    var length = 1
    var mask: UInt8 = 0x80
    while first & mask == 0 && length < 8 {
      mask >>= 1
      length += 1
    }
    guard bytes.count > length + 3 else { return }
    var number = Int(first & (mask &- 1))
    for i in 1..<length { number = number << 8 | Int(bytes[i]) }
    guard let index = trackIndex[number] else { return }
    let track = tracks[index]
    let relative = Int64(Int16(bitPattern: UInt16(bytes[length]) << 8 | UInt16(bytes[length + 1])))
    let flags = bytes[length + 2]
    let keyframe = simple ? (flags & 0x80 != 0) : (keyframeHint ?? true)
    let lacing = (flags >> 1) & 0x03
    var offset = length + 3
    var sizes: [Int] = []
    if lacing == 0 {
      sizes = [bytes.count - offset]
    } else {
      guard offset < bytes.count else { return }
      let count = Int(bytes[offset]) + 1
      offset += 1
      switch lacing {
      case 1: // Xiph
        for _ in 0..<(count - 1) {
          var frame = 0
          while offset < bytes.count {
            let b = Int(bytes[offset])
            offset += 1
            frame += b
            if b != 255 { break }
          }
          sizes.append(frame)
        }
      case 3: // EBML
        guard let (firstSize, used) = Self.vint(bytes, offset) else { return }
        offset += used
        guard firstSize <= Int64(bytes.count) else { return }
        sizes.append(Int(firstSize))
        for _ in 1..<max(count - 1, 1) where count > 2 {
          guard let (raw, used) = Self.vint(bytes, offset) else { return }
          offset += used
          let bias = (Int64(1) << (7 * used - 1)) - 1
          let next = Int64(sizes[sizes.count - 1]) + (raw - bias)
          guard next >= 0, next <= Int64(bytes.count) else { return }
          sizes.append(Int(next))
        }
      default: // fixed
        let each = (bytes.count - offset) / count
        sizes = Array(repeating: each, count: count - 1)
      }
      let used = sizes.reduce(0, +)
      guard used <= bytes.count - offset else { return }
      sizes.append(bytes.count - offset - used)
    }
    let basePts = Bytes.mul(clusterTimestamp + relative, timestampScale)
    let frameNs = track.defaultDurationNs ?? NativeFormats.frameDurationNs(track)
    let blockDurationNs = durationTicks.map { Bytes.mul($0, timestampScale) }
    for (i, frameSize) in sizes.enumerated() {
      guard frameSize >= 0, offset + frameSize <= bytes.count else { return }
      var data = Data(bytes[offset..<(offset + frameSize)])
      offset += frameSize
      if deflated.contains(number) {
        // A frame that doesn't inflate is damage: the next one may be whole.
        guard let plain = Self.inflate(data) else { continue }
        data = plain
      } else if lzoCompressed.contains(number) {
        guard let plain = NativeLzo.decompress(data) else { continue }
        data = plain
      }
      if let stripped = track.strippedHeader { data = stripped + data }
      if track.codecId == "S_TEXT/WEBVTT" || track.codecId.hasPrefix("D_WEBVTT/") {
        data = SubtitleFiles.matroskaWebVtt(data, additional: additional)
      }
      let pts = Bytes.add(basePts, Int64(i) * (frameNs ?? 0))
      if var interleave = realAudio[number] {
        // One interleave row: the block's frames leave once its last row is in.
        for f in interleave.add([UInt8](data), timeNs: pts) {
          let ns = interleave.header.frameDurationNs
          pending.append(MediaPacket(track: number, ptsNs: f.timeNs, durationNs: ns > 0 ? ns : nil, keyframe: true,
                                     data: f.data))
        }
        realAudio[number] = interleave
        continue
      }
      let duration = sizes.count == 1 ? (blockDurationNs ?? frameNs) : frameNs
      var packet = MediaPacket(track: number, ptsNs: pts, durationNs: duration, keyframe: keyframe, data: data)
      if track.kind == .audio, i == sizes.count - 1 {
        // The end of the stream: the padding the encoder added (DiscardPadding, negative values
        // trim the start and are not written by muxers), and the stated length of an unlaced block
        // (it only cuts audio that is clearly longer: the padded last block).
        if discardPaddingNs > 0 { packet.discardPaddingNs = discardPaddingNs }
        if sizes.count == 1, let stated = blockDurationNs { packet.statedDuration = (stated, 2 * timestampScale) }
      }
      pending.append(packet)
    }
  }

  /// An EBML variable-size integer (marker removed) at [offset] and its length.
  private static func vint(_ bytes: [UInt8], _ offset: Int) -> (Int64, Int)? {
    guard offset < bytes.count else { return nil }
    let first = bytes[offset]
    guard first != 0 else { return nil }
    var length = 1
    var mask: UInt8 = 0x80
    while first & mask == 0 {
      mask >>= 1
      length += 1
    }
    guard offset + length <= bytes.count else { return nil }
    var value = Int64(first & (mask &- 1))
    for i in 1..<length { value = value << 8 | Int64(bytes[offset + i]) }
    return (value, length)
  }
}
