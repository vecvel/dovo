// Standalone audio files (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): AMR (.amr / .awb),
// Monkey's Audio (.ape), WavPack (.wv with its .wvc correction file), TTA (.tta), Musepack (.mpc),
// DSD (.dsf, .dff) and raw AC-4 (.ac4). Each format has a small demuxer that knows its file layout
// and seek table; this reader puts it behind MediaReader, so the player, the probe and the MP4
// writer see one audio track like any other container's.
//
// Tags (ID3v2 at the start, APEv2 and ID3v1 at the end, or wherever the format points) are read
// into `tags`, cover art included.
//
// Nothing is logged (rule 30).

import Foundation

/// One standalone audio format's file layout.
protocol RawAudioDemuxer: AnyObject {
  var track: MediaTrack { get }
  /// The length in nanoseconds (0 when unknown).
  var durationNs: Int64 { get }
  /// Tags the format stores itself (DSF's ID3v2 block, DFF's DIIN chunk), merged with the file's.
  var ownTags: AudioFileTags? { get }
  /// Moves to the packet that holds [ns] (or the one before it, for formats with pre-roll).
  func seek(toNs ns: Int64)
  func nextPacket() -> MediaPacket?
}

extension RawAudioDemuxer {
  var ownTags: AudioFileTags? { nil }
}

/// The text tags and cover art of a file.
struct AudioFileTags {
  /// Lower-case common names: title, artist, album, albumartist, date, track, disc, genre, comment,
  /// composer; other fields keep their own (lower-cased) name.
  var fields: [String: String] = [:]
  var cover: Data?
  var coverMime: String?

  var isEmpty: Bool { fields.isEmpty && cover == nil }

  /// [other]'s fields and cover where this one has none.
  mutating func merge(_ other: AudioFileTags) {
    for (k, v) in other.fields where fields[k] == nil { fields[k] = v }
    if cover == nil, let c = other.cover {
      cover = c
      coverMime = other.coverMime
    }
  }
}

/// A raw-audio file as a container.
final class RawAudioReader: MediaReader {
  let container = MediaContainer.audioFile
  let demuxer: RawAudioDemuxer
  let tags: AudioFileTags
  var tracks: [MediaTrack] { [demuxer.track] }
  var durationNs: Int64 { demuxer.durationNs }

  init(_ demuxer: RawAudioDemuxer, tags: AudioFileTags) {
    self.demuxer = demuxer
    self.tags = tags
  }

  func seek(toNs ns: Int64, videoTrack: Int?) { demuxer.seek(toNs: ns) }

  func nextPacket() -> MediaPacket? { demuxer.nextPacket() }
}

/// What a format's opener gets.
struct RawAudioInput {
  let source: MediaByteSource
  /// Where the format's own data starts (after a leading ID3v2 tag).
  let start: Int64
  /// Where it ends (before trailing APEv2 / ID3v1 tags).
  let end: Int64
  let ext: String
  /// Opens a file next to this one with another extension (WavPack's .wvc), when there is one.
  let companion: (String) -> MediaByteSource?
}

enum RawAudioReaders {
  /// Extensions handled here; the first bytes still decide.
  static let extensions: Set<String> = ["amr", "awb", "ape", "mac", "wv", "tta", "mpc", "mp+", "mpp", "dsf", "dff", "ac4"]

  /// One format: whether [head] (from the format's start) is it, and its demuxer.
  struct Format {
    let matches: (_ head: [UInt8], _ ext: String) -> Bool
    let open: (RawAudioInput) -> RawAudioDemuxer?
  }

