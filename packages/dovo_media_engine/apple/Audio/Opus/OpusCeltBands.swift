// OWNER: NAT-09
//
// The band layer of Dovo's Opus decoder (CELT, RFC 6716 sections 4.3.2 to 4.3.6): coarse, fine and
// final band energies, the bit allocation, the pyramid vector quantiser (PVQ) with its recursive
// band splitting, folding, spreading, time-frequency changes and stereo coupling, and anti-collapse.
// Every integer decision (allocation, splits, pulse counts) is exact; the shape arithmetic is float.

import Foundation

enum CeltMode {
  static let bands = 21
  static let eBands: [Int] = OpusTables.celtBands.map(Int.init)
  static let logN: [Int] = OpusTables.celtLogN.map(Int.init)
  static let cacheIndex: [Int] = OpusTables.celtCacheIndex.map(Int.init)
  static let cacheBits: [UInt8] = OpusTables.celtCacheBits
  static let cacheCaps: [UInt8] = OpusTables.celtCacheCaps
  static let allocation: [Int] = OpusTables.celtAllocation.map(Int.init)
  static let means: [Float] = OpusTables.celtMeans
}

/// 2^x as the reference float decoder approximates it (a cubic on the fraction plus the exponent).
@inline(__always) func celtExp2(_ x: Float) -> Float {
  // Below 2^-50 (or not a number, from a damaged stream) is silence; above 2^64 never occurs.
  guard x >= -50 else { return 0 }
  let whole = Int32(floor(min(x, 64)))
  let fraction = x - Float(whole)
  let r: Float = 0.99992522 + fraction * (0.69583354 + fraction * (0.22606716 + 0.078024523 * fraction))
  return Float(bitPattern: (r.bitPattern &+ (UInt32(bitPattern: whole) << 23)) & 0x7FFF_FFFF)
}

@inline(__always) func celtRandom(_ seed: UInt32) -> UInt32 { 1_664_525 &* seed &+ 1_013_904_223 }

/// x · y / 2^15 rounded, as 16-bit fractions.
@inline(__always) private func fracMul16(_ a: Int, _ b: Int) -> Int {
  (16384 + Int(Int32(Int16(truncatingIfNeeded: a)) * Int32(Int16(truncatingIfNeeded: b)))) >> 15
}

private func bitexactCos(_ x: Int) -> Int {
  let t = (4096 + x * x) >> 13
  let x2 = (32767 - t) + fracMul16(t, -7651 + fracMul16(t, 8277 + fracMul16(-626, t)))
  return 1 + x2
}

private func bitexactLog2Tan(_ isin: Int, _ icos: Int) -> Int {
  let lc = 64 - UInt64(icos).leadingZeroBitCount, ls = 64 - UInt64(isin).leadingZeroBitCount
  let c = icos << (15 - lc), s = isin << (15 - ls)
  return (ls - lc) * (1 << 11) + fracMul16(s, fracMul16(s, -2597) + 7932) - fracMul16(c, fracMul16(c, -2597) + 7932)
}

private func integerSqrt(_ value: UInt32) -> UInt32 {
  var v = value
  var g: UInt32 = 0
  var shift = (32 - v.leadingZeroBitCount - 1) >> 1
  var b: UInt32 = 1 << UInt32(max(shift, 0))
  repeat {
    let t = (g << 1 + b) << UInt32(shift)
    if t <= v {
      g += b
      v -= t
    }
    b >>= 1
    shift -= 1
  } while shift >= 0
  return g
}

private func pulsesOf(_ q: Int) -> Int { q < 8 ? q : (8 + (q & 7)) << ((q >> 3) - 1) }

/// Pulse cache lookups (RFC 6716 4.3.4.1).
private func cacheStart(_ band: Int, _ lm: Int) -> Int { CeltMode.cacheIndex[(lm + 1) * CeltMode.bands + band] }

private func bitsToPulses(_ band: Int, _ lm: Int, _ bits: Int) -> Int {
  let c = cacheStart(band, lm)
  let cache = CeltMode.cacheBits
  var lo = 0, hi = Int(cache[c])
  let bits = bits - 1
  for _ in 0..<6 {
    let mid = (lo + hi + 1) >> 1
    if Int(cache[c + mid]) >= bits { hi = mid } else { lo = mid }
  }
  return bits - (lo == 0 ? -1 : Int(cache[c + lo])) <= Int(cache[c + hi]) - bits ? lo : hi
}

private func pulsesToBits(_ band: Int, _ lm: Int, _ pulses: Int) -> Int {
  pulses == 0 ? 0 : Int(CeltMode.cacheBits[cacheStart(band, lm) + pulses]) + 1
}

// MARK: Energy

enum CeltEnergy {
  private static let predictionCoefficient: [Float] = [29440 / 32768.0, 26112 / 32768.0, 21248 / 32768.0, 16384 / 32768.0]
  private static let betaCoefficient: [Float] = [30147 / 32768.0, 22282 / 32768.0, 12124 / 32768.0, 6554 / 32768.0]
  private static let betaIntra: Float = 4915 / 32768.0
  private static let smallEnergy: [UInt8] = [2, 1, 0]

  private static func laplace(_ rd: inout OpusRangeDecoder, _ fs0: Int, _ decay: Int) -> Int {
    var value = 0
    var fs = fs0
    let fm = Int(rd.decodeBinary(15))
    var fl = 0
    if fm >= fs {
      value += 1
      fl = fs
      fs = ((32768 - 32 - fs) * (16384 - decay)) >> 15 + 1
      while fs > 1 && fm >= fl + 2 * fs {
        fs *= 2
        fl += fs
        fs = ((fs - 2) * decay) >> 15
        fs += 1
        value += 1
      }
      if fs <= 1 {
        let di = (fm - fl) >> 1
        value += di
        fl += 2 * di
      }
      if fm < fl + fs { value = -value } else { fl += fs }
    }
    rd.update(UInt32(fl), UInt32(min(fl + fs, 32768)), 32768)
    return value
  }

