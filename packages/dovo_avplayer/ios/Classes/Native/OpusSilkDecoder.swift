// OWNER: NAT-09
//
// The SILK layer of Dovo's Opus decoder (RFC 6716 section 4.2): linear-prediction speech coding at
// 8, 12 or 16 kHz in 10 or 20 ms frames, one to three frames per Opus frame, mono or mid/side
// stereo. Decoding is bit-exact integer arithmetic (OpusSilkMath.swift), through the excitation,
// long- and short-term synthesis, the concealment that bridges a missing frame (and keeps its
// state up to date on every good one), comfort noise, stereo unmixing and the normative
// resampler to 48 kHz. Redundant (LBRR) frames are parsed and skipped, as a decoder without
// forward error correction does.

/// One LSF codebook (narrow/medium band: order 10; wide band: order 16).
struct SilkLsfCodebook {
  let order: Int
  let stepQ16: Int32
  let stage1: [Int32]
  let weights: [Int32]
  let stage1Icdf: [UInt8]
  let select: [UInt8]
  let stage2Icdf: [UInt8]
  let predictor: [Int32]
  let minSpacing: [Int32]

  static let narrow = SilkLsfCodebook(
    order: 10, stepQ16: 11796, stage1: OpusTables.silkLsfNbStage1, weights: OpusTables.silkLsfNbWeights,
    stage1Icdf: OpusTables.silkLsfNbStage1Icdf, select: OpusTables.silkLsfNbSelect,
    stage2Icdf: OpusTables.silkLsfNbStage2Icdf, predictor: OpusTables.silkLsfNbPredictor,
    minSpacing: OpusTables.silkLsfNbMinSpacing)
  static let wide = SilkLsfCodebook(
    order: 16, stepQ16: 9830, stage1: OpusTables.silkLsfWbStage1, weights: OpusTables.silkLsfWbWeights,
    stage1Icdf: OpusTables.silkLsfWbStage1Icdf, select: OpusTables.silkLsfWbSelect,
    stage2Icdf: OpusTables.silkLsfWbStage2Icdf, predictor: OpusTables.silkLsfWbPredictor,
    minSpacing: OpusTables.silkLsfWbMinSpacing)

  /// The second-stage table offsets and predictor weights of first-stage vector [index].
  func unpack(_ index: Int) -> (tables: [Int], predictor: [Int32]) {
    var tables = [Int](repeating: 0, count: order), pred = [Int32](repeating: 0, count: order)
    var i = 0
    var at = index * order / 2
    while i < order {
      let entry = Int(select[at])
      at += 1
      tables[i] = ((entry >> 1) & 7) * 9
      pred[i] = predictor[i + (entry & 1) * (order - 1)]
      tables[i + 1] = ((entry >> 5) & 7) * 9
      pred[i + 1] = predictor[i + ((entry >> 4) & 1) * (order - 1) + 1]
      i += 2
    }
    return (tables, pred)
  }
}

/// The SILK decoder's normative resampler from 8, 12 or 16 kHz to 48 kHz: an all-pass two-times
/// upsampler followed by a 12-phase fractional FIR.
struct SilkResampler {
  private var allpass = [Int32](repeating: 0, count: 6)
  private var fir = [Int16](repeating: 0, count: 8)
  private var delayBuffer = [Int16](repeating: 0, count: 48)
  private var inputKHz = 16
  private var inputDelay = 0
  private var batch = 160
  private var step: Int32 = 0
  private var work = [Int16](repeating: 0, count: 2 * 160 + 8)

  init(inputRate: Int = 16000) {
    inputKHz = inputRate / 1000
    inputDelay = [8: 0, 12: 4, 16: 7][inputKHz] ?? 0
    batch = inputKHz * 10
    step = silkShiftLeft(silkDiv(silkShiftLeft(Int32(inputRate), 15), 48000), 2)
    while silkMulWW(step, 48000) < silkShiftLeft(Int32(inputRate), 1) { step += 1 }
  }

  private mutating func upsample2(_ out: UnsafeMutablePointer<Int16>, _ input: UnsafePointer<Int16>, _ count: Int) {
    let even = OpusTables.silkAllpassEven, odd = OpusTables.silkAllpassOdd
    var s0 = allpass[0], s1 = allpass[1], s2 = allpass[2], s3 = allpass[3], s4 = allpass[4], s5 = allpass[5]
    for k in 0..<count {
      let x = silkShiftLeft(Int32(input[k]), 10)
      var y = x &- s0
      var t = silkMulWB(y, even[0])
      var o1 = s0 &+ t
      s0 = x &+ t
      y = o1 &- s1
      t = silkMulWB(y, even[1])
      var o2 = s1 &+ t
      s1 = o1 &+ t
      y = o2 &- s2
      t = silkMlaWB(y, y, even[2])
      o1 = s2 &+ t
      s2 = o2 &+ t
      out[2 * k] = Int16(silkSat16(silkShiftRound(o1, 10)))
      y = x &- s3
      t = silkMulWB(y, odd[0])
      o1 = s3 &+ t
      s3 = x &+ t
      y = o1 &- s4
      t = silkMulWB(y, odd[1])
      o2 = s4 &+ t
      s4 = o1 &+ t
      y = o2 &- s5
      t = silkMlaWB(y, y, odd[2])
      o1 = s5 &+ t
      s5 = o2 &+ t
      out[2 * k + 1] = Int16(silkSat16(silkShiftRound(o1, 10)))
    }
    allpass[0] = s0; allpass[1] = s1; allpass[2] = s2; allpass[3] = s3; allpass[4] = s4; allpass[5] = s5
  }

  private mutating func upsampleBlock(_ out: UnsafeMutablePointer<Int16>, _ input: UnsafePointer<Int16>,
                                      _ count: Int) -> UnsafeMutablePointer<Int16> {
    var out = out, input = input, left = count
    let step = self.step
    let filter = OpusTables.silkUpsampleFir
    var taken = 0
    var scratch: [Int16] = []
    swap(&scratch, &work)
    defer { swap(&scratch, &work) }
    scratch.withUnsafeMutableBufferPointer { buffer in
      let buf = buffer.baseAddress!
      for i in 0..<8 { buf[i] = fir[i] }
      while true {
        taken = min(left, batch)
        upsample2(buf + 8, input, taken)
        let end = Int32(taken) << 17
        var index: Int32 = 0
        while index < end {
          let phase = Int(silkMulWB(index & 0xFFFF, 12))
          let p = buf + Int(index >> 16)
          var r = Int32(p[0]) &* filter[phase * 4]
          r = r &+ Int32(p[1]) &* filter[phase * 4 + 1]
          r = r &+ Int32(p[2]) &* filter[phase * 4 + 2]
          r = r &+ Int32(p[3]) &* filter[phase * 4 + 3]
          r = r &+ Int32(p[4]) &* filter[(11 - phase) * 4 + 3]
          r = r &+ Int32(p[5]) &* filter[(11 - phase) * 4 + 2]
          r = r &+ Int32(p[6]) &* filter[(11 - phase) * 4 + 1]
          r = r &+ Int32(p[7]) &* filter[(11 - phase) * 4]
          out.pointee = Int16(silkSat16(silkShiftRound(r, 15)))
          out += 1
          index += step
        }
        input += taken
        left -= taken
        guard left > 0 else { break }
        for i in 0..<8 { buf[i] = buf[2 * taken + i] }
      }
      for i in 0..<8 { fir[i] = buf[2 * taken + i] }
    }
    return out
  }