  /// Every format, tried in order. Formats register here.
  static var formats: [Format] {
    [
      Format(matches: { head, _ in AmrFileDemuxer.matches(head) }, open: { AmrFileDemuxer(input: $0) }),
      Format(matches: { head, _ in ApeFileDemuxer.matches(head) }, open: { ApeFileDemuxer(input: $0) }),
      Format(matches: { head, _ in WavPackFileDemuxer.matches(head) }, open: { WavPackFileDemuxer(input: $0) }),
      Format(matches: { head, _ in TtaFileDemuxer.matches(head) }, open: { TtaFileDemuxer(input: $0) }),
      Format(matches: { head, _ in MusepackFileDemuxer.matches(head) }, open: { MusepackFileDemuxer(input: $0) }),
      Format(matches: { head, _ in DsfFileDemuxer.matches(head) }, open: { DsfFileDemuxer(input: $0) }),
      Format(matches: { head, _ in DffFileDemuxer.matches(head) }, open: { DffFileDemuxer(input: $0) }),
      Format(matches: { head, ext in Ac4FileDemuxer.matches(head, ext: ext) }, open: { Ac4FileDemuxer(input: $0) }),
    ]
  }

  /// The reader for [source] when it is one of the standalone audio formats.
  static func open(_ source: MediaByteSource, extension ext: String, url: URL? = nil) -> RawAudioReader? {
    guard source.size > 8 else { return nil }
    var start: Int64 = 0
    var tags = AudioFileTags()
    // A leading ID3v2 tag (several, back to back, in some files).
    while let head = source.read(start, 10), let size = AudioTagReader.id3v2Size([UInt8](head)) {
      if let body = source.read(start, Int(min(Int64(size), source.size - start))) {
        tags.merge(AudioTagReader.id3v2([UInt8](body)))
      }
      start += Int64(size)
    }
    guard let head = source.read(start, Int(min(4096, source.size - start))).map({ [UInt8]($0) }), head.count >= 4 else {
      return nil
    }
    let trailing = AudioTagReader.trailing(source)
    tags.merge(trailing.tags)
    let input = RawAudioInput(source: source, start: start, end: max(start, trailing.end), ext: ext) { other in
      guard let url, url.isFileURL else { return nil }
      return ByteSources.open(url.deletingPathExtension().appendingPathExtension(other))
    }
    for format in formats where format.matches(head, ext) {
      guard let demuxer = format.open(input) else { continue }
      if let own = demuxer.ownTags {
        var merged = own
        merged.merge(tags)
        tags = merged
      }
      return RawAudioReader(demuxer, tags: tags)
    }
    return nil
  }
}

/// A demuxer over a list of packets known up front (a seek table, or a scan of frame headers).
final class IndexedAudioDemuxer: RawAudioDemuxer {
  struct Entry {
    var offset: Int64
    var size: Int
    /// The first sample of the packet.
    var sample: Int64
  }

  let track: MediaTrack
  let durationNs: Int64
  let ownTags: AudioFileTags?
  private let source: MediaByteSource
  private let entries: [Entry]
  private let totalSamples: Int64
  private let rate: Double
  /// Packets to decode before the seek target's packet, for formats whose decoders keep history.
  private let preRollPackets: Int
  /// Turns a packet's bytes into what the decoder takes (index, bytes); nil: the bytes as they are.
  private let assemble: ((Int, Data) -> Data?)?
  private var next = 0

  init(track: MediaTrack, source: MediaByteSource, entries: [Entry], totalSamples: Int64, preRollPackets: Int = 0,
       tags: AudioFileTags? = nil, assemble: ((Int, Data) -> Data?)? = nil) {
    self.track = track
    self.source = source
    self.entries = entries
    self.totalSamples = totalSamples
    rate = track.sampleRate
    self.preRollPackets = preRollPackets
    self.assemble = assemble
    ownTags = tags
    durationNs = rate > 0 ? Int64(Double(totalSamples) / rate * 1e9) : 0
  }

  var packetCount: Int { entries.count }

  func seek(toNs ns: Int64) {
    guard !entries.isEmpty, rate > 0 else { return }
    let target = Int64(Double(max(0, ns)) / 1e9 * rate)
    var lo = 0, hi = entries.count - 1
    while lo < hi {
      let mid = (lo + hi + 1) / 2
      if entries[mid].sample <= target { lo = mid } else { hi = mid - 1 }
    }
    next = max(0, lo - preRollPackets)
  }

