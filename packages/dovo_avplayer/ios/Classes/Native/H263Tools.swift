// OWNER: NAT-08
//
// Pieces of ITU-T H.263 shared by Dovo's H.263 / MPEG-4 Part 2 decoder (Mpeg4VideoDecoder) and its
// RealVideo 1.0 / 2.0 decoder (H.263 underneath): the full P-picture macroblock type table, the
// in-loop deblocking filter of Annex J, the overlapped block motion compensation weights of
// Annex F and the unlimited motion vector codes of Annex D with PLUSPTYPE.

import Foundation

enum H263Tools {
  /// P-picture macroblock type and chroma pattern, H.263's full table (four vectors with a
  /// quantiser change included): value = flags (4 intra, 8 quantiser change, 16 four vectors) | cbpc;
  /// 20 = stuffing.
  static let interTypes = M4vVlc([
    ("1", 0), ("0011", 1), ("0010", 2), ("000101", 3),
    ("00011", 4), ("00000100", 5), ("00000011", 6), ("0000011", 7),
    ("011", 8), ("0000111", 9), ("0000110", 10), ("000000101", 11),
    ("000100", 12), ("000000100", 13), ("000000011", 14), ("000000010", 15),
    ("010", 16), ("0000101", 17), ("0000100", 18), ("00000101", 19),
    ("000000001", 20),
    ("00000000010", 24), ("0000000001100", 25), ("0000000001110", 26), ("0000000001111", 27),
  ])

  // MARK: Unlimited motion vectors (Annex D with PLUSPTYPE)

  /// One vector component from the reversible code of Annex D.2 added to [prediction]: "1" for
  /// zero, else a leading 0 then pairs (more bit, value bit), the last value bit the sign. nil on a
  /// damaged code.
  static func unlimitedComponent(_ r: inout M4vBitReader, prediction: Int32) -> Int32? {
    if r.flag() { return prediction }
    var code = 2 + r.read(1)
    while r.flag() {
      code = code << 1 + r.read(1)
      guard code < 32768, !r.overrun else { return nil }
    }
    let magnitude = Int32(code >> 1)
    return code & 1 != 0 ? prediction - magnitude : prediction + magnitude
  }

  // MARK: Deblocking (Annex J)

  /// The filter on the edges of the macroblock ([mbX], [mbY]) just reconstructed and those it
  /// shares with the macroblocks above and to the left, in the order the reference decoder runs
  /// them. [quant] gives a macroblock's quantiser, 0 for a skipped one; [current] is this
  /// macroblock's (0 when skipped); [chroma] maps a quantiser to chroma's.
  static func deblock(_ frame: M4vFrame, mbX: Int, mbY: Int, mbW: Int, mbH: Int, current qc: Int,
                      quant: (Int) -> Int, skipped: (Int) -> Bool, chroma: (Int) -> Int) {
    let mb = mbY * mbW + mbX
    let y = frame.y.pointer(mbX * 16, mbY * 16), ys = frame.y.stride
    let cb = frame.cb.pointer(mbX * 8, mbY * 8), cr = frame.cr.pointer(mbX * 8, mbY * 8), cs = frame.cb.stride
    if qc > 0 {
      filterHorizontalEdge(y + 8 * ys, ys, qc)
      filterHorizontalEdge(y + 8 * ys + 8, ys, qc)
    }
    if mbY > 0 {
      let qt = skipped(mb - mbW) ? 0 : quant(mb - mbW)
      let qtc = qc > 0 ? qc : qt
      if qtc > 0 {
        filterHorizontalEdge(y, ys, qtc)
        filterHorizontalEdge(y + 8, ys, qtc)
        filterHorizontalEdge(cb, cs, chroma(qtc))
        filterHorizontalEdge(cr, cs, chroma(qtc))
      }
      if qt > 0 { filterVerticalEdge(y - 8 * ys + 8, ys, qt) }
      if mbX > 0 {
        let qd = (qt > 0 || skipped(mb - 1 - mbW)) ? qt : quant(mb - 1 - mbW)
        if qd > 0 {
          filterVerticalEdge(y - 8 * ys, ys, qd)
          filterVerticalEdge(cb - 8 * cs, cs, chroma(qd))
          filterVerticalEdge(cr - 8 * cs, cs, chroma(qd))
        }
      }
    }
    if qc > 0 {
      filterVerticalEdge(y + 8, ys, qc)
      if mbY + 1 == mbH { filterVerticalEdge(y + 8 * ys + 8, ys, qc) }
    }
    if mbX > 0 {
      let ql = (qc > 0 || skipped(mb - 1)) ? qc : quant(mb - 1)
      if ql > 0 {
        filterVerticalEdge(y, ys, ql)
        if mbY + 1 == mbH {
          filterVerticalEdge(y + 8 * ys, ys, ql)
          filterVerticalEdge(cb, cs, chroma(ql))
          filterVerticalEdge(cr, cs, chroma(ql))
        }
      }
    }
  }