  /// [count] input samples (at least 1 ms) to 48 kHz in [out] (count × 48 / input kHz samples).
  mutating func process(_ out: UnsafeMutablePointer<Int16>, _ input: UnsafePointer<Int16>, _ count: Int) {
    let fresh = inputKHz - inputDelay
    for i in 0..<fresh { delayBuffer[inputDelay + i] = input[i] }
    delayBuffer.withUnsafeBufferPointer { _ = upsampleBlock(out, $0.baseAddress!, inputKHz) }
    _ = upsampleBlock(out + 48, input + fresh, count - inputKHz)
    for i in 0..<inputDelay { delayBuffer[i] = input[count - inputDelay + i] }
  }
}

/// The side information of one SILK frame (RFC 6716 4.2.7).
struct SilkSideInfo {
  var signalType = 0
  var quantOffsetType = 0
  var gains = [Int](repeating: 0, count: 4)
  var lsf = [Int](repeating: 0, count: 17)
  var lsfInterpolation = 4
  var lagIndex = 0
  var contourIndex = 0
  var periodicity = 0
  var ltpIndex = [Int](repeating: 0, count: 4)
  var ltpScaleIndex = 0
  var seed = 0
}

/// What decoding one frame's parameters yields (RFC 6716 4.2.7.9).
struct SilkFrameParameters {
  var pitch = [Int](repeating: 0, count: 4)
  var gainsQ16 = [Int32](repeating: 0, count: 4)
  var lpcQ12 = [[Int32]](repeating: [Int32](repeating: 0, count: 16), count: 2)
  var ltpQ14 = [Int32](repeating: 0, count: 20)
  var ltpScaleQ14: Int32 = 0
}

/// One SILK channel's decoder state (mid or side).
final class SilkChannel {
  static let codeIndependently = 0, codeIndependentlyNoLtpScaling = 1, codeConditionally = 2
  static let inactive = 0, unvoiced = 1, voiced = 2

  var prevGainQ16: Int32 = 65536
  var excitation = [Int32](repeating: 0, count: 320)
  var lpcState = [Int32](repeating: 0, count: 16)
  var output = [Int16](repeating: 0, count: 480)
  var lagPrev = 0
  var lastGainIndex = 0
  var sampleKHz = 0
  var apiRate = 0
  var subframes = 0
  var frameLength = 0
  var subframeLength = 0
  var ltpMemory = 0
  var lpcOrder = 0
  var prevLsf = [Int32](repeating: 0, count: 16)
  var firstFrameAfterReset = true
  var lagLowIcdf = OpusTables.silkUniform8
  var contourIcdf = OpusTables.silkContourWide20
  var framesDecoded = 0
  var framesPerPacket = 0
  var ecPrevSignalType = 0
  var ecPrevLagIndex = 0
  var vad = [Bool](repeating: false, count: 3)
  var lbrrFlag = false
  var lbrr = [Bool](repeating: false, count: 3)
  var resampler = SilkResampler()
  var codebook = SilkLsfCodebook.narrow
  var info = SilkSideInfo()
  var lossCount = 0
  var prevSignalType = 0

  // Comfort noise.
  var cngExcitation = [Int32](repeating: 0, count: 320)
  var cngLsf = [Int32](repeating: 0, count: 16)
  var cngSynthesis = [Int32](repeating: 0, count: 16)
  var cngGainQ16: Int32 = 0
  var cngSeed: Int32 = 0
  var cngKHz = 0

  // Concealment.
  var plcPitchQ8: Int32 = 0
  var plcLtpQ14 = [Int32](repeating: 0, count: 5)
  var plcLpcQ12 = [Int32](repeating: 0, count: 16)
  var plcLastFrameLost = false
  var plcSeed: Int32 = 0
  var plcRandomScaleQ14: Int32 = 0
  var plcConcealedEnergy: Int32 = 0
  var plcConcealedShift = 0
  var plcPrevLtpScaleQ14: Int32 = 0
  var plcPrevGainQ16: [Int32] = [65536, 65536]
  var plcKHz = 0
  var plcSubframes = 2
  var plcSubframeLength = 20

  // Scratch.
  private var pulses = [Int16](repeating: 0, count: 320)
  private var ltpState = [Int16](repeating: 0, count: 320)
  private var ltpStateQ15 = [Int32](repeating: 0, count: 640)
  private var residual = [Int32](repeating: 0, count: 80)
  private var lpcWork = [Int32](repeating: 0, count: 336)

  init() { reset() }

  /// The state after a reset: everything cleared, the concealment and comfort noise re-armed.
  func reset() {
    prevGainQ16 = 65536
    for i in 0..<320 { excitation[i] = 0; cngExcitation[i] = 0 }
    for i in 0..<16 { lpcState[i] = 0; prevLsf[i] = 0; cngLsf[i] = 0; cngSynthesis[i] = 0; plcLpcQ12[i] = 0 }
    for i in 0..<480 { output[i] = 0 }
    lagPrev = 0; lastGainIndex = 0; sampleKHz = 0; apiRate = 0; subframes = 0; frameLength = 0
    subframeLength = 0; ltpMemory = 0; lpcOrder = 0; firstFrameAfterReset = true
    framesDecoded = 0; framesPerPacket = 0; ecPrevSignalType = 0; ecPrevLagIndex = 0
    vad = [false, false, false]; lbrrFlag = false; lbrr = [false, false, false]
    resampler = SilkResampler(); info = SilkSideInfo(); lossCount = 0; prevSignalType = 0
    cngGainQ16 = 0; cngKHz = 0
    cngSeed = 3_176_576 // the comfort noise reset with order 0 sets only the seed
    plcLtpQ14 = [0, 0, 0, 0, 0]; plcLastFrameLost = false; plcSeed = 0; plcRandomScaleQ14 = 0
    plcConcealedEnergy = 0; plcConcealedShift = 0; plcPrevLtpScaleQ14 = 0; plcKHz = 0
    resetConcealment()
  }

  private func resetConcealment() {
    plcPitchQ8 = silkShiftLeft(Int32(frameLength), 7)
    plcPrevGainQ16 = [65536, 65536]
    plcSubframeLength = 20
    plcSubframes = 2
  }

  private func resetComfortNoise() {
    let step = silkDiv(32767, Int32(lpcOrder + 1))
    var acc: Int32 = 0
    for i in 0..<lpcOrder {
      acc += step
      cngLsf[i] = acc
    }
    cngGainQ16 = 0
    cngSeed = 3_176_576
  }

  /// Sets the internal rate (kHz) and the frame layout (RFC 6716 4.2.2).
  func setRate(_ kHz: Int, apiRate api: Int) {
    subframeLength = 5 * kHz
    let length = subframes * subframeLength
    if sampleKHz != kHz || apiRate != api {
      resampler = SilkResampler(inputRate: kHz * 1000)
      apiRate = api
    }
    guard sampleKHz != kHz || length != frameLength else { return }
    if kHz == 8 {
      contourIcdf = subframes == 4 ? OpusTables.silkContourNarrow20 : OpusTables.silkContourNarrow10
    } else {
      contourIcdf = subframes == 4 ? OpusTables.silkContourWide20 : OpusTables.silkContourWide10
    }
    if sampleKHz != kHz {
      ltpMemory = 20 * kHz
      if kHz == 16 {
        lpcOrder = 16
        codebook = .wide
        lagLowIcdf = OpusTables.silkUniform8
      } else {
        lpcOrder = 10
        codebook = .narrow
        lagLowIcdf = kHz == 12 ? OpusTables.silkUniform6 : OpusTables.silkUniform4
      }
      firstFrameAfterReset = true
      lagPrev = 100
      lastGainIndex = 10
      prevSignalType = Self.inactive
      for i in 0..<480 { output[i] = 0 }
      for i in 0..<16 { lpcState[i] = 0 }
    }
    sampleKHz = kHz
    frameLength = length
  }

