// OWNER: NAT-06
//
// VC-1 edge filters: overlap smoothing (8.5) across intra block edges on the signed reconstruction,
// and the in-loop deblocking filter (8.6) on samples.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

enum Vc1Filters {
  // MARK: Overlap smoothing

  /// Smooths a vertical edge: [p] points at the first sample right of the edge, [stride] steps
  /// rows. Two samples each side change over [rows] rows; rounding alternates row by row.
  @inline(__always)
  static func overlapVerticalEdge(_ p: UnsafeMutablePointer<Int16>, stride: Int, rows: Int, startOdd: Bool = false) {
    if NativeSimd.enabled { dovo_vc1_overlap_v(p, stride, Int32(rows), startOdd ? 1 : 0) } else {
      overlapVerticalEdgeReference(p, stride: stride, rows: rows, startOdd: startOdd)
    }
  }

  static func overlapVerticalEdgeReference(_ p: UnsafeMutablePointer<Int16>, stride: Int, rows: Int, startOdd: Bool = false) {
    var rnd1: Int32 = startOdd ? 3 : 4
    var rnd2: Int32 = 7 - rnd1
    var q = p
    for _ in 0..<rows {
      let a = Int32(q[-2]), b = Int32(q[-1]), c = Int32(q[0]), d = Int32(q[1])
      let d1 = a &- d, d2 = a &- d &+ b &- c
      q[-2] = Int16(truncatingIfNeeded: (a &* 8 &- d1 &+ rnd1) &>> 3)
      q[-1] = Int16(truncatingIfNeeded: (b &* 8 &- d2 &+ rnd2) &>> 3)
      q[0] = Int16(truncatingIfNeeded: (c &* 8 &+ d2 &+ rnd1) &>> 3)
      q[1] = Int16(truncatingIfNeeded: (d &* 8 &+ d1 &+ rnd2) &>> 3)
      rnd1 = 7 &- rnd1
      rnd2 = 7 &- rnd2
      q += stride
    }
  }

  /// Smooths a horizontal edge: [p] points at the first sample below the edge; [columns] samples
  /// wide, rounding alternating column by column.
  @inline(__always)
  static func overlapHorizontalEdge(_ p: UnsafeMutablePointer<Int16>, stride: Int, columns: Int) {
    if NativeSimd.enabled { dovo_vc1_overlap_h(p, stride, Int32(columns)) } else {
      overlapHorizontalEdgeReference(p, stride: stride, columns: columns)
    }
  }

  static func overlapHorizontalEdgeReference(_ p: UnsafeMutablePointer<Int16>, stride: Int, columns: Int) {
    var rnd1: Int32 = 4, rnd2: Int32 = 3
    for x in 0..<columns {
      let q = p + x
      let a = Int32(q[-2 * stride]), b = Int32(q[-stride]), c = Int32(q[0]), d = Int32(q[stride])
      let d1 = a &- d, d2 = a &- d &+ b &- c
      q[-2 * stride] = Int16(truncatingIfNeeded: (a &* 8 &- d1 &+ rnd1) &>> 3)
      q[-stride] = Int16(truncatingIfNeeded: (b &* 8 &- d2 &+ rnd2) &>> 3)
      q[0] = Int16(truncatingIfNeeded: (c &* 8 &+ d2 &+ rnd1) &>> 3)
      q[stride] = Int16(truncatingIfNeeded: (d &* 8 &+ d1 &+ rnd2) &>> 3)
      rnd1 = 7 &- rnd1
      rnd2 = 7 &- rnd2
    }
  }

  // MARK: Loop filter

  /// Filters one line across an edge: [p] is the first sample after the edge, [across] steps
  /// over the edge. Returns whether the line was eligible (it decides the other three of a group).
  @inline(__always)
  static func filterLine(_ p: UnsafeMutablePointer<UInt8>, across s: Int, pq: Int32) -> Bool {
    @inline(__always) func v(_ k: Int) -> Int32 { Int32(p[k * s]) }
    var a0 = (2 &* (v(-2) &- v(1)) &- 5 &* (v(-1) &- v(0)) &+ 4) &>> 3
    let a0Sign = a0 &>> 31
    a0 = (a0 ^ a0Sign) &- a0Sign
    guard a0 < pq else { return false }
    let a1 = abs((2 &* (v(-4) &- v(-1)) &- 5 &* (v(-3) &- v(-2)) &+ 4) &>> 3)
    let a2 = abs((2 &* (v(0) &- v(3)) &- 5 &* (v(1) &- v(2)) &+ 4) &>> 3)
    guard a1 < a0 || a2 < a0 else { return false }
    var clip = v(-1) &- v(0)
    let clipSign = clip &>> 31
    clip = ((clip ^ clipSign) &- clipSign) &>> 1
    guard clip != 0 else { return false }
    let a3 = min(a1, a2)
    var d = 5 &* (a3 &- a0)
    var dSign = d &>> 31
    d = ((d ^ dSign) &- dSign) &>> 3
    dSign ^= a0Sign
    if dSign ^ clipSign == 0 {
      d = min(d, clip)
      d = (d ^ dSign) &- dSign
      p[-s] = UInt8(clamping: v(-1) &- d)
      p[0] = UInt8(clamping: v(0) &+ d)
    }
    return true
  }

  /// Filters [length] lines (a multiple of 4) of an edge: [p] is the first sample after the edge
  /// on the first line, [along] steps to the next line, [across] crosses the edge.
  @inline(__always)
  static func filterEdge(_ p: UnsafeMutablePointer<UInt8>, along: Int, across: Int, length: Int, pq: Int32) {
    // The NEON form checks each group's deciding line first (the early-out that made the plain
    // vector form slower) and filters only runs where both groups qualify side by side.
    if NativeSimd.enabled { dovo_vc1_loop_filter_edge(p, along, across, Int32(length), pq) } else {
      filterEdgeReference(p, along: along, across: across, length: length, pq: pq)
    }
  }

  static func filterEdgeReference(_ p: UnsafeMutablePointer<UInt8>, along: Int, across: Int, length: Int, pq: Int32) {
    var q = p
    for _ in 0..<(length >> 2) {
      if filterLine(q + 2 * along, across: across, pq: pq) {
        _ = filterLine(q, across: across, pq: pq)
        _ = filterLine(q + along, across: across, pq: pq)
        _ = filterLine(q + 3 * along, across: across, pq: pq)
      }
      q += 4 * along
    }
  }
}
