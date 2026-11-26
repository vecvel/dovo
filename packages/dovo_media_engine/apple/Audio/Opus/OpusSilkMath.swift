// OWNER: NAT-09
//
// Integer arithmetic of the Opus SILK layer (RFC 6716 section 4.2). SILK decoding is bit-exact by
// definition, so every product, shift and saturation here follows the RFC's fixed-point rules,
// including where 32-bit values wrap. Plus the LSF to LPC conversion and the stability checks that
// the decoder and its loss concealment share.

// MARK: Fixed-point primitives

/// (int16)a × (int16)b.
@inline(__always) func silkMulBB(_ a: Int32, _ b: Int32) -> Int32 {
  Int32(Int16(truncatingIfNeeded: a)) &* Int32(Int16(truncatingIfNeeded: b))
}

/// a + (int16)b × (int16)c.
@inline(__always) func silkMlaBB(_ a: Int32, _ b: Int32, _ c: Int32) -> Int32 { a &+ silkMulBB(b, c) }

/// (a × (int16)b) >> 16.
@inline(__always) func silkMulWB(_ a: Int32, _ b: Int32) -> Int32 {
  Int32(truncatingIfNeeded: (Int64(a) * Int64(Int16(truncatingIfNeeded: b))) >> 16)
}

/// a + (b × (int16)c) >> 16.
@inline(__always) func silkMlaWB(_ a: Int32, _ b: Int32, _ c: Int32) -> Int32 { a &+ silkMulWB(b, c) }

/// (a × b) >> 16.
@inline(__always) func silkMulWW(_ a: Int32, _ b: Int32) -> Int32 {
  Int32(truncatingIfNeeded: (Int64(a) * Int64(b)) >> 16)
}

/// a + (b × c) >> 16.
@inline(__always) func silkMlaWW(_ a: Int32, _ b: Int32, _ c: Int32) -> Int32 { a &+ silkMulWW(b, c) }

/// (a >> 16) × (b >> 16).
@inline(__always) func silkMulTT(_ a: Int32, _ b: Int32) -> Int32 { (a >> 16) &* (b >> 16) }

/// (a × b) >> 32.
@inline(__always) func silkMulMM(_ a: Int32, _ b: Int32) -> Int32 {
  Int32(truncatingIfNeeded: (Int64(a) * Int64(b)) >> 32)
}

@inline(__always) func silkShiftLeft(_ a: Int32, _ s: Int) -> Int32 {
  Int32(bitPattern: UInt32(bitPattern: a) << UInt32(s))
}

/// a >> s rounded to nearest (s ≥ 1).
@inline(__always) func silkShiftRound(_ a: Int32, _ s: Int) -> Int32 {
  s == 1 ? (a >> 1) &+ (a & 1) : ((a >> Int32(s - 1)) &+ 1) >> 1
}

@inline(__always) func silkShiftRound64(_ a: Int64, _ s: Int) -> Int64 {
  s == 1 ? (a >> 1) &+ (a & 1) : ((a >> Int64(s - 1)) &+ 1) >> 1
}

@inline(__always) func silkSat16(_ a: Int32) -> Int32 { min(max(a, -32768), 32767) }

@inline(__always) func silkLimit(_ a: Int32, _ l1: Int32, _ l2: Int32) -> Int32 {
  l1 > l2 ? (a > l1 ? l1 : (a < l2 ? l2 : a)) : (a > l2 ? l2 : (a < l1 ? l1 : a))
}

@inline(__always) func silkShiftLeftSat(_ a: Int32, _ s: Int) -> Int32 {
  silkShiftLeft(silkLimit(a, Int32.min >> Int32(s), Int32.max >> Int32(s)), s)
}

@inline(__always) func silkAddSat(_ a: Int32, _ b: Int32) -> Int32 {
  let (sum, overflow) = a.addingReportingOverflow(b)
  return overflow ? (a < 0 ? Int32.min : Int32.max) : sum
}

@inline(__always) func silkSubSat(_ a: Int32, _ b: Int32) -> Int32 {
  let (difference, overflow) = a.subtractingReportingOverflow(b)
  return overflow ? (a < 0 ? Int32.min : Int32.max) : difference
}

@inline(__always) func silkAbs(_ a: Int32) -> Int32 { a > 0 ? a : 0 &- a }

