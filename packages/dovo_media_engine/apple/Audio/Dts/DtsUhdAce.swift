// OWNER: NAT-05
//
// Dovo's own decoder of DTS-UHD's audio compression engine, ACE (docs/v1.2/player/NATIVE_ENGINE.md,
// step 3a), written from ETSI TS 103 491 V1.2.1 clauses 8 to 10: the frame and stream set headers,
// LFE streams (decimated, predictive / absolute / reduced / synthetic, 64× interpolation) and mono
// and stereo streams — primary lognorms with frame and band prediction, time-frequency block
// changes, the six bit allocation models, first and late lognorm refinement, recursive split
// pyramid vector quantization with reconditioning and hole filling, left/right and mid/side
// stereo, Walsh band reshaping, the windowed DCT-IV inverse MDCT with block switching, long term
// synthesis and de-emphasis.
//
// The standard's pseudo-code has evident slips; where a line cannot be literal the decoder takes
// the reading the surrounding text and data imply (each spot says so).
//
// Undefined by the standard. Three functions and one table the pseudo-code calls are printed
// nowhere: not in ETSI TS 103 491 V1.2.1 nor V1.1.1 (2017), and not in the companion parts it
// references (ETSI TS 102 114 V1.6.1, the DTS core and XLL; ETSI TS 103 584 V1.1.1, the point
// source renderer). Each spot documents what the decoder does instead:
//   • PREDICTOR_QUANTIZATION_COEFF (read_predictor, LFE): determined from the coding — see
//     AceLfeChannel.predictorTable.
//   • num_steps_band (read_alloc_delta, allocation models 0 to 2) — see stepsBand.
//   • compute_unmasked_levels (compute_adjustments_from_lognorms, models 0, 2 and 3) — see
//     adjustmentsFromLognorms.
//   • The absolute output level (LFE versus full band) — see AceLfeChannel.decode.
//
// Output is one frame late (the MDCT overlap): each frame completes the previous frame's PCM.

import Accelerate
import Foundation

// MARK: - Bit reader

/// The ACE bitstream operations (clause 8.2) over a frame's bytes: a NativeBits reader with an
/// origin and a capacity, so a stream's BitsUsed / BitsLeft / BitsTotal are relative to it.
struct AceBits {
  private(set) var bits: NativeBits
  private var origin = 0
  private(set) var total = Int.max / 2

  init(_ bytes: [UInt8]) { bits = NativeBits(bytes) }

  var position: Int { bits.position }
  var used: Int { bits.position - origin }
  var left: Int { max(0, total - used) }
  var exhausted: Bool { bits.position > bits.bitCount }

  /// Starts a stream at the current position with [capacity] bits.
  mutating func startStream(capacity: Int) {
    origin = bits.position
    total = capacity
  }

  mutating func endStream() { total = Int.max / 2; origin = 0 }

  mutating func seek(toBit bit: Int) { bits.seek(toBit: bit) }
  mutating func align() { bits.align() }

  @inline(__always) mutating func uint(_ n: Int) -> Int { n <= 0 ? 0 : Int(bits.read(min(n, 32))) }
  @inline(__always) mutating func bool() -> Bool { bits.bit() }

  /// ReadUnary: n zeros then a one, n < alpha (alpha − 1 is alpha − 1 zeros).
  mutating func unary(_ alpha: Int) -> Int {
    guard alpha > 1 else { return 0 }
    var result = 0
    while result + 1 < alpha, !bits.bit() { result += 1 }
    return result
  }

  /// ReadUniform: an m- or (m − 1)-bit value below alpha.
  mutating func uniform(_ alpha: Int) -> Int {
    guard alpha > 1 else { return 0 }
    let m = AceMath.numBits(alpha - 1)
    let gap = (1 << m) - alpha
    var result = uint(m - 1)
    if result >= gap { result = (result << 1 | (bits.bit() ? 1 : 0)) - gap }
    return result
  }

  mutating func golomb(_ alpha: Int, _ k: Int) -> Int {
    guard alpha > 1 else { return 0 }
    let kmax = AceMath.numBits(alpha - 1) - 1
    if k >= kmax { return uniform(alpha) }
    let low = uint(k)
    return low | unary(1 + ((alpha - 1) >> k)) << k
  }

  mutating func golombLimited(_ alpha: Int, _ k: Int, _ limitIn: Int) -> Int {
    guard alpha > 1 else { return 0 }
    var limit = max(limitIn, 1 << k)
    if limit >= alpha { limit = alpha - 1 }
    let result = golomb(limit + 1, k)
    return result == limit ? uniform(alpha - limit) + limit : result
  }

  mutating func vlc(_ primary: [Int], _ escape: [Int]) -> Int {
    func alpha(_ table: [Int], _ count: Int) -> Int { table.prefix(count).reduce(0) { $0 + (1 << $1) } }
    let p = unary(primary.count)
    var result = uint(primary[p]) + alpha(primary, p)
    let full = alpha(primary, primary.count)
    if !escape.isEmpty, result + escape.count >= full {
      let e = result + escape.count - full
      result = uint(escape[e]) + alpha(escape, e) + full
    }
    return result
  }

  mutating func limitsVLC() -> Int {
    var result = 0
    for width in [1, 1, 2, 2, 2, 4, 4, 16] {
      let value = uint(width)
      result += value
      if value + 1 < 1 << width { break }
    }
    return result
  }

  mutating func fiveTen() -> Int {
    var result = uint(5)
    if result > 23 { result = ((result - 24) << 5) + uint(5) }
    if result == 279 { result += uint(22) }
    return result
  }
}

// MARK: - Arithmetic

enum AceMath {
  static func numBits(_ v: Int) -> Int { v <= 0 ? 0 : Int.bitWidth - v.leadingZeroBitCount }

  static func modular(_ v: Int, _ low: Int, _ high: Int) -> Int {
    let alpha = high - low + 1
    guard alpha > 0 else { return low }
    var r = (v - low) % alpha
    if r < 0 { r += alpha }
    return r + low
  }

  static func negativeRice(_ v: Int) -> Int { v & 1 == 1 ? -((v + 1) / 2) : v / 2 }
  static func positiveRice(_ v: Int) -> Int { -negativeRice(v) }

  static func centerMap(_ alpha: Int, _ c: Int, _ y: Int) -> Int {
    guard c >= 0, c < alpha else { return min(max(y, 0), alpha - 1) }
    if c <= (alpha - 1) / 2 {
      if y > 2 * c { return y }
      return y % 2 == 0 ? c - y / 2 : c + (y + 1) / 2
    }
    return alpha - 1 - centerMap(alpha, alpha - 1 - c, y)
  }

  /// FixedPoint<P>::exp2 on raw data (clause 8.4.1).
  static func exp2(_ data: Int, _ p: Int) -> Int {
    let intPart = data >> p
    var frac = data & ((1 << p) - 1)
    frac = p >= 7 ? frac >> (p - 7) : frac << (7 - p)
    var e = DtsUhdTables.exponential[frac]
    if intPart >= 9 - p { e <<= min(intPart + p - 9, 40) } else { e >>= min(9 - p - intPart, 62) }
    return e
  }

  /// The number of unsigned pyramid vectors of length n summing to k, C(n + k − 1, k), saturating.
  static func pyramid(_ n: Int, _ k: Int) -> UInt64 {
    guard k > 0 else { return k == 0 ? 1 : 0 }
    guard n > 0 else { return 0 }
    let kk = min(k, n - 1)
    var r: UInt64 = 1
    let top = n + k - 1
    for i in 0..<kk {
      let (m, overflow) = r.multipliedReportingOverflow(by: UInt64(top - i))
      if overflow { return .max }
      r = m / UInt64(i + 1)
    }
    return r
  }
}

/// A pseudo-random sign source for hole filling (informative in the standard).
struct AceNoise {
  private var state: UInt32 = 0x1234_5678
  mutating func sign() -> Float {
    state = state &* 1_664_525 &+ 1_013_904_223
    return state & 0x8000_0000 != 0 ? 1 : -1
  }
  mutating func uniform() -> Float {
    state = state &* 1_664_525 &+ 1_013_904_223
    return Float(state >> 8) / Float(1 << 24) * 2 - 1
  }
}

// MARK: - Transforms

/// The DCT-IV blocks and windows of the inverse MDCT (clause 9.10.5), and the Walsh transform of
/// band reshaping (9.10.5.4), shared by every stream.
final class AceTransforms {
  static let shared = AceTransforms()

  private var dct: [Int: vDSP.DCT] = [:]
  private var windows: [Int: [Float]] = [:]
  private var walshPermutation: [Int: [Int]] = [:]
  private let lock = NSLock()

  /// The inverse DCT-IV of clause 9.10.5.3.3 in place on [n] values: −√(2/N) · DCT-IV of the
  /// reversed input.
  func idct4(_ v: UnsafeMutablePointer<Float>, n: Int, scratch: UnsafeMutablePointer<Float>) {
    lock.lock()
    let setup = dct[n] ?? vDSP.DCT(count: n, transformType: .IV)
    if dct[n] == nil { dct[n] = setup }
    lock.unlock()
    guard let setup else { return }
    for i in 0..<n { scratch[i] = v[n - 1 - i] }
    let input = UnsafeBufferPointer(start: scratch, count: n)
    var output = UnsafeMutableBufferPointer(start: v, count: n)
    setup.transform(input, result: &output)
    var scale = -(2 / Float(n)).squareRoot()
    vDSP_vsmul(v, 1, &scale, v, 1, vDSP_Length(n))
  }

