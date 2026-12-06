// OWNER: NAT-06
//
// Interlaced H.264 and MPEG-2 on the hardware decoder, shown through the software picture path
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5): the display layer shows hardware-decoded interlaced
// video woven, so these tracks are decoded with a VTDecompressionSession instead and their pictures
// go through NativeVideoPipeline, which deinterlaces them on the GPU like the software decoders'
// pictures. Progressive tracks stay on the layer's own decoding path.
//
// - Interlace: the track's FlagInterlaced / FieldOrder where the muxer set them, else the
//   bitstream (H.264: frame_mbs_only_flag of the first SPS; MPEG-2: progressive_sequence of the
//   sequence extension). Each picture takes its field order from the decoder's attachments when it
//   has them (a progressive frame of an interlaced stream passes through), else the track's.
// - Order: the decoder hands frames over in decode order; a reorder buffer as deep as the stream
//   can reorder (H.264: the SPS's max_num_reorder_frames, else the DPB size of its level; MPEG-2:
//   two) puts them in presentation order, and the gap to the next picture is each one's duration.
// - Skipping: pictures nothing refers to (H.264 nal_ref_idc 0, MPEG-2 B pictures) are not decoded
//   when they won't be shown (before a seek target, or while late).
// - The session is made again when the media services drop it (e.g. after the background).

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

final class NativeHardwareVideoDecoder: NativeVideoDecoderSkipping {
  private enum Codec { case h264(lengthSize: Int), mpeg2, other }

  private let format: CMVideoFormatDescription
  private let codec: Codec
  private let keyframePrefix: Data?
  private let fieldOrder: NativeFieldOrder
  private let reorderDepth: Int
  private let pixelFormat: OSType
  private var session: VTDecompressionSession?
  private var needKeyframe = true
  private var lastOutNs = Int64.min

  /// Decoded pictures waiting for their turn, in presentation order (filled by the output handler,
  /// which may run on a decoder thread).
  private let lock = NSLock()
  private var held: [NativePicture] = []

  let width: Int
  let height: Int

  /// A decoder for [track] when it is interlaced H.264 or MPEG-2 the hardware decodes ([format] is
  /// its hardware format), else nil (the layer decodes it).
  static func forInterlaced(_ track: MkvTrack, format: CMVideoFormatDescription) -> NativeHardwareVideoDecoder? {
    let subtype = CMFormatDescriptionGetMediaSubType(format)
    let codec: Codec
    var sps: H264Sps?
    switch subtype {
    case kCMVideoCodecType_H264:
      guard let config = track.codecPrivate, let parsed = H264Sps(avcC: config) else { return nil }
      sps = parsed
      codec = .h264(lengthSize: parsed.lengthSize)
    case kCMVideoCodecType_MPEG2Video:
      codec = .mpeg2
    default:
      return nil
    }
    var order: NativeFieldOrder?
    switch track.interlaced {
    case 2: return nil
    case 1: order = [6, 9].contains(track.fieldOrder) ? .bottomFirst : .topFirst
    default:
      if track.fieldOrder == 0 { return nil }
      if [1, 14].contains(track.fieldOrder) { order = .topFirst }
      if [6, 9].contains(track.fieldOrder) { order = .bottomFirst }
    }
    if order == nil {
      // Nothing from the container: the bitstream says.
      let interlaced = sps.map { !$0.frameMbsOnly } ?? mpeg2Interlaced(track.codecPrivate)
      guard interlaced else { return nil }
      order = .topFirst
    }
    guard let order else { return nil }
    return NativeHardwareVideoDecoder(track: track, format: format, codec: codec, fieldOrder: order,
                                      reorderDepth: sps?.reorderDepth ?? 2, tenBit: (sps?.bitDepth ?? 8) > 8)
  }

