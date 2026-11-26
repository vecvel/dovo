// OWNER: NAT-07
//
// Dovo's own FLV reader (docs/v1.2/player/NATIVE_ENGINE.md, step 5a), from the FLV file format
// (version 10.1) and its enhanced extension for HEVC, AV1, VP9, Opus, FLAC, AC-3 and E-AC-3:
//
// - Tags: audio (8), video (9) and script data (18) with 24+8-bit millisecond decode times.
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

  private static let videoTrack = 9
  private static let audioTrack = 8

  private let cursor: SourceCursor
  private let firstTag: Int64
  /// Keyframes as (time ns, tag offset), in time order.
  private var keyframes: [(ns: Int64, offset: Int64)] = []
  private var keyframesScanned = false
  private var aacAudio = false
  private var videoCodec: String?
  /// Configurations changed by a sequence header mid-stream, handed out with the next frame.
  private var pendingVideoFormat: MediaTrack?
  private var pendingAudioFormat: MediaTrack?

  private struct Tag {
    let type: UInt8
    let offset: Int64
    let dataOffset: Int64
    let size: Int
    let timeMs: Int64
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

  /// The tags before the media starts: metadata and both sequence headers (or the first frames).
  private func readHeaderTags() {
    var video: MediaTrack?
    var audio: MediaTrack?
    // H.264 / HEVC: the first keyframe's SEI messages and Dolby Vision units.
    var signals: VideoStreamSignals?
    var count = 0
    while count < 400, cursor.position < firstTag + 8 * 1024 * 1024, let tag = readTag() {
      count += 1
      defer { skipPast(tag) }
      guard tag.size > 0, let data = cursor.read(min(tag.size, 4 * 1024 * 1024)) else { continue }
      switch tag.type {
      case 18: readMetadata(data)
      case 9 where video == nil || video?.codecPrivate == nil:
        if let t = videoTrack(data) {
          video = t
          if t.codecPrivate != nil, Self.nalCodec(t.codecId) != nil { signals = VideoStreamSignals() }
        }
      case 9 where signals != nil:
        if let codec = video.flatMap({ Self.nalCodec($0.codecId) }), let record = video?.codecPrivate,
           case .frame(let start, _, let frameType) = parseVideo(data) {
          signals?.scan(frame: data.subdata(in: (data.startIndex + start)..<data.endIndex),
                        lengthSize: VideoFrames.lengthSize(record, codec: codec), codec: codec, keyframe: frameType == 1)
        }
      case 8 where audio == nil || (aacAudio && audio?.codecPrivate == nil):
        if let t = audioTrack(data) { audio = t }
      default: break
      }
      let videoReady = video.map { $0.codecPrivate != nil || !Self.needsConfig($0.codecId) } ?? false
      let audioReady = audio.map { !aacAudio || $0.codecPrivate != nil } ?? false
      if videoReady && audioReady && signals.map({ $0.sawKeyframe }) != false { break }
    }
    if video != nil { signals?.apply(to: &video!) }
    tracks = [video, audio].compactMap { $0 }
  }

  private static func nalCodec(_ codecId: String) -> NalCodec? {
    codecId == NalCodec.h264.codecId ? .h264 : (codecId == NalCodec.hevc.codecId ? .hevc : nil)
  }

  private static func needsConfig(_ codecId: String) -> Bool {
    codecId == NalCodec.h264.codecId || codecId == NalCodec.hevc.codecId
  }

  /// The video track a tag describes (its sequence header, or a frame for codecs without one).
  private func videoTrack(_ d: Data) -> MediaTrack? {
    guard let first = d.first else { return nil }
    var t = MediaTrack()
    t.number = Self.videoTrack
    t.kind = .video
    if first & 0x80 != 0 {
      // Enhanced: frame type, packet type and a FourCC.
      guard d.count >= 5 else { return nil }
      let fourCC = String(bytes: d[(d.startIndex + 1)..<(d.startIndex + 5)], encoding: .ascii) ?? ""
      t.codecId = switch fourCC {
      case "avc1": NalCodec.h264.codecId
      case "hvc1": NalCodec.hevc.codecId
      case "av01": "V_AV1"
      case "vp09": "V_VP9"
      default: "V_FLV/" + fourCC
      }
      if first & 0x0F == 0, d.count > 5 { t.codecPrivate = d.subdata(in: (d.startIndex + 5)..<d.endIndex) }
    } else {
      let codec = first & 0x0F
      switch codec {
      case 7, 12:
        t.codecId = codec == 7 ? NalCodec.h264.codecId : NalCodec.hevc.codecId
        if d.count > 5, d[d.startIndex + 1] == 0 { t.codecPrivate = d.subdata(in: (d.startIndex + 5)..<d.endIndex) }
      case 2: t.codecId = "V_FLV1"
      case 4, 5: t.codecId = "V_VP6"
      default: t.codecId = "V_FLV/\(codec)"
      }
    }
    videoCodec = t.codecId
    if let record = t.codecPrivate, Self.needsConfig(t.codecId) {
      let codec: NalCodec = t.codecId == NalCodec.h264.codecId ? .h264 : .hevc
      if let info = Self.sequenceInfo(record, codec: codec) { info.apply(to: &t) }
    }
    if t.width == 0, let size = metadataSize { (t.width, t.height) = size }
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

  private func audioTrack(_ d: Data) -> MediaTrack? {
    guard let first = d.first else { return nil }
    var t = MediaTrack()
    t.number = Self.audioTrack
    t.kind = .audio
    let format = first >> 4
    t.sampleRate = [5512.5, 11025, 22050, 44100][Int((first >> 2) & 3)]
    t.channels = first & 1 == 1 ? 2 : 1
    t.bitDepth = first & 2 != 0 ? 16 : 8
    switch format {
    case 10:
      aacAudio = true
      t.codecId = "A_AAC"
      if d.count > 2, d[d.startIndex + 1] == 0 { t.codecPrivate = d.subdata(in: (d.startIndex + 2)..<d.endIndex) }
    case 2, 14:
      t.codecId = "A_MPEG/L3"
      if format == 14 { t.sampleRate = 8000 }
      if let h = mpegHeader(d.dropFirst()) {
        t.sampleRate = h.sampleRate
        t.channels = h.channels
      }
    case 0, 3:
      // Linear PCM, little-endian (8-bit is unsigned).
      t.codecId = "A_PCM/INT/LIT"
    case 9:
      // Enhanced audio: packet type, FourCC, then the payload.
      guard d.count >= 5 else { return nil }
      let fourCC = String(bytes: d[(d.startIndex + 1)..<(d.startIndex + 5)], encoding: .ascii) ?? ""
      let start = first & 0x0F == 0 && d.count > 5 ? d.subdata(in: (d.startIndex + 5)..<d.endIndex) : nil
      switch fourCC {
      case "mp4a":
        aacAudio = true
        t.codecId = "A_AAC"
        t.codecPrivate = start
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
        t.codecPrivate = start
      case "ac-3": t.codecId = "A_AC3"
      case "ec-3": t.codecId = "A_EAC3"
      case ".mp3": t.codecId = "A_MPEG/L3"
      default: t.codecId = "A_FLV/" + fourCC
      }
      if start == nil, ["A_OPUS", "A_FLAC", "A_AAC"].contains(t.codecId) { return nil }
    case 11: t.codecId = "A_SPEEX"
    case 7, 8: t.codecId = "A_G711"
    default: t.codecId = "A_FLV/\(format)"
    }
    return t
  }

  private func mpegHeader(_ d: Data) -> AudioFrameHeader? {
    let bytes = [UInt8](d.prefix(4))
    return bytes.withUnsafeBytes { raw in
      if case .frame(let h) = AudioFrameParser.header(.mpeg, raw, 0) { return h }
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

  func nextPacket() -> MediaPacket? {
    while let tag = readTag() {
      defer { skipPast(tag) }
      guard tag.size > 0, tag.type == 8 || tag.type == 9, let data = cursor.read(tag.size) else { continue }
      if let packet = tag.type == 9 ? videoPacket(data, tag) : audioPacket(data, tag) { return packet }
    }
    return nil
  }

  private enum VideoTag {
    /// A sequence header: the avcC / hvcC record (or the enhanced codec's configuration).
    case config(Data)
    case frame(start: Int, cts: Int64, frameType: UInt8)
    case other
  }

  private func parseVideo(_ d: Data) -> VideoTag {
    guard let first = d.first else { return .other }
    if first & 0x80 != 0 {
      // Enhanced: frame type, packet type and a FourCC.
      let frameType = (first >> 4) & 7
      switch first & 0x0F {
      case 0: return d.count > 5 ? .config(d.subdata(in: (d.startIndex + 5)..<d.endIndex)) : .other
      case 1 where Self.needsConfig(videoCodec ?? ""):
        return d.count > 8 && frameType != 5 ? .frame(start: 8, cts: Self.signed24(d, 5), frameType: frameType) : .other
      case 1, 3: return d.count > 5 && frameType != 5 ? .frame(start: 5, cts: 0, frameType: frameType) : .other
      default: return .other // sequence end, metadata
      }
    }
    let frameType = first >> 4
    let codec = first & 0x0F
    if codec == 7 || codec == 12 {
      guard d.count > 5 else { return .other }
      switch d[d.startIndex + 1] {
      case 0: return .config(d.subdata(in: (d.startIndex + 5)..<d.endIndex))
      case 1: return frameType == 5 ? .other : .frame(start: 5, cts: Self.signed24(d, 2), frameType: frameType)
      default: return .other
      }
    }
    let start = codec == 4 || codec == 5 ? 2 : 1 // VP6 adjustment byte
    return d.count > start && frameType != 5 ? .frame(start: start, cts: 0, frameType: frameType) : .other
  }

  private func videoPacket(_ d: Data, _ tag: Tag) -> MediaPacket? {
    guard let index = tracks.firstIndex(where: { $0.number == Self.videoTrack }) else { return nil }
    switch parseVideo(d) {
    case .config(let record):
      // A new sequence header mid-stream (another resolution or encoder): a new format from the
      // next frame. Repeated identical headers change nothing.
      let current = tracks[index]
      guard let codec = Self.nalCodec(current.codecId), record != current.codecPrivate,
            let info = Self.sequenceInfo(record, codec: codec) else { return nil }
      tracks[index] = current.reconfigured(record: record, info: info)
      pendingVideoFormat = tracks[index]
      return nil
    case .frame(let start, let cts, let frameType):
      let dts = tag.timeMs * 1_000_000
      let format = pendingVideoFormat
      pendingVideoFormat = nil
      return MediaPacket(track: Self.videoTrack, ptsNs: dts + cts * 1_000_000, durationNs: tracks[index].defaultDurationNs,
                         keyframe: frameType == 1, data: d.subdata(in: (d.startIndex + start)..<d.endIndex), dtsNs: dts,
                         format: format)
    case .other:
      return nil
    }
  }

  private func audioPacket(_ d: Data, _ tag: Tag) -> MediaPacket? {
    guard let index = tracks.firstIndex(where: { $0.number == Self.audioTrack }), let first = d.first else { return nil }
    var start = 1
    switch first >> 4 {
    case 10:
      guard d.count > 2 else { return nil }
      if d[d.startIndex + 1] == 0 {
        audioConfig(d.subdata(in: (d.startIndex + 2)..<d.endIndex), index)
        return nil
      }
      guard d[d.startIndex + 1] == 1 else { return nil }
      start = 2
    case 9:
      if first & 0x0F == 0, d.count > 5 {
        audioConfig(d.subdata(in: (d.startIndex + 5)..<d.endIndex), index)
        return nil
      }
      guard first & 0x0F == 1 else { return nil }
      start = 5
    default: break
    }
    guard d.count > start else { return nil }
    let format = pendingAudioFormat
    pendingAudioFormat = nil
    return MediaPacket(track: Self.audioTrack, ptsNs: tag.timeMs * 1_000_000, durationNs: nil, keyframe: true,
                       data: d.subdata(in: (d.startIndex + start)..<d.endIndex), format: format)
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
    pendingAudioFormat = t
  }

  private static func signed24(_ d: Data, _ i: Int) -> Int64 {
    let v = Int64(Bytes.be(d, i, 3))
    return v & 0x80_0000 != 0 ? v - 0x100_0000 : v
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    if !keyframesScanned { scanKeyframes() }
    let target = keyframes.last { $0.ns <= ns }
    cursor.seek(target?.offset ?? firstTag)
  }

  /// Walks every tag header once, keeping where the video keyframes are.
  private func scanKeyframes() {
    keyframesScanned = true
    let hasVideo = tracks.contains { $0.number == Self.videoTrack }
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
      guard let tag = readTag(), tag.type == 9, let head = cursor.read(min(tag.size, 5)), let first = head.first else { continue }
      // The metadata index may list tags that aren't keyframes (or aren't video at all).
      guard first >> 4 == 1 else { continue }
      var cts: Int64 = 0
      let codec = first & 0x0F
      if codec == 7 || codec == 12 {
        // Only coded pictures (AVC packet type 1), not sequence headers or the end of sequence.
        guard head.count >= 5, head[head.startIndex + 1] == 1 else { continue }
        cts = Self.signed24(head, 2)
      }
      let t = tag.timeMs * 1_000_000 + cts * 1_000_000
      if t > (out.last ?? .min) { out.append(t) }
    }
    return out
  }
}
