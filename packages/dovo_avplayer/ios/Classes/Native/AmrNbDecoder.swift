// Dovo's AMR narrowband speech decoder (docs/v1.2/player/NATIVE_ENGINE.md, audio formats), written
// from the fixed-point algorithm of 3GPP TS 26.090 / TS 26.073, with comfort noise from TS 26.092
// and the bad-frame handling of TS 26.091.
//
// A 20 ms frame is 160 samples at 8 kHz in four 40-sample subframes. Each frame carries 10 LSFs (one
// set, or two for 12.2 kbit/s), and per subframe a pitch lag, an algebraic pulse codebook and the
// two gains. Synthesis is the usual CELP chain: adaptive (pitch) excitation plus fixed
// excitation through a 10th-order LP filter, then the adaptive post-filter and a 60 Hz high-pass.
// Low rates add the anti-sparseness phase dispersion and, in background noise, the codebook gain
// smoothing of the error concealment. SID frames drive the comfort noise generator in between.
//
// The arithmetic is AmrFixedPoint's, step for step, so the samples are those of the standard's
// reference decoder (13-bit output).

import Foundation

/// How a frame arrived, after the storage format's frame type and quality bit.
enum AmrFrameKind: Equatable {
  case speech
  case speechBad
  /// Speech lost entirely (wideband frame type 14).
  case speechLost
  case sidFirst
  case sidUpdate
  case sidBad
  case noData
}

/// The comfort noise state machine's output for a frame.
enum AmrSynthesisState: Equatable {
  case speech
  case comfortNoise
  case comfortNoiseMuted
}

final class AmrNbSpeechDecoder: AmrFixedPoint {
  static let frameLength = 160
  private static let subframe = 40
  private static let order = 10
  private static let maxLag = 143
  private static let interpolationTaps = 11
  /// Where the current subframe starts in the excitation history.
  private static let excBase = maxLag + interpolationTaps

  // Mode numbers.
  static let mr475 = 0, mr515 = 1, mr59 = 2, mr67 = 3, mr74 = 4, mr795 = 5, mr102 = 6, mr122 = 7, sid = 8

  // MARK: State

  private var exc = [Int16](repeating: 0, count: excBase + subframe)
  private var synMemory = [Int16](repeating: 0, count: order)
  private var lspOld = AmrNbTables.lspStart
  private var pastLsf = AmrNbTables.lsfMeanSplit5
  private var pastResidual = [Int16](repeating: 0, count: order)
  private var sharp: Int16 = 0
  private var oldLag: Int16 = 40
  private var lagBuffer: Int16 = 40
  private var prevBad = false
  private var prevDegraded = false
  /// The bad-frame state machine (0 good ... 6 many bad frames in a row).
  private var badState: Int16 = 0
  private var inBackgroundNoise = false
  private var voicedHangover: Int16 = 0
  private var excEnergyHistory = [Int16](repeating: 0, count: 9)
  private var ltpGainHistory = [Int16](repeating: 0, count: 9)
  private var noDataSeed: Int16 = 21845

  // Codebook gain smoothing.
  private var cbGainHistory = [Int16](repeating: 0, count: 7)
  private var hangVar: Int16 = 0
  private var hangCount: Int16 = 0
  private var lspMean = AmrNbTables.lsfMeanSplit5

  // Gain concealment.
  private var pitchGainBuffer = [Int16](repeating: 1640, count: 5)
  private var pastPitchGain: Int16 = 0
  private var prevGoodPitchGain: Int16 = 16384
  private var codeGainBuffer = [Int16](repeating: 1, count: 5)
  private var pastCodeGain: Int16 = 0
  private var prevGoodCodeGain: Int16 = 1

  // Code gain MA prediction (20·log10 and log2 energies, Q10).
  private var pastEnergy = [Int16](repeating: -14336, count: 4)
  private var pastEnergy122 = [Int16](repeating: -2381, count: 4)

  // Background noise detector.
  private var frameEnergyHistory = [Int16](repeating: 0, count: 60)
  private var bgHangover: Int16 = 0

  // Phase dispersion.
  private var dispGains = [Int16](repeating: 0, count: 5)
  private var dispPrevState: Int16 = 0
  private var dispPrevCbGain: Int16 = 0
  private var dispLocked = false
  private var dispOnset: Int16 = 0

  // Comfort noise.
  private var cn = ComfortNoise()

  // Post-filter and output high-pass.
  private var postSynMemory = [Int16](repeating: 0, count: order)
  private var postHistory = [Int16](repeating: 0, count: frameLength + order)
  private var postGain: Int16 = 4096
  private var tiltMemory: Int16 = 0
  private var hp = (y2hi: Int16(0), y2lo: Int16(0), y1hi: Int16(0), y1lo: Int16(0), x0: Int16(0), x1: Int16(0))

  /// The comfort noise generator's state (TS 26.092).
  private struct ComfortNoise {
    var sinceLastSid: Int16 = 0
    var sidPeriodInverse: Int16 = 1 << 13
    var logEnergy: Int16 = 3500
    var oldLogEnergy: Int16 = 3500
    var seed: Int32 = 0x7081_6958
    var lsfHistoryAt = 0
    var lsfHistory = [Int16](repeating: 0, count: 80)
    var lsfDeviation = [Int16](repeating: 0, count: 80)
    var logGainMean: Int16 = 0
    var logEnergyHistoryAt = 0
    var logEnergyHistory = [Int16](repeating: 3500, count: 8)
    var logEnergyAdjust: Int16 = 0
    var hangoverCount: Int16 = 7
    var elapsed: Int16 = 32767
    var sidFrame = false
    var validData = false
    var hangoverAdded = false
    var state = AmrSynthesisState.comfortNoise
    var dataUpdated = false
    var lsp = [Int16](repeating: 0, count: 10)
    var lspOld = [Int16](repeating: 0, count: 10)

    init() {
      for k in 0..<8 { lsfHistory.replaceSubrange((k * 10)..<(k * 10 + 10), with: AmrNbTables.lsfMeanSplit5) }
    }
  }

  // MARK: Reset

  /// Back to the state of a fresh decoder (also after a homing frame).
  func reset() {
    resetSpeechState(full: true)
    cn = ComfortNoise()
    postSynMemory = [Int16](repeating: 0, count: Self.order)
    postHistory = [Int16](repeating: 0, count: Self.frameLength + Self.order)
    postGain = 4096
    tiltMemory = 0
    hp = (0, 0, 0, 0, 0, 0)
  }

  /// The speech decoder's reset; comfort noise frames do the partial one (no [full]) every frame.
  private func resetSpeechState(full: Bool) {
    for i in 0..<exc.count { exc[i] = 0 }
    if full {
      synMemory = [Int16](repeating: 0, count: Self.order)
      lspOld = AmrNbTables.lspStart
      excEnergyHistory = [Int16](repeating: 0, count: 9)
      lspMean = AmrNbTables.lsfMeanSplit5
      pastEnergy = [Int16](repeating: -14336, count: 4)
      pastEnergy122 = [Int16](repeating: -2381, count: 4)
    }
    sharp = 0
    oldLag = 40
    prevBad = false
    prevDegraded = false
    badState = 0
    lagBuffer = 40
    inBackgroundNoise = false
    voicedHangover = 0
    ltpGainHistory = [Int16](repeating: 0, count: 9)
    cbGainHistory = [Int16](repeating: 0, count: 7)
    hangVar = 0
    hangCount = 0
    pastResidual = [Int16](repeating: 0, count: Self.order)
    pastLsf = AmrNbTables.lsfMeanSplit5
    pitchGainBuffer = [Int16](repeating: 1640, count: 5)
    pastPitchGain = 0
    prevGoodPitchGain = 16384
    codeGainBuffer = [Int16](repeating: 1, count: 5)
    pastCodeGain = 0
    prevGoodCodeGain = 1
    frameEnergyHistory = [Int16](repeating: 0, count: 60)
    bgHangover = 0
    noDataSeed = 21845
    dispGains = [Int16](repeating: 0, count: 5)
    dispPrevState = 0
    dispPrevCbGain = 0
    dispLocked = false
    dispOnset = 0
  }

  // MARK: Frame