@inline(__always) func silkClz(_ a: Int32) -> Int { a == 0 ? 32 : UInt32(bitPattern: a).leadingZeroBitCount }

/// Integer division that never traps (a damaged stream can divide by zero or overflow).
@inline(__always) func silkDiv(_ a: Int32, _ b: Int32) -> Int32 {
  if b == 0 { return 0 }
  if b == -1 { return 0 &- a }
  return a / b
}

/// The linear congruential generator of the excitation and the concealment.
@inline(__always) func silkRandom(_ seed: Int32) -> Int32 { 907_633_515 &+ seed &* 196_314_165 }

/// Leading zeros and the 7 bits after the leading one.
@inline(__always) func silkClzFraction(_ a: Int32) -> (Int32, Int32) {
  let zeros = silkClz(a)
  let x = UInt32(bitPattern: a)
  let rotation = 24 - zeros
  let rotated: UInt32
  if rotation == 0 {
    rotated = x
  } else if rotation < 0 {
    rotated = x << UInt32(-rotation) | x >> UInt32(32 + rotation)
  } else {
    rotated = x << UInt32(32 - rotation) | x >> UInt32(rotation)
  }
  return (Int32(zeros), Int32(bitPattern: rotated) & 0x7F)
}

/// An approximate square root.
func silkSqrtApprox(_ x: Int32) -> Int32 {
  guard x > 0 else { return 0 }
  let (lz, fraction) = silkClzFraction(x)
  var y: Int32 = lz & 1 != 0 ? 32768 : 46214
  y >>= lz >> 1
  return silkMlaWB(y, y, silkMulBB(213, fraction))
}

/// About (1 << q) / b.
func silkInverse(_ b: Int32, _ q: Int) -> Int32 {
  let headroom = silkClz(silkAbs(b)) - 1
  let normalized = silkShiftLeft(b, headroom)
  let inverse = silkDiv(Int32.max >> 2, normalized >> 16)
  var result = silkShiftLeft(inverse, 16)
  let error = silkShiftLeft((1 << 29) &- silkMulWB(normalized, inverse), 3)
  result = silkMlaWW(result, error, inverse)
  let shift = 61 - headroom - q
  if shift <= 0 { return silkShiftLeftSat(result, -shift) }
  return shift < 32 ? result >> Int32(shift) : 0
}

/// About (a << q) / b.
func silkDivide(_ a: Int32, _ b: Int32, _ q: Int) -> Int32 {
  let aHeadroom = silkClz(silkAbs(a)) - 1
  var aNormalized = silkShiftLeft(a, aHeadroom)
  let bHeadroom = silkClz(silkAbs(b)) - 1
  let bNormalized = silkShiftLeft(b, bHeadroom)
  let inverse = silkDiv(Int32.max >> 2, bNormalized >> 16)
  var result = silkMulWB(aNormalized, inverse)
  aNormalized = aNormalized &- silkShiftLeft(silkMulMM(bNormalized, result), 3)
  result = silkMlaWB(result, aNormalized, inverse)
  let shift = 29 + aHeadroom - bHeadroom - q
  if shift < 0 { return silkShiftLeftSat(result, -shift) }
  return shift < 32 ? result >> Int32(shift) : 0
}

/// 2^(x / 128), piecewise parabolic.
func silkLog2Lin(_ x: Int32) -> Int32 {
  if x < 0 { return 0 }
  if x >= 3967 { return Int32.max }
  var out = silkShiftLeft(1, Int(x >> 7))
  let fraction = x & 0x7F
  let curve = silkMlaWB(fraction, silkMulBB(fraction, 128 - fraction), -174)
  if x < 2048 {
    out = out &+ ((out &* curve) >> 7)
  } else {
    out = out &+ (out >> 7) &* curve
  }
  return out
}

/// Energy of [x] with a shift that keeps it in 31 bits (the result and the shift).
func silkEnergy(_ x: UnsafePointer<Int16>, _ count: Int) -> (Int32, Int) {
  func pass(_ shift: Int, start: UInt32) -> UInt32 {
    var energy = start
    var i = 0
    while i < count - 1 {
      var t = UInt32(bitPattern: Int32(x[i]) &* Int32(x[i]))
      t = t &+ UInt32(bitPattern: Int32(x[i + 1]) &* Int32(x[i + 1]))
      energy = energy &+ (t >> UInt32(shift))
      i += 2
    }
    if i < count {
      energy = energy &+ (UInt32(bitPattern: Int32(x[i]) &* Int32(x[i])) >> UInt32(shift))
    }
    return energy
  }
  var shift = 31 - silkClz(Int32(count))
  let first = Int32(bitPattern: pass(shift, start: UInt32(count)))
  shift = max(0, shift + 3 - silkClz(first))
  return (Int32(bitPattern: pass(shift, start: 0)), shift)
}

