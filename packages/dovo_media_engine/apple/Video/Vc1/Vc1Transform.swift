// OWNER: NAT-06
//
// The VC-1 inverse transforms (SMPTE 421M 8.1.4): 8x8, 8x4, 4x8 and 4x4 integer transforms on
// natural-order coefficient blocks (row * 8 + column, stride 8). Rows are transformed first
// (rounding +4, shift 3), then columns (rounding +64, shift 7, and +1 for the lower half of an
// 8-point column), the second pass eight columns at a time in SIMD.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

enum Vc1Transform {
  typealias Row8 = SIMD8<Int32>
  typealias Row4 = SIMD4<Int32>

  // MARK: Row passes (scalar; all-zero rows are skipped)

  @inline(__always)
  private static func row8(_ s: UnsafePointer<Int16>, _ d: UnsafeMutablePointer<Int32>) {
    let s0 = Int32(s[0]), s1 = Int32(s[1]), s2 = Int32(s[2]), s3 = Int32(s[3])
    let s4 = Int32(s[4]), s5 = Int32(s[5]), s6 = Int32(s[6]), s7 = Int32(s[7])
    let t1 = 12 &* (s0 &+ s4) &+ 4
    let t2 = 12 &* (s0 &- s4) &+ 4
    let t3 = 16 &* s2 &+ 6 &* s6
    let t4 = 6 &* s2 &- 16 &* s6
    let t5 = t1 &+ t3, t6 = t2 &+ t4, t7 = t2 &- t4, t8 = t1 &- t3
    let o1 = 16 &* s1 &+ 15 &* s3 &+ 9 &* s5 &+ 4 &* s7
    let o2 = 15 &* s1 &- 4 &* s3 &- 16 &* s5 &- 9 &* s7
    let o3 = 9 &* s1 &- 16 &* s3 &+ 4 &* s5 &+ 15 &* s7
    let o4 = 4 &* s1 &- 9 &* s3 &+ 15 &* s5 &- 16 &* s7
    d[0] = (t5 &+ o1) &>> 3; d[1] = (t6 &+ o2) &>> 3; d[2] = (t7 &+ o3) &>> 3; d[3] = (t8 &+ o4) &>> 3
    d[4] = (t8 &- o4) &>> 3; d[5] = (t7 &- o3) &>> 3; d[6] = (t6 &- o2) &>> 3; d[7] = (t5 &- o1) &>> 3
  }

  @inline(__always)
  private static func row4(_ s: UnsafePointer<Int16>, _ d: UnsafeMutablePointer<Int32>) {
    let s0 = Int32(s[0]), s1 = Int32(s[1]), s2 = Int32(s[2]), s3 = Int32(s[3])
    let t1 = 17 &* (s0 &+ s2) &+ 4
    let t2 = 17 &* (s0 &- s2) &+ 4
    let t3 = 22 &* s1 &+ 10 &* s3
    let t4 = 22 &* s3 &- 10 &* s1
    d[0] = (t1 &+ t3) &>> 3; d[1] = (t2 &- t4) &>> 3; d[2] = (t2 &+ t4) &>> 3; d[3] = (t1 &- t3) &>> 3
  }

  @inline(__always)
  private static func isZero(_ s: UnsafePointer<Int16>, _ n: Int) -> Bool {
    if n == 8 { return UnsafeRawPointer(s).loadUnaligned(as: SIMD8<Int16>.self) == .zero }
    return UnsafeRawPointer(s).loadUnaligned(as: SIMD4<Int16>.self) == .zero
  }

  // MARK: Column passes (SIMD across columns)

