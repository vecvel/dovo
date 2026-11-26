// OWNER: NAT-06
//
// Turns the VP8/VP9 decoders' planar pictures into CVPixelBuffers for the display layer, from an
// IOSurface-backed CVPixelBufferPool, with the colour attachments the format description is built
// from. Chroma keeps its resolution and samples keep their precision:
//
// - 4:2:0, 4:2:2 and 4:4:4 go to the bi-planar format of the same subsampling (8-bit, or 10-bit
//   with the samples in the top bits); 4:4:0 goes to 4:4:4 with each chroma row shown twice.
// - 12-bit goes to the 16-bit bi-planar formats (4:2:0 as 4:2:2 with its chroma rows doubled,
//   4:4:0 as 4:4:4). Where the system lacks them, and for full-range video (which they do not
//   describe), it goes to 10-bit with rounding.
// - VP9's RGB pictures (G, B and R in the three planes) go to BGRA, or to 64-bit RGBA when deeper.
// A format the system refuses falls back to the next best one, down to 4:2:0.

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
  /// Formats the system refused to make pools of.
  private var unsupported: Set<OSType> = []

  /// A buffer from the pool, or nil when the format cannot be made here.
  func buffer(width: Int, height: Int, format: OSType, color: VpxColor) -> CVPixelBuffer? {
    if unsupported.contains(format) { return nil }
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
                                    attributes as CFDictionary, &created) == kCVReturnSuccess, created != nil else {
        unsupported.insert(format)
        pool = nil
        return nil
      }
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

/// How one output buffer is laid out.
private enum VpxOutputKind {
  /// A luma plane and an interleaved CbCr plane of `bits` (8; 10 in the top bits of 16; or 16)
  /// with the chroma subsampled by `shiftX`, `shiftY`.
  case biPlanar(bits: Int, shiftX: Int, shiftY: Int)
  /// One plane of B, G, R, A bytes.
  case bgra
  /// One plane of R, G, B, A little-endian 16-bit words.
  case rgba64
}

enum VpxPixelOutput {
  /// A buffer for the `width` x `height` area of `picture` (`bitDepth` bits per sample). `rgb`
  /// marks VP9's RGB pictures (G in the first plane, B in the second, R in the third).
  static func make<P: VpxSample>(from picture: VpxPicture<P>, width: Int, height: Int, bitDepth: Int, rgb: Bool,
                                 color: VpxColor, factory: VpxPixelBufferFactory) -> CVPixelBuffer? {
    for (format, kind) in candidates(bitDepth: bitDepth, shiftX: picture.chromaShiftX, shiftY: picture.chromaShiftY,
                                     rgb: rgb, fullRange: color.fullRange) {
      var attached = color
      if rgb { attached.matrix = nil }
      // Full-range samples written into a 16-bit (video-range only) format are remapped into
      // video range, and the buffer says so.
      var remap = false
      if case .biPlanar(16, _, _) = kind, color.fullRange {
        remap = true
        attached.fullRange = false
      }
      guard let buffer = factory.buffer(width: width, height: height, format: format, color: attached) else { continue }
      CVPixelBufferLockBaseAddress(buffer, [])
      defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
      let written: Bool
      switch kind {
      case let .biPlanar(bits, sx, sy):
        written = writeBiPlanar(picture, to: buffer, width: width, height: height, bitDepth: bitDepth,
                                bits: bits, outShiftX: sx, outShiftY: sy, fullToVideo: remap)
      case .bgra:
        written = writeRgb(picture, to: buffer, width: width, height: height, bitDepth: bitDepth, wide: false)
      case .rgba64:
        written = writeRgb(picture, to: buffer, width: width, height: height, bitDepth: bitDepth, wide: true)
      }
      return written ? buffer : nil
    }
    return nil
  }

