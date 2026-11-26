// Dolby Vision profile 5 burn-in checks of the harness `selfcheck` (DolbyVisionBurn.swift): the RPU
// of the profile 5 test file reads as the reference prober reports it; a subtitle colour goes to
// I'P'T' and back to the same light; the reshaping is inverted to within one codeword, for
// polynomial and multivariate (MMR) curves; and a subtitle written into a picture changes exactly
// the samples it covers, with the codewords of its colour.

import CoreVideo
import Foundation

enum DolbyVisionChecks {
  private static var failures = 0

  private static func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok    " : "FAIL  ") + what)
    if !ok { failures += 1 }
  }

  static func run() -> Int {
    failures = 0
    let parsed = testFileRpu()
    conversion(parsed)
    compositing(parsed)
    return failures
  }

  /// IPT-PQ-c2 matrices as profile 5 streams carry them (the test file's values), identity reshaping.
  private static func identity(_ from: DolbyVisionRpu?) -> DolbyVisionRpu {
    var rpu = DolbyVisionRpu()
    rpu.baseBitDepth = 10
    rpu.curves = (0..<3).map { _ in DolbyVisionRpu.Curve(pivots: [0, 1], pieces: [.polynomial([0, 1])]) }
    let nonlinear: [Double] = [8192, 799, 1681, 8192, -933, 1091, 8192, 267, -5545].map { $0 / 8192 }
    let linear: [Double] = [17081, -349, -349, -349, 17081, -349, -349, -349, 17081].map { $0 / 16384 }
    let offset: [Double] = [0, 0.5, 0.5]
    rpu.nonlinear = from?.nonlinear ?? nonlinear
    rpu.nonlinearOffset = from?.nonlinearOffset ?? offset
    rpu.linear = from?.linear ?? linear
    return rpu
  }

  /// The first RPU of the profile 5 test file, against the reference prober's report of it.
  private static func testFileRpu() -> DolbyVisionRpu? {
    let path = NSHomeDirectory() + "/Desktop/vecvel/dovo-test-media/fate-suite/mov/dovi-p5.mp4"
    guard let reader = MediaReaders.open(URL(fileURLWithPath: path)),
          let track = reader.tracks.first(where: { $0.kind == .video }), let config = track.codecPrivate else {
      print("skip  dovi-p5.mp4 not on this Mac")
      return nil
    }
    check(NativeHlsVideo.isDolbyVision5(track), "dovi-p5.mp4 is Dolby Vision profile 5 HEVC")
    var rpu: DolbyVisionRpu?
    var reader2 = DolbyVisionRpuReader()
    while rpu == nil, let p = reader.nextPacket() {
      guard p.track == track.number else { continue }
      let units = DolbyVisionBurn.rpuUnits(p.data, lengthSize: VideoFrames.lengthSize(config, codec: .hevc))
      guard let unit = units.first else { continue }
      rpu = reader2.read(nal: [UInt8](unit))
    }
    guard let rpu else {
      check(false, "the first RPU of dovi-p5.mp4 reads")
      return nil
    }
    // As the reference prober reports it: 10-bit base layer, one polynomial piece per component
    // over 0…1023 (luma 0 + 0·x, chroma 0.5 + 0·x at 2^-23 precision), and the IPT-PQ-c2 matrices.
    let curvesOk = rpu.baseBitDepth == 10 && rpu.curves.count == 3 && rpu.curves.allSatisfy { $0.pivots == [0, 1] }
      && rpu.curves[0].pieces == [.polynomial([0, 0])] && rpu.curves[1].pieces == [.polynomial([0.5, 0])]
      && rpu.curves[2].pieces == [.polynomial([0.5, 0])]
    check(curvesOk, "dovi-p5.mp4: the reshaping curves read as the reference prober reports them")
    let expected = identity(nil)
    check(rpu.nonlinear == expected.nonlinear && rpu.nonlinearOffset == expected.nonlinearOffset && rpu.linear == expected.linear,
          "dovi-p5.mp4: the colour matrices and offsets read as the reference prober reports them")
    return rpu
  }

  private static func largest(_ d: SIMD3<Double>) -> Double { max(abs(d.x), max(abs(d.y), abs(d.z))) }

  /// Colour conversion and the inverse of the reshaping.
  private static func conversion(_ parsed: DolbyVisionRpu?) {
    let ipt = identity(parsed)
    // White at 203 cd/m²: I is PQ(203 cd/m²) (0.5806), P and T neutral.
    let white = ipt.signal(srgb: SIMD3(1, 1, 1))
    check(abs(white.x - DolbyVisionRpu.pq(0.0203)) < 0.003 && abs(white.y - 0.5) < 0.003 && abs(white.z - 0.5) < 0.003,
          String(format: "subtitle white maps to I'P'T' (%.4f, %.4f, %.4f) ≈ (PQ(203 cd/m²), 0.5, 0.5)", white.x, white.y, white.z))
    var roundTrip = true
    for c in [SIMD3(1.0, 1, 1), SIMD3(1.0, 1, 0), SIMD3(1.0, 0, 0), SIMD3(0.0, 0.5, 1), SIMD3(0.5, 0.5, 0.5), SIMD3(0.1, 0.8, 0.3)] {
      let linear709 = SIMD3(DolbyVisionRpu.srgbToLinear(c.x), DolbyVisionRpu.srgbToLinear(c.y), DolbyVisionRpu.srgbToLinear(c.z))
      guard let back = ipt.linearBt2020(fromSignal: ipt.signal(srgb: c)) else { roundTrip = false; continue }
      // Back in BT.709 terms: the luminance must agree (the primaries matrix is applied both ways).
      let y709 = 0.2126 * linear709.x + 0.7152 * linear709.y + 0.0722 * linear709.z
      let y2020 = (0.2627 * back.x + 0.6780 * back.y + 0.0593 * back.z) * 10000 / 203
      if abs(y709 - y2020) > 0.002 { roundTrip = false }
    }
    check(roundTrip, "sRGB → I'P'T' → BT.2020 light round-trips the luminance of six subtitle colours")

    // Reshaping: a two-piece polynomial luma and multivariate chroma, inverted to within a codeword.
    var shaped = ipt
    shaped.curves = [
      .init(pivots: [0, 0.4, 1], pieces: [.polynomial([0.02, 1.1, -0.2]), .polynomial([0.05, 0.9, 0.04])]),
      .init(pivots: [0, 1], pieces: [.mmr(constant: 0.08, terms: [[0.05, 0.8, 0.02, 0.03, -0.01, 0.02, 0.01],
                                                                  [0.01, 0.05, 0, 0, 0, 0, 0]])]),
      .init(pivots: [0, 1], pieces: [.mmr(constant: 0.06, terms: [[-0.03, 0.01, 0.85, 0.01, 0.02, -0.02, 0.01]])]),
    ]
    var inverted = true, worst = 0.0
    for c in [SIMD3(1.0, 1, 1), SIMD3(1.0, 1, 0), SIMD3(0.9, 0.1, 0.1), SIMD3(0.0, 0.5, 1), SIMD3(0.5, 0.5, 0.5), SIMD3(0.2, 0.9, 0.4)] {
      let target = shaped.signal(srgb: c)
      let codes = shaped.codewords(for: target)
      let error = largest(shaped.reshape(codes) - target)
      worst = max(worst, error)
      // One codeword moves the reshaped signal by at most about 1.2/1023 here.
      if error > 1.5 / 1023 { inverted = false }
    }
    check(inverted, String(format: "polynomial and MMR reshaping inverted to within a codeword (worst %.5f)", worst))
  }

  /// A subtitle written into a picture.
  private static func compositing(_ parsed: DolbyVisionRpu?) {
    let rpu = identity(parsed)
    let size = 64
    var picture: CVPixelBuffer?, subtitle: CVPixelBuffer?
    CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, nil, &picture)
    CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_32BGRA, nil, &subtitle)
    guard let picture, let subtitle else { return check(false, "test pictures are made") }
    CVPixelBufferLockBaseAddress(picture, [])
    for plane in 0..<2 {
      let base = CVPixelBufferGetBaseAddressOfPlane(picture, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(picture, plane)
      for y in 0..<CVPixelBufferGetHeightOfPlane(picture, plane) {
        let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
        for x in 0..<(stride / 2) { row[x] = UInt16(plane == 0 ? 300 : 512) << 6 }
      }
    }
    CVPixelBufferUnlockBaseAddress(picture, [])
    // An opaque white square over (16…31, 16…31), transparent elsewhere.
    CVPixelBufferLockBaseAddress(subtitle, [])
    let sb = CVPixelBufferGetBaseAddress(subtitle)!.assumingMemoryBound(to: UInt8.self), ss = CVPixelBufferGetBytesPerRow(subtitle)
    for y in 0..<size {
      for x in 0..<size {
        let p = sb + y * ss + x * 4
        let on: UInt8 = (16..<32).contains(x) && (16..<32).contains(y) ? 255 : 0
        p[0] = on; p[1] = on; p[2] = on; p[3] = on
      }
    }
    CVPixelBufferUnlockBaseAddress(subtitle, [])
    DolbyVisionBurn.compose(subtitle, into: picture, rpu: rpu)
    let expected = (rpu.codewords(for: rpu.signal(srgb: SIMD3(1, 1, 1))) * 1023).rounded(.toNearestOrEven)
    CVPixelBufferLockBaseAddress(picture, .readOnly)
    let luma = CVPixelBufferGetBaseAddressOfPlane(picture, 0)!, ls = CVPixelBufferGetBytesPerRowOfPlane(picture, 0)
    let chroma = CVPixelBufferGetBaseAddressOfPlane(picture, 1)!, cs = CVPixelBufferGetBytesPerRowOfPlane(picture, 1)
    var inside = true, outside = true
    for y in 0..<size {
      let row = (luma + y * ls).assumingMemoryBound(to: UInt16.self)
      for x in 0..<size {
        let v = Int(row[x] >> 6)
        if (16..<32).contains(x) && (16..<32).contains(y) {
          if v != Int(expected.x) { inside = false }
        } else if v != 300 {
          outside = false
        }
      }
    }
    for y in 0..<(size / 2) {
      let row = (chroma + y * cs).assumingMemoryBound(to: UInt16.self)
      for x in 0..<(size / 2) {
        let u = Int(row[x * 2] >> 6), v = Int(row[x * 2 + 1] >> 6)
        if (8..<16).contains(x) && (8..<16).contains(y) {
          if u != Int(expected.y) || v != Int(expected.z) { inside = false }
        } else if u != 512 || v != 512 {
          outside = false
        }
      }
    }
    CVPixelBufferUnlockBaseAddress(picture, .readOnly)
    check(inside, "the subtitle's samples take the codewords of its colour (I \(Int(expected.x)), P \(Int(expected.y)), T \(Int(expected.z)))")
    check(outside, "samples the subtitle doesn't cover keep their codewords")
  }
}
