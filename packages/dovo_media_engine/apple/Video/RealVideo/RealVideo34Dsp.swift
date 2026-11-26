// OWNER: NAT-06
//
// The sample-level stages of RealVideo 3.0 and 4.0 (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia):
//
// - the 4×4 integer transform (13 / 17 / 7 butterflies) with its DC-only shortcut, and the
//   transform of a 16×16 intra macroblock's DC block, which scales by 1.5 without rounding;
// - spatial prediction: nine 4×4 modes (three with RealVideo 4.0's own down-left blending and
//   variants for a missing lower-left neighbour), four 16×16 modes with RealVideo 4.0's plane
//   rounding, and the chroma modes whose DC averages all neighbours;
// - motion compensation: RealVideo 3.0's third-sample filters (4-tap, and 2-D kernels), RealVideo
//   4.0's quarter-sample 6-tap filters, both versions' eighth-sample chroma (RealVideo 4.0 with
//   its position-dependent rounding), averaging and RealVideo 4.0's distance-weighted blending.
//
// Everything is integer and matches the format bit for bit.

import Foundation

enum RealVideo34Dsp {
  @inline(__always)
  static func clip(_ v: Int) -> UInt8 { UInt8(truncatingIfNeeded: v < 0 ? 0 : (v > 255 ? 255 : v)) }

  // MARK: - Transforms

  /// Rows of a 4×4 block (raster order) into [t].
  @inline(__always)
  private static func rows(_ b: UnsafeMutablePointer<Int16>, _ t: inout (Int, Int, Int, Int, Int, Int, Int, Int, Int, Int,
                                                                       Int, Int, Int, Int, Int, Int)) {
    withUnsafeMutableBytes(of: &t) { raw in
      let o = raw.baseAddress!.assumingMemoryBound(to: Int.self)
      for i in 0..<4 {
        let a = Int(b[i]), c = Int(b[i + 4]), e = Int(b[i + 8]), g = Int(b[i + 12])
        let z0 = 13 * (a + e), z1 = 13 * (a - e)
        let z2 = 7 * c - 17 * g, z3 = 17 * c + 7 * g
        o[4 * i] = z0 + z3
        o[4 * i + 1] = z1 + z2
        o[4 * i + 2] = z1 - z2
        o[4 * i + 3] = z0 - z3
      }
    }
  }

  /// Inverse transform of [b] added to the 4×4 samples at [dst]; [b] is cleared.
  static func addTransform(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, _ b: UnsafeMutablePointer<Int16>) {
    var t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    rows(b, &t)
    for k in 0..<16 { b[k] = 0 }
    withUnsafeBytes(of: &t) { raw in
      let m = raw.baseAddress!.assumingMemoryBound(to: Int.self)
      var row = dst
      for i in 0..<4 {
        let z0 = 13 * (m[i] + m[8 + i]) + 0x200
        let z1 = 13 * (m[i] - m[8 + i]) + 0x200
        let z2 = 7 * m[4 + i] - 17 * m[12 + i]
        let z3 = 17 * m[4 + i] + 7 * m[12 + i]
        row[0] = clip(Int(row[0]) + ((z0 + z3) >> 10))
        row[1] = clip(Int(row[1]) + ((z1 + z2) >> 10))
        row[2] = clip(Int(row[2]) + ((z1 - z2) >> 10))
        row[3] = clip(Int(row[3]) + ((z0 - z3) >> 10))
        row += stride
      }
    }
  }

  /// A block with only its DC coefficient, added to the samples at [dst].
  static func addDc(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, _ dc: Int) {
    let d = (169 * dc + 0x200) >> 10
    var row = dst
    for _ in 0..<4 {
      for x in 0..<4 { row[x] = clip(Int(row[x]) + d) }
      row += stride
    }
  }

  /// The DC block of a 16×16 intra macroblock: transformed in place, scaled by 1.5, not rounded.
  static func dcBlockTransform(_ b: UnsafeMutablePointer<Int16>) {
    var t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    rows(b, &t)
    withUnsafeBytes(of: &t) { raw in
      let m = raw.baseAddress!.assumingMemoryBound(to: Int.self)
      for i in 0..<4 {
        let z0 = 39 * (m[i] + m[8 + i]), z1 = 39 * (m[i] - m[8 + i])
        let z2 = 21 * m[4 + i] - 51 * m[12 + i], z3 = 51 * m[4 + i] + 21 * m[12 + i]
        b[i * 4] = Int16(truncatingIfNeeded: (z0 + z3) >> 11)
        b[i * 4 + 1] = Int16(truncatingIfNeeded: (z1 + z2) >> 11)
        b[i * 4 + 2] = Int16(truncatingIfNeeded: (z1 - z2) >> 11)
        b[i * 4 + 3] = Int16(truncatingIfNeeded: (z0 - z3) >> 11)
      }
    }
  }

