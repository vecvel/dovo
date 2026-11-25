// Dovo's AMR wideband (G.722.2) speech decoder (docs/v1.2/player/NATIVE_ENGINE.md, audio formats),
// written from the fixed-point algorithm of 3GPP TS 26.190 / TS 26.173, with the comfort noise of
// TS 26.192 and the frame-erasure concealment of TS 26.191.
//
// The core runs at 12.8 kHz: a 20 ms frame is four 64-sample subframes. 16 ISFs per frame (two
// split-multistage VQs, 36 or 46 bits) give a 16th-order LP filter per subframe; each subframe adds
// a quarter-sample pitch lag, an algebraic codebook of 2 to 24 pulses on 64 positions, and a joint
// gain index. Synthesis is done in 32-bit precision, de-emphasized, high-passed at 50 Hz and
// resampled to 16 kHz by 5/4. The 6.4-7 kHz band is not coded: it is white noise shaped by the LP
// filter (or, at 6.60 kbit/s, an extrapolated 20th-order one) at an energy taken from the core's,
// with a transmitted correction at 23.85 kbit/s.
//
// The arithmetic is AmrFixedPoint's, step for step, so the samples are those of the standard's
// reference decoder (the frame layer keeps 14 bits).

import Foundation

final class AmrWbSpeechDecoder: AmrFixedPoint {
  static let frameLength = 320
  private static let core = 256
  private static let subframe = 64
  private static let order = 16
  private static let maxLag = 231
  private static let history = maxLag + 17
  /// Parameter bits per mode (6.60 ... 23.85).
  private static let modeBits = [132, 177, 253, 285, 317, 365, 397, 461, 477]
  private static let interpolation: [Int16] = [14746, 26214, 31457, 32767]

  // MARK: State

  private var oldExc = [Int16](repeating: 0, count: history)
  private var pastIsfq = [Int16](repeating: 0, count: order)
  private var oldLag: Int16 = 64
  private var firstFrame = true
  private var gainThreshold: Int32 = 0
  private var tiltCode: Int16 = 0
  private var dispState: Int16 = 0
  private var dispCodeGain: Int16 = 0
  private var dispPitchGains = [Int16](repeating: 0, count: 6)
  private var qOld: Int16 = 8
  private var qSubframes = [Int16](repeating: 8, count: 4)

  // Gain decoding and concealment.
  private var pastEnergy = [Int16](repeating: -14336, count: 4)
  private var pastPitchGain: Int16 = 0
  private var pastCodeGain: Int16 = 0
  private var prevCodeGain: Int16 = 0
  private var pitchGains = [Int16](repeating: 0, count: 5)
  private var codeGains = [Int16](repeating: 0, count: 5)
  /// Pitch gains of good frames only (for lag concealment).
  private var goodPitchGains = [Int16](repeating: 0, count: 5)

  private var upsampleMemory = [Int16](repeating: 0, count: 24)
  private var hp50 = [Int16](repeating: 0, count: 6)
  private var hp400 = [Int16](repeating: 0, count: 6)
  private var bandMemory = [Int16](repeating: 0, count: 30)
  private var lowPassMemory = [Int16](repeating: 0, count: 30)
  private var lagHistory = [Int16](repeating: 64, count: 5)
  private var ispOld = AmrWbTables.ispStart
  private var isfOld = AmrWbTables.isfStart
  private var isfHistory = AmrWbTables.isfStart + AmrWbTables.isfStart + AmrWbTables.isfStart
  private var deemphasis: Int16 = 0
  private var lagSeed: Int16 = 21845
  private var noiseSeed: Int16 = 21845
  private var highBandSeed: Int16 = 21845
  private var badState: Int16 = 0
  private var prevBad = false
  private var highSynMemory = [Int16](repeating: 0, count: 20)
  private var synHigh = [Int16](repeating: 0, count: order)
  private var synLow = [Int16](repeating: 0, count: order)
  private var vadHistory: Int16 = 0

  private var cn = ComfortNoise()

  /// The comfort noise generator's state (TS 26.192).
  private struct ComfortNoise {
    var sinceLastSid: Int16 = 0
    var sidPeriodInverse: Int16 = 1 << 13
    var logEnergy: Int16 = 3500
    var oldLogEnergy: Int16 = 3500
    var seed: Int16 = 21845
    var historyAt = 0
    var isf = AmrWbTables.isfStart
    var isfOld = AmrWbTables.isfStart
    var isfHistory = [Int16](repeating: 0, count: 8 * 16)
    var logEnergyHistory = [Int16](repeating: 3500 >> 3, count: 8)
    var hangoverCount: Int16 = 7
    var elapsed: Int16 = 32767
    var sidFrame = false
    var validData = false
    var hangoverAdded = false
    var state = AmrSynthesisState.speech
    var dataUpdated = false
    var ditherSeed: Int16 = 21845
    var dither = false
    var vadHistory: Int16 = 0

    init() {
      for k in 0..<8 { isfHistory.replaceSubrange((k * 16)..<(k * 16 + 16), with: AmrWbTables.isfStart) }
    }
  }

  // MARK: Reset

  func reset() {
    resetCore()
    pastEnergy = [Int16](repeating: -14336, count: 4)
    pastPitchGain = 0
    pastCodeGain = 0
    prevCodeGain = 0
    pitchGains = [Int16](repeating: 0, count: 5)
    codeGains = [Int16](repeating: 0, count: 5)
    goodPitchGains = [Int16](repeating: 0, count: 5)
    upsampleMemory = [Int16](repeating: 0, count: 24)
    hp50 = [Int16](repeating: 0, count: 6)
    hp400 = [Int16](repeating: 0, count: 6)
    bandMemory = [Int16](repeating: 0, count: 30)
    lowPassMemory = [Int16](repeating: 0, count: 30)
    lagHistory = [Int16](repeating: 64, count: 5)
    ispOld = AmrWbTables.ispStart
    isfOld = AmrWbTables.isfStart
    isfHistory = AmrWbTables.isfStart + AmrWbTables.isfStart + AmrWbTables.isfStart
    deemphasis = 0
    lagSeed = 21845
    noiseSeed = 21845
    highBandSeed = 21845
    badState = 0
    prevBad = false
    highSynMemory = [Int16](repeating: 0, count: 20)
    synHigh = [Int16](repeating: 0, count: Self.order)
    synLow = [Int16](repeating: 0, count: Self.order)
    cn = ComfortNoise()
    vadHistory = 0
  }

  /// The part of the reset comfort noise frames do every frame.
  private func resetCore() {
    oldExc = [Int16](repeating: 0, count: Self.history)
    pastIsfq = [Int16](repeating: 0, count: Self.order)
    oldLag = 64
    firstFrame = true
    gainThreshold = 0
    tiltCode = 0
    dispState = 0
    dispCodeGain = 0
    dispPitchGains = [Int16](repeating: 0, count: 6)
    qOld = 8
    qSubframes = [Int16](repeating: 8, count: 4)
  }

  // MARK: Frame

