// OWNER: NAT-06
//
// The VP8 loop filters (RFC 6386 section 15): the normal filter (macroblock edges with the
// 27/18/9 taps, subblock edges with the common filter) on all three planes, and the simple filter
// on luma only. One call filters one macroblock; the frame pipeline (Vp8Reconstruction.swift)
// runs macroblocks in raster order as a wavefront behind reconstruction.
//
// Every edge is filtered on sixteen 16-bit SIMD lanes at once: the sixteen luma positions along
// the edge, or the eight U positions and the eight V positions together (both chroma planes take
// the same filter parameters). Horizontal edges load whole rows; vertical edges gather the eight
// samples across the edge from each of the sixteen rows.

import Foundation

/// Filter strength of one macroblock (15.4).
struct Vp8EdgeParams {
  var level: Int32 = 0
  var interior: Int32 = 0
  var hevThreshold: Int32 = 0
}

extension Vp8Decoder {
  /// Fills `filterLevels` (by segment, reference frame and mode class: 0 B_PRED, 1 other intra,
  /// 2 ZEROMV, 3 NEAREST/NEAR/NEW, 4 SPLITMV) and `filterParams` (by level) for this frame.
  func prepareLoopFilter() {
    for s in 0..<4 {
      let base = segmentFilterBase(s)
      for ref in 0..<4 {
        for modeClass in 0..<5 {
          var level = base
          if filterDeltaEnabled {
            level += filterRefDeltas[ref]
            if ref == 0 {
              if modeClass == 0 { level += filterModeDeltas[0] }
            } else if modeClass == 2 {
              level += filterModeDeltas[1]
            } else if modeClass == 4 {
              level += filterModeDeltas[3]
            } else {
              level += filterModeDeltas[2]
            }
          }
          filterLevels[(s * 4 + ref) * 5 + modeClass] = Int32(min(max(level, 0), 63))
        }
      }
    }
    let sharpness = filterSharpness
    for level in Int32(0)..<64 {
      var interior = level
      if sharpness > 0 {
        interior >>= sharpness > 4 ? 2 : 1
        interior = min(interior, Int32(9 - sharpness))
      }
      interior = max(interior, 1)
      var hev: Int32 = level >= 15 ? 1 : 0
      if level >= 40 { hev += 1 }
      if level >= 20 && !keyFrame { hev += 1 }
      filterParams[Int(level)] = Vp8EdgeParams(level: level, interior: interior, hevThreshold: hev)
    }
  }
}

/// What filtering one macroblock needs, captured once per frame.
struct Vp8FilterView {
  let picture: VpxPicture<UInt8>
  let info: UnsafePointer<Vp8MacroblockInfo>
  let coded: UnsafePointer<UInt8>
  let mbStride: Int
  let levels: UnsafePointer<Int32>
  let params: UnsafePointer<Vp8EdgeParams>
  let simple: Bool

  func macroblock(row: Int, col: Int) {
    let index = (row + 1) * mbStride + col + 1
    let mb = info[index]
    let modeClass: Int
    switch mb.yMode {
    case Vp8Mode.bPred: modeClass = 0
    case Vp8Mode.zeroMv: modeClass = 2
    case Vp8Mode.splitMv: modeClass = 4
    case Vp8Mode.nearestMv, Vp8Mode.nearMv, Vp8Mode.newMv: modeClass = 3
    default: modeClass = 1
    }
    let level = levels[(Int(mb.segmentId) * 4 + Int(mb.refFrame)) * 5 + modeClass]
    guard level > 0 else { return }
    let p = params[Int(level)]
    let inner = coded[index] != 0 || mb.yMode == Vp8Mode.bPred || mb.yMode == Vp8Mode.splitMv
    if simple {
      Vp8Filters.simpleMacroblock(picture.y, row: row, col: col, p: p, inner: inner)
    } else {
      Vp8Filters.normalMacroblock(picture, row: row, col: col, p: p, inner: inner)
    }
  }
}

/// The eight samples across an edge (p3 p2 p1 p0 | q0 q1 q2 q3) on sixteen lanes.
private struct Vp8EdgeLanes {
  typealias V = SIMD16<Int16>
  var p3 = V(), p2 = V(), p1 = V(), p0 = V(), q0 = V(), q1 = V(), q2 = V(), q3 = V()