  /// Output formats to try, best first.
  private static func candidates(bitDepth: Int, shiftX: Int, shiftY: Int, rgb: Bool, fullRange: Bool)
    -> [(OSType, VpxOutputKind)] {
    if rgb {
      return bitDepth > 8 ? [(kCVPixelFormatType_64RGBALE, .rgba64), (kCVPixelFormatType_32BGRA, .bgra)]
        : [(kCVPixelFormatType_32BGRA, .bgra)]
    }
    func format(_ bits: Int, _ sx: Int, _ sy: Int) -> OSType? {
      switch (bits, sx, sy, fullRange) {
      case (8, 1, 1, false): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      case (8, 1, 1, true): return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      case (8, 1, 0, false): return kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
      case (8, 1, 0, true): return kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
      case (8, 0, 0, false): return kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
      case (8, 0, 0, true): return kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
      case (10, 1, 1, false): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      case (10, 1, 1, true): return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
      case (10, 1, 0, false): return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
      case (10, 1, 0, true): return kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
      case (10, 0, 0, false): return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
      case (10, 0, 0, true): return kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
      // 16-bit formats exist in video range only; full-range samples are remapped into it (losslessly
      // at 16 bits), so 12-bit full-range video keeps all its bits.
      case (16, 1, 0, _): return kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange
      case (16, 0, 0, _): return kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange
      default: return nil
      }
    }
    var out: [(OSType, VpxOutputKind)] = []
    func add(_ bits: Int, _ sx: Int, _ sy: Int) {
      if let f = format(bits, sx, sy) { out.append((f, .biPlanar(bits: bits, shiftX: sx, shiftY: sy))) }
    }
    // 4:4:0 has no format of its own: it is shown as 4:4:4.
    let sy = shiftX == 0 ? 0 : shiftY
    if bitDepth > 10 { add(16, shiftX, 0) }
    add(bitDepth > 8 ? 10 : 8, shiftX, sy)
    if (shiftX, sy) != (1, 1) { add(bitDepth > 8 ? 10 : 8, 1, 1) }
    return out
  }

  private static func bandCount(_ height: Int) -> Int {
    height >= 256 ? min(VpxParallel.cores, 8) : 1
  }

  /// How a source sample becomes an output sample: `min((v + round) >> down, maxValue) << up`;
  /// or, for full-range samples in a 16-bit video-range format, the full range mapped onto the
  /// video one (luma 4096...60160, chroma 4096...61440 around 32768), one-to-one at 16 bits.
  private struct Conversion {
    let down: Int32
    let up: Int32
    let round: Int32
    let maxValue: Int32
    /// Full-to-video remap: 0 none, 1 luma, 2 chroma.
    let remap: Int32
    /// Luma: `4096 + (v * lumaScale + 2^14) >> 15`. Chroma: `32768 + (v - half) * chromaScale`.
    let lumaScale: Int32
    let chromaScale: Int32
    let half: Int32

    init(bitDepth: Int, bits: Int, fullToVideo: Int32 = 0) {
      let kept = bits == 16 ? bitDepth : min(bitDepth, bits)
      down = Int32(bitDepth - kept)
      up = Int32(bits == 8 ? 0 : 16 - kept)
      round = down > 0 ? 1 << (down - 1) : 0
      maxValue = (1 << Int32(kept)) - 1
      remap = bits == 16 ? fullToVideo : 0
      let levels = Double((1 << bitDepth) - 1)
      lumaScale = Int32((56064 / levels * 32768).rounded())
      chromaScale = Int32(57344 >> bitDepth)
      half = Int32(1 << (bitDepth - 1))
    }

    var identity: Bool { down == 0 && up == 0 && remap == 0 }

    @inline(__always)
    func apply(_ v: SIMD8<Int32>) -> SIMD8<Int32> {
      if remap == 1 { return SIMD8(repeating: 4096) &+ ((v &* lumaScale &+ 16384) &>> 15) }
      if remap == 2 { return SIMD8(repeating: 32768) &+ ((v &- half) &* chromaScale) }
      if down == 0 { return v &<< up }
      return pointwiseMin((v &+ round) &>> down, SIMD8(repeating: maxValue)) &<< up
    }

    @inline(__always)
    func apply(_ v: Int32) -> Int32 {
      if remap == 1 { return 4096 + ((v * lumaScale + 16384) >> 15) }
      if remap == 2 { return 32768 + (v - half) * chromaScale }
      if down == 0 { return v << up }
      return min((v + round) >> down, maxValue) << up
    }
  }