  // MARK: Side information and excitation

  /// RFC 6716 4.2.7.3 to 4.2.7.8.
  func decodeIndices(_ rd: inout OpusRangeDecoder, frame: Int, redundant: Bool, condCoding: Int) {
    let index: Int
    if redundant || vad[frame] {
      index = rd.icdf(OpusTables.silkTypeOffsetVad) + 2
    } else {
      index = rd.icdf(OpusTables.silkTypeOffsetNoVad)
    }
    info.signalType = index >> 1
    info.quantOffsetType = index & 1
    if condCoding == Self.codeConditionally {
      info.gains[0] = rd.icdf(OpusTables.silkDeltaGain)
    } else {
      info.gains[0] = rd.icdf(OpusTables.silkGainMsb, offset: info.signalType * 8) << 3
      info.gains[0] += rd.icdf(OpusTables.silkUniform8)
    }
    for i in 1..<subframes { info.gains[i] = rd.icdf(OpusTables.silkDeltaGain) }
    let cb = codebook
    info.lsf[0] = rd.icdf(cb.stage1Icdf, offset: (info.signalType >> 1) * 32)
    let (tables, _) = cb.unpack(info.lsf[0])
    for i in 0..<cb.order {
      var v = rd.icdf(cb.stage2Icdf, offset: tables[i])
      if v == 0 {
        v -= rd.icdf(OpusTables.silkNlsfExtension)
      } else if v == 8 {
        v += rd.icdf(OpusTables.silkNlsfExtension)
      }
      info.lsf[i + 1] = v - 4
    }
    info.lsfInterpolation = subframes == 4 ? rd.icdf(OpusTables.silkInterpolation) : 4
    if info.signalType == Self.voiced {
      var absolute = true
      if condCoding == Self.codeConditionally && ecPrevSignalType == Self.voiced {
        let delta = rd.icdf(OpusTables.silkPitchDelta)
        if delta > 0 {
          info.lagIndex = Int(Int16(truncatingIfNeeded: ecPrevLagIndex + delta - 9))
          absolute = false
        }
      }
      if absolute {
        info.lagIndex = rd.icdf(OpusTables.silkPitchLagHigh) * (sampleKHz >> 1)
        info.lagIndex += rd.icdf(lagLowIcdf)
      }
      ecPrevLagIndex = info.lagIndex
      info.contourIndex = rd.icdf(contourIcdf)
      info.periodicity = rd.icdf(OpusTables.silkLtpPeriodicity)
      let gainTable = [OpusTables.silkLtpGain0, OpusTables.silkLtpGain1, OpusTables.silkLtpGain2][info.periodicity]
      for k in 0..<subframes { info.ltpIndex[k] = rd.icdf(gainTable) }
      info.ltpScaleIndex = condCoding == Self.codeIndependently ? rd.icdf(OpusTables.silkLtpScaleIcdf) : 0
    }
    ecPrevSignalType = info.signalType
    info.seed = rd.icdf(OpusTables.silkUniform4)
  }

  private func shellSplit(_ rd: inout OpusRangeDecoder, _ out: UnsafeMutablePointer<Int16>, count: Int, pulses p: Int) {
    if count == 1 {
      out[0] = Int16(p)
      return
    }
    let table: [UInt8]
    switch count {
    case 2: table = OpusTables.silkShell0
    case 4: table = OpusTables.silkShell1
    case 8: table = OpusTables.silkShell2
    default: table = OpusTables.silkShell3
    }
    let left = p > 0 ? rd.icdf(table, offset: Int(OpusTables.silkShellOffsets[p])) : 0
    if count == 2 {
      out[0] = Int16(left)
      out[1] = Int16(p - left)
      return
    }
    shellSplit(&rd, out, count: count / 2, pulses: left)
    shellSplit(&rd, out + count / 2, count: count / 2, pulses: p - left)
  }

  /// RFC 6716 4.2.7.8: the frame's quantised excitation in [pulses].
  func decodePulses(_ rd: inout OpusRangeDecoder) {
    let rate = rd.icdf(OpusTables.silkRateLevels, offset: (info.signalType >> 1) * 9)
    var blocks = frameLength >> 4
    if blocks * 16 < frameLength { blocks += 1 }
    var sums = [Int](repeating: 0, count: 20), shifts = [Int](repeating: 0, count: 20)
    for i in 0..<blocks {
      sums[i] = rd.icdf(OpusTables.silkPulseCounts, offset: rate * 18)
      while sums[i] == 17 {
        shifts[i] += 1
        sums[i] = rd.icdf(OpusTables.silkPulseCounts, offset: 9 * 18 + (shifts[i] == 10 ? 1 : 0))
      }
    }
    pulses.withUnsafeMutableBufferPointer { buffer in
      let p = buffer.baseAddress!
      for i in 0..<blocks {
        if sums[i] > 0 {
          shellSplit(&rd, p + 16 * i, count: 16, pulses: sums[i])
        } else {
          for j in 0..<16 { p[16 * i + j] = 0 }
        }
      }
      for i in 0..<blocks where shifts[i] > 0 {
        for k in 0..<16 {
          var q = Int(p[16 * i + k])
          for _ in 0..<shifts[i] { q = q << 1 + rd.icdf(OpusTables.silkLsbIcdf) }
          p[16 * i + k] = Int16(truncatingIfNeeded: q)
        }
        sums[i] |= shifts[i] << 5
      }
      let signBase = 7 * (info.quantOffsetType + (info.signalType << 1))
      var icdf: [UInt8] = [0, 0]
      let signBlocks = (frameLength + 8) >> 4
      for i in 0..<signBlocks where sums[i] > 0 {
        icdf[0] = OpusTables.silkSigns[signBase + min(sums[i] & 0x1F, 6)]
        for j in 0..<16 where p[16 * i + j] > 0 {
          let s = rd.icdf(icdf)
          p[16 * i + j] = Int16(truncatingIfNeeded: Int(p[16 * i + j]) * (s << 1 - 1))
        }
      }
    }
  }

  // MARK: Parameters

  private func dequantGains(_ conditional: Bool) -> [Int32] {
    var out = [Int32](repeating: 0, count: 4)
    for k in 0..<subframes {
      if k == 0 && !conditional {
        lastGainIndex = max(info.gains[k], lastGainIndex - 16)
      } else {
        let delta = info.gains[k] - 4
        let threshold = 2 * 36 - 64 + lastGainIndex
        lastGainIndex += delta > threshold ? (delta << 1) - threshold : delta
      }
      lastGainIndex = min(max(lastGainIndex, 0), 63)
      // INV_SCALE_Q16 = 65536 × (86 × 128 / 6) / 63; OFFSET = 2 × 128 / 6 + 16 × 128.
      out[k] = silkLog2Lin(min(silkMulWB(1_907_825, Int32(lastGainIndex)) + 2090, 3967))
    }
    return out
  }

