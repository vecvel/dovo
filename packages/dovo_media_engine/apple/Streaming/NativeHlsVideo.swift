// OWNER: NAT-05
//
// The video stream of the HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md step 4):
//
// - Pass-through: H.264 and HEVC frames go to the TV as they are, in an `avc1` / `hvc1` sample entry
//   with the track's colour (`colr`, `mdcv`, `clli`), pixel aspect and Dolby Vision record
//   (profile 5 as `dvh1`, profiles 8.x as `hvc1` with `dvvC` and a supplemental codec in the
//   playlist; profile 7's enhancement layer can't go over HLS, so its HEVC base layer plays).
// - Transcode: what a TV can't decode (H.264 at 10 bits or 4:2:2 / 4:4:4, HEVC range extensions,
//   and every codec the engine decodes later) is decoded and re-encoded on the hardware encoder:
//   HEVC Main 10 for sources deeper than 8 bits, HEVC Main for other HEVC, H.264 High otherwise.
//   Decoding is VideoToolbox's when a probe decode of the first keyframe works on this device
//   (iPhones have no H.264 High 10 / 4:2:2 decoder), else the engine's own software decoder for
//   the codec when it has one; with neither the cast is refused and the phone plays on. Each
//   segment is encoded on its own, starting with an IDR picture, so any segment can be made in any
//   order; one compression session serves the whole cast, so the parameter sets in the init
//   segment hold for every segment.
// - Burn-in: a subtitle (any kind) selected while casting is drawn into a re-encoded variant of
//   the video (same targets as above), see NativeHlsBurner.
// - Open GOPs: a pass-through segment that starts on an H.264 intra picture that isn't an IDR, or on
//   an HEVC CRA / BLA picture, flags the leading pictures that reference the GOP before
//   (`is_leading` = 1 in the sample flags, ISO/IEC 14496-12 §8.8.3.1), so a receiver that starts
//   there (a seek) skips them instead of showing them broken.

import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// The video rendition: how it is described to the TV and how its frames are made.
final class NativeHlsVideo {
  /// HLS media timeline: 90 kHz.
  static let timescale = 90_000

  let track: MkvTrack
  let width: Int
  let height: Int
  let displaySize: CGSize
  let frameNs: Int64
  /// The re-encoder when the TV can't take the source as it is (or a subtitle is burnt in).
  let transcoder: NativeVideoTranscoder?
  /// The NAL codec and length size of a pass-through stream (for the open-GOP check).
  private let nalCodec: NalCodec?
  private let lengthSize: Int

  private var entry: SampleEntry

  private struct SampleEntry {
    var fourcc: String
    var configAtom: String
    var config: Data
    var dolbyVision: (type: String, record: Data)?
  }

  /// Whether the TV takes [plan]'s video as it is.
  static func passesThrough(_ plan: NativeProbe.Plan) -> Bool { passesThrough(plan.videoTrack) }

  /// Whether [receiver] takes [track] (one video configuration) as it is.
  static func passesThrough(_ track: MediaTrack, for receiver: NativeHlsReceiver = .tv) -> Bool {
    guard NativeFormats.videoCodecs[track.codecId] != nil, let config = track.codecPrivate else { return false }
    if receiver == .browser, track.dolbyVision != nil { return false }
    return NativeHlsVideoPolicy.decodes(receiver, codecId: track.codecId, config: config)
  }

  /// Whether [track] is Dolby Vision profile 5 (IPT-PQ-c2 pictures that only a Dolby Vision
  /// display turns into colour): its burn variant stays Dolby Vision (DolbyVisionBurn).
  static func isDolbyVision5(_ track: MediaTrack) -> Bool {
    guard let dv = track.dolbyVision, let info = DolbyVisionInfo(dv.record) else { return false }
    return info.profile == 5 && NativeFormats.videoCodecs[track.codecId]?.0 == kCMVideoCodecType_HEVC
  }

  /// The rendition of [plan]'s video: passed through when the TV decodes it and [transcode] is off,
  /// else re-encoded from the pictures [decode] makes (nil: nothing on this device decodes it).
  convenience init?(plan: NativeProbe.Plan, transcode: Bool, decode: NativeVideoTranscoder.Decode?) {
    self.init(track: plan.videoTrack, transcode: transcode, decode: decode)
  }

