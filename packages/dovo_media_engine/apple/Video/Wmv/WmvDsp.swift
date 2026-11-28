// OWNER: NAT-08
//
// The pixel work specific to Windows Media Video 7 / 8 (WmvDecoder): the version 8 inverse DCT,
// the 8×4 and 4×8 inverse transforms of its adaptive block transform, the "mspel" motion filter
// (a 4-tap half-sample filter with a quarter-sample step in one direction) and the H.263 Annex J
// style deblocking filter it applies in the loop. Everything else (planes, half-sample prediction,
// the 8×8 IEEE 1180 transform, output) is shared with the MPEG-4 Part 2 decoder.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

enum WmvIdct {
  private static let w0 = 2048, w1 = 2841, w2 = 2676, w3 = 2408, w5 = 1609, w6 = 1108, w7 = 565

  /// (181 · x + 128) >> 8 with the product wrapping at 32 bits, as the reference computes it.
  @inline(__always)
  private static func odd(_ x: Int) -> Int { Int(Int32(truncatingIfNeeded: 181 * x + 128)) >> 8 }

  /// The version 8 8×8 inverse transform of [b] in place.
  @inline(__always)
  static func transform8x8(_ b: UnsafeMutablePointer<Int16>) {
    if NativeSimd.enabled { dovo_wmv_idct8x8(b) } else { transform8x8Reference(b) }
  }

  static func transform8x8Reference(_ b: UnsafeMutablePointer<Int16>) {
    for row in 0..<8 { rowPass(b + row * 8) }
    for column in 0..<8 { columnPass(b + column) }
  }

  @inline(__always)
  private static func rowPass(_ b: UnsafeMutablePointer<Int16>) {
    let x0 = Int(b[0]), x1 = Int(b[1]), x2 = Int(b[2]), x3 = Int(b[3])
    let x4 = Int(b[4]), x5 = Int(b[5]), x6 = Int(b[6]), x7 = Int(b[7])
    let a1 = w1 * x1 + w7 * x7, a7 = w7 * x1 - w1 * x7
    let a5 = w5 * x5 + w3 * x3, a3 = w3 * x5 - w5 * x3
    let a2 = w2 * x2 + w6 * x6, a6 = w6 * x2 - w2 * x6
    let a0 = w0 * x0 + w0 * x4, a4 = w0 * x0 - w0 * x4
    let s1 = Self.odd(a1 - a5 + a7 - a3), s2 = Self.odd(a1 - a5 - a7 + a3)
    b[0] = Int16(truncatingIfNeeded: (a0 + a2 + a1 + a5 + 128) >> 8)
    b[1] = Int16(truncatingIfNeeded: (a4 + a6 + s1 + 128) >> 8)
    b[2] = Int16(truncatingIfNeeded: (a4 - a6 + s2 + 128) >> 8)
    b[3] = Int16(truncatingIfNeeded: (a0 - a2 + a7 + a3 + 128) >> 8)
    b[4] = Int16(truncatingIfNeeded: (a0 - a2 - a7 - a3 + 128) >> 8)
    b[5] = Int16(truncatingIfNeeded: (a4 - a6 - s2 + 128) >> 8)
    b[6] = Int16(truncatingIfNeeded: (a4 + a6 - s1 + 128) >> 8)
    b[7] = Int16(truncatingIfNeeded: (a0 + a2 - a1 - a5 + 128) >> 8)
  }

  @inline(__always)
  private static func columnPass(_ b: UnsafeMutablePointer<Int16>) {
    let x0 = Int(b[0]), x1 = Int(b[8]), x2 = Int(b[16]), x3 = Int(b[24])
    let x4 = Int(b[32]), x5 = Int(b[40]), x6 = Int(b[48]), x7 = Int(b[56])
    let a1 = (w1 * x1 + w7 * x7 + 4) >> 3, a7 = (w7 * x1 - w1 * x7 + 4) >> 3
    let a5 = (w5 * x5 + w3 * x3 + 4) >> 3, a3 = (w3 * x5 - w5 * x3 + 4) >> 3
    let a2 = (w2 * x2 + w6 * x6 + 4) >> 3, a6 = (w6 * x2 - w2 * x6 + 4) >> 3
    let a0 = (w0 * x0 + w0 * x4) >> 3, a4 = (w0 * x0 - w0 * x4) >> 3
    let s1 = Self.odd(a1 - a5 + a7 - a3), s2 = Self.odd(a1 - a5 - a7 + a3)
    let r = 1 << 13
    b[0] = Int16(truncatingIfNeeded: (a0 + a2 + a1 + a5 + r) >> 14)
    b[8] = Int16(truncatingIfNeeded: (a4 + a6 + s1 + r) >> 14)
    b[16] = Int16(truncatingIfNeeded: (a4 - a6 + s2 + r) >> 14)
    b[24] = Int16(truncatingIfNeeded: (a0 - a2 + a7 + a3 + r) >> 14)
    b[32] = Int16(truncatingIfNeeded: (a0 - a2 - a7 - a3 + r) >> 14)
    b[40] = Int16(truncatingIfNeeded: (a4 - a6 - s2 + r) >> 14)
    b[48] = Int16(truncatingIfNeeded: (a4 + a6 - s1 + r) >> 14)
    b[56] = Int16(truncatingIfNeeded: (a0 + a2 - a1 - a5 + r) >> 14)
  }