  /// The filter across one edge sample run: [p] points at the first sample past the edge, [step]
  /// crosses the edge, [along] moves along it.
  @inline(__always)
  private static func filterEdge(_ p: UnsafeMutablePointer<UInt8>, step: Int, along: Int, _ qp: Int) {
    let strength = Int(RealVideo12Tables.filterStrength[max(0, min(31, qp))])
    for n in 0..<8 {
      let s = p + n * along
      let a = Int(s[-2 * step]), b = Int(s[-step]), c = Int(s[0]), d = Int(s[step])
      let delta = (a - d + 4 * (c - b)) / 8
      let d1: Int
      if delta < -2 * strength {
        d1 = 0
      } else if delta < -strength {
        d1 = -2 * strength - delta
      } else if delta < strength {
        d1 = delta
      } else if delta < 2 * strength {
        d1 = 2 * strength - delta
      } else {
        d1 = 0
      }
      let nb = max(0, min(255, b + d1)), nc = max(0, min(255, c - d1))
      s[-step] = UInt8(nb)
      s[0] = UInt8(nc)
      let half = abs(d1) >> 1
      let d2 = max(-half, min(half, (a - d) / 4))
      s[-2 * step] = UInt8(truncatingIfNeeded: a - d2)
      s[step] = UInt8(truncatingIfNeeded: d + d2)
    }
  }

  /// Filters the horizontal edge above [p] (samples above and below it).
  private static func filterHorizontalEdge(_ p: UnsafeMutablePointer<UInt8>, _ stride: Int, _ qp: Int) {
    filterEdge(p, step: stride, along: 1, qp)
  }

  /// Filters the vertical edge left of [p].
  private static func filterVerticalEdge(_ p: UnsafeMutablePointer<UInt8>, _ stride: Int, _ qp: Int) {
    filterEdge(p, step: 1, along: stride, qp)
  }

  // MARK: Overlapped block motion compensation (Annex F)

  /// Weights (out of 8) of the five predictions of each sample of an 8×8 luma block: own, from
  /// the vector above, left, right and below; one row of eight per line.
  private static let obmcWeights: [(UInt8, UInt8, UInt8, UInt8, UInt8)] = {
    // Per line: (count, top, left, own, right, bottom) runs from left to right.
    let lines: [[(Int, UInt8, UInt8, UInt8, UInt8, UInt8)]] = [
      [(1, 2, 2, 4, 0, 0), (1, 2, 1, 5, 0, 0), (2, 2, 1, 5, 0, 0), (2, 2, 0, 5, 1, 0), (1, 2, 0, 5, 1, 0), (1, 2, 0, 4, 2, 0)],
      [(2, 1, 2, 5, 0, 0), (2, 2, 1, 5, 0, 0), (2, 2, 0, 5, 1, 0), (2, 1, 0, 5, 2, 0)],
      [(2, 1, 2, 5, 0, 0), (2, 1, 1, 6, 0, 0), (2, 1, 0, 6, 1, 0), (2, 1, 0, 5, 2, 0)],
      [(2, 1, 2, 5, 0, 0), (2, 1, 1, 6, 0, 0), (2, 1, 0, 6, 1, 0), (2, 1, 0, 5, 2, 0)],
      [(2, 0, 2, 5, 0, 1), (2, 0, 1, 6, 0, 1), (2, 0, 0, 6, 1, 1), (2, 0, 0, 5, 2, 1)],
      [(2, 0, 2, 5, 0, 1), (2, 0, 1, 6, 0, 1), (2, 0, 0, 6, 1, 1), (2, 0, 0, 5, 2, 1)],
      [(2, 0, 2, 5, 0, 1), (2, 0, 1, 5, 0, 2), (2, 0, 0, 5, 1, 2), (2, 0, 0, 5, 2, 1)],
      [(1, 0, 2, 4, 0, 2), (1, 0, 1, 5, 0, 2), (2, 0, 1, 5, 0, 2), (2, 0, 0, 5, 1, 2), (1, 0, 0, 5, 1, 2), (1, 0, 0, 4, 2, 2)],
    ]
    var out: [(UInt8, UInt8, UInt8, UInt8, UInt8)] = []
    for line in lines {
      for run in line { for _ in 0..<run.0 { out.append((run.1, run.2, run.3, run.4, run.5)) } }
    }
    precondition(out.count == 64)
    return out
  }()

