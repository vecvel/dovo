// OWNER: NAT-05
//
// Dovo's own DTS-UHD decoder (DTS:X Profile 2 and 3), written from ETSI TS 103 491 V1.2.1
// (docs/v1.2/player/NATIVE_ENGINE.md, step 3a). A packet is one DTS-UHD frame: its table of
// contents and metadata (DtsUhdMetadata.swift) say which objects of the selected presentation play
// and how; its audio chunks carry their waveforms — ACE frames (DtsUhdAce.swift; chunks 0x01,
// 0x03, 0x04 and 0x02 stream set payloads continuing a 0x01 chunk) and XLL lossless channel sets
// (chunks 0x40 to 0x42, DtsLosslessDecoder) — possibly through the peak bit rate smoothing buffer;
// the renderer (DtsUhdRenderer.swift) mixes them to the output speakers, and loudness / DRC
// (DtsUhdLoudness.swift, off by default) apply to the mix.
//
// Output layout. A presentation made only of channel-based objects plays in its own speakers
// (5.1, 7.1, 5.1.4, 7.1.4 …, each labelled for iOS's spatial renderer); anything else — 3D
// objects, ambisonics, speakers outside the CoreAudio set — renders to 7.1.4, which iOS downmixes
// or spatializes for the device (binaural rendering is the system's). Rendering exception
// matrices the stream carries for that layout are used as authored; otherwise channels go to
// their speaker or are panned by their nominal position, 3D sources go through the point source
// renderer with their spread, distance, snap-to-speaker and excluded speakers, and ambisonic
// objects through the ambisonic decoder. Channel-based gains follow the metadata's 512-period
// sampling points with linear ramps; 3D object gains are smoothed by the object's lambda.
//
// Presentation selection (5.3) is [presentation]: the default presentation, another selectable
// one, or a list of object IDs; it takes effect at the next sync frame.
//
// PCM scale. ACE full-band waveforms are 16-bit full scale (the sample entry's samplesize 16,
// Annex B.2.2.2; the lognorm alphabets span that range), XLL waveforms full scale at their coded
// resolution. ACE LFE channels come out of the decimated domain set by LFE_NORMALIZED_STEPSIZE
// (9.7.3.2) at unit level: the standard fixes the arithmetic of both paths but states no absolute
// output level for either, nor their ratio, so unit LFE and 16-bit full-band full scale are taken
// as the same output level (see AceLfeChannel for the interpolation gain).

import Accelerate
import CoreMedia
import Foundation
import simd

final class DtsUhdDecoder: NativePcmDecoder {
  private(set) var sampleRate: Double
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription

  /// The presentation to play (5.3), taken over at the next sync frame.
  var presentation: DtsUhdPresentationSelection {
    get { toc.requestedSelection }
    set { toc.requestedSelection = newValue }
  }
  /// The stream's audio presentations: how many and which can be selected (known after a sync
  /// frame; `.selectable(n)` counts only the selectable ones).
  var presentations: (count: Int, selectable: [Bool]) { toc.presentationInfo }
  /// Loudness normalization target in LKFS; nil (the default) plays the authored level.
  var loudnessTarget: Float?
  /// DRC compression type; nil (the default) applies no dynamic range compression.
  var dynamicRange: DtsUhdDrcType?

  private let toc = DtsUhdToc()
  private let metadata = DtsUhdMetadata()
  private var ace: [Int: AceDecoder] = [:]
  private let lossless = DtsLosslessDecoder()
  /// The XLL frame header (chunk 0x40; it persists until replaced).
  private var xllHeader: DtsUhdXllHeader?
  /// Per XLL chunk: the band assembly history and, when ACE chunks set the timing, the last ACE
  /// frame's worth of samples (XLL output is aligned to ACE's one-frame delay).
  private var xllCarry: [Int: [[[Int32]]]] = [:]
  private var xllDelay: [Int: [[Float]]] = [:]
  private var smoothing = DtsUhdSmoothingBuffer()
  private var loudness = DtsUhdLoudnessProcessor()
  private var renderer: DtsUhdSpatialRenderer
  /// The previous packet's rendering description (its ACE audio comes out with this packet).
  private var previousPlan: DtsUhdPlan?
  /// Each channel-based object's last gain matrix, for the ramp to the next sampling point.
  private var lastGains: [Int: [Float]] = [:]
  /// Each 3D object's gain smoothers, [waveform][speaker].
  private var smoothers: [Int: [DtsUhdSmoother]] = [:]
  private var pcm: [Float] = []
  private var planar: [Float] = []

