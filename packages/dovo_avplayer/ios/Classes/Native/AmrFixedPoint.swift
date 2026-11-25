// The fixed-point arithmetic the AMR speech codecs are defined in (docs/v1.2/player/NATIVE_ENGINE.md,
// audio formats). 3GPP TS 26.073 (narrowband) and TS 26.173 (wideband) specify their decoders as
// bit-exact programs over 16-bit samples and 32-bit accumulators that saturate instead of wrapping;
// every operation here keeps those rules, so Dovo's decoders produce the very samples the standard
// does. The helpers are written once and shared by both decoders through `AmrFixedPoint`.
//
// Naming: Q15 values are Int16 fractions (32767 ≈ 1.0); "wide" values are Int32 accumulators.

import Foundation

/// Saturating 16/32-bit arithmetic; types that decode AMR adopt it to call the helpers unqualified.
protocol AmrFixedPoint {}

extension AmrFixedPoint {
  // MARK: 16-bit

  @inline(__always) func sat(_ v: Int32) -> Int16 {
    v > 32767 ? 32767 : (v < -32768 ? -32768 : Int16(v))
  }

  @inline(__always) func plus(_ a: Int16, _ b: Int16) -> Int16 { sat(Int32(a) + Int32(b)) }
  @inline(__always) func minus(_ a: Int16, _ b: Int16) -> Int16 { sat(Int32(a) - Int32(b)) }

  /// a·b in Q15 (floor), saturating the one overflowing case (−1 · −1).
  @inline(__always) func frac(_ a: Int16, _ b: Int16) -> Int16 { sat((Int32(a) * Int32(b)) >> 15) }
  /// a·b in Q15, rounded.
  @inline(__always) func fracRounded(_ a: Int16, _ b: Int16) -> Int16 { sat((Int32(a) * Int32(b) + 0x4000) >> 15) }

  @inline(__always) func abs16(_ a: Int16) -> Int16 { a == .min ? .max : (a < 0 ? -a : a) }
  @inline(__always) func negated(_ a: Int16) -> Int16 { a == .min ? .max : -a }

  /// a·2^n, saturating; a negative n shifts right.
  @inline(__always) func up(_ a: Int16, _ n: Int) -> Int16 {
    if n < 0 { return down(a, min(-n, 16)) }
    if a == 0 { return 0 }
    if n > 15 { return a > 0 ? .max : .min }
    return sat(Int32(a) << Int32(n))
  }

  /// a·2^−n (arithmetic); a negative n shifts left with saturation.
  @inline(__always) func down(_ a: Int16, _ n: Int) -> Int16 {
    if n < 0 { return up(a, min(-n, 16)) }
    if n >= 15 { return a < 0 ? -1 : 0 }
    return a >> Int16(n)
  }

  /// a·2^−n rounded to nearest.
  @inline(__always) func downRounded(_ a: Int16, _ n: Int) -> Int16 {
    if n > 15 { return 0 }
    var r = down(a, n)
    if n > 0, (Int32(a) >> Int32(n - 1)) & 1 != 0 { r &+= 1 }
    return r
  }

  /// Left shifts that keep a non-zero value normalized (in [0.5, 1) or [−1, −0.5)).
  @inline(__always) func headroom16(_ a: Int16) -> Int {
    if a == 0 { return 0 }
    if a == -1 { return 15 }
    let v = a < 0 ? ~a : a
    return v.leadingZeroBitCount - 1
  }

  /// num/den in Q15 for 0 ≤ num ≤ den (equal gives 32767); out-of-range inputs clamp.
  @inline(__always) func ratio(_ num: Int16, _ den: Int16) -> Int16 {
    if num <= 0 { return 0 }
    if den <= 0 || num >= den { return .max }
    return Int16((Int32(num) << 15) / Int32(den))
  }

  // MARK: 32-bit

  @inline(__always) func sat32(_ v: Int64) -> Int32 {
    v > Int64(Int32.max) ? .max : (v < Int64(Int32.min) ? .min : Int32(v))
  }