  /// The rendition of one video configuration [t] (the file's, or a period's after a mid-stream
  /// change). Any codec the engine decodes can be re-encoded; only H.264 and HEVC pass through.
  /// [keepDolbyVision]: a re-encoded Dolby Vision profile 5 stream stays one (its burn variant:
  /// [decode] gives the base layer's pictures, each frame keeps its RPU).
  init?(track t: MediaTrack, transcode: Bool, decode: NativeVideoTranscoder.Decode?, keepDolbyVision: Bool = false,
        receiver: NativeHlsReceiver = .tv) {
    track = t
    width = t.width
    height = t.height
    displaySize = NativeFormats.displaySize(t)
    frameNs = t.defaultDurationNs ?? 41_708_333
    let known = NativeFormats.videoCodecs[t.codecId]
    if !transcode, let (codec, atom) = known, let config = t.codecPrivate,
       NativeHlsVideoPolicy.decodes(receiver, codecId: t.codecId, config: config) {
      transcoder = nil
      let nal: NalCodec = codec == kCMVideoCodecType_H264 ? .h264 : .hevc
      nalCodec = nal
      lengthSize = VideoFrames.lengthSize(config, codec: nal)
      var fourcc = codec == kCMVideoCodecType_H264 ? "avc1" : "hvc1"
      var dv: (type: String, record: Data)?
      if receiver == .tv, codec == kCMVideoCodecType_HEVC, let record = t.dolbyVision, let info = DolbyVisionInfo(record.record) {
        switch info.profile {
        case 5:
          fourcc = "dvh1"
          dv = record
        case 8, 9:
          dv = record
        default:
          break // dual layer (profile 7): the HEVC base layer plays
        }
      }
      entry = SampleEntry(fourcc: fourcc, configAtom: atom, config: config, dolbyVision: dv)
    } else {
      guard let decode else { return nil }
      let streamDepth = t.codecPrivate.map { NativeHlsVideoPolicy.bitDepth(codecId: t.codecId, config: $0) } ?? 8
      let dolbyVision = receiver == .tv && keepDolbyVision && Self.isDolbyVision5(t)
      // A browser gets 8-bit H.264 whatever the source is.
      let tenBit = receiver == .tv && (max(t.bitDepth ?? 8, streamDepth) > 8 || dolbyVision)
      let target: NativeVideoTranscoder.Target = receiver == .tv && (tenBit || known?.0 == kCMVideoCodecType_HEVC) ? .hevc : .h264
      let rpuLengthSize: Int? = dolbyVision ? t.codecPrivate.map { VideoFrames.lengthSize($0, codec: .hevc) } : nil
      guard let made = NativeVideoTranscoder(decode: decode, width: t.width, height: t.height, target: target,
                                             tenBit: tenBit, frameNs: frameNs, dolbyVisionLengthSize: rpuLengthSize),
            let format = made.outputFormat,
            let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
      else { return nil }
      let atomName = target == .hevc ? "hvcC" : "avcC"
      guard let out = atoms[atomName] as? Data else { return nil }
      transcoder = made
      nalCodec = nil
      lengthSize = 0
      if dolbyVision, let dv = t.dolbyVision {
        entry = SampleEntry(fourcc: "dvh1", configAtom: atomName, config: out, dolbyVision: dv)
      } else {
        entry = SampleEntry(fourcc: target == .hevc ? "hvc1" : "avc1", configAtom: atomName, config: out, dolbyVision: nil)
      }
    }
  }

  /// The init segment.
  func initSegment() -> Data {
    NativeFmp4.initSegment(handler: .video(width: Int(displaySize.width), height: Int(displaySize.height)),
                           timescale: Self.timescale, language: nil) { b in writeEntry(&b) }
  }