  /// The DC block when only its own DC is coded.
  static func dcBlockDcOnly(_ b: UnsafeMutablePointer<Int16>) {
    let dc = Int16(truncatingIfNeeded: (169 * 3 * Int(b[0])) >> 11)
    for k in 0..<16 { b[k] = dc }
  }

  // MARK: - 4×4 spatial prediction

  enum Mode4 {
    case dc, vertical, horizontal, downRight, downLeft, verticalRight, verticalLeft, horizontalUp, horizontalDown
    case leftDc, topDc, flat
    case downLeftNoDown, verticalLeftNoDown, horizontalUpNoDown
  }

  /// The stream's 4×4 mode numbers.
  static let modes4: [Mode4] = [.dc, .vertical, .horizontal, .downRight, .downLeft, .verticalRight, .verticalLeft,
                                .horizontalUp, .horizontalDown]

  /// Predicts the 4×4 block at [p] with [mode] given which neighbours exist.
  static func predict4(_ p: UnsafeMutablePointer<UInt8>, _ s: Int, _ streamMode: Int, up: Bool, left: Bool, down: Bool,
                       right: Bool) {
    var mode = modes4[max(0, min(8, streamMode))]
    if !up && !left {
      mode = .flat
    } else if !up {
      if mode == .vertical { mode = .horizontal }
      if mode == .dc { mode = .leftDc }
    } else if !left {
      if mode == .horizontal { mode = .vertical }
      if mode == .dc { mode = .topDc }
      if mode == .downLeft { mode = .downLeftNoDown }
    }
    if !down {
      if mode == .downLeft { mode = .downLeftNoDown }
      if mode == .horizontalUp { mode = .horizontalUpNoDown }
      if mode == .verticalLeft { mode = .verticalLeftNoDown }
    }
    let top = p - s
    let t0 = Int(top[0]), t1 = Int(top[1]), t2 = Int(top[2]), t3 = Int(top[3])
    // Above-right: the samples there, or the last top sample repeated when they don't exist.
    let t4: Int, t5: Int, t6: Int, t7: Int
    if !right && up {
      (t4, t5, t6, t7) = (t3, t3, t3, t3)
    } else {
      (t4, t5, t6, t7) = (Int(top[4]), Int(top[5]), Int(top[6]), Int(top[7]))
    }
    let l0 = Int(p[-1]), l1 = Int(p[s - 1]), l2 = Int(p[2 * s - 1]), l3 = Int(p[3 * s - 1])
    @inline(__always) func put(_ x: Int, _ y: Int, _ v: Int) { p[y * s + x] = UInt8(truncatingIfNeeded: v) }
    @inline(__always) func fill(_ v: Int) { for y in 0..<4 { for x in 0..<4 { put(x, y, v) } } }
    switch mode {
    case .dc: fill((t0 + t1 + t2 + t3 + l0 + l1 + l2 + l3 + 4) >> 3)
    case .leftDc: fill((l0 + l1 + l2 + l3 + 2) >> 2)
    case .topDc: fill((t0 + t1 + t2 + t3 + 2) >> 2)
    case .flat: fill(128)
    case .vertical: for y in 0..<4 { put(0, y, t0); put(1, y, t1); put(2, y, t2); put(3, y, t3) }
    case .horizontal: for (y, l) in [l0, l1, l2, l3].enumerated() { for x in 0..<4 { put(x, y, l) } }
    case .downRight:
      let lt = Int(top[-1])
      put(0, 3, (l3 + 2 * l2 + l1 + 2) >> 2)
      let a = (l2 + 2 * l1 + l0 + 2) >> 2; put(0, 2, a); put(1, 3, a)
      let b = (l1 + 2 * l0 + lt + 2) >> 2; put(0, 1, b); put(1, 2, b); put(2, 3, b)
      let c = (l0 + 2 * lt + t0 + 2) >> 2; put(0, 0, c); put(1, 1, c); put(2, 2, c); put(3, 3, c)
      let d = (lt + 2 * t0 + t1 + 2) >> 2; put(1, 0, d); put(2, 1, d); put(3, 2, d)
      let e = (t0 + 2 * t1 + t2 + 2) >> 2; put(2, 0, e); put(3, 1, e)
      put(3, 0, (t1 + 2 * t2 + t3 + 2) >> 2)
    case .verticalRight:
      let lt = Int(top[-1])
      let a = (lt + t0 + 1) >> 1; put(0, 0, a); put(1, 2, a)
      let b = (t0 + t1 + 1) >> 1; put(1, 0, b); put(2, 2, b)
      let c = (t1 + t2 + 1) >> 1; put(2, 0, c); put(3, 2, c)
      put(3, 0, (t2 + t3 + 1) >> 1)
      let d = (l0 + 2 * lt + t0 + 2) >> 2; put(0, 1, d); put(1, 3, d)
      let e = (lt + 2 * t0 + t1 + 2) >> 2; put(1, 1, e); put(2, 3, e)
      let f = (t0 + 2 * t1 + t2 + 2) >> 2; put(2, 1, f); put(3, 3, f)
      put(3, 1, (t1 + 2 * t2 + t3 + 2) >> 2)
      put(0, 2, (lt + 2 * l0 + l1 + 2) >> 2)
      put(0, 3, (l0 + 2 * l1 + l2 + 2) >> 2)
    case .horizontalDown:
      let lt = Int(top[-1])
      let a = (lt + l0 + 1) >> 1; put(0, 0, a); put(2, 1, a)
      let b = (l0 + 2 * lt + t0 + 2) >> 2; put(1, 0, b); put(3, 1, b)
      put(2, 0, (lt + 2 * t0 + t1 + 2) >> 2)
      put(3, 0, (t0 + 2 * t1 + t2 + 2) >> 2)
      let c = (l0 + l1 + 1) >> 1; put(0, 1, c); put(2, 2, c)
      let d = (lt + 2 * l0 + l1 + 2) >> 2; put(1, 1, d); put(3, 2, d)
      let e = (l1 + l2 + 1) >> 1; put(0, 2, e); put(2, 3, e)
      let f = (l0 + 2 * l1 + l2 + 2) >> 2; put(1, 2, f); put(3, 3, f)
      put(0, 3, (l2 + l3 + 1) >> 1)
      put(1, 3, (l1 + 2 * l2 + l3 + 2) >> 2)
    case .downLeft, .downLeftNoDown:
      // Blends the top-right and lower-left diagonals; without lower-left samples the last left
      // sample stands in for them.
      let full = mode == .downLeft
      let l4 = full ? Int(p[4 * s - 1]) : l3, l5 = full ? Int(p[5 * s - 1]) : l3
      let l6 = full ? Int(p[6 * s - 1]) : l3, l7 = full ? Int(p[7 * s - 1]) : l3
      let v0 = (t0 + t2 + 2 * t1 + 2 + l0 + l2 + 2 * l1 + 2) >> 3
      let v1 = (t1 + t3 + 2 * t2 + 2 + l1 + l3 + 2 * l2 + 2) >> 3
      let v2 = (t2 + t4 + 2 * t3 + 2 + l2 + l4 + 2 * l3 + 2) >> 3
      let v3 = (t3 + t5 + 2 * t4 + 2 + l3 + l5 + 2 * l4 + 2) >> 3
      let v4 = (t4 + t6 + 2 * t5 + 2 + l4 + l6 + 2 * l5 + 2) >> 3
      let v5 = (t5 + t7 + 2 * t6 + 2 + l5 + l7 + 2 * l6 + 2) >> 3
      let v6 = (t6 + t7 + 1 + l6 + l7 + 1) >> 2
      let diag = [v0, v1, v2, v3, v4, v5, v6]
      for y in 0..<4 { for x in 0..<4 { put(x, y, diag[x + y]) } }
    case .verticalLeft, .verticalLeftNoDown:
      let l4 = mode == .verticalLeft ? Int(p[4 * s - 1]) : l3
      put(0, 0, (2 * t0 + 2 * t1 + l1 + 2 * l2 + l3 + 4) >> 3)
      let a = (t1 + t2 + 1) >> 1; put(1, 0, a); put(0, 2, a)
      let b = (t2 + t3 + 1) >> 1; put(2, 0, b); put(1, 2, b)
      let c = (t3 + t4 + 1) >> 1; put(3, 0, c); put(2, 2, c)
      put(3, 2, (t4 + t5 + 1) >> 1)
      put(0, 1, (t0 + 2 * t1 + t2 + l2 + 2 * l3 + l4 + 4) >> 3)
      let d = (t1 + 2 * t2 + t3 + 2) >> 2; put(1, 1, d); put(0, 3, d)
      let e = (t2 + 2 * t3 + t4 + 2) >> 2; put(2, 1, e); put(1, 3, e)
      let f = (t3 + 2 * t4 + t5 + 2) >> 2; put(3, 1, f); put(2, 3, f)
      put(3, 3, (t4 + 2 * t5 + t6 + 2) >> 2)
    case .horizontalUp:
      let l4 = Int(p[4 * s - 1]), l5 = Int(p[5 * s - 1]), l6 = Int(p[6 * s - 1])
      put(0, 0, (t1 + 2 * t2 + t3 + 2 * l0 + 2 * l1 + 4) >> 3)
      put(1, 0, (t2 + 2 * t3 + t4 + l0 + 2 * l1 + l2 + 4) >> 3)
      let a = (t3 + 2 * t4 + t5 + 2 * l1 + 2 * l2 + 4) >> 3; put(2, 0, a); put(0, 1, a)
      let b = (t4 + 2 * t5 + t6 + l1 + 2 * l2 + l3 + 4) >> 3; put(3, 0, b); put(1, 1, b)
      let c = (t5 + 2 * t6 + t7 + 2 * l2 + 2 * l3 + 4) >> 3; put(2, 1, c); put(0, 2, c)
      let d = (t6 + 3 * t7 + l2 + 3 * l3 + 4) >> 3; put(3, 1, d); put(1, 2, d)
      let e = (l3 + 2 * l4 + l5 + 2) >> 2; put(3, 2, e); put(1, 3, e)
      let f = (t6 + t7 + l3 + l4 + 2) >> 2; put(0, 3, f); put(2, 2, f)
      put(2, 3, (l4 + l5 + 1) >> 1)
      put(3, 3, (l4 + 2 * l5 + l6 + 2) >> 2)
    case .horizontalUpNoDown:
      put(0, 0, (t1 + 2 * t2 + t3 + 2 * l0 + 2 * l1 + 4) >> 3)
      put(1, 0, (t2 + 2 * t3 + t4 + l0 + 2 * l1 + l2 + 4) >> 3)
      let a = (t3 + 2 * t4 + t5 + 2 * l1 + 2 * l2 + 4) >> 3; put(2, 0, a); put(0, 1, a)
      let b = (t4 + 2 * t5 + t6 + l1 + 2 * l2 + l3 + 4) >> 3; put(3, 0, b); put(1, 1, b)
      let c = (t5 + 2 * t6 + t7 + 2 * l2 + 2 * l3 + 4) >> 3; put(2, 1, c); put(0, 2, c)
      let d = (t6 + 3 * t7 + l2 + 3 * l3 + 4) >> 3; put(3, 1, d); put(1, 2, d)
      put(3, 2, l3); put(1, 3, l3)
      let f = (t6 + t7 + 2 * l3 + 2) >> 2; put(0, 3, f); put(2, 2, f)
      put(2, 3, l3); put(3, 3, l3)
    }
  }

