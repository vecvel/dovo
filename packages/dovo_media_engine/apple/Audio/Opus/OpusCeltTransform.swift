// OWNER: NAT-09
//
// The transforms of Dovo's Opus decoder (CELT layer, RFC 6716 section 4.3.7): the inverse MDCT of
// the 48 kHz mode (frames of 120 · 2^LM samples, a 120-sample overlap window) through a complex
// FFT of a quarter of its size, with the time-domain aliasing cancellation folded in place, and the
// pitch post-filter (section 4.3.7.1). The FFT is a mixed-radix (2, 3, 4, 5) decimation in time
// over the mode's shared twiddle table; the evaluation order follows the reference transform's
// butterflies so the floating-point output matches it to the last bits.

import Foundation

enum CeltTransform {
  /// FFT layouts (radix, remaining length) of the four sizes 480, 240, 120 and 60.
  private static let factors: [[Int]] = [
    [5, 96, 3, 32, 4, 8, 2, 4, 4, 1],
    [5, 48, 3, 16, 4, 4, 4, 1],
    [5, 24, 3, 8, 2, 4, 4, 1],
    [5, 12, 3, 4, 4, 1],
  ]
  private static let bitReverse: [[Int32]] = [
    OpusTables.celtBitReverse480, OpusTables.celtBitReverse240, OpusTables.celtBitReverse120, OpusTables.celtBitReverse60,
  ]
  /// Start of each size's rotations in the MDCT twiddle table.
  private static let mdctOffsets = [0, 960, 1440, 1680]

  // MARK: FFT (in place over interleaved re, im)

  private static func butterfly2(_ f: UnsafeMutablePointer<Float>, _ n: Int) {
    let tw: Float = 0.7071067812
    var out = f
    for _ in 0..<n {
      // Element k is at out[2k], out[2k + 1]; its partner 4 elements on.
      var tr = out[8], ti = out[9]
      out[8] = out[0] - tr; out[9] = out[1] - ti
      out[0] += tr; out[1] += ti
      tr = (out[10] + out[11]) * tw
      ti = (out[11] - out[10]) * tw
      out[10] = out[2] - tr; out[11] = out[3] - ti
      out[2] += tr; out[3] += ti
      tr = out[13]
      ti = -out[12]
      out[12] = out[4] - tr; out[13] = out[5] - ti
      out[4] += tr; out[5] += ti
      tr = (out[15] - out[14]) * tw
      ti = -(out[15] + out[14]) * tw
      out[14] = out[6] - tr; out[15] = out[7] - ti
      out[6] += tr; out[7] += ti
      out += 16
    }
  }

  private static func butterfly4(_ f: UnsafeMutablePointer<Float>, _ fstride: Int, _ tw: UnsafePointer<Float>,
                                 _ m: Int, _ n: Int, _ mm: Int) {
    if m == 1 {
      var o = f
      for _ in 0..<n {
        let s0r = o[0] - o[4], s0i = o[1] - o[5]
        o[0] += o[4]; o[1] += o[5]
        var s1r = o[2] + o[6], s1i = o[3] + o[7]
        o[4] = o[0] - s1r; o[5] = o[1] - s1i
        o[0] += s1r; o[1] += s1i
        s1r = o[2] - o[6]; s1i = o[3] - o[7]
        o[2] = s0r + s1i; o[3] = s0i - s1r
        o[6] = s0r - s1i; o[7] = s0i + s1r
        o += 8
      }
      return
    }
    for i in 0..<n {
      var o = f + 2 * i * mm
      var t1 = 0, t2 = 0, t3 = 0
      for _ in 0..<m {
        let a1r = o[2 * m], a1i = o[2 * m + 1]
        let a2r = o[4 * m], a2i = o[4 * m + 1]
        let a3r = o[6 * m], a3i = o[6 * m + 1]
        let s0r = a1r * tw[2 * t1] - a1i * tw[2 * t1 + 1], s0i = a1r * tw[2 * t1 + 1] + a1i * tw[2 * t1]
        let s1r = a2r * tw[2 * t2] - a2i * tw[2 * t2 + 1], s1i = a2r * tw[2 * t2 + 1] + a2i * tw[2 * t2]
        let s2r = a3r * tw[2 * t3] - a3i * tw[2 * t3 + 1], s2i = a3r * tw[2 * t3 + 1] + a3i * tw[2 * t3]
        let s5r = o[0] - s1r, s5i = o[1] - s1i
        o[0] += s1r; o[1] += s1i
        let s3r = s0r + s2r, s3i = s0i + s2i
        let s4r = s0r - s2r, s4i = s0i - s2i
        o[4 * m] = o[0] - s3r; o[4 * m + 1] = o[1] - s3i
        t1 += fstride; t2 += 2 * fstride; t3 += 3 * fstride
        o[0] += s3r; o[1] += s3i
        o[2 * m] = s5r + s4i; o[2 * m + 1] = s5i - s4r
        o[6 * m] = s5r - s4i; o[6 * m + 1] = s5i + s4r
        o += 2
      }
    }
  }