// MARK: LPC filters

enum SilkLpc {
  /// Bandwidth expansion of int16 coefficients (rounded, as the RFC requires for stability).
  static func expand(_ a: inout [Int32], order: Int, chirp: Int32) {
    var chirp = chirp
    let step = chirp &- 65536
    for i in 0..<(order - 1) {
      a[i] = Int32(Int16(truncatingIfNeeded: silkShiftRound(chirp &* a[i], 16)))
      chirp = chirp &+ silkShiftRound(chirp &* step, 16)
    }
    a[order - 1] = Int32(Int16(truncatingIfNeeded: silkShiftRound(chirp &* a[order - 1], 16)))
  }

  /// Bandwidth expansion of 32-bit coefficients.
  static func expand32(_ a: inout [Int32], order: Int, chirp: Int32) {
    var chirp = chirp
    let step = chirp &- 65536
    for i in 0..<(order - 1) {
      a[i] = silkMulWW(chirp, a[i])
      chirp = chirp &+ silkShiftRound(chirp &* step, 16)
    }
    a[order - 1] = silkMulWW(chirp, a[order - 1])
  }

  /// The inverse prediction gain of Q12 coefficients in Q30, or 0 when the filter is unstable.
  static func inverseGain(_ a: [Int32], order: Int) -> Int32 {
    var work = [Int32](repeating: 0, count: 16)
    var dc: Int32 = 0
    for k in 0..<order {
      dc = dc &+ a[k]
      work[k] = silkShiftLeft(a[k], 12)
    }
    if dc >= 4096 { return 0 }
    let limit: Int32 = 16_773_022 // 0.99975 in Q24
    let minimum: Int32 = 107_374 // 1 / 1e4 in Q30
    var gain: Int32 = 1 << 30
    var k = order - 1
    while k > 0 {
      if work[k] > limit || work[k] < -limit { return 0 }
      let rc = 0 &- silkShiftLeft(work[k], 7)
      let rcMult1 = (1 << 30) &- silkMulMM(rc, rc)
      gain = silkShiftLeft(silkMulMM(gain, rcMult1), 2)
      if gain < minimum { return 0 }
      let mult2Q = 32 - silkClz(silkAbs(rcMult1))
      let rcMult2 = silkInverse(rcMult1, mult2Q + 30)
      for n in 0..<((k + 1) >> 1) {
        let t1 = work[n], t2 = work[k - n - 1]
        let p1 = Int32(truncatingIfNeeded: silkShiftRound64(Int64(t2) * Int64(rc), 31))
        let v1 = silkShiftRound64(Int64(silkSubSat(t1, p1)) * Int64(rcMult2), mult2Q)
        if v1 > Int64(Int32.max) || v1 < Int64(Int32.min) { return 0 }
        work[n] = Int32(v1)
        let p2 = Int32(truncatingIfNeeded: silkShiftRound64(Int64(t1) * Int64(rc), 31))
        let v2 = silkShiftRound64(Int64(silkSubSat(t2, p2)) * Int64(rcMult2), mult2Q)
        if v2 > Int64(Int32.max) || v2 < Int64(Int32.min) { return 0 }
        work[k - n - 1] = Int32(v2)
      }
      k -= 1
    }
    if work[0] > limit || work[0] < -limit { return 0 }
    let rc = 0 &- silkShiftLeft(work[0], 7)
    let rcMult1 = (1 << 30) &- silkMulMM(rc, rc)
    gain = silkShiftLeft(silkMulMM(gain, rcMult1), 2)
    return gain < minimum ? 0 : gain
  }

  private static let order16: [Int] = [0, 15, 8, 7, 4, 11, 12, 3, 2, 13, 10, 5, 6, 9, 14, 1]
  private static let order10: [Int] = [0, 9, 6, 3, 4, 5, 8, 1, 2, 7]

