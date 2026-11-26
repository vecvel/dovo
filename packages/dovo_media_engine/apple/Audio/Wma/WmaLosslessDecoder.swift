// OWNER: NAT-09
//
// Dovo's own WMA 9 Lossless decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5d): 16 or 24 bits,
// up to 8 channels. Packets and frames are framed like WMA Professional (a bit reservoir across
// packets, frames tiled into per-channel subframes). A subframe is raw PCM or adaptive-Golomb
// coded residuals, which a cascade of sign-sign LMS filters (per channel), an optional
// multichannel LMS, inter-channel decorrelation and a fixed adaptive filter turn back into the
// exact samples. All of it is integer arithmetic with the format's wrap-around semantics.
//
// Real-time-mode streams (the V3 RTM flag) may add a fixed linear predictor per subframe (order up
// to 32, coefficients with their own integer and fraction bits). It is undone per channel after
// the LMS cascade, before the multichannel stages, with its history kept across subframes and
// cleared at seekable tiles. Tiles flagged as arithmetic coded are dropped (the decoder waits for
// the next seekable tile): no encoder writes them; the flag is reserved in every known stream.
//
// Output is interleaved Float32 in WAVE channel-mask order.

import CoreMedia
import Foundation

final class WmaLosslessDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription

  private static let maxSubframes = 32
  private static let maxOrder = 256
  private static let maxFrameBytes = 32768

  private let blockAlign: Int
  private let bitsPerSample: Int
  private let lenPrefix: Bool
  private let dynamicRangeCompression: Bool
  private let v3Rtm: Bool
  private let samplesPerFrame: Int
  private let log2FrameSize: Int
  private let maxNumSubframes: Int
  private let minSamplesPerSubframe: Int

  private struct Channel {
    var numSubframes = 0
    var subframeLen = [Int](repeating: 0, count: 33)
    var curSubframe = 0
    var decodedSamples = 0
    var transientCounter = 0
  }

  /// One cascaded LMS filter of a channel (a class: its history is updated in place per sample).
  private final class Lms {
    var order = 0
    var scaling = 0
    var coefsend = 0
    var bitsend = 0
    var coefs = [Int16](repeating: 0, count: WmaLosslessDecoder.maxOrder)
    var prev = [Int32](repeating: 0, count: WmaLosslessDecoder.maxOrder * 2)
    var updates = [Int16](repeating: 0, count: WmaLosslessDecoder.maxOrder * 2)
    var recent = 0
  }

  private var chans: [Channel]
  private var lms: [[Lms]]
  private var lmsCount: [Int]
  private var residues: [[Int32]]
  private var isChannelCoded: [Bool]
  private var updateSpeed: [Int]
  private var transient: [Bool]
  private var transientPos: [Int]
  private var aveSum: [UInt32]
  private var seekableTile = false
  private var doAcFilter = false
  private var doInterChDecorr = false
  private var doMclms = false
  private var acOrder = 0
  private var acScaling = 0
  private var acCoeffs = [Int32](repeating: 0, count: 16)
  private var acPrev: [[Int32]]
  private var mclmsOrder = 0
  private var mclmsScaling = 0
  private var mclmsCoeffs: [Int32]
  private var mclmsCoeffsCur: [Int32]
  private var mclmsPrev: [Int32]
  private var mclmsUpdates: [Int32]
  private var mclmsRecent = 0
  private var movaveScaling = 0
  private var quantStepsize = 1
  // The real-time mode's linear predictor: order, fraction bits, per channel its coefficients and
  // its last [order] outputs (newest first).
  private static let maxLpcOrder = 32
  private var doLpc = false
  private var lpcOrder = 0
  private var lpcScaling = 0
  private var lpcCoefs: [[Int32]]
  private var lpcHistory: [[Int32]]

  // Packet and frame state.
  private let reservoir: NativeBitReservoir
  private var gb: NativeMsbBits
  private var frameOffset = 0
  private var packetSequence = 0
  private var packetLoss = true
  private var parsedAllSubframes = false
  private var channelIndexes: [Int] = []
  /// Per channel, the samples of the frame being decoded (as output integers) and how many.
  private var frameSamples: [[Int32]]
  private var written: [Int]

  private var pcm: [Float] = []
  private var pcmFrames = 0

  init?(format f: WmaFormat) {
    guard f.codec == .lossless, f.extra.count >= 18, let flags = f.extra16(14), let mask = f.extra32(2),
          let bits = f.extra16(0), bits == 16 || bits == 24 else { return nil }
    let count = mask != 0 ? mask.nonzeroBitCount : f.channels
    guard count > 0, count <= 8, f.blockAlign <= 1 << 21,
          let speakers = WmaFormat.speakers(mask: mask, channels: count),
          let outFormat = NativePcm.format(rate: Double(f.sampleRate), speakers: speakers) else { return nil }
    sampleRate = Double(f.sampleRate)
    channels = count
    outputFormat = outFormat
    blockAlign = f.blockAlign
    bitsPerSample = bits
    log2FrameSize = Int.bitWidth - 1 - f.blockAlign.leadingZeroBitCount + 4
    lenPrefix = flags & 0x40 != 0
    dynamicRangeCompression = flags & 0x80 != 0
    v3Rtm = flags & 0x100 != 0
    samplesPerFrame = 1 << WmaFormat.frameLengthBits(sampleRate: f.sampleRate, version: 3, flags: flags)
    let log2MaxSubframes = (flags & 0x38) >> 3
    maxNumSubframes = 1 << log2MaxSubframes
    minSamplesPerSubframe = samplesPerFrame / maxNumSubframes
    guard samplesPerFrame <= 1 << 14, maxNumSubframes <= Self.maxSubframes, minSamplesPerSubframe > 0 else { return nil }

    chans = [Channel](repeating: Channel(), count: count)
    lms = (0..<count).map { _ in (0..<8).map { _ in Lms() } }
    lmsCount = [Int](repeating: 0, count: count)
    residues = [[Int32]](repeating: [Int32](repeating: 0, count: 1 << 14), count: count)
    isChannelCoded = [Bool](repeating: false, count: count)
    updateSpeed = [Int](repeating: 8, count: count)
    transient = [Bool](repeating: false, count: count)
    transientPos = [Int](repeating: 0, count: count)
    aveSum = [UInt32](repeating: 0, count: count)
    acPrev = [[Int32]](repeating: [Int32](repeating: 0, count: 16), count: count)
    lpcCoefs = [[Int32]](repeating: [Int32](repeating: 0, count: Self.maxLpcOrder), count: count)
    lpcHistory = [[Int32]](repeating: [Int32](repeating: 0, count: Self.maxLpcOrder), count: count)
    mclmsCoeffs = [Int32](repeating: 0, count: 8 * 8 * 32)
    mclmsCoeffsCur = [Int32](repeating: 0, count: 64)
    mclmsPrev = [Int32](repeating: 0, count: 8 * 2 * 32)
    mclmsUpdates = [Int32](repeating: 0, count: 8 * 2 * 32)
    reservoir = NativeBitReservoir(capacity: Self.maxFrameBytes * count)
    gb = reservoir.reader(from: 0)
    frameSamples = [[Int32]](repeating: [Int32](repeating: 0, count: 1 << 14), count: count)
    written = [Int](repeating: 0, count: count)
  }

  func reset() {
    packetLoss = true
    reservoir.reset()
    gb = reservoir.reader(from: 0)
    // Decoding resumes at the next seekable tile (it clears the filters).
    for c in 0..<channels { lms[c][0].order = 0 }
  }

  // MARK: - Packets

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    pcmFrames = 0
    packet.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      var offset = 0
      while offset < raw.count {
        decodePacket(base + offset, min(blockAlign, raw.count - offset))
        offset += blockAlign
      }
    }
    guard pcmFrames > 0 else { return nil }
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(start: $0.baseAddress, count: pcmFrames * channels), frames: pcmFrames,
                       format: outputFormat, ptsNs: ptsNs)
    }
  }

  /// The frames whose bits the last packet left in the reservoir: a packet's tail starts the next
  /// frame, and the last packet's tail holds whole frames that no later packet releases.
  func drain(ptsNs: Int64) -> CMSampleBuffer? {
    pcmFrames = 0
    if !packetLoss, !lenPrefix {
      var more = true
      while more, !packetLoss, reservoir.bitCount > gb.position { more = decodeFrame() }
    }
    reset()
    guard pcmFrames > 0 else { return nil }
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(start: $0.baseAddress, count: pcmFrames * channels), frames: pcmFrames,
                       format: outputFormat, ptsNs: ptsNs)
    }
  }

  private func saveBits(_ source: inout NativeMsbBits, _ count: Int, append: Bool) {
    if !append {
      frameOffset = source.position & 7
      reservoir.reset(lead: frameOffset)
    }
    guard count > 0, reservoir.fits(count + 1) else {
      packetLoss = true
      reservoir.reset()
      gb = reservoir.reader(from: 0)
      return
    }
    reservoir.append(&source, count)
    gb = reservoir.reader(from: frameOffset)
  }

  private func decodePacket(_ buf: UnsafePointer<UInt8>, _ bytes: Int) {
    let size = bytes * 8
    var pgb = NativeMsbBits(buf, count: bytes)
    let sequence = pgb.int(4)
    pgb.skip(2) // seekable frame in packet, spliced packet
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
      saveBits(&pgb, prevBits, append: true)
      // A frame that also fills the rest of this packet continues in the next one.
      if prevBits < remaining, !packetLoss { _ = decodeFrame() }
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

  private func decodeFrame() -> Bool {
    let start = gb.position
    var len = 0
    if lenPrefix { len = gb.int(log2FrameSize) }
    guard decodeTileHeader() else {
      packetLoss = true
      return false
    }
    if dynamicRangeCompression { gb.skip(8) }
    var frameLength = samplesPerFrame
    if gb.bit() {
      let bits = Int.bitWidth - 1 - (samplesPerFrame * 2).leadingZeroBitCount
      if gb.bit() { gb.skip(bits) }
      if gb.bit() {
        frameLength -= gb.int(bits)
        guard frameLength > 0 else {
          packetLoss = true
          return false
        }
      }
    }
    parsedAllSubframes = false
    for c in 0..<channels {
      chans[c].decodedSamples = 0
      chans[c].curSubframe = 0
      written[c] = 0
    }
    while !parsedAllSubframes {
      let decoded = chans[0].decodedSamples
      guard decodeSubframe(), !gb.exhausted else {
        packetLoss = true
        emit(min(decoded, frameLength))
        return false
      }
    }
    emit(frameLength)

    if lenPrefix {
      let used = gb.position - start
      guard len == used + 2 else {
        packetLoss = true
        return false
      }
      gb.skip(len - used - 1)
    }
    return gb.bit()
  }

  /// Appends [count] samples per channel of the frame to [pcm].
  private func emit(_ count: Int) {
    guard count > 0 else { return }
    let needed = (pcmFrames + count) * channels
    if pcm.count < needed { pcm += [Float](repeating: 0, count: needed - pcm.count) }
    let scale: Float = bitsPerSample == 16 ? 1.0 / 32768 : 1.0 / 2_147_483_648
    pcm.withUnsafeMutableBufferPointer { dst in
      let base = dst.baseAddress! + pcmFrames * channels
      for c in 0..<channels {
        frameSamples[c].withUnsafeBufferPointer { src in
          for i in 0..<count { base[i * channels + c] = Float(src[i]) * scale }
        }
      }
    }
    pcmFrames += count
  }

  private func decodeTileHeader() -> Bool {
    var numSamples = [Int](repeating: 0, count: channels)
    var contains = [Bool](repeating: false, count: channels)
    var channelsForCur = channels
    var minChannelLen = 0
    for c in 0..<channels { chans[c].numSubframes = 0 }
    let fixed = gb.bit() || maxNumSubframes == 1
    repeat {
      var inUse = false
      for c in 0..<channels {
        if numSamples[c] == minChannelLen {
          contains[c] = fixed || channelsForCur == 1 || minChannelLen == samplesPerFrame - minSamplesPerSubframe
            || gb.bit()
          inUse = inUse || contains[c]
        } else {
          contains[c] = false
        }
      }
      guard inUse else { return false }
      // The subframe length as a multiple of the shortest (implied for the last possible one).
      var len = minSamplesPerSubframe
      if minChannelLen != samplesPerFrame - minSamplesPerSubframe {
        let bits = Int.bitWidth - 1 - max(maxNumSubframes - 1, 1).leadingZeroBitCount + 1
        len = minSamplesPerSubframe * (gb.int(bits) + 1)
        guard len <= samplesPerFrame else { return false }
      }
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
    return true
  }

  // MARK: - Subframes

  private func decodeSubframe() -> Bool {
    var offset = samplesPerFrame
    var len = samplesPerFrame
    var totalSamples = samplesPerFrame * channels
    for c in 0..<channels where offset > chans[c].decodedSamples {
      offset = chans[c].decodedSamples
      len = chans[c].subframeLen[chans[c].curSubframe]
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

    seekableTile = gb.bit()
    if seekableTile {
      clearBuffers()
      guard !gb.bit() else { return false } // arithmetic coding: written by no encoder (file comment)
      doAcFilter = gb.bit()
      doInterChDecorr = gb.bit()
      doMclms = gb.bit()
      if doAcFilter { decodeAcFilter() }
      if doMclms { decodeMclms() }
      guard decodeCdlms() else { return false }
      movaveScaling = gb.int(3)
      quantStepsize = gb.int(8) + 1
      resetCodec()
    }

    let rawPcm = gb.bit()
    guard rawPcm || lms[0][0].order > 0 else { return false } // waiting for a seekable tile

    for c in 0..<channels { isChannelCoded[c] = true }
    doLpc = false
    if !rawPcm {
      for c in 0..<channels { isChannelCoded[c] = gb.bit() }
      if v3Rtm, gb.bit() { decodeLpc() }
    }
    guard gb.bitsLeft >= 1 else { return false }
    let padding = gb.bit() ? gb.int(5) : 0

    if rawPcm {
      let bits = bitsPerSample - padding
      guard bits > 0 else { return false }
      for c in 0..<channels {
        for j in 0..<len { residues[c][j] = Int32(truncatingIfNeeded: gb.readSigned(bits)) }
      }
    } else {
      guard bitsPerSample >= padding else { return false }
      for c in 0..<channels {
        if isChannelCoded[c] {
          guard decodeResidues(c, count: len) else { return false }
          if seekableTile { useHighUpdateSpeed(c) } else { useNormalUpdateSpeed(c) }
          revertCdlms(c, count: len)
          if doLpc { revertLpc(c, count: len) }
        } else {
          for j in 0..<len { residues[c][j] = 0 }
        }
      }
      if doMclms { revertMclms(len) }
      if doInterChDecorr, channels == 2, isChannelCoded[0] || isChannelCoded[1] {
        for i in 0..<len {
          residues[0][i] = residues[0][i] &- (residues[1][i] >> 1)
          residues[1][i] = residues[1][i] &+ residues[0][i]
        }
      }
      if doAcFilter { revertAcFilter(len) }
      if quantStepsize != 1 {
        let q = Int32(truncatingIfNeeded: quantStepsize)
        for c in 0..<channels {
          for j in 0..<len { residues[c][j] = residues[c][j] &* q }
        }
      }
    }

    // The output samples of the channels in this subframe.
    for c in channelIndexes {
      let n = chans[c].subframeLen[chans[c].curSubframe]
      let at = written[c]
      guard at + n <= frameSamples[c].count else { return false }
      for j in 0..<n {
        let r = residues[c][j]
        if bitsPerSample == 16 {
          frameSamples[c][at + j] = Int32(Int16(truncatingIfNeeded: Int32(Int16(truncatingIfNeeded: r)) << padding))
        } else {
          frameSamples[c][at + j] = Int32(bitPattern: UInt32(bitPattern: r) &* (256 << UInt32(padding)))
        }
      }
      written[c] = at + n
    }
    for c in channelIndexes {
      guard chans[c].curSubframe < chans[c].numSubframes else { return false }
      chans[c].curSubframe += 1
    }
    return true
  }

  // MARK: - Filter parameters

  private func clearBuffers() {
    for i in 0..<16 { acCoeffs[i] = 0 }
    for c in 0..<channels {
      for i in 0..<16 { acPrev[c][i] = 0 }
      for l in 0..<lms[c].count {
        for i in 0..<Self.maxOrder { lms[c][l].coefs[i] = 0 }
        for i in 0..<(Self.maxOrder * 2) {
          lms[c][l].prev[i] = 0
          lms[c][l].updates[i] = 0
        }
      }
      aveSum[c] = 0
      for i in 0..<Self.maxLpcOrder {
        lpcCoefs[c][i] = 0
        lpcHistory[c][i] = 0
      }
    }
    doLpc = false
    for i in mclmsCoeffs.indices { mclmsCoeffs[i] = 0 }
    for i in mclmsCoeffsCur.indices { mclmsCoeffsCur[i] = 0 }
    for i in mclmsPrev.indices {
      mclmsPrev[i] = 0
      mclmsUpdates[i] = 0
    }
  }

  private func resetCodec() {
    mclmsRecent = mclmsOrder * channels
    for c in 0..<channels {
      for l in 0..<lmsCount[c] { lms[c][l].recent = lms[c][l].order }
      chans[c].transientCounter = samplesPerFrame
      transient[c] = true
      transientPos[c] = 0
    }
  }

  private func decodeAcFilter() {
    acOrder = gb.int(4) + 1
    acScaling = gb.int(4)
    for i in 0..<acOrder { acCoeffs[i] = Int32(gb.int(acScaling) + 1) }
  }

  @inline(__always)
  private static func bitsFor(_ v: Int) -> Int {
    // ceil(log2(v)) for v ≥ 1.
    var b = v <= 1 ? 0 : Int.bitWidth - 1 - v.leadingZeroBitCount
    if 1 << b < v { b += 1 }
    return b
  }

  private func decodeMclms() {
    mclmsOrder = (gb.int(4) + 1) * 2
    mclmsScaling = gb.int(4)
    if gb.bit() {
      let sendBits = gb.int(Self.bitsFor(mclmsScaling + 1)) + 2
      for i in 0..<(mclmsOrder * channels * channels) {
        mclmsCoeffs[i] = Int32(Int16(truncatingIfNeeded: gb.int(sendBits)))
      }
      for i in 0..<channels {
        for c in 0..<i { mclmsCoeffsCur[i * channels + c] = Int32(Int16(truncatingIfNeeded: gb.int(sendBits))) }
      }
    }
  }

  private func decodeCdlms() -> Bool {
    let sendCoefs = gb.bit()
    for c in 0..<channels {
      lmsCount[c] = gb.int(3) + 1
      for l in 0..<lmsCount[c] {
        lms[c][l].order = (gb.int(7) + 1) * 8
        guard lms[c][l].order <= Self.maxOrder else {
          lms[0][0].order = 0
          return false
        }
      }
      for l in 0..<lmsCount[c] { lms[c][l].scaling = gb.int(4) }
      if sendCoefs {
        for l in 0..<lmsCount[c] {
          lms[c][l].coefsend = gb.int(Self.bitsFor(lms[c][l].order)) + 1
          lms[c][l].bitsend = gb.int(Self.bitsFor(lms[c][l].scaling + 1)) + 2
          let shiftLeft = 32 - lms[c][l].bitsend
          let shiftRight = 32 - lms[c][l].scaling - 2
          for j in 0..<lms[c][l].coefsend {
            // Unsigned shifts, as the format defines them.
            let raw = UInt32(truncatingIfNeeded: gb.int(lms[c][l].bitsend)) << UInt32(shiftLeft)
            lms[c][l].coefs[j] = Int16(truncatingIfNeeded: raw >> UInt32(shiftRight))
          }
        }
      }
    }
    return true
  }

  /// The real-time mode's linear predictor: order, fraction bits, integer bits, then each
  /// channel's coefficients as signed values of fraction + integer bits.
  private func decodeLpc() {
    lpcOrder = gb.int(5) + 1
    lpcScaling = gb.int(4)
    let bits = lpcScaling + gb.int(3) + 1
    for c in 0..<channels {
      for i in 0..<lpcOrder { lpcCoefs[c][i] = Int32(truncatingIfNeeded: gb.readSigned(bits)) }
    }
    doLpc = true
  }

  /// Undoes the linear predictor on channel [c]: each sample is its residual plus the rounded
  /// prediction from the previous [lpcOrder] samples.
  private func revertLpc(_ c: Int, count: Int) {
    let order = lpcOrder, shift = Int64(lpcScaling)
    let round: Int64 = shift > 0 ? 1 << (shift - 1) : 0
    lpcCoefs[c].withUnsafeBufferPointer { coefs in
      lpcHistory[c].withUnsafeMutableBufferPointer { history in
        residues[c].withUnsafeMutableBufferPointer { r in
          for i in 0..<count {
            var p: Int64 = 0
            for k in 0..<order { p += Int64(coefs[k]) * Int64(history[k]) }
            let sample = r[i] &+ Int32(truncatingIfNeeded: (p + round) >> shift)
            r[i] = sample
            var k = order - 1
            while k > 0 {
              history[k] = history[k - 1]
              k -= 1
            }
            history[0] = sample
          }
        }
      }
    }
  }

  // MARK: - Residuals

  private func decodeResidues(_ c: Int, count: Int) -> Bool {
    var i = 0
    transient[c] = gb.bit()
    if transient[c] {
      transientPos[c] = gb.int(Int.bitWidth - 1 - count.leadingZeroBitCount)
      if transientPos[c] != 0 { transient[c] = false }
      chans[c].transientCounter = max(chans[c].transientCounter, samplesPerFrame / 2)
    } else if chans[c].transientCounter > 0 {
      transient[c] = true
    }
    if seekableTile {
      let mean = UInt32(gb.int(bitsPerSample))
      aveSum[c] = mean << UInt32(movaveScaling + 1)
      residues[c][0] = Int32(truncatingIfNeeded: gb.readSigned(doInterChDecorr ? bitsPerSample + 1 : bitsPerSample))
      i = 1
    }
    let shift = UInt32(movaveScaling)
    while i < count {
      var quotient: UInt32 = 0
      while gb.bit() {
        quotient &+= 1
        guard gb.bitsLeft > 0 else { return false }
      }
      if quotient >= 32 { quotient &+= UInt32(truncatingIfNeeded: gb.int(gb.int(5) + 1)) }
      let mean = (aveSum[c] &+ (1 << shift)) >> (shift + 1)
      var residue: UInt32
      if mean <= 1 {
        residue = quotient
      } else {
        let remBits = Self.bitsFor(Int(mean))
        residue = (quotient << UInt32(remBits)) &+ UInt32(truncatingIfNeeded: gb.int(remBits))
      }
      aveSum[c] = residue &+ aveSum[c] &- (aveSum[c] >> shift)
      residue = (residue >> 1) ^ (0 &- (residue & 1))
      residues[c][i] = Int32(bitPattern: residue)
      i += 1
    }
    return true
  }

  // MARK: - Filters

  private func useHighUpdateSpeed(_ c: Int) {
    guard updateSpeed[c] != 16 else { return }
    for l in stride(from: lmsCount[c] - 1, through: 0, by: -1) {
      let start = v3Rtm ? lms[c][l].recent : 0
      for k in 0..<lms[c][l].order { lms[c][l].updates[start + k] = lms[c][l].updates[start + k] &* 2 }
    }
    updateSpeed[c] = 16
  }

  private func useNormalUpdateSpeed(_ c: Int) {
    guard updateSpeed[c] != 8 else { return }
    for l in stride(from: lmsCount[c] - 1, through: 0, by: -1) {
      let start = v3Rtm ? lms[c][l].recent : 0
      for k in 0..<lms[c][l].order { lms[c][l].updates[start + k] /= 2 }
    }
    updateSpeed[c] = 8
  }

  /// Undoes the cascade of sign-sign LMS predictors of channel [c], last filter first.
  private func revertCdlms(_ c: Int, count: Int) {
    let range = Int32(1) << Int32(bitsPerSample - 1)
    let speed = Int16(updateSpeed[c])
    for l in stride(from: lmsCount[c] - 1, through: 0, by: -1) {
      let f = lms[c][l]
      let order = f.order
      guard order > 0 else { continue }
      f.coefs.withUnsafeMutableBufferPointer { coefs in
        f.prev.withUnsafeMutableBufferPointer { prev in
          f.updates.withUnsafeMutableBufferPointer { updates in
            residues[c].withUnsafeMutableBufferPointer { res in
              for i in 0..<count {
                let residue = res[i]
                let sign: Int16 = residue > 0 ? 1 : residue < 0 ? -1 : 0
                var sum: Int32 = 0
                let r = f.recent
                for k in 0..<order {
                  sum = sum &+ Int32(coefs[k]) &* prev[r + k]
                  coefs[k] = coefs[k] &+ sign &* updates[r + k]
                }
                let pred = (Int32(bitPattern: UInt32(1) << UInt32(f.scaling)) >> 1) &+ sum
                let input = residue &+ (pred >> Int32(f.scaling))
                // Push the new sample into the filter's history.
                var recent = f.recent
                if recent > 0 {
                  recent -= 1
                } else {
                  for k in 0..<order {
                    prev[order + k] = prev[k]
                    updates[order + k] = updates[k]
                  }
                  recent = order - 1
                }
                prev[recent] = min(max(input, -range), range - 1)
                updates[recent] = input > 0 ? speed : input < 0 ? -speed : 0
                updates[recent + (order >> 4)] >>= 2
                updates[recent + (order >> 3)] >>= 1
                f.recent = recent
                res[i] = input
              }
            }
          }
        }
      }
    }
  }

  /// Undoes the multichannel LMS predictor.
  private func revertMclms(_ count: Int) {
    let order = mclmsOrder, n = channels
    let range = Int32(1) << Int32(bitsPerSample - 1)
    var pred = [Int32](repeating: 0, count: n)
    for i in 0..<count {
      // Predict.
      for ch in 0..<n {
        pred[ch] = 0
        guard isChannelCoded[ch] else { continue }
        var p: Int32 = 0
        for k in 0..<(order * n) { p = p &+ mclmsPrev[k + mclmsRecent] &* mclmsCoeffs[k + order * n * ch] }
        for k in 0..<ch { p = p &+ residues[k][i] &* mclmsCoeffsCur[k + n * ch] }
        p = p &+ (Int32(bitPattern: UInt32(1) << UInt32(mclmsScaling)) >> 1)
        p >>= Int32(mclmsScaling)
        pred[ch] = p
        residues[ch][i] = residues[ch][i] &+ p
      }
      // Update.
      for ch in 0..<n {
        let error = residues[ch][i] &- pred[ch]
        if error > 0 {
          for k in 0..<(order * n) {
            mclmsCoeffs[k + ch * order * n] = Int32(Int16(truncatingIfNeeded: mclmsCoeffs[k + ch * order * n] &+ mclmsUpdates[mclmsRecent + k]))
          }
          for j in 0..<ch {
            mclmsCoeffsCur[ch * n + j] = Int32(Int16(truncatingIfNeeded: mclmsCoeffsCur[ch * n + j] &+ Self.sign(residues[j][i])))
          }
        } else if error < 0 {
          for k in 0..<(order * n) {
            mclmsCoeffs[k + ch * order * n] = Int32(Int16(truncatingIfNeeded: mclmsCoeffs[k + ch * order * n] &- mclmsUpdates[mclmsRecent + k]))
          }
          for j in 0..<ch {
            mclmsCoeffsCur[ch * n + j] = Int32(Int16(truncatingIfNeeded: mclmsCoeffsCur[ch * n + j] &- Self.sign(residues[j][i])))
          }
        }
      }
      for ch in stride(from: n - 1, through: 0, by: -1) {
        mclmsRecent -= 1
        mclmsPrev[mclmsRecent] = min(max(residues[ch][i], -range), range - 1)
        mclmsUpdates[mclmsRecent] = Self.sign(residues[ch][i])
      }
      if mclmsRecent == 0 {
        for k in 0..<(order * n) {
          mclmsPrev[order * n + k] = mclmsPrev[k]
          mclmsUpdates[order * n + k] = mclmsUpdates[k]
        }
        mclmsRecent = n * order
      }
    }
  }

  @inline(__always)
  private static func sign(_ v: Int32) -> Int32 { v > 0 ? 1 : v < 0 ? -1 : 0 }

  /// Undoes the fixed adaptive filter on every channel.
  private func revertAcFilter(_ count: Int) {
    let order = acOrder, scaling = Int32(acScaling)
    for c in 0..<channels {
      for i in 0..<min(order, count) {
        var pred: Int32 = 0
        for j in 0..<order {
          pred = pred &+ (i <= j ? acCoeffs[j] &* acPrev[c][j - i] : residues[c][i - j - 1] &* acCoeffs[j])
        }
        residues[c][i] = residues[c][i] &+ (pred >> scaling)
      }
      if order < count {
        for i in order..<count {
          var pred: Int32 = 0
          for j in 0..<order { pred = pred &+ residues[c][i - j - 1] &* acCoeffs[j] }
          residues[c][i] = residues[c][i] &+ (pred >> scaling)
        }
      }
      for j in stride(from: order - 1, through: 0, by: -1) {
        acPrev[c][j] = count <= j ? acPrev[c][j - count] : residues[c][count - j - 1]
      }
    }
  }
}
