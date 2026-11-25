// Kernel checks of the VP9 kernels: each runs the decoder's own entry point twice on the same
// input, once with NativeSimd.enabled (the C kernel) and once without (the Swift reference),
// and requires identical samples.

import Foundation

/// Runs `body` with the kernels on, then off; restores the switch.
private func both(_ body: () -> Void, _ reference: () -> Void) {
  let saved = NativeSimd.enabled
  NativeSimd.enabled = true
  body()
  NativeSimd.enabled = false
  reference()
  NativeSimd.enabled = saved
}

/// A sample buffer with a margin on every side, filled from `fill`.
private final class SampleBox<P: VpxSample> {
  let stride: Int, rows: Int, margin: Int
  let storage: UnsafeMutablePointer<P>
  init(width: Int, height: Int, margin: Int) {
    self.margin = margin
    stride = width + 2 * margin
    rows = height + 2 * margin
    storage = .allocate(capacity: stride * rows)
    storage.initialize(repeating: 0, count: stride * rows)
  }
  deinit { storage.deallocate() }
  var count: Int { stride * rows }
  var origin: UnsafeMutablePointer<P> { storage + margin * stride + margin }
  func copy(from other: SampleBox<P>) { storage.update(from: other.storage, count: count) }
}

private func randomFill<P: VpxSample>(_ box: SampleBox<P>, _ rng: inout SimdRandom, maxValue: Int) {
  for i in 0..<box.count { box.storage[i] = P(truncatingIfNeeded: rng.edgy(0, maxValue)) }
}

/// Smooth areas with small noise and occasional steps, so every loop filter branch is taken.
private func smoothFill<P: VpxSample>(_ box: SampleBox<P>, _ rng: inout SimdRandom, maxValue: Int) {
  var base = rng.int(0, maxValue)
  let noise = max(1, maxValue >> 7)
  for i in 0..<box.count {
    if rng.int(0, 40) == 0 { base = rng.edgy(0, maxValue) }
    let v = base + rng.int(-noise, noise) * (rng.int(0, 3) == 0 ? 2 : 0)
    box.storage[i] = P(truncatingIfNeeded: min(max(v, 0), maxValue))
  }
}

