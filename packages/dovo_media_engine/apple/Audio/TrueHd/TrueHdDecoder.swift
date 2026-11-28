// OWNER: NAT-06
//
// Dovo's own Dolby TrueHD (MLP) decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3b). TrueHD is
// lossless: each substream codes some channels as Huffman + LSB residuals, predicted by FIR/IIR
// filters, and a chain of primitive matrices turns the coded channels into a presentation (2.0,
// 5.1 or the 7.1 bed of an Atmos stream). This decoder decodes the substreams up to the fullest
// presentation it outputs (7.1 at most; Atmos object data in a later substream is skipped, so an
// Atmos stream plays as its 7.1 bed) and hands out Float32 PCM.
//
// Checked bit for bit against reference decodes with tool/native_codecs (lossless means exact).

import CoreMedia
import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

final class TrueHdDecoder: NativePcmDecoder {
  private(set) var sampleRate: Double = 48000
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription
  private var speakers: [NativeSpeaker]

  // Limits of the format.
  private static let maxChannels = 16
  private static let maxBlockSize = 160 * 16
  private static let maxMatrices = 16
  private static let maxFir = 8
  private static let maxIir = 4

  private struct Filter {
    var order = 0
    var shift = 0
    var coeff = [Int32](repeating: 0, count: 8)
    var state = [Int32](repeating: 0, count: 8)
  }

  private struct Channel {
    var fir = Filter()
    var iir = Filter()
    var huffOffset: Int32 = 0
    var signHuffOffset: Int32 = 0
    var codebook = 0
    var huffLsbs = 24
  }

  /// One substream's decoding state.
  private struct Substream {
    var restartSeen = false
    /// The channels it codes: min channel up to max channel. A substream may code none (min one
    /// above max) and still carry a presentation: its own matrices, noise, bypassed LSBs and
    /// output shifts over the channels the substreams below it decoded (a mono presentation
    /// made from a 2-channel substream).
    var minChannel = 0
    var maxChannel = 0
    var channelRange: Range<Int> { minChannel..<(maxChannel + 1) }
    /// The channels the substream codes (from its last restart header; kept across seeks).
    var codedChannels: UInt32 = 0
    var maxMatrixChannel = 0
    var noiseType = false
    /// The matrix noise generator: its shift and running 23-bit seed (from the restart header).
    var noiseShift = 0
    var noiseSeed: UInt32 = 0
    var chAssign = [Int](repeating: 0, count: 16)
    var paramPresence: UInt32 = 0xFF
    var blockSize = 8
    var matrices = 0
    var matrixOut = [Int](repeating: 0, count: 16)
    var lsbBypass = [Bool](repeating: false, count: 16)
    var matrixCoeff = [[Int32]](repeating: [Int32](repeating: 0, count: 18), count: 16)
    var matrixNoiseShift = [Int](repeating: 0, count: 16)
    var quantStep = [Int](repeating: 0, count: 16)
    var outputShift = [Int](repeating: 0, count: 16)
    var channels = [Channel](repeating: Channel(), count: 16)
  }

  private var substreams = [Substream](repeating: Substream(), count: 4)
  private var substreamCount = 0
  /// The major sync's substream info byte.
  private var substreamInfo = 0
  /// The substream whose presentation is output.
  private var outputSubstream = 0
  /// Decoded samples of the current access unit, [sample][channel].
  private var samples = [[Int32]](repeating: [Int32](repeating: 0, count: 18), count: 160 * 16)
  private var bypassed = [[UInt8]](repeating: [UInt8](repeating: 0, count: 16), count: 160 * 16)
  private var blockPos = 0
  /// Type-1 matrix noise of the current access unit, and its length (64 × 2^(rate code & 7)).
  private var noise = [Int8](repeating: 0, count: 64 << 7)
  private var noiseLength = 64
  private var pcm: [Float] = []

  /// A decoder for a stream whose first major sync is [major].
  convenience init?(major: TrueHdMajorSync) {
    self.init(sampleRate: Double(major.sampleRate), channels: min(major.bestSpeakers.count, 8))
    configure(major)
  }

