// OWNER: NAT-06
//
// The VP8 loop filters (RFC 6386 section 15): the normal filter (macroblock edges with the
// 27/18/9 taps, subblock edges with the common filter) on all three planes, and the simple filter
// on luma only. Macroblocks are filtered in raster order as a wavefront: a macroblock's top edge
// reaches into the row above, whose right neighbour filters its own left edge first.

import Foundation

/// Filter strength of one macroblock (15.4).
private struct Vp8EdgeParams {
  var level: Int32
  var interior: Int32
  var hevThreshold: Int32
}

extension Vp8Decoder {
  func loopFilterFrame(_ picture: VpxPicture<UInt8>) {
    guard let info = mbInfo else { return }
    // Filter level by segment, reference frame and mode class (0 B_PRED, 1 other intra, 2 ZEROMV,
    // 3 NEAREST/NEAR/NEW, 4 SPLITMV).
    var levels = [Int32](repeating: 0, count: 4 * 4 * 5)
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
          levels[(s * 4 + ref) * 5 + modeClass] = Int32(min(max(level, 0), 63))
        }
      }
    }
    let sharpness = filterSharpness
    let key = keyFrame
    func params(_ level: Int32) -> Vp8EdgeParams {
      var interior = level
      if sharpness > 0 {
        interior >>= sharpness > 4 ? 2 : 1
        interior = min(interior, Int32(9 - sharpness))
      }
      interior = max(interior, 1)
      var hev: Int32 = level >= 15 ? 1 : 0
      if level >= 40 { hev += 1 }
      if level >= 20 && !key { hev += 1 }
      return Vp8EdgeParams(level: level, interior: interior, hevThreshold: hev)
    }
    let table = (0..<64).map { params(Int32($0)) }
    let simple = filterSimple
    let stride = mbStride
    levels.withUnsafeBufferPointer { levelsP in
    table.withUnsafeBufferPointer { tableP in
      VpxParallel.wavefront(rows: mbRows, cols: mbCols, lag: 1) { row, col in
        let mb = info[(row + 1) * stride + col + 1]
        let modeClass: Int
        switch mb.yMode {
        case Vp8Mode.bPred: modeClass = 0
        case Vp8Mode.zeroMv: modeClass = 2
        case Vp8Mode.splitMv: modeClass = 4
        case Vp8Mode.nearestMv, Vp8Mode.nearMv, Vp8Mode.newMv: modeClass = 3
        default: modeClass = 1
        }
        let level = levelsP[(Int(mb.segmentId) * 4 + Int(mb.refFrame)) * 5 + modeClass]
        guard level > 0 else { return }
        let p = tableP[Int(level)]
        let inner = mb.hasCoefficients || mb.yMode == Vp8Mode.bPred || mb.yMode == Vp8Mode.splitMv
        if simple {
          Vp8Filters.simpleMacroblock(picture.y, row: row, col: col, p: p, inner: inner)
        } else {
          Vp8Filters.normalMacroblock(picture, row: row, col: col, p: p, inner: inner)
        }
      }
    }
    }
  }
}

private enum Vp8Filters {
  static func normalMacroblock(_ picture: VpxPicture<UInt8>, row: Int, col: Int, p: Vp8EdgeParams, inner: Bool) {
    let mbLimit = (p.level + 2) * 2 + p.interior
    let subLimit = p.level * 2 + p.interior
    filterPlane(picture.y, 16, row: row, col: col, p: p, inner: inner, mbLimit: mbLimit, subLimit: subLimit)
    filterPlane(picture.u, 8, row: row, col: col, p: p, inner: inner, mbLimit: mbLimit, subLimit: subLimit)
    filterPlane(picture.v, 8, row: row, col: col, p: p, inner: inner, mbLimit: mbLimit, subLimit: subLimit)
  }

  @inline(__always)
  private static func filterPlane(_ plane: VpxPlane<UInt8>, _ size: Int, row: Int, col: Int, p: Vp8EdgeParams,
                                  inner: Bool, mbLimit: Int32, subLimit: Int32) {
    let s = plane.stride
    let origin = plane.pointer(col * size, row * size)
    if col > 0 { edge(origin, step: 1, along: s, count: size, limit: mbLimit, p: p, macroblock: true) }
    if inner {
      var x = 4
      while x < size {
        edge(origin + x, step: 1, along: s, count: size, limit: subLimit, p: p, macroblock: false)
        x += 4
      }
    }
    if row > 0 { edge(origin, step: s, along: 1, count: size, limit: mbLimit, p: p, macroblock: true) }
    if inner {
      var y = 4
      while y < size {
        edge(origin + y * s, step: s, along: 1, count: size, limit: subLimit, p: p, macroblock: false)
        y += 4
      }
    }
  }