  /// RFC 6716 4.3.2.1.
  static func coarse(_ rd: inout OpusRangeDecoder, _ old: UnsafeMutablePointer<Float>, start: Int, end: Int,
                     intra: Bool, channels: Int, lm: Int) {
    let model = (lm * 2 + (intra ? 1 : 0)) * 42
    var prev: [Float] = [0, 0]
    let coef: Float = intra ? 0 : predictionCoefficient[lm]
    let beta: Float = intra ? betaIntra : betaCoefficient[lm]
    let budget = rd.storage * 8
    for i in start..<end {
      for c in 0..<channels {
        let tell = rd.tell
        var qi: Int
        if budget - tell >= 15 {
          let pi = 2 * min(i, 20)
          qi = laplace(&rd, Int(OpusTables.celtEnergyModel[model + pi]) << 7, Int(OpusTables.celtEnergyModel[model + pi + 1]) << 6)
        } else if budget - tell >= 2 {
          qi = rd.icdf(smallEnergy, bits: 2)
          qi = (qi >> 1) ^ -(qi & 1)
        } else if budget - tell >= 1 {
          qi = rd.bit(logp: 1) ? -1 : 0
        } else {
          qi = -1
        }
        let q = Float(qi)
        let at = i + c * CeltMode.bands
        old[at] = max(-9, old[at])
        old[at] = coef * old[at] + prev[c] + q
        prev[c] = prev[c] + q - beta * q
      }
    }
  }

  static func fine(_ rd: inout OpusRangeDecoder, _ old: UnsafeMutablePointer<Float>, start: Int, end: Int,
                   fineQuant: [Int], channels: Int) {
    for i in start..<end where fineQuant[i] > 0 {
      for c in 0..<channels {
        let q2 = rd.rawBits(fineQuant[i])
        let offset = (Float(q2) + 0.5) * Float(1 << (14 - fineQuant[i])) * (1 / 16384.0) - 0.5
        old[i + c * CeltMode.bands] += offset
      }
    }
  }

  static func finalise(_ rd: inout OpusRangeDecoder, _ old: UnsafeMutablePointer<Float>, start: Int, end: Int,
                       fineQuant: [Int], priority: [Int], bitsLeft: Int, channels: Int) {
    var left = bitsLeft
    for prio in 0..<2 {
      var i = start
      while i < end && left >= channels {
        if fineQuant[i] >= 8 || priority[i] != prio {
          i += 1
          continue
        }
        for c in 0..<channels {
          let q2 = rd.rawBits(1)
          let offset = (Float(q2) - 0.5) * Float(1 << (14 - fineQuant[i] - 1)) * (1 / 16384.0)
          old[i + c * CeltMode.bands] += offset
          left -= 1
        }
        i += 1
      }
    }
  }
}

// MARK: Allocation (RFC 6716 4.3.3)

struct CeltAllocation {
  var codedBands = 0
  var intensity = 0
  var dualStereo = false
  var balance = 0
  var pulses = [Int](repeating: 0, count: 21)
  var fineQuant = [Int](repeating: 0, count: 21)
  var finePriority = [Int](repeating: 0, count: 21)

  private static let log2Fraction: [Int] = [0, 8, 13, 16, 19, 21, 23, 24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36, 37, 37]

  static func caps(lm: Int, channels: Int) -> [Int] {
    (0..<21).map { i in
      let n = (CeltMode.eBands[i + 1] - CeltMode.eBands[i]) << lm
      return ((Int(CeltMode.cacheCaps[21 * (2 * lm + channels - 1) + i]) + 64) * channels * n) >> 2
    }
  }

  init() {}

  init(_ rd: inout OpusRangeDecoder, start: Int, end: Int, offsets: [Int], cap: [Int], trim: Int, total totalIn: Int,
       channels c: Int, lm: Int) {
    let e = CeltMode.eBands
    var total = max(totalIn, 0)
    var skipStart = start
    let skipReserve = total >= 8 ? 8 : 0
    total -= skipReserve
    var intensityReserve = 0, dualReserve = 0
    if c == 2 {
      intensityReserve = Self.log2Fraction[end - start]
      if intensityReserve > total {
        intensityReserve = 0
      } else {
        total -= intensityReserve
        dualReserve = total >= 8 ? 8 : 0
        total -= dualReserve
      }
    }
    var thresh = [Int](repeating: 0, count: 21), trimOffset = [Int](repeating: 0, count: 21)
    for j in start..<end {
      let width = e[j + 1] - e[j]
      thresh[j] = max(c << 3, ((3 * width) << (lm + 3)) >> 4)
      trimOffset[j] = (c * width * (trim - 5 - lm) * (end - j - 1) * (1 << (lm + 3))) >> 6
      if width << lm == 1 { trimOffset[j] -= c << 3 }
    }
    var lo = 1, hi = 10
    repeat {
      var done = false
      var psum = 0
      let mid = (lo + hi) >> 1
      for j in stride(from: end - 1, through: start, by: -1) {
        let n = e[j + 1] - e[j]
        var bits = ((c * n * CeltMode.allocation[mid * 21 + j]) << lm) >> 2
        if bits > 0 { bits = max(0, bits + trimOffset[j]) }
        bits += offsets[j]
        if bits >= thresh[j] || done {
          done = true
          psum += min(bits, cap[j])
        } else if bits >= c << 3 {
          psum += c << 3
        }
      }
      if psum > total { hi = mid - 1 } else { lo = mid + 1 }
    } while lo <= hi
    hi = lo
    lo -= 1
    var bits1 = [Int](repeating: 0, count: 21), bits2 = [Int](repeating: 0, count: 21)
    for j in start..<end {
      let n = e[j + 1] - e[j]
      var b1 = ((c * n * CeltMode.allocation[lo * 21 + j]) << lm) >> 2
      var b2 = hi >= 11 ? cap[j] : ((c * n * CeltMode.allocation[hi * 21 + j]) << lm) >> 2
      if b1 > 0 { b1 = max(0, b1 + trimOffset[j]) }
      if b2 > 0 { b2 = max(0, b2 + trimOffset[j]) }
      if lo > 0 { b1 += offsets[j] }
      b2 += offsets[j]
      if offsets[j] > 0 { skipStart = j }
      b2 = max(0, b2 - b1)
      bits1[j] = b1
      bits2[j] = b2
    }
    interpolate(&rd, start: start, end: end, skipStart: skipStart, bits1: bits1, bits2: bits2, thresh: thresh, cap: cap,
                total: total, skipReserve: skipReserve, intensityReserve: intensityReserve, dualReserve: dualReserve,
                channels: c, lm: lm)
  }

