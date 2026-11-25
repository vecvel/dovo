// OWNER: NAT-06
//
// Turns the VP8/VP9 decoders' planar pictures into the bi-planar 4:2:0 CVPixelBuffers the display
// layer takes (NV12 for 8-bit, P010-style 10-bit for deeper pictures), from an IOSurface-backed
// CVPixelBufferPool, with the colour attachments the format description is built from.
// 4:2:2, 4:4:0 and 4:4:4 pictures are reduced to 4:2:0 by averaging the chroma.

import CoreVideo
import Foundation

/// Colour of the decoded pictures (ISO/IEC 23091-2 code points), from the bitstream and the
/// container (the container's values win where it has them).
struct VpxColor: Equatable {
  var matrix: Int?
  var primaries: Int?
  var transfer: Int?
  var fullRange = false

  /// Merges a Matroska Colour element over the bitstream's values.
  func overridden(by colour: MediaColour) -> VpxColor {
    var out = self
    if let m = colour.matrix, m != 2 { out.matrix = m }
    if let p = colour.primaries, p != 2 { out.primaries = p }
    if let t = colour.transfer, t != 2 { out.transfer = t }
    if colour.fullRange { out.fullRange = true }
    return out
  }

  fileprivate var attachments: [CFString: Any] {
    var out: [CFString: Any] = [:]
    switch matrix {
    case 1: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
    case 5, 6: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_601_4
    case 7: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_SMPTE_240M_1995
    case 9, 10: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_2020
    default: break
    }
    switch primaries {
    case 1: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_ITU_R_709_2
    case 5: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_EBU_3213
    case 6, 7: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_SMPTE_C
    case 9: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_ITU_R_2020
    case 12: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_P3_D65
    default: break
    }
    switch transfer {
    case 1, 6, 14, 15: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_709_2
    case 7: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_SMPTE_240M_1995
    case 13: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_sRGB
    case 16: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
    case 18: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_2100_HLG
    default: break
    }
    return out
  }
}

/// Makes output pixel buffers of one size and format from a pool, recreating the pool when the
/// size or format changes.
final class VpxPixelBufferFactory {
  private var pool: CVPixelBufferPool?
  private var poolWidth = 0
  private var poolHeight = 0
  private var poolFormat: OSType = 0
  private var color = VpxColor()
  private var colorAttachments: CFDictionary?

  func buffer(width: Int, height: Int, format: OSType, color: VpxColor) -> CVPixelBuffer? {
    if pool == nil || width != poolWidth || height != poolHeight || format != poolFormat {
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: format,
        kCVPixelBufferWidthKey: width,
        kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 4]
      var created: CVPixelBufferPool?
      guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                    attributes as CFDictionary, &created) == kCVReturnSuccess else { return nil }
      pool = created
      poolWidth = width
      poolHeight = height
      poolFormat = format
    }
    if colorAttachments == nil || color != self.color {
      self.color = color
      colorAttachments = color.attachments as CFDictionary
    }
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
          let buffer else { return nil }
    if let colorAttachments { CVBufferSetAttachments(buffer, colorAttachments, .shouldPropagate) }
    return buffer
  }

  func reset() { pool = nil }
}