  /// A decoder that hands every picture of [track] to the picture pipeline (the single video path:
  /// adjustments, deinterlacing and everything else apply to every file the same way). Any codec
  /// VideoToolbox decodes in hardware with [format] (H.264, HEVC, AV1, VP9, MPEG-2, ProRes), except
  /// Dolby Vision, which the display layer reshapes itself until its decoded pictures are verified
  /// to carry the reshaped colours (docs/v1.2/player/ENGINE_TODO.md). Interlaced streams take
  /// [forInterlaced] first.
  static func forPipeline(_ track: MkvTrack, format: CMVideoFormatDescription) -> NativeHardwareVideoDecoder? {
    let subtype = CMFormatDescriptionGetMediaSubType(format)
    guard subtype != kCMVideoCodecType_DolbyVisionHEVC, track.dolbyVision == nil else { return nil }
    let codec: Codec
    var reorder = 4
    switch subtype {
    case kCMVideoCodecType_H264:
      guard let config = track.codecPrivate, let sps = H264Sps(avcC: config) else { return nil }
      codec = .h264(lengthSize: sps.lengthSize)
      reorder = sps.reorderDepth
    case kCMVideoCodecType_MPEG2Video, kCMVideoCodecType_MPEG1Video:
      codec = .mpeg2
      reorder = 2
    case kCMVideoCodecType_HEVC:
      codec = .other
    default:
      // AV1, VP9, ProRes and the rest come out of the decoder in display order.
      codec = .other
      reorder = 1
    }
    return NativeHardwareVideoDecoder(track: track, format: format, codec: codec, fieldOrder: .progressive,
                                      reorderDepth: reorder, tenBit: highBitDepth(track, subtype: subtype))
  }

  /// Whether [track] carries more than 8 bits per sample: the codec configuration says (hvcC, av1C,
  /// vpcC), else an HDR transfer implies it.
  private static func highBitDepth(_ track: MkvTrack, subtype: CMVideoCodecType) -> Bool {
    if let depth = track.bitDepth { return depth > 8 }
    if let c = track.codecPrivate.map([UInt8].init) {
      switch subtype {
      case kCMVideoCodecType_HEVC where c.count > 17: return c[17] & 0x07 > 0 // bitDepthLumaMinus8
      case 0x6176_3031 where c.count > 2: return c[2] & 0x40 != 0 // av1C high_bitdepth
      case kCMVideoCodecType_VP9 where c.count > 5: return c[5] >> 4 > 8 // vpcC bitDepth
      default: break
      }
    }
    return [16, 18].contains(track.colour.transfer ?? 0)
  }

  private init?(track: MkvTrack, format: CMVideoFormatDescription, codec: Codec, fieldOrder: NativeFieldOrder,
                reorderDepth: Int, tenBit: Bool) {
    self.format = format
    self.codec = codec
    self.fieldOrder = fieldOrder
    self.reorderDepth = max(1, min(reorderDepth, 16))
    pixelFormat = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    keyframePrefix = NativeFormats.mpegSequenceHeader(track)
    let dimensions = CMVideoFormatDescriptionGetDimensions(format)
    width = Int(dimensions.width)
    height = Int(dimensions.height)
    guard makeSession() else { return nil }
  }