  private mutating func interpolate(_ rd: inout OpusRangeDecoder, start: Int, end: Int, skipStart: Int, bits1: [Int], bits2: [Int],
                                    thresh: [Int], cap: [Int], total totalIn: Int, skipReserve: Int, intensityReserve intensityIn: Int,
                                    dualReserve dualIn: Int, channels c: Int, lm: Int) {
    let e = CeltMode.eBands
    var total = totalIn
    var intensityReserve = intensityIn, dualReserve = dualIn
    let floor = c << 3
    let stereo = c > 1 ? 1 : 0
    let logM = lm << 3
    var lo = 0, hi = 64
    for _ in 0..<6 {
      let mid = (lo + hi) >> 1
      var psum = 0
      var done = false
      for j in stride(from: end - 1, through: start, by: -1) {
        let tmp = bits1[j] + ((mid * bits2[j]) >> 6)
        if tmp >= thresh[j] || done {
          done = true
          psum += min(tmp, cap[j])
        } else if tmp >= floor {
          psum += floor
        }
      }
      if psum > total { hi = mid } else { lo = mid }
    }
    var psum = 0
    var done = false
    var bits = [Int](repeating: 0, count: 21)
    for j in stride(from: end - 1, through: start, by: -1) {
      var tmp = bits1[j] + ((lo * bits2[j]) >> 6)
      if tmp < thresh[j] && !done {
        tmp = tmp >= floor ? floor : 0
      } else {
        done = true
      }
      tmp = min(tmp, cap[j])
      bits[j] = tmp
      psum += tmp
    }
    var coded = end
    while true {
      let j = coded - 1
      if j <= skipStart {
        total += skipReserve
        break
      }
      var left = total - psum
      let span = e[coded] - e[start]
      let perCoeff = Int(UInt32(truncatingIfNeeded: left) / UInt32(span))
      left -= span * perCoeff
      let rem = max(left - (e[j] - e[start]), 0)
      let width = e[coded] - e[j]
      var bandBits = bits[j] + perCoeff * width + rem
      if bandBits >= max(thresh[j], floor + 8) {
        if rd.bit(logp: 1) { break }
        psum += 8
        bandBits -= 8
      }
      psum -= bits[j] + intensityReserve
      if intensityReserve > 0 { intensityReserve = Self.log2Fraction[j - start] }
      psum += intensityReserve
      if bandBits >= floor {
        psum += floor
        bits[j] = floor
      } else {
        bits[j] = 0
      }
      coded -= 1
    }
    if intensityReserve > 0 {
      intensity = start + Int(rd.uniform(UInt32(coded + 1 - start)))
    } else {
      intensity = 0
    }
    if intensity <= start {
      total += dualReserve
      dualReserve = 0
    }
    dualStereo = dualReserve > 0 ? rd.bit(logp: 1) : false
    var left = total - psum
    let span = e[coded] - e[start]
    let perCoeff = Int(UInt32(truncatingIfNeeded: left) / UInt32(span))
    left -= span * perCoeff
    for j in start..<coded { bits[j] += perCoeff * (e[j + 1] - e[j]) }
    for j in start..<coded {
      let tmp = min(left, e[j + 1] - e[j])
      bits[j] += tmp
      left -= tmp
    }
    var balance = 0
    var j = start
    while j < coded {
      let n0 = e[j + 1] - e[j]
      let n = n0 << lm
      let bit = bits[j] + balance
      var excess: Int
      if n > 1 {
        excess = max(bit - cap[j], 0)
        bits[j] = bit - excess
        let den = c * n + (c == 2 && n > 2 && !dualStereo && j < intensity ? 1 : 0)
        let ncLogN = den * (CeltMode.logN[j] + logM)
        var offset = (ncLogN >> 1) - den * 21
        if n == 2 { offset += (den << 3) >> 2 }
        if bits[j] + offset < den * 2 << 3 {
          offset += ncLogN >> 2
        } else if bits[j] + offset < den * 3 << 3 {
          offset += ncLogN >> 3
        }
        var eb = max(0, bits[j] + offset + (den << 2))
        eb = Int(UInt32(truncatingIfNeeded: eb) / UInt32(den)) >> 3
        if c * eb > bits[j] >> 3 { eb = (bits[j] >> stereo) >> 3 }
        eb = min(eb, 8)
        fineQuant[j] = eb
        finePriority[j] = eb * (den << 3) >= bits[j] + offset ? 1 : 0
        bits[j] -= c * eb << 3
      } else {
        excess = max(0, bit - (c << 3))
        bits[j] = bit - excess
        fineQuant[j] = 0
        finePriority[j] = 1
      }
      if excess > 0 {
        let extraFine = min(excess >> (stereo + 3), 8 - fineQuant[j])
        fineQuant[j] += extraFine
        let extraBits = extraFine * c << 3
        finePriority[j] = extraBits >= excess - balance ? 1 : 0
        excess -= extraBits
      }
      balance = excess
      j += 1
    }
    self.balance = balance
    while j < end {
      fineQuant[j] = (bits[j] >> stereo) >> 3
      bits[j] = 0
      finePriority[j] = fineQuant[j] < 1 ? 1 : 0
      j += 1
    }
    pulses = bits
    codedBands = coded
  }
}