  /// make_window(N, K): N half-window values, 0 then a power-complementary rise over K, then 1.
  func window(_ n: Int, _ k: Int) -> [Float] {
    let key = n << 16 | k
    lock.lock(); defer { lock.unlock() }
    if let w = windows[key] { return w }
    var w = [Float](repeating: 0, count: n)
    let edge = (n - k) / 2
    for i in 0..<edge { w[n - 1 - i] = 1 }
    for i in 0..<k {
      let s = sin(Double.pi / 2 * (Double(i) + 0.5) / Double(k))
      w[edge + i] = Float(sin(Double.pi / 2 * s * s))
    }
    windows[key] = w
    return w
  }

  /// The sequency-ordered Walsh transform of clause 9.10.5.5 (haar_coefficient), normalized by
  /// √N, in place: the natural-order Hadamard transform of the input permuted by bitrev(gray(n)).
  func walsh(_ v: UnsafeMutablePointer<Float>, n: Int, scratch: UnsafeMutablePointer<Float>) {
    guard n > 1 else { return }
    lock.lock()
    let perm: [Int]
    if let p = walshPermutation[n] { perm = p } else {
      let m = AceMath.numBits(n - 1)
      perm = (0..<n).map { i -> Int in
        let g = i ^ (i >> 1)
        var r = 0
        for b in 0..<m where g >> b & 1 == 1 { r |= 1 << (m - 1 - b) }
        return r
      }
      walshPermutation[n] = perm
    }
    lock.unlock()
    for i in 0..<n { scratch[perm[i]] = v[i] }
    var h = 1
    while h < n {
      var i = 0
      while i < n {
        for j in i..<(i + h) {
          let a = scratch[j], b = scratch[j + h]
          scratch[j] = a + b
          scratch[j + h] = a - b
        }
        i += 2 * h
      }
      h <<= 1
    }
    let s = 1 / Float(n).squareRoot()
    for i in 0..<n { v[i] = scratch[i] * s }
  }
}

// MARK: - Headers

/// A stream set header (clause 9.5).
struct AceStreamSetHeader {
  var id = 0
  var predictive = false
  var lfeChannels: [Int] = []
  var monoBandwidth: [Int] = []
  var stereoBandwidth: [Int] = []
  var lfeSizes: [Int] = []
  var monoSizes: [Int] = []
  var stereoSizes: [Int] = []

  var composition: [Int] { [lfeChannels.count, monoBandwidth.count, stereoBandwidth.count] + lfeChannels }
}

/// One stream set's PCM for a frame: full-band waveforms (mono streams, then each stereo stream's
/// left and right) and LFE channels.
struct AceStreamSetPcm {
  var full: [[Float]]
  var lfe: [[Float]]
  /// How many of [full] are mono streams (the rest are stereo pairs).
  var monoCount: Int
}

// MARK: - Frame decoder

/// Decodes the ACE frames of one audio chunk (each frame completes the previous one's PCM).
final class AceDecoder {
  private(set) var sampleRate = 48000
  private var frameDuration = 1024
  private var deemphasis = false
  private var previousHeaders: [AceStreamSetHeader] = []
  private var synced = false
  /// Stream states by stream set id.
  private var sets: [Int: AceStreamSetState] = [:]

  func reset() {
    synced = false
    previousHeaders = []
    sets = [:]
  }

  /// One frame at the reader's position (left just after it); the previous frame's PCM per stream
  /// set (in this frame's stream set order), or nil when the frame cannot be decoded.
  func decodeFrame(_ r: inout AceBits, end: Int) -> [AceStreamSetPcm]? {
    r.align()
    let isSync = r.bool()
    if isSync {
      var coded = 0
      while coded <= 3 {
        if !r.bool() { break }
        coded += 1
      }
      guard coded <= 1 else { return nil }
      deemphasis = coded == 0
      guard r.unary(2) == 0 else { return nil }
      frameDuration = 1024
      sampleRate = r.unary(2) == 0 ? 48000 : 44100
      synced = true
    }
    guard synced else { return nil }
    let count = r.limitsVLC() + 1
    let hasPadding = r.bool()
    guard count <= 64 else { return nil }
    var headers: [AceStreamSetHeader] = []
    for _ in 0..<count {
      guard let h = readStreamSetHeader(&r, sync: isSync) else { return nil }
      headers.append(h)
    }
    let padding = hasPadding ? r.vlc([7, 31], []) : 0
    r.align()
    var cursor = r.position
    var out: [AceStreamSetPcm] = []
    var seen = Set<Int>()
    for h in headers {
      seen.insert(h.id)
      var state = sets[h.id]
      if state == nil || state!.composition != h.composition {
        state = AceStreamSetState(h)
        sets[h.id] = state
      }
      guard let s = state else { return nil }
      out.append(s.decode(&r, cursor: &cursor, header: h, sampleRate: sampleRate, frameDuration: frameDuration,
                          deemphasis: deemphasis, end: end))
    }
    for id in sets.keys where !seen.contains(id) { sets[id] = nil }
    previousHeaders = headers
    r.seek(toBit: min(cursor + padding * 8, end))
    return out
  }

  private func readStreamSetHeader(_ r: inout AceBits, sync: Bool) -> AceStreamSetHeader? {
    var h = AceStreamSetHeader()
    h.id = r.limitsVLC()
    if !sync, let previous = previousHeaders.first(where: { $0.id == h.id }) {
      h.predictive = true
      h.lfeChannels = previous.lfeChannels
      h.monoBandwidth = previous.monoBandwidth
      h.stereoBandwidth = previous.stereoBandwidth
    } else {
      let compositions: [(Int, Int, Int)] = [(0, 1, 0), (0, 0, 1), (1, 1, 2), (1, 1, 3), (1, 1, 5), (0, 1, 2),
                                             (0, 0, 4), (1, 1, 4), (1, 2, 3), (1, 2, 4)]
      let code = r.limitsVLC()
      var lfe = 0, mono = 0, stereo = 0
      if code < compositions.count {
        (lfe, mono, stereo) = compositions[code]
        h.lfeChannels = [Int](repeating: 1, count: lfe)
      } else if code == 10 {
        lfe = r.limitsVLC()
        guard lfe <= 16 else { return nil }
        h.lfeChannels = (0..<lfe).map { _ in 1 + r.limitsVLC() }
        mono = r.limitsVLC()
        stereo = r.limitsVLC()
      } else {
        return nil
      }
      guard mono <= 64, stereo <= 64 else { return nil }
      if mono + stereo == 1 {
        let mode = r.uint(2)
        h.monoBandwidth = [Int](repeating: mode, count: mono)
        h.stereoBandwidth = [Int](repeating: mode, count: stereo)
      } else if !r.bool() {
        let m = r.uint(2), s = r.uint(2)
        h.monoBandwidth = [Int](repeating: m, count: mono)
        h.stereoBandwidth = [Int](repeating: s, count: stereo)
      } else {
        h.monoBandwidth = (0..<mono).map { _ in r.uint(2) }
        h.stereoBandwidth = (0..<stereo).map { _ in r.uint(2) }
      }
    }
    h.lfeSizes = h.lfeChannels.map { _ in r.fiveTen() }
    h.monoSizes = h.monoBandwidth.map { _ in r.vlc([2, 7, 9, 13], [24, 32]) }
    h.stereoSizes = h.stereoBandwidth.map { _ in r.vlc([2, 7, 9, 13], [24, 32]) }
    return h
  }
}

/// The streams of one stream set, persistent across frames.
final class AceStreamSetState {
  let composition: [Int]
  private let lfe: [AceLfeChannel]
  private let mono: [AceStream]
  private let stereo: [AceStream]
  private let lfePerStream: [Int]

  init(_ h: AceStreamSetHeader) {
    composition = h.composition
    lfePerStream = h.lfeChannels
    lfe = (0..<h.lfeChannels.reduce(0, +)).map { _ in AceLfeChannel() }
    mono = h.monoBandwidth.map { _ in AceStream(stereo: false) }
    stereo = h.stereoBandwidth.map { _ in AceStream(stereo: true) }
  }