  private func writeEntry(_ b: inout Mp4Bytes) {
    let t = track
    let e = entry
    b.box(e.fourcc) { b in
      b.zeros(6); b.u16(1) // reserved, data reference index
      b.zeros(16) // pre-defined, reserved
      b.u16(width); b.u16(height)
      b.u32(0x0048_0000); b.u32(0x0048_0000) // 72 dpi
      b.u32(0); b.u16(1) // reserved, frame count
      b.zeros(32) // compressor name
      b.u16(0x18); b.u16(0xFFFF) // depth, pre-defined
      b.box(e.configAtom) { b in b.bytes(e.config) }
      if let dv = e.dolbyVision { b.box(dv.type) { b in b.bytes(dv.record) } }
      let c = t.colour
      if transcoder == nil, c.primaries != nil || c.transfer != nil || c.matrix != nil {
        b.box("colr") { b in
          b.fourcc("nclx")
          b.u16(c.primaries ?? 2); b.u16(c.transfer ?? 2); b.u16(c.matrix ?? 2)
          b.u8(c.fullRange ? 0x80 : 0)
        }
      }
      if let dw = t.displayWidth, let dh = t.displayHeight, dw > 0, dh > 0, dw * t.height != dh * t.width {
        let h = dw * t.height, v = dh * t.width
        let g = Self.gcd(h, v)
        b.box("pasp") { b in b.u32(h / g); b.u32(v / g) }
      }
      if let m = c.mastering, m.count == 10 {
        b.box("mdcv") { b in
          // Display primaries G, B, R and the white point in 0.00002 units, luminance in 0.0001 cd/m².
          for i in [2, 3, 4, 5, 0, 1, 6, 7] { b.u16(Int((m[i] / 0.00002).rounded()) & 0xFFFF) }
          b.u32(Int((m[8] / 0.0001).rounded()))
          b.u32(Int((m[9] / 0.0001).rounded()))
        }
      }
      if let cll = c.maxCll, let fall = c.maxFall {
        b.box("clli") { b in b.u16(min(cll, 0xFFFF)); b.u16(min(fall, 0xFFFF)) }
      }
    }
  }

  private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? max(a, 1) : gcd(b, a % b) }

  // MARK: - Open GOPs

  /// The `is_leading` value of each frame of a pass-through segment (decode order, from the
  /// keyframe that opens it): 1 for a picture that needs the GOP before to decode, else 0.
  func leading(_ frames: [(data: Data, ptsNs: Int64, keyframe: Bool)]) -> [Int] {
    var out = [Int](repeating: 0, count: frames.count)
    guard transcoder == nil, let codec = nalCodec, let first = frames.first, first.keyframe, frames.count > 1 else { return out }
    switch codec {
    case .h264:
      // An IDR refreshes everything; after an intra picture that isn't one (a keyframe of an
      // open-GOP stream) the B-pictures shown before it still reference the previous GOP.
      guard !nalTypes(first.data).contains(5) else { return out }
      for i in 1..<frames.count where !frames[i].keyframe && frames[i].ptsNs < first.ptsNs { out[i] = 1 }
    case .hevc:
      // RASL pictures (types 8 and 9) of a CRA or BLA can't be decoded from it.
      for i in 1..<frames.count {
        let types = nalTypes(frames[i].data)
        if types.contains(8) || types.contains(9) { out[i] = 1 }
      }
    }
    return out
  }

  /// Whether [keyframe] of [track] can be followed by leading pictures that need the GOP before it:
  /// an H.264 intra picture that isn't an IDR, or an HEVC CRA / BLA picture.
  static func opensGop(_ track: MkvTrack, keyframe: Data) -> Bool {
    guard let config = track.codecPrivate, let (codec, _) = NativeFormats.videoCodecs[track.codecId] else { return false }
    let nal: NalCodec = codec == kCMVideoCodecType_H264 ? .h264 : .hevc
    let size = VideoFrames.lengthSize(config, codec: nal)
    let types = keyframe.withUnsafeBytes { raw -> [Int] in
      AnnexB.lengthPrefixedUnits(raw, lengthSize: size).compactMap { u in u.isEmpty ? nil : nal.type(raw[u.lowerBound]) }
    }
    switch nal {
    case .h264: return !types.contains(5) && types.contains(1)
    case .hevc: return types.contains { (16...18).contains($0) || $0 == 21 }
    }
  }

  private func nalTypes(_ data: Data) -> [Int] {
    guard let codec = nalCodec, lengthSize > 0 else { return [] }
    return data.withUnsafeBytes { raw -> [Int] in
      AnnexB.lengthPrefixedUnits(raw, lengthSize: lengthSize).compactMap { u in
        u.isEmpty ? nil : codec.type(raw[u.lowerBound])
      }
    }
  }

  // MARK: - Playlist attributes

  /// The CODECS value (RFC 6381) of the sample entry.
  var codecs: String {
    let e = entry
    if e.fourcc == "dvh1", let dv = e.dolbyVision, let info = DolbyVisionInfo(dv.record) {
      return String(format: "dvh1.%02d.%02d", info.profile, info.level)
    }
    return e.configAtom == "avcC" ? Self.avcCodecs(e.config) : Self.hevcCodecs(e.config)
  }

  /// SUPPLEMENTAL-CODECS for Dolby Vision over an HDR10 / HLG / SDR compatible base layer.
  var supplementalCodecs: String? {
    guard entry.fourcc == "hvc1", let dv = entry.dolbyVision, let info = DolbyVisionInfo(dv.record),
          info.profile == 8 else { return nil }
    let brand: String
    switch info.compatibility {
    case 1: brand = "db1p"
    case 2: brand = "db2g"
    case 4: brand = "db4h"
    default: return nil
    }
    return String(format: "dvh1.%02d.%02d/%@", info.profile, info.level, brand)
  }

  /// VIDEO-RANGE: PQ, HLG or SDR.
  var videoRange: String {
    if entry.fourcc == "dvh1" { return "PQ" }
    switch track.colour.transfer {
    case 16: return "PQ"
    case 18: return "HLG"
    default: return "SDR"
    }
  }

  var frameRate: Double { 1_000_000_000 / Double(max(frameNs, 1)) }

  static func avcCodecs(_ avcC: Data) -> String {
    let b = [UInt8](avcC)
    guard b.count >= 4 else { return "avc1.640028" }
    return String(format: "avc1.%02X%02X%02X", b[1], b[2], b[3])
  }

  static func hevcCodecs(_ hvcC: Data) -> String {
    let b = [UInt8](hvcC)
    guard b.count >= 13 else { return "hvc1.1.6.L120.90" }
    let space = Int(b[1] >> 6), tier = (b[1] >> 5) & 1, profile = Int(b[1] & 0x1F)
    let compat = UInt32(b[2]) << 24 | UInt32(b[3]) << 16 | UInt32(b[4]) << 8 | UInt32(b[5])
    var reversed: UInt32 = 0
    for i in 0..<32 where compat & (1 << UInt32(i)) != 0 { reversed |= 1 << UInt32(31 - i) }
    var out = "hvc1." + ["", "A", "B", "C"][space] + "\(profile)." + String(reversed, radix: 16, uppercase: true)
    out += ".\(tier == 1 ? "H" : "L")\(b[12])"
    var constraints = Array(b[6..<12])
    while let last = constraints.last, last == 0 { constraints.removeLast() }
    for c in constraints { out += String(format: ".%02X", c) }
    return out
  }
}

