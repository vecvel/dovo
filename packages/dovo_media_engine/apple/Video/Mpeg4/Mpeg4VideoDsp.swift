// OWNER: NAT-08
//
// The pixel work of Dovo's MPEG-4 Part 2 / H.263 decoder (Mpeg4VideoDecoder):
//
// - Frames: 4:2:0 planes with a replicated border, so motion vectors that point outside the
//   picture (unrestricted motion vectors) read the edge samples without per-sample clamping.
// - The inverse DCT: the separable integer transform of the IEEE 1180 reference (rows then
//   columns, 11-bit row precision), eight lanes at a time in SIMD.
// - Motion compensation: half-sample bilinear prediction with rounding control, MPEG-4 quarter
//   sample prediction (the 8-tap filter with mirrored block edges, 14496-2 §7.6.2.1), and global
//   motion compensation (one warping point as a sub-sample translation; two and three points as
//   the affine warp of §7.8.7).
// - Output: a frame copied into a 4:2:0 bi-planar CVPixelBuffer from an IOSurface-backed pool.

import CoreVideo
import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

/// One plane with [border] replicated samples on every side.
struct M4vPlane {
  let width: Int
  let height: Int
  let stride: Int
  let border: Int
  private(set) var storage: UnsafeMutablePointer<UInt8>
  private let rows: Int

  /// The top-left sample of the picture.
  var origin: UnsafeMutablePointer<UInt8> { storage + border * stride + border }

  init(width: Int, height: Int, border: Int) {
    self.width = width
    self.height = height
    self.border = border
    stride = (width + 2 * border + 15) & ~15
    rows = height + 2 * border
    storage = .allocate(capacity: stride * rows)
    storage.initialize(repeating: 128, count: stride * rows)
  }

  func free() { storage.deallocate() }

  @inline(__always)
  func pointer(_ x: Int, _ y: Int) -> UnsafeMutablePointer<UInt8> { origin + y * stride + x }

  /// Replicates the samples of the [visibleWidth] × [visibleHeight] picture into the border and
  /// over everything right of and below it.
  func extendEdges(visibleWidth: Int, visibleHeight: Int) {
    let o = origin
    let w = min(visibleWidth, width), h = min(visibleHeight, height)
    let right = stride - border - w
    for y in 0..<h {
      let row = o + y * stride
      row.advanced(by: -border).update(repeating: row[0], count: border)
      (row + w).update(repeating: row[w - 1], count: right)
    }
    let firstRow = o - border
    for y in 1...border { (firstRow - y * stride).update(from: firstRow, count: stride) }
    let lastRow = o + (h - 1) * stride - border
    for y in 1...(rows - border - h) { (lastRow + y * stride).update(from: lastRow, count: stride) }
  }

  /// Fills the picture with mid grey (a picture that has no reference to predict from).
  func fillGrey() { storage.update(repeating: 128, count: stride * rows) }

  func copy(from other: M4vPlane) { storage.update(from: other.storage, count: stride * rows) }
}

/// A decoded picture: luma and two chroma planes at coded (macroblock-aligned) size.
final class M4vFrame {
  let y: M4vPlane
  let cb: M4vPlane
  let cr: M4vPlane
  let width: Int
  let height: Int

  static let lumaBorder = 48
  static let chromaBorder = 24

  init(width: Int, height: Int) {
    self.width = width
    self.height = height
    y = M4vPlane(width: width, height: height, border: Self.lumaBorder)
    cb = M4vPlane(width: width / 2, height: height / 2, border: Self.chromaBorder)
    cr = M4vPlane(width: width / 2, height: height / 2, border: Self.chromaBorder)
  }

  deinit {
    y.free()
    cb.free()
    cr.free()
  }

  func extendEdges(visibleWidth: Int, visibleHeight: Int) {
    y.extendEdges(visibleWidth: visibleWidth, visibleHeight: visibleHeight)
    cb.extendEdges(visibleWidth: (visibleWidth + 1) / 2, visibleHeight: (visibleHeight + 1) / 2)
    cr.extendEdges(visibleWidth: (visibleWidth + 1) / 2, visibleHeight: (visibleHeight + 1) / 2)
  }

  func fillGrey() {
    y.fillGrey()
    cb.fillGrey()
    cr.fillGrey()
  }

