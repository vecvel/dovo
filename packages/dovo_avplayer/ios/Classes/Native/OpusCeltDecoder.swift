// OWNER: NAT-09
//
// The CELT layer of Dovo's Opus decoder (RFC 6716 section 4.3): one frame of 2.5 to 20 ms at
// 48 kHz, mono or stereo, from the band energies and shapes (OpusCeltBands.swift) through the
// inverse MDCT, the pitch post-filter and de-emphasis. Includes the decoder's loss concealment
// (pitch-based extrapolation through an LPC model, or noise after long losses), which Opus also
// runs to smooth mode transitions without a redundant frame (section 4.5).

import Foundation

final class OpusCeltDecoder {
  private static let bufferSize = 2048
  private static let overlap = 120
  private static let lpcOrder = 24
  private static let preemphasis: Float = 0.85000610
  private static let maxPeriod = 1024
  private static let pitchLagMax = 720
  private static let pitchLagMin = 100

  let channels: Int
  /// Coded channels of the current frame (a stereo decoder may receive mono frames).
  var streamChannels: Int
  var startBand = 0
  var endBand = 21
  private let disableInversion: Bool

  private(set) var rng: UInt32 = 0
  private var lastPitch = 0
  private var lossDuration = 0
  private var skipPlc = true
  private var postPeriod = 0, postPeriodOld = 0
  private var postGain: Float = 0, postGainOld: Float = 0
  private var postTapset = 0, postTapsetOld = 0
  private var prefilterAndFold = false
  private var deemphasisMemory: [Float] = [0, 0]

  /// Per channel: DECODE_BUFFER_SIZE of history plus the overlap.
  private var memory: [UnsafeMutablePointer<Float>]
  private var lpc: [[Float]]
  private var oldBandE = [Float](repeating: 0, count: 42)
  private var oldLogE = [Float](repeating: -28, count: 42)
  private var oldLogE2 = [Float](repeating: -28, count: 42)
  private var backgroundLogE = [Float](repeating: 0, count: 42)

  private var x = [Float](repeating: 0, count: 2 * 960)
  private var freq = [Float](repeating: 0, count: 960)

  init(channels: Int) {
    self.channels = channels
    streamChannels = channels
    disableInversion = channels == 1
    memory = (0..<channels).map { _ in
      let p = UnsafeMutablePointer<Float>.allocate(capacity: Self.bufferSize + Self.overlap)
      p.initialize(repeating: 0, count: Self.bufferSize + Self.overlap)
      return p
    }
    lpc = [[Float]](repeating: [Float](repeating: 0, count: Self.lpcOrder), count: channels)
    reset()
  }

  deinit { memory.forEach { $0.deallocate() } }

  /// Clears everything a reset clears (the band layout and channel count stay).
  func reset() {
    rng = 0
    lastPitch = 0
    lossDuration = 0
    postPeriod = 0; postPeriodOld = 0; postGain = 0; postGainOld = 0; postTapset = 0; postTapsetOld = 0
    prefilterAndFold = false
    deemphasisMemory = [0, 0]
    for p in memory { p.update(repeating: 0, count: Self.bufferSize + Self.overlap) }
    for c in 0..<channels { lpc[c] = [Float](repeating: 0, count: Self.lpcOrder) }
    oldBandE = [Float](repeating: 0, count: 42)
    oldLogE = [Float](repeating: -28, count: 42)
    oldLogE2 = [Float](repeating: -28, count: 42)
    backgroundLogE = [Float](repeating: 0, count: 42)
    skipPlc = true
  }

  // MARK: Output

  private func deemphasis(_ n: Int, into pcm: UnsafeMutablePointer<Float>) {
    for c in 0..<channels {
      let x = memory[c] + Self.bufferSize - n
      var m = deemphasisMemory[c]
      for j in 0..<n {
        let tmp = x[j] + 1e-30 + m
        m = Self.preemphasis * tmp
        pcm[j * channels + c] = tmp * (1 / 32768.0)
      }
      deemphasisMemory[c] = m
    }
  }

