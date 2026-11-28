// OWNER: NAT-06
//
// VC-1 motion compensation primitives (8.3.6): reference windows with edge replication and sample
// remapping, the quarter-pel bicubic luma filters, half-pel bilinear luma and eighth-pel bilinear
// chroma, each writing or averaging into the destination. Inner loops run eight samples at a time.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

/// A reference picture (or one field of it) as motion compensation sees it.
struct Vc1RefView {
  /// Line 0 of the view.
  let base: UnsafePointer<UInt8>
  /// The step from one line of the view to the next.
  let stride: Int
  let width: Int
  let height: Int
  /// Replicate edges per field (an interlaced frame read with frame motion vectors).
  let interlaced: Bool
  /// A 256-entry sample map (intensity compensation, range conversion), or nil. A frame view
  /// uses it for its even lines and [mapOdd] for its odd ones (the fields of an interlaced
  /// reference may be compensated differently).
  let map: UnsafePointer<UInt8>?
  var mapOdd: UnsafePointer<UInt8>?
  /// For one field of a progressive frame: its parity. Lines outside the field then replicate
  /// the frame's top or bottom line, whatever its parity (the progressive rule, 10.3.8); -1 for
  /// every other view.
  var progressiveFieldParity = -1
  /// The frame's line count when [progressiveFieldParity] is set.
  var frameHeight = 0

  init(base: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int, interlaced: Bool,
       map: UnsafePointer<UInt8>?) {
    self.base = base
    self.stride = stride
    self.width = width
    self.height = height
    self.interlaced = interlaced
    self.map = map
    self.mapOdd = map
  }

  /// The line of the view [r] lines from its first, with out-of-range lines replicated, and
  /// the sample map that applies to it.
  @inline(__always)
  func line(_ r: Int) -> (UnsafePointer<UInt8>, UnsafePointer<UInt8>?) {
    var row = r
    if r < 0 || r >= height {
      if progressiveFieldParity >= 0 {
        let parity = progressiveFieldParity
        let frameLine = min(max(2 * r + parity, 0), frameHeight - 1)
        return (base + (frameLine - parity) * (stride >> 1), map)
      }
      let maxY = height - 1
      if r < 0 { row = interlaced ? (r & 1) : 0 } else { row = interlaced ? (((maxY ^ r) & 1) == 0 ? maxY : maxY - 1) : maxY }
    }
    return (base + row * stride, row & 1 == 0 ? map : mapOdd)
  }
}

/// Scratch memory for one decoder (no allocation per block).
final class Vc1McScratch {
  /// Edge-replicated source windows.
  let window = UnsafeMutablePointer<UInt8>.allocate(capacity: 40 * 40)
  let windowStride = 40
  /// The 16-bit intermediate of the two-pass bicubic filter.
  let temp = UnsafeMutablePointer<Int16>.allocate(capacity: 24 * 40)

  deinit {
    window.deallocate()
    temp.deallocate()
  }
}

enum Vc1Interpolation {
  /// A pointer to the [w]x[h] reference area at ([x], [y]) and its stride: straight into the
  /// picture when the area lies inside it and needs no remapping, else a replicated copy.
  @inline(__always)
  static func window(_ ref: Vc1RefView, x: Int, y: Int, w: Int, h: Int,
                     scratch: Vc1McScratch) -> (UnsafePointer<UInt8>, Int) {
    if ref.map == nil, ref.mapOdd == nil, x >= 0, y >= 0, x + w <= ref.width, y + h <= ref.height {
      return (ref.base + y * ref.stride + x, ref.stride)
    }
    let out = scratch.window, os = scratch.windowStride
    let maxX = ref.width - 1
    for j in 0..<h {
      let (line, lineMap) = ref.line(y + j)
      let dst = out + j * os
      if let map = lineMap {
        for i in 0..<w { dst[i] = map[Int(line[min(max(x + i, 0), maxX)])] }
      } else if x >= 0, x + w <= ref.width {
        memcpy(dst, line + x, w)
      } else {
        for i in 0..<w { dst[i] = line[min(max(x + i, 0), maxX)] }
      }
    }
    return (UnsafePointer(out), os)
  }

  // MARK: Output helpers