  /// Blends the five 8×8 predictions (own, top, left, right, bottom; stride 8) into [dst].
  static func blendObmc(_ dst: UnsafeMutablePointer<UInt8>, stride: Int, own: UnsafePointer<UInt8>,
                        top: UnsafePointer<UInt8>, left: UnsafePointer<UInt8>, right: UnsafePointer<UInt8>,
                        bottom: UnsafePointer<UInt8>) {
    obmcWeights.withUnsafeBufferPointer { w in
      for y in 0..<8 {
        for x in 0..<8 {
          let i = y * 8 + x
          let (t, l, m, r, b) = w[i]
          let sum = Int(t) * Int(top[i]) + Int(l) * Int(left[i]) + Int(m) * Int(own[i]) + Int(r) * Int(right[i])
            + Int(b) * Int(bottom[i])
          dst[y * stride + x] = UInt8(truncatingIfNeeded: (sum + 4) >> 3)
        }
      }
    }
  }
}

/// Advanced intra coding's prediction (Annex I): each block's reconstructed DC and the first row
/// and column of its quantised levels, kept per picture; a block whose neighbour isn't an intra
/// block of this picture (or lies outside it) predicts from nothing.
final class H263IntraPredictor {
  private let mbW: Int, mbH: Int
  private let lumaStride: Int, chromaStride: Int
  private var dc: [Int32]
  private var ac: [Int16]

  init(mbW: Int, mbH: Int) {
    self.mbW = mbW
    self.mbH = mbH
    lumaStride = 2 * mbW + 1
    chromaStride = mbW + 1
    let blocks = lumaStride * (2 * mbH + 1) + 2 * chromaStride * (mbH + 1)
    dc = [Int32](repeating: 1024, count: blocks)
    ac = [Int16](repeating: 0, count: blocks * 16)
  }

  /// Forgets every block (a new picture).
  func reset() {
    for i in dc.indices { dc[i] = 1024 }
    for i in ac.indices { ac[i] = 0 }
  }

  private func index(_ k: Int, _ mbX: Int, _ mbY: Int) -> Int {
    if k < 4 { return (2 * mbY + (k >> 1) + 1) * lumaStride + 2 * mbX + (k & 1) + 1 }
    return lumaStride * (2 * mbH + 1) + (k - 4) * chromaStride * (mbH + 1) + (mbY + 1) * chromaStride + mbX + 1
  }

  /// Forgets the blocks of macroblock ([mbX], [mbY]) (it isn't intra).
  func clear(_ mbX: Int, _ mbY: Int) {
    for k in 0..<6 {
      let i = index(k, mbX, mbY)
      dc[i] = 1024
      for j in 0..<16 { ac[i * 16 + j] = 0 }
    }
  }

  /// Predicts block [k] of macroblock ([mbX], [mbY]) in [block] (quantised levels, raster order):
  /// the DC (scaled by [scale] and offset by the prediction) and with [acPrediction] the first
  /// column ([left]) or row; then keeps the block's values. Nothing is predicted across the
  /// slice's top edge ([firstSliceLine]) or, for the left blocks, at its first column [resyncX].
  func predict(_ block: UnsafeMutablePointer<Int16>, k: Int, mbX: Int, mbY: Int, acPrediction: Bool, left: Bool,
               scale: Int, firstSliceLine: Bool, resyncX: Int) {
    let i = index(k, mbX, mbY)
    let leftIndex = i - 1, topIndex = i - (k < 4 ? lumaStride : chromaStride)
    var a = Int(dc[leftIndex]), c = Int(dc[topIndex])
    if firstSliceLine, k != 3 {
      if k != 2 { c = 1024 }
      if k != 1, mbX == resyncX { a = 1024 }
    }
    var dcPrediction: Int
    if acPrediction {
      dcPrediction = 1024
      if left {
        if a != 1024 {
          for n in 1..<8 { block[n << 3] = Int16(truncatingIfNeeded: Int(block[n << 3]) + Int(ac[leftIndex * 16 + n])) }
          dcPrediction = a
        }
      } else if c != 1024 {
        for n in 1..<8 { block[n] = Int16(truncatingIfNeeded: Int(block[n]) + Int(ac[topIndex * 16 + 8 + n])) }
        dcPrediction = c
      }
    } else if a != 1024, c != 1024 {
      dcPrediction = (a + c) >> 1
    } else {
      dcPrediction = a != 1024 ? a : c
    }
    var value = Int(block[0]) * scale + dcPrediction
    value = value < 0 ? 0 : value | 1
    block[0] = Int16(truncatingIfNeeded: value)
    dc[i] = Int32(value)
    for n in 1..<8 {
      ac[i * 16 + n] = block[n << 3]
      ac[i * 16 + 8 + n] = block[n]
    }
  }
}