  // MARK: - 16×16 and chroma prediction

  /// Stream 16×16 modes: 0 DC, 1 vertical, 2 horizontal, 3 plane. [chroma]: an 8×8 chroma block
  /// (plane becomes DC there).
  static func predictBlock(_ p: UnsafeMutablePointer<UInt8>, _ s: Int, size n: Int, mode streamMode: Int, up: Bool,
                           left: Bool) {
    var mode = streamMode
    if n == 8, mode == 3 { mode = 0 }
    // 0 DC, 1 vertical, 2 horizontal, 3 plane, 4 left DC, 5 top DC, 6 flat.
    if !up && !left {
      mode = 6
    } else if !up {
      if mode == 3 || mode == 1 { mode = 2 }
      if mode == 0 { mode = 4 }
    } else if !left {
      if mode == 3 || mode == 2 { mode = 1 }
      if mode == 0 { mode = 5 }
    }
    @inline(__always) func fill(_ v: Int) {
      for y in 0..<n { (p + y * s).update(repeating: UInt8(truncatingIfNeeded: v), count: n) }
    }
    switch mode {
    case 1: for y in 0..<n { (p + y * s).update(from: p - s, count: n) }
    case 2: for y in 0..<n { (p + y * s).update(repeating: p[y * s - 1], count: n) }
    case 3: planePredict(p, s)
    case 4:
      var sum = 0
      for y in 0..<n { sum += Int(p[y * s - 1]) }
      fill(n == 16 ? (sum + 8) >> 4 : (sum + 4) >> 3)
    case 5:
      var sum = 0
      for x in 0..<n { sum += Int(p[x - s]) }
      fill(n == 16 ? (sum + 8) >> 4 : (sum + 4) >> 3)
    case 6: fill(128)
    default:
      var sum = 0
      for k in 0..<n { sum += Int(p[k * s - 1]) + Int(p[k - s]) }
      fill(n == 16 ? (sum + 16) >> 5 : (sum + 8) >> 4)
    }
  }

