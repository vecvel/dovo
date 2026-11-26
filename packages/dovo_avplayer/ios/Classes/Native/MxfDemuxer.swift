// OWNER: NAT-07
//
// Dovo's own MXF reader (SMPTE ST 377-1 and its essence mappings; docs/v1.2/player/NATIVE_ENGINE.md,
// containers). MXF is a sequence of KLV triplets (a 16-byte SMPTE label, a BER length, the value):
//
// - Partitions: the header partition (after an optional run-in of up to 64 KB), body partitions
//   and the footer, found through the Random Index Pack at the end or by following each pack's
//   previous-partition offset back from the footer. Each pack gives the essence's body SID and
//   offset, so an index table's stream offsets turn into file offsets.
// - Header metadata: the primer and the local sets (2-byte tags) of the preface, packages, tracks,
//   sequences, source clips and descriptors, resolved by instance UID. Every file (source) package
//   track with a track number and a picture or sound descriptor becomes a track; with a multiple
//   descriptor the sub-descriptor linked to the track (or the next unused one of its kind) is
//   used. A header that is open or incomplete is completed from the footer's copy.
// - Codecs from the picture / sound coding labels: MPEG-2 (D-10 / IMX, XDCAM, XDCAM HD), MPEG-4
//   Part 2 (XDCAM proxy), H.264 / AVC-Intra (Annex B, rewritten with an avcC from the in-band
//   parameter sets), VC-3 / DNxHD, JPEG 2000, ProRes, DV, VC-1, uncompressed; PCM (BWF, AES3,
//   D-10's 8-channel AES3 elements unpacked to plain PCM), A-law, AC-3, MPEG audio, AAC.
// - Essence: frame-wrapped elements are one packet each; clip-wrapped ones are cut into edit
//   units (the index table's entries or constant edit-unit size for pictures, the sound's block
//   size times the samples of an edit unit for sound).
// - Times: edit units at the track's edit rate; long-GOP MPEG-2 takes presentation times from the
//   index table's temporal offsets, or else from each picture's GOP and temporal reference.
// - Seeking: the index table (key frame offsets and stream offsets) when the file has one, else
//   seek points a background pass over the KLV headers collects.
//
// Nothing is logged (rule 30).

import Foundation

