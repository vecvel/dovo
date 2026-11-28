// OWNER: NAT-07
//
// The Windows media format structures AVI and ASF share (docs/v1.2/player/NATIVE_ENGINE.md,
// step 5a): BITMAPINFOHEADER for video and WAVEFORMATEX / WAVEFORMATEXTENSIBLE for audio, turned
// into the engine's tracks (Matroska codec ids), plus how such a track's video frames are stored
// (Annex B or length-prefixed H.264 / HEVC, or opaque for codecs the engine passes through).

import Foundation

/// How a video track's frames are stored.
enum NalFraming {
  case annexB(NalCodec)
  case lengthPrefixed(NalCodec, Int)
  case opaque

  var codec: NalCodec? {
    switch self {
    case .annexB(let codec), .lengthPrefixed(let codec, _): return codec
    case .opaque: return nil
    }
  }

  /// The NAL length size of the frames handed out (Annex B is rewritten with 4-byte lengths).
  var lengthSize: Int {
    if case .lengthPrefixed(_, let size) = self { return size }
    return 4
  }

  /// The codec and NAL units of a frame (nil for opaque codecs).
  func units(_ bytes: UnsafeRawBufferPointer) -> (NalCodec, [Range<Int>])? {
    switch self {
    case .annexB(let codec): return (codec, AnnexB.units(bytes))
    case .lengthPrefixed(let codec, let size): return (codec, AnnexB.lengthPrefixedUnits(bytes, lengthSize: size))
    case .opaque: return nil
    }
  }

  /// [data] as the decoder takes it (Annex B rewritten to length prefixes) and whether it is a
  /// keyframe ([opaqueKeyframe] for codecs whose bitstream isn't read).
  func frame(_ data: Data, opaqueKeyframe: Bool) -> (data: Data, keyframe: Bool) {
    data.withUnsafeBytes { bytes in
      switch self {
      case .annexB(let codec):
        let units = AnnexB.units(bytes)
        return (AnnexB.lengthPrefixed(bytes, units, codec: codec), VideoFrames.isKeyframe(bytes, units, codec: codec))
      case .lengthPrefixed(let codec, let size):
        return (data, VideoFrames.isKeyframe(bytes, AnnexB.lengthPrefixedUnits(bytes, lengthSize: size), codec: codec))
      case .opaque:
        return (data, opaqueKeyframe)
      }
    }
  }

  /// Whether a frame's first bytes show a keyframe (nil for opaque codecs).
  func isKeyframe(_ head: Data) -> Bool? {
    head.withUnsafeBytes { bytes in units(bytes).map { VideoFrames.isKeyframe(bytes, $0.1, codec: $0.0) } }
  }
}

/// A video track read from a BITMAPINFOHEADER.
struct RiffVideo {
  var track: MediaTrack
  let framing: NalFraming
  /// Annex B streams: the parameter sets gathered so far (the header's extra data, then frames).
  var params: VideoParameterSets?
  /// The codec has been read from the first frame (VideoCodecSniffer).
  var sniffed = false

  /// Fills the track's configuration from the parameter sets once they are complete.
  mutating func finish() {
    guard case .annexB = framing, let params, let record = params.record() else { return }
    track.codecPrivate = record
    params.info?.apply(to: &track)
  }

  /// The SPS of the track's configuration (for H.264 presentation order).
  var sequenceInfo: VideoSequenceInfo? {
    switch framing {
    case .annexB: return params?.info
    case .lengthPrefixed(let codec, _): return track.codecPrivate.flatMap { VideoSequenceInfo.firstSps(inRecord: $0, codec: codec) }
    case .opaque: return nil
    }
  }
}

enum RiffFormats {
  /// The video track a BITMAPINFOHEADER (with its extra data) describes.
  static func video(_ d: Data) -> RiffVideo? {
    guard d.count >= 40 else { return nil }
    var t = MediaTrack()
    t.kind = .video
    t.width = Int(Int32(bitPattern: Bytes.u32le(d, 4)))
    t.height = abs(Int(Int32(bitPattern: Bytes.u32le(d, 8))))
    let fourCC = Bytes.fourCC(Bytes.u32le(d, 16))
    t.fourCC = fourCC.uppercased()
    let extra = d.count > 40 ? d.subdata(in: (d.startIndex + 40)..<d.endIndex) : Data()
    let codec: NalCodec?
    switch fourCC.uppercased() {
    case "H264", "AVC1", "V264": codec = .h264
    case "HEVC", "HEV1", "HVC1", "H265": codec = .hevc
    case let tag where VfwVideoDecoders.factories[tag] != nil:
      // VC-1 (with its sprite variants), Windows Media Video 7 / 8 and MS-MPEG-4 v1-v3: Matroska's
      // VFW convention, the whole BITMAPINFOHEADER in CodecPrivate, so the same software decoders
      // (VfwVideoDecoders) take them from any container.
      codec = nil
      t.codecId = VfwBitmapHeader.codecId
      t.codecPrivate = d
    default:
      codec = nil
      t.codecId = switch fourCC.uppercased() {
      case "FMP4", "MP4V", "M4S2", "MP4S": "V_MPEG4/ISO/ASP"
      case "MPG2", "MPEG", "MPG1": "V_MPEG2"
      case "MJPG": "V_MJPEG"
      case "VP80": "V_VP8"
      case "VP90": "V_VP9"
      default: "V_MS/VFW/" + fourCC
      }
      // MPEG-4 Part 2 keeps its VOL headers in the extra data (the frames often don't repeat them).
      if t.codecId == "V_MPEG4/ISO/ASP", extra.count >= 4, extra.starts(with: [0, 0, 1]) {
        t.codecPrivate = extra
      }
    }
    guard let codec else { return RiffVideo(track: t, framing: .opaque, params: nil) }
    t.codecId = codec.codecId
    if extra.first == 1, extra.count > 6 {
      // An avcC / hvcC record: the frames are length-prefixed.
      t.codecPrivate = extra
      VideoSequenceInfo.firstSps(inRecord: extra, codec: codec)?.apply(to: &t)
      return RiffVideo(track: t, framing: .lengthPrefixed(codec, VideoFrames.lengthSize(extra, codec: codec)), params: nil)
    }
    var params = VideoParameterSets(codec: codec)
    extra.withUnsafeBytes { _ = params.collect($0, AnnexB.units($0)) }
    var video = RiffVideo(track: t, framing: .annexB(codec), params: params)
    video.finish()
    return video
  }
}
