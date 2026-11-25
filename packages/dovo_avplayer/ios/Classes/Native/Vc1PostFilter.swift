// OWNER: NAT-06
//
// The whole-picture stages after the macroblock layer: overlap smoothing of intra blocks (8.5,
// all vertical edges then all horizontal ones), writing intra blocks to samples, and the in-loop
// deblocking filter (8.6, all horizontal edges then all vertical ones). Each pass runs in parallel
// over independent macroblock columns or rows.

import Foundation

extension Vc1Context {
  /// Runs the post-macroblock stages for the picture (or field) just decoded.
  func finishPicture() {
    let intraPicture = pictType == .i || isBI
    if pictType != .b || isBI {
      if seq.overlap { overlapPass() }
      putIntraBlocks(bias: (!seq.isAdvanced && intraPicture && !(seq.overlap && pq >= 9)) ? 0 : 128)
    }
    guard seq.loopFilter else { return }
    if intraPicture || (pictType == .b && fcm == .progressive) || fcm == .frame {
      loopFilterAllEdges()
    } else if pictType == .b {
      loopFilterBField()
    } else {
      loopFilterP()
    }
  }

  // MARK: Overlap smoothing

  private func lumaIntra(_ bx: Int, _ by: Int) -> Bool { blkIntra[(by + 1) * b8Stride + bx + 1] != 0 }

  private func overlapOn(_ mx: Int, _ my: Int) -> Bool {
    let i = mbIndex(mx, my)
    return overlapMb[i] != 0 && (fcm != .frame || fieldTx[i] == 0)
  }

  private func overlapPass() {
    let rows = mbHeight, cols = mbWidth
    let planes = (0..<3).map { intraDestination($0) }
    // Vertical edges, by macroblock rows.
    DispatchQueue.concurrentPerform(iterations: rows) { my in
      for mx in 0..<cols {
        let mbi = mbIndex(mx, my)
        guard overlapOn(mx, my) else { continue }
        for n in 0..<4 {
          let bx = 2 * mx + (n & 1), by = 2 * my + (n >> 1)
          guard bx > 0, lumaIntra(bx, by), lumaIntra(bx - 1, by) else { continue }
          if n & 1 == 0 && !overlapOn(mx - 1, my) { continue }
          let v = planes[0]
          Vc1Filters.overlapVerticalEdge(v.base + by * 8 * v.stride + bx * 8, stride: v.stride, rows: 8)
        }
        guard mx > 0, overlapOn(mx - 1, my) else { continue }
        for p in 1...2 {
          let bit = UInt8(1 << (p + 3))
          guard mbIntraBits[mbi] & bit != 0, mbIntraBits[mbi - 1] & bit != 0 else { continue }
          let v = planes[p]
          Vc1Filters.overlapVerticalEdge(v.base + my * 8 * v.stride + mx * 8, stride: v.stride, rows: 8)
        }
      }
    }
    // Horizontal edges, by macroblock columns.
    DispatchQueue.concurrentPerform(iterations: cols) { mx in
      for my in 0..<rows {
        let mbi = mbIndex(mx, my)
        guard overlapOn(mx, my) else { continue }
        for n in 0..<4 {
          let bx = 2 * mx + (n & 1), by = 2 * my + (n >> 1)
          guard by > 0, lumaIntra(bx, by), lumaIntra(bx, by - 1) else { continue }
          if n < 2 && !overlapOn(mx, my - 1) { continue }
          let v = planes[0]
          Vc1Filters.overlapHorizontalEdge(v.base + by * 8 * v.stride + bx * 8, stride: v.stride, columns: 8)
        }
        guard my > 0, overlapOn(mx, my - 1) else { continue }
        for p in 1...2 {
          let bit = UInt8(1 << (p + 3))
          guard mbIntraBits[mbi] & bit != 0, mbIntraBits[mbi - mbStride] & bit != 0 else { continue }
          let v = planes[p]
          Vc1Filters.overlapHorizontalEdge(v.base + my * 8 * v.stride + mx * 8, stride: v.stride, columns: 8)
        }
      }
    }
  }

  private func putIntraBlocks(bias: Int32) {
    let planes = (0..<3).map { intraDestination($0) }
    let dests = (0..<3).map { destination($0) }
    DispatchQueue.concurrentPerform(iterations: mbHeight) { my in
      for mx in 0..<mbWidth {
        let bitsMb = mbIntraBits[mbIndex(mx, my)]
        guard bitsMb != 0 else { continue }
        for n in 0..<6 where bitsMb & UInt8(1 << n) != 0 {
          let p = n < 4 ? 0 : n - 3
          let size = p == 0 ? 16 : 8
          let x = mx * size + (p == 0 ? (n & 1) * 8 : 0)
          let y = my * size + (p == 0 ? (n >> 1) * 8 : 0)
          let src = planes[p].base + y * planes[p].stride + x
          let dst = dests[p].base + y * dests[p].stride + x
          Vc1Transform.put(src, blockStride: planes[p].stride, to: dst, stride: dests[p].stride, bias: bias)
        }
      }
    }
  }