  /// RFC 6716 4.2.7.5: the Q15 LSFs of the current indices (dequantised and stabilised).
  private func decodeLsf() -> [Int32] {
    let cb = codebook
    let (_, pred) = cb.unpack(info.lsf[0])
    let order = cb.order
    var residual = [Int32](repeating: 0, count: order)
    var out: Int32 = 0
    for i in stride(from: order - 1, through: 0, by: -1) {
      let prediction = silkMulBB(out, pred[i]) >> 8
      out = silkShiftLeft(Int32(info.lsf[i + 1]), 10)
      if out > 0 { out -= 102 } else if out < 0 { out += 102 }
      out = silkMlaWB(prediction, out, cb.stepQ16)
      residual[i] = Int32(Int16(truncatingIfNeeded: out))
    }
    var lsf = [Int32](repeating: 0, count: order)
    let base = info.lsf[0] * order
    for i in 0..<order {
      let v = silkDiv(silkShiftLeft(residual[i], 14), cb.weights[base + i]) &+ silkShiftLeft(cb.stage1[base + i], 7)
      lsf[i] = min(max(v, 0), 32767)
    }
    Self.stabilize(&lsf, cb.minSpacing, order)
    return lsf
  }

  /// RFC 6716 4.2.7.5.4: enforces the minimum LSF spacing.
  static func stabilize(_ lsf: inout [Int32], _ spacing: [Int32], _ order: Int) {
    for _ in 0..<20 {
      var minDiff = lsf[0] - spacing[0]
      var at = 0
      for i in 1..<order {
        let d = lsf[i] - (lsf[i - 1] + spacing[i])
        if d < minDiff {
          minDiff = d
          at = i
        }
      }
      let last = 32768 - (lsf[order - 1] + spacing[order])
      if last < minDiff {
        minDiff = last
        at = order
      }
      if minDiff >= 0 { return }
      if at == 0 {
        lsf[0] = spacing[0]
      } else if at == order {
        lsf[order - 1] = 32768 - spacing[order]
      } else {
        var minCenter: Int32 = 0
        for k in 0..<at { minCenter += spacing[k] }
        minCenter += spacing[at] >> 1
        var maxCenter: Int32 = 32768
        var k = order
        while k > at {
          maxCenter -= spacing[k]
          k -= 1
        }
        maxCenter -= spacing[at] >> 1
        let center = Int32(Int16(truncatingIfNeeded: silkLimit(silkShiftRound(lsf[at - 1] + lsf[at], 1), minCenter, maxCenter)))
        lsf[at - 1] = Int32(Int16(truncatingIfNeeded: center - (spacing[at] >> 1)))
        lsf[at] = Int32(Int16(truncatingIfNeeded: lsf[at - 1] + spacing[at]))
      }
    }
    for i in 1..<order {
      let value = lsf[i]
      var j = i - 1
      while j >= 0 && value < lsf[j] {
        lsf[j + 1] = lsf[j]
        j -= 1
      }
      lsf[j + 1] = value
    }
    lsf[0] = max(lsf[0], spacing[0])
    for i in 1..<order { lsf[i] = max(lsf[i], silkSat16(lsf[i - 1] + spacing[i])) }
    lsf[order - 1] = min(lsf[order - 1], 32768 - spacing[order])
    for i in stride(from: order - 2, through: 0, by: -1) { lsf[i] = min(lsf[i], lsf[i + 1] - spacing[i + 1]) }
  }

  /// RFC 6716 4.2.7.9.
  func decodeParameters(condCoding: Int) -> SilkFrameParameters {
    var p = SilkFrameParameters()
    p.gainsQ16 = dequantGains(condCoding == Self.codeConditionally)
    let lsf = decodeLsf()
    p.lpcQ12[1] = SilkLpc.fromLsf(lsf, order: lpcOrder) + [Int32](repeating: 0, count: 16 - lpcOrder)
    if firstFrameAfterReset { info.lsfInterpolation = 4 }
    if info.lsfInterpolation < 4 {
      var lsf0 = [Int32](repeating: 0, count: lpcOrder)
      for i in 0..<lpcOrder {
        lsf0[i] = Int32(Int16(truncatingIfNeeded: prevLsf[i] + ((Int32(info.lsfInterpolation) &* (lsf[i] - prevLsf[i])) >> 2)))
      }
      p.lpcQ12[0] = SilkLpc.fromLsf(lsf0, order: lpcOrder) + [Int32](repeating: 0, count: 16 - lpcOrder)
    } else {
      p.lpcQ12[0] = p.lpcQ12[1]
    }
    for i in 0..<lpcOrder { prevLsf[i] = lsf[i] }
    if lossCount != 0 {
      SilkLpc.expand(&p.lpcQ12[0], order: lpcOrder, chirp: 63570)
      SilkLpc.expand(&p.lpcQ12[1], order: lpcOrder, chirp: 63570)
    }
    if info.signalType == Self.voiced {
      let table: [Int32], size: Int
      if sampleKHz == 8 {
        (table, size) = subframes == 4 ? (OpusTables.silkLagsNarrow20, 11) : (OpusTables.silkLagsNarrow10, 3)
      } else {
        (table, size) = subframes == 4 ? (OpusTables.silkLagsWide20, 34) : (OpusTables.silkLagsWide10, 12)
      }
      let minLag = 2 * sampleKHz, maxLag = 18 * sampleKHz
      let lag = minLag + info.lagIndex
      for k in 0..<subframes {
        p.pitch[k] = min(max(lag + Int(table[k * size + info.contourIndex]), minLag), maxLag)
      }
      let filters = [OpusTables.silkLtpFilters0, OpusTables.silkLtpFilters1, OpusTables.silkLtpFilters2][info.periodicity]
      for k in 0..<subframes {
        for i in 0..<5 { p.ltpQ14[k * 5 + i] = filters[info.ltpIndex[k] * 5 + i] << 7 }
      }
      p.ltpScaleQ14 = OpusTables.silkLtpScales[info.ltpScaleIndex]
    } else {
      info.periodicity = 0
    }
    return p
  }

  // MARK: Synthesis

