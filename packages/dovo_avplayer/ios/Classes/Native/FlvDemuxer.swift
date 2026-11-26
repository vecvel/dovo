// OWNER: NAT-07
//
// Dovo's own FLV reader (docs/v1.2/player/NATIVE_ENGINE.md, step 5a), from the FLV file format
// (version 10.1) and its enhanced extension for HEVC, AV1, VP9, Opus, FLAC, AC-3 and E-AC-3:
//
// - Tags: audio (8), video (9) and script data (18) with 24+8-bit millisecond decode times.
// - Enhanced multitrack tags (one tag carrying several video or audio tracks, each with its own
//   track id and maybe its own codec): every track id is its own track; id 0 and legacy tags are
//   the default track of their kind. Modifier extensions (timestamp offsets) are skipped.
// - Video: H.264 (and HEVC) arrive length-prefixed already; the sequence header tag is the avcC /
//   hvcC record, and each frame's composition offset turns its decode time into its presentation
//   time. The first keyframe's HDR SEI messages and Dolby Vision RPUs fill the track's colour.
// - Audio: AAC (the sequence header is the AudioSpecificConfig), MP3, PCM, and the enhanced codecs.
// - A sequence header mid-stream that differs from the track's (a live stream's new resolution,
//   another AAC config) becomes a new format handed out with the next frame.
// - onMetaData (AMF0): the duration, and a keyframe index (times and file positions) when the
//   muxer wrote one; without it the first seek walks the tag headers once and keeps the index.
//
// Nothing is logged (rule 30).

import Foundation

final class FlvDemuxer: MediaReader {
  let container = MediaContainer.flv
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  /// Track numbers: the default track of each kind (legacy tags, multitrack id 0) keeps the tag
  /// type as its number; other multitrack ids are numbered above them.
  private static let videoTrack = 9
  private static let audioTrack = 8
  private static func number(video: Bool, id: Int) -> Int {
    id == 0 ? (video ? videoTrack : audioTrack) : (video ? 0x100 : 0x200) + id
  }

  private let cursor: SourceCursor
  private let firstTag: Int64
  /// Keyframes as (time ns, tag offset), in time order.
  private var keyframes: [(ns: Int64, offset: Int64)] = []
  private var keyframesScanned = false

  /// What each track's tags need while reading.
  private struct TrackState {
    var codecId: String
    /// AAC: frames wait for the AudioSpecificConfig.
    var aac = false
    /// A configuration changed by a sequence header mid-stream, handed out with the next frame.
    var pending: MediaTrack?
  }

  private var states: [Int: TrackState] = [:]

  private struct Tag {
    let type: UInt8
    let offset: Int64
    let dataOffset: Int64
    let size: Int
    let timeMs: Int64
  }

  /// One track's part of a tag: a legacy tag is one unit of track 0; an enhanced multitrack tag
  /// holds one unit per track.
  private struct Unit {
    let trackId: Int
    /// The enhanced FourCC (nil for legacy tags).
    let fourCC: String?
    /// Enhanced packet type (video: 0 sequence start, 1 coded frames, 3 frames without composition
    /// offset; audio: 0 sequence start, 1 coded frames); legacy tags: -1.
    let packetType: Int
    let frameType: Int
    /// The unit's bytes after its headers (for legacy tags: the whole tag body).
    let payload: Range<Int>
  }

  init?(source: MediaByteSource) {
    cursor = SourceCursor(source)
    guard let header = cursor.read(9), header.starts(with: Array("FLV".utf8)) else { return nil }
    firstTag = Int64(Bytes.be(header, 5, 4)) + 4
    cursor.seek(firstTag)
    readHeaderTags()
    guard !tracks.isEmpty else { return nil }
    if durationNs == 0 { durationNs = lastTagTimeNs() }
    cursor.seek(firstTag)
  }

  // MARK: - Tags