  /// The 7.1.4 full-band speakers as a DTS-UHD channel mask (C, L/R, Lss/Rss, Lsr/Rsr, Lh/Rh,
  /// Lhr/Rhr): the layout rendering exception matrices are chosen for.
  static let renderMask: UInt32 = 0x1 | 0x2 | 0x800 | 0x40 | 0x20 | 0x8000

  init?(sampleRate: Double, channels: Int) {
    let initial: DtsUhdLayout
    switch channels {
    case ...2: initial = .mask(0x2)
    case 3...6: initial = .mask(0xF)
    case 7...8: initial = .mask(0x84B)
    case 9...10: initial = .mask(0x802F)
    default: initial = .surround714
    }
    guard let decoder = Self.make(initial, rate: sampleRate) else { return nil }
    renderer = decoder.renderer
    self.sampleRate = decoder.rate
    self.channels = initial.speakers.count
    outputFormat = decoder.format
  }

  /// A decoder for an MP4 `dtsx` / `dtsy` track from its `udts` box (the box's payload, or the
  /// whole box with its header): the layout and rate the configuration announces.
  init?(config: Data) {
    guard let c = DtsUhdConfig(config) else { return nil }
    let initial = c.representation > 3 ? DtsUhdLayout.surround714 : c.layout
    guard let decoder = Self.make(initial, rate: Double(c.sampleRate)) else { return nil }
    renderer = decoder.renderer
    sampleRate = decoder.rate
    channels = initial.speakers.count
    outputFormat = decoder.format
  }

  private static func make(_ layout: DtsUhdLayout, rate: Double)
    -> (renderer: DtsUhdSpatialRenderer, rate: Double, format: CMAudioFormatDescription)? {
    let r = rate > 0 ? rate : 48000
    guard let format = NativePcm.format(rate: r, speakers: layout.speakers) else { return nil }
    return (DtsUhdSpatialRenderer(layout), r, format)
  }

  func reset() {
    toc.reset()
    metadata.reset()
    for decoder in ace.values { decoder.reset() }
    ace = [:]
    xllCarry = [:]
    xllDelay = [:]
    smoothing.reset()
    loudness.reset()
    previousPlan = nil
    lastGains = [:]
    smoothers = [:]
  }