  func copy(from other: M4vFrame) {
    y.copy(from: other.y)
    cb.copy(from: other.cb)
    cr.copy(from: other.cr)
  }
}

// MARK: - Inverse DCT

/// The 8×8 inverse DCT of the MPEG-family decoders (MPEG-1/2, MPEG-4 Part 2, H.263, MS-MPEG-4,
/// WMV 7, RealVideo 1/2): the integer transform of `dovo_simd_idct.c`, with this scalar reference.
enum M4vIdct {
  private static let c1: Int32 = 22725, c2: Int32 = 21407, c3: Int32 = 19266, c4: Int32 = 16383
  private static let c5: Int32 = 12873, c6: Int32 = 8867, c7: Int32 = 4520

  /// The inverse transform of [block] (raster order) in place: residuals to put or add.
  @inline(__always)
  static func transform(_ block: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_idct8(block) } else { transformReference(block) }
  }

  /// The inverse transform of [block] put into (or added to) [dst]; leaves [block] zeroed.
  @inline(__always)
  static func transformStore(_ block: UnsafeMutablePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int,
                             add: Bool) {
    if NativeSimd.enabled {
      dovo_idct8_store(block, dst, stride, add ? 1 : 0)
    } else {
      transformReference(block)
      store(block, to: dst, stride: stride, add: add)
      block.update(repeating: 0, count: 64)
    }
  }

  /// The eight butterfly sums of one 1-D pass over [x] (stride [step]; [first] replaces x[0]),
  /// wrapping at 32 bits.
  @inline(__always)
  private static func sums(_ x: UnsafePointer<Int16>, step: Int, bias: Int32, first: Int16) -> [Int32] {
    func v(_ k: Int) -> Int32 { Int32(k == 0 ? first : x[k * step]) }
    let e = bias &+ c4 &* v(0)
    let a0 = e &+ c2 &* v(2) &+ c4 &* v(4) &+ c6 &* v(6)
    let a1 = e &+ c6 &* v(2) &- c4 &* v(4) &- c2 &* v(6)
    let a2 = e &- c6 &* v(2) &- c4 &* v(4) &+ c2 &* v(6)
    let a3 = e &- c2 &* v(2) &+ c4 &* v(4) &- c6 &* v(6)
    let b0 = c1 &* v(1) &+ c3 &* v(3) &+ c5 &* v(5) &+ c7 &* v(7)
    let b1 = c3 &* v(1) &- c7 &* v(3) &- c1 &* v(5) &- c5 &* v(7)
    let b2 = c5 &* v(1) &- c1 &* v(3) &+ c7 &* v(5) &+ c3 &* v(7)
    let b3 = c7 &* v(1) &- c5 &* v(3) &+ c3 &* v(5) &- c1 &* v(7)
    return [a0 &+ b0, a1 &+ b1, a2 &+ b2, a3 &+ b3, a3 &- b3, a2 &- b2, a1 &- b1, a0 &- b0]
  }

  /// Rows: (sum + 2^10) >> 11 kept to 16 bits. Columns: the first input + 32 at 16 bits, then the
  /// top 16 bits of each sum >> 4.
  static func transformReference(_ block: UnsafeMutablePointer<Int16>) {
    for r in 0..<8 {
      let row = block + r * 8
      let s = sums(row, step: 1, bias: 1 << 10, first: row[0])
      for k in 0..<8 { row[k] = Int16(truncatingIfNeeded: s[k] >> 11) }
    }
    for c in 0..<8 {
      let col = block + c
      let s = sums(col, step: 8, bias: 0, first: col[0] &+ 32)
      for k in 0..<8 { col[k * 8] = Int16(truncatingIfNeeded: s[k] >> 16) >> 4 }
    }
  }

  /// Writes [block] (residuals after the transform) as samples at [dst]: intra blocks are put,
  /// inter residuals added to the prediction already there, saturated to 0…255.
  @inline(__always)
  static func store(_ block: UnsafePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int, add: Bool) {
    let lo = SIMD8<Int16>(repeating: 0), hi = SIMD8<Int16>(repeating: 255)
    for row in 0..<8 {
      let coeffs = UnsafeRawPointer(block + row * 8).loadUnaligned(as: SIMD8<Int16>.self)
      let line = dst + row * stride
      var v = coeffs
      if add {
        let p = UnsafeRawPointer(line).loadUnaligned(as: SIMD8<UInt8>.self)
        v = coeffs &+ SIMD8<Int16>(truncatingIfNeeded: p)
      }
      let clipped = SIMD8<UInt8>(truncatingIfNeeded: v.clamped(lowerBound: lo, upperBound: hi))
      UnsafeMutableRawPointer(line).storeBytes(of: clipped, as: SIMD8<UInt8>.self)
    }
  }
}

