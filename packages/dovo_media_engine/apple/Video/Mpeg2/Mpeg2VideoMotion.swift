// OWNER: NAT-06
//
// Frame stores and motion-compensated prediction of Dovo's own MPEG-1 / MPEG-2 video decoder
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5b; ISO/IEC 13818-2 clause 7.6): half-sample bilinear
// prediction from frames or fields, with the second prediction of a bidirectional or dual-prime
// macroblock averaged in. Reference reads are clamped into the picture, so broken vectors never
// read out of bounds.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

/// A decoded picture: planar 8-bit Y'CbCr sized in whole macroblocks (frame lines; a field is
/// every other line).
final class Mpeg2Frame {
  let width: Int
  let height: Int
  let chromaWidth: Int
  let chromaHeight: Int
  let y: UnsafeMutablePointer<UInt8>
  let cb: UnsafeMutablePointer<UInt8>
  let cr: UnsafeMutablePointer<UInt8>

  var ptsNs: Int64 = 0
  /// How long the frame is shown (0: the stream's frame period).
  var durationNs: Int64 = 0
  /// Whether the frame was already handed out.
  var shown = true
  var progressive = true
  var topFirst = true
  /// repeat_first_field of an interlaced frame (it lasts three fields).
  var repeatFirstField = false

  init(width: Int, height: Int, chroma: Int) {
    self.width = width
    self.height = height
    chromaWidth = chroma == 3 ? width : width >> 1
    chromaHeight = chroma == 1 ? height >> 1 : height
    y = .allocate(capacity: width * height)
    y.initialize(repeating: 16, count: width * height)
    cb = .allocate(capacity: chromaWidth * chromaHeight)
    cb.initialize(repeating: 128, count: chromaWidth * chromaHeight)
    cr = .allocate(capacity: chromaWidth * chromaHeight)
    cr.initialize(repeating: 128, count: chromaWidth * chromaHeight)
  }

  deinit {
    y.deallocate()
    cb.deallocate()
    cr.deallocate()
  }
}

enum Mpeg2Motion {
  /// Predicts a [w] × [h] luma block at ([x], [y]) of the picture being decoded (field
  /// coordinates when [dstField] ≥ 0) from [ref] (its field [refField] ≥ 0, or the frame) displaced
  /// by the half-sample vector ([mvx], [mvy]), and the matching chroma blocks.
  @inline(__always)
  static func predict(from ref: Mpeg2Frame, refField: Int, into cur: Mpeg2Frame, dstField: Int, x: Int, y: Int,
                      w: Int, h: Int, mvx: Int, mvy: Int, chroma: Int, average: Bool) {
    plane(ref.y, ref.width, ref.height, cur.y, cur.width, refField, dstField, x, y, w, h, mvx, mvy, average)
    let cx: Int, cy: Int, cw: Int, ch: Int, cmx: Int, cmy: Int
    switch chroma {
    case 1: (cx, cy, cw, ch, cmx, cmy) = (x >> 1, y >> 1, w >> 1, h >> 1, mvx / 2, mvy / 2)
    case 2: (cx, cy, cw, ch, cmx, cmy) = (x >> 1, y, w >> 1, h, mvx / 2, mvy)
    default: (cx, cy, cw, ch, cmx, cmy) = (x, y, w, h, mvx, mvy)
    }
    plane(ref.cb, ref.chromaWidth, ref.chromaHeight, cur.cb, cur.chromaWidth, refField, dstField, cx, cy, cw, ch, cmx, cmy, average)
    plane(ref.cr, ref.chromaWidth, ref.chromaHeight, cur.cr, cur.chromaWidth, refField, dstField, cx, cy, cw, ch, cmx, cmy, average)
  }

  @inline(__always)
  private static func plane(_ src: UnsafeMutablePointer<UInt8>, _ srcWidth: Int, _ srcHeight: Int,
                            _ dst: UnsafeMutablePointer<UInt8>, _ dstWidth: Int, _ refField: Int, _ dstField: Int,
                            _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ mvx: Int, _ mvy: Int, _ average: Bool) {
    let sStride = refField < 0 ? srcWidth : srcWidth * 2
    let sBase = src + (refField > 0 ? srcWidth : 0)
    let sHeight = refField < 0 ? srcHeight : srcHeight >> 1
    let dStride = dstField < 0 ? dstWidth : dstWidth * 2
    let d = dst + (dstField > 0 ? dstWidth : 0) + y * dStride + x
    block(sBase, sStride, srcWidth, sHeight, x, y, mvx, mvy, d, dStride, w, h, average)
  }