  private static func polynomial(_ out: inout [Int32], _ cosines: [Int32], start: Int, half: Int) {
    out[0] = 1 << 16
    out[1] = 0 &- cosines[start]
    for k in 1..<half {
      let f = Int64(cosines[start + 2 * k])
      out[k + 1] = silkShiftLeft(out[k - 1], 1) &- Int32(truncatingIfNeeded: silkShiftRound64(f * Int64(out[k]), 16))
      var n = k
      while n > 1 {
        out[n] = out[n] &+ out[n - 2] &- Int32(truncatingIfNeeded: silkShiftRound64(f * Int64(out[n - 1]), 16))
        n -= 1
      }
      out[1] = out[1] &- Int32(truncatingIfNeeded: f)
    }
  }

  /// Q12 prediction coefficients from Q15 normalised LSFs (order 10 or 16), stabilised.
  static func fromLsf(_ lsf: [Int32], order d: Int) -> [Int32] {
    let ordering = d == 16 ? order16 : order10
    let table = OpusTables.silkLsfCosine
    var cosines = [Int32](repeating: 0, count: 16)
    for k in 0..<d {
      let whole = Int(lsf[k] >> 8)
      let fraction = lsf[k] - Int32(whole << 8)
      let value = table[whole]
      let delta = table[whole + 1] - value
      cosines[ordering[k]] = silkShiftRound(silkShiftLeft(value, 8) &+ delta &* fraction, 4)
    }
    let half = d >> 1
    var p = [Int32](repeating: 0, count: 9), q = [Int32](repeating: 0, count: 9)
    polynomial(&p, cosines, start: 0, half: half)
    polynomial(&q, cosines, start: 1, half: half)
    var a32 = [Int32](repeating: 0, count: d)
    for k in 0..<half {
      let pt = p[k + 1] &+ p[k]
      let qt = q[k + 1] &- q[k]
      a32[k] = 0 &- qt &- pt
      a32[d - k - 1] = qt &- pt
    }
    var a = fit(&a32, order: d)
    var i = 0
    while inverseGain(a, order: d) == 0 && i < 16 {
      expand32(&a32, order: d, chirp: 65536 &- silkShiftLeft(2, i))
      for k in 0..<d { a[k] = Int32(Int16(truncatingIfNeeded: silkShiftRound(a32[k], 5))) }
      i += 1
    }
    return a
  }

  /// Q17 coefficients brought into int16 Q12 (limited by bandwidth expansion, then clipped).
  private static func fit(_ a: inout [Int32], order d: Int) -> [Int32] {
    var out = [Int32](repeating: 0, count: d)
    var round = 0
    while round < 10 {
      var maxAbs: Int32 = 0, index = 0
      for k in 0..<d {
        let v = silkAbs(a[k])
        if v > maxAbs {
          maxAbs = v
          index = k
        }
      }
      maxAbs = silkShiftRound(maxAbs, 5)
      guard maxAbs > 32767 else { break }
      maxAbs = min(maxAbs, 163_838)
      let chirp = 65470 &- silkDiv(silkShiftLeft(maxAbs &- 32767, 14), (maxAbs &* Int32(index + 1)) >> 2)
      expand32(&a, order: d, chirp: chirp)
      round += 1
    }
    if round == 10 {
      for k in 0..<d {
        out[k] = silkSat16(silkShiftRound(a[k], 5))
        a[k] = silkShiftLeft(out[k], 5)
      }
    } else {
      for k in 0..<d { out[k] = Int32(Int16(truncatingIfNeeded: silkShiftRound(a[k], 5))) }
    }
    return out
  }

  /// The LPC residual of [input] (int16 in, int16 out; the first [order] outputs are 0).
  static func analysis(_ out: UnsafeMutablePointer<Int16>, _ input: UnsafePointer<Int16>, _ a: [Int32],
                       length: Int, order: Int) {
    for ix in order..<length {
      var sum: Int32 = 0
      for j in 0..<order { sum = sum &+ Int32(input[ix - 1 - j]) &* Int32(Int16(truncatingIfNeeded: a[j])) }
      sum = silkShiftLeft(Int32(input[ix]), 12) &- sum
      out[ix] = Int16(silkSat16(silkShiftRound(sum, 12)))
    }
    for i in 0..<order { out[i] = 0 }
  }
}