  /// 8-point columns over rows e[0..7] (each a vector of columns).
  @inline(__always)
  private static func column8<V: SIMD>(_ e: (V, V, V, V, V, V, V, V)) -> (V, V, V, V, V, V, V, V)
    where V.Scalar == Int32 {
    let t1 = 12 &* (e.0 &+ e.4) &+ 64
    let t2 = 12 &* (e.0 &- e.4) &+ 64
    let t3 = 16 &* e.2 &+ 6 &* e.6
    let t4 = 6 &* e.2 &- 16 &* e.6
    let t5 = t1 &+ t3, t6 = t2 &+ t4, t7 = t2 &- t4, t8 = t1 &- t3
    let o1 = 16 &* e.1 &+ 15 &* e.3 &+ 9 &* e.5 &+ 4 &* e.7
    let o2 = 15 &* e.1 &- 4 &* e.3 &- 16 &* e.5 &- 9 &* e.7
    let o3 = 9 &* e.1 &- 16 &* e.3 &+ 4 &* e.5 &+ 15 &* e.7
    let o4 = 4 &* e.1 &- 9 &* e.3 &+ 15 &* e.5 &- 16 &* e.7
    return ((t5 &+ o1) &>> 7, (t6 &+ o2) &>> 7, (t7 &+ o3) &>> 7, (t8 &+ o4) &>> 7,
            (t8 &- o4 &+ 1) &>> 7, (t7 &- o3 &+ 1) &>> 7, (t6 &- o2 &+ 1) &>> 7, (t5 &- o1 &+ 1) &>> 7)
  }

  /// 4-point columns over rows e[0..3].
  @inline(__always)
  private static func column4<V: SIMD>(_ e: (V, V, V, V)) -> (V, V, V, V) where V.Scalar == Int32 {
    let t1 = 17 &* (e.0 &+ e.2) &+ 64
    let t2 = 17 &* (e.0 &- e.2) &+ 64
    let t3 = 22 &* e.1 &+ 10 &* e.3
    let t4 = 22 &* e.3 &- 10 &* e.1
    return ((t1 &+ t3) &>> 7, (t2 &- t4) &>> 7, (t2 &+ t4) &>> 7, (t1 &- t3) &>> 7)
  }

  // MARK: Full transforms, results back into the block (residual, stride 8)

