// OWNER: NAT-06
//
// The VP9 loop filter (VP9 bitstream specification, 8.8). One call filters one superblock: each
// plane, vertical edges then horizontal edges, edges in increasing order. The frame pipeline
// (Vp9Decoder.swift) runs superblocks in raster order as a wavefront one superblock row behind
// reconstruction (a superblock's horizontal edges reach into the row above, which its right
// neighbour's vertical edges also touch, so row r trails row r - 1 by one superblock). Every
// decision of 8.8.2-8.8.4 is constant over runs of four samples along an edge, so decisions are
// made per run and the sample filters of 8.8.5 run on four SIMD lanes at once, with the masks
// selecting between the narrow, 8-wide and 16-wide results per lane.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

struct Vp9LoopFilterLevels {
  /// LvlLookup[segment][ref][mode type] (8.8.1), flattened [8][4][2].
  var levels = [UInt8](repeating: 0, count: 64)
  var sharpness = 0
}

/// The loop filter of the frame being decoded: its levels and limits, read by the filter threads.
final class Vp9LoopFilter {
  private let levels: UnsafeMutablePointer<UInt8>
  /// limit, blimit and thresh by level (8.8.4).
  private let limits: UnsafeMutablePointer<Int32>

  init() {
    levels = .allocate(capacity: 64)
    levels.initialize(repeating: 0, count: 64)
    limits = .allocate(capacity: 64 * 3)
    limits.initialize(repeating: 0, count: 64 * 3)
  }

  deinit {
    levels.deallocate()
    limits.deallocate()
  }

  func prepare(_ params: Vp9LoopFilterLevels) {
    for i in 0..<64 { levels[i] = params.levels[i] }
    let sharp = params.sharpness
    let shift = sharp > 4 ? 2 : (sharp > 0 ? 1 : 0)
    for lvl in 0..<64 {
      let limit = sharp > 0 ? min(max(lvl >> shift, 1), 9 - sharp) : max(1, lvl >> shift)
      limits[lvl * 3] = Int32(limit)
      limits[lvl * 3 + 1] = Int32(2 * (lvl + 2) + limit)
      limits[lvl * 3 + 2] = Int32(lvl >> 4)
    }
  }

  /// Filters the superblock at superblock row `row`, column `col`.
  func superblock<P: VpxSample>(_ f: Vp9FrameState, _ picture: VpxPicture<P>, row: Int, col: Int) {
    for plane in 0..<3 {
      filter(f, picture.plane(plane), plane: plane, pass: 0, row: row * 8, col: col * 8)
      filter(f, picture.plane(plane), plane: plane, pass: 1, row: row * 8, col: col * 8)
    }
  }

