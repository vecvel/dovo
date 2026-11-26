// OWNER: NAT-05
//
// Dovo's DTS decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a): plays a Matroska `A_DTS` track —
// DTS core, DTS-ES (XCH / XXCH), DTS 96/24 (X96), DTS-HD High Resolution Audio (core extensions in
// the extension substream, XBR) and DTS-HD Master Audio. A packet whose extension substream carries
// XLL decodes losslessly, bit-exact: the integer core is reduced to each channel set's resolution
// and added to the residual, embedded downmixes are undone and, above 96 kHz, the frequency bands
// are assembled (two up to 192 kHz, four up to 384 kHz). A DTS:X frame's height channels are
// decoded over its 7.1 bed. Any other packet plays its core with the extensions it carries.
//
// The core may also travel inside the extension substream (a packet with no backward-compatible
// core frame: the asset's core range), and an asset may be lossless only (no core at all). XLL
// frames that peak bit rate smoothing splits over several substreams are joined before decoding
// (DtsLosslessSmoothing).
//
// A DTS-UHD (DTS:X Profile 2/3) stream also comes as `A_DTS`: its frames start with a DTS-UHD sync
// word and go to DtsUhdDecoder, whose format this decoder then reports.

import CoreMedia
import Foundation

final class DtsDecoder: NativePcmDecoder {
  private(set) var sampleRate: Double
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription
  /// Speaker positions (DtsSpeakerMask bits) of the output channels, in output order.
  private var positions: [Int]

  private let core: DtsCoreDecoder
  private let lossless = DtsLosslessDecoder()
  /// XLL frames split over substreams (peak bit rate smoothing) are joined here.
  private var smoothing = DtsLosslessSmoothing()
  private var pcm: [Float] = []
  private var playedLossless = false
  /// Whether a frame has been decoded since the last seek (the first XLL frame after one plays its
  /// core, as the reference decoder does when there are several channel sets).
  private var residualReady = false
  /// The stream carries DTS:X height channels.
  private var heightsSeen = false
  /// Per channel set: the top-level band assembly history of four-band (384 kHz) streams.
  private var bandCarry: [[[Int32]]] = []
  /// The DTS-UHD decoder, once the stream shows a DTS-UHD sync word.
  private var uhd: DtsUhdDecoder?
  private let containerRate: Double
  private let containerChannels: Int

  /// The DTS:X heights (Lh, Rh, Lhr, Rhr) and the 7.1 bed speakers each is folded into (−3 dB).
  private static let heightPositions = [DtsSpeakerMask.leftHeight, DtsSpeakerMask.rightHeight,
                                        DtsSpeakerMask.leftRearHeight, DtsSpeakerMask.rightRearHeight]
  private static let foldPositions = [DtsSpeakerMask.left, DtsSpeakerMask.right, DtsSpeakerMask.leftRear,
                                      DtsSpeakerMask.rightRear]
  private static let heightFold: Int32 = 23170 // √½ in Q15
  /// The 7.1 bed the heights are coded over: C L R LFE Lsr Rsr, plus a surround pair.
  private static let bedMask = 0x1 | 0x2 | 0x4 | 0x20 | 0x80 | 0x100
  private static let surroundMask = 0x8 | 0x10 | 0x200 | 0x400

  /// A decoder for a track of [channels] at [sampleRate] (the container's values); the stream
  /// confirms the layout.
  init?(sampleRate: Double, channels: Int) {
    guard let core = DtsCoreDecoder(sampleRate: sampleRate, channels: min(channels, 6)) else { return nil }
    self.core = core
    containerRate = sampleRate
    containerChannels = channels
    self.sampleRate = core.sampleRate
    self.channels = core.channels
    positions = DtsSpeakerMask.positions(core.mask)
    outputFormat = core.outputFormat
  }