  func nextPacket() -> MediaPacket? {
    while next < entries.count {
      let index = next
      let e = entries[index]
      next += 1
      guard e.size > 0, let raw = source.read(e.offset, e.size) else { continue }
      guard let data = assemble.map({ $0(index, raw) }) ?? raw else { continue }
      let end = index + 1 < entries.count ? entries[index + 1].sample : totalSamples
      return MediaPacket(track: track.number, ptsNs: ns(e.sample), durationNs: ns(end) - ns(e.sample), keyframe: true,
                         data: data)
    }
    return nil
  }

  private func ns(_ sample: Int64) -> Int64 { Int64((Double(sample) / rate * 1e9).rounded()) }
}

// MARK: - Tags

enum AudioTagReader {
  /// The whole size (header and footer included) of the ID3v2 tag [head] starts with.
  static func id3v2Size(_ head: [UInt8]) -> Int? {
    guard head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33, head[3] < 5, head[3] >= 2,
          head[6] & 0x80 == 0, head[7] & 0x80 == 0, head[8] & 0x80 == 0, head[9] & 0x80 == 0 else { return nil }
    let body = Int(head[6]) << 21 | Int(head[7]) << 14 | Int(head[8]) << 7 | Int(head[9])
    return 10 + body + (head[5] & 0x10 != 0 ? 10 : 0)
  }

  private static let id3Names: [String: String] = [
    "TIT2": "title", "TPE1": "artist", "TALB": "album", "TPE2": "albumartist", "TYER": "date", "TDRC": "date",
    "TRCK": "track", "TPOS": "disc", "TCON": "genre", "TCOM": "composer", "COMM": "comment",
    "TT2": "title", "TP1": "artist", "TAL": "album", "TP2": "albumartist", "TYE": "date", "TRK": "track",
    "TPA": "disc", "TCO": "genre", "TCM": "composer", "COM": "comment",
  ]

  /// The text frames and the front cover of an ID3v2.2 / 2.3 / 2.4 tag.
  static func id3v2(_ b: [UInt8]) -> AudioFileTags {
    var tags = AudioFileTags()
    guard b.count >= 10 else { return tags }
    let version = Int(b[3])
    var body = Array(b[10...])
    // Tag-wide unsynchronisation (2.2 / 2.3; 2.4 marks it per frame).
    if b[5] & 0x80 != 0, version < 4 { body = resync(body) }
    var i = 0
    if b[5] & 0x40 != 0, version >= 3, body.count >= 4 {
      let size = version == 4 ? syncsafe(body, 0) : Bytes.u32be(body, 0) + 4
      i = min(body.count, size)
    }
    let idLength = version == 2 ? 3 : 4, headerLength = version == 2 ? 6 : 10
    var pictureType = -1
    while i + headerLength <= body.count {
      guard body[i] != 0, let id = String(bytes: body[i..<(i + idLength)], encoding: .ascii) else { break }
      let size: Int
      if version == 2 {
        size = Int(body[i + 3]) << 16 | Int(body[i + 4]) << 8 | Int(body[i + 5])
      } else if version == 4 {
        size = syncsafe(body, i + 4)
      } else {
        size = Bytes.u32be(body, i + 4)
      }
      let start = i + headerLength
      guard size > 0, start + size <= body.count else { break }
      var frame = Array(body[start..<(start + size)])
      if version == 4 {
        let flags = body[i + 9]
        if flags & 0x02 != 0 { frame = resync(frame) }
        if flags & 0x01 != 0, frame.count >= 4 { frame.removeFirst(4) }
        if flags & 0x0C != 0 { i = start + size; continue } // compressed / encrypted
      }
      i = start + size
      if id == "APIC" || id == "PIC" {
        if let picture = id3Picture(frame, v22: id == "PIC"), tags.cover == nil || (picture.type == 3 && pictureType != 3) {
          tags.cover = picture.data
          tags.coverMime = picture.mime
          pictureType = picture.type
        }
      } else if let name = id3Names[id], tags.fields[name] == nil, !frame.isEmpty {
        // Several values in one 2.4 frame are separated by zeros.
        let text = (id.hasPrefix("COM") ? id3Comment(frame) : id3Text(frame))?.replacingOccurrences(of: "\u{0}", with: "; ")
        if let text, !text.isEmpty { tags.fields[name] = text }
      } else if id == "TXXX" || id == "TXX", let text = id3Text(frame) {
        let parts = text.components(separatedBy: "\u{0}")
        if parts.count >= 2, !parts[0].isEmpty { tags.fields[parts[0].lowercased()] = parts[1] }
      }
    }
    return tags
  }