  /// Inverse 8x8 in place.
  @inline(__always)
  static func inverse8x8(_ block: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_vc1_itx8x8(block) } else { inverse8x8Reference(block) }
  }

  static func inverse8x8Reference(_ block: UnsafeMutablePointer<Int16>) {
    var tmp = (Row8.zero, Row8.zero, Row8.zero, Row8.zero, Row8.zero, Row8.zero, Row8.zero, Row8.zero)
    withUnsafeMutableBytes(of: &tmp) { raw in
      let t = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
      for r in 0..<8 where !isZero(block + r * 8, 8) { row8(block + r * 8, t + r * 8) }
    }
    let out = column8(tmp)
    store8(out.0, block); store8(out.1, block + 8); store8(out.2, block + 16); store8(out.3, block + 24)
    store8(out.4, block + 32); store8(out.5, block + 40); store8(out.6, block + 48); store8(out.7, block + 56)
  }

  /// Inverse 8x4 (8 wide, 4 tall) in place at [block] (stride 8).
  @inline(__always)
  static func inverse8x4(_ block: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_vc1_itx8x4(block) } else { inverse8x4Reference(block) }
  }

  static func inverse8x4Reference(_ block: UnsafeMutablePointer<Int16>) {
    var tmp = (Row8.zero, Row8.zero, Row8.zero, Row8.zero)
    withUnsafeMutableBytes(of: &tmp) { raw in
      let t = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
      for r in 0..<4 where !isZero(block + r * 8, 8) { row8(block + r * 8, t + r * 8) }
    }
    let out = column4(tmp)
    store8(out.0, block); store8(out.1, block + 8); store8(out.2, block + 16); store8(out.3, block + 24)
  }

  /// Inverse 4x8 (4 wide, 8 tall) in place at [block] (stride 8).
  @inline(__always)
  static func inverse4x8(_ block: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_vc1_itx4x8(block) } else { inverse4x8Reference(block) }
  }

  static func inverse4x8Reference(_ block: UnsafeMutablePointer<Int16>) {
    var tmp = (Row4.zero, Row4.zero, Row4.zero, Row4.zero, Row4.zero, Row4.zero, Row4.zero, Row4.zero)
    withUnsafeMutableBytes(of: &tmp) { raw in
      let t = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
      for r in 0..<8 where !isZero(block + r * 8, 4) { row4(block + r * 8, t + r * 4) }
    }
    let out = column8(tmp)
    store4(out.0, block); store4(out.1, block + 8); store4(out.2, block + 16); store4(out.3, block + 24)
    store4(out.4, block + 32); store4(out.5, block + 40); store4(out.6, block + 48); store4(out.7, block + 56)
  }

  /// Inverse 4x4 in place at [block] (stride 8).
  @inline(__always)
  static func inverse4x4(_ block: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_vc1_itx4x4(block) } else { inverse4x4Reference(block) }
  }

  static func inverse4x4Reference(_ block: UnsafeMutablePointer<Int16>) {
    var tmp = (Row4.zero, Row4.zero, Row4.zero, Row4.zero)
    withUnsafeMutableBytes(of: &tmp) { raw in
      let t = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
      for r in 0..<4 where !isZero(block + r * 8, 4) { row4(block + r * 8, t + r * 4) }
    }
    let out = column4(tmp)
    store4(out.0, block); store4(out.1, block + 8); store4(out.2, block + 16); store4(out.3, block + 24)
  }

  @inline(__always)
  private static func store8(_ v: Row8, _ p: UnsafeMutablePointer<Int16>) {
    UnsafeMutableRawPointer(p).storeBytes(of: SIMD8<Int16>(truncatingIfNeeded: v), as: SIMD8<Int16>.self)
  }

  @inline(__always)
  private static func store4(_ v: Row4, _ p: UnsafeMutablePointer<Int16>) {
    UnsafeMutableRawPointer(p).storeBytes(of: SIMD4<Int16>(truncatingIfNeeded: v), as: SIMD4<Int16>.self)
  }

  // MARK: DC-only shortcuts (the same result as the full transforms for a lone DC)

  @inline(__always) static func dc8x8(_ dc: Int32) -> Int32 { (3 &* ((3 &* dc &+ 1) &>> 1) &+ 16) &>> 5 }
  @inline(__always) static func dc8x4(_ dc: Int32) -> Int32 { (17 &* ((3 &* dc &+ 1) &>> 1) &+ 64) &>> 7 }
  @inline(__always) static func dc4x8(_ dc: Int32) -> Int32 { (12 &* ((17 &* dc &+ 4) &>> 3) &+ 64) &>> 7 }
  @inline(__always) static func dc4x4(_ dc: Int32) -> Int32 { (17 &* ((17 &* dc &+ 4) &>> 3) &+ 64) &>> 7 }

  // MARK: Writing residuals to pixels

  /// Adds the [w]x[h] residual at [block] (stride 8) to [dst], clamping to 0…255.
  @inline(__always)
  static func add(_ block: UnsafePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int, w: Int, h: Int) {
    if NativeSimd.enabled { dovo_vc1_add_residual(block, dst, stride, Int32(w), Int32(h)) } else {
      addReference(block, to: dst, stride: stride, w: w, h: h)
    }
  }

  static func addReference(_ block: UnsafePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int, w: Int, h: Int) {
    if w == 8 {
      for y in 0..<h {
        let r = SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(block + y * 8).loadUnaligned(as: SIMD8<Int16>.self))
        let d = dst + y * stride
        let p = SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(d).loadUnaligned(as: SIMD8<UInt8>.self))
        let v = (p &+ r).clamped(lowerBound: .zero, upperBound: SIMD8(repeating: 255))
        UnsafeMutableRawPointer(d).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: v), as: SIMD8<UInt8>.self)
      }
    } else {
      for y in 0..<h {
        let r = SIMD4<Int32>(truncatingIfNeeded: UnsafeRawPointer(block + y * 8).loadUnaligned(as: SIMD4<Int16>.self))
        let d = dst + y * stride
        let p = SIMD4<Int32>(truncatingIfNeeded: UnsafeRawPointer(d).loadUnaligned(as: SIMD4<UInt8>.self))
        let v = (p &+ r).clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 255))
        UnsafeMutableRawPointer(d).storeBytes(of: SIMD4<UInt8>(truncatingIfNeeded: v), as: SIMD4<UInt8>.self)
      }
    }
  }

  /// Adds the constant [value] to a [w]x[h] area of [dst], clamping.
  @inline(__always)
  static func addConstant(_ value: Int32, to dst: UnsafeMutablePointer<UInt8>, stride: Int, w: Int, h: Int) {
    if NativeSimd.enabled { dovo_vc1_add_constant(value, dst, stride, Int32(w), Int32(h)) } else {
      addConstantReference(value, to: dst, stride: stride, w: w, h: h)
    }
  }

  static func addConstantReference(_ value: Int32, to dst: UnsafeMutablePointer<UInt8>, stride: Int, w: Int, h: Int) {
    let add = SIMD8<Int32>(repeating: value)
    for y in 0..<h {
      let d = dst + y * stride
      if w == 8 {
        let p = SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(d).loadUnaligned(as: SIMD8<UInt8>.self))
        let v = (p &+ add).clamped(lowerBound: .zero, upperBound: SIMD8(repeating: 255))
        UnsafeMutableRawPointer(d).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: v), as: SIMD8<UInt8>.self)
      } else {
        for x in 0..<w { d[x] = UInt8(clamping: Int32(d[x]) &+ value) }
      }
    }
  }

  /// Writes an 8x8 signed block (stride 8) to [dst] as samples: value + [bias], clamped.
  @inline(__always)
  static func put(_ block: UnsafePointer<Int16>, blockStride: Int, to dst: UnsafeMutablePointer<UInt8>,
                  stride: Int, bias: Int32) {
    // The NEON form (dovo_vc1_put, checked equal) is no faster than this vector code.
    putReference(block, blockStride: blockStride, to: dst, stride: stride, bias: bias)
  }

  static func putReference(_ block: UnsafePointer<Int16>, blockStride: Int, to dst: UnsafeMutablePointer<UInt8>,
                           stride: Int, bias: Int32) {
    let b = SIMD8<Int32>(repeating: bias)
    for y in 0..<8 {
      let r = SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(block + y * blockStride).loadUnaligned(as: SIMD8<Int16>.self))
      let v = (r &+ b).clamped(lowerBound: .zero, upperBound: SIMD8(repeating: 255))
      UnsafeMutableRawPointer(dst + y * stride).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: v), as: SIMD8<UInt8>.self)
    }
  }
}

