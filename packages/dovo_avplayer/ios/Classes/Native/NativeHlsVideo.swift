// OWNER: NAT-05
//
// The video stream of the HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md step 4):
//
// - Pass-through: H.264 and HEVC frames go to the TV as they are, in an `avc1` / `hvc1` sample entry
//   with the track's colour (`colr`, `mdcv`, `clli`), pixel aspect and Dolby Vision record
//   (profile 5 as `dvh1`, profiles 8.x as `hvc1` with `dvvC` and a supplemental codec in the
//   playlist; profile 7's enhancement layer can't go over HLS, so its HEVC base layer plays).
// - Transcode: what a TV can't decode (H.264 at 10 bits or 4:2:2 / 4:4:4, HEVC range extensions,
//   and every codec the engine decodes later) is decoded by VideoToolbox and re-encoded on the
//   hardware encoder to HEVC (10-bit sources) or H.264. Each segment is encoded on its own,
//   starting with an IDR picture, so any segment can be made in any order; one compression
//   session serves the whole cast, so the parameter sets in the init segment hold for every
//   segment.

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
  /// The re-encoder when the TV can't take the source as it is.
  let transcoder: NativeVideoTranscoder?

  private var entry: SampleEntry

  private struct SampleEntry {
    var fourcc: String
    var configAtom: String
    var config: Data
    var dolbyVision: (type: String, record: Data)?
  }

  init?(plan: NativeMkvProbe.Plan) {
    let t = plan.video
    track = t
    width = t.width
    height = t.height
    displaySize = NativeFormats.displaySize(t)
    frameNs = t.defaultDurationNs ?? 41_708_333
    guard let (codec, atom) = NativeFormats.videoCodecs[t.codecId], let config = t.codecPrivate else { return nil }
    if NativeHlsVideoPolicy.receiverDecodes(codecId: t.codecId, config: config) {
      transcoder = nil
      var fourcc = codec == kCMVideoCodecType_H264 ? "avc1" : "hvc1"
      var dv: (type: String, record: Data)?
      if codec == kCMVideoCodecType_HEVC, let record = t.dolbyVision, let info = DolbyVisionInfo(record.record) {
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
      let tenBit = (t.bitDepth ?? 8) > 8 || NativeHlsVideoPolicy.isHighBitDepth(codecId: t.codecId, config: config)
      guard let source = plan.videoFormat,
            let made = NativeVideoTranscoder(source: source, width: t.width, height: t.height,
                                             target: tenBit ? .hevc : .h264, tenBit: tenBit, frameNs: frameNs),
            let format = made.outputFormat,
            let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
      else { return nil }
      let target = made.target
      let atomName = target == .hevc ? "hvcC" : "avcC"
      guard let out = atoms[atomName] as? Data else { return nil }
      transcoder = made
      entry = SampleEntry(fourcc: target == .hevc ? "hvc1" : "avc1", configAtom: atomName, config: out, dolbyVision: nil)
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

/// What an AirPlay receiver decodes as it is.
enum NativeHlsVideoPolicy {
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

  /// A 10-bit (or deeper) source, so the re-encode keeps 10 bits on HEVC Main 10.
  static func isHighBitDepth(codecId: String, config: Data) -> Bool {
    let b = [UInt8](config)
    switch codecId {
    case "V_MPEG4/ISO/AVC": return b.count >= 2 && [110, 122, 244].contains(Int(b[1]))
    case "V_MPEGH/ISO/HEVC": return b.count >= 2 && Int(b[1] & 0x1F) != 1
    default: return false
    }
  }
}

// MARK: - Hardware re-encode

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

/// Decodes compressed frames with VideoToolbox and encodes them again on the hardware encoder.
/// Not thread-safe: the packager encodes one segment at a time.
final class NativeVideoTranscoder {
  enum Target { case hevc, h264 }

  let target: Target
  private(set) var outputFormat: CMVideoFormatDescription?
  private let source: CMVideoFormatDescription
  private let width: Int
  private let height: Int
  private let tenBit: Bool
  private let frameNs: Int64
  private var encoder: VTCompressionSession?

  // Encoder output, collected on VideoToolbox's threads.
  private let lock = NSLock()
  private var encoded: [NativeEncodedFrame] = []
  /// The encoder gets a steadily rising clock (one session serves every segment, in any order);
  /// the real presentation times come back in the same order, as nothing is reordered.
  private var clock: Int64 = 0
  private var pendingTimes: [Int64] = []

  init?(source: CMVideoFormatDescription, width: Int, height: Int, target: Target, tenBit: Bool, frameNs: Int64) {
    self.source = source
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

  private var pixelFormat: OSType {
    tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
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
    VTCompressionSessionPrepareToEncodeFrames(session)
    encoder = session
    return true
  }

  /// Encodes one black frame to learn the session's parameter sets (the init segment's config).
  private func primeFormat() -> Bool {
    guard let encoder, let pool = VTCompressionSessionGetPixelBufferPool(encoder) else { return false }
    var pixels: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixels) == kCVReturnSuccess, let pixels else { return false }
    Self.fillBlack(pixels, tenBit: tenBit)
    _ = encode(pixels, ptsNs: 0, keyframe: true)
    VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
    lock.lock()
    encoded.removeAll()
    lock.unlock()
    return outputFormat != nil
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
    var key = true
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
       let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
      key = !notSync
    }
    encoded.append(NativeEncodedFrame(data: data, ptsNs: pts, keyframe: key))
  }

  /// Re-encodes one segment's frames (decode order, starting at a keyframe; frames marked not to
  /// encode are only decoded); the output starts with an IDR picture and comes in presentation
  /// order. Nil when decoding fails.
  func transcode(_ frames: [NativeHlsVideoFrame]) -> [NativeEncodedFrame]? {
    guard let encoder, !frames.isEmpty else { return nil }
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
    lock.lock()
    encoded.removeAll()
    lock.unlock()

    // Decoded pictures come in decode order: a small window puts them in presentation order.
    let reorder = NativeReorderWindow()
    let wanted = Set(frames.filter(\.encode).map(\.ptsNs))
    var first = true
    let feed: (CVImageBuffer, Int64) -> Void = { [weak self] pixels, pts in
      guard let self, wanted.contains(pts) else { return }
      self.encode(pixels, ptsNs: pts, keyframe: first)
      first = false
    }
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
  private var lastOut = Int64.min

  func add(_ image: CVImageBuffer, ptsNs: Int64) { frames.append((image, ptsNs)) }

  func drain(keeping: Int, into body: (CVImageBuffer, Int64) -> Void) {
    frames.sort { $0.1 < $1.1 }
    while frames.count > keeping {
      let (image, pts) = frames.removeFirst()
      // A late picture (deeper reordering than the window) is dropped, not sent out of order.
      guard pts > lastOut else { continue }
      lastOut = pts
      body(image, pts)
    }
  }
}