  /// One frame of 160 samples (13-bit, in the top bits of Int16) from its parameters.
  func decode(mode: Int, kind: AmrFrameKind, params input: [Int16]) -> [Int16] {
    var synth = [Int16](repeating: 0, count: Self.frameLength)
    var az = [Int16](repeating: 0, count: 4 * (Self.order + 1))
    let state = receiveState(kind)
    if state != .speech {
      resetSpeechState(full: false)
      comfortNoise(state: state, mode: mode, params: input, synth: &synth, az: &az)
      lspOld = lsfToLsp(pastLsf)
      updateLspMean(pastLsf)
    } else {
      var params = input
      let bad = kind != .speech
      if kind == .noData { params = randomParameters(mode: mode) }
      speech(mode: mode, bad: bad, params: params, synth: &synth, az: &az)
    }
    cn.state = state
    postFilter(mode: mode, synth: &synth, az: az)
    highPass(&synth)
    for i in 0..<synth.count { synth[i] &= ~7 }
    return synth
  }

  // MARK: Speech frames

  private func speech(mode: Int, bad: Bool, params: [Int16], synth: inout [Int16], az: inout [Int16]) {
    let degraded = false
    if bad {
      badState = min(badState + 1, 6)
    } else if badState == 6 {
      badState = 5
    } else {
      badState = 0
    }
    // The first speech frame after comfort noise starts the bad-frame machine late (and muted
    // after a muted period).
    if cn.state == .comfortNoise {
      badState = 5
      prevBad = false
    } else if cn.state == .comfortNoiseMuted {
      badState = 5
      prevBad = true
    }

    let prevLsf = pastLsf
    var p = 0
    if mode != Self.mr122 {
      let lspNew = decodeLsfSplit3(mode: mode, bad: bad, indices: Array(params[0..<3]))
      p = 3
      interpolateQuarter(lspOld, lspNew, into: &az)
      lspOld = lspNew
    } else {
      let (lspMid, lspNew) = decodeLsfSplit5(bad: bad, indices: Array(params[0..<5]))
      p = 5
      interpolateHalf(lspOld, lspMid, lspNew, into: &az)
      lspOld = lspNew
    }

    let lowRate = mode == Self.mr475 || mode == Self.mr515 || mode == Self.mr59
    var gain475Index: Int16 = 0
    var code = [Int16](repeating: 0, count: Self.subframe)
    var exciteP = [Int16](repeating: 0, count: Self.subframe)
    var enhanced = [Int16](repeating: 0, count: Self.subframe)
    let base = Self.excBase

    for sub in 0..<4 {
      let start = sub * Self.subframe
      let even = sub % 2 == 0
      // Lags are absolute in subframes 1 and 3 (only 1 for 4.75 / 5.15) and relative otherwise.
      let absolute = sub == 0 || (sub == 2 && mode != Self.mr475 && mode != Self.mr515)
      var lag: Int16
      var lagFrac: Int16
      let lagIndex = params[p]
      p += 1
      if mode != Self.mr122 {
        let fourBit = mode <= Self.mr67
        let (low, range): (Int16, Int16) = mode == Self.mr795 ? (10, 19) : (5, 9)
        var minLag = max(oldLag - low, 20)
        var maxLag = minLag + range
        if maxLag > Int16(Self.maxLag) {
          maxLag = Int16(Self.maxLag)
          minLag = maxLag - range
        }
        (lag, lagFrac) = decodeLagThird(lagIndex, minLag: minLag, maxLag: maxLag, absolute: absolute, previous: oldLag,
                                        fourBit: fourBit)
        lagBuffer = lag
        if bad {
          if oldLag < Int16(Self.maxLag) { oldLag += 1 }
          lag = oldLag
          lagFrac = 0
          if inBackgroundNoise, voicedHangover > 4, lowRate { lag = lagBuffer }
        }
        predictLongTerm(lag: lag, frac: lagFrac, thirds: true)
      } else {
        (lag, lagFrac) = decodeLagSixth(lagIndex, absolute: absolute, previous: oldLag)
        if !(!bad && (absolute || lagIndex < 61)) {
          lagBuffer = lag
          lag = oldLag
          lagFrac = 0
        }
        predictLongTerm(lag: lag, frac: lagFrac, thirds: false)
      }

      // Fixed codebook.
      var gainPitch: Int16 = 0
      var pitchSharp: Int16
      switch mode {
      case Self.mr475, Self.mr515:
        code = pulses2of9(sub: sub, signs: params[p + 1], positions: params[p])
        p += 2
        pitchSharp = up(sharp, 1)
      case Self.mr59:
        code = pulses2of11(signs: params[p + 1], positions: params[p])
        p += 2
        pitchSharp = up(sharp, 1)
      case Self.mr67:
        code = pulses3of14(signs: params[p + 1], positions: params[p])
        p += 2
        pitchSharp = up(sharp, 1)
      case Self.mr74, Self.mr795:
        code = pulses4of17(signs: params[p + 1], positions: params[p])
        p += 2
        pitchSharp = up(sharp, 1)
      case Self.mr102:
        code = pulses8of31(Array(params[p..<(p + 7)]))
        p += 7
        pitchSharp = up(sharp, 1)
      default:
        let index = params[p]
        p += 1
        gainPitch = bad ? concealPitchGain() : quantizedPitchGain(mode: mode, index: index)
        gainPitch = updatePitchGain(bad: bad, gainPitch)
        code = pulses10of35(Array(params[p..<(p + 10)]))
        p += 10
        pitchSharp = up(gainPitch, 1)
      }
      if lag < Int16(Self.subframe) {
        for i in Int(lag)..<Self.subframe { code[i] = plus(code[i], frac(code[i - Int(lag)], pitchSharp)) }
      }

      // Gains.
      var gainCode: Int16 = 0
      if mode == Self.mr475 {
        if even {
          gain475Index = params[p]
          p += 1
        }
        if !bad {
          (gainPitch, gainCode) = decodeJointGain(mode: mode, index: gain475Index, code: code, even: even)
        } else {
          gainPitch = concealPitchGain()
          gainCode = concealCodeGain()
        }
        gainPitch = updatePitchGain(bad: bad, gainPitch)
        gainCode = updateCodeGain(bad: bad, gainCode)
        pitchSharp = min(gainPitch, 13017)
      } else if mode <= Self.mr74 || mode == Self.mr102 {
        let index = params[p]
        p += 1
        if !bad {
          (gainPitch, gainCode) = decodeJointGain(mode: mode, index: index, code: code, even: even)
        } else {
          gainPitch = concealPitchGain()
          gainCode = concealCodeGain()
        }
        gainPitch = updatePitchGain(bad: bad, gainPitch)
        gainCode = updateCodeGain(bad: bad, gainCode)
        pitchSharp = min(gainPitch, 13017)
        if mode == Self.mr102, oldLag > Int16(Self.subframe + 5) { pitchSharp = down(pitchSharp, 2) }
      } else {
        let index = params[p]
        p += 1
        if mode == Self.mr795 {
          gainPitch = bad ? concealPitchGain() : quantizedPitchGain(mode: mode, index: index)
          gainPitch = updatePitchGain(bad: bad, gainPitch)
          let codeIndex = params[p]
          p += 1
          gainCode = bad ? concealCodeGain() : decodeCodeGain(mode: mode, index: codeIndex, code: code)
          gainCode = updateCodeGain(bad: bad, gainCode)
          pitchSharp = min(gainPitch, 13017)
        } else {
          gainCode = bad ? concealCodeGain() : decodeCodeGain(mode: mode, index: index, code: code)
          gainCode = updateCodeGain(bad: bad, gainCode)
          pitchSharp = gainPitch
        }
      }

      // The sharpening the next subframe's codebook uses (4.75 keeps the odd subframes' value).
      if mode != Self.mr475 || !even { sharp = min(gainPitch, 13017) }

      pitchSharp = up(pitchSharp, 1)
      if pitchSharp > 16384 {
        for i in 0..<Self.subframe {
          var s = wide(frac(exc[base + i], pitchSharp), gainPitch)
          if mode == Self.mr122 { s = down32(s, 1) }
          exciteP[i] = rounded(s)
        }
      }

      if !bad {
        ltpGainHistory.removeFirst()
        ltpGainHistory.append(gainPitch)
      }
      if (prevBad || bad), inBackgroundNoise, lowRate {
        if gainPitch > 12288 { gainPitch = plus(down(minus(gainPitch, 12288), 1), 12288) }
        if gainPitch > 14745 { gainPitch = 14745 }
      }

      let lsfNow = interpolateLsf(prevLsf, pastLsf, sub: sub)
      var gainCodeMix = averageCodeGain(mode: mode, gainCode: gainCode, lsf: lsfNow, bad: bad, degraded: degraded)
      if mode > Self.mr67, mode != Self.mr102 { gainCodeMix = gainCode }

      let pitchFactor: Int16
      let shift: Int
      if mode <= Self.mr102 {
        pitchFactor = gainPitch
        shift = 1
      } else {
        pitchFactor = down(gainPitch, 1)
        shift = 2
      }
      // The excitation the pitch predictor sees next (unaltered by the dispersion below).
      for i in 0..<Self.subframe {
        enhanced[i] = exc[base + i]
        let s = acc(wide(exc[base + i], pitchFactor), code[i], gainCode)
        exc[base + i] = rounded(up32(s, shift))
      }

      dispLocked = false
      if lowRate, voicedHangover > 3, inBackgroundNoise, bad { dispLocked = true }
      disperse(mode: mode, excitation: &enhanced, cbGain: gainCodeMix, ltpGain: gainPitch, code: &code,
               pitchFactor: pitchFactor, shift: shift)

      var energy: Int32 = 0
      for i in 0..<Self.subframe { energy = acc(energy, enhanced[i], enhanced[i]) }
      energy = down32(energy, 1)
      let root = sqrtWithShift(energy)
      energy = down32(root.root, Int(plus(down(root.shift, 1), 15)))
      energy = down32(energy, 2)
      let excEnergy = low(energy)

      if lowRate, voicedHangover > 5, inBackgroundNoise, badState < 4,
         (degraded && prevDegraded) || bad || prevBad {
        let careful = degraded && !bad
        controlExcitation(&enhanced, energy: excEnergy, careful: careful)
      }
      if !(inBackgroundNoise && (bad || prevBad) && badState < 4) {
        excEnergyHistory.removeFirst()
        excEnergyHistory.append(excEnergy)
      }

      let azOffset = sub * (Self.order + 1)
      var overflow: Bool
      if pitchSharp > 16384 {
        for i in 0..<Self.subframe { exciteP[i] = plus(exciteP[i], enhanced[i]) }
        scaleToEnergy(of: enhanced, &exciteP)
        overflow = synthesize(az, azOffset, exciteP, into: &synth, start, update: false)
      } else {
        overflow = synthesize(az, azOffset, enhanced, into: &synth, start, update: false)
      }
      if overflow {
        for i in 0..<exc.count { exc[i] = down(exc[i], 2) }
        for i in 0..<Self.subframe { enhanced[i] = down(enhanced[i], 2) }
        overflow = synthesize(az, azOffset, enhanced, into: &synth, start, update: true)
      } else {
        for i in 0..<Self.order { synMemory[i] = synth[start + Self.subframe - Self.order + i] }
      }
      // Shift the excitation history by one subframe.
      for i in 0..<(Self.maxLag + Self.interpolationTaps) { exc[i] = exc[i + Self.subframe] }
      oldLag = lag
    }

    inBackgroundNoise = detectBackground(synth)
    recordActivity(lsf: pastLsf, frame: synth)
    prevBad = bad
    prevDegraded = degraded
    updateLspMean(pastLsf)
  }

