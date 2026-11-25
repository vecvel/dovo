// OWNER: NAT-06
//
// Output pictures of the software video decoders (docs/v1.2/player/NATIVE_ENGINE.md, step 5):
// IOSurface-backed bi-planar pixel buffers (video range, 8-bit or 10-bit, 4:2:0, 4:2:2 or 4:4:4 as
// the stream codes it) from a CVPixelBufferPool, carrying the colour, pixel aspect and chroma siting
// the display layer needs. Decoders reconstruct into their own planar frame stores (their
// references) and copy each shown picture out with `write`, which keeps the source's chroma
// resolution and can flip bottom-up pictures (negative strides).

import CoreVideo
import Foundation

/// One plane of a decoder's frame store: [base] points at the first output row, [stride] may be
/// negative for pictures stored bottom-up.
struct NativePlane<Sample> {
  let base: UnsafePointer<Sample>
  let stride: Int
}

/// The three planes of a planar Y'CbCr picture; chroma is subsampled by [chromaShiftX] /
/// [chromaShiftY] (1, 1 for 4:2:0; 1, 0 for 4:2:2; 0, 0 for 4:4:4).
struct NativePlanarPicture<Sample> {
  let y: NativePlane<Sample>
  let cb: NativePlane<Sample>
  let cr: NativePlane<Sample>
  let chromaShiftX: Int
  let chromaShiftY: Int
}

final class NativePicturePool {
  enum ChromaSiting { case left, center, topLeft }

  /// Colour code points (ISO/IEC 23091-2) a stream carries; the track's own Colour element wins.
  struct Colour: Equatable {
    var primaries: Int?
    var transfer: Int?
    var matrix: Int?
  }

  private var pool: CVPixelBufferPool?
  private var poolWidth = 0
  private var poolHeight = 0
  private var poolFormat: OSType = 0
  private let trackColour: Colour
  private let trackAspect: (h: Int, v: Int)?
  private var streamColour = Colour()
  private var streamAspect: (h: Int, v: Int)?
  private var siting: ChromaSiting
  private var dirty = true

  init(track: MkvTrack, siting: ChromaSiting = .left) {
    let c = track.colour
    trackColour = Colour(primaries: c.primaries, transfer: c.transfer, matrix: c.matrix)
    if let dw = track.displayWidth, let dh = track.displayHeight, dw > 0, dh > 0, track.width > 0, track.height > 0,
       dw * track.height != dh * track.width {
      trackAspect = (dw * track.height, dh * track.width)
    } else {
      trackAspect = nil
    }
    self.siting = siting
  }

  /// The colour the bitstream signals (used where the track has none).
  func setStreamColour(_ colour: Colour) {
    guard colour != streamColour else { return }
    streamColour = colour
    dirty = true
  }

  /// The pixel aspect ratio the bitstream signals (used when the track has no display size).
  func setStreamAspect(h: Int, v: Int) {
    let value: (h: Int, v: Int)? = h > 0 && v > 0 && h != v ? Self.reduced(h, v) : nil
    guard value?.h != streamAspect?.h || value?.v != streamAspect?.v else { return }
    streamAspect = value
    dirty = true
  }

  func setChromaSiting(_ value: ChromaSiting) {
    guard value != siting else { return }
    siting = value
    dirty = true
  }

  /// The bi-planar video-range format that holds chroma subsampled by [shiftX] / [shiftY] as it
  /// is (4:4:0 has none and is stored as 4:4:4).
  static func format(chromaShiftX shiftX: Int, chromaShiftY shiftY: Int, tenBit: Bool) -> OSType {
    switch (shiftX, shiftY, tenBit) {
    case (1, 1, false): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    case (1, 1, true): kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    case (1, _, false): kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
    case (1, _, true): kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    case (_, _, false): kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
    case (_, _, true): kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
    }
  }

  /// A buffer of [width] × [height] in [format] (sizes round up to whole chroma samples), or nil
  /// when out of memory.
  func make(width: Int, height: Int, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) -> CVPixelBuffer? {
    if dirty || pool == nil || width != poolWidth || height != poolHeight || format != poolFormat {
      pool = makePool(width: width, height: height, format: format)
      poolWidth = width
      poolHeight = height
      poolFormat = format
      dirty = false
    }
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
    return buffer
  }