enum VpxPixelOutput {
  /// An NV12 buffer from an 8-bit 4:2:0 picture (VP8).
  static func make(from picture: VpxPicture<UInt8>, width: Int, height: Int, color: VpxColor,
                   factory: VpxPixelBufferFactory) -> CVPixelBuffer? {
    let format = color.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    guard let buffer = factory.buffer(width: width, height: height, format: format, color: color) else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self)
    else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let cw = (width + 1) >> 1
    let ch = (height + 1) >> 1
    let bands = bandCount(height)
    VpxParallel.forEach(bands) { band in
      let y0 = band * height / bands, y1 = (band + 1) * height / bands
      for y in y0..<y1 {
        (yBase + y * yStride).update(from: picture.y.row(y), count: width)
      }
      let c0 = band * ch / bands, c1 = (band + 1) * ch / bands
      for y in c0..<c1 {
        let u = picture.u.row(y), v = picture.v.row(y)
        let dst = cBase + y * cStride
        for x in 0..<cw {
          dst[2 * x] = u[x]
          dst[2 * x + 1] = v[x]
        }
      }
    }
    return buffer
  }

  /// A bi-planar 4:2:0 buffer from a 16-bit-sample picture (VP9): 8-bit NV12 when `bitDepth` is
  /// 8, else 10-bit (12-bit pictures are rounded to 10 bits).
  static func make(from picture: VpxPicture<UInt16>, width: Int, height: Int, bitDepth: Int,
                   color: VpxColor, factory: VpxPixelBufferFactory) -> CVPixelBuffer? {
    let deep = bitDepth > 8
    let format: OSType
    if deep {
      format = color.fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    } else {
      format = color.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    guard let buffer = factory.buffer(width: width, height: height, format: format, color: color) else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yRaw = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cRaw = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let cw = (width + 1) >> 1
    let ch = (height + 1) >> 1
    let sx = picture.chromaShiftX, sy = picture.chromaShiftY
    // 8-bit output: drop the extra bits. 10-bit output: samples sit in the top 10 bits.
    let down = deep ? max(0, bitDepth - 10) : bitDepth - 8
    let up = deep ? 6 : 0
    let bands = bandCount(height)
    VpxParallel.forEach(bands) { band in
      let y0 = band * height / bands, y1 = (band + 1) * height / bands
      for y in y0..<y1 {
        let src = picture.y.row(y)
        if deep {
          let dst = (yRaw + y * yStride).assumingMemoryBound(to: UInt16.self)
          for x in 0..<width { dst[x] = (src[x] >> UInt16(down)) << UInt16(up) }
        } else {
          let dst = (yRaw + y * yStride).assumingMemoryBound(to: UInt8.self)
          for x in 0..<width { dst[x] = UInt8(truncatingIfNeeded: src[x] >> UInt16(down)) }
        }
      }
      let c0 = band * ch / bands, c1 = (band + 1) * ch / bands
      for y in c0..<c1 {
        // Source chroma rows covering output chroma row y.
        let sy0 = sy == 1 ? y : 2 * y
        let sy1 = sy == 1 ? y : min(2 * y + 1, picture.v.height - 1)
        let u0 = picture.u.row(sy0), u1 = picture.u.row(sy1)
        let v0 = picture.v.row(sy0), v1 = picture.v.row(sy1)
        if deep {
          let dst = (cRaw + y * cStride).assumingMemoryBound(to: UInt16.self)
          chromaRow(dst, cw, u0, u1, v0, v1, sx, sy, down, up)
        } else {
          let dst = (cRaw + y * cStride).assumingMemoryBound(to: UInt8.self)
          chromaRow(dst, cw, u0, u1, v0, v1, sx, sy, down, up)
        }
      }
    }
    return buffer
  }

  private static func bandCount(_ height: Int) -> Int {
    height >= 256 ? min(VpxParallel.cores, 8) : 1
  }

  /// Interleaves one output chroma row, averaging source chroma down to 4:2:0 where needed.
  @inline(__always)
  private static func chromaRow<Out: FixedWidthInteger & UnsignedInteger>(
    _ dst: UnsafeMutablePointer<Out>, _ cw: Int,
    _ u0: UnsafeMutablePointer<UInt16>, _ u1: UnsafeMutablePointer<UInt16>,
    _ v0: UnsafeMutablePointer<UInt16>, _ v1: UnsafeMutablePointer<UInt16>,
    _ sx: Int, _ sy: Int, _ down: Int, _ up: Int
  ) {
    let d = UInt32(down), s = UInt32(up)
    if sx == 1 && sy == 1 {
      for x in 0..<cw {
        dst[2 * x] = Out(truncatingIfNeeded: (UInt32(u0[x]) >> d) << s)
        dst[2 * x + 1] = Out(truncatingIfNeeded: (UInt32(v0[x]) >> d) << s)
      }
    } else if sx == 1 {
      // 4:2:2: average two rows.
      for x in 0..<cw {
        let u = (UInt32(u0[x]) + UInt32(u1[x]) + 1) >> 1
        let v = (UInt32(v0[x]) + UInt32(v1[x]) + 1) >> 1
        dst[2 * x] = Out(truncatingIfNeeded: (u >> d) << s)
        dst[2 * x + 1] = Out(truncatingIfNeeded: (v >> d) << s)
      }
    } else if sy == 1 {
      // 4:4:0: average two columns.
      for x in 0..<cw {
        let u = (UInt32(u0[2 * x]) + UInt32(u0[2 * x + 1]) + 1) >> 1
        let v = (UInt32(v0[2 * x]) + UInt32(v0[2 * x + 1]) + 1) >> 1
        dst[2 * x] = Out(truncatingIfNeeded: (u >> d) << s)
        dst[2 * x + 1] = Out(truncatingIfNeeded: (v >> d) << s)
      }
    } else {
      // 4:4:4: average 2 x 2.
      for x in 0..<cw {
        let u = (UInt32(u0[2 * x]) + UInt32(u0[2 * x + 1]) + UInt32(u1[2 * x]) + UInt32(u1[2 * x + 1]) + 2) >> 2
        let v = (UInt32(v0[2 * x]) + UInt32(v0[2 * x + 1]) + UInt32(v1[2 * x]) + UInt32(v1[2 * x + 1]) + 2) >> 2
        dst[2 * x] = Out(truncatingIfNeeded: (u >> d) << s)
        dst[2 * x + 1] = Out(truncatingIfNeeded: (v >> d) << s)
      }
    }
  }
}