private func itxCheck() -> Bool {
  var rng = SimdRandom(9)
  let coef = UnsafeMutablePointer<Int32>.allocate(capacity: 1024)
  let temp = UnsafeMutableRawPointer.allocate(byteCount: 1024 * 8, alignment: 16)
  defer { coef.deallocate(); temp.deallocate() }
  let a = SampleBox<UInt8>(width: 32, height: 32, margin: 0), b = SampleBox<UInt8>(width: 32, height: 32, margin: 0)
  for iteration in 0..<40_000 {
    let txSize = iteration % 4, n = 4 << txSize
    let txType = rng.int(0, 3)
    let maxRow = rng.int(0, n - 1)
    // Realistic levels, the conformance range, then the whole 32-bit range (wrapping must match).
    let range = [64, 1 << 10, 1 << 15, Int(Int32.max)][rng.int(0, 3)]
    let density = rng.int(1, 8)
    // Rows past maxRow (the last row with a coefficient) are zero, as the parser leaves them.
    for i in 0..<(n * n) {
      let row = i % n
      coef[i] = row <= maxRow && rng.int(0, density) == 0 ? Int32(truncatingIfNeeded: rng.edgy(-range, range)) : 0
    }
    let lossless = txSize == 0 && rng.int(0, 5) == 0
    let eob = rng.int(0, 4) == 0 ? 1 : 2
    if eob == 1 { for i in 1..<(n * n) { coef[i] = 0 } }
    randomFill(a, &rng, maxValue: 255)
    b.copy(from: a)
    both({
      Vp9InverseTransform.add(coef, txSize: txSize, txType: txType, eob: eob, maxRow: maxRow, lossless: lossless,
                              bitDepth: 8, dst: a.origin, stride: a.stride, temp: temp)
    }, {
      Vp9InverseTransform.add(coef, txSize: txSize, txType: txType, eob: eob, maxRow: maxRow, lossless: lossless,
                              bitDepth: 8, dst: b.origin, stride: b.stride, temp: temp)
    })
    if !SimdHarness.same("vp9 itx", a.storage, b.storage, a.count,
                         "tx \(n) type \(txType) maxRow \(maxRow) eob \(eob) lossless \(lossless) range \(range)") {
      return false
    }
  }
  // 10/12-bit: the full transforms (64-bit lanes), lossless and DC.
  let c = SampleBox<UInt16>(width: 32, height: 32, margin: 0), d = SampleBox<UInt16>(width: 32, height: 32, margin: 0)
  for iteration in 0..<40_000 {
    let bitDepth = iteration & 1 == 0 ? 10 : 12
    let txSize = (iteration >> 1) % 4, n = 4 << txSize
    let txType = rng.int(0, 3), maxRow = rng.int(0, n - 1)
    let lossless = txSize == 0 && rng.int(0, 5) == 0
    let eob = rng.int(0, 4) == 0 ? 1 : 2
    let range = [64, 1 << 12, 1 << 19, Int(Int32.max)][rng.int(0, 3)]
    let density = rng.int(1, 8)
    for i in 0..<(n * n) {
      let row = i % n
      coef[i] = (lossless || row <= maxRow) && rng.int(0, density) == 0 ? Int32(truncatingIfNeeded: rng.edgy(-range, range)) : 0
    }
    if eob == 1 { for i in 1..<(n * n) { coef[i] = 0 } }
    randomFill(c, &rng, maxValue: (1 << bitDepth) - 1)
    d.copy(from: c)
    both({
      Vp9InverseTransform.add(coef, txSize: txSize, txType: txType, eob: eob, maxRow: maxRow, lossless: lossless,
                              bitDepth: bitDepth, dst: c.origin, stride: c.stride, temp: temp)
    }, {
      Vp9InverseTransform.add(coef, txSize: txSize, txType: txType, eob: eob, maxRow: maxRow, lossless: lossless,
                              bitDepth: bitDepth, dst: d.origin, stride: d.stride, temp: temp)
    })
    if !SimdHarness.same("vp9 itx high", c.storage, d.storage, c.count,
                         "bd \(bitDepth) tx \(n) type \(txType) maxRow \(maxRow) eob \(eob) lossless \(lossless)") {
      return false
    }
  }
  for txSize in [1, 3] {
    let n = 4 << txSize
    for i in 0..<(n * n) { coef[i] = Int32(rng.int(-1200, 1200)) }
    SimdHarness.bench("vp9 itx \(n)x\(n) dct 10-bit", iterations: 5_000,
                      reference: {
                        NativeSimd.enabled = false
                        Vp9InverseTransform.add(coef, txSize: txSize, txType: 0, eob: 2, maxRow: n - 1, lossless: false,
                                                bitDepth: 10, dst: c.origin, stride: c.stride, temp: temp)
                      },
                      kernel: {
                        NativeSimd.enabled = true
                        Vp9InverseTransform.add(coef, txSize: txSize, txType: 0, eob: 2, maxRow: n - 1, lossless: false,
                                                bitDepth: 10, dst: c.origin, stride: c.stride, temp: temp)
                      })
  }
  // Speed: dense 8x8 and 32x32 blocks, realistic levels.
  for txSize in 0..<4 {
    let n = 4 << txSize
    for i in 0..<(n * n) { coef[i] = Int32(rng.int(-300, 300)) }
    for type in (txSize == 3 ? [0] : [0, 3]) {
      SimdHarness.bench("vp9 itx \(n)x\(n) \(type == 0 ? "dct" : "adst")", iterations: 20_000,
                        reference: {
                          NativeSimd.enabled = false
                          Vp9InverseTransform.add(coef, txSize: txSize, txType: type, eob: 2, maxRow: n - 1,
                                                  lossless: false, bitDepth: 8, dst: a.origin, stride: a.stride, temp: temp)
                        },
                        kernel: {
                          NativeSimd.enabled = true
                          Vp9InverseTransform.add(coef, txSize: txSize, txType: type, eob: 2, maxRow: n - 1,
                                                  lossless: false, bitDepth: 8, dst: a.origin, stride: a.stride, temp: temp)
                        })
    }
  }
  SimdHarness.bench("vp9 iwht 4x4", iterations: 200_000,
                    reference: {
                      NativeSimd.enabled = false
                      Vp9InverseTransform.add(coef, txSize: 0, txType: 0, eob: 2, maxRow: 3, lossless: true,
                                              bitDepth: 8, dst: a.origin, stride: a.stride, temp: temp)
                    },
                    kernel: {
                      NativeSimd.enabled = true
                      Vp9InverseTransform.add(coef, txSize: 0, txType: 0, eob: 2, maxRow: 3, lossless: true,
                                              bitDepth: 8, dst: a.origin, stride: a.stride, temp: temp)
                    })
  SimdHarness.bench("vp9 dc-only 16x16", iterations: 200_000,
                    reference: {
                      NativeSimd.enabled = false
                      Vp9InverseTransform.add(coef, txSize: 2, txType: 0, eob: 1, maxRow: 0, lossless: false,
                                              bitDepth: 8, dst: a.origin, stride: a.stride, temp: temp)
                    },
                    kernel: {
                      NativeSimd.enabled = true
                      Vp9InverseTransform.add(coef, txSize: 2, txType: 0, eob: 1, maxRow: 0, lossless: false,
                                              bitDepth: 8, dst: a.origin, stride: a.stride, temp: temp)
                    })
  return true
}

