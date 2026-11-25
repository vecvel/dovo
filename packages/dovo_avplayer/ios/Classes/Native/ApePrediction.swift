// Monkey's Audio reconstruction (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): the filters and
// predictors of Dovo's own decoder, applied to the residuals of ApeEntropy.swift.
//
// From 3.93 a frame's residuals pass through up to three adaptive stages (the level picks them:
// 16 taps for normal, 64 for high, 32 + 256 for extra high, 16 + 256 + 1280 for insane). A stage is
// a sign-sign LMS filter over its last outputs saturated to 16 bits, with 16-bit weights nudged by
// per-tap steps; the steps decay as they age (halved after 1, 2 and 8 samples from 3.98, after 4
// and 8 before) and, from 3.98, are 8, 16 or 32 depending on how the output compares with its
// running average. Then a cascade predictor:
//   - 3.93–3.94: four taps over the last outputs and their differences, then a 31/32 integrator;
//   - from 3.95: the same first stage plus five taps over the other channel's integrated signal,
//     kept in 64 bits. Most streams fit 32 bits and are decoded that way; 24-bit stereo may need the
//     full width, which shows as samples leaving 24 bits: such streams switch for good (the
//     decision is made per 4608-sample run, both ways decoded until it is clear; when both ways
//     leave 24 bits, which only damaged data does, 32 bits stay).
// Before 3.93 the predictor is a three-tap first stage with a two-tap second stage per channel,
// preceded at high levels by one or two long sign-sign filters over whole frames (16, 128 or 256
// taps, plus an 8-tap one from 3.83); the fast level uses a single tap instead.
//
// All arithmetic wraps where the format's does.

import Foundation

@inline(__always)
private func sign(_ v: Int32) -> Int32 { (v > 0 ? 1 : 0) - (v < 0 ? 1 : 0) }

/// The sign of a 64-bit history value as the format sees it (its low 32 bits).
@inline(__always)
private func sign32(_ v: Int64) -> Int64 { Int64(sign(Int32(truncatingIfNeeded: v))) }

// MARK: - Adaptive stages (3.93+)

/// One adaptive filter stage of one channel.
final class ApeAdaptiveStage {
  /// Samples between two history moves.
  private static let window = 4096

  let order: Int
  private let shift: Int64
  private let round: Int64
  /// 3.93–3.97 steps: always 4, decaying after 4 and 8 samples.
  private let fixedSteps: Bool
  private let weights: UnsafeMutablePointer<Int16>
  /// The stage's outputs, saturated to 16 bits, newest at `cursor` − 1.
  private let outputs: UnsafeMutablePointer<Int16>
  /// The weight steps that go with them.
  private let steps: UnsafeMutablePointer<Int16>
  private var cursor: Int
  private var average: UInt32 = 0

  init(order: Int, shift: Int, fixedSteps: Bool) {
    self.order = order
    self.shift = Int64(shift)
    round = 1 << Int64(shift - 1)
    self.fixedSteps = fixedSteps
    func buffer(_ count: Int) -> UnsafeMutablePointer<Int16> {
      UnsafeMutableRawPointer.allocate(byteCount: count * 2, alignment: 16).bindMemory(to: Int16.self, capacity: count)
    }
    weights = buffer(order)
    outputs = buffer(order + Self.window)
    steps = buffer(order + Self.window)
    cursor = order
    reset()
  }

  deinit {
    weights.deallocate()
    outputs.deallocate()
    steps.deallocate()
  }

  func reset() {
    weights.initialize(repeating: 0, count: order)
    outputs.initialize(repeating: 0, count: order)
    steps.initialize(repeating: 0, count: order)
    cursor = order
    average = 0
  }