  private func readTag() -> Tag? {
    let offset = cursor.position
    guard let h = cursor.read(11) else { return nil }
    let size = Int(Bytes.be(h, 1, 3))
    let time = Int64(Bytes.be(h, 4, 3)) | Int64(h[h.startIndex + 7]) << 24
    let tag = Tag(type: h[h.startIndex] & 0x1F, offset: offset, dataOffset: offset + 11, size: size, timeMs: time)
    guard tag.dataOffset + Int64(size) <= cursor.size else { return nil }
    return tag
  }

  private func skipPast(_ tag: Tag) { cursor.seek(tag.dataOffset + Int64(tag.size) + 4) }

  /// The units of an audio (8) or video (9) tag body [d] (offsets relative to its start).
  private static func units(_ d: [UInt8], video: Bool) -> [Unit] {
    guard let first = d.first else { return [] }
    let enhanced = video ? first & 0x80 != 0 : first >> 4 == 9
    guard enhanced else { return [Unit(trackId: 0, fourCC: nil, packetType: -1, frameType: Int(first >> 4), payload: 0..<d.count)] }
    let frameType = video ? Int((first >> 4) & 7) : 1
    var packetType = Int(first & 0x0F)
    var at = 1
    // Modifier extensions (timestamp offsets): skipped, each names the packet type after it.
    while packetType == 7 {
      guard at < d.count else { return [] }
      var size = Int(d[at]) + 1
      at += 1
      if size == 256 {
        guard at + 2 <= d.count else { return [] }
        size = Bytes.u16be(d, at) + 1
        at += 2
      }
      at += size
      guard at < d.count else { return [] }
      packetType = Int(d[at] & 0x0F)
      at += 1
    }
    func fourCC(_ i: Int) -> String? { i + 4 <= d.count ? String(bytes: d[i..<(i + 4)], encoding: .isoLatin1) : nil }
    let multitrack = video ? 6 : 5
    guard packetType == multitrack else {
      guard let code = fourCC(at) else { return [] }
      return [Unit(trackId: 0, fourCC: code, packetType: packetType, frameType: frameType, payload: (at + 4)..<d.count)]
    }
    // Multitrack: one track with one codec, several tracks of one codec, or several codecs.
    guard at < d.count else { return [] }
    let kind = Int(d[at] >> 4)
    let inner = Int(d[at] & 0x0F)
    at += 1
    var shared: String?
    if kind != 2 {
      shared = fourCC(at)
      at += 4
    }
    var out: [Unit] = []
    while at < d.count, out.count < 64 {
      let id = Int(d[at])
      at += 1
      var code = shared
      if kind == 2 {
        code = fourCC(at)
        at += 4
      }
      var size = d.count - at
      if kind != 0 {
        guard at + 3 <= d.count else { break }
        size = Int(d[at]) << 16 | Int(d[at + 1]) << 8 | Int(d[at + 2])
        at += 3
      }
      guard let code, size >= 0, at + size <= d.count else { break }
      out.append(Unit(trackId: id, fourCC: code, packetType: inner, frameType: frameType, payload: at..<(at + size)))
      at += size
      if kind == 0 { break }
    }
    return out
  }