  private static func syncsafe(_ b: [UInt8], _ i: Int) -> Int {
    Int(b[i] & 0x7F) << 21 | Int(b[i + 1] & 0x7F) << 14 | Int(b[i + 2] & 0x7F) << 7 | Int(b[i + 3] & 0x7F)
  }

  /// Undoes unsynchronisation (FF 00 → FF).
  private static func resync(_ b: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(b.count)
    var i = 0
    while i < b.count {
      out.append(b[i])
      if b[i] == 0xFF, i + 1 < b.count, b[i + 1] == 0 { i += 1 }
      i += 1
    }
    return out
  }

  /// Text in one of the four ID3 encodings (the encoding byte first).
  static func id3String(_ b: ArraySlice<UInt8>, encoding: UInt8) -> String? {
    var bytes = Array(b)
    switch encoding {
    case 1, 2:
      while bytes.count >= 2, bytes[bytes.count - 1] == 0, bytes[bytes.count - 2] == 0 { bytes.removeLast(2) }
      if encoding == 1 { return String(bytes: bytes, encoding: .utf16) }
      return String(bytes: bytes, encoding: .utf16BigEndian)
    case 3:
      while bytes.last == 0 { bytes.removeLast() }
      return String(bytes: bytes, encoding: .utf8)
    default:
      while bytes.last == 0 { bytes.removeLast() }
      return String(bytes: bytes, encoding: .isoLatin1)
    }
  }

  private static func id3Text(_ frame: [UInt8]) -> String? {
    guard let encoding = frame.first else { return nil }
    return id3String(frame[1...], encoding: encoding)
  }

  /// The end of a string that starts at [from] in [encoding] (past its terminator).
  private static func terminator(_ b: [UInt8], from: Int, encoding: UInt8) -> (end: Int, next: Int) {
    let wide = encoding == 1 || encoding == 2
    var i = from
    while i < b.count {
      if wide {
        if i + 1 < b.count, b[i] == 0, b[i + 1] == 0 { return (i, i + 2) }
        i += 2
      } else {
        if b[i] == 0 { return (i, i + 1) }
        i += 1
      }
    }
    return (b.count, b.count)
  }

  private static func id3Comment(_ frame: [UInt8]) -> String? {
    guard frame.count > 4 else { return nil }
    let encoding = frame[0]
    let description = terminator(frame, from: 4, encoding: encoding)
    guard description.next <= frame.count else { return nil }
    return id3String(frame[description.next...], encoding: encoding)
  }

  private static func id3Picture(_ frame: [UInt8], v22: Bool) -> (data: Data, mime: String, type: Int)? {
    guard frame.count > 6 else { return nil }
    let encoding = frame[0]
    var i = 1
    var mime: String
    if v22 {
      let format = String(bytes: frame[1..<4], encoding: .ascii)?.lowercased() ?? ""
      mime = format == "png" ? "image/png" : "image/jpeg"
      i = 4
    } else {
      let end = frame[1...].firstIndex(of: 0) ?? frame.count
      mime = String(bytes: frame[1..<end], encoding: .isoLatin1) ?? "image/jpeg"
      i = end + 1
    }
    guard i < frame.count else { return nil }
    let type = Int(frame[i])
    let description = terminator(frame, from: i + 1, encoding: encoding)
    guard description.next < frame.count else { return nil }
    let data = Data(frame[description.next...])
    if !mime.contains("/") { mime = "image/" + mime.lowercased() }
    return (data, mime, type)
  }