  /// One frame of 320 samples at 16 kHz. [mode] is the speech mode (the last one for SID and empty
  /// frames); [bits] the parameter bits in parameter order.
  func decode(mode: Int, kind: AmrFrameKind, bits: [UInt8]) -> [Int16] {
    var reader = BitReader(bits: bits)
    var out = [Int16](repeating: 0, count: Self.frameLength)
    let nbits = Self.modeBits[max(0, min(mode, 8))]
    let state = receiveState(kind)
    var exc2 = [Int16](repeating: 0, count: Self.core)
    var isf = [Int16](repeating: 0, count: Self.order)
    if state != .speech { comfortNoise(state: state, excitation: &exc2, isf: &isf, reader: &reader) }

    let bad = kind == .speechBad || kind == .noData || kind == .speechLost
    let unusable = kind == .noData || kind == .speechLost
    badState = bad ? min(badState + 1, 6) : down(badState, 1)
    if cn.state == .comfortNoise {
      badState = 5
      prevBad = false
    } else if cn.state == .comfortNoiseMuted {
      badState = 5
      prevBad = true
    }

    if state == .speech {
      let vad = reader.read(1)
      if !bad {
        if vad == 0 {
          vadHistory = plus(vadHistory, 1)
          cn.vadHistory = plus(cn.vadHistory, 1)
        } else {
          vadHistory = 0
          cn.vadHistory = 0
        }
      } else if cn.vadHistory > 0 {
        cn.vadHistory = plus(cn.vadHistory, 1)
      }
    }

    if state != .speech {
      let a = ispToLpc(isfToIsp(isf), order: Self.order, adaptive: true)
      let oldIsf = isfOld
      for sub in 0..<4 {
        let w = Self.interpolation[sub]
        let hfIsf = (0..<Self.order).map { i in rounded(acc(wide(oldIsf[i], minus(32767, w)), isf[i], w)) }
        var e = Array(exc2[(sub * Self.subframe)..<((sub + 1) * Self.subframe)])
        synthesize(a, 0, &e, q: 0, into: &out, sub * 80, correction: 1, hfIsf: hfIsf, nbits: nbits, speech: false, bad: bad)
      }
      resetCore()
      isfOld = isf
      prevBad = bad
      cn.state = state
      return out
    }

    // Speech.
    var exc = oldExc + [Int16](repeating: 0, count: Self.core + 1)
    let base = Self.history
    if nbits <= 132 {
      let ind = [reader.read(8), reader.read(8), reader.read(7), reader.read(7), reader.read(6)]
      isf = decodeIsf(ind, small: true, bad: bad)
    } else {
      let ind = [reader.read(8), reader.read(8), reader.read(6), reader.read(7), reader.read(7), reader.read(5), reader.read(5)]
      isf = decodeIsf(ind, small: false, bad: bad)
    }
    let ispNew = isfToIsp(isf)
    if firstFrame {
      firstFrame = false
      ispOld = ispNew
    }
    var az = [Int16](repeating: 0, count: 4 * (Self.order + 1))
    for k in 0..<3 {
      let newWeight = Self.interpolation[k]
      let oldWeight = plus(minus(32767, newWeight), 1)
      let isp = (0..<Self.order).map { i in rounded(acc(wide(ispOld[i], oldWeight), ispNew[i], newWeight)) }
      az.replaceSubrange((k * 17)..<(k * 17 + 17), with: ispToLpc(isp, order: Self.order, adaptive: false))
    }
    az.replaceSubrange(51..<68, with: ispToLpc(ispNew, order: Self.order, adaptive: false))
    ispOld = ispNew

    // Stability of the ISFs (less smoothing of the code gain when they move).
    var distance: Int32 = 0
    for i in 0..<(Self.order - 1) {
      let d = minus(isf[i], isfOld[i])
      distance = acc(distance, d, d)
    }
    var stability = high(up32(distance, 8))
    stability = frac(stability, 26214)
    stability = minus(20480, stability)
    stability = up(stability, 1)
    if stability < 0 { stability = 0 }
    let oldIsf = isfOld
    isfOld = isf

    var minLag: Int16 = 0
    var qNew: Int16 = 0
    var code = [Int16](repeating: 0, count: Self.subframe)
    for sub in 0..<4 {
      let start = sub * Self.subframe
      let absolute = sub == 0 || (sub == 2 && nbits > 132)
      var lag: Int16, lagFrac: Int16
      if absolute {
        if nbits <= 177 {
          let index = reader.read(8)
          if index < 116 {
            lag = 34 + (index >> 1)
            lagFrac = (index - 2 * (lag - 34)) * 2
          } else {
            lag = index - 24
            lagFrac = 0
          }
        } else {
          let index = reader.read(9)
          if index < 376 {
            lag = 34 + (index >> 2)
            lagFrac = index - 4 * (lag - 34)
          } else if index < 440 {
            let i = index - 376
            lag = 128 + (i >> 1)
            lagFrac = (i - 2 * (lag - 128)) * 2
          } else {
            lag = index - 280
            lagFrac = 0
          }
        }
        minLag = max(lag - 8, 34)
        if minLag + 15 > Int16(Self.maxLag) { minLag = Int16(Self.maxLag) - 15 }
      } else if nbits <= 177 {
        let index = reader.read(5)
        lag = minLag + (index >> 1)
        lagFrac = (index - 2 * (lag - minLag)) * 2
      } else {
        let index = reader.read(6)
        lag = minLag + (index >> 2)
        lagFrac = index - 4 * (lag - minLag)
      }
      if bad {
        lag = concealLag(lag, unusable: unusable)
        lagFrac = 0
      }
      predictLongTerm(&exc, at: base + start, lag: lag, frac: lagFrac)

      let select = unusable ? 1 : (nbits <= 177 ? 0 : reader.read(1))
      if select == 0 {
        // Low-pass the adaptive vector (0.18, 0.64, 0.18).
        for i in 0..<Self.subframe {
          var s = wide(5898, exc[base + start + i - 1])
          s = acc(s, 20972, exc[base + start + i])
          s = acc(s, 5898, exc[base + start + i + 1])
          code[i] = rounded(s)
        }
        for i in 0..<Self.subframe { exc[base + start + i] = code[i] }
      }

      if unusable {
        for i in 0..<Self.subframe { code[i] = down(random(&noiseSeed), 3) }
      } else {
        code = readCodebook(&reader, nbits: nbits)
      }
      var tilt: Int16 = 0
      preEmphasize(&code, tiltCode, &tilt)
      var sharpLag = lag
      if lagFrac > 2 { sharpLag += 1 }
      if sharpLag < Int16(Self.subframe) {
        for i in Int(sharpLag)..<Self.subframe {
          code[i] = rounded(acc(Int32(code[i]) << 16, code[i - Int(sharpLag)], 27853))
        }
      }

      let gainIndex = reader.read(nbits <= 177 ? 6 : 7)
      let (gainPitch, decodedGain) = decodeGains(index: gainIndex, large: nbits > 177, code: code, bad: bad,
                                                unusable: unusable)

      // Scale the excitation so the code contribution fills 16 bits.
      var qLimit = qSubframes.min() ?? 8
      if qLimit > 8 { qLimit = 8 }
      qNew = 0
      var codeGain32 = decodedGain
      var g = codeGain32
      while g < 0x0800_0000, qNew < qLimit {
        g = up32(g, 1)
        qNew += 1
      }
      var gainCode = rounded(g)
      scale(&exc, from: base + start - Self.history, count: Self.history + Self.subframe, by: Int(minus(qNew, qOld)))
      qOld = qNew

      if !bad {
        lagHistory.removeLast()
        lagHistory.insert(lag, at: 0)
        oldLag = lag
      }

      var exc2 = Array(exc[(base + start)..<(base + start + Self.subframe)])
      scale(&exc2, from: 0, count: Self.subframe, by: -3)
      var pitchSharp: Int16 = 0
      var excP = [Int16](repeating: 0, count: Self.subframe)
      if nbits <= 177 {
        pitchSharp = up(gainPitch, 1)
        if pitchSharp > 16384 {
          for i in 0..<Self.subframe {
            excP[i] = rounded(down32(wide(frac(exc2[i], pitchSharp), gainPitch), 1))
          }
        }
      }
      let voicing = voiceFactor(exc2, qExc: -3, gainPitch: gainPitch, code: code, gainCode: gainCode)
      tiltCode = plus(down(voicing, 2), 8192)

      exc2 = Array(exc[(base + start)..<(base + start + Self.subframe)])
      for i in 0..<Self.subframe {
        var s = up32(wide(code[i], gainCode), 5)
        s = acc(s, exc[base + start + i], gainPitch)
        exc[base + start + i] = rounded(up32(s, 1))
      }
      var peak: Int16 = 1
      for i in 0..<Self.subframe { peak = max(peak, abs16(exc[base + start + i])) }
      qSubframes.removeLast()
      qSubframes.insert(minus(plus(Int16(headroom16(peak)), qNew), 1), at: 0)

      var (gHi, gLo) = split(codeGain32)
      disperse(gainCode: gHi, gainPitch: gainPitch, code: &code, level: nbits <= 132 ? 0 : (nbits <= 177 ? 1 : 2))

      // Noise enhancer: smooth the code gain in stationary unvoiced parts.
      let factor = frac(stability, minus(16384, down(voicing, 1)))
      var threshold = codeGain32
      if threshold < gainThreshold {
        threshold = plus32(threshold, times(gHi, gLo, 6226))
        if threshold > gainThreshold { threshold = gainThreshold }
      } else {
        threshold = times(gHi, gLo, 27536)
        if threshold < gainThreshold { threshold = gainThreshold }
      }
      gainThreshold = threshold
      codeGain32 = times(gHi, gLo, minus(32767, factor))
      (gHi, gLo) = split(threshold)
      codeGain32 = plus32(codeGain32, times(gHi, gLo, factor))

      // Pitch enhancer: a voicing-dependent high-pass on the code.
      let enhance = plus(down(voicing, 3), 4096)
      var code2 = [Int16](repeating: 0, count: Self.subframe)
      code2[0] = rounded(dec(Int32(code[0]) << 16, code[1], enhance))
      for i in 1..<(Self.subframe - 1) {
        var s = dec(Int32(code[i]) << 16, code[i + 1], enhance)
        s = dec(s, code[i - 1], enhance)
        code2[i] = rounded(s)
      }
      code2[63] = rounded(dec(Int32(code[63]) << 16, code[62], enhance))

      gainCode = rounded(up32(codeGain32, Int(qNew)))
      for i in 0..<Self.subframe {
        var s = up32(wide(code2[i], gainCode), 5)
        s = acc(s, exc2[i], gainPitch)
        exc2[i] = rounded(up32(s, 1))
      }
      if nbits <= 177, pitchSharp > 16384 {
        for i in 0..<Self.subframe { excP[i] = plus(excP[i], exc2[i]) }
        matchEnergy(of: exc2, &excP)
        exc2 = excP
      }

      var hfIsf = [Int16](repeating: 0, count: 20)
      if nbits <= 132 {
        let w = Self.interpolation[sub]
        for i in 0..<Self.order { hfIsf[i] = rounded(acc(wide(oldIsf[i], minus(32767, w)), isf[i], w)) }
      } else {
        for i in 0..<4 { highSynMemory[i] = 0 }
      }
      let correction = nbits >= 477 ? reader.read(4) : 0
      synthesize(az, sub * 17, &exc2, q: qNew, into: &out, sub * 80, correction: correction, hfIsf: hfIsf, nbits: nbits,
                 speech: true, bad: bad)
    }
    oldExc = Array(exc[Self.core..<(Self.core + Self.history)])
    var frameExc = Array(exc[base..<(base + Self.core)])
    scale(&frameExc, from: 0, count: Self.core, by: -Int(qNew))
    recordActivity(isf: isf, excitation: frameExc)
    cn.state = state
    prevBad = bad
    return out
  }