/// The inverse transforms of Main profile streams coded without the fast transform (sequence
/// flag RES_FASTTX = 0): the older DCT approximation of Windows Media Video 9, an 8-point row/column
/// integer DCT with 14-bit cosines (rows rounded at 11 bits, columns at 20) and a 4-point DCT with
/// 12/15-bit cosines for the 8x4, 4x8 and 4x4 shapes. Blocks are natural order, stride 8; the
/// lone-DC shortcuts of the fast transform don't apply, every block runs the full transform.
enum Vc1LegacyTransform {
  private static let w1: Int32 = 22725, w2: Int32 = 21407, w3: Int32 = 19266, w4: Int32 = 16383
  private static let w5: Int32 = 12873, w6: Int32 = 8867, w7: Int32 = 4520
  /// 4-point cosines (sqrt(2)·cos) at 12 bits for columns and 15 bits for rows.
  private static let c1: Int32 = 3784, c2: Int32 = 1567, c3: Int32 = 2896
  private static let r1: Int32 = 30274, r2: Int32 = 12540, r3: Int32 = 23170

  /// One 8-point row in place.
  @inline(__always)
  private static func row8(_ r: UnsafeMutablePointer<Int16>) {
    if r[1] == 0 && r[2] == 0 && r[3] == 0 && r[4] == 0 && r[5] == 0 && r[6] == 0 && r[7] == 0 {
      let dc = Int16(truncatingIfNeeded: Int32(r[0]) &<< 3)
      for i in 0..<8 { r[i] = dc }
      return
    }
    let s0 = Int32(r[0]), s1 = Int32(r[1]), s2 = Int32(r[2]), s3 = Int32(r[3])
    let s4 = Int32(r[4]), s5 = Int32(r[5]), s6 = Int32(r[6]), s7 = Int32(r[7])
    let base = w4 &* s0 &+ (1 << 10)
    let a0 = base &+ w2 &* s2 &+ w4 &* s4 &+ w6 &* s6
    let a1 = base &+ w6 &* s2 &- w4 &* s4 &- w2 &* s6
    let a2 = base &- w6 &* s2 &- w4 &* s4 &+ w2 &* s6
    let a3 = base &- w2 &* s2 &+ w4 &* s4 &- w6 &* s6
    let b0 = w1 &* s1 &+ w3 &* s3 &+ w5 &* s5 &+ w7 &* s7
    let b1 = w3 &* s1 &- w7 &* s3 &- w1 &* s5 &- w5 &* s7
    let b2 = w5 &* s1 &- w1 &* s3 &+ w7 &* s5 &+ w3 &* s7
    let b3 = w7 &* s1 &- w5 &* s3 &+ w3 &* s5 &- w1 &* s7
    r[0] = Int16(truncatingIfNeeded: (a0 &+ b0) &>> 11); r[7] = Int16(truncatingIfNeeded: (a0 &- b0) &>> 11)
    r[1] = Int16(truncatingIfNeeded: (a1 &+ b1) &>> 11); r[6] = Int16(truncatingIfNeeded: (a1 &- b1) &>> 11)
    r[2] = Int16(truncatingIfNeeded: (a2 &+ b2) &>> 11); r[5] = Int16(truncatingIfNeeded: (a2 &- b2) &>> 11)
    r[3] = Int16(truncatingIfNeeded: (a3 &+ b3) &>> 11); r[4] = Int16(truncatingIfNeeded: (a3 &- b3) &>> 11)
  }