  private func denormalise(_ x: UnsafePointer<Float>, _ freq: UnsafeMutablePointer<Float>, _ logE: UnsafePointer<Float>,
                           start startIn: Int, end endIn: Int, m: Int, silence: Bool) {
    let e = CeltMode.eBands
    let n = m * 120
    var start = startIn, end = endIn
    var bound = m * e[end]
    if silence {
      bound = 0
      start = 0
      end = 0
    }
    for i in 0..<(m * e[start]) { freq[i] = 0 }
    for i in start..<end {
      let lg = logE[i] + CeltMode.means[i]
      let g = celtExp2(min(32, lg))
      for j in (m * e[i])..<(m * e[i + 1]) { freq[j] = x[j] * g }
    }
    for i in bound..<n { freq[i] = 0 }
  }

  /// The inverse MDCT of the decoded shapes into each channel's history (RFC 6716 4.3.7).
  private func synthesis(_ x: UnsafePointer<Float>, start: Int, effEnd: Int, c: Int, transient: Bool, lm: Int, silence: Bool) {
    let n = 120 << lm
    let m = 1 << lm
    let blocks = transient ? m : 1
    let nb = transient ? 120 : n
    let shift = transient ? 3 : 3 - lm
    let outAt = Self.bufferSize - n
    oldBandE.withUnsafeBufferPointer { energies in
      freq.withUnsafeMutableBufferPointer { freqBuffer in
        let f = freqBuffer.baseAddress!
        if channels == 2 && c == 1 {
          denormalise(x, f, energies.baseAddress!, start: start, end: effEnd, m: m, silence: silence)
          for ch in 0..<2 {
            for b in 0..<blocks { CeltTransform.inverseMdct(f + b, memory[ch] + outAt + nb * b, shift: shift, stride: blocks) }
          }
        } else if channels == 1 && c == 2 {
          var second = [Float](repeating: 0, count: n)
          denormalise(x, f, energies.baseAddress!, start: start, end: effEnd, m: m, silence: silence)
          second.withUnsafeMutableBufferPointer {
            denormalise(x + n, $0.baseAddress!, energies.baseAddress! + 21, start: start, end: effEnd, m: m, silence: silence)
          }
          for i in 0..<n { f[i] = 0.5 * f[i] + 0.5 * second[i] }
          for b in 0..<blocks { CeltTransform.inverseMdct(f + b, memory[0] + outAt + nb * b, shift: shift, stride: blocks) }
        } else {
          for ch in 0..<channels {
            denormalise(x + ch * n, f, energies.baseAddress! + ch * 21, start: start, end: effEnd, m: m, silence: silence)
            for b in 0..<blocks { CeltTransform.inverseMdct(f + b, memory[ch] + outAt + nb * b, shift: shift, stride: blocks) }
          }
        }
      }
    }
  }

  // MARK: Concealment

  private func prefilterFold(_ n: Int) {
    var etmp = [Float](repeating: 0, count: Self.overlap)
    let window = OpusTables.celtWindow
    for c in 0..<channels {
      let at = memory[c] + Self.bufferSize - n
      etmp.withUnsafeMutableBufferPointer {
        CeltTransform.combFilter($0.baseAddress!, at, postPeriodOld, postPeriod, Self.overlap,
                                 -postGainOld, -postGain, postTapsetOld, postTapset, overlap: 0)
      }
      for i in 0..<(Self.overlap / 2) {
        at[i] = window[i] * etmp[Self.overlap - 1 - i] + window[Self.overlap - i - 1] * etmp[i]
      }
    }
  }

