// OWNER: NAT-06
//
// VP9 prediction (VP9 bitstream specification, 8.5): the ten intra predictors with the
// specification's edge rules, and inter prediction: motion vector selection (chroma averages of
// sub-8x8 vectors), clamping, reference scaling and the eight-tap sub-pixel filters (regular,
// smooth, sharp, bilinear) with compound averaging. Unscaled blocks inside the reference's border
// filter straight from the reference with SIMD; blocks reaching further out are first copied with
// edge clamping; scaled references follow the specification's stepping exactly.

import Foundation

private let subpelFilterTable = Vp9Tables.subpelFilters.permanentCopy()

extension Vp9TileWorker {
  // MARK: Intra (8.5.1)

  func predictIntra(plane: Int, x: Int, y: Int, haveLeft: Bool, haveAbove: Bool, notOnRight: Bool, txSz: Int, blockIdx: Int) {
    let mode = plane > 0 ? uvMode : (miSize >= Vp9.block8x8 ? yMode : subModes[blockIdx])
    let log2 = txSz + 2
    let size = 1 << log2
    let subX = plane > 0 ? f.subsamplingX : 0
    let subY = plane > 0 ? f.subsamplingY : 0
    let maxX = ((f.miCols * 8) >> subX) - 1
    let maxY = ((f.miRows * 8) >> subY) - 1
    let pl = f.current.plane(plane)
    let stride = pl.stride
    let dst = pl.pointer(x, y)
    let base = 1 << (f.bitDepth - 1)
    let maxValue = (1 << f.bitDepth) - 1
    // above[-1 ..< 2 * size] and left[0 ..< size], as Ints.
    let above = edgeInts + 1
    let left = edgeInts + 1 + 128

    if !haveAbove {
      for i in -1..<(2 * size) { above[i] = base - 1 }
    } else {
      let row = dst - stride
      let limit = maxX - x
      for i in 0..<size { above[i] = Int(row[min(limit, i)]) }
      if notOnRight && txSz == 0 {
        for i in size..<(2 * size) { above[i] = Int(row[min(limit, i)]) }
      } else {
        let last = above[size - 1]
        for i in size..<(2 * size) { above[i] = last }
      }
      above[-1] = haveLeft ? Int(row[-1]) : base + 1
    }
    if haveLeft {
      let limit = maxY - y
      for i in 0..<size { left[i] = Int(dst[min(limit, i) * stride - 1]) }
    } else {
      for i in 0..<size { left[i] = base + 1 }
    }

    @inline(__always) func put(_ i: Int, _ j: Int, _ v: Int) { dst[i * stride + j] = UInt16(truncatingIfNeeded: v) }
    @inline(__always) func get(_ i: Int, _ j: Int) -> Int { Int(dst[i * stride + j]) }
    @inline(__always) func r1(_ a: Int, _ b: Int) -> Int { (a + b + 1) >> 1 }
    @inline(__always) func r2(_ a: Int, _ b: Int, _ c: Int) -> Int { (a + 2 * b + c + 2) >> 2 }

    switch mode {
    case Vp9.vPred:
      for i in 0..<size {
        let row = dst + i * stride
        for j in 0..<size { row[j] = UInt16(truncatingIfNeeded: above[j]) }
      }
    case Vp9.hPred:
      for i in 0..<size { (dst + i * stride).update(repeating: UInt16(truncatingIfNeeded: left[i]), count: size) }
    case Vp9.d207Pred:
      for j in 0..<size { put(size - 1, j, left[size - 1]) }
      for i in 0..<(size - 1) { put(i, 0, r1(left[i], left[i + 1])) }
      if size >= 3 { for i in 0..<(size - 2) { put(i, 1, r2(left[i], left[i + 1], left[i + 2])) } }
      put(size - 2, 1, (left[size - 2] + 3 * left[size - 1] + 2) >> 2)
      var i = size - 2
      while i >= 0 {
        for j in 2..<size { put(i, j, get(i + 1, j - 2)) }
        i -= 1
      }
    case Vp9.d45Pred:
      let last = above[2 * size - 1]
      for i in 0..<size {
        for j in 0..<size {
          put(i, j, i + j + 2 < size * 2 ? r2(above[i + j], above[i + j + 1], above[i + j + 2]) : last)
        }
      }
    case Vp9.d63Pred:
      for i in 0..<size {
        let i2 = i >> 1
        for j in 0..<size {
          put(i, j, (i & 1) != 0 ? r2(above[i2 + j], above[i2 + j + 1], above[i2 + j + 2]) : r1(above[i2 + j], above[i2 + j + 1]))
        }
      }
    case Vp9.d117Pred:
      for j in 0..<size { put(0, j, r1(above[j - 1], above[j])) }
      put(1, 0, r2(left[0], above[-1], above[0]))
      for j in 1..<size { put(1, j, r2(above[j - 2], above[j - 1], above[j])) }
      put(2, 0, r2(above[-1], left[0], left[1]))
      if size > 3 { for i in 3..<size { put(i, 0, r2(left[i - 3], left[i - 2], left[i - 1])) } }
      for i in 2..<size { for j in 1..<size { put(i, j, get(i - 2, j - 1)) } }
    case Vp9.d135Pred:
      put(0, 0, r2(left[0], above[-1], above[0]))
      for j in 1..<size { put(0, j, r2(above[j - 2], above[j - 1], above[j])) }
      put(1, 0, r2(above[-1], left[0], left[1]))
      for i in 2..<size { put(i, 0, r2(left[i - 2], left[i - 1], left[i])) }
      for i in 1..<size { for j in 1..<size { put(i, j, get(i - 1, j - 1)) } }
    case Vp9.d153Pred:
      put(0, 0, r1(left[0], above[-1]))
      for i in 1..<size { put(i, 0, r1(left[i - 1], left[i])) }
      put(0, 1, r2(left[0], above[-1], above[0]))
      put(1, 1, r2(above[-1], left[0], left[1]))
      for i in 2..<size { put(i, 1, r2(left[i - 2], left[i - 1], left[i])) }
      for j in 2..<size { put(0, j, r2(above[j - 3], above[j - 2], above[j - 1])) }
      for i in 1..<size { for j in 2..<size { put(i, j, get(i - 1, j - 2)) } }
    case Vp9.tmPred:
      let corner = above[-1]
      for i in 0..<size {
        let row = dst + i * stride
        let l = left[i] - corner
        for j in 0..<size {
          let v = above[j] + l
          row[j] = UInt16(truncatingIfNeeded: v < 0 ? 0 : (v > maxValue ? maxValue : v))
        }
      }
    default:  // DC_PRED
      var value = base
      if haveLeft && haveAbove {
        var sum = 0
        for k in 0..<size { sum += left[k] + above[k] }
        value = (sum + size) >> (log2 + 1)
      } else if haveLeft {
        var sum = 0
        for k in 0..<size { sum += left[k] }
        value = (sum + (1 << (log2 - 1))) >> log2
      } else if haveAbove {
        var sum = 0
        for k in 0..<size { sum += above[k] }
        value = (sum + (1 << (log2 - 1))) >> log2
      }
      for i in 0..<size { (dst + i * stride).update(repeating: UInt16(truncatingIfNeeded: value), count: size) }
    }
  }

