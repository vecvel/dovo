// OWNER: NAT-06
//
// The VP9 2D inverse transforms (VP9 bitstream specification, 8.7.2) and reconstruction: rows,
// then columns, then Round2 by min(6, n + 2) and the add to the prediction. Both passes run on SIMD
// lanes (8 rows or columns at a time, 4 for 4x4): 32-bit lanes for 8-bit video, 64-bit lanes for
// 10/12-bit, where the ADST's intermediate products need more than 32 bits. Row groups past the
// last non-zero coefficient row are skipped, DC-only DCT blocks take a shortcut with identical
// results, and lossless frames use the Walsh-Hadamard transform. The destination holds 8- or
// 16-bit samples.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

enum Vp9InverseTransform {
  /// Adds the inverse transform of the transposed coefficients `coefT` (column-major n x n) to the
  /// n x n block at `dst`.
  static func add<P: VpxSample>(_ coefT: UnsafeMutablePointer<Int32>, txSize: Int, txType: Int, eob: Int, maxRow: Int,
                                lossless: Bool, bitDepth: Int, dst: UnsafeMutablePointer<P>, stride: Int,
                                temp: UnsafeMutableRawPointer) {
    let maxValue = (1 << bitDepth) - 1
    let simd = NativeSimd.enabled
    if lossless {
      if simd && P.self == UInt8.self {
        dovo_vp9_iwht_add_u8(coefT, dst.samples(UInt8.self), stride)
      } else if simd && P.self == UInt16.self {
        dovo_vp9_iwht_add_u16(coefT, dst.samples(UInt16.self), stride, Int32(maxValue))
      } else {
        walsh(coefT, dst, stride, maxValue)
      }
      return
    }
    let log2 = txSize + 2
    if eob == 1 && txType == Vp9.dctDct {
      dcOnly(Int(coefT[0]), log2: log2, dst, stride, maxValue)
      return
    }
    if simd && bitDepth == 8 && P.self == UInt8.self {
      dovo_vp9_itx_add_u8(coefT, Int32(txSize), Int32(txType), Int32(maxRow), dst.samples(UInt8.self), stride)
      return
    }
    if simd && bitDepth > 8 && P.self == UInt16.self {
      dovo_vp9_itx_add_u16(coefT, Int32(txSize), Int32(txType), Int32(maxRow), dst.samples(UInt16.self), stride,
                           Int32(maxValue))
      return
    }
    if bitDepth == 8 {
      if log2 == 2 {
        run(SIMD4<Int32>.self, coefT, log2: log2, txType: txType, maxRow: maxRow, dst, stride, maxValue, temp)
      } else {
        run(SIMD8<Int32>.self, coefT, log2: log2, txType: txType, maxRow: maxRow, dst, stride, maxValue, temp)
      }
    } else {
      if log2 == 2 {
        run(SIMD4<Int64>.self, coefT, log2: log2, txType: txType, maxRow: maxRow, dst, stride, maxValue, temp)
      } else {
        run(SIMD8<Int64>.self, coefT, log2: log2, txType: txType, maxRow: maxRow, dst, stride, maxValue, temp)
      }
    }
  }

  private static func run<V: SIMD, P: VpxSample>(_: V.Type, _ coefT: UnsafeMutablePointer<Int32>, log2: Int, txType: Int,
                                                 maxRow: Int, _ dst: UnsafeMutablePointer<P>, _ stride: Int,
                                                 _ maxValue: Int, _ temp: UnsafeMutableRawPointer)
  where V.Scalar: FixedWidthInteger & SignedInteger {
    let n = 1 << log2
    let lanes = V.scalarCount
    let rowAdst = txType == Vp9.dctAdst || txType == Vp9.adstAdst
    let colAdst = txType == Vp9.adstDct || txType == Vp9.adstAdst
    let tmp = temp.assumingMemoryBound(to: V.Scalar.self)  // row-major n x n
    withUnsafeTemporaryAllocation(of: V.self, capacity: 32) { buffer in
      let v = buffer.baseAddress!
      // Row transforms, `lanes` rows at a time: lane k of v[j] is row r0 + k, column j.
      var r0 = 0
      while r0 < n {
        if r0 > maxRow {
          (tmp + r0 * n).update(repeating: 0, count: (n - r0) * n)
          break
        }
        for j in 0..<n {
          let src = coefT + j * n + r0
          if V.Scalar.self == Int32.self {
            v[j] = UnsafeRawPointer(src).loadUnaligned(as: V.self)
          } else {
            var x = V()
            for k in 0..<lanes { x[k] = V.Scalar(truncatingIfNeeded: src[k]) }
            v[j] = x
          }
        }
        transform(v, log2, adst: rowAdst)
        for j in 0..<n {
          let x = v[j]
          for k in 0..<lanes { tmp[(r0 + k) * n + j] = x[k] }
        }
        r0 += lanes
      }
      // Column transforms, `lanes` columns at a time: v[i] is row i of those columns.
      let shift = min(6, log2 + 2)
      let round = V(repeating: V.Scalar(1) << (shift - 1))
      var c0 = 0
      while c0 < n {
        for i in 0..<n {
          v[i] = UnsafeRawPointer(tmp + i * n + c0).loadUnaligned(as: V.self)
        }
        transform(v, log2, adst: colAdst)
        for i in 0..<n {
          let r = (v[i] &+ round) &>> V.Scalar(shift)
          let row = dst + i * stride + c0
          if V.self == SIMD8<Int32>.self {
            let sum = VpxSimd.load8(row) &+ unsafeBitCast(r, to: SIMD8<Int32>.self)
            VpxSimd.store8(sum.clamped(lowerBound: .zero, upperBound: SIMD8(repeating: Int32(maxValue))), row)
          } else if V.self == SIMD4<Int32>.self {
            let sum = VpxSimd.load4(row) &+ unsafeBitCast(r, to: SIMD4<Int32>.self)
            VpxSimd.store4(sum.clamped(lowerBound: .zero, upperBound: SIMD4(repeating: Int32(maxValue))), row)
          } else {
            for k in 0..<lanes {
              let s = Int(row[k]) + Int(truncatingIfNeeded: r[k])
              row[k] = P(truncatingIfNeeded: s < 0 ? 0 : (s > maxValue ? maxValue : s))
            }
          }
        }
        c0 += lanes
      }
    }
  }