  private static func butterfly3(_ f: UnsafeMutablePointer<Float>, _ fstride: Int, _ tw: UnsafePointer<Float>,
                                 _ m: Int, _ n: Int, _ mm: Int) {
    let epi3i = tw[2 * fstride * m + 1]
    for i in 0..<n {
      var o = f + 2 * i * mm
      var t1 = 0, t2 = 0
      for _ in 0..<m {
        let a1r = o[2 * m], a1i = o[2 * m + 1], a2r = o[4 * m], a2i = o[4 * m + 1]
        let s1r = a1r * tw[2 * t1] - a1i * tw[2 * t1 + 1], s1i = a1r * tw[2 * t1 + 1] + a1i * tw[2 * t1]
        let s2r = a2r * tw[2 * t2] - a2i * tw[2 * t2 + 1], s2i = a2r * tw[2 * t2 + 1] + a2i * tw[2 * t2]
        let s3r = s1r + s2r, s3i = s1i + s2i
        var s0r = s1r - s2r, s0i = s1i - s2i
        t1 += fstride; t2 += 2 * fstride
        o[2 * m] = o[0] - s3r * 0.5; o[2 * m + 1] = o[1] - s3i * 0.5
        s0r *= epi3i; s0i *= epi3i
        o[0] += s3r; o[1] += s3i
        o[4 * m] = o[2 * m] + s0i; o[4 * m + 1] = o[2 * m + 1] - s0r
        o[2 * m] -= s0i; o[2 * m + 1] += s0r
        o += 2
      }
    }
  }

  private static func butterfly5(_ f: UnsafeMutablePointer<Float>, _ fstride: Int, _ tw: UnsafePointer<Float>,
                                 _ m: Int, _ n: Int, _ mm: Int) {
    let yar = tw[2 * fstride * m], yai = tw[2 * fstride * m + 1]
    let ybr = tw[4 * fstride * m], ybi = tw[4 * fstride * m + 1]
    for i in 0..<n {
      let base = f + 2 * i * mm
      for u in 0..<m {
        let f0 = base + 2 * u, f1 = f0 + 2 * m, f2 = f0 + 4 * m, f3 = f0 + 6 * m, f4 = f0 + 8 * m
        let s0r = f0[0], s0i = f0[1]
        func mul(_ p: UnsafeMutablePointer<Float>, _ k: Int) -> (Float, Float) {
          let wr = tw[2 * k], wi = tw[2 * k + 1]
          return (p[0] * wr - p[1] * wi, p[0] * wi + p[1] * wr)
        }
        let (s1r, s1i) = mul(f1, u * fstride)
        let (s2r, s2i) = mul(f2, 2 * u * fstride)
        let (s3r, s3i) = mul(f3, 3 * u * fstride)
        let (s4r, s4i) = mul(f4, 4 * u * fstride)
        let s7r = s1r + s4r, s7i = s1i + s4i
        let s10r = s1r - s4r, s10i = s1i - s4i
        let s8r = s2r + s3r, s8i = s2i + s3i
        let s9r = s2r - s3r, s9i = s2i - s3i
        f0[0] = f0[0] + (s7r + s8r)
        f0[1] = f0[1] + (s7i + s8i)
        let s5r = s0r + (s7r * yar + s8r * ybr)
        let s5i = s0i + (s7i * yar + s8i * ybr)
        let s6r = s10i * yai + s9i * ybi
        let s6i = -(s10r * yai + s9r * ybi)
        f1[0] = s5r - s6r; f1[1] = s5i - s6i
        f4[0] = s5r + s6r; f4[1] = s5i + s6i
        let s11r = s0r + (s7r * ybr + s8r * yar)
        let s11i = s0i + (s7i * ybr + s8i * yar)
        let s12r = s9i * yai - s10i * ybi
        let s12i = s10r * ybi - s9r * yai
        f2[0] = s11r + s12r; f2[1] = s11i + s12i
        f3[0] = s11r - s12r; f3[1] = s11i - s12i
      }
    }
  }

  /// An unscaled forward FFT of size 480 >> [size] over [data] (already in bit-reversed order).
  private static func fft(_ data: UnsafeMutablePointer<Float>, size: Int, twiddles: UnsafePointer<Float>) {
    let f = factors[size]
    let shift = size
    var fstride = [1]
    var stages = 0
    repeat {
      fstride.append(fstride[stages] * f[2 * stages])
      stages += 1
    } while f[2 * stages - 1] != 1
    var m = f[2 * stages - 1]
    for i in stride(from: stages - 1, through: 0, by: -1) {
      let m2 = i != 0 ? f[2 * i - 1] : 1
      switch f[2 * i] {
      case 2: butterfly2(data, fstride[i])
      case 4: butterfly4(data, fstride[i] << shift, twiddles, m, fstride[i], m2)
      case 3: butterfly3(data, fstride[i] << shift, twiddles, m, fstride[i], m2)
      default: butterfly5(data, fstride[i] << shift, twiddles, m, fstride[i], m2)
      }
      m = m2
    }
  }

