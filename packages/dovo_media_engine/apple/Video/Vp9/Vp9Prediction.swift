// OWNER: NAT-06
//
// VP9 prediction (VP9 bitstream specification, 8.5): the ten intra predictors with the
// specification's edge rules, and inter prediction: motion vector selection (chroma averages of
// sub-8x8 vectors), clamping, reference scaling and the eight-tap sub-pixel filters (regular,
// smooth, sharp, bilinear) with compound averaging.
//
// Everything runs on SIMD lanes without allocating. Intra: DC sums, TM and the edge filters are
// vector code, and every directional mode is a 2- or 3-tap filtered edge line of which each
// predicted row is a shifted copy. Inter: unscaled blocks inside the reference's border filter
// straight from the reference (blocks reaching further out are first copied with edge clamping);
// scaled blocks step through the reference exactly as the specification does, each horizontal
// sample one eight-lane dot product, each vertical output row one vector pass over the columns.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

private let subpelFilterTable = Vp9Tables.subpelFilters.permanentCopy()

/// The sub-pixel kernels as eight-lane vectors, [filter][phase].
private let subpelKernels: UnsafePointer<SIMD8<Int32>> = {
  var kernels: [SIMD8<Int32>] = []
  for k in 0..<(4 * 16) {
    var v = SIMD8<Int32>()
    for t in 0..<8 { v[t] = Int32(Vp9Tables.subpelFilters[k * 8 + t]) }
    kernels.append(v)
  }
  return kernels.permanentCopy()
}()

extension Vp9Reconstructor {
  // MARK: Intra (8.5.1)

  func predictIntra(plane: Int, x: Int, y: Int, haveLeft: Bool, haveAbove: Bool, notOnRight: Bool, txSz: Int, blockIdx: Int) {
    let mode = plane > 0 ? uvMode : (miSize >= Vp9.block8x8 ? yMode : subModes[blockIdx])
    let log2 = txSz + 2
    let n = 1 << log2
    let subX = plane > 0 ? f.subsamplingX : 0
    let subY = plane > 0 ? f.subsamplingY : 0
    let maxX = ((f.miCols * 8) >> subX) - 1
    let maxY = ((f.miRows * 8) >> subY) - 1
    let pl = picture.plane(plane)
    let stride = pl.stride
    let dst = pl.pointer(x, y)
    let bitDepth = f.bitDepth
    let base = Int32(1) << Int32(bitDepth - 1)
    // above[-1 ..< 2n] and left[0 ..< n + 2].
    let above = edges + 16
    let left = edges + 96

    if !haveAbove {
      (above - 1).update(repeating: P(truncatingIfNeeded: base - 1), count: 2 * n + 1)
    } else {
      let row = dst - stride
      let limit = maxX - x
      // Above-right samples are used by 4x4 blocks only, else the last above sample repeats.
      let count = notOnRight && txSz == 0 ? 2 * n : n
      if limit >= count - 1 {
        above.update(from: row, count: count)
      } else {
        for i in 0..<count { above[i] = row[min(limit, i)] }
      }
      if count == n { (above + n).update(repeating: above[n - 1], count: n) }
      above[-1] = haveLeft ? row[-1] : P(truncatingIfNeeded: base + 1)
    }
    if haveLeft {
      let limit = maxY - y
      for i in 0..<n { left[i] = dst[min(limit, i) * stride - 1] }
    } else {
      left.update(repeating: P(truncatingIfNeeded: base + 1), count: n)
    }
    left[n] = left[n - 1]
    left[n + 1] = left[n - 1]
    Vp9IntraPredictor.predict(mode: mode, log2: log2, dst: dst, stride: stride, above: above, left: left,
                              haveLeft: haveLeft, haveAbove: haveAbove, base: base,
                              maxValue: (Int32(1) << Int32(bitDepth)) - 1, scratch: edges + 160)
  }

  // MARK: Inter (8.5.2)