// MARK: Shape decoding (RFC 6716 4.3.4 to 4.3.6)

/// Decodes the normalised band shapes of one CELT frame.
struct CeltBandDecoder {
  var rd: OpusRangeDecoder
  var seed: UInt32
  let lm: Int
  let spread: Int
  let disableInversion: Bool
  var intensity = 0
  var band = 0
  var tfChange = 0
  var remainingBits = 0
  var avoidSplitNoise = false

  init(_ rd: OpusRangeDecoder, seed: UInt32, lm: Int, spread: Int, disableInversion: Bool) {
    self.rd = rd
    self.seed = seed
    self.lm = lm
    self.spread = spread
    self.disableInversion = disableInversion
  }

  // MARK: PVQ codewords

  /// Decodes a PVQ codeword of [k] pulses over [n] dimensions into [y]; returns Σy².
  private mutating func decodePulses(_ y: UnsafeMutablePointer<Int32>, n: Int, k: Int) -> Float {
    // row[j] = U(dim, j) for j = 0 … k + 1 (U(n, k) = U(n-1, k) + U(n, k-1) + U(n-1, k-1)).
    var row = [UInt32](repeating: 0, count: k + 2)
    row[0] = 0
    for j in 1...(k + 1) { row[j] = UInt32(2 * j - 1) } // U(2, j)
    var dim = 2
    while dim < n {
      var prevOld = row[0], prevNew: UInt32 = 0
      row[0] = 0
      for j in 1...(k + 1) {
        let old = row[j]
        let new = old &+ prevNew &+ prevOld
        prevOld = old
        prevNew = new
        row[j] = new
      }
      // row[0] stays U(dim, 0) = 0 for dim ≥ 1, apart from U(0, 0) handled implicitly.
      dim += 1
    }
    let total = row[k] &+ row[k + 1]
    var i = rd.uniform(max(total, 2))
    var remaining = k
    var energy: Float = 0
    var dimension = n
    var out = y
    while dimension > 2 {
      // row holds U(dimension, ·); signs first, then the pulse count of this position.
      let p = row[remaining + 1]
      let negative = i >= p
      if negative { i &-= p }
      let k0 = remaining
      while remaining > 0 && row[remaining] > i { remaining -= 1 }
      i &-= row[remaining]
      let value = Int32(k0 - remaining)
      out.pointee = negative ? -value : value
      energy += Float(value * value)
      out += 1
      // Step down to U(dimension - 1, ·): U(d-1, j) = U(d, j) - U(d, j-1) - U(d-1, j-1).
      var prevLower: UInt32 = 0
      var prevUpper: UInt32 = row[0]
      for j in 1...(k + 1) {
        let upper = row[j]
        let lower = upper &- prevUpper &- prevLower
        prevUpper = upper
        prevLower = lower
        row[j] = lower
      }
      dimension -= 1
    }
    let p = UInt32(2 * remaining + 1)
    let negative = i >= p
    if negative { i &-= p }
    let k0 = remaining
    remaining = Int((i &+ 1) >> 1)
    if remaining > 0 { i &-= UInt32(2 * remaining - 1) }
    var value = Int32(k0 - remaining)
    out[0] = negative ? -value : value
    energy += Float(value * value)
    value = Int32(remaining)
    out[1] = i != 0 ? -value : value
    energy += Float(value * value)
    return energy
  }

  private static let spreadFactor = [15, 10, 5]

  private static func rotate1(_ x: UnsafeMutablePointer<Float>, _ len: Int, _ stride: Int, _ c: Float, _ s: Float) {
    let ms = -s
    var p = x
    for _ in 0..<(len - stride) {
      let x1 = p[0], x2 = p[stride]
      p[stride] = c * x2 + s * x1
      p[0] = c * x1 + ms * x2
      p += 1
    }
    var i = len - 2 * stride - 1
    p = x + i
    while i >= 0 {
      let x1 = p[0], x2 = p[stride]
      p[stride] = c * x2 + s * x1
      p[0] = c * x1 + ms * x2
      p -= 1
      i -= 1
    }
  }

  /// RFC 6716 4.3.4.3, decoder direction.
  private func unspread(_ x: UnsafeMutablePointer<Float>, _ length: Int, _ stride: Int, _ k: Int) {
    guard 2 * k < length, spread != 0 else { return }
    let factor = Self.spreadFactor[spread - 1]
    let gain = Float(length) / Float(length + factor * k)
    let theta = 0.5 * (gain * gain)
    let halfPi: Float = 0.5 * 3.141592653
    let c = Float(cos(Double(halfPi * theta)))
    let s = Float(cos(Double(halfPi * (1 - theta))))
    var stride2 = 0
    if length >= 8 * stride {
      stride2 = 1
      while (stride2 * stride2 + stride2) * stride + (stride >> 2) < length { stride2 += 1 }
    }
    let len = length / stride
    for i in 0..<stride {
      if stride2 != 0 { Self.rotate1(x + i * len, len, stride2, s, c) }
      Self.rotate1(x + i * len, len, 1, c, s)
    }
  }

  static func renormalise(_ x: UnsafeMutablePointer<Float>, _ n: Int, _ gain: Float) {
    var sum: Float = 0
    for i in 0..<n { sum += x[i] * x[i] }
    let e = 1e-15 + sum
    let g = (1 / Float(sqrt(Double(e)))) * gain
    for i in 0..<n { x[i] = g * x[i] }
  }

  private mutating func unquantise(_ x: UnsafeMutablePointer<Float>, _ n: Int, _ k: Int, _ b: Int, _ gain: Float) -> UInt32 {
    var iy = [Int32](repeating: 0, count: n)
    let ryy = iy.withUnsafeMutableBufferPointer { decodePulses($0.baseAddress!, n: n, k: k) }
    let g = (1 / Float(sqrt(Double(ryy)))) * gain
    for i in 0..<n { x[i] = g * Float(iy[i]) }
    unspread(x, n, b, k)
    guard b > 1 else { return 1 }
    let n0 = n / b
    var mask: UInt32 = 0
    for i in 0..<b {
      var any: Int32 = 0
      for j in 0..<n0 { any |= iy[i * n0 + j] }
      if any != 0 { mask |= 1 << UInt32(i) }
    }
    return mask
  }