  // MARK: LSF decoding

  private func decodeLsfSplit3(mode: Int, bad: Bool, indices: [Int16]) -> [Int16] {
    let mean = AmrNbTables.lsfMeanSplit3
    let predictor = AmrNbTables.lsfPredictor
    var lsf = [Int16](repeating: 0, count: Self.order)
    if bad {
      for i in 0..<Self.order { lsf[i] = plus(frac(pastLsf[i], 29491), frac(mean[i], 3277)) }
      for i in 0..<Self.order {
        let predicted = mode != Self.sid ? plus(mean[i], frac(pastResidual[i], predictor[i])) : plus(mean[i], pastResidual[i])
        pastResidual[i] = minus(lsf[i], predicted)
      }
    } else {
      let first: [Int16], third: [Int16]
      switch mode {
      case Self.mr475, Self.mr515:
        first = AmrNbTables.split3First
        third = AmrNbTables.split3ThirdLow
      case Self.mr795:
        first = AmrNbTables.split3FirstHigh
        third = AmrNbTables.split3Third
      default:
        first = AmrNbTables.split3First
        third = AmrNbTables.split3Third
      }
      var residual = [Int16](repeating: 0, count: Self.order)
      let i0 = clampIndex(indices[0], first.count / 3) * 3
      var i1 = Int(indices[1])
      if mode == Self.mr475 || mode == Self.mr515 { i1 *= 2 }
      i1 = clampIndex(Int16(i1), AmrNbTables.split3Second.count / 3) * 3
      let i2 = clampIndex(indices[2], third.count / 4) * 4
      for k in 0..<3 {
        residual[k] = first[i0 + k]
        residual[3 + k] = AmrNbTables.split3Second[i1 + k]
      }
      for k in 0..<4 { residual[6 + k] = third[i2 + k] }
      for i in 0..<Self.order {
        let predicted = mode != Self.sid ? plus(mean[i], frac(pastResidual[i], predictor[i])) : plus(mean[i], pastResidual[i])
        lsf[i] = plus(residual[i], predicted)
        pastResidual[i] = residual[i]
      }
    }
    keepApart(&lsf, gap: 205)
    pastLsf = lsf
    return lsfToLsp(lsf)
  }

  private func decodeLsfSplit5(bad: Bool, indices: [Int16]) -> ([Int16], [Int16]) {
    let mean = AmrNbTables.lsfMeanSplit5
    var lsf1 = [Int16](repeating: 0, count: Self.order)
    var lsf2 = [Int16](repeating: 0, count: Self.order)
    if bad {
      for i in 0..<Self.order {
        lsf1[i] = plus(frac(pastLsf[i], 31128), frac(mean[i], 1639))
        lsf2[i] = lsf1[i]
      }
      for i in 0..<Self.order {
        pastResidual[i] = minus(lsf2[i], plus(mean[i], frac(pastResidual[i], 21299)))
      }
    } else {
      let books = [AmrNbTables.split5Part1, AmrNbTables.split5Part2, AmrNbTables.split5Part3, AmrNbTables.split5Part4,
                   AmrNbTables.split5Part5]
      var r1 = [Int16](repeating: 0, count: Self.order)
      var r2 = [Int16](repeating: 0, count: Self.order)
      for part in 0..<5 {
        var index = indices[part]
        var negative = false
        if part == 2 {
          negative = index & 1 != 0
          index >>= 1
        }
        let book = books[part]
        let at = clampIndex(index, book.count / 4) * 4
        var v = Array(book[at..<(at + 4)])
        if negative { v = v.map { negated($0) } }
        r1[2 * part] = v[0]
        r1[2 * part + 1] = v[1]
        r2[2 * part] = v[2]
        r2[2 * part + 1] = v[3]
      }
      for i in 0..<Self.order {
        let predicted = plus(mean[i], frac(pastResidual[i], 21299))
        lsf1[i] = plus(r1[i], predicted)
        lsf2[i] = plus(r2[i], predicted)
        pastResidual[i] = r2[i]
      }
    }
    keepApart(&lsf1, gap: 205)
    keepApart(&lsf2, gap: 205)
    pastLsf = lsf2
    return (lsfToLsp(lsf1), lsfToLsp(lsf2))
  }

  @inline(__always) private func clampIndex(_ i: Int16, _ count: Int) -> Int { max(0, min(Int(i), count - 1)) }

  /// Pushes each LSF at least [gap] above the previous one.
  private func keepApart(_ lsf: inout [Int16], gap: Int16) {
    var floor = gap
    for i in 0..<lsf.count {
      if lsf[i] < floor { lsf[i] = floor }
      floor = plus(lsf[i], gap)
    }
  }

  /// LSF (normalized frequency, Q15 of 0...0.5) → LSP (cosine, Q15).
  private func lsfToLsp(_ lsf: [Int16]) -> [Int16] {
    let grid = AmrNbTables.cosine
    return lsf.map { f in
      let i = max(0, min(Int(f >> 8), 63))
      let offset = f & 0xFF
      let step = wide(minus(grid[i + 1], grid[i]), offset)
      return plus(grid[i], low(down32(step, 9)))
    }
  }

  /// LSP → LSF, walking the cosine grid down from the top.
  private func lspToLsf(_ lsp: [Int16]) -> [Int16] {
    let grid = AmrNbTables.cosine, slope = AmrNbTables.cosineSlope
    var out = [Int16](repeating: 0, count: lsp.count)
    var i = 63
    for k in stride(from: lsp.count - 1, through: 0, by: -1) {
      while i > 0, grid[i] < lsp[k] { i -= 1 }
      let s = wide(minus(lsp[k], grid[i]), slope[i])
      out[k] = plus(rounded(up32(s, 3)), Int16(i << 8))
    }
    return out
  }