  /// RealVideo 4.0's 16×16 plane: gradients from the edges with its own rounding.
  private static func planePredict(_ p: UnsafeMutablePointer<UInt8>, _ s: Int) {
    let top = p + 7 - s
    var h = Int(top[1]) - Int(top[-1])
    var lower = p + 8 * s - 1, upper = lower - 2 * s
    var v = Int(lower[0]) - Int(upper[0])
    for k in 2...8 {
      lower += s
      upper -= s
      h += k * (Int(top[k]) - Int(top[-k]))
      v += k * (Int(lower[0]) - Int(upper[0]))
    }
    h = (h + (h >> 2)) >> 4
    v = (v + (v >> 2)) >> 4
    var a = 16 * (Int(lower[0]) + Int(upper[16]) + 1) - 7 * (v + h)
    var row = p
    for _ in 0..<16 {
      var b = a
      for x in 0..<16 {
        row[x] = clip(b >> 5)
        b += h
      }
      a += v
      row += s
    }
  }

  // MARK: - Motion compensation

  /// Copies or averages a [w] × [h] block.
  @inline(__always)
  static func copy(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, _ s: Int, w: Int, h: Int, average: Bool) {
    for y in 0..<h {
      let d = dst + y * s, q = src + y * s
      if average {
        for x in 0..<w { d[x] = UInt8((Int(d[x]) + Int(q[x]) + 1) >> 1) }
      } else {
        d.update(from: q, count: w)
      }
    }
  }