  private static func autocorrelation(_ x: [Float], lag: Int, n: Int, window: [Float]?, overlap: Int) -> [Float] {
    var xx = x
    if let window {
      for i in 0..<overlap {
        xx[i] = x[i] * window[i]
        xx[n - i - 1] = x[n - i - 1] * window[i]
      }
    }
    var ac = [Float](repeating: 0, count: lag + 1)
    let fast = n - lag
    for k in 0...lag {
      var sum: Float = 0
      for i in 0..<fast { sum += xx[i] * xx[i + k] }
      var d: Float = 0
      var i = k + fast
      while i < n {
        d += xx[i] * xx[i - k]
        i += 1
      }
      ac[k] = sum + d
    }
    return ac
  }

  private static func levinson(_ ac: [Float], order p: Int) -> [Float] {
    var lpc = [Float](repeating: 0, count: p)
    var error = ac[0]
    guard ac[0] > 1e-10 else { return lpc }
    for i in 0..<p {
      var rr: Float = 0
      for j in 0..<i { rr += lpc[j] * ac[i - j] }
      rr += ac[i + 1]
      let r = -(rr / error)
      lpc[i] = r
      for j in 0..<((i + 1) >> 1) {
        let t1 = lpc[j], t2 = lpc[i - 1 - j]
        lpc[j] = t1 + r * t2
        lpc[i - 1 - j] = t2 + r * t1
      }
      error = error - r * r * error
      if error <= 0.001 * ac[0] { break }
    }
    return lpc
  }

  private static func findBestPitch(_ xcorr: [Float], _ y: [Float], _ len: Int, _ maxPitch: Int) -> (Int, Int) {
    var syy: Float = 1
    var bestNum: [Float] = [-1, -1], bestDen: [Float] = [0, 0]
    var best = (0, 1)
    for j in 0..<len { syy += y[j] * y[j] }
    for i in 0..<maxPitch {
      if xcorr[i] > 0 {
        var x16 = xcorr[i]
        x16 *= 1e-12
        let num = x16 * x16
        if num * bestDen[1] > bestNum[1] * syy {
          if num * bestDen[0] > bestNum[0] * syy {
            bestNum[1] = bestNum[0]
            bestDen[1] = bestDen[0]
            best.1 = best.0
            bestNum[0] = num
            bestDen[0] = syy
            best.0 = i
          } else {
            bestNum[1] = num
            bestDen[1] = syy
            best.1 = i
          }
        }
      }
      syy += y[i + len] * y[i + len] - y[i] * y[i]
      syy = max(1, syy)
    }
    return best
  }