  // MARK: Reordering

  private static let hadamardOrder: [Int] = [1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5]

  private static func deinterleave(_ x: UnsafeMutablePointer<Float>, _ n0: Int, _ stride: Int, _ hadamard: Bool) {
    let n = n0 * stride
    var tmp = [Float](repeating: 0, count: n)
    if hadamard {
      let o = stride - 2
      for i in 0..<stride { for j in 0..<n0 { tmp[hadamardOrder[o + i] * n0 + j] = x[j * stride + i] } }
    } else {
      for i in 0..<stride { for j in 0..<n0 { tmp[i * n0 + j] = x[j * stride + i] } }
    }
    for i in 0..<n { x[i] = tmp[i] }
  }

  private static func interleave(_ x: UnsafeMutablePointer<Float>, _ n0: Int, _ stride: Int, _ hadamard: Bool) {
    let n = n0 * stride
    var tmp = [Float](repeating: 0, count: n)
    if hadamard {
      let o = stride - 2
      for i in 0..<stride { for j in 0..<n0 { tmp[j * stride + i] = x[hadamardOrder[o + i] * n0 + j] } }
    } else {
      for i in 0..<stride { for j in 0..<n0 { tmp[j * stride + i] = x[i * n0 + j] } }
    }
    for i in 0..<n { x[i] = tmp[i] }
  }

  static func haar(_ x: UnsafeMutablePointer<Float>, _ n0: Int, _ stride: Int) {
    let half = n0 >> 1
    let k: Float = 0.70710678
    for i in 0..<stride {
      for j in 0..<half {
        let t1 = k * x[stride * 2 * j + i]
        let t2 = k * x[stride * (2 * j + 1) + i]
        x[stride * 2 * j + i] = t1 + t2
        x[stride * (2 * j + 1) + i] = t1 - t2
      }
    }
  }

  // MARK: Splitting

  private static let exp2Table8: [Int] = [16384, 17866, 19483, 21247, 23170, 25267, 27554, 30048]

  private func quantisationSteps(_ n: Int, _ b: Int, _ offset: Int, _ pulseCap: Int, _ stereo: Bool) -> Int {
    var n2 = 2 * n - 1
    if stereo && n == 2 { n2 -= 1 }
    var qb = (b + n2 * offset) / n2
    qb = min(b - pulseCap - (4 << 3), qb)
    qb = min(8 << 3, qb)
    if qb < 4 { return 1 }
    let qn = Self.exp2Table8[qb & 7] >> (14 - (qb >> 3))
    return ((qn + 1) >> 1) << 1
  }

  private struct Split {
    var inv = false
    var imid = 0
    var iside = 0
    var delta = 0
    var itheta = 0
    var qalloc = 0
  }

  private mutating func theta(_ n: Int, _ b: inout Int, _ blocks: Int, _ blocks0: Int, _ lm: Int, _ stereo: Bool,
                              _ fill: inout Int) -> Split {
    var s = Split()
    let pulseCap = CeltMode.logN[band] + lm * (1 << 3)
    let offset = (pulseCap >> 1) - (stereo && n == 2 ? 16 : 4)
    var qn = quantisationSteps(n, b, offset, pulseCap, stereo)
    if stereo && band >= intensity { qn = 1 }
    let tell = rd.tellFraction
    var itheta = 0
    if qn != 1 {
      if stereo && n > 2 {
        let p0 = 3, x0 = qn / 2
        let ft = UInt32(p0 * (x0 + 1) + x0)
        let fs = Int(rd.decode(ft))
        let x = fs < (x0 + 1) * p0 ? fs / p0 : x0 + 1 + (fs - (x0 + 1) * p0)
        let low = x <= x0 ? p0 * x : (x - 1 - x0) + (x0 + 1) * p0
        let high = x <= x0 ? p0 * (x + 1) : (x - x0) + (x0 + 1) * p0
        rd.update(UInt32(low), UInt32(high), ft)
        itheta = x
      } else if blocks0 > 1 || stereo {
        itheta = Int(rd.uniform(UInt32(qn + 1)))
      } else {
        let half = qn >> 1
        let ft = (half + 1) * (half + 1)
        let fm = Int(rd.decode(UInt32(ft)))
        var fl: Int, fs: Int
        if fm < ((half * (half + 1)) >> 1) {
          itheta = (Int(integerSqrt(UInt32(8 * fm + 1))) - 1) >> 1
          fs = itheta + 1
          fl = (itheta * (itheta + 1)) >> 1
        } else {
          itheta = (2 * (qn + 1) - Int(integerSqrt(UInt32(8 * (ft - fm - 1) + 1)))) >> 1
          fs = qn + 1 - itheta
          fl = ft - (((qn + 1 - itheta) * (qn + 2 - itheta)) >> 1)
        }
        rd.update(UInt32(fl), UInt32(fl + fs), UInt32(ft))
      }
      itheta = Int(UInt32(itheta * 16384) / UInt32(qn))
    } else if stereo {
      if b > 2 << 3 && remainingBits > 2 << 3 {
        s.inv = rd.bit(logp: 2)
      }
      if disableInversion { s.inv = false }
      itheta = 0
    }
    s.qalloc = rd.tellFraction - tell
    b -= s.qalloc
    if itheta == 0 {
      s.imid = 32767
      s.iside = 0
      fill &= (1 << blocks) - 1
      s.delta = -16384
    } else if itheta == 16384 {
      s.imid = 0
      s.iside = 32767
      fill &= ((1 << blocks) - 1) << blocks
      s.delta = 16384
    } else {
      s.imid = bitexactCos(itheta)
      s.iside = bitexactCos(16384 - itheta)
      s.delta = fracMul16((n - 1) << 7, bitexactLog2Tan(s.iside, s.imid))
    }
    s.itheta = itheta
    return s
  }

