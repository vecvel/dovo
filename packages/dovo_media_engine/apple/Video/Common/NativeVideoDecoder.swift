// OWNER: NAT-06
//
// The software video path of the native engine (docs/v1.2/player/NATIVE_ENGINE.md, step 5): Dovo's
// own decoders for codecs the hardware does not take (MPEG-2 where VideoToolbox lacks it, VP8, VP9
// where the system has no decoder, VC-1/WMV, Theora). A decoder turns compressed packets into
// pictures; the player wraps each picture with `NativeSamples.picture` and enqueues it on the same
// display layer the hardware path uses, so PiP, snapshots and subtitles work unchanged.
//
// Mid-stream format changes (a packet's `format`: a new PMT or sequence header, another MP4 sample
// description, the next link of a chained Ogg file): NativeVideoRoute picks the path for the new
// configuration the same way the player picks it at open, so a stream can move from the layer's
// hardware path to a software decoder and back at that packet (NativeVideoPipeline.switchDecoder).

import CoreMedia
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

  /// Video for Windows tracks: the FourCC and codec data are in a BITMAPINFOHEADER.
  static let vfwCodecId = "V_MS/VFW/FOURCC"

  static let factories: [String: Factory] = [
    "V_MPEG2": { CoreVideoDecoder(track: $0) },
    "V_MPEG1": { CoreVideoDecoder(track: $0) },
    "V_THEORA": { CoreVideoDecoder(track: $0) },
    "V_QUICKTIME/VP31": { CoreVideoDecoder(track: $0) },
    "V_VP8": { CoreVideoDecoder(track: $0) },
    "V_VP9": { CoreVideoDecoder(track: $0) },
    vfwCodecId: { CoreVideoDecoder(track: $0) },
    "V_MPEG4/ISO/ASP": { CoreVideoDecoder(track: $0) },
    "V_MPEG4/ISO/SP": { CoreVideoDecoder(track: $0) },
    "V_MPEG4/ISO/AP": { CoreVideoDecoder(track: $0) },
    "V_H263": { CoreVideoDecoder(track: $0) },
    "V_FLV1": { CoreVideoDecoder(track: $0) },
    "V_MJPEG": { CoreVideoDecoder(track: $0) },
    "V_VC1": { CoreVideoDecoder(track: $0) },
    "V_FFV1": { CoreVideoDecoder(track: $0) },
    "V_CINEFORM": { CoreVideoDecoder(track: $0) },
    "V_CFHD": { CoreVideoDecoder(track: $0) },
    "V_DV": { CoreVideoDecoder(track: $0) },
    "V_BINK": { CoreVideoDecoder(track: $0) },
    "V_SMACKER": { CoreVideoDecoder(track: $0) },
  ]

  /// Upper-cased QuickTime sample-entry FourCCs handled by the Rust classic/pro/lossless decoders.
  static let classicQuickTimeTags: Set<String> = [
    "CVID", "IV31", "IV32", "IV41", "IV50", "MSVC", "CRAM", "WHAM", "MRLE", "WRLE",
    "RLE ", "SMC ", "RPZA", "AZPR", "SVQ1", "SVQI", "SVQ3",
    "DVSD", "DVHD", "DVSL", "DV25", "DV50", "DVH1", "CDVC", "CDVH", "CDV5",
    "DVC ", "DVCS", "DVIS", "PDVC", "SL25", "SLDV", "DVCP", "DVPP", "DV5N",
    "DV5P", "DVH2", "DVH3", "DVH4", "DVH5", "DVH6", "DVHQ", "DVHP", "DV1N",
    "DV1P", "AVDV", "AVD1", "AVDN", "AVDH",
    "FFV1", "HFYU", "FFVH", "CFHD",
    "ULRA", "ULRG", "ULY0", "ULY2", "ULY4", "ULH0", "ULH2", "ULH4", "UQY0",
    "UQY2", "UQY4", "UQRG", "UQRA", "UMY2", "UMH2", "UMY4", "UMH4", "UMRG", "UMRA",
    "MAGY", "M8RG", "M8RA", "M8G0", "M8Y0", "M8Y2", "M8Y4", "M8YA", "M0RG",
    "M0RA", "M0G0", "M0Y0", "M0Y2", "M0Y4", "M2RG", "M2RA",
  ]

  private static func isClassicQuickTime(_ track: MediaTrack) -> Bool {
    guard track.codecId.hasPrefix("V_QUICKTIME/") else { return false }
    let tag = String(track.codecId.dropFirst("V_QUICKTIME/".count)).uppercased()
    return classicQuickTimeTags.contains(tag)
  }

  /// A software decoder for [track], or nil when there is none (the hardware path or libmpv plays it).
  static func make(for track: MediaTrack) -> NativeVideoDecoder? {
    #if canImport(Dav1d)
    if track.codecId == "V_AV1" { return Dav1dVideoDecoder(track: track) }
    #endif
    if let decoder = (factories[track.codecId] ?? RealMediaCodecs.video[track.codecId])?(track) { return decoder }
    if isClassicQuickTime(track) { return CoreVideoDecoder(track: track) }
    return nil
  }

  /// Whether [track] has a software decoder.
  static func handles(_ track: MediaTrack) -> Bool {
    #if canImport(Dav1d)
    if track.codecId == "V_AV1" { return !track.unsupportedEncoding }
    #endif
    // Encrypted or otherwise unreadable frames decode to noise.
    guard !track.unsupportedEncoding else { return false }
    if RealMediaCodecs.video[track.codecId] != nil { return true }
    if isClassicQuickTime(track) { return true }
    guard factories[track.codecId] != nil else { return false }
    // VFW tracks carry many FourCCs; only those the engine core opens a decoder for count.
    return track.codecId != vfwCodecId || CoreVideoDecoder(track: track) != nil
  }
}