  /// Whether [packet] starts with a DTS-UHD sync word (sync or non-sync frame).
  static func isUhd(_ packet: Data) -> Bool {
    guard packet.count >= 4 else { return false }
    let word = packet.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    return word == DtsUhdToc.syncWord || word == DtsUhdToc.nonSyncWord
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let bytes = [UInt8](packet)
    guard let frame = toc.parse(bytes) else { return nil }
    metadata.unpack(bytes, frame: frame, outputMask: Self.renderMask)
    let playing = metadata.presentations.flatMap { $0.playingObjects() }.map(DtsUhdRenderObject.init)

    // The audio chunks: in the frame, or from the smoothing buffer (muted while it fills).
    let payload: [UInt8]
    if let params = frame.smoothing {
      guard let p = smoothing.payload(bytes, frame: frame, params: params) else { return nil }
      payload = p
    } else {
      smoothing.reset()
      payload = Array(bytes[frame.audioPayloadOffset..<(frame.audioPayloadOffset + frame.audioPayloadSize)])
    }

    // ACE frames by chunk (0x02 chunks continue the 0x01 chunk before them), XLL channel sets.
    var aceGroups: [(index: Int, id: Int, data: [UInt8], aliases: [Int])] = []
    var xllChunks: [(index: Int, sets: Int, data: [UInt8])] = []
    for chunk in frame.audioChunks where chunk.size > 0 && chunk.offset + chunk.size <= payload.count {
      let data = Array(payload[chunk.offset..<(chunk.offset + chunk.size)])
      switch chunk.id {
      case 0x01, 0x03, 0x04:
        aceGroups.append((chunk.index, chunk.id, data, []))
      case 0x02:
        if let last = aceGroups.indices.last, aceGroups[last].id == 0x01 {
          aceGroups[last].data += data
          aceGroups[last].aliases.append(chunk.index)
        }
      case 0x40:
        if let header = DtsLosslessDecoder.uhdHeader(data) { xllHeader = header }
      case 0x41, 0x42:
        xllChunks.append((chunk.index, chunk.id == 0x41 ? 1 : 2, data))
      default:
        break
      }
    }
    var aceFrames: [[Int: DtsUhdChunkAudio]] = []
    var present = Set<Int>()
    var rate = Int(sampleRate)
    for group in aceGroups {
      present.insert(group.index)
      let decoder = ace[group.index] ?? AceDecoder()
      ace[group.index] = decoder
      var r = AceBits(group.data)
      let count = group.id == 0x01 ? 1 : group.id == 0x03 ? 2 : 4
      for j in 0..<count {
        guard let out = decoder.decodeFrame(&r, end: group.data.count * 8) else { break }
        while aceFrames.count <= j { aceFrames.append([:]) }
        for index in [group.index] + group.aliases { aceFrames[j][index] = .ace(out) }
        rate = decoder.sampleRate
      }
    }
    for index in ace.keys where !present.contains(index) { ace[index] = nil }
    let xll = decodeXll(xllChunks, objects: playing)
    if xll.rate > 0 { rate = xll.rate }

    let plan = DtsUhdPlan(objects: playing, points: max(frame.duration >> 9, 1),
                          samplesPerPoint: max(512 * rate / max(frame.clockRate, 1), 1),
                          aceFrames: max(aceFrames.count, 1), scale: 1)
    if frame.sync || previousPlan == nil { adopt(DtsUhdLayout.choose(for: playing) ?? renderer.layout, rate: rate) }
    let scale = metadata.scale(fullBand: renderer.layout.fullBandCount)
    let current = plan.scaled(scale)
    defer { previousPlan = current }

    let width = renderer.layout.speakers.count
    pcm.removeAll(keepingCapacity: true)
    var produced = 0
    var startNs = ptsNs
    if !aceFrames.isEmpty {
      // Each ACE frame completes the one before it: the first belongs to the previous packet.
      // XLL audio is delayed by one ACE frame to stay aligned.
      let block = 1024
      var xllStream: [Int: [[Float]]] = [:]
      let silence = [Float](repeating: 0, count: block)
      for (index, channels) in xll.channels {
        let delayed = xllDelay[index] ?? []
        xllStream[index] = channels.enumerated().map { k, channel in (k < delayed.count ? delayed[k] : silence) + channel }
        xllDelay[index] = channels.map { Array($0.suffix(block)) }
      }
      for index in xllDelay.keys where xll.channels[index] == nil { xllDelay[index] = nil }
      for (j, var chunks) in aceFrames.enumerated() {
        for (index, stream) in xllStream {
          chunks[index] = .xll(stream.map { $0.count >= (j + 1) * block ? Array($0[(j * block)..<((j + 1) * block)])
                                                                        : [Float](repeating: 0, count: block) })
        }
        let owner: DtsUhdPlan, offset: Int
        if j == 0 {
          guard let previous = previousPlan else { continue }
          owner = previous
          offset = (previous.aceFrames - 1) * block
          startNs = ptsNs - Int64(Double(block) / Double(rate) * 1_000_000_000)
        } else {
          owner = current
          offset = (j - 1) * block
        }
        render(owner, chunks, offset: offset, frames: block)
        appendInterleaved(frames: block, width: width)
        produced += block
      }
    } else if let length = xll.channels.values.first?.first?.count, length > 0 {
      // Lossless only: the frame's own audio, no delay.
      xllDelay = [:]
      render(current, xll.channels.mapValues { .xll($0) }, offset: 0, frames: length)
      appendInterleaved(frames: length, width: width)
      produced = length
    }
    guard produced > 0 else { return nil }
    let lfe = Set(renderer.layout.speakers.indices.filter { renderer.layout.speakers[$0] == .lfe })
    loudness.process(&pcm, frames: produced, width: width, lfe: lfe, sampleRate: sampleRate,
                     metadata: metadata.staticMetadata, target: loudnessTarget, drc: dynamicRange)
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: startNs) }
  }

  /// The XLL chunks' channel sets as full-scale waveforms, by chunk (each chunk's sets' channels
  /// in order), and their sampling rate.
  private func decodeXll(_ chunks: [(index: Int, sets: Int, data: [UInt8])], objects: [DtsUhdRenderObject])
    -> (channels: [Int: [[Float]]], rate: Int) {
    var out: [Int: [[Float]]] = [:]
    var rate = 0
    guard let header = xllHeader else { return (out, rate) }
    for chunk in chunks {
      // Channel sets of channel-based objects map channels to speakers; others carry signals.
      let oneToOne = objects.first { $0.chunkIndex == chunk.index }?.isChannelMask ?? true
      var carry = xllCarry[chunk.index] ?? []
      guard let sets = lossless.decodeUhdChunk(chunk.data, header: header, sets: chunk.sets, oneToOne: oneToOne,
                                               carry: &carry) else { continue }
      xllCarry[chunk.index] = carry
      var waves: [[Float]] = []
      for set in sets {
        let scale = 1 / Float(1 << max(set.pcmBits - 1, 0))
        rate = set.sampleRate * max(set.bands.count, 1)
        for channel in set.bands[0].msb {
          var w = [Float](repeating: 0, count: channel.count)
          channel.withUnsafeBufferPointer { src in
            vDSP_vflt32(src.baseAddress!, 1, &w, 1, vDSP_Length(channel.count))
          }
          var s = scale
          vDSP_vsmul(w, 1, &s, &w, 1, vDSP_Length(w.count))
          waves.append(w)
        }
      }
      out[chunk.index] = waves
    }
    for index in xllCarry.keys where out[index] == nil && !chunks.contains(where: { $0.index == index }) {
      xllCarry[index] = nil
    }
    return (out, rate)
  }

  private func adopt(_ wanted: DtsUhdLayout, rate: Int) {
    guard wanted != renderer.layout || Double(rate) != sampleRate,
          let format = NativePcm.format(rate: Double(rate), speakers: wanted.speakers) else { return }
    if wanted != renderer.layout { renderer = DtsUhdSpatialRenderer(wanted) }
    sampleRate = Double(rate)
    channels = wanted.speakers.count
    outputFormat = format
    lastGains = [:]
    smoothers = [:]
    loudness.reset()
  }

  // MARK: Mixing

  private func appendInterleaved(frames: Int, width: Int) {
    let base = pcm.count
    pcm.append(contentsOf: repeatElement(0, count: frames * width))
    pcm.withUnsafeMutableBufferPointer { out in
      planar.withUnsafeBufferPointer { p in
        for o in 0..<width {
          let src = p.baseAddress! + o * frames
          for n in 0..<frames { out[base + n * width + o] = src[n] }
        }
      }
    }
  }

  /// [frames] samples of [plan]'s objects from [chunks], starting [offset] samples into the
  /// metadata frame, into [planar] ([speaker][sample]).
  private func render(_ plan: DtsUhdPlan, _ chunks: [Int: DtsUhdChunkAudio], offset: Int, frames: Int) {
    let width = renderer.layout.speakers.count
    if planar.count != width * frames { planar = [Float](repeating: 0, count: width * frames) } else {
      vDSP_vclr(&planar, 1, vDSP_Length(planar.count))
    }
    var seen = Set<Int>()
    for object in plan.objects {
      guard let audio = chunks[object.chunkIndex] else { continue }
      let waves = object.waveforms(in: audio)
      guard !waves.isEmpty else { continue }
      seen.insert(object.id)
      let smoothed = object.isPointSource && !object.hasApplicableException
      if smoothed, smoothers[object.id]?.count != waves.count * width {
        smoothers[object.id] = [DtsUhdSmoother](repeating: DtsUhdSmoother(), count: waves.count * width)
      }
      for p in 0..<plan.points {
        let segStart = p * plan.samplesPerPoint - offset
        let from = max(segStart, 0), to = min(segStart + plan.samplesPerPoint, frames)
        guard from < to else { continue }
        let target = renderer.gains(object, point: p, channels: waves.map(\.channel), scale: plan.scale)
        let span = Float(to - from)
        if smoothed {
          var state = smoothers[object.id] ?? []
          planar.withUnsafeMutableBufferPointer { out in
            for (w, wave) in waves.enumerated() {
              wave.samples.withUnsafeBufferPointer { src in
                guard src.count >= to else { return }
                for o in 0..<width {
                  state[w * width + o].apply(target: target[w * width + o] * wave.scale, lambda: object.lambda,
                                             source: src.baseAddress! + from,
                                             destination: out.baseAddress! + o * frames + from, count: to - from)
                }
              }
            }
          }
          smoothers[object.id] = state
          continue
        }
        let previous = lastGains[object.id]
        let start = previous?.count == target.count ? previous! : target
        lastGains[object.id] = target
        planar.withUnsafeMutableBufferPointer { out in
          for (w, wave) in waves.enumerated() {
            wave.samples.withUnsafeBufferPointer { src in
              guard src.count >= to else { return }
              for o in 0..<width {
                let g1 = target[w * width + o] * wave.scale, g0 = start[w * width + o] * wave.scale
                guard g0 != 0 || g1 != 0 else { continue }
                let dst = out.baseAddress! + o * frames + from
                if g0 == g1 {
                  var g = g1
                  vDSP_vsma(src.baseAddress! + from, 1, &g, dst, 1, dst, 1, vDSP_Length(to - from))
                } else {
                  var g = g0
                  var step = (g1 - g0) / span
                  vDSP_vrampmuladd(src.baseAddress! + from, 1, &g, &step, dst, 1, vDSP_Length(to - from))
                }
              }
            }
          }
        }
      }
    }
    for id in smoothers.keys where !seen.contains(id) && !plan.objects.contains(where: { $0.id == id }) {
      smoothers[id] = nil
    }
  }
}