  /// Writes a bi-planar buffer. Output chroma row y reads source chroma row y >> (source shift -
  /// output shift); a fallback output with fewer chroma samples than the source averages them.
  private static func writeBiPlanar<P: VpxSample>(_ picture: VpxPicture<P>, to buffer: CVPixelBuffer, width: Int,
                                                  height: Int, bitDepth: Int, bits: Int,
                                                  outShiftX: Int, outShiftY: Int, fullToVideo: Bool = false) -> Bool {
    guard let yRaw = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cRaw = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return false }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let lumaConv = Conversion(bitDepth: bitDepth, bits: bits, fullToVideo: fullToVideo ? 1 : 0)
    let conv = Conversion(bitDepth: bitDepth, bits: bits, fullToVideo: fullToVideo ? 2 : 0)
    let sx = picture.chromaShiftX, sy = picture.chromaShiftY
    let cw = (width + outShiftX) >> outShiftX
    let ch = (height + outShiftY) >> outShiftY
    let rowShift = max(0, sy - outShiftY)
    let pairX = outShiftX > sx, pairY = outShiftY > sy
    let lastChromaRow = picture.u.height - 1
    let bands = bandCount(height)
    VpxParallel.forEach(bands) { band in
      let y0 = band * height / bands, y1 = (band + 1) * height / bands
      for y in y0..<y1 {
        let src = picture.y.row(y)
        if bits == 8 {
          lumaRow(src, (yRaw + y * yStride).assumingMemoryBound(to: UInt8.self), width, lumaConv)
        } else {
          lumaRow(src, (yRaw + y * yStride).assumingMemoryBound(to: UInt16.self), width, lumaConv)
        }
      }
      let c0 = band * ch / bands, c1 = (band + 1) * ch / bands
      for y in c0..<c1 {
        let dst = cRaw + y * cStride
        if pairX || pairY {
          let r0 = pairY ? 2 * y : y >> rowShift
          let r1 = pairY ? min(2 * y + 1, lastChromaRow) : r0
          reducedChromaRow(dst, bits: bits, cw, picture.u.row(r0), picture.u.row(r1),
                           picture.v.row(r0), picture.v.row(r1), pairX, conv)
        } else {
          let row = y >> rowShift
          if bits == 8 {
            interleave8(picture.u.row(row), picture.v.row(row), dst.assumingMemoryBound(to: UInt8.self), cw, conv)
          } else {
            interleave16(picture.u.row(row), picture.v.row(row), dst.assumingMemoryBound(to: UInt16.self), cw, conv)
          }
        }
      }
    }
    return true
  }

  @inline(__always)
  private static func lumaRow<P: VpxSample, O: VpxSample>(_ src: UnsafePointer<P>, _ dst: UnsafeMutablePointer<O>,
                                                          _ count: Int, _ conv: Conversion) {
    if P.self == O.self && conv.identity {
      UnsafeMutableRawPointer(dst).copyMemory(from: src, byteCount: count * MemoryLayout<P>.stride)
      return
    }
    var x = 0
    while x + 8 <= count {
      VpxSimd.store8(conv.apply(VpxSimd.load8(src + x)), dst + x)
      x += 8
    }
    while x < count {
      dst[x] = O(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: src[x])))
      x += 1
    }
  }

  /// Cb, Cr byte pairs, built as little-endian 16-bit lanes.
  @inline(__always)
  private static func interleave8<P: VpxSample>(_ u: UnsafePointer<P>, _ v: UnsafePointer<P>,
                                                _ dst: UnsafeMutablePointer<UInt8>, _ count: Int, _ conv: Conversion) {
    var x = 0
    while x + 8 <= count {
      let cb = SIMD8<UInt16>(truncatingIfNeeded: conv.apply(VpxSimd.load8(u + x)))
      let cr = SIMD8<UInt16>(truncatingIfNeeded: conv.apply(VpxSimd.load8(v + x)))
      UnsafeMutableRawPointer(dst + 2 * x).storeBytes(of: cb | (cr &<< 8), as: SIMD8<UInt16>.self)
      x += 8
    }
    while x < count {
      dst[2 * x] = UInt8(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: u[x])))
      dst[2 * x + 1] = UInt8(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: v[x])))
      x += 1
    }
  }

  /// Cb, Cr 16-bit pairs, built as little-endian 32-bit lanes.
  @inline(__always)
  private static func interleave16<P: VpxSample>(_ u: UnsafePointer<P>, _ v: UnsafePointer<P>,
                                                 _ dst: UnsafeMutablePointer<UInt16>, _ count: Int, _ conv: Conversion) {
    var x = 0
    while x + 8 <= count {
      let cb = SIMD8<UInt32>(truncatingIfNeeded: conv.apply(VpxSimd.load8(u + x)))
      let cr = SIMD8<UInt32>(truncatingIfNeeded: conv.apply(VpxSimd.load8(v + x)))
      UnsafeMutableRawPointer(dst + 2 * x).storeBytes(of: cb | (cr &<< 16), as: SIMD8<UInt32>.self)
      x += 8
    }
    while x < count {
      dst[2 * x] = UInt16(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: u[x])))
      dst[2 * x + 1] = UInt16(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: v[x])))
      x += 1
    }
  }

  /// One chroma row of a fallback format with fewer chroma samples than the source: pairs of
  /// rows (`r0`, `r1`) and, with `pairX`, pairs of columns are averaged.
  private static func reducedChromaRow<P: VpxSample>(_ dst: UnsafeMutableRawPointer, bits: Int, _ count: Int,
                                                     _ u0: UnsafePointer<P>, _ u1: UnsafePointer<P>,
                                                     _ v0: UnsafePointer<P>, _ v1: UnsafePointer<P>,
                                                     _ pairX: Bool, _ conv: Conversion) {
    @inline(__always) func sample(_ a: UnsafePointer<P>, _ b: UnsafePointer<P>, _ x: Int) -> Int32 {
      if pairX {
        let s = Int32(a[2 * x]) + Int32(a[2 * x + 1]) + Int32(b[2 * x]) + Int32(b[2 * x + 1])
        return (s + 2) >> 2
      }
      return (Int32(a[x]) + Int32(b[x]) + 1) >> 1
    }
    if bits == 8 {
      let d = dst.assumingMemoryBound(to: UInt8.self)
      for x in 0..<count {
        d[2 * x] = UInt8(truncatingIfNeeded: conv.apply(sample(u0, u1, x)))
        d[2 * x + 1] = UInt8(truncatingIfNeeded: conv.apply(sample(v0, v1, x)))
      }
    } else {
      let d = dst.assumingMemoryBound(to: UInt16.self)
      for x in 0..<count {
        d[2 * x] = UInt16(truncatingIfNeeded: conv.apply(sample(u0, u1, x)))
        d[2 * x + 1] = UInt16(truncatingIfNeeded: conv.apply(sample(v0, v1, x)))
      }
    }
  }

  /// Writes a packed RGB buffer from a G, B, R picture: BGRA bytes, or (`wide`) RGBA 16-bit words
  /// with the samples scaled to the full 16 bits.
  private static func writeRgb<P: VpxSample>(_ picture: VpxPicture<P>, to buffer: CVPixelBuffer, width: Int, height: Int,
                                             bitDepth: Int, wide: Bool) -> Bool {
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let down = Int32(max(0, bitDepth - 8))
    let up = Int32(16 - bitDepth), back = Int32(max(0, 2 * bitDepth - 16))
    let bands = bandCount(height)
    VpxParallel.forEach(bands) { band in
      let y0 = band * height / bands, y1 = (band + 1) * height / bands
      for y in y0..<y1 {
        let g = picture.y.row(y), b = picture.u.row(y), r = picture.v.row(y)
        let row = base + y * stride
        var x = 0
        if wide {
          @inline(__always) func s16(_ v: SIMD8<Int32>) -> SIMD8<UInt64> {
            SIMD8<UInt64>(truncatingIfNeeded: (v &<< up) | (v &>> back))
          }
          let alpha = SIMD8<UInt64>(repeating: 0xFFFF << 48)
          while x + 8 <= width {
            let px = s16(VpxSimd.load8(r + x)) | (s16(VpxSimd.load8(g + x)) &<< 16)
              | (s16(VpxSimd.load8(b + x)) &<< 32) | alpha
            (row + 8 * x).storeBytes(of: px, as: SIMD8<UInt64>.self)
            x += 8
          }
          let d = row.assumingMemoryBound(to: UInt16.self)
          @inline(__always) func w(_ v: P) -> UInt16 {
            let i = Int32(v)
            return UInt16(truncatingIfNeeded: (i << up) | (i >> back))
          }
          while x < width {
            d[4 * x] = w(r[x]); d[4 * x + 1] = w(g[x]); d[4 * x + 2] = w(b[x]); d[4 * x + 3] = 0xFFFF
            x += 1
          }
        } else {
          let alpha = SIMD8<UInt32>(repeating: 0xFF00_0000)
          while x + 8 <= width {
            let px = SIMD8<UInt32>(truncatingIfNeeded: VpxSimd.load8(b + x) &>> down)
              | (SIMD8<UInt32>(truncatingIfNeeded: VpxSimd.load8(g + x) &>> down) &<< 8)
              | (SIMD8<UInt32>(truncatingIfNeeded: VpxSimd.load8(r + x) &>> down) &<< 16) | alpha
            (row + 4 * x).storeBytes(of: px, as: SIMD8<UInt32>.self)
            x += 8
          }
          let d = row.assumingMemoryBound(to: UInt8.self)
          while x < width {
            d[4 * x] = UInt8(truncatingIfNeeded: Int32(b[x]) >> down)
            d[4 * x + 1] = UInt8(truncatingIfNeeded: Int32(g[x]) >> down)
            d[4 * x + 2] = UInt8(truncatingIfNeeded: Int32(r[x]) >> down)
            d[4 * x + 3] = 0xFF
            x += 1
          }
        }
      }
    }
    return true
  }
}