/// How the player decodes a video configuration: compressed onto the display layer (its own
/// hardware decoding, with this format description), or through NativeVideoPipeline with a
/// decoder (one of the engine's software decoders, or VideoToolbox for interlaced H.264 / MPEG-2 so
/// the pipeline can deinterlace it).
enum NativeVideoRoute {
  case layer(CMVideoFormatDescription)
  case pipeline(NativeVideoDecoder)

  /// The route for [track]: the hardware when it decodes it (preferred), else a software decoder;
  /// nil when nothing on this device decodes it.
  static func choose(_ track: MediaTrack) -> NativeVideoRoute? {
    if let format = NativeFormats.video(track) {
      if let interlaced = NativeHardwareVideoDecoder.forInterlaced(track, format: format) { return .pipeline(interlaced) }
      // The single video path: hardware pictures go through the picture pipeline too, so picture
      // adjustments and forced deinterlacing apply to every file (Dolby Vision excepted, see
      // forPipeline); the compressed-to-layer path remains the fallback.
      if let hardware = NativeHardwareVideoDecoder.forPipeline(track, format: format) { return .pipeline(hardware) }
      return .layer(format)
    }
    return NativeVideoDecoders.make(for: track).map { .pipeline($0) }
  }

  var decoder: NativeVideoDecoder? {
    if case .pipeline(let decoder) = self { return decoder }
    return nil
  }

  var format: CMVideoFormatDescription? {
    if case .layer(let format) = self { return format }
    return nil
  }

  /// Whether [a] and [b] decode the same way (a repeated format is no change): codec, its
  /// configuration, coded and display size, bit depth, interlace and colour.
  static func sameConfiguration(_ a: MediaTrack, _ b: MediaTrack) -> Bool {
    a.codecId == b.codecId && a.codecPrivate == b.codecPrivate && a.width == b.width && a.height == b.height
      && a.displayWidth == b.displayWidth && a.displayHeight == b.displayHeight && a.bitDepth == b.bitDepth
      && a.interlaced == b.interlaced && a.fieldOrder == b.fieldOrder && a.colour.matrix == b.colour.matrix
      && a.colour.transfer == b.colour.transfer && a.colour.primaries == b.colour.primaries
      && a.colour.fullRange == b.colour.fullRange
  }
}
