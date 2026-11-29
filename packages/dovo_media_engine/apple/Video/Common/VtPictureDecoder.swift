// OWNER: NAT-08
//
// A synchronous VideoToolbox decode session for the software video path
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5): compressed frames in, 4:2:0 bi-planar IOSurface
// pixel buffers out. Motion JPEG and Simple-profile MPEG-4 Part 2 use it where the system decodes
// them, so the frames still reach the display layer as pictures like every software decoder's.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

final class VtPictureDecoder {
  let format: CMVideoFormatDescription
  private var session: VTDecompressionSession?

  init?(format: CMVideoFormatDescription) {
    self.format = format
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    var made: VTDecompressionSession?
    guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                       decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                                       outputCallback: nil, decompressionSessionOut: &made) == noErr,
          let made else { return nil }
    session = made
  }

  deinit {
    if let session { VTDecompressionSessionInvalidate(session) }
  }

  /// A format description of [codec] at [width] × [height] with optional sample description
  /// extension atoms (an `esds` for MPEG-4 Visual).
  static func format(_ codec: CMVideoCodecType, width: Int, height: Int, atoms: [String: Data] = [:]) -> CMVideoFormatDescription? {
    var extensions: [CFString: Any] = [:]
    if !atoms.isEmpty { extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms }
    var description: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codec, width: Int32(clamping: width),
                                         height: Int32(clamping: height), extensions: extensions.isEmpty ? nil : extensions as CFDictionary,
                                         formatDescriptionOut: &description) == noErr else { return nil }
    return description
  }

  /// The picture of one frame, or nil when the session refuses it.
  func decode(_ data: Data, ptsNs: Int64) -> CVPixelBuffer? {
    guard let session, let sample = NativeSamples.video(data, format: format, ptsNs: ptsNs, durationNs: nil,
                                                        keyframe: true) else { return nil }
    final class Box { var pixels: CVPixelBuffer? }
    let box = Box()
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
      status, _, image, _, _ in
      if status == noErr { box.pixels = image }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    return status == noErr ? box.pixels : nil
  }
}

/// MPEG-4 Part 2 through VideoToolbox where the device decodes the stream's (Simple profile)
/// tools, else Dovo's Rust core decoder; a session that fails hands over to the core decoder.
final class Mpeg4VisualDecoder: NativeVideoDecoder {
  struct VolHeader {
    var width = 0
    var height = 0
    var parWidth = 1
    var parHeight = 1
    var isSimpleProfile = false
  }

  private var hardware: VtPictureDecoder?
  private let software: CoreVideoDecoder?
  private let durationNs: Int64?
  private(set) var width: Int
  private(set) var height: Int

  init(track: MediaTrack) {
    durationNs = track.defaultDurationNs
    width = track.width
    height = track.height
    software = CoreVideoDecoder(track: track)
    guard let config = track.codecPrivate, let vol = Self.layer(config), vol.isSimpleProfile,
          VTIsHardwareDecodeSupported(kCMVideoCodecType_MPEG4Video),
          let format = VtPictureDecoder.format(kCMVideoCodecType_MPEG4Video, width: vol.width, height: vol.height,
                                               atoms: ["esds": Self.esds(config)]) else { return }
    hardware = VtPictureDecoder(format: format)
    width = vol.width
    height = vol.height
  }