  /// Across a horizontal edge: rows above and below `q` (16 contiguous samples, or 8 from `q`
  /// and 8 from `second`).
  @inline(__always)
  init(rows q: UnsafeMutablePointer<UInt8>, _ second: UnsafeMutablePointer<UInt8>?, stride: Int) {
    @inline(__always) func load(_ k: Int) -> V {
      if let second {
        let a = UnsafeRawPointer(q + k * stride).loadUnaligned(as: SIMD8<UInt8>.self)
        let b = UnsafeRawPointer(second + k * stride).loadUnaligned(as: SIMD8<UInt8>.self)
        return V(truncatingIfNeeded: SIMD16<UInt8>(lowHalf: a, highHalf: b))
      }
      return V(truncatingIfNeeded: UnsafeRawPointer(q + k * stride).loadUnaligned(as: SIMD16<UInt8>.self))
    }
    p3 = load(-4); p2 = load(-3); p1 = load(-2); p0 = load(-1)
    q0 = load(0); q1 = load(1); q2 = load(2); q3 = load(3)
  }

  /// Across a vertical edge: the eight samples around `q` in each of 16 rows (or 8 rows from `q`
  /// and 8 from `second`).
  @inline(__always)
  init(columns q: UnsafeMutablePointer<UInt8>, _ second: UnsafeMutablePointer<UInt8>?, stride: Int) {
    for lane in 0..<16 {
      let rowStart: UnsafeMutablePointer<UInt8>
      if let second {
        rowStart = lane < 8 ? q + lane * stride : second + (lane - 8) * stride
      } else {
        rowStart = q + lane * stride
      }
      let s = SIMD8<Int16>(truncatingIfNeeded: UnsafeRawPointer(rowStart - 4).loadUnaligned(as: SIMD8<UInt8>.self))
      p3[lane] = s[0]; p2[lane] = s[1]; p1[lane] = s[2]; p0[lane] = s[3]
      q0[lane] = s[4]; q1[lane] = s[5]; q2[lane] = s[6]; q3[lane] = s[7]
    }
  }

  /// Writes back the `reach` samples on each side of a horizontal edge (2 or 3).
  @inline(__always)
  func storeRows(_ q: UnsafeMutablePointer<UInt8>, _ second: UnsafeMutablePointer<UInt8>?, stride: Int, reach: Int) {
    @inline(__always) func store(_ k: Int, _ v: V) {
      let bytes = SIMD16<UInt8>(truncatingIfNeeded: v)
      if let second {
        UnsafeMutableRawPointer(q + k * stride).storeBytes(of: bytes.lowHalf, as: SIMD8<UInt8>.self)
        UnsafeMutableRawPointer(second + k * stride).storeBytes(of: bytes.highHalf, as: SIMD8<UInt8>.self)
      } else {
        UnsafeMutableRawPointer(q + k * stride).storeBytes(of: bytes, as: SIMD16<UInt8>.self)
      }
    }
    if reach == 3 { store(-3, p2); store(2, q2) }
    store(-2, p1); store(-1, p0); store(0, q0); store(1, q1)
  }

  /// Writes back the `reach` samples on each side of a vertical edge (2 or 3).
  @inline(__always)
  func storeColumns(_ q: UnsafeMutablePointer<UInt8>, _ second: UnsafeMutablePointer<UInt8>?, stride: Int, reach: Int) {
    let a = SIMD16<UInt8>(truncatingIfNeeded: p2), b = SIMD16<UInt8>(truncatingIfNeeded: p1)
    let c = SIMD16<UInt8>(truncatingIfNeeded: p0), d = SIMD16<UInt8>(truncatingIfNeeded: q0)
    let e = SIMD16<UInt8>(truncatingIfNeeded: q1), f = SIMD16<UInt8>(truncatingIfNeeded: q2)
    for lane in 0..<16 {
      let s: UnsafeMutablePointer<UInt8>
      if let second {
        s = lane < 8 ? q + lane * stride : second + (lane - 8) * stride
      } else {
        s = q + lane * stride
      }
      if reach == 3 { s[-3] = a[lane]; s[2] = f[lane] }
      s[-2] = b[lane]; s[-1] = c[lane]; s[0] = d[lane]; s[1] = e[lane]
    }
  }
}

private enum Vp8Filters {
  typealias V = SIMD16<Int16>
  typealias Mask = SIMDMask<SIMD16<Int16>>

  @inline(__always)
  static func absDiff(_ a: V, _ b: V) -> V {
    let d = a &- b
    return pointwiseMax(d, V.zero &- d)
  }

  @inline(__always)
  static func s8(_ v: V) -> V { v.clamped(lowerBound: V(repeating: -128), upperBound: V(repeating: 127)) }

  @inline(__always)
  static func u8(_ v: V) -> V { v.clamped(lowerBound: .zero, upperBound: V(repeating: 255)) }