  /// The tags before the media starts: metadata and every track's sequence header (or first frame).
  private func readHeaderTags() {
    var found: [Int: MediaTrack] = [:]
    // H.264 / HEVC: each track's first keyframe's SEI messages and Dolby Vision units.
    var signals: [Int: VideoStreamSignals] = [:]
    var count = 0
    var quietTags = 0
    while count < 400, cursor.position < firstTag + 8 * 1024 * 1024, let tag = readTag() {
      count += 1
      defer { skipPast(tag) }
      guard tag.size > 0, let data = cursor.read(min(tag.size, 4 * 1024 * 1024)) else { continue }
      if tag.type == 18 {
        readMetadata(data)
        continue
      }
      guard tag.type == 8 || tag.type == 9 else { continue }
      let video = tag.type == 9
      let bytes = [UInt8](data)
      var discovered = false
      for unit in Self.units(bytes, video: video) {
        let number = Self.number(video: video, id: unit.trackId)
        let known = found[number]
        if video {
          if known == nil || known?.codecPrivate == nil, let t = videoTrack(bytes, unit, number: number) {
            discovered = discovered || known == nil
            found[number] = t
            if t.codecPrivate != nil, Self.nalCodec(t.codecId) != nil { signals[number] = VideoStreamSignals() }
          } else if signals[number] != nil, let t = known, let codec = Self.nalCodec(t.codecId), let record = t.codecPrivate,
                    case .frame(let start, _, let frameType) = parseVideo(bytes, unit, codecId: t.codecId) {
            signals[number]?.scan(frame: Data(bytes[start..<unit.payload.upperBound]),
                                  lengthSize: VideoFrames.lengthSize(record, codec: codec), codec: codec, keyframe: frameType == 1)
          }
        } else if known == nil || (states[number]?.aac == true && known?.codecPrivate == nil) || known?.sampleRate == 0,
                  let t = audioTrack(bytes, unit, number: number) {
          discovered = discovered || known == nil
          found[number] = t
        }
      }
      quietTags = discovered ? 0 : quietTags + 1
      let ready = !found.isEmpty && found.allSatisfy { number, t in
        if t.kind == .video { return (t.codecPrivate != nil || !Self.needsConfig(t.codecId)) && signals[number].map({ $0.sawKeyframe }) != false }
        return (states[number]?.aac != true || t.codecPrivate != nil) && t.sampleRate > 0
      }
      // Every track known and ready, and a while without new ones (multitrack streams announce
      // their tracks at the start).
      if ready, quietTags >= 32 || (found.keys.contains(Self.videoTrack) && found.keys.contains(Self.audioTrack) && found.count == 2) {
        break
      }
    }
    for (number, s) in signals { if found[number] != nil { s.apply(to: &found[number]!) } }
    let video = found.values.filter { $0.kind == .video }.sorted { $0.number < $1.number }
    let audio = found.values.filter { $0.kind == .audio }.sorted { $0.number < $1.number }
    tracks = (video.enumerated().map { i, t in var t = t; t.isDefault = i == 0; return t })
      + (audio.enumerated().map { i, t in var t = t; t.isDefault = i == 0; return t })
  }

  private static func nalCodec(_ codecId: String) -> NalCodec? {
    codecId == NalCodec.h264.codecId ? .h264 : (codecId == NalCodec.hevc.codecId ? .hevc : nil)
  }

  private static func needsConfig(_ codecId: String) -> Bool {
    codecId == NalCodec.h264.codecId || codecId == NalCodec.hevc.codecId
  }

  /// The video track a unit describes (its sequence header, or a frame for codecs without one).
  private func videoTrack(_ d: [UInt8], _ unit: Unit, number: Int) -> MediaTrack? {
    guard let first = d.first else { return nil }
    var t = MediaTrack()
    t.number = number
    t.kind = .video
    if let fourCC = unit.fourCC {
      t.codecId = switch fourCC {
      case "avc1": NalCodec.h264.codecId
      case "hvc1": NalCodec.hevc.codecId
      case "av01": "V_AV1"
      case "vp09": "V_VP9"
      default: "V_FLV/" + fourCC
      }
      // Metadata, sequence end and the like don't describe the track.
      guard [0, 1, 3].contains(unit.packetType) else { return nil }
      if unit.packetType == 0, !unit.payload.isEmpty { t.codecPrivate = Data(d[unit.payload]) }
    } else {
      let codec = first & 0x0F
      switch codec {
      case 7, 12:
        t.codecId = codec == 7 ? NalCodec.h264.codecId : NalCodec.hevc.codecId
        if d.count > 5, d[1] == 0 { t.codecPrivate = Data(d[5...]) }
      case 2: t.codecId = "V_FLV1"
      case 4, 5: t.codecId = "V_VP6"
      default: t.codecId = "V_FLV/\(codec)"
      }
    }
    states[number] = TrackState(codecId: t.codecId)
    if let record = t.codecPrivate, Self.needsConfig(t.codecId) {
      let codec: NalCodec = t.codecId == NalCodec.h264.codecId ? .h264 : .hevc
      if let info = Self.sequenceInfo(record, codec: codec) { info.apply(to: &t) }
    }
    if t.width == 0, number == Self.videoTrack, let size = metadataSize { (t.width, t.height) = size }
    if let rate = metadataFrameRate, rate > 0, t.defaultDurationNs == nil { t.defaultDurationNs = Bytes.ns(1_000_000_000 / rate) }
    return t
  }