/// The fields of a Dolby Vision configuration record (`dvcC` / `dvvC`).
struct DolbyVisionInfo {
  let profile: Int
  let level: Int
  let compatibility: Int

  init?(_ record: Data) {
    let b = [UInt8](record)
    guard b.count >= 5 else { return nil }
    profile = Int(b[2] >> 1)
    level = Int((b[2] & 1) << 5 | b[3] >> 3)
    compatibility = Int(b[4] >> 4)
  }
}

/// Who plays the HLS stream: an AirPlay TV (H.264 / HEVC, AAC / AC3 / E-AC3, Dolby Vision) or a web
/// browser of Share on Wi-Fi (H.264 at 8 bits and stereo AAC: what every browser's media source
/// plays).
public enum NativeHlsReceiver {
  case tv
  case browser
}

/// What an AirPlay receiver decodes as it is.
enum NativeHlsVideoPolicy {
  /// Whether [receiver] decodes the configuration as it is.
  static func decodes(_ receiver: NativeHlsReceiver, codecId: String, config: Data) -> Bool {
    switch receiver {
    case .tv: return receiverDecodes(codecId: codecId, config: config)
    case .browser: return codecId == "V_MPEG4/ISO/AVC" && receiverDecodes(codecId: codecId, config: config)
    }
  }

  /// H.264 up to High at 8 bits 4:2:0 and HEVC Main / Main 10 go through; the rest is re-encoded.
  static func receiverDecodes(codecId: String, config: Data) -> Bool {
    let b = [UInt8](config)
    switch codecId {
    case "V_MPEG4/ISO/AVC":
      guard b.count >= 2 else { return false }
      return [66, 77, 88, 100].contains(Int(b[1]))
    case "V_MPEGH/ISO/HEVC":
      guard b.count >= 2 else { return false }
      return [1, 2].contains(Int(b[1] & 0x1F))
    default:
      return false
    }
  }

  /// The deepest bit depth the configuration record declares (8 when it doesn't say): from the
  /// first SPS of an avcC (the High 10 / 4:2:2 / 4:4:4 profiles carry it), from an hvcC's
  /// bitDepthLumaMinus8 / bitDepthChromaMinus8.
  static func bitDepth(codecId: String, config: Data) -> Int {
    let b = [UInt8](config)
    switch codecId {
    case "V_MPEG4/ISO/AVC":
      // version, profile, compatibility, level, length size, SPS count, then a 16-bit length.
      guard b.count > 8, b[5] & 0x1F > 0 else { return 8 }
      let length = Int(b[6]) << 8 | Int(b[7])
      guard length > 0, b.count >= 8 + length, let info = VideoSequenceInfo.h264(Array(b[8..<(8 + length)])) else {
        return [110, 122, 244].contains(Int(b[1])) ? 10 : 8
      }
      return max(info.bitDepthLuma, info.bitDepthChroma)
    case "V_MPEGH/ISO/HEVC":
      guard b.count > 18 else { return b.count >= 2 && Int(b[1] & 0x1F) == 2 ? 10 : 8 }
      return max(Int(b[17] & 7), Int(b[18] & 7)) + 8
    default:
      return 8
    }
  }
}