// MARK: - Rendering description

/// One audio chunk's decoded audio for a block of samples.
enum DtsUhdChunkAudio {
  /// ACE stream sets, in the frame's stream set order.
  case ace([AceStreamSetPcm])
  /// XLL channels (full scale), in channel set order.
  case xll([[Float]])
}

/// A playing object as rendered: a snapshot of its metadata for one frame.
struct DtsUhdRenderObject {
  let id: Int
  let representation: DtsUhdRepresentation
  let chunkIndex: Int
  let navigationIndex: Int
  let channelMask: UInt32
  let waveformCount: Int
  let snapCap: Float
  let excluded: UInt32
  let divergence: Bool
  let lambda: Float
  let ambisonicOrder: Int
  let ambisonicAdaptor: [Float]
  let points: [DtsUhdObjectPoint]

  init(_ o: DtsUhdObject) {
    id = o.id
    representation = o.representation
    chunkIndex = o.chunkIndex
    navigationIndex = o.navigationIndex
    channelMask = o.channelMask
    waveformCount = o.waveforms
    snapCap = o.snapCap
    excluded = o.excludedSpeakers
    divergence = o.divergenceSpread
    lambda = o.lambda
    ambisonicOrder = o.ambisonicOrder
    ambisonicAdaptor = o.ambisonicAdaptor
    points = o.points
  }