  func predictInter(plane: Int, x: Int, y: Int, w: Int, h: Int, blockIdx: Int) {
    let isCompound = refFrame1 > Vp9.intraFrame
    let sx = plane > 0 ? f.subsamplingX : 0
    let sy = plane > 0 ? f.subsamplingY : 0
    let pl = picture.plane(plane)
    let maxValue = Int32((1 << f.bitDepth) - 1)
    for refList in 0..<(isCompound ? 2 : 1) {
      // Motion vector selection (8.5.2.1).
      let mvs = blockMvs + 4 * refList
      var mvRow: Int, mvCol: Int
      if plane == 0 || miSize >= Vp9.block8x8 || (sx == 0 && sy == 0) {
        mvRow = Int(mvs[blockIdx].row); mvCol = Int(mvs[blockIdx].col)
      } else if sx == 0 {
        mvRow = roundQ2(Int(mvs[blockIdx].row) + Int(mvs[blockIdx + 2].row))
        mvCol = roundQ2(Int(mvs[blockIdx].col) + Int(mvs[blockIdx + 2].col))
      } else if sy == 0 {
        mvRow = roundQ2(Int(mvs[blockIdx].row) + Int(mvs[blockIdx + 1].row))
        mvCol = roundQ2(Int(mvs[blockIdx].col) + Int(mvs[blockIdx + 1].col))
      } else {
        mvRow = roundQ4(Int(mvs[0].row) + Int(mvs[1].row) + Int(mvs[2].row) + Int(mvs[3].row))
        mvCol = roundQ4(Int(mvs[0].col) + Int(mvs[1].col) + Int(mvs[2].col) + Int(mvs[3].col))
      }
      // Clamping (8.5.2.2), in 1/16 sample units of this plane.
      let bh = Vp9L.num8x8H[miSize], bw = Vp9L.num8x8W[miSize]
      let toTop = (-((miRow * 8) * 16)) >> sy
      let toBottom = (((f.miRows - bh - miRow) * 8) * 16) >> sy
      let toLeft = (-((miCol * 8) * 16)) >> sx
      let toRight = (((f.miCols - bw - miCol) * 8) * 16) >> sx
      let spelLeft = (4 + ((bw * 8) >> sx)) << 4
      let spelRight = spelLeft - 16
      let spelTop = (4 + ((bh * 8) >> sy)) << 4
      let spelBottom = spelTop - 16
      let clampedRow = min(max((2 * mvRow) >> sy, toTop - spelTop), toBottom + spelBottom)
      let clampedCol = min(max((2 * mvCol) >> sx, toLeft - spelLeft), toRight + spelRight)

      let refIndex = Int(refList == 0 ? refFrame0 : refFrame1) - 1
      // The parser rejects blocks whose reference is missing.
      guard refIndex >= 0 && refIndex < 3, let ref = references[refIndex] else { return }
      let refPlane = ref.picture.plane(plane)
      let lastX = ((ref.width + sx) >> sx) - 1
      let lastY = ((ref.height + sy) >> sy) - 1
      let out: UnsafeMutablePointer<P>
      let outStride: Int
      if isCompound {
        out = predTemp + refList * 4096
        outStride = 64
      } else {
        out = pl.pointer(x, y)
        outStride = pl.stride
      }
      if ref.unscaled {
        let startX = (x << 4) + clampedCol
        let startY = (y << 4) + clampedRow
        Vp9InterFilter.unscaled(ref: refPlane, lastX: lastX, lastY: lastY, startX: startX, startY: startY, w: w, h: h,
                                taps: subpelFilterTable + interpFilter * 128, dst: out, dstStride: outStride,
                                maxValue: maxValue, temp: interTemp, fetch: fetchTemp)
      } else {
        // Scaling (8.5.2.3).
        let xScale = ref.xScale, yScale = ref.yScale
        let baseX = (x * xScale) >> 14
        let baseY = (y * yScale) >> 14
        let lumaX = plane > 0 ? x << sx : x
        let lumaY = plane > 0 ? y << sy : y
        let fracX = ((16 * lumaX * xScale) >> 14) & 15
        let fracY = ((16 * lumaY * yScale) >> 14) & 15
        let dX = ((clampedCol * xScale) >> 14) + fracX
        let dY = ((clampedRow * yScale) >> 14) + fracY
        let stepX = (16 * xScale) >> 14
        let stepY = (16 * yScale) >> 14
        Vp9InterFilter.scaled(ref: refPlane, lastX: lastX, lastY: lastY, startX: (baseX << 4) + dX,
                              startY: (baseY << 4) + dY, stepX: stepX, stepY: stepY, w: w, h: h,
                              filter: interpFilter, dst: out, dstStride: outStride, maxValue: maxValue,
                              temp: interTemp, row: rowTemp)
      }
    }
    if isCompound {
      for i in 0..<h {
        Vp9InterFilter.average(predTemp + i * 64, predTemp + 4096 + i * 64, pl.pointer(x, y + i), count: w)
      }
    }
  }