  /// The SPS of an avcC / hvcC record.
  static func sequenceInfo(_ record: Data, codec: NalCodec) -> VideoSequenceInfo? {
    let r = [UInt8](record)
    switch codec {
    case .h264:
      guard r.count > 8, r[5] & 0x1F > 0 else { return nil }
      let length = Int(r[6]) << 8 | Int(r[7])
      guard 8 + length <= r.count else { return nil }
      return VideoSequenceInfo.h264(Array(r[8..<(8 + length)]))
    case .hevc:
      guard r.count > 23 else { return nil }
      var i = 23
      for _ in 0..<Int(r[22]) {
        guard i + 3 <= r.count else { return nil }
        let type = Int(r[i] & 0x3F)
        let count = Int(r[i + 1]) << 8 | Int(r[i + 2])
        i += 3
        for _ in 0..<count {
          guard i + 2 <= r.count else { return nil }
          let length = Int(r[i]) << 8 | Int(r[i + 1])
          i += 2
          guard i + length <= r.count else { return nil }
          if type == 33 { return VideoSequenceInfo.hevc(Array(r[i..<(i + length)])) }
          i += length
        }
      }
      return nil
    }
  }

  private func audioTrack(_ d: [UInt8], _ unit: Unit, number: Int) -> MediaTrack? {
    guard let first = d.first else { return nil }
    var t = MediaTrack()
    t.number = number
    t.kind = .audio
    var aac = false
    if let fourCC = unit.fourCC {
      guard [0, 1].contains(unit.packetType) else { return nil }
      let start = unit.packetType == 0 && !unit.payload.isEmpty ? Data(d[unit.payload]) : nil
      switch fourCC {
      case "mp4a":
        aac = true
        t.codecId = "A_AAC"
        t.codecPrivate = start
        if let asc = start, let info = NativeHlsAudio.ascInfo(asc) {
          // Explicit SBR (HE-AAC v1 / v2) plays at twice the core rate the config names first.
          t.sampleRate = Double(info.sampleRate * ([5, 29].contains(info.objectType) ? 2 : 1))
          t.channels = info.channels > 0 ? info.channels : 2
        }
      case "Opus":
        t.codecId = "A_OPUS"
        t.codecPrivate = start
        if let head = start, head.count >= 19 {
          t.channels = Int(head[head.startIndex + 9])
          t.sampleRate = 48000
          t.codecDelayNs = Int64(Bytes.u16le(head, 10)) * 1_000_000_000 / 48000
        }
      case "fLaC":
        t.codecId = "A_FLAC"
        // The sequence start is the STREAMINFO block's body (or, from some writers, the FLAC
        // signature and the block): the track keeps the signature and the block, as Matroska does.
        var config = start
        if let s = start, s.count == 34 { config = Data(Array("fLaC".utf8) + [0x80, 0, 0, 34]) + s }
        t.codecPrivate = config
        if let s = config, s.count >= 42, s.starts(with: Array("fLaC".utf8)) {
          let info = [UInt8](s[(s.startIndex + 8)..<(s.startIndex + 42)])
          t.sampleRate = Double(Int(info[10]) << 12 | Int(info[11]) << 4 | Int(info[12]) >> 4)
          t.channels = Int((info[12] >> 1) & 7) + 1
          t.bitDepth = Int((info[12] & 1) << 4 | info[13] >> 4) + 1
        }
      case "ac-3", "ec-3":
        t.codecId = fourCC == "ac-3" ? "A_AC3" : "A_EAC3"
        if unit.packetType == 1, let h = Self.header(.ac3, Array(d[unit.payload])) {
          t.sampleRate = h.sampleRate
          t.channels = h.channels
        }
      case ".mp3":
        t.codecId = "A_MPEG/L3"
        if unit.packetType == 1, let h = Self.header(.mpeg, Array(d[unit.payload])) {
          t.sampleRate = h.sampleRate
          t.channels = h.channels
        }
      default: t.codecId = "A_FLV/" + fourCC
      }
      if start == nil, ["A_OPUS", "A_FLAC", "A_AAC"].contains(t.codecId) { return nil }
    } else {
      let format = first >> 4
      t.sampleRate = [5512.5, 11025, 22050, 44100][Int((first >> 2) & 3)]
      t.channels = first & 1 == 1 ? 2 : 1
      t.bitDepth = first & 2 != 0 ? 16 : 8
      switch format {
      case 10:
        aac = true
        t.codecId = "A_AAC"
        if d.count > 2, d[1] == 0 {
          t.codecPrivate = Data(d[2...])
          // The tag's channel flag is fixed for AAC (stereo): the config tells.
          if let info = NativeHlsAudio.ascInfo(Data(d[2...])), info.channels > 0 { t.channels = info.channels }
        }
      case 2, 14:
        t.codecId = "A_MPEG/L3"
        if format == 14 { t.sampleRate = 8000 }
        if let h = Self.header(.mpeg, Array(d.dropFirst())) {
          t.sampleRate = h.sampleRate
          t.channels = h.channels
        }
      case 0, 3:
        // Linear PCM, little-endian (8-bit is unsigned).
        t.codecId = "A_PCM/INT/LIT"
      case 11: t.codecId = "A_SPEEX"
      case 7, 8: t.codecId = "A_G711"
      default: t.codecId = "A_FLV/\(format)"
      }
    }
    states[number] = TrackState(codecId: t.codecId, aac: aac)
    return t
  }