  // MARK: Parameters

  struct BitReader {
    let bits: [UInt8]
    var at = 0

    mutating func read(_ n: Int) -> Int16 {
      var v: Int16 = 0
      for _ in 0..<n {
        v = (v << 1) | Int16(at < bits.count ? bits[at] : 0)
        at += 1
      }
      return v
    }
  }

  // MARK: ISF

  private func decodeIsf(_ ind: [Int16], small: Bool, bad: Bool) -> [Int16] {
    var isf = [Int16](repeating: 0, count: Self.order)
    if !bad {
      let i0 = Int(ind[0]) * 9, i1 = Int(ind[1]) * 7
      for i in 0..<9 { isf[i] = AmrWbTables.stage1Low[i0 + i] }
      for i in 0..<7 { isf[9 + i] = AmrWbTables.stage1High[i1 + i] }
      func add(_ book: [Int16], _ index: Int16, width: Int, at: Int) {
        let o = Int(index) * width
        for i in 0..<width { isf[at + i] = plus(isf[at + i], book[o + i]) }
      }
      if small {
        add(AmrWbTables.stage2SmallPart1, ind[2], width: 5, at: 0)
        add(AmrWbTables.stage2SmallPart2, ind[3], width: 4, at: 5)
        add(AmrWbTables.stage2SmallPart3, ind[4], width: 7, at: 9)
      } else {
        add(AmrWbTables.stage2Part1, ind[2], width: 3, at: 0)
        add(AmrWbTables.stage2Part2, ind[3], width: 3, at: 3)
        add(AmrWbTables.stage2Part3, ind[4], width: 3, at: 6)
        add(AmrWbTables.stage2Part4, ind[5], width: 3, at: 9)
        add(AmrWbTables.stage2Part5, ind[6], width: 4, at: 12)
      }
      for i in 0..<Self.order {
        let residual = isf[i]
        isf[i] = plus(residual, AmrWbTables.isfMean[i])
        isf[i] = plus(isf[i], frac(10923, pastIsfq[i]))
        pastIsfq[i] = residual
      }
      for i in 0..<Self.order {
        isfHistory[32 + i] = isfHistory[16 + i]
        isfHistory[16 + i] = isfHistory[i]
        isfHistory[i] = isf[i]
      }
    } else {
      var reference = [Int16](repeating: 0, count: Self.order)
      for i in 0..<Self.order {
        var s = wide(AmrWbTables.isfMean[i], 8192)
        for k in 0..<3 { s = acc(s, isfHistory[k * 16 + i], 8192) }
        reference[i] = rounded(s)
      }
      for i in 0..<Self.order { isf[i] = plus(frac(29491, isfOld[i]), frac(3277, reference[i])) }
      for i in 0..<Self.order {
        let predicted = plus(reference[i], frac(pastIsfq[i], 10923))
        pastIsfq[i] = down(minus(isf[i], predicted), 1)
      }
    }
    keepApart(&isf, gap: 128)
    return isf
  }

  /// Pushes each ISF but the last at least [gap] above the previous one.
  private func keepApart(_ isf: inout [Int16], gap: Int16) {
    var floor = gap
    for i in 0..<(isf.count - 1) {
      if isf[i] < floor { isf[i] = floor }
      floor = plus(isf[i], gap)
    }
  }

  /// ISF → ISP (cosine domain); the last ISF is stored at half scale.
  private func isfToIsp(_ isf: [Int16]) -> [Int16] {
    var isp = isf
    isp[isp.count - 1] = up(isf[isf.count - 1], 1)
    let grid = AmrWbTables.cosine
    for i in 0..<isp.count {
      let index = max(0, min(Int(isp[i] >> 7), 127))
      let offset = isp[i] & 0x7F
      isp[i] = plus(grid[index], low(down32(wide(minus(grid[index + 1], grid[index]), offset), 8)))
    }
    return isp
  }