@_specialize(where P == UInt8)
@_specialize(where P == UInt16)
private func loopFilterCheck<P: VpxSample>(_: P.Type, bitDepths: [Int]) -> Bool {
  var rng = SimdRandom(17)
  let a = SampleBox<P>(width: 32, height: 32, margin: 16), b = SampleBox<P>(width: 32, height: 32, margin: 16)
  for iteration in 0..<60_000 {
    let bitDepth = bitDepths[iteration % bitDepths.count]
    let maxValue = (1 << bitDepth) - 1
    smoothFill(a, &rng, maxValue: maxValue)
    b.copy(from: a)
    let lvl = rng.int(1, 63), sharp = rng.int(0, 7)
    let shift = sharp > 4 ? 2 : (sharp > 0 ? 1 : 0)
    let limit = sharp > 0 ? min(max(lvl >> shift, 1), 9 - sharp) : max(1, lvl >> shift)
    let blimit = 2 * (lvl + 2) + limit, thresh = lvl >> 4
    let size = rng.int(0, 2)
    let vertical = rng.bool()
    let x = rng.int(0, 28), y = rng.int(0, 28)
    let across = vertical ? 1 : a.stride, along = vertical ? a.stride : 1
    both({
      Vp9EdgeFilter.run(a.origin + y * a.stride + x, across: across, along: along, size: size, limit: Int32(limit),
                        blimit: Int32(blimit), thresh: Int32(thresh), bitDepth: bitDepth)
    }, {
      Vp9EdgeFilter.run(b.origin + y * b.stride + x, across: across, along: along, size: size, limit: Int32(limit),
                        blimit: Int32(blimit), thresh: Int32(thresh), bitDepth: bitDepth)
    })
    if !SimdHarness.same("vp9 loop filter \(P.self)", a.storage, b.storage, a.count,
                         "bd \(bitDepth) size \(size) vertical \(vertical) lvl \(lvl) sharp \(sharp)") {
      return false
    }
  }
  // Speed: a flat area (the wide filters run) and a textured one (the narrow filter), both directions.
  for size in [0, 2] {
    for vertical in [true, false] {
      let bitDepth = bitDepths[0]
      smoothFill(a, &rng, maxValue: (1 << bitDepth) - 1)
      let across = vertical ? 1 : a.stride, along = vertical ? a.stride : 1
      let q0 = a.origin + 8 * a.stride + 8
      SimdHarness.bench("vp9 lf \(P.self == UInt8.self ? "8" : "10")-bit \(4 << (size == 2 ? 2 : 0))-wide \(vertical ? "vert" : "horz")",
                        iterations: 400_000,
                        reference: {
                          NativeSimd.enabled = false
                          Vp9EdgeFilter.run(q0, across: across, along: along, size: size, limit: 40, blimit: 200,
                                            thresh: 3, bitDepth: bitDepth)
                        },
                        kernel: {
                          NativeSimd.enabled = true
                          Vp9EdgeFilter.run(q0, across: across, along: along, size: size, limit: 40, blimit: 200,
                                            thresh: 3, bitDepth: bitDepth)
                        })
    }
  }
  return true
}

