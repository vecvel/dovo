// OWNER: NAT-06
//
// The whole-picture stages after the macroblock layer: overlap smoothing of intra blocks (8.5,
// 10.9: all vertical edges then all horizontal ones), writing intra blocks to samples, and the
// in-loop deblocking filter (8.6, 10.10: all horizontal edges then all vertical ones, field lines
// kept apart in interlaced frames). No edge on a slice boundary is filtered. Each pass runs in
// parallel over independent macroblock columns or rows.

import Foundation

extension Vc1Context {
  /// Runs the post-macroblock stages for the picture (or field) just decoded.
  func finishPicture() {
    // X8 pictures are reconstructed and deblocked block by block as they decode.
    guard !x8Picture else { return }
    let intraPicture = pictType == .i || isBI
    if pictType != .b || isBI {
      if seq.overlap { overlapPass() }
      putIntraBlocks(bias: (!seq.isAdvanced && intraPicture && !(seq.overlap && pq >= 9)) ? 0 : 128)
    }
    guard seq.loopFilter else { return }
    if intraPicture || (pictType == .b && fcm == .progressive) {
      loopFilterAllEdges()
    } else if fcm == .frame {
      loopFilterInterlacedFrame()
    } else if pictType == .b {
      loopFilterBField()
    } else {
      loopFilterP()
    }
  }

  // MARK: Overlap smoothing

  private func lumaIntra(_ bx: Int, _ by: Int) -> Bool { blkIntra[(by + 1) * b8Stride + bx + 1] != 0 }

  private func overlapOn(_ mx: Int, _ my: Int) -> Bool { overlapMb[mbIndex(mx, my)] != 0 }

