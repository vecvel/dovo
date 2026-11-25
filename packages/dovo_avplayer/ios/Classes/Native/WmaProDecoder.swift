// OWNER: NAT-09
//
// Dovo's own WMA 9 Professional decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5d): up to 8
// channels (5.1 / 7.1), 16 or 24 bits. A WMA packet (block align bytes) starts with how many bits
// finish the frame begun in the previous packet; frames are then read from a bit reservoir. Each
// frame is tiled per channel into subframes of power-of-two sizes; a subframe codes channel groups
// with decorrelation matrices, a quantization step, scale factor bands (DPCM or run-level against
// the previous ones), and coefficients as Huffman vectors of 4/2/1 values then run-level pairs.
// The inverse MDCT (the folded half, vDSP) and sine windows overlap neighbouring subframes.
//
// The first frame after the start or a seek only primes the overlap (at the start it is the
// encoder's delay); after a seek its time and that of a frame lost to the bit reservoir move the
// output's timestamp, and the decoder asks for a packet and two frames of pre-roll so the audio at
// the target comes out whole. Groups of 3 to 8 coupled channels without a coded matrix use the
// default decorrelation: the orthonormal DCT-II in steps of 1/256 (the tables for 3–6 are exactly
// that; 7 and 8 are computed the same way).
//
// Dynamic range control is available and off by default: a frame-wise compressor (a soft knee
// above -24 dBFS at 3:1, make-up gain, a peak ceiling) with gains ramped across each frame. The
// per-frame DRC byte and the post-processing transform some streams carry have no public
// definition; they are read past, and the audio is decoded as the reference decoders do it.
//
// Output is interleaved Float32 in WAVE channel-mask order, labelled with its speakers.

import Accelerate
import CoreMedia
import Foundation