  func decode(_ r: inout AceBits, cursor: inout Int, header h: AceStreamSetHeader, sampleRate: Int,
              frameDuration: Int, deemphasis: Bool, end: Int) -> AceStreamSetPcm {
    var lfeOut: [[Float]] = []
    var k = 0
    for (s, channels) in lfePerStream.enumerated() {
      let start = cursor
      cursor += (s < h.lfeSizes.count ? h.lfeSizes[s] : 0) * 8
      r.seek(toBit: start)
      r.startStream(capacity: cursor - start)
      for _ in 0..<channels {
        lfe[k].decode(&r, predictive: h.predictive, frameDuration: frameDuration, valid: cursor <= end)
        lfeOut.append(lfe[k].output)
        k += 1
      }
      r.endStream()
    }
    var full: [[Float]] = []
    for (i, stream) in mono.enumerated() {
      let start = cursor
      cursor += h.monoSizes[i] * 8
      r.seek(toBit: start)
      stream.decode(&r, capacity: cursor <= end ? cursor - start : 0, predictive: h.predictive,
                    bandwidth: h.monoBandwidth[i], sampleRate: sampleRate, frameDuration: frameDuration,
                    deemphasis: deemphasis)
      full.append(stream.output[0])
    }
    for (i, stream) in stereo.enumerated() {
      let start = cursor
      cursor += h.stereoSizes[i] * 8
      r.seek(toBit: start)
      stream.decode(&r, capacity: cursor <= end ? cursor - start : 0, predictive: h.predictive,
                    bandwidth: h.stereoBandwidth[i], sampleRate: sampleRate, frameDuration: frameDuration,
                    deemphasis: deemphasis)
      full.append(stream.output[0])
      full.append(stream.output[1])
    }
    r.endStream()
    return AceStreamSetPcm(full: full, lfe: lfeOut, monoCount: mono.count)
  }
}

// MARK: - LFE

/// An LFE channel (clauses 9.7.3 and 9.11): 16 decimated samples per frame at 1/64 of the rate.
final class AceLfeChannel {
  private static let decimation = 64
  private static let taps = 16
  /// PREDICTOR_QUANTIZATION_COEFF, which TS 103 491 references but does not print. Its coding
  /// pins it down: a LAR index from a 255-symbol alphabet, odd indexes negative, magnitude entry
  /// (index + 1) / 2, so 128 magnitudes indexed 0…127 — exactly the LAR-to-reflection-coefficient
  /// table of the XLL engine (ETSI TS 102 114 §8.5.4, normative reference [1], 128 entries in
  /// Q16), whose signed LAR index coding (odd = −(v + 1) / 2) this is. That table is used.
  private static let predictorTable: [Float] = DtsLosslessDecoder.reflectionTable.map { Float($0) / 65536 }

  private(set) var output = [Float](repeating: 0, count: 1024)
  /// The previous frame's decimated samples followed by this frame's.
  private var decimated = [Float](repeating: 0, count: 32)
  private var noise = AceNoise()

  func decode(_ r: inout AceBits, predictive: Bool, frameDuration: Int, valid: Bool) {
    let count = frameDuration / Self.decimation
    guard count == Self.taps else { return }
    var current = [Float](repeating: 0, count: count)
    if valid {
      var resolution = [8, 10, 12][min(r.uniform(3), 2)]
      var savings = r.uint(2)
      savings = savings == 0 ? 0 : savings + 1
      let dbnorm = r.uint(6)
      var mode = 3
      var predictor: [Float] = [0, 0]
      var values = [Int](repeating: 0, count: count)
      if savings != 0 {
        for i in 0..<2 {
          let index = r.uniform(255)
          let t = Self.predictorTable[min((index + (index & 1)) / 2, Self.predictorTable.count - 1)]
          predictor[i] = index & 1 == 1 ? -t : t
        }
        predictor[0] = -predictor[0] / (1 + predictor[1])
        predictor[1] = -predictor[1]
        resolution -= savings
        values = readResiduals(&r, resolution: resolution, count: count)
        mode = predictive ? 1 : 0
      } else if dbnorm <= 45 {
        values = readResiduals(&r, resolution: resolution, count: count)
        mode = 0
      } else if dbnorm <= 60 {
        resolution -= 4
        values = readResiduals(&r, resolution: resolution, count: count)
        mode = 0
      }
      let linear = Self.dbToLinear(dbnorm)
      let step = 4.48 / (linear * Float((1 << max(resolution, 1)) >> 1))
      switch mode {
      case 1:
        var x1 = decimated[count + count - 1], x2 = decimated[count + count - 2]
        for i in 0..<count {
          let x = Float(values[i]) * step + predictor[0] * x1 + predictor[1] * x2
          current[i] = x
          x2 = x1
          x1 = x
        }
      case 0:
        for i in 0..<count { current[i] = Float(values[i]) * step }
      default:
        for i in 0..<count { current[i] = noise.uniform() * 1.73 / linear }
      }
    }
    // The previous frame's samples are completed with this frame's and upsampled (one frame late).
    for i in 0..<count { decimated[i] = decimated[count + i] }
    for i in 0..<count { decimated[count + i] = current[i] }
    let filter = DtsUhdTables.lfeInterpolation
    // lfe_upsample (9.11.4.4) is literal here except for this gain. Its 1 024-tap filter sums to
    // 1, i.e. each of the 64 phases to 1 / 64, so the literal output is the decimated level / 64.
    // The standard defines no absolute LFE level (nor the full band's), only that
    // LFE_NORMALIZED_STEPSIZE (4.48) normalizes the decimated samples and that synthetic noise has
    // unit RMS over db_to_linear(dbnorm): with the literal gain the loudest codable LFE would sit
    // 36 dB under the full-band channels. The decoder takes the decimated domain as the output
    // level, i.e. unity passband gain (× 64, the zero-stuffing gain of interpolation by 64).
    let gain = Float(Self.decimation)
    output.withUnsafeMutableBufferPointer { o in
      for n in 0..<count {
        for i in 0..<Self.decimation {
          var acc: Float = 0
          for k in 0..<Self.taps where n + Self.taps - 1 - k < 2 * count {
            acc += filter[i + k * Self.decimation] * decimated[n + Self.taps - 1 - k]
          }
          o[n * Self.decimation + i] = acc * gain
        }
      }
    }
  }

  private func readResiduals(_ r: inout AceBits, resolution: Int, count: Int) -> [Int] {
    let res = max(resolution, 1)
    let k = r.uniform(res)
    return (0..<count).map { _ in
      let s = r.golomb(1 << res, k)
      return s & 1 == 1 ? -(s + 1) / 2 : s / 2
    }
  }

  private static func dbToLinear(_ n: Int) -> Float {
    let crt: [Float] = [1, 1.25992107, 1.58740103]
    let p = (n % 3 + 3) % 3
    return scalbn(crt[p], (n - p) / 3)
  }
}

// MARK: - Mono / stereo streams

/// A mono or stereo stream (clauses 9.8 to 9.10): the per-frame decoding state and what carries to
/// the next frame (prediction references, the MDCT overlap, long term synthesis, de-emphasis).
final class AceStream {
  static let bands = 22
  private static let minusInfinity = -32 << 10
  private static let kCodingFull = 0, kCodingOff = 1, kCodingLeft = 2, kCodingRight = 3
  private static let stereoMidSideMono = 1, stereoLeftRight = 2, stereoMidSide = 3

  let stereo: Bool
  let channels: Int
  /// The previous frame's PCM, complete (this frame's call finished it).
  private(set) var output: [[Float]]

  // Carried to the next frame.
  private var prevCodedBands = 0
  private var prevAllocParameter = 10
  private var prevMinGuaranteed = 0
  private var prevMsMono = 0
  private var prevAlloc = [Int](repeating: 0, count: bands)
  private var prevLognorm = [[Int]](repeating: [Int](repeating: minusInfinity, count: bands), count: 2)
  private var prevLag = 0
  private var prevGains: [Float] = [0, 0, 0]
  private var known = false
  // The MDCT overlap: the last frame's partially windowed time samples and its parameters.
  private var pending: [[Float]]
  private var pendingShort = false
  private var pendingLag = 0
  private var pendingGains: [Float] = [0, 0, 0]
  private var pendingDeemphasis = false
  private var olderLag = 0
  private var olderGains: [Float] = [0, 0, 0]
  private var history: [[Float]]
  private var deemphasisState: [Float] = [0, 0]

  // This frame.
  private var cfg = DtsUhdTables.bands48
  private var totalBits = 0
  private var predictive = false
  private var effBands = 22
  private var codedBands = 0
  private var codingMode = 0
  private var firstCh = 0, lastCh = 0, neff = 1
  private var minGuaranteed = 1
  private var isShort = false, highres = false, shf = false, thf = false
  private var reconditioning = 0
  private var allocModel = 0, allocParameter = 10
  private var msMono = 0
  private var unallocated = 0
  private var lag = 0
  private var gains: [Float] = [0, 0, 0]
  private var lognormWO = [[Int]](repeating: [Int](repeating: 0, count: bands), count: 2)
  private var lognorm = [[Int]](repeating: [Int](repeating: 0, count: bands), count: 2)
  private var alloc = [Int](repeating: 0, count: bands)
  private var allocMax = [Int](repeating: 0, count: bands)
  private var allocMin = [Int](repeating: 0, count: bands)
  private var allocDelta = [Int](repeating: 0, count: bands)
  private var firstRefinement = [Int](repeating: 0, count: bands)
  private var savedLate = [Int](repeating: 0, count: bands)
  private var lateRefinement = [Int](repeating: 0, count: bands)
  private var bandBlocks = [Int](repeating: 1, count: bands)
  private var stereoFlag = [Int](repeating: 2, count: bands)
  private var lrMode = [0, 0, 0]
  private var spectrum: [Float]
  private var scratch = [Float](repeating: 0, count: 2048)
  private var frameBuffer = [Float](repeating: 0, count: 1024)
  private var noise = AceNoise()

