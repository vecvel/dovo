// OWNER: NAT-05
//
// Dovo's DTS decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a): plays a Matroska `A_DTS` track,
// DTS core or DTS-HD Master Audio. A packet whose extension substream carries XLL decodes
// losslessly, bit-exact: the integer core is reduced to each channel set's resolution and added to
// the residual, the parts are assembled and embedded downmixes are undone. Any other packet plays
// its core.

import CoreMedia
import Foundation

final class DtsDecoder: NativePcmDecoder {
  private(set) var sampleRate: Double
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription
  private var speakers: [NativeSpeaker]

  private let core: DtsCoreDecoder
  private let lossless = DtsLosslessDecoder()
  private var pcm: [Float] = []
  private var playedLossless = false
  /// Whether the previous frame was decoded losslessly (the first one after a seek plays its core).
  private var residualReady = false

  /// XLL channel positions (Table 6-22 bits) as output speakers, in output order.
  private static let positions: [(bit: Int, speaker: NativeSpeaker)] = [
    (0x1, .center), (0x2, .left), (0x4, .right), (0x8, .leftSurround), (0x10, .rightSurround), (0x20, .lfe),
    (0x40, .centerSurround), (0x80, .rearSurroundLeft), (0x100, .rearSurroundRight),
    (0x200, .leftSurroundDirect), (0x400, .rightSurroundDirect), (0x800, .leftCenter), (0x1000, .rightCenter),
    (0x2000, .verticalHeightLeft), (0x4000, .verticalHeightCenter), (0x8000, .verticalHeightRight),
    (0x10000, .lfe2), (0x20000, .leftWide), (0x40000, .rightWide), (0x80000, .topCenterSurround),
  ]
  /// The core's speakers as XLL positions.
  private static let coreBits: [NativeSpeaker: Int] = [
    .center: 0x1, .left: 0x2, .right: 0x4, .leftSurround: 0x8, .rightSurround: 0x10, .lfe: 0x20,
    .centerSurround: 0x40,
  ]

  /// A decoder for a track of [channels] at [sampleRate] (the container's values); the stream
  /// confirms the layout.
  init?(sampleRate: Double, channels: Int) {
    guard let core = DtsCoreDecoder(sampleRate: sampleRate, channels: min(channels, 6)) else { return nil }
    self.core = core
    self.sampleRate = core.sampleRate
    self.channels = core.channels
    speakers = core.speakers
    outputFormat = core.outputFormat
  }