  /// Overlap smoothing (8.5, 10.9). The intra plane holds samples in picture layout, so the
  /// field-transform blocks of interlaced frames need no special case for vertical edges: each
  /// picture line is smoothed with the rounding of its parity either way. Interlaced frames smooth
  /// vertical edges only (10.9.2); no edge on a slice boundary is smoothed (7.1.2).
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
    guard fcm != .frame else { return }
    // Horizontal edges, by macroblock columns.
    DispatchQueue.concurrentPerform(iterations: cols) { mx in
      for my in 0..<rows {
        let mbi = mbIndex(mx, my)
        guard overlapOn(mx, my) else { continue }
        let topOpen = !isSliceTop(my) && overlapOn(mx, my - 1)
        for n in 0..<4 {
          let bx = 2 * mx + (n & 1), by = 2 * my + (n >> 1)
          if n < 2 && !topOpen { continue }
          guard lumaIntra(bx, by), lumaIntra(bx, by - 1) else { continue }
          let v = planes[0]
          Vc1Filters.overlapHorizontalEdge(v.base + by * 8 * v.stride + bx * 8, stride: v.stride, columns: 8)
        }
        guard topOpen else { continue }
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

  /// Filters an edge on both fields of an interlaced frame: [p] is the first sample after the
  /// edge on its first (even) line, [stride] the frame line step, [length] lines per field.
  /// Horizontal edges are crossed along columns, vertical ones along rows; field lines never mix.
  @inline(__always)
  private func filterFieldEdge(_ p: UnsafeMutablePointer<UInt8>, stride: Int, horizontal: Bool, length: Int,
                               pq: Int32) {
    for f in 0..<2 {
      if horizontal {
        Vc1Filters.filterEdge(p + f * stride, along: 1, across: 2 * stride, length: length, pq: pq)
      } else {
        Vc1Filters.filterEdge(p + f * stride, along: 2 * stride, across: 1, length: length, pq: pq)
      }
    }
  }

  /// All 8x8 block edges: I and BI pictures and fields, progressive B pictures (8.6.1, 8.6.3,
  /// 10.10.1), and interlaced frame I/BI pictures with field-line filtering (10.10.4.3). Slice tops
  /// count as picture tops.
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
          let top = d.base + my * size * d.stride + mx * size
          let topOpen = !isSliceTop(my)
          if interlacedFrame {
            if topOpen { filterFieldEdge(top, stride: d.stride, horizontal: true, length: size, pq: q) }
            if p == 0 && fieldTx[mbIndex(mx, my)] == 0 {
              filterFieldEdge(top + 8 * d.stride, stride: d.stride, horizontal: true, length: 16, pq: q)
            }
          } else {
            if topOpen { Vc1Filters.filterEdge(top, along: 1, across: d.stride, length: size, pq: q) }
            if p == 0 { Vc1Filters.filterEdge(top + 8 * d.stride, along: 1, across: d.stride, length: 16, pq: q) }
          }
        }
      }
      // Vertical edges.
      DispatchQueue.concurrentPerform(iterations: rows) { my in
        for mx in 0..<cols {
          let left = d.base + my * size * d.stride + mx * size
          if interlacedFrame {
            let lines = size >> 1
            if mx > 0 { filterFieldEdge(left, stride: d.stride, horizontal: false, length: lines, pq: q) }
            if p == 0 { filterFieldEdge(left + 8, stride: d.stride, horizontal: false, length: lines, pq: q) }
          } else {
            if mx > 0 { Vc1Filters.filterEdge(left, along: d.stride, across: 1, length: size, pq: q) }
            if p == 0 { Vc1Filters.filterEdge(left + 8, along: d.stride, across: 1, length: 16, pq: q) }
          }
        }
      }
    }
  }

  /// Interlaced frame P and B pictures (10.10.4.4): every block edge plus the transform edges of
  /// 8x4, 4x8 and 4x4 blocks, always on field lines. Frame-transform macroblocks filter both fields
  /// of each edge; field-transform ones filter each field's own blocks. The first and last rows of
  /// a slice leave out the edges the standard leaves out at the picture's top and bottom.
  private func loopFilterInterlacedFrame() {
    let q = Int32(pq)
    let rows = mbHeight, cols = mbWidth
    @inline(__always) func tt(_ mbi: Int, _ n: Int) -> Int { Int((ttBits[mbi] >> (4 * n)) & 0xF) }
    @inline(__always) func splitsRows(_ t: Int) -> Bool { t == Vc1Tt.t8x4 || t == Vc1Tt.t4x4 }
    @inline(__always) func splitsColumns(_ t: Int) -> Bool { t == Vc1Tt.t4x8 || t == Vc1Tt.t4x4 }
    let dy = destination(0), dc = [destination(1), destination(2)]
    let ys = dy.stride
    // Horizontal edges (Figure 155).
    DispatchQueue.concurrentPerform(iterations: cols) { mx in
      for my in 0..<rows {
        let mbi = mbIndex(mx, my)
        let first = isSliceTop(my), last = isSliceBottom(my)
        let mb = dy.base + my * 16 * ys + mx * 16
        if fieldTx[mbi] == 0 {
          for n in 0..<4 {
            let blk = mb + (n & 1) * 8 + (n >> 1) * 8 * ys
            let upper = n < 2
            if (upper ? !first : !last) && splitsRows(tt(mbi, n)) {
              filterFieldEdge(blk + 4 * ys, stride: ys, horizontal: true, length: 8, pq: q)
            }
            if upper || !last { filterFieldEdge(blk + 8 * ys, stride: ys, horizontal: true, length: 8, pq: q) }
          }
        } else {
          // Block n holds field (n >> 1) of its eight columns: frame lines (n >> 1), +2, … +14.
          for n in 0..<4 {
            let line = mb + (n & 1) * 8 + (n >> 1) * ys
            if splitsRows(tt(mbi, n)) {
              Vc1Filters.filterEdge(line + 8 * ys, along: 1, across: 2 * ys, length: 8, pq: q)
            }
            if !last { Vc1Filters.filterEdge(line + 16 * ys, along: 1, across: 2 * ys, length: 8, pq: q) }
          }
        }
        for c in 0..<2 {
          let d = dc[c]
          let blk = d.base + my * 8 * d.stride + mx * 8
          if !first && !last && splitsRows(tt(mbi, 4 + c)) {
            filterFieldEdge(blk + 4 * d.stride, stride: d.stride, horizontal: true, length: 8, pq: q)
          }
          if !last { filterFieldEdge(blk + 8 * d.stride, stride: d.stride, horizontal: true, length: 8, pq: q) }
        }
      }
    }
    // Vertical edges (Figure 156).
    DispatchQueue.concurrentPerform(iterations: rows) { my in
      for mx in 0..<cols {
        let mbi = mbIndex(mx, my)
        let lastColumn = mx == cols - 1
        let mb = dy.base + my * 16 * ys + mx * 16
        if fieldTx[mbi] == 0 {
          for n in 0..<4 {
            let blk = mb + (n & 1) * 8 + (n >> 1) * 8 * ys
            if splitsColumns(tt(mbi, n)) {
              filterFieldEdge(blk + 4, stride: ys, horizontal: false, length: 4, pq: q)
            }
            if n & 1 == 0 || !lastColumn {
              filterFieldEdge(blk + 8, stride: ys, horizontal: false, length: 4, pq: q)
            }
          }
        } else {
          for n in 0..<4 {
            let line = mb + (n & 1) * 8 + (n >> 1) * ys
            if splitsColumns(tt(mbi, n)) {
              Vc1Filters.filterEdge(line + 4, along: 2 * ys, across: 1, length: 8, pq: q)
            }
            if n & 1 == 0 || !lastColumn {
              Vc1Filters.filterEdge(line + 8, along: 2 * ys, across: 1, length: 8, pq: q)
            }
          }
        }
        for c in 0..<2 {
          let d = dc[c]
          let blk = d.base + my * 8 * d.stride + mx * 8
          if splitsColumns(tt(mbi, 4 + c)) {
            filterFieldEdge(blk + 4, stride: d.stride, horizontal: false, length: 4, pq: q)
          }
          if !lastColumn { filterFieldEdge(blk + 8, stride: d.stride, horizontal: false, length: 4, pq: q) }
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

  /// The P picture rules (progressive and field pictures). Each block filters its bottom (then
  /// right) edge before its own internal transform edge, chroma blocks included: the filters
  /// read samples the previous one wrote, so the order is part of the result.
  private func loopFilterP() {
    let q = Int32(pq)
    let rows = mbHeight, cols = mbWidth
    for p in 0..<3 {
      let d = destination(p)
      let size = p == 0 ? 16 : 8
      let blockList = p == 0 ? [0, 1, 2, 3] : [p + 3]
      // Horizontal edges: each block's bottom edge, then its internal y=4 edge.
      DispatchQueue.concurrentPerform(iterations: cols) { mx in
        for my in 0..<rows {
          for n in blockList {
            let bx = p == 0 ? (n & 1) * 8 : 0, by = p == 0 ? (n >> 1) * 8 : 0
            let origin = d.base + (my * size + by) * d.stride + mx * size + bx
            let a = blockInfo(mx: mx, my: my, n: n)
            var below: BlockInfo?
            if p == 0 && n < 2 { below = blockInfo(mx: mx, my: my, n: n + 2) }
            else if !isSliceBottom(my) { below = blockInfo(mx: mx, my: my + 1, n: p == 0 ? n - 2 : n) }
            if let below {
              let edge = origin + 8 * d.stride
              if needsFullEdge(a, below) {
                Vc1Filters.filterEdge(edge, along: 1, across: d.stride, length: 8, pq: q)
              } else {
                if a.cbp & 8 != 0 || below.cbp & 2 != 0 { Vc1Filters.filterEdge(edge + 4, along: 1, across: d.stride, length: 4, pq: q) }
                if a.cbp & 4 != 0 || below.cbp & 1 != 0 { Vc1Filters.filterEdge(edge, along: 1, across: d.stride, length: 4, pq: q) }
              }
            }
            if a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t8x4 {
              if a.cbp & 10 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride + 4, along: 1, across: d.stride, length: 4, pq: q) }
              if a.cbp & 5 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride, along: 1, across: d.stride, length: 4, pq: q) }
            }
          }
        }
      }
      // Vertical edges: each block's right edge, then its internal x=4 edge.
      DispatchQueue.concurrentPerform(iterations: rows) { my in
        for mx in 0..<cols {
          for n in blockList {
            let bx = p == 0 ? (n & 1) * 8 : 0, by = p == 0 ? (n >> 1) * 8 : 0
            let origin = d.base + (my * size + by) * d.stride + mx * size + bx
            let a = blockInfo(mx: mx, my: my, n: n)
            var right: BlockInfo?
            if p == 0 && n & 1 == 0 { right = blockInfo(mx: mx, my: my, n: n + 1) }
            else if mx + 1 < cols { right = blockInfo(mx: mx + 1, my: my, n: p == 0 ? n - 1 : n) }
            if let right {
              let edge = origin + 8
              if needsFullEdge(a, right) {
                Vc1Filters.filterEdge(edge, along: d.stride, across: 1, length: 8, pq: q)
              } else {
                if a.cbp & 8 != 0 || right.cbp & 4 != 0 {
                  Vc1Filters.filterEdge(edge + 4 * d.stride, along: d.stride, across: 1, length: 4, pq: q)
                }
                if a.cbp & 2 != 0 || right.cbp & 1 != 0 { Vc1Filters.filterEdge(edge, along: d.stride, across: 1, length: 4, pq: q) }
              }
            }
            if a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t4x8 {
              if a.cbp & 12 != 0 { Vc1Filters.filterEdge(origin + 4 + 4 * d.stride, along: d.stride, across: 1, length: 4, pq: q) }
              if a.cbp & 3 != 0 { Vc1Filters.filterEdge(origin + 4, along: d.stride, across: 1, length: 4, pq: q) }
            }
          }
        }
      }
    }
  }

  /// B field pictures: every block edge, then internal transform edges by the block's own pattern.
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
            let bottomOfMb = p != 0 || n >= 2
            if !bottomOfMb || !isSliceBottom(my) {
              Vc1Filters.filterEdge(origin + 8 * d.stride, along: 1, across: d.stride, length: 8, pq: q)
            }
            if a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t8x4 {
              if a.cbp & 10 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride + 4, along: 1, across: d.stride, length: 4, pq: q) }
              if a.cbp & 5 != 0 { Vc1Filters.filterEdge(origin + 4 * d.stride, along: 1, across: d.stride, length: 4, pq: q) }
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
            let rightOfMb = p != 0 || n & 1 == 1
            if !rightOfMb || mx + 1 < cols {
              Vc1Filters.filterEdge(origin + 8, along: d.stride, across: 1, length: 8, pq: q)
            }
            if a.tt == Vc1Tt.t4x4 || a.tt == Vc1Tt.t4x8 {
              if a.cbp & 12 != 0 { Vc1Filters.filterEdge(origin + 4 + 4 * d.stride, along: d.stride, across: 1, length: 4, pq: q) }
              if a.cbp & 3 != 0 { Vc1Filters.filterEdge(origin + 4, along: d.stride, across: 1, length: 4, pq: q) }
            }
          }
        }
      }
    }
  }
}