  init(stereo: Bool) {
    self.stereo = stereo
    channels = stereo ? 2 : 1
    output = [[Float]](repeating: [Float](repeating: 0, count: 1024), count: 2)
    pending = output
    history = output
    spectrum = [Float](repeating: 0, count: 2048)
  }

  // MARK: Stream decoding (9.8.4)

  func decode(_ r: inout AceBits, capacity: Int, predictive headerPredictive: Bool, bandwidth: Int, sampleRate: Int,
              frameDuration: Int, deemphasis: Bool) {
    r.startStream(capacity: capacity)
    defer { r.endStream() }
    totalBits = capacity
    predictive = headerPredictive && known
    cfg = sampleRate == 44100 ? DtsUhdTables.bands44 : DtsUhdTables.bands48
    effBands = [17, 19, 21, 22][min(max(bandwidth, 0), 3)]
    for i in spectrum.indices { spectrum[i] = 0 }
    for ch in 0..<2 {
      for b in 0..<Self.bands {
        lognormWO[ch][b] = Self.minusInfinity
        lognorm[ch][b] = Self.minusInfinity
      }
    }
    for b in 0..<Self.bands {
      alloc[b] = 0
      firstRefinement[b] = 0
      lateRefinement[b] = 0
      savedLate[b] = 0
      bandBlocks[b] = 1
      stereoFlag[b] = Self.stereoLeftRight
    }
    allocParameter = 10
    isShort = false
    codedBands = 0
    msMono = 0

    if capacity > 0 {
      codingMode = r.unary(4)
      if !stereo || codingMode == Self.kCodingFull {
        firstCh = 0
        lastCh = channels - 1
      } else {
        firstCh = codingMode == Self.kCodingLeft ? 0 : 1
        lastCh = firstCh
      }
      neff = lastCh - firstCh + 1
      minGuaranteed = neff
      for b in 0..<Self.bands {
        allocMax[b] = cfg.allocMax[b] * neff + (stereo ? cfg.sizes[b] : 0)
        allocMin[b] = max(channels, cfg.allocMin[b])
      }
      readLongTermSynthesis(&r)
      if codingMode != Self.kCodingOff {
        highres = totalBits < 1360 * neff ? false : r.bool()
        isShort = r.bool()
        shf = r.bool()
        thf = isShort ? r.bool() : false
        readLognormPrimary(&r)
        readBandBlocks(&r)
        reconditioning = r.uint(2)
        readAllocation(&r)
        firstLognormRefinement(&r)
        readAllBands(&r)
        lateLognormRefinement(&r)
        applyLognorms()
        temporalHoleFill()
      }
    } else {
      // A missing or damaged stream plays silence and keeps its synthesis state running.
      codingMode = Self.kCodingOff
      lag = 0
      gains = [0, 0, 0]
    }
    synthesize(frameDuration: frameDuration, deemphasis: deemphasis)

    prevCodedBands = codedBands
    prevAllocParameter = allocParameter
    prevMinGuaranteed = minGuaranteed
    prevMsMono = msMono
    prevAlloc = alloc
    prevLognorm = lognormWO
    prevLag = lag
    prevGains = gains
    known = capacity > 0
  }

  // MARK: Long term synthesis parameters (9.9.3)

  private func readLongTermSynthesis(_ r: inout AceBits) {
    lag = 0
    gains = [0, 0, 0]
    // The enable flag the pseudo-code tests (lts_enabled) is read first.
    guard r.bool() else { return }
    let codebook = DtsUhdTables.ltsCodebook
    func filter(_ i: Int) -> [Float] { Array(codebook[(3 * i)..<(3 * i + 3)]) }
    if !(predictive && prevLag > 0) {
      // ReadUint(LTS_LAG_ALPHA) can only be a uniform read over the 1 020 lags.
      lag = r.uniform(1020) + 3
      gains = filter(r.uniform(29))
    } else {
      let diff = AceMath.negativeRice(r.golombLimited(1020, 4, 127))
      lag = AceMath.modular(prevLag + diff, 3, 1022)
      gains = r.bool() ? filter(r.uniform(29)) : prevGains
    }
  }

  // MARK: Lognorms (9.9.8, 9.9.14 to 9.9.18)

  @inline(__always) private static func mul(_ a: Int, _ b: Int) -> Int { (a * b) >> 10 }

  private func readLognormPrimary(_ r: inout AceBits) {
    let transform = isShort ? 1 : 0, sync = predictive ? 0 : 1
    let kboost = r.unary(6)
    for band in 0..<effBands {
      let g = ((sync * 2 + transform) * Self.bands + band) * 3
      let alpha = DtsUhdTables.lognormGolomb[g], k = DtsUhdTables.lognormGolomb[g + 1] + kboost
      let limit = DtsUhdTables.lognormGolomb[g + 2]
      for ch in firstCh...lastCh {
        lognormWO[ch][band] = AceMath.positiveRice(r.golombLimited(alpha, k, limit)) << 10
      }
    }
    // Frame prediction plus band prediction of the frame residual. The pseudo-code declares the
    // band term inside the band loop, which would zero it; the term is the previous band's
    // residual after frame prediction, scaled (a first-order predictor along the bands).
    for ch in firstCh...lastCh {
      var residual = 0
      for band in 0..<effBands {
        let f = DtsUhdTables.forwardPredictor[sync * Self.bands + band]
        let bcoef = DtsUhdTables.bandPredictor[sync * Self.bands + band]
        let previous = max(prevLognorm[ch][band], -16 << 10)
        residual = Self.mul(bcoef, residual) + lognormWO[ch][band]
        lognormWO[ch][band] = Self.mul(f, previous) + residual
      }
    }
    transferLognorms()
  }

  private func transferLognorms() {
    for ch in firstCh...lastCh {
      for band in 0..<effBands { lognorm[ch][band] = lognormWO[ch][band] + cfg.lognormOffsets[band] }
    }
  }

  private func refinementCorrection(_ nbits: Int, _ bits: Int, _ level: Int) -> Int {
    let half = (1 << 10) / (1 << (level + 1))
    return ((2 * bits + 1) << 10) / (1 << (nbits + level + 1)) - half
  }

  private func firstLognormRefinement(_ r: inout AceBits) {
    // The pseudo-code's channel loops stop before the last effective channel (a mono stream would
    // never refine); every effective channel is read.
    for band in 0..<effBands where firstRefinement[band] > 0 {
      let n = firstRefinement[band]
      for ch in firstCh...lastCh { lognormWO[ch][band] += refinementCorrection(n, r.uint(n), 0) }
    }
    transferLognorms()
  }

  private func lateLognormRefinement(_ r: inout AceBits) {
    var remaining = neff * (r.left / neff)
    for band in 0..<effBands {
      lateRefinement[band] = 0
      if firstRefinement[band] < 8 {
        lateRefinement[band] = savedLate[band]
        remaining -= savedLate[band] * neff
      }
    }
    var previous = -1, rounds = 0
    while remaining >= neff && (rounds < 2 || previous != remaining) {
      previous = remaining
      for band in 0..<effBands where remaining >= neff {
        if firstRefinement[band] + lateRefinement[band] < 8 && (rounds > 0 || savedLate[band] == 0) {
          lateRefinement[band] += 1
          remaining -= neff
        }
      }
      rounds += 1
    }
    for band in 0..<effBands where lateRefinement[band] > 0 {
      let n = lateRefinement[band]
      for ch in firstCh...lastCh {
        lognormWO[ch][band] += refinementCorrection(n, r.uint(n), firstRefinement[band])
      }
    }
    transferLognorms()
  }

  private func applyLognorms() {
    for ch in 0..<channels {
      for band in 0..<effBands {
        let ln = lognorm[ch][band]
        let norm: Float = ln <= Self.minusInfinity || ch < firstCh || ch > lastCh ? 0 : exp2(Float(ln) / 1024)
        let base = ch * 1024
        for i in cfg.boundaries[band]..<cfg.boundaries[band + 1] { spectrum[base + i] *= norm }
      }
    }
  }

  // MARK: Time-frequency structure (9.9.9)

  private func readBandBlocks(_ r: inout AceBits) {
    var changes = [Int](repeating: 0, count: Self.bands)
    if r.bool() {
      let dk = [2, 3, 0, 1][r.unary(4)]
      let diff = dk >> 1, k = dk & 1
      let head = 1 + r.uniform(effBands)
      let narrowCount = cfg.narrowBands
      for band in 0..<min(head, effBands) {
        let narrow = band < narrowCount
        let alpha = narrow ? 4 : 5
        let m = k == 0 ? r.unary(alpha) : r.uniform(alpha)
        if diff == 0 {
          if isShort {
            changes[band] = narrow ? [0, -1, -2, -3][min(m, 3)] : [0, 1, -1, -2, -3][min(m, 4)]
          } else {
            changes[band] = m
          }
        } else {
          changes[band] = AceMath.positiveRice(m)
        }
      }
      if diff == 1 {
        let minimum = isShort ? -3 : 0
        func enforce(_ v: Int, _ narrow: Bool) -> Int {
          AceMath.modular(v, minimum, minimum + (narrow ? 4 : 5) - 1)
        }
        changes[0] = enforce(changes[0], narrowCount > 0)
        for band in 1..<effBands { changes[band] = enforce(changes[band] + changes[band - 1], band < narrowCount) }
      }
    }
    let base = isShort ? 3 : 0
    for band in 0..<effBands {
      let log = min(max(base + changes[band], 0), 4)
      bandBlocks[band] = min(1 << log, cfg.sizes[band])
    }
  }