  /// The inverse MDCT of [input] (every [stride]th value) into [out], overlap-adding the
  /// windowed alias with what [out] already holds (RFC 6716 4.3.7). [shift] 0…3 picks the size
  /// 1920 >> shift; out receives N/2 + overlap/2 new values from out[overlap / 2].
  static func inverseMdct(_ input: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>, shift: Int, stride: Int) {
    let overlap = 120
    let n = 1920 >> shift
    let n2 = n >> 1, n4 = n >> 2
    OpusTables.celtMdctTwiddles.withUnsafeBufferPointer { trigBuffer in
    OpusTables.celtFftTwiddles.withUnsafeBufferPointer { twBuffer in
    bitReverse[shift].withUnsafeBufferPointer { revBuffer in
    OpusTables.celtWindow.withUnsafeBufferPointer { windowBuffer in
      let t = trigBuffer.baseAddress! + mdctOffsets[shift]
      let rev = revBuffer.baseAddress!
      let y = out + overlap / 2
      var x1 = input, x2 = input + stride * (n2 - 1)
      for i in 0..<n4 {
        let r = Int(rev[i])
        let yr = x2[0] * t[i] + x1[0] * t[n4 + i]
        let yi = x1[0] * t[i] - x2[0] * t[n4 + i]
        y[2 * r + 1] = yr
        y[2 * r] = yi
        x1 += 2 * stride
        x2 -= 2 * stride
      }
      fft(y, size: shift, twiddles: twBuffer.baseAddress!)
      var p0 = y, p1 = y + n2 - 2
      for i in 0..<((n4 + 1) >> 1) {
        var re = p0[1], im = p0[0]
        var t0 = t[i], t1 = t[n4 + i]
        var yr = re * t0 + im * t1
        var yi = re * t1 - im * t0
        re = p1[1]
        im = p1[0]
        p0[0] = yr
        p1[1] = yi
        t0 = t[n4 - i - 1]
        t1 = t[n2 - i - 1]
        yr = re * t0 + im * t1
        yi = re * t1 - im * t0
        p1[0] = yr
        p0[1] = yi
        p0 += 2
        p1 -= 2
      }
      let w = windowBuffer.baseAddress!
      var xp = out + overlap - 1, yp = out
      for i in 0..<(overlap / 2) {
        let a = xp.pointee, b = yp.pointee
        let w1 = w[i], w2 = w[overlap - 1 - i]
        yp.pointee = w2 * b - w1 * a
        xp.pointee = w1 * b + w2 * a
        yp += 1
        xp -= 1
      }
    }}}}
  }

  private static let combGains: [(Float, Float, Float)] = [
    (0.3066406250, 0.2170410156, 0.1296386719), (0.4638671875, 0.2680664062, 0), (0.7998046875, 0.1000976562, 0),
  ]

  /// The pitch post-filter from period/gain/tapset 0 to 1 over [count] samples, cross-faded over
  /// [overlap] samples with the squared window (RFC 6716 4.3.7.1). x and y may be the same buffer.
  static func combFilter(_ y: UnsafeMutablePointer<Float>, _ x: UnsafeMutablePointer<Float>, _ t0: Int, _ t1: Int, _ count: Int,
                         _ g0: Float, _ g1: Float, _ tapset0: Int, _ tapset1: Int, overlap: Int) {
    if g0 == 0 && g1 == 0 {
      if x != y { y.update(from: x, count: count) }
      return
    }
    let t0 = max(t0, 15), t1 = max(t1, 15)
    let a = combGains[tapset0], b = combGains[tapset1]
    let g00 = g0 * a.0, g01 = g0 * a.1, g02 = g0 * a.2
    let g10 = g1 * b.0, g11 = g1 * b.1, g12 = g1 * b.2
    var x1 = x[-t1 + 1], x2 = x[-t1], x3 = x[-t1 - 1], x4 = x[-t1 - 2]
    let fade = g0 == g1 && t0 == t1 && tapset0 == tapset1 ? 0 : overlap
    var i = 0
    OpusTables.celtWindow.withUnsafeBufferPointer { wb in
      let w = wb.baseAddress!
      while i < fade {
        let x0 = x[i - t1 + 2]
        let f = w[i] * w[i]
        var v = x[i] + (1 - f) * g00 * x[i - t0]
        v += (1 - f) * g01 * (x[i - t0 + 1] + x[i - t0 - 1])
        v += (1 - f) * g02 * (x[i - t0 + 2] + x[i - t0 - 2])
        v += f * g10 * x2
        v += f * g11 * (x1 + x3)
        v += f * g12 * (x0 + x4)
        y[i] = v
        x4 = x3; x3 = x2; x2 = x1; x1 = x0
        i += 1
      }
    }
    if g1 == 0 {
      if x != y { (y + fade).update(from: x + fade, count: count - fade) }
      return
    }
    x4 = x[i - t1 - 2]; x3 = x[i - t1 - 1]; x2 = x[i - t1]; x1 = x[i - t1 + 1]
    while i < count {
      let x0 = x[i - t1 + 2]
      y[i] = x[i] + g10 * x2 + g11 * (x1 + x3) + g12 * (x0 + x4)
      x4 = x3; x3 = x2; x2 = x1; x1 = x0
      i += 1
    }
  }
}