  /// 2·a·b, saturating −1 · −1.
  @inline(__always) func wide(_ a: Int16, _ b: Int16) -> Int32 {
    (a == .min && b == .min) ? .max : Int32(a) * Int32(b) << 1
  }

  @inline(__always) func plus32(_ a: Int32, _ b: Int32) -> Int32 { sat32(Int64(a) + Int64(b)) }
  @inline(__always) func minus32(_ a: Int32, _ b: Int32) -> Int32 { sat32(Int64(a) - Int64(b)) }
  /// s + 2·a·b
  @inline(__always) func acc(_ s: Int32, _ a: Int16, _ b: Int16) -> Int32 { plus32(s, wide(a, b)) }
  /// s − 2·a·b
  @inline(__always) func dec(_ s: Int32, _ a: Int16, _ b: Int16) -> Int32 { minus32(s, wide(a, b)) }

  @inline(__always) func abs32(_ a: Int32) -> Int32 { a == .min ? .max : (a < 0 ? -a : a) }

  /// a·2^n, saturating; a negative n shifts right.
  @inline(__always) func up32(_ a: Int32, _ n: Int) -> Int32 {
    if n <= 0 { return down32(a, min(-n, 32)) }
    if a == 0 { return 0 }
    if n >= 32 { return a > 0 ? .max : .min }
    return sat32(Int64(a) << Int64(n))
  }

  /// a·2^−n (arithmetic); a negative n shifts left with saturation.
  @inline(__always) func down32(_ a: Int32, _ n: Int) -> Int32 {
    if n < 0 { return up32(a, min(-n, 32)) }
    if n >= 31 { return a < 0 ? -1 : 0 }
    return a >> Int32(n)
  }

  /// a·2^−n rounded to nearest.
  @inline(__always) func down32Rounded(_ a: Int32, _ n: Int) -> Int32 {
    if n > 31 { return 0 }
    var r = down32(a, n)
    if n > 0, (a >> Int32(n - 1)) & 1 != 0 { r &+= 1 }
    return r
  }

  /// The upper half after adding one half of its last bit (saturating).
  @inline(__always) func rounded(_ s: Int32) -> Int16 { Int16(truncatingIfNeeded: plus32(s, 0x8000) >> 16) }
  @inline(__always) func high(_ s: Int32) -> Int16 { Int16(truncatingIfNeeded: s >> 16) }
  @inline(__always) func low(_ s: Int32) -> Int16 { Int16(truncatingIfNeeded: s) }

  @inline(__always) func headroom32(_ a: Int32) -> Int {
    if a == 0 { return 0 }
    if a == -1 { return 31 }
    let v = a < 0 ? ~a : a
    return v.leadingZeroBitCount - 1
  }

  // MARK: Double precision (a 32-bit value as a high word and a 15-bit low word)

  @inline(__always) func split(_ s: Int32) -> (hi: Int16, lo: Int16) {
    let hi = high(s)
    return (hi, Int16(truncatingIfNeeded: (s >> 1) - (Int32(hi) << 15)))
  }

  @inline(__always) func join(_ hi: Int16, _ lo: Int16) -> Int32 { acc(Int32(hi) << 16, lo, 1) }

  /// (hi, lo) · n
  @inline(__always) func times(_ hi: Int16, _ lo: Int16, _ n: Int16) -> Int32 {
    acc(wide(hi, n), frac(lo, n), 1)
  }

  /// (hi1, lo1) · (hi2, lo2)
  @inline(__always) func times(_ hi1: Int16, _ lo1: Int16, _ hi2: Int16, _ lo2: Int16) -> Int32 {
    acc(acc(wide(hi1, hi2), frac(hi1, lo2), 1), frac(lo1, hi2), 1)
  }

  // MARK: Table-driven functions

  /// A linear interpolation in a 16-bit grid: grid[i] − (grid[i] − grid[i + 1])·a, a in Q15.
  @inline(__always) private func gridStep(_ grid: [Int16], _ i: Int, _ a: Int16) -> Int32 {
    let i = max(0, min(i, grid.count - 2))
    return dec(Int32(grid[i]) << 16, minus(grid[i], grid[i + 1]), a)
  }