  // MARK: Adaptive block transform halves

  private static let s1 = 22725, s2 = 21407, s3 = 19266, s4 = 16383, s5 = 12873, s6 = 8867, s7 = 4520

  /// The 8-point row transform of the reference-precision IDCT (rows of an 8×4 half).
  private static func row8(_ row: UnsafeMutablePointer<Int16>) {
    if row[1] == 0, row[2] == 0, row[3] == 0, row[4] == 0, row[5] == 0, row[6] == 0, row[7] == 0 {
      let dc = Int16(truncatingIfNeeded: Int(row[0]) << 3)
      for i in 0..<8 { row[i] = dc }
      return
    }
    let r = (0..<8).map { Int(row[$0]) }
    var a0 = s4 * r[0] + (1 << 10)
    var a1 = a0, a2 = a0, a3 = a0
    a0 += s2 * r[2]; a1 += s6 * r[2]; a2 -= s6 * r[2]; a3 -= s2 * r[2]
    var b0 = s1 * r[1] + s3 * r[3], b1 = s3 * r[1] - s7 * r[3]
    var b2 = s5 * r[1] - s1 * r[3], b3 = s7 * r[1] - s5 * r[3]
    a0 += s4 * r[4] + s6 * r[6]; a1 += -s4 * r[4] - s2 * r[6]
    a2 += -s4 * r[4] + s2 * r[6]; a3 += s4 * r[4] - s6 * r[6]
    b0 += s5 * r[5] + s7 * r[7]; b1 += -s1 * r[5] - s5 * r[7]
    b2 += s7 * r[5] + s3 * r[7]; b3 += s3 * r[5] - s1 * r[7]
    let out = [a0 + b0, a1 + b1, a2 + b2, a3 + b3, a3 - b3, a2 - b2, a1 - b1, a0 - b0]
    for i in 0..<8 { row[i] = Int16(truncatingIfNeeded: out[i] >> 11) }
  }

  /// The 8-point column transform, added to [dst].
  private static func column8Add(_ col: UnsafePointer<Int16>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    let c = (0..<8).map { Int(col[$0 * 8]) }
    var a0 = s4 * (c[0] + ((1 << 19) / s4))
    var a1 = a0, a2 = a0, a3 = a0
    a0 += s2 * c[2]; a1 += s6 * c[2]; a2 -= s6 * c[2]; a3 -= s2 * c[2]
    var b0 = s1 * c[1] + s3 * c[3], b1 = s3 * c[1] - s7 * c[3]
    var b2 = s5 * c[1] - s1 * c[3], b3 = s7 * c[1] - s5 * c[3]
    a0 += s4 * c[4]; a1 -= s4 * c[4]; a2 -= s4 * c[4]; a3 += s4 * c[4]
    b0 += s5 * c[5]; b1 -= s1 * c[5]; b2 += s7 * c[5]; b3 += s3 * c[5]
    a0 += s6 * c[6]; a1 -= s2 * c[6]; a2 += s2 * c[6]; a3 -= s6 * c[6]
    b0 += s7 * c[7]; b1 -= s5 * c[7]; b2 += s3 * c[7]; b3 -= s1 * c[7]
    let out = [a0 + b0, a1 + b1, a2 + b2, a3 + b3, a3 - b3, a2 - b2, a1 - b1, a0 - b0]
    for i in 0..<8 { add(dst + i * stride, out[i] >> 20) }
  }

  // The 4-point cosines 0.6532814824, 0.2705980501 and 0.5, each × √2: × 2^12 for the column pass
  // (then >> 17), × 2^15 for the row pass (then >> 11, which leaves the rows 16 times larger, as the
  // 8-point column pass that follows expects).
  private static let c1 = 3784, c2 = 1567, c3 = 2896
  private static let r1 = 30274, r2 = 12540, r3 = 23170