  func reset() {
    core.reset()
    residualReady = false
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let header = DtsCoreHeader.parse(packet), header.frameSize <= packet.count else { return nil }
    var sets: [DtsLosslessChannelSet]?
    if let ext = DtsExtensionSubstream.parse(packet, at: header.frameSize),
       let asset = ext.assets.first(where: { $0.lossless != nil }), let xll = asset.lossless {
      sets = lossless.decode(packet, at: xll.range.offset, limit: xll.range.size, oneToOne: asset.oneToOne)?.sets
    }
    // A 96 kHz lossless stream over a 48 kHz core needs the core synthesized at 96 kHz.
    let wide = sets?.first?.sampleRate == 96000 && header.sampleRate == 48000
    guard let (_, frames) = core.decodeCore(packet, wide: wide) else { return nil }
    if let sets, let produced = combine(sets, coreFrames: frames) {
      residualReady = true
      return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: ptsNs) }
    }
    residualReady = false
    core.sumDifference(header, frames: frames)
    core.interleave(frames: frames)
    return corePcm(frames: frames, ptsNs: ptsNs)
  }

  private func configure(speakers wanted: [NativeSpeaker], rate: Double) {
    guard wanted != speakers || rate != sampleRate,
          let format = NativePcm.format(rate: rate, speakers: wanted) else { return }
    speakers = wanted
    channels = wanted.count
    sampleRate = rate
    outputFormat = format
  }

  /// The core frame alone. Once a stream has played losslessly its layout is kept (a damaged XLL
  /// frame plays its core in the same channels), so the output format does not flip mid-stream.
  private func corePcm(frames: Int, ptsNs: Int64) -> CMSampleBuffer? {
    let coreSpeakers = core.speakers
    if !playedLossless || core.sampleRate != sampleRate {
      configure(speakers: coreSpeakers, rate: core.sampleRate)
      return core.pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
    }
    let width = speakers.count, coreWidth = coreSpeakers.count
    pcm = [Float](repeating: 0, count: frames * width)
    for (c, speaker) in coreSpeakers.enumerated() {
      guard let o = speakers.firstIndex(of: speaker)
              ?? (speaker == .leftSurround ? speakers.firstIndex(of: .leftSurroundDirect) : nil)
              ?? (speaker == .rightSurround ? speakers.firstIndex(of: .rightSurroundDirect) : nil) else { continue }
      for n in 0..<frames { pcm[n * width + o] = core.pcm[n * coreWidth + c] }
    }
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  /// The core channel a lossless position adds to: side surrounds take the core's surrounds.
  private func coreChannel(_ position: Int) -> Int? {
    let coreSpeakers = core.speakers
    func find(_ bit: Int) -> Int? { coreSpeakers.firstIndex { Self.coreBits[$0] == bit } }
    if let c = find(position) { return c }
    if position == 0x200 { return find(0x8) }
    if position == 0x400 { return find(0x10) }
    return nil
  }

  /// The lossless frame into [pcm]; the frames produced, or nil to play the core instead.
  private func combine(_ decoded: [DtsLosslessChannelSet], coreFrames: Int) -> Int? {
    var sets = decoded
    guard let first = sets.first, let frames = first.msb.first?.count, frames > 0 else { return nil }
    let hasResidual = sets.contains { $0.residual.contains(true) }
    if hasResidual, frames != coreFrames || Double(first.sampleRate) != core.sampleRate { return nil }

    // The first frame after a seek of a multi-set stream plays lossy, as the reference decoder does:
    // every channel the core carries is the core alone, and no downmix is undone.
    let recovery = hasResidual && sets.count > 1 && !residualReady
    if recovery {
      for k in sets.indices {
        for c in sets[k].msb.indices {
          for n in 0..<frames { sets[k].msb[c][n] = 0 }
          if coreChannel(sets[k].speakers[c]) != nil { sets[k].residual[c] = true }
        }
      }
    }

    // Add the core to residual channels, at each set's resolution (undoing a downmix pre-scale).
    for k in sets.indices {
      let set = sets[k]
      let downmix = set.hierarchical ? sets.indices.first { $0 > k && DtsLosslessDecoder.isHierarchicalDownmix(sets[$0]) } : nil
      for ch in set.msb.indices where set.residual[ch] {
        guard let c = coreChannel(set.speakers[ch]) else { return nil }
        let shift = 24 - set.pcmBits + (recovery ? 0 : set.lsbWidth[ch])
        guard shift >= 0, shift <= 24 else { return nil }
        let round: Int64 = shift > 0 ? 1 << (shift - 1) : 0
        let source = core.output[c]
        if let o = downmix, !recovery {
          let inverse = sets[o].downmixInverse[set.hierarchyOffset + ch]
          for n in 0..<frames {
            let scaled = Int64(DtsFixed.mul(source[n], inverse, 16))
            sets[k].msb[ch][n] &+= DtsFixed.clip23((scaled + round) >> shift)
          }
        } else {
          for n in 0..<frames { sets[k].msb[ch][n] &+= Int32(truncatingIfNeeded: (Int64(source[n]) + round) >> shift) }
        }
      }
      if !recovery { sets[k].assemble() }
    }

    // Undo embedded hierarchical downmixes (each downmixed set subtracts its contribution from the
    // sets below it).
    if !recovery {
      for i in 1..<max(1, sets.count) where DtsLosslessDecoder.isHierarchicalDownmix(sets[i]) {
        let o = sets[i]
        var row = 0
        for c in sets.indices where sets[c].hierarchical && row < o.hierarchyOffset {
          for j in sets[c].msb.indices {
            for k in o.msb.indices {
              let coefficient = o.downmixCoefficients[row * o.msb.count + k]
              guard coefficient != 0 else { continue }
              let source = o.msb[k]
              for n in 0..<frames { sets[c].msb[j][n] &-= DtsFixed.mul(source[n], coefficient, 15) }
            }
            row += 1
          }
        }
      }
    }

    // Speakers in output order, at the primary set's storage resolution.
    var byPosition: [Int: (set: Int, channel: Int)] = [:]
    for (k, set) in sets.enumerated() {
      for (i, bit) in set.speakers.enumerated() where bit != 0 && byPosition[bit] == nil { byPosition[bit] = (k, i) }
    }
    let wanted = Array(Self.positions.filter { byPosition[$0.bit] != nil }.prefix(8))
    configure(speakers: wanted.map(\.speaker), rate: Double(first.sampleRate))
    playedLossless = true
    let storage = first.storageBits == 16 ? 16 : 24
    let shift = Int32(storage - first.pcmBits)
    let limit = Int32(1) << (storage - 1)
    let scale = 1 / Float(limit)
    let width = wanted.count
    pcm = [Float](repeating: 0, count: frames * width)
    for (o, position) in wanted.enumerated() {
      let (k, i) = byPosition[position.bit]!
      let samples = sets[k].msb[i]
      for n in 0..<min(frames, samples.count) {
        let v = max(-limit, min(limit - 1, samples[n] &<< shift))
        pcm[n * width + o] = Float(v) * scale
      }
    }
    return frames
  }
}