final class MxfDemuxer: MediaReader {
  let container = MediaContainer.mxf
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  /// A header partition pack's key up to its kind byte (the reader also finds one after a run-in).
  static let partitionPrefix: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02]

  private enum Codec {
    case mpeg2, mpeg4, h264, other
  }

  private final class Track {
    var media: MediaTrack
    /// The essence element key's last four bytes.
    let number: UInt32
    let editRate: Double
    let codec: Codec
    /// Sound: bytes per sample frame; D-10 AES3 elements need unpacking.
    var blockAlign = 0
    var aes3 = false
    var aes3Bits = 24
    /// Edit units (pictures) or sample frames (sound) read so far.
    var count: Int64 = 0
    var clock = MpegPictureClock()
    var sawFirst = false

    init(media: MediaTrack, number: UInt32, editRate: Double, codec: Codec) {
      self.media = media
      self.number = number
      self.editRate = editRate
      self.codec = codec
    }

    var isVideo: Bool { media.kind == .video }
    var frameNs: Int64 { clampedInt64(1e9 / max(editRate, 0.001)) }
  }

  private struct Partition {
    let offset: Int64
    let bodySID: UInt32
    let bodyOffset: Int64
    let indexSID: UInt32
    /// Where its essence starts (after its header metadata and index).
    let essenceStart: Int64
  }

  /// One index entry, in stored order.
  private struct IndexEntry {
    let temporalOffset: Int8
    let keyFrameOffset: Int8
    let flags: UInt8
    let streamOffset: Int64
  }

  private let source: MediaByteSource
  private let bytes: ForwardBytes
  private var all: [Track] = []
  private var byNumber: [UInt32: Track] = [:]
  private var anchor: Track?
  private var position: Int64 = 0
  private var firstEssence: Int64 = 0
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  private var partitions: [Partition] = []
  // The anchor's index: stored order entries, presentation index per stored index.
  private var entries: [IndexEntry] = []
  private var presentation: [Int64] = []
  private var editUnitBytes: Int64 = 0
  private var indexBodySID: UInt32 = 0
  private var seekIndex: ElementarySeekIndex?
  /// After a seek into a clip-wrapped element: where reading resumes inside it.
  private var resumeInside: Int64?

  init?(source: MediaByteSource) {
    self.source = source
    bytes = ForwardBytes(source, chunk: 256 * 1024)
    guard let header = findHeader() else { return nil }
    readPartitions(from: header)
    var sets = readMetadata(at: header)
    // An open or incomplete header is completed by later copies (the footer's is final).
    for p in partitions where p.offset != header {
      for (k, v) in readMetadata(at: p.offset) { sets[k] = v }
    }
    buildTracks(sets)
    guard !all.isEmpty else { return nil }
    readIndex(sets: sets)
    if let first = all.first(where: { $0.isVideo }) ?? all.first { anchor = first }
    finishTracks()
    tracks = all.map(\.media)
    if entries.isEmpty, editUnitBytes == 0 {
      let index = ElementarySeekIndex()
      let scanner = MxfScanner(source: source, start: firstEssence, anchor: anchor?.number ?? 0,
                               frameNs: anchor?.frameNs ?? 40_000_000)
      if source.size <= ElementaryStreams.smallFile * 4 { _ = index.buildNow(with: scanner) } else { index.build(with: scanner) }
      seekIndex = index
    }
    if durationNs == 0, let anchor {
      if !entries.isEmpty {
        durationNs = Int64(entries.count) * anchor.frameNs
      } else if editUnitBytes > 0 {
        durationNs = Bytes.mul((source.size - firstEssence) / editUnitBytes, anchor.frameNs)
      } else if let end = seekIndex?.finalNs {
        durationNs = end
      }
    }
    position = firstEssence
  }

  deinit { seekIndex?.cancel() }

  // MARK: - KLV

  private struct Klv {
    let key: [UInt8]
    let offset: Int64
    let valueStart: Int64
    let length: Int64
    var end: Int64 { valueStart + length }
  }

  private func klv(at at: Int64) -> Klv? {
    let h = Array(bytes.bytes(at, 25))
    guard h.count >= 17, h[0] == 0x06, h[1] == 0x0E, h[2] == 0x2B, h[3] == 0x34 else { return nil }
    let first = h[16]
    var length: Int64
    var used = 1
    if first < 0x80 {
      length = Int64(first)
    } else {
      let n = Int(first & 0x7F)
      guard n >= 1, n <= 8, 17 + n <= h.count else { return nil }
      length = 0
      for k in 0..<n { length = length << 8 | Int64(h[17 + k]) }
      used += n
    }
    guard length >= 0, length <= 1 << 48 else { return nil }
    return Klv(key: Array(h[0..<16]), offset: at, valueStart: at + 16 + Int64(used), length: length)
  }

  private static func isFill(_ key: [UInt8]) -> Bool {
    key[4] == 0x01 && key[8] == 0x03 && key[9] == 0x01 && key[10] == 0x02 && key[11] == 0x10
  }

  private func findHeader() -> Int64? {
    let head = Array(bytes.bytes(0, 65536 + 16))
    var i = 0
    while i + 16 <= head.count {
      if head[i] == 0x06, Array(head[i..<(i + 14)]) == Self.partitionPrefix { return Int64(i) }
      i += 1
    }
    return nil
  }

  private func partition(at at: Int64) -> (Partition, footer: Int64, kind: UInt8)? {
    guard let k = klv(at: at), k.key[4] == 0x02, k.key[5] == 0x05, k.key[13] >= 2, k.key[13] <= 4, k.length >= 88 else { return nil }
    let v = Array(bytes.bytes(k.valueStart, 88))
    guard v.count == 88 else { return nil }
    // Capped like every 64-bit file field, so the sums below can't overflow.
    func u64(_ i: Int) -> Int64 { max(0, min(Int64(Bytes.u32be(v, i)) << 32 | Int64(Bytes.u32be(v, i + 4)), 1 << 48)) }
    let headerBytes = u64(32), indexBytes = u64(40)
    // The header metadata (and the byte counts) start after the fill that aligns the pack.
    var metadata = k.end
    while let f = klv(at: metadata), Self.isFill(f.key) { metadata = f.end }
    let p = Partition(offset: at, bodySID: UInt32(Bytes.u32be(v, 60)), bodyOffset: u64(52), indexSID: UInt32(Bytes.u32be(v, 48)),
                      essenceStart: metadata + headerBytes + indexBytes)
    return (p, u64(24), k.key[14])
  }

  /// Every partition, from the Random Index Pack or by walking back from the footer.
  private func readPartitions(from header: Int64) {
    var offsets: [Int64] = []
    let runIn = header
    if source.size > 20, let tail = source.read(source.size - 4, 4) {
      let length = Int64(Bytes.u32be([UInt8](tail), 0))
      if length > 20, length < source.size, let k = klv(at: source.size - length), k.key[13] == 0x11 {
        let body = Array(bytes.bytes(k.valueStart, Int(min(k.length, 1 << 20))))
        var i = 0
        while i + 12 <= body.count - 4 {
          let offset = Int64(Bytes.u32be(body, i + 4)) << 32 | Int64(Bytes.u32be(body, i + 8))
          offsets.append(runIn + max(0, min(offset, 1 << 48)))
          i += 12
        }
      }
    }
    if offsets.isEmpty, let (_, footer, _) = partition(at: header) {
      offsets.append(header)
      var at = footer > 0 ? runIn + footer : 0
      var hops = 0
      while at > header, hops < 100_000, let (p, _, _) = partition(at: at) {
        offsets.append(at)
        hops += 1
        guard let k = klv(at: at) else { break }
        let previous = Int64(Bytes.u32be(Array(bytes.bytes(k.valueStart + 16, 8)), 0)) << 32
          | Int64(Bytes.u32be(Array(bytes.bytes(k.valueStart + 20, 4)), 0))
        let next = runIn + max(0, min(previous, 1 << 48))
        if next >= at || p.offset == next { break }
        at = next
      }
    }
    if offsets.isEmpty { offsets = [header] }
    partitions = Array(Set(offsets)).sorted().compactMap { partition(at: $0)?.0 }
    // Reading walks every KLV after the header pack: metadata and index segments are skipped by key.
    firstEssence = klv(at: header)?.end ?? header
  }

  // MARK: - Header metadata

  /// One local set: its kind (the 14th key byte) and items by tag.
  private struct LocalSet {
    let key: [UInt8]
    var items: [UInt16: [UInt8]]
    /// Items under dynamic tags (0x8000 and up), by the label the primer gives them.
    var dynamic: [[UInt8]: [UInt8]] = [:]
    var kind: UInt8 { key[14] }
  }

  /// A writer's private label for the MPEG-4 Part 2 configuration (VOS / VO / VOL headers) of a
  /// picture descriptor whose stream doesn't repeat it.
  private static let mpeg4ConfigLabel: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x04, 0x01, 0x01, 0x01, 0x0E, 0x06, 0x06, 0x02,
                                                   0x02, 0x01, 0x00, 0x00]

  /// The primer pack's dynamic tags: each local tag's label.
  private static func primer(_ v: [UInt8]) -> [UInt16: [UInt8]] {
    guard v.count >= 8 else { return [:] }
    let count = Bytes.u32be(v, 0), size = Bytes.u32be(v, 4)
    guard size >= 18 else { return [:] }
    var out: [UInt16: [UInt8]] = [:]
    for e in 0..<min(count, (v.count - 8) / size) {
      let at = 8 + e * size
      let tag = UInt16(Bytes.u16be(v, at))
      if tag >= 0x8000 { out[tag] = Array(v[(at + 2)..<(at + 18)]) }
    }
    return out
  }

  /// The local sets of the header metadata in the partition at [at], by instance UID.
  private func readMetadata(at at: Int64) -> [[UInt8]: LocalSet] {
    guard let pack = klv(at: at), let (p, _, _) = partition(at: at) else { return [:] }
    var start = pack.end
    while let f = klv(at: start), Self.isFill(f.key) { start = f.end }
    guard p.essenceStart > start else { return [:] }
    var sets: [[UInt8]: LocalSet] = [:]
    var cursor = start
    let end = min(p.essenceStart, source.size)
    var count = 0
    var labels: [UInt16: [UInt8]] = [:]
    while cursor < end, count < 1_000_000, let k = klv(at: cursor) ?? sync(from: cursor, limit: end) {
      count += 1
      if k.key[4] == 0x02, k.key[5] == 0x05, k.key[13] == 0x05, k.length < 1 << 20, let value = source.read(k.valueStart, Int(k.length)) {
        labels = Self.primer([UInt8](value))
      } else if k.key[4] == 0x02, k.key[5] == 0x53, k.length < 16 << 20, let value = source.read(k.valueStart, Int(k.length)) {
        let v = [UInt8](value)
        var items: [UInt16: [UInt8]] = [:]
        var dynamic: [[UInt8]: [UInt8]] = [:]
        var i = 0
        while i + 4 <= v.count {
          let tag = UInt16(Bytes.u16be(v, i)), length = Bytes.u16be(v, i + 2)
          guard i + 4 + length <= v.count else { break }
          items[tag] = Array(v[(i + 4)..<(i + 4 + length)])
          if tag >= 0x8000, let label = labels[tag] { dynamic[label] = items[tag] }
          i += 4 + length
        }
        if let uid = items[0x3C0A], uid.count == 16 {
          sets[uid] = LocalSet(key: k.key, items: items, dynamic: dynamic)
        } else if k.key[13] == 0x10 {
          // An index table segment (no instance UID in older files): keyed by its offset.
          var key = [UInt8](repeating: 0xFF, count: 8)
          withUnsafeBytes(of: k.offset.bigEndian) { key += $0 }
          sets[key] = LocalSet(key: k.key, items: items)
        }
      }
      cursor = k.end
    }
    return sets
  }

  private static func refs(_ v: [UInt8]?) -> [[UInt8]] {
    guard let v, v.count >= 8 else { return [] }
    let count = Bytes.u32be(v, 0), size = Bytes.u32be(v, 4)
    guard size == 16 else { return [] }
    return (0..<count).compactMap { k in 8 + k * 16 + 16 <= v.count ? Array(v[(8 + k * 16)..<(8 + k * 16 + 16)]) : nil }
  }

  private static func u32(_ v: [UInt8]?) -> Int? { v.flatMap { $0.count >= 4 ? Bytes.u32be($0, 0) : nil } }

  private static func u64(_ v: [UInt8]?) -> Int64? {
    v.flatMap { $0.count >= 8 ? max(0, min(Int64(Bytes.u32be($0, 0)) << 32 | Int64(Bytes.u32be($0, 4)), 1 << 48)) : nil }
  }

  private static func rational(_ v: [UInt8]?) -> Double? {
    guard let v, v.count >= 8 else { return nil }
    let num = Int32(bitPattern: UInt32(Bytes.u32be(v, 0))), den = Int32(bitPattern: UInt32(Bytes.u32be(v, 4)))
    return den != 0 ? Double(num) / Double(den) : nil
  }

  /// Whether label [ul] matches [prefix] from byte 8 on (the version byte 7 differs between files).
  private static func matches(_ ul: [UInt8]?, _ prefix: [UInt8]) -> Bool {
    guard let ul, ul.count == 16, prefix.count <= 8 else { return false }
    return Array(ul[8..<(8 + prefix.count)]) == prefix
  }

  private func buildTracks(_ sets: [[UInt8]: LocalSet]) {
    var used = Set<[UInt8]>()
    var number = 0
    // Source packages that describe essence: those with a descriptor.
    let packages = sets.values.filter { $0.kind == 0x37 && $0.items[0x4701] != nil }
      .sorted { ($0.items[0x4401] ?? []).lexicographicallyPrecedes($1.items[0x4401] ?? []) }
    for package in packages {
      guard let descriptorRef = package.items[0x4701], let descriptor = sets[descriptorRef] else { continue }
      let subs = Self.refs(descriptor.items[0x3F01]).compactMap { sets[$0] }
      for trackRef in Self.refs(package.items[0x4403]) {
        guard let t = sets[trackRef], let trackNumber = Self.u32(t.items[0x4804]), trackNumber != 0,
              let editRate = Self.rational(t.items[0x4B01]), editRate >= 0.001, editRate <= 1_000_000 else { continue }
        let trackID = Self.u32(t.items[0x4801]) ?? 0
        let duration = t.items[0x4803].flatMap { sets[$0] }.flatMap { Self.u64($0.items[0x0202]) }
        // The descriptor of this track: the linked sub-descriptor, else the only one.
        var d: LocalSet? = subs.isEmpty ? descriptor : subs.first { Self.u32($0.items[0x3006]) == trackID }
        if d == nil {
          let soundKey = UInt8(trackNumber >> 24 & 0xFF) == 0x16 || UInt8(trackNumber >> 24 & 0xFF) == 0x06
          d = subs.first { s in
            let uid = s.items[0x3C0A] ?? []
            return !used.contains(uid) && (soundKey ? s.items[0x3D03] != nil : s.items[0x3D03] == nil)
          }
        }
        guard let desc = d else { continue }
        used.insert(desc.items[0x3C0A] ?? [])
        number += 1
        guard let track = makeTrack(desc, number: number, editRate: editRate, trackNumber: UInt32(trackNumber),
                                    duration: duration) else { continue }
        all.append(track)
        byNumber[track.number] = track
      }
    }
  }

  private func makeTrack(_ d: LocalSet, number: Int, editRate: Double, trackNumber: UInt32, duration: Int64?) -> Track? {
    var m = MediaTrack()
    m.number = number
    let container = d.items[0x3004]
    let picture = d.items[0x3201]
    let sound = d.items[0x3D06]
    let isSound = d.items[0x3D03] != nil || d.items[0x3D07] != nil
    var codec = Codec.other
    if !isSound {
      // Data (ANC, timecode) descriptors have neither picture nor sound fields.
      guard picture != nil || d.items[0x3203] != nil || d.items[0x3202] != nil else { return nil }
      m.kind = .video
      m.width = Self.u32(d.items[0x3203]) ?? 0
      m.height = Self.u32(d.items[0x3202]) ?? 0
      // Frame layout 1 (separate fields) stores field height.
      if let layout = d.items[0x320C]?.first, layout == 1 || layout == 4 { m.height *= 2 }
      if let aspect = Self.rational(d.items[0x320E]), aspect > 0, m.height > 0 {
        let dw = Int((Double(m.height) * aspect).rounded())
        if abs(dw - m.width) > 2 { (m.displayWidth, m.displayHeight) = (dw, m.height) }
      }
      if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x01, 0x20]) {
        m.codecId = "V_MPEG4/ISO/ASP"
        codec = .mpeg4
        if let config = d.dynamic[Self.mpeg4ConfigLabel], !config.isEmpty { m.codecPrivate = Data(config) }
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x01, 0x31]) || Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x01, 0x32])
                  || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x10]) {
        m.codecId = NalCodec.h264.codecId
        codec = .h264
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x01]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x01])
                  || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x04, 0x60]) || d.kind == 0x51 && picture == nil {
        m.codecId = "V_MPEG2"
        codec = .mpeg2
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x03, 0x01]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x0C]) {
        m.codecId = "V_JPEG2000"
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x71]) || Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x03, 0x02])
                  || Self.matches(picture, [0x0E, 0x04, 0x02, 0x01, 0x02, 0x04]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x11]) {
        m.codecId = "V_QUICKTIME/AVdn"
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x03, 0x06]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x1C])
                  || Self.matches(picture, [0x0E, 0x04, 0x02, 0x01, 0x02, 0x11]) {
        m.codecId = "V_PRORES"
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x02]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x02]) {
        m.codecId = "V_DV"
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x02, 0x04]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x12]) {
        m.codecId = "V_VC1"
      } else if Self.matches(picture, [0x04, 0x01, 0x02, 0x01]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x05]) {
        m.codecId = "V_UNCOMPRESSED"
      } else {
        m.codecId = "V_MXF/" + (picture ?? container ?? []).suffix(8).map { String(format: "%02x", $0) }.joined()
      }
      m.defaultDurationNs = clampedInt64(1e9 / editRate)
    } else {
      m.kind = .audio
      m.sampleRate = Self.rational(d.items[0x3D03]).flatMap { $0 >= 1 && $0 <= 1_536_000 ? $0 : nil } ?? 48000
      m.channels = Self.u32(d.items[0x3D07]) ?? 1
      let bits = Self.u32(d.items[0x3D01]) ?? 16
      m.bitDepth = bits
      if Self.matches(sound, [0x04, 0x02, 0x02, 0x02, 0x03, 0x01]) {
        m.codecId = "A_MS/ACM/0006" // A-law: one byte per sample, whatever the descriptor says
        m.bitDepth = 8
      } else if Self.matches(sound, [0x04, 0x02, 0x02, 0x02, 0x03, 0x02, 0x01]) {
        m.codecId = "A_AC3"
      } else if Self.matches(sound, [0x04, 0x02, 0x02, 0x02, 0x03, 0x02, 0x05]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x04, 0x40]) {
        m.codecId = "A_MPEG/L2"
      } else if Self.matches(sound, [0x04, 0x02, 0x02, 0x02, 0x03, 0x03]) || Self.matches(sound, [0x04, 0x02, 0x02, 0x02, 0x04])
                  || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x16]) || Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x17]) {
        m.codecId = "A_AAC"
      } else if Self.matches(sound, [0x04, 0x02, 0x02, 0x01, 0x7E]) {
        m.codecId = "A_PCM/INT/BIG"
      } else {
        m.codecId = "A_PCM/INT/LIT"
      }
    }
    if let duration = Self.u64(d.items[0x3002]).flatMap({ $0 > 0 && $0 < 1 << 40 ? $0 : nil }) ?? duration, duration > 0, duration < 1 << 40 {
      durationNs = max(durationNs, clampedInt64(Double(duration) * 1e9 / editRate))
    }
    let t = Track(media: m, number: trackNumber, editRate: editRate, codec: codec)
    if m.kind == .audio {
      // The descriptor's block align, unless it disagrees with the channels and sample size.
      let computed = m.channels * (((m.bitDepth ?? 16) + 7) / 8)
      let blockAlign = Self.u32(d.items[0x3D0A]) ?? 0
      t.blockAlign = blockAlign > 0 && (d.items[0x3D01] == nil || blockAlign == computed) && m.bitDepth != 8 ? blockAlign : computed
      // D-10 sound: AES3 elements of 8 channel slots, 32 bits each.
      if Self.matches(container, [0x0D, 0x01, 0x03, 0x01, 0x02, 0x01]) {
        t.aes3 = true
        t.aes3Bits = m.bitDepth ?? 24
        t.blockAlign = m.channels * (t.aes3Bits > 16 ? 3 : 2)
        t.media.bitDepth = t.aes3Bits > 16 ? 24 : 16
      }
    }
    return t
  }

  /// Codec configuration and picture facts from each track's first element.
  private func finishTracks() {
    var at = firstEssence
    var hops = 0
    var waiting = Set(all.filter { $0.isVideo && $0.codec != .other }.map(\.number))
    while !waiting.isEmpty, hops < 4096, let k = klv(at: at) {
      hops += 1
      if Self.isEssence(k.key), let t = byNumber[Self.trackNumber(k.key)], waiting.contains(t.number),
         let data = source.read(k.valueStart, Int(min(k.length, 8 << 20))) {
        waiting.remove(t.number)
        let b = [UInt8](data)
        switch t.codec {
        case .mpeg2:
          if let seq = StartCodeVideo.mpegSequence(b) {
            t.media.codecPrivate = seq.header
            t.media.width = seq.width
            t.media.height = seq.height
            if !seq.mpeg2 { t.media.codecId = "V_MPEG1" }
            if let dw = seq.displayWidth { (t.media.displayWidth, t.media.displayHeight) = (dw, seq.height) }
          }
        case .mpeg4:
          // Everything before the first VOP is the configuration, when it holds the VOL (a stream
          // may start with a GOV only, its VOL in the descriptor).
          var i = 0
          var vol = false
          while i + 3 < b.count, !(b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && b[i + 3] == 0xB6) {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1, (0x20...0x2F).contains(b[i + 3]) { vol = true }
            i += 1
          }
          if i > 0, vol || t.media.codecPrivate == nil { t.media.codecPrivate = Data(b[0..<i]) }
        case .h264:
          var sets = VideoParameterSets(codec: .h264)
          data.withUnsafeBytes { _ = sets.collect($0, AnnexB.units($0)) }
          if let record = sets.record(), let info = sets.info {
            t.media.codecPrivate = record
            let rate = t.media.defaultDurationNs
            info.apply(to: &t.media)
            t.media.defaultDurationNs = rate
          }
        case .other:
          break
        }
      }
      at = k.end
    }
  }

  // MARK: - Index tables

  private func readIndex(sets: [[UInt8]: LocalSet]) {
    guard let anchorTrack = all.first(where: { $0.isVideo }) ?? all.first else { return }
    var segments = sets.values.filter { $0.key[10] == 0x02 && $0.key[13] == 0x10 && $0.key[14] == 0x01 }.map { s -> (start: Int64, set: LocalSet) in
      (Self.u64(s.items[0x3F0C]) ?? 0, s)
    }
    segments.sort { $0.start < $1.start }
    var seen = Set<Int64>()
    for (start, s) in segments {
      let body = UInt32(Self.u32(s.items[0x3F07]) ?? 0)
      if indexBodySID == 0 { indexBodySID = body }
      guard body == indexBodySID else { continue }
      if let unit = Self.u32(s.items[0x3F05]), unit > 0 { editUnitBytes = Int64(unit) }
      guard let array = s.items[0x3F0A], array.count >= 8, !seen.contains(start) else { continue }
      seen.insert(start)
      let count = Bytes.u32be(array, 0), length = Bytes.u32be(array, 4)
      guard length >= 11 else { continue }
      // Entries for edit units already covered by an earlier segment are left out.
      let skip = max(0, Int(Int64(entries.count) - start))
      for k in skip..<count where 8 + k * length + 11 <= array.count {
        let e = 8 + k * length
        var offset: Int64 = 0
        for j in 0..<8 { offset = offset << 8 | Int64(array[e + 3 + j]) }
        offset = max(0, min(offset, 1 << 48))
        entries.append(IndexEntry(temporalOffset: Int8(bitPattern: array[e]), keyFrameOffset: Int8(bitPattern: array[e + 1]),
                                  flags: array[e + 2], streamOffset: offset))
      }
    }
    // Some writers add one entry past the last edit unit (the container's size).
    if let d = segments.first.flatMap({ Self.u64($0.set.items[0x3F0D]) }), d > 0, entries.count == Int(d) + 1 { entries.removeLast() }
    guard !entries.isEmpty else { return }
    // Presentation index of each stored edit unit: entry x shows the frame stored at x + offset.
    presentation = Array(0..<Int64(entries.count))
    if anchorTrack.codec == .mpeg2 || anchorTrack.codec == .h264 || anchorTrack.codec == .mpeg4 {
      for (x, e) in entries.enumerated() {
        let stored = x + Int(e.temporalOffset)
        if stored >= 0, stored < presentation.count { presentation[stored] = Int64(x) }
      }
    }
  }

  /// The file offset of essence stream offset [offset] of the indexed body.
  private func fileOffset(stream offset: Int64) -> Int64? {
    let body = partitions.filter { $0.bodySID == indexBodySID && $0.bodyOffset <= offset }
    guard let p = body.max(by: { $0.bodyOffset < $1.bodyOffset }) else { return nil }
    return p.essenceStart + (offset - p.bodyOffset)
  }

  // MARK: - Reading

  private static func isEssence(_ key: [UInt8]) -> Bool {
    key[4] == 0x01 && key[5] == 0x02 && key[6] == 0x01 && (key[8] == 0x0D || key[8] == 0x0E) && key[10] == 0x03 && key[11] == 0x01
  }

  private static func trackNumber(_ key: [UInt8]) -> UInt32 {
    UInt32(key[12]) << 24 | UInt32(key[13]) << 16 | UInt32(key[14]) << 8 | UInt32(key[15])
  }

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      guard position < source.size, let k = klv(at: position) ?? sync(from: position, limit: min(source.size, position + 1 << 20)) else {
        return nil
      }
      position = k.end
      guard Self.isEssence(k.key), let t = byNumber[Self.trackNumber(k.key)], k.length > 0 else { continue }
      read(t, k)
    }
    let p = pending[pendingHead]
    pendingHead += 1
    return p
  }

  /// After damage (or a writer's stray bytes): the next KLV key from [from] up to [limit].
  private func sync(from: Int64, limit: Int64) -> Klv? {
    var at = from + 1
    while at + 17 < limit {
      let window = Array(bytes.bytes(at, Int(min(64 * 1024, limit - at))))
      guard window.count >= 4 else { return nil }
      var i = 0
      while i + 4 <= window.count {
        if window[i] == 0x06, window[i + 1] == 0x0E, window[i + 2] == 0x2B, window[i + 3] == 0x34,
           let k = klv(at: at + Int64(i)) {
          return k
        }
        i += 1
      }
      at += Int64(max(window.count - 3, 1))
    }
    return nil
  }

  private func read(_ t: Track, _ k: Klv) {
    if t.isVideo {
      // A clip-wrapped picture track: its edit units from the index.
      let units = pictureUnits(t, k)
      for (offset, whole) in units {
        // The file's cut last element: its picture goes out short (the decoder conceals the rest).
        let length = Int(min(Int64(whole), source.size - offset))
        guard length > 0, length < 256 << 20, let data = source.read(offset, length) else { continue }
        // Some writers put several pictures (a GOP) in one element: one packet per picture.
        for range in Self.pictures(data, codec: t.codec, record: t.media.codecPrivate) {
          picture(t, range.count == data.count ? data : data.subdata(in: range))
        }
      }
      return
    }
    // Sound: one edit unit per element when frame-wrapped; clip-wrapped values in edit-unit chunks.
    let samplesPerUnit = max(1, Bytes.int((t.media.sampleRate / t.editRate).rounded(.up)))
    var start = k.valueStart
    if let resume = resumeInside, resume > k.valueStart, resume < k.end, t.blockAlign > 0 {
      start = k.valueStart + (resume - k.valueStart) / Int64(t.blockAlign) * Int64(t.blockAlign)
    }
    // An element of up to ten seconds is one packet; a clip-wrapped track's one huge element is cut
    // into edit units.
    let unitBytes = max(t.blockAlign, 1) * samplesPerUnit
    let tenSeconds = Int64(max(t.blockAlign, 1)) * Int64(t.media.sampleRate * 10)
    let chunk = t.aes3 || k.length <= tenSeconds ? Int(k.length) : unitBytes
    var at = start
    while at < k.end {
      let length = Int(min(Int64(chunk), k.end - at))
      guard length > 0, let raw = source.read(at, length) else { return }
      at += Int64(length)
      let data = t.aes3 ? Self.unpackAes3(raw, channels: t.media.channels, bits: t.aes3Bits) : raw
      let frames = t.blockAlign > 0 ? Int64(data.count / t.blockAlign) : 0
      let ns = clampedInt64(Double(t.count) * 1e9 / t.media.sampleRate)
      let duration = clampedInt64(Double(frames) * 1e9 / t.media.sampleRate)
      t.count += frames
      pending.append(MediaPacket(track: t.media.number, ptsNs: ns, durationNs: duration, keyframe: true, data: data))
    }
  }

  /// The (offset, length) of the pictures inside element [k]: the whole value when frame-wrapped.
  private func pictureUnits(_ t: Track, _ k: Klv) -> [(Int64, Int)] {
    // Clip-wrapped: the element holds many edit units (more than two of the index's).
    var unit: Int64 = 0
    if editUnitBytes > 0 {
      unit = editUnitBytes
    } else if entries.count > 1 {
      unit = entries.indices.dropFirst().map { entries[$0].streamOffset - entries[$0 - 1].streamOffset }.max() ?? 0
    }
    let isClip = t === anchor && unit > 0 && k.length > 2 * unit
    guard isClip else { return [(k.valueStart, Int(k.length))] }
    var out: [(Int64, Int)] = []
    if !entries.isEmpty {
      // Stream offsets count from the element's value, or from its key in some writers.
      let base = entries[0].streamOffset == 0 ? k.valueStart : k.offset
      for (i, e) in entries.enumerated() where i >= Int(t.count) {
        let next = i + 1 < entries.count ? entries[i + 1].streamOffset : k.end - base
        out.append((base + e.streamOffset, Int(next - e.streamOffset)))
      }
      return out
    }
    if editUnitBytes > 0 {
      var at = Bytes.add(k.valueStart, Bytes.mul(t.count, editUnitBytes))
      while at + editUnitBytes <= k.end {
        out.append((at, Int(editUnitBytes)))
        at += editUnitBytes
      }
      return out
    }
    return [(k.valueStart, Int(k.length))]
  }

  private func picture(_ t: Track, _ data: Data) {
    let stored = t.count
    t.count += 1
    var payload = data
    var key = true
    var pts = Bytes.mul(stored, t.frameNs)
    switch t.codec {
    case .mpeg2:
      key = Self.mpegKey(data)
      if !presentation.isEmpty, t === anchor, Int(stored) < presentation.count {
        pts = Bytes.mul(presentation[Int(stored)], t.frameNs)
      } else if let shown = t.clock.presentation(data, decodeIndex: stored) {
        pts = Bytes.mul(shown, t.frameNs)
      }
      if !t.sawFirst, let header = NativeFormats.mpegSequenceHeader(t.media) {
        payload = NativeFormats.withMpegSequenceHeader(data, header: header)
      }
    case .mpeg4:
      key = data.withUnsafeBytes { raw -> Bool in
        var i = 0
        while i + 4 < raw.count {
          if raw[i] == 0, raw[i + 1] == 0, raw[i + 2] == 1, raw[i + 3] == 0xB6 { return raw[i + 4] >> 6 == 0 }
          i += 1
        }
        return false
      }
      if !presentation.isEmpty, t === anchor, Int(stored) < presentation.count { pts = Bytes.mul(presentation[Int(stored)], t.frameNs) }
    case .h264:
      let (out, k) = NalFraming.annexB(.h264).frame(data, opaqueKeyframe: true)
      payload = out
      key = k
      if !presentation.isEmpty, t === anchor, Int(stored) < presentation.count { pts = Bytes.mul(presentation[Int(stored)], t.frameNs) }
    case .other:
      break
    }
    if !entries.isEmpty, t === anchor, Int(stored) < entries.count {
      key = entries[Int(stored)].flags & 0x80 != 0 || entries[Int(stored)].flags & 0x30 == 0
    }
    t.sawFirst = true
    pending.append(MediaPacket(track: t.media.number, ptsNs: pts, durationNs: t.frameNs, keyframe: key, data: payload,
                               dtsNs: Bytes.mul(stored, t.frameNs)))
  }

  /// Where each picture of [data] starts and ends (one range for intra-only codecs). The two
  /// fields of an H.264 frame (field pictures with one frame number, opposite parities) stay one
  /// picture: interlaced cameras write a frame per element.
  private static func pictures(_ data: Data, codec: Codec, record: Data?) -> [Range<Data.Index>] {
    guard codec != .other else { return [data.startIndex..<data.endIndex] }
    var fields = H264Fields(record: codec == .h264 ? record : nil)
    return data.withUnsafeBytes { raw -> [Range<Data.Index>] in
      var cuts: [Int] = [0]
      var sawPicture = false
      var lastField: H264Fields.Field?
      /// Where a cut went before the headers that precede a picture (undone for a second field).
      var cutBeforeField: Int?
      var i = 0
      while i + 4 < raw.count {
        guard raw[i] == 0, raw[i + 1] == 0, raw[i + 2] == 1 else {
          i += 1
          continue
        }
        let c = raw[i + 3]
        var header = false, picture = false
        switch codec {
        case .mpeg2:
          picture = c == 0x00
          header = c == 0xB3 || c == 0xB8
        case .mpeg4:
          picture = c == 0xB6
          header = c == 0xB0 || c == 0xB5 || c == 0xB3 || c <= 0x2F
        case .h264:
          let type = Int(c & 0x1F)
          if type == 7 { fields.addSps([UInt8](raw[(i + 3)..<min(raw.count, i + 259)])) }
          if type == 1 || type == 5, raw[i + 4] & 0x80 != 0 {
            picture = true
            let field = fields.field(ArraySlice([UInt8](raw[(i + 3)..<min(raw.count, i + 35)])))
            if let field, let last = lastField, field.pairs(with: last) {
              // The second field of the frame begun before: no cut before it (nor its SEI).
              picture = false
              sawPicture = true
              if let pending = cutBeforeField { cuts.removeAll { $0 == pending } }
              lastField = nil
            } else {
              lastField = field
            }
            cutBeforeField = nil
          }
          header = [6, 7, 8, 9].contains(type)
          if header, sawPicture { cutBeforeField = i > 0 && raw[i - 1] == 0 ? i - 1 : i }
        case .other:
          break
        }
        if sawPicture, header || picture {
          let cut = codec == .h264 && i > 0 && raw[i - 1] == 0 ? i - 1 : i
          if cut > cuts.last! { cuts.append(cut) }
          sawPicture = false
        }
        if picture { sawPicture = true }
        i += 3
      }
      cuts.append(raw.count)
      return (0..<(cuts.count - 1)).map { (data.startIndex + cuts[$0])..<(data.startIndex + cuts[$0 + 1]) }
    }
  }

  private static func mpegKey(_ data: Data) -> Bool {
    data.withUnsafeBytes { raw -> Bool in
      var i = 0
      while i + 5 < raw.count {
        if raw[i] == 0, raw[i + 1] == 0, raw[i + 2] == 1, raw[i + 3] == 0 { return (raw[i + 5] >> 3) & 7 == 1 }
        i += 1
      }
      return false
    }
  }

  /// A D-10 AES3 element (a 4-byte header, then 8 channel slots of 32-bit words per sample frame)
  /// as interleaved little-endian PCM of [channels] channels.
  static func unpackAes3(_ raw: Data, channels: Int, bits: Int) -> Data {
    let b = [UInt8](raw)
    guard b.count > 4 else { return Data() }
    let frames = (b.count - 4) / 32
    let wide = bits > 16
    var out = [UInt8]()
    out.reserveCapacity(frames * channels * (wide ? 3 : 2))
    for f in 0..<frames {
      for c in 0..<min(channels, 8) {
        let at = 4 + f * 32 + c * 4
        let word = UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
        let sample = (word >> 4) & 0xFF_FFFF
        if wide {
          out += [UInt8(sample & 0xFF), UInt8(sample >> 8 & 0xFF), UInt8(sample >> 16 & 0xFF)]
        } else {
          out += [UInt8(sample >> 8 & 0xFF), UInt8(sample >> 16 & 0xFF)]
        }
      }
    }
    return Data(out)
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    resumeInside = nil
    for t in all {
      t.count = 0
      t.clock = MpegPictureClock()
      t.sawFirst = false
    }
    guard ns > 0, let anchor else {
      position = firstEssence
      return
    }
    var unit: Int64?
    var offset: Int64?
    let target = clampedInt64(Double(ns) / 1e9 * anchor.editRate)
    if !entries.isEmpty {
      // The entry shown at the target, the frame stored for it, then that frame's key frame.
      let shown = Int(min(max(target, 0), Int64(entries.count - 1)))
      var stored = min(max(shown + Int(entries[shown].temporalOffset), 0), entries.count - 1)
      stored = min(max(stored + Int(entries[stored].keyFrameOffset), 0), entries.count - 1)
      while stored > 0, entries[stored].flags & 0x80 == 0, entries[stored].flags & 0x30 != 0 { stored -= 1 }
      if let o = fileOffset(stream: entries[stored].streamOffset) {
        unit = Int64(stored)
        offset = o
      }
    } else if editUnitBytes > 0 {
      if let o = fileOffset(stream: Bytes.mul(target, editUnitBytes)) {
        unit = target
        offset = o
      }
    } else if let point = seekIndex?.point(atOrBefore: ns) {
      unit = point.index
      offset = point.offset
    }
    guard let unit, let offset, offset < source.size else {
      position = firstEssence
      return
    }
    position = offset
    resumeInside = nil
    if klv(at: offset) == nil {
      // Inside a clip-wrapped element: read from its start, skipping to the edit unit.
      var at = firstEssence
      var hops = 0
      while hops < 1_000_000, let k = klv(at: at) ?? sync(from: at, limit: min(source.size, at + 1 << 20)), k.offset <= offset {
        hops += 1
        if k.end > offset {
          position = k.offset
          resumeInside = offset
          break
        }
        at = k.end
      }
    }
    let startNs = clampedInt64(Double(unit) * 1e9 / anchor.editRate)
    for t in all {
      t.count = t.isVideo ? clampedInt64((Double(startNs) / 1e9 * t.editRate).rounded()) : clampedInt64((Double(startNs) / 1e9 * t.media.sampleRate).rounded())
      t.clock = MpegPictureClock()
    }
  }
}