final class WmaProDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription

  // Limits of the format.
  private static let maxSubframes = 32
  private static let maxBands = 29
  private static let maxFrameBytes = 32768
  private static let blockMinBits = 6
  private static let blockMaxBits = 13

  private let blockAlign: Int
  private let bitsPerSample: Int
  private let lenPrefix: Bool
  private let dynamicRangeCompression: Bool
  private let samplesPerFrame: Int
  private let log2FrameSize: Int
  private let lfeChannel: Int
  private let maxNumSubframes: Int
  private let subframeLenBits: Int
  private let maxSubframeLenBit: Bool
  private let minSamplesPerSubframe: Int
  private var numSfb: [Int] = []
  private var sfbOffsets: [[Int]] = []
  /// For a block size and a reference block size, the reference band of each band.
  private var sfOffsets: [[[Int]]] = []

  private struct Channel {
    var prevBlockLen = 0
    var transmitCoefs = false
    var numSubframes = 0
    var subframeLen = [Int](repeating: 0, count: 33)
    var subframeOffset = [Int](repeating: 0, count: 32)
    var curSubframe = 0
    var decodedSamples = 0
    var grouped = false
    var quantStep = 0
    var reuseSf = false
    var scaleFactorStep = 1
    var maxScaleFactor = 0
    var savedScaleFactors = [[Int]](repeating: [Int](repeating: 0, count: 29), count: 2)
    var scaleFactorIdx = 0
    /// Which saved set the current scale factors are.
    var current = 0
    var tableIdx = 0
    /// Where the subframe's coefficients (then samples) sit in [out].
    var coeffs = 0
    var numVecCoeffs = 0
  }

  private struct Group {
    var numChannels = 0
    var transform = false
    var transformBand = [Bool](repeating: false, count: 29)
    var matrix = [Float](repeating: 0, count: 64)
    var members = [Int](repeating: 0, count: 8)
  }

  private var chans: [Channel]
  /// Each channel's output: one frame plus the half frame that overlaps the next.
  private let out: [UnsafeMutablePointer<Float>]
  private let tmp: UnsafeMutablePointer<Float>
  private let mdcts: [NativeMdct]
  private let windows: [[Float]]
  private let sin64: [Float] = (0..<33).map { Float(sin(Double($0) * Double.pi / 64)) }

  // Codebooks.
  private let sfVlc: NativeVlc
  private let sfRlVlc: NativeVlc
  private let coefVlc: [NativeVlc]
  private let vec4Vlc: NativeVlc
  private let vec2Vlc: NativeVlc
  private let vec1Vlc: NativeVlc

  // Packet and frame state.
  private let reservoir: NativeBitReservoir
  private var gb: NativeMsbBits
  private var frameOffset = 0
  private var packetSequence = 0
  private var packetLoss = true
  private var skipFrame = true
  private var parsedAllSubframes = false
  private var trimStart = 0
  private var trimEnd = 0
  /// Frames the current packet decoded or lost before its first output frame (a seek's priming
  /// frame, a frame begun before the packet): each moves the output's timestamp one frame later.
  private var framesBeforeOutput = 0
  /// The length of one packet's audio, for the pre-roll.
  private let packetNs: Int64

  // Dynamic range control.
  private let dynamicRangeControl: Bool
  /// The gain the previous frame ended on.
  private var drcGain: Float = 1

  // Subframe state.
  private var subframeLen = 0
  private var channelIndexes: [Int] = []
  private var numBands = 0
  private var tableIdx = 0
  private var transmitNumVecCoeffs = false
  private var escLen = 0
  private var groups = [Group](repeating: Group(), count: 8)
  private var numGroups = 0

  private var pcm: [Float] = []
  private var pcmFrames = 0
  /// The values of one coefficient vector.
  private var vals = [Int](repeating: 0, count: 4)

  init?(format f: WmaFormat, dynamicRangeControl: Bool = false) {
    guard f.codec == .pro, f.extra.count >= 18, let flags = f.extra16(14), let mask = f.extra32(2),
          let bits = f.extra16(0), bits >= 1, bits <= 32 else { return nil }
    let count = mask != 0 ? mask.nonzeroBitCount : f.channels
    guard count > 0, count <= 8, count <= f.channels,
          let speakers = WmaFormat.speakers(mask: mask, channels: count),
          let outFormat = NativePcm.format(rate: Double(f.sampleRate), speakers: speakers) else { return nil }
    sampleRate = Double(f.sampleRate)
    channels = count
    outputFormat = outFormat
    blockAlign = f.blockAlign
    bitsPerSample = bits
    self.dynamicRangeControl = dynamicRangeControl
    packetNs = f.bitRate > 0 ? Int64(Double(f.blockAlign * 8) / Double(f.bitRate) * 1_000_000_000) : 0
    log2FrameSize = Int.bitWidth - 1 - f.blockAlign.leadingZeroBitCount + 4
    guard log2FrameSize <= 25 else { return nil }
    lenPrefix = flags & 0x40 != 0
    dynamicRangeCompression = flags & 0x80 != 0
    let frameBits = WmaFormat.frameLengthBits(sampleRate: f.sampleRate, version: 3, flags: flags)
    guard frameBits <= Self.blockMaxBits else { return nil }
    samplesPerFrame = 1 << frameBits
    let log2MaxSubframes = (flags & 0x38) >> 3
    maxNumSubframes = 1 << log2MaxSubframes
    maxSubframeLenBit = maxNumSubframes == 16 || maxNumSubframes == 4
    subframeLenBits = (log2MaxSubframes == 0 ? 0 : Int.bitWidth - 1 - log2MaxSubframes.leadingZeroBitCount) + 1
    minSamplesPerSubframe = samplesPerFrame / maxNumSubframes
    guard maxNumSubframes <= Self.maxSubframes, minSamplesPerSubframe >= 1 << Self.blockMinBits else { return nil }

    var lfe = -1
    if mask & 8 != 0 { lfe = (mask & 0xF).nonzeroBitCount - 1 }
    lfeChannel = lfe

    chans = [Channel](repeating: Channel(), count: count)
    for c in 0..<count { chans[c].prevBlockLen = samplesPerFrame }
    out = (0..<count).map { _ in
      let p = UnsafeMutablePointer<Float>.allocate(capacity: (1 << Self.blockMaxBits) * 3 / 2)
      p.initialize(repeating: 0, count: (1 << Self.blockMaxBits) * 3 / 2)
      return p
    }
    tmp = .allocate(capacity: 1 << Self.blockMaxBits)
    tmp.initialize(repeating: 0, count: 1 << Self.blockMaxBits)
    var transforms: [NativeMdct] = [], wins: [[Float]] = []
    for b in Self.blockMinBits...Self.blockMaxBits {
      guard let mdct = NativeMdct(size: 2 << b) else { return nil }
      transforms.append(mdct)
      wins.append(NativeMdct.sineWindow(1 << b))
    }
    mdcts = transforms
    windows = wins

    sfVlc = NativeVlc(pairs: Self.pairs(WmaProTables.scale), offset: -60, bits: 8)
    sfRlVlc = NativeVlc(pairs: Self.pairs(WmaProTables.scaleRl))
    coefVlc = [NativeVlc(lengthsInOrder: WmaProTables.coef0Lengths, symbols: WmaProTables.coef0Symbols),
               NativeVlc(pairs: Self.pairs(WmaProTables.coef1))]
    vec4Vlc = NativeVlc(lengthsInOrder: WmaProTables.vec4Lengths, symbols: WmaProTables.vec4Symbols, offset: -1)
    vec2Vlc = NativeVlc(pairs: Self.pairs(WmaProTables.vec2), offset: -1)
    vec1Vlc = NativeVlc(pairs: Self.pairs(WmaProTables.vec1))

    reservoir = NativeBitReservoir(capacity: Self.maxFrameBytes)
    gb = reservoir.reader(from: 0)
    guard setUpBands(sampleRate: f.sampleRate, blockSizes: log2MaxSubframes + 1) else { return nil }
  }

  deinit {
    out.forEach { $0.deallocate() }
    tmp.deallocate()
  }

  static func pairs(_ flat: [Int]) -> [[Int]] {
    stride(from: 0, to: flat.count - 1, by: 2).map { [flat[$0], flat[$0 + 1]] }
  }

  @inline(__always)
  private static func log2(_ v: Int) -> Int { v <= 1 ? 0 : Int.bitWidth - 1 - v.leadingZeroBitCount }

  /// Scale factor bands of every block size and how they map onto each other.
  private func setUpBands(sampleRate rate: Int, blockSizes: Int) -> Bool {
    numSfb = [Int](repeating: 0, count: blockSizes)
    sfbOffsets = [[Int]](repeating: [Int](repeating: 0, count: Self.maxBands + 1), count: blockSizes)
    for i in 0..<blockSizes {
      let len = samplesPerFrame >> i
      var band = 1
      var x = 0
      while x < Self.maxBands - 1, sfbOffsets[i][band - 1] < len {
        var offset = (len * 2 * WmaProTables.criticalFreqs[x]) / rate + 2
        offset &= ~3
        if offset > sfbOffsets[i][band - 1] {
          sfbOffsets[i][band] = offset
          band += 1
        }
        if offset >= len { break }
        x += 1
      }
      sfbOffsets[i][band - 1] = len
      numSfb[i] = band - 1
      guard numSfb[i] > 0 else { return false }
    }
    sfOffsets = [[[Int]]](repeating: [[Int]](repeating: [Int](repeating: 0, count: Self.maxBands), count: blockSizes),
                          count: blockSizes)
    for i in 0..<blockSizes {
      for b in 0..<numSfb[i] {
        let offset = ((sfbOffsets[i][b] + sfbOffsets[i][b + 1] - 1) << i) >> 1
        for x in 0..<blockSizes {
          var v = 0
          while v < Self.maxBands - 1, sfbOffsets[x][v + 1] << x < offset { v += 1 }
          sfOffsets[i][x][b] = v
        }
      }
    }
    return true
  }

  func reset() {
    for c in 0..<channels { vDSP_vclr(out[c], 1, vDSP_Length(samplesPerFrame)) }
    packetLoss = true
    skipFrame = true
    drcGain = 1
    reservoir.reset()
    gb = reservoir.reader(from: 0)
  }

  /// A packet (it may finish a frame begun before it), the priming frame and one more.
  var preRollNs: Int64 { packetNs + Int64(Double(3 * samplesPerFrame) / sampleRate * 1_000_000_000) }

  // MARK: - Packets

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    pcmFrames = 0
    framesBeforeOutput = 0
    packet.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      var offset = 0
      while offset + blockAlign <= raw.count {
        decodePacket(base + offset)
        offset += blockAlign
      }
    }
    guard pcmFrames > 0 else { return nil }
    // At the very start the skipped frame is the encoder's delay, not time on the timeline.
    let shift = ptsNs > 0 ? Int64(Double(framesBeforeOutput * samplesPerFrame) / sampleRate * 1_000_000_000) : 0
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(start: $0.baseAddress, count: pcmFrames * channels), frames: pcmFrames,
                       format: outputFormat, ptsNs: ptsNs + shift)
    }
  }

  /// Copies [count] bits from [source] into the reservoir: a new frame (`append` false keeps the
  /// source's bit alignment) or the rest of the pending one.
  private func saveBits(_ source: inout NativeMsbBits, _ count: Int, append: Bool) {
    if !append {
      frameOffset = source.position & 7
      reservoir.reset(lead: frameOffset)
    }
    guard count > 0, reservoir.fits(count) else {
      packetLoss = true
      return
    }
    reservoir.append(&source, count)
    gb = reservoir.reader(from: frameOffset)
  }

  private func decodePacket(_ buf: UnsafePointer<UInt8>) {
    let size = blockAlign * 8
    var pgb = NativeMsbBits(buf, count: blockAlign)
    let sequence = pgb.int(4)
    pgb.skip(2)
    var prevBits = pgb.int(log2FrameSize)
    if !packetLoss, (packetSequence + 1) & 0xF != sequence { packetLoss = true }
    packetSequence = sequence

    var done = false
    if prevBits > 0 {
      let remaining = size - pgb.position
      if prevBits >= remaining {
        prevBits = remaining
        done = true
      }
      // Finish the frame begun in the previous packet (lost after a seek or an error).
      saveBits(&pgb, prevBits, append: true)
      if !packetLoss {
        _ = decodeFrame()
      } else if pcmFrames == 0 {
        framesBeforeOutput += 1
      }
    }
    if packetLoss {
      reservoir.reset()
      gb = reservoir.reader(from: 0)
      packetLoss = false
    }

    while !done {
      let remaining = size - pgb.position
      if lenPrefix, remaining > log2FrameSize {
        let frameSize = Int(pgb.peek(log2FrameSize))
        if frameSize > 0, frameSize <= remaining {
          saveBits(&pgb, frameSize, append: false)
          if packetLoss { return }
          done = !decodeFrame()
        } else {
          done = true
        }
      } else if !lenPrefix, reservoir.bitCount > gb.position {
        // Without length prefixes the reservoir holds whole frames: decode them one by one.
        done = !decodeFrame()
      } else {
        done = true
      }
      if pgb.position > size { packetLoss = true }
      if packetLoss { return }
    }
    let remaining = size - pgb.position
    if remaining > 0 { saveBits(&pgb, remaining, append: false) }
  }

  // MARK: - Frames

  /// One frame; true when more frames follow in this packet.
  private func decodeFrame() -> Bool {
    let start = gb.position
    var len = 0
    if lenPrefix { len = gb.int(log2FrameSize) }
    guard decodeTileHeader() else {
      packetLoss = true
      return false
    }
    // The post-processing transform (a channels × channels matrix of 4-bit values) and the DRC
    // byte: no public definition, read past (see the file comment).
    if channels > 1, gb.bit(), gb.bit() { gb.skip(4 * channels * channels) }
    if dynamicRangeCompression { gb.skip(8) }
    if gb.bit() {
      let bits = Self.log2(samplesPerFrame * 2)
      if gb.bit() { trimStart = gb.int(bits) }
      if gb.bit() { trimEnd = gb.int(bits) }
    } else {
      trimStart = 0
      trimEnd = 0
    }

    parsedAllSubframes = false
    for c in 0..<channels {
      chans[c].decodedSamples = 0
      chans[c].curSubframe = 0
      chans[c].reuseSf = false
    }
    while !parsedAllSubframes {
      guard decodeSubframe(), !gb.exhausted else {
        packetLoss = true
        return false
      }
    }
    emitFrame()
    for c in 0..<channels {
      // The second half of the last IMDCT output starts the next frame.
      memcpy(out[c], out[c] + samplesPerFrame, samplesPerFrame / 2 * MemoryLayout<Float>.size)
    }

    if lenPrefix {
      let used = gb.position - start
      guard len == used + 2 else {
        packetLoss = true
        return false
      }
      gb.skip(len - used - 1)
    } else {
      while gb.position < reservoir.bitCount, !gb.bit() {}
    }
    return gb.bit()
  }

  /// Appends the finished frame to [pcm] (the first frame after a reset only primes the overlap).
  private func emitFrame() {
    defer {
      trimStart = 0
      trimEnd = 0
    }
    if skipFrame {
      skipFrame = false
      if pcmFrames == 0 { framesBeforeOutput += 1 }
      return
    }
    let first = min(trimStart, samplesPerFrame)
    let count = samplesPerFrame - first - min(trimEnd, samplesPerFrame - first)
    guard count > 0 else { return }
    let needed = (pcmFrames + count) * channels
    if pcm.count < needed { pcm += [Float](repeating: 0, count: needed - pcm.count) }
    let target = dynamicRangeControl ? compressorGain(first: first, count: count) : 1
    pcm.withUnsafeMutableBufferPointer { dst in
      let base = dst.baseAddress! + pcmFrames * channels
      var zero: Float = 0
      for c in 0..<channels {
        vDSP_vsadd(out[c] + first, 1, &zero, base + c, channels, vDSP_Length(count))
      }
      if dynamicRangeControl, target != 1 || drcGain != 1 {
        // Ramp from the previous frame's gain to this one's across the frame.
        var step = (target - drcGain) / Float(count)
        for c in 0..<channels {
          var g = drcGain
          vDSP_vrampmul(base + c, channels, &g, &step, base + c, channels, vDSP_Length(count))
        }
        drcGain = target
      }
    }
    pcmFrames += count
  }

  /// The compressor's gain for the frame in [out] (from [first], [count] samples): the loudest
  /// channel's RMS level through a soft-knee 3:1 curve above -24 dBFS with +6 dB make-up, held
  /// under a -1 dBFS peak ceiling, rising slowly and falling quickly between frames.
  private func compressorGain(first: Int, count: Int) -> Float {
    var rms: Float = 0, peak: Float = 0
    for c in 0..<channels {
      var r: Float = 0, p: Float = 0
      vDSP_rmsqv(out[c] + first, 1, &r, vDSP_Length(count))
      vDSP_maxmgv(out[c] + first, 1, &p, vDSP_Length(count))
      rms = max(rms, r)
      peak = max(peak, p)
    }
    guard rms > 1e-6 else { return drcGain }
    let level = 20 * log10(rms)
    let threshold: Float = -24, ratio: Float = 3, knee: Float = 6, makeup: Float = 6
    var reduction: Float = 0
    let over = level - threshold
    if over >= knee / 2 {
      reduction = over * (1 - 1 / ratio)
    } else if over > -knee / 2 {
      let x = over + knee / 2
      reduction = (1 - 1 / ratio) * x * x / (2 * knee)
    }
    var gain = pow(10, (makeup - reduction) / 20)
    let ceiling: Float = 0.891 // -1 dBFS
    if peak * gain > ceiling { gain = ceiling / peak }
    // Attack within a frame, release over about ten.
    return gain < drcGain ? gain : drcGain + (gain - drcGain) * 0.1
  }

  /// How the frame is split into subframes per channel.
  private func decodeTileHeader() -> Bool {
    var numSamples = [Int](repeating: 0, count: channels)
    var contains = [Bool](repeating: false, count: channels)
    var channelsForCur = channels
    var minChannelLen = 0
    for c in 0..<channels { chans[c].numSubframes = 0 }
    let fixed = maxNumSubframes == 1 || gb.bit()
    repeat {
      for c in 0..<channels {
        if numSamples[c] == minChannelLen {
          contains[c] = fixed || channelsForCur == 1 || minChannelLen == samplesPerFrame - minSamplesPerSubframe
            || gb.bit()
        } else {
          contains[c] = false
        }
      }
      guard let len = decodeSubframeLength(offset: minChannelLen) else { return false }
      minChannelLen += len
      for c in 0..<channels {
        if contains[c] {
          guard chans[c].numSubframes < Self.maxSubframes else { return false }
          chans[c].subframeLen[chans[c].numSubframes] = len
          numSamples[c] += len
          chans[c].numSubframes += 1
          guard numSamples[c] <= samplesPerFrame else { return false }
        } else if numSamples[c] <= minChannelLen {
          if numSamples[c] < minChannelLen {
            channelsForCur = 0
            minChannelLen = numSamples[c]
          }
          channelsForCur += 1
        }
      }
    } while minChannelLen < samplesPerFrame
    for c in 0..<channels {
      var offset = 0
      for i in 0..<chans[c].numSubframes {
        chans[c].subframeOffset[i] = offset
        offset += chans[c].subframeLen[i]
      }
    }
    return true
  }

  private func decodeSubframeLength(offset: Int) -> Int? {
    if offset == samplesPerFrame - minSamplesPerSubframe { return minSamplesPerSubframe }
    guard gb.bitsLeft >= 1 else { return nil }
    var shift = 0
    if maxSubframeLenBit {
      if gb.bit() { shift = 1 + gb.int(subframeLenBits - 1) }
    } else {
      shift = gb.int(subframeLenBits)
    }
    let len = samplesPerFrame >> shift
    guard len >= minSamplesPerSubframe, len <= samplesPerFrame else { return nil }
    return len
  }

  // MARK: - Subframes

  private func decodeSubframe() -> Bool {
    var offset = samplesPerFrame
    var len = samplesPerFrame
    var totalSamples = samplesPerFrame * channels
    // The next subframe: the earliest one among the channels.
    for c in 0..<channels {
      chans[c].grouped = false
      if offset > chans[c].decodedSamples {
        offset = chans[c].decodedSamples
        len = chans[c].subframeLen[chans[c].curSubframe]
      }
    }
    channelIndexes.removeAll(keepingCapacity: true)
    for c in 0..<channels {
      totalSamples -= chans[c].decodedSamples
      if offset == chans[c].decodedSamples, len == chans[c].subframeLen[chans[c].curSubframe] {
        totalSamples -= len
        chans[c].decodedSamples += len
        channelIndexes.append(c)
      }
    }
    if totalSamples == 0 { parsedAllSubframes = true }

    tableIdx = Self.log2(samplesPerFrame / len)
    guard tableIdx < numSfb.count else { return false }
    numBands = numSfb[tableIdx]
    let position = offset + samplesPerFrame / 2
    for c in channelIndexes { chans[c].coeffs = position }
    subframeLen = len
    escLen = Self.log2(len - 1) + 1

    // Extended header (fill bits).
    if gb.bit() {
      var fill = gb.int(2)
      if fill == 0 {
        let bits = gb.int(4)
        fill = gb.int(bits) + 1
      }
      guard gb.position + fill <= reservoir.bitCount else { return false }
      gb.skip(fill)
    }
    guard !gb.bit() else { return false } // reserved
    guard decodeChannelTransform() else { return false }

    var transmit = false
    for c in channelIndexes {
      chans[c].transmitCoefs = gb.bit()
      transmit = transmit || chans[c].transmitCoefs
    }

    if transmit {
      // Parenthesised: in Swift a shift binds tighter than a product.
      var quantStep = (90 * bitsPerSample) >> 4
      transmitNumVecCoeffs = gb.bit()
      if transmitNumVecCoeffs {
        let bits = Self.log2((len + 3) / 4) + 1
        for c in channelIndexes {
          let n = gb.int(bits) << 2
          guard n <= len else { return false }
          chans[c].numVecCoeffs = n
        }
      } else {
        for c in channelIndexes { chans[c].numVecCoeffs = len }
      }
      var step = gb.readSigned(6)
      quantStep += step
      if step == -32 || step == 31 {
        let negative = step == -32
        var quant = 0
        while gb.position + 5 < reservoir.bitCount {
          step = gb.int(5)
          if step != 31 { break }
          quant += 31
        }
        quantStep += negative ? -(quant + step) : quant + step
      }
      if channelIndexes.count == 1 {
        chans[channelIndexes[0]].quantStep = quantStep
      } else {
        let modifierLen = gb.int(3)
        for c in channelIndexes {
          chans[c].quantStep = quantStep
          if gb.bit() { chans[c].quantStep += modifierLen > 0 ? gb.int(modifierLen) + 1 : 1 }
        }
      }
      guard decodeScaleFactors() else { return false }
    }

    for c in channelIndexes {
      let coeffs = out[c] + chans[c].coeffs
      if chans[c].transmitCoefs, gb.position < reservoir.bitCount {
        _ = decodeCoefficients(c, into: coeffs)
      } else {
        vDSP_vclr(coeffs, 1, vDSP_Length(len))
      }
    }

    if transmit {
      let mdct = mdcts[Self.log2(len) - Self.blockMinBits]
      inverseChannelTransform()
      // Negative: the transform's sign convention is the Vorbis one, WMA's output is its negative.
      let scale = -2 / Float(len) / Float(Double(1 << (bitsPerSample - 1)))
      let bands = sfbOffsets[tableIdx]
      for c in channelIndexes {
        let ch = chans[c]
        let coeffs = out[c] + ch.coeffs
        let sf = ch.savedScaleFactors[ch.current]
        for b in 0..<numBands {
          let start = bands[b], end = min(bands[b + 1], len)
          guard end > start else { continue }
          let exponent = ch.quantStep - (ch.maxScaleFactor - sf[b]) * ch.scaleFactorStep
          var quant = Float(pow(10, Double(exponent) / 20))
          vDSP_vsmul(coeffs + start, 1, &quant, tmp + start, 1, vDSP_Length(end - start))
        }
        mdct.inverseHalf(tmp, coeffs, scale: scale)
      }
    }

    window()
    for c in channelIndexes {
      guard chans[c].curSubframe < chans[c].numSubframes else { return false }
      chans[c].curSubframe += 1
    }
    return true
  }

  /// Overlaps each channel's new subframe with the previous one through the sine window.
  private func window() {
    for c in channelIndexes {
      var winLen = chans[c].prevBlockLen
      var start = chans[c].coeffs - winLen / 2
      if subframeLen < winLen {
        start += (winLen - subframeLen) / 2
        winLen = subframeLen
      }
      let half = winLen / 2
      let x = out[c] + start
      windows[Self.log2(winLen) - Self.blockMinBits].withUnsafeBufferPointer { w in
        for k in 0..<half {
          let q = winLen - 1 - k
          let s0 = x[k], s1 = x[q]
          let wi = w[k], wj = w[q]
          x[k] = s0 * wj - s1 * wi
          x[q] = s0 * wi + s1 * wj
        }
      }
      chans[c].prevBlockLen = subframeLen
    }
  }

  // MARK: - Channel transforms

  private func decodeChannelTransform() -> Bool {
    numGroups = 0
    guard channels > 1 else { return true }
    guard !gb.bit() else { return false }
    var remaining = channelIndexes.count
    while remaining > 0, numGroups < channelIndexes.count {
      var g = Group()
      if remaining > 2 {
        for c in channelIndexes where !chans[c].grouped && gb.bit() {
          g.members[g.numChannels] = c
          g.numChannels += 1
          chans[c].grouped = true
        }
      } else {
        g.numChannels = remaining
        var k = 0
        for c in channelIndexes {
          if !chans[c].grouped, k < 8 {
            g.members[k] = c
            k += 1
          }
          chans[c].grouped = true
        }
      }
      let n = g.numChannels
      if n == 2 {
        if gb.bit() {
          guard !gb.bit() else { return false }
        } else {
          g.transform = true
          let v: Float = channels == 2 ? 1 : 0.70703125
          g.matrix[0] = v
          g.matrix[1] = -v
          g.matrix[2] = v
          g.matrix[3] = v
        }
      } else if n > 2 {
        if gb.bit() {
          g.transform = true
          if gb.bit() {
            decodeDecorrelationMatrix(&g)
          } else if n <= 6 {
            let start = WmaProTables.decorrelationStart[n]
            for i in 0..<(n * n) { g.matrix[i] = WmaProTables.decorrelation[start + i] }
          } else {
            for i in 0..<(n * n) { g.matrix[i] = Self.defaultDecorrelation[n][i] }
          }
        }
      }
      if g.transform {
        if !gb.bit() {
          for b in 0..<numBands { g.transformBand[b] = gb.bit() }
        } else {
          for b in 0..<numBands { g.transformBand[b] = true }
        }
      }
      remaining -= n
      groups[numGroups] = g
      numGroups += 1
    }
    return true
  }

  /// The default decorrelation of 7 and 8 coupled channels: the orthonormal DCT-II (channel r,
  /// basis k at r · n + k), rounded to 1/256 as the coded tables for 3–6 channels are.
  private static let defaultDecorrelation: [[Float]] = (0...8).map { n in
    guard n >= 7 else { return [] }
    return (0..<(n * n)).map { i in
      let r = Double(i / n), k = Double(i % n)
      let scale = (k == 0 ? 1 : 2) / Double(n)
      return Float((scale.squareRoot() * cos(.pi * (r + 0.5) * k / Double(n)) * 256).rounded() / 256)
    }
  }

  /// A decorrelation matrix built from coded rotation angles.
  private func decodeDecorrelationMatrix(_ g: inout Group) {
    let n = g.numChannels
    for i in 0..<(n * n) { g.matrix[i] = 0 }
    var rotation = [Int](repeating: 0, count: n * (n - 1) / 2)
    for i in rotation.indices { rotation[i] = gb.int(6) }
    for i in 0..<n { g.matrix[n * i + i] = gb.bit() ? 1 : -1 }
    var offset = 0
    for i in 1..<n {
      for x in 0..<i {
        for y in 0..<(i + 1) {
          let v1 = g.matrix[x * n + y], v2 = g.matrix[i * n + y]
          let a = rotation[offset + x]
          let sinv: Float, cosv: Float
          if a < 32 {
            sinv = sin64[a]
            cosv = sin64[32 - a]
          } else {
            sinv = sin64[64 - a]
            cosv = -sin64[a - 32]
          }
          g.matrix[y + x * n] = v1 * sinv - v2 * cosv
          g.matrix[y + i * n] = v1 * cosv + v2 * sinv
        }
      }
      offset += i
    }
  }

  private func inverseChannelTransform() {
    let bands = sfbOffsets[tableIdx]
    var data = [Float](repeating: 0, count: 8)
    for gi in 0..<numGroups where groups[gi].transform {
      let g = groups[gi]
      let n = g.numChannels
      let ptrs = (0..<n).map { out[g.members[$0]] + chans[g.members[$0]].coeffs }
      for b in 0..<numBands {
        let start = bands[b], end = min(bands[b + 1], subframeLen)
        guard end > start else { continue }
        if g.transformBand[b] {
          for y in start..<end {
            for k in 0..<n { data[k] = ptrs[k][y] }
            for k in 0..<n {
              var sum: Float = 0
              for m in 0..<n { sum += data[m] * g.matrix[k * n + m] }
              ptrs[k][y] = sum
            }
          }
        } else if channels == 2 {
          var v: Float = 181.0 / 128
          for k in 0..<min(n, 2) { vDSP_vsmul(ptrs[k] + start, 1, &v, ptrs[k] + start, 1, vDSP_Length(end - start)) }
        }
      }
    }
  }

  // MARK: - Scale factors and coefficients

  private func decodeScaleFactors() -> Bool {
    for c in channelIndexes {
      var ch = chans[c]
      ch.current = ch.scaleFactorIdx == 0 ? 1 : 0
      // Resample the last transmitted factors to this block size.
      if ch.reuseSf {
        let map = sfOffsets[tableIdx][ch.tableIdx]
        for b in 0..<numBands { ch.savedScaleFactors[ch.current][b] = ch.savedScaleFactors[ch.scaleFactorIdx][map[b]] }
      }
      if ch.curSubframe == 0 || gb.bit() {
        if !ch.reuseSf {
          ch.scaleFactorStep = gb.int(2) + 1
          var value = 45 / ch.scaleFactorStep
          for b in 0..<numBands {
            let delta = sfVlc.read(&gb)
            guard delta != NativeVlc.invalid else { return false }
            value += Int(delta)
            ch.savedScaleFactors[ch.current][b] = value
          }
        } else {
          var i = 0
          while i < numBands {
            let idx = Int(sfRlVlc.read(&gb))
            guard idx >= 0 else { return false }
            var skip: Int, value: Int, negative: Bool
            if idx == 0 {
              let code = gb.int(14)
              value = code >> 6
              negative = code & 1 == 0
              skip = (code & 0x3F) >> 1
            } else if idx == 1 {
              break
            } else {
              skip = WmaProTables.scaleRlRun[idx]
              value = WmaProTables.scaleRlLevel[idx]
              negative = !gb.bit()
            }
            i += skip
            guard i < numBands else { return false }
            ch.savedScaleFactors[ch.current][i] += negative ? -value : value
            i += 1
          }
        }
        ch.scaleFactorIdx = ch.current
        ch.tableIdx = tableIdx
        ch.reuseSf = true
      }
      let sf = ch.savedScaleFactors[ch.current]
      ch.maxScaleFactor = sf[0..<numBands].max() ?? 0
      chans[c] = ch
    }
    return true
  }

  /// An escaped large value: 8, 16, 24 or 31 bits.
  @inline(__always)
  private func largeValue() -> Int {
    var n = 8
    if gb.bit() {
      n += 8
      if gb.bit() {
        n += 8
        if gb.bit() { n += 7 }
      }
    }
    return gb.int(n)
  }

  private func decodeCoefficients(_ c: Int, into coeffs: UnsafeMutablePointer<Float>) -> Bool {
    let table = gb.bit() ? 1 : 0
    let vlc = coefVlc[table]
    var cur = 0
    var zeros = 0
    var runLevel = false
    let numVec = chans[c].numVecCoeffs
    // Vectors of four values (or two, or one, with escapes), until a long run of zeros.
    while (transmitNumVecCoeffs || !runLevel) && cur + 3 < numVec {
      let idx = Int(vec4Vlc.read(&gb))
      if idx < 0 {
        guard idx != Int(NativeVlc.invalid) else { return false }
        var i = 0
        while i < 4 {
          let pair = Int(vec2Vlc.read(&gb))
          if pair < 0 {
            guard pair != Int(NativeVlc.invalid) else { return false }
            var v0 = Int(vec1Vlc.read(&gb))
            if v0 == 100 { v0 += largeValue() }
            var v1 = Int(vec1Vlc.read(&gb))
            if v1 == 100 { v1 += largeValue() }
            guard v0 >= 0, v1 >= 0 else { return false }
            vals[i] = v0
            vals[i + 1] = v1
          } else {
            vals[i] = pair >> 4
            vals[i + 1] = pair & 0xF
          }
          i += 2
        }
      } else {
        vals[0] = idx >> 12
        vals[1] = (idx >> 8) & 0xF
        vals[2] = (idx >> 4) & 0xF
        vals[3] = idx & 0xF
      }
      for i in 0..<4 {
        if vals[i] != 0 {
          coeffs[cur] = gb.bit() ? Float(vals[i]) : -Float(vals[i])
          zeros = 0
        } else {
          coeffs[cur] = 0
          zeros += 1
          if zeros > subframeLen >> 8 { runLevel = true }
        }
        cur += 1
      }
    }
    // Run-level pairs for the rest.
    guard cur < subframeLen else { return true }
    vDSP_vclr(coeffs + cur, 1, vDSP_Length(subframeLen - cur))
    let runs = table == 1 ? WmaProTables.coef1Run : WmaProTables.coef0Run
    let levels = table == 1 ? WmaProTables.coef1Level : WmaProTables.coef0Level
    let mask = subframeLen - 1
    var offset = cur
    while offset < subframeLen {
      let code = Int(vlc.read(&gb))
      if code > 1 {
        offset += Int(runs[code])
        coeffs[offset & mask] = gb.bit() ? levels[code] : -levels[code]
      } else if code == 1 {
        break
      } else if code == 0 {
        let level = largeValue()
        if gb.bit() {
          if gb.bit() {
            guard !gb.bit() else { return false }
            offset += gb.int(escLen) + 4
          } else {
            offset += gb.int(2) + 1
          }
        }
        coeffs[offset & mask] = gb.bit() ? Float(level) : -Float(level)
      } else {
        return false
      }
      offset += 1
      if gb.exhausted { return false }
    }
    return offset <= subframeLen
  }
}