/// The integer IDCT of one widespread MPEG-4 Part 2 encoder family (chosen when a stream's user data
/// or FourCC names it): rows with per-row cosine tables and rounding terms (scaled by 2^6 for the
/// columns), columns by tangent butterflies with 16-bit fixed-point products. Its streams drift
/// under any other transform, so they decode with it; this reproduces it bit for bit, 32-bit
/// wrapping included.
enum M4vEncoderIdct {
  private static let cosines: [[Int32]] = [
    [22725, 21407, 19266, 16384, 12873, 8867, 4520],
    [31521, 29692, 26722, 22725, 17855, 12299, 6270],
    [29692, 27969, 25172, 21407, 16819, 11585, 5906],
    [26722, 25172, 22654, 19266, 15137, 10426, 5315],
  ]
  /// Row r's table (rows 0 and 4 share one, then 1 and 7, 2 and 6, 3 and 5) and rounding term.
  private static let rowTable = [0, 1, 2, 3, 0, 3, 2, 1]
  private static let rowRounding: [Int32] = [65536, 3597, 2260, 1203, 0, 120, 512, 512]
  private static let tan1: Int32 = 0x32EC, tan2: Int32 = 0x6A0A, tan3: Int32 = 0xAB0E, sqrt2: Int32 = 0x5A82

  /// The inverse transform of [block] (raster order) in place: residuals to put or add.
  static func transform(_ block: UnsafeMutablePointer<Int16>) {
    for r in 0..<8 { row(block + r * 8, cosines[rowTable[r]], rowRounding[r]) }
    for c in 0..<8 { column(block + c) }
  }

  private static func row(_ x: UnsafeMutablePointer<Int16>, _ t: [Int32], _ rounding: Int32) {
    let c1 = t[0], c2 = t[1], c3 = t[2], c4 = t[3], c5 = t[4], c6 = t[5], c7 = t[6]
    let v = (0..<8).map { Int32(x[$0]) }
    let k = c4 &* v[0] &+ rounding
    if v[1] | v[2] | v[3] | v[4] | v[5] | v[6] | v[7] == 0 {
      // Only the first coefficient: one value for the row, which leaves the row untouched when it
      // comes out zero (the first coefficient then stays as it was).
      let a = k >> 11
      if a != 0 { for i in 0..<8 { x[i] = Int16(truncatingIfNeeded: a) } }
      return
    }
    let a0 = k &+ c2 &* v[2] &+ c4 &* v[4] &+ c6 &* v[6]
    let a1 = k &+ c6 &* v[2] &- c4 &* v[4] &- c2 &* v[6]
    let a2 = k &- c6 &* v[2] &- c4 &* v[4] &+ c2 &* v[6]
    let a3 = k &- c2 &* v[2] &+ c4 &* v[4] &- c6 &* v[6]
    let b0 = c1 &* v[1] &+ c3 &* v[3] &+ c5 &* v[5] &+ c7 &* v[7]
    let b1 = c3 &* v[1] &- c7 &* v[3] &- c1 &* v[5] &- c5 &* v[7]
    let b2 = c5 &* v[1] &- c1 &* v[3] &+ c7 &* v[5] &+ c3 &* v[7]
    let b3 = c7 &* v[1] &- c5 &* v[3] &+ c3 &* v[5] &- c1 &* v[7]
    let out = [a0 &+ b0, a1 &+ b1, a2 &+ b2, a3 &+ b3, a3 &- b3, a2 &- b2, a1 &- b1, a0 &- b0]
    for i in 0..<8 { x[i] = Int16(truncatingIfNeeded: out[i] >> 11) }
  }