  private mutating func bandOfOne(_ x: UnsafeMutablePointer<Float>, _ y: UnsafeMutablePointer<Float>?,
                                  _ lowbandOut: UnsafeMutablePointer<Float>?) -> UInt32 {
    var target = x
    for c in 0..<(y == nil ? 1 : 2) {
      var sign = false
      if remainingBits >= 1 << 3 {
        sign = rd.rawBits(1) != 0
        remainingBits -= 1 << 3
      }
      target[0] = sign ? -1 : 1
      if c == 0, let y { target = y }
    }
    if let lowbandOut { lowbandOut[0] = x[0] }
    return 1
  }

  private mutating func partition(_ x: UnsafeMutablePointer<Float>, _ nIn: Int, _ bIn: Int, _ blocksIn: Int,
                                  _ lowband: UnsafeMutablePointer<Float>?, _ lmIn: Int, _ gain: Float, _ fillIn: Int) -> UInt32 {
    var n = nIn, b = bIn, blocks = blocksIn, lm = lmIn, fill = fillIn
    let blocks0 = blocks
    let c = cacheStart(band, lm)
    let cache = CeltMode.cacheBits
    var cm: UInt32 = 0
    if lm != -1 && b > Int(cache[c + Int(cache[c])]) + 12 && n > 2 {
      n >>= 1
      let y = x + n
      lm -= 1
      if blocks == 1 { fill = (fill & 1) | (fill << 1) }
      blocks = (blocks + 1) >> 1
      let s = theta(n, &b, blocks, blocks0, lm, false, &fill)
      let mid = (1 / 32768.0 as Float) * Float(s.imid)
      let side = (1 / 32768.0 as Float) * Float(s.iside)
      var delta = s.delta
      if blocks0 > 1 && (s.itheta & 0x3FFF) != 0 {
        if s.itheta > 8192 {
          delta -= delta >> (4 - lm)
        } else {
          delta = min(0, delta + ((n << 3) >> (5 - lm)))
        }
      }
      var mbits = max(0, min(b, (b - delta) / 2))
      var sbits = b - mbits
      remainingBits -= s.qalloc
      let nextLowband2 = lowband.map { $0 + n }
      var rebalance = remainingBits
      if mbits >= sbits {
        cm = partition(x, n, mbits, blocks, lowband, lm, gain * mid, fill)
        rebalance = mbits - (rebalance - remainingBits)
        if rebalance > 3 << 3 && s.itheta != 0 { sbits += rebalance - (3 << 3) }
        cm |= partition(y, n, sbits, blocks, nextLowband2, lm, gain * side, fill >> blocks) << UInt32(blocks0 >> 1)
      } else {
        cm = partition(y, n, sbits, blocks, nextLowband2, lm, gain * side, fill >> blocks) << UInt32(blocks0 >> 1)
        rebalance = sbits - (rebalance - remainingBits)
        if rebalance > 3 << 3 && s.itheta != 16384 { mbits += rebalance - (3 << 3) }
        cm |= partition(x, n, mbits, blocks, lowband, lm, gain * mid, fill)
      }
      return cm
    }
    var q = bitsToPulses(band, lm, b)
    var current = pulsesToBits(band, lm, q)
    remainingBits -= current
    while remainingBits < 0 && q > 0 {
      remainingBits += current
      q -= 1
      current = pulsesToBits(band, lm, q)
      remainingBits -= current
    }
    if q != 0 {
      return unquantise(x, n, pulsesOf(q), blocks, gain)
    }
    let mask = UInt32(truncatingIfNeeded: (1 << blocks) - 1)
    fill &= Int(mask)
    if fill == 0 {
      for j in 0..<n { x[j] = 0 }
      return 0
    }
    if let lowband {
      for j in 0..<n {
        seed = celtRandom(seed)
        let tmp: Float = seed & 0x8000 != 0 ? 1.0 / 256 : -1.0 / 256
        x[j] = lowband[j] + tmp
      }
      cm = UInt32(fill)
    } else {
      for j in 0..<n {
        seed = celtRandom(seed)
        x[j] = Float(Int32(bitPattern: seed) >> 20)
      }
      cm = mask
    }
    Self.renormalise(x, n, gain)
    return cm
  }

  private static let bitInterleave: [Int] = [0, 1, 1, 1, 2, 3, 3, 3, 2, 3, 3, 3, 2, 3, 3, 3]
  private static let bitDeinterleave: [UInt32] = [0x00, 0x03, 0x0C, 0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0, 0xF3, 0xFC, 0xFF]