/// MPEG-1/2 presentation order from the GOP header and each picture's temporal reference.
struct MpegPictureClock {
  private var gopBase: Int64?

  /// The display index of the picture in [data] ([decodeIndex] in decode order), when it has a
  /// GOP to count from.
  mutating func presentation(_ data: Data, decodeIndex: Int64) -> Int64? {
    data.withUnsafeBytes { raw -> Int64? in
      var i = 0
      while i + 5 < raw.count {
        if raw[i] == 0, raw[i + 1] == 0, raw[i + 2] == 1 {
          if raw[i + 3] == 0xB8 { gopBase = decodeIndex }
          if raw[i + 3] == 0x00 {
            let reference = Int64(raw[i + 4]) << 2 | Int64(raw[i + 5] >> 6)
            return gopBase.map { $0 + reference }
          }
          i += 3
        } else {
          i += 1
        }
      }
      return nil
    }
  }
}

/// The anchor track's elements as frames, for the background seek pass of a file without an index.
final class MxfScanner: ElementaryFramer {
  private let bytes: ForwardBytes
  private let start: Int64
  private let anchor: UInt32
  private let frameNs: Int64
  private var offset: Int64
  private var index: Int64 = 0
  /// Where the content package of the next anchor element starts (just after the previous one).
  private var packageStart: Int64