  // MARK: Loop filter

  /// All 8x8 block edges (I and BI pictures, progressive B pictures, interlaced frames; field
  /// lines are filtered separately in interlaced frames).
  private func loopFilterAllEdges() {
    let q = Int32(pq)
    let interlacedFrame = fcm == .frame
    let rows = mbHeight, cols = mbWidth
    for p in 0..<3 {
      let d = destination(p)
      let size = p == 0 ? 16 : 8
      // Horizontal edges.
      DispatchQueue.concurrentPerform(iterations: cols) { mx in
        for my in 0..<rows {
          let ft = fieldTx[mbIndex(mx, my)] != 0
          let top = d.base + my * size * d.stride + mx * size
          if interlacedFrame {
            if my > 0 {
              Vc1Filters.filterEdge(top, along: 1, across: 2 * d.stride, length: size, pq: q)
              Vc1Filters.filterEdge(top + d.stride, along: 1, across: 2 * d.stride, length: size, pq: q)
            }
            if p == 0 && !ft {
              Vc1Filters.filterEdge(top + 8 * d.stride, along: 1, across: 2 * d.stride, length: 16, pq: q)
              Vc1Filters.filterEdge(top + 9 * d.stride, along: 1, across: 2 * d.stride, length: 16, pq: q)
            }
          } else {
            if my > 0 { Vc1Filters.filterEdge(top, along: 1, across: d.stride, length: size, pq: q) }
            if p == 0 { Vc1Filters.filterEdge(top + 8 * d.stride, along: 1, across: d.stride, length: 16, pq: q) }
          }
        }
      }
      // Vertical edges.
      DispatchQueue.concurrentPerform(iterations: rows) { my in
        for mx in 0..<cols {
          let left = d.base + my * size * d.stride + mx * size
          if mx > 0 { Vc1Filters.filterEdge(left, along: d.stride, across: 1, length: size, pq: q) }
          if p == 0 { Vc1Filters.filterEdge(left + 8, along: d.stride, across: 1, length: 16, pq: q) }
        }
      }
    }
  }

  /// Per-block information for the P loop filter rules.
  private struct BlockInfo {
    var intra: Bool
    /// Coded 4x4 sub-blocks: bit 0 top-left, 1 top-right, 2 bottom-left, 3 bottom-right.
    var cbp: Int
    var tt: Int
    var mv: SIMD2<Int16>
    var field: UInt8
  }

  private func blockInfo(mx: Int, my: Int, n: Int) -> BlockInfo {
    let mbi = mbIndex(mx, my)
    let cbp = Int((cbpBits[mbi] >> (4 * n)) & 0xF)
    let tt = Int((ttBits[mbi] >> (4 * n)) & 0xF)
    if n < 4 {
      let xy = blockIndex(mx, my, n)
      return BlockInfo(intra: blkIntra[xy] != 0, cbp: cbp, tt: tt, mv: mv[0][xy], field: mvField[0][xy])
    }
    return BlockInfo(intra: mbIntraBits[mbi] & UInt8(1 << n) != 0, cbp: cbp, tt: tt, mv: chromaMv[mbi],
                     field: chromaMvField[mbi])
  }

  private func needsFullEdge(_ a: BlockInfo, _ b: BlockInfo) -> Bool {
    a.intra || b.intra || a.mv != b.mv || (fieldMode && a.field != b.field)
  }

