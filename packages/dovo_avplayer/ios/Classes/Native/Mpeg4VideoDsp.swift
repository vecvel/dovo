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

enum M4vIdct {
  private typealias V = SIMD8<Int32>
  private static let w1: Int32 = 2841, w2: Int32 = 2676, w3: Int32 = 2408
  private static let w5: Int32 = 1609, w6: Int32 = 1108, w7: Int32 = 565

  /// The 8×8 inverse transform of [block] (raster order) in place, clipped to −256…255.
  @inline(__always)
  static func transform(_ block: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_m4v_idct(block) } else { transformReference(block) }
  }

  static func transformReference(_ block: UnsafeMutablePointer<Int16>) {
    // Rows: lane r holds row r, so the eight row transforms run side by side.
    var c = [V](repeating: .zero, count: 8)
    for k in 0..<8 {
      c[k] = V(Int32(block[k]), Int32(block[8 + k]), Int32(block[16 + k]), Int32(block[24 + k]),
               Int32(block[32 + k]), Int32(block[40 + k]), Int32(block[48 + k]), Int32(block[56 + k]))
    }
    let rows = rowPass(c)
    // Columns: lane c holds column c of the row results.
    var t = [Int32](repeating: 0, count: 64)
    for k in 0..<8 {
      let v = rows[k]
      for lane in 0..<8 { t[lane * 8 + k] = v[lane] }
    }
    for k in 0..<8 {
      c[k] = V(t[k * 8], t[k * 8 + 1], t[k * 8 + 2], t[k * 8 + 3], t[k * 8 + 4], t[k * 8 + 5], t[k * 8 + 6], t[k * 8 + 7])
    }
    let out = columnPass(c)
    let lo = V(repeating: -256), hi = V(repeating: 255)
    for k in 0..<8 {
      let v = out[k].clamped(lowerBound: lo, upperBound: hi)
      let row = block + k * 8
      for lane in 0..<8 { row[lane] = Int16(truncatingIfNeeded: v[lane]) }
    }
  }

  @inline(__always)
  private static func rowPass(_ b: [V]) -> [V] {
    var x1 = b[4] &<< 11
    var x2 = b[6], x3 = b[2], x4 = b[1], x5 = b[7], x6 = b[5], x7 = b[3]
    var x0 = (b[0] &<< 11) &+ 128
    var x8 = w7 &* (x4 &+ x5)
    x4 = x8 &+ (w1 - w7) &* x4
    x5 = x8 &- (w1 + w7) &* x5
    x8 = w3 &* (x6 &+ x7)
    x6 = x8 &- (w3 - w5) &* x6
    x7 = x8 &- (w3 + w5) &* x7
    x8 = x0 &+ x1
    x0 = x0 &- x1
    x1 = w6 &* (x3 &+ x2)
    x2 = x1 &- (w2 + w6) &* x2
    x3 = x1 &+ (w2 - w6) &* x3
    x1 = x4 &+ x6
    x4 = x4 &- x6
    x6 = x5 &+ x7
    x5 = x5 &- x7
    x7 = x8 &+ x3
    x8 = x8 &- x3
    x3 = x0 &+ x2
    x0 = x0 &- x2
    x2 = (181 &* (x4 &+ x5) &+ 128) &>> 8
    x4 = (181 &* (x4 &- x5) &+ 128) &>> 8
    return [(x7 &+ x1) &>> 8, (x3 &+ x2) &>> 8, (x0 &+ x4) &>> 8, (x8 &+ x6) &>> 8,
            (x8 &- x6) &>> 8, (x0 &- x4) &>> 8, (x3 &- x2) &>> 8, (x7 &- x1) &>> 8]
  }

  @inline(__always)
  private static func columnPass(_ b: [V]) -> [V] {
    var x1 = b[4] &<< 8
    var x2 = b[6], x3 = b[2], x4 = b[1], x5 = b[7], x6 = b[5], x7 = b[3]
    var x0 = (b[0] &<< 8) &+ 8192
    var x8 = w7 &* (x4 &+ x5) &+ 4
    x4 = (x8 &+ (w1 - w7) &* x4) &>> 3
    x5 = (x8 &- (w1 + w7) &* x5) &>> 3
    x8 = w3 &* (x6 &+ x7) &+ 4
    x6 = (x8 &- (w3 - w5) &* x6) &>> 3
    x7 = (x8 &- (w3 + w5) &* x7) &>> 3
    x8 = x0 &+ x1
    x0 = x0 &- x1
    x1 = w6 &* (x3 &+ x2) &+ 4
    x2 = (x1 &- (w2 + w6) &* x2) &>> 3
    x3 = (x1 &+ (w2 - w6) &* x3) &>> 3
    x1 = x4 &+ x6
    x4 = x4 &- x6
    x6 = x5 &+ x7
    x5 = x5 &- x7
    x7 = x8 &+ x3
    x8 = x8 &- x3
    x3 = x0 &+ x2
    x0 = x0 &- x2
    x2 = (181 &* (x4 &+ x5) &+ 128) &>> 8
    x4 = (181 &* (x4 &- x5) &+ 128) &>> 8
    return [(x7 &+ x1) &>> 14, (x3 &+ x2) &>> 14, (x0 &+ x4) &>> 14, (x8 &+ x6) &>> 14,
            (x8 &- x6) &>> 14, (x0 &- x4) &>> 14, (x3 &- x2) &>> 14, (x7 &- x1) &>> 14]
  }

  /// Writes [block] (−256…255 after the transform) as samples at [dst]: intra blocks are put,
  /// inter residuals added to the prediction already there.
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

  /// A block whose only coefficient is DC: every sample moves by the same amount.
  @inline(__always)
  static func storeDc(_ dc: Int, to dst: UnsafeMutablePointer<UInt8>, stride: Int, add: Bool) {
    let value = Int16(clamping: (dc + 4) >> 3)
    let lo = SIMD8<Int16>(repeating: 0), hi = SIMD8<Int16>(repeating: 255)
    let d = SIMD8<Int16>(repeating: max(-256, min(255, value)))
    for row in 0..<8 {
      let line = dst + row * stride
      var v = d
      if add { v = d &+ SIMD8<Int16>(truncatingIfNeeded: UnsafeRawPointer(line).loadUnaligned(as: SIMD8<UInt8>.self)) }
      UnsafeMutableRawPointer(line).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: v.clamped(lowerBound: lo, upperBound: hi)),
                                               as: SIMD8<UInt8>.self)
    }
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
