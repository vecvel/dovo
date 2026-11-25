// OWNER: NAT-06
//
// Output pictures of the software video decoders (docs/v1.2/player/NATIVE_ENGINE.md, step 5):
// IOSurface-backed bi-planar 4:2:0 pixel buffers (8-bit video range, or the 10-bit variant) from a
// CVPixelBufferPool, carrying the colour, pixel aspect and chroma siting the display layer needs.
// Decoders reconstruct into their own planar frame stores (their references) and copy each shown
// picture out with `write`, which also converts 4:2:2 / 4:4:4 sources to 4:2:0 and can flip
// bottom-up pictures (negative strides).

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
  private var poolTenBit = false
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

  /// A buffer of [width] × [height] (even sizes are rounded up), or nil when out of memory.
  func make(width: Int, height: Int, tenBit: Bool = false) -> CVPixelBuffer? {
    if dirty || pool == nil || width != poolWidth || height != poolHeight || tenBit != poolTenBit {
      pool = makePool(width: width, height: height, tenBit: tenBit)
      poolWidth = width
      poolHeight = height
      poolTenBit = tenBit
      dirty = false
    }
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
    return buffer
  }

  /// A buffer holding [picture]'s top-left [width] × [height] samples (8-bit sources).
  func write(_ picture: NativePlanarPicture<UInt8>, width: Int, height: Int) -> CVPixelBuffer? {
    guard width > 0, height > 0, let buffer = make(width: width, height: height) else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let yOut = yBase.assumingMemoryBound(to: UInt8.self)
    for row in 0..<height {
      (yOut + row * yStride).update(from: picture.y.base + row * picture.y.stride, count: width)
    }
    let cw = (width + 1) >> 1, ch = (height + 1) >> 1
    let cOut = cBase.assumingMemoryBound(to: UInt16.self)
    let cbs = picture.cb.stride, crs = picture.cr.stride
    switch (picture.chromaShiftX, picture.chromaShiftY) {
    case (1, 1):
      for row in 0..<ch {
        Self.interleave(picture.cb.base + row * cbs, picture.cr.base + row * crs,
                        cOut + row * (cStride >> 1), cw)
      }
    case (1, 0):
      // 4:2:2: average vertical pairs.
      let last = height - 1
      for row in 0..<ch {
        let r0 = row * 2, r1 = min(r0 + 1, last)
        Self.interleaveAveraged(picture.cb.base + r0 * cbs, picture.cb.base + r1 * cbs,
                                picture.cr.base + r0 * crs, picture.cr.base + r1 * crs,
                                cOut + row * (cStride >> 1), cw, horizontal: false)
      }
    default:
      // 4:4:4: average 2 × 2 blocks.
      let last = height - 1
      for row in 0..<ch {
        let r0 = row * 2, r1 = min(r0 + 1, last)
        Self.interleaveAveraged(picture.cb.base + r0 * cbs, picture.cb.base + r1 * cbs,
                                picture.cr.base + r0 * crs, picture.cr.base + r1 * crs,
                                cOut + row * (cStride >> 1), cw, horizontal: true, width: width)
      }
    }
    return buffer
  }

  /// A 10-bit buffer holding [picture]'s samples (16-bit containers with values 0…1023).
  func write(_ picture: NativePlanarPicture<UInt16>, width: Int, height: Int) -> CVPixelBuffer? {
    guard width > 0, height > 0, let buffer = make(width: width, height: height, tenBit: true) else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) >> 1
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) >> 1
    let yOut = yBase.assumingMemoryBound(to: UInt16.self)
    for row in 0..<height {
      let src = picture.y.base + row * picture.y.stride, dst = yOut + row * yStride
      for x in 0..<width { dst[x] = src[x] &<< 6 }
    }
    let cw = (width + 1) >> 1, ch = (height + 1) >> 1
    let cOut = cBase.assumingMemoryBound(to: UInt16.self)
    let sx = picture.chromaShiftX, sy = picture.chromaShiftY
    let last = (height - 1) >> sy
    for row in 0..<ch {
      let r0 = sy == 1 ? row : min(row * 2, last), r1 = sy == 1 ? row : min(row * 2 + 1, last)
      let cb0 = picture.cb.base + r0 * picture.cb.stride, cb1 = picture.cb.base + r1 * picture.cb.stride
      let cr0 = picture.cr.base + r0 * picture.cr.stride, cr1 = picture.cr.base + r1 * picture.cr.stride
      let dst = cOut + row * cStride
      for x in 0..<cw {
        let a = sx == 1 ? x : min(2 * x, width - 1), b = sx == 1 ? x : min(2 * x + 1, width - 1)
        let cb = (Int(cb0[a]) + Int(cb0[b]) + Int(cb1[a]) + Int(cb1[b]) + 2) >> 2
        let cr = (Int(cr0[a]) + Int(cr0[b]) + Int(cr1[a]) + Int(cr1[b]) + 2) >> 2
        dst[2 * x] = UInt16(cb) &<< 6
        dst[2 * x + 1] = UInt16(cr) &<< 6
      }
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

  private static func interleaveAveraged(_ cb0: UnsafePointer<UInt8>, _ cb1: UnsafePointer<UInt8>,
                                         _ cr0: UnsafePointer<UInt8>, _ cr1: UnsafePointer<UInt8>,
                                         _ out: UnsafeMutablePointer<UInt16>, _ count: Int,
                                         horizontal: Bool, width: Int = 0) {
    if !horizontal {
      for x in 0..<count {
        let cb = (UInt16(cb0[x]) + UInt16(cb1[x]) + 1) >> 1
        let cr = (UInt16(cr0[x]) + UInt16(cr1[x]) + 1) >> 1
        out[x] = cb | cr &<< 8
      }
      return
    }
    for x in 0..<count {
      let a = 2 * x, b = min(a + 1, width - 1)
      let cb = (UInt16(cb0[a]) + UInt16(cb0[b]) + UInt16(cb1[a]) + UInt16(cb1[b]) + 2) >> 2
      let cr = (UInt16(cr0[a]) + UInt16(cr0[b]) + UInt16(cr1[a]) + UInt16(cr1[b]) + 2) >> 2
      out[x] = cb | cr &<< 8
    }
  }

  private func makePool(width: Int, height: Int, tenBit: Bool) -> CVPixelBufferPool? {
    let format = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: format,
      kCVPixelBufferWidthKey: (width + 1) & ~1,
      kCVPixelBufferHeightKey: (height + 1) & ~1,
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
