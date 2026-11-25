// OWNER: NAT-04
//
// Dovo's own Cook decoder (RealAudio G2 / RealAudio 8; docs/v1.2/player/NATIVE_ENGINE.md,
// RealMedia). A frame holds one or more channel groups (mono, two independent channels, a joint
// stereo pair, or, in multichannel streams, a group per channel pair with its own size), each:
//
// - scrambled with a fixed 32-bit key and read as a bit stream;
// - a gain profile (eight segments) that shapes the next output block;
// - an envelope: per 20-coefficient band a quantiser in half-step (√2) units, coded as
//   differences;
// - a bit allocation derived from the envelope and the bits left (a category per band, adjusted
//   by the stream's vector count), then per band the coefficients as vector codes with signs, or
//   noise at the category's level where no bits are spent;
// - for joint stereo, the low bands of both channels interleaved and the high bands of one
//   signal with per-region coupling gains that split it into left and right;
// - the inverse lapped transform: an inverse MDCT, a sine window, overlap with the last block and
//   the gain profile applied as smooth or stepped multipliers.
//
// The first two frames after a start or a seek only fill the overlap and produce no audio.

import CoreMedia
import Foundation

final class CookDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  var preRollNs: Int64 { Int64(2 * samples) * 1_000_000_000 / Int64(max(1, sampleRate)) }

  private static let bandSize = 20
  private static let scramble: [UInt8] = [0x37, 0xC5, 0x11, 0xF2]

  /// One channel group of a frame.
  private final class Group {
    var channels = 1
    var joint = false
    var subbands = 0
    var jointStart = 0
    var couplingBits = 0
    var totalSubbands = 0
    var vectorBits = 5
    /// The group's two channels are coded one after the other, each in half the bytes.
    var halves = false
    var firstChannel = 0
    var size = 0
    var coupling: CookCode?
    /// Overlap of each channel and the gain profiles: this frame's and the last one's.
    var overlap: [[Float]] = []
    var gains: [[Int]] = [[Int](repeating: 0, count: 9), [Int](repeating: 0, count: 9)]
    var lastGains: [[Int]] = [[Int](repeating: 0, count: 9), [Int](repeating: 0, count: 9)]
  }

  private let groups: [Group]
  private let samples: Int
  private let frameBytes: Int
  private let mdct: NativeMdct
  private let window: [Float]
  private let smoothGains: [Float]
  private var framesToSkip = 2
  private var random: UInt32 = 0x1234_5678

  // Work buffers.
  private var coefficients = [[Float]](repeating: [Float](repeating: 0, count: 1060), count: 2)
  private var joint = [Float](repeating: 0, count: 1060)
  private var timeBuffer: [Float]
  private var output: [Float]

  private static let envelopeCodes: [CookCode] = (0..<13).map {
    CookCode(lengths: CookTables.envelopeLengths[$0], symbols: CookTables.envelopeSymbols[$0].map(Int.init))
  }
  private static let vectorCodes: [CookCode] = (0..<7).map {
    CookCode(lengths: CookTables.vectorLengths[$0], symbols: CookTables.vectorSymbols[$0].map(Int.init))
  }

  init?(header: RealAudioHeader) {
    let config = [UInt8](header.config)
    let channelCount = header.channels
    guard channelCount > 0, channelCount <= 8, header.sampleRate > 0, header.subPacketSize > 0, config.count >= 8 else {
      return nil
    }
    frameBytes = header.subPacketSize
    var list: [Group] = []
    var mask: UInt32 = 0
    var offset = 0, used = 0, spc = 0
    while offset + 8 <= config.count, list.count < 5 {
      func be(_ at: Int, _ n: Int) -> Int {
        guard offset + at + n <= config.count else { return 0 }
        var v = 0
        for k in 0..<n { v = v << 8 | Int(config[offset + at + k]) }
        return v
      }
      let version = be(0, 4)
      let perFrame = be(4, 2)
      let g = Group()
      g.subbands = be(6, 2)
      g.jointStart = be(12, 2)
      g.couplingBits = be(14, 2)
      g.totalSubbands = g.subbands
      var groupSamples = perFrame / channelCount
      var step = 16
      switch version {
      case 0x0100_0001:
        guard channelCount == 1 else { return nil }
      case 0x0100_0002:
        if channelCount != 1 {
          g.channels = 2
          g.halves = true
        }
      case 0x0100_0003:
        guard channelCount == 2 else { return nil }
        if config.count - offset >= 16 {
          g.joint = true
          g.channels = 2
          g.totalSubbands = g.subbands + g.jointStart
        }
      case 0x0200_0000:
        let groupMask = UInt32(be(16, 4))
        mask |= groupMask
        step = 20
        if groupMask.nonzeroBitCount > 1 {
          g.joint = true
          g.channels = 2
          g.totalSubbands = g.subbands + g.jointStart
          groupSamples = perFrame >> 1
        } else {
          groupSamples = perFrame
        }
      default:
        return nil
      }
      if g.joint {
        if groupSamples > 256 { g.vectorBits = 6 }
        if groupSamples > 512 { g.vectorBits = 7 }
      }
      guard g.jointStart < 51, g.subbands > 0, g.subbands <= 50, g.totalSubbands <= 53,
            !g.joint || g.jointStart <= g.subbands,
            g.couplingBits <= 6, g.couplingBits >= (g.joint ? 2 : 0) else { return nil }
      if list.isEmpty { spc = groupSamples } else if groupSamples != spc { return nil }
      if g.joint { g.coupling = CookCode(lengths: CookTables.couplingLengths[g.couplingBits - 2],
                                         symbols: CookTables.couplingSymbols[g.couplingBits - 2].map(Int.init)) }
      g.firstChannel = used
      used += g.channels
      guard used <= channelCount else { return nil }
      list.append(g)
      offset += step
    }
    guard !list.isEmpty, [256, 512, 1024].contains(spc), mask == 0 || mask.nonzeroBitCount == used else { return nil }
    groups = list
    samples = spc
    channels = used
    sampleRate = Double(header.sampleRate)
    guard let mdct = NativeMdct(size: 2 * spc) else { return nil }
    self.mdct = mdct
    let scale = Float(sqrt(2.0 / Double(spc)))
    window = NativeMdct.sineWindow(spc).map { $0 * scale }
    let segment = spc / 8
    smoothGains = (0..<31).map { Float(pow(pow(2.0, Double($0 - 15)), 1.0 / Double(segment))) }
    timeBuffer = [Float](repeating: 0, count: 2 * spc)
    output = [Float](repeating: 0, count: spc * used)
    for g in list { g.overlap = [[Float]](repeating: [Float](repeating: 0, count: spc), count: g.channels) }
    guard let format = NativePcm.format(rate: Double(header.sampleRate), speakers: Self.speakers(mask: mask, count: used))
    else { return nil }
    outputFormat = format
  }

  /// Speakers in the order the groups write them: the stream's channel mask (WAVE order) when it
  /// has one, else mono, stereo or the default layouts.
  private static func speakers(mask: UInt32, count: Int) -> [NativeSpeaker] {
    let byBit: [NativeSpeaker] = [.left, .right, .center, .lfe, .leftSurround, .rightSurround, .leftCenter, .rightCenter,
                                  .centerSurround, .leftSurroundDirect, .rightSurroundDirect]
    if mask != 0 {
      let list = (0..<byBit.count).filter { mask & (1 << UInt32($0)) != 0 }.map { byBit[$0] }
      if list.count == count { return list }
    }
    switch count {
    case 1: return [.center]
    case 2: return [.left, .right]
    default: return Array([NativeSpeaker.left, .right, .center, .lfe, .leftSurround, .rightSurround, .rearSurroundLeft,
                           .rearSurroundRight].prefix(count))
    }
  }

  func reset() {
    framesToSkip = 2
    for g in groups {
      for c in 0..<g.overlap.count { for i in 0..<samples { g.overlap[c][i] = 0 } }
      for k in 0..<2 {
        for i in 0..<9 {
          g.gains[k][i] = 0
          g.lastGains[k][i] = 0
        }
      }
    }
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let bytes = [UInt8](packet)
    guard frameBytes > 0, bytes.count >= frameBytes else { return nil }
    var all: [Float] = []
    var start = 0
    let skippedBefore = framesToSkip
    while start + frameBytes <= bytes.count {
      if decodeFrame(Array(bytes[start..<(start + frameBytes)])) {
        if framesToSkip > 0 {
          framesToSkip -= 1
        } else {
          all.append(contentsOf: output)
        }
      }
      start += frameBytes
    }
    _ = skippedBefore
    guard !all.isEmpty else { return nil }
    return all.withUnsafeBufferPointer {
      NativePcm.sample($0, frames: all.count / channels, format: outputFormat, ptsNs: ptsNs)
    }
  }

  // MARK: - Frames

  private func decodeFrame(_ frame: [UInt8]) -> Bool {
    // The groups after the first state their sizes (in byte pairs) at the end of the frame.
    var sizes = [Int](repeating: 0, count: groups.count)
    sizes[0] = frameBytes
    for i in 1..<max(1, groups.count) where groups.count > 1 {
      sizes[i] = 2 * Int(frame[frameBytes - groups.count + i])
      sizes[0] -= sizes[i] + 1
      guard sizes[0] >= 0 else { return false }
    }
    var offset = 0
    for (i, g) in groups.enumerated() {
      g.size = sizes[i]
      guard offset + g.size <= frame.count, decodeGroup(g, Array(frame[offset..<(offset + g.size)])) else { return false }
      offset += g.size
    }
    return true
  }

  private func unscramble(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: bytes.count)
    for (k, b) in bytes.enumerated() { out[k] = b ^ Self.scramble[k & 3] }
    return out
  }

  private func decodeGroup(_ g: Group, _ data: [UInt8]) -> Bool {
    let channelBits = g.halves ? g.size * 8 / 2 : g.size * 8
    for c in 0..<2 { for i in 0..<1060 { coefficients[c][i] = 0 } }
    var reader = NativeBits(unscramble(data[0..<(channelBits / 8)]))
    readGains(&reader, into: 0, g)
    if g.joint {
      guard decodeJoint(&reader, g, bits: channelBits) else { return false }
    } else {
      guard decodeChannel(&reader, g, bits: channelBits, into: 0) else { return false }
      if g.channels == 2 {
        let half = g.size / 2
        var second = NativeBits(unscramble(data[half..<min(data.count, half + channelBits / 8)]))
        readGains(&second, into: 1, g)
        guard decodeChannel(&second, g, bits: channelBits, into: 1) else { return false }
      }
    }
    for c in 0..<g.channels {
      // A joint pair shares the first channel's gain profile.
      synthesize(c, g, profile: g.joint ? 0 : c)
    }
    return true
  }

  /// The gain profile: up to eight steps, each holding a gain (in powers of two) up to a segment.
  private func readGains(_ r: inout NativeBits, into k: Int, _ g: Group) {
    swap(&g.lastGains[k], &g.gains[k])
    var steps = 0
    while r.bitsLeft > 0, r.bit() { steps += 1 }
    var i = 0
    for _ in 0..<steps {
      let index = Int(r.read(3))
      let gain = r.bit() ? Int(r.read(4)) - 7 : -1
      while i <= index, i < 9 {
        g.gains[k][i] = gain
        i += 1
      }
    }
    while i <= 8 {
      g.gains[k][i] = 0
      i += 1
    }
  }

  // MARK: - Coefficients

  private func decodeJoint(_ r: inout NativeBits, _ g: Group, bits: Int) -> Bool {
    var coupling = [Int](repeating: 0, count: 20)
    let first = CookTables.couplingBand[g.jointStart], last = CookTables.couplingBand[g.subbands - 1]
    if first <= last {
      let coded = r.bit()
      for i in first...last {
        if coded {
          guard let v = g.coupling?.read(&r) else { return false }
          coupling[i] = v
        } else {
          let v = Int(r.read(g.couplingBits))
          guard v != (1 << g.couplingBits) - 1 else { return false }
          coupling[i] = v
        }
      }
    }
    for i in 0..<1060 { joint[i] = 0 }
    guard decodeSpectrum(&r, g, bits: bits, into: &joint) else { return false }
    let n = Self.bandSize
    // The low bands: both channels, band by band.
    for band in 0..<g.jointStart {
      for j in 0..<n {
        coefficients[0][band * n + j] = joint[band * 2 * n + j]
        coefficients[1][band * n + j] = joint[band * 2 * n + n + j]
      }
    }
    // The high bands: one signal and the coupling gains of its region.
    let gains = CookTables.couplingGains[g.couplingBits - 2]
    let top = (1 << g.couplingBits) - 1
    for band in g.jointStart..<g.subbands {
      let v = coupling[CookTables.couplingBand[band]]
      let left = gains[v + 1], right = gains[top - v]
      for j in 0..<n {
        let x = joint[(g.jointStart + band) * n + j]
        coefficients[0][band * n + j] = left * x
        coefficients[1][band * n + j] = right * x
      }
    }
    return true
  }

  private func decodeChannel(_ r: inout NativeBits, _ g: Group, bits: Int, into c: Int) -> Bool {
    decodeSpectrum(&r, g, bits: bits, into: &coefficients[c])
  }

  /// Envelope, bit allocation and the coefficients of every band.
  private func decodeSpectrum(_ r: inout NativeBits, _ g: Group, bits: Int, into out: inout [Float]) -> Bool {
    let total = g.totalSubbands
    var quant = [Int](repeating: 0, count: total)
    quant[0] = Int(r.read(6)) - 6
    for i in 1..<max(1, total) where total > 1 {
      var table = i
      if i >= g.jointStart * 2 {
        table -= g.jointStart
      } else {
        table = max(1, table / 2)
      }
      table = min(table, 13)
      guard let step = Self.envelopeCodes[table - 1].read(&r) else { return false }
      quant[i] = quant[i - 1] + step - 12
      guard abs(quant[i]) <= 63 else { return false }
    }
    let vectors = Int(r.read(g.vectorBits))
    var category = [Int](repeating: 0, count: total)
    var order = [Int](repeating: 0, count: 1 << g.vectorBits)
    allocate(g, quant: quant, bitsLeft: bits - r.position, category: &category, order: &order)
    for i in 0..<min(vectors, order.count) {
      let band = order[i]
      category[band] += 1
      if category[band] >= CookTables.noiseLevel.count { category[band] -= 1 }
    }
    guard !category.contains(where: { $0 > 7 }) else { return false }
    var index = [Int](repeating: 0, count: Self.bandSize)
    var sign = [Bool](repeating: false, count: Self.bandSize)
    var exhausted = false
    for band in 0..<total {
      var cat = category[band]
      if exhausted { cat = 7 }
      if cat < 7, !readVectors(&r, cat, bits: bits, index: &index, sign: &sign) {
        exhausted = true
        cat = 7
      }
      if cat >= 7 {
        for j in 0..<Self.bandSize {
          index[j] = 0
          sign[j] = false
        }
      }
      let scale = Float(pow(2.0, Double(quant[band]) / 2))
      let base = band * Self.bandSize
      for j in 0..<Self.bandSize {
        var v: Float
        if index[j] != 0 {
          v = CookTables.centroids[cat][index[j]]
          if sign[j] { v = -v }
        } else {
          // Bands (and coefficients) without bits are filled with noise at the category's level.
          v = CookTables.noiseLevel[cat]
          random = random &* 1_664_525 &+ 1_013_904_223
          if random & 0x8000_0000 == 0 { v = -v }
        }
        out[base + j] = v * scale
      }
    }
    return true
  }

  /// Reads one band's vector codes; false when the group's bits run out (the band and the ones
  /// after it then carry noise only).
  private func readVectors(_ r: inout NativeBits, _ cat: Int, bits: Int, index: inout [Int], sign: inout [Bool]) -> Bool {
    let per = CookTables.valuesPerVector[cat], radix = CookTables.largestIndex[cat] + 1
    var complete = true
    for i in 0..<CookTables.vectorsPerBand[cat] {
      var value = Self.vectorCodes[cat].read(&r) ?? 0
      if r.position > bits {
        value = 0
        complete = false
      }
      for j in stride(from: per - 1, through: 0, by: -1) {
        index[per * i + j] = value % radix
        value /= radix
      }
      for j in 0..<per {
        if index[per * i + j] != 0 {
          if r.position < bits {
            sign[per * i + j] = r.bit()
          } else {
            complete = false
            sign[per * i + j] = false
          }
        } else {
          sign[per * i + j] = false
        }
      }
    }
    return complete
  }

  /// The bit allocation: an offset that fits the envelope into the bits left, a category per
  /// band, and the order in which the stream's vector count raises categories.
  private func allocate(_ g: Group, quant: [Int], bitsLeft available: Int, category: inout [Int], order: inout [Int]) {
    let total = g.totalSubbands, slots = 1 << g.vectorBits
    var budget = available
    if budget > samples { budget = samples + (budget - samples) * 5 / 8 }
    func clip(_ v: Int) -> Int { max(0, min(7, v)) }
    var offset = -32
    var step = 32
    while step > 0 {
      var used = 0
      for i in 0..<total { used += CookTables.categoryBits[clip((step - quant[i] + offset) / 2)] }
      if used >= budget - 32 { offset += step }
      step /= 2
    }
    var up = [Int](repeating: 0, count: total), down = [Int](repeating: 0, count: total)
    var used = 0
    for i in 0..<total {
      let c = clip((offset - quant[i]) / 2)
      used += CookTables.categoryBits[c]
      up[i] = c
      down[i] = c
    }
    var high = used, low = used
    var queue = [Int](repeating: 0, count: 2 * slots)
    var tail = slots, head = slots
    for _ in 1..<slots {
      if high + low > 2 * budget {
        // Too many bits: coarsen the band that gains least.
        var best = -999_999, pick = -1
        for i in 0..<total where up[i] < 7 {
          let v = -2 * up[i] - quant[i] + offset
          if v >= best {
            best = v
            pick = i
          }
        }
        if pick < 0 { break }
        queue[tail] = pick
        tail += 1
        high -= CookTables.categoryBits[up[pick]] - CookTables.categoryBits[up[pick] + 1]
        up[pick] += 1
      } else {
        // Bits to spare: refine the band that gains most.
        var best = 999_999, pick = -1
        for i in 0..<total where down[i] > 0 {
          let v = -2 * down[i] - quant[i] + offset
          if v < best {
            best = v
            pick = i
          }
        }
        if pick < 0 { break }
        head -= 1
        queue[head] = pick
        low -= CookTables.categoryBits[down[pick]] - CookTables.categoryBits[down[pick] - 1]
        down[pick] -= 1
      }
    }
    for i in 0..<total { category[i] = down[i] }
    for i in 0..<(slots - 1) { order[i] = queue[head + i] }
  }

  // MARK: - Synthesis

  /// Inverse transform, window, overlap and gain profile of channel [c] into the output.
  private func synthesize(_ c: Int, _ g: Group, profile k: Int) {
    let n = samples
    coefficients[c].withUnsafeBufferPointer { input in
      timeBuffer.withUnsafeMutableBufferPointer { mdct.inverse(input.baseAddress!, $0.baseAddress!, scale: -1.0 / 32768) }
    }
    let current = g.gains[k], previous = g.lastGains[k]
    let lead = Float(pow(2.0, Double(current[0])))
    var block = [Float](repeating: 0, count: n)
    for i in 0..<n {
      block[i] = timeBuffer[n + i] * lead * window[i] - g.overlap[c][i] * window[n - 1 - i]
    }
    let segment = n / 8
    for s in 0..<8 where previous[s] != 0 || previous[s + 1] != 0 {
      var factor = Float(pow(2.0, Double(previous[s])))
      if previous[s] == previous[s + 1] {
        for i in 0..<segment { block[s * segment + i] *= factor }
      } else {
        let ratio = smoothGains[15 + previous[s + 1] - previous[s]]
        for i in 0..<segment {
          block[s * segment + i] *= factor
          factor *= ratio
        }
      }
    }
    for i in 0..<n { g.overlap[c][i] = timeBuffer[i] }
    let channel = g.firstChannel + c
    for i in 0..<n { output[i * channels + channel] = max(-1, min(1, block[i])) }
  }
}

/// A canonical prefix code: codes assigned in listed order, each the next value at its length.
struct CookCode {
  private var counts = [Int](repeating: 0, count: 33)
  private let symbols: [Int]

  init(lengths: [UInt8], symbols: [Int]) {
    // Listed in order of length, so the canonical walk below matches the listed codes.
    for l in lengths where l > 0 { counts[Int(l)] += 1 }
    self.symbols = symbols
  }

  func read(_ r: inout NativeBits) -> Int? {
    var code = 0, first = 0, index = 0
    for length in 1...32 {
      code |= Int(r.read(1))
      let count = counts[length]
      if code - first < count { return symbols[index + code - first] }
      index += count
      first = (first + count) << 1
      code <<= 1
      if index >= symbols.count { return nil }
    }
    return nil
  }
}
