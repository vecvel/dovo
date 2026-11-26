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
  }]
}