  /// Filters [n] values of [x] in place.
  func run(_ x: UnsafeMutablePointer<Int32>, _ n: Int) {
    let order = order, shift = shift, round = round
    let w = weights, out = outputs, st = steps
    var c = cursor
    var avg = average
    for i in 0..<n {
      if c == order + Self.window {
        // Keep the last `order` outputs and steps at the front.
        out.update(from: out + Self.window, count: order)
        st.update(from: st + Self.window, count: order)
        c = order
      }
      let input = x[i]
      let past = UnsafeRawPointer(out + (c - order))
      let delta = UnsafeRawPointer(st + (c - order))
      let wr = UnsafeMutableRawPointer(w)
      // Positive input pulls the weights against the steps, negative with them.
      let direction = SIMD8<Int16>(repeating: input > 0 ? -1 : (input < 0 ? 1 : 0))
      var sum0 = SIMD8<Int32>(), sum1 = SIMD8<Int32>()
      var j = 0
      while j < order {
        let b = j * 2
        let w0 = wr.load(fromByteOffset: b, as: SIMD8<Int16>.self)
        let w1 = wr.load(fromByteOffset: b + 16, as: SIMD8<Int16>.self)
        let h0 = past.loadUnaligned(fromByteOffset: b, as: SIMD8<Int16>.self)
        let h1 = past.loadUnaligned(fromByteOffset: b + 16, as: SIMD8<Int16>.self)
        sum0 &+= SIMD8<Int32>(truncatingIfNeeded: w0) &* SIMD8<Int32>(truncatingIfNeeded: h0)
        sum1 &+= SIMD8<Int32>(truncatingIfNeeded: w1) &* SIMD8<Int32>(truncatingIfNeeded: h1)
        let d0 = delta.loadUnaligned(fromByteOffset: b, as: SIMD8<Int16>.self)
        let d1 = delta.loadUnaligned(fromByteOffset: b + 16, as: SIMD8<Int16>.self)
        wr.storeBytes(of: w0 &+ d0 &* direction, toByteOffset: b, as: SIMD8<Int16>.self)
        wr.storeBytes(of: w1 &+ d1 &* direction, toByteOffset: b + 16, as: SIMD8<Int16>.self)
        j += 16
      }
      let dot = Int64((sum0 &+ sum1).wrappedSum())
      let y = Int32(truncatingIfNeeded: (dot + round) >> shift) &+ input
      x[i] = y
      out[c] = Int16(clamping: y)
      if fixedSteps {
        st[c] = y == 0 ? 0 : (y < 0 ? 4 : -4)
        st[c - 4] >>= 1
        st[c - 8] >>= 1
      } else {
        let size = y.magnitude
        if size != 0 {
          var step: Int16 = 8
          if UInt64(size) > UInt64(avg) * 3 { step <<= 1 }
          if size > avg &+ avg / 3 { step <<= 1 }
          st[c] = y > 0 ? -step : step
        } else {
          st[c] = 0
        }
        avg = avg &+ UInt32(bitPattern: Int32(bitPattern: size &- avg) / 16)
        st[c - 1] >>= 1
        st[c - 2] >>= 1
        st[c - 8] >>= 1
      }
      c += 1
    }
    cursor = c
    average = avg
  }
}

// MARK: - Predictor, 3.93–3.94

/// One channel of the 3.93 predictor.
struct ApeChannel393 {
  var last: Int32 = 0
  var smooth: Int32 = 0
  var x1: Int32 = 0, x2: Int32 = 0, x3: Int32 = 0
  var w0: Int32, w1: Int32, w2: Int32, w3: Int32

  init() {
    let s = ApeTables.weightsFrom393
    w0 = s[0]; w1 = s[1]; w2 = s[2]; w3 = s[3]
  }

  @inline(__always)
  mutating func step(_ input: Int32) -> Int32 {
    let x0 = last
    let d0 = x0, d1 = x0 &- x1, d2 = x1 &- x2, d3 = x2 &- x3
    let p = d0 &* w0 &+ d1 &* w1 &+ d2 &* w2 &+ d3 &* w3
    last = input &+ (p >> 9)
    smooth = last &+ ((smooth &* 31) >> 5)
    let s = sign(input)
    if s != 0 {
      w0 &+= d0 < 0 ? -s : s
      w1 &+= d1 < 0 ? -s : s
      w2 &+= d2 < 0 ? -s : s
      w3 &+= d3 < 0 ? -s : s
    }
    x3 = x2; x2 = x1; x1 = x0
    return smooth
  }
}

// MARK: - Predictor, 3.95+