  /// log2 of a normalized x (shifted left by [shift] already): integer and Q15 fractional parts.
  func log2Normalized(_ x: Int32, shift: Int) -> (exp: Int16, frac: Int16) {
    if x <= 0 { return (0, 0) }
    let i = Int(high(x >> 9)) - 32
    let a = low(x >> 10) & 0x7FFF
    return (Int16(30 - shift), high(gridStep(AmrTables.log2, i, a)))
  }

  func log2Of(_ x: Int32) -> (exp: Int16, frac: Int16) {
    let shift = headroom32(x)
    return log2Normalized(up32(x, shift), shift: shift)
  }

  /// 2^(exp + frac) for an integer part 0...30 and a Q15 fraction.
  func pow2Of(_ exp: Int16, _ frac: Int16) -> Int32 {
    let x = wide(frac, 32)
    let i = Int(high(x))
    let a = low(x >> 1) & 0x7FFF
    return down32Rounded(gridStep(AmrTables.pow2, i, a), 30 - Int(exp))
  }

  /// 1/sqrt(x) for x > 0 in Q31 terms (narrowband form); 0x3FFFFFFF for x ≤ 0.
  func inverseSqrt(_ x: Int32) -> Int32 {
    if x <= 0 { return 0x3FFF_FFFF }
    let shift = headroom32(x)
    var v = up32(x, shift)
    var e = 30 - shift
    if e & 1 == 0 { v = down32(v, 1) }
    e = (e >> 1) + 1
    let i = Int(high(v >> 9)) - 16
    let a = low(v >> 10) & 0x7FFF
    return down32(gridStep(AmrTables.inverseSqrt, i, a), e)
  }

  /// sqrt(x) of a Q31 value with an even pre-shift: (root, shift); the caller shifts the root back.
  func sqrtWithShift(_ x: Int32) -> (root: Int32, shift: Int16) {
    if x <= 0 { return (0, 0) }
    let e = headroom32(x) & ~1
    let v = up32(x, e)
    let i = Int(high(v >> 9)) - 16
    let a = low(v >> 10) & 0x7FFF
    return (gridStep(AmrTables.sqrt, i, a), Int16(e))
  }

  /// 1/sqrt(frac·2^exp) for a normalized fraction, returned the same way (wideband form).
  func inverseSqrtNormalized(_ value: inout Int32, _ exp: inout Int16) {
    if value <= 0 {
      exp = 0
      value = 0x7FFF_FFFF
      return
    }
    if exp & 1 == 1 { value = down32(value, 1) }
    exp = negated(down(minus(exp, 1), 1))
    let i = Int(high(value >> 9)) - 16
    let a = low(value >> 10) & 0x7FFF
    value = gridStep(AmrTables.inverseSqrt, i, a)
  }

  /// 1/sqrt(x) in Q31 (wideband form).
  func inverseSqrtWide(_ x: Int32) -> Int32 {
    let shift = headroom32(x)
    var v = up32(x, shift)
    var e = Int16(31 - shift)
    inverseSqrtNormalized(&v, &e)
    return up32(v, Int(e))
  }

  /// Σ x·y (plus one, so it is never zero), normalized: (value, exponent 0...30).
  func normalizedDot(_ x: UnsafePointer<Int16>, _ y: UnsafePointer<Int16>, _ n: Int) -> (value: Int32, exp: Int16) {
    var s: Int32 = 1
    for i in 0..<n { s = acc(s, x[i], y[i]) }
    let shift = headroom32(s)
    return (up32(s, shift), Int16(30 - shift))
  }

  func normalizedDot(_ x: [Int16], _ y: [Int16], _ n: Int) -> (value: Int32, exp: Int16) {
    x.withUnsafeBufferPointer { xp in y.withUnsafeBufferPointer { yp in normalizedDot(xp.baseAddress!, yp.baseAddress!, n) } }
  }
}