  /// RFC 6716 4.2.7.9.1 and 4.2.7.9.2: excitation through long- and short-term synthesis.
  private func synthesize(_ p: inout SilkFrameParameters, into xq: UnsafeMutablePointer<Int16>) {
    let offset = OpusTables.silkQuantOffsets[(info.signalType >> 1) * 2 + info.quantOffsetType]
    let interpolated = info.lsfInterpolation < 4
    var seed = Int32(info.seed)
    pulses.withUnsafeBufferPointer { pp in
      for i in 0..<frameLength {
        seed = silkRandom(seed)
        var e = silkShiftLeft(Int32(pp[i]), 14)
        if e > 0 { e -= 80 << 4 } else if e < 0 { e += 80 << 4 }
        e += offset << 4
        if seed < 0 { e = 0 &- e }
        excitation[i] = e
        seed = seed &+ Int32(pp[i])
      }
    }
    let order = lpcOrder
    excitation.withUnsafeMutableBufferPointer { excBuffer in
    ltpState.withUnsafeMutableBufferPointer { sLtpBuffer in
    ltpStateQ15.withUnsafeMutableBufferPointer { sLtpQ15Buffer in
    residual.withUnsafeMutableBufferPointer { resBuffer in
    lpcWork.withUnsafeMutableBufferPointer { lpcBuffer in
    output.withUnsafeMutableBufferPointer { outBuffer in
      let exc = excBuffer.baseAddress!, sLtp = sLtpBuffer.baseAddress!, sLtpQ15 = sLtpQ15Buffer.baseAddress!
      let res = resBuffer.baseAddress!, sLpc = lpcBuffer.baseAddress!, outBuf = outBuffer.baseAddress!
      for i in 0..<16 { sLpc[i] = lpcState[i] }
      var ltpIndex = ltpMemory
      var lag = 0
      for k in 0..<subframes {
        let a = p.lpcQ12[k >> 1]
        var signalType = info.signalType
        let gainQ10 = p.gainsQ16[k] >> 6
        var invGainQ31 = silkInverse(p.gainsQ16[k], 47)
        let gainAdjust: Int32
        if p.gainsQ16[k] != prevGainQ16 {
          gainAdjust = silkDivide(prevGainQ16, p.gainsQ16[k], 16)
          for i in 0..<16 { sLpc[i] = silkMulWW(gainAdjust, sLpc[i]) }
        } else {
          gainAdjust = 1 << 16
        }
        prevGainQ16 = p.gainsQ16[k]
        if lossCount != 0 && prevSignalType == Self.voiced && info.signalType != Self.voiced && k < 2 {
          for i in 0..<5 { p.ltpQ14[k * 5 + i] = 0 }
          p.ltpQ14[k * 5 + 2] = 4096
          signalType = Self.voiced
          p.pitch[k] = lagPrev
        }
        let excAt = exc + k * subframeLength
        let source: UnsafeMutablePointer<Int32>
        if signalType == Self.voiced {
          lag = p.pitch[k]
          if k == 0 || (k == 2 && interpolated) {
            let start = ltpMemory - lag - order - 2
            if start > 0 {
              if k == 2 {
                for i in 0..<(2 * subframeLength) { outBuf[ltpMemory + i] = xq[i] }
              }
              SilkLpc.analysis(sLtp + start, outBuf + start + k * subframeLength, a,
                               length: ltpMemory - start, order: order)
            }
            if k == 0 { invGainQ31 = silkShiftLeft(silkMulWB(invGainQ31, p.ltpScaleQ14), 2) }
            for i in 0..<(lag + 2) where ltpIndex - i - 1 >= 0 && ltpMemory - i - 1 >= 0 {
              sLtpQ15[ltpIndex - i - 1] = silkMulWB(invGainQ31, Int32(sLtp[ltpMemory - i - 1]))
            }
          } else if gainAdjust != 1 << 16 {
            for i in 0..<(lag + 2) where ltpIndex - i - 1 >= 0 {
              sLtpQ15[ltpIndex - i - 1] = silkMulWW(gainAdjust, sLtpQ15[ltpIndex - i - 1])
            }
          }
          let b = (p.ltpQ14[k * 5], p.ltpQ14[k * 5 + 1], p.ltpQ14[k * 5 + 2], p.ltpQ14[k * 5 + 3], p.ltpQ14[k * 5 + 4])
          var at = ltpIndex - lag + 2
          for i in 0..<subframeLength {
            var prediction: Int32 = 2
            if at - 4 >= 0 {
              prediction = silkMlaWB(prediction, sLtpQ15[at], b.0)
              prediction = silkMlaWB(prediction, sLtpQ15[at - 1], b.1)
              prediction = silkMlaWB(prediction, sLtpQ15[at - 2], b.2)
              prediction = silkMlaWB(prediction, sLtpQ15[at - 3], b.3)
              prediction = silkMlaWB(prediction, sLtpQ15[at - 4], b.4)
            }
            at += 1
            res[i] = excAt[i] &+ silkShiftLeft(prediction, 1)
            sLtpQ15[ltpIndex] = silkShiftLeft(res[i], 1)
            ltpIndex += 1
          }
          source = res
        } else {
          source = excAt
        }
        let out = xq + k * subframeLength
        for i in 0..<subframeLength {
          var prediction = Int32(order >> 1)
          for j in 0..<order { prediction = silkMlaWB(prediction, sLpc[16 + i - 1 - j], a[j]) }
          sLpc[16 + i] = silkAddSat(source[i], silkShiftLeftSat(prediction, 4))
          out[i] = Int16(silkSat16(silkShiftRound(silkMulWW(sLpc[16 + i], gainQ10), 8)))
        }
        for i in 0..<16 { sLpc[i] = sLpc[subframeLength + i] }
      }
      for i in 0..<16 { lpcState[i] = sLpc[i] }
    }}}}}}
  }

  // MARK: Concealment

  private func updateConcealment(_ p: SilkFrameParameters) {
    prevSignalType = info.signalType
    var ltpGain: Int32 = 0
    if info.signalType == Self.voiced {
      var j = 0
      while j * subframeLength < p.pitch[subframes - 1] {
        if j == subframes { break }
        var gain: Int32 = 0
        for i in 0..<5 { gain += p.ltpQ14[(subframes - 1 - j) * 5 + i] }
        if gain > ltpGain {
          ltpGain = gain
          for i in 0..<5 { plcLtpQ14[i] = p.ltpQ14[(subframes - 1 - j) * 5 + i] }
          plcPitchQ8 = silkShiftLeft(Int32(p.pitch[subframes - 1 - j]), 8)
        }
        j += 1
      }
      plcLtpQ14 = [0, 0, ltpGain, 0, 0]
      if ltpGain < 11469 {
        let scale = silkDiv(silkShiftLeft(11469, 10), max(ltpGain, 1))
        for i in 0..<5 { plcLtpQ14[i] = Int32(Int16(truncatingIfNeeded: silkMulBB(plcLtpQ14[i], scale) >> 10)) }
      } else if ltpGain > 15565 {
        let scale = silkDiv(silkShiftLeft(15565, 14), max(ltpGain, 1))
        for i in 0..<5 { plcLtpQ14[i] = Int32(Int16(truncatingIfNeeded: silkMulBB(plcLtpQ14[i], scale) >> 14)) }
      }
    } else {
      plcPitchQ8 = silkShiftLeft(silkMulBB(Int32(sampleKHz), 18), 8)
      plcLtpQ14 = [0, 0, 0, 0, 0]
    }
    for i in 0..<lpcOrder { plcLpcQ12[i] = p.lpcQ12[1][i] }
    plcPrevLtpScaleQ14 = Int32(Int16(truncatingIfNeeded: p.ltpScaleQ14))
    plcPrevGainQ16 = [p.gainsQ16[subframes - 2], p.gainsQ16[subframes - 1]]
    plcSubframeLength = subframeLength
    plcSubframes = subframes
  }