  /// A buffer holding [picture]'s top-left [width] × [height] samples (8-bit sources) at the
  /// picture's own chroma resolution (4:2:0, 4:2:2 or 4:4:4).
  func write(_ picture: NativePlanarPicture<UInt8>, width: Int, height: Int) -> CVPixelBuffer? {
    let sx = picture.chromaShiftX == 0 ? 0 : 1, sy = sx == 1 && picture.chromaShiftY != 0 ? 1 : 0
    let format = Self.format(chromaShiftX: sx, chromaShiftY: sy, tenBit: false)
    guard width > 0, height > 0, let buffer = make(width: width, height: height, format: format) else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) >> 1
    let yOut = yBase.assumingMemoryBound(to: UInt8.self)
    for row in 0..<height {
      (yOut + row * yStride).update(from: picture.y.base + row * picture.y.stride, count: width)
    }
    let cw = (width + sx) >> sx, ch = (height + sy) >> sy
    let cOut = cBase.assumingMemoryBound(to: UInt16.self)
    // 4:4:0 sources (vertical subsampling only) repeat each chroma row.
    let rowShift = picture.chromaShiftY - sy
    for row in 0..<ch {
      let source = row >> rowShift
      Self.interleave(picture.cb.base + source * picture.cb.stride, picture.cr.base + source * picture.cr.stride,
                      cOut + row * cStride, cw)
    }
    return buffer
  }

  /// A 10-bit buffer holding [picture]'s samples (16-bit containers with values 0…1023) at the
  /// picture's own chroma resolution.
  func write(_ picture: NativePlanarPicture<UInt16>, width: Int, height: Int) -> CVPixelBuffer? {
    let sx = picture.chromaShiftX == 0 ? 0 : 1, sy = sx == 1 && picture.chromaShiftY != 0 ? 1 : 0
    let format = Self.format(chromaShiftX: sx, chromaShiftY: sy, tenBit: true)
    guard width > 0, height > 0, let buffer = make(width: width, height: height, format: format) else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) >> 1
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) >> 2
    let yOut = yBase.assumingMemoryBound(to: UInt16.self)
    for row in 0..<height {
      let src = picture.y.base + row * picture.y.stride, dst = yOut + row * yStride
      for x in 0..<width { dst[x] = src[x] &<< 6 }
    }
    let cw = (width + sx) >> sx, ch = (height + sy) >> sy
    let cOut = cBase.assumingMemoryBound(to: UInt32.self)
    let rowShift = picture.chromaShiftY - sy
    for row in 0..<ch {
      let source = row >> rowShift
      let cb = picture.cb.base + source * picture.cb.stride, cr = picture.cr.base + source * picture.cr.stride
      let dst = cOut + row * cStride
      // Little-endian: Cb in the low half, both in the top 10 bits of their 16.
      for x in 0..<cw { dst[x] = UInt32(cb[x] &<< 6) | UInt32(cr[x] &<< 6) &<< 16 }
    }
    return buffer
  }

  /// Marks [buffer] as an interlaced frame (two woven fields, [topFirst] in time first).
  static func markInterlaced(_ buffer: CVPixelBuffer, topFirst: Bool) {
    CVBufferSetAttachment(buffer, kCVImageBufferFieldCountKey, 2 as CFNumber, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferFieldDetailKey,
                          topFirst ? kCVImageBufferFieldDetailSpatialFirstLineEarly
                                   : kCVImageBufferFieldDetailSpatialFirstLineLate, .shouldPropagate)
  }

  // MARK: - Private

  @inline(__always)
  private static func interleave(_ cb: UnsafePointer<UInt8>, _ cr: UnsafePointer<UInt8>,
                                 _ out: UnsafeMutablePointer<UInt16>, _ count: Int) {
    // Little-endian: Cb in the low byte. The loop vectorizes into zips.
    for x in 0..<count { out[x] = UInt16(cb[x]) | UInt16(cr[x]) &<< 8 }
  }

  private func makePool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
    let subsampledX = format != kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
      && format != kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
    let subsampledY = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      || format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: format,
      kCVPixelBufferWidthKey: subsampledX ? (width + 1) & ~1 : width,
      kCVPixelBufferHeightKey: subsampledY ? (height + 1) & ~1 : height,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVBufferPropagatedAttachmentsKey: attachments(height: height),
    ]
    let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 4]
    var made: CVPixelBufferPool?
    guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, attributes as CFDictionary,
                                  &made) == kCVReturnSuccess else { return nil }
    return made
  }

  /// Colour, pixel aspect and chroma siting for every buffer of the pool.
  private func attachments(height: Int) -> [CFString: Any] {
    var out: [CFString: Any] = [:]
    let hd = height > 576
    let primaries = trackColour.primaries ?? streamColour.primaries
    let transfer = trackColour.transfer ?? streamColour.transfer
    let matrix = trackColour.matrix ?? streamColour.matrix
    out[kCVImageBufferColorPrimariesKey] = switch primaries {
    case 9: kCVImageBufferColorPrimaries_ITU_R_2020
    case 12: kCVImageBufferColorPrimaries_P3_D65
    case 5: kCVImageBufferColorPrimaries_EBU_3213
    case 6, 7: kCVImageBufferColorPrimaries_SMPTE_C
    case 1: kCVImageBufferColorPrimaries_ITU_R_709_2
    default: hd ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_SMPTE_C
    }
    out[kCVImageBufferTransferFunctionKey] = switch transfer {
    case 16: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
    case 18: kCVImageBufferTransferFunction_ITU_R_2100_HLG
    case 7: kCVImageBufferTransferFunction_SMPTE_240M_1995
    default: kCVImageBufferTransferFunction_ITU_R_709_2
    }
    out[kCVImageBufferYCbCrMatrixKey] = switch matrix {
    case 1: kCVImageBufferYCbCrMatrix_ITU_R_709_2
    case 9, 10: kCVImageBufferYCbCrMatrix_ITU_R_2020
    case 5, 6: kCVImageBufferYCbCrMatrix_ITU_R_601_4
    case 7: kCVImageBufferYCbCrMatrix_SMPTE_240M_1995
    default: hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4
    }
    if let aspect = trackAspect ?? streamAspect {
      let (h, v) = Self.reduced(aspect.h, aspect.v)
      out[kCVImageBufferPixelAspectRatioKey] = [
        kCVImageBufferPixelAspectRatioHorizontalSpacingKey: h,
        kCVImageBufferPixelAspectRatioVerticalSpacingKey: v,
      ]
    }
    let location = switch siting {
    case .left: kCVImageBufferChromaLocation_Left
    case .center: kCVImageBufferChromaLocation_Center
    case .topLeft: kCVImageBufferChromaLocation_TopLeft
    }
    out[kCVImageBufferChromaLocationTopFieldKey] = location
    out[kCVImageBufferChromaLocationBottomFieldKey] = location
    return out
  }

  private static func reduced(_ h: Int, _ v: Int) -> (h: Int, v: Int) {
    var a = h, b = v
    while b != 0 { (a, b) = (b, a % b) }
    let g = max(a, 1)
    return (h / g, v / g)
  }
}