  /// The superblock loop filter process (8.8.2) for one plane and direction.
  private func filter<P: VpxSample>(_ f: Vp9FrameState, _ pl: VpxPlane<P>, plane: Int, pass: Int, row: Int, col: Int) {
    let subX = plane > 0 ? f.subsamplingX : 0
    let subY = plane > 0 ? f.subsamplingY : 0
    let frameSubX = f.subsamplingX, frameSubY = f.subsamplingY
    let sub = pass == 0 ? subX : subY
    let edgeLen = 64 >> (pass == 0 ? subY : subX)
    let miRows = f.miRows, miCols = f.miCols
    let bitDepth = f.bitDepth
    let miSizes = f.miSizes!, txSizes = f.txSizes!, skips = f.skips!
    let refFrames = f.refFrames!, segmentIds = f.segmentIds!, yModes = f.yModes!
    let levels = self.levels, limits = self.limits
    for edge in 0..<(16 >> sub) {
      var i = 0
      while i < edgeLen {
        defer { i += 4 }
        let x = pass == 0 ? col * 8 + edge * (4 << subX) : col * 8 + (i << subX)
        let y = pass == 0 ? row * 8 + (i << subY) : row * 8 + edge * (4 << subY)
        // onScreen (step 13).
        if x >= 8 * miCols || y >= 8 * miRows { continue }
        if pass == 0 && x == 0 { continue }
        if pass == 1 && y == 0 { continue }
        let loopCol = ((x >> 3) >> subX) << subX
        let loopRow = ((y >> 3) >> subY) << subY
        let pos = loopRow * miCols + loopCol
        let miSize = Int(miSizes[pos])
        let txSize = Int(txSizes[pos])
        var txSz = txSize
        if plane > 0 {
          if miSize < Vp9.block8x8 {
            txSz = Vp9.tx4x4
          } else {
            let uv = Vp9L.ssSize[miSize * 4 + frameSubX * 2 + frameSubY]
            txSz = uv == Vp9.blockInvalid ? Vp9.tx4x4 : min(txSize, Vp9L.maxTxSize[uv])
          }
        }
        let sbSize = sub == 0 ? miSize : max(Vp9.block16x16, miSize)
        let skip = skips[pos] != 0
        let isIntra = refFrames[2 * pos] <= Vp9.intraFrame
        let isBlockEdge = pass == 0 ? x % (8 * Vp9L.num8x8W[sbSize]) == 0 : y % (8 * Vp9L.num8x8H[sbSize]) == 0
        let isTxEdge: Bool
        if pass == 1 && subX == 1 && (miCols & 1) == 1 && (edge & 1) == 1 && (x + 8) >= miCols * 8 {
          isTxEdge = false
        } else {
          isTxEdge = edge % (1 << txSz) == 0
        }
        let is32Edge = edge % 8 == 0
        guard isBlockEdge || (isTxEdge && (isIntra || !skip)) else { continue }
        // Filter size (8.8.3).
        let baseSize = (txSz == Vp9.tx4x4 && is32Edge) ? Vp9.tx8x8 : min(Vp9.tx16x16, txSz)
        var filterSize = baseSize
        if baseSize == Vp9.tx16x16 {
          if pass == 0 && subX == 1 && (x >> 3) == miCols - 1 { filterSize = Vp9.tx8x8 }
          if pass == 1 && subY == 1 && (y >> 3) == miRows - 1 { filterSize = Vp9.tx8x8 }
        }
        // Strength (8.8.4).
        let segment = Int(segmentIds[pos])
        let ref = max(Int(refFrames[2 * pos]), 0)
        let mode = yModes[pos]
        let modeType = (mode == Vp9.nearestMv || mode == Vp9.nearMv || mode == Vp9.newMv) ? 1 : 0
        let lvl = Int(levels[(segment * 4 + ref) * 2 + modeType])
        guard lvl > 0 else { continue }
        let q0 = pl.pointer(x >> subX, y >> subY)
        if pass == 0 {
          Vp9EdgeFilter.run(q0, across: 1, along: pl.stride, size: filterSize, limit: limits[lvl * 3],
                            blimit: limits[lvl * 3 + 1], thresh: limits[lvl * 3 + 2], bitDepth: bitDepth)
        } else {
          Vp9EdgeFilter.run(q0, across: pl.stride, along: 1, size: filterSize, limit: limits[lvl * 3],
                            blimit: limits[lvl * 3 + 1], thresh: limits[lvl * 3 + 2], bitDepth: bitDepth)
        }
      }
    }
  }
}


/// The sample filtering process (8.8.5) on four positions of one edge.
enum Vp9EdgeFilter {
  typealias V = SIMD4<Int32>

  @inline(__always)
  private static func absV(_ v: V) -> V { pointwiseMax(v, V.zero &- v) }