  var isChannelMask: Bool { [.channelMask, .matrix2D, .matrix3D, .binaural].contains(representation) }
  var isPointSource: Bool { representation == .object3D || representation == .monoMultiSource }
  var hasApplicableException: Bool { points.contains { $0.exception?.applicable == true } }

  struct Wave {
    let samples: [Float]
    let scale: Float
    /// The speaker of a channel-based waveform (mask bit, pair side); nil otherwise.
    let channel: (bit: Int, side: Int)?
  }

  func waveforms(in audio: DtsUhdChunkAudio) -> [Wave] {
    switch audio {
    case .ace(let sets):
      guard navigationIndex < sets.count else { return [] }
      return waveforms(in: sets[navigationIndex])
    case .xll(let channels):
      // The navigation index is the channel of the object's first waveform (Table 4-2); a
      // channel mask's channels, LFE included, follow in mask order.
      let first = navigationIndex
      if isChannelMask {
        return DtsUhdMask.channels(channelMask).enumerated().compactMap { k, c in
          first + k < channels.count ? Wave(samples: channels[first + k], scale: 1, channel: c) : nil
        }
      }
      guard first < channels.count else { return [] }
      return channels[first..<min(first + waveformCount, channels.count)].map { Wave(samples: $0, scale: 1, channel: nil) }
    }
  }

