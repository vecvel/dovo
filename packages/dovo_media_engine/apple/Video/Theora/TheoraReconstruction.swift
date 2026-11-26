// OWNER: NAT-06
//
// Reconstruction for Dovo's own Theora decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5d),
// exactly as the Theora I specification defines it: DC prediction from the neighbouring blocks,
// dequantization (DC with the frame's first quantizer index), the 16-bit integer IDCT, intra and
// motion-compensated inter prediction (half-pixel positions averaged from two predictors), the
// loop filter and border replication. Block rows are reconstructed in parallel (blocks only read
// the reference frames); the loop filter runs per plane in parallel (planes are independent).

import CoreVideo
import Foundation

extension TheoraFrameDecoder {
  func reconstruct() {
    undoDcPrediction()
    let current = (0..<3).first { (i: Int) -> Bool in i != previous && i != golden } ?? 0
    let frame = frames[current]
    // Bands of block rows (luma split for the cores, each chroma plane whole).
    var jobs: [(plane: Int, rows: Range<Int>)] = []
    let lumaRows = layout.planes[0].blocksHigh
    let bands = max(1, min(ProcessInfo.processInfo.activeProcessorCount, lumaRows / 4))
    for band in 0..<bands {
      let from = lumaRows * band / bands, to = lumaRows * (band + 1) / bands
      if to > from { jobs.append((0, from..<to)) }
    }
    jobs.append((1, 0..<layout.planes[1].blocksHigh))
    jobs.append((2, 0..<layout.planes[2].blocksHigh))
    DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
      withUnsafeTemporaryAllocation(of: Int16.self, capacity: 192) { scratch in
        reconstructRows(jobs[i].plane, jobs[i].rows, into: frame, scratch: scratch.baseAddress!)
      }
    }
    let limit = setup.loopLimits[qis[0]]
    if limit > 0 { prepareFilter(limit) }
    DispatchQueue.concurrentPerform(iterations: 3) { pli in
      if limit > 0 { loopFilter(pli, frame) }
      frame.extendBorders(pli)
    }
    previous = current
    if intraFrame { golden = current }
  }

  // MARK: - DC prediction

  private func undoDcPrediction() {
    let flags = coded.pointer, coeffs = coefficients.pointer
    let owner = layout.blockMacroblock.pointer, md = modes.pointer
    @inline(__always) func reference(_ b: Int) -> UInt8 { TheoraTables.modeReference[Int(md[Int(owner[b])])] }
    @inline(__always) func dc(_ b: Int) -> Int { Int(coeffs[b &* 64]) }
    for plane in layout.planes {
      var last = SIMD3<Int>()
      let w = plane.blocksWide
      for by in 0..<plane.blocksHigh {
        for bx in 0..<w {
          let b = plane.firstBlock + by * w + bx
          guard flags[b] == 1 else { continue }
          let ref = reference(b)
          @inline(__always) func available(_ n: Int) -> Bool { flags[n] == 1 && reference(n) == ref }
          var mask = 0
          if bx > 0, available(b - 1) { mask |= 1 }
          if by > 0 {
            let d = b - w
            if bx > 0, available(d - 1) { mask |= 2 }
            if available(d) { mask |= 4 }
            if bx < w - 1, available(d + 1) { mask |= 8 }
          }
          let l = b - 1, dl = b - w - 1, d = b - w, dr = b - w + 1
          let prediction: Int
          switch mask {
          case 0: prediction = last[Int(ref)]
          case 1, 3: prediction = dc(l)
          case 2: prediction = dc(dl)
          case 4, 6, 12: prediction = dc(d)
          case 5: prediction = (dc(l) + dc(d)) / 2
          case 8: prediction = dc(dr)
          case 9, 11, 13: prediction = (75 * dc(l) + 53 * dc(dr)) / 128
          case 10: prediction = (dc(dl) + dc(dr)) / 2
          case 14: prediction = (3 * (dc(dl) + dc(dr)) + 10 * dc(d)) / 16
          default:
            // 7 and 15: left, down-left and down, with the fix-ups for outliers.
            let p0 = dc(l), p1 = dc(dl), p2 = dc(d)
            var p = (29 * (p0 + p2) - 26 * p1) / 32
            if abs(p - p2) > 128 {
              p = p2
            } else if abs(p - p0) > 128 {
              p = p0
            } else if abs(p - p1) > 128 {
              p = p1
            }
            prediction = p
          }
          let value = Int16(truncatingIfNeeded: dc(b) + prediction)
          coeffs[b * 64] = value
          last[Int(ref)] = Int(value)
        }
      }
    }
  }

  // MARK: - Blocks

  private func reconstructRows(_ pli: Int, _ rows: Range<Int>, into frame: TheoraFrame,
                               scratch: UnsafeMutablePointer<Int16>) {
    let plane = layout.planes[pli]
    let stride = frame.stride[pli]
    let out = frame.origin[pli]
    let prior = previous.map { frames[$0].origin[pli] }
    let gold = golden.map { frames[$0].origin[pli] }
    let flags = coded.pointer, owner = layout.blockMacroblock.pointer, md = modes.pointer
    let xs = mvX.pointer, ys = mvY.pointer
    let unitX = pli != 0 && info.chromaShiftX == 1 ? 4 : 2
    let unitY = pli != 0 && info.chromaShiftY == 1 ? 4 : 2
    let residual = scratch
    for by in rows {
      for bx in 0..<plane.blocksWide {
        let b = plane.firstBlock + by * plane.blocksWide + bx
        let offset = by * 8 * stride + bx * 8
        let dst = out + offset
        guard flags[b] == 1 else {
          // Not coded: the previous frame's block.
          if let prior {
            let src = prior + offset
            for r in 0..<8 { (dst + r * stride).update(from: src + r * stride, count: 8) }
          }
          continue
        }
        let mode = Int(md[Int(owner[b])])
        let ref = TheoraTables.modeReference[mode]
        makeResidual(b, pli, qti: mode == TheoraTables.intra ? 0 : 1, residual, work: scratch + 64)
        guard ref != 0, let source = ref == 1 ? prior : gold else {
          for r in 0..<8 {
            let row = dst + r * stride, res = residual + r * 8
            for c in 0..<8 { row[c] = Self.clamp(Int(res[c]) + 128) }
          }
          continue
        }
        let mx = Int(xs[b]), my = Int(ys[b])
        let ox = mx / unitX, oy = my / unitY
        let ox2 = mx % unitX == 0 ? 0 : (mx < 0 ? -1 : 1)
        let oy2 = my % unitY == 0 ? 0 : (my < 0 ? -1 : 1)
        let s1 = UnsafePointer(source + offset + oy * stride + ox)
        if ox2 | oy2 == 0 {
          for r in 0..<8 {
            let row = dst + r * stride, res = residual + r * 8, p = s1 + r * stride
            for c in 0..<8 { row[c] = Self.clamp(Int(p[c]) + Int(res[c])) }
          }
        } else {
          let s2 = s1 + oy2 * stride + ox2
          for r in 0..<8 {
            let row = dst + r * stride, res = residual + r * 8, p = s1 + r * stride, q = s2 + r * stride
            for c in 0..<8 { row[c] = Self.clamp((Int(p[c]) + Int(q[c])) >> 1 + Int(res[c])) }
          }
        }
      }
    }
  }

  @inline(__always)
  private static func clamp(_ v: Int) -> UInt8 { UInt8(truncatingIfNeeded: v < 0 ? 0 : (v > 255 ? 255 : v)) }

  /// The block's residual (64 values, row 0 at the bottom): dequantized and inverse transformed.
  @inline(__always)
  private func makeResidual(_ b: Int, _ pli: Int, qti: Int, _ out: UnsafeMutablePointer<Int16>,
                            work: UnsafeMutablePointer<Int16>) {
    let coeffs = coefficients.pointer + b * 64
    let table = dequant.pointer
    let dcFactor = table[TheoraSetup.dequantIndex(qti: qti, pli: pli, qi: qis[0])]
    let dcValue = Int16(truncatingIfNeeded: Int32(coeffs[0]) &* Int32(dcFactor))
    let count = Int(coefficientCount.pointer[b])
    if count <= 1 {
      // Only DC: both 1-D passes give constants.
      var v = Int32(Int16(truncatingIfNeeded: (46341 &* Int32(dcValue)) >> 16))
      v = Int32(Int16(truncatingIfNeeded: (46341 &* v) >> 16))
      out.update(repeating: Int16(truncatingIfNeeded: (v &+ 8) >> 4), count: 64)
      return
    }
    let ac = table + TheoraSetup.dequantIndex(qti: qti, pli: pli, qi: qis[Int(qii.pointer[b])])
    let zig = zigzag.pointer
    work.update(repeating: 0, count: 64)
    work[0] = dcValue
    for zz in 1..<min(count, 64) where coeffs[zz] != 0 {
      work[Int(zig[zz])] = Int16(truncatingIfNeeded: Int32(coeffs[zz]) &* Int32(ac[zz]))
    }
    Self.inverseTransform(work, temp: work + 64, out: out)
  }

  /// The specification's 2-D IDCT: rows, then columns, then (x + 8) >> 4.
  private static func inverseTransform(_ input: UnsafeMutablePointer<Int16>, temp: UnsafeMutablePointer<Int16>,
                                       out: UnsafeMutablePointer<Int16>) {
    for i in 0..<8 {
      let row = input + i * 8
      if row[0] | row[1] | row[2] | row[3] | row[4] | row[5] | row[6] | row[7] == 0 {
        for k in 0..<8 { temp[i + k * 8] = 0 }
      } else {
        idct8(row, temp + i)
      }
    }
    for i in 0..<8 { idct8(temp + i * 8, out + i) }
    for i in 0..<64 { out[i] = Int16(truncatingIfNeeded: (Int32(out[i]) &+ 8) >> 4) }
  }

  /// One 1-D IDCT of 8 values; the output goes down a column (stride 8).
  @inline(__always)
  private static func idct8(_ x: UnsafePointer<Int16>, _ y: UnsafeMutablePointer<Int16>) {
    let c1: Int32 = 64277, c2: Int32 = 60547, c3: Int32 = 54491, c4: Int32 = 46341
    let c5: Int32 = 36410, c6: Int32 = 25080, c7: Int32 = 12785
    let x0 = Int32(x[0]), x1 = Int32(x[1]), x2 = Int32(x[2]), x3 = Int32(x[3])
    let x4 = Int32(x[4]), x5 = Int32(x[5]), x6 = Int32(x[6]), x7 = Int32(x[7])
    @inline(__always) func s16(_ v: Int32) -> Int32 { Int32(Int16(truncatingIfNeeded: v)) }
    var t0 = (c4 &* s16(x0 &+ x4)) >> 16
    var t1 = (c4 &* s16(x0 &- x4)) >> 16
    var t2 = ((c6 &* x2) >> 16) &- ((c2 &* x6) >> 16)
    var t3 = ((c2 &* x2) >> 16) &+ ((c6 &* x6) >> 16)
    var t4 = ((c7 &* x1) >> 16) &- ((c1 &* x7) >> 16)
    var t5 = ((c3 &* x5) >> 16) &- ((c5 &* x3) >> 16)
    var t6 = ((c5 &* x5) >> 16) &+ ((c3 &* x3) >> 16)
    var t7 = ((c1 &* x1) >> 16) &+ ((c7 &* x7) >> 16)
    var r = t4 &+ t5
    t5 = (c4 &* s16(t4 &- t5)) >> 16
    t4 = r
    r = t7 &+ t6
    t6 = (c4 &* s16(t7 &- t6)) >> 16
    t7 = r
    r = t0 &+ t3
    t3 = t0 &- t3
    t0 = r
    r = t1 &+ t2
    t2 = t1 &- t2
    t1 = r
    r = t6 &+ t5
    t5 = t6 &- t5
    t6 = r
    y[0] = Int16(truncatingIfNeeded: t0 &+ t7)
    y[8] = Int16(truncatingIfNeeded: t1 &+ t6)
    y[16] = Int16(truncatingIfNeeded: t2 &+ t5)
    y[24] = Int16(truncatingIfNeeded: t3 &+ t4)
    y[32] = Int16(truncatingIfNeeded: t3 &- t4)
    y[40] = Int16(truncatingIfNeeded: t2 &- t5)
    y[48] = Int16(truncatingIfNeeded: t1 &- t6)
    y[56] = Int16(truncatingIfNeeded: t0 &- t7)
  }

  // MARK: - Loop filter

  /// The filter's response to R = (A − 3B + 3C − D + 4) >> 3 for limit [limit].
  private func prepareFilter(_ limit: Int) {
    let out = filterResponse.pointer
    for i in 0...256 {
      let r = i - 128
      let v: Int
      if r <= -2 * limit || r >= 2 * limit {
        v = 0
      } else if r <= -limit {
        v = -r - 2 * limit
      } else if r >= limit {
        v = 2 * limit - r
      } else {
        v = r
      }
      out[i] = Int16(v)
    }
  }

  /// Filters the edges of every coded block of [pli] in raster order (left, bottom, then right
  /// and top where that neighbour is not coded).
  private func loopFilter(_ pli: Int, _ frame: TheoraFrame) {
    let plane = layout.planes[pli]
    let stride = frame.stride[pli], origin = frame.origin[pli]
    let flags = coded.pointer, response = UnsafePointer(filterResponse.pointer)
    let w = plane.blocksWide, h = plane.blocksHigh
    for by in 0..<h {
      for bx in 0..<w {
        let b = plane.firstBlock + by * w + bx
        guard flags[b] == 1 else { continue }
        let p = origin + by * 8 * stride + bx * 8
        if bx > 0 { Self.filterVerticalEdge(p, stride, response) }
        if by > 0 { Self.filterHorizontalEdge(p, stride, response) }
        if bx < w - 1, flags[b + 1] == 0 { Self.filterVerticalEdge(p + 8, stride, response) }
        if by < h - 1, flags[b + w] == 0 { Self.filterHorizontalEdge(p + 8 * stride, stride, response) }
      }
    }
  }

  /// The edge left of [p] (8 rows).
  @inline(__always)
  private static func filterVerticalEdge(_ p: UnsafeMutablePointer<UInt8>, _ stride: Int, _ response: UnsafePointer<Int16>) {
    for r in 0..<8 {
      let q = p + r * stride - 2
      let a = Int(q[0]), b = Int(q[1]), c = Int(q[2]), d = Int(q[3])
      let v = Int(response[((a - d + 3 * (c - b) + 4) >> 3) + 128])
      q[1] = clamp(b + v)
      q[2] = clamp(c - v)
    }
  }

  /// The edge below [p] (8 columns).
  @inline(__always)
  private static func filterHorizontalEdge(_ p: UnsafeMutablePointer<UInt8>, _ stride: Int, _ response: UnsafePointer<Int16>) {
    for col in 0..<8 {
      let q = p + col
      let a = Int(q[-2 * stride]), b = Int(q[-stride]), c = Int(q[0]), d = Int(q[stride])
      let v = Int(response[((a - d + 3 * (c - b) + 4) >> 3) + 128])
      q[-stride] = clamp(b + v)
      q[0] = clamp(c - v)
    }
  }

  // MARK: - Output

  /// The picture region of [frame] as a pooled bi-planar buffer at the stream's chroma resolution
  /// (flipped to top-down).
  func output(_ frame: TheoraFrame) -> CVPixelBuffer? {
    let sx = info.chromaShiftX, sy = info.chromaShiftY
    let top = info.pictureY + info.pictureHeight - 1, left = info.pictureX
    func plane(_ pli: Int) -> NativePlane<UInt8> {
      let shiftX = pli == 0 ? 0 : sx, shiftY = pli == 0 ? 0 : sy
      let s = frame.stride[pli]
      return NativePlane(base: UnsafePointer(frame.origin[pli] + (top >> shiftY) * s + (left >> shiftX)), stride: -s)
    }
    let picture = NativePlanarPicture(y: plane(0), cb: plane(1), cr: plane(2), chromaShiftX: sx, chromaShiftY: sy)
    return pool.write(picture, width: info.pictureWidth, height: info.pictureHeight)
  }
}