  /// The P picture rules (progressive and field pictures).
  private func loopFilterP() {
    let q = Int32(pq)
    let rows = mbHeight, cols = mbWidth
    for p in 0..<3 {
      let d = destination(p)
      let size = p == 0 ? 16 : 8
      let blockList = p == 0 ? [0, 1, 2, 3] : [p + 3]
      // Horizontal edges: each block's internal y=4 edge and its bottom edge.
      DispatchQueue.concurrentPerform(iterations: cols) { mx in
        for my in 0..<rows {
          for n in blockList {
            let bx = p == 0 ? (n & 1) * 8 : 0, by = p == 0 ? (n >> 1) * 8 : 0
            let origin = d.base + (my * size + by) * d.stride + mx * size + bx
            let a = blockInfo(mx: mx, my: my, n: n)
            if p == 0 && (a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t8x4) {
              if a.cbp & 5 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride, along: 1, across: d.stride, length: 4, pq: q) }
              if a.cbp & 10 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride + 4, along: 1, across: d.stride, length: 4, pq: q) }
            }
            let below: BlockInfo
            if p == 0 && n < 2 { below = blockInfo(mx: mx, my: my, n: n + 2) }
            else if my + 1 < rows { below = blockInfo(mx: mx, my: my + 1, n: p == 0 ? n - 2 : n) }
            else { continue }
            let edge = origin + 8 * d.stride
            if needsFullEdge(a, below) {
              Vc1Filters.filterEdge(edge, along: 1, across: d.stride, length: 8, pq: q)
            } else {
              if a.cbp & 4 != 0 || below.cbp & 1 != 0 { Vc1Filters.filterEdge(edge, along: 1, across: d.stride, length: 4, pq: q) }
              if a.cbp & 8 != 0 || below.cbp & 2 != 0 { Vc1Filters.filterEdge(edge + 4, along: 1, across: d.stride, length: 4, pq: q) }
            }
          }
        }
      }
      // Vertical edges: each block's internal x=4 edge and its right edge.
      DispatchQueue.concurrentPerform(iterations: rows) { my in
        for mx in 0..<cols {
          for n in blockList {
            let bx = p == 0 ? (n & 1) * 8 : 0, by = p == 0 ? (n >> 1) * 8 : 0
            let origin = d.base + (my * size + by) * d.stride + mx * size + bx
            let a = blockInfo(mx: mx, my: my, n: n)
            if p == 0 && (a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t4x8) {
              if a.cbp & 3 != 0 { Vc1Filters.filterEdge(origin + 4, along: d.stride, across: 1, length: 4, pq: q) }
              if a.cbp & 12 != 0 { Vc1Filters.filterEdge(origin + 4 + 4 * d.stride, along: d.stride, across: 1, length: 4, pq: q) }
            }
            let right: BlockInfo
            if p == 0 && n & 1 == 0 { right = blockInfo(mx: mx, my: my, n: n + 1) }
            else if mx + 1 < cols { right = blockInfo(mx: mx + 1, my: my, n: p == 0 ? n - 1 : n) }
            else { continue }
            let edge = origin + 8
            if needsFullEdge(a, right) {
              Vc1Filters.filterEdge(edge, along: d.stride, across: 1, length: 8, pq: q)
            } else {
              if a.cbp & 2 != 0 || right.cbp & 1 != 0 { Vc1Filters.filterEdge(edge, along: d.stride, across: 1, length: 4, pq: q) }
              if a.cbp & 8 != 0 || right.cbp & 4 != 0 {
                Vc1Filters.filterEdge(edge + 4 * d.stride, along: d.stride, across: 1, length: 4, pq: q)
              }
            }
          }
        }
      }
    }
  }

  /// B field pictures: every block edge, internal transform edges by the block's own pattern.
  private func loopFilterBField() {
    let q = Int32(pq)
    let rows = mbHeight, cols = mbWidth
    for p in 0..<3 {
      let d = destination(p)
      let size = p == 0 ? 16 : 8
      let blockList = p == 0 ? [0, 1, 2, 3] : [p + 3]
      DispatchQueue.concurrentPerform(iterations: cols) { mx in
        for my in 0..<rows {
          for n in blockList {
            let bx = p == 0 ? (n & 1) * 8 : 0, by = p == 0 ? (n >> 1) * 8 : 0
            let origin = d.base + (my * size + by) * d.stride + mx * size + bx
            let a = blockInfo(mx: mx, my: my, n: n)
            if p == 0 && (a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t8x4) {
              if a.cbp & 5 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride, along: 1, across: d.stride, length: 4, pq: q) }
              if a.cbp & 10 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride + 4, along: 1, across: d.stride, length: 4, pq: q) }
            }
            let bottomOfMb = p != 0 || n >= 2
            if !bottomOfMb || my + 1 < rows {
              Vc1Filters.filterEdge(origin + 8 * d.stride, along: 1, across: d.stride, length: 8, pq: q)
            }
          }
        }
      }
      DispatchQueue.concurrentPerform(iterations: rows) { my in
        for mx in 0..<cols {
          for n in blockList {
            let bx = p == 0 ? (n & 1) * 8 : 0, by = p == 0 ? (n >> 1) * 8 : 0
            let origin = d.base + (my * size + by) * d.stride + mx * size + bx
            let a = blockInfo(mx: mx, my: my, n: n)
            if p == 0 && (a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t4x8) {
              if a.cbp & 3 != 0 { Vc1Filters.filterEdge(origin + 4, along: d.stride, across: 1, length: 4, pq: q) }
              if a.cbp & 12 != 0 { Vc1Filters.filterEdge(origin + 4 + 4 * d.stride, along: d.stride, across: 1, length: 4, pq: q) }
            }
            let rightOfMb = p != 0 || n & 1 == 1
            if !rightOfMb || mx + 1 < cols {
              Vc1Filters.filterEdge(origin + 8, along: d.stride, across: 1, length: 8, pq: q)
            }
          }
        }
      }
    }
  }
}