  /// Minimal video_object_layer() parser for width, height, PAR, and Simple Profile check.
  static func layer(_ config: Data) -> VolHeader? {
    let bytes = [UInt8](config)
    var i = 0
    while i + 3 < bytes.count {
      guard bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 else { i += 1; continue }
      let code = bytes[i + 3]
      i += 4
      guard (0x20...0x2F).contains(code) else { continue }
      var bitPos = i * 8
      func read(_ n: Int) -> Int {
        var v = 0
        for _ in 0..<n {
          let b = bitPos >> 3
          let bit = b < bytes.count ? Int((bytes[b] >> (7 - (bitPos & 7))) & 1) : 0
          v = (v << 1) | bit
          bitPos += 1
        }
        return v
      }
      _ = read(1) // random_accessible_vol
      let objectType = read(8)
      var verid = 1
      if read(1) != 0 { verid = read(4); _ = read(3) }
      var parW = 1, parH = 1
      switch read(4) {
      case 2: (parW, parH) = (12, 11)
      case 3: (parW, parH) = (10, 11)
      case 4: (parW, parH) = (16, 11)
      case 5: (parW, parH) = (40, 33)
      case 15: parW = max(read(8), 1); parH = max(read(8), 1)
      default: break
      }
      var lowDelay = false
      if read(1) != 0 {
        _ = read(2)
        lowDelay = read(1) != 0
        if read(1) != 0 { _ = read(15 + 1 + 15 + 1 + 15 + 1 + 3 + 11 + 1 + 15 + 1) }
      }
      let shape = read(2)
      if shape == 3, verid != 1 { _ = read(4) }
      _ = read(1)
      let timeRes = read(16)
      _ = read(1)
      var bits = 1
      while (1 << bits) < timeRes { bits += 1 }
      if read(1) != 0 { _ = read(bits) }
      if shape == 2 { return nil }
      var w = 0, h = 0
      if shape == 0 {
        _ = read(1); w = read(13); _ = read(1); h = read(13); _ = read(1)
      }
      let interlaced = read(1) != 0
      _ = read(1)
      let sprite = read(verid == 1 ? 1 : 2)
      if sprite != 0 {
        if sprite != 2 { _ = read(13 + 1 + 13 + 1 + 13 + 1 + 13 + 1) }
        _ = read(6 + 2 + 1)
        if sprite != 2 { _ = read(1) }
      }
      if verid != 1, shape != 0 { _ = read(1) }
      if read(1) != 0 { _ = read(8) }
      if shape == 3 { _ = read(3) }
      let mpegQuant = read(1) != 0
      if mpegQuant {
        func skipMatrix() { for _ in 0..<64 { if read(8) == 0 { break } } }
        if read(1) != 0 { skipMatrix() }
        if read(1) != 0 { skipMatrix() }
        if shape == 3 { return nil }
      }
      let quarterSample = verid != 1 ? read(1) != 0 : false
      let noComplexity = read(1) != 0
      let simple = objectType == 1 && !interlaced && sprite == 0 && !mpegQuant && !quarterSample && lowDelay && noComplexity
      guard bitPos <= bytes.count * 8 else { return nil }
      return VolHeader(width: w, height: h, parWidth: parW, parHeight: parH, isSimpleProfile: simple)
    }
    return nil
  }

  /// An ES descriptor for MPEG-4 Visual (object type 0x20) carrying [config].
  static func esds(_ config: Data) -> Data {
    var out = Data([0, 0, 0, 0]) // version and flags
    func descriptor(_ tag: UInt8, _ size: Int) {
      out.append(tag)
      for shift in stride(from: 21, through: 7, by: -7) { out.append(UInt8((size >> shift) & 0x7F) | 0x80) }
      out.append(UInt8(size & 0x7F))
    }
    descriptor(0x03, 3 + 5 + 13 + 5 + config.count + 5 + 1)
    out.append(contentsOf: [0, 1, 0]) // ES_ID, flags
    descriptor(0x04, 13 + 5 + config.count)
    out.append(contentsOf: [0x20, 0x11]) // MPEG-4 Visual, visual stream
    out.append(contentsOf: [UInt8](repeating: 0, count: 11))
    descriptor(0x05, config.count)
    out.append(config)
    descriptor(0x06, 1)
    out.append(0x02)
    return out
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    if let hardware {
      if let pixels = hardware.decode(packet, ptsNs: ptsNs) {
        return [NativePicture(pixels: pixels, ptsNs: ptsNs, durationNs: durationNs)]
      }
      self.hardware = nil
    }
    guard let software else { return [] }
    let pictures = software.decode(packet, ptsNs: ptsNs, dtsNs: dtsNs, keyframe: keyframe)
    if software.width > 0 {
      width = software.width
      height = software.height
    }
    return pictures
  }

  func flush() -> [NativePicture] { hardware == nil ? (software?.flush() ?? []) : [] }

  func reset() { software?.reset() }
}
