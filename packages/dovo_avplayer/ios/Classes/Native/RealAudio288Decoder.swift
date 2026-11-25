// OWNER: NAT-04
//
// Dovo's own RealAudio 2.0 (28.8) decoder (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia): low-delay
// code-excited linear prediction in the manner of ITU-T G.728. A 38-byte frame holds 32 vectors
// of five samples (160 samples at 8 kHz), each a gain level and a shape index.
//
// - Nothing but the excitation is transmitted: the 36th-order synthesis filter and the
//   10th-order log-gain predictor are both re-derived from the decoded past every 20 samples,
//   through a hybrid window (a recursive part decaying by 0.5625 plus a non-recursive part), a
//   white-noise correction, Levinson-Durbin and a bandwidth expansion.
// - Each vector's gain is the predicted log gain (clipped to 0…60 dB) times its level; the
//   vector's own energy then updates the log-gain history.

import CoreMedia
import Foundation

final class RealAudio288Decoder: NativePcmDecoder {
  let sampleRate: Double = 8000
  let channels = 1
  let outputFormat: CMAudioFormatDescription

  private static let frameBytes = 38

  /// Speech history: 70 samples updated at each filter update, then the 36 the filter reads,
  /// then the five being made.
  private var speech = [Float](repeating: 0, count: 111)
  private var speechRecursive = [Float](repeating: 0, count: 37)
  private var speechLpc = [Float](repeating: 0, count: 36)
  /// Log-gain history: 28 updated at each filter update, then the ten the predictor reads.
  private var gains = [Float](repeating: 0, count: 38)
  private var gainRecursive = [Float](repeating: 0, count: 11)
  private var gainLpc = [Float](repeating: 0, count: 10)

  init?(header: RealAudioHeader) {
    guard header.codecFrameSize == Self.frameBytes, let format = NativePcm.format(rate: 8000, speakers: [.center]) else {
      return nil
    }
    outputFormat = format
  }

  func reset() {
    speech = [Float](repeating: 0, count: 111)
    speechRecursive = [Float](repeating: 0, count: 37)
    speechLpc = [Float](repeating: 0, count: 36)
    gains = [Float](repeating: 0, count: 38)
    gainRecursive = [Float](repeating: 0, count: 11)
    gainLpc = [Float](repeating: 0, count: 10)
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let bytes = [UInt8](packet)
    let frames = bytes.count / Self.frameBytes
    guard frames > 0 else { return nil }
    var out = [Float](repeating: 0, count: frames * 160)
    for f in 0..<frames {
      // Fields are packed from the low bit of each byte up.
      var r = RealSpeechBits(Array(bytes[(f * 38)..<(f * 38 + 38)]))
      for i in 0..<32 {
        let level = RealSpeechTables.r288Gain[r.read(3)]
        let shape = r.read(6 + (i & 1))
        vector(gain: level, shape: shape)
        for k in 0..<5 { out[f * 160 + i * 5 + k] = speech[106 + k] }
        if i & 7 == 3 {
          update(&speech, &speechRecursive, window: RealSpeechTables.r288SynthesisWindow, lpc: &speechLpc,
                 expansion: RealSpeechTables.r288SynthesisExpansion, order: 36, n: 40, nonRecursive: 35, keep: 70)
          update(&gains, &gainRecursive, window: RealSpeechTables.r288GainWindow, lpc: &gainLpc,
                 expansion: RealSpeechTables.r288GainExpansion, order: 10, n: 8, nonRecursive: 20, keep: 28)
        }
      }
    }
    return out.withUnsafeBufferPointer { NativePcm.sample($0, frames: out.count, format: outputFormat, ptsNs: ptsNs) }
  }

  /// One five-sample vector: its gain from the log-gain predictor, the excitation, synthesis.
  private func vector(gain level: Float, shape: Int) {
    for k in 0..<36 { speech[70 + k] = speech[75 + k] }
    var predicted: Float = 32
    for i in 0..<10 { predicted -= gains[37 - i] * gainLpc[i] }
    predicted = max(0, min(60, predicted))
    // 10^(dB / 20), times the level, in the codebook's 2^-23 scale.
    let scale = exp(Double(predicted) * 0.1151292546497) * Double(level) * (1.0 / Double(1 << 23))
    var excitation = [Float](repeating: 0, count: 5)
    for k in 0..<5 { excitation[k] = Float(Double(RealSpeechTables.r288Shapes[shape * 5 + k]) * scale) }
    var energy: Float = 0
    for k in 0..<5 { energy += excitation[k] * excitation[k] }
    energy = max(energy, 5.0 / Float(1 << 24))
    for k in 0..<9 { gains[28 + k] = gains[29 + k] }
    gains[37] = Float(10 * log10(Double(energy))) + Float(10 * log10(Double(1 << 24) / 5) - 32)
    // The all-pole synthesis filter.
    for n in 0..<5 {
      var v = excitation[n]
      for i in 1...36 { v -= speechLpc[i - 1] * speech[106 + n - i] }
      speech[106 + n] = v
    }
  }

  /// Re-derives a predictor from the history: hybrid window, Levinson-Durbin, bandwidth expansion.
  private func update(_ history: inout [Float], _ recursive: inout [Float], window: [Float], lpc: inout [Float],
                      expansion: [Float], order: Int, n: Int, nonRecursive: Int, keep: Int) {
    let total = order + n + nonRecursive
    var work = [Float](repeating: 0, count: total)
    for i in 0..<total { work[i] = window[i] * history[i] }
    var auto = [Float](repeating: 0, count: order + 1)
    for k in 0...order {
      var a: Float = 0, b: Float = 0
      for i in 0..<n { a += work[order + i] * work[order + i - k] }
      for i in 0..<nonRecursive { b += work[order + n + i] * work[order + n + i - k] }
      recursive[k] = recursive[k] * 0.5625 + a
      auto[k] = recursive[k] + b
    }
    auto[0] *= 257.0 / 256.0
    if Self.levinson(auto, order: order, into: &lpc) {
      for i in 0..<order { lpc[i] *= expansion[i] }
    }
    for i in 0..<keep { history[i] = history[i + n] }
  }

  /// Levinson-Durbin in place; false (the predictor partly updated, as the format leaves it) when
  /// the autocorrelation is degenerate or the recursion turns unstable.
  private static func levinson(_ auto: [Float], order: Int, into lpc: inout [Float]) -> Bool {
    var error = auto[0]
    if auto[order] == 0 || error <= 0 { return false }
    for i in 0..<order {
      var r = -auto[i + 1]
      for j in 0..<i { r -= lpc[j] * auto[i - j] }
      if error != 0 { r /= error }
      error *= 1 - r * r
      lpc[i] = r
      for j in 0..<((i + 1) >> 1) {
        let f = lpc[j], b = lpc[i - 1 - j]
        lpc[j] = f + r * b
        lpc[i - 1 - j] = b + r * f
      }
      if error < 0 { return false }
    }
    return true
  }
}
