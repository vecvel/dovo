// OWNER: NAT-06
//
// The software video path of the native engine (docs/v1.2/player/NATIVE_ENGINE.md, step 5): Dovo's
// own decoders for codecs the hardware does not take (MPEG-2 where VideoToolbox lacks it, VP8, VP9
// where the system has no decoder, VC-1/WMV, Theora). A decoder turns compressed packets into
// pictures; the player wraps each picture with `NativeSamples.picture` and enqueues it on the same
// display layer the hardware path uses, so PiP, snapshots and subtitles work unchanged.

import CoreVideo
import Foundation

/// How a picture's lines were captured: all at once, or as two fields woven together (the one
/// captured first named).
enum NativeFieldOrder: Equatable {
  case progressive
  case topFirst
  case bottomFirst

  var isInterlaced: Bool { self != .progressive }
}

/// One decoded picture, ready to show at [ptsNs] for [durationNs] (nil: the stream's frame period).
struct NativePicture {
  let pixels: CVPixelBuffer
  let ptsNs: Int64
  let durationNs: Int64?
  /// Interlaced pictures are deinterlaced by the pipeline; progressive ones pass through.
  var fieldOrder = NativeFieldOrder.progressive
  /// The first field is shown again after the second (3:2 pulldown): the picture lasts three
  /// field periods instead of two.
  var repeatFirstField = false
}

/// A software video decoder. Packets arrive in decode order; pictures leave in presentation order
/// (a decoder with B-frames holds pictures back until they can be shown).
protocol NativeVideoDecoder: AnyObject {
  /// The coded picture size (it may change at a sequence header; pictures carry their own size).
  var width: Int { get }
  var height: Int { get }

  /// Decodes one packet; the pictures it makes ready, in presentation order (often zero or one).
  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture]

  /// The pictures still held back (at the end of the stream).
  func flush() -> [NativePicture]

  /// Forgets all state (after a seek); the next packet should be a keyframe.
  func reset()
}

/// The software decoders by codec id (Matroska ids: "V_MPEG2", "V_VP8", "V_VP9", "V_MS/VFW/FOURCC"
/// with the FourCC in the private data, "V_THEORA" …). Readers of other containers map their codec
/// tags to these ids. Each decoder registers one entry here.
enum NativeVideoDecoders {
  typealias Factory = (MediaTrack) -> NativeVideoDecoder?

  static let factories: [String: Factory] = [
    "V_MPEG2": { Mpeg2VideoDecoder(track: $0) },
    "V_MPEG1": { Mpeg2VideoDecoder(track: $0) },
    "V_THEORA": { TheoraDecoder(track: $0) },
    "V_VP8": { Vp8Decoder(track: $0) },
    "V_VP9": { Vp9Decoder(track: $0) },
    VfwBitmapHeader.codecId: VfwVideoDecoders.make,
    "V_MPEG4/ISO/ASP": { Mpeg4VisualDecoder(track: $0) },
    "V_MPEG4/ISO/SP": { Mpeg4VisualDecoder(track: $0) },
    "V_MPEG4/ISO/AP": { Mpeg4VisualDecoder(track: $0) },
    "V_H263": { Mpeg4VideoDecoder(syntax: .h263, config: nil, defaultDurationNs: $0.defaultDurationNs) },
    "V_FLV1": { Mpeg4VideoDecoder(syntax: .flash, config: nil, defaultDurationNs: $0.defaultDurationNs) },
    "V_MJPEG": { MotionJpegDecoder(track: $0) },
  ]

  /// A software decoder for [track], or nil when there is none (the hardware path or libmpv plays it).
  static func make(for track: MediaTrack) -> NativeVideoDecoder? {
    #if canImport(Dav1d)
    if track.codecId == "V_AV1" { return Dav1dVideoDecoder(track: track) }
    #endif
    return factories[track.codecId]?(track)
  }

  /// Whether [track] has a software decoder.
  static func handles(_ track: MediaTrack) -> Bool {
    #if canImport(Dav1d)
    if track.codecId == "V_AV1" { return !track.unsupportedEncoding }
    #endif
    guard factories[track.codecId] != nil else { return false }
    // VFW tracks carry many FourCCs; only those with a decoder count.
    return track.codecId != VfwBitmapHeader.codecId || VfwVideoDecoders.handles(track)
  }
}
