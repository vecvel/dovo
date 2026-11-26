// OWNER: NAT-09
//
// The inverse MDCT the transform audio codecs share (docs/v1.2/player/NATIVE_ENGINE.md, step 5:
// Vorbis, WMA): N/2 coefficients to N time samples through Accelerate's DCT-IV, so the whole
// transform runs on vDSP's vectorised kernels. Each decoder owns one instance per block size
// (the work buffer makes an instance single-threaded).

import Accelerate
import Foundation

final class NativeMdct {
  /// Output samples of the full transform (N); it takes N / 2 coefficients.
  let size: Int
  private let half: Int
  private let setup: vDSP_DFT_Setup
  private let work: UnsafeMutablePointer<Float>

  /// A transform of [size] output samples (a power of two from 32 up).
  init?(size: Int) {
    guard size >= 32, size & (size - 1) == 0,
          let setup = vDSP_DCT_CreateSetup(nil, vDSP_Length(size / 2), .IV) else { return nil }
    self.size = size
    half = size / 2
    self.setup = setup
    work = UnsafeMutablePointer<Float>.allocate(capacity: size / 2)
  }

  deinit {
    vDSP_DFT_DestroySetup(setup)
    work.deallocate()
  }

  /// The full inverse transform:
  /// `y[n] = scale · Σₖ X[k] · cos(2π/N · (n + 1/2 + N/4) · (k + 1/2))` for n in 0..<N.
  ///
  /// With u = DCT-IV(X) of length M = N/2, the output unfolds as
  /// `y = [u[M/2..<M], −reverse(u), −u[0..<M/2]]`.
  func inverse(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, scale: Float = 1) {
    vDSP_DCT_Execute(setup, input, work)
    let m = half, q = half / 2
    var positive = scale, negative = -scale
    vDSP_vsmul(work + q, 1, &positive, output, 1, vDSP_Length(q))
    vDSP_vsmul(work + (m - 1), -1, &negative, output + q, 1, vDSP_Length(m))
    vDSP_vsmul(work, 1, &negative, output + (m + q), 1, vDSP_Length(q))
  }

  /// The middle half of [inverse] (samples N/4 ..< 3N/4, i.e. −reverse(u)), for codecs that window
  /// with the folded half and rebuild the rest by symmetry.
  func inverseHalf(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, scale: Float = 1) {
    vDSP_DCT_Execute(setup, input, work)
    var negative = -scale
    vDSP_vsmul(work + (half - 1), -1, &negative, output, 1, vDSP_Length(half))
  }

  /// The rising half of a sine window of 2 × [length] samples: `sin((i + 1/2) · π / (2 · length))`.
  static func sineWindow(_ length: Int) -> [Float] {
    (0..<length).map { Float(sin((Double($0) + 0.5) * Double.pi / Double(2 * length))) }
  }
}