  @inline(__always)
  private static func store(_ d: UnsafeMutablePointer<UInt8>, _ v: Int, _ average: Bool) {
    let c = Int(clip(v))
    d.pointee = UInt8(average ? (Int(d.pointee) + c + 1) >> 1 : c)
  }

  /// RealVideo 4.0 6-tap filter along [step]: (1, −5, c1, c2, −5, 1) with the given shift.
  @inline(__always)
  private static func tap6(_ q: UnsafePointer<UInt8>, _ step: Int, _ c1: Int, _ c2: Int, _ shift: Int) -> Int {
    (Int(q[-2 * step]) + Int(q[3 * step]) - 5 * (Int(q[-step]) + Int(q[2 * step])) + Int(q[0]) * c1
      + Int(q[step]) * c2 + (1 << (shift - 1))) >> shift
  }

  /// The filter of a quarter phase: 1 → (52, 20, 6), 2 → (20, 20, 5), 3 → (20, 52, 6).
  @inline(__always)
  private static func taps(_ phase: Int) -> (Int, Int, Int) {
    switch phase {
    case 1: return (52, 20, 6)
    case 2: return (20, 20, 5)
    default: return (20, 52, 6)
    }
  }

  /// RealVideo 4.0 luma prediction of a [w] × [h] block at quarter phase ([qx], [qy]); [src] is
  /// the integer sample (with three samples readable around it).
  static func lumaQuarter(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, _ s: Int, w: Int, h: Int,
                          qx: Int, qy: Int, average: Bool, scratch: UnsafeMutablePointer<UInt8>) {
    if qx == 0 && qy == 0 {
      copy(dst, src, s, w: w, h: h, average: average)
      return
    }
    if qx == 3 && qy == 3 {
      // The diagonal three-quarter position is a plain 2×2 average.
      for y in 0..<h {
        for x in 0..<w {
          let q = src + y * s + x
          store(dst + y * s + x, (Int(q[0]) + Int(q[1]) + Int(q[s]) + Int(q[s + 1]) + 2) >> 2, average)
        }
      }
      return
    }
    if qy == 0 {
      let (c1, c2, sh) = taps(qx)
      for y in 0..<h { for x in 0..<w { store(dst + y * s + x, tap6(src + y * s + x, 1, c1, c2, sh), average) } }
      return
    }
    if qx == 0 {
      let (c1, c2, sh) = taps(qy)
      for y in 0..<h { for x in 0..<w { store(dst + y * s + x, tap6(src + y * s + x, s, c1, c2, sh), average) } }
      return
    }
    // Horizontal pass over h + 5 rows (clipped to samples), then the vertical pass.
    let (hc1, hc2, hsh) = taps(qx), (vc1, vc2, vsh) = taps(qy)
    for y in 0..<(h + 5) {
      for x in 0..<w { scratch[y * w + x] = clip(tap6(src + (y - 2) * s + x, 1, hc1, hc2, hsh)) }
    }
    for y in 0..<h {
      for x in 0..<w { store(dst + y * s + x, tap6(scratch + (y + 2) * w + x, w, vc1, vc2, vsh), average) }
    }
  }

