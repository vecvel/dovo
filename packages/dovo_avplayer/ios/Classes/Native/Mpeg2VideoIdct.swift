// OWNER: NAT-06
//
// The 8 × 8 inverse DCT of Dovo's own MPEG-1 / MPEG-2 video decoder (docs/v1.2/player/
// NATIVE_ENGINE.md, step 5b). A separable fixed-point transform (even/odd butterflies with
// cosines scaled by 2^11 · √2) that meets the IEEE 1180 accuracy ISO/IEC 13818-2 Annex A asks for.
// Rows run in scalar code and skip empty rows; columns run eight at a time in SIMD lanes and add
// to (or put into) the picture directly, clamped as the standard specifies.

import Foundation

enum Mpeg2Idct {
  // 2048 · √2 · cos(k·π/16).
  private static let w1: Int32 = 2841
  private static let w2: Int32 = 2676
  private static let w3: Int32 = 2408
  private static let w5: Int32 = 1609
  private static let w6: Int32 = 1108
  private static let w7: Int32 = 565

  /// Inverse-transforms [block] (raster order; [rows] has bit r set when row r holds a non-zero
  /// coefficient, [dcOnly] when only the first one is non-zero) into [dst]: put for intra blocks,
  /// added to the prediction otherwise. Leaves [block] zeroed for the next one.
  @inline(__always)
  static func apply(_ block: UnsafeMutablePointer<Int16>, rows: Int, dcOnly: Bool, scratch: UnsafeMutablePointer<Int32>,
                    dst: UnsafeMutablePointer<UInt8>, stride: Int, add: Bool) {
    if NativeSimd.enabled {
      dovo_mpeg2_idct(block, Int32(rows), dcOnly ? 1 : 0, dst, stride, add ? 1 : 0)
    } else {
      applyReference(block, rows: rows, dcOnly: dcOnly, scratch: scratch, dst: dst, stride: stride, add: add)
    }
  }

  static func applyReference(_ block: UnsafeMutablePointer<Int16>, rows: Int, dcOnly: Bool,
                             scratch: UnsafeMutablePointer<Int32>, dst: UnsafeMutablePointer<UInt8>, stride: Int,
                             add: Bool) {
    if dcOnly {
      let value = (Int32(block[0]) + 4) >> 3
      block[0] = 0
      fill(value, dst: dst, stride: stride, add: add)
      return
    }
    rowPass(block, rows: rows, scratch: scratch)
    block.update(repeating: 0, count: 64)
    columnPass(scratch, rowsUsed: rows, dst: dst, stride: stride, add: add)
  }

  /// Clears [block] after an abandoned decode.
  @inline(__always) static func clear(_ block: UnsafeMutablePointer<Int16>) { block.update(repeating: 0, count: 64) }

  private static func fill(_ value: Int32, dst: UnsafeMutablePointer<UInt8>, stride: Int, add: Bool) {
    let v = SIMD8<Int32>(repeating: min(max(value, -256), 255))
    var d = dst
    for _ in 0..<8 {
      store(v, d, add: add)
      d += stride
    }
  }

  /// One-dimensional transforms of the rows with coefficients into [out] (empty rows become zeros).
  @inline(__always)
  private static func rowPass(_ block: UnsafeMutablePointer<Int16>, rows: Int, scratch out: UnsafeMutablePointer<Int32>) {
    for r in 0..<8 {
      let o = out + r * 8
      guard rows & (1 << r) != 0 else {
        o.update(repeating: 0, count: 8)
        continue
      }
      let p = block + r * 8
      var x1 = Int32(p[4]) << 11
      var x2 = Int32(p[6]), x3 = Int32(p[2]), x4 = Int32(p[1])
      var x5 = Int32(p[7]), x6 = Int32(p[5]), x7 = Int32(p[3])
      if x1 | x2 | x3 | x4 | x5 | x6 | x7 == 0 {
        o.update(repeating: Int32(p[0]) << 3, count: 8)
        continue
      }
      var x0 = (Int32(p[0]) << 11) &+ 128
      // First stage.
      var x8 = w7 &* (x4 &+ x5)
      x4 = x8 &+ (w1 - w7) &* x4
      x5 = x8 &- (w1 + w7) &* x5
      x8 = w3 &* (x6 &+ x7)
      x6 = x8 &- (w3 - w5) &* x6
      x7 = x8 &- (w3 + w5) &* x7
      // Second stage.
      x8 = x0 &+ x1
      x0 = x0 &- x1
      x1 = w6 &* (x3 &+ x2)
      x2 = x1 &- (w2 + w6) &* x2
      x3 = x1 &+ (w2 - w6) &* x3
      x1 = x4 &+ x6
      x4 = x4 &- x6
      x6 = x5 &+ x7
      x5 = x5 &- x7
      // Third stage.
      x7 = x8 &+ x3
      x8 = x8 &- x3
      x3 = x0 &+ x2
      x0 = x0 &- x2
      x2 = (181 &* (x4 &+ x5) &+ 128) >> 8
      x4 = (181 &* (x4 &- x5) &+ 128) >> 8
      // Fourth stage.
      o[0] = (x7 &+ x1) >> 8
      o[1] = (x3 &+ x2) >> 8
      o[2] = (x0 &+ x4) >> 8
      o[3] = (x8 &+ x6) >> 8
      o[4] = (x8 &- x6) >> 8
      o[5] = (x0 &- x4) >> 8
      o[6] = (x3 &- x2) >> 8
      o[7] = (x7 &- x1) >> 8
    }
  }