/// One channel of the 3.95+ predictor (64-bit history, as the format defines it).
struct ApeChannel395 {
  var last: Int64 = 0
  /// The integrated output.
  var smooth: Int64 = 0
  /// The other channel's integrated output one sample ago.
  var crossPrev: Int64 = 0
  var x1: Int64 = 0, dx1: Int64 = 0, dx2: Int64 = 0
  var y1: Int64 = 0, dy1: Int64 = 0, dy2: Int64 = 0, dy3: Int64 = 0
  var a0: Int64, a1: Int64, a2: Int64, a3: Int64
  var b0: Int64 = 0, b1: Int64 = 0, b2: Int64 = 0, b3: Int64 = 0, b4: Int64 = 0

  init() {
    let s = ApeTables.weightsFrom393
    a0 = Int64(s[0]); a1 = Int64(s[1]); a2 = Int64(s[2]); a3 = Int64(s[3])
  }

  /// A stereo step: [cross] is the other channel's latest integrated output; [wide] keeps 64 bits.
  @inline(__always)
  mutating func step(_ input: Int32, cross: Int64, wide: Bool) -> Int32 {
    let x = last
    let dx = x &- x1
    let pa = x &* a0 &+ dx &* a1 &+ dx1 &* a2 &+ dx2 &* a3
    let y = cross &- ((crossPrev &* 31) >> 5)
    let dy = y &- y1
    crossPrev = cross
    let pb = y &* b0 &+ dy &* b1 &+ dy1 &* b2 &+ dy2 &* b3 &+ dy3 &* b4
    if wide {
      last = Int64(input) &+ ((pa &+ (pb >> 1)) >> 10)
    } else {
      let narrowA = Int64(Int32(truncatingIfNeeded: pa))
      let narrowB = Int64(Int32(truncatingIfNeeded: pb))
      let p = Int32(truncatingIfNeeded: narrowA &+ (narrowB >> 1))
      last = Int64(input &+ (p >> 10))
    }
    smooth = last &+ ((smooth &* 31) >> 5)
    if input != 0 {
      let s: Int64 = input > 0 ? 1 : -1
      a0 &+= s * sign32(x)
      a1 &+= s * sign32(dx)
      a2 &+= s * sign32(dx1)
      a3 &+= s * sign32(dx2)
      b0 &+= s * sign32(y)
      b1 &+= s * sign32(dy)
      b2 &+= s * sign32(dy1)
      b3 &+= s * sign32(dy2)
      b4 &+= s * sign32(dy3)
    }
    x1 = x; dx2 = dx1; dx1 = dx
    y1 = y; dy3 = dy2; dy2 = dy1; dy1 = dy
    return Int32(truncatingIfNeeded: smooth)
  }

  /// A mono step (first stage only, 32-bit prediction).
  @inline(__always)
  mutating func monoStep(_ input: Int32) -> Int32 {
    let x = last
    let dx = x &- x1
    let p = Int32(truncatingIfNeeded: x &* a0 &+ dx &* a1 &+ dx1 &* a2 &+ dx2 &* a3)
    let now = input &+ (p >> 10)
    if input != 0 {
      let s: Int64 = input > 0 ? 1 : -1
      a0 &+= s * sign32(x)
      a1 &+= s * sign32(dx)
      a2 &+= s * sign32(dx1)
      a3 &+= s * sign32(dx2)
    }
    x1 = x; dx2 = dx1; dx1 = dx
    smooth = Int64(now) &+ ((smooth &* 31) >> 5)
    last = Int64(now)
    return Int32(truncatingIfNeeded: smooth)
  }
}

/// The 3.93+ predictor of a frame.
struct ApeModernPredictor {
  var first395 = ApeChannel395()
  var second395 = ApeChannel395()
  var first393 = ApeChannel393()
  var second393 = ApeChannel393()

  /// 3.93–3.94 stereo: each output channel is predicted from the other input channel's residuals.
  mutating func stereo393(_ a: UnsafeMutablePointer<Int32>, _ b: UnsafeMutablePointer<Int32>, _ n: Int) {
    var p = first393, q = second393
    for i in 0..<n {
      let u = a[i], v = b[i]
      a[i] = p.step(v)
      b[i] = q.step(u)
    }
    first393 = p
    second393 = q
  }