  /// The object's waveforms from its ACE stream set. Channel masks take, in mask order, the LFE
  /// channels for LFE speakers, the mono streams for single speakers and the stereo streams for
  /// pairs (or, when the stream set is composed otherwise, its waveforms in order).
  func waveforms(in set: AceStreamSetPcm) -> [Wave] {
    let full: Float = 1 / 32768
    if isChannelMask {
      let channels = DtsUhdMask.channels(channelMask)
      let singles = channels.filter { !DtsUhdMask.isLfe($0.bit) && DtsUhdTables.channelsPerMaskBit[$0.bit] == 1 }.count
      let typed = singles == set.monoCount
      var mono = 0, stereo = set.monoCount, lfe = 0, sequential = 0
      var out: [Wave] = []
      for c in channels {
        if DtsUhdMask.isLfe(c.bit) {
          guard lfe < set.lfe.count else { continue }
          out.append(Wave(samples: set.lfe[lfe], scale: 1, channel: c))
          lfe += 1
          continue
        }
        var index: Int
        if typed {
          if DtsUhdTables.channelsPerMaskBit[c.bit] == 1 { index = mono; mono += 1 } else { index = stereo; stereo += 1 }
        } else {
          index = sequential
          sequential += 1
        }
        guard index < set.full.count else { continue }
        out.append(Wave(samples: set.full[index], scale: full, channel: c))
      }
      return out
    }
    return set.full.prefix(waveformCount).map { Wave(samples: $0, scale: full, channel: nil) }
  }
}

struct DtsUhdPlan {
  let objects: [DtsUhdRenderObject]
  let points: Int
  let samplesPerPoint: Int
  let aceFrames: Int
  let scale: Float

  func scaled(_ s: Float) -> DtsUhdPlan {
    DtsUhdPlan(objects: objects, points: points, samplesPerPoint: samplesPerPoint, aceFrames: aceFrames, scale: s)
  }
}

// MARK: - Output layout

enum DtsUhdLayout: Equatable {
  /// Channel-based content in its own speakers (a DTS-UHD channel mask).
  case mask(UInt32)
  /// Objects and anything else: 7.1.4.
  case surround714

  /// The layout for [objects]: their channel masks' speakers when every one is channel based and
  /// maps to a CoreAudio speaker, else 7.1.4 (nil when nothing plays).
  static func choose(for objects: [DtsUhdRenderObject]) -> DtsUhdLayout? {
    guard !objects.isEmpty else { return nil }
    var union: UInt32 = 0
    for o in objects {
      guard o.isChannelMask, o.channelMask & ~0xFFFF == 0 else { return .surround714 }
      union |= o.channelMask
    }
    return union == 0 ? nil : .mask(union)
  }

  struct Speaker {
    let speaker: NativeSpeaker
    let direction: DtsUhdDirection
    /// The DTS-UHD mask bit and side the speaker stands for.
    let bit: Int
    let side: Int
  }

  var table: [Speaker] {
    switch self {
    case .surround714:
      let entries: [(NativeSpeaker, Int, Int)] = [
        (.left, 1, 0), (.right, 1, 1), (.center, 0, 0), (.lfe, 3, 0), (.leftSurround, 11, 0), (.rightSurround, 11, 1),
        (.rearSurroundLeft, 6, 0), (.rearSurroundRight, 6, 1), (.verticalHeightLeft, 5, 0),
        (.verticalHeightRight, 5, 1), (.leftTopRear, 15, 0), (.rightTopRear, 15, 1),
      ]
      return entries.map { Speaker(speaker: $0.0, direction: DtsUhdMask.geometry[$0.1][$0.2], bit: $0.1, side: $0.2) }
    case .mask(let mask):
      var out: [Speaker] = []
      let hasSurround = mask & 0x4 != 0
      for (bit, side) in DtsUhdMask.channels(mask) {
        guard let s = Self.direct(bit: bit, side: side, hasSurround: hasSurround) else { continue }
        if out.contains(where: { $0.speaker == s }) { continue }
        out.append(Speaker(speaker: s, direction: DtsUhdMask.geometry[bit][side], bit: bit, side: side))
      }
      let order = NativePcm.standardOrder(out.map(\.speaker))
      return order.compactMap { s in out.first { $0.speaker == s } }
    }
  }