  @inline(__always)
  private static func load(_ p: UnsafeMutablePointer<Int32>) -> SIMD8<Int32> {
    UnsafeRawPointer(p).loadUnaligned(as: SIMD8<Int32>.self)
  }

  /// One-dimensional transforms of the eight columns at once, written to the picture.
  @inline(__always)
  private static func columnPass(_ s: UnsafeMutablePointer<Int32>, rowsUsed: Int, dst: UnsafeMutablePointer<UInt8>,
                                 stride: Int, add: Bool) {
    let r0 = load(s)
    if rowsUsed == 1 {
      let v = ((r0 &+ 32) &>> 6).clamped(lowerBound: SIMD8(repeating: -256), upperBound: SIMD8(repeating: 255))
      var d = dst
      for _ in 0..<8 {
        store(v, d, add: add)
        d += stride
      }
      return
    }
    var x1 = load(s + 32) &<< 8
    var x2 = load(s + 48), x3 = load(s + 16), x4 = load(s + 8)
    var x5 = load(s + 56), x6 = load(s + 40), x7 = load(s + 24)
    var x0 = (r0 &<< 8) &+ 8192
    // First stage.
    var x8 = w7 &* (x4 &+ x5) &+ 4
    x4 = (x8 &+ (w1 - w7) &* x4) &>> 3
    x5 = (x8 &- (w1 + w7) &* x5) &>> 3
    x8 = w3 &* (x6 &+ x7) &+ 4
    x6 = (x8 &- (w3 - w5) &* x6) &>> 3
    x7 = (x8 &- (w3 + w5) &* x7) &>> 3
    // Second stage.
    x8 = x0 &+ x1
    x0 = x0 &- x1
    x1 = w6 &* (x3 &+ x2) &+ 4
    x2 = (x1 &- (w2 + w6) &* x2) &>> 3
    x3 = (x1 &+ (w2 - w6) &* x3) &>> 3
    x1 = x4 &+ x6
    x4 = x4 &- x6
    x6 = x5 &+ x7
    x5 = x5 &- x7
    // Third stage.
    x7 = x8 &+ x3
    x8 = x8 &- x3
    x3 = x0 &+ x2
    x0 = x0 &- x2
    x2 = (181 &* (x4 &+ x5) &+ 128) &>> 8
    x4 = (181 &* (x4 &- x5) &+ 128) &>> 8
    // Fourth stage, clamped to -256…255.
    let lo = SIMD8<Int32>(repeating: -256), hi = SIMD8<Int32>(repeating: 255)
    @inline(__always) func put(_ v: SIMD8<Int32>, _ row: Int) {
      store((v &>> 14).clamped(lowerBound: lo, upperBound: hi), dst + row * stride, add: add)
    }
    put(x7 &+ x1, 0)
    put(x3 &+ x2, 1)
    put(x0 &+ x4, 2)
    put(x8 &+ x6, 3)
    put(x8 &- x6, 4)
    put(x0 &- x4, 5)
    put(x3 &- x2, 6)
    put(x7 &- x1, 7)
  }

  /// Puts or adds one row of eight samples, saturated to 0…255.
  @inline(__always)
  private static func store(_ v: SIMD8<Int32>, _ d: UnsafeMutablePointer<UInt8>, add: Bool) {
    var sum = v
    if add {
      let prediction = UnsafeRawPointer(d).loadUnaligned(as: SIMD8<UInt8>.self)
      sum = sum &+ SIMD8<Int32>(truncatingIfNeeded: prediction)
    }
    let clamped = sum.clamped(lowerBound: SIMD8(repeating: 0), upperBound: SIMD8(repeating: 255))
    UnsafeMutableRawPointer(d).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: clamped), as: SIMD8<UInt8>.self)
  }
}