  @inline(__always)
  private static func add(_ p: UnsafeMutablePointer<UInt8>, _ v: Int) { p.pointee = UInt8(max(0, min(255, Int(p.pointee) + v))) }

  /// The 4-point column transform (stride 8), added to [dst].
  private static func column4Add(_ col: UnsafePointer<Int16>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    let a0 = Int(col[0]), a1 = Int(col[8]), a2 = Int(col[16]), a3 = Int(col[24])
    let shift = 17
    let k0 = (a0 + a2) * c3 + (1 << (shift - 1)), k2 = (a0 - a2) * c3 + (1 << (shift - 1))
    let k1 = a1 * c1 + a3 * c2, k3 = a1 * c2 - a3 * c1
    add(dst, (k0 + k1) >> shift)
    add(dst + stride, (k2 + k3) >> shift)
    add(dst + 2 * stride, (k2 - k3) >> shift)
    add(dst + 3 * stride, (k0 - k1) >> shift)
  }

  /// The 4-point row transform in place.
  private static func row4(_ row: UnsafeMutablePointer<Int16>) {
    let a0 = Int(row[0]), a1 = Int(row[1]), a2 = Int(row[2]), a3 = Int(row[3])
    let k0 = (a0 + a2) * r3 + (1 << 10), k2 = (a0 - a2) * r3 + (1 << 10)
    let k1 = a1 * r1 + a3 * r2, k3 = a1 * r2 - a3 * r1
    row[0] = Int16(truncatingIfNeeded: (k0 + k1) >> 11)
    row[1] = Int16(truncatingIfNeeded: (k2 + k3) >> 11)
    row[2] = Int16(truncatingIfNeeded: (k2 - k3) >> 11)
    row[3] = Int16(truncatingIfNeeded: (k0 - k1) >> 11)
  }

  /// An 8-wide, 4-high block (coefficients in the first four rows of [b]) added to [dst].
  static func add8x4(_ b: UnsafeMutablePointer<Int16>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    if NativeSimd.enabled { dovo_wmv_add8x4(b, dst, stride) } else { add8x4Reference(b, dst, stride) }
  }

  static func add8x4Reference(_ b: UnsafeMutablePointer<Int16>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    for i in 0..<4 { row8(b + i * 8) }
    for i in 0..<8 { column4Add(b + i, dst + i, stride) }
  }

  /// A 4-wide, 8-high block (coefficients in the first four columns of [b]) added to [dst].
  static func add4x8(_ b: UnsafeMutablePointer<Int16>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    if NativeSimd.enabled { dovo_wmv_add4x8(b, dst, stride) } else { add4x8Reference(b, dst, stride) }
  }

  static func add4x8Reference(_ b: UnsafeMutablePointer<Int16>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    for i in 0..<8 { row4(b + i * 8) }
    for i in 0..<4 { column8Add(b + i, dst + i, stride) }
  }
}

// MARK: - mspel motion

enum WmvMspel {
  @inline(__always)
  private static func clip(_ v: Int) -> UInt8 { UInt8(max(0, min(255, v))) }

  /// Horizontal half samples of an 8-wide block, [rows] rows.
  private static func lowpassH(_ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int, _ src: UnsafePointer<UInt8>,
                               _ srcStride: Int, rows: Int) {
    for y in 0..<rows {
      let s = src + y * srcStride, d = dst + y * dstStride
      for x in 0..<8 {
        d[x] = clip((9 * (Int(s[x]) + Int(s[x + 1])) - (Int(s[x - 1]) + Int(s[x + 2])) + 8) >> 4)
      }
    }
  }

  /// Vertical half samples of an 8-high block, 8 columns.
  private static func lowpassV(_ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int, _ src: UnsafePointer<UInt8>,
                               _ srcStride: Int) {
    for x in 0..<8 {
      for y in 0..<8 {
        let p = src + y * srcStride + x
        let v = 9 * (Int(p[0]) + Int(p[srcStride])) - (Int(p[-srcStride]) + Int(p[2 * srcStride])) + 8
        dst[y * dstStride + x] = clip(v >> 4)
      }
    }
  }

  private static func average(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, _ a: UnsafePointer<UInt8>, _ aStride: Int,
                              _ b: UnsafePointer<UInt8>, _ bStride: Int) {
    for y in 0..<8 {
      for x in 0..<8 { dst[y * stride + x] = UInt8((Int(a[y * aStride + x]) + Int(b[y * bStride + x]) + 1) >> 1) }
    }
  }

