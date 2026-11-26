// Kernel checks of the MPEG-1/2 motion compensation kernel, through Mpeg2Motion.block with the
// kernels on and off.

func simdMpeg2Checks() -> [SimdCheck] {
  [SimdCheck(name: "mpeg2.mc") {
    var rng = SimdRandom(41)
    let width = 96, height = 64
    let ref = UnsafeMutablePointer<UInt8>.allocate(capacity: width * height)
    let a = UnsafeMutablePointer<UInt8>.allocate(capacity: 32 * 32), b = UnsafeMutablePointer<UInt8>.allocate(capacity: 32 * 32)
    defer { ref.deallocate(); a.deallocate(); b.deallocate() }
    for iteration in 0..<100_000 {
      if iteration % 256 == 0 { for i in 0..<(width * height) { ref[i] = UInt8(rng.edgy(0, 255)) } }
      for i in 0..<(32 * 32) { a[i] = UInt8(rng.edgy(0, 255)); b[i] = a[i] }
      let w = [4, 8, 16, 16, 7][rng.int(0, 4)], h = [4, 8, 16, 2][rng.int(0, 3)]
      let x = rng.int(0, width - 17), y = rng.int(0, height - 17)
      // Mostly inside the reference; sometimes outside (the clamped slow path, kernel not used).
      let mvx = rng.int(-6, 6), mvy = rng.int(-6, 6)
      let average = rng.bool()
      NativeSimd.enabled = true
      Mpeg2Motion.block(ref, width, width, height, x, y, mvx, mvy, a, 32, w, h, average)
      NativeSimd.enabled = false
      Mpeg2Motion.block(ref, width, width, height, x, y, mvx, mvy, b, 32, w, h, average)
      NativeSimd.enabled = true
      if !SimdHarness.same("mpeg2.mc", a, b, 32 * 32, "w \(w) h \(h) mv \(mvx),\(mvy) avg \(average)") { return false }
    }
    for (hx, hy) in [(0, 0), (1, 0), (1, 1)] {
      for average in [false, true] {
        SimdHarness.bench("mpeg2 mc 16x16 h\(hx)\(hy)\(average ? " avg" : "")", iterations: 400_000,
                          reference: {
                            NativeSimd.enabled = false
                            Mpeg2Motion.block(ref, width, width, height, 20, 20, hx, hy, a, 32, 16, 16, average)
                          },
                          kernel: {
                            NativeSimd.enabled = true
                            Mpeg2Motion.block(ref, width, width, height, 20, 20, hx, hy, a, 32, 16, 16, average)
                          })
      }
    }
    return true
  },
  SimdCheck(name: "m4v.qpel") {
    var rng = SimdRandom(43)
    let stride = 64
    let ref = UnsafeMutablePointer<UInt8>.allocate(capacity: stride * 48)
    let a = UnsafeMutablePointer<UInt8>.allocate(capacity: 24 * 24), b = UnsafeMutablePointer<UInt8>.allocate(capacity: 24 * 24)
    let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 24 * 48)
    defer { ref.deallocate(); a.deallocate(); b.deallocate(); scratch.deallocate() }
    for iteration in 0..<100_000 {
      if iteration % 64 == 0 { for i in 0..<(stride * 48) { ref[i] = UInt8(rng.edgy(0, 255)) } }
      for i in 0..<(24 * 24) { a[i] = UInt8(rng.edgy(0, 255)); b[i] = a[i] }
      let width = rng.bool() ? 16 : 8
      let height = [width, width, width / 2][rng.int(0, 2)]
      var qx = rng.int(0, 3)
      let qy = rng.int(0, 3)
      if qx == 0 && qy == 0 { qx = 1 + rng.int(0, 2) }
      let rounding = rng.int(0, 1), average = rng.bool()
      let s = UnsafePointer(ref + rng.int(0, 20) * stride + rng.int(0, 40))
      NativeSimd.enabled = true
      M4vMotion.quarterPel(s, stride, a, 24, width: width, height: height, qx: qx, qy: qy, rounding: rounding,
                           average: average, scratch: scratch)
      NativeSimd.enabled = false
      M4vMotion.quarterPel(s, stride, b, 24, width: width, height: height, qx: qx, qy: qy, rounding: rounding,
                           average: average, scratch: scratch)
      NativeSimd.enabled = true
      if !SimdHarness.same("m4v.qpel", a, b, 24 * 24, "\(width)x\(height) q \(qx),\(qy) r \(rounding) avg \(average)") {
        return false
      }
    }
    for iteration in 0..<50_000 {
      for i in 0..<(24 * 24) { a[i] = UInt8(rng.edgy(0, 255)); b[i] = a[i] }
      let shift = rng.int(1, 4), s = 1 << shift
      let fx = rng.int(0, s - 1), fy = rng.int(0, s - 1), rounding = rng.int(0, 1)
      let w = [8, 16, 4][rng.int(0, 2)], h = rng.int(1, 16)
      let src = UnsafePointer(ref + rng.int(0, 20) * stride + rng.int(0, 40))
      NativeSimd.enabled = true
      M4vMotion.bilinear(src, stride, a, 24, w: w, h: h, fx: fx, fy: fy, shift: shift, rounding: rounding)
      NativeSimd.enabled = false
      M4vMotion.bilinear(src, stride, b, 24, w: w, h: h, fx: fx, fy: fy, shift: shift, rounding: rounding)
      NativeSimd.enabled = true
      if !SimdHarness.same("m4v.bilinear", a, b, 24 * 24, "iteration \(iteration) shift \(shift)") { return false }
    }
    let base = UnsafePointer(ref + 10 * stride + 10)
    for (qx, qy) in [(2, 0), (1, 3), (2, 2)] {
      SimdHarness.bench("m4v qpel 16x16 q\(qx)\(qy)", iterations: 200_000,
                        reference: {
                          NativeSimd.enabled = false
                          M4vMotion.quarterPel(base, stride, a, 24, width: 16, height: 16, qx: qx, qy: qy, rounding: 0,
                                               average: false, scratch: scratch)
                        },
                        kernel: {
                          NativeSimd.enabled = true
                          M4vMotion.quarterPel(base, stride, a, 24, width: 16, height: 16, qx: qx, qy: qy, rounding: 0,
                                               average: false, scratch: scratch)
                        })
    }
    SimdHarness.bench("m4v gmc bilinear 16x16", iterations: 400_000,
                      reference: {
                        NativeSimd.enabled = false
                        M4vMotion.bilinear(base, stride, a, 24, w: 16, h: 16, fx: 5, fy: 11, shift: 4, rounding: 0)
                      },
                      kernel: {
                        NativeSimd.enabled = true
                        M4vMotion.bilinear(base, stride, a, 24, w: 16, h: 16, fx: 5, fy: 11, shift: 4, rounding: 0)
                      })
    NativeSimd.enabled = true
    return true
  }]
}