  /// (c · x) >> 16 with the product wrapping at 32 bits.
  @inline(__always)
  private static func mult(_ c: Int32, _ x: Int32) -> Int32 { (c &* x) >> 16 }

  private static func column(_ p: UnsafeMutablePointer<Int16>) {
    func v(_ r: Int) -> Int32 { Int32(p[r * 8]) }
    // Odd part.
    var m0 = mult(tan1, v(7)) &+ v(1)
    var m1 = mult(tan1, v(1)) &- v(7)
    let m2 = mult(tan3, v(5)) &+ v(3)
    let m3 = mult(tan3, v(3)) &- v(5)
    let m7 = m0 &+ m2
    let m4 = m1 &- m3
    m0 = m0 &- m2
    m1 = m1 &+ m3
    let m6 = 2 &* mult(sqrt2, m0 &+ m1)
    let m5 = 2 &* mult(sqrt2, m0 &- m1)
    // Even part.
    let e3 = mult(tan2, v(6)) &+ v(2)
    let e2 = mult(tan2, v(2)) &- v(6)
    let s0 = v(0) &+ v(4), s1 = v(0) &- v(4)
    let a0 = s0 &+ e3, a3 = s0 &- e3
    let a1 = s1 &+ e2, a2 = s1 &- e2
    let out = [a0 &+ m7, a1 &+ m6, a2 &+ m5, a3 &+ m4, a3 &- m4, a2 &- m5, a1 &- m6, a0 &- m7]
    for r in 0..<8 { p[r * 8] = Int16(truncatingIfNeeded: out[r] >> 6) }
  }
}

// MARK: - Motion compensation

enum M4vMotion {
  /// Half-sample prediction of a [w] × [h] block (w = 8 or 16) from [src] at half-sample phase
  /// ([dx], [dy]) ∈ {0, 1}², with rounding control [rounding]. [average] blends into what [dst]
  /// already holds (bidirectional prediction: (a + b + 1) >> 1).
  @inline(__always)
  static func halfPel(_ src: UnsafePointer<UInt8>, _ srcStride: Int, _ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int,
                      w: Int, h: Int, dx: Int, dy: Int, rounding: Int, average: Bool) {
    if NativeSimd.enabled {
      dovo_m4v_halfpel(src, srcStride, dst, dstStride, Int32(w), Int32(h), Int32(dx), Int32(dy), Int32(rounding),
                       average ? 1 : 0)
    } else {
      halfPelReference(src, srcStride, dst, dstStride, w: w, h: h, dx: dx, dy: dy, rounding: rounding, average: average)
    }
  }

  static func halfPelReference(_ src: UnsafePointer<UInt8>, _ srcStride: Int, _ dst: UnsafeMutablePointer<UInt8>,
                               _ dstStride: Int, w: Int, h: Int, dx: Int, dy: Int, rounding: Int, average: Bool) {
    if w == 16 {
      halfPelBlock(SIMD16<UInt16>.self, src, srcStride, dst, dstStride, h: h, dx: dx, dy: dy, rounding: rounding, average: average)
    } else {
      halfPelBlock(SIMD8<UInt16>.self, src, srcStride, dst, dstStride, h: h, dx: dx, dy: dy, rounding: rounding, average: average)
    }
  }

  @inline(__always)
  private static func halfPelBlock<W: SIMD>(_: W.Type, _ src: UnsafePointer<UInt8>, _ srcStride: Int,
                                            _ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int,
                                            h: Int, dx: Int, dy: Int, rounding: Int, average: Bool)
    where W.Scalar == UInt16 {
    func load(_ p: UnsafePointer<UInt8>) -> W {
      var v = W()
      for i in 0..<W.scalarCount { v[i] = UInt16(p[i]) }
      return v
    }
    func store(_ v: W, _ p: UnsafeMutablePointer<UInt8>) {
      if average {
        for i in 0..<W.scalarCount { p[i] = UInt8((UInt16(p[i]) &+ v[i] &+ 1) >> 1) }
      } else {
        for i in 0..<W.scalarCount { p[i] = UInt8(truncatingIfNeeded: v[i]) }
      }
    }
    let r1 = W(repeating: UInt16(1 - rounding)), r2 = W(repeating: UInt16(2 - rounding))
    switch (dx, dy) {
    case (0, 0):
      for y in 0..<h { store(load(src + y * srcStride), dst + y * dstStride) }
    case (1, 0):
      for y in 0..<h {
        let s = src + y * srcStride
        store((load(s) &+ load(s + 1) &+ r1) &>> 1, dst + y * dstStride)
      }
    case (0, 1):
      var above = load(src)
      for y in 0..<h {
        let below = load(src + (y + 1) * srcStride)
        store((above &+ below &+ r1) &>> 1, dst + y * dstStride)
        above = below
      }
    default:
      var above = load(src) &+ load(src + 1)
      for y in 0..<h {
        let s = src + (y + 1) * srcStride
        let below = load(s) &+ load(s + 1)
        store((above &+ below &+ r2) &>> 2, dst + y * dstStride)
        above = below
      }
    }
  }