  private func conceal(_ p: inout SilkFrameParameters, into frame: UnsafeMutablePointer<Int16>) {
    let prevGainQ10 = [plcPrevGainQ16[0] >> 6, plcPrevGainQ16[1] >> 6]
    if firstFrameAfterReset {
      for i in 0..<16 { plcLpcQ12[i] = 0 }
    }
    // The lowest-energy of the last two subframes' excitation seeds the noise.
    var scaled = [Int16](repeating: 0, count: 2 * subframeLength)
    for k in 0..<2 {
      for i in 0..<subframeLength {
        let e = excitation[i + (k + subframes - 2) * subframeLength]
        scaled[k * subframeLength + i] = Int16(silkSat16(silkMulWW(e, prevGainQ10[k]) >> 8))
      }
    }
    let (energy1, shift1) = scaled.withUnsafeBufferPointer { silkEnergy($0.baseAddress!, subframeLength) }
    let (energy2, shift2) = scaled.withUnsafeBufferPointer { silkEnergy($0.baseAddress! + subframeLength, subframeLength) }
    let randomStart: Int
    if energy1 >> Int32(shift2) < energy2 >> Int32(shift1) {
      randomStart = max(0, (plcSubframes - 1) * plcSubframeLength - 128)
    } else {
      randomStart = max(0, plcSubframes * plcSubframeLength - 128)
    }
    var b = plcLtpQ14
    var randomScale = plcRandomScaleQ14
    let harmonicGain: Int32 = [32440, 31130][min(1, lossCount)]
    var randomGain: Int32 = prevSignalType == Self.voiced ? [31130, 26214][min(1, lossCount)] : [32440, 29491][min(1, lossCount)]
    SilkLpc.expand(&plcLpcQ12, order: lpcOrder, chirp: 64881) // 0.99 in Q16
    let a = plcLpcQ12
    if lossCount == 0 {
      randomScale = 1 << 14
      if prevSignalType == Self.voiced {
        for i in 0..<5 { randomScale -= b[i] }
        randomScale = Int32(Int16(truncatingIfNeeded: randomScale))
        randomScale = max(3277, randomScale)
        randomScale = Int32(Int16(truncatingIfNeeded: silkMulBB(randomScale, plcPrevLtpScaleQ14) >> 14))
      } else {
        let invGain = SilkLpc.inverseGain(plcLpcQ12, order: lpcOrder)
        var down = min((1 << 30) >> 3, invGain)
        down = max((1 << 30) >> 8, down)
        down = silkShiftLeft(down, 3)
        randomGain = silkMulWB(down, randomGain) >> 14
      }
    }
    var seed = plcSeed
    var lag = Int(silkShiftRound(plcPitchQ8, 8))
    var ltpIndex = ltpMemory
    var sLtpQ14 = [Int32](repeating: 0, count: ltpMemory + frameLength)
    var whitened = [Int16](repeating: 0, count: ltpMemory)
    let start = ltpMemory - lag - lpcOrder - 2
    if start > 0 {
      whitened.withUnsafeMutableBufferPointer { w in
        output.withUnsafeBufferPointer { o in
          SilkLpc.analysis(w.baseAddress! + start, o.baseAddress! + start, a, length: ltpMemory - start, order: lpcOrder)
        }
      }
    }
    var invGainQ30 = silkInverse(plcPrevGainQ16[1], 46)
    invGainQ30 = min(invGainQ30, Int32.max >> 1)
    if start + lpcOrder < ltpMemory {
      for i in max(0, start + lpcOrder)..<ltpMemory { sLtpQ14[i] = silkMulWB(invGainQ30, Int32(whitened[i])) }
    }
    for _ in 0..<subframes {
      var at = ltpIndex - lag + 2
      for _ in 0..<subframeLength {
        var prediction: Int32 = 2
        if at - 4 >= 0 {
          prediction = silkMlaWB(prediction, sLtpQ14[at], b[0])
          prediction = silkMlaWB(prediction, sLtpQ14[at - 1], b[1])
          prediction = silkMlaWB(prediction, sLtpQ14[at - 2], b[2])
          prediction = silkMlaWB(prediction, sLtpQ14[at - 3], b[3])
          prediction = silkMlaWB(prediction, sLtpQ14[at - 4], b[4])
        }
        at += 1
        seed = silkRandom(seed)
        let index = Int((seed >> 25) & 127)
        sLtpQ14[ltpIndex] = silkShiftLeft(silkMlaWB(prediction, excitation[randomStart + index], randomScale), 2)
        ltpIndex += 1
      }
      for j in 0..<5 { b[j] = Int32(Int16(truncatingIfNeeded: silkMulBB(harmonicGain, b[j]) >> 15)) }
      randomScale = Int32(Int16(truncatingIfNeeded: silkMulBB(randomScale, randomGain) >> 15))
      plcPitchQ8 = silkMlaWB(plcPitchQ8, plcPitchQ8, 655)
      plcPitchQ8 = min(plcPitchQ8, silkShiftLeft(silkMulBB(18, Int32(sampleKHz)), 8))
      lag = Int(silkShiftRound(plcPitchQ8, 8))
    }
    let base = ltpMemory - 16
    for i in 0..<16 { sLtpQ14[base + i] = lpcState[i] }
    for i in 0..<frameLength {
      var prediction = Int32(lpcOrder >> 1)
      for j in 0..<lpcOrder { prediction = silkMlaWB(prediction, sLtpQ14[base + 16 + i - j - 1], a[j]) }
      sLtpQ14[base + 16 + i] = silkAddSat(sLtpQ14[base + 16 + i], silkShiftLeftSat(prediction, 4))
      frame[i] = Int16(silkSat16(silkShiftRound(silkMulWW(sLtpQ14[base + 16 + i], prevGainQ10[1]), 8)))
    }
    for i in 0..<16 { lpcState[i] = sLtpQ14[base + frameLength + i] }
    plcSeed = seed
    plcRandomScaleQ14 = randomScale
    plcLtpQ14 = b
    for i in 0..<4 { p.pitch[i] = lag }
  }

  private func comfortNoise(_ p: SilkFrameParameters, _ frame: UnsafeMutablePointer<Int16>, _ length: Int) {
    if sampleKHz != cngKHz {
      resetComfortNoise()
      cngKHz = sampleKHz
    }
    if lossCount == 0 && prevSignalType == Self.inactive {
      for i in 0..<lpcOrder {
        cngLsf[i] = Int32(Int16(truncatingIfNeeded: cngLsf[i] &+ silkMulWB(prevLsf[i] - cngLsf[i], 16348)))
      }
      var maxGain: Int32 = 0
      var loudest = 0
      for i in 0..<subframes where p.gainsQ16[i] > maxGain {
        maxGain = p.gainsQ16[i]
        loudest = i
      }
      var i = (subframes - 1) * subframeLength - 1
      while i >= 0 {
        cngExcitation[i + subframeLength] = cngExcitation[i]
        i -= 1
      }
      for i in 0..<subframeLength { cngExcitation[i] = excitation[loudest * subframeLength + i] }
      for i in 0..<subframes {
        cngGainQ16 = cngGainQ16 &+ silkMulWB(p.gainsQ16[i] &- cngGainQ16, 4634)
        if silkMulWW(cngGainQ16, 46396) > p.gainsQ16[i] { cngGainQ16 = p.gainsQ16[i] }
      }
    }
    if lossCount != 0 {
      var gainQ16 = silkMulWW(plcRandomScaleQ14, plcPrevGainQ16[1])
      if gainQ16 >= 1 << 21 || cngGainQ16 > 1 << 23 {
        gainQ16 = silkMulTT(gainQ16, gainQ16)
        gainQ16 = silkMulTT(cngGainQ16, cngGainQ16) &- silkShiftLeft(gainQ16, 5)
        gainQ16 = silkShiftLeft(silkSqrtApprox(gainQ16), 16)
      } else {
        gainQ16 = silkMulWW(gainQ16, gainQ16)
        gainQ16 = silkMulWW(cngGainQ16, cngGainQ16) &- silkShiftLeft(gainQ16, 5)
        gainQ16 = silkShiftLeft(silkSqrtApprox(gainQ16), 8)
      }
      let gainQ10 = gainQ16 >> 6
      var signal = [Int32](repeating: 0, count: length + 16)
      var mask = 255
      while mask > length { mask >>= 1 }
      var seed = cngSeed
      for i in 0..<length {
        seed = silkRandom(seed)
        signal[16 + i] = cngExcitation[Int((seed >> 24) & Int32(mask))]
      }
      cngSeed = seed
      let a = SilkLpc.fromLsf(Array(cngLsf[0..<lpcOrder]), order: lpcOrder)
      for i in 0..<16 { signal[i] = cngSynthesis[i] }
      for i in 0..<length {
        var prediction = Int32(lpcOrder >> 1)
        for j in 0..<lpcOrder { prediction = silkMlaWB(prediction, signal[16 + i - j - 1], a[j]) }
        signal[16 + i] = silkAddSat(signal[16 + i], silkShiftLeftSat(prediction, 4))
        let noise = silkSat16(silkShiftRound(silkMulWW(signal[16 + i], gainQ10), 8))
        frame[i] = Int16(silkSat16(Int32(frame[i]) + noise))
      }
      for i in 0..<16 { cngSynthesis[i] = signal[length + i] }
    } else {
      for i in 0..<lpcOrder { cngSynthesis[i] = 0 }
    }
  }