  /// The CoreAudio speaker of a DTS-UHD mask channel (LFE2 joins LFE).
  static func direct(bit: Int, side: Int, hasSurround: Bool) -> NativeSpeaker? {
    let pairs: [Int: (NativeSpeaker, NativeSpeaker)] = [
      1: (.left, .right), 2: (.leftSurround, .rightSurround), 5: (.verticalHeightLeft, .verticalHeightRight),
      6: (.rearSurroundLeft, .rearSurroundRight), 9: (.leftCenter, .rightCenter), 10: (.leftWide, .rightWide),
      11: hasSurround ? (.leftSurroundDirect, .rightSurroundDirect) : (.leftSurround, .rightSurround),
      13: (.leftTopMiddle, .rightTopMiddle), 15: (.leftTopRear, .rightTopRear),
    ]
    if let pair = pairs[bit] { return side == 0 ? pair.0 : pair.1 }
    let singles: [Int: NativeSpeaker] = [0: .center, 3: .lfe, 4: .centerSurround, 7: .verticalHeightCenter,
                                         8: .topCenterSurround, 12: .lfe, 14: .centerTopRear]
    return singles[bit]
  }

  var speakers: [NativeSpeaker] { table.map(\.speaker) }
  var fullBandCount: Int { table.filter { $0.speaker != .lfe }.count }
}

// MARK: - Gains

/// The gain matrices of one output layout, with its point source panners (one per set of
/// excluded speakers) and ambisonic decoders, built once.
final class DtsUhdSpatialRenderer {
  let layout: DtsUhdLayout
  private let table: [DtsUhdLayout.Speaker]
  /// Output indexes of the full-band speakers.
  private let fullBand: [Int]
  private var panners: [UInt32: DtsUhdPanner] = [:]
  private var decoders: [Int: [Float]] = [:]

  init(_ layout: DtsUhdLayout) {
    self.layout = layout
    let speakers = layout.table
    table = speakers
    fullBand = speakers.indices.filter { speakers[$0].speaker != .lfe }
  }

  /// The panner over the full-band speakers not in [excluded] (a DTS-UHD mask), as a gain vector
  /// over every output speaker.
  private func pan(_ direction: DtsUhdDirection, excluded: UInt32 = 0) -> [Float] {
    let (panner, speakers) = panner(excluded: excluded)
    var g = [Float](repeating: 0, count: table.count)
    for (i, v) in panner.pan(direction).enumerated() where i < speakers.count { g[speakers[i]] = v }
    return g
  }

  private func panner(excluded: UInt32) -> (DtsUhdPanner, [Int]) {
    let usable = fullBand.filter { excluded >> UInt32(table[$0].bit) & 1 == 0 }
    let speakers = usable.isEmpty ? fullBand : usable
    let key = usable.isEmpty ? 0 : excluded
    let panner = panners[key] ?? DtsUhdPanner(speakers: speakers.map { table[$0].direction })
    panners[key] = panner
    return (panner, speakers)
  }

  /// The output index of a DTS-UHD mask channel when the layout has its speaker.
  private func index(bit: Int, side: Int) -> Int? {
    if DtsUhdMask.isLfe(bit) { return table.firstIndex { $0.speaker == .lfe } }
    if let i = table.firstIndex(where: { $0.bit == bit && $0.side == side }) { return i }
    if case .mask(let m) = layout, let s = DtsUhdLayout.direct(bit: bit, side: side, hasSurround: m & 0x4 != 0) {
      return table.firstIndex { $0.speaker == s }
    }
    return nil
  }