  private static func header(_ kind: AudioFrameKind, _ bytes: [UInt8]) -> AudioFrameHeader? {
    bytes.withUnsafeBytes { raw in
      if case .frame(let h) = AudioFrameParser.header(kind, raw, 0) { return h }
      return nil
    }
  }

  // MARK: - Metadata

  private var metadataSize: (Int, Int)?
  private var metadataFrameRate: Double?

  private func readMetadata(_ d: Data) {
    var r = Amf0Reader([UInt8](d))
    guard case .string(let name)? = r.value(), name == "onMetaData", let value = r.value() else { return }
    let fields: [String: Amf0Value]
    switch value {
    case .object(let o): fields = o
    default: return
    }
    if case .number(let seconds)? = fields["duration"], seconds > 0 { durationNs = Bytes.ns(seconds * 1_000_000_000) }
    if case .number(let w)? = fields["width"], case .number(let h)? = fields["height"], w > 0, h > 0 {
      metadataSize = (Bytes.int(w), Bytes.int(h))
    }
    if case .number(let rate)? = fields["framerate"] { metadataFrameRate = rate }
    if case .object(let index)? = fields["keyframes"], case .array(let times)? = index["times"],
       case .array(let positions)? = index["filepositions"] {
      for (t, p) in zip(times, positions) {
        guard case .number(let seconds) = t, case .number(let offset) = p, offset > 0 else { continue }
        keyframes.append((Bytes.ns(seconds * 1_000_000_000), Bytes.ns(offset)))
      }
      keyframes.sort { $0.ns < $1.ns }
      keyframesScanned = !keyframes.isEmpty
    }
  }