  init(source: MediaByteSource, start: Int64, anchor: UInt32, frameNs: Int64) {
    bytes = ForwardBytes(source, chunk: 64 * 1024)
    self.start = start
    self.anchor = anchor
    self.frameNs = frameNs
    offset = start
    packageStart = start
  }

  func restart(at point: ElementarySeekPoint) {
    offset = point.offset < 0 ? start : point.offset
    packageStart = offset
    index = point.offset < 0 ? 0 : point.index
  }

  func next() -> ElementaryFrame? {
    while offset + 17 <= bytes.size {
      let h = Array(bytes.bytes(offset, 25))
      guard h.count >= 17, h[0] == 0x06, h[1] == 0x0E else { return nil }
      var length: Int64 = Int64(h[16])
      var used = 1
      if h[16] >= 0x80 {
        let n = Int(h[16] & 0x7F)
        guard n >= 1, n <= 8, h.count >= 17 + n else { return nil }
        length = 0
        for k in 0..<n { length = length << 8 | Int64(h[17 + k]) }
        used += n
      }
      let here = offset
      offset += 16 + Int64(used) + length
      let essence = h[4] == 0x01 && h[5] == 0x02 && h[10] == 0x03 && h[11] == 0x01
      let number = UInt32(h[12]) << 24 | UInt32(h[13]) << 16 | UInt32(h[14]) << 8 | UInt32(h[15])
      guard essence, number == anchor else { continue }
      let valueStart = here + 16 + Int64(used)
      let head = Array(bytes.bytes(valueStart, Int(min(length, 4096))))
      let key = Self.isKey(head)
      let point = ElementarySeekPoint(offset: packageStart, ns: index * frameNs, index: index)
      packageStart = offset
      index += 1
      return ElementaryFrame(offset: here, size: Int(min(length, Int64(Int32.max))), ns: point.ns, durationNs: frameNs, key: key,
                             point: point)
    }
    return nil
  }

  /// Intra pictures: MPEG-2 I, MPEG-4 I-VOP, H.264 IDR / I slice; anything else is intra-only.
  private static func isKey(_ b: [UInt8]) -> Bool {
    var i = 0
    while i + 5 < b.count {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
        let c = b[i + 3]
        if c == 0x00 { return (b[i + 5] >> 3) & 7 == 1 }
        if c == 0xB6 { return b[i + 4] >> 6 == 0 }
        if c & 0x80 == 0, c & 0x1F == 5 { return true }
        if c & 0x80 == 0, c & 0x1F == 1 { return false }
        i += 3
      } else {
        i += 1
      }
    }
    return true
  }
}