  /// The pitch period of the last decoded audio (2× decimated search, then refined).
  private func plcPitch() -> Int {
    let len = Self.bufferSize
    var lp = [Float](repeating: 0, count: len >> 1)
    let x0 = memory[0]
    for i in 1..<(len >> 1) { lp[i] = 0.25 * x0[2 * i - 1] + 0.25 * x0[2 * i + 1] + 0.5 * x0[2 * i] }
    lp[0] = 0.25 * x0[1] + 0.5 * x0[0]
    if channels == 2 {
      let x1 = memory[1]
      for i in 1..<(len >> 1) { lp[i] += 0.25 * x1[2 * i - 1] + 0.25 * x1[2 * i + 1] + 0.5 * x1[2 * i] }
      lp[0] += 0.25 * x1[1] + 0.5 * x1[0]
    }
    var ac = Self.autocorrelation(lp, lag: 4, n: len >> 1, window: nil, overlap: 0)
    ac[0] *= 1.0001
    for i in 1...4 {
      let f = 0.008 * Float(i)
      ac[i] -= ac[i] * f * f
    }
    var a = Self.levinson(ac, order: 4)
    var tmp: Float = 1
    for i in 0..<4 {
      tmp = 0.9 * tmp
      a[i] = a[i] * tmp
    }
    let c1: Float = 0.8
    let lpc2: [Float] = [a[0] + 0.8, a[1] + c1 * a[0], a[2] + c1 * a[1], a[3] + c1 * a[2], c1 * a[3]]
    var mem: [Float] = [0, 0, 0, 0, 0]
    for i in 0..<(len >> 1) {
      var sum = lp[i]
      sum += lpc2[0] * mem[0]
      sum += lpc2[1] * mem[1]
      sum += lpc2[2] * mem[2]
      sum += lpc2[3] * mem[3]
      sum += lpc2[4] * mem[4]
      mem[4] = mem[3]; mem[3] = mem[2]; mem[2] = mem[1]; mem[1] = mem[0]
      mem[0] = lp[i]
      lp[i] = sum
    }
    // pitch_search over x = lp[360…], y = lp, len 1328, max_pitch 620.
    let xOffset = Self.pitchLagMax >> 1
    let searchLen = Self.bufferSize - Self.pitchLagMax
    let maxPitch = Self.pitchLagMax - Self.pitchLagMin
    let lag = searchLen + maxPitch
    var x4 = [Float](repeating: 0, count: searchLen >> 2), y4 = [Float](repeating: 0, count: lag >> 2)
    for j in 0..<(searchLen >> 2) { x4[j] = lp[xOffset + 2 * j] }
    for j in 0..<(lag >> 2) { y4[j] = lp[2 * j] }
    var xcorr = [Float](repeating: 0, count: maxPitch >> 1)
    for i in 0..<(maxPitch >> 2) {
      var sum: Float = 0
      for j in 0..<(searchLen >> 2) { sum += x4[j] * y4[i + j] }
      xcorr[i] = sum
    }
    var best = Self.findBestPitch(xcorr, y4, searchLen >> 2, maxPitch >> 2)
    for i in 0..<(maxPitch >> 1) {
      xcorr[i] = 0
      if abs(i - 2 * best.0) > 2 && abs(i - 2 * best.1) > 2 { continue }
      var sum: Float = 0
      for j in 0..<(searchLen >> 1) { sum += lp[xOffset + j] * lp[i + j] }
      xcorr[i] = max(-1, sum)
    }
    best = Self.findBestPitch(xcorr, lp, searchLen >> 1, maxPitch >> 1)
    var offset = 0
    if best.0 > 0 && best.0 < (maxPitch >> 1) - 1 {
      let a = xcorr[best.0 - 1], b = xcorr[best.0], c = xcorr[best.0 + 1]
      if c - a > 0.7 * (b - a) {
        offset = 1
      } else if a - c > 0.7 * (b - c) {
        offset = -1
      }
    }
    return Self.pitchLagMax - (2 * best.0 - offset)
  }