  /// The last tag's time, found through the trailing PreviousTagSize.
  private func lastTagTimeNs() -> Int64 {
    let size = cursor.size
    guard size > firstTag + 15, let raw = cursor.source.read(size - 4, 4) else { return 0 }
    let previous = Int64(Bytes.be(raw, 0, 4))
    let start = size - 4 - previous
    guard previous >= 11, start >= firstTag, let h = cursor.source.read(start, 11) else { return 0 }
    return (Int64(Bytes.be(h, 4, 3)) | Int64(h[h.startIndex + 7]) << 24) * 1_000_000
  }

  // MARK: - Reading

  /// Packets of a multitrack tag beyond the first, handed out before the next tag is read.
  private var queued: [MediaPacket] = []

  func nextPacket() -> MediaPacket? {
    if !queued.isEmpty { return queued.removeFirst() }
    while let tag = readTag() {
      defer { skipPast(tag) }
      guard tag.size > 0, tag.type == 8 || tag.type == 9, let data = cursor.read(tag.size) else { continue }
      let bytes = [UInt8](data)
      let video = tag.type == 9
      for unit in Self.units(bytes, video: video) {
        let number = Self.number(video: video, id: unit.trackId)
        guard let packet = video ? videoPacket(bytes, unit, number, tag) : audioPacket(bytes, unit, number, tag) else { continue }
        queued.append(packet)
      }
      if !queued.isEmpty { return queued.removeFirst() }
    }
    return nil
  }

  private enum VideoTag {
    /// A sequence header: the avcC / hvcC record (or the enhanced codec's configuration).
    case config(Data)
    case frame(start: Int, cts: Int64, frameType: Int)
    case other
  }

  private func parseVideo(_ d: [UInt8], _ unit: Unit, codecId: String) -> VideoTag {
    let p = unit.payload
    if unit.fourCC != nil {
      switch unit.packetType {
      case 0: return p.isEmpty ? .other : .config(Data(d[p]))
      case 1 where Self.needsConfig(codecId):
        return p.count > 3 && unit.frameType != 5 ? .frame(start: p.lowerBound + 3, cts: Self.signed24(d, p.lowerBound), frameType: unit.frameType) : .other
      case 1, 3: return !p.isEmpty && unit.frameType != 5 ? .frame(start: p.lowerBound, cts: 0, frameType: unit.frameType) : .other
      default: return .other // sequence end, metadata
      }
    }
    let frameType = unit.frameType
    let codec = d[0] & 0x0F
    if codec == 7 || codec == 12 {
      guard d.count > 5 else { return .other }
      switch d[1] {
      case 0: return .config(Data(d[5...]))
      case 1: return frameType == 5 ? .other : .frame(start: 5, cts: Self.signed24(d, 2), frameType: frameType)
      default: return .other
      }
    }
    let start = codec == 4 || codec == 5 ? 2 : 1 // VP6 adjustment byte
    return d.count > start && frameType != 5 ? .frame(start: start, cts: 0, frameType: frameType) : .other
  }

  private func videoPacket(_ d: [UInt8], _ unit: Unit, _ number: Int, _ tag: Tag) -> MediaPacket? {
    guard let index = tracks.firstIndex(where: { $0.number == number }) else { return nil }
    switch parseVideo(d, unit, codecId: tracks[index].codecId) {
    case .config(let record):
      // A new sequence header mid-stream (another resolution or encoder): a new format from the
      // next frame. Repeated identical headers change nothing.
      let current = tracks[index]
      guard let codec = Self.nalCodec(current.codecId), record != current.codecPrivate,
            let info = Self.sequenceInfo(record, codec: codec) else { return nil }
      tracks[index] = current.reconfigured(record: record, info: info)
      states[number]?.pending = tracks[index]
      return nil
    case .frame(let start, let cts, let frameType):
      let dts = tag.timeMs * 1_000_000
      let format = states[number]?.pending
      states[number]?.pending = nil
      let end = unit.fourCC == nil ? d.count : unit.payload.upperBound
      guard end > start else { return nil }
      return MediaPacket(track: number, ptsNs: dts + cts * 1_000_000, durationNs: tracks[index].defaultDurationNs,
                         keyframe: frameType == 1, data: Data(d[start..<end]), dtsNs: dts, format: format)
    case .other:
      return nil
    }
  }