  // MARK: Inter (8.5.2)

  func predictInter(plane: Int, x: Int, y: Int, w: Int, h: Int, blockIdx: Int) {
    let isCompound = refFrame1 > Vp9.intraFrame
    let sx = plane > 0 ? f.subsamplingX : 0
    let sy = plane > 0 ? f.subsamplingY : 0
    let pl = f.current.plane(plane)
    let maxValue = (1 << f.bitDepth) - 1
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
      guard refIndex >= 0 && refIndex < 3, let ref = f.references[refIndex] else { corrupt = true; return }
      let refPlane = ref.picture.plane(plane)
      let lastX = ((ref.width + sx) >> sx) - 1
      let lastY = ((ref.height + sy) >> sy) - 1
      let out: UnsafeMutablePointer<UInt16>
      let outStride: Int
      if isCompound {
        out = predTemp + refList * 4096
        outStride = 64
      } else {
        out = pl.pointer(x, y)
        outStride = pl.stride
      }
      let taps = subpelFilterTable + interpFilter * 128
      if ref.unscaled {
        let startX = (x << 4) + clampedCol
        let startY = (y << 4) + clampedRow
        Vp9InterFilter.unscaled(ref: refPlane, lastX: lastX, lastY: lastY, startX: startX, startY: startY, w: w, h: h,
                                taps: taps, dst: out, dstStride: outStride, maxValue: maxValue,
                                temp: interTemp, fetch: fetchTemp)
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
        Vp9InterFilter.scaled(ref: refPlane, lastX: lastX, lastY: lastY, startX: (baseX << 4) + dX, startY: (baseY << 4) + dY,
                              stepX: stepX, stepY: stepY, w: w, h: h, taps: taps, dst: out, dstStride: outStride,
                              maxValue: maxValue, temp: interTemp)
      }
    }
    if isCompound {
      let p0 = predTemp, p1 = predTemp + 4096
      for i in 0..<h {
        let row = pl.pointer(x, y + i)
        let a = p0 + i * 64, b = p1 + i * 64
        for j in 0..<w { row[j] = UInt16(truncatingIfNeeded: (Int(a[j]) + Int(b[j]) + 1) >> 1) }
      }
    }
  }

  @inline(__always)
  private func roundQ2(_ v: Int) -> Int { (v < 0 ? v - 1 : v + 1) / 2 }

  @inline(__always)
  private func roundQ4(_ v: Int) -> Int { (v < 0 ? v - 2 : v + 2) / 4 }
}