  private static let apeNames: [String: String] = [
    "title": "title", "artist": "artist", "album": "album", "album artist": "albumartist", "albumartist": "albumartist",
    "year": "date", "date": "date", "track": "track", "disc": "disc", "genre": "genre", "comment": "comment",
    "composer": "composer",
  ]

  /// APEv1 / APEv2 items (text, and the front cover from "Cover Art (Front)").
  static func ape(_ b: [UInt8], count: Int) -> AudioFileTags {
    var tags = AudioFileTags()
    var i = 0
    for _ in 0..<count {
      guard i + 9 <= b.count else { break }
      let size = Bytes.u32le(b, i), flags = Bytes.u32le(b, i + 4)
      let keyStart = i + 8
      guard let keyEnd = b[keyStart...].firstIndex(of: 0), size >= 0, keyEnd + 1 + size <= b.count else { break }
      let key = String(bytes: b[keyStart..<keyEnd], encoding: .ascii) ?? ""
      let value = Array(b[(keyEnd + 1)..<(keyEnd + 1 + size)])
      i = keyEnd + 1 + size
      let lower = key.lowercased()
      if (flags >> 1) & 3 == 1 {
        // Binary: a cover is "file name\0" then the picture.
        if lower.hasPrefix("cover art"), let zero = value.firstIndex(of: 0), tags.cover == nil || lower.contains("front") {
          let picture = Data(value[(zero + 1)...])
          tags.cover = picture
          tags.coverMime = picture.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
        }
      } else if let text = String(bytes: value, encoding: .utf8)?.replacingOccurrences(of: "\u{0}", with: "; "), !text.isEmpty {
        tags.fields[apeNames[lower] ?? lower] = text
      }
    }
    return tags
  }

  /// Tags at the end of the file (ID3v1, then an APE tag before it or at the very end) and where
  /// the audio ends.
  static func trailing(_ source: MediaByteSource) -> (tags: AudioFileTags, end: Int64) {
    var end = source.size
    var tags = AudioFileTags()
    var v1 = AudioFileTags()
    if end >= 128, let t = source.read(end - 128, 128).map({ [UInt8]($0) }), t[0] == 0x54, t[1] == 0x41, t[2] == 0x47 {
      func text(_ r: Range<Int>) -> String? {
        let bytes = t[r].prefix { $0 != 0 }
        let s = String(bytes: bytes, encoding: .isoLatin1)?.trimmingCharacters(in: .whitespaces)
        return (s?.isEmpty ?? true) ? nil : s
      }
      v1.fields["title"] = text(3..<33)
      v1.fields["artist"] = text(33..<63)
      v1.fields["album"] = text(63..<93)
      v1.fields["date"] = text(93..<97)
      if t[125] == 0, t[126] != 0 { v1.fields["track"] = String(t[126]) }
      end -= 128
    }
    // APE tag footer: "APETAGEX", version, size (items + footer), count, flags.
    if end >= 32, let f = source.read(end - 32, 32).map({ [UInt8]($0) }), Array(f[0..<8]) == Array("APETAGEX".utf8) {
      let version = Bytes.u32le(f, 8), size = Bytes.u32le(f, 12), count = Bytes.u32le(f, 16), flags = Bytes.u32le(f, 20)
      let hasHeader = version >= 2000 && flags & (1 << 31) != 0
      if size >= 32, Int64(size) <= end, let items = source.read(end - Int64(size), size - 32) {
        tags = ape([UInt8](items), count: count)
        end -= Int64(size) + (hasHeader ? 32 : 0)
      }
    }
    tags.merge(v1)
    return (tags, max(0, end))
  }
}