  /// A decoder for a stream of [channels] at [sampleRate] (a container's values); the first major
  /// sync confirms the layout.
  init?(sampleRate: Double, channels: Int) {
    let speakers = Self.defaultSpeakers(channels)
    guard !speakers.isEmpty, let format = NativePcm.format(rate: sampleRate, speakers: speakers) else { return nil }
    self.speakers = speakers
    self.sampleRate = sampleRate
    self.channels = speakers.count
    outputFormat = format
    outputSubstream = channels > 6 ? 2 : (channels > 2 ? 1 : 0)
  }

  /// The usual TrueHD order for [count] channels.
  private static func defaultSpeakers(_ count: Int) -> [NativeSpeaker] {
    let all: [NativeSpeaker] = [.left, .right, .center, .lfe, .leftSurround, .rightSurround, .rearSurroundLeft, .rearSurroundRight]
    switch count {
    case 1: return [.center]
    case 2...8: return Array(all.prefix(count))
    default: return []
    }
  }

  /// Takes the layout, rate and presentation from a major sync (once, or when they change).
  private func configure(_ major: TrueHdMajorSync) {
    substreamCount = major.substreams
    substreamInfo = major.substreamInfo
    noiseLength = 64 << (major.rateCode & 7)
    outputSubstream = Self.substream(for: major)
    let wanted = Array(major.bestSpeakers.prefix(8))
    guard !wanted.isEmpty, wanted != speakers || Double(major.sampleRate) != sampleRate,
          let format = NativePcm.format(rate: Double(major.sampleRate), speakers: wanted) else { return }
    speakers = wanted
    channels = wanted.count
    sampleRate = Double(major.sampleRate)
    outputFormat = format
  }

  /// Which substream carries the presentation output: the 8-channel one (substream 2) when the
  /// stream has it, else the 6-channel one (substream 1), else the 2-channel one.
  private static func substream(for major: TrueHdMajorSync) -> Int {
    if !major.speakers8.isEmpty, major.speakers8.count > major.speakers6.count, major.substreams >= 3 { return 2 }
    return min(1, major.substreams - 1)
  }

  func reset() {
    for i in substreams.indices { substreams[i].restartSeen = false }
  }

  // MARK: Huffman

  /// The three residual codebooks: symbol i stands for i − 7, codes from the format's tables.
  private static let codebooks: [[(code: UInt32, length: Int)]] = [
    [(0x01, 9), (0x01, 8), (0x01, 7), (0x01, 6), (0x01, 5), (0x01, 4), (0x01, 3),
     (0x04, 3), (0x05, 3), (0x06, 3), (0x07, 3),
     (0x03, 3), (0x05, 4), (0x09, 5), (0x11, 6), (0x21, 7), (0x41, 8), (0x81, 9)],
    [(0x01, 9), (0x01, 8), (0x01, 7), (0x01, 6), (0x01, 5), (0x01, 4), (0x01, 3),
     (0x02, 2), (0x03, 2),
     (0x03, 3), (0x05, 4), (0x09, 5), (0x11, 6), (0x21, 7), (0x41, 8), (0x81, 9)],
    [(0x01, 9), (0x01, 8), (0x01, 7), (0x01, 6), (0x01, 5), (0x01, 4), (0x01, 3),
     (0x01, 1),
     (0x03, 3), (0x05, 4), (0x09, 5), (0x11, 6), (0x21, 7), (0x41, 8), (0x81, 9)],
  ]

  /// 9-bit lookup tables: (symbol, length) for every 9-bit prefix.
  private static let lookups: [[(symbol: Int16, length: Int8)]] = codebooks.map { book in
    var table = [(symbol: Int16, length: Int8)](repeating: (-1, 0), count: 512)
    for (symbol, entry) in book.enumerated() {
      let shift = 9 - entry.length
      let base = Int(entry.code) << shift
      for k in 0..<(1 << shift) { table[base + k] = (Int16(symbol), Int8(entry.length)) }
    }
    return table
  }