  /// Quarter-sample luma prediction (14496-2 §7.6.2.1) of a [size] × [size] block (8 or 16), or a
  /// [size] × [rows] block of one field when [rows] < [size]: [src] points at the integer sample
  /// and ([qx], [qy]) is the quarter phase.
  static func quarterPel(_ src: UnsafePointer<UInt8>, _ srcStride: Int, _ dst: UnsafeMutablePointer<UInt8>,
                         _ dstStride: Int, width: Int, height: Int, qx: Int, qy: Int, rounding: Int, average: Bool,
                         scratch: UnsafeMutablePointer<UInt8>) {
    if qx == 0, qy == 0 {
      halfPel(src, srcStride, dst, dstStride, w: width, h: height, dx: 0, dy: 0, rounding: 0, average: average)
      return
    }
    if NativeSimd.enabled {
      dovo_m4v_qpel(src, srcStride, dst, dstStride, Int32(width), Int32(height), Int32(qx), Int32(qy), Int32(rounding),
                    average ? 1 : 0)
      return
    }
    // Horizontal pass over height + 1 rows into [rowsBuf] (stride 24).
    let rowsBuf = scratch
    let colBuf = scratch + 24 * 20
    let hRows = height + 1
    for y in 0..<hRows {
      let s = src + y * srcStride
      let o = rowsBuf + y * 24
      switch qx {
      case 0: for x in 0..<width { o[x] = s[x] }
      default:
        for x in 0..<width {
          let half = filterTap(s, x, width, 1, rounding)
          switch qx {
          case 1: o[x] = UInt8((Int(s[x]) + half + 1 - rounding) >> 1)
          case 2: o[x] = UInt8(half)
          default: o[x] = UInt8((Int(s[x + 1]) + half + 1 - rounding) >> 1)
          }
        }
      }
    }
    // Vertical pass.
    for x in 0..<width {
      let column = rowsBuf + x
      for y in 0..<height {
        let value: Int
        switch qy {
        case 0: value = Int(column[y * 24])
        default:
          let half = filterTap(UnsafePointer(column), y, height, 24, rounding)
          switch qy {
          case 1: value = (Int(column[y * 24]) + half + 1 - rounding) >> 1
          case 2: value = half
          default: value = (Int(column[(y + 1) * 24]) + half + 1 - rounding) >> 1
          }
        }
        colBuf[y * 24 + x] = UInt8(value)
      }
    }
    for y in 0..<height {
      let s = colBuf + y * 24, d = dst + y * dstStride
      if average {
        for x in 0..<width { d[x] = UInt8((Int(d[x]) + Int(s[x]) + 1) >> 1) }
      } else {
        d.update(from: s, count: width)
      }
    }
  }

  /// The 8-tap half-sample value between samples [i] and [i + 1] of a line of [n] + 1 samples
  /// ([step] apart), mirrored at the line's ends.
  @inline(__always)
  private static func filterTap(_ p: UnsafePointer<UInt8>, _ i: Int, _ n: Int, _ step: Int, _ rounding: Int) -> Int {
    @inline(__always) func at(_ k: Int) -> Int {
      let m = k < 0 ? -1 - k : (k > n ? 2 * n + 1 - k : k)
      return Int(p[m * step])
    }
    let sum = 20 * (at(i) + at(i + 1)) - 6 * (at(i - 1) + at(i + 2)) + 3 * (at(i - 2) + at(i + 3)) - (at(i - 3) + at(i + 4))
    return max(0, min(255, (sum + 16 - rounding) >> 5))
  }