  @inline(__always)
  private func roundQ2(_ v: Int) -> Int { (v < 0 ? v - 1 : v + 1) / 2 }

  @inline(__always)
  private func roundQ4(_ v: Int) -> Int { (v < 0 ? v - 2 : v + 2) / 4 }
}

/// The intra prediction process (8.5.1.2) on an assembled edge: `above[-1 ..< 2n]` and
/// `left[0 ..< n + 2]` (the last two repeating `left[n - 1]`).
enum Vp9IntraPredictor {
  static func predict<P: VpxSample>(mode: UInt8, log2: Int, dst: UnsafeMutablePointer<P>, stride: Int,
                                    above: UnsafeMutablePointer<P>, left: UnsafeMutablePointer<P>,
                                    haveLeft: Bool, haveAbove: Bool, base: Int32, maxValue: Int32,
                                    scratch: UnsafeMutablePointer<P>) {
    let n = 1 << log2
    @inline(__always) func row(_ i: Int) -> UnsafeMutablePointer<P> { dst + i * stride }
    @inline(__always) func r1(_ a: P, _ b: P) -> P { P(truncatingIfNeeded: (Int32(a) + Int32(b) + 1) >> 1) }
    @inline(__always) func r2(_ a: P, _ b: P, _ c: P) -> P {
      P(truncatingIfNeeded: (Int32(a) + 2 * Int32(b) + Int32(c) + 2) >> 2)
    }

    switch mode {
    case Vp9.vPred:
      for i in 0..<n { copy(row(i), above, n) }

    case Vp9.hPred:
      for i in 0..<n { row(i).update(repeating: left[i], count: n) }

    case Vp9.d45Pred:
      // Row i is line[i ..< i + n]: the 3-tap filtered above edge, then its last sample.
      let line = scratch
      avg3(above, 2 * n - 2, line)
      line[2 * n - 2] = above[2 * n - 1]
      for i in 0..<n { copy(row(i), line + i, n) }

    case Vp9.d63Pred:
      // Even rows shift the 2-tap line, odd rows the 3-tap line, by i / 2.
      let count = (n - 1) / 2 + n
      let even = scratch, odd = scratch + 128
      avg2(above, count, even)
      avg3(above, count, odd)
      for i in 0..<n { copy(row(i), ((i & 1) == 0 ? even : odd) + (i >> 1), n) }

    case Vp9.d207Pred:
      // pred[i][j] = line[2i + j]: interleaved 2- and 3-tap filtered left edge, then left[n - 1].
      let line = scratch
      for m in 0..<n {
        line[2 * m] = r1(left[m], left[m + 1])
        line[2 * m + 1] = r2(left[m], left[m + 1], left[m + 2])
      }
      (line + 2 * n).update(repeating: left[n - 1], count: n)
      for i in 0..<n { copy(row(i), line + 2 * i, n) }

    case Vp9.d135Pred:
      // The edge left[n - 1] ... left[0], above[-1], above[0 ..< n] filtered with 3 taps; row i
      // starts i samples further down-left.
      let edge = scratch, line = scratch + 96
      for t in 0..<n { edge[n - 1 - t] = left[t] }
      copy(edge + n, above - 1, n + 1)
      avg3(edge, 2 * n - 1, line)
      for i in 0..<n { copy(row(i), line + (n - 1 - i), n) }

    case Vp9.d117Pred:
      // Even rows: the 2-tap above line preceded by left-column values; odd rows: the 3-tap line.
      let even = scratch + n, odd = scratch + 96 + n
      avg2(above - 1, n, even)
      odd[0] = r2(left[0], above[-1], above[0])
      if n > 1 { avg3(above - 1, n - 1, odd + 1) }
      // Column 0 below the first two rows: pred[2][0], then 3-tap filtered left samples.
      @inline(__always) func column0(_ i: Int) -> P {
        i == 2 ? r2(above[-1], left[0], left[1]) : r2(left[i - 3], left[i - 2], left[i - 1])
      }
      var t = 1
      while 2 * t < n { even[-t] = column0(2 * t); t += 1 }
      t = 1
      while 2 * t + 1 < n { odd[-t] = column0(2 * t + 1); t += 1 }
      for i in 0..<n { copy(row(i), ((i & 1) == 0 ? even : odd) - (i >> 1), n) }

    case Vp9.d153Pred:
      // pred[i][j] = line[j - 2i]: the top row continued down-left by the interleaved 2- and
      // 3-tap filtered left column.
      let line = scratch + 2 * n
      line[0] = r1(left[0], above[-1])
      line[1] = r2(left[0], above[-1], above[0])
      if n > 2 { avg3(above - 1, n - 2, line + 2) }
      for r in 1..<n {
        line[-2 * r] = r1(left[r - 1], left[r])
        line[1 - 2 * r] = r == 1 ? r2(above[-1], left[0], left[1]) : r2(left[r - 2], left[r - 1], left[r])
      }
      for i in 0..<n { copy(row(i), line - 2 * i, n) }

    case Vp9.tmPred:
      let corner = Int32(above[-1])
      for i in 0..<n {
        let l = Int32(left[i]) - corner
        let out = row(i)
        var j = 0
        if n >= 8 {
          let add = SIMD8<Int32>(repeating: l), hi = SIMD8<Int32>(repeating: maxValue)
          while j < n {
            VpxSimd.store8((VpxSimd.load8(above + j) &+ add).clamped(lowerBound: .zero, upperBound: hi), out + j)
            j += 8
          }
        } else {
          let add = SIMD4<Int32>(repeating: l), hi = SIMD4<Int32>(repeating: maxValue)
          VpxSimd.store4((VpxSimd.load4(above) &+ add).clamped(lowerBound: .zero, upperBound: hi), out)
        }
      }

    default:  // DC_PRED
      var value = base
      if haveLeft && haveAbove {
        value = (sum(left, n) + sum(above, n) + Int32(n)) >> Int32(log2 + 1)
      } else if haveLeft {
        value = (sum(left, n) + Int32(1 << (log2 - 1))) >> Int32(log2)
      } else if haveAbove {
        value = (sum(above, n) + Int32(1 << (log2 - 1))) >> Int32(log2)
      }
      let fill = P(truncatingIfNeeded: value)
      for i in 0..<n { row(i).update(repeating: fill, count: n) }
    }
  }