  mutating func mono393(_ a: UnsafeMutablePointer<Int32>, _ n: Int) {
    var p = first393
    for i in 0..<n { a[i] = p.step(a[i]) }
    first393 = p
  }

  /// 3.95+ stereo, in place. With [check], stops at the first sample whose left or right leaves 24
  /// bits and returns false.
  mutating func stereo395(_ a: UnsafeMutablePointer<Int32>, _ b: UnsafeMutablePointer<Int32>, _ n: Int,
                          wide: Bool, check: Bool) -> Bool {
    var p = first395, q = second395
    defer {
      first395 = p
      second395 = q
    }
    if wide {
      for i in 0..<n {
        let u = p.step(a[i], cross: q.smooth, wide: true)
        let v = q.step(b[i], cross: p.smooth, wide: true)
        a[i] = u
        b[i] = v
        if check, !Self.fits24(u, v) { return false }
      }
    } else {
      for i in 0..<n {
        let u = p.step(a[i], cross: q.smooth, wide: false)
        let v = q.step(b[i], cross: p.smooth, wide: false)
        a[i] = u
        b[i] = v
        if check, !Self.fits24(u, v) { return false }
      }
    }
    return true
  }

  mutating func mono395(_ a: UnsafeMutablePointer<Int32>, _ n: Int) {
    var p = first395
    for i in 0..<n { a[i] = p.monoStep(a[i]) }
    first395 = p
  }

  /// Whether the left and right that [mid] and [side] give stay within ±2^23.
  @inline(__always)
  static func fits24(_ mid: Int32, _ side: Int32) -> Bool {
    let left = side &- mid / 2
    let right = left &+ mid
    let limit: Int32 = -(1 << 23)
    return (left > 0 ? 0 &- left : left) >= limit && (right > 0 ? 0 &- right : right) >= limit
  }
}

// MARK: - Before 3.93

/// One channel of the pre-3.93 predictor.
struct ApeChannelOld {
  var last: Int32 = 0
  var smooth: Int32 = 0
  var second: Int32 = 0
  var x1: Int32 = 0, x2: Int32 = 0, s1: Int32 = 0
  var a0: Int32, a1: Int32, a2: Int32
  var b0: Int32, b1: Int32

  init(fast: Bool) {
    if fast {
      a0 = ApeTables.fastWeight[0]; a1 = 0; a2 = 0
    } else {
      let a = ApeTables.weightsBefore393
      a0 = a[0]; a1 = a[1]; a2 = a[2]
    }
    let b = ApeTables.secondWeightsBefore393
    b0 = b[0]; b1 = b[1]
  }

  /// Normal and higher levels; [warm] while the first samples only prime the history.
  @inline(__always)
  mutating func step(_ input: Int32, warm: Bool, shift: Int32) -> Int32 {
    let x0 = last, xp1 = x1, xp2 = x2
    let s0 = second, sp1 = s1
    x2 = x1; x1 = x0; s1 = s0
    if warm {
      let out = input &+ smooth
      last = input
      second = input
      smooth = out
      return out
    }
    let d2 = x0
    let d1 = (x0 &- xp1) &* 2
    let d0 = x0 &+ (xp2 &- xp1) &* 8
    let d3 = s0 &* 2 &- sp1
    let d4 = s0
    let pa = d0 &* a0 &+ d1 &* a1 &+ d2 &* a2
    let s = sign(input)
    a0 &+= d0 < 0 ? -s : s
    a1 &+= d1 < 0 ? -4 * s : 4 * s
    a2 &+= d2 < 0 ? -4 * s : 4 * s
    let pb = d3 &* b0 &- d4 &* b1
    last = input &+ (pa >> 11)
    let t = sign(last)
    b0 &+= d3 < 0 ? -2 * t : 2 * t
    b1 &+= d4 < 0 ? t : -t
    second = last &+ (pb >> shift)
    smooth = second &+ ((smooth &* 31) >> 5)
    return smooth
  }

  /// The fast level: one adaptive tap over a linear extrapolation, then an integrator.
  @inline(__always)
  mutating func fastStep(_ input: Int32, warm: Bool) -> Int32 {
    let x0 = last, xp1 = x1
    x1 = x0
    if warm {
      last = input
      smooth = input
      return input
    }
    let p = x0 &* 2 &- xp1
    last = input &+ ((p &* a0) >> 9)
    a0 &+= (input ^ p) > 0 ? 1 : -1
    smooth &+= last
    return smooth
  }
}

