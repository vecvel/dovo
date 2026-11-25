// OWNER: NAT-09
//
// Speaker layouts of the phase-5 audio codecs (docs/v1.2/player/NATIVE_ENGINE.md): the Vorbis
// channel order (also Opus mapping family 1) and WAVE channel masks (WMA Pro, WMA Lossless), so
// each decoder hands iOS its channels with the right labels and iOS downmixes or spatialises them.
// Also the channel maps for what has no speaker labels of its own: streams beyond 7.1 without
// defined channel meanings (folded to 7.1) and ambisonics (rendered to a 7.1.4 bed).

import Accelerate
import Foundation

enum NativeSpeakerLayouts {
  /// The Vorbis I channel order (section 4.3.9) for 1–8 channels; nil above (no defined layout).
  static func vorbis(_ channels: Int) -> [NativeSpeaker]? {
    switch channels {
    case 1: return [.center]
    case 2: return [.left, .right]
    case 3: return [.left, .center, .right]
    case 4: return [.left, .right, .leftSurround, .rightSurround]
    case 5: return [.left, .center, .right, .leftSurround, .rightSurround]
    case 6: return [.left, .center, .right, .leftSurround, .rightSurround, .lfe]
    case 7: return [.left, .center, .right, .leftSurround, .rightSurround, .centerSurround, .lfe]
    case 8: return [.left, .center, .right, .leftSurround, .rightSurround, .rearSurroundLeft, .rearSurroundRight, .lfe]
    default: return nil
    }
  }

  /// The speakers of a WAVE channel mask in mask-bit order (the order WAVE streams store channels),
  /// or nil when the mask doesn't describe [channels] speakers we can label.
  static func wave(mask: UInt32, channels: Int) -> [NativeSpeaker]? {
    guard mask != 0, mask.nonzeroBitCount == channels else { return nil }
    let hasSide = mask & 0x600 != 0
    var out: [NativeSpeaker] = []
    for bit in 0..<18 where mask & (1 << UInt32(bit)) != 0 {
      switch bit {
      case 0: out.append(.left)
      case 1: out.append(.right)
      case 2: out.append(.center)
      case 3: out.append(.lfe)
      // Back speakers are the surrounds unless side speakers are there too.
      case 4: out.append(hasSide ? .rearSurroundLeft : .leftSurround)
      case 5: out.append(hasSide ? .rearSurroundRight : .rightSurround)
      case 6: out.append(.leftCenter)
      case 7: out.append(.rightCenter)
      case 8: out.append(.centerSurround)
      case 9: out.append(.leftSurround)
      case 10: out.append(.rightSurround)
      case 11: out.append(.topCenterSurround)
      case 12: out.append(.verticalHeightLeft)
      case 13: out.append(.verticalHeightCenter)
      case 14: out.append(.verticalHeightRight)
      default: return nil
      }
    }
    return out
  }

  /// The usual WAVE layout for a channel count (when a stream carries no mask).
  static func waveDefault(_ channels: Int) -> [NativeSpeaker]? {
    switch channels {
    case 1: return [.center]
    case 2: return [.left, .right]
    case 3: return [.left, .right, .center]
    case 4: return [.left, .right, .leftSurround, .rightSurround]
    case 5: return [.left, .right, .center, .leftSurround, .rightSurround]
    case 6: return [.left, .right, .center, .lfe, .leftSurround, .rightSurround]
    case 7: return [.left, .right, .center, .lfe, .centerSurround, .leftSurround, .rightSurround]
    case 8: return [.left, .right, .center, .lfe, .rearSurroundLeft, .rearSurroundRight, .leftSurround, .rightSurround]
    default: return nil
    }
  }
}

extension NativeSpeakerLayouts {
  /// 7.1.4 in the order of Apple's Atmos 7.1.4 layout (L R C LFE Ls Rs Lrs Rrs Ltf Rtf Ltr Rtr):
  /// the bed ambisonics are rendered to, which iOS spatialises for headphones (binaural) or folds
  /// down to the speakers at hand.
  static let atmos714: [NativeSpeaker] = [
    .left, .right, .center, .lfe, .leftSurround, .rightSurround, .rearSurroundLeft, .rearSurroundRight,
    .verticalHeightLeft, .verticalHeightRight, .leftTopRear, .rightTopRear,
  ]

  /// Each [atmos714] speaker's direction in degrees (azimuth anticlockwise from the front,
  /// elevation up; ITU-R BS.2051 positions), nil for the LFE.
  static let atmos714Directions: [(azimuth: Double, elevation: Double)?] = [
    (30, 0), (-30, 0), (0, 0), nil, (90, 0), (-90, 0), (150, 0), (-150, 0),
    (45, 45), (-45, 45), (135, 45), (-135, 45),
  ]