  private func decodeLost(_ n: Int, lm: Int) {
    let c = channels
    let e = CeltMode.eBands
    let overlap = Self.overlap
    let noiseBased = lossDuration >= 40 || startBand != 0 || skipPlc
    if noiseBased {
      let end = endBand
      let effEnd = max(startBand, min(end, 21))
      for ch in 0..<c { memory[ch].update(from: memory[ch] + n, count: Self.bufferSize - n + overlap) }
      if prefilterAndFold { prefilterFold(n) }
      let decay: Float = lossDuration == 0 ? 1.5 : 0.5
      for ch in 0..<c {
        for i in startBand..<end { oldBandE[ch * 21 + i] = max(backgroundLogE[ch * 21 + i], oldBandE[ch * 21 + i] - decay) }
      }
      var seed = rng
      x.withUnsafeMutableBufferPointer { xb in
        let xp = xb.baseAddress!
        for ch in 0..<c {
          for i in startBand..<effEnd {
            let offset = n * ch + (e[i] << lm)
            let width = (e[i + 1] - e[i]) << lm
            for j in 0..<width {
              seed = celtRandom(seed)
              xp[offset + j] = Float(Int32(bitPattern: seed) >> 20)
            }
            CeltBandDecoder.renormalise(xp + offset, width, 1)
          }
        }
        rng = seed
        synthesis(xp, start: startBand, effEnd: effEnd, c: c, transient: false, lm: lm, silence: false)
      }
      prefilterAndFold = false
      skipPlc = true
    } else {
      var fade: Float = 1
      let pitch: Int
      if lossDuration == 0 {
        pitch = plcPitch()
        lastPitch = pitch
      } else {
        pitch = lastPitch
        fade = 0.8
      }
      let excLength = min(2 * pitch, Self.maxPeriod)
      let window = OpusTables.celtWindow
      for ch in 0..<c {
        let buf = memory[ch]
        var exc = [Float](repeating: 0, count: Self.maxPeriod + Self.lpcOrder)
        for i in 0..<(Self.maxPeriod + Self.lpcOrder) {
          exc[i] = buf[Self.bufferSize - Self.maxPeriod - Self.lpcOrder + i]
        }
        if lossDuration == 0 {
          var ac = Self.autocorrelation(Array(exc[Self.lpcOrder...]), lag: Self.lpcOrder, n: Self.maxPeriod,
                                        window: window, overlap: overlap)
          ac[0] *= 1.0001
          for i in 1...Self.lpcOrder { ac[i] -= ac[i] * (0.008 * 0.008) * Float(i) * Float(i) }
          lpc[ch] = Self.levinson(ac, order: Self.lpcOrder)
        }
        let a = lpc[ch]
        // The excitation of the last exc_length samples (FIR through the LPC model).
        var firOut = [Float](repeating: 0, count: excLength)
        let base = Self.lpcOrder + Self.maxPeriod - excLength
        for i in 0..<excLength {
          var sum = exc[base + i]
          for j in 0..<Self.lpcOrder { sum += a[Self.lpcOrder - 1 - j] * exc[base + i + j - Self.lpcOrder] }
          firOut[i] = sum
        }
        for i in 0..<excLength { exc[base + i] = firOut[i] }
        var e1: Float = 1, e2: Float = 1
        let decayLength = excLength >> 1
        for i in 0..<decayLength {
          let v1 = exc[Self.lpcOrder + Self.maxPeriod - decayLength + i]
          e1 += v1 * v1
          let v2 = exc[Self.lpcOrder + Self.maxPeriod - 2 * decayLength + i]
          e2 += v2 * v2
        }
        e1 = min(e1, e2)
        let decay = Float(sqrt(Double(e1 / e2)))
        buf.update(from: buf + n, count: Self.bufferSize - n)
        let extrapolationOffset = Self.maxPeriod - pitch
        let extrapolationLength = n + overlap
        var attenuation = fade * decay
        var s1: Float = 0
        var j = 0
        for i in 0..<extrapolationLength {
          if j >= pitch {
            j -= pitch
            attenuation = attenuation * decay
          }
          buf[Self.bufferSize - n + i] = attenuation * exc[Self.lpcOrder + extrapolationOffset + j]
          let tmp = buf[Self.bufferSize - Self.maxPeriod - n + extrapolationOffset + j]
          s1 += tmp * tmp
          j += 1
        }
        var lpcMemory = [Float](repeating: 0, count: Self.lpcOrder)
        for i in 0..<Self.lpcOrder { lpcMemory[i] = buf[Self.bufferSize - n - 1 - i] }
        Self.iir(buf + Self.bufferSize - n, a, extrapolationLength, &lpcMemory)
        var s2: Float = 0
        for i in 0..<extrapolationLength {
          let tmp = buf[Self.bufferSize - n + i]
          s2 += tmp * tmp
        }
        if !(s1 > 0.2 * s2) {
          for i in 0..<extrapolationLength { buf[Self.bufferSize - n + i] = 0 }
        } else if s1 < s2 {
          let ratio = Float(sqrt(Double((s1 + 1) / (s2 + 1))))
          for i in 0..<overlap {
            let g = 1 - window[i] * (1 - ratio)
            buf[Self.bufferSize - n + i] = g * buf[Self.bufferSize - n + i]
          }
          for i in overlap..<extrapolationLength { buf[Self.bufferSize - n + i] = ratio * buf[Self.bufferSize - n + i] }
        }
      }
      prefilterAndFold = true
    }
    lossDuration = min(10000, lossDuration + (1 << lm))
  }

