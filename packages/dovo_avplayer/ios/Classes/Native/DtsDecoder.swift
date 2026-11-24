// OWNER: NAT-05
//
// Dovo's DTS decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a): plays a Matroska `A_DTS` track,
// DTS core or DTS-HD Master Audio. A packet whose extension substream carries XLL decodes losslessly
// (the lossy core plus the XLL residual, or XLL alone); any other packet plays its core.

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

  func reset() { core.reset() }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let (header, frames) = core.decodeCore(packet) else { return nil }
    if let ext = DtsExtensionSubstream.parse(packet, at: header.frameSize),
       let asset = ext.assets.first(where: { $0.lossless != nil }), let xll = asset.lossless,
       let decoded = lossless.decode(packet, at: xll.range.offset, limit: xll.range.size, oneToOne: asset.oneToOne),
       let produced = combine(decoded.sets, coreFrames: frames) {
      return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: ptsNs) }
    }
    return corePcm(frames: frames, ptsNs: ptsNs)
  }

  /// The core frame alone. Once a stream has played losslessly its layout is kept (a damaged XLL
  /// frame plays its core in the same channels), so the output format does not flip mid-stream.
  private func corePcm(frames: Int, ptsNs: Int64) -> CMSampleBuffer? {
    let coreSpeakers = core.speakers
    if !playedLossless || Double(core.sampleRate) != sampleRate {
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

  private func configure(speakers wanted: [NativeSpeaker], rate: Double) {
    guard wanted != speakers || rate != sampleRate,
          let format = NativePcm.format(rate: rate, speakers: wanted) else { return }
    speakers = wanted
    channels = wanted.count
    sampleRate = rate
    outputFormat = format
  }

  /// The lossless frame into [pcm]: residual channels get the core added, embedded downmixes are
  /// undone, and every channel goes to its speaker; the frames produced.
  private func combine(_ sets: [DtsLosslessChannelSet], coreFrames: Int) -> Int? {
    guard let first = sets.first(where: \.primary), let frames = first.samples.first?.count, frames > 0 else { return nil }
    var channels = sets.map(\.samples)

    // Residual channels: add the lossy core at the set's resolution.
    let coreSpeakers = core.speakers, coreWidth = coreSpeakers.count
    var coreIndex: [Int: Int] = [:]
    if coreFrames == frames {
      for (i, s) in coreSpeakers.enumerated() { if let bit = Self.coreBits[s] { coreIndex[bit] = i } }
    }
    for (k, set) in sets.enumerated() where set.primary {
      let unit = Float(Int64(1) << (set.bitResolution - 1))
      for (i, position) in set.speakers.enumerated() where set.residual[i] {
        // A residual with no matching core frame (a 96 kHz XLL over a 48 kHz core needs the core
        // interpolated) cannot be rebuilt: play the core instead.
        guard let c = coreIndex[Self.corePosition(position, in: set)] else { return nil }
        core.pcm.withUnsafeBufferPointer { lossy in
          for n in 0..<frames { channels[k][i][n] &+= Int32((lossy[n * coreWidth + c] * unit).rounded()) }
        }
      }
    }

    // Undo embedded downmixes, from the highest set down (§8.6.2, C.9).
    for k in stride(from: sets.count - 1, through: 1, by: -1) where sets[k].downmixEmbedded && !sets[k].primary {
      let upper = sets[k]
      // The sets it was folded into: the hierarchy below it, down to the primary set.
      var targets: [(set: Int, channel: Int)] = []
      var below: [Int] = []
      for t in stride(from: k - 1, through: 0, by: -1) {
        below.insert(t, at: 0)
        if !upper.hierarchical || sets[t].primary { break }
      }
      for t in below { for c in 0..<sets[t].samples.count { targets.append((t, c)) } }
      let row = upper.samples.count + 1
      guard upper.downmixCodes.count == targets.count * row else { continue }
      for (r, target) in targets.enumerated() {
        let codes = upper.downmixCodes[(r * row)..<(r * row + row)]
        guard let inverse = Self.inverseScale(codes.first!) else { continue }
        var lower = channels[target.set][target.channel]
        for n in 0..<frames { lower[n] = Int32(truncatingIfNeeded: (Int64(lower[n]) * inverse + 32768) >> 16) }
        for (u, code) in codes.dropFirst().enumerated() {
          let coefficient = Self.coefficient(code)
          guard coefficient != 0 else { continue }
          let undo = (inverse * coefficient + 32768) >> 16
          let source = channels[k][u]
          for n in 0..<frames { lower[n] &-= Int32(truncatingIfNeeded: (Int64(source[n]) * undo + 16384) >> 15) }
        }
        channels[target.set][target.channel] = lower
      }
    }

    // Speakers in output order.
    var byPosition: [Int: (set: Int, channel: Int)] = [:]
    for (k, set) in sets.enumerated() {
      for (i, bit) in set.speakers.enumerated() where bit != 0 && byPosition[bit] == nil { byPosition[bit] = (k, i) }
    }
    let wanted = Array(Self.positions.filter { byPosition[$0.bit] != nil }.prefix(8))
    configure(speakers: wanted.map(\.speaker), rate: Double(first.sampleRate))
    playedLossless = true
    let width = wanted.count
    pcm = [Float](repeating: 0, count: frames * width)
    for (o, position) in wanted.enumerated() {
      let (k, i) = byPosition[position.bit]!
      let scale = 1 / Float(Int64(1) << (sets[k].bitResolution - 1))
      let samples = channels[k][i]
      for n in 0..<min(frames, samples.count) { pcm[n * width + o] = Float(samples[n]) * scale }
    }
    return frames
  }

  /// The core channel a residual position adds to: side surrounds take the core's surrounds when
  /// their set has no surrounds of its own.
  private static func corePosition(_ position: Int, in set: DtsLosslessChannelSet) -> Int {
    switch position {
    case 0x200 where !set.speakers.contains(0x8): return 0x8
    case 0x400 where !set.speakers.contains(0x10): return 0x10
    default: return position
    }
  }

  /// A downmix coefficient (Q15) from its 9-bit code (C.9).
  private static func coefficient(_ code: Int) -> Int64 {
    let index = code & 0xFF
    guard index > 0, index - 1 < DtsTables.downmix.count else { return 0 }
    let magnitude = Int64(DtsTables.downmix[index - 1])
    return code & 0x100 != 0 ? magnitude : -magnitude
  }

  /// The inverse of a downmix scale (Q16) from its 9-bit code (C.9).
  private static func inverseScale(_ code: Int) -> Int64? {
    let index = (code & 0xFF) - 1
    guard index >= 40, index - 40 < DtsTables.inverseDownmix.count else { return nil }
    let magnitude = Int64(DtsTables.inverseDownmix[index - 40])
    return code & 0x100 != 0 ? magnitude : -magnitude
  }
}