  /// `q0` is the first sample past the edge; `across` steps over the edge (p0 is at -across);
  /// `along` steps to the next of the four positions.
  static func run<P: VpxSample>(_ q0: UnsafeMutablePointer<P>, across: Int, along: Int, size: Int,
                  limit: Int32, blimit: Int32, thresh: Int32, bitDepth: Int) {
    if NativeSimd.enabled {
      if P.self == UInt8.self && bitDepth == 8 {
        dovo_vp9_lf_edge_u8(q0.samples(UInt8.self), across, along, Int32(size), limit, blimit, thresh)
        return
      }
      if P.self == UInt16.self {
        dovo_vp9_lf_edge_u16(q0.samples(UInt16.self), across, along, Int32(size), limit, blimit, thresh,
                             Int32(bitDepth))
        return
      }
    }
    let reach = size == Vp9.tx16x16 ? 8 : 4
    // s[8 + k]: k = -reach ..< reach (p0 at k = -1, q0 at k = 0).
    withUnsafeTemporaryAllocation(of: V.self, capacity: 16) { buffer in
      let s = buffer.baseAddress! + 8
      for k in -reach..<reach {
        let p = q0 + k * across
        s[k] = V(Int32(p[0]), Int32(p[along]), Int32(p[2 * along]), Int32(p[3 * along]))
      }
      let shiftBd = Int32(bitDepth - 8)
      let p0 = s[-1], p1 = s[-2], p2 = s[-3], p3 = s[-4]
      let qq0 = s[0], q1 = s[1], q2 = s[2], q3 = s[3]
      let threshBd = V(repeating: thresh << shiftBd)
      let limitBd = V(repeating: limit << shiftBd)
      let blimitBd = V(repeating: blimit << shiftBd)
      let hev = (absV(p1 &- p0) .> threshBd) .| (absV(q1 &- qq0) .> threshBd)
      var exceed = absV(p3 &- p2) .> limitBd
      exceed = exceed .| (absV(p2 &- p1) .> limitBd)
      exceed = exceed .| (absV(p1 &- p0) .> limitBd)
      exceed = exceed .| (absV(q1 &- qq0) .> limitBd)
      exceed = exceed .| (absV(q2 &- q1) .> limitBd)
      exceed = exceed .| (absV(q3 &- q2) .> limitBd)
      exceed = exceed .| ((absV(p0 &- qq0) &* 2 &+ (absV(p1 &- q1) &>> 1)) .> blimitBd)
      let filterMask = .!exceed
      guard any(filterMask) else { return }
      let one = V(repeating: 1 << shiftBd)
      var flat = SIMDMask<SIMD4<Int32>>(repeating: false)
      if size >= Vp9.tx8x8 {
        var m = absV(p1 &- p0) .> one
        m = m .| (absV(q1 &- qq0) .> one)
        m = m .| (absV(p2 &- p0) .> one)
        m = m .| (absV(q2 &- qq0) .> one)
        m = m .| (absV(p3 &- p0) .> one)
        m = m .| (absV(q3 &- qq0) .> one)
        flat = .!m
      }
      var flat2 = SIMDMask<SIMD4<Int32>>(repeating: false)
      if size == Vp9.tx16x16 {
        var m = absV(s[-5] &- p0) .> one
        m = m .| (absV(s[4] &- qq0) .> one)
        m = m .| (absV(s[-6] &- p0) .> one)
        m = m .| (absV(s[5] &- qq0) .> one)
        m = m .| (absV(s[-7] &- p0) .> one)
        m = m .| (absV(s[6] &- qq0) .> one)
        m = m .| (absV(s[-8] &- p0) .> one)
        m = m .| (absV(s[7] &- qq0) .> one)
        flat2 = .!m
      }
      let useNarrow = size == Vp9.tx4x4 ? filterMask : (filterMask .& .!flat)
      let use8 = size == Vp9.tx8x8 ? (filterMask .& flat) : (filterMask .& flat .& .!flat2)
      let use16 = filterMask .& flat .& flat2

      // Results start as the inputs; each filter replaces its lanes.
      withUnsafeTemporaryAllocation(of: V.self, capacity: 16) { outBuffer in
        let o = outBuffer.baseAddress! + 8
        for k in -reach..<reach { o[k] = s[k] }
        if any(useNarrow) {
          let lo = V(repeating: -(1 << Int32(bitDepth - 1))), hi = V(repeating: (1 << Int32(bitDepth - 1)) - 1)
          @inline(__always) func c4(_ v: V) -> V { v.clamped(lowerBound: lo, upperBound: hi) }
          let off = V(repeating: 0x80 << shiftBd)
          let ps1 = p1 &- off, ps0 = p0 &- off, qs0 = qq0 &- off, qs1 = q1 &- off
          var filter = c4(ps1 &- qs1).replacing(with: 0, where: .!hev)
          filter = c4(filter &+ 3 &* (qs0 &- ps0))
          let f1 = c4(filter &+ 4) &>> 3
          let f2 = c4(filter &+ 3) &>> 3
          o[0] = o[0].replacing(with: c4(qs0 &- f1) &+ off, where: useNarrow)
          o[-1] = o[-1].replacing(with: c4(ps0 &+ f2) &+ off, where: useNarrow)
          let outer = (f1 &+ 1) &>> 1
          let notHev = useNarrow .& .!hev
          o[1] = o[1].replacing(with: c4(qs1 &- outer) &+ off, where: notHev)
          o[-2] = o[-2].replacing(with: c4(ps1 &+ outer) &+ off, where: notHev)
        }
        if size >= Vp9.tx8x8 && any(use8) {
          wide(s, o, n: 3, log2: 3, lanes: use8)
        }
        if size == Vp9.tx16x16 && any(use16) {
          wide(s, o, n: 7, log2: 4, lanes: use16)
        }
        let span = size == Vp9.tx16x16 ? 7 : (size == Vp9.tx8x8 ? 3 : 2)
        for k in -span..<span {
          let v = o[k]
          let p = q0 + k * across
          p[0] = P(truncatingIfNeeded: v[0])
          p[along] = P(truncatingIfNeeded: v[1])
          p[2 * along] = P(truncatingIfNeeded: v[2])
          p[3 * along] = P(truncatingIfNeeded: v[3])
        }
      }
    }
  }

  /// The wide filter (8.8.5.3) with n taps on each side, into `o` on the selected lanes.
  @inline(__always)
  private static func wide(_ s: UnsafeMutablePointer<V>, _ o: UnsafeMutablePointer<V>, n: Int, log2: Int,
                           lanes: SIMDMask<SIMD4<Int32>>) {
    let round = V(repeating: Int32(1 << (log2 - 1)))
    for i in -n..<n {
      var t = s[i]
      for j in -n...n {
        let p = min(max(i + j, -(n + 1)), n)
        t &+= s[p]
      }
      o[i] = o[i].replacing(with: (t &+ round) &>> Int32(log2), where: lanes)
    }
  }
}