  private func audioPacket(_ d: [UInt8], _ unit: Unit, _ number: Int, _ tag: Tag) -> MediaPacket? {
    guard let index = tracks.firstIndex(where: { $0.number == number }) else { return nil }
    var range = 1..<d.count
    if unit.fourCC != nil {
      switch unit.packetType {
      case 0:
        if !unit.payload.isEmpty { audioConfig(Data(d[unit.payload]), index) }
        return nil
      case 1: range = unit.payload
      default: return nil
      }
    } else if d[0] >> 4 == 10 {
      guard d.count > 2 else { return nil }
      if d[1] == 0 {
        audioConfig(Data(d[2...]), index)
        return nil
      }
      guard d[1] == 1 else { return nil }
      range = 2..<d.count
    }
    guard !range.isEmpty else { return nil }
    let format = states[number]?.pending
    states[number]?.pending = nil
    return MediaPacket(track: number, ptsNs: tag.timeMs * 1_000_000, durationNs: nil, keyframe: true,
                       data: Data(d[range]), format: format)
  }

  /// An audio sequence header mid-stream (AAC AudioSpecificConfig, Opus head, FLAC STREAMINFO):
  /// when it differs, the track's new configuration goes with the next frame.
  private func audioConfig(_ config: Data, _ index: Int) {
    var t = tracks[index]
    guard ["A_AAC", "A_OPUS", "A_FLAC"].contains(t.codecId), !config.isEmpty, config != t.codecPrivate else { return }
    t.codecPrivate = config
    if t.codecId == "A_OPUS", config.count >= 19 {
      t.channels = Int(config[config.startIndex + 9])
      t.codecDelayNs = Int64(Bytes.u16le(config, 10)) * 1_000_000_000 / 48000
    }
    tracks[index] = t
    states[t.number]?.pending = t
  }

  private static func signed24(_ d: [UInt8], _ i: Int) -> Int64 {
    guard i + 3 <= d.count else { return 0 }
    let v = Int64(d[i]) << 16 | Int64(d[i + 1]) << 8 | Int64(d[i + 2])
    return v & 0x80_0000 != 0 ? v - 0x100_0000 : v
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    queued.removeAll()
    if !keyframesScanned { scanKeyframes() }
    let target = keyframes.last { $0.ns <= ns }
    cursor.seek(target?.offset ?? firstTag)
  }

  /// Walks every tag header once, keeping where the video keyframes are.
  private func scanKeyframes() {
    keyframesScanned = true
    let hasVideo = tracks.contains { $0.kind == .video }
    cursor.seek(firstTag)
    while let tag = readTag() {
      if tag.type == 9 || (!hasVideo && tag.type == 8), let first = cursor.peek(1)?.first {
        let key = tag.type == 8 || (first & 0x80 != 0 ? (first >> 4) & 7 : first >> 4) == 1
        if key { keyframes.append((tag.timeMs * 1_000_000, tag.offset)) }
      }
      skipPast(tag)
    }
  }
}

/// An AMF0 value (the script data of FLV metadata).
enum Amf0Value {
  case number(Double)
  case bool(Bool)
  case string(String)
  case object([String: Amf0Value])
  case array([Amf0Value])
  case null
}

/// Reads AMF0 values; anything it doesn't know stops the read.
struct Amf0Reader {
  private let b: [UInt8]
  private var i = 0
  private var depth = 0

  init(_ bytes: [UInt8]) { b = bytes }

