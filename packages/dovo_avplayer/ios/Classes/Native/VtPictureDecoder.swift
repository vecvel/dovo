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
/// tools, else Dovo's own decoder; a session that fails hands over to Dovo's decoder.
final class Mpeg4VisualDecoder: NativeVideoDecoder {
  private var hardware: VtPictureDecoder?
  private let software: Mpeg4VideoDecoder
  private let durationNs: Int64?
  private(set) var width: Int
  private(set) var height: Int

  init(track: MediaTrack) {
    durationNs = track.defaultDurationNs
    width = track.width
    height = track.height
    software = Mpeg4VideoDecoder(syntax: .mpeg4, config: track.codecPrivate, defaultDurationNs: track.defaultDurationNs,
                                fourCC: track.fourCC)
    guard let config = track.codecPrivate, let vol = Self.layer(config), vol.isSimpleProfile,
          VTIsHardwareDecodeSupported(kCMVideoCodecType_MPEG4Video),
          let format = VtPictureDecoder.format(kCMVideoCodecType_MPEG4Video, width: vol.width, height: vol.height,
                                               atoms: ["esds": Self.esds(config)]) else { return }
    hardware = VtPictureDecoder(format: format)
    width = vol.width
    height = vol.height
  }

  /// The video object layer of a decoder configuration.
  static func layer(_ config: Data) -> M4vVol? {
    let buffer = M4vPacketBuffer()
    buffer.load(config)
    var verid = 1
    for at in buffer.startCodes() where at < buffer.count {
      var r = M4vBitReader(buffer, from: at + 1)
      switch buffer.bytes[at] {
      case 0xB5 where r.flag(): verid = r.read(4)
      case 0x20...0x2F: return M4vVol.parse(&r, visualVerid: verid)
      default: break
      }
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
    let pictures = software.decode(packet, ptsNs: ptsNs, dtsNs: dtsNs, keyframe: keyframe)
    if software.width > 0 {
      width = software.width
      height = software.height
    }
    return pictures
  }

  func flush() -> [NativePicture] { hardware == nil ? software.flush() : [] }

  func reset() { software.reset() }
}