  // MARK: Bit allocation (9.9.12, 9.9.13)

  private func bitsStep(_ band: Int) -> Int {
    let bins = neff * cfg.sizes[band]
    return bins < 6 ? max(bins, 1) : bins < 48 ? 6 : bins / 8
  }

  /// num_steps_band, which TS 103 491 calls (read_alloc_delta: ReadUnary(num_steps_band(band) + 1),
  /// then × num_bits_step(band)) but does not define. The decoder takes the number of steps that
  /// reach the band's maximum allocation (alloc_max / num_bits_step). A unary code is
  /// self-terminating, so this decodes as the encoder's whenever the encoder's value is at least
  /// the coded step count + 1; only a delta at the very end of a smaller encoder alphabet (sent
  /// without its terminating one) would differ.
  private func stepsBand(_ band: Int) -> Int { allocMax[band] / bitsStep(band) }

  private func readNumBands(_ r: inout AceBits, alpha: Int, k: Int, limit: Int, previous: Int) -> Int {
    if !predictive { return r.uniform(alpha) }
    let residual = AceMath.negativeRice(r.golombLimited(alpha, k, limit)) + previous
    return AceMath.modular(residual, 0, alpha - 1)
  }

  private func readAllocation(_ r: inout AceBits) {
    for b in 0..<Self.bands { allocDelta[b] = 0; alloc[b] = 0 }
    let noncoded = readNumBands(&r, alpha: effBands + 1, k: 0, limit: 7, previous: effBands - prevCodedBands)
    codedBands = effBands - noncoded
    let remaining = r.left
    if codedBands == 0 {
      if remaining >= effBands * minGuaranteed { for b in 0..<effBands { alloc[b] = minGuaranteed } }
      // The guaranteed bits are lognorm refinement bits (the pseudo-code returns before computing
      // them, which would leave the refinement undefined).
      finishAllocation(&r)
      return
    }
    // The mid/side mono band count only exists for a stereo stream coding both channels.
    if stereo && codingMode == Self.kCodingFull {
      msMono = readNumBands(&r, alpha: effBands, k: 0, limit: 7, previous: prevMsMono)
    }
    readStereoFlags(&r)
    allocModel = r.uniform(6)
    var chooseBasic = false
    switch allocModel {
    case 0, 1, 2:
      readAllocParameter(&r)
      readAllocDelta(&r)
    case 3:
      readAllocParameter(&r)
    case 4:
      allocParameter = 10
    default:
      chooseBasic = r.bool()
      if chooseBasic { readAllocParameter(&r) }
    }
    var adjustments = [Int](repeating: 0, count: Self.bands)
    switch allocModel {
    case 1:
      adjustments = allocDelta
      _ = allocationModel(remaining, adjustments, &alloc)
    case 2:
      adjustments = adjustmentsFromLognorms()
      for b in 0..<effBands {
        if adjustments[b] > bitsStep(b) { adjustments[b] -= bitsStep(b) }
        adjustments[b] += allocDelta[b]
      }
      _ = allocationModel(remaining, adjustments, &alloc)
    case 0:
      adjustments = adjustmentsFromLognorms()
      for b in 0..<effBands { adjustments[b] = max(0, adjustments[b] + allocDelta[b]) }
      _ = allocationModel(remaining, adjustments, &alloc)
    case 3:
      adjustments = adjustmentsFromLognorms()
      var cost = 0
      for b in 0..<codedBands {
        let step = bitsStep(b)
        cost += 1 + (adjustments[b] > 0 ? (adjustments[b] + step / 2) / step : 0)
      }
      var reference = [Int](repeating: 0, count: Self.bands)
      _ = allocationModel(remaining - cost, adjustments, &reference)
      readAllocDiffSteps(&r, referenceBands: codedBands, reference: reference, referenceGuaranteed: minGuaranteed)
    case 4:
      if predictive {
        readAllocDiffSteps(&r, referenceBands: prevCodedBands, reference: prevAlloc,
                           referenceGuaranteed: prevMinGuaranteed)
      } else {
        readAllocDiffSteps(&r, referenceBands: 0, reference: [Int](repeating: 0, count: Self.bands),
                           referenceGuaranteed: 0)
      }
    default:
      let estimate = [60, 72][min(neff, 2) - 1]
      var foundation = [Int](repeating: 0, count: Self.bands)
      if chooseBasic { _ = allocationModel(remaining - estimate, [Int](repeating: 0, count: Self.bands), &foundation) }
      allocationFromFoundation(&r, basic: chooseBasic, foundation: foundation)
    }
    finishAllocation(&r)
  }

  private func finishAllocation(_ r: inout AceBits) {
    firstRefinementAllocation()
    var total = 0
    for b in 0..<effBands { total += alloc[b] + neff * firstRefinement[b] }
    unallocated = totalBits - total
  }

  private func readAllocParameter(_ r: inout AceBits) {
    if !predictive {
      allocParameter = r.unary(11)
    } else {
      allocParameter = AceMath.centerMap(11, min(prevAllocParameter, 10), r.uniform(11))
    }
  }

  private func readAllocDelta(_ r: inout AceBits) {
    var head = 0
    if allocModel == 0 {
      head = r.bool() ? 0 : r.uniform(effBands) + 1
    } else {
      head = r.uniform(effBands + 1)
    }
    for band in 0..<min(head, effBands) {
      let steps = r.unary(stepsBand(band) + 1)
      allocDelta[band] = steps * bitsStep(band)
    }
  }

  private func readStereoFlags(_ r: inout AceBits) {
    guard stereo else { return }
    let nonMono = effBands - msMono
    for b in nonMono..<effBands { stereoFlag[b] = Self.stereoMidSideMono }
    guard codingMode == Self.kCodingFull else { return }
    var hasLeftRight = false
    if r.bool() {
      let ms = r.bool()
      for b in 0..<nonMono { stereoFlag[b] = ms ? Self.stereoMidSide : Self.stereoLeftRight }
      hasLeftRight = !ms
    } else {
      for b in 0..<nonMono {
        let ms = r.bool()
        stereoFlag[b] = ms ? Self.stereoMidSide : Self.stereoLeftRight
        if !ms { hasLeftRight = true }
      }
    }
    let regions = nonMono == 0 ? 0 : Self.region(nonMono - 1) + 1
    lrMode = [0, 0, 0]
    guard hasLeftRight else { return }
    if r.bool() { return } // every region 50/50
    let perRegion = [4, 8, max(effBands - 12, 0)]
    var band = 0
    for region in 0..<regions {
      var includes = false
      for _ in 0..<perRegion[region] {
        if band < Self.bands, stereoFlag[band] == Self.stereoLeftRight { includes = true }
        band += 1
      }
      if includes {
        var mode = r.uint(1)
        if mode == 1 { mode = r.uint(2) + 1 }
        lrMode[region] = mode
      }
    }
  }

  private static func region(_ band: Int) -> Int { band < 4 ? 0 : band < 12 ? 1 : 2 }

  /// do_allocation_model: a 13-step bisection over the first-bin allocation (BAFP).
  private func allocationModel(_ available: Int, _ adjustments: [Int], _ out: inout [Int]) -> Int {
    var low = 0, high = 8 << 10
    for _ in 0..<13 {
      let mid = (low + high) / 2
      if allocationStep(mid, adjustments, &out) > available { high = mid } else { low = mid }
    }
    return allocationStep(low, adjustments, &out)
  }

  private func allocationStep(_ first: Int, _ adjustments: [Int], _ out: inout [Int]) -> Int {
    for b in 0..<Self.bands { out[b] = 0 }
    let slope = DtsUhdTables.allocationSlope[min(allocParameter, 20)]
    for band in 0..<codedBands {
      var perBin = first - band * slope - (band > 19 ? 1 << 10 : 0)
      perBin = max(perBin, 0)
      var bits = cfg.sizes[band] * channels * perBin + (first > 0 ? adjustments[band] << 10 : 0)
      bits = min(allocMax[band] << 10, max(minGuaranteed << 10, bits))
      out[band] = bits >> 10
    }
    var last = -1
    for band in stride(from: codedBands - 1, through: 0, by: -1) where out[band] >= allocMin[band] {
      last = band
      break
    }
    if last >= 0 { for band in 0...last { out[band] = max(out[band], allocMin[band]) } }
    for band in (last + 1)..<max(codedBands, last + 1) { out[band] = minGuaranteed }
    var total = 0
    for band in 0..<effBands { total += out[band] }
    return total
  }