  private func glue(_ frame: UnsafeMutablePointer<Int16>, _ length: Int) {
    if lossCount != 0 {
      (plcConcealedEnergy, plcConcealedShift) = silkEnergy(frame, length)
      plcLastFrameLost = true
      return
    }
    if plcLastFrameLost {
      var (energy, shift) = silkEnergy(frame, length)
      if shift > plcConcealedShift {
        plcConcealedEnergy >>= Int32(shift - plcConcealedShift)
      } else if shift < plcConcealedShift {
        energy >>= Int32(plcConcealedShift - shift)
      }
      if energy > plcConcealedEnergy {
        let lz = silkClz(plcConcealedEnergy) - 1
        plcConcealedEnergy = silkShiftLeft(plcConcealedEnergy, lz)
        energy >>= Int32(max(24 - lz, 0))
        let fraction = silkDiv(plcConcealedEnergy, max(energy, 1))
        var gain = silkShiftLeft(silkSqrtApprox(fraction), 4)
        var slope = silkDiv((1 << 16) - gain, Int32(length))
        slope = silkShiftLeft(slope, 2)
        for i in 0..<length {
          frame[i] = Int16(truncatingIfNeeded: silkMulWB(gain, Int32(frame[i])))
          gain = gain &+ slope
          if gain > 1 << 16 { break }
        }
      }
    }
    plcLastFrameLost = false
  }

  // MARK: Frame

  /// Decodes (or conceals, when [lost]) one frame into [out] (frameLength samples); the length.
  func decodeFrame(_ rd: inout OpusRangeDecoder, into out: UnsafeMutablePointer<Int16>, lost: Bool, condCoding: Int) -> Int {
    let length = frameLength
    var p = SilkFrameParameters()
    if plcKHz != sampleKHz {
      resetConcealment()
      plcKHz = sampleKHz
    }
    if !lost {
      decodeIndices(&rd, frame: framesDecoded, redundant: false, condCoding: condCoding)
      decodePulses(&rd)
      p = decodeParameters(condCoding: condCoding)
      synthesize(&p, into: out)
      shiftOutput(out)
      updateConcealment(p)
      lossCount = 0
      prevSignalType = info.signalType
      firstFrameAfterReset = false
    } else {
      conceal(&p, into: out)
      lossCount += 1
      shiftOutput(out)
    }
    comfortNoise(p, out, length)
    glue(out, length)
    lagPrev = p.pitch[subframes - 1]
    return length
  }

  private func shiftOutput(_ frame: UnsafePointer<Int16>) {
    let keep = ltpMemory - frameLength
    for i in 0..<keep { output[i] = output[i + frameLength] }
    for i in 0..<frameLength { output[keep + i] = frame[i] }
  }

  /// Parses and drops a redundant frame (RFC 6716 4.2.4).
  func skipRedundant(_ rd: inout OpusRangeDecoder, frame: Int, condCoding: Int) {
    decodeIndices(&rd, frame: frame, redundant: true, condCoding: condCoding)
    decodePulses(&rd)
  }
}

/// The SILK decoder of one Opus stream: one or two channels (mid and side) plus the stereo state.
final class OpusSilkDecoder {
  private let channel = [SilkChannel(), SilkChannel()]
  private var predPrevQ13: [Int32] = [0, 0]
  private var mid: [Int16] = [0, 0]
  private var side: [Int16] = [0, 0]
  private var apiChannels = 0
  private var internalChannels = 0
  private var prevDecodeOnlyMiddle = false
  private var work = [[Int16]](repeating: [Int16](repeating: 0, count: 322), count: 2)
  private var upsampled = [Int16](repeating: 0, count: 960)

  func reset() {
    channel.forEach { $0.reset() }
    predPrevQ13 = [0, 0]
    mid = [0, 0]
    side = [0, 0]
    apiChannels = 0
    internalChannels = 0
    prevDecodeOnlyMiddle = false
  }

  private func decodeStereoPrediction(_ rd: inout OpusRangeDecoder) -> [Int32] {
    let n = rd.icdf(OpusTables.silkStereoJoint)
    var ix = [[n / 5 * 0, 0, n / 5], [0, 0, n - 5 * (n / 5)]]
    for k in 0..<2 {
      ix[k][0] = rd.icdf(OpusTables.silkUniform3)
      ix[k][1] = rd.icdf(OpusTables.silkUniform5)
    }
    var pred: [Int32] = [0, 0]
    for k in 0..<2 {
      ix[k][0] += 3 * ix[k][2]
      let low = OpusTables.silkStereoQuant[ix[k][0]]
      let step = silkMulWB(OpusTables.silkStereoQuant[ix[k][0] + 1] - low, 6554) // 0.5 / 5 in Q16
      pred[k] = silkMlaBB(low, step, Int32(2 * ix[k][1] + 1))
    }
    pred[0] -= pred[1]
    return pred
  }