  /// Copies `n` samples (4 with one vector move).
  @inline(__always)
  private static func copy<P: VpxSample>(_ dst: UnsafeMutablePointer<P>, _ src: UnsafePointer<P>, _ n: Int) {
    if n == 4 {
      UnsafeMutableRawPointer(dst).storeBytes(of: UnsafeRawPointer(src).loadUnaligned(as: SIMD4<P>.self),
                                              as: SIMD4<P>.self)
    } else {
      dst.update(from: src, count: n)
    }
  }

  @inline(__always)
  private static func sum<P: VpxSample>(_ p: UnsafePointer<P>, _ n: Int) -> Int32 {
    if n == 4 { return VpxSimd.load4(p).wrappedSum() }
    var acc = SIMD8<Int32>()
    var k = 0
    while k < n {
      acc &+= VpxSimd.load8(p + k)
      k += 8
    }
    return acc.wrappedSum()
  }

  /// `out[k] = Round2(a[k] + a[k + 1], 1)` for k in 0..<count.
  @inline(__always)
  private static func avg2<P: VpxSample>(_ a: UnsafePointer<P>, _ count: Int, _ out: UnsafeMutablePointer<P>) {
    var k = 0
    let one = SIMD8<Int32>(repeating: 1)
    while k + 8 <= count {
      VpxSimd.store8((VpxSimd.load8(a + k) &+ VpxSimd.load8(a + k + 1) &+ one) &>> 1, out + k)
      k += 8
    }
    while k < count {
      out[k] = P(truncatingIfNeeded: (Int32(a[k]) + Int32(a[k + 1]) + 1) >> 1)
      k += 1
    }
  }

  /// `out[k] = Round2(a[k] + 2 a[k + 1] + a[k + 2], 2)` for k in 0..<count.
  @inline(__always)
  private static func avg3<P: VpxSample>(_ a: UnsafePointer<P>, _ count: Int, _ out: UnsafeMutablePointer<P>) {
    var k = 0
    let two = SIMD8<Int32>(repeating: 2)
    while k + 8 <= count {
      let s = VpxSimd.load8(a + k) &+ (VpxSimd.load8(a + k + 1) &<< 1) &+ VpxSimd.load8(a + k + 2)
      VpxSimd.store8((s &+ two) &>> 2, out + k)
      k += 8
    }
    while k < count {
      out[k] = P(truncatingIfNeeded: (Int32(a[k]) + 2 * Int32(a[k + 1]) + Int32(a[k + 2]) + 2) >> 2)
      k += 1
    }
  }
}