  /// The channels of a stream with more channels than the Vorbis order labels (Vorbis above 8, Opus
  /// mapping family 255): the formats leave their meaning to the application, so no speaker can be
  /// named for them. The first 8 keep the 7.1 meaning the Vorbis order gives them and play as 7.1;
  /// every further channel is spread evenly over front left and right (-3 dB each, constant power),
  /// so nothing coded is lost and the output stays a layout every device can take.
  static func foldBeyond71(_ channels: Int) -> NativeChannelMatrix? {
    guard channels > 8, let bed = vorbis(8),
          let left = bed.firstIndex(of: .left), let right = bed.firstIndex(of: .right) else { return nil }
    var m = [Float](repeating: 0, count: channels * 8)
    for c in 0..<8 { m[c * 8 + c] = 1 }
    let spread = Float(0.5.squareRoot())
    for c in 8..<channels {
      m[c * 8 + left] = spread
      m[c * 8 + right] = spread
    }
    return NativeChannelMatrix(inputs: channels, outputs: 8, coefficients: m)
  }
}

/// A linear map from [inputs] interleaved channels to [outputs] interleaved channels (a downmix,
/// an ambisonic render, a demixing matrix): one vDSP matrix product per block of frames.
struct NativeChannelMatrix {
  let inputs: Int
  let outputs: Int
  /// Row-major inputs × outputs: the gain from input channel i to output channel o is at
  /// i · outputs + o, so interleaved frames (frames × inputs) times it give interleaved output.
  private(set) var coefficients: [Float]

  init?(inputs: Int, outputs: Int, coefficients: [Float]) {
    guard inputs > 0, outputs > 0, coefficients.count == inputs * outputs else { return nil }
    self.inputs = inputs
    self.outputs = outputs
    self.coefficients = coefficients
  }

  /// This map applied after [first] (first's outputs feed this one's inputs).
  func after(_ first: NativeChannelMatrix) -> NativeChannelMatrix? {
    guard first.outputs == inputs else { return nil }
    var product = [Float](repeating: 0, count: first.inputs * outputs)
    first.coefficients.withUnsafeBufferPointer { a in
      coefficients.withUnsafeBufferPointer { b in
        vDSP_mmul(a.baseAddress!, 1, b.baseAddress!, 1, &product, 1, vDSP_Length(first.inputs), vDSP_Length(outputs),
                  vDSP_Length(inputs))
      }
    }
    return NativeChannelMatrix(inputs: first.inputs, outputs: outputs, coefficients: product)
  }

  /// Every coefficient times [gain].
  func scaled(_ gain: Float) -> NativeChannelMatrix {
    var copy = self
    var g = gain
    vDSP_vsmul(coefficients, 1, &g, &copy.coefficients, 1, vDSP_Length(coefficients.count))
    return copy
  }

  /// [frames] interleaved frames of [input] (inputs channels) mapped into [output] (outputs channels).
  func apply(_ input: UnsafePointer<Float>, frames: Int, into output: UnsafeMutablePointer<Float>) {
    guard frames > 0 else { return }
    coefficients.withUnsafeBufferPointer {
      vDSP_mmul(input, 1, $0.baseAddress!, 1, output, 1, vDSP_Length(frames), vDSP_Length(outputs), vDSP_Length(inputs))
    }
  }
}

/// Renders scene-based audio (ambisonics in ACN channel order with SN3D normalisation, as RFC 8486
/// and the AmbiX convention define it) to the 7.1.4 bed, so iOS plays it on any output and
/// spatialises it for headphones. The decoder samples the spherical harmonics at the eleven speaker
/// directions with max-rE order weights (an even energy spread and the sharpest phantom images an
/// irregular layout allows), up to the order those speakers resolve (2: higher orders' detail
/// would only alias), scaled so a source has unit energy on average over the sphere. Two channels
/// after the ambisonic ones (RFC 8486 non-diegetic stereo) go straight to front left and right.
enum NativeAmbisonics {
  /// The highest order the 7.1.4 directions resolve.
  static let renderOrder = 2

  /// The ambisonic order of [channels] ((order + 1)² channels, plus 2 for non-diegetic stereo), or
  /// nil when the count isn't one (orders 0 to 14, RFC 8486 section 3.1).
  static func order(channels: Int) -> (order: Int, stereo: Bool)? {
    for n in 0...14 {
      if (n + 1) * (n + 1) == channels { return (n, false) }
      if (n + 1) * (n + 1) + 2 == channels { return (n, true) }
    }
    return nil
  }