  @inline(__always)
  private static func transform<V: SIMD>(_ t: UnsafeMutablePointer<V>, _ log2: Int, adst: Bool)
  where V.Scalar: FixedWidthInteger & SignedInteger {
    switch log2 {
    case 2: if adst { iadst4(t) } else { Vp9Butterflies.idct4(t) }
    case 3: if adst { Vp9Butterflies.iadst8(t) } else { Vp9Butterflies.idct8(t) }
    case 4: if adst { Vp9Butterflies.iadst16(t) } else { Vp9Butterflies.idct16(t) }
    default: Vp9Butterflies.idct32(t)
    }
  }

  /// Inverse ADST4 (8.7.1.6).
  @inline(__always)
  private static func iadst4<V: SIMD>(_ t: UnsafeMutablePointer<V>) where V.Scalar: FixedWidthInteger & SignedInteger {
    let sin1 = V(repeating: 5283), sin2 = V(repeating: 9929), sin3 = V(repeating: 13377), sin4 = V(repeating: 15212)
    let r14 = V(repeating: 8192)
    let t0 = t[0], t1 = t[1], t2 = t[2], t3 = t[3]
    let s0 = sin1 &* t0, s1 = sin2 &* t0, s2 = sin3 &* t1, s3 = sin4 &* t2
    let s4 = sin1 &* t2, s5 = sin2 &* t3, s6 = sin4 &* t3
    let v = t0 &- t2 &+ t3
    let s7 = sin3 &* v
    let x0 = s0 &+ s3 &+ s5
    let x1 = s1 &- s4 &- s6
    let x2 = s7
    let x3 = s2
    t[0] = (x0 &+ x3 &+ r14) &>> 14
    t[1] = (x1 &+ x3 &+ r14) &>> 14
    t[2] = (x2 &+ r14) &>> 14
    t[3] = (x0 &+ x1 &- x3 &+ r14) &>> 14
  }

  /// A DCT_DCT block whose only coefficient is the DC: every output sample is the same.
  private static func dcOnly<P: VpxSample>(_ dc: Int, log2: Int, _ dst: UnsafeMutablePointer<P>, _ stride: Int,
                                            _ maxValue: Int) {
    let a = (dc * 11585 + 8192) >> 14
    let b = (a * 11585 + 8192) >> 14
    let shift = min(6, log2 + 2)
    let value = Int32(truncatingIfNeeded: (b + (1 << (shift - 1))) >> shift)
    let n = 1 << log2
    if NativeSimd.enabled && P.self == UInt8.self && maxValue == 255 {
      dovo_vp9_add_dc_u8(dst.samples(UInt8.self), stride, Int32(n), value)
      return
    }
    if NativeSimd.enabled && P.self == UInt16.self {
      dovo_vp9_add_dc_u16(dst.samples(UInt16.self), stride, Int32(n), value, Int32(maxValue))
      return
    }
    for i in 0..<n {
      VpxSimd.addClamped(dst + i * stride, count: n, value: value, maxValue: Int32(maxValue))
    }
  }

  /// Lossless: the inverse Walsh-Hadamard transform (8.7.1.10), rows with shift 2, columns 0.
  private static func walsh<P: VpxSample>(_ coefT: UnsafeMutablePointer<Int32>, _ dst: UnsafeMutablePointer<P>,
                                          _ stride: Int, _ maxValue: Int) {
    var m = SIMD16<Int>()
    @inline(__always) func wht(_ t: inout (Int, Int, Int, Int), _ shift: Int) {
      var a = t.0 >> shift, c = t.1 >> shift, d = t.2 >> shift, b = t.3 >> shift
      a += c
      d -= b
      let e = (a - d) >> 1
      b = e - b
      c = e - c
      a -= b
      d += c
      t = (a, b, c, d)
    }
    for i in 0..<4 {
      // Row i: Dequant[i][j] = coefT[j * 4 + i].
      var t = (Int(coefT[i]), Int(coefT[4 + i]), Int(coefT[8 + i]), Int(coefT[12 + i]))
      wht(&t, 2)
      m[i * 4] = t.0; m[i * 4 + 1] = t.1; m[i * 4 + 2] = t.2; m[i * 4 + 3] = t.3
    }
    for j in 0..<4 {
      var t = (m[j], m[4 + j], m[8 + j], m[12 + j])
      wht(&t, 0)
      let out = SIMD4<Int>(t.0, t.1, t.2, t.3)
      for i in 0..<4 {
        let row = dst + i * stride
        let s = Int(row[j]) + out[i]
        row[j] = P(truncatingIfNeeded: s < 0 ? 0 : (s > maxValue ? maxValue : s))
      }
    }
  }
}