enum Vp9InterFilter {
  /// Block inter prediction (8.5.2.4) for an unscaled reference: one filter phase per direction.
  static func unscaled(ref: VpxPlane<UInt16>, lastX: Int, lastY: Int, startX: Int, startY: Int, w: Int, h: Int,
                       taps: UnsafePointer<Int16>, dst: UnsafeMutablePointer<UInt16>, dstStride: Int, maxValue: Int,
                       temp: UnsafeMutablePointer<UInt16>, fetch: UnsafeMutablePointer<UInt16>) {
    let ix = startX >> 4, iy = startY >> 4
    let fx = startX & 15, fy = startY & 15
    var src: UnsafeMutablePointer<UInt16>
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
      horizontal(src, srcStride, dst, dstStride, w, h, hTaps, maxValue)
    } else if fx == 0 {
      vertical(src, srcStride, dst, dstStride, w, h, vTaps, maxValue)
    } else {
      horizontal(src - 3 * srcStride, srcStride, temp, 64, w, h + 7, hTaps, maxValue)
      vertical(temp + 3 * 64, 64, dst, dstStride, w, h, vTaps, maxValue)
    }
  }

  /// Block inter prediction with reference scaling, sample by sample as the specification steps.
  static func scaled(ref: VpxPlane<UInt16>, lastX: Int, lastY: Int, startX: Int, startY: Int, stepX: Int, stepY: Int,
                     w: Int, h: Int, taps: UnsafePointer<Int16>, dst: UnsafeMutablePointer<UInt16>, dstStride: Int,
                     maxValue: Int, temp: UnsafeMutablePointer<UInt16>) {
    let intermediateHeight = min((((h - 1) * stepY + 15) >> 4) + 8, 336)
    for r in 0..<intermediateHeight {
      let row = ref.row(min(max((startY >> 4) + r - 3, 0), lastY))
      for c in 0..<w {
        let p = startX + stepX * c
        let k = taps + (p & 15) * 8
        var s = 0
        for t in 0..<8 { s += Int(k[t]) * Int(row[min(max((p >> 4) + t - 3, 0), lastX)]) }
        let v = (s + 64) >> 7
        temp[r * 64 + c] = UInt16(truncatingIfNeeded: v < 0 ? 0 : (v > maxValue ? maxValue : v))
      }
    }
    for r in 0..<h {
      let p = (startY & 15) + stepY * r
      let k = taps + (p & 15) * 8
      let base = temp + min(p >> 4, intermediateHeight - 8) * 64
      let out = dst + r * dstStride
      for c in 0..<w {
        var s = 0
        for t in 0..<8 { s += Int(k[t]) * Int(base[t * 64 + c]) }
        let v = (s + 64) >> 7
        out[c] = UInt16(truncatingIfNeeded: v < 0 ? 0 : (v > maxValue ? maxValue : v))
      }
    }
  }

  @inline(__always)
  private static func load8(_ p: UnsafePointer<UInt16>) -> SIMD8<Int32> {
    SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD8<UInt16>.self))
  }

  @inline(__always)
  private static func load4(_ p: UnsafePointer<UInt16>) -> SIMD4<Int32> {
    SIMD4<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD4<UInt16>.self))
  }

  /// Eight-tap horizontal filter: Clip1(Round2(sum, 7)).
  private static func horizontal(_ src: UnsafePointer<UInt16>, _ srcStride: Int, _ dst: UnsafeMutablePointer<UInt16>,
                                 _ dstStride: Int, _ w: Int, _ h: Int, _ k: UnsafePointer<Int16>, _ maxValue: Int) {
    let hi8 = SIMD8<Int32>(repeating: Int32(maxValue)), hi4 = SIMD4<Int32>(repeating: Int32(maxValue))
    let k0 = Int32(k[0]), k1 = Int32(k[1]), k2 = Int32(k[2]), k3 = Int32(k[3])
    let k4 = Int32(k[4]), k5 = Int32(k[5]), k6 = Int32(k[6]), k7 = Int32(k[7])
    for r in 0..<h {
      let s = src + r * srcStride - 3
      let d = dst + r * dstStride
      if w & 7 == 0 {
        var c = 0
        while c < w {
          var acc = load8(s + c) &* k0
          acc &+= load8(s + c + 1) &* k1
          acc &+= load8(s + c + 2) &* k2
          acc &+= load8(s + c + 3) &* k3
          acc &+= load8(s + c + 4) &* k4
          acc &+= load8(s + c + 5) &* k5
          acc &+= load8(s + c + 6) &* k6
          acc &+= load8(s + c + 7) &* k7
          let v = ((acc &+ 64) &>> 7).clamped(lowerBound: .zero, upperBound: hi8)
          UnsafeMutableRawPointer(d + c).storeBytes(of: SIMD8<UInt16>(truncatingIfNeeded: v), as: SIMD8<UInt16>.self)
          c += 8
        }
      } else {
        var c = 0
        while c < w {
          var acc = load4(s + c) &* k0
          acc &+= load4(s + c + 1) &* k1
          acc &+= load4(s + c + 2) &* k2
          acc &+= load4(s + c + 3) &* k3
          acc &+= load4(s + c + 4) &* k4
          acc &+= load4(s + c + 5) &* k5
          acc &+= load4(s + c + 6) &* k6
          acc &+= load4(s + c + 7) &* k7
          let v = ((acc &+ 64) &>> 7).clamped(lowerBound: .zero, upperBound: hi4)
          UnsafeMutableRawPointer(d + c).storeBytes(of: SIMD4<UInt16>(truncatingIfNeeded: v), as: SIMD4<UInt16>.self)
          c += 4
        }
      }
    }
  }

  /// Eight-tap vertical filter: Clip1(Round2(sum, 7)).
  private static func vertical(_ src: UnsafePointer<UInt16>, _ srcStride: Int, _ dst: UnsafeMutablePointer<UInt16>,
                               _ dstStride: Int, _ w: Int, _ h: Int, _ k: UnsafePointer<Int16>, _ maxValue: Int) {
    let hi8 = SIMD8<Int32>(repeating: Int32(maxValue)), hi4 = SIMD4<Int32>(repeating: Int32(maxValue))
    let k0 = Int32(k[0]), k1 = Int32(k[1]), k2 = Int32(k[2]), k3 = Int32(k[3])
    let k4 = Int32(k[4]), k5 = Int32(k[5]), k6 = Int32(k[6]), k7 = Int32(k[7])
    let st = srcStride
    for r in 0..<h {
      let s = src + (r - 3) * st
      let d = dst + r * dstStride
      if w & 7 == 0 {
        var c = 0
        while c < w {
          let p = s + c
          var acc = load8(p) &* k0
          acc &+= load8(p + st) &* k1
          acc &+= load8(p + 2 * st) &* k2
          acc &+= load8(p + 3 * st) &* k3
          acc &+= load8(p + 4 * st) &* k4
          acc &+= load8(p + 5 * st) &* k5
          acc &+= load8(p + 6 * st) &* k6
          acc &+= load8(p + 7 * st) &* k7
          let v = ((acc &+ 64) &>> 7).clamped(lowerBound: .zero, upperBound: hi8)
          UnsafeMutableRawPointer(d + c).storeBytes(of: SIMD8<UInt16>(truncatingIfNeeded: v), as: SIMD8<UInt16>.self)
          c += 8
        }
      } else {
        var c = 0
        while c < w {
          let p = s + c
          var acc = load4(p) &* k0
          acc &+= load4(p + st) &* k1
          acc &+= load4(p + 2 * st) &* k2
          acc &+= load4(p + 3 * st) &* k3
          acc &+= load4(p + 4 * st) &* k4
          acc &+= load4(p + 5 * st) &* k5
          acc &+= load4(p + 6 * st) &* k6
          acc &+= load4(p + 7 * st) &* k7
          let v = ((acc &+ 64) &>> 7).clamped(lowerBound: .zero, upperBound: hi4)
          UnsafeMutableRawPointer(d + c).storeBytes(of: SIMD4<UInt16>(truncatingIfNeeded: v), as: SIMD4<UInt16>.self)
          c += 4
        }
      }
    }
  }
}