  @inline(__always)
  private static func load8(_ p: UnsafePointer<UInt8>) -> SIMD8<Int32> {
    SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD8<UInt8>.self))
  }

  @inline(__always)
  private static func load8(_ p: UnsafePointer<Int16>) -> SIMD8<Int32> {
    SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD8<Int16>.self))
  }

  /// Stores [v] (clamped to samples), averaging with what is there when [avg].
  @inline(__always)
  private static func emit(_ v: SIMD8<Int32>, _ d: UnsafeMutablePointer<UInt8>, avg: Bool) {
    var s = v.clamped(lowerBound: .zero, upperBound: SIMD8(repeating: 255))
    if avg { s = (s &+ load8(d) &+ 1) &>> 1 }
    UnsafeMutableRawPointer(d).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: s), as: SIMD8<UInt8>.self)
  }

  @inline(__always)
  private static func emit4(_ v: SIMD8<Int32>, _ d: UnsafeMutablePointer<UInt8>, avg: Bool) {
    for i in 0..<4 {
      var s = min(max(v[i], 0), 255)
      if avg { s = (s &+ Int32(d[i]) &+ 1) &>> 1 }
      d[i] = UInt8(truncatingIfNeeded: s)
    }
  }

  // MARK: Bicubic luma (quarter-pel)

  private static let taps: [SIMD4<Int32>] = [[0, 1, 0, 0], [-4, 53, 18, -3], [-1, 9, 9, -1], [-3, 18, 53, -4]]
  private static let shiftValue: [Int32] = [0, 5, 1, 5]

  /// The 4-tap sum at modes 1–3 over a, b, c, d (samples at -1, 0, 1, 2).
  @inline(__always)
  private static func tap(_ m: Int, _ a: SIMD8<Int32>, _ b: SIMD8<Int32>, _ c: SIMD8<Int32>, _ d: SIMD8<Int32>) -> SIMD8<Int32> {
    switch m {
    case 1: return -4 &* a &+ 53 &* b &+ 18 &* c &- 3 &* d
    case 2: return 9 &* (b &+ c) &- a &- d
    default: return -3 &* a &+ 18 &* b &+ 53 &* c &- 4 &* d
    }
  }

  /// Predicts a [size]x[size] luma block (size 8 or 16) from [src], which points at the integer
  /// sample position and has at least one sample of margin before and two after in each
  /// direction. [fx]/[fy] are the quarter-pel fractions.
  @inline(__always)
  static func bicubic(_ dst: UnsafeMutablePointer<UInt8>, dstStride: Int, src: UnsafePointer<UInt8>,
                      srcStride: Int, size: Int, fx: Int, fy: Int, rnd: Int32, avg: Bool,
                      scratch: Vc1McScratch) {
    if NativeSimd.enabled {
      dovo_vc1_bicubic(dst, dstStride, src, srcStride, Int32(size), Int32(fx), Int32(fy), rnd, avg ? 1 : 0)
    } else {
      bicubicReference(dst, dstStride: dstStride, src: src, srcStride: srcStride, size: size, fx: fx, fy: fy, rnd: rnd,
                       avg: avg, scratch: scratch)
    }
  }

  static func bicubicReference(_ dst: UnsafeMutablePointer<UInt8>, dstStride: Int, src: UnsafePointer<UInt8>,
                               srcStride: Int, size: Int, fx: Int, fy: Int, rnd: Int32, avg: Bool,
                               scratch: Vc1McScratch) {
    let groups = size >> 3
    if fx == 0 && fy == 0 {
      for j in 0..<size {
        for g in 0..<groups { emit(load8(src + j * srcStride + g * 8), dst + j * dstStride + g * 8, avg: avg) }
      }
      return
    }
    if fy == 0 {
      let (round, shift): (Int32, Int32) = fx == 2 ? (8, 4) : (32, 6)
      let r = SIMD8<Int32>(repeating: round &- rnd)
      for j in 0..<size {
        let s = src + j * srcStride
        for g in 0..<groups {
          let p = s + g * 8
          let v = (tap(fx, load8(p - 1), load8(p), load8(p + 1), load8(p + 2)) &+ r) &>> shift
          emit(v, dst + j * dstStride + g * 8, avg: avg)
        }
      }
      return
    }
    if fx == 0 {
      let (round, shift): (Int32, Int32) = fy == 2 ? (8, 4) : (32, 6)
      let r = SIMD8<Int32>(repeating: round &- (1 &- rnd))
      for j in 0..<size {
        let s = src + j * srcStride
        for g in 0..<groups {
          let p = s + g * 8
          let v = (tap(fy, load8(p - srcStride), load8(p), load8(p + srcStride), load8(p + 2 * srcStride)) &+ r) &>> shift
          emit(v, dst + j * dstStride + g * 8, avg: avg)
        }
      }
      return
    }
    // Two passes: vertical into 16 bits over columns -1 … size+1, then horizontal.
    let shift = (shiftValue[fx] &+ shiftValue[fy]) &>> 1
    let r1 = SIMD8<Int32>(repeating: (1 &<< (shift &- 1)) &+ rnd &- 1)
    let r2 = SIMD8<Int32>(repeating: 64 &- rnd)
    let t = scratch.temp, ts = 24
    for j in 0..<size {
      let s = src + j * srcStride - 1
      // size + 3 columns, written as overlapping groups of eight.
      var x = 0
      while x < size + 3 {
        let cx = min(x, size + 3 - 8)
        let p = s + cx
        let v = (tap(fy, load8(p - srcStride), load8(p), load8(p + srcStride), load8(p + 2 * srcStride)) &+ r1) &>> shift
        UnsafeMutableRawPointer(t + j * ts + cx).storeBytes(of: SIMD8<Int16>(truncatingIfNeeded: v), as: SIMD8<Int16>.self)
        x += 8
      }
    }
    for j in 0..<size {
      for g in 0..<groups {
        let p = UnsafePointer(t + j * ts + 1 + g * 8)
        let v = (tap(fx, load8(p - 1), load8(p), load8(p + 1), load8(p + 2)) &+ r2) &>> 7
        emit(v, dst + j * dstStride + g * 8, avg: avg)
      }
    }
  }

  // MARK: Bilinear luma (half-pel)

  /// Predicts a [size]x[size] block with half-pel bilinear interpolation; [src] has one sample of
  /// margin after in each direction.
  @inline(__always)
  static func halfPel(_ dst: UnsafeMutablePointer<UInt8>, dstStride: Int, src: UnsafePointer<UInt8>,
                      srcStride: Int, size: Int, hx: Bool, hy: Bool, rnd: Int32, avg: Bool) {
    if NativeSimd.enabled {
      dovo_vc1_halfpel(dst, dstStride, src, srcStride, Int32(size), hx ? 1 : 0, hy ? 1 : 0, rnd, avg ? 1 : 0)
    } else {
      halfPelReference(dst, dstStride: dstStride, src: src, srcStride: srcStride, size: size, hx: hx, hy: hy, rnd: rnd,
                       avg: avg)
    }
  }

  static func halfPelReference(_ dst: UnsafeMutablePointer<UInt8>, dstStride: Int, src: UnsafePointer<UInt8>,
                               srcStride: Int, size: Int, hx: Bool, hy: Bool, rnd: Int32, avg: Bool) {
    let groups = size >> 3
    for j in 0..<size {
      let s = src + j * srcStride
      for g in 0..<groups {
        let p = s + g * 8
        let v: SIMD8<Int32>
        switch (hx, hy) {
        case (false, false): v = load8(p)
        case (true, false): v = (load8(p) &+ load8(p + 1) &+ (1 &- rnd)) &>> 1
        case (false, true): v = (load8(p) &+ load8(p + srcStride) &+ (1 &- rnd)) &>> 1
        case (true, true):
          v = (load8(p) &+ load8(p + 1) &+ load8(p + srcStride) &+ load8(p + srcStride + 1) &+ (2 &- rnd)) &>> 2
        }
        emit(v, dst + j * dstStride + g * 8, avg: avg)
      }
    }
  }

  // MARK: Bilinear chroma (eighth-pel)

  /// Predicts a [w]x[h] chroma block (w 8 or 4) at eighth-pel fraction ([x8], [y8]); [src] has one
  /// sample of margin after in each direction.
  @inline(__always)
  static func chroma(_ dst: UnsafeMutablePointer<UInt8>, dstStride: Int, src: UnsafePointer<UInt8>,
                     srcStride: Int, w: Int, h: Int, x8: Int, y8: Int, rnd: Int32, avg: Bool) {
    if NativeSimd.enabled {
      dovo_vc1_chroma(dst, dstStride, src, srcStride, Int32(w), Int32(h), Int32(x8), Int32(y8), rnd, avg ? 1 : 0)
    } else {
      chromaReference(dst, dstStride: dstStride, src: src, srcStride: srcStride, w: w, h: h, x8: x8, y8: y8, rnd: rnd,
                      avg: avg)
    }
  }

  static func chromaReference(_ dst: UnsafeMutablePointer<UInt8>, dstStride: Int, src: UnsafePointer<UInt8>,
                              srcStride: Int, w: Int, h: Int, x8: Int, y8: Int, rnd: Int32, avg: Bool) {
    let a = Int32((8 - x8) * (8 - y8)), b = Int32(x8 * (8 - y8)), c = Int32((8 - x8) * y8), d = Int32(x8 * y8)
    let round = SIMD8<Int32>(repeating: rnd == 0 ? 32 : 28)
    for j in 0..<h {
      let p = src + j * srcStride
      let v = (a &* load8(p) &+ b &* load8(p + 1) &+ c &* load8(p + srcStride) &+ d &* load8(p + srcStride + 1) &+ round) &>> 6
      if w == 8 { emit(v, dst + j * dstStride, avg: avg) } else { emit4(v, dst + j * dstStride, avg: avg) }
    }
  }
}
