// OWNER: NAT-04
//
// Dovo's own ATRAC3 decoder as RealMedia carries it (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia):
// 1024 samples per channel and frame, scrambled with a fixed key.
//
// - Each channel's sound unit splits the band into four quadrature-mirror bands of 256 lines.
//   A unit holds per band gain-control points, tonal components (a few strong lines coded apart,
//   up to 64), and the spectrum in 32 subbands, each with a quantiser selector and a scale factor,
//   coded with constant-length or variable-length codes.
// - Every band runs an inverse MDCT (odd bands mirrored), a window, gain compensation with
//   interpolated levels, and overlap with the last frame; three QMF synthesis stages join the
//   bands.
// - Joint stereo: the second unit is stored byte-reversed after the first; per band a matrix
//   selector (interpolated over the band's first eight lines when it changes) rebuilds left and
//   right, and channel weights (two frames late) scale the upper bands.

import CoreMedia
import Foundation

final class Atrac3Decoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  var preRollNs: Int64 { Int64(2048) * 1_000_000_000 / Int64(max(1, sampleRate)) }

  private static let key: [UInt8] = [0x53, 0x7F, 0x61, 0x03]
  private let frameBytes: Int
  private let joint: Bool
  private let mdct: NativeMdct
  private static let window: [Float] = {
    var w = [Float](repeating: 0, count: 512)
    var j = 255
    for i in 0..<128 {
      let wi = Float(sin(((Double(i) + 0.5) / 256 - 0.5) * Double.pi) + 1)
      let wj = Float(sin(((Double(j) + 0.5) / 256 - 0.5) * Double.pi) + 1)
      let norm = 0.5 * (wi * wi + wj * wj)
      w[i] = wi / norm
      w[511 - i] = wi / norm
      w[j] = wj / norm
      w[511 - j] = wj / norm
      j -= 1
    }
    return w
  }()
  private static let qmfWindow: [Float] = {
    var w = [Float](repeating: 0, count: 48)
    for i in 0..<24 {
      let s = Atrac3Tables.filterHalf[i] * 2
      w[i] = s
      w[47 - i] = s
    }
    return w
  }()
  private static let scaleFactors: [Float] = (0..<64).map { Float(pow(2.0, Double($0 - 15) / 3.0)) }
  private static let gainLevels: [Float] = (0..<16).map { powf(2, Float(4 - $0)) }
  private static let gainSteps: [Float] = (-15..<16).map { powf(2, -1.0 / 8 * Float($0)) }
  private static let codes: [CookCode] = (0..<7).map {
    CookCode(lengths: Atrac3Tables.spectralLengths[$0], symbols: Atrac3Tables.spectralValues[$0].map(Int.init))
  }

  private struct Gain {
    var points = 0
    var levels = [Int](repeating: 0, count: 8)
    var locations = [Int](repeating: 0, count: 8)
  }

  private struct Tonal {
    var position = 0
    var values: [Float] = []
  }

  private final class Unit {
    var previous = [Float](repeating: 0, count: 1024)
    /// The gain points of the last frame and of this one, per band.
    var gains = [[Gain]](repeating: [Gain](repeating: Gain(), count: 4), count: 2)
    var gainSwitch = 0
    var spectrum = [Float](repeating: 0, count: 1024)
    var delays = [[Float]](repeating: [Float](repeating: 0, count: 46), count: 3)
  }

  private var units: [Unit]
  /// Joint stereo state per channel pair: matrix selectors (previous, current, next) and the
  /// weighting history.
  private var matrixPrevious: [[Int]], matrixNow: [[Int]], matrixNext: [[Int]]
  private var weighting: [[Int]]
  private var output: [[Float]]

  init?(header: RealAudioHeader) {
    let config = [UInt8](header.config)
    let count = header.channels
    guard count >= 1, count <= 8, header.sampleRate > 0, header.subPacketSize > 0, header.subPacketSize <= 4096,
          config.count >= 10 else { return nil }
    func be(_ at: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 << 8 | Int(config[at + $1]) } }
    let version = be(0, 4), samples = be(4, 2), delay = be(6, 2), mode = be(8, 2)
    guard version == 4, samples == 1024 * count, delay == 0x88E, mode == 0x12 || mode == 2 else { return nil }
    joint = mode == 0x12
    if joint, count % 2 != 0 { return nil }
    frameBytes = header.subPacketSize
    channels = count
    sampleRate = Double(header.sampleRate)
    guard let mdct = NativeMdct(size: 512) else { return nil }
    self.mdct = mdct
    units = (0..<count).map { _ in Unit() }
    let pairs = max(1, count / 2)
    matrixPrevious = [[Int]](repeating: [3, 3, 3, 3], count: pairs)
    matrixNow = matrixPrevious
    matrixNext = matrixPrevious
    weighting = [[Int]](repeating: [0, 7, 0, 7, 0, 7], count: pairs)
    output = [[Float]](repeating: [Float](repeating: 0, count: 1024), count: count)
    let speakers: [NativeSpeaker] = count == 1 ? [.center]
      : Array([NativeSpeaker.left, .right, .center, .lfe, .leftSurround, .rightSurround, .rearSurroundLeft,
               .rearSurroundRight].prefix(count))
    guard let format = NativePcm.format(rate: Double(header.sampleRate), speakers: speakers) else { return nil }
    outputFormat = format
  }

  func reset() {
    units = (0..<channels).map { _ in Unit() }
    let pairs = max(1, channels / 2)
    matrixPrevious = [[Int]](repeating: [3, 3, 3, 3], count: pairs)
    matrixNow = matrixPrevious
    matrixNext = matrixPrevious
    weighting = [[Int]](repeating: [0, 7, 0, 7, 0, 7], count: pairs)
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let bytes = [UInt8](packet)
    let frames = bytes.count / frameBytes
    guard frames > 0 else { return nil }
    var all: [Float] = []
    all.reserveCapacity(frames * 1024 * channels)
    for f in 0..<frames {
      var data = Array(bytes[(f * frameBytes)..<((f + 1) * frameBytes)])
      for k in data.indices { data[k] ^= Self.key[k & 3] }
      guard decodeFrame(data) else { continue }
      for i in 0..<1024 { for c in 0..<channels { all.append(output[c][i]) } }
    }
    guard !all.isEmpty else { return nil }
    return all.withUnsafeBufferPointer { NativePcm.sample($0, frames: all.count / channels, format: outputFormat, ptsNs: ptsNs) }
  }

  // MARK: - Frames

  private func decodeFrame(_ data: [UInt8]) -> Bool {
    if joint {
      let pairBytes = frameBytes / channels * 2
      for ch in stride(from: 0, to: channels, by: 2) {
        let pair = ch / 2
        let block = Array(data[(pair * pairBytes)..<min(data.count, (pair + 1) * pairBytes)])
        guard block.count == pairBytes else { return false }
        var r = NativeBits(block)
        guard decodeUnit(&r, units[ch], into: ch, second: false) else { return false }
        // The second unit is stored backwards after sync bytes.
        let reversed = Array(block.reversed())
        var skip = 0, i = 4
        while skip < reversed.count, reversed[skip] == 0xF8 {
          guard i < pairBytes else { return false }
          skip += 1
          i += 1
        }
        var r2 = NativeBits(Array(reversed[skip...]))
        weighting[pair].removeFirst(2)
        weighting[pair].append(Int(r2.read(1)))
        weighting[pair].append(Int(r2.read(3)))
        for k in 0..<4 {
          matrixPrevious[pair][k] = matrixNow[pair][k]
          matrixNow[pair][k] = matrixNext[pair][k]
          matrixNext[pair][k] = Int(r2.read(2))
        }
        guard decodeUnit(&r2, units[ch + 1], into: ch + 1, second: true) else { return false }
        var left = output[ch], right = output[ch + 1]
        unmatrix(&left, &right, previous: matrixPrevious[pair], current: matrixNow[pair])
        applyWeights(&left, &right, weighting[pair])
        output[ch] = left
        output[ch + 1] = right
      }
    } else {
      let unitBytes = frameBytes / channels
      for c in 0..<channels {
        var r = NativeBits(Array(data[(c * unitBytes)..<((c + 1) * unitBytes)]))
        guard decodeUnit(&r, units[c], into: c, second: false) else { return false }
      }
    }
    // Three synthesis stages join the four bands.
    for c in 0..<channels {
      let u = units[c]
      let b0 = Array(output[c][0..<256]), b1 = Array(output[c][256..<512])
      let b2 = Array(output[c][512..<768]), b3 = Array(output[c][768..<1024])
      let low = Self.synthesis(b0, b1, &u.delays[0])
      let high = Self.synthesis(b3, b2, &u.delays[1])
      let full = Self.synthesis(low, high, &u.delays[2])
      for i in 0..<1024 { output[c][i] = full[i] }
    }
    return true
  }

  /// One channel's sound unit into output[c] (before the band synthesis).
  private func decodeUnit(_ r: inout NativeBits, _ u: Unit, into c: Int, second: Bool) -> Bool {
    if joint && second {
      guard r.read(2) == 3 else { return false }
    } else {
      guard r.read(6) == 0x28 else { return false }
    }
    let bands = Int(r.read(2))
    let current = 1 - u.gainSwitch
    for b in 0..<4 {
      var g = Gain()
      if b <= bands {
        g.points = Int(r.read(3))
        for j in 0..<g.points {
          g.levels[j] = Int(r.read(4))
          g.locations[j] = Int(r.read(5))
          if j > 0, g.locations[j] <= g.locations[j - 1] { return false }
        }
      }
      u.gains[current][b] = g
    }
    guard let tonal = readTonal(&r, bands: bands) else { return false }
    let subbands = readSpectrum(&r, into: u)
    guard subbands >= 0 else { return false }
    var lastTonal = -1
    for t in tonal {
      lastTonal = max(lastTonal, t.position + t.values.count)
      for (k, v) in t.values.enumerated() where t.position + k < 1024 { u.spectrum[t.position + k] += v }
    }
    var used = (Atrac3Tables.subbandEdges[subbands + 1] - 1) >> 8
    if lastTonal >= 0 { used = max((lastTonal + 256) >> 8, used) }
    var transformed = [Float](repeating: 0, count: 512)
    for band in 0..<4 {
      if band <= used {
        var coefficients = Array(u.spectrum[(band * 256)..<(band * 256 + 256)])
        if band & 1 != 0 { coefficients.reverse() }
        coefficients.withUnsafeBufferPointer { input in
          transformed.withUnsafeMutableBufferPointer { mdct.inverse(input.baseAddress!, $0.baseAddress!, scale: -1.0 / 32768) }
        }
        for i in 0..<512 { transformed[i] *= Self.window[i] }
      } else {
        for i in 0..<512 { transformed[i] = 0 }
      }
      compensate(transformed, u, band: band, now: u.gains[u.gainSwitch][band], next: u.gains[current][band], into: c)
    }
    u.gainSwitch ^= 1
    return true
  }

  /// Gain compensation and overlap of one band.
  private func compensate(_ input: [Float], _ u: Unit, band: Int, now: Gain, next: Gain, into c: Int) {
    let base = band * 256
    let scale: Float = next.points > 0 ? Self.gainLevels[next.levels[0]] : 1
    var pos = 0
    if now.points > 0 {
      for i in 0..<now.points {
        let last = min(256, now.locations[i] << 3)
        var level = Self.gainLevels[now.levels[i]]
        let following = i + 1 < now.points ? now.levels[i + 1] : 4
        let step = Self.gainSteps[following - now.levels[i] + 15]
        while pos < last {
          output[c][base + pos] = (input[pos] * scale + u.previous[base + pos]) * level
          pos += 1
        }
        while pos < min(256, last + 8) {
          output[c][base + pos] = (input[pos] * scale + u.previous[base + pos]) * level
          level *= step
          pos += 1
        }
      }
    }
    while pos < 256 {
      output[c][base + pos] = input[pos] * scale + u.previous[base + pos]
      pos += 1
    }
    for i in 0..<256 { u.previous[base + i] = input[256 + i] }
  }

  // MARK: - Spectrum

  /// Quantised values of a subband or tonal component.
  private func mantissas(_ r: inout NativeBits, selector: Int, fixedLength: Bool, count: Int) -> [Int]? {
    var out = [Int](repeating: 0, count: count)
    let pairs = selector == 1
    let codes = pairs ? count / 2 : count
    if fixedLength {
      let bits = Atrac3Tables.fixedWidth[selector]
      for i in 0..<codes {
        if pairs {
          let v = bits > 0 ? Int(r.read(bits)) : 0
          out[2 * i] = Atrac3Tables.fixedPairMantissa[v >> 2]
          out[2 * i + 1] = Atrac3Tables.fixedPairMantissa[v & 3]
        } else {
          out[i] = bits > 0 ? Int(r.readSigned(bits)) : 0
        }
      }
    } else {
      for i in 0..<codes {
        guard let v = Self.codes[selector - 1].read(&r) else { return nil }
        if pairs {
          guard v >= 0, 2 * v + 1 < Atrac3Tables.pairMantissas.count else { return nil }
          out[2 * i] = Atrac3Tables.pairMantissas[2 * v]
          out[2 * i + 1] = Atrac3Tables.pairMantissas[2 * v + 1]
        } else {
          out[i] = v
        }
      }
    }
    return out
  }

  /// The subband spectrum; the number of coded subbands minus one, or −1 on bad bits.
  private func readSpectrum(_ r: inout NativeBits, into u: Unit) -> Int {
    let count = Int(r.read(5))
    let fixed = r.read(1) == 1
    var selectors = [Int](repeating: 0, count: 33), scales = [Int](repeating: 0, count: 33)
    for i in 0...count { selectors[i] = Int(r.read(3)) }
    for i in 0...count where selectors[i] != 0 { scales[i] = Int(r.read(6)) }
    for i in 0...count {
      let first = Atrac3Tables.subbandEdges[i], last = Atrac3Tables.subbandEdges[i + 1]
      if selectors[i] != 0 {
        guard let m = mantissas(&r, selector: selectors[i], fixedLength: fixed, count: last - first) else { return -1 }
        let scale = Self.scaleFactors[scales[i]] * Atrac3Tables.stepScale[selectors[i]]
        for k in 0..<(last - first) { u.spectrum[first + k] = Float(m[k]) * scale }
      } else {
        for k in first..<last { u.spectrum[k] = 0 }
      }
    }
    for k in Atrac3Tables.subbandEdges[count + 1]..<1024 { u.spectrum[k] = 0 }
    return count
  }

  private func readTonal(_ r: inout NativeBits, bands: Int) -> [Tonal]? {
    let count = Int(r.read(5))
    if count == 0 { return [] }
    let selectorMode = Int(r.read(2))
    guard selectorMode != 2 else { return nil }
    var fixed = selectorMode & 1 == 1
    var list: [Tonal] = []
    for _ in 0..<count {
      var flags = [Bool](repeating: false, count: 4)
      for b in 0...bands { flags[b] = r.read(1) == 1 }
      let values = Int(r.read(3))
      let step = Int(r.read(3))
      guard step > 1 else { return nil }
      if selectorMode == 3 { fixed = r.read(1) == 1 }
      for b in 0..<((bands + 1) * 4) where flags[b >> 2] {
        let coded = Int(r.read(3))
        for _ in 0..<coded {
          let scale = Int(r.read(6))
          guard list.count < 64 else { return nil }
          let position = b * 64 + Int(r.read(6))
          let n = min(1024 - position, values + 1)
          guard let m = mantissas(&r, selector: step, fixedLength: fixed, count: n) else { return nil }
          let factor = Self.scaleFactors[scale] * Atrac3Tables.stepScale[step]
          list.append(Tonal(position: position, values: m.map { Float($0) * factor }))
        }
      }
    }
    return list
  }

  // MARK: - Joint stereo

  private func unmatrix(_ a: inout [Float], _ b: inout [Float], previous: [Int], current: [Int]) {
    let m = Atrac3Tables.matrix
    for (i, band) in stride(from: 0, to: 1024, by: 256).enumerated() {
      let s1 = previous[i], s2 = current[i]
      var n = band
      if s1 != s2 {
        let l1 = m[s1 * 2], r1 = m[s1 * 2 + 1], l2 = m[s2 * 2], r2 = m[s2 * 2 + 1]
        while n < band + 8 {
          let t = Float(Double(n - band) * 0.125)
          let c1 = a[n], c2 = b[n]
          let mixed = c1 * (l1 + t * (l2 - l1)) + c2 * (r1 + t * (r2 - r1))
          a[n] = mixed
          b[n] = c1 * 2 - mixed
          n += 1
        }
      }
      while n < band + 256 {
        let c1 = a[n], c2 = b[n]
        switch s2 {
        case 0:
          a[n] = c2 * 2
          b[n] = (c1 - c2) * 2
        case 1:
          a[n] = (c1 + c2) * 2
          b[n] = c2 * -2
        default:
          a[n] = c1 + c2
          b[n] = c1 - c2
        }
        n += 1
      }
    }
  }

  private static func weights(_ index: Int, _ flag: Int) -> (Float, Float) {
    if index == 7 { return (1, 1) }
    let first = Float(Double(index & 7) / 7)
    let second = Float(sqrt(Double(2 - first * first)))
    return flag != 0 ? (second, first) : (first, second)
  }

  private func applyWeights(_ a: inout [Float], _ b: inout [Float], _ p: [Int]) {
    guard p[1] != 7 || p[3] != 7 else { return }
    let w0 = Self.weights(p[1], p[0]), w1 = Self.weights(p[3], p[2])
    for band in stride(from: 256, to: 1024, by: 256) {
      var n = band
      while n < band + 8 {
        let t = Float(Double(n - band) * 0.125)
        a[n] *= w0.0 + t * (w0.1 - w0.0)
        b[n] *= w1.0 + t * (w1.1 - w1.0)
        n += 1
      }
      while n < band + 256 {
        a[n] *= w1.0
        b[n] *= w1.1
        n += 1
      }
    }
  }

  // MARK: - Band synthesis

  /// Two half-rate bands into one: a 48-tap quadrature-mirror synthesis with its delay line.
  private static func synthesis(_ low: [Float], _ high: [Float], _ delay: inout [Float]) -> [Float] {
    let n = low.count
    var work = delay + [Float](repeating: 0, count: 2 * n)
    var i = 0
    while i < n {
      work[46 + 2 * i] = low[i] + high[i]
      work[46 + 2 * i + 1] = low[i] - high[i]
      work[46 + 2 * i + 2] = low[i + 1] + high[i + 1]
      work[46 + 2 * i + 3] = low[i + 1] - high[i + 1]
      i += 2
    }
    var out = [Float](repeating: 0, count: 2 * n)
    let w = qmfWindow
    for j in 0..<n {
      var s1: Float = 0, s2: Float = 0
      var k = 0
      while k < 48 {
        s1 += work[2 * j + k] * w[k]
        s2 += work[2 * j + k + 1] * w[k + 1]
        k += 2
      }
      out[2 * j] = s2
      out[2 * j + 1] = s1
    }
    for k in 0..<46 { delay[k] = work[2 * n + k] }
    return out
  }
}