  /// In-place all-pole synthesis through [a] with memory [mem] (most recent output first).
  private static func iir(_ x: UnsafeMutablePointer<Float>, _ a: [Float], _ n: Int, _ mem: inout [Float]) {
    let order = a.count
    var y = [Float](repeating: 0, count: n + order)
    for i in 0..<order { y[i] = -mem[order - i - 1] }
    for i in 0..<n {
      var sum = x[i]
      for j in 0..<order { sum += a[order - 1 - j] * y[i + j] }
      y[i + order] = -sum
      x[i] = sum
    }
    for i in 0..<order { mem[i] = x[n - i - 1] }
  }

  // MARK: Frame

  private static let tapsetIcdf: [UInt8] = [2, 1, 0]
  private static let spreadIcdf: [UInt8] = [25, 23, 2, 0]
  private static let trimIcdf: [UInt8] = [126, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0]

  private func decodeTf(_ rd: inout OpusRangeDecoder, start: Int, end: Int, transient: Bool, lm: Int) -> [Int] {
    var tf = [Int](repeating: 0, count: 21)
    var budget = rd.storage * 8
    var tell = rd.tell
    var logp = transient ? 2 : 4
    let selectReserve = lm > 0 && tell + logp + 1 <= budget
    if selectReserve { budget -= 1 }
    var changed = 0, current = 0
    for i in start..<end {
      if tell + logp <= budget {
        current ^= rd.bit(logp: logp) ? 1 : 0
        tell = rd.tell
        changed |= current
      }
      tf[i] = current
      logp = transient ? 4 : 5
    }
    var select = 0
    let table = OpusTables.celtTfSelect
    let t = transient ? 4 : 0
    if selectReserve && table[lm * 8 + t + changed] != table[lm * 8 + t + 2 + changed] {
      select = rd.bit(logp: 1) ? 1 : 0
    }
    for i in start..<end { tf[i] = Int(table[lm * 8 + t + 2 * select + tf[i]]) }
    return tf
  }