  // MARK: Decoding

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    var produced = 0
    var offset = 0
    pcm.removeAll(keepingCapacity: true)
    while offset + 4 <= packet.count {
      guard let unit = TrueHdAccessUnit.parse(packet, at: offset, substreams: substreamCount) else { break }
      if let major = unit.major { configure(major) }
      if let frames = decodeUnit(packet, unit: unit, at: offset) { produced += frames }
      offset += unit.length
    }
    guard produced > 0 else { return nil }
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: ptsNs) }
  }

  /// Decodes one access unit into [pcm]; the number of frames, or nil.
  private func decodeUnit(_ data: Data, unit: TrueHdAccessUnit, at offset: Int) -> Int? {
    let first = data.startIndex + offset + unit.dataOffset, end = data.startIndex + offset + unit.length
    guard first <= end, end <= data.endIndex, !unit.substreamEnds.isEmpty else { return nil }
    let unitBytes = [UInt8](data[first..<end])
    var start = 0
    blockPos = 0
    let last = min(outputSubstream, unit.substreamEnds.count - 1)
    for s in 0...last {
      let end = unit.substreamEnds[s]
      guard end > start, end <= unitBytes.count else { return nil }
      var bits = NativeBits(Array(unitBytes[start..<end]))
      guard decodeSubstream(s, &bits, endBits: (end - start) * 8) else { return nil }
      start = end
    }
    guard substreams[last].restartSeen, blockPos > 0 else { return nil }
    rematrix(last)
    output(last)
    return blockPos
  }

  private func decodeSubstream(_ index: Int, _ b: inout NativeBits, endBits: Int) -> Bool {
    var s = substreams[index]
    defer { substreams[index] = s }
    blockPos = 0
    repeat {
      if b.bit() {
        if b.bit() {
          guard readRestart(&s, &b) else { return false }
        }
        guard s.restartSeen else { return true }
        guard readParams(&s, &b) else { return false }
      }
      guard s.restartSeen else { return true }
      guard !skipsBlocks(index, s) else { return true }
      guard readBlock(&s, &b), b.position <= endBits else { return false }
    } while !b.bit()
    return true
  }

  /// Whether substream [index] skips its blocks, as the reference decoder does: a lower substream
  /// whose channels the output substream codes again, or (unless the substream info says the
  /// presentations share channels) one that overlaps the substream before it.
  private func skipsBlocks(_ index: Int, _ s: Substream) -> Bool {
    let last = outputSubstream
    guard index != last else { return false }
    if index > 0, index < last, s.minChannel <= substreams[index - 1].maxChannel {
      let shared6 = substreamInfo >> 2 & 0x3 == 0x3
      let shared8 = [0x7, 0x6, 0x3].contains(substreamInfo >> 4 & 0x7)
      if (channels == 6 && !shared6) || (channels == 8 && !shared8) { return true }
    }
    return s.codedChannels & substreams[last].codedChannels != 0
  }

  private func readRestart(_ s: inout Substream, _ b: inout NativeBits) -> Bool {
    // A damaged restart header leaves the substream waiting for the next good one, so no later
    // block runs with half of a header's ranges.
    s.restartSeen = false
    guard b.read(13) == 0x31EA >> 1 else { return false }
    let noiseType = b.bit()
    b.skip(16) // output timestamp
    let minChannel = Int(b.read(4)), maxChannel = Int(b.read(4)), maxMatrixChannel = Int(b.read(4))
    // A substream may code no channel of its own (min = max + 1) and only matrix the channels of
    // the ones before it (a mono presentation made from a stereo one).
    guard minChannel <= maxChannel + 1, maxChannel < Self.maxChannels, maxMatrixChannel < Self.maxChannels else { return false }
    s.noiseType = noiseType
    s.minChannel = minChannel
    s.maxChannel = maxChannel
    s.maxMatrixChannel = maxMatrixChannel
    s.codedChannels = (UInt32(1) << UInt32(s.maxChannel - s.minChannel + 1) - 1) << UInt32(s.minChannel)
    s.noiseShift = Int(b.read(4))
    s.noiseSeed = b.read(23)
    b.skip(19)
    b.skip(1)  // data check present
    b.skip(8)  // lossless check
    b.skip(16)
    for ch in 0...s.maxMatrixChannel {
      let assign = Int(b.read(6))
      guard assign <= s.maxMatrixChannel else { return false }
      s.chAssign[assign] = ch
    }
    b.skip(8) // checksum
    // Defaults after a restart.
    s.paramPresence = 0xFF
    s.blockSize = 8
    s.matrices = 0
    for i in 0..<16 {
      s.quantStep[i] = 0
      s.outputShift[i] = 0
      s.lsbBypass[i] = false
      s.matrixNoiseShift[i] = 0
    }
    for ch in s.channelRange {
      s.channels[ch] = Channel()
      s.channels[ch].signHuffOffset = -(1 << 23)
    }
    s.restartSeen = true
    return true
  }

  private func readParams(_ s: inout Substream, _ b: inout NativeBits) -> Bool {
    if s.paramPresence & 1 != 0, b.bit() { s.paramPresence = b.read(8) }
    if s.paramPresence & 0x80 != 0, b.bit() {
      s.blockSize = Int(b.read(9))
      guard s.blockSize > 0, s.blockSize <= 160 else { return false }
    }
    if s.paramPresence & 0x40 != 0, b.bit() {
      s.matrices = Int(b.read(4))
      let maxChan = s.maxMatrixChannel + (s.noiseType ? 0 : 2)
      for m in 0..<s.matrices {
        s.matrixOut[m] = Int(b.read(4))
        let frac = Int(b.read(4))
        s.lsbBypass[m] = b.bit()
        guard s.matrixOut[m] <= s.maxMatrixChannel, frac <= 14 else { return false }
        for ch in 0...maxChan {
          var coeff: Int32 = 0
          if b.bit() { coeff = b.readSigned(frac + 2) }
          s.matrixCoeff[m][ch] = coeff * (1 << (14 - frac))
        }
        s.matrixNoiseShift[m] = s.noiseType ? Int(b.read(4)) : 0
      }
    }
    if s.paramPresence & 0x20 != 0, b.bit() {
      for ch in 0...s.maxMatrixChannel { s.outputShift[ch] = Int(b.readSigned(4)) }
    }
    if s.paramPresence & 0x10 != 0, b.bit() {
      for ch in 0...s.maxChannel { s.quantStep[ch] = Int(b.read(4)) }
    }
    for ch in s.channelRange where b.bit() {
      var c = s.channels[ch]
      if s.paramPresence & 0x08 != 0, b.bit() { guard readFilter(&c.fir, &b, max: Self.maxFir, iir: false) else { return false } }
      if s.paramPresence & 0x04 != 0, b.bit() { guard readFilter(&c.iir, &b, max: Self.maxIir, iir: true) else { return false } }
      guard c.fir.order + c.iir.order <= 8 else { return false }
      if c.fir.order > 0, c.iir.order > 0, c.fir.shift != c.iir.shift { return false }
      if s.paramPresence & 0x02 != 0, b.bit() { c.huffOffset = b.readSigned(15) }
      c.codebook = Int(b.read(2))
      c.huffLsbs = Int(b.read(5))
      guard c.huffLsbs <= 24 else { return false }
      s.channels[ch] = c
    }
    // The offset that also undoes the codebooks' −7 symbol bias.
    for ch in s.channelRange {
      let c = s.channels[ch]
      let lsbBits = c.huffLsbs - s.quantStep[ch]
      let signShift = lsbBits + (c.codebook > 0 ? 2 - c.codebook : -1)
      var offset = c.huffOffset
      if c.codebook > 0 { offset -= 7 << lsbBits }
      if signShift >= 0 { offset -= 1 << signShift }
      s.channels[ch].signHuffOffset = offset
    }
    return true
  }

  private func readFilter(_ f: inout Filter, _ b: inout NativeBits, max: Int, iir: Bool) -> Bool {
    let order = Int(b.read(4))
    guard order <= max else { return false }
    f.order = order
    guard order > 0 else { return true }
    f.shift = Int(b.read(4))
    let coeffBits = Int(b.read(5))
    let coeffShift = Int(b.read(3))
    guard coeffBits >= 1, coeffBits <= 16, coeffBits + coeffShift <= 16 else { return false }
    for i in 0..<order { f.coeff[i] = b.readSigned(coeffBits) * (1 << coeffShift) }
    if b.bit() {
      guard iir else { return false }
      let stateBits = Int(b.read(4))
      let stateShift = Int(b.read(4))
      for i in 0..<order { f.state[i] = stateBits > 0 ? b.readSigned(stateBits) * (1 << stateShift) : 0 }
    }
    return true
  }

  /// One block: bypassed matrix LSBs, then each channel's residual, then the prediction filters.
  private func readBlock(_ s: inout Substream, _ b: inout NativeBits) -> Bool {
    guard blockPos + s.blockSize <= samples.count else { return false }
    for i in 0..<s.blockSize {
      let pos = blockPos + i
      for m in 0..<s.matrices { bypassed[pos][m] = s.lsbBypass[m] ? (b.bit() ? 1 : 0) : 0 }
      for ch in s.channelRange {
        let c = s.channels[ch]
        let quant = s.quantStep[ch]
        let lsbBits = c.huffLsbs - quant
        var value: Int32 = 0
        if c.codebook > 0 {
          let entry = Self.lookups[c.codebook - 1][Int(b.peek(9))]
          guard entry.symbol >= 0 else { return false }
          b.skip(Int(entry.length))
          value = Int32(entry.symbol)
        }
        if lsbBits > 0 { value = (value << lsbBits) &+ Int32(bitPattern: b.read(lsbBits)) }
        value = (value &+ c.signHuffOffset) << quant
        samples[pos][ch] = value
      }
    }
    if NativeSimd.enabled {
      filterChannels(&s, from: blockPos, count: s.blockSize)
    } else {
      for ch in s.channelRange { filter(&s, ch, from: blockPos, count: s.blockSize) }
    }
    blockPos += s.blockSize
    return true
  }

  /// The FIR + IIR prediction of every channel of [s] over [count] samples from [from], the
  /// channels side by side in the kernel (their recursions are independent): one pass gathers the
  /// channels into planar rows, one scatters the results back.
  private func filterChannels(_ s: inout Substream, from: Int, count: Int) {
    let first = s.minChannel, n = s.maxChannel - s.minChannel + 1
    guard n > 0, count > 0 else { return }
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: n * (count + 32)) { buffer in
      let planes = buffer.baseAddress!, params = planes + n * count
      for i in 0..<count {
        samples[from + i].withUnsafeBufferPointer { row in
          for j in 0..<n { planes[j * count + i] = row[first + j] }
        }
      }
      withUnsafeTemporaryAllocation(of: DovoTrueHdChannel.self, capacity: n) { channels in
        for j in 0..<n {
          let c = s.channels[first + j]
          let p = params + j * 32
          for k in 0..<8 {
            p[k] = c.fir.state[k]; p[8 + k] = c.fir.coeff[k]; p[16 + k] = c.iir.state[k]; p[24 + k] = c.iir.coeff[k]
          }
          channels[j] = DovoTrueHdChannel(samples: planes + j * count, firState: p, firCoeff: p + 8,
                                          firOrder: Int32(c.fir.order), iirState: p + 16, iirCoeff: p + 24,
                                          iirOrder: Int32(c.iir.order),
                                          shift: Int32(c.fir.order > 0 ? c.fir.shift : c.iir.shift),
                                          mask: ~((1 << Int32(s.quantStep[first + j])) - 1))
        }
        dovo_truehd_filter_channels(channels.baseAddress!, Int32(n), Int32(count))
      }
      for j in 0..<n {
        let p = params + j * 32
        for k in 0..<8 {
          s.channels[first + j].fir.state[k] = p[k]
          s.channels[first + j].iir.state[k] = p[16 + k]
        }
      }
      for i in 0..<count {
        samples[from + i].withUnsafeMutableBufferPointer { row in
          for j in 0..<n { row[first + j] = planes[j * count + i] }
        }
      }
    }
  }

  /// The FIR + IIR prediction of channel [ch] over [count] samples from [from]: the channel's
  /// samples go through the SIMD kernel (Simd/dovo_simd_audio_truehd.c) or the Swift reference.
  private func filter(_ s: inout Substream, _ ch: Int, from: Int, count: Int) {
    var c = s.channels[ch]
    let firOrder = c.fir.order, iirOrder = c.iir.order
    let shift = firOrder > 0 ? c.fir.shift : c.iir.shift
    let mask: Int32 = ~((1 << s.quantStep[ch]) - 1)
    let firCoeff = c.fir.coeff, iirCoeff = c.iir.coeff
    var firState = c.fir.state, iirState = c.iir.state
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: count) { buffer in
      let x = buffer.baseAddress!
      for i in 0..<count { x[i] = samples[from + i][ch] }
      if NativeSimd.enabled {
        dovo_truehd_filter(x, Int32(count), &firState, firCoeff, Int32(firOrder), &iirState, iirCoeff,
                           Int32(iirOrder), Int32(shift), mask)
      } else {
        Self.predictReference(x, count: count, firState: &firState, firCoeff: firCoeff, firOrder: firOrder,
                              iirState: &iirState, iirCoeff: iirCoeff, iirOrder: iirOrder, shift: shift, mask: mask)
      }
      for i in 0..<count { samples[from + i][ch] = x[i] }
    }
    c.fir.state = firState
    c.iir.state = iirState
    s.channels[ch] = c
  }

  /// The Swift reference of the prediction filter, in place over [count] contiguous samples.
  static func predictReference(_ x: UnsafeMutablePointer<Int32>, count: Int, firState: inout [Int32], firCoeff: [Int32],
                               firOrder: Int, iirState: inout [Int32], iirCoeff: [Int32], iirOrder: Int, shift: Int,
                               mask: Int32) {
    for i in 0..<count {
      var accum: Int64 = 0
      for k in 0..<firOrder { accum += Int64(firState[k]) * Int64(firCoeff[k]) }
      for k in 0..<iirOrder { accum += Int64(iirState[k]) * Int64(iirCoeff[k]) }
      let predicted = Int32(truncatingIfNeeded: accum >> Int64(shift))
      let result = (predicted &+ x[i]) & mask
      // Newest first; the whole history moves, whatever the order (a later block may use more).
      for k in stride(from: 7, to: 0, by: -1) {
        firState[k] = firState[k - 1]
        iirState[k] = iirState[k - 1]
      }
      firState[0] = result
      iirState[0] = result &- predicted
      x[i] = result
    }
  }

  /// Applies the output substream's primitive matrices to the decoded channels.
  private func rematrix(_ index: Int) {
    if substreams[index].noiseType { fillNoise(index) } else { generateNoise(index) }
    let s = substreams[index]
    // With noise type 0 the matrices also read the two noise channels after the last matrix channel;
    // with type 1 each matrix adds noise from the unit's buffer at its own stride.
    let maxChan = s.maxMatrixChannel + (s.noiseType ? 0 : 2)
    for m in 0..<s.matrices {
      let dest = s.matrixOut[m]
      let mask: Int32 = ~((1 << s.quantStep[dest]) - 1)
      let coeffs = s.matrixCoeff[m]
      let noiseShift = s.matrixNoiseShift[m]
      var position = s.matrices - m
      let stride = 2 * position + 1
      for i in 0..<blockPos {
        var accum: Int64 = 0
        for src in 0...maxChan { accum += Int64(samples[i][src]) * Int64(coeffs[src]) }
        if noiseShift > 0 {
          position &= noiseLength - 1
          accum += Int64(noise[position]) << Int64(noiseShift + 7)
          position += stride
        }
        samples[i][dest] = (Int32(truncatingIfNeeded: accum >> 14) & mask) &+ Int32(bypassed[i][m])
      }
    }
  }

  /// The type-1 noise of this unit: table values picked by the seed register's top byte, the
  /// register advancing eight bits per value and carrying on into the next unit.
  private func fillNoise(_ index: Int) {
    var seed = substreams[index].noiseSeed
    for i in 0..<noiseLength {
      let top = (seed >> 15) & 0xFF
      noise[i] = TrueHdTables.noise[Int(top)]
      seed = (seed << 8 ^ top ^ top << 5) & 0x7F_FFFF
    }
    substreams[index].noiseSeed = seed
  }

  /// Fills the two noise channels that follow the matrix channels for this unit's samples: signed
  /// bytes of the seed register, scaled by the noise shift; the register advances once per sample
  /// and carries on into the next unit.
  private func generateNoise(_ index: Int) {
    var seed = substreams[index].noiseSeed
    let shift = substreams[index].noiseShift
    let first = substreams[index].maxMatrixChannel + 1
    for i in 0..<blockPos {
      let high = seed >> 7
      samples[i][first] = Int32(Int8(truncatingIfNeeded: seed >> 15)) << Int32(shift)
      samples[i][first + 1] = Int32(Int8(truncatingIfNeeded: high)) << Int32(shift)
      seed = (seed << 16 ^ (high & 0xFFFF) ^ (high & 0xFFFF) << 5) & 0x7F_FFFF
    }
    substreams[index].noiseSeed = seed
  }

  /// The presentation's channels, in [speakers] order, as Float32.
  private func output(_ index: Int) {
    let s = substreams[index]
    let n = channels
    let scale = 1 / Float(1 << 23)
    pcm.reserveCapacity(pcm.count + blockPos * n)
    for i in 0..<blockPos {
      for out in 0..<n {
        let ch = out <= s.maxMatrixChannel ? s.chAssign[out] : out
        let value = samples[i][ch] << s.outputShift[ch]
        pcm.append(Float(value) * scale)
      }
    }
  }
}