  /// The edge limit test (15.2) and the interior limit tests of the normal filter (15.3).
  @inline(__always)
  static func normalMask(_ e: Vp8EdgeLanes, limit: Int32, interior: Int32) -> Mask {
    let i = V(repeating: Int16(interior))
    var m = (absDiff(e.p0, e.q0) &* 2 &+ (absDiff(e.p1, e.q1) &>> 1)) .<= V(repeating: Int16(limit))
    m = m .& (absDiff(e.p3, e.p2) .<= i) .& (absDiff(e.p2, e.p1) .<= i) .& (absDiff(e.p1, e.p0) .<= i)
    m = m .& (absDiff(e.q3, e.q2) .<= i) .& (absDiff(e.q2, e.q1) .<= i) .& (absDiff(e.q1, e.q0) .<= i)
    return m
  }

  @inline(__always)
  static func highEdgeVariance(_ e: Vp8EdgeLanes, _ threshold: Int32) -> Mask {
    let t = V(repeating: Int16(threshold))
    return (absDiff(e.p1, e.p0) .> t) .| (absDiff(e.q1, e.q0) .> t)
  }

  /// Macroblock edge (15.3): the common adjustment where the variance is high, else the
  /// 27/18/9 filter over three samples on each side.
  @inline(__always)
  static func macroblockEdge(_ e: inout Vp8EdgeLanes, limit: Int32, p: Vp8EdgeParams) {
    let mask = normalMask(e, limit: limit, interior: p.interior)
    guard any(mask) else { return }
    let hev = highEdgeVariance(e, p.hevThreshold)
    let w = s8(s8(e.p1 &- e.q1) &+ 3 &* (e.q0 &- e.p0))
    let maxStep = V(repeating: 127)
    let f1 = pointwiseMin(w &+ 4, maxStep) &>> 3
    let f2 = pointwiseMin(w &+ 3, maxStep) &>> 3
    let common = mask .& hev, wide = mask .& .!hev
    let a27 = (27 &* w &+ 63) &>> 7, a18 = (18 &* w &+ 63) &>> 7, a9 = (9 &* w &+ 63) &>> 7
    e.p0 = e.p0.replacing(with: u8(e.p0 &+ f2), where: common).replacing(with: u8(e.p0 &+ a27), where: wide)
    e.q0 = e.q0.replacing(with: u8(e.q0 &- f1), where: common).replacing(with: u8(e.q0 &- a27), where: wide)
    e.p1 = e.p1.replacing(with: u8(e.p1 &+ a18), where: wide)
    e.q1 = e.q1.replacing(with: u8(e.q1 &- a18), where: wide)
    e.p2 = e.p2.replacing(with: u8(e.p2 &+ a9), where: wide)
    e.q2 = e.q2.replacing(with: u8(e.q2 &- a9), where: wide)
  }

  /// Subblock edge (15.3): the common adjustment, using the outer taps only where the variance
  /// is high and moving p1/q1 too where it is not.
  @inline(__always)
  static func subblockEdge(_ e: inout Vp8EdgeLanes, limit: Int32, p: Vp8EdgeParams) {
    let mask = normalMask(e, limit: limit, interior: p.interior)
    guard any(mask) else { return }
    let hev = highEdgeVariance(e, p.hevThreshold)
    let outer = s8(e.p1 &- e.q1).replacing(with: 0, where: .!hev)
    let a = s8(3 &* (e.q0 &- e.p0) &+ outer)
    let maxStep = V(repeating: 127)
    let f1 = pointwiseMin(a &+ 4, maxStep) &>> 3
    let f2 = pointwiseMin(a &+ 3, maxStep) &>> 3
    e.p0 = e.p0.replacing(with: u8(e.p0 &+ f2), where: mask)
    e.q0 = e.q0.replacing(with: u8(e.q0 &- f1), where: mask)
    let b = (f1 &+ 1) &>> 1
    let inner = mask .& .!hev
    e.p1 = e.p1.replacing(with: u8(e.p1 &+ b), where: inner)
    e.q1 = e.q1.replacing(with: u8(e.q1 &- b), where: inner)
  }

  /// The simple filter (15.2): edge limit test only, common adjustment with the outer taps.
  @inline(__always)
  static func simpleEdge(_ e: inout Vp8EdgeLanes, limit: Int32) {
    let mask = (absDiff(e.p0, e.q0) &* 2 &+ (absDiff(e.p1, e.q1) &>> 1)) .<= V(repeating: Int16(limit))
    guard any(mask) else { return }
    let a = s8(s8(e.p1 &- e.q1) &+ 3 &* (e.q0 &- e.p0))
    let maxStep = V(repeating: 127)
    let f1 = pointwiseMin(a &+ 4, maxStep) &>> 3
    let f2 = pointwiseMin(a &+ 3, maxStep) &>> 3
    e.p0 = e.p0.replacing(with: u8(e.p0 &+ f2), where: mask)
    e.q0 = e.q0.replacing(with: u8(e.q0 &- f1), where: mask)
  }