  /// The LP filter A(z) of an LSP vector (Q12, a[0] = 4096).
  private func lspToLpc(_ lsp: [Int16]) -> [Int16] {
    var f1 = [Int32](repeating: 0, count: 6)
    var f2 = [Int32](repeating: 0, count: 6)
    sumPolynomial(lsp, from: 0, &f1)
    sumPolynomial(lsp, from: 1, &f2)
    for i in stride(from: 5, to: 0, by: -1) {
      f1[i] = plus32(f1[i], f1[i - 1])
      f2[i] = minus32(f2[i], f2[i - 1])
    }
    var a = [Int16](repeating: 0, count: 11)
    a[0] = 4096
    for i in 1...5 {
      a[i] = low(down32Rounded(plus32(f1[i], f2[i]), 13))
      a[11 - i] = low(down32Rounded(minus32(f1[i], f2[i]), 13))
    }
    return a
  }

  /// The polynomial with roots at every other LSP (starting at [from]): coefficients in Q24.
  private func sumPolynomial(_ lsp: [Int16], from: Int, _ f: inout [Int32]) {
    f[0] = wide(4096, 2048)
    f[1] = dec(0, lsp[from], 512)
    for i in 2...5 {
      let q = lsp[from + 2 * (i - 1)]
      f[i] = f[i - 2]
      for j in stride(from: i, to: 1, by: -1) {
        let (hi, lo) = split(f[j - 1])
        let t = up32(times(hi, lo, q), 1)
        f[j] = minus32(plus32(f[j], f[j - 2]), t)
      }
      f[1] = dec(f[1], q, 512)
    }
  }

  /// A(z) of the four subframes from one new LSP vector (quarter steps from the last frame's).
  private func interpolateQuarter(_ old: [Int16], _ new: [Int16], into az: inout [Int16]) {
    var lsp = [Int16](repeating: 0, count: Self.order)
    for i in 0..<Self.order { lsp[i] = plus(down(new[i], 2), minus(old[i], down(old[i], 2))) }
    store(lspToLpc(lsp), at: 0, &az)
    for i in 0..<Self.order { lsp[i] = plus(down(old[i], 1), down(new[i], 1)) }
    store(lspToLpc(lsp), at: 1, &az)
    for i in 0..<Self.order { lsp[i] = plus(down(old[i], 2), minus(new[i], down(new[i], 2))) }
    store(lspToLpc(lsp), at: 2, &az)
    store(lspToLpc(new), at: 3, &az)
  }

  /// A(z) of the four subframes for 12.2 kbit/s (LSPs for subframes 2 and 4, halves between).
  private func interpolateHalf(_ old: [Int16], _ mid: [Int16], _ new: [Int16], into az: inout [Int16]) {
    var lsp = [Int16](repeating: 0, count: Self.order)
    for i in 0..<Self.order { lsp[i] = plus(down(mid[i], 1), down(old[i], 1)) }
    store(lspToLpc(lsp), at: 0, &az)
    store(lspToLpc(mid), at: 1, &az)
    for i in 0..<Self.order { lsp[i] = plus(down(mid[i], 1), down(new[i], 1)) }
    store(lspToLpc(lsp), at: 2, &az)
    store(lspToLpc(new), at: 3, &az)
  }

  private func store(_ a: [Int16], at sub: Int, _ az: inout [Int16]) {
    for i in 0...Self.order { az[sub * (Self.order + 1) + i] = a[i] }
  }

  /// The LSFs of one subframe between the last frame's and this one's.
  private func interpolateLsf(_ old: [Int16], _ new: [Int16], sub: Int) -> [Int16] {
    (0..<Self.order).map { i in
      switch sub {
      case 0: return plus(minus(old[i], down(old[i], 2)), down(new[i], 2))
      case 1: return plus(down(old[i], 1), down(new[i], 1))
      case 2: return plus(down(old[i], 2), minus(new[i], down(new[i], 2)))
      default: return new[i]
      }
    }
  }

  private func updateLspMean(_ lsf: [Int16]) {
    for i in 0..<Self.order {
      var s = Int32(lspMean[i]) << 16
      s = dec(s, 5243, lspMean[i])
      s = acc(s, 5243, lsf[i])
      lspMean[i] = rounded(s)
    }
  }

  // MARK: Pitch

  /// The lag of the 1/3-resolution coders: (integer, fraction −1...1).
  private func decodeLagThird(_ index: Int16, minLag: Int16, maxLag: Int16, absolute: Bool, previous: Int16,
                              fourBit: Bool) -> (Int16, Int16) {
    let index = Int32(index)
    if absolute {
      if index < 197 {
        let lag = (((index + 2) * 10923) >> 15) + 19
        return (Int16(lag), Int16(index - 3 * lag + 58))
      }
      return (Int16(index - 112), 0)
    }
    if !fourBit {
      let i = (((index + 2) * 10923) >> 15) - 1
      return (Int16(i) + minLag, Int16(index - 2 - 3 * i))
    }
    // Four bits: whole lags around the previous lag, thirds only right next to it.
    var center = Int32(previous)
    if center - Int32(minLag) > 5 { center = Int32(minLag) + 5 }
    if Int32(maxLag) - center > 4 { center = Int32(maxLag) - 4 }
    if index < 4 { return (Int16(center - 5 + index), 0) }
    if index < 12 {
      let i = (((index - 5) * 10923) >> 15) - 1
      return (Int16(i + center), Int16(index - 9 - 3 * i))
    }
    return (Int16(index - 12 + center + 1), 0)
  }

  /// The lag of 12.2 kbit/s (1/6 resolution): (integer, fraction −2...3).
  private func decodeLagSixth(_ index: Int16, absolute: Bool, previous: Int16) -> (Int16, Int16) {
    let index = Int32(index)
    if absolute {
      if index < 463 {
        let lag = (((index + 5) * 5462) >> 15) + 17
        return (Int16(lag), Int16(index - 6 * lag + 105))
      }
      return (Int16(index - 368), 0)
    }
    var minLag = Int32(previous) - 5
    if minLag < 18 { minLag = 18 }
    if minLag + 9 > Int32(Self.maxLag) { minLag = Int32(Self.maxLag) - 9 }
    let i = (((index + 5) * 5462) >> 15) - 1
    return (Int16(i + minLag), Int16(index - 3 - 6 * i))
  }

  /// The adaptive codebook vector: the past excitation at a fractional lag, written in place.
  private func predictLongTerm(lag: Int16, frac: Int16, thirds: Bool) {
    let filter = AmrNbTables.interpolation
    var phase = -Int(frac)
    if thirds { phase *= 2 }
    var x = Self.excBase - Int(lag)
    if phase < 0 {
      phase += 6
      x -= 1
    }
    let base = Self.excBase
    for j in 0..<Self.subframe {
      let left = x + j, right = x + j + 1
      var s: Int32 = 0
      for i in 0..<10 {
        s = acc(s, exc[left - i], filter[phase + 6 * i])
        s = acc(s, exc[right + i], filter[6 - phase + 6 * i])
      }
      exc[base + j] = rounded(s)
    }
  }

  // MARK: Algebraic codebooks (pulses of ±1.0 in Q13; 12.2 uses ±0.5)

