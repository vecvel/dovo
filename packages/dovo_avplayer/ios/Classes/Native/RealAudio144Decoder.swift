// OWNER: NAT-04
//
// Dovo's own RealAudio 1.0 (14.4) decoder (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia): a
// 20-byte frame makes 160 samples at 8 kHz as four 40-sample blocks of code-excited linear
// prediction.
//
// - Per frame: ten reflection coefficients from their codebooks, turned into a tenth-order
//   predictor, and a frame energy.
// - Per block: the predictor interpolated between the last frame's and this one's (falling back
//   to either when the blend is unstable) with its gain from the residual energy; the excitation
//   is a pitch-like repetition of earlier excitation plus two fixed codebook vectors, each with
//   its gain; the synthesis filter runs in 16-bit integer arithmetic.
//
// The arithmetic reproduces the format's integer rules exactly.

import CoreMedia
import Foundation

final class RealAudio144Decoder: NativePcmDecoder {
  let sampleRate: Double = 8000
  let channels = 1
  let outputFormat: CMAudioFormatDescription

  private static let frameBytes = 20, blocks = 4, blockSize = 40, history = 146, order = 10
  private static let fieldBits = [6, 5, 5, 4, 4, 3, 3, 3, 3, 2]

  private var oldEnergy: Int32 = 0
  /// This frame's and the last frame's predictor (12-bit fixed point).
  private var coefficients: [[Int32]] = [[Int32](repeating: 0, count: 10), [Int32](repeating: 0, count: 10)]
  private var reflectionRms: [Int32] = [0, 0]
  /// The excitation history the adaptive part repeats from.
  private var excitation = [Int16](repeating: 0, count: 146)
  /// The synthesis output with the last ten samples of the previous block in front.
  private var synthesis = [Int16](repeating: 0, count: 50)

  init?(header: RealAudioHeader) {
    guard let format = NativePcm.format(rate: 8000, speakers: [.center]) else { return nil }
    outputFormat = format
  }

  func reset() {
    oldEnergy = 0
    coefficients = [[Int32](repeating: 0, count: 10), [Int32](repeating: 0, count: 10)]
    reflectionRms = [0, 0]
    excitation = [Int16](repeating: 0, count: 146)
    synthesis = [Int16](repeating: 0, count: 50)
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let bytes = [UInt8](packet)
    let frames = bytes.count / Self.frameBytes
    guard frames > 0 else { return nil }
    var out = [Float](repeating: 0, count: frames * 160)
    for f in 0..<frames {
      decodeFrame(Array(bytes[(f * 20)..<(f * 20 + 20)]), into: &out, at: f * 160)
    }
    return out.withUnsafeBufferPointer { NativePcm.sample($0, frames: out.count, format: outputFormat, ptsNs: ptsNs) }
  }

  // MARK: - Frames

  private func decodeFrame(_ frame: [UInt8], into out: inout [Float], at base: Int) {
    var r = NativeBits(frame)
    var reflection = [Int32](repeating: 0, count: 10)
    for i in 0..<10 {
      let book = RealSpeechTables.r144Reflection[i]
      reflection[i] = Int32(book[min(book.count - 1, Int(r.read(Self.fieldBits[i])))])
    }
    coefficients[0] = Self.predictor(from: reflection)
    reflectionRms[0] = Self.rms(reflection)
    let energy = Int32(RealSpeechTables.r144Energy[Int(r.read(5))])
    var blockCoefficients = [[Int16]](repeating: [Int16](repeating: 0, count: 10), count: 4)
    var gains = [Int32](repeating: 0, count: 4)
    gains[0] = interpolate(&blockCoefficients[0], weight: 1, fallbackToOld: true, energy: oldEnergy)
    gains[1] = interpolate(&blockCoefficients[1], weight: 2, fallbackToOld: energy <= oldEnergy,
                           energy: Self.scaledRoot(UInt32(bitPattern: energy &* oldEnergy)) >> 12)
    gains[2] = interpolate(&blockCoefficients[2], weight: 3, fallbackToOld: false, energy: energy)
    gains[3] = Self.rescale(reflectionRms[0], energy)
    blockCoefficients[3] = coefficients[0].map { Int16(truncatingIfNeeded: $0) }
    for b in 0..<4 {
      let adaptive = Int(r.read(7)), gain = Int(r.read(8)), fixed1 = Int(r.read(7)), fixed2 = Int(r.read(7))
      synthesize(blockCoefficients[b], adaptive: adaptive, fixed1: fixed1, fixed2: fixed2, blockGain: gains[b], gain: gain)
      for j in 0..<40 {
        let v = max(-32768, min(32767, Int(synthesis[j + 10]) * 4))
        out[base + b * 40 + j] = Float(v) / 32768
      }
    }
    oldEnergy = energy
    reflectionRms[1] = reflectionRms[0]
    coefficients.swapAt(0, 1)
  }

  // MARK: - Predictor arithmetic

  /// The direct-form predictor (12-bit) from reflection coefficients (step-up recursion).
  private static func predictor(from reflection: [Int32]) -> [Int32] {
    var current = [Int32](repeating: 0, count: 10), previous = [Int32](repeating: 0, count: 10)
    for i in 0..<10 {
      current[i] = reflection[i] &* 16
      for j in 0..<i {
        current[j] = ((reflection[i] &* previous[i - j - 1]) >> 12) &+ previous[j]
      }
      swap(&current, &previous)
    }
    return previous.map { $0 >> 4 }
  }