  /// One 8×8 block at phase [dxy] (0…7: copy, ¼ h, ½ h, ¾ h, ½ v, ¼ h ½ v, ½ h ½ v, ¾ h ½ v).
  static func block(_ dxy: Int, _ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, _ stride: Int,
                    scratch: UnsafeMutablePointer<UInt8>) {
    if NativeSimd.enabled { dovo_wmv_mspel(Int32(dxy), dst, src, stride) } else {
      blockReference(dxy, dst, src, stride, scratch: scratch)
    }
  }

  static func blockReference(_ dxy: Int, _ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, _ stride: Int,
                             scratch: UnsafeMutablePointer<UInt8>) {
    let halfH = scratch, halfV = scratch + 88, halfHV = scratch + 152
    switch dxy {
    case 0:
      for y in 0..<8 { (dst + y * stride).update(from: src + y * stride, count: 8) }
    case 1:
      lowpassH(halfH, 8, src, stride, rows: 8)
      average(dst, stride, src, stride, halfH, 8)
    case 2:
      lowpassH(dst, stride, src, stride, rows: 8)
    case 3:
      lowpassH(halfH, 8, src, stride, rows: 8)
      average(dst, stride, src + 1, stride, halfH, 8)
    case 4:
      lowpassV(dst, stride, src, stride)
    case 5, 7:
      lowpassH(halfH, 8, src - stride, stride, rows: 11)
      lowpassV(halfV, 8, src + (dxy == 7 ? 1 : 0), stride)
      lowpassV(halfHV, 8, halfH + 8, 8)
      average(dst, stride, halfV, 8, halfHV, 8)
    default:
      lowpassH(halfH, 8, src - stride, stride, rows: 11)
      lowpassV(dst, stride, halfH + 8, 8)
    }
  }
}

// MARK: - In-loop deblocking

enum WmvLoopFilter {
  /// H.263 Table J.2: the filter strength for each quantiser.
  private static let strength: [Int] = [
    0, 1, 1, 2, 2, 3, 3, 4, 4, 4, 5, 5, 6, 6, 7, 7, 7, 8, 8, 8, 9, 9, 9, 10, 10, 10, 11, 11, 11, 12, 12, 12,
  ]

  /// Filters across the edge between [p - step·…] and [p] at 8 positions [along] apart.
  private static func edge(_ p: UnsafeMutablePointer<UInt8>, step: Int, along: Int, qscale: Int) {
    let s = strength[max(0, min(31, qscale))]
    for k in 0..<8 {
      let q = p + k * along
      let p0 = Int(q[-2 * step]), p3 = Int(q[step])
      var p1 = Int(q[-step]), p2 = Int(q[0])
      let d = (p0 - p3 + 4 * (p2 - p1)) / 8
      let d1: Int
      if d < -2 * s { d1 = 0 } else if d < -s { d1 = -2 * s - d } else if d < s { d1 = d } else if d < 2 * s { d1 = 2 * s - d } else { d1 = 0 }
      p1 = max(0, min(255, p1 + d1))
      p2 = max(0, min(255, p2 - d1))
      q[-step] = UInt8(p1)
      q[0] = UInt8(p2)
      let ad1 = abs(d1) >> 1
      let d2 = max(-ad1, min(ad1, (p0 - p3) / 4))
      q[-2 * step] = UInt8(max(0, min(255, p0 - d2)))
      q[step] = UInt8(max(0, min(255, p3 + d2)))
    }
  }

  /// A horizontal edge (rows above and below [p]).
  static func horizontalEdge(_ p: UnsafeMutablePointer<UInt8>, _ stride: Int, _ qscale: Int) {
    if NativeSimd.enabled { dovo_wmv_loop_filter_edge(p, stride, 1, Int32(clamping: qscale)) } else {
      edge(p, step: stride, along: 1, qscale: qscale)
    }
  }

  /// A vertical edge (columns left and right of [p]).
  static func verticalEdge(_ p: UnsafeMutablePointer<UInt8>, _ stride: Int, _ qscale: Int) {
    if NativeSimd.enabled { dovo_wmv_loop_filter_edge(p, 1, stride, Int32(clamping: qscale)) } else {
      edge(p, step: 1, along: stride, qscale: qscale)
    }
  }

  /// The Swift reference of both edges, for the kernel checks.
  static func edgeReference(_ p: UnsafeMutablePointer<UInt8>, step: Int, along: Int, qscale: Int) {
    edge(p, step: step, along: along, qscale: qscale)
  }
}
