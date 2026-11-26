// OWNER: NAT-08
//
// Video codec detection from stream data (docs/v1.2/player/NATIVE_ENGINE.md, step 5): AVI and ASF
// tracks name their codec with a free-form tag, and many files carry a tag only the program that
// wrote them knows. Instead of a list of such tags, the readers look at the first frame:
//
// - JPEG: the frame starts with SOI (FF D8 FF);
// - H.263: the frame starts with the 22-bit picture start code;
// - MPEG-4 Part 2: a VOP start code (00 00 01 B6), with the visual object sequence / video object
//   layer headers in front of it kept as the decoder configuration;
// - MPEG-1/2 video: a sequence header (00 00 01 B3) and pictures without any VOP start code;
// - H.264: an Annex B sequence parameter set NAL unit; HEVC: an Annex B video parameter set.
//
// Also the decoder choice for Video for Windows tracks ("V_MS/VFW/FOURCC", whose private data is a
// BITMAPINFOHEADER) whose FourCC has no entry in VfwVideoDecoders: the header's extra data or tag
// picks Dovo's MPEG-4 Part 2, H.263 or Motion JPEG decoder.

import Foundation

enum VideoCodecSniffer {
  enum Kind: Equatable {
    case h264, hevc, h263, jpeg
    case mpeg4(config: Data?)
    case mpegVideo(mpeg2: Bool)
  }

  /// What [frame] holds, or nil when its first bytes match no known bitstream.
  static func detect(_ frame: Data) -> Kind? {
    let b = [UInt8](frame.prefix(64 * 1024))
    guard b.count >= 4 else { return nil }
    if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return .jpeg }
    if b[0] == 0, b[1] == 0, b[2] & 0xFC == 0x80 { return .h263 }
    // Start codes (00 00 01 xx) in the frame's first bytes.
    var codes: [(offset: Int, value: UInt8)] = []
    var i = 0
    while i + 3 < b.count, codes.count < 4096 {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
        codes.append((i, b[i + 3]))
        i += 3
      } else {
        i += 1
      }
    }
    guard !codes.isEmpty else { return nil }
    if let vop = codes.first(where: { $0.value == 0xB6 }) {
      let headers = codes.contains { (0x20...0x2F).contains($0.value) && $0.offset < vop.offset }
      guard headers else { return .mpeg4(config: nil) }
      let start = codes.first!.offset
      let end = codes.first { $0.value == 0xB3 && $0.offset > start }?.offset ?? vop.offset
      return .mpeg4(config: Data(b[start..<min(end, vop.offset)]))
    }
    if codes.contains(where: { $0.value == 0xB3 }), codes.contains(where: { $0.value == 0x00 }),
       codes.contains(where: { (0x01...0xAF).contains($0.value) }) {
      let mpeg2 = codes.contains { $0.value == 0xB5 && $0.offset + 4 < b.count && b[$0.offset + 4] >> 4 == 1 }
      return .mpegVideo(mpeg2: mpeg2)
    }
    for c in codes where c.offset + 5 < b.count {
      let h = b[c.offset + 3]
      if (h >> 1) & 0x3F == 32, h & 0x81 == 0, b[c.offset + 4] == 0x01 { return .hevc }
    }
    for c in codes {
      let h = c.value
      if h & 0x80 == 0, h & 0x1F == 7, h & 0x60 != 0 { return .h264 }
    }
    return nil
  }
}

extension RiffVideo {
  /// Whether the track's codec should come from its first frame: a tag the reader doesn't know,
  /// or MPEG-4 Part 2 without its configuration.
  var needsSniff: Bool {
    guard case .opaque = framing, !sniffed else { return false }
    if track.codecId == VfwFamilyDecoders.codecId { return false }
    return track.codecId.hasPrefix("V_MS/VFW/") || (track.codecId == "V_MPEG4/ISO/ASP" && track.codecPrivate == nil)
  }

  /// The track as [frame] shows it (unchanged but marked when the frame tells nothing).
  func redetected(from frame: Data) -> RiffVideo {
    var t = track
    var result: RiffVideo
    switch VideoCodecSniffer.detect(frame) {
    case .h264?, .hevc?:
      let codec: NalCodec = VideoCodecSniffer.detect(frame) == .h264 ? .h264 : .hevc
      t.codecId = codec.codecId
      t.codecPrivate = nil
      var params = VideoParameterSets(codec: codec)
      frame.withUnsafeBytes { _ = params.collect($0, AnnexB.units($0)) }
      result = RiffVideo(track: t, framing: .annexB(codec), params: params)
    case .mpeg4(let config)?:
      t.codecId = "V_MPEG4/ISO/ASP"
      if let config, let vol = Mpeg4VisualDecoder.layer(config) {
        t.codecPrivate = config
        if vol.width > 0, vol.height > 0 {
          t.width = vol.width
          t.height = vol.height
        }
        if vol.parWidth != vol.parHeight {
          t.displayWidth = t.width * vol.parWidth / max(vol.parHeight, 1)
          t.displayHeight = t.height
        }
      }
      result = RiffVideo(track: t, framing: .opaque, params: nil)
    case .h263?:
      t.codecId = "V_H263"
      result = RiffVideo(track: t, framing: .opaque, params: nil)
    case .jpeg?:
      t.codecId = "V_MJPEG"
      result = RiffVideo(track: t, framing: .opaque, params: nil)
    case .mpegVideo(let mpeg2)?:
      t.codecId = mpeg2 ? "V_MPEG2" : "V_MPEG1"
      result = RiffVideo(track: t, framing: .opaque, params: nil)
    case nil:
      result = self
    }
    result.sniffed = true
    return result
  }
}

/// "V_MS/VFW/FOURCC" tracks (Matroska, and the AVI / ASF tracks the readers give that form) whose
/// FourCC has no entry in `VfwVideoDecoders`: the header's tag or extra data picks Dovo's MPEG-4
/// Part 2, H.263 or Motion JPEG decoder.
enum VfwFamilyDecoders {
  static let codecId = VfwBitmapHeader.codecId

  static func make(_ track: MediaTrack) -> NativeVideoDecoder? {
    guard let t = resolved(track) else { return nil }
    switch t.codecId {
    case "V_MPEG4/ISO/ASP": return Mpeg4VisualDecoder(track: t)
    case "V_MJPEG": return MotionJpegDecoder(track: t)
    default: return Mpeg4VideoDecoder(syntax: .h263, config: nil, defaultDurationNs: t.defaultDurationNs)
    }
  }

  /// Whether one of the decoders takes [track].
  static func handles(_ track: MediaTrack) -> Bool { resolved(track) != nil }

  /// The track as the header describes it, when its codec is MPEG-4 Part 2, H.263 or Motion JPEG.
  private static func resolved(_ track: MediaTrack) -> MediaTrack? {
    guard let header = track.codecPrivate, var video = RiffFormats.video(header) else { return nil }
    if video.needsSniff, header.count > 40 {
      video = video.redetected(from: header.subdata(in: (header.startIndex + 40)..<header.endIndex))
    }
    var t = video.track
    t.defaultDurationNs = track.defaultDurationNs
    if t.width == 0 { t.width = track.width }
    if t.height == 0 { t.height = track.height }
    switch t.codecId {
    case "V_MPEG4/ISO/ASP", "V_MJPEG", "V_H263": return t
    default: return t.codecId.hasSuffix("/H263") ? t : nil
    }
  }
}