  /// One block of one plane.
  static func block(_ src: UnsafeMutablePointer<UInt8>, _ stride: Int, _ width: Int, _ height: Int,
                            _ x: Int, _ y: Int, _ mvx: Int, _ mvy: Int, _ dst: UnsafeMutablePointer<UInt8>,
                            _ dstStride: Int, _ w: Int, _ h: Int, _ average: Bool) {
    guard w > 0, h > 0 else { return }
    let ix = x + (mvx >> 1), iy = y + (mvy >> 1)
    let hx = mvx & 1, hy = mvy & 1
    guard ix >= 0, iy >= 0, ix + w + hx <= width, iy + h + hy <= height else {
      clampedBlock(src, stride, width, height, ix, iy, hx, hy, dst, dstStride, w, h, average)
      return
    }
    if NativeSimd.enabled {
      dovo_mpeg2_mc_u8(src + iy * stride + ix, stride, dst, dstStride, Int32(w), Int32(h), Int32(hx), Int32(hy),
                       average ? 1 : 0)
      return
    }
    var s = UnsafePointer(src + iy * stride + ix)
    var d = dst
    switch (hx, hy, average) {
    case (0, 0, false):
      for _ in 0..<h {
        d.update(from: s, count: w)
        s += stride
        d += dstStride
      }
    case (0, 0, true):
      for _ in 0..<h {
        for i in 0..<w { d[i] = avg2(d[i], s[i]) }
        s += stride
        d += dstStride
      }
    case (1, 0, false):
      for _ in 0..<h {
        for i in 0..<w { d[i] = avg2(s[i], s[i + 1]) }
        s += stride
        d += dstStride
      }
    case (1, 0, true):
      for _ in 0..<h {
        for i in 0..<w { d[i] = avg2(d[i], avg2(s[i], s[i + 1])) }
        s += stride
        d += dstStride
      }
    case (0, 1, false):
      for _ in 0..<h {
        let t = s + stride
        for i in 0..<w { d[i] = avg2(s[i], t[i]) }
        s += stride
        d += dstStride
      }
    case (0, 1, true):
      for _ in 0..<h {
        let t = s + stride
        for i in 0..<w { d[i] = avg2(d[i], avg2(s[i], t[i])) }
        s += stride
        d += dstStride
      }
    case (_, _, false):
      for _ in 0..<h {
        let t = s + stride
        for i in 0..<w { d[i] = avg4(s[i], s[i + 1], t[i], t[i + 1]) }
        s += stride
        d += dstStride
      }
    default:
      for _ in 0..<h {
        let t = s + stride
        for i in 0..<w { d[i] = avg2(d[i], avg4(s[i], s[i + 1], t[i], t[i + 1])) }
        s += stride
        d += dstStride
      }
    }
  }

  /// The slow path for vectors reaching outside the reference: every sample clamped into it.
  private static func clampedBlock(_ src: UnsafeMutablePointer<UInt8>, _ stride: Int, _ width: Int, _ height: Int,
                                   _ ix: Int, _ iy: Int, _ hx: Int, _ hy: Int, _ dst: UnsafeMutablePointer<UInt8>,
                                   _ dstStride: Int, _ w: Int, _ h: Int, _ average: Bool) {
    guard width > 0, height > 0 else { return }
    @inline(__always) func sample(_ sx: Int, _ sy: Int) -> UInt8 {
      src[min(max(sy, 0), height - 1) * stride + min(max(sx, 0), width - 1)]
    }
    for row in 0..<h {
      let d = dst + row * dstStride
      let sy = iy + row
      for i in 0..<w {
        let sx = ix + i
        let a = sample(sx, sy)
        let p: UInt8
        switch (hx, hy) {
        case (0, 0): p = a
        case (1, 0): p = avg2(a, sample(sx + 1, sy))
        case (0, 1): p = avg2(a, sample(sx, sy + 1))
        default: p = avg4(a, sample(sx + 1, sy), sample(sx, sy + 1), sample(sx + 1, sy + 1))
        }
        d[i] = average ? avg2(d[i], p) : p
      }
    }
  }

  @inline(__always) private static func avg2(_ a: UInt8, _ b: UInt8) -> UInt8 {
    UInt8(truncatingIfNeeded: (UInt16(a) &+ UInt16(b) &+ 1) >> 1)
  }

  @inline(__always) private static func avg4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> UInt8 {
    UInt8(truncatingIfNeeded: (UInt16(a) &+ UInt16(b) &+ UInt16(c) &+ UInt16(d) &+ 2) >> 2)
  }
}