  mutating func quantBand(_ x: UnsafeMutablePointer<Float>, _ n: Int, _ b: Int, _ blocksIn: Int,
                          _ lowbandIn: UnsafeMutablePointer<Float>?, _ lm: Int, _ lowbandOut: UnsafeMutablePointer<Float>?,
                          _ gain: Float, _ scratch: UnsafeMutablePointer<Float>?, _ fillIn: Int) -> UInt32 {
    let n0 = n
    var nB = n
    var blocks = blocksIn
    let longBlocks = blocks == 1
    var fill = fillIn
    var lowband = lowbandIn
    var tf = tfChange
    nB /= blocks
    if n == 1 { return bandOfOne(x, nil, lowbandOut) }
    let recombine = max(tf, 0)
    if let scratch, let source = lowband, recombine != 0 || ((nB & 1) == 0 && tf < 0) || blocks > 1 {
      scratch.update(from: source, count: n)
      lowband = scratch
    }
    for k in 0..<recombine {
      if let lowband { Self.haar(lowband, n >> k, 1 << k) }
      fill = Self.bitInterleave[fill & 0xF] | Self.bitInterleave[fill >> 4] << 2
    }
    blocks >>= recombine
    nB <<= recombine
    var timeDivide = 0
    while (nB & 1) == 0 && tf < 0 {
      if let lowband { Self.haar(lowband, nB, blocks) }
      fill |= fill << blocks
      blocks <<= 1
      nB >>= 1
      timeDivide += 1
      tf += 1
    }
    let blocks0 = blocks
    let nB0 = nB
    if blocks0 > 1, let lowband { Self.deinterleave(lowband, nB >> recombine, blocks0 << recombine, longBlocks) }
    var cm = partition(x, n, b, blocks, lowband, lm, gain, fill)
    if blocks0 > 1 { Self.interleave(x, nB >> recombine, blocks0 << recombine, longBlocks) }
    nB = nB0
    blocks = blocks0
    for _ in 0..<timeDivide {
      blocks >>= 1
      nB <<= 1
      cm |= cm >> UInt32(blocks)
      Self.haar(x, nB, blocks)
    }
    for k in 0..<recombine {
      cm = Self.bitDeinterleave[Int(cm & 0xF)]
      Self.haar(x, n0 >> k, 1 << k)
    }
    blocks <<= recombine
    if let lowbandOut {
      let scale = Float(sqrt(Double(Float(n0))))
      for j in 0..<n0 { lowbandOut[j] = scale * x[j] }
    }
    cm &= UInt32(truncatingIfNeeded: (1 << blocks) - 1)
    return cm
  }

  private static func merge(_ x: UnsafeMutablePointer<Float>, _ y: UnsafeMutablePointer<Float>, _ mid: Float, _ n: Int) {
    var xp: Float = 0, side: Float = 0
    for j in 0..<n {
      xp += y[j] * x[j]
      side += y[j] * y[j]
    }
    xp = mid * xp
    let el = mid * mid + side - 2 * xp
    let er = mid * mid + side + 2 * xp
    if er < 6e-4 || el < 6e-4 {
      y.update(from: x, count: n)
      return
    }
    let lgain = 1 / Float(sqrt(Double(el)))
    let rgain = 1 / Float(sqrt(Double(er)))
    for j in 0..<n {
      let l = mid * x[j]
      let r = y[j]
      x[j] = lgain * (l - r)
      y[j] = rgain * (l + r)
    }
  }

  mutating func quantBandStereo(_ x: UnsafeMutablePointer<Float>, _ y: UnsafeMutablePointer<Float>, _ n: Int, _ bIn: Int,
                                _ blocks: Int, _ lowband: UnsafeMutablePointer<Float>?, _ lm: Int,
                                _ lowbandOut: UnsafeMutablePointer<Float>?, _ scratch: UnsafeMutablePointer<Float>?,
                                _ fillIn: Int) -> UInt32 {
    if n == 1 { return bandOfOne(x, y, lowbandOut) }
    var b = bIn
    var fill = fillIn
    let originalFill = fill
    let s = theta(n, &b, blocks, blocks, lm, true, &fill)
    let mid = (1 / 32768.0 as Float) * Float(s.imid)
    let side = (1 / 32768.0 as Float) * Float(s.iside)
    var cm: UInt32
    if n == 2 {
      var mbits = b
      var sbits = 0
      if s.itheta != 0 && s.itheta != 16384 { sbits = 1 << 3 }
      mbits -= sbits
      let c = s.itheta > 8192
      remainingBits -= s.qalloc + sbits
      let x2 = c ? y : x, y2 = c ? x : y
      var sign: Float = 1
      if sbits != 0 { sign = rd.rawBits(1) != 0 ? -1 : 1 }
      cm = quantBand(x2, n, mbits, blocks, lowband, lm, lowbandOut, 1, scratch, originalFill)
      y2[0] = -sign * x2[1]
      y2[1] = sign * x2[0]
      x[0] = mid * x[0]
      x[1] = mid * x[1]
      y[0] = side * y[0]
      y[1] = side * y[1]
      var tmp = x[0]
      x[0] = tmp - y[0]
      y[0] = tmp + y[0]
      tmp = x[1]
      x[1] = tmp - y[1]
      y[1] = tmp + y[1]
    } else {
      var mbits = max(0, min(b, (b - s.delta) / 2))
      var sbits = b - mbits
      remainingBits -= s.qalloc
      var rebalance = remainingBits
      if mbits >= sbits {
        cm = quantBand(x, n, mbits, blocks, lowband, lm, lowbandOut, 1, scratch, fill)
        rebalance = mbits - (rebalance - remainingBits)
        if rebalance > 3 << 3 && s.itheta != 0 { sbits += rebalance - (3 << 3) }
        cm |= quantBand(y, n, sbits, blocks, nil, lm, nil, side, nil, fill >> blocks)
      } else {
        cm = quantBand(y, n, sbits, blocks, nil, lm, nil, side, nil, fill >> blocks)
        rebalance = sbits - (rebalance - remainingBits)
        if rebalance > 3 << 3 && s.itheta != 16384 { mbits += rebalance - (3 << 3) }
        cm |= quantBand(x, n, mbits, blocks, lowband, lm, lowbandOut, 1, scratch, fill)
      }
    }
    if n != 2 { Self.merge(x, y, mid, n) }
    if s.inv {
      for j in 0..<n { y[j] = -y[j] }
    }
    return cm
  }