  /// compute_adjustments_from_lognorms with compute_unmasked_levels, which TS 103 491 calls
  /// (Table 9-63: adjustment = unmasked_level[band] × bins, capped at alloc_max and pro-rated to
  /// half the stream's bits) but does not define. The decoder's model of it: each band's per-bin level
  /// (log2 of its RMS) above a floor 8 below the loudest band, halved, as bits per bin. The levels
  /// are not in the bitstream, so a stream encoded with another function allocates bits
  /// differently in models 0, 2 and 3 and those frames' bands decode misallocated; without a
  /// definition in any published part this cannot be made exact.
  private func adjustmentsFromLognorms() -> [Int] {
    var level = [Int](repeating: 0, count: Self.bands)
    var peak = Int.min
    for band in 0..<effBands {
      var l = Self.minusInfinity
      for ch in firstCh...lastCh { l = max(l, lognorm[ch][band]) }
      level[band] = l - (cfg.logSizes[band] << 6) / 2
      peak = max(peak, level[band])
    }
    var adjustments = [Int](repeating: 0, count: Self.bands)
    var total = 0
    for band in 0..<effBands {
      let unmasked = max(0, level[band] - peak + (8 << 10)) / 2
      let bins = channels * cfg.sizes[band]
      let bits = min((unmasked * bins) >> 10, allocMax[band])
      adjustments[band] = bits
      total += bits
    }
    let cap = max((totalBits - 60) / 2, 0)
    if total > cap, total > 0 {
      for band in 0..<effBands where adjustments[band] > 0 { adjustments[band] = adjustments[band] * cap / total }
    }
    return adjustments
  }

  private func readAllocDiffSteps(_ r: inout AceBits, referenceBands: Int, reference: [Int], referenceGuaranteed: Int) {
    var ref1 = [Int](repeating: 0, count: Self.bands)
    var maxima = [Int](repeating: 0, count: Self.bands)
    for b in 0..<effBands {
      ref1[b] = reference[b] >= referenceGuaranteed ? reference[b] - referenceGuaranteed : 0
      maxima[b] = max(allocMax[b] - minGuaranteed, 0)
    }
    // Delta ranges: down to the reference (negative) and up to the maximum, in steps.
    var dmin = [Int](repeating: 0, count: Self.bands), dmax = dmin
    var maxAlpha = 0
    for b in 0..<codedBands {
      var ref = b < referenceBands ? ref1[b] : 0
      if ref > maxima[b] { ref = maxima[b]; ref1[b] = ref }
      let step = bitsStep(b)
      dmax[b] = (maxima[b] - ref + step - 1) / step
      dmin[b] = -((ref + step - 1) / step)
      maxAlpha = max(maxAlpha, dmax[b] - dmin[b] + 1)
    }
    let k = r.unary(AceMath.numBits(maxAlpha - 1))
    for b in 0..<codedBands {
      let alpha = dmax[b] - dmin[b] + 1
      let mapped = AceMath.centerMap(alpha, -dmin[b], r.golomb(alpha, k))
      let delta = mapped + dmin[b]
      let ref = b < referenceBands ? ref1[b] : 0
      alloc[b] = min(max(ref + bitsStep(b) * delta, 0), maxima[b]) + minGuaranteed
    }
  }

  private func allocationFromFoundation(_ r: inout AceBits, basic: Bool, foundation: [Int]) {
    let q = r.unary(7)
    for b in 0..<Self.bands { alloc[b] = 0 }
    var alphas = [Int](repeating: 1, count: Self.bands)
    var alpha = 0
    for b in 0..<codedBands {
      alphas[b] = (allocMax[b] >> q) + 1
      alpha = max(alpha, alphas[b])
    }
    let k = r.uniform(alpha)
    for b in 0..<codedBands {
      if basic {
        let delta = AceMath.negativeRice(r.golomb(alphas[b], k))
        alloc[b] = AceMath.modular(foundation[b] / (1 << q) + delta, 0, alphas[b] - 1) << q
      } else {
        alloc[b] = r.golomb(alphas[b], k) << q
      }
    }
  }

  private func firstRefinementAllocation() {
    var carry = 0
    for band in 0..<codedBands {
      let size = cfg.sizes[band]
      let total = alloc[band] + carry
      let bandAllocation = min(total, allocMax[band])
      var remainder = total - bandAllocation
      let bins = size * channels
      var tentative = (bandAllocation << 10) + bins * cfg.refinementDelta[band]
      if tentative < (3 * bins) << 10 {
        let multiplier = tentative < (2 * bins) << 10 ? 2 : 1
        tentative += DtsUhdTables.refinementBoost[band] * multiplier * multiplier
      }
      var refinement = (((tentative + (bins << 9)) << 10) / (bins << 10)) >> 10
      refinement = max(refinement, 0)
      if refinement * channels > bandAllocation { refinement = bandAllocation / channels }
      refinement = min(refinement, 8)
      firstRefinement[band] = refinement
      // Refinement bits are spent once per effective channel.
      alloc[band] = max(alloc[band] - refinement * neff, 0)
      if remainder > 0 {
        let increase = min(8 - refinement, remainder / channels)
        firstRefinement[band] += increase
        remainder -= increase * channels
      }
      carry = remainder
    }
    for band in codedBands..<effBands {
      firstRefinement[band] = alloc[band] / neff
      alloc[band] = 0
    }
  }

  // MARK: Band reconstruction (9.10.2, 9.10.3)

  private func readAllBands(_ r: inout AceBits) {
    var running = unallocated
    var savedTotal = 0
    spectrum.withUnsafeMutableBufferPointer { spec in
      scratch.withUnsafeMutableBufferPointer { tmp in
        let s = spec.baseAddress!, t = tmp.baseAddress!
        for band in 0..<effBands {
          let before = r.used
          let remaining = max(totalBits - before - savedTotal, 0)
          var allocated = 0
          if band < codedBands {
            let current = Self.distribute(running, codedBands - band)
            allocated = max(0, min(remaining, alloc[band] + current))
          }
          let type = stereo ? stereoFlag[band] : 0
          switch type {
          case Self.stereoLeftRight:
            var left = allocated, right = 0
            if codingMode == Self.kCodingRight {
              left = 0; right = allocated
            } else if codingMode == Self.kCodingFull {
              let mode = lrMode[Self.region(band)]
              let params = [(1, 2, 1), (6, 10, 5), (6, 10, 5), (3, 4, 2), (3, 4, 2)][mode]
              let largerLeft = mode == 0 ? lognorm[0][band] >= lognorm[1][band] : (mode == 1 || mode == 3)
              let larger = (params.0 * allocated + params.2) / params.1
              left = largerLeft ? larger : allocated - larger
              right = allocated - left
            }
            let spent = readBandMono(&r, band, left, remaining, s, t)
            _ = readBandMono(&r, band, right, max(remaining - spent, 0), s + 1024, t)
          case Self.stereoMidSide, Self.stereoMidSideMono:
            readBandMidSide(&r, band, allocated, remaining, s, t)
          default:
            _ = readBandMono(&r, band, allocated, remaining, s, t)
          }
          let used = r.used - before
          running += alloc[band] - used
          let unused = allocated - used
          let saved = highres && unused > 0 && running >= neff ? 1 : 0
          savedLate[band] = saved
          running -= saved * neff
          savedTotal += saved * neff
        }
      }
    }
  }

  private static func distribute(_ balance: Int, _ distance: Int) -> Int {
    if distance > 4 {
      let magnitude = (abs(balance) * 7) >> 5 // RBFP 7/32 × balance
      return balance < 0 ? -magnitude : magnitude
    }
    return balance / distance
  }

  private func readBandMono(_ r: inout AceBits, _ band: Int, _ allocated: Int, _ remaining: Int,
                            _ s: UnsafeMutablePointer<Float>, _ t: UnsafeMutablePointer<Float>) -> Int {
    let start = cfg.boundaries[band], size = cfg.sizes[band]
    let spent = readSplitVector(&r, allocated, remaining, size, bandBlocks[band], 0, 1, s + start, cfg.logSizes[band])
    reshapeBand(start, start + size, bandBlocks[band], isShort ? 8 : 1, s + start, t)
    return spent
  }

  private func readBandMidSide(_ r: inout AceBits, _ band: Int, _ allocatedIn: Int, _ remaining: Int,
                               _ s: UnsafeMutablePointer<Float>, _ t: UnsafeMutablePointer<Float>) {
    let start = cfg.boundaries[band], size = cfg.sizes[band]
    let allocated = min(allocatedIn, remaining)
    // The mid and side bands as the two halves of one vector of 2N (log2 N + 1).
    let split = splitParameters(&r, allocated, 2 * size, cfg.logSizes[band] + 16)
    var bitsM = split.bits1, bitsS = split.bits2
    var left = remaining - split.spent
    let mid = s + start, side = s + 1024 + start
    if bitsM >= bitsS {
      let spent = readBandMono(&r, band, bitsM, left, s, t)
      left -= spent
      if bitsM - spent > 3 && !split.final { bitsS += bitsM - spent - 3 }
      _ = readBandMono(&r, band, bitsS, max(left, 0), s + 1024, t)
    } else {
      let spent = readBandMono(&r, band, bitsS, left, s + 1024, t)
      left -= spent
      if bitsS - spent > 3 && !split.final { bitsM += bitsS - spent - 3 }
      _ = readBandMono(&r, band, bitsM, max(left, 0), s, t)
    }
    // To left / right, each normalized (the per-channel lognorms scale them later).
    for n in 0..<size {
      let m = split.norm1 * mid[n], d = split.norm2 * side[n]
      mid[n] = m + d
      side[n] = m - d
    }
    Self.normalize(mid, size, 1)
    Self.normalize(side, size, 1)
  }