  /// Bilinear prediction at 1/[s] sample precision with constant fractions ([fx], [fy]) — one
  /// warping point global motion compensation.
  static func bilinear(_ src: UnsafePointer<UInt8>, _ srcStride: Int, _ dst: UnsafeMutablePointer<UInt8>,
                       _ dstStride: Int, w: Int, h: Int, fx: Int, fy: Int, shift: Int, rounding: Int) {
    if NativeSimd.enabled {
      dovo_m4v_bilinear(src, srcStride, dst, dstStride, Int32(w), Int32(h), Int32(fx), Int32(fy), Int32(shift),
                        Int32(rounding))
      return
    }
    let s = 1 << shift
    let a = (s - fx) * (s - fy), b = fx * (s - fy), c = (s - fx) * fy, d = fx * fy
    let bias = (1 << (2 * shift - 1)) - rounding
    for y in 0..<h {
      let p = src + y * srcStride, q = p + srcStride, o = dst + y * dstStride
      for x in 0..<w {
        o[x] = UInt8((a * Int(p[x]) + b * Int(p[x + 1]) + c * Int(q[x]) + d * Int(q[x + 1]) + bias) >> (2 * shift))
      }
    }
  }
}

// MARK: - Output

/// A pool of IOSurface-backed 4:2:0 bi-planar (video range) pixel buffers of one size.
final class BiPlanarPicturePool {
  let width: Int
  let height: Int
  private var pool: CVPixelBufferPool?

  init?(width: Int, height: Int) {
    self.width = width
    self.height = height
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferWidthKey: width,
      kCVPixelBufferHeightKey: height,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 4]
    guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, attributes as CFDictionary,
                                  &pool) == kCVReturnSuccess else { return nil }
  }

  func make() -> CVPixelBuffer? {
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
    return buffer
  }

  /// [frame]'s visible picture as a new pixel buffer.
  func picture(from frame: M4vFrame, colour: MediaColour? = nil) -> CVPixelBuffer? {
    guard let buffer = make() else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let w = min(width, frame.width), h = min(height, frame.height)
    for row in 0..<h {
      (yBase + row * yStride).copyMemory(from: frame.y.pointer(0, row), byteCount: w)
    }
    let cw = (w + 1) / 2, ch = (h + 1) / 2
    for row in 0..<ch {
      let u = frame.cb.pointer(0, row), v = frame.cr.pointer(0, row)
      let out = (cBase + row * cStride).assumingMemoryBound(to: UInt8.self)
      var x = 0
      while x + 16 <= cw {
        let uu = UnsafeRawPointer(u + x).loadUnaligned(as: SIMD16<UInt8>.self)
        let vv = UnsafeRawPointer(v + x).loadUnaligned(as: SIMD16<UInt8>.self)
        let lo = SIMD16<UInt8>(uu[0], vv[0], uu[1], vv[1], uu[2], vv[2], uu[3], vv[3],
                               uu[4], vv[4], uu[5], vv[5], uu[6], vv[6], uu[7], vv[7])
        let hi = SIMD16<UInt8>(uu[8], vv[8], uu[9], vv[9], uu[10], vv[10], uu[11], vv[11],
                               uu[12], vv[12], uu[13], vv[13], uu[14], vv[14], uu[15], vv[15])
        UnsafeMutableRawPointer(out + 2 * x).storeBytes(of: lo, as: SIMD16<UInt8>.self)
        UnsafeMutableRawPointer(out + 2 * x + 16).storeBytes(of: hi, as: SIMD16<UInt8>.self)
        x += 16
      }
      while x < cw {
        out[2 * x] = u[x]
        out[2 * x + 1] = v[x]
        x += 1
      }
    }
    if let colour { Self.attach(colour, to: buffer) }
    return buffer
  }

  /// Colour tags of a picture (BT.601 unless the stream says otherwise).
  static func attach(_ c: MediaColour, to buffer: CVPixelBuffer) {
    let matrix: CFString = c.matrix == 1 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
    let primaries: CFString = c.primaries == 1 ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_SMPTE_C
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
  }
}