  /// All bands of a frame (RFC 6716 4.3.4): X (and Y for a stereo stream, X + N) in [x].
  mutating func decodeAll(_ x: UnsafeMutablePointer<Float>, channels c: Int, frameSize: Int, start: Int, end: Int,
                          collapse: UnsafeMutablePointer<UInt8>, alloc: CeltAllocation, shortBlocks: Bool, tf: [Int],
                          totalBits: Int, dualStereoIn: Bool) {
    let e = CeltMode.eBands
    let m = 1 << lm
    let blocks = shortBlocks ? m : 1
    let normOffset = m * e[start]
    let normSize = m * e[20] - normOffset
    var norm = [Float](repeating: 0, count: max(1, c * normSize))
    var balance = alloc.balance
    var dualStereo = dualStereoIn
    intensity = alloc.intensity
    var lowbandOffset = 0
    var updateLowband = true
    avoidSplitNoise = blocks > 1
    norm.withUnsafeMutableBufferPointer { normBuffer in
      let norm1 = normBuffer.baseAddress!
      let norm2 = norm1 + normSize
      let y0: UnsafeMutablePointer<Float>? = c == 2 ? x + frameSize : nil
      for i in start..<end {
        band = i
        let last = i == end - 1
        let bx = x + m * e[i]
        let by = y0.map { $0 + m * e[i] }
        let n = m * e[i + 1] - m * e[i]
        let tell = rd.tellFraction
        if i != start { balance -= tell }
        remainingBits = totalBits - tell - 1
        var b = 0
        if i <= alloc.codedBands - 1 {
          let currentBalance = balance / min(3, alloc.codedBands - i)
          b = max(0, min(16383, min(remainingBits + 1, alloc.pulses[i] + currentBalance)))
        }
        if (m * e[i] - n >= m * e[start] || i == start + 1) && (updateLowband || lowbandOffset == 0) {
          lowbandOffset = i
        }
        if i == start + 1 {
          let n1 = m * (e[start + 1] - e[start]), n2 = m * (e[start + 2] - e[start + 1])
          if n2 > n1 {
            for j in 0..<(n2 - n1) { norm1[n1 + j] = norm1[2 * n1 - n2 + j] }
            if dualStereo { for j in 0..<(n2 - n1) { norm2[n1 + j] = norm2[2 * n1 - n2 + j] } }
          }
        }
        tfChange = tf[i]
        let scratch: UnsafeMutablePointer<Float>? = last ? nil : x + m * e[20]
        var effectiveLowband = -1
        var xcm: UInt32, ycm: UInt32
        if lowbandOffset != 0 && (spread != 3 || blocks > 1 || tfChange < 0) {
          effectiveLowband = max(0, m * e[lowbandOffset] - normOffset - n)
          var foldStart = lowbandOffset
          repeat { foldStart -= 1 } while m * e[foldStart] > effectiveLowband + normOffset
          var foldEnd = lowbandOffset - 1
          repeat { foldEnd += 1 } while foldEnd < i && m * e[foldEnd] < effectiveLowband + normOffset + n
          xcm = 0
          ycm = 0
          var f = foldStart
          repeat {
            xcm |= UInt32(collapse[f * c])
            ycm |= UInt32(collapse[f * c + c - 1])
            f += 1
          } while f < foldEnd
        } else {
          xcm = UInt32(truncatingIfNeeded: (1 << blocks) - 1)
          ycm = xcm
        }
        if dualStereo && i == intensity {
          dualStereo = false
          for j in 0..<(m * e[i] - normOffset) { norm1[j] = 0.5 * (norm1[j] + norm2[j]) }
        }
        let lowband1 = effectiveLowband != -1 ? norm1 + effectiveLowband : nil
        let out1 = last ? nil : norm1 + m * e[i] - normOffset
        if dualStereo, let by {
          xcm = quantBand(bx, n, b / 2, blocks, lowband1, lm, out1, 1, scratch, Int(xcm))
          let lowband2 = effectiveLowband != -1 ? norm2 + effectiveLowband : nil
          let out2 = last ? nil : norm2 + m * e[i] - normOffset
          ycm = quantBand(by, n, b / 2, blocks, lowband2, lm, out2, 1, scratch, Int(ycm))
        } else {
          if let by {
            xcm = quantBandStereo(bx, by, n, b, blocks, lowband1, lm, out1, scratch, Int(xcm | ycm))
          } else {
            xcm = quantBand(bx, n, b, blocks, lowband1, lm, out1, 1, scratch, Int(xcm | ycm))
          }
          ycm = xcm
        }
        collapse[i * c] = UInt8(truncatingIfNeeded: xcm)
        collapse[i * c + c - 1] = UInt8(truncatingIfNeeded: ycm)
        balance += alloc.pulses[i] + tell
        updateLowband = b > n << 3
        avoidSplitNoise = false
      }
    }
  }
}

enum CeltAntiCollapse {
  /// RFC 6716 4.3.5.
  static func apply(_ x: UnsafeMutablePointer<Float>, collapse: UnsafePointer<UInt8>, lm: Int, channels c: Int, size: Int,
                    start: Int, end: Int, logE: UnsafePointer<Float>, prev1: UnsafePointer<Float>, prev2: UnsafePointer<Float>,
                    pulses: [Int], seed seedIn: UInt32) {
    var seed = seedIn
    let e = CeltMode.eBands
    for i in start..<end {
      let n0 = e[i + 1] - e[i]
      let depth = Int(UInt32(1 + pulses[i]) / UInt32(n0)) >> lm
      let thresh = 0.5 * celtExp2(-0.125 * Float(depth))
      let sqrt1 = 1 / Float(sqrt(Double(Float(n0 << lm))))
      for ch in 0..<c {
        var p1 = prev1[ch * 21 + i], p2 = prev2[ch * 21 + i]
        if c == 1 {
          p1 = max(p1, prev1[21 + i])
          p2 = max(p2, prev2[21 + i])
        }
        let ediff = max(0, logE[ch * 21 + i] - min(p1, p2))
        var r = 2 * celtExp2(-ediff)
        if lm == 3 { r *= 1.41421356 }
        r = min(thresh, r)
        r = r * sqrt1
        let band = x + ch * size + (e[i] << lm)
        var renormalise = false
        for k in 0..<(1 << lm) where collapse[i * c + ch] & (1 << UInt8(k)) == 0 {
          for j in 0..<n0 {
            seed = celtRandom(seed)
            band[(j << lm) + k] = seed & 0x8000 != 0 ? r : -r
          }
          renormalise = true
        }
        if renormalise { CeltBandDecoder.renormalise(band, n0 << lm, 1) }
      }
    }
  }
}