  /// One 8-point column (stride 8): the eight results, before the final 20-bit shift is applied.
  @inline(__always)
  private static func column8(_ c: UnsafePointer<Int16>) -> SIMD8<Int32> {
    let s0 = Int32(c[0]), s1 = Int32(c[8]), s2 = Int32(c[16]), s3 = Int32(c[24])
    let s4 = Int32(c[32]), s5 = Int32(c[40]), s6 = Int32(c[48]), s7 = Int32(c[56])
    let base = w4 &* (s0 &+ 32)
    let a0 = base &+ w2 &* s2 &+ w4 &* s4 &+ w6 &* s6
    let a1 = base &+ w6 &* s2 &- w4 &* s4 &- w2 &* s6
    let a2 = base &- w6 &* s2 &- w4 &* s4 &+ w2 &* s6
    let a3 = base &- w2 &* s2 &+ w4 &* s4 &- w6 &* s6
    let b0 = w1 &* s1 &+ w3 &* s3 &+ w5 &* s5 &+ w7 &* s7
    let b1 = w3 &* s1 &- w7 &* s3 &- w1 &* s5 &- w5 &* s7
    let b2 = w5 &* s1 &- w1 &* s3 &+ w7 &* s5 &+ w3 &* s7
    let b3 = w7 &* s1 &- w5 &* s3 &+ w3 &* s5 &- w1 &* s7
    let v = SIMD8<Int32>(a0 &+ b0, a1 &+ b1, a2 &+ b2, a3 &+ b3, a3 &- b3, a2 &- b2, a1 &- b1, a0 &- b0)
    return v &>> 20
  }