  /// A(z) of an ISP vector (Q12). [adaptive] rescales when the coefficients would overflow.
  private func ispToLpc(_ isp: [Int16], order m: Int, adaptive: Bool) -> [Int16] {
    let nc = m / 2
    var f1 = [Int32](repeating: 0, count: nc + 1)
    var f2 = [Int32](repeating: 0, count: nc)
    if nc > 8 {
      polynomial(isp, from: 0, count: nc, wideScale: true, &f1)
      for i in 0...nc { f1[i] = up32(f1[i], 2) }
      polynomial(isp, from: 1, count: nc - 1, wideScale: true, &f2)
      for i in 0..<nc { f2[i] = up32(f2[i], 2) }
    } else {
      polynomial(isp, from: 0, count: nc, wideScale: false, &f1)
      polynomial(isp, from: 1, count: nc - 1, wideScale: false, &f2)
    }
    if nc - 1 > 1 {
      for i in stride(from: nc - 1, to: 1, by: -1) { f2[i] = minus32(f2[i], f2[i - 2]) }
    }
    let last = isp[m - 1]
    for i in 0..<nc {
      var (hi, lo) = split(f1[i])
      f1[i] = plus32(f1[i], times(hi, lo, last))
      (hi, lo) = split(f2[i])
      f2[i] = minus32(f2[i], times(hi, lo, last))
    }
    var a = [Int16](repeating: 0, count: m + 1)
    a[0] = 4096
    var peak: Int32 = 1
    for i in 1..<nc {
      let j = m - i
      var t = plus32(f1[i], f2[i])
      peak |= abs32(t)
      a[i] = low(down32Rounded(t, 12))
      t = minus32(f1[i], f2[i])
      peak |= abs32(t)
      a[j] = low(down32Rounded(t, 12))
    }
    var q = adaptive ? 4 - headroom32(peak) : 0
    var shift = 12
    if q > 0 {
      shift = 12 + q
      for i in 1..<nc {
        let j = m - i
        a[i] = low(down32Rounded(plus32(f1[i], f2[i]), shift))
        a[j] = low(down32Rounded(minus32(f1[i], f2[i]), shift))
      }
      a[0] = down(a[0], q)
    } else {
      q = 0
    }
    let (hi, lo) = split(f1[nc])
    a[nc] = low(down32Rounded(plus32(f1[nc], times(hi, lo, last)), shift))
    a[m] = downRounded(last, 3 + q)
    return a
  }

  /// The polynomial with roots at every other ISP from [from] ([count] of them), in Q23
  /// (Q21 for the 20th-order high band, the caller scales back).
  private func polynomial(_ isp: [Int16], from: Int, count n: Int, wideScale: Bool, _ f: inout [Int32]) {
    f[0] = wide(4096, wideScale ? 256 : 1024)
    f[1] = wide(isp[from], wideScale ? -64 : -256)
    guard n >= 2 else { return }
    for i in 2...n {
      let q = isp[from + 2 * (i - 1)]
      f[i] = f[i - 2]
      for j in stride(from: i, to: 1, by: -1) {
        let (hi, lo) = split(f[j - 1])
        let t = up32(times(hi, lo, q), 1)
        f[j] = minus32(f[j], t)
        f[j] = plus32(f[j], f[j - 2])
      }
      f[1] = dec(f[1], q, wideScale ? 64 : 256)
    }
  }

  // MARK: Pitch

  /// Lag concealment for bad frames from the recent lags and gains.
  private func concealLag(_ received: Int16, unusable: Bool) -> Int16 {
    let lastGain = goodPitchGains[4], secondLastGain = goodPitchGains[3]
    let lastLag = lagHistory[0]
    let minLag = lagHistory.min() ?? 0, maxLag = lagHistory.max() ?? 0
    let minGain = goodPitchGains.min() ?? 0
    var spread = minus(maxLag, minLag)
    var lag = received

    func randomized() -> Int16 {
      var sorted = lagHistory
      // Insertion sort, as the standard does it.
      for i in 0..<sorted.count {
        let x = sorted[i]
        var k = i - 1
        while k >= 0, x < sorted[k] {
          sorted[k + 1] = sorted[k]
          k -= 1
        }
        sorted[k + 1] = x
      }
      spread = minus(sorted[4], sorted[2])
      if spread > 40 { spread = 40 }
      let d = random(&lagSeed)
      let jitter = frac(down(spread, 1), d)
      let sum = plus(plus(sorted[2], sorted[3]), sorted[4])
      return plus(frac(sum, 10923), jitter)
    }

    if unusable {
      if minGain > 8192, spread < 10 {
        lag = oldLag
      } else if lastGain > 8192, secondLastGain > 8192 {
        lag = lagHistory[0]
      } else {
        lag = randomized()
      }
      lag = max(min(lag, maxLag), minLag)
      return lag
    }
    var mean: Int16 = 0
    for v in lagHistory { mean = plus(mean, v) }
    mean = frac(mean, 6554)
    let overMax = minus(lag, maxLag)
    let fromLast = minus(lag, lastLag)
    if spread < 10, lag > minus(minLag, 5), overMax < 5 { return lag }
    if lastGain > 8192, secondLastGain > 8192, plus(fromLast, 10) > 0, fromLast < 10 { return lag }
    if minGain < 6554, lastGain == minGain, lag > minLag, lag < maxLag { return lag }
    if spread < 70, lag > minLag, lag < maxLag { return lag }
    if lag > mean, lag < maxLag { return lag }
    if minGain > 8192, spread < 10 {
      lag = lagHistory[0]
    } else if lastGain > 8192, secondLastGain > 8192 {
      lag = lagHistory[0]
    } else {
      lag = randomized()
    }
    return max(min(lag, maxLag), minLag)
  }

  /// The adaptive codebook vector at a quarter-sample lag (65 samples, written in place).
  private func predictLongTerm(_ exc: inout [Int16], at start: Int, lag: Int16, frac: Int16) {
    let filter = AmrWbTables.interpolation
    var phase = -Int(frac)
    var x = start - Int(lag)
    if phase < 0 {
      phase += 4
      x -= 1
    }
    x -= 15
    for j in 0...Self.subframe {
      var s: Int32 = 0
      var k = 3 - phase
      for i in 0..<32 {
        s = acc(s, exc[x + j + i], filter[k])
        k += 4
      }
      exc[start + j] = rounded(up32(s, 1))
    }
  }

  // MARK: Algebraic codebook

