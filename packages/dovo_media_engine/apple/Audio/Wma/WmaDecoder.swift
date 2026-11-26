// OWNER: NAT-09
//
// Dovo's own WMA 7 / WMA 8 decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5d). A WMA packet
// (block align bytes) is a superframe of frames; with the bit reservoir a frame may start in one
// packet and end in the next. Each frame splits into MDCT blocks of variable size; a block codes
// per channel a spectral envelope (exponents, as LSP coefficients or Huffman-coded band deltas),
// run-level coded coefficients, and noise substitution for high bands, optionally as mid/side.
// The inverse MDCT runs on vDSP, with sine windows of the overlapping block sizes.
//
// A frame's output needs the block before it, so the first two frames decoded are never output: at
// the start of a stream they are the encoder's delay (a frame of fade-in and the overlap it
// completes), after a seek they prime the overlap; there their time, and that of a frame begun
// before the packet, move the output's timestamp, and the decoder asks for a packet and four
// frames of pre-roll so the audio at the target comes out whole.
//
// Output is interleaved Float32, mono or stereo.

import Accelerate
import CoreMedia
import Foundation

final class WmaDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription

  private let version: Int
  private let blockAlign: Int
  private let useExpVlc: Bool
  private let useBitReservoir: Bool
  private let useVariableBlockLen: Bool
  private var useNoiseCoding = true
  private let frameLenBits: Int
  private let frameLen: Int
  private let blockSizes: Int
  private var byteOffsetBits = 0

  // Band layouts per block size.
  private var exponentSizes = [Int](repeating: 0, count: 5)
  private var exponentBands = [[Int]](repeating: [Int](repeating: 0, count: 25), count: 5)
  private var highBandStart = [Int](repeating: 0, count: 5)
  private var coefsStart = 0
  private var coefsEnd = [Int](repeating: 0, count: 5)
  private var exponentHighSizes = [Int](repeating: 0, count: 5)
  private var exponentHighBands = [[Int]](repeating: [Int](repeating: 0, count: 16), count: 5)

  // Codebooks.
  private let coefVlc: [NativeVlc]
  private let runTable: [[Int]]
  private let levelTable: [[Float]]
  private let expVlc: NativeVlc?
  private let gainVlc: NativeVlc?

  // Noise substitution.
  private static let noiseSize = 8192
  private var noiseTable = [Float](repeating: 0, count: WmaDecoder.noiseSize)
  private var noiseIndex = 0
  private var noiseMult: Float = 0.02

  /// 2·cos(π i / frameLen) for the LSP envelope.
  private let lspCos: [Float]
  /// 10^(i / 16) for i in -60 ..< 96.
  private static let powTable: [Float] = (-60..<96).map { Float(pow(10.0, Double($0) / 16)) }

  // Block state.
  private var resetBlockLengths = true
  private var blockLenBits: Int
  private var nextBlockLenBits: Int
  private var prevBlockLenBits: Int
  private var blockLen = 0
  private var blockPos = 0
  private var msStereo = false
  private var channelCoded = [Bool](repeating: false, count: 2)
  private var exponentsBsize = [Int](repeating: 0, count: 2)
  private var exponentsInitialized = [Bool](repeating: false, count: 2)
  private var maxExponent: [Float] = [1, 1]
  private var highBandCoded = [[Bool]](repeating: [Bool](repeating: false, count: 16), count: 2)
  private var highBandValues = [[Int]](repeating: [Int](repeating: 0, count: 16), count: 2)
  private var highPower = [Float](repeating: 0, count: 16)

  // Buffers.
  private static let blockMax = 2048
  private let exponents: [UnsafeMutablePointer<Float>]
  private let coefs1: [UnsafeMutablePointer<Float>]
  private let coefs: [UnsafeMutablePointer<Float>]
  /// Each channel's frame being assembled plus the overlap into the next (2 × frameLen).
  private let frameOut: [UnsafeMutablePointer<Float>]
  /// One block's full IMDCT output.
  private let output: UnsafeMutablePointer<Float>
  private let mdcts: [NativeMdct]
  private let windows: [[Float]]

  // Bit reservoir: the tail of the previous superframe.
  private static let maxSuperframe = 32768
  private let lastSuperframe: UnsafeMutablePointer<UInt8>
  private var lastSuperframeLen = 0
  private var lastBitOffset = 0

  /// Interleaved PCM of the packet being decoded.
  private var pcm: [Float] = []
  private var pcmFrames = 0
  /// Frames to decode without output after the start or a seek: the encoder's delay is two frames
  /// (the first fades in, the second completes the first overlap).
  private static let delayFrames = 2
  private var primingFrames = WmaDecoder.delayFrames
  /// Frames the current packet decoded or lost before its first output frame.
  private var framesBeforeOutput = 0
  /// The length of one packet's audio, for the pre-roll.
  private let packetNs: Int64

  init?(format f: WmaFormat) {
    guard f.codec == .v1 || f.codec == .v2, f.sampleRate <= 50000, f.channels <= 2, f.bitRate > 0, f.blockAlign > 0,
          let speakers = NativeSpeakerLayouts.waveDefault(f.channels),
          let outFormat = NativePcm.format(rate: Double(f.sampleRate), speakers: speakers) else { return nil }
    version = f.codec == .v1 ? 1 : 2
    sampleRate = Double(f.sampleRate)
    channels = f.channels
    outputFormat = outFormat
    blockAlign = f.blockAlign
    packetNs = f.bitRate > 0 ? Bytes.ns(Double(f.blockAlign * 8) / Double(f.bitRate) * 1_000_000_000) : 0

    let flags2 = (version == 1 ? f.extra16(2) : f.extra16(4)) ?? 0
    useExpVlc = flags2 & 1 != 0
    useBitReservoir = flags2 & 2 != 0
    var variable = flags2 & 4 != 0
    if version == 2, f.extra.count >= 8, f.extra16(4) == 0xD, variable { variable = false }
    useVariableBlockLen = variable

    frameLenBits = WmaFormat.frameLengthBits(sampleRate: f.sampleRate, version: version)
    frameLen = 1 << frameLenBits
    blockLenBits = frameLenBits
    nextBlockLenBits = frameLenBits
    prevBlockLenBits = frameLenBits
    if variable {
      var nb = ((flags2 >> 3) & 3) + 1
      if f.bitRate / f.channels >= 32000 { nb += 2 }
      nb = min(nb, frameLenBits - 7)
      blockSizes = nb + 1
    } else {
      blockSizes = 1
    }

    // The coefficient codebooks for the bit rate (set up with the band layouts below).
    var sampleRate1 = f.sampleRate
    if version == 2 {
      for rate in [44100, 22050, 16000, 11025, 8000] where sampleRate1 >= rate {
        sampleRate1 = rate
        break
      }
    }
    let bps = Float(f.bitRate) / Float(f.channels * f.sampleRate)
    let bps1 = f.channels == 2 ? bps * 1.6 : bps
    var table = 2
    if f.sampleRate >= 32000 {
      if bps1 < 0.72 { table = 0 } else if bps1 < 1.16 { table = 1 }
    }
    var vlcs: [NativeVlc] = [], runs: [[Int]] = [], levels: [[Float]] = []
    for k in 0..<2 {
      let t = WmaTables.coef[table * 2 + k]
      vlcs.append(NativeVlc(codes: t.codes, lengths: t.lengths))
      var run = [Int](repeating: 0, count: t.codes.count), level = [Float](repeating: 0, count: t.codes.count)
      var i = 2, value: Float = 1, li = 0
      while i < t.codes.count, li < t.levels.count {
        for j in 0..<Int(t.levels[li]) where i < t.codes.count {
          run[i] = j
          level[i] = value
          i += 1
        }
        li += 1
        value += 1
      }
      runs.append(run)
      levels.append(level)
    }
    coefVlc = vlcs
    runTable = runs
    levelTable = levels
    expVlc = useExpVlc ? NativeVlc(codes: WmaTables.scaleFactorCodes, lengths: WmaTables.scaleFactorLengths) : nil
    let cosStep = Double.pi / Double(1 << frameLenBits)
    lspCos = (0..<(1 << frameLenBits)).map { Float(2 * cos(cosStep * Double($0))) }

    exponents = (0..<2).map { _ in Self.buffer(Self.blockMax) }
    coefs1 = (0..<2).map { _ in Self.buffer(Self.blockMax) }
    coefs = (0..<2).map { _ in Self.buffer(Self.blockMax) }
    frameOut = (0..<2).map { _ in Self.buffer(Self.blockMax * 2) }
    output = Self.buffer(Self.blockMax * 2)
    var transforms: [NativeMdct] = [], wins: [[Float]] = []
    for k in 0..<blockSizes {
      let length = (1 << frameLenBits) >> k
      guard let mdct = NativeMdct(size: 2 * length) else { return nil }
      transforms.append(mdct)
      wins.append(NativeMdct.sineWindow(length))
    }
    mdcts = transforms
    windows = wins
    lastSuperframe = .allocate(capacity: Self.maxSuperframe + 16)
    lastSuperframe.initialize(repeating: 0, count: Self.maxSuperframe + 16)

    // Rate-dependent parameters: noise coding and the high band start.
    byteOffsetBits = Self.log2(Int(bps * Float(frameLen) / 8 + 0.5)) + 2
    guard byteOffsetBits + 3 <= 25 else { return nil }
    var highFreq = Float(f.sampleRate) * 0.5
    switch sampleRate1 {
    case 44100:
      if bps1 >= 0.61 { useNoiseCoding = false } else { highFreq *= 0.4 }
    case 22050:
      if bps1 >= 1.16 { useNoiseCoding = false } else if bps1 >= 0.72 { highFreq *= 0.7 } else { highFreq *= 0.6 }
    case 16000:
      highFreq *= bps > 0.5 ? 0.5 : 0.3
    case 11025:
      highFreq *= 0.7
    case 8000:
      if bps <= 0.625 { highFreq *= 0.5 } else if bps > 0.75 { useNoiseCoding = false } else { highFreq *= 0.65 }
    default:
      if bps >= 0.8 { highFreq *= 0.75 } else if bps >= 0.6 { highFreq *= 0.6 } else { highFreq *= 0.5 }
    }
    gainVlc = useNoiseCoding ? NativeVlc(pairs: Self.pairs(WmaTables.noiseGain), offset: -18) : nil
    setUpBands(sampleRate: f.sampleRate, highFreq: highFreq)

    if useNoiseCoding {
      noiseMult = useExpVlc ? 0.02 : 0.04
      var seed: UInt32 = 1
      let norm = Float(1.0 / Double(1 << 31) * 3.0.squareRoot() * Double(noiseMult))
      for i in 0..<Self.noiseSize {
        seed = seed &* 314159 &+ 1
        noiseTable[i] = Float(Int32(bitPattern: seed)) * norm
      }
    }
  }

  deinit {
    (exponents + coefs1 + coefs + frameOut).forEach { $0.deallocate() }
    output.deallocate()
    lastSuperframe.deallocate()
  }

  private static func buffer(_ count: Int) -> UnsafeMutablePointer<Float> {
    let p = UnsafeMutablePointer<Float>.allocate(capacity: count)
    p.initialize(repeating: 0, count: count)
    return p
  }

  private static func pairs(_ flat: [Int]) -> [[Int]] {
    stride(from: 0, to: flat.count - 1, by: 2).map { [flat[$0], flat[$0 + 1]] }
  }

  /// floor(log2(v)) (0 for v ≤ 1).
  private static func log2(_ v: Int) -> Int { v <= 1 ? 0 : Int.bitWidth - 1 - v.leadingZeroBitCount }

  /// Exponent bands, coefficient ranges and noise bands for every block size.
  private func setUpBands(sampleRate rate: Int, highFreq: Float) {
    coefsStart = version == 1 ? 3 : 0
    for k in 0..<blockSizes {
      let blockLen = frameLen >> k
      if version == 1 {
        // WMA 7 derives its bands from the critical frequencies (always into the first slot).
        var lpos = 0, i = 0
        while i < 25 {
          let pos = min((blockLen * 2 * WmaTables.criticalFreqs[i] + (rate >> 1)) / rate, blockLen)
          exponentBands[0][i] = pos - lpos
          if pos >= blockLen {
            i += 1
            break
          }
          lpos = pos
          i += 1
        }
        exponentSizes[0] = i
      } else {
        let a = frameLenBits - 7 - k
        var table: [Int]?
        if a < 3 {
          if rate >= 44100 {
            table = WmaTables.exponentBands44100[a]
          } else if rate >= 32000 {
            table = WmaTables.exponentBands32000[a]
          } else if rate >= 22050 {
            table = WmaTables.exponentBands22050[a]
          }
        }
        if let table {
          let n = table[0]
          for i in 0..<n { exponentBands[k][i] = table[1 + i] }
          exponentSizes[k] = n
        } else {
          var j = 0, lpos = 0
          for i in 0..<25 {
            var pos = (blockLen * 2 * WmaTables.criticalFreqs[i] + (rate << 1)) / (4 * rate)
            pos <<= 2
            pos = min(pos, blockLen)
            if pos > lpos {
              exponentBands[k][j] = pos - lpos
              j += 1
            }
            if pos >= blockLen { break }
            lpos = pos
          }
          exponentSizes[k] = j
        }
      }
      coefsEnd[k] = (frameLen - (frameLen * 9) / 100) >> k
      highBandStart[k] = Int(Float(blockLen * 2) * highFreq / Float(rate) + 0.5)
      var j = 0, pos = 0
      for i in 0..<exponentSizes[k] {
        var start = pos
        pos += exponentBands[k][i]
        var end = pos
        start = max(start, highBandStart[k])
        end = min(end, coefsEnd[k])
        if end > start, j < 16 {
          exponentHighBands[k][j] = end - start
          j += 1
        }
      }
      exponentHighSizes[k] = j
    }
  }

  func reset() {
    lastSuperframeLen = 0
    lastBitOffset = 0
    resetBlockLengths = true
    exponentsInitialized = [false, false]
    primingFrames = Self.delayFrames
    for c in 0..<channels { vDSP_vclr(frameOut[c], 1, vDSP_Length(Self.blockMax * 2)) }
  }

  /// The last frame's second half, which only the next frame's overlap would complete: at the end
  /// of the stream it is the last frameLen samples of the sound.
  func drain(ptsNs: Int64) -> CMSampleBuffer? {
    defer { reset() }
    guard primingFrames == 0 else { return nil }
    if pcm.count < frameLen * channels { pcm += [Float](repeating: 0, count: frameLen * channels - pcm.count) }
    pcm.withUnsafeMutableBufferPointer { out in
      var zero: Float = 0
      for c in 0..<channels {
        vDSP_vsadd(frameOut[c], 1, &zero, out.baseAddress! + c, channels, vDSP_Length(frameLen))
      }
    }
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(start: $0.baseAddress, count: frameLen * channels), frames: frameLen,
                       format: outputFormat, ptsNs: ptsNs)
    }
  }

  /// A packet (it may finish a frame begun before it), the priming frames and one more.
  var preRollNs: Int64 { packetNs + Int64(Double((Self.delayFrames + 2) * frameLen) / sampleRate * 1_000_000_000) }

  // MARK: - Packets

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    pcmFrames = 0
    framesBeforeOutput = 0
    packet.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      var offset = 0
      while offset + blockAlign <= raw.count {
        let mark = pcmFrames
        if !decodeSuperframe(base + offset, blockAlign) {
          lastSuperframeLen = 0
          pcmFrames = mark
        }
        offset += blockAlign
      }
    }
    guard pcmFrames > 0 else { return nil }
    // At the very start the skipped frame is the encoder's delay, not time on the timeline.
    let shift = ptsNs > 0 ? Int64(Double(framesBeforeOutput * frameLen) / sampleRate * 1_000_000_000) : 0
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(start: $0.baseAddress, count: pcmFrames * channels), frames: pcmFrames,
                       format: outputFormat, ptsNs: ptsNs + shift)
    }
  }

  /// One packet; false on a bitstream error.
  private func decodeSuperframe(_ buf: UnsafePointer<UInt8>, _ size: Int) -> Bool {
    var gb = NativeMsbBits(buf, count: size)
    var frames = 1
    if useBitReservoir {
      gb.skip(4)
      frames = gb.int(4) - (lastSuperframeLen <= 0 ? 1 : 0)
      if frames <= 0 {
        // No frame ends here: the whole packet continues the pending frame.
        guard frames == 0, gb.bitsLeft > 8, lastSuperframeLen + size - 1 <= Self.maxSuperframe else { return false }
        memcpy(lastSuperframe + lastSuperframeLen, buf + 1, size - 1)
        lastSuperframeLen += size - 1
        return true
      }
      let bitOffset = gb.int(byteOffsetBits + 3)
      guard bitOffset <= gb.bitsLeft else { return false }
      // The end of a frame whose start was never seen (after a seek or an error) is lost.
      if lastSuperframeLen <= 0, bitOffset > 0, pcmFrames == 0 { framesBeforeOutput += 1 }
      if lastSuperframeLen > 0 {
        // The frame begun in the previous packet: its tail is the first bitOffset bits here.
        guard lastSuperframeLen + (bitOffset + 7) >> 3 <= Self.maxSuperframe else { return false }
        var q = lastSuperframe + lastSuperframeLen
        var left = bitOffset
        while left > 7 {
          q.pointee = UInt8(gb.read(8))
          q += 1
          left -= 8
        }
        if left > 0 {
          q.pointee = UInt8(gb.read(left) << UInt32(8 - left))
          q += 1
        }
        q.pointee = 0
        var reader = NativeMsbBits(UnsafePointer(lastSuperframe), count: lastSuperframeLen + (bitOffset + 7) >> 3 + 1,
                                   bitLimit: lastSuperframeLen * 8 + bitOffset, bitOffset: lastBitOffset)
        guard decodeFrame(&reader) else { return false }
        frames -= 1
      }
      // The frames that start in this packet.
      let start = bitOffset + 4 + 4 + byteOffsetBits + 3
      guard start < Self.maxSuperframe * 8, start <= size * 8 else { return false }
      var reader = NativeMsbBits(buf + (start >> 3), count: size - (start >> 3), bitOffset: start & 7)
      resetBlockLengths = true
      for _ in 0..<frames {
        guard decodeFrame(&reader) else { return false }
      }
      // Keep the start of the frame that continues in the next packet.
      var pos = reader.position + (start & ~7)
      lastBitOffset = pos & 7
      pos >>= 3
      let length = size - pos
      guard length >= 0, length <= Self.maxSuperframe else { return false }
      lastSuperframeLen = length
      if length > 0 { memcpy(lastSuperframe, buf + pos, length) }
      return true
    }
    return decodeFrame(&gb)
  }

  /// One frame: its blocks, then frameLen samples per channel into [pcm].
  private func decodeFrame(_ gb: inout NativeMsbBits) -> Bool {
    blockPos = 0
    while true {
      guard let last = decodeBlock(&gb), !gb.exhausted else { return false }
      if last { break }
    }
    let emit = primingFrames == 0
    if emit {
      let needed = (pcmFrames + frameLen) * channels
      if pcm.count < needed { pcm += [Float](repeating: 0, count: needed - pcm.count) }
    } else {
      primingFrames -= 1
      if pcmFrames == 0 { framesBeforeOutput += 1 }
    }
    pcm.withUnsafeMutableBufferPointer { out in
      for c in 0..<channels {
        if emit {
          var zero: Float = 0
          vDSP_vsadd(frameOut[c], 1, &zero, out.baseAddress! + pcmFrames * channels + c, channels, vDSP_Length(frameLen))
        }
        // The second half becomes the start of the next frame.
        memmove(frameOut[c], frameOut[c] + frameLen, frameLen * MemoryLayout<Float>.size)
        vDSP_vclr(frameOut[c] + frameLen, 1, vDSP_Length(frameLen))
      }
    }
    if emit { pcmFrames += frameLen }
    return true
  }

  // MARK: - Blocks

  /// One block; true when it ends the frame, nil on an error.
  private func decodeBlock(_ gb: inout NativeMsbBits) -> Bool? {
    if useVariableBlockLen {
      let n = Self.log2(blockSizes - 1) + 1
      if resetBlockLengths {
        resetBlockLengths = false
        let prev = gb.int(n)
        guard prev < blockSizes else { return nil }
        prevBlockLenBits = frameLenBits - prev
        let cur = gb.int(n)
        guard cur < blockSizes else { return nil }
        blockLenBits = frameLenBits - cur
      } else {
        prevBlockLenBits = blockLenBits
        blockLenBits = nextBlockLenBits
      }
      let next = gb.int(n)
      guard next < blockSizes else { return nil }
      nextBlockLenBits = frameLenBits - next
    } else {
      nextBlockLenBits = frameLenBits
      prevBlockLenBits = frameLenBits
      blockLenBits = frameLenBits
    }
    let bsize = frameLenBits - blockLenBits
    guard bsize >= 0, bsize < blockSizes else { return nil }
    blockLen = 1 << blockLenBits
    guard blockPos + blockLen <= frameLen else { return nil }

    if channels == 2 { msStereo = gb.bit() }
    var anyCoded = false
    for c in 0..<channels {
      channelCoded[c] = gb.bit()
      anyCoded = anyCoded || channelCoded[c]
    }

    if anyCoded {
      guard decodeSpectrum(&gb, bsize: bsize) else { return nil }
    }

    // Inverse MDCT, window and overlap-add into the frame.
    let mdct = mdcts[bsize]
    let n4 = blockLen / 2
    for c in 0..<channels {
      if channelCoded[c] {
        // The transform's sign convention is the Vorbis one; WMA's output is its negative.
        mdct.inverse(coefs[c], output, scale: -1.0 / 32768)
      } else if !(msStereo && c == 1) {
        vDSP_vclr(output, 1, vDSP_Length(blockLen * 2))
      }
      // (A mid/side block with no side channel: the right channel reuses the left's output.)
      window(into: frameOut[c] + (frameLen / 2 + blockPos - n4), bsize: bsize)
    }
    blockPos += blockLen
    return blockPos >= frameLen
  }

  /// Gains, exponents and coefficients of the coded channels, into [coefs].
  private func decodeSpectrum(_ gb: inout NativeMsbBits, bsize: Int) -> Bool {
    // Total gain (7-bit pieces until one is below 127) sets the escape length.
    var totalGain = 1
    while true {
      guard gb.bitsLeft >= 7 else { return false }
      let a = gb.int(7)
      totalGain += a
      if a != 127 { break }
    }
    let coefBits = totalGain < 15 ? 13 : totalGain < 32 ? 12 : totalGain < 40 ? 11 : totalGain < 45 ? 10 : 9
    let n = coefsEnd[bsize] - coefsStart
    var coefCount = [n, n]

    if useNoiseCoding, let gainVlc {
      for c in 0..<channels where channelCoded[c] {
        for i in 0..<exponentHighSizes[bsize] {
          highBandCoded[c][i] = gb.bit()
          if highBandCoded[c][i] { coefCount[c] -= exponentHighBands[bsize][i] }
        }
      }
      for c in 0..<channels where channelCoded[c] {
        var value: Int?
        for i in 0..<exponentHighSizes[bsize] where highBandCoded[c][i] {
          if let v = value {
            let delta = gainVlc.read(&gb)
            guard delta != NativeVlc.invalid else { return false }
            value = v + Int(delta)
          } else {
            value = gb.int(7) - 19
          }
          highBandValues[c][i] = value!
        }
      }
    }

    // Exponents (short blocks may reuse the previous ones).
    if blockLenBits == frameLenBits || gb.bit() {
      for c in 0..<channels where channelCoded[c] {
        if useExpVlc {
          guard decodeExponentsVlc(&gb, channel: c) else { return false }
        } else {
          decodeExponentsLsp(&gb, channel: c)
        }
        exponentsBsize[c] = bsize
        exponentsInitialized[c] = true
      }
    }
    for c in 0..<channels where channelCoded[c] && !exponentsInitialized[c] { return false }

    // Run-level coded coefficients (the side channel of a mid/side block has its own tables).
    for c in 0..<channels {
      if channelCoded[c] {
        let t = c == 1 && msStereo ? 1 : 0
        vDSP_vclr(coefs1[c], 1, vDSP_Length(blockLen))
        guard decodeRunLevel(&gb, table: t, into: coefs1[c], count: coefCount[c], coefBits: coefBits) else { return false }
      }
      if version == 1 && channels >= 2 { gb.seek(toBit: (gb.position + 7) & ~7) }
    }

    // Reconstruction.
    var norm = 1 / Float(blockLen / 2)
    if version == 1 { norm *= Float(blockLen / 2).squareRoot() }
    for c in 0..<channels where channelCoded[c] {
      reconstruct(channel: c, bsize: bsize, totalGain: totalGain, norm: norm, coefCount: coefCount[c])
    }

    if msStereo && channelCoded[1] {
      if !channelCoded[0] {
        vDSP_vclr(coefs[0], 1, vDSP_Length(blockLen))
        channelCoded[0] = true
      }
      // Mid/side to left/right: L = M + S, R = M − S.
      let len = vDSP_Length(blockLen)
      vDSP_vsub(coefs[1], 1, coefs[0], 1, output, 1, len)
      vDSP_vadd(coefs[0], 1, coefs[1], 1, coefs[0], 1, len)
      memcpy(coefs[1], output, blockLen * MemoryLayout<Float>.size)
    }
    return true
  }

  /// Spectral coefficients from the quantized values, exponents and noise of channel [c].
  private func reconstruct(channel c: Int, bsize: Int, totalGain: Int, norm: Float, coefCount: Int) {
    let exps = exponents[c]
    let esize = exponentsBsize[c]
    let mult = Float(pow(10, Double(totalGain) * 0.05)) / maxExponent[c] * norm
    let src = coefs1[c]
    var out = coefs[c]
    @inline(__always) func exp(_ base: Int, _ i: Int) -> Float { exps[base + ((i << bsize) >> esize)] }

    guard useNoiseCoding else {
      for _ in 0..<coefsStart {
        out.pointee = 0
        out += 1
      }
      for i in 0..<coefCount { out[i] = src[i] * exps[(i << bsize) >> esize] * mult }
      out += coefCount
      let tail = blockLen - coefsEnd[bsize]
      if tail > 0 { vDSP_vclr(out, 1, vDSP_Length(tail)) }
      return
    }

    // Very low frequencies: noise.
    for i in 0..<coefsStart {
      out.pointee = noiseTable[noiseIndex] * exps[(i << bsize) >> esize] * mult
      out += 1
      noiseIndex = (noiseIndex + 1) & (Self.noiseSize - 1)
    }
    // Power of each noise-substituted high band.
    let highCount = exponentHighSizes[bsize]
    var lastHigh = 0
    var base = (highBandStart[bsize] << bsize) >> esize
    for j in 0..<highCount {
      let n = exponentHighBands[bsize][j]
      if highBandCoded[c][j] {
        var e2: Float = 0
        for i in 0..<n {
          let v = exp(base, i)
          e2 += v * v
        }
        highPower[j] = e2 / Float(n)
        lastHigh = j
      }
      base += (n << bsize) >> esize
    }
    // Main and high frequencies.
    var coded = 0
    base = (coefsStart << bsize) >> esize
    for j in -1..<highCount {
      let n = j < 0 ? highBandStart[bsize] - coefsStart : exponentHighBands[bsize][j]
      if j >= 0 && highBandCoded[c][j] {
        // Noise at the coded power.
        var m = (highPower[j] / highPower[lastHigh]).squareRoot()
        m *= Float(pow(10, Double(highBandValues[c][j]) * 0.05))
        m /= maxExponent[c] * noiseMult
        m *= norm
        for i in 0..<n {
          out.pointee = noiseTable[noiseIndex] * exp(base, i) * m
          out += 1
          noiseIndex = (noiseIndex + 1) & (Self.noiseSize - 1)
        }
      } else {
        // Coded values plus a little noise.
        for i in 0..<max(n, 0) {
          out.pointee = (src[coded] + noiseTable[noiseIndex]) * exp(base, i) * mult
          out += 1
          coded += 1
          noiseIndex = (noiseIndex + 1) & (Self.noiseSize - 1)
        }
      }
      base += (max(n, 0) << bsize) >> esize
    }
    // Very high frequencies: noise at the last exponent.
    let tail = blockLen - coefsEnd[bsize]
    let lastExp = exps[max(0, base + ((-(1 << bsize)) >> esize))]
    let m = mult * lastExp
    for _ in 0..<max(tail, 0) {
      out.pointee = noiseTable[noiseIndex] * m
      out += 1
      noiseIndex = (noiseIndex + 1) & (Self.noiseSize - 1)
    }
  }

  /// Windows the IMDCT output in [output] into the frame at [out]: the left half rises over the
  /// overlap with the previous block, the right half falls over the overlap with the next.
  private func window(into out: UnsafeMutablePointer<Float>, bsize: Int) {
    if blockLenBits <= prevBlockLenBits {
      windows[bsize].withUnsafeBufferPointer {
        vDSP_vma(output, 1, $0.baseAddress!, 1, out, 1, out, 1, vDSP_Length(blockLen))
      }
    } else {
      let len = 1 << prevBlockLenBits
      let n = (blockLen - len) / 2
      windows[frameLenBits - prevBlockLenBits].withUnsafeBufferPointer {
        vDSP_vma(output + n, 1, $0.baseAddress!, 1, out + n, 1, out + n, 1, vDSP_Length(len))
      }
      memcpy(out + n + len, output + n + len, n * MemoryLayout<Float>.size)
    }
    let right = out + blockLen, input = output + blockLen
    if blockLenBits <= nextBlockLenBits {
      windows[bsize].withUnsafeBufferPointer {
        vDSP_vmul(input, 1, $0.baseAddress! + (blockLen - 1), -1, right, 1, vDSP_Length(blockLen))
      }
    } else {
      let len = 1 << nextBlockLenBits
      let n = (blockLen - len) / 2
      memcpy(right, input, n * MemoryLayout<Float>.size)
      windows[frameLenBits - nextBlockLenBits].withUnsafeBufferPointer {
        vDSP_vmul(input + n, 1, $0.baseAddress! + (len - 1), -1, right + n, 1, vDSP_Length(len))
      }
      vDSP_vclr(right + n + len, 1, vDSP_Length(n))
    }
  }

  // MARK: - Exponents and coefficients

  /// Exponents from 10 LSP coefficients (the envelope of an all-pole filter).
  private func decodeExponentsLsp(_ gb: inout NativeMsbBits, channel c: Int) {
    var lsp = [Float](repeating: 0, count: 10)
    for i in 0..<10 {
      let v = gb.int(i == 0 || i >= 8 ? 3 : 4)
      let row = WmaTables.lspCodebook[i]
      lsp[i] = v < row.count ? row[v] : 0
    }
    var maxValue: Float = 0
    let out = exponents[c]
    for i in 0..<blockLen {
      var p: Float = 0.5, q: Float = 0.5
      let w = lspCos[i]
      var j = 1
      while j < 10 {
        q *= w - lsp[j - 1]
        p *= w - lsp[j]
        j += 2
      }
      p *= p * (2 - w)
      q *= q * (2 + w)
      let v = 1 / (p + q).squareRoot().squareRoot()
      maxValue = max(maxValue, v)
      out[i] = v
    }
    maxExponent[c] = maxValue
  }

  /// Exponents as Huffman-coded deltas per band.
  private func decodeExponentsVlc(_ gb: inout NativeMsbBits, channel c: Int) -> Bool {
    guard let expVlc else { return false }
    let bands = exponentBands[frameLenBits - blockLenBits]
    let out = exponents[c]
    var q = 0, band = 0
    var maxScale: Float = 0
    var last: Int
    func fill(_ value: Float) {
      let n = band < bands.count ? bands[band] : 0
      band += 1
      // A zero-sized band still takes four values.
      let count = min(n > 0 ? n : 4, Self.blockMax - q)
      for i in 0..<count { out[q + i] = value }
      q += count
    }
    if version == 1 {
      last = gb.int(5) + 10
      let v = Self.powTable[last + 60]
      maxScale = v
      fill(v)
    } else {
      last = 36
    }
    while q < blockLen {
      let code = expVlc.read(&gb)
      guard code != NativeVlc.invalid else { return false }
      last += Int(code) - 60
      guard last + 60 >= 0, last + 60 < Self.powTable.count else { return false }
      let v = Self.powTable[last + 60]
      maxScale = max(maxScale, v)
      fill(v)
    }
    maxExponent[c] = maxScale
    return true
  }

  /// Run-level coded coefficients (an escape codes level and run directly).
  private func decodeRunLevel(_ gb: inout NativeMsbBits, table t: Int, into out: UnsafeMutablePointer<Float>,
                              count: Int, coefBits: Int) -> Bool {
    let vlc = coefVlc[t], runs = runTable[t], levels = levelTable[t]
    let mask = blockLen - 1
    var offset = 0
    while offset < count {
      let code = Int(vlc.read(&gb))
      if code > 1 {
        offset += runs[code]
        let positive = gb.bit()
        out[offset & mask] = positive ? levels[code] : -levels[code]
      } else if code == 1 {
        break
      } else if code == 0 {
        let level = gb.int(coefBits)
        offset += gb.int(frameLenBits)
        let positive = gb.bit()
        out[offset & mask] = Float(positive ? level : -level)
      } else {
        return false
      }
      offset += 1
      if gb.exhausted { return false }
    }
    return offset <= count
  }
}