  private func pulses2of9(sub: Int, signs: Int16, positions: Int16) -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    let set = Int((positions >> 6) & 1)
    let p0 = Int(positions & 7) * 5 + Int(AmrNbTables.trackStart[set * 8 + sub * 2])
    let p1 = Int((positions >> 3) & 7) * 5 + Int(AmrNbTables.trackStart[set * 8 + sub * 2 + 1])
    placeSigned(&code, [p0, p1], signs)
    return code
  }

  private func pulses2of11(signs: Int16, positions: Int16) -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    let v = Int(positions)
    let p0 = (v >> 1 & 7) * 5 + 1 + (v & 1) * 2
    let track = v >> 4 & 3
    let p1 = (v >> 6 & 7) * 5 + (track == 3 ? 4 : track)
    placeSigned(&code, [p0, p1], signs)
    return code
  }

  private func pulses3of14(signs: Int16, positions: Int16) -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    let v = Int(positions)
    let p0 = (v & 7) * 5
    let p1 = (v >> 4 & 7) * 5 + 1 + (v >> 3 & 1) * 2
    let p2 = (v >> 8 & 7) * 5 + 2 + (v >> 7 & 1) * 2
    placeSigned(&code, [p0, p1, p2], signs)
    return code
  }

  private func pulses4of17(signs: Int16, positions: Int16) -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    let v = Int(positions)
    let g = AmrNbTables.grayDecode.map(Int.init)
    let p0 = g[v & 7] * 5
    let p1 = g[v >> 3 & 7] * 5 + 1
    let p2 = g[v >> 6 & 7] * 5 + 2
    let p3 = g[v >> 10 & 7] * 5 + 3 + (v >> 9 & 1)
    placeSigned(&code, [p0, p1, p2, p3], signs)
    return code
  }

  /// One pulse per position; sign bit k set means +1 (8191), clear −1 (−8192).
  private func placeSigned(_ code: inout [Int16], _ positions: [Int], _ signs: Int16) {
    for (k, pos) in positions.enumerated() where pos < Self.subframe {
      code[pos] = (signs >> k) & 1 != 0 ? 8191 : -8192
    }
  }

  /// 10.2 kbit/s: eight pulses on four tracks, positions jointly coded in three words.
  private func pulses8of31(_ index: [Int16]) -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    var pos = [Int](repeating: 0, count: 8)
    func unpackThree(_ word: Int16, _ a: Int, _ b: Int, _ c: Int) {
      let msbs = min(Int(word >> 3), 124)
      let lsbs = Int(word & 7)
      let tens = (msbs * 1311) >> 15 // msbs / 25
      let rem = msbs - tens * 25 // 0...24
      let fives = (rem * 6554) >> 15 // rem / 5
      pos[a] = (rem - fives * 5) * 2 + (lsbs & 1)
      pos[b] = fives * 2 + ((lsbs & 3) >> 1)
      pos[c] = tens * 2 + (lsbs >> 2)
    }
    unpackThree(index[4], 0, 4, 1)
    unpackThree(index[5], 2, 6, 5)
    let msbs = Int(index[6] >> 2)
    let lsbs = Int(index[6] & 3)
    let scaled = (msbs * 25 + 12) >> 5
    let fives = (scaled * 6554) >> 15
    var ib = scaled - fives * 5
    if fives & 1 == 1 { ib = 4 - ib }
    pos[3] = ib * 2 + (lsbs & 1)
    pos[7] = fives * 2 + (lsbs >> 1)
    for track in 0..<4 {
      let first = pos[track] * 4 + track
      var sign: Int16 = index[track] == 0 ? 8191 : -8191
      if first < Self.subframe { code[first] = sign }
      let second = pos[track + 4] * 4 + track
      if second < first { sign = negated(sign) }
      if second < Self.subframe { code[second] = plus(code[second], sign) }
    }
    return code
  }

  /// 12.2 kbit/s: ten pulses on five tracks, two per track.
  private func pulses10of35(_ index: [Int16]) -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    let g = AmrNbTables.grayDecode
    for track in 0..<5 {
      let first = Int(g[Int(index[track] & 7)]) * 5 + track
      var sign: Int16 = (index[track] >> 3) & 1 == 0 ? 4096 : -4096
      code[first] = sign
      let second = Int(g[Int(index[track + 5] & 7)]) * 5 + track
      if second < first { sign = negated(sign) }
      code[second] = plus(code[second], sign)
    }
    return code
  }

  // MARK: Gains

  private func quantizedPitchGain(mode: Int, index: Int16) -> Int16 {
    let g = AmrNbTables.pitchGain[clampIndex(index, 16)]
    return mode == Self.mr122 ? g & ~3 : g
  }

  /// The innovation energy and the MA prediction of the code gain: (exp, frac) of the predicted gain.
  private func predictCodeGain(mode: Int, code: [Int16]) -> (exp: Int16, frac: Int16) {
    var energy: Int32 = 0
    for i in 0..<Self.subframe { energy = acc(energy, code[i], code[i]) }
    if mode == Self.mr122 {
      energy = wide(rounded(energy), 26214)
      let (e, f) = log2Of(energy)
      let logEnergy = join(minus(e, 30), f)
      var predicted: Int32 = 783_741
      let weights: [Int16] = [44, 37, 22, 12]
      for i in 0..<4 { predicted = acc(predicted, pastEnergy122[i], weights[i]) }
      predicted = down32(minus32(predicted, logEnergy), 1)
      let parts = split(predicted)
      return (parts.hi, parts.lo)
    }
    let shift = headroom32(energy)
    energy = up32(energy, shift)
    let (e, f) = log2Normalized(energy, shift: shift)
    var s = times(e, f, -24660)
    switch mode {
    case Self.mr795: s = acc(s, 17062, 64)
    case Self.mr74: s = acc(s, 32588, 32)
    case Self.mr67: s = acc(s, 32268, 32)
    default: s = acc(s, 16678, 64)
    }
    s = up32(s, 10)
    let weights: [Int16] = [5571, 4751, 2785, 1556]
    for i in 0..<4 { s = acc(s, weights[i], pastEnergy[i]) }
    let predicted = high(s)
    s = wide(predicted, mode == Self.mr74 ? 5439 : 5443)
    let parts = split(down32(s, 8))
    return (parts.hi, parts.lo)
  }

  private func pushEnergies(_ e122: Int16, _ e: Int16) {
    for i in stride(from: 3, to: 0, by: -1) {
      pastEnergy[i] = pastEnergy[i - 1]
      pastEnergy122[i] = pastEnergy122[i - 1]
    }
    pastEnergy122[0] = e122
    pastEnergy[0] = e
  }

  /// The code gain of 12.2 and 7.95 kbit/s (scalar correction factor).
  private func decodeCodeGain(mode: Int, index: Int16, code: [Int16]) -> Int16 {
    let (e, f) = predictCodeGain(mode: mode, code: code)
    let at = clampIndex(index, 32) * 3
    let row = AmrNbTables.codeGain
    let gain: Int16
    if mode == Self.mr122 {
      let g0 = up(low(pow2Of(e, f)), 4)
      gain = up(frac(g0, row[at]), 1)
    } else {
      let g0 = low(pow2Of(14, f))
      gain = high(down32(wide(row[at], g0), 9 - Int(e)))
    }
    pushEnergies(row[at + 1], row[at + 2])
    return gain
  }

  /// Joint pitch and code gains (all modes but 12.2 and 7.95).
  private func decodeJointGain(mode: Int, index: Int16, code: [Int16], even: Bool) -> (Int16, Int16) {
    let pitch: Int16, g: Int16, e122: Int16, e: Int16
    if mode == Self.mr102 || mode == Self.mr74 || mode == Self.mr67 {
      let at = clampIndex(index, 128) * 4
      let t = AmrNbTables.jointGainHigh
      (pitch, g, e122, e) = (t[at], t[at + 1], t[at + 2], t[at + 3])
    } else if mode == Self.mr475 {
      let at = clampIndex(index, 256) * 4 + (even ? 0 : 2)
      let t = AmrNbTables.jointGain475
      pitch = t[at]
      g = t[at + 1]
      var (le, lf) = log2Of(Int32(g))
      le = minus(le, 12)
      e122 = plus(downRounded(lf, 5), up(le, 10))
      e = rounded(up32(times(le, lf, 24660), 13))
    } else {
      let at = clampIndex(index, 64) * 4
      let t = AmrNbTables.jointGainLow
      (pitch, g, e122, e) = (t[at], t[at + 1], t[at + 2], t[at + 3])
    }
    let (pe, pf) = predictCodeGain(mode: mode, code: code)
    let g0 = low(pow2Of(14, pf))
    let gain = high(down32(wide(g, g0), 10 - Int(pe)))
    pushEnergies(e122, e)
    return (pitch, gain)
  }

  /// The median of the last five values.
  private func median5(_ v: [Int16]) -> Int16 { median(v) }

  private func median(_ v: [Int16]) -> Int16 {
    // The sort the standard uses: repeated maximum picks, ties to the later index.
    var work = v
    var order = [Int](repeating: 0, count: v.count)
    var at = 0
    for i in 0..<v.count {
      var best: Int16 = -32767
      for j in 0..<v.count where work[j] >= best {
        best = work[j]
        at = j
      }
      work[at] = -32768
      order[i] = at
    }
    return v[order[v.count >> 1]]
  }

  private func concealPitchGain() -> Int16 {
    let down: [Int16] = [32767, 32112, 32112, 26214, 9830, 6553, 6553]
    let m = min(median(pitchGainBuffer), pastPitchGain)
    return frac(m, down[Int(badState)])
  }

  private func concealCodeGain() -> Int16 {
    let down: [Int16] = [32767, 32112, 32112, 32112, 32112, 32112, 22937]
    let m = min(median(codeGainBuffer), pastCodeGain)
    // Push the mean of the past energies (lower bounded) as this subframe's energies.
    var sum122: Int16 = 0, sum: Int16 = 0
    for i in 0..<4 {
      sum122 = plus(sum122, pastEnergy122[i])
      sum = plus(sum, pastEnergy[i])
    }
    pushEnergies(max(frac(sum122, 8192), -2381), max(frac(sum, 8192), -14336))
    return frac(m, down[Int(badState)])
  }

  private func updatePitchGain(bad: Bool, _ gain: Int16) -> Int16 {
    var gain = gain
    if !bad {
      if prevBad, gain > prevGoodPitchGain { gain = prevGoodPitchGain }
      prevGoodPitchGain = gain
    }
    pastPitchGain = min(gain, 16384)
    pitchGainBuffer.removeFirst()
    pitchGainBuffer.append(pastPitchGain)
    return gain
  }

  private func updateCodeGain(bad: Bool, _ gain: Int16) -> Int16 {
    var gain = gain
    if !bad {
      if prevBad, gain > prevGoodCodeGain { gain = prevGoodCodeGain }
      prevGoodCodeGain = gain
    }
    pastCodeGain = gain
    codeGainBuffer.removeFirst()
    codeGainBuffer.append(gain)
    return gain
  }

  /// Smooths the code gain in stationary background noise (low rates only).
  private func averageCodeGain(mode: Int, gainCode: Int16, lsf: [Int16], bad: Bool, degraded: Bool) -> Int16 {
    var mix = gainCode
    cbGainHistory.removeFirst()
    cbGainHistory.append(gainCode)
    var diff: Int16 = 0
    for i in 0..<Self.order {
      var t1 = abs16(minus(lspMean[i], lsf[i]))
      let s1 = headroom16(t1) - 1
      t1 = up(t1, s1)
      let s2 = headroom16(lspMean[i])
      let t2 = up(lspMean[i], s2)
      var q = ratio(t1, t2)
      let s = 2 + s1 - s2
      q = s >= 0 ? down(q, s) : up(q, -s)
      diff = plus(diff, q)
    }
    hangVar = diff > 5325 ? plus(hangVar, 1) : 0
    if hangVar > 10 { hangCount = 0 }
    let lowRate = mode == Self.mr475 || mode == Self.mr515 || mode == Self.mr59
    if mode <= Self.mr67 || mode == Self.mr102 {
      var bgMix: Int16
      let threshold: Int16 = ((degraded && prevDegraded) || bad || prevBad) && voicedHangover > 1 && inBackgroundNoise && lowRate
        ? 4506 : 3277
      let over = max(minus(diff, threshold), 0)
      bgMix = over > 2048 ? 8192 : up(over, 2)
      if hangCount < 40 || diff > 5325 { bgMix = 8192 }
      var s = wide(6554, cbGainHistory[2])
      for i in 3..<7 { s = acc(s, 6554, cbGainHistory[i]) }
      var mean = rounded(s)
      if (bad || prevBad), inBackgroundNoise, lowRate {
        s = wide(4681, cbGainHistory[0])
        for i in 1..<7 { s = acc(s, 4681, cbGainHistory[i]) }
        mean = rounded(s)
      }
      s = wide(bgMix, mix)
      s = acc(s, 8192, mean)
      s = dec(s, bgMix, mean)
      mix = rounded(up32(s, 2))
    }
    hangCount = plus(hangCount, 1)
    return mix
  }

  // MARK: Excitation shaping

  /// Anti-sparseness: spreads sparse low-rate pulses through a fixed impulse response.
  private func disperse(mode: Int, excitation x: inout [Int16], cbGain: Int16, ltpGain: Int16, code: inout [Int16],
                        pitchFactor: Int16, shift: Int) {
    dispGains.removeLast()
    dispGains.insert(ltpGain, at: 0)
    var level: Int16 = ltpGain < 14746 ? (ltpGain > 9830 ? 1 : 0) : 2
    let onsetLimit = rounded(up32(wide(dispPrevCbGain, 16384), 2))
    if cbGain > onsetLimit {
      dispOnset = 2
    } else if dispOnset > 0 {
      dispOnset -= 1
    }
    if dispOnset == 0 {
      if dispGains.filter({ $0 < 9830 }).count > 2 { level = 0 }
    }
    if level > dispPrevState + 1, dispOnset == 0 { level -= 1 }
    if level < 2, dispOnset > 0 { level += 1 }
    if cbGain < 10 { level = 2 }
    if dispLocked { level = 0 }
    dispPrevState = level
    dispPrevCbGain = cbGain

    if mode != Self.mr122, mode != Self.mr102, mode != Self.mr74, level < 2 {
      let impulse = AmrNbTables.dispersion[(mode == Self.mr795 ? 0 : 2) + Int(level)]
      let original = code
      for i in 0..<Self.subframe { code[i] = 0 }
      for p in 0..<Self.subframe where original[p] != 0 {
        // A circular convolution: the tail of the response wraps to the subframe start.
        for k in 0..<Self.subframe {
          let i = (p + k) % Self.subframe
          code[i] = plus(code[i], frac(original[p], impulse[k]))
        }
      }
    }
    for i in 0..<Self.subframe {
      let s = acc(wide(x[i], pitchFactor), code[i], cbGain)
      x[i] = rounded(up32(s, shift))
    }
  }

  /// Limits the excitation energy after errors in background noise.
  private func controlExcitation(_ x: inout [Int16], energy: Int16, careful: Bool) {
    let average = median(excEnergyHistory)
    var previous = down(plus(excEnergyHistory[7], excEnergyHistory[8]), 1)
    if excEnergyHistory[8] < previous { previous = excEnergyHistory[8] }
    guard energy < average, energy > 5 else { return }
    var test = up(previous, 2)
    if voicedHangover < 7 || prevBad { test = minus(test, previous) }
    let target = min(average, test)
    let shift = headroom16(energy)
    let inverse = ratio(16383, up(energy, shift))
    var t = down32(wide(target, inverse), 20 - shift)
    if t > 32767 { t = 32767 }
    var scale = low(t)
    if careful, scale > 3072 { scale = 3072 }
    for i in 0..<Self.subframe { x[i] = low(down32(wide(scale, x[i]), 11)) }
  }

  /// Energy of a signal for gain control (pre-scaled by 1/4 if it would saturate).
  private func controlEnergy(_ x: [Int16]) -> Int32 {
    var s: Int32 = 0
    for v in x { s = acc(s, v, v) }
    if s == .max {
      s = 0
      for v in x {
        let q = down(v, 2)
        s = acc(s, q, q)
      }
      return s
    }
    return down32(s, 4)
  }

  /// Scales [out] to the energy of [reference] (the pitch-sharpened excitation of the low rates).
  private func scaleToEnergy(of reference: [Int16], _ out: inout [Int16]) {
    var s = controlEnergy(out)
    if s == 0 { return }
    var e = headroom32(s) - 1
    let gainOut = rounded(up32(s, e))
    s = controlEnergy(reference)
    var g0: Int16 = 0
    if s != 0 {
      let i = headroom32(s)
      let gainIn = rounded(up32(s, i))
      e -= i
      var r = Int32(ratio(gainOut, gainIn))
      r = up32(r, 7)
      r = down32(r, e)
      g0 = rounded(up32(inverseSqrt(r), 9))
    }
    for i in 0..<out.count { out[i] = high(up32(wide(out[i], g0), 3)) }
  }

  // MARK: Synthesis

  /// 1/A(z) over [n] samples; returns whether any step saturated. [update] keeps the memory.
  @discardableResult
  private func synthesize(_ a: [Int16], _ aOffset: Int, _ x: [Int16], into y: inout [Int16], _ yOffset: Int,
                          count n: Int = 40, memory: UnsafeMutablePointer<Int16>? = nil, update: Bool) -> Bool {
    var hit = false
    var work = [Int16](repeating: 0, count: Self.order + n)
    if let memory {
      for i in 0..<Self.order { work[i] = memory[i] }
    } else {
      for i in 0..<Self.order { work[i] = synMemory[i] }
    }
    for i in 0..<n {
      var s = Int64(x[i]) * Int64(a[aOffset]) * 2
      for j in 1...Self.order {
        let a16 = a[aOffset + j], y16 = work[Self.order + i - j]
        var prod = Int64(a16) * Int64(y16) * 2
        if a16 == .min, y16 == .min {
          prod = Int64(Int32.max)
          hit = true
        }
        s -= prod
        if s > Int64(Int32.max) {
          s = Int64(Int32.max)
          hit = true
        } else if s < Int64(Int32.min) {
          s = Int64(Int32.min)
          hit = true
        }
      }
      s <<= 3
      if s > Int64(Int32.max) {
        s = Int64(Int32.max)
        hit = true
      } else if s < Int64(Int32.min) {
        s = Int64(Int32.min)
        hit = true
      }
      s += 0x8000
      if s > Int64(Int32.max) {
        s = Int64(Int32.max)
        hit = true
      }
      work[Self.order + i] = Int16(truncatingIfNeeded: s >> 16)
    }
    for i in 0..<n { y[yOffset + i] = work[Self.order + i] }
    if update {
      if let memory {
        for i in 0..<Self.order { memory[i] = work[n + i] }
      } else {
        for i in 0..<Self.order { synMemory[i] = work[n + i] }
      }
    }
    return hit
  }

  // MARK: Background noise and activity

  /// The stationary-noise detector; also updates the voiced hangover. True in background noise.
  private func detectBackground(_ speech: [Int16]) -> Bool {
    var s: Int32 = 0
    for v in speech { s = acc(s, v, v) }
    let energy = high(up32(s, 2))
    let minimum = frameEnergyHistory.min() ?? 0
    let noiseFloor = up(min(minimum, 32767), 4)
    var maxEnergy = frameEnergyHistory[0]
    for i in 1..<56 where frameEnergyHistory[i] > maxEnergy { maxEnergy = frameEnergyHistory[i] }
    var maxLast = frameEnergyHistory[40]
    for i in 41..<60 where frameEnergyHistory[i] > maxLast { maxLast = frameEnergyHistory[i] }
    if maxEnergy > 20, energy < 17578, energy > 20, energy < noiseFloor || maxLast < 1953 {
      bgHangover = bgHangover + 1 > 30 ? 30 : bgHangover + 1
    } else {
      bgHangover = 0
    }
    let noise = bgHangover > 1
    frameEnergyHistory.removeFirst()
    frameEnergyHistory.append(energy)
    var limit: Int16 = 13926
    if bgHangover > 8 { limit = 15565 }
    if bgHangover > 15 { limit = 16383 }
    var voiced = median(Array(ltpGainHistory[4..<9])) > limit
    if bgHangover > 20 { voiced = median(ltpGainHistory) > limit }
    voicedHangover = voiced ? 0 : min(voicedHangover + 1, 10)
    return noise
  }

  /// Keeps the LSF and log-energy history the comfort noise needs after speech.
  private func recordActivity(lsf: [Int16], frame: [Int16]) {
    cn.lsfHistoryAt += 10
    if cn.lsfHistoryAt == 80 { cn.lsfHistoryAt = 0 }
    for i in 0..<10 { cn.lsfHistory[cn.lsfHistoryAt + i] = lsf[i] }
    var s: Int32 = 0
    for v in frame { s = acc(s, v, v) }
    let (e, f) = log2Of(s)
    var logEnergy = up(e, 10)
    logEnergy = plus(logEnergy, down(f, 5))
    logEnergy = minus(logEnergy, 7497 + 1024)
    cn.logEnergyHistoryAt += 1
    if cn.logEnergyHistoryAt == 8 { cn.logEnergyHistoryAt = 0 }
    cn.logEnergyHistory[cn.logEnergyHistoryAt] = logEnergy
  }

  // MARK: Comfort noise (TS 26.092)

  /// The receive-side DTX state machine.
  private func receiveState(_ kind: AmrFrameKind) -> AmrSynthesisState {
    let sid = kind == .sidFirst || kind == .sidUpdate || kind == .sidBad
    let inNoise = cn.state == .comfortNoise || cn.state == .comfortNoiseMuted
    var next: AmrSynthesisState
    if sid || (inNoise && (kind == .noData || kind == .speechBad)) {
      next = .comfortNoise
      if cn.state == .comfortNoiseMuted, kind == .sidBad || kind == .sidFirst || kind == .noData {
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
    var encoderInDtx = sid || kind == .noData
    if kind == .noData, next == .speech { encoderInDtx = false }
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

  /// 31-bit maximal-length noise sequence: the next [bits] bits.
  private func noiseBits(_ bits: Int) -> Int16 {
    var out: Int16 = 0
    for _ in 0..<bits {
      let feedback = (cn.seed & 1) ^ ((cn.seed >> 28) & 1)
      out = (out << 1) | Int16(cn.seed & 1)
      cn.seed >>= 1
      if feedback != 0 { cn.seed |= 0x4000_0000 }
    }
    return out
  }

  /// Ten random ±0.5 pulses, one per position pair of each 4-sample group.
  private func noiseCode() -> [Int16] {
    var code = [Int16](repeating: 0, count: Self.subframe)
    for k in 0..<10 {
      let position = Int(noiseBits(2)) * 10 + k
      code[position] = noiseBits(1) > 0 ? 4096 : -4096
    }
    return code
  }

  /// Parameters for a frame that carried none (no data while in speech).
  private func randomParameters(mode: Int) -> [Int16] {
    noDataSeed = Int16(truncatingIfNeeded: Int32(noDataSeed) &* 31821 &+ 13849)
    let widths = AmrNbTables.fieldBits[mode]
    var at = Int(noDataSeed & 0x7F)
    return widths.map { width in
      let v = AmrNbTables.noiseWindow[at] & Int16(truncatingIfNeeded: ~(0xFFFF << Int(width)))
      at += 1
      return v
    }
  }

  /// Reflection coefficients of A(z) (all zero when the filter is unstable).
  private func reflection(_ a: [Int16]) -> [Int16] {
    var state = Array(a[1...10])
    var refl = [Int16](repeating: 0, count: 10)
    var next = [Int16](repeating: 0, count: 10)
    for i in stride(from: 9, through: 0, by: -1) {
      if abs16(state[i]) >= 4096 { return [Int16](repeating: 0, count: 10) }
      refl[i] = up(state[i], 3)
      var s = minus32(.max, wide(refl[i], refl[i]))
      let norm = headroom32(s)
      let scale = 15 - norm
      s = up32(s, norm)
      let mult = ratio(16384, rounded(s))
      for j in 0..<i {
        let t = rounded(dec(Int32(state[j]) << 16, refl[i], state[i - j - 1]))
        let v = down32Rounded(wide(mult, t), scale)
        if abs32(v) > 32767 { return [Int16](repeating: 0, count: 10) }
        next[j] = low(v)
      }
      for j in 0..<i { state[j] = next[j] }
    }
    return refl
  }

  private func comfortNoise(state: AmrSynthesisState, mode: Int, params: [Int16], synth: inout [Int16], az: inout [Int16]) {
    let adjust: [Int16] = [-1023, -878, -732, -586, -440, -294, -148, 0, 0]
    let deviationScale: [Int16] = [20000, 20000, 20000, 20000, 20000, 18000, 16384, 8192, 0, 0]
    let modeIndex = max(0, min(mode, 8))
    if cn.hangoverAdded, cn.sidFrame {
      // A first SID after a hangover: average the decoded speech of the last eight frames.
      cn.logEnergyAdjust = adjust[modeIndex]
      var at = cn.lsfHistoryAt + 10
      if at == 80 { at = 0 }
      for i in 0..<10 { cn.lsfHistory[at + i] = cn.lsfHistory[cn.lsfHistoryAt + i] }
      var e = cn.logEnergyHistoryAt + 1
      if e == 8 { e = 0 }
      cn.logEnergyHistory[e] = cn.logEnergyHistory[cn.logEnergyHistoryAt]
      cn.logEnergy = 0
      var sums = [Int32](repeating: 0, count: 10)
      for k in 0..<8 {
        cn.logEnergy = plus(cn.logEnergy, down(cn.logEnergyHistory[k], 3))
        for j in 0..<10 { sums[j] = plus32(sums[j], Int32(cn.lsfHistory[k * 10 + j])) }
      }
      let lsf = sums.map { low(down32($0, 3)) }
      cn.lsp = lsfToLsp(lsf)
      cn.logEnergy = minus(cn.logEnergy, cn.logEnergyAdjust)
      cn.lsfDeviation = cn.lsfHistory
      for i in 0..<10 {
        var sum: Int32 = 0
        for k in 0..<8 { sum = plus32(sum, Int32(cn.lsfDeviation[i + k * 10])) }
        let mean = low(down32(sum, 3))
        for k in 0..<8 {
          var d = frac(minus(cn.lsfDeviation[i + k * 10], mean), deviationScale[i])
          let negative = d < 0
          d = abs16(d)
          if d > 655 { d = plus(655, down(minus(d, 655), 2)) }
          if d > 1310 { d = 1310 }
          cn.lsfDeviation[i + k * 10] = negative ? -d : d
        }
      }
    }
    if cn.sidFrame {
      cn.lspOld = cn.lsp
      cn.oldLogEnergy = cn.logEnergy
      if cn.validData {
        var length = cn.sinceLastSid
        cn.sinceLastSid = 0
        if length > 32 { length = 32 }
        cn.sidPeriodInverse = length >= 2 ? ratio(1 << 10, up(length, 10)) : 1 << 14
        // A temporary residual start for the SID's LSF quantizer, cleared again afterwards.
        let start = clampIndex(params[0], 8) * 10
        pastResidual = Array(AmrNbTables.sidResidualStart[start..<(start + 10)])
        cn.lsp = decodeLsfSplit3(mode: Self.sid, bad: false, indices: Array(params[1..<4]))
        pastResidual = [Int16](repeating: 0, count: 10)
        let energyIndex = params[4]
        cn.logEnergy = up(energyIndex, 9)
        cn.logEnergy = minus(cn.logEnergy, 2560 * 2)
        if energyIndex == 0 { cn.logEnergy = .min }
        if !cn.dataUpdated || cn.state == .speech {
          cn.lspOld = cn.lsp
          cn.oldLogEnergy = cn.logEnergy
        }
      }
    }

    cn.logEnergyAdjust = plus(frac(cn.logEnergyAdjust, 29491), down(frac(up(adjust[modeIndex], 5), 3277), 5))
    var factor = up(plus(1, cn.sinceLastSid), 10)
    factor = frac(factor, cn.sidPeriodInverse)
    if factor > 1024 { factor = 1024 }
    factor = up(factor, 4)
    var logEnergy = wide(factor, cn.logEnergy)
    var lsp = cn.lsp.map { frac(factor, $0) }
    factor = minus(16384, factor)
    logEnergy = acc(logEnergy, factor, cn.oldLogEnergy)
    for i in 0..<10 {
      lsp[i] = plus(lsp[i], frac(factor, cn.lspOld[i]))
      lsp[i] = up(lsp[i], 1)
    }

    var variability = minus(cn.logGainMean, 2457)
    variability = minus(4096, frac(variability, 9830))
    variability = max(0, min(variability, 4096))
    variability = up(variability, 3)
    let row = Int(noiseBits(3))
    var lsf = lspToLsf(lsp)
    var lsfVaried = lsf
    for i in 0..<10 { lsfVaried[i] = plus(lsfVaried[i], frac(variability, cn.lsfDeviation[i + row * 10])) }
    keepApart(&lsf, gap: 205)
    keepApart(&lsfVaried, gap: 205)
    pastLsf = lsf
    let a = lspToLpc(lsfToLsp(lsf))
    let aVaried = lspToLpc(lsfToLsp(lsfVaried))
    for k in 0..<4 { store(a, at: k, &az) }

    let refl = reflection(a)
    var predError: Int16 = 32767
    for i in 0..<10 { predError = frac(predError, minus(32767, frac(refl[i], refl[i]))) }
    let (pe, pm) = log2Of(Int32(predError))
    var logGain = up(minus(pe, 15), 12)
    logGain = down(minus(0, plus(logGain, down(pm, 3))), 1)
    cn.logGainMean = plus(frac(29491, cn.logGainMean), frac(3277, logGain))

    logEnergy = down32(logEnergy, 10)
    logEnergy = plus32(logEnergy, 4 * 65536)
    logEnergy = minus32(logEnergy, up32(Int32(logGain), 4))
    logEnergy = plus32(logEnergy, up32(Int32(cn.logEnergyAdjust), 5))
    let le = high(logEnergy)
    let lm = low(down32(minus32(logEnergy, Int32(le) << 16), 1))
    let level = low(pow2Of(le, lm))
    synMemory.withUnsafeMutableBufferPointer { mem in
      for k in 0..<4 {
        let ex = noiseCode().map { frac(level, $0) }
        synthesize(aVaried, 0, ex, into: &synth, k * Self.subframe, memory: mem.baseAddress, update: true)
      }
    }
    hangVar = 20
    hangCount = 0

    if state == .comfortNoiseMuted {
      var length = cn.sinceLastSid
      if length > 32 { length = 32 }
      if length <= 0 { length = 8 }
      cn.sidPeriodInverse = ratio(1 << 10, up(length, 10))
      cn.sinceLastSid = 0
      cn.lspOld = cn.lsp
      cn.oldLogEnergy = cn.logEnergy
      cn.logEnergy = minus(cn.logEnergy, 256)
    }
    if cn.sidFrame, cn.validData || cn.hangoverAdded {
      cn.sinceLastSid = 0
      cn.dataUpdated = true
    }
  }

  // MARK: Post-processing

  private func postFilter(mode: Int, synth: inout [Int16], az: [Int16]) {
    let n = Self.order
    for i in 0..<Self.frameLength { postHistory[n + i] = synth[i] }
    let (numerator, denominator) = mode == Self.mr122 || mode == Self.mr102
      ? (AmrNbTables.postGamma[0], AmrNbTables.postGamma[1]) : (AmrNbTables.postGamma[2], AmrNbTables.postGamma[3])
    for sub in 0..<4 {
      let start = sub * Self.subframe
      let a = Array(az[(sub * (n + 1))..<((sub + 1) * (n + 1))])
      let ap3 = weighted(a, numerator)
      let ap4 = weighted(a, denominator)
      // Residual through A(z/γn).
      var residual = [Int16](repeating: 0, count: Self.subframe)
      for i in 0..<Self.subframe {
        var s = wide(postHistory[n + start + i], ap3[0])
        for j in 1...n { s = acc(s, ap3[j], postHistory[n + start + i - j]) }
        residual[i] = rounded(up32(s, 3))
      }
      // Tilt of the combined filter's impulse response.
      var h = [Int16](repeating: 0, count: 22)
      for i in 0...n { h[i] = ap3[i] }
      var zeros = [Int16](repeating: 0, count: n)
      zeros.withUnsafeMutableBufferPointer { z in
        synthesize(ap4, 0, h, into: &h, 0, count: 22, memory: z.baseAddress, update: false)
      }
      var s = wide(h[0], h[0])
      for i in 1..<22 { s = acc(s, h[i], h[i]) }
      let r0 = high(s)
      s = wide(h[0], h[1])
      for i in 1..<21 { s = acc(s, h[i], h[i + 1]) }
      var r1 = high(s)
      if r1 <= 0 {
        r1 = 0
      } else {
        r1 = ratio(frac(r1, 26214), r0)
      }
      // Tilt compensation 1 − µ·z^−1 on the residual.
      let last = residual[Self.subframe - 1]
      for i in stride(from: Self.subframe - 1, to: 0, by: -1) { residual[i] = minus(residual[i], frac(r1, residual[i - 1])) }
      residual[0] = minus(residual[0], frac(r1, tiltMemory))
      tiltMemory = last
      postSynMemory.withUnsafeMutableBufferPointer { mem in
        synthesize(ap4, 0, residual, into: &synth, start, memory: mem.baseAddress, update: true)
      }
      gainControl(input: Array(postHistory[(n + start)..<(n + start + Self.subframe)]), &synth, start)
    }
    for i in 0..<n { postHistory[i] = postHistory[Self.frameLength + i] }
  }

  private func weighted(_ a: [Int16], _ gamma: [Int16]) -> [Int16] {
    var out = a
    for i in 1...Self.order { out[i] = rounded(wide(a[i], gamma[i - 1])) }
    return out
  }

  /// The post-filter's automatic gain control: output energy follows the input's, smoothed.
  private func gainControl(input: [Int16], _ y: inout [Int16], _ start: Int) {
    let out = Array(y[start..<(start + Self.subframe)])
    var s = controlEnergy(out)
    if s == 0 {
      postGain = 0
      return
    }
    var e = headroom32(s) - 1
    let gainOut = rounded(up32(s, e))
    s = controlEnergy(input)
    var g0: Int16 = 0
    if s != 0 {
      let i = headroom32(s)
      let gainIn = rounded(up32(s, i))
      e -= i
      var r = Int32(ratio(gainOut, gainIn))
      r = up32(r, 7)
      r = down32(r, e)
      let g = rounded(up32(inverseSqrt(r), 9))
      g0 = frac(g, minus(32767, 29491))
    }
    var gain = postGain
    for i in 0..<Self.subframe {
      gain = frac(gain, 29491)
      gain = plus(gain, g0)
      y[start + i] = high(up32(wide(y[start + i], gain), 3))
    }
    postGain = gain
  }

  /// The output high-pass (cut-off 60 Hz) with its ×2 gain.
  private func highPass(_ x: inout [Int16]) {
    for i in 0..<x.count {
      let x2 = hp.x1
      hp.x1 = hp.x0
      hp.x0 = x[i]
      var s = times(hp.y1hi, hp.y1lo, 15836)
      s = plus32(s, times(hp.y2hi, hp.y2lo, -7667))
      s = acc(s, hp.x0, 7699)
      s = acc(s, hp.x1, -15398)
      s = acc(s, x2, 7699)
      s = up32(s, 2)
      x[i] = rounded(up32(s, 1))
      hp.y2hi = hp.y1hi
      hp.y2lo = hp.y1lo
      (hp.y1hi, hp.y1lo) = split(s)
    }
  }
}