  deinit {
    if let session { VTDecompressionSessionInvalidate(session) }
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    decode(packet, ptsNs: ptsNs, dtsNs: dtsNs, keyframe: keyframe, skipDisposable: false)
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool, skipDisposable: Bool) -> [NativePicture] {
    if needKeyframe {
      guard keyframe else { return [] }
      needKeyframe = false
    }
    if skipDisposable, !keyframe, disposable(packet) { return [] }
    if session == nil, !makeSession() { return [] }
    guard let session else { return [] }
    var data = packet
    if keyframe, let header = keyframePrefix { data = NativeFormats.withMpegSequenceHeader(data, header: header) }
    guard let sample = NativeSamples.video(data, format: format, ptsNs: ptsNs, durationNs: nil, keyframe: keyframe) else {
      return []
    }
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
      [weak self] status, _, image, pts, _ in
      if status != noErr || image == nil { NativeTrace.log("hardware decode status=\(status) image=\(image != nil)") }
      guard status == noErr, let image, let self else { return }
      self.take(image, ptsNs: NativeSamples.ns(pts))
    }
    if status == kVTInvalidSessionErr {
      // The media services dropped the session: a new one from the next keyframe.
      VTDecompressionSessionInvalidate(session)
      self.session = nil
      needKeyframe = true
      return []
    }
    return release(keeping: reorderDepth)
  }

  func flush() -> [NativePicture] {
    if let session {
      VTDecompressionSessionFinishDelayedFrames(session)
      VTDecompressionSessionWaitForAsynchronousFrames(session)
    }
    return release(keeping: 0)
  }

  func reset() {
    if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
    lock.lock()
    held.removeAll()
    lock.unlock()
    needKeyframe = true
    lastOutNs = .min
  }

  // MARK: - Private

  private func makeSession() -> Bool {
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: pixelFormat,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    var made: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                              decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                                              outputCallback: nil, decompressionSessionOut: &made)
    NativeTrace.log("hardware session \(width)x\(height) out=\(NativeTrace.fourCC(pixelFormat)) status=\(status)")
    guard status == noErr, let made else { return false }
    session = made
    return true
  }

  /// Keeps a decoded picture in presentation order, with its own field order where the decoder
  /// attached one.
  private func take(_ image: CVImageBuffer, ptsNs: Int64) {
    var picture = NativePicture(pixels: image, ptsNs: ptsNs, durationNs: nil)
    picture.fieldOrder = fieldOrder
    if let count = CVBufferCopyAttachment(image, kCVImageBufferFieldCountKey, nil) as? Int {
      if count == 1 {
        picture.fieldOrder = .progressive
      } else if let detail = CVBufferCopyAttachment(image, kCVImageBufferFieldDetailKey, nil) as? String {
        switch detail as CFString {
        case kCVImageBufferFieldDetailTemporalTopFirst, kCVImageBufferFieldDetailSpatialFirstLineEarly:
          picture.fieldOrder = .topFirst
        case kCVImageBufferFieldDetailTemporalBottomFirst, kCVImageBufferFieldDetailSpatialFirstLineLate:
          picture.fieldOrder = .bottomFirst
        default:
          break
        }
      }
    }
    lock.lock()
    let index = held.lastIndex(where: { $0.ptsNs <= ptsNs }).map { $0 + 1 } ?? 0
    held.insert(picture, at: index)
    lock.unlock()
  }

  /// The pictures beyond the newest [keeping], earliest first, each lasting until the next one.
  private func release(keeping: Int) -> [NativePicture] {
    lock.lock()
    defer { lock.unlock() }
    guard held.count > keeping else { return [] }
    var out: [NativePicture] = []
    let count = held.count - keeping
    for i in 0..<count {
      var picture = held[i]
      // One that arrived after a later picture already left can't be shown in order.
      guard picture.ptsNs > lastOutNs else { continue }
      if i + 1 < held.count {
        let gap = held[i + 1].ptsNs - picture.ptsNs
        if gap > 0, gap < 1_000_000_000 {
          picture = NativePicture(pixels: picture.pixels, ptsNs: picture.ptsNs, durationNs: gap,
                                  fieldOrder: picture.fieldOrder, repeatFirstField: picture.repeatFirstField)
        }
      }
      lastOutNs = picture.ptsNs
      out.append(picture)
    }
    held.removeFirst(count)
    return out
  }

  /// Whether no other picture refers to [packet]'s picture.
  private func disposable(_ packet: Data) -> Bool {
    packet.withUnsafeBytes { raw -> Bool in
      let b = raw.bindMemory(to: UInt8.self)
      switch codec {
      case .h264(let lengthSize):
        // Every coded slice with nal_ref_idc 0.
        var i = 0
        var sawSlice = false
        while i + lengthSize < b.count {
          var size = 0
          for k in 0..<lengthSize { size = size << 8 | Int(b[i + k]) }
          let header = b[i + lengthSize]
          let type = header & 0x1F
          if type == 1 || type == 5 {
            if header & 0x60 != 0 { return false }
            sawSlice = true
          }
          i += lengthSize + size
        }
        return sawSlice
      case .other:
        return false
      case .mpeg2:
        // picture_coding_type 3 in the first picture header.
        var i = 0
        while i + 5 < b.count {
          if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1, b[i + 3] == 0 { return (b[i + 5] >> 3) & 7 == 3 }
          i += 1
        }
        return false
      }
    }
  }

  /// Whether an MPEG-2 CodecPrivate's sequence extension says progressive_sequence 0.
  private static func mpeg2Interlaced(_ config: Data?) -> Bool {
    guard let config else { return false }
    let b = [UInt8](config)
    var i = 0
    while i + 5 < b.count {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1, b[i + 3] == 0xB5, b[i + 4] >> 4 == 1 {
        return b[i + 5] & 0x08 == 0
      }
      i += 1
    }
    return false
  }
}