  // MARK: Vector quantization (9.10.4)

  private func readSplitVector(_ r: inout AceBits, _ allocatedIn: Int, _ remainingIn: Int, _ n: Int, _ blocks: Int,
                               _ depth: Int, _ gain: Float, _ v: UnsafeMutablePointer<Float>, _ logN: Int) -> Int {
    let allocated = max(min(allocatedIn, remainingIn), 0)
    let maxDepth = 3 + (highres ? 1 : 0)
    let split = depth < maxDepth && n >= 4 && allocated > DtsUhdTables.maxBitsForN[n - 2]
    guard split else { return readNonsplitVector(&r, allocated, remainingIn, n, blocks, gain, v) }
    let n1 = (n + 1) >> 1, n2 = n - n1
    let childBlocks = (blocks + 1) >> 1
    let p = splitParameters(&r, allocated, n, logN)
    var remaining = remainingIn - p.spent
    var bits1 = p.bits1, bits2 = p.bits2
    var spent = 0
    if bits1 >= bits2 {
      spent = readSplitVector(&r, bits1, remaining, n1, childBlocks, depth + 1, gain * p.norm1, v, logN - 16)
      remaining -= spent
      if bits1 - spent > 3 && !p.final { bits2 += bits1 - spent - 3 }
      spent += readSplitVector(&r, bits2, remaining, n2, childBlocks, depth + 1, gain * p.norm2, v + n1, logN - 16)
    } else {
      spent = readSplitVector(&r, bits2, remaining, n2, childBlocks, depth + 1, gain * p.norm2, v + n1, logN - 16)
      remaining -= spent
      if bits2 - spent > 3 && !p.final { bits1 += bits2 - spent - 3 }
      spent += readSplitVector(&r, bits1, remaining, n1, childBlocks, depth + 1, gain * p.norm1, v, logN - 16)
    }
    return spent + p.spent
  }

  /// compute_split_parameters: the partition index and the bits and norms of the two halves.
  /// BETA_DEQUANT_TABLE holds beta = log2(norm1 / norm2) in Q11 (BQFP); the table's own comment
  /// gives index > q/2 as the negated entry at q − index.
  private func splitParameters(_ r: inout AceBits, _ allocated: Int, _ n: Int, _ logN: Int)
    -> (spent: Int, bits1: Int, bits2: Int, norm1: Float, norm2: Float, final: Bool) {
    let q = quantizationLevel(allocated, n, logN)
    let start = r.used
    let index = r.uniform(q + 1)
    let spent = r.used - start
    let bits = max(allocated - spent, 0)
    if index == 0 { return (spent, 0, bits, 0, 1, true) }
    if index >= q { return (spent, bits, 0, 1, 0, true) }
    let half = q / 2
    let intBeta = index <= half ? Self.beta(q, index) : -Self.beta(q, q - index)
    let delta = (-(n - 1) * intBeta + 1023) >> 11
    let term = pow(2, 2 * Float(intBeta) / 2048)
    let norm1 = (term / (1 + term)).squareRoot(), norm2 = (1 / (1 + term)).squareRoot()
    let bits1 = max(min(bits, (bits - delta + 1) / 2), 0)
    return (spent, bits1, bits - bits1, norm1, norm2, false)
  }

  private static let betaOffsets: [Int] = {
    var offsets: [Int] = []
    var o = 0
    for row in 0..<128 { offsets.append(o); o += row + 2 }
    return offsets
  }()

  private static func beta(_ q: Int, _ index: Int) -> Int {
    let row = min(max(q / 2 - 1, 0), 127)
    let i = min(index, row + 1)
    return Int(DtsUhdTables.betaDequant[betaOffsets[row] + i])
  }

  /// compute_quant_level (LBFP, Q4): 2^min(bits / (N − 1) + log2(N)/2 − 1, bits − 2), rounded up to
  /// an even level, 1 below 2^0.5 and 256 above 2^8.
  private func quantizationLevel(_ bits: Int, _ n: Int, _ logN: Int) -> Int {
    guard n > 1 else { return 1 }
    let e0 = ((bits << 4) + ((logN / 2) - 16) * (n - 1)) / (n - 1)
    let e1 = (bits - 2) << 4
    let e = min(e0, e1)
    if e < 8 { return 1 }
    if e > 128 { return 256 }
    let level = AceMath.exp2(e, 4) >> 4
    return (level + 1) & ~1
  }

  private func readNonsplitVector(_ r: inout AceBits, _ allocated: Int, _ remaining: Int, _ n: Int, _ blocks: Int,
                                  _ gain: Float, _ v: UnsafeMutablePointer<Float>) -> Int {
    let start = r.used
    let k = bestK(allocated, max(remaining, 0), n)
    let alpha = AceMath.pyramid(n, k)
    let index = alpha > UInt64(Int.max) ? 0 : r.uniform(Int(alpha))
    unsignedPyramid(index, n, k, v)
    for i in 0..<n where v[i] != 0 { if r.bool() { v[i] = -v[i] } }
    recondition(n, k, blocks, v)
    if k == 0 {
      if shf { for i in 0..<n { v[i] = noise.sign() } } else { for i in 0..<n { v[i] = 0 } }
    }
    Self.normalize(v, n, gain)
    return r.used - start
  }

  private func unsignedPyramid(_ indexIn: Int, _ count: Int, _ kIn: Int, _ v: UnsafeMutablePointer<Float>) {
    var index = UInt64(max(indexIn, 0)), n = count, k = kIn, pos = 0
    while n > 1 && k > 0 {
      var j = k - 1
      while j >= 0 && index < AceMath.pyramid(n, j) { j -= 1 }
      v[pos] = Float(k - j - 1)
      if j >= 0 { index -= AceMath.pyramid(n, j) }
      k = j + 1
      n -= 1
      pos += 1
    }
    if n == 1 {
      v[pos] = Float(k)
    } else {
      for i in pos..<count { v[i] = 0 }
    }
  }

  /// get_best_k_for_n: the K whose signed pyramid code fits the allocation (and never the stream).
  private func bestK(_ allocatedIn: Int, _ remaining: Int, _ n: Int) -> Int {
    var allocated = min(allocatedIn, remaining)
    guard allocated >= 2, n >= 2, n <= 208 else { return 0 }
    var maxK = DtsUhdTables.maxKForN[n - 1]
    if !highres && maxK > 128 { maxK = 128 }
    let maxBits: Int
    if !highres && n < 7 {
      maxBits = [10, 17, 23, 29, 35][n - 2]
    } else if n < 6 {
      maxBits = DtsUhdTables.maxBitsForN[n - 2]
    } else {
      maxBits = 32 + min(n, maxK)
    }
    allocated = min(allocated, maxBits)
    let c0 = DtsUhdTables.kEstimation[(n - 2) * 2], c1 = DtsUhdTables.kEstimation[(n - 2) * 2 + 1]
    let exponent = (allocated << 9) / (n - 1)
    var term = AceMath.exp2(exponent & 511, 9) * c1
    let shift = (exponent >> 9) - 9
    term = shift >= 0 ? term << min(shift, 40) : term >> min(-shift, 62)
    var k = (term - c0 + 255) >> 9
    k = min(max(k, 1), maxK)
    let gap = remaining - allocated
    if gap < 8 {
      var mayExceed = true
      if allocated >= 6 {
        if gap > (78 * allocated + 993 + 256) >> 9 { mayExceed = false }
      } else if n <= 7 {
        if gap > (n - 1) / 2 { mayExceed = false }
      }
      if mayExceed {
        var signs = min(n, k)
        if signs >= remaining {
          k = remaining - 1
          signs = k
        }
        let indexBits = remaining - signs
        if indexBits < 32 {
          var complement: UInt64 = indexBits <= 0 ? 0xFFFF_FFFF : ~(UInt64(0xFFFF_FFFF) >> UInt64(32 - indexBits)) & 0xFFFF_FFFF
          while k > n && (AceMath.pyramid(n, k) &- 1) & complement != 0 { k -= 1 }
          while k > 0 && (AceMath.pyramid(n, k) &- 1) & complement != 0 {
            k -= 1
            complement = (complement << 1) & 0xFFFF_FFFF
          }
        }
      }
    }
    return max(k, 0)
  }