  /// RealVideo 3.0 luma prediction at third phase ([tx], [ty]) ∈ {0, 1, 2}².
  static func lumaThird(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, _ s: Int, w: Int, h: Int,
                        tx: Int, ty: Int, average: Bool) {
    @inline(__always) func at(_ x: Int, _ y: Int) -> Int { Int(src[y * s + x]) }
    switch (tx, ty) {
    case (0, 0): copy(dst, src, s, w: w, h: h, average: average)
    case (_, 0):
      let (c1, c2) = tx == 1 ? (12, 6) : (6, 12)
      for y in 0..<h {
        for x in 0..<w {
          store(dst + y * s + x, (-(at(x - 1, y) + at(x + 2, y)) + at(x, y) * c1 + at(x + 1, y) * c2 + 8) >> 4, average)
        }
      }
    case (0, _):
      let (c1, c2) = ty == 1 ? (12, 6) : (6, 12)
      for y in 0..<h {
        for x in 0..<w {
          store(dst + y * s + x, (-(at(x, y - 1) + at(x, y + 2)) + at(x, y) * c1 + at(x, y + 1) * c2 + 8) >> 4, average)
        }
      }
    case (2, 2):
      for y in 0..<h {
        for x in 0..<w {
          let v = 36 * at(x, y) + 54 * at(x + 1, y) + 6 * at(x + 2, y)
            + 54 * at(x, y + 1) + 81 * at(x + 1, y + 1) + 9 * at(x + 2, y + 1)
            + 6 * at(x, y + 2) + 9 * at(x + 1, y + 2) + at(x + 2, y + 2)
          store(dst + y * s + x, (v + 128) >> 8, average)
        }
      }
    default:
      // Separable 4-tap kernels: weights (−1, 12, 6, −1) at phase 1 and (−1, 6, 12, −1) at 2.
      let kx = tx == 1 ? [-1, 12, 6, -1] : [-1, 6, 12, -1]
      let ky = ty == 1 ? [-1, 12, 6, -1] : [-1, 6, 12, -1]
      for y in 0..<h {
        for x in 0..<w {
          var v = 0
          for j in 0..<4 { for i in 0..<4 { v += ky[j] * kx[i] * at(x - 1 + i, y - 1 + j) } }
          store(dst + y * s + x, (v + 128) >> 8, average)
        }
      }
    }
  }

  /// Chroma at eighth phase ([x], [y]); [bias] is the rounding added before the shift by 6.
  static func chroma(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, _ s: Int, w: Int, h: Int,
                     x: Int, y: Int, bias: Int, average: Bool) {
    let a = (8 - x) * (8 - y), b = x * (8 - y), c = (8 - x) * y, d = x * y
    for row in 0..<h {
      let q = src + row * s, o = dst + row * s
      for i in 0..<w {
        let v = (a * Int(q[i]) + b * Int(q[i + 1]) + c * Int(q[i + s]) + d * Int(q[i + s + 1]) + bias) >> 6
        o[i] = UInt8(average ? (Int(o[i]) + v + 1) >> 1 : v)
      }
    }
  }

  /// RealVideo 4.0's distance-weighted blend of the forward ([a]) and backward ([b]) predictions;
  /// [scaled]: the weights are whole 1/32 steps (no intermediate rounding).
  static func blend(_ dst: UnsafeMutablePointer<UInt8>, _ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>, _ s: Int,
                    size: Int, w1: Int, w2: Int, scaled: Bool) {
    for y in 0..<size {
      for x in 0..<size {
        let fa = Int(a[y * s + x]), fb = Int(b[y * s + x])
        let v = scaled ? (w2 * fa + w1 * fb + 0x10) >> 5 : (((w2 * fa) >> 9) + ((w1 * fb) >> 9) + 0x10) >> 5
        dst[y * s + x] = UInt8(truncatingIfNeeded: v)
      }
    }
  }
}