  /// The render from [channels] ambisonic (+ stereo) channels to [NativeSpeakerLayouts.atmos714].
  static func decoder(channels: Int) -> NativeChannelMatrix? {
    guard let (order, stereo) = order(channels: channels) else { return nil }
    let speakers = NativeSpeakerLayouts.atmos714Directions
    let outputs = speakers.count
    let used = min(order, renderOrder)
    let usedChannels = (used + 1) * (used + 1)
    let weights = maxReWeights(order: used)
    let loudspeakers = Double(speakers.compactMap { $0 }.count)
    let ambisonic = (order + 1) * (order + 1)
    var m = [Float](repeating: 0, count: channels * outputs)
    // Sampling decoder on SN3D input: gain = Σ (2n + 1) · w(n) · Y(direction) · signal / L.
    for (s, direction) in speakers.enumerated() {
      guard let direction else { continue }
      let y = harmonics(order: used, azimuth: direction.azimuth, elevation: direction.elevation)
      for n in 0...used {
        for k in (n * n)..<((n + 1) * (n + 1)) {
          m[k * outputs + s] = Float(Double(2 * n + 1) * weights[n] * y[k] / loudspeakers)
        }
      }
    }
    // Unit mean energy for a plane wave (SN3D: W = 1) over directions spread evenly on the sphere.
    var energy = 0.0
    let probes = 256
    for i in 0..<probes {
      let z = 1 - (Double(i) + 0.5) * 2 / Double(probes)
      let y = harmonics(order: used, azimuth: Double(i) * 137.50776405003785, elevation: asin(z) * 180 / .pi)
      for s in 0..<outputs {
        var g = 0.0
        for k in 0..<usedChannels { g += Double(m[k * outputs + s]) * y[k] }
        energy += g * g
      }
    }
    guard energy > 0 else { return nil }
    let scale = Float((Double(probes) / energy).squareRoot())
    for i in 0..<(usedChannels * outputs) { m[i] *= scale }
    if stereo {
      m[ambisonic * outputs + 0] = 1
      m[(ambisonic + 1) * outputs + 1] = 1
    }
    return NativeChannelMatrix(inputs: channels, outputs: outputs, coefficients: m)
  }

  /// The real SN3D spherical harmonics up to [order] at a direction (degrees), in ACN order
  /// (index n² + n + m), without the Condon-Shortley phase.
  static func harmonics(order: Int, azimuth: Double, elevation: Double) -> [Double] {
    let az = azimuth * .pi / 180
    let x = sin(elevation * .pi / 180)
    let root = max(0, 1 - x * x).squareRoot()
    var out = [Double](repeating: 0, count: (order + 1) * (order + 1))
    var pmm = 1.0 // P(m, m)(x) = (2m − 1)!! (1 − x²)^(m/2)
    for m in 0...order {
      if m > 0 { pmm *= Double(2 * m - 1) * root }
      // P(n, m)(x) for n = m … order by the three-term recurrence.
      var previous = 0.0, current = pmm
      for n in m...order {
        if n == m + 1 {
          previous = current
          current = x * Double(2 * m + 1) * pmm
        } else if n > m + 1 {
          let next = (Double(2 * n - 1) * x * current - Double(n + m - 1) * previous) / Double(n - m)
          previous = current
          current = next
        }
        // SN3D: √((2 − δm0) (n − m)! / (n + m)!).
        var ratio = 1.0
        if m > 0 { for f in (n - m + 1)...(n + m) { ratio /= Double(f) } }
        let value = (Double(m == 0 ? 1 : 2) * ratio).squareRoot() * current
        out[n * n + n + m] = value * cos(Double(m) * az)
        if m > 0 { out[n * n + n - m] = value * sin(Double(m) * az) }
      }
    }
    return out
  }

  /// The max-rE weight of each order up to [order] (3D): the Legendre polynomials at
  /// cos(137.9° / (order + 1.51)).
  static func maxReWeights(order: Int) -> [Double] {
    let x = cos(137.9 / (Double(order) + 1.51) * .pi / 180)
    var w = [Double](repeating: 1, count: order + 1)
    if order >= 1 { w[1] = x }
    if order >= 2 {
      for n in 2...order { w[n] = (Double(2 * n - 1) * x * w[n - 1] - Double(n - 1) * w[n - 2]) / Double(n) }
    }
    return w
  }
}