  /// One 4-point row in place (the first four entries).
  @inline(__always)
  private static func row4(_ r: UnsafeMutablePointer<Int16>) {
    let a0 = Int32(r[0]), a1 = Int32(r[1]), a2 = Int32(r[2]), a3 = Int32(r[3])
    let e0 = (a0 &+ a2) &* r3 &+ (1 << 10), e2 = (a0 &- a2) &* r3 &+ (1 << 10)
    let o1 = a1 &* r1 &+ a3 &* r2, o3 = a1 &* r2 &- a3 &* r1
    r[0] = Int16(truncatingIfNeeded: (e0 &+ o1) &>> 11)
    r[1] = Int16(truncatingIfNeeded: (e2 &+ o3) &>> 11)
    r[2] = Int16(truncatingIfNeeded: (e2 &- o3) &>> 11)
    r[3] = Int16(truncatingIfNeeded: (e0 &- o1) &>> 11)
  }

  /// One 4-point column (rows 0–3, stride 8): the four results.
  @inline(__always)
  private static func column4(_ c: UnsafePointer<Int16>) -> SIMD4<Int32> {
    let a0 = Int32(c[0]), a1 = Int32(c[8]), a2 = Int32(c[16]), a3 = Int32(c[24])
    let e0 = (a0 &+ a2) &* c3 &+ (1 << 16), e2 = (a0 &- a2) &* c3 &+ (1 << 16)
    let o1 = a1 &* c1 &+ a3 &* c2, o3 = a1 &* c2 &- a3 &* c1
    return SIMD4<Int32>(e0 &+ o1, e2 &+ o3, e2 &- o3, e0 &- o1) &>> 17
  }

  @inline(__always)
  private static func addColumn<V: SIMD>(_ v: V, to dst: UnsafeMutablePointer<UInt8>, stride: Int)
    where V.Scalar == Int32 {
    for i in 0..<v.scalarCount { dst[i * stride] = UInt8(clamping: Int32(dst[i * stride]) &+ v[i]) }
  }

  /// Inverse 8x8 in place (intra blocks; the result is the signed reconstruction).
  static func inverse8x8(_ block: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_vc1_legacy_itx8x8(block) } else { inverse8x8Reference(block) }
  }

  static func inverse8x8Reference(_ block: UnsafeMutablePointer<Int16>) {
    for r in 0..<8 { row8(block + r * 8) }
    for c in 0..<8 {
      let v = column8(block + c)
      for i in 0..<8 { block[c + i * 8] = Int16(truncatingIfNeeded: v[i]) }
    }
  }

  /// Adds the inverse of the [w]x[h] block at [block] (stride 8) to [dst].
  static func add(_ block: UnsafeMutablePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int,
                  w: Int, h: Int) {
    if NativeSimd.enabled && w == 8 && h == 8 { dovo_vc1_legacy_add8x8(block, dst, stride) } else {
      addReference(block, to: dst, stride: stride, w: w, h: h)
    }
  }

  static func addReference(_ block: UnsafeMutablePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int,
                           w: Int, h: Int) {
    switch (w, h) {
    case (8, 8):
      for r in 0..<8 { row8(block + r * 8) }
      for c in 0..<8 { addColumn(column8(block + c), to: dst + c, stride: stride) }
    case (8, 4):
      for r in 0..<4 { row8(block + r * 8) }
      for c in 0..<8 { addColumn(column4(block + c), to: dst + c, stride: stride) }
    case (4, 8):
      for r in 0..<8 { row4(block + r * 8) }
      for c in 0..<4 { addColumn(column8(block + c), to: dst + c, stride: stride) }
    default:
      for r in 0..<4 { row4(block + r * 8) }
      for c in 0..<4 { addColumn(column4(block + c), to: dst + c, stride: stride) }
    }
  }
}