  /// RFC 6716 4.2.8: mid/side to left/right on the frames in work[0] and work[1] (from index 1).
  private func unmix(_ pred: [Int32], kHz: Int, length: Int) {
    work[0][0] = mid[0]; work[0][1] = mid[1]
    work[1][0] = side[0]; work[1][1] = side[1]
    mid = [work[0][length], work[0][length + 1]]
    side = [work[1][length], work[1][length + 1]]
    var p0 = predPrevQ13[0], p1 = predPrevQ13[1]
    let interpolation = 8 * kHz
    let denominator = silkDiv(1 << 16, Int32(interpolation))
    let d0 = silkShiftRound(silkMulBB(pred[0] - predPrevQ13[0], denominator), 16)
    let d1 = silkShiftRound(silkMulBB(pred[1] - predPrevQ13[1], denominator), 16)
    for n in 0..<length {
      if n < interpolation {
        p0 = p0 &+ d0
        p1 = p1 &+ d1
      } else if n == interpolation {
        p0 = pred[0]
        p1 = pred[1]
      }
      let x0 = Int32(work[0][n]), x1 = Int32(work[0][n + 1]), x2 = Int32(work[0][n + 2])
      var sum = silkShiftLeft((x0 &+ x2) &+ silkShiftLeft(x1, 1), 9)
      sum = silkMlaWB(silkShiftLeft(Int32(work[1][n + 1]), 8), sum, p0)
      sum = silkMlaWB(sum, silkShiftLeft(x1, 11), p1)
      work[1][n + 1] = Int16(silkSat16(silkShiftRound(sum, 8)))
    }
    predPrevQ13 = [Int32(Int16(truncatingIfNeeded: pred[0])), Int32(Int16(truncatingIfNeeded: pred[1]))]
    for n in 0..<length {
      let m = Int32(work[0][n + 1]), s = Int32(work[1][n + 1])
      work[0][n + 1] = Int16(silkSat16(m + s))
      work[1][n + 1] = Int16(silkSat16(m - s))
    }
  }

  /// One SILK frame of an Opus frame (call it until the Opus frame's duration is covered).
  /// Writes 48 kHz samples interleaved over [outChannels] into [out]; returns the samples per channel.
  func decode(_ rd: inout OpusRangeDecoder, outChannels: Int, streamChannels: Int, internalRate: Int,
              payloadMs: Int, lost: Bool, firstFrame: Bool, into out: UnsafeMutablePointer<Int16>) -> Int {
    if firstFrame {
      for n in 0..<streamChannels { channel[n].framesDecoded = 0 }
    }
    if streamChannels > internalChannels { channel[1].reset() }
    let stereoToMono = streamChannels == 1 && internalChannels == 2 && internalRate == 1000 * channel[0].sampleKHz
    if channel[0].framesDecoded == 0 {
      for n in 0..<streamChannels {
        switch payloadMs {
        case 20: (channel[n].framesPerPacket, channel[n].subframes) = (1, 4)
        case 40: (channel[n].framesPerPacket, channel[n].subframes) = (2, 4)
        case 60: (channel[n].framesPerPacket, channel[n].subframes) = (3, 4)
        default: (channel[n].framesPerPacket, channel[n].subframes) = (1, 2)
        }
        channel[n].setRate((internalRate >> 10) + 1, apiRate: 48000)
      }
    }
    if outChannels == 2 && streamChannels == 2 && (apiChannels == 1 || internalChannels == 1) {
      predPrevQ13 = [0, 0]
      side = [0, 0]
      channel[1].resampler = channel[0].resampler
    }
    apiChannels = outChannels
    internalChannels = streamChannels

    if !lost && channel[0].framesDecoded == 0 {
      for n in 0..<streamChannels {
        for i in 0..<channel[n].framesPerPacket { channel[n].vad[i] = rd.bit(logp: 1) }
        channel[n].lbrrFlag = rd.bit(logp: 1)
      }
      for n in 0..<streamChannels {
        channel[n].lbrr = [false, false, false]
        guard channel[n].lbrrFlag else { continue }
        if channel[n].framesPerPacket == 1 {
          channel[n].lbrr[0] = true
        } else {
          let table = channel[n].framesPerPacket == 2 ? OpusTables.silkLbrrFlags2 : OpusTables.silkLbrrFlags3
          let symbol = rd.icdf(table) + 1
          for i in 0..<channel[n].framesPerPacket { channel[n].lbrr[i] = (symbol >> i) & 1 != 0 }
        }
      }
      for i in 0..<channel[0].framesPerPacket {
        for n in 0..<streamChannels where channel[n].lbrr[i] {
          if streamChannels == 2 && n == 0 {
            _ = decodeStereoPrediction(&rd)
            if !channel[1].lbrr[i] { _ = rd.icdf(OpusTables.silkStereoMidOnly) }
          }
          let cond = i > 0 && channel[n].lbrr[i - 1] ? SilkChannel.codeConditionally : SilkChannel.codeIndependently
          channel[n].skipRedundant(&rd, frame: i, condCoding: cond)
        }
      }
    }

    var pred: [Int32] = [0, 0]
    var decodeOnlyMiddle = false
    if streamChannels == 2 {
      if !lost {
        pred = decodeStereoPrediction(&rd)
        if !channel[1].vad[channel[0].framesDecoded] {
          decodeOnlyMiddle = rd.icdf(OpusTables.silkStereoMidOnly) != 0
        }
      } else {
        pred = predPrevQ13
      }
    }
    if streamChannels == 2 && !decodeOnlyMiddle && prevDecodeOnlyMiddle {
      let c = channel[1]
      for i in 0..<480 { c.output[i] = 0 }
      for i in 0..<16 { c.lpcState[i] = 0 }
      c.lagPrev = 100
      c.lastGainIndex = 10
      c.prevSignalType = SilkChannel.inactive
      c.firstFrameAfterReset = true
    }
    let hasSide = lost ? !prevDecodeOnlyMiddle : !decodeOnlyMiddle
    var decoded = 0
    for n in 0..<streamChannels {
      if n == 0 || hasSide {
        let frameIndex = channel[0].framesDecoded - n
        let cond: Int
        if frameIndex <= 0 {
          cond = SilkChannel.codeIndependently
        } else if n > 0 && prevDecodeOnlyMiddle {
          cond = SilkChannel.codeIndependentlyNoLtpScaling
        } else {
          cond = SilkChannel.codeConditionally
        }
        decoded = work[n].withUnsafeMutableBufferPointer {
          channel[n].decodeFrame(&rd, into: $0.baseAddress! + 2, lost: lost, condCoding: cond)
        }
      } else {
        for i in 0..<decoded { work[n][2 + i] = 0 }
      }
      channel[n].framesDecoded += 1
    }
    if outChannels == 2 && streamChannels == 2 {
      unmix(pred, kHz: channel[0].sampleKHz, length: decoded)
    } else {
      work[0][0] = mid[0]
      work[0][1] = mid[1]
      mid = [work[0][decoded], work[0][decoded + 1]]
    }
    let produced = decoded * 48 / channel[0].sampleKHz
    for n in 0..<min(outChannels, streamChannels) {
      upsampled.withUnsafeMutableBufferPointer { up in
        work[n].withUnsafeBufferPointer { channel[n].resampler.process(up.baseAddress!, $0.baseAddress! + 1, decoded) }
      }
      if outChannels == 2 {
        for i in 0..<produced { out[n + 2 * i] = upsampled[i] }
      } else {
        for i in 0..<produced { out[i] = upsampled[i] }
      }
    }
    if outChannels == 2 && streamChannels == 1 {
      if stereoToMono {
        upsampled.withUnsafeMutableBufferPointer { up in
          work[0].withUnsafeBufferPointer { channel[1].resampler.process(up.baseAddress!, $0.baseAddress! + 1, decoded) }
        }
        for i in 0..<produced { out[1 + 2 * i] = upsampled[i] }
      } else {
        for i in 0..<produced { out[1 + 2 * i] = out[2 * i] }
      }
    }
    if lost {
      for n in 0..<internalChannels { channel[n].lastGainIndex = 10 }
    } else {
      prevDecodeOnlyMiddle = decodeOnlyMiddle
    }
    return produced
  }
}