  // MARK: Macroblocks

  static func normalMacroblock(_ picture: VpxPicture<UInt8>, row: Int, col: Int, p: Vp8EdgeParams, inner: Bool) {
    let mbLimit = (p.level + 2) * 2 + p.interior
    let subLimit = p.level * 2 + p.interior
    let ys = picture.y.stride, cs = picture.u.stride
    let y = picture.y.pointer(col * 16, row * 16)
    let u = picture.u.pointer(col * 8, row * 8), v = picture.v.pointer(col * 8, row * 8)
    // Each plane in order: left edge, inner vertical edges, top edge, inner horizontal edges.
    if col > 0 {
      vertical(y, nil, ys, limit: mbLimit, p: p, macroblock: true)
      vertical(u, v, cs, limit: mbLimit, p: p, macroblock: true)
    }
    if inner {
      vertical(y + 4, nil, ys, limit: subLimit, p: p, macroblock: false)
      vertical(y + 8, nil, ys, limit: subLimit, p: p, macroblock: false)
      vertical(y + 12, nil, ys, limit: subLimit, p: p, macroblock: false)
      vertical(u + 4, v + 4, cs, limit: subLimit, p: p, macroblock: false)
    }
    if row > 0 {
      horizontal(y, nil, ys, limit: mbLimit, p: p, macroblock: true)
      horizontal(u, v, cs, limit: mbLimit, p: p, macroblock: true)
    }
    if inner {
      horizontal(y + 4 * ys, nil, ys, limit: subLimit, p: p, macroblock: false)
      horizontal(y + 8 * ys, nil, ys, limit: subLimit, p: p, macroblock: false)
      horizontal(y + 12 * ys, nil, ys, limit: subLimit, p: p, macroblock: false)
      horizontal(u + 4 * cs, v + 4 * cs, cs, limit: subLimit, p: p, macroblock: false)
    }
  }

  @inline(__always)
  private static func vertical(_ q: UnsafeMutablePointer<UInt8>, _ q2: UnsafeMutablePointer<UInt8>?, _ stride: Int,
                               limit: Int32, p: Vp8EdgeParams, macroblock: Bool) {
    var e = Vp8EdgeLanes(columns: q, q2, stride: stride)
    if macroblock { macroblockEdge(&e, limit: limit, p: p) } else { subblockEdge(&e, limit: limit, p: p) }
    e.storeColumns(q, q2, stride: stride, reach: macroblock ? 3 : 2)
  }

  @inline(__always)
  private static func horizontal(_ q: UnsafeMutablePointer<UInt8>, _ q2: UnsafeMutablePointer<UInt8>?, _ stride: Int,
                                 limit: Int32, p: Vp8EdgeParams, macroblock: Bool) {
    var e = Vp8EdgeLanes(rows: q, q2, stride: stride)
    if macroblock { macroblockEdge(&e, limit: limit, p: p) } else { subblockEdge(&e, limit: limit, p: p) }
    e.storeRows(q, q2, stride: stride, reach: macroblock ? 3 : 2)
  }

  static func simpleMacroblock(_ plane: VpxPlane<UInt8>, row: Int, col: Int, p: Vp8EdgeParams, inner: Bool) {
    let mbLimit = (p.level + 2) * 2 + p.interior
    let subLimit = p.level * 2 + p.interior
    let s = plane.stride
    let origin = plane.pointer(col * 16, row * 16)
    @inline(__always) func columns(_ q: UnsafeMutablePointer<UInt8>, _ limit: Int32) {
      var e = Vp8EdgeLanes(columns: q, nil, stride: s)
      simpleEdge(&e, limit: limit)
      e.storeColumns(q, nil, stride: s, reach: 2)
    }
    @inline(__always) func rows(_ q: UnsafeMutablePointer<UInt8>, _ limit: Int32) {
      var e = Vp8EdgeLanes(rows: q, nil, stride: s)
      simpleEdge(&e, limit: limit)
      e.storeRows(q, nil, stride: s, reach: 2)
    }
    if col > 0 { columns(origin, mbLimit) }
    if inner {
      columns(origin + 4, subLimit)
      columns(origin + 8, subLimit)
      columns(origin + 12, subLimit)
    }
    if row > 0 { rows(origin, mbLimit) }
    if inner {
      rows(origin + 4 * s, subLimit)
      rows(origin + 8 * s, subLimit)
      rows(origin + 12 * s, subLimit)
    }
  }
}