enum ApeOldPrediction {
  /// Reconstructs a whole pre-3.93 frame in place ([b] nil for mono). [scratch] holds 256 weights.
  static func frame(_ a: UnsafeMutablePointer<Int32>, _ b: UnsafeMutablePointer<Int32>?, _ n: Int, level: Int,
                    version: Int, scratch: UnsafeMutablePointer<Int32>) {
    var start = 4
    var shift: Int32 = 10
    let lanes = b.map { [a, $0] } ?? [a]
    if level == 3000 {
      start = 16
      for x in lanes { longFilter(x, n, order: 16, shift: 9, weights: scratch) }
    } else if level == 4000 {
      var order = 128, longShift: Int32 = 11
      if version >= 3830 {
        order = 256
        shift = 11
        longShift = 12
        for x in lanes { shortFilter(x + order, n - order) }
      }
      start = order
      for x in lanes { longFilter(x, n, order: order, shift: longShift, weights: scratch) }
    }
    let fast = level == 1000
    var y = ApeChannelOld(fast: fast), z = ApeChannelOld(fast: fast)
    if let b {
      for i in 0..<n {
        let u = a[i], v = b[i]
        if fast {
          a[i] = y.fastStep(v, warm: i < 3)
          b[i] = z.fastStep(u, warm: i < 3)
        } else {
          a[i] = y.step(v, warm: i < start, shift: shift)
          b[i] = z.step(u, warm: i < start, shift: shift)
        }
      }
    } else {
      for i in 0..<n {
        a[i] = fast ? y.fastStep(a[i], warm: i < 3) : y.step(a[i], warm: i < start, shift: shift)
      }
    }
  }

  /// A sign-sign filter of [order] taps over the outputs so far (the first [order] values pass).
  static func longFilter(_ x: UnsafeMutablePointer<Int32>, _ n: Int, order: Int, shift: Int32,
                         weights: UnsafeMutablePointer<Int32>) {
    guard order < n else { return }
    weights.initialize(repeating: 0, count: order)
    let wr = UnsafeMutableRawPointer(weights)
    for i in order..<n {
      let input = x[i]
      let past = UnsafeRawPointer(x + (i - order))
      var sum = SIMD4<Int32>()
      var j = 0
      if input == 0 {
        while j < order {
          let b = j * 4
          sum &+= past.loadUnaligned(fromByteOffset: b, as: SIMD4<Int32>.self)
            &* wr.loadUnaligned(fromByteOffset: b, as: SIMD4<Int32>.self)
          j += 4
        }
      } else {
        // Negative input moves each weight toward its tap's sign, positive away.
        let direction = SIMD4<Int32>(repeating: input < 0 ? 1 : -1)
        while j < order {
          let b = j * 4
          let h = past.loadUnaligned(fromByteOffset: b, as: SIMD4<Int32>.self)
          let w = wr.loadUnaligned(fromByteOffset: b, as: SIMD4<Int32>.self)
          sum &+= h &* w
          wr.storeBytes(of: w &+ ((h &>> 31) | 1) &* direction, toByteOffset: b, as: SIMD4<Int32>.self)
          j += 4
        }
      }
      x[i] = input &- (sum.wrappedSum() >> shift)
    }
  }

  /// The 3.83+ extra high pre-filter: 8 sign-sign taps over the previous inputs.
  static func shortFilter(_ x: UnsafeMutablePointer<Int32>, _ n: Int) {
    guard n > 0 else { return }
    var past = SIMD8<Int32>()
    var w = SIMD8<Int32>()
    for i in 0..<n {
      let input = x[i]
      let dot = (past &* w).wrappedSum()
      if input != 0 {
        let direction = SIMD8<Int32>(repeating: input < 0 ? 1 : -1)
        w &+= ((past &>> 31) | 1) &* direction
      }
      past = SIMD8(input, past[0], past[1], past[2], past[3], past[4], past[5], past[6])
      x[i] = input &- (dot >> 9)
    }
  }
}