enum Vp9InterFilter {
  /// The compound average of two predictions (8.5.2.5): Round2(a + b, 1).
  @inline(__always)
  static func average<P: VpxSample>(_ a: UnsafeMutablePointer<P>, _ b: UnsafeMutablePointer<P>,
                                    _ dst: UnsafeMutablePointer<P>, count: Int) {
    if NativeSimd.enabled && P.self == UInt8.self {
      dovo_vp9_avg_u8(a.samples(UInt8.self), b.samples(UInt8.self), dst.samples(UInt8.self), Int32(count))
    } else if NativeSimd.enabled && P.self == UInt16.self {
      dovo_vp9_avg_u16(a.samples(UInt16.self), b.samples(UInt16.self), dst.samples(UInt16.self), Int32(count))
    } else {
      VpxSimd.average(a, b, dst, count: count)
    }
  }

  /// Block inter prediction (8.5.2.4) for an unscaled reference: one filter phase per direction.
  static func unscaled<P: VpxSample>(ref: VpxPlane<P>, lastX: Int, lastY: Int, startX: Int, startY: Int, w: Int, h: Int,
                                     taps: UnsafePointer<Int16>, dst: UnsafeMutablePointer<P>, dstStride: Int,
                                     maxValue: Int32, temp: UnsafeMutablePointer<P>, fetch: UnsafeMutablePointer<P>) {
    let ix = startX >> 4, iy = startY >> 4
    let fx = startX & 15, fy = startY & 15
    var src: UnsafeMutablePointer<P>
    var srcStride: Int
    if ix - 3 >= -ref.border && iy - 3 >= -ref.border
      && ix + w + 4 <= ref.width + ref.border && iy + h + 4 <= ref.height + ref.border {
      src = ref.pointer(ix, iy)
      srcStride = ref.stride
    } else {
      // Copy the needed area with coordinates clamped to the reference picture.
      let fw = w + 7, fh = h + 7
      for r in 0..<fh {
        let sy = min(max(iy - 3 + r, 0), lastY)
        let srow = ref.row(sy)
        let drow = fetch + r * 160
        for c in 0..<fw { drow[c] = srow[min(max(ix - 3 + c, 0), lastX)] }
      }
      src = fetch + 3 * 160 + 3
      srcStride = 160
    }
    let hTaps = taps + fx * 8, vTaps = taps + fy * 8
    if fx == 0 && fy == 0 {
      for r in 0..<h { (dst + r * dstStride).update(from: src + r * srcStride, count: w) }
    } else if fy == 0 {
      filter(src - 3, 1, srcStride, dst, dstStride, w, h, hTaps, maxValue)
    } else if fx == 0 {
      filter(src - 3 * srcStride, srcStride, srcStride, dst, dstStride, w, h, vTaps, maxValue)
    } else {
      filter(src - 3 * srcStride - 3, 1, srcStride, temp, 64, w, h + 7, hTaps, maxValue)
      filter(temp, 64, 64, dst, dstStride, w, h, vTaps, maxValue)
    }
  }

  /// Block inter prediction with reference scaling, stepping through the reference as the
  /// specification does: the intermediate rows filter each sample at its own phase (one eight-lane
  /// dot product), then each output row filters the intermediate columns at its row's phase.
  static func scaled<P: VpxSample>(ref: VpxPlane<P>, lastX: Int, lastY: Int, startX: Int, startY: Int, stepX: Int,
                                   stepY: Int, w: Int, h: Int, filter kind: Int, dst: UnsafeMutablePointer<P>,
                                   dstStride: Int, maxValue: Int32, temp: UnsafeMutablePointer<P>,
                                   row: UnsafeMutablePointer<P>) {
    let kernels = subpelKernels + kind * 16
    let intermediateHeight = min((((h - 1) * stepY + 15) >> 4) + 8, 336)
    // Reference columns the block reads; read in place when the border covers them.
    let firstX = (startX >> 4) - 3
    let lastRead = ((startX + stepX * (w - 1)) >> 4) + 4
    let inPlace = firstX >= -ref.border && lastRead < ref.width + ref.border && lastRead - firstX < 504
    for r in 0..<intermediateHeight {
      let source = ref.row(min(max((startY >> 4) + r - 3, 0), lastY))
      var s: UnsafeMutablePointer<P>
      if inPlace {
        s = source + firstX
      } else {
        let span = min(lastRead - firstX + 1, 504)
        for c in 0..<span { row[c] = source[min(max(firstX + c, 0), lastX)] }
        s = row
      }
      s -= firstX
      let out = temp + r * 64
      if NativeSimd.enabled && P.self == UInt8.self && maxValue == 255 {
        dovo_vp9_scaled_row_u8(UnsafePointer(s).samples(UInt8.self), Int32(startX), Int32(stepX), Int32(w),
                               subpelFilterTable + kind * 128, out.samples(UInt8.self))
        continue
      }
      if NativeSimd.enabled && P.self == UInt16.self {
        dovo_vp9_scaled_row_u16(UnsafePointer(s).samples(UInt16.self), Int32(startX), Int32(stepX), Int32(w),
                                subpelFilterTable + kind * 128, out.samples(UInt16.self), maxValue)
        continue
      }
      for c in 0..<w {
        let p = startX + stepX * c
        let v = (VpxSimd.load8(s + (p >> 4) - 3) &* kernels[p & 15]).wrappedSum()
        out[c] = P(truncatingIfNeeded: min(max((v + 64) >> 7, 0), maxValue))
      }
    }
    for r in 0..<h {
      let p = (startY & 15) + stepY * r
      let base = temp + min(p >> 4, intermediateHeight - 8) * 64
      filter(base, 64, 64, dst + r * dstStride, dstStride, w, 1, subpelFilterTable + (kind * 16 + (p & 15)) * 8, maxValue)
    }
  }