  /// Decodes (or, with no data, conceals) one frame of [frameSize] samples at 48 kHz into [pcm]
  /// (interleaved over the decoder's channels). [rd] continues a hybrid frame's range decoder;
  /// nil decodes [data] on its own. Returns false for a damaged frame.
  @discardableResult
  func decode(_ data: UnsafePointer<UInt8>?, count len: Int, frameSize: Int, rd external: inout OpusRangeDecoder?,
              into pcm: UnsafeMutablePointer<Float>) -> Bool {
    var lm = 0
    while lm <= 3 && 120 << lm != frameSize { lm += 1 }
    guard lm <= 3, len >= 0, len <= 1275 else { return false }
    let m = 1 << lm
    let n = m * 120
    let e = CeltMode.eBands
    let start = startBand, end = endBand
    let effEnd = min(end, 21)
    guard let data, len > 1 else {
      decodeLost(n, lm: lm)
      deemphasis(n, into: pcm)
      return true
    }
    if lossDuration == 0 { skipPlc = false }
    var rd = external ?? OpusRangeDecoder(data, count: len)
    let c = streamChannels
    if c == 1 {
      for i in 0..<21 { oldBandE[i] = max(oldBandE[i], oldBandE[21 + i]) }
    }
    var totalBits = len * 8
    var tell = rd.tell
    var silence = false
    if tell >= totalBits {
      silence = true
    } else if tell == 1 {
      silence = rd.bit(logp: 15)
    }
    if silence {
      tell = len * 8
      rd.skipToEnd(bits: tell)
    }
    var postfilterGain: Float = 0
    var postfilterPitch = 0
    var postfilterTapset = 0
    if start == 0 && tell + 16 <= totalBits {
      if rd.bit(logp: 1) {
        let octave = Int(rd.uniform(6))
        postfilterPitch = (16 << octave) + Int(rd.rawBits(4 + octave)) - 1
        let qg = Int(rd.rawBits(3))
        if rd.tell + 2 <= totalBits { postfilterTapset = rd.icdf(Self.tapsetIcdf, bits: 2) }
        postfilterGain = 0.09375 * Float(qg + 1)
      }
      tell = rd.tell
    }
    var transient = false
    if lm > 0 && tell + 3 <= totalBits {
      transient = rd.bit(logp: 3)
      tell = rd.tell
    }
    let intra = tell + 3 <= totalBits ? rd.bit(logp: 3) : false
    if !intra && lossDuration != 0 {
      let missing = min(10, lossDuration >> lm)
      let safety: Float = lm == 0 ? 1.5 : (lm == 1 ? 0.5 : 0)
      for ch in 0..<2 {
        for i in start..<end {
          let at = ch * 21 + i
          if oldBandE[at] < max(oldLogE[at], oldLogE2[at]) {
            var e0 = oldBandE[at]
            let e1 = oldLogE[at], e2 = oldLogE2[at]
            let slope = max(e1 - e0, 0.5 * (e2 - e0))
            e0 -= max(0, Float(1 + missing) * slope)
            oldBandE[at] = max(-20, e0)
          } else {
            oldBandE[at] = min(min(oldBandE[at], oldLogE[at]), oldLogE2[at])
          }
          oldBandE[at] -= safety
        }
      }
    }
    oldBandE.withUnsafeMutableBufferPointer {
      CeltEnergy.coarse(&rd, $0.baseAddress!, start: start, end: end, intra: intra, channels: c, lm: lm)
    }
    let tf = decodeTf(&rd, start: start, end: end, transient: transient, lm: lm)
    tell = rd.tell
    var spread = 2
    if tell + 4 <= totalBits { spread = rd.icdf(Self.spreadIcdf, bits: 5) }
    let cap = CeltAllocation.caps(lm: lm, channels: c)
    var offsets = [Int](repeating: 0, count: 21)
    var dynallocLogp = 6
    totalBits <<= 3
    tell = rd.tellFraction
    for i in start..<end {
      let width = c * (e[i + 1] - e[i]) << lm
      let quanta = min(width << 3, max(6 << 3, width))
      var loopLogp = dynallocLogp
      var boost = 0
      while tell + (loopLogp << 3) < totalBits && boost < cap[i] {
        let flag = rd.bit(logp: loopLogp)
        tell = rd.tellFraction
        if !flag { break }
        boost += quanta
        totalBits -= quanta
        loopLogp = 1
      }
      offsets[i] = boost
      if boost > 0 { dynallocLogp = max(2, dynallocLogp - 1) }
    }
    let trim = tell + (6 << 3) <= totalBits ? rd.icdf(Self.trimIcdf, bits: 7) : 5
    var bits = (len * 8) << 3 - rd.tellFraction - 1
    let antiCollapseReserve = transient && lm >= 2 && bits >= (lm + 2) << 3 ? 1 << 3 : 0
    bits -= antiCollapseReserve
    let alloc = CeltAllocation(&rd, start: start, end: end, offsets: offsets, cap: cap, trim: trim, total: bits,
                               channels: c, lm: lm)
    oldBandE.withUnsafeMutableBufferPointer {
      CeltEnergy.fine(&rd, $0.baseAddress!, start: start, end: end, fineQuant: alloc.fineQuant, channels: c)
    }
    for ch in 0..<channels { memory[ch].update(from: memory[ch] + n, count: Self.bufferSize - n + Self.overlap) }
    var collapse = [UInt8](repeating: 0, count: c * 21)
    var bands = CeltBandDecoder(rd, seed: rng, lm: lm, spread: spread, disableInversion: disableInversion)
    x.withUnsafeMutableBufferPointer { xb in
      collapse.withUnsafeMutableBufferPointer { cb in
        bands.decodeAll(xb.baseAddress!, channels: c, frameSize: n, start: start, end: end, collapse: cb.baseAddress!,
                        alloc: alloc, shortBlocks: transient, tf: tf, totalBits: len * (8 << 3) - antiCollapseReserve,
                        dualStereoIn: alloc.dualStereo)
      }
    }
    rd = bands.rd
    rng = bands.seed
    var antiCollapseOn = false
    if antiCollapseReserve > 0 { antiCollapseOn = rd.rawBits(1) != 0 }
    oldBandE.withUnsafeMutableBufferPointer {
      CeltEnergy.finalise(&rd, $0.baseAddress!, start: start, end: end, fineQuant: alloc.fineQuant,
                          priority: alloc.finePriority, bitsLeft: len * 8 - rd.tell, channels: c)
    }
    if antiCollapseOn {
      x.withUnsafeMutableBufferPointer { xb in
        CeltAntiCollapse.apply(xb.baseAddress!, collapse: collapse, lm: lm, channels: c, size: n, start: start, end: end,
                               logE: oldBandE, prev1: oldLogE, prev2: oldLogE2, pulses: alloc.pulses, seed: rng)
      }
    }
    if silence {
      for i in 0..<(c * 21) { oldBandE[i] = -28 }
    }
    if prefilterAndFold { prefilterFold(n) }
    x.withUnsafeBufferPointer {
      synthesis($0.baseAddress!, start: start, effEnd: effEnd, c: c, transient: transient, lm: lm, silence: silence)
    }
    for ch in 0..<channels {
      postPeriod = max(postPeriod, 15)
      postPeriodOld = max(postPeriodOld, 15)
      let out = memory[ch] + Self.bufferSize - n
      CeltTransform.combFilter(out, out, postPeriodOld, postPeriod, 120, postGainOld, postGain, postTapsetOld, postTapset,
                               overlap: Self.overlap)
      if lm != 0 {
        CeltTransform.combFilter(out + 120, out + 120, postPeriod, postfilterPitch, n - 120, postGain, postfilterGain,
                                 postTapset, postfilterTapset, overlap: Self.overlap)
      }
    }
    postPeriodOld = postPeriod
    postGainOld = postGain
    postTapsetOld = postTapset
    postPeriod = postfilterPitch
    postGain = postfilterGain
    postTapset = postfilterTapset
    if lm != 0 {
      postPeriodOld = postPeriod
      postGainOld = postGain
      postTapsetOld = postTapset
    }
    if c == 1 {
      for i in 0..<21 { oldBandE[21 + i] = oldBandE[i] }
    }
    if !transient {
      oldLogE2 = oldLogE
      oldLogE = oldBandE
    } else {
      for i in 0..<42 { oldLogE[i] = min(oldLogE[i], oldBandE[i]) }
    }
    let increase = Float(min(160, lossDuration + m)) * 0.001
    for i in 0..<42 { backgroundLogE[i] = min(backgroundLogE[i] + increase, oldBandE[i]) }
    for ch in 0..<2 {
      for i in 0..<start {
        oldBandE[ch * 21 + i] = 0
        oldLogE[ch * 21 + i] = -28
        oldLogE2[ch * 21 + i] = -28
      }
      for i in end..<21 {
        oldBandE[ch * 21 + i] = 0
        oldLogE[ch * 21 + i] = -28
        oldLogE2[ch * 21 + i] = -28
      }
    }
    rng = rd.range
    deemphasis(n, into: pcm)
    lossDuration = 0
    prefilterAndFold = false
    if external != nil { external = rd }
    return rd.tell <= 8 * len
  }
}