  /// Row-major [waveform][speaker] gains of [object] at sampling point [point], for waveforms
  /// standing for [waveChannels] (their mask speaker, for channel-based objects).
  func gains(_ object: DtsUhdRenderObject, point: Int, channels waveChannels: [(bit: Int, side: Int)?],
             scale: Float) -> [Float] {
    let width = table.count
    let waveforms = waveChannels.count
    var g = [Float](repeating: 0, count: waveforms * width)
    guard !object.points.isEmpty else { return g }
    let pt = object.points[min(point, object.points.count - 1)]
    let level = pt.gain * scale

    if object.isChannelMask {
      // Exception matrix rows are the mask's full-band channels in order.
      let fullChannels = DtsUhdMask.channels(object.channelMask).filter { !DtsUhdMask.isLfe($0.bit) }
      let exception = pt.exception?.applicable == true ? pt.exception : nil
      let reChannels = exception.map { DtsUhdMask.channels($0.mask) } ?? []
      for (w, channel) in waveChannels.enumerated() {
        guard let c = channel else { continue }
        if DtsUhdMask.isLfe(c.bit) {
          if let o = index(bit: c.bit, side: 0) { g[w * width + o] = level }
          continue
        }
        if let e = exception,
           let fullIndex = fullChannels.firstIndex(where: { $0.bit == c.bit && $0.side == c.side }),
           (fullIndex + 1) * e.channels <= e.matrix.count {
          for (k, rc) in reChannels.enumerated() {
            let coefficient = Float(e.matrix[fullIndex * e.channels + k]) / 32768
            guard coefficient != 0 else { continue }
            if let o = index(bit: rc.bit, side: rc.side) {
              g[w * width + o] += coefficient * level
            } else {
              let p = pan(DtsUhdMask.geometry[rc.bit][rc.side])
              for o in 0..<width { g[w * width + o] += coefficient * level * p[o] }
            }
          }
        } else if let o = index(bit: c.bit, side: c.side) {
          g[w * width + o] = level
        } else {
          let p = pan(DtsUhdMask.geometry[c.bit][c.side])
          for o in 0..<width { g[w * width + o] = level * p[o] }
        }
      }
      return g
    }

    // Rendering exception matrices (3D objects, ambisonics, audio tracks) for this layout.
    if let e = pt.exception, e.applicable {
      let reChannels = DtsUhdMask.channels(e.mask)
      for w in 0..<min(waveforms, e.matrix.count / max(e.channels, 1)) {
        for (k, rc) in reChannels.enumerated() {
          let coefficient = Float(e.matrix[w * e.channels + k]) / 32768
          guard coefficient != 0 else { continue }
          if let o = index(bit: rc.bit, side: rc.side) { g[w * width + o] += coefficient * level }
        }
      }
      return g
    }

    switch object.representation {
    case .object3D, .monoMultiSource:
      let (panner, speakers) = panner(excluded: object.excluded)
      for (i, source) in pt.sources.enumerated() where source.active {
        let w = object.representation == .monoMultiSource ? 0 : i
        guard w < waveforms else { continue }
        var p = [Float](repeating: 0, count: width)
        if object.snapCap > 0, let snapped = snap(source, cap: object.snapCap, speakers: speakers) {
          p[snapped] = 1
        } else {
          let local = DtsUhdSpatial.gains(panner, source: source, divergence: object.divergence,
                                          speakers: speakers.count, fullBand: Array(speakers.indices))
          for (k, v) in local.enumerated() { p[speakers[k]] = v }
        }
        // A mono object with several sources sums their gains (TS 103 584 RenderMonoObject).
        for o in 0..<width { g[w * width + o] += level * p[o] }
      }
    case .ambisonic:
      let order = max(min(object.ambisonicOrder, 5), 0)
      let rows = (order + 1) * (order + 1)
      guard object.ambisonicAdaptor.count >= rows * waveforms else { break }
      let decoder = decoders[order] ?? {
        let (panner, _) = panner(excluded: 0)
        return DtsUhdAmbisonics.decoder(order: order, panner: panner, speakers: fullBand.count)
      }()
      decoders[order] = decoder
      for w in 0..<waveforms {
        for (k, o) in fullBand.enumerated() {
          var v: Float = 0
          for acn in 0..<rows { v += decoder[k * rows + acn] * object.ambisonicAdaptor[acn * waveforms + w] }
          g[w * width + o] = level * v
        }
      }
    default:
      break // audio tracks without a rendering exception are for the system layer
    }
    return g
  }

  /// The output index of the speaker nearest a source when it lies within the snap cap (an
  /// angle in degrees: the cap's aperture) — m_bEnableSnaptoSpkrs.
  private func snap(_ s: DtsUhdSource, cap: Float, speakers: [Int]) -> Int? {
    let d = DtsUhdDirection(azimuth: s.azimuth, elevation: s.elevation).cartesian
    guard let nearest = speakers.max(by: { simd_dot(table[$0].direction.cartesian, d) < simd_dot(table[$1].direction.cartesian, d) })
    else { return nil }
    let angle = acos(min(max(simd_dot(table[nearest].direction.cartesian, d), -1), 1)) * 180 / .pi
    return angle <= cap / 2 ? nearest : nil
  }
}