  /// Eight-tap filter of a w x h block: output (r, c) is Clip1(Round2(sum over t of
  /// k[t] * src[r * srcStride + c + t * tap], 7)), `tap` being 1 (horizontal) or a row stride
  /// (vertical); `src` points at the first tap of output (0, 0).
  static func filter<P: VpxSample>(_ src: UnsafePointer<P>, _ tap: Int, _ srcStride: Int,
                                           _ dst: UnsafeMutablePointer<P>, _ dstStride: Int, _ w: Int, _ h: Int,
                                           _ k: UnsafePointer<Int16>, _ maxValue: Int32) {
    if NativeSimd.enabled && P.self == UInt8.self && maxValue == 255 {
      dovo_vp9_mc8_u8(src.samples(UInt8.self), tap, srcStride, dst.samples(UInt8.self), dstStride, Int32(w), Int32(h), k)
      return
    }
    if NativeSimd.enabled && P.self == UInt16.self {
      dovo_vp9_mc8_u16(src.samples(UInt16.self), tap, srcStride, dst.samples(UInt16.self), dstStride, Int32(w),
                       Int32(h), k, maxValue)
      return
    }
    let k0 = Int32(k[0]), k1 = Int32(k[1]), k2 = Int32(k[2]), k3 = Int32(k[3])
    let k4 = Int32(k[4]), k5 = Int32(k[5]), k6 = Int32(k[6]), k7 = Int32(k[7])
    let hi8 = SIMD8<Int32>(repeating: maxValue), hi4 = SIMD4<Int32>(repeating: maxValue)
    for r in 0..<h {
      let s = src + r * srcStride
      let d = dst + r * dstStride
      var c = 0
      while c + 8 <= w {
        let p = s + c
        var acc = VpxSimd.load8(p) &* k0
        acc &+= VpxSimd.load8(p + tap) &* k1
        acc &+= VpxSimd.load8(p + 2 * tap) &* k2
        acc &+= VpxSimd.load8(p + 3 * tap) &* k3
        acc &+= VpxSimd.load8(p + 4 * tap) &* k4
        acc &+= VpxSimd.load8(p + 5 * tap) &* k5
        acc &+= VpxSimd.load8(p + 6 * tap) &* k6
        acc &+= VpxSimd.load8(p + 7 * tap) &* k7
        VpxSimd.store8(((acc &+ 64) &>> 7).clamped(lowerBound: .zero, upperBound: hi8), d + c)
        c += 8
      }
      while c < w {
        let p = s + c
        var acc = VpxSimd.load4(p) &* k0
        acc &+= VpxSimd.load4(p + tap) &* k1
        acc &+= VpxSimd.load4(p + 2 * tap) &* k2
        acc &+= VpxSimd.load4(p + 3 * tap) &* k3
        acc &+= VpxSimd.load4(p + 4 * tap) &* k4
        acc &+= VpxSimd.load4(p + 5 * tap) &* k5
        acc &+= VpxSimd.load4(p + 6 * tap) &* k6
        acc &+= VpxSimd.load4(p + 7 * tap) &* k7
        VpxSimd.store4(((acc &+ 64) &>> 7).clamped(lowerBound: .zero, upperBound: hi4), d + c)
        c += 4
      }
    }
  }
}
