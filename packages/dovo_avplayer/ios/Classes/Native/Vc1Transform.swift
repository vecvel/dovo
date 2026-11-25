// OWNER: NAT-06
//
// The VC-1 inverse transforms (SMPTE 421M 8.1.4): 8x8, 8x4, 4x8 and 4x4 integer transforms on
// natural-order coefficient blocks (row * 8 + column, stride 8). Rows are transformed first
// (rounding +4, shift 3), then columns (rounding +64, shift 7, and +1 for the lower half of an
// 8-point column), the second pass eight columns at a time in SIMD.

import Foundation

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
  static func inverse8x8(_ block: UnsafeMutablePointer<Int16>) {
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
  static func inverse8x4(_ block: UnsafeMutablePointer<Int16>) {
    var tmp = (Row8.zero, Row8.zero, Row8.zero, Row8.zero)
    withUnsafeMutableBytes(of: &tmp) { raw in
      let t = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
      for r in 0..<4 where !isZero(block + r * 8, 8) { row8(block + r * 8, t + r * 8) }
    }
    let out = column4(tmp)
    store8(out.0, block); store8(out.1, block + 8); store8(out.2, block + 16); store8(out.3, block + 24)
  }

  /// Inverse 4x8 (4 wide, 8 tall) in place at [block] (stride 8).
  static func inverse4x8(_ block: UnsafeMutablePointer<Int16>) {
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
  static func inverse4x4(_ block: UnsafeMutablePointer<Int16>) {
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
    let b = SIMD8<Int32>(repeating: bias)
    for y in 0..<8 {
      let r = SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(block + y * blockStride).loadUnaligned(as: SIMD8<Int16>.self))
      let v = (r &+ b).clamped(lowerBound: .zero, upperBound: SIMD8(repeating: 255))
      UnsafeMutableRawPointer(dst + y * stride).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: v), as: SIMD8<UInt8>.self)
    }
  }
}