  static func simpleMacroblock(_ plane: VpxPlane<UInt8>, row: Int, col: Int, p: Vp8EdgeParams, inner: Bool) {
    let mbLimit = (p.level + 2) * 2 + p.interior
    let subLimit = p.level * 2 + p.interior
    let s = plane.stride
    let origin = plane.pointer(col * 16, row * 16)
    if col > 0 { simpleEdge(origin, step: 1, along: s, limit: mbLimit) }
    if inner {
      simpleEdge(origin + 4, step: 1, along: s, limit: subLimit)
      simpleEdge(origin + 8, step: 1, along: s, limit: subLimit)
      simpleEdge(origin + 12, step: 1, along: s, limit: subLimit)
    }
    if row > 0 { simpleEdge(origin, step: s, along: 1, limit: mbLimit) }
    if inner {
      simpleEdge(origin + 4 * s, step: s, along: 1, limit: subLimit)
      simpleEdge(origin + 8 * s, step: s, along: 1, limit: subLimit)
      simpleEdge(origin + 12 * s, step: s, along: 1, limit: subLimit)
    }
  }

  @inline(__always)
  private static func s8(_ v: Int32) -> Int32 { v < -128 ? -128 : (v > 127 ? 127 : v) }

  @inline(__always)
  private static func u8(_ v: Int32) -> UInt8 { UInt8(truncatingIfNeeded: v < 0 ? 0 : (v > 255 ? 255 : v)) }

  /// Filters `count` segments across an edge. `step` crosses the edge (q0 at the pointer, p0 one
  /// step back); `along` moves to the next segment.
  @inline(__always)
  private static func edge(_ start: UnsafeMutablePointer<UInt8>, step: Int, along: Int, count: Int,
                           limit: Int32, p: Vp8EdgeParams, macroblock: Bool) {
    let interior = p.interior, hevT = p.hevThreshold
    var q = start
    for _ in 0..<count {
      let p3 = Int32(q[-4 * step]), p2 = Int32(q[-3 * step]), p1 = Int32(q[-2 * step]), p0 = Int32(q[-step])
      let q0 = Int32(q[0]), q1 = Int32(q[step]), q2 = Int32(q[2 * step]), q3 = Int32(q[3 * step])
      if abs(p0 - q0) * 2 + (abs(p1 - q1) >> 1) <= limit
        && abs(p3 - p2) <= interior && abs(p2 - p1) <= interior && abs(p1 - p0) <= interior
        && abs(q3 - q2) <= interior && abs(q2 - q1) <= interior && abs(q1 - q0) <= interior {
        let hev = abs(p1 - p0) > hevT || abs(q1 - q0) > hevT
        if macroblock {
          if hev {
            common(q, step, p1, p0, q0, q1, outer: true)
          } else {
            let w = s8(s8(p1 - q1) + 3 * (q0 - p0))
            var a = (27 * w + 63) >> 7
            q[-step] = u8(p0 + a); q[0] = u8(q0 - a)
            a = (18 * w + 63) >> 7
            q[-2 * step] = u8(p1 + a); q[step] = u8(q1 - a)
            a = (9 * w + 63) >> 7
            q[-3 * step] = u8(p2 + a); q[2 * step] = u8(q2 - a)
          }
        } else {
          common(q, step, p1, p0, q0, q1, outer: hev)
        }
      }
      q += along
    }
  }

  /// The common adjustment (15.2): p0/q0 always, p1/q1 too when the outer taps were not used.
  @inline(__always)
  private static func common(_ q: UnsafeMutablePointer<UInt8>, _ step: Int, _ p1: Int32, _ p0: Int32,
                             _ q0: Int32, _ q1: Int32, outer: Bool) {
    var a = 3 * (q0 - p0)
    if outer { a += s8(p1 - q1) }
    a = s8(a)
    let f1 = min(a + 4, 127) >> 3
    let f2 = min(a + 3, 127) >> 3
    q[-step] = u8(p0 + f2)
    q[0] = u8(q0 - f1)
    if !outer {
      let b = (f1 + 1) >> 1
      q[-2 * step] = u8(p1 + b)
      q[step] = u8(q1 - b)
    }
  }

  @inline(__always)
  private static func simpleEdge(_ start: UnsafeMutablePointer<UInt8>, step: Int, along: Int, limit: Int32) {
    var q = start
    for _ in 0..<16 {
      let p1 = Int32(q[-2 * step]), p0 = Int32(q[-step]), q0 = Int32(q[0]), q1 = Int32(q[step])
      if abs(p0 - q0) * 2 + (abs(p1 - q1) >> 1) <= limit {
        common(q, step, p1, p0, q0, q1, outer: true)
      }
      q += along
    }
  }
}