/// VideoToolbox pictures of any hardware format for a snapshot (BGRA, in whatever order they come:
/// the caller picks by time). MPEG-1 / MPEG-2 keyframes get the sequence header put in front.
final class NativeSnapshotVtDecoder: NativeVideoDecoder {
  let width: Int
  let height: Int
  private let format: CMVideoFormatDescription
  private let keyframePrefix: Data?
  private let session: VTDecompressionSession
  private let lock = NSLock()
  private var out: [NativePicture] = []

  init?(format: CMVideoFormatDescription, keyframePrefix: Data?) {
    let dims = CMVideoFormatDescriptionGetDimensions(format)
    width = Int(dims.width)
    height = Int(dims.height)
    self.format = format
    self.keyframePrefix = keyframePrefix
    var made: VTDecompressionSession?
    let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
    guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                       decoderSpecification: nil, imageBufferAttributes: attributes,
                                       outputCallback: nil, decompressionSessionOut: &made) == noErr,
          let made else { return nil }
    session = made
  }

  deinit { VTDecompressionSessionInvalidate(session) }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    var data = packet
    if keyframe, let header = keyframePrefix { data = NativeFormats.withMpegSequenceHeader(data, header: header) }
    guard let sample = NativeSamples.video(data, format: format, ptsNs: ptsNs, durationNs: nil, keyframe: keyframe) else {
      return []
    }
    VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] status, _, image, pts, _ in
      guard status == noErr, let image, let self else { return }
      self.lock.lock()
      self.out.append(NativePicture(pixels: image, ptsNs: NativeSamples.ns(pts), durationNs: nil))
      self.lock.unlock()
    }
    return take()
  }

  func flush() -> [NativePicture] {
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    return take()
  }

  func reset() {}

  private func take() -> [NativePicture] {
    lock.lock()
    defer { lock.unlock() }
    let pictures = out
    out.removeAll()
    return pictures
  }
}

/// What the player needs from an H.264 sequence parameter set (ISO/IEC 14496-10 7.3.2.1.1, E.1.1).
struct H264Sps {
  /// NAL unit length field size of the avcC.
  var lengthSize = 4
  var frameMbsOnly = true
  var bitDepth = 8
  /// How many frames a picture can wait for in presentation order.
  var reorderDepth = 16

  /// The first SPS of an avcC record.
  init?(avcC: Data) {
    let c = [UInt8](avcC)
    guard c.count > 8, c[0] == 1, c[5] & 0x1F > 0 else { return nil }
    lengthSize = Int(c[4] & 3) + 1
    let size = Int(c[6]) << 8 | Int(c[7])
    guard size > 1, 8 + size <= c.count else { return nil }
    // The RBSP: the NAL header dropped, emulation prevention bytes removed.
    var rbsp: [UInt8] = []
    rbsp.reserveCapacity(size)
    var zeros = 0
    for byte in c[9..<(8 + size)] {
      if zeros >= 2, byte == 3 {
        zeros = 0
        continue
      }
      zeros = byte == 0 ? zeros + 1 : 0
      rbsp.append(byte)
    }
    guard parse(rbsp) else { return nil }
  }