  /// recondition (9.10.4.7): spreads a few pulses per time slot with a 4 × 4 rotation. The sigma
  /// formula is missing an operator in the standard; it is RECONDITIONING_TABLE[level] scaled by
  /// exp(−3 (K/N)^0.73) (fewer pulses, more spreading).
  private func recondition(_ n: Int, _ k: Int, _ blocks: Int, _ v: UnsafeMutablePointer<Float>) {
    guard 2 * k < blocks, reconditioning > 0, k > 0, blocks > 0 else { return }
    let table: [Float] = [0, 0.36, 0.47, 0.75]
    let sigma = table[reconditioning] * exp(-3 * pow(Float(k) / Float(n), 0.73))
    let perBlock = n / blocks
    let segments = perBlock / 4
    guard segments > 0 else { return }
    let a = cos(sigma * .pi / 4), b = sin(sigma * .pi / 4), d = sin(sigma * .pi / 2)
    let div = (a * a + 2 * b * b + d * d).squareRoot()
    let m: [Float] = [a, -b, b, -d, b, a, d, b, -b, -d, a, b, d, -b, -b, a].map { $0 / div }
    func apply(_ p: UnsafeMutablePointer<Float>) {
      let x0 = p[0], x1 = p[1], x2 = p[2], x3 = p[3]
      for row in 0..<4 {
        p[row] = m[row * 4] * x0 + m[row * 4 + 1] * x1 + m[row * 4 + 2] * x2 + m[row * 4 + 3] * x3
      }
    }
    var tmp = [Float](repeating: 0, count: perBlock)
    for blk in 0..<blocks {
      let base = v + blk * perBlock
      if perBlock % 4 != 0 {
        for seg in 0..<segments { apply(base + seg * 4) }
        for i in 0..<(perBlock / 2) {
          let x = base[i]; base[i] = base[perBlock - 1 - i]; base[perBlock - 1 - i] = x
        }
      }
      for seg in 0..<segments { apply(base + seg * 4) }
      // De-interleave the 4-sample segments (a transpose of segments × 4).
      let cols = segments
      for row in 0..<4 { for col in 0..<cols { tmp[row * cols + col] = base[col * 4 + row] } }
      for i in 0..<(4 * cols) { base[i] = tmp[i] }
    }
  }

  private static func normalize(_ v: UnsafeMutablePointer<Float>, _ n: Int, _ gain: Float) {
    var energy: Float = 0
    vDSP_svesq(v, 1, &energy, vDSP_Length(n))
    guard energy > 0 else { return }
    var factor = gain / energy.squareRoot()
    vDSP_vsmul(v, 1, &factor, v, 1, vDSP_Length(n))
  }

  /// reshape_band: the band's [old] time slots to [new] (both at the band's place in a frame of
  /// 1 024 coefficients) through the Walsh transform of each slot.
  private func reshapeBand(_ start: Int, _ end: Int, _ old: Int, _ new: Int, _ v: UnsafeMutablePointer<Float>,
                           _ t: UnsafeMutablePointer<Float>) {
    guard old != new, old > 0, new > 0 else { return }
    frameBuffer.withUnsafeMutableBufferPointer { fb in
      let frame = fb.baseAddress!
      for i in 0..<1024 { frame[i] = 0 }
      func layout(_ blocks: Int) -> (start: Int, count: Int, block: Int) {
        let s = start / blocks
        return (s, end / blocks - s, 1024 / blocks)
      }
      let a = layout(old)
      for blk in 0..<old {
        for i in 0..<a.count { frame[blk * a.block + a.start + i] = v[blk * a.count + i] }
      }
      for blk in 0..<old { AceTransforms.shared.walsh(frame + blk * a.block, n: a.block, scratch: t) }
      let b = layout(new)
      for blk in 0..<new { AceTransforms.shared.walsh(frame + blk * b.block, n: b.block, scratch: t) }
      for blk in 0..<new {
        for i in 0..<b.count { v[blk * b.count + i] = frame[blk * b.block + b.start + i] }
      }
    }
  }

  /// do_temporal_hole_fill (informative): all-zero short blocks of a band get noise at a level
  /// below the band norm, then the band is renormalized.
  private func temporalHoleFill() {
    guard isShort, thf else { return }
    for ch in firstCh...lastCh {
      for band in 0..<effBands {
        let ln = lognorm[ch][band]
        guard ln > Self.minusInfinity else { continue }
        let norm = exp2(Float(ln) / 1024)
        let size = cfg.sizes[band], perBlock = size / 8
        guard perBlock > 0 else { continue }
        let bitsPerBin = Float(alloc[band]) / Float(size * neff)
        let level = norm * pow(2, -2 * bitsPerBin) / Float(size).squareRoot()
        let base = ch * 1024 + cfg.boundaries[band]
        var filled = false
        for blk in 0..<8 {
          let o = base + blk * perBlock
          if (0..<perBlock).allSatisfy({ spectrum[o + $0] == 0 }) {
            for i in 0..<perBlock { spectrum[o + i] = noise.sign() * level }
            filled = true
          }
        }
        if filled {
          spectrum.withUnsafeMutableBufferPointer { Self.normalize($0.baseAddress! + base, size, norm) }
        }
      }
    }
  }

  // MARK: Synthesis (9.10.5 to 9.10.8)

  /// The inverse MDCT of this frame, which completes the previous frame; then the previous
  /// frame's long term synthesis and de-emphasis.
  private func synthesize(frameDuration: Int, deemphasis: Bool) {
    let length = 1024
    let nCurr = isShort ? 128 : 1024
    let nPrev = pendingShort ? 128 : 1024
    let k = min(nPrev, nCurr)
    let boundary = AceTransforms.shared.window(nCurr, k)
    let inner = AceTransforms.shared.window(nCurr, nCurr)
    for ch in 0..<channels {
      spectrum.withUnsafeMutableBufferPointer { spec in
        scratch.withUnsafeMutableBufferPointer { tmp in
          pending[ch].withUnsafeMutableBufferPointer { prev in
            let curr = spec.baseAddress! + ch * 1024, t = tmp.baseAddress!
            for blk in 0..<(length / nCurr) { AceTransforms.shared.idct4(curr + blk * nCurr, n: nCurr, scratch: t) }
            // Frame boundary: the previous frame's tail and this frame's head.
            let half = nCurr / 2
            for i in 0..<half {
              t[i] = prev[length - half + i]
              t[half + i] = curr[i]
            }
            Self.butterfly(t, nCurr, boundary)
            for i in 0..<half {
              prev[length - half + i] = t[i]
              curr[i] = t[half + i]
            }
            // Block boundaries inside this frame.
            if nCurr < length {
              for blk in 1..<(length / nCurr) { Self.butterfly(curr + blk * nCurr - half, nCurr, inner) }
            }
          }
        }
      }
    }
    // The previous frame is complete: long term synthesis, de-emphasis, output.
    for ch in 0..<channels {
      longTermSynthesis(ch)
      output[ch] = pending[ch]
      for i in 0..<length { history[ch][i] = pending[ch][i] }
      if pendingDeemphasis {
        var state = deemphasisState[ch]
        for i in 0..<length {
          output[ch][i] += state
          state = 0.85 * output[ch][i]
        }
        deemphasisState[ch] = state
      } else {
        deemphasisState[ch] = 0
      }
      for i in 0..<length { pending[ch][i] = spectrum[ch * 1024 + i] }
    }
    olderLag = pendingLag
    olderGains = pendingGains
    pendingLag = lag
    pendingGains = gains
    pendingShort = isShort
    pendingDeemphasis = deemphasis
  }

  private static func butterfly(_ v: UnsafeMutablePointer<Float>, _ n: Int, _ w: [Float]) {
    for i in 0..<(n / 2) {
      let a = v[i], b = v[n - 1 - i]
      v[i] = w[n - 1 - i] * a - w[i] * b
      v[n - 1 - i] = w[i] * a + w[n - 1 - i] * b
    }
  }

  /// do_longterm_synthesis on the frame being completed ([pending]) with its parameters, faded in
  /// from the frame before's over 102 samples; history is the frame before's output. The filter
  /// taps are the samples lag ± 0…2 before each sample (the pseudo-code's buffer indexes omit i).
  private func longTermSynthesis(_ ch: Int) {
    let currLag = pendingLag, prevLag = olderLag
    let curr = pendingGains, prev = olderGains
    guard (currLag > 0 && curr != [0, 0, 0]) || (prevLag > 0 && prev != [0, 0, 0]) else { return }
    let range = 1024
    var buffer = [Float](repeating: 0, count: 2 * range + 4)
    for i in 0..<range { buffer[i] = history[ch][i] }
    for i in 0..<range { buffer[range + i] = pending[ch][i] }
    var alpha: Float = 2
    if prevLag == currLag {
      let diff = abs(curr[0] - prev[0])
      alpha = diff < 0.25 ? 1.75 : diff < 0.5 ? 2 : 2.5
    }
    for i in 0..<range {
      var wCurr: Float = 1, wPrev: Float = 0
      if i < 102 {
        wCurr = pow(sin(Float.pi / 2 * (Float(i) + 0.5) / 102), alpha)
        wPrev = 1 - wCurr
      }
      let n = range + i
      var add: Float = 0
      if prevLag >= 3, wPrev > 0 {
        let c = n - prevLag
        add += wPrev * ((buffer[c - 2] + buffer[c + 2]) * prev[2] + (buffer[c - 1] + buffer[c + 1]) * prev[1]
                        + buffer[c] * prev[0])
      }
      if currLag >= 3 {
        let c = n - currLag
        add += wCurr * ((buffer[c - 2] + buffer[c + 2]) * curr[2] + (buffer[c - 1] + buffer[c + 1]) * curr[1]
                        + buffer[c] * curr[0])
      }
      buffer[n] += add
    }
    for i in 0..<range { pending[ch][i] = buffer[range + i] }
  }
}