private let vp9Taps = Vp9Tables.subpelFilters.permanentCopy()

@_specialize(where P == UInt8)
@_specialize(where P == UInt16)
private func motionCheck<P: VpxSample>(_: P.Type, bitDepths: [Int]) -> Bool {
  var rng = SimdRandom(29)
  let src = SampleBox<P>(width: 80, height: 80, margin: 8)
  let a = SampleBox<P>(width: 64, height: 72, margin: 0), b = SampleBox<P>(width: 64, height: 72, margin: 0)
  let widths = [4, 8, 16, 32, 64]
  for iteration in 0..<30_000 {
    let bitDepth = bitDepths[iteration % bitDepths.count]
    let maxValue = (1 << bitDepth) - 1
    randomFill(src, &rng, maxValue: maxValue)
    randomFill(a, &rng, maxValue: maxValue)
    b.copy(from: a)
    let w = widths[rng.int(0, 4)], h = rng.int(1, 64)
    let k = vp9Taps + rng.int(0, 3) * 128 + rng.int(0, 15) * 8
    let vertical = rng.bool()
    let tap = vertical ? src.stride : 1
    let s = UnsafePointer(src.origin + rng.int(0, 8) * src.stride + rng.int(0, 8))
    both({
      Vp9InterFilter.filter(s, tap, src.stride, a.origin, a.stride, w, h, k, Int32(maxValue))
    }, {
      Vp9InterFilter.filter(s, tap, src.stride, b.origin, b.stride, w, h, k, Int32(maxValue))
    })
    if !SimdHarness.same("vp9 mc \(P.self)", a.storage, b.storage, a.count, "w \(w) h \(h) vertical \(vertical)") {
      return false
    }
    // Compound average.
    both({
      Vp9InterFilter.average(a.origin, a.origin + a.stride, a.origin + 2 * a.stride, count: w)
    }, {
      Vp9InterFilter.average(b.origin, b.origin + b.stride, b.origin + 2 * b.stride, count: w)
    })
    if !SimdHarness.same("vp9 avg \(P.self)", a.storage, b.storage, a.count, "w \(w)") { return false }
  }
  // Scaled prediction through the decoder's entry point.
  let ref = SampleBox<P>(width: 128, height: 128, margin: 160)
  let temp = UnsafeMutablePointer<P>.allocate(capacity: 64 * 336), row = UnsafeMutablePointer<P>.allocate(capacity: 504)
  defer { temp.deallocate(); row.deallocate() }
  for iteration in 0..<6_000 {
    let bitDepth = bitDepths[iteration % bitDepths.count]
    let maxValue = (1 << bitDepth) - 1
    if iteration % 64 == 0 { randomFill(ref, &rng, maxValue: maxValue) }
    let plane = VpxPlane<P>(origin: ref.origin, stride: ref.stride, width: 128, height: 128, border: 160)
    let w = widths[rng.int(0, 4)], h = [4, 8, 16, 32, 64][rng.int(0, 4)]
    let stepX = rng.int(8, 32), stepY = rng.int(8, 32)
    let startX = rng.int(-40 * 16, 100 * 16), startY = rng.int(-40 * 16, 100 * 16)
    let kind = rng.int(0, 3)
    both({
      Vp9InterFilter.scaled(ref: plane, lastX: 127, lastY: 127, startX: startX, startY: startY, stepX: stepX,
                            stepY: stepY, w: w, h: h, filter: kind, dst: a.origin, dstStride: a.stride,
                            maxValue: Int32(maxValue), temp: temp, row: row)
    }, {
      Vp9InterFilter.scaled(ref: plane, lastX: 127, lastY: 127, startX: startX, startY: startY, stepX: stepX,
                            stepY: stepY, w: w, h: h, filter: kind, dst: b.origin, dstStride: b.stride,
                            maxValue: Int32(maxValue), temp: temp, row: row)
    })
    if !SimdHarness.same("vp9 scaled mc \(P.self)", a.storage, b.storage, a.count, "w \(w) h \(h) step \(stepX)x\(stepY)") {
      return false
    }
  }
  // Speed: the 2D filter as the decoder runs it (rows into a 64-wide temp, then columns).
  let bits = P.self == UInt8.self ? "8" : "10"
  for w in [8, 64] {
    let k1 = vp9Taps + 5 * 8, k2 = vp9Taps + 128 + 11 * 8
    let maxValue = Int32((1 << bitDepths[0]) - 1)
    let s = UnsafePointer(src.origin)
    SimdHarness.bench("vp9 mc 8-tap 2D \(w)x\(w) \(bits)-bit", iterations: w == 8 ? 200_000 : 5_000,
                      reference: {
                        NativeSimd.enabled = false
                        Vp9InterFilter.filter(s, 1, src.stride, temp, 64, w, w + 7, k1, maxValue)
                        Vp9InterFilter.filter(UnsafePointer(temp), 64, 64, a.origin, a.stride, w, w, k2, maxValue)
                      },
                      kernel: {
                        NativeSimd.enabled = true
                        Vp9InterFilter.filter(s, 1, src.stride, temp, 64, w, w + 7, k1, maxValue)
                        Vp9InterFilter.filter(UnsafePointer(temp), 64, 64, a.origin, a.stride, w, w, k2, maxValue)
                      })
  }
  let plane = VpxPlane<P>(origin: ref.origin, stride: ref.stride, width: 128, height: 128, border: 160)
  SimdHarness.bench("vp9 mc scaled 32x32 \(bits)-bit", iterations: 5_000,
                    reference: {
                      NativeSimd.enabled = false
                      Vp9InterFilter.scaled(ref: plane, lastX: 127, lastY: 127, startX: 300, startY: 300, stepX: 24,
                                            stepY: 24, w: 32, h: 32, filter: 0, dst: a.origin, dstStride: a.stride,
                                            maxValue: Int32((1 << bitDepths[0]) - 1), temp: temp, row: row)
                    },
                    kernel: {
                      NativeSimd.enabled = true
                      Vp9InterFilter.scaled(ref: plane, lastX: 127, lastY: 127, startX: 300, startY: 300, stepX: 24,
                                            stepY: 24, w: 32, h: 32, filter: 0, dst: a.origin, dstStride: a.stride,
                                            maxValue: Int32((1 << bitDepths[0]) - 1), temp: temp, row: row)
                    })
  SimdHarness.bench("vp9 compound avg 64 \(bits)-bit", iterations: 400_000,
                    reference: {
                      NativeSimd.enabled = false
                      Vp9InterFilter.average(a.origin, b.origin, a.origin + a.stride, count: 64)
                    },
                    kernel: {
                      NativeSimd.enabled = true
                      Vp9InterFilter.average(a.origin, b.origin, a.origin + a.stride, count: 64)
                    })
  return true
}

func simdVp9Checks() -> [SimdCheck] {
  [
    SimdCheck(name: "vp9-itx", run: itxCheck),
    SimdCheck(name: "vp9-lf-8", run: { loopFilterCheck(UInt8.self, bitDepths: [8]) }),
    SimdCheck(name: "vp9-lf-high", run: { loopFilterCheck(UInt16.self, bitDepths: [10, 12]) }),
    SimdCheck(name: "vp9-mc-8", run: { motionCheck(UInt8.self, bitDepths: [8]) }),
    SimdCheck(name: "vp9-mc-high", run: { motionCheck(UInt16.self, bitDepths: [10, 12]) }),
  ]
}