  func reset() {
    core.reset()
    residualReady = false
    bandCarry = []
    smoothing.reset()
    uhd?.reset()
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    if uhd != nil || DtsUhdDecoder.isUhd(packet) {
      if uhd == nil { uhd = DtsUhdDecoder(sampleRate: containerRate, channels: containerChannels) }
      guard let uhd else { return nil }
      let out = uhd.decode(packet, ptsNs: ptsNs)
      sampleRate = uhd.sampleRate
      channels = uhd.channels
      outputFormat = uhd.outputFormat
      return out
    }
    let bytes = [UInt8](packet)
    // A backward-compatible core frame, then (4-byte aligned) the extension substream; or the
    // extension substream alone, its asset carrying the core (if any) and the extensions.
    var coreOffset: Int?
    var substream: DtsExtensionSubstream?
    if let header = DtsCoreHeader.parse(packet), header.frameSize <= packet.count {
      coreOffset = 0
      let aligned = (header.frameSize + 3) & ~3
      substream = DtsExtensionSubstream.parse(packet, at: aligned)
        ?? (aligned != header.frameSize ? DtsExtensionSubstream.parse(packet, at: header.frameSize) : nil)
    } else if let exss = DtsExtensionSubstream.parse(packet, at: 0) {
      substream = exss
      coreOffset = exss.assets.first?.core?.offset
    } else {
      return nil
    }
    let asset = substream?.assets.first
    var frame: DtsLosslessFrame?
    if let asset, let xll = asset.lossless {
      frame = smoothing.frame(bytes, xll, oneToOne: asset.oneToOne, decoder: lossless)
    } else {
      smoothing.reset()
    }
    if frame?.heightsPresent == true { heightsSeen = true }

    guard let coreOffset else {
      // A lossless-only asset: every channel is coded whole (no residuals over a core).
      guard let frame, !frame.sets.contains(where: { $0.residual.contains(true) }),
            let produced = combine(frame) else { return nil }
      residualReady = true
      return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: ptsNs) }
    }
    guard let header = core.parse(packet, at: coreOffset, asset: asset, lossless: frame != nil) else { return nil }

    if let frame {
      // A 96 kHz lossless stream over a 48 kHz core needs the core synthesized at 96 kHz.
      let wide = frame.sets.first?.sampleRate == 96000 && header.sampleRate == 48000
      guard core.synthesize(wide ? .wide : .off) != nil else { return nil }
      let produced = combine(frame)
      residualReady = true
      if let produced {
        return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: ptsNs) }
      }
    } else {
      guard core.synthesize(.auto) != nil else { return nil }
      residualReady = true
    }
    return corePcm(ptsNs: ptsNs)
  }

  private func configure(positions wanted: [Int], rate: Double) {
    guard wanted != positions || rate != sampleRate else { return }
    let speakers = wanted.compactMap(DtsSpeakerMask.speaker)
    guard let format = NativePcm.format(rate: rate, speakers: speakers) else { return }
    positions = wanted
    channels = speakers.count
    sampleRate = rate
    outputFormat = format
  }

  /// The core frame with its extensions. Once a stream has played losslessly its layout is kept (a
  /// damaged XLL frame plays its core in the same channels), so the output format does not flip
  /// mid-stream.
  private func corePcm(ptsNs: Int64) -> CMSampleBuffer? {
    core.finishPlayback()
    let corePositions = DtsSpeakerMask.positions(core.mask)
    let rate = Double(core.outputRate), frames = core.frames
    if !playedLossless || rate != sampleRate {
      configure(positions: corePositions, rate: rate)
      core.interleave()
      return core.pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
    }
    let width = positions.count
    pcm = [Float](repeating: 0, count: frames * width)
    let scale = 1 / Float(8_388_608)
    for position in corePositions {
      guard let o = positions.firstIndex(of: position)
              ?? (position == DtsSpeakerMask.leftSurround ? positions.firstIndex(of: DtsSpeakerMask.leftSide) : nil)
              ?? (position == DtsSpeakerMask.rightSurround ? positions.firstIndex(of: DtsSpeakerMask.rightSide) : nil)
      else { continue }
      let samples = core.output[position]
      for n in 0..<min(frames, samples.count) { pcm[n * width + o] = Float(DtsFixed.clip23(samples[n])) * scale }
    }
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  /// The lossless frame into [pcm]; the frames produced, or nil to play the core instead.
  private func combine(_ frame: DtsLosslessFrame) -> Int? {
    var sets = frame.sets
    guard let first = sets.first, first.bands.first?.msb.first?.isEmpty == false else { return nil }

    // The first frame after a seek of a multi-set stream with residuals plays lossy: every channel
    // the core carries is the core alone, and no downmix is undone.
    let residualSets = sets.filter { $0.residual.contains(true) }.count
    let recovery = !residualReady && residualSets > 0 && sets.count > 1
    var scalableLsbs = frame.scalableLsbs
    if recovery {
      for k in sets.indices {
        sets[k].clear()
        for c in 0..<sets[k].channelCount
        where !sets[k].residual[c] && core.corePosition(for: sets[k].positions[c]) != nil {
          sets[k].residual[c] = true
        }
        if !sets[k].primary { sets[k].downmixEmbedded = false }
        sets[k].fixedLsbWidth = 0
      }
      scalableLsbs = false
    }

    // Each set: the core added to its residual channels, then the MSB/LSB parts joined.
    for k in sets.indices {
      if sets[k].residual.contains(true) { guard addCore(&sets, k) else { return nil } }
      if scalableLsbs { sets[k].assemble(band: 0) }
      for band in sets[k].bands.indices.dropFirst() { sets[k].assemble(band: band) }
    }

    // Undo embedded hierarchical downmixes (each downmixed set subtracts its contribution from the
    // sets below it), band by band.
    for i in 1..<max(1, sets.count) where sets[i].isHierarchicalDownmix {
      for band in sets[i].bands.indices where sets[i].bands[band].downmixEmbedded { undoDownmix(&sets, i, band: band) }
    }

    // Above 96 kHz: the frequency bands joined into the full rate.
    let bandCount = sets.map(\.bands.count).max() ?? 1
    if bandCount > 1 {
      if bandCarry.count != sets.count { bandCarry = [[[Int32]]](repeating: [], count: sets.count) }
      for k in sets.indices { sets[k].assembleFrequencyBands(carry: &bandCarry[k]) }
    }

    // Output channels by position (the first set carrying a position wins).
    var byPosition: [Int: [Int32]] = [:]
    for set in sets {
      for (i, position) in set.positions.enumerated()
      where position >= 0 && DtsSpeakerMask.speaker(position) != nil && byPosition[position] == nil {
        byPosition[position] = set.bands[0].msb[i]
      }
    }
    var mask = byPosition.keys.reduce(0) { $0 | 1 << $1 }
    // After the band assembly: above 96 kHz a frame holds twice (or four times) band 0's samples.
    let frames = sets[0].bands[0].msb[0].count

    // DTS:X heights over a 7.1 bed: decoded, or silent when this frame's did not decode.
    var heights: [[Int32]]?
    if heightsSeen, bandCount == 1, mask & ~Self.surroundMask == Self.bedMask, mask.nonzeroBitCount == 8 {
      if let decoded = frame.heights, !recovery {
        var h = decoded
        if scalableLsbs { h.assemble(band: 0) }
        let adjust = Int32(first.pcmBits - h.pcmBits)
        heights = h.bands[0].msb.map { channel in adjust > 0 ? channel.map { $0 &<< adjust } : channel }
      } else {
        heights = nil
      }
      for (i, position) in Self.heightPositions.enumerated() {
        byPosition[position] = heights?[i] ?? [Int32](repeating: 0, count: frames)
      }
      mask |= Self.heightPositions.reduce(0) { $0 | 1 << $1 }
    }

    let wanted = DtsSpeakerMask.positions(mask)
    configure(positions: wanted, rate: Double(first.sampleRate * bandCount))
    playedLossless = true
    let storage = first.storageBits == 16 ? 16 : 24
    let shift = Int32(storage - first.pcmBits)
    // Heights come out of the bed at output resolution (the bed may be coded at fewer bits).
    var unshifted = Set<Int>()
    if let heights {
      for i in 0..<4 {
        let height = heights[i].map { $0 &<< shift }
        let bed = byPosition[Self.foldPositions[i]] ?? []
        byPosition[Self.heightPositions[i]] = height
        byPosition[Self.foldPositions[i]] = (0..<min(bed.count, height.count)).map {
          (bed[$0] &<< shift) &- DtsFixed.mul(height[$0], Self.heightFold, 15)
        }
        unshifted.insert(Self.heightPositions[i])
        unshifted.insert(Self.foldPositions[i])
      }
    }
    let limit = Int32(1) << (storage - 1)
    let scale = 1 / Float(limit)
    let width = positions.count
    if pcm.count != frames * width { pcm = [Float](repeating: 0, count: frames * width) }
    for (o, position) in positions.enumerated() {
      guard let samples = byPosition[position] else {
        for n in 0..<frames { pcm[n * width + o] = 0 }
        continue
      }
      let s = unshifted.contains(position) ? 0 : shift
      for n in 0..<frames {
        let v = n < samples.count ? max(-limit, min(limit - 1, samples[n] &<< s)) : 0
        pcm[n * width + o] = Float(v) * scale
      }
    }
    return frames
  }

  /// Adds the core to the residual channels of set [k] at the set's resolution (undoing the
  /// pre-scale of an embedded downmix); false when the core does not match.
  private func addCore(_ sets: inout [DtsLosslessChannelSet], _ k: Int) -> Bool {
    let set = sets[k]
    let frames = set.bands[0].msb.first?.count ?? 0
    guard set.sampleRate == core.outputRate, frames == core.frames else { return false }
    let downmix = set.hierarchical ? sets.indices.first { $0 > k && sets[$0].isHierarchicalDownmix } : nil
    for ch in 0..<set.channelCount where set.residual[ch] {
      guard let position = core.corePosition(for: set.positions[ch]) else { return false }
      let shift = 24 - set.pcmBits + set.lsbWidth(band: 0, channel: ch)
      guard shift >= 0, shift <= 24 else { return false }
      let round: Int64 = shift > 0 ? 1 << (shift - 1) : 0
      let source = core.output[position]
      if let o = downmix {
        let inverse = sets[o].downmixInverse[set.hierarchyOffset + ch]
        sets[k].bands[0].msb[ch].withUnsafeMutableBufferPointer { m in
          for n in 0..<frames {
            m[n] &+= DtsFixed.clip23((Int64(DtsFixed.mul(source[n], inverse, 16)) + round) >> shift)
          }
        }
      } else {
        sets[k].bands[0].msb[ch].withUnsafeMutableBufferPointer { m in
          for n in 0..<frames { m[n] &+= Int32(truncatingIfNeeded: (Int64(source[n]) + round) >> shift) }
        }
      }
    }
    return true
  }

  /// Removes downmixed set [o]'s contribution in [band] from the hierarchical sets below it (and
  /// from their decimator history in bands 1 and 3).
  private func undoDownmix(_ sets: inout [DtsLosslessChannelSet], _ o: Int, band: Int) {
    let down = sets[o]
    var row = 0
    for c in sets.indices where sets[c].hierarchical && row < down.hierarchyOffset {
      guard band < sets[c].bands.count else { return }
      for j in 0..<sets[c].channelCount {
        for k in 0..<down.channelCount {
          let coefficient = down.downmixCoefficients[row * down.channelCount + k]
          guard coefficient != 0 else { continue }
          let source = down.bands[band].msb[k]
          sets[c].bands[band].msb[j].withUnsafeMutableBufferPointer { m in
            for n in 0..<m.count { m[n] &-= DtsFixed.mul(source[n], coefficient, 15) }
          }
          if band & 1 == 1, band / 2 < sets[c].history.count, band / 2 < down.history.count {
            let pair = band / 2
            for n in 0..<DtsLosslessChannelSet.historyLength {
              sets[c].history[pair][j][n] &-= DtsFixed.mul(down.history[pair][k][n], coefficient, 15)
            }
          }
        }
        row += 1
      }
    }
  }
}