  /// Reflection coefficients back from a predictor; nil when one leaves the stable range.
  private static func reflections(of coefs: [Int16]) -> [Int32]? {
    var refl = [Int32](repeating: 0, count: 10)
    var upper = coefs.map(Int32.init), lower = [Int32](repeating: 0, count: 10)
    refl[9] = upper[9]
    guard UInt32(bitPattern: upper[9]) &+ 0x1000 <= 0x1FFF else { return nil }
    for i in stride(from: 8, through: 0, by: -1) {
      var b = 0x1000 - ((upper[i + 1] &* upper[i + 1]) >> 12)
      if b == 0 { b = -2 }
      b = 0x100_0000 / b
      for j in 0...i {
        lower[j] = ((upper[j] &- ((refl[i + 1] &* upper[i - j]) >> 12)) &* b) >> 12
      }
      guard UInt32(bitPattern: lower[i]) &+ 0x1000 <= 0x1FFF else { return nil }
      refl[i] = lower[i]
      swap(&lower, &upper)
    }
    return refl
  }

  /// √(x · 2²⁴) the way the format computes it (x below 2²⁰).
  private static func scaledRoot(_ value: UInt32) -> Int32 {
    var x = value, s: Int32 = 2
    while x > 0xFFF {
      s += 1
      x >>= 2
    }
    return Int32(integerSqrt(x << 20)) << s
  }

  private static func integerSqrt(_ v: UInt32) -> UInt32 {
    var root = UInt32(Double(v).squareRoot())
    while root * root > v { root -= 1 }
    while (root + 1) * (root + 1) <= v { root += 1 }
    return root
  }

  /// The residual energy factor of a set of reflection coefficients.
  private static func rms(_ refl: [Int32]) -> Int32 {
    var result: UInt32 = 0x10000
    var b: Int32 = 10
    for i in 0..<10 {
      let factor = UInt32(bitPattern: (0x100_0000 &- refl[i] &* refl[i]) >> 12)
      result = (factor &* result) >> 12
      if result == 0 { return 0 }
      while result <= 0x3FFF {
        b += 1
        result <<= 2
      }
    }
    return scaledRoot(result) >> b
  }

  private static func rescale(_ rms: Int32, _ energy: Int32) -> Int32 {
    Int32(bitPattern: (UInt32(bitPattern: rms) &* UInt32(bitPattern: energy)) >> 10)
  }

  /// A block's predictor blended from this and the last frame's; its gain.
  private func interpolate(_ out: inout [Int16], weight a: Int32, fallbackToOld: Bool, energy: Int32) -> Int32 {
    let b = 4 - a
    for i in 0..<10 {
      out[i] = Int16(truncatingIfNeeded: (a &* coefficients[0][i] &+ b &* coefficients[1][i]) >> 2)
    }
    if let refl = Self.reflections(of: out) { return Self.rescale(Self.rms(refl), energy) }
    // Unstable: the old or the new predictor as it is.
    let k = fallbackToOld ? 1 : 0
    out = coefficients[k].map { Int16(truncatingIfNeeded: $0) }
    return Self.rescale(reflectionRms[k], energy)
  }

  // MARK: - Excitation and synthesis

  private func synthesize(_ coefs: [Int16], adaptive index: Int, fixed1: Int, fixed2: Int, blockGain: Int32, gain: Int) {
    var gains: [Int32] = [0, 0, 0]
    var repeated = [Int16](repeating: 0, count: 40)
    if index > 0 {
      // The excitation of [lag] samples ago, repeated when the lag is shorter than a block.
      let lag = index + 19
      let start = Self.history - lag
      for j in 0..<40 { repeated[j] = excitation[start + (j % lag)] }
      var energy: UInt32 = 0
      for v in repeated { energy = energy &+ UInt32(bitPattern: Int32(v) &* Int32(v)) }
      let inverse: Int32 = energy == 0 ? 0 : 0x2000_0000 / (Self.scaledRoot(energy) >> 8)
      gains[0] = Int32(bitPattern: (UInt32(bitPattern: inverse) &* UInt32(bitPattern: blockGain)) >> 12)
    }
    gains[1] = (Int32(RealSpeechTables.r144Codebook1Base[fixed1]) &* blockGain) >> 8
    gains[2] = (Int32(RealSpeechTables.r144Codebook2Base[fixed2]) &* blockGain) >> 8
    excitation.replaceSubrange(0..<(Self.history - 40), with: excitation[40..<Self.history])
    var v: [Int32] = [0, 0, 0]
    let shift = Int32(RealSpeechTables.r144GainShift[gain])
    for i in (index > 0 ? 0 : 1)..<3 {
      v[i] = Int32(bitPattern: (UInt32(bitPattern: Int32(RealSpeechTables.r144GainValues[gain * 3 + i]))
        &* UInt32(bitPattern: gains[i])) >> UInt32(shift))
    }
    let book1 = fixed1 * 40, book2 = fixed2 * 40
    for j in 0..<40 {
      var sum = Int32(RealSpeechTables.r144Codebook1[book1 + j]) &* v[1] &+ Int32(RealSpeechTables.r144Codebook2[book2 + j]) &* v[2]
      if v[0] != 0 { sum = sum &+ Int32(repeated[j]) &* v[0] }
      excitation[Self.history - 40 + j] = Int16(truncatingIfNeeded: sum >> 12)
    }
    // The ten-tap synthesis filter; an overflow silences the block (and the filter memory).
    for k in 0..<10 { synthesis[k] = synthesis[k + 40] }
    for n in 0..<40 {
      var sum: Int32 = 0xFFF
      for i in 1...10 { sum = sum &- Int32(coefs[i - 1]) &* Int32(synthesis[10 + n - i]) }
      let value = (sum >> 12) &+ Int32(excitation[Self.history - 40 + n])
      guard value >= -32768, value <= 32767 else {
        for k in 0..<50 { synthesis[k] = 0 }
        return
      }
      synthesis[10 + n] = Int16(value)
    }
  }
}