  private mutating func parse(_ rbsp: [UInt8]) -> Bool {
    var r = Reader(rbsp)
    let profile = r.bits(8)
    r.skip(8)
    let level = r.bits(8)
    _ = r.ue()
    var chromaFormat = 1
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
      chromaFormat = r.ue()
      if chromaFormat == 3 { r.skip(1) }
      bitDepth = 8 + r.ue()
      _ = r.ue()
      r.skip(1)
      if r.flag() {
        for i in 0..<(chromaFormat != 3 ? 8 : 12) where r.flag() {
          var last = 8, next = 8
          for _ in 0..<(i < 6 ? 16 : 64) {
            if next != 0 { next = (last + r.se() + 256) % 256 }
            if next != 0 { last = next }
          }
        }
      }
    }
    _ = r.ue() // log2_max_frame_num_minus4
    let pocType = r.ue()
    if pocType == 0 {
      _ = r.ue()
    } else if pocType == 1 {
      r.skip(1)
      _ = r.se()
      _ = r.se()
      let cycle = r.ue()
      guard cycle < 256 else { return false }
      for _ in 0..<cycle { _ = r.se() }
    }
    _ = r.ue() // max_num_ref_frames
    r.skip(1)
    let widthMbs = r.ue() + 1
    let heightUnits = r.ue() + 1
    frameMbsOnly = r.flag()
    guard !r.overrun else { return false }
    let frameMbs = widthMbs * heightUnits * (frameMbsOnly ? 1 : 2)
    // Without VUI bitstream restrictions, the DPB size of the level bounds the reordering.
    if let maxDpbMbs = Self.maxDpbMbs[level], frameMbs > 0 { reorderDepth = min(16, max(1, maxDpbMbs / frameMbs)) }
    if [66].contains(profile) { reorderDepth = 1 }
    if !frameMbsOnly { r.skip(1) }
    r.skip(1)
    if r.flag() { for _ in 0..<4 { _ = r.ue() } }
    guard r.flag() else { return true }
    // VUI (E.1.1) up to bitstream_restriction.
    if r.flag(), r.bits(8) == 255 { r.skip(32) }
    if r.flag() { r.skip(1) }
    if r.flag() {
      r.skip(4)
      if r.flag() { r.skip(24) }
    }
    if r.flag() {
      _ = r.ue()
      _ = r.ue()
    }
    if r.flag() { r.skip(65) }
    let nalHrd = r.flag()
    if nalHrd { Self.skipHrd(&r) }
    let vclHrd = r.flag()
    if vclHrd { Self.skipHrd(&r) }
    if nalHrd || vclHrd { r.skip(1) }
    r.skip(1)
    if r.flag() {
      r.skip(1)
      for _ in 0..<4 { _ = r.ue() }
      let reorder = r.ue()
      _ = r.ue()
      if !r.overrun { reorderDepth = min(16, max(1, reorder)) }
    }
    return true
  }

  private static func skipHrd(_ r: inout Reader) {
    let count = r.ue() + 1
    r.skip(8)
    for _ in 0..<min(count, 32) {
      _ = r.ue()
      _ = r.ue()
      r.skip(1)
    }
    r.skip(20)
  }

  /// MaxDpbMbs by level_idc (Table A-1; 9 is level 1b).
  private static let maxDpbMbs: [Int: Int] = [
    9: 396, 10: 396, 11: 900, 12: 2376, 13: 2376, 20: 2376, 21: 4752, 22: 8100, 30: 8100, 31: 18000,
    32: 20480, 40: 32768, 41: 32768, 42: 34816, 50: 110_400, 51: 184_320, 52: 184_320, 60: 696_320,
    61: 696_320, 62: 696_320,
  ]

  /// MSB-first bits with Exp-Golomb codes; reads past the end give zeros.
  private struct Reader {
    let bytes: [UInt8]
    var pos = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var overrun: Bool { pos > bytes.count * 8 }

    mutating func bit() -> Int {
      let byte = pos >> 3
      defer { pos += 1 }
      guard byte < bytes.count else { return 0 }
      return Int(bytes[byte] >> (7 - UInt8(pos & 7))) & 1
    }

    mutating func bits(_ n: Int) -> Int {
      var v = 0
      for _ in 0..<n { v = v << 1 | bit() }
      return v
    }

    mutating func flag() -> Bool { bit() == 1 }

    mutating func skip(_ n: Int) { pos += n }

    mutating func ue() -> Int {
      var zeros = 0
      while bit() == 0 {
        zeros += 1
        if zeros > 31 { return 0 }
      }
      return (1 << zeros) - 1 + bits(zeros)
    }

    mutating func se() -> Int {
      let k = ue()
      return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
    }
  }
}
