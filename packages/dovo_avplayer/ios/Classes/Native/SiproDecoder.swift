// OWNER: NAT-04
//
// Dovo's own Sipro decoder (ACELP.net, RealAudio's voice codec; docs/v1.2/player/NATIVE_ENGINE.md,
// RealMedia). Four modes, picked by the coded frame size:
//
// - 8.5 kbit/s (19 bytes), 6.5 kbit/s (29 bytes, two frames) and 5.0 kbit/s (37 bytes, two
//   frames) at 8 kHz: 10th-order line spectral frequencies from five split codebooks with a fixed
//   prediction, 48-sample subframes (three, or five at 5.0), a pitch lag in sixths of a sample,
//   a sparse algebraic excitation whose pulses are shaped by a weighted impulse response with
//   pitch sharpening, joint pitch / fixed gains with a predicted fixed-gain energy, a smoothed
//   gain for the fixed part, an extra postfilter and gain control at 5.0, and a high-pass output.
// - 16 kbit/s (20 bytes) at 16 kHz: 16th-order spectral frequencies with a switched prediction,
//   two 80-sample subframes, pitch in thirds of a sample, ten pulses with pitch repetition, and a
//   postfilter that blends its old and new filters over the first 30 samples.

import CoreMedia
import Foundation

final class SiproDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels = 1
  let outputFormat: CMAudioFormatDescription

  private enum Mode { case wide, k85, k65, k50 }
  private let mode: Mode
  private let frameBytes: Int

  // Shared state.
  private var lsfHistory = [Float](repeating: 0, count: 16)
  private var excitationBuffer = [Float](repeating: 0, count: 452)
  private var energyHistory: [Float] = [-14, -14, -14, -14]

  // The 8 kHz modes.
  private var lspHistory: [Float] = (0..<10).map { Float(cos(Double($0 + 1) * Double.pi / 11)) }
  private var synthBuffer = [Float](repeating: 0, count: 256)
  private var pastPitchGain: Float = 0
  private var gainMemory: Float = 0
  private var highPass: [Float] = [0, 0]
  private var postfilterMemory = [Float](repeating: 0, count: 10)
  private var tiltMemory: Float = 0
  private var agcMemory: Float = 0
  private var postfilterMemory5k0 = [Float](repeating: 0, count: 10)
  private var postfilterSynthesis = [Float](repeating: 0, count: 250)

  // The 16 kHz mode.
  private var pitchLagPrevious = 180
  private var iirMemory = [Float](repeating: 0, count: 16)
  private var filterMemories = [[Float]](repeating: [Float](repeating: 0, count: 16), count: 2)
  private var preEmphasisMemory = [Float](repeating: 0, count: 16)
  private var synthHistory = [Float](repeating: 0, count: 16)
  private var lspHistoryWide: [Double] = (0..<16).map { cos(Double($0 + 1) * Double.pi / 17) }

  private static let pow05: [Float] = (0..<16).map { Float(1.0 / Double(1 << ($0 + 1))) }

  init?(header: RealAudioHeader) {
    switch header.codecFrameSize {
    case 20: mode = .wide
    case 19: mode = .k85
    case 29: mode = .k65
    case 37: mode = .k50
    default: return nil
    }
    frameBytes = header.codecFrameSize
    let rate: Double = mode == .wide ? 16000 : 8000
    sampleRate = rate
    guard let format = NativePcm.format(rate: rate, speakers: [.center]) else { return nil }
    outputFormat = format
  }

  func reset() {
    lsfHistory = [Float](repeating: 0, count: 16)
    excitationBuffer = [Float](repeating: 0, count: 452)
    energyHistory = [-14, -14, -14, -14]
    lspHistory = (0..<10).map { Float(cos(Double($0 + 1) * Double.pi / 11)) }
    synthBuffer = [Float](repeating: 0, count: 256)
    pastPitchGain = 0
    gainMemory = 0
    highPass = [0, 0]
    postfilterMemory = [Float](repeating: 0, count: 10)
    tiltMemory = 0
    agcMemory = 0
    postfilterMemory5k0 = [Float](repeating: 0, count: 10)
    postfilterSynthesis = [Float](repeating: 0, count: 250)
    pitchLagPrevious = 180
    iirMemory = [Float](repeating: 0, count: 16)
    filterMemories = [[Float]](repeating: [Float](repeating: 0, count: 16), count: 2)
    preEmphasisMemory = [Float](repeating: 0, count: 16)
    synthHistory = [Float](repeating: 0, count: 16)
    lspHistoryWide = (0..<16).map { cos(Double($0 + 1) * Double.pi / 17) }
  }

  /// Bits of each field: (prediction switch, LSF indexes, per-subframe pitch, pitch gain,
  /// pulse indexes, gain).
  private struct Layout {
    let subframes: Int
    let frames: Int
    let predictorBits: Int
    let lsfBits: [Int]
    let pitchBits: [Int]
    let pitchGainBits: Int
    let pulseBits: [Int]
    let gainBits: Int
    let sharpening: Float
  }

  private var layout: Layout {
    switch mode {
    case .wide:
      return Layout(subframes: 2, frames: 1, predictorBits: 1, lsfBits: [7, 8, 7, 7, 7], pitchBits: [9, 6],
                    pitchGainBits: 4, pulseBits: [4, 5, 4, 5, 4, 5, 4, 5, 4, 5], gainBits: 5, sharpening: 0)
    case .k85:
      return Layout(subframes: 3, frames: 1, predictorBits: 0, lsfBits: [6, 7, 7, 7, 5], pitchBits: [8, 5, 5],
                    pitchGainBits: 0, pulseBits: [9, 9, 9], gainBits: 7, sharpening: 0.8)
    case .k65:
      return Layout(subframes: 3, frames: 2, predictorBits: 0, lsfBits: [6, 7, 7, 7, 5], pitchBits: [8, 5, 5],
                    pitchGainBits: 0, pulseBits: [5, 5, 5], gainBits: 7, sharpening: 0.8)
    case .k50:
      return Layout(subframes: 5, frames: 2, predictorBits: 0, lsfBits: [6, 7, 7, 7, 5], pitchBits: [8, 5, 8, 5, 5],
                    pitchGainBits: 0, pulseBits: [10], gainBits: 7, sharpening: 0.85)
    }
  }

  private struct Parameters {
    var predictor = 0
    var lsf = [Int](repeating: 0, count: 5)
    var pitch = [Int](repeating: 0, count: 5)
    var pitchGain = [Int](repeating: 0, count: 5)
    var pulses = [[Int]](repeating: [Int](repeating: 0, count: 10), count: 5)
    var gain = [Int](repeating: 0, count: 5)
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let bytes = [UInt8](packet)
    let count = bytes.count / frameBytes
    guard count > 0 else { return nil }
    let l = layout
    let perFrame = (mode == .wide ? 80 : 48) * l.subframes
    var out = [Float](repeating: 0, count: count * l.frames * perFrame)
    for p in 0..<count {
      var r = RealSpeechBits(Array(bytes[(p * frameBytes)..<((p + 1) * frameBytes)]))
      for f in 0..<l.frames {
        var q = Parameters()
        if l.predictorBits > 0 { q.predictor = r.read(l.predictorBits) }
        for i in 0..<5 { q.lsf[i] = r.read(l.lsfBits[i]) }
        for i in 0..<l.subframes {
          q.pitch[i] = r.read(l.pitchBits[i])
          if l.pitchGainBits > 0 { q.pitchGain[i] = r.read(l.pitchGainBits) }
          for j in 0..<l.pulseBits.count { q.pulses[i][j] = r.read(l.pulseBits[j]) }
          q.gain[i] = r.read(l.gainBits)
        }
        let base = (p * l.frames + f) * perFrame
        if mode == .wide { decodeWide(q, into: &out, at: base) } else { decodeNarrow(q, into: &out, at: base) }
      }
    }
    return out.withUnsafeBufferPointer { NativePcm.sample($0, frames: out.count, format: outputFormat, ptsNs: ptsNs) }
  }

  // MARK: - Shared helpers

  /// The pitch-lag interpolation: [out] at [outAt] from [buffer] at [inAt], [phase] into the filter.
  private static func interpolate(_ buffer: inout [Float], outAt: Int, inAt: Int, filter: [Float], precision: Int,
                                  phase: Int, taps: Int, count: Int) {
    for n in 0..<count {
      var v: Float = 0
      var idx = 0
      var i = 0
      while i < taps {
        v += buffer[inAt + n + i] * filter[idx + phase]
        idx += precision
        i += 1
        v += buffer[inAt + n - i] * filter[idx - phase]
      }
      buffer[outAt + n] = v
    }
  }

  /// The coefficients of the two polynomials of a line spectral pair set (every other value).
  private static func polynomial(_ lsp: [Double], from start: Int, order half: Int) -> [Double] {
    var f = [Double](repeating: 0, count: half + 1)
    f[0] = 1
    f[1] = -2 * lsp[start]
    if half >= 2 {
      for i in 2...half {
        let v = -2 * lsp[start + 2 * i - 2]
        f[i] = v * f[i - 1] + 2 * f[i - 2]
        var j = i - 1
        while j > 1 {
          f[j] += f[j - 1] * v + f[j - 2]
          j -= 1
        }
        f[1] += v
      }
    }
    return f
  }

  private static func spacing(_ lsf: inout [Float], minimum: Double, count: Int) {
    var previous: Float = 0
    for i in 0..<count {
      lsf[i] = max(lsf[i], Float(Double(previous) + minimum))
      previous = lsf[i]
    }
  }

  // MARK: - 8 kHz modes

  /// Line spectral pairs (with the last one scaled) to a 10th-order predictor.
  private static func lpcFromPairs(_ lsp: [Double]) -> [Float] {
    var lp = [Float](repeating: 0, count: 10)
    let pa = polynomial(lsp, from: 0, order: 5)
    let qShort = polynomial(lsp, from: 1, order: 4)
    // qa[-1] is 0.
    func qa(_ k: Int) -> Double { k < 0 ? 0 : qShort[k] }
    var j = 9
    for i in 1..<5 {
      let paf = pa[i] * (1 + lsp[9])
      let qaf = (qa(i) - qa(i - 2)) * (1 - lsp[9])
      lp[i - 1] = Float((paf + qaf) * 0.5)
      lp[j - 1] = Float((paf - qaf) * 0.5)
      j -= 1
    }
    lp[4] = Float((1.0 + lsp[9]) * pa[5] * 0.5)
    lp[9] = Float(lsp[9])
    return lp
  }

  private func decodeNarrow(_ q: Parameters, into out: inout [Float], at base: Int) {
    let l = layout
    let subframes = l.subframes, frameSize = subframes * 48
    // Spectral frequencies: split codebook vectors, a third of the last ones, the mean.
    var lsfNew = [Float](repeating: 0, count: 10)
    var quantised = [Float](repeating: 0, count: 10)
    for i in 0..<5 {
      let book = RealSpeechTables.siproLsfCodebooks[i]
      let at = min(2 * q.lsf[i], book.count - 2)
      quantised[2 * i] = book[at]
      quantised[2 * i + 1] = book[at + 1]
    }
    for i in 0..<10 {
      lsfNew[i] = Float(Double(lsfHistory[i]) * 0.33 + Double(quantised[i]) + Double(RealSpeechTables.siproMeanLsf[i]))
    }
    // Nearly sorted already: an insertion pass over the first nine.
    for i in 0..<8 {
      var j = i
      while j >= 0 && lsfNew[j] > lsfNew[j + 1] {
        lsfNew.swapAt(j, j + 1)
        j -= 1
      }
    }
    Self.spacing(&lsfNew, minimum: 0.0125 * Double.pi, count: 9)
    lsfNew[9] = min(lsfNew[9], Float(1.3 * Double.pi))
    for i in 0..<10 { lsfHistory[i] = quantised[i] }
    for i in 0..<9 { lsfNew[i] = Float(cos(Double(lsfNew[i]))) }
    lsfNew[9] *= Float(6.153848 / Double.pi)
    // A predictor per subframe, interpolated from the last frame's.
    var predictors: [[Float]] = []
    let step = Float(1.0) / Float(subframes)
    var t = step * 0.5
    for _ in 0..<subframes {
      var pairs = [Double](repeating: 0, count: 10)
      for j in 0..<10 { pairs[j] = Double(lspHistory[j] * (1 - t) + t * lsfNew[j]) }
      predictors.append(Self.lpcFromPairs(pairs))
      t += step
    }
    lspHistory = lsfNew
    var excitation = 154
    var firstLag = 0
    var impulse = [Float](repeating: 0, count: 58)
    let synth = 16
    for i in 0..<subframes {
      let a = predictors[i]
      // Pitch lag in thirds (sixths of the interpolation filter).
      var index = q.pitch[i]
      if i == 0 || (i == 2 && mode == .k50) {
        index = index < 197 ? index + 59 : 3 * index - 335
      } else {
        index -= 1
        index += 3 * max(20, min(143 - 9, firstLag - 5))
      }
      let lag = (index * 10923) >> 15
      let fraction = index - 3 * lag - 1
      if i == 0 || (i == 2 && mode == .k50) { firstLag = lag }
      Self.interpolate(&excitationBuffer, outAt: excitation, inAt: excitation - lag + (fraction <= 0 ? 1 : 0),
                       filter: RealSpeechTables.siproInterpolation6, precision: 6, phase: 2 * ((2 + fraction) % 3 + 1),
                       taps: 10, count: 48)
      let pulses = sparsePulses(q.pulses[i], lowGain: pastPitchGain < 0.8)
      // The weighted impulse response, sharpened by the pitch.
      var weighted = [Float](repeating: 0, count: 48)
      weighted[0] = 1
      var denominator = [Float](repeating: 0, count: 10)
      for k in 0..<10 {
        weighted[k + 1] = a[k] * RealSpeechTables.siproWeight055[k]
        denominator[k] = a[k] * RealSpeechTables.siproWeight07[k]
      }
      for k in 0..<10 { impulse[k] = 0 }
      RealSpeechFilters.synthesize(&impulse, start: 10, coefficients: denominator, input: weighted, count: 48, order: 10)
      if lag < 48 {
        for k in lag..<48 { impulse[10 + k] += l.sharpening * impulse[10 + k - lag] }
      }
      var fixed = [Float](repeating: 0, count: 48)
      for (x, y) in pulses where x < 48 {
        for k in x..<48 { fixed[k] += y * impulse[10 + k - x] }
      }
      var energy: Float = 0
      for v in fixed { energy += v * v }
      let average = (0.01 + energy) / 48
      let gainIndex = min(q.gain[i], 127)
      var pitchGain = RealSpeechTables.siproGains[2 * gainIndex]
      pastPitchGain = pitchGain
      var gainCode = fixedGain(RealSpeechTables.siproGains[2 * gainIndex + 1], average: average)
      for k in 0..<48 {
        excitationBuffer[excitation + k] = pitchGain * excitationBuffer[excitation + k] + gainCode * fixed[k]
      }
      pitchGain *= 0.5 * pitchGain
      pitchGain = min(pitchGain, 0.4)
      gainMemory = 0.7 * gainMemory + 0.3 * pitchGain
      gainMemory = min(gainMemory, pitchGain)
      gainCode *= gainMemory
      for k in 0..<48 { fixed[k] = excitationBuffer[excitation + k] - gainCode * fixed[k] }
      if mode == .k50 {
        postfilter(a, &fixed)
        let exc = Array(excitationBuffer[excitation..<(excitation + 48)])
        RealSpeechFilters.synthesize(&postfilterSynthesis, start: 10 + i * 48, coefficients: a, input: exc, count: 48,
                                     order: 10)
      }
      RealSpeechFilters.synthesize(&synthBuffer, start: synth + i * 48, coefficients: a, input: fixed, count: 48, order: 10)
      excitation += 48
    }
    for k in 0..<10 { synthBuffer[synth - 10 + k] = synthBuffer[synth + frameSize - 10 + k] }
    if mode == .k50 {
      for i in 0..<subframes {
        var speech: Float = 0
        for k in 0..<48 { speech += postfilterSynthesis[10 + i * 48 + k] * postfilterSynthesis[10 + i * 48 + k] }
        gainControl(at: synth + i * 48, speechEnergy: speech)
      }
      for k in 0..<10 { postfilterSynthesis[k] = postfilterSynthesis[frameSize + k] }
    }
    for k in 0..<154 { excitationBuffer[k] = excitationBuffer[excitation - 154 + k] }
    // Second-order high-pass to the output.
    for n in 0..<frameSize {
      let tmp = 0.939805806 * synthBuffer[synth + n] - (-1.93307352) * highPass[0] - 0.935891986 * highPass[1]
      out[base + n] = tmp + (-1.99997) * highPass[0] + 1.0 * highPass[1]
      highPass[1] = highPass[0]
      highPass[0] = tmp
    }
  }

  /// The pulses (position, sign) of a subframe's fixed excitation.
  private func sparsePulses(_ p: [Int], lowGain: Bool) -> [(Int, Float)] {
    var list: [(Int, Float)] = []
    switch mode {
    case .k65:
      for i in 0..<3 { list.append((3 * (p[i] & 0xF) + i, p[i] & 0x10 != 0 ? -1 : 1)) }
    case .k85:
      for i in 0..<3 {
        let x0 = 3 * ((p[i] >> 4) & 0xF) + i, x1 = 3 * (p[i] & 0xF) + i
        let y0: Float = p[i] & 0x100 != 0 ? -1 : 1
        list.append((x0, y0))
        list.append((x1, x1 < x0 ? -y0 : y0))
      }
    default:
      if lowGain {
        let offset = p[0] & 0x200 != 0 ? 2 : 0
        var v = p[0]
        for i in 0..<3 {
          let index = (v & 7) * 6 + 4 - i * 2
          list.append((index, (offset + index) & 3 != 0 ? -1 : 1))
          v >>= 3
        }
      } else {
        let subset = (p[0] >> 8) & 1
        let sign: Float = p[0] & 0x200 != 0 ? -1 : 1
        list.append((((p[0] >> 4) & 15) * 3 + subset, sign))
        list.append(((p[0] & 15) * 3 + subset + 1, -sign))
      }
    }
    return list
  }

  /// The fixed gain: the correction times the gain the energy history predicts.
  private func fixedGain(_ correction: Float, average: Float) -> Float {
    var predicted: Float = 0
    for k in 0..<4 { predicted += RealSpeechTables.siproEnergyPrediction[k] * energyHistory[k] }
    let mean = Float(34 - 15.0 / (0.05 * log(10.0) / log(2.0)))
    let value = correction * Float(pow(10.0, 0.05 * Double(predicted + mean))) / sqrtf(average != 0 ? average : 1)
    energyHistory[0] = energyHistory[1]
    energyHistory[1] = energyHistory[2]
    energyHistory[2] = energyHistory[3]
    energyHistory[3] = 20 * log10f(correction)
    return value
  }

  /// The 5.0 kbit/s postfilter: a pole-zero formant filter with tilt compensation.
  private func postfilter(_ a: [Float], _ samples: inout [Float]) {
    var denominator = [Float](repeating: 0, count: 10), numerator = [Float](repeating: 0, count: 10)
    for k in 0..<10 {
      denominator[k] = a[k] * RealSpeechTables.siproWeight075[k]
      numerator[k] = a[k] * Self.pow05[k]
    }
    var poles = postfilterMemory + [Float](repeating: 0, count: 48)
    RealSpeechFilters.synthesize(&poles, start: 10, coefficients: denominator, input: samples, count: 48, order: 10)
    postfilterMemory = Array(poles[48..<58])
    // Tilt compensation, from the end back.
    let lastTilt = poles[57]
    var k = 47
    while k > 0 {
      poles[10 + k] -= 0.4 * poles[9 + k]
      k -= 1
    }
    poles[10] -= 0.4 * tiltMemory
    tiltMemory = lastTilt
    for k in 0..<10 { poles[k] = postfilterMemory5k0[k] }
    postfilterMemory5k0 = Array(poles[48..<58])
    for n in 0..<48 {
      var v = poles[10 + n]
      for i in 1...10 { v += numerator[i - 1] * poles[10 + n - i] }
      samples[n] = v
    }
  }

  /// Adaptive gain control toward the unfiltered synthesis energy (5.0 kbit/s).
  private func gainControl(at start: Int, speechEnergy: Float) {
    var filtered: Float = 0
    for k in 0..<48 { filtered += synthBuffer[start + k] * synthBuffer[start + k] }
    var scale: Float = 1
    if filtered != 0 { scale = Float(sqrt(Double(speechEnergy / filtered))) }
    scale *= 1 - 0.9
    var memory = agcMemory
    for k in 0..<48 {
      memory = 0.9 * memory + scale
      synthBuffer[start + k] *= memory
    }
    agcMemory = memory
  }

  // MARK: - 16 kHz mode

  /// Line spectral pairs to a 16th-order predictor.
  private static func lpcWide(_ lsp: [Double]) -> [Float] {
    let pa = polynomial(lsp, from: 0, order: 8), qa = polynomial(lsp, from: 1, order: 8)
    var lpc = [Float](repeating: 0, count: 16)
    var k = 8
    while k > 0 {
      k -= 1
      let paf = pa[k + 1] + pa[k], qaf = qa[k + 1] - qa[k]
      lpc[k] = Float(0.5 * (paf + qaf))
      lpc[15 - k] = Float(0.5 * (paf - qaf))
    }
    return lpc
  }

  private func decodeWide(_ q: Parameters, into out: inout [Float], at base: Int) {
    let moving = RealSpeechTables.sipro16MovingAverage[q.predictor & 1]
    var quantised = [Float](repeating: 0, count: 16)
    for i in 0..<4 {
      let book = RealSpeechTables.sipro16LsfCodebooks[i]
      let at = min(3 * q.lsf[i], book.count - 3)
      for k in 0..<3 { quantised[3 * i + k] = book[at + k] }
    }
    let last = RealSpeechTables.sipro16LsfCodebooks[4]
    let at = min(4 * q.lsf[4], last.count - 4)
    for k in 0..<4 { quantised[12 + k] = last[at + k] }
    var lsfNew = [Float](repeating: 0, count: 16)
    for i in 0..<16 {
      lsfNew[i] = (1 - moving) * quantised[i] + moving * lsfHistory[i] + RealSpeechTables.sipro16MeanLsf[i]
    }
    for i in 0..<16 { lsfHistory[i] = quantised[i] }
    Self.spacing(&lsfNew, minimum: 0.0125 * Double.pi / 2, count: 16)
    let lspNew = lsfNew.map { Double(cosf($0)) }
    let lspFirst = (0..<16).map { (lspNew[$0] + lspHistoryWide[$0]) * 0.5 }
    let predictors = [Self.lpcWide(lspFirst), Self.lpcWide(lspNew)]
    lspHistoryWide = lspNew
    let synth = 16
    for k in 0..<16 { synthBuffer[k] = synthHistory[k] }
    let excitation = 292
    for i in 0..<2 {
      let sub = i * 80
      var delay3: Int
      let index = q.pitch[i]
      if i == 0 {
        delay3 = index < 390 ? index + 88 : 3 * index - 690
      } else if index < 62 {
        delay3 = 3 * max(30, min(281 - 19, pitchLagPrevious - 10)) + index - 2
      } else {
        delay3 = 3 * pitchLagPrevious
      }
      let pitchFactor = RealSpeechTables.sipro16PitchGains[q.pitchGain[i] & 15]
      let repeatGain = min(pitchFactor, 1)
      let repeatLag = ((delay3 + 1) * 10923) >> 15
      pitchLagPrevious = repeatLag
      let delay = ((delay3 + 2) * 10923) >> 15
      let fraction = delay3 + 2 - 3 * delay
      Self.interpolate(&excitationBuffer, outAt: excitation + sub, inAt: excitation + sub - delay + 1,
                       filter: RealSpeechTables.sipro16Interpolation3, precision: 3, phase: fraction + 1, taps: 10, count: 80)
      // Ten pulses in five tracks, repeated at the pitch lag.
      var fixed = [Float](repeating: 0, count: 80)
      for t in 0..<5 {
        let second = q.pulses[i][2 * t + 1], first = q.pulses[i][2 * t]
        let p1 = (second & 15) * 5 + t, p2 = (first & 15) * 5 + t
        let sign: Float = second & 16 != 0 ? -1 : 1
        for (x0, y0) in [(p2, p2 < p1 ? -sign : sign), (p1, sign)] {
          guard repeatLag > 0 else { continue }
          var x = x0, y = y0
          repeat {
            if x < 80 { fixed[x] += y }
            y *= repeatGain
            x += repeatLag
          } while x < 80
        }
      }
      let correction = RealSpeechTables.sipro16Gains[q.gain[i] & 31]
      var energy: Float = 0
      for v in fixed { energy += v * v }
      var mean = Float(19.0 - 15.0 / (0.05 * log(10.0) / log(2.0)))
      mean += energyHistory[0] * RealSpeechTables.sipro16EnergyPrediction[0]
        + energyHistory[1] * RealSpeechTables.sipro16EnergyPrediction[1]
      let predicted = Float(sqrt(80.0)) * Float(exp(log(10.0) / 20 * Double(mean))) / Float(sqrt(Double(0.01 + energy)))
      let gainCode = correction * predicted
      energyHistory[1] = energyHistory[0]
      energyHistory[0] = 20 * log10f(correction)
      for k in 0..<80 {
        excitationBuffer[excitation + sub + k] = pitchFactor * excitationBuffer[excitation + sub + k] + gainCode * fixed[k]
      }
      let exc = Array(excitationBuffer[(excitation + sub)..<(excitation + sub + 80)])
      RealSpeechFilters.synthesize(&synthBuffer, start: synth + sub, coefficients: predictors[i], input: exc, count: 80,
                                   order: 16)
    }
    for k in 0..<16 { synthHistory[k] = synthBuffer[synth + 160 - 16 + k] }
    for k in 0..<292 { excitationBuffer[k] = excitationBuffer[k + 160] }
    widePostfilter(into: &out, at: base, synth: synth)
    iirMemory = predictors[1]
  }

  /// The 16 kHz postfilter: the new filter, and over the first 30 samples a crossfade from the
  /// previous frame's.
  private func widePostfilter(into out: inout [Float], at base: Int, synth: Int) {
    for i in 0..<16 { filterMemories[0][i] = iirMemory[i] * Self.pow05[i] }
    var faded = preEmphasisMemory + [Float](repeating: 0, count: 30)
    let input = Array(synthBuffer[synth..<(synth + 30)])
    RealSpeechFilters.synthesize(&faded, start: 16, coefficients: filterMemories[1], input: input, count: 30, order: 16)
    for k in 0..<16 { synthBuffer[synth - 16 + k] = preEmphasisMemory[k] }
    // In place over the first 30 samples (each input sample is read before it is replaced).
    for n in 0..<30 {
      var v = synthBuffer[synth + n]
      for i in 1...16 { v -= filterMemories[0][i - 1] * synthBuffer[synth + n - i] }
      synthBuffer[synth + n] = v
    }
    var tail = [Float](repeating: 0, count: 16 + 130)
    for k in 0..<16 { tail[k] = synthBuffer[synth + 14 + k] }
    let rest = Array(synthBuffer[(synth + 30)..<(synth + 160)])
    RealSpeechFilters.synthesize(&tail, start: 16, coefficients: filterMemories[0], input: rest, count: 130, order: 16)
    for k in 0..<130 { out[base + 30 + k] = tail[16 + k] }
    for k in 0..<16 { preEmphasisMemory[k] = out[base + 144 + k] }
    filterMemories.swapAt(0, 1)
    var s: Float = 0
    for i in 0..<30 {
      out[base + i] = faded[16 + i] + s * (synthBuffer[synth + i] - faded[16 + i])
      s += Float(1.0 / 30)
    }
  }
}
