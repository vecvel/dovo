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
       let xll = ext.assets.lazy.compactMap(\.lossless).first,
       let decoded = lossless.decode(packet, at: xll.range.offset, limit: xll.range.size),
       let produced = combine(decoded.sets, coreFrames: frames) {
      return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: ptsNs) }
    }
    configure(speakers: core.speakers, rate: core.sampleRate)
    return core.pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  private func configure(speakers wanted: [NativeSpeaker], rate: Double) {
    guard wanted != speakers || rate != sampleRate,
          let format = NativePcm.format(rate: rate, speakers: wanted) else { return }
    speakers = wanted
    channels = wanted.count
    sampleRate = rate
    outputFormat = format
  }

  /// The lossless frame into [pcm]: residual channels get the core added; the frames produced.
  private func combine(_ sets: [DtsLosslessChannelSet], coreFrames: Int) -> Int? {
    let primary = sets.filter(\.primary)
    guard let first = primary.first else { return nil }
    let frames = first.samples.first?.count ?? 0
    guard frames > 0 else { return nil }

    // Every decoded channel by position.
    var channels: [Int: (samples: [Int32], set: DtsLosslessChannelSet)] = [:]
    for set in primary {
      for (i, bit) in set.speakers.enumerated() where bit != 0 { channels[bit] = (set.samples[i], set) }
    }
    let wanted = Self.positions.filter { channels[$0.bit] != nil }.prefix(8)
    configure(speakers: wanted.map(\.speaker), rate: Double(first.sampleRate))

    // The core's channels by position, when the core frame lines up with this frame.
    let coreSpeakers = core.speakers
    var coreIndex: [Int: Int] = [:]
    if coreFrames == frames {
      for (i, s) in coreSpeakers.enumerated() { if let bit = Self.coreBits[s] { coreIndex[bit] = i } }
    }
    let coreWidth = coreSpeakers.count

    let width = wanted.count
    pcm = [Float](repeating: 0, count: frames * width)
    for (o, position) in wanted.enumerated() {
      guard let (samples, set) = channels[position.bit] else { continue }
      let index = set.speakers.firstIndex(of: position.bit) ?? 0
      let unit = Float(Int64(1) << (set.bitResolution - 1))
      let scale = 1 / unit
      if set.residual[index], let c = coreIndex[position.bit] {
        core.pcm.withUnsafeBufferPointer { lossy in
          for n in 0..<frames {
            let base = Int32((lossy[n * coreWidth + c] * unit).rounded())
            pcm[n * width + o] = Float(base &+ samples[n]) * scale
          }
        }
      } else {
        for n in 0..<frames { pcm[n * width + o] = Float(samples[n]) * scale }
      }
    }
    return frames
  }
}