  private func readCodebook(_ r: inout BitReader, nbits: Int) -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    if nbits <= 132 {
      let index = Int(r.read(12))
      let p0 = (index >> 5) & 0x3E, p1 = ((index & 0x1F) << 1) + 1
      code[p0] = (index >> 6) & 32 == 0 ? 512 : -512
      code[p1] = index & 32 == 0 ? 512 : -512
      return code
    }
    var words = [Int](repeating: 0, count: 8)
    let layout: [Int]
    switch nbits {
    case 177: layout = [5, 5, 5, 5]
    case 253: layout = [9, 9, 9, 9]
    case 285: layout = [13, 13, 9, 9]
    case 317: layout = [13, 13, 13, 13]
    case 365: layout = [2, 2, 2, 2, 14, 14, 14, 14]
    case 397: layout = [10, 10, 2, 2, 10, 10, 14, 14]
    default: layout = [11, 11, 11, 11, 11, 11, 11, 11]
    }
    for (k, w) in layout.enumerated() { words[k] = Int(r.read(w)) }
    for track in 0..<4 {
      var pos: [Int]
      switch nbits {
      case 177: pos = onePulse(words[track], 4, 0)
      case 253: pos = twoPulses(words[track], 4, 0)
      case 285: pos = track < 2 ? threePulses(words[track], 4, 0) : twoPulses(words[track], 4, 0)
      case 317: pos = threePulses(words[track], 4, 0)
      case 365: pos = fourPulses((words[track] << 14) + words[track + 4], 4, 0)
      case 397:
        pos = track < 2 ? fivePulses((words[track] << 10) + words[track + 4], 4, 0)
          : fourPulses((words[track] << 14) + words[track + 4], 4, 0)
      default: pos = sixPulses((words[track] << 11) + words[track + 4], 4, 0)
      }
      for p in pos {
        let i = ((p & 15) << 2) + track
        code[i] = p & 16 == 0 ? plus(code[i], 512) : minus(code[i], 512)
      }
    }
    return code
  }

  // Joint pulse position codes: a pulse is a 4-bit position plus a sign bit (16).

  private func onePulse(_ index: Int, _ n: Int, _ offset: Int) -> [Int] {
    var p = (index & ((1 << n) - 1)) + offset
    if (index >> n) & 1 == 1 { p += 16 }
    return [p]
  }

  private func twoPulses(_ index: Int, _ n: Int, _ offset: Int) -> [Int] {
    let mask = (1 << n) - 1
    var p1 = ((index >> n) & mask) + offset
    var p2 = (index & mask) + offset
    let sign = (index >> (2 * n)) & 1
    if p2 < p1 {
      if sign == 1 { p1 += 16 } else { p2 += 16 }
    } else if sign == 1 {
      p1 += 16
      p2 += 16
    }
    return [p1, p2]
  }

  private func threePulses(_ index: Int, _ n: Int, _ offset: Int) -> [Int] {
    var j = offset
    if (index >> (2 * n - 1)) & 1 != 0 { j += 1 << (n - 1) }
    var out = twoPulses(index & ((1 << (2 * n - 1)) - 1), n - 1, j)
    out += onePulse((index >> (2 * n)) & ((1 << (n + 1)) - 1), n, offset)
    return out
  }

  private func fourPulsesSigned(_ index: Int, _ n: Int, _ offset: Int) -> [Int] {
    var j = offset
    if (index >> (2 * n - 1)) & 1 != 0 { j += 1 << (n - 1) }
    var out = twoPulses(index & ((1 << (2 * n - 1)) - 1), n - 1, j)
    out += twoPulses((index >> (2 * n)) & ((1 << (2 * n + 1)) - 1), n, offset)
    return out
  }

  private func fourPulses(_ index: Int, _ n: Int, _ offset: Int) -> [Int] {
    let n1 = n - 1
    let j = offset + (1 << n1)
    switch (index >> (4 * n - 2)) & 3 {
    case 0:
      return (index >> (4 * n1 + 1)) & 1 == 0 ? fourPulsesSigned(index, n1, offset) : fourPulsesSigned(index, n1, j)
    case 1:
      return onePulse(index >> (3 * n1 + 1), n1, offset) + threePulses(index, n1, j)
    case 2:
      return twoPulses(index >> (2 * n1 + 1), n1, offset) + twoPulses(index, n1, j)
    default:
      return threePulses(index >> (n1 + 1), n1, offset) + onePulse(index, n1, j)
    }
  }

  private func fivePulses(_ index: Int, _ n: Int, _ offset: Int) -> [Int] {
    let n1 = n - 1
    let j = offset + (1 << n1)
    let rest = index >> (2 * n + 1)
    let first = (index >> (5 * n - 1)) & 1 == 0 ? threePulses(rest, n1, offset) : threePulses(rest, n1, j)
    return first + twoPulses(index, n, offset)
  }

  private func sixPulses(_ index: Int, _ n: Int, _ offset: Int) -> [Int] {
    let n1 = n - 1
    let j = offset + (1 << n1)
    var offsetA = j, offsetB = j
    if (index >> (6 * n - 5)) & 1 == 0 { offsetA = offset } else { offsetB = offset }
    switch (index >> (6 * n - 4)) & 3 {
    case 0: return fivePulses(index >> n, n1, offsetA) + onePulse(index, n1, offsetA)
    case 1: return fivePulses(index >> n, n1, offsetA) + onePulse(index, n1, offsetB)
    case 2: return fourPulses(index >> (2 * n1 + 1), n1, offsetA) + twoPulses(index, n1, offsetB)
    default: return threePulses(index >> (3 * n1 + 1), n1, offset) + threePulses(index, n1, j)
    }
  }

  // MARK: Gains

  private func median5(_ v: [Int16]) -> Int16 { v.sorted()[2] }

  private func decodeGains(index: Int16, large: Bool, code: [Int16], bad: Bool, unusable: Bool) -> (Int16, Int32) {
    var (energy, e) = normalizedDot(code, code, Self.subframe)
    e = minus(e, 24)
    inverseSqrtNormalized(&energy, &e)
    let innovation = high(up32(energy, Int(e) - 3))

    if bad {
      pastPitchGain = min(median5(pitchGains), 15565)
      let pitchDown: [Int16] = unusable ? [32767, 31130, 29491, 24576, 7537, 1638, 328]
        : [32767, 32113, 31457, 24576, 7537, 1638, 328]
      let codeDown: [Int16] = unusable ? [32767, 16384, 8192, 8192, 8192, 4915, 3277]
        : [32767, 32113, 32113, 32113, 32113, 32113, 22938]
      let gainPitch = frac(pitchDown[Int(badState)], pastPitchGain)
      let m = median5(codeGains)
      pastCodeGain = vadHistory > 2 ? m : frac(codeDown[Int(badState)], m)
      var s = wide(pastEnergy[0], 8192)
      for k in 1..<4 { s = acc(s, pastEnergy[k], 8192) }
      var q = minus(high(s), 3072)
      if q < -14336 { q = -14336 }
      pastEnergy.removeLast()
      pastEnergy.insert(q, at: 0)
      codeGains.removeFirst()
      codeGains.append(pastCodeGain)
      pitchGains.removeFirst()
      pitchGains.append(pastPitchGain)
      return (gainPitch, wide(pastCodeGain, innovation))
    }

    var s = Int32(30) << 24
    let weights: [Int16] = [4096, 3277, 2458, 1638]
    for k in 0..<4 { s = acc(s, weights[k], pastEnergy[k]) }
    let predicted = high(s)
    s = down32(wide(predicted, 5443), 8)
    var (expG, fracG) = split(s)
    let g0 = low(pow2Of(14, fracG))
    expG = minus(expG, 14)
    let table = large ? AmrWbTables.jointGain7 : AmrWbTables.jointGain6
    let at = max(0, min(Int(index), table.count / 2 - 1)) * 2
    let gainPitch = table[at]
    let g = table[at + 1]
    var codeGain = up32(wide(g, g0), Int(expG) + 4)
    if prevBad {
      let limit = wide(prevCodeGain, 5120)
      if codeGain > limit, codeGain > 6_553_600 { codeGain = limit }
    }
    pastCodeGain = rounded(up32(codeGain, 3))
    pastPitchGain = gainPitch
    prevCodeGain = pastCodeGain
    codeGains.removeFirst()
    codeGains.append(pastCodeGain)
    pitchGains.removeFirst()
    pitchGains.append(pastPitchGain)
    goodPitchGains.removeFirst()
    goodPitchGains.append(pastPitchGain)
    let (hi, lo) = split(codeGain)
    codeGain = up32(times(hi, lo, innovation), 3)
    var (le, lf) = log2Of(Int32(g))
    le = minus(le, 11)
    let q = low(down32(times(le, lf, 24660), 3))
    pastEnergy.removeLast()
    pastEnergy.insert(q, at: 0)
    return (gainPitch, codeGain)
  }

  /// Voicing: (E_pitch − E_code) / (E_pitch + E_code) in Q15.
  private func voiceFactor(_ exc: [Int16], qExc: Int16, gainPitch: Int16, code: [Int16], gainCode: Int16) -> Int16 {
    var (e1v, e1) = normalizedDot(exc, exc, Self.subframe)
    var ener1 = high(e1v)
    e1 = minus(e1, plus(qExc, qExc))
    let p = wide(gainPitch, gainPitch)
    let shift = headroom32(p)
    ener1 = frac(ener1, high(up32(p, shift)))
    e1 = minus(minus(e1, Int16(shift)), 10)
    let (e2v, e2raw) = normalizedDot(code, code, Self.subframe)
    var ener2 = high(e2v)
    let s2 = headroom16(gainCode)
    var t = up(gainCode, s2)
    t = frac(t, t)
    ener2 = frac(ener2, t)
    let e2 = minus(e2raw, Int16(2 * s2))
    let d = minus(e1, e2)
    if d >= 0 {
      ener1 = down(ener1, 1)
      ener2 = down(ener2, Int(d) + 1)
    } else {
      ener1 = down(ener1, 1 - Int(d))
      ener2 = down(ener2, 1)
    }
    let num = minus(ener1, ener2)
    let den = plus(plus(ener1, ener2), 1)
    return num >= 0 ? ratio(num, den) : negated(ratio(negated(num), den))
  }

  // MARK: Excitation shaping

  /// Pre-emphasis 1 − µz⁻¹ in place (µ = the tilt of the last subframe).
  private func preEmphasize(_ x: inout [Int16], _ mu: Int16, _ memory: inout Int16) {
    let last = x[x.count - 1]
    for i in stride(from: x.count - 1, to: 0, by: -1) { x[i] = rounded(dec(Int32(x[i]) << 16, x[i - 1], mu)) }
    x[0] = rounded(dec(Int32(x[0]) << 16, memory, mu))
    memory = last
  }

  private func scale(_ x: inout [Int16], from start: Int, count: Int, by shift: Int) {
    for i in start..<(start + count) { x[i] = rounded(up32(Int32(x[i]) << 16, shift)) }
  }

  private func random(_ seed: inout Int16) -> Int16 {
    seed = Int16(truncatingIfNeeded: Int32(seed) * 31821 + 13849)
    return seed
  }

  /// Anti-sparseness for the low rates (level 0 strong, 1 medium, 2 off), adapted to the gains.
  private func disperse(gainCode: Int16, gainPitch: Int16, code: inout [Int16], level: Int16) {
    var state: Int16 = gainPitch < 9830 ? 0 : (gainPitch < 14746 ? 1 : 2)
    dispPitchGains.removeLast()
    dispPitchGains.insert(gainPitch, at: 0)
    if minus(minus(gainCode, dispCodeGain), up(dispCodeGain, 1)) > 0 {
      if state < 2 { state += 1 }
    } else {
      if dispPitchGains.filter({ $0 < 9830 }).count > 2 { state = 0 }
      if minus(state, dispState) > 1 { state -= 1 }
    }
    dispCodeGain = gainCode
    dispState = state
    state = plus(state, level)
    guard state < 2 else { return }
    let impulse = AmrWbTables.dispersion[Int(state)]
    var spread = [Int16](repeating: 0, count: 2 * Self.subframe)
    for i in 0..<Self.subframe where code[i] != 0 {
      for j in 0..<Self.subframe { spread[i + j] = plus(spread[i + j], fracRounded(code[i], impulse[j])) }
    }
    for i in 0..<Self.subframe { code[i] = plus(spread[i], spread[i + Self.subframe]) }
  }

  /// Scales [out] to the energy of [reference].
  private func matchEnergy(of reference: [Int16], _ out: inout [Int16]) {
    func energy(_ x: [Int16]) -> Int32 {
      var s: Int32 = 0
      for v in x {
        let q = down(v, 2)
        s = acc(s, q, q)
      }
      return s
    }
    var s = energy(out)
    if s == 0 { return }
    var e = headroom32(s) - 1
    let gainOut = rounded(up32(s, e))
    s = energy(reference)
    var g0: Int16 = 0
    if s != 0 {
      let i = headroom32(s)
      let gainIn = rounded(up32(s, i))
      e -= i
      var r = Int32(ratio(gainOut, gainIn))
      r = up32(r, 7)
      r = down32(r, e)
      g0 = rounded(up32(inverseSqrtWide(r), 9))
    }
    for i in 0..<out.count { out[i] = high(up32(wide(out[i], g0), 2)) }
  }

  // MARK: Synthesis

  /// One subframe: the 12.8 kHz core through 1/A(z), de-emphasis, 50 Hz high-pass and 5/4
  /// resampling, plus the generated 6.4-7 kHz band. Writes 80 samples at [outAt].
  private func synthesize(_ az: [Int16], _ azAt: Int, _ exc: inout [Int16], q qExc: Int16, into out: inout [Int16],
                          _ outAt: Int, correction: Int16, hfIsf: [Int16], nbits: Int, speech: Bool, bad: Bool) {
    let n = Self.subframe, m = Self.order
    let a = Array(az[azAt..<(azAt + m + 1)])

    // 1/A(z) in double precision.
    var hi = synHigh + [Int16](repeating: 0, count: n)
    var lo = synLow + [Int16](repeating: 0, count: n)
    let s0 = headroom16(a[0]) - 2
    let a0 = down(a[0], 4 + Int(qExc))
    for i in 0..<n {
      var s: Int32 = 0
      for j in 1...m { s = dec(s, lo[m + i - j], a[j]) }
      s = down32(s, 12)
      s = acc(s, exc[i], a0)
      for j in 1...m { s = dec(s, hi[m + i - j], a[j]) }
      s = up32(s, 3 + s0)
      hi[m + i] = high(s)
      s = down32(s, 4)
      lo[m + i] = low(dec(s, hi[m + i], 2048))
    }
    synHigh = Array(hi[n..<(n + m)])
    synLow = Array(lo[n..<(n + m)])

    // De-emphasis 1/(1 − 0.68z⁻¹) back to 16 bits.
    var synth = [Int16](repeating: 0, count: n)
    let fac = down(22282, 1)
    for i in 0..<n {
      var s = Int32(hi[m + i]) << 16
      s = acc(s, lo[m + i], 8)
      s = up32(s, 3)
      s = acc(s, i == 0 ? deemphasis : synth[i - 1], fac)
      s = up32(s, 1)
      synth[i] = rounded(s)
    }
    deemphasis = synth[n - 1]

    highPass(&synth, &hp50, b: [4053, -8106, 4053], a: [16211, -8021], shift: 2)
    // 12.8 → 16 kHz.
    var signal = upsampleMemory + synth
    let fir = AmrWbTables.upsample
    for j in 0..<80 {
      let pos = 4 * j
      let i = (pos * 6554) >> 15
      let phase = pos - 5 * i
      var s: Int32 = 0
      var k = 4 - phase
      for t in 0..<24 {
        s = acc(s, signal[i + 1 + t], fir[k])
        k += 5
      }
      out[outAt + j] = rounded(up32(s, 1))
    }
    upsampleMemory = Array(signal[n..<(n + 24)])
    signal = []

    // The high band: noise at the core's energy, shaped by the LP envelope.
    var hf = (0..<80).map { _ in down(random(&highBandSeed), 3) }
    scale(&exc, from: 0, count: n, by: -3)
    let q = minus(qExc, 3)
    let (eExcV, eExcRaw) = normalizedDot(exc, exc, n)
    let energyExc = high(eExcV)
    let expExc = minus(eExcRaw, plus(q, q))
    let (eHfV, eHfRaw) = normalizedDot(hf, hf, 80)
    var energyHf = high(eHfV)
    var e = eHfRaw
    if energyHf > energyExc {
      energyHf = down(energyHf, 1)
      e = plus(e, 1)
    }
    var g = Int32(ratio(energyHf, energyExc)) << 16
    e = minus(e, expExc)
    inverseSqrtNormalized(&g, &e)
    g = up32(g, Int(e) + 1)
    let hfGain = high(g)
    for i in 0..<80 { hf[i] = frac(hf[i], hfGain) }

    // Spectral tilt of the core (from its 400 Hz high-passed version) sets the band's level.
    highPass(&synth, &hp400, b: [915, -1830, 915], a: [29280, -14160], shift: 1, finalShift: 0)
    var r = Int32(1)
    for v in synth { r = acc(r, v, v) }
    let norm = headroom32(r)
    let r0 = high(up32(r, norm))
    r = 1
    for i in 1..<n { r = acc(r, synth[i], synth[i - 1]) }
    let r1 = high(up32(r, norm))
    let tilt = r1 > 0 ? ratio(r1, r0) : 0
    let gain1 = minus(32767, tilt)
    let gain2 = up(frac(minus(32767, tilt), 20480), 1)
    let (w1, w2): (Int16, Int16) = vadHistory > 0 ? (0, 32767) : (32767, 0)
    var level = plus(frac(w1, gain1), frac(w2, gain2))
    if level != 0 { level = plus(level, 1) }
    if level < 3277 { level = 3277 }
    if nbits >= 477, !bad {
      let c = AmrWbTables.highBandGain[Int(correction) & 15]
      for i in 0..<80 { hf[i] = up(frac(hf[i], c), 1) }
    } else {
      for i in 0..<80 { hf[i] = frac(hf[i], level) }
    }

    if nbits <= 132, speech {
      var ext = hfIsf
      extrapolate(&ext)
      let ha = ispToLpc(ext, order: 20, adaptive: false)
      let ap = weightedLpc(ha, 29491, order: 20)
      hf = filter(ap, order: 20, hf, memory: &highSynMemory, memoryAt: 0)
    } else {
      let ap = weightedLpc(a, 19661, order: m)
      hf = filter(ap, order: m, hf, memory: &highSynMemory, memoryAt: 4)
    }
    fir31(&hf, AmrWbTables.band6to7, &bandMemory, inputShift: 2)
    if nbits >= 477 { fir31(&hf, AmrWbTables.lowPass7, &lowPassMemory, inputShift: 0) }
    for i in 0..<80 { out[outAt + i] = plus(out[outAt + i], hf[i]) }
  }

  /// Second-order IIR in double precision (the 50 Hz and 400 Hz high-passes).
  private func highPass(_ x: inout [Int16], _ mem: inout [Int16], b: [Int16], a: [Int16], shift: Int,
                        finalShift: Int = 1) {
    var y2hi = mem[0], y2lo = mem[1], y1hi = mem[2], y1lo = mem[3], x0 = mem[4], x1 = mem[5]
    for i in 0..<x.count {
      let x2 = x1
      x1 = x0
      x0 = x[i]
      var s: Int32 = 16384
      s = acc(s, y1lo, a[0])
      s = acc(s, y2lo, a[1])
      s = down32(s, 15)
      s = acc(s, y1hi, a[0])
      s = acc(s, y2hi, a[1])
      s = acc(s, x0, b[0])
      s = acc(s, x1, b[1])
      s = acc(s, x2, b[2])
      s = up32(s, shift)
      y2hi = y1hi
      y2lo = y1lo
      (y1hi, y1lo) = split(s)
      x[i] = rounded(up32(s, finalShift))
    }
    mem = [y2hi, y2lo, y1hi, y1lo, x0, x1]
  }

  private func weightedLpc(_ a: [Int16], _ gamma: Int16, order m: Int) -> [Int16] {
    var out = a
    var f = gamma
    for i in 1..<m {
      out[i] = rounded(wide(a[i], f))
      f = rounded(wide(f, gamma))
    }
    out[m] = rounded(wide(a[m], f))
    return out
  }

  /// 1/A(z) over 80 samples with the memory at mem[memoryAt...].
  private func filter(_ a: [Int16], order m: Int, _ x: [Int16], memory: inout [Int16], memoryAt: Int) -> [Int16] {
    var y = Array(memory[memoryAt..<(memoryAt + m)]) + [Int16](repeating: 0, count: x.count)
    let s0 = headroom16(a[0]) - 2
    let a0 = down(a[0], 1)
    for i in 0..<x.count {
      var s = wide(x[i], a0)
      for j in 1...m { s = dec(s, a[j], y[m + i - j]) }
      y[m + i] = rounded(up32(s, 3 + s0))
    }
    for i in 0..<m { memory[memoryAt + i] = y[x.count + i] }
    return Array(y[m...])
  }

  private func fir31(_ x: inout [Int16], _ taps: [Int16], _ mem: inout [Int16], inputShift: Int) {
    var buf = mem + x.map { down($0, inputShift) }
    for i in 0..<x.count {
      var s: Int32 = 0
      for j in 0..<31 { s = acc(s, buf[i + j], taps[j]) }
      x[i] = rounded(s)
    }
    mem = Array(buf[x.count..<(x.count + 30)])
    buf = []
  }

  /// Extends the 16 ISFs of 6.60 kbit/s to a 20th-order set for the high band, as ISPs.
  private func extrapolate(_ isf: inout [Int16]) {
    let m = Self.order
    isf[19] = isf[m - 1]
    var diff = [Int16](repeating: 0, count: m - 2)
    for i in 1..<(m - 1) { diff[i - 1] = minus(isf[i], isf[i - 1]) }
    var s: Int32 = 0
    for i in 3..<(m - 1) { s = acc(s, diff[i - 1], 2731) }
    var mean = rounded(s)
    var peak: Int16 = 0
    for v in diff where v > peak { peak = v }
    let e = headroom16(peak)
    for i in 0..<diff.count { diff[i] = up(diff[i], e) }
    mean = up(mean, e)
    var corr = [Int32](repeating: 0, count: 3)
    for lagIndex in 0..<3 {
      for i in 7..<(m - 2) {
        let t2 = minus(diff[i], mean), t3 = minus(diff[i - 2 - lagIndex], mean)
        let (hi, lo) = split(wide(t2, t3))
        corr[lagIndex] = plus32(corr[lagIndex], times(hi, lo, hi, lo))
      }
    }
    var best = corr[0] > corr[1] ? 0 : 1
    if corr[2] > corr[best] { best = 2 }
    best += 1
    for i in (m - 1)..<19 { isf[i] = plus(isf[i - 1], minus(isf[i - 1 - best], isf[i - 2 - best])) }
    var top = plus(isf[4], isf[3])
    top = minus(isf[2], top)
    top = frac(top, 5461)
    top = plus(top, 20390)
    if top > 19456 { top = 19456 }
    top = minus(top, isf[m - 2])
    var span = minus(isf[18], isf[m - 2])
    let e2 = headroom16(span)
    let e1 = headroom16(top) - 1
    top = up(top, e1)
    span = up(span, e2)
    let coeff = ratio(top, span)
    let shift = e2 - e1
    var step = [Int16](repeating: 0, count: 4)
    for i in (m - 1)..<19 { step[i - (m - 1)] = up(frac(minus(isf[i], isf[i - 1]), coeff), shift) }
    for i in m..<19 {
      let t = minus(plus(step[i - (m - 1)], step[i - m]), 1280)
      if t < 0 {
        if step[i - (m - 1)] > step[i - m] {
          step[i - m] = minus(1280, step[i - (m - 1)])
        } else {
          step[i - (m - 1)] = minus(1280, step[i - m])
        }
      }
    }
    for i in (m - 1)..<19 { isf[i] = plus(isf[i - 1], step[i - (m - 1)]) }
    for i in 0..<19 { isf[i] = frac(isf[i], 26214) }
    isf = isfToIsp(isf)
  }

  // MARK: Comfort noise (TS 26.192)

  private func receiveState(_ kind: AmrFrameKind) -> AmrSynthesisState {
    let sid = kind == .sidFirst || kind == .sidUpdate || kind == .sidBad
    let inNoise = cn.state == .comfortNoise || cn.state == .comfortNoiseMuted
    var next: AmrSynthesisState
    if sid || (inNoise && (kind == .noData || kind == .speechBad || kind == .speechLost)) {
      next = .comfortNoise
      if cn.state == .comfortNoiseMuted, kind == .sidBad || kind == .sidFirst || kind == .speechLost || kind == .noData {
        next = .comfortNoiseMuted
      }
      cn.sinceLastSid = plus(cn.sinceLastSid, 1)
      if kind != .sidUpdate, cn.sinceLastSid > 50 { next = .comfortNoiseMuted }
    } else {
      next = .speech
      cn.sinceLastSid = 0
    }
    if !cn.dataUpdated, kind == .sidUpdate { cn.elapsed = 0 }
    cn.elapsed = plus(cn.elapsed, 1)
    cn.hangoverAdded = false
    let encoderInDtx = sid || (kind == .noData && (cn.state != .speech || cn.vadHistory >= 7))
    if !encoderInDtx {
      cn.hangoverCount = 7
    } else if cn.elapsed > 30 {
      cn.hangoverAdded = true
      cn.elapsed = 0
      cn.hangoverCount = 0
    } else if cn.hangoverCount == 0 {
      cn.elapsed = 0
    } else {
      cn.hangoverCount -= 1
    }
    if next != .speech {
      cn.sidFrame = false
      cn.validData = false
      switch kind {
      case .sidFirst: cn.sidFrame = true
      case .sidUpdate:
        cn.sidFrame = true
        cn.validData = true
      case .sidBad:
        cn.sidFrame = true
        cn.hangoverAdded = false
      default: break
      }
    }
    return next
  }

  private func comfortNoise(state: AmrSynthesisState, excitation: inout [Int16], isf: inout [Int16],
                            reader: inout BitReader) {
    if cn.hangoverAdded, cn.sidFrame {
      // The first SID after a hangover: average the last eight frames' ISFs and energies.
      var at = cn.historyAt + 1
      if at == 8 { at = 0 }
      for i in 0..<16 { cn.isfHistory[at * 16 + i] = cn.isfHistory[cn.historyAt * 16 + i] }
      cn.logEnergyHistory[at] = cn.logEnergyHistory[cn.historyAt]
      cn.logEnergy = 0
      var sums = [Int32](repeating: 0, count: 16)
      for k in 0..<8 {
        cn.logEnergy = plus(cn.logEnergy, cn.logEnergyHistory[k])
        for j in 0..<16 { sums[j] = plus32(sums[j], Int32(cn.isfHistory[k * 16 + j])) }
      }
      cn.logEnergy = down(cn.logEnergy, 1)
      cn.logEnergy = plus(cn.logEnergy, 1024)
      if cn.logEnergy < 0 { cn.logEnergy = 0 }
      for j in 0..<16 { cn.isf[j] = low(down32(sums[j], 3)) }
    }
    if cn.sidFrame {
      cn.isfOld = cn.isf
      cn.oldLogEnergy = cn.logEnergy
      if cn.validData {
        var length = cn.sinceLastSid
        if length > 32 { length = 32 }
        cn.sidPeriodInverse = length >= 2 ? ratio(1 << 10, up(length, 10)) : 1 << 14
        let ind = [reader.read(6), reader.read(6), reader.read(6), reader.read(5), reader.read(5)]
        let books = [AmrWbTables.noiseIsfPart1, AmrWbTables.noiseIsfPart2, AmrWbTables.noiseIsfPart3,
                     AmrWbTables.noiseIsfPart4, AmrWbTables.noiseIsfPart5]
        let widths = [2, 3, 3, 4, 4]
        var at = 0
        for k in 0..<5 {
          for i in 0..<widths[k] { cn.isf[at + i] = books[k][Int(ind[k]) * widths[k] + i] }
          at += widths[k]
        }
        for i in 0..<16 { cn.isf[i] = plus(cn.isf[i], AmrWbTables.noiseIsfMean[i]) }
        keepApart(&cn.isf, gap: 128)
        let energyIndex = reader.read(6)
        cn.dither = reader.read(1) == 1
        cn.logEnergy = up(energyIndex, 9)
        cn.logEnergy = frac(cn.logEnergy, 12483)
        if !cn.dataUpdated || cn.state == .speech {
          cn.isfOld = cn.isf
          cn.oldLogEnergy = cn.logEnergy
        }
      }
    }
    if cn.sidFrame, cn.validData { cn.sinceLastSid = 0 }

    var factor = up(cn.sinceLastSid, 10)
    factor = frac(factor, cn.sidPeriodInverse)
    if factor > 1024 { factor = 1024 }
    factor = up(factor, 4)
    var logEnergy = wide(factor, cn.logEnergy)
    for i in 0..<16 { isf[i] = frac(factor, cn.isf[i]) }
    factor = minus(16384, factor)
    logEnergy = acc(logEnergy, factor, cn.oldLogEnergy)
    for i in 0..<16 {
      isf[i] = plus(isf[i], frac(factor, cn.isfOld[i]))
      isf[i] = up(isf[i], 1)
    }
    if cn.dither { dither(&isf, &logEnergy) }

    logEnergy = down32(logEnergy, 9)
    var le = high(logEnergy)
    let lm = low(down32(minus32(logEnergy, Int32(le) << 16), 1))
    le = plus(le, 15)
    var level32 = pow2Of(le, lm)
    let norm = headroom32(level32)
    level32 = up32(level32, norm)
    let levelExp = 15 - norm
    let level = high(level32)
    for i in 0..<Self.core { excitation[i] = down(random(&cn.seed), 4) }
    var (energy, e) = normalizedDot(excitation, excitation, Self.core)
    inverseSqrtNormalized(&energy, &e)
    let gain = frac(level, high(energy))
    let shift = Int(plus(plus(Int16(levelExp), e), 4))
    for i in 0..<Self.core { excitation[i] = up(frac(excitation[i], gain), shift) }

    if state == .comfortNoiseMuted {
      var length = cn.sinceLastSid
      if length > 32 { length = 32 }
      if length <= 0 { length = 8 }
      cn.sidPeriodInverse = ratio(1 << 10, up(length, 10))
      cn.sinceLastSid = 0
      cn.oldLogEnergy = cn.logEnergy
      cn.logEnergy = minus(cn.logEnergy, 64)
    }
    if cn.sidFrame, cn.validData || cn.hangoverAdded {
      cn.sinceLastSid = 0
      cn.dataUpdated = true
    }
  }

  /// Random variation of the comfort noise's level and spectrum (the SID asks for it).
  private func dither(_ isf: inout [Int16], _ logEnergy: inout Int32) {
    func twoRandoms() -> Int16 {
      let a = down(random(&cn.ditherSeed), 1)
      let b = down(random(&cn.ditherSeed), 1)
      return plus(a, b)
    }
    logEnergy = plus32(logEnergy, wide(twoRandoms(), 75))
    if logEnergy < 0 { logEnergy = 0 }
    var factor: Int16 = 256
    var t = plus(isf[0], fracRounded(twoRandoms(), factor))
    isf[0] = t < 128 ? 128 : t
    for i in 1..<15 {
      factor = plus(factor, 2)
      t = plus(isf[i], fracRounded(twoRandoms(), factor))
      isf[i] = minus(t, isf[i - 1]) < 448 ? plus(isf[i - 1], 448) : t
    }
    if isf[14] > 16384 { isf[14] = 16384 }
  }

  private func recordActivity(isf: [Int16], excitation: [Int16]) {
    cn.historyAt += 1
    if cn.historyAt == 8 { cn.historyAt = 0 }
    for i in 0..<16 { cn.isfHistory[cn.historyAt * 16 + i] = isf[i] }
    var s: Int32 = 0
    for v in excitation { s = acc(s, v, v) }
    s = down32(s, 1)
    let (e, f) = log2Of(s)
    var logEnergy = up(e, 7)
    logEnergy = plus(logEnergy, down(f, 8))
    logEnergy = minus(logEnergy, 1024)
    cn.logEnergyHistory[cn.historyAt] = logEnergy
  }
}