// MARK: - Re-encode

/// One compressed source frame in decode order.
struct NativeHlsVideoFrame {
  let data: Data
  let ptsNs: Int64
  let keyframe: Bool
  /// False for a frame decoded only as a reference (the GOP's frames before a split segment).
  let encode: Bool
}

/// One re-encoded frame (no reordering: decode order is presentation order).
struct NativeEncodedFrame {
  let data: Data
  let ptsNs: Int64
  let keyframe: Bool
}

/// Decodes compressed frames (VideoToolbox or a software decoder of the engine), optionally draws
/// a subtitle over each picture, and encodes them again on the hardware encoder.
/// Not thread-safe: the packager encodes one segment at a time.
final class NativeVideoTranscoder {
  enum Target { case hevc, h264 }

  /// Where the pictures to re-encode come from.
  enum Decode {
    /// VideoToolbox, with the source's format description.
    case hardware(CMVideoFormatDescription)
    /// One of the engine's own decoders (made once, reset for every segment).
    case software(() -> NativeVideoDecoder?)
  }

  /// What to draw over the picture shown at a time: an image covering the whole frame in pixels
  /// (Core Image coordinates), or nil for nothing.
  typealias Overlay = (Int64) -> CIImage?

  let target: Target
  private(set) var outputFormat: CMVideoFormatDescription?
  private let decodeSource: Decode
  /// Dolby Vision profile 5 (the length size of the source's NAL units): pictures stay in their
  /// full-range base layer codewords, subtitles go in through DolbyVisionBurn and every frame
  /// keeps its RPU.
  private let dolbyVisionLengthSize: Int?
  private var rpuReader = DolbyVisionRpuReader()
  /// Each frame's RPU NAL units and what they say, by presentation time (guarded by [lock]).
  private var rpus: [Int64: (units: [Data], rpu: DolbyVisionRpu?)] = [:]
  /// The subtitle of the current picture as BGRA (Dolby Vision path).
  private var subtitlePixels: CVPixelBuffer?
  private let width: Int
  private let height: Int
  private let tenBit: Bool
  private let frameNs: Int64
  private var encoder: VTCompressionSession?
  private var softwareDecoder: NativeVideoDecoder?
  /// Converts and composes pictures into the encoder's own buffers (only when needed).
  private lazy var ciContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])

  // Encoder output, collected on VideoToolbox's threads.
  private let lock = NSLock()
  private var encoded: [NativeEncodedFrame] = []
  /// The encoder gets a steadily rising clock (one session serves every segment, in any order);
  /// the real presentation times come back in the same order, as nothing is reordered.
  private var clock: Int64 = 0
  private var pendingTimes: [Int64] = []

  init?(decode: Decode, width: Int, height: Int, target: Target, tenBit: Bool, frameNs: Int64,
        dolbyVisionLengthSize: Int? = nil) {
    decodeSource = decode
    self.dolbyVisionLengthSize = dolbyVisionLengthSize
    self.width = width
    self.height = height
    self.target = target
    self.tenBit = tenBit && target == .hevc
    self.frameNs = max(frameNs, 1_000_000)
    guard makeEncoder(), primeFormat() else { return nil }
  }

  deinit {
    if let encoder {
      VTCompressionSessionInvalidate(encoder)
    }
  }

  /// Whether VideoToolbox decodes [keyframe] of [format] on this device: a real decode, since
  /// creating a session succeeds for profiles the decoder then refuses (H.264 High 10 on iPhone).
  static func hardwareDecodes(_ format: CMVideoFormatDescription, keyframe: Data, ptsNs: Int64) -> Bool {
    var made: VTDecompressionSession?
    guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                       decoderSpecification: nil, imageBufferAttributes: nil,
                                       outputCallback: nil, decompressionSessionOut: &made) == noErr,
          let session = made,
          let sample = NativeSamples.video(keyframe, format: format, ptsNs: ptsNs, durationNs: nil, keyframe: true)
    else { return false }
    defer { VTDecompressionSessionInvalidate(session) }
    var decoded = false
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
      if status == noErr, image != nil { decoded = true }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    return status == noErr && decoded
  }

  private var pixelFormat: OSType {
    if dolbyVisionLengthSize != nil { return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange }
    return tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
  }

  private func makeEncoder() -> Bool {
    var spec: [CFString: Any] = [:]
    #if os(macOS)
    spec[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = true
    #endif
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: pixelFormat,
      kCVPixelBufferWidthKey: width,
      kCVPixelBufferHeightKey: height,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
    ]
    var session: VTCompressionSession?
    let codec = target == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
    guard VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                                     codecType: codec, encoderSpecification: spec as CFDictionary,
                                     imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil,
                                     outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr,
          let session else { return false }
    let fps = 1_000_000_000 / Double(frameNs)
    // About 0.1 bit per pixel per frame for HEVC, a third more for H.264.
    let bits = Double(width * height) * fps * (target == .hevc ? 0.1 : 0.14)
    let profile: CFString = target == .hevc
      ? (tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
      : kVTProfileLevel_H264_High_AutoLevel
    let properties: [CFString: Any] = [
      kVTCompressionPropertyKey_RealTime: false,
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      kVTCompressionPropertyKey_ProfileLevel: profile,
      kVTCompressionPropertyKey_AverageBitRate: Int(min(max(bits, 2_000_000), 60_000_000)),
      kVTCompressionPropertyKey_ExpectedFrameRate: fps,
      kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 10,
    ]
    VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
    // The source's colour and HDR metadata carry over.
    if case let .hardware(source) = decodeSource {
      let carried: [(CFString, CFString)] = [
        (kCMFormatDescriptionExtension_ColorPrimaries, kVTCompressionPropertyKey_ColorPrimaries),
        (kCMFormatDescriptionExtension_TransferFunction, kVTCompressionPropertyKey_TransferFunction),
        (kCMFormatDescriptionExtension_YCbCrMatrix, kVTCompressionPropertyKey_YCbCrMatrix),
        (kCMFormatDescriptionExtension_MasteringDisplayColorVolume, kVTCompressionPropertyKey_MasteringDisplayColorVolume),
        (kCMFormatDescriptionExtension_ContentLightLevelInfo, kVTCompressionPropertyKey_ContentLightLevelInfo),
      ]
      for (from, to) in carried {
        if let value = CMFormatDescriptionGetExtension(source, extensionKey: from) {
          VTSessionSetProperty(session, key: to, value: value)
        }
      }
    }
    VTCompressionSessionPrepareToEncodeFrames(session)
    encoder = session
    return true
  }

  /// Encodes one black frame to learn the session's parameter sets (the init segment's config).
  private func primeFormat() -> Bool {
    guard let pixels = poolBuffer() else { return false }
    Self.fillBlack(pixels, tenBit: tenBit)
    _ = encode(pixels, ptsNs: 0, keyframe: true)
    if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) }
    lock.lock()
    encoded.removeAll()
    pendingTimes.removeAll()
    lock.unlock()
    return outputFormat != nil
  }

  private func poolBuffer() -> CVPixelBuffer? {
    guard let encoder, let pool = VTCompressionSessionGetPixelBufferPool(encoder) else { return nil }
    var pixels: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixels) == kCVReturnSuccess else { return nil }
    return pixels
  }

  private static func fillBlack(_ pixels: CVPixelBuffer, tenBit: Bool) {
    CVPixelBufferLockBaseAddress(pixels, [])
    defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
    for plane in 0..<CVPixelBufferGetPlaneCount(pixels) {
      guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane) else { continue }
      let rows = CVPixelBufferGetHeightOfPlane(pixels, plane)
      let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
      if tenBit {
        // Video-range black: Y 64, Cb/Cr 512, in the top 10 bits of 16.
        let value: UInt16 = plane == 0 ? 64 << 6 : 512 << 6
        for row in 0..<rows {
          let line = (base + row * stride).assumingMemoryBound(to: UInt16.self)
          for i in 0..<(stride / 2) { line[i] = value }
        }
      } else {
        memset(base, plane == 0 ? 16 : 128, rows * stride)
      }
    }
  }

  @discardableResult
  private func encode(_ pixels: CVImageBuffer, ptsNs: Int64, keyframe: Bool) -> Bool {
    guard let encoder else { return false }
    lock.lock()
    let tick = clock
    clock += frameNs
    pendingTimes.append(ptsNs)
    lock.unlock()
    let properties: CFDictionary? = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    let status = VTCompressionSessionEncodeFrame(
      encoder, imageBuffer: pixels, presentationTimeStamp: NativeSamples.time(ns: tick),
      duration: NativeSamples.time(ns: frameNs), frameProperties: properties, infoFlagsOut: nil
    ) { [weak self] status, _, sample in
      self?.collect(status: status, sample: sample)
    }
    return status == noErr
  }

  private func collect(status: OSStatus, sample: CMSampleBuffer?) {
    lock.lock()
    defer { lock.unlock() }
    let pts = pendingTimes.isEmpty ? 0 : pendingTimes.removeFirst()
    guard status == noErr, let sample, let block = CMSampleBufferGetDataBuffer(sample) else { return }
    let rpuUnits = rpus.removeValue(forKey: pts)?.units ?? []
    if outputFormat == nil { outputFormat = CMSampleBufferGetFormatDescription(sample) }
    var length = 0
    var pointer: UnsafeMutablePointer<CChar>?
    guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                      dataPointerOut: &pointer) == noErr else { return }
    var data = Data(count: length)
    if CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: length), let pointer {
      data.withUnsafeMutableBytes { $0.baseAddress!.copyMemory(from: pointer, byteCount: length) }
    } else {
      _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
    }
    // The frame's RPU goes back at the end of its access unit (VideoToolbox writes 4-byte lengths).
    for unit in rpuUnits {
      var length = UInt32(unit.count).bigEndian
      data.append(Data(bytes: &length, count: 4))
      data.append(unit)
    }
    var key = true
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
       let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
      key = !notSync
    }
    encoded.append(NativeEncodedFrame(data: data, ptsNs: pts, keyframe: key))
  }

  /// The picture to encode for [pixels]: as it is when the encoder takes it and nothing is drawn
  /// over it, else converted (and composed with [layer]) into one of the encoder's buffers.
  private func prepared(_ pixels: CVPixelBuffer, layer: CIImage?, ptsNs: Int64) -> CVPixelBuffer? {
    if dolbyVisionLengthSize != nil { return preparedDolbyVision(pixels, layer: layer, ptsNs: ptsNs) }
    let fits = CVPixelBufferGetPixelFormatType(pixels) == pixelFormat
      && CVPixelBufferGetWidth(pixels) == width && CVPixelBufferGetHeight(pixels) == height
    if fits && layer == nil { return pixels }
    guard let out = poolBuffer() else { return nil }
    var image = CIImage(cvPixelBuffer: pixels)
    let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
    if w != width || h != height, w > 0, h > 0 {
      image = image.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / CGFloat(w), y: CGFloat(height) / CGFloat(h)))
    }
    if let layer { image = layer.composited(over: image) }
    // The output keeps the source's colour tags, so Core Image writes it back in the same space.
    CVBufferPropagateAttachments(pixels, out)
    var space: CGColorSpace?
    if let attachments = CVBufferCopyAttachments(pixels, .shouldPropagate) {
      space = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
    }
    ciContext.render(image, to: out, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                     colorSpace: space ?? CGColorSpace(name: CGColorSpace.itur_709))
    return out
  }

  /// A Dolby Vision profile 5 picture: its base layer codewords copied as decoded, the subtitle
  /// written in as the codewords the frame's RPU turns into the subtitle's colours.
  private func preparedDolbyVision(_ pixels: CVPixelBuffer, layer: CIImage?, ptsNs: Int64) -> CVPixelBuffer? {
    guard CVPixelBufferGetPixelFormatType(pixels) == pixelFormat, CVPixelBufferGetWidth(pixels) == width,
          CVPixelBufferGetHeight(pixels) == height else { return nil }
    if layer == nil { return pixels }
    guard let out = poolBuffer() else { return nil }
    CVPixelBufferLockBaseAddress(pixels, .readOnly)
    CVPixelBufferLockBaseAddress(out, [])
    for plane in 0..<CVPixelBufferGetPlaneCount(pixels) {
      guard let from = CVPixelBufferGetBaseAddressOfPlane(pixels, plane), let to = CVPixelBufferGetBaseAddressOfPlane(out, plane) else { continue }
      let a = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane), b = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
      for row in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) { memcpy(to + row * b, from + row * a, min(a, b)) }
    }
    CVPixelBufferUnlockBaseAddress(out, [])
    CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
    CVBufferPropagateAttachments(pixels, out)
    lock.lock()
    let rpu = rpus[ptsNs]?.rpu
    lock.unlock()
    guard let layer, let rpu, let subtitle = subtitleBuffer() else { return out }
    ciContext.render(layer, to: subtitle, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    DolbyVisionBurn.compose(subtitle, into: out, rpu: rpu)
    return out
  }

  /// The BGRA buffer the subtitle is drawn into (Dolby Vision path), made once.
  private func subtitleBuffer() -> CVPixelBuffer? {
    if let subtitlePixels { return subtitlePixels }
    let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
    var made: CVPixelBuffer?
    CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
    subtitlePixels = made
    return made
  }

  /// Re-encodes one segment's frames (decode order, starting at a keyframe; frames marked not to
  /// encode are only decoded), drawing [overlay] over each picture; the output starts with an IDR
  /// picture and comes in presentation order. Nil when decoding fails.
  func transcode(_ frames: [NativeHlsVideoFrame], overlay: Overlay? = nil) -> [NativeEncodedFrame]? {
    guard let encoder, !frames.isEmpty else { return nil }
    lock.lock()
    encoded.removeAll()
    lock.unlock()

    let wanted = Set(frames.filter(\.encode).map(\.ptsNs))
    if let size = dolbyVisionLengthSize {
      // Each frame's RPU, read in decode order (one may reuse an earlier one's mapping).
      lock.lock()
      rpus.removeAll()
      for frame in frames {
        let units = DolbyVisionBurn.rpuUnits(frame.data, lengthSize: size)
        let rpu = units.first.flatMap { rpuReader.read(nal: [UInt8]($0)) }
        if frame.encode { rpus[frame.ptsNs] = (units, rpu) }
      }
      lock.unlock()
    }
    var first = true
    var lastOut = Int64.min
    let feed: (CVImageBuffer, Int64) -> Void = { [weak self] pixels, pts in
      // A late picture (deeper reordering than the window) is dropped, not sent out of order.
      guard let self, wanted.contains(pts), pts > lastOut else { return }
      lastOut = pts
      guard let picture = self.prepared(pixels, layer: overlay?(pts), ptsNs: pts) else { return }
      self.encode(picture, ptsNs: pts, keyframe: first)
      first = false
    }

    switch decodeSource {
    case let .hardware(source):
      let destination: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: pixelFormat,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      ]
      var made: VTDecompressionSession?
      guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: source,
                                         decoderSpecification: nil, imageBufferAttributes: destination as CFDictionary,
                                         outputCallback: nil, decompressionSessionOut: &made) == noErr,
            let decoder = made else { return nil }
      defer { VTDecompressionSessionInvalidate(decoder) }
      // Decoded pictures come in decode order: a small window puts them in presentation order.
      let reorder = NativeReorderWindow()
      for frame in frames {
        guard let sample = NativeSamples.video(frame.data, format: source, ptsNs: frame.ptsNs, durationNs: frameNs,
                                               keyframe: frame.keyframe) else { continue }
        _ = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, pts, _ in
          guard status == noErr, let image else { return }
          reorder.add(image, ptsNs: NativeSamples.ns(pts))
        }
        // Synchronous decode (no asynchronous flag): the picture is in the window now.
        reorder.drain(keeping: 6, into: feed)
      }
      VTDecompressionSessionWaitForAsynchronousFrames(decoder)
      reorder.drain(keeping: 0, into: feed)
    case let .software(make):
      if let decoder = softwareDecoder { decoder.reset() } else { softwareDecoder = make() }
      guard let decoder = softwareDecoder else { return nil }
      // The decoder hands pictures over in presentation order already.
      for frame in frames {
        for picture in decoder.decode(frame.data, ptsNs: frame.ptsNs, dtsNs: nil, keyframe: frame.keyframe) {
          feed(picture.pixels, picture.ptsNs)
        }
      }
      for picture in decoder.flush() { feed(picture.pixels, picture.ptsNs) }
    }
    VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
    lock.lock()
    defer { lock.unlock() }
    pendingTimes.removeAll()
    let out = encoded
    encoded.removeAll()
    return out.isEmpty ? nil : out
  }
}

/// Decoded pictures in presentation order.
private final class NativeReorderWindow {
  private var frames: [(CVImageBuffer, Int64)] = []

  func add(_ image: CVImageBuffer, ptsNs: Int64) { frames.append((image, ptsNs)) }

  func drain(keeping: Int, into body: (CVImageBuffer, Int64) -> Void) {
    frames.sort { $0.1 < $1.1 }
    while frames.count > keeping {
      let (image, pts) = frames.removeFirst()
      body(image, pts)
    }
  }
}