  private mutating func u16() -> Int? {
    guard i + 2 <= b.count else { return nil }
    defer { i += 2 }
    return Bytes.u16be(b, i)
  }

  private mutating func text(_ length: Int) -> String? {
    guard length >= 0, i + length <= b.count else { return nil }
    defer { i += length }
    return String(decoding: b[i..<(i + length)], as: UTF8.self)
  }

  private mutating func properties() -> [String: Amf0Value]? {
    var out: [String: Amf0Value] = [:]
    while true {
      guard let length = u16() else { return out }
      if length == 0, i < b.count, b[i] == 9 {
        i += 1
        return out
      }
      guard let key = text(length), let value = value() else { return out }
      out[key] = value
    }
  }

  mutating func value() -> Amf0Value? {
    guard i < b.count, depth < 16 else { return nil }
    let type = b[i]
    i += 1
    depth += 1
    defer { depth -= 1 }
    switch type {
    case 0:
      guard i + 8 <= b.count else { return nil }
      var bits: UInt64 = 0
      for k in 0..<8 { bits = bits << 8 | UInt64(b[i + k]) }
      i += 8
      return .number(Double(bitPattern: bits))
    case 1:
      guard i < b.count else { return nil }
      i += 1
      return .bool(b[i - 1] != 0)
    case 2:
      guard let length = u16() else { return nil }
      return text(length).map { .string($0) }
    case 3:
      return properties().map { .object($0) }
    case 8:
      guard i + 4 <= b.count else { return nil }
      i += 4
      return properties().map { .object($0) }
    case 10:
      guard i + 4 <= b.count else { return nil }
      let count = min(Bytes.u32be(b, i), 1_000_000)
      i += 4
      var out: [Amf0Value] = []
      for _ in 0..<count {
        guard let v = value() else { break }
        out.append(v)
      }
      return .array(out)
    case 5, 6:
      return .null
    case 11:
      guard i + 10 <= b.count else { return nil }
      i += 10
      return .null
    case 12:
      guard i + 4 <= b.count else { return nil }
      let length = Bytes.u32be(b, i)
      i += 4
      return text(length).map { .string($0) }
    default:
      return nil
    }
  }
}

/// The keyframes of the onMetaData index (or of one walk over the tag headers), for the AirPlay
/// packager's VOD playlists. Each keyframe's time is read from its own tag: the decode time plus
/// the composition offset of AVC / HEVC, as the reader gives the frame.
extension FlvDemuxer: MediaKeyframeIndex {
  func keyframeTimesNs(track: Int) -> [Int64] {
    guard track == Self.videoTrack else { return [] }
    if !keyframesScanned { scanKeyframes() }
    let saved = cursor.position
    defer { cursor.seek(saved) }
    var out: [Int64] = []
    for k in keyframes {
      cursor.seek(k.offset)
      guard let tag = readTag(), tag.type == 9, let head = cursor.read(min(tag.size, 64)) else { continue }
      let bytes = [UInt8](head)
      // The metadata index may list tags that aren't keyframes (or aren't video at all); only coded
      // pictures of the default track count, not sequence headers or the end of sequence.
      guard let unit = Self.units(bytes, video: true).first(where: { $0.trackId == 0 }), unit.frameType == 1 else { continue }
      var cts: Int64 = 0
      if let fourCC = unit.fourCC {
        guard unit.packetType == 1 || unit.packetType == 3 else { continue }
        if unit.packetType == 1, fourCC == "avc1" || fourCC == "hvc1" { cts = Self.signed24(bytes, unit.payload.lowerBound) }
      } else {
        let codec = bytes[0] & 0x0F
        if codec == 7 || codec == 12 {
          guard bytes.count >= 5, bytes[1] == 1 else { continue }
          cts = Self.signed24(bytes, 2)
        }
      }
      let t = tag.timeMs * 1_000_000 + cts * 1_000_000
      if t > (out.last ?? .min) { out.append(t) }
    }
    return out
  }
}
