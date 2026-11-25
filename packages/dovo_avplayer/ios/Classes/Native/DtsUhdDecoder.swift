// OWNER: NAT-05
//
// Dovo's own DTS-UHD decoder (DTS:X Profile 2 and the object streams of Profile 3), written from
// ETSI TS 103 491 V1.2.1 (docs/v1.2/player/NATIVE_ENGINE.md, step 3a). A packet is one DTS-UHD
// frame: its table of contents and metadata (DtsUhdMetadata.swift) say which objects of the
// default presentation play and how; its ACE audio chunks (DtsUhdAce.swift) carry their
// waveforms; the renderer here mixes them to the output speakers.
//
// Output layout. A presentation made only of channel-based objects plays in its own speakers
// (5.1, 7.1, 5.1.4, 7.1.4 …, each labelled for iOS's spatial renderer); anything else — 3D
// objects, ambisonics, speakers outside the CoreAudio set — renders to 7.1.4, which iOS
// downmixes or spatializes for the device (binaural rendering is the system's). Rendering
// exception matrices the stream carries for that layout are used as authored; otherwise channels
// go to their speaker or are panned by their nominal position, and 3D sources are panned
// pairwise on the ear-level and height rings (elevation crossfades between the rings), with the
// object's snap-to-speaker and excluded speakers honoured. Gains follow the metadata's 512-period
// sampling points with linear ramps.
//
// Not decoded: XLL audio chunks (0x40–0x42, lossless objects of Profile 3 streams), ACE chunks
// of type 0x02 (stream sets without a frame header) and the peak bit rate smoothing buffer
// (XLL); their objects are silent. The PCM scale (16-bit full scale for ACE streams, unit RMS
// for LFE) follows the standard's sample entry (samplesize 16) and LFE normalization.

import Accelerate
import CoreMedia
import Foundation

final class DtsUhdDecoder: NativePcmDecoder {
  private(set) var sampleRate: Double
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription

  private let toc = DtsUhdToc()
  private let metadata = DtsUhdMetadata()
  private var ace: [Int: AceDecoder] = [:]
  private var layout: DtsUhdLayout
  /// The previous packet's rendering description (its audio comes out with this packet).
  private var previousPlan: DtsUhdPlan?
  /// Each object's last gain matrix, for the ramp to the next sampling point.
  private var lastGains: [Int: [Float]] = [:]
  private var pcm: [Float] = []
  private var mix: [Float] = []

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
    guard let format = NativePcm.format(rate: sampleRate > 0 ? sampleRate : 48000, speakers: initial.speakers)
    else { return nil }
    layout = initial
    self.sampleRate = sampleRate > 0 ? sampleRate : 48000
    self.channels = initial.speakers.count
    outputFormat = format
  }

  func reset() {
    toc.reset()
    metadata.reset()
    for decoder in ace.values { decoder.reset() }
    ace = [:]
    previousPlan = nil
    lastGains = [:]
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

    // The ACE frames of every audio chunk.
    var frames: [[Int: [AceStreamSetPcm]]] = []
    var present = Set<Int>()
    var rate = Int(sampleRate)
    for chunk in frame.audioChunks where [1, 3, 4].contains(chunk.id) && chunk.size > 0 {
      present.insert(chunk.index)
      let decoder = ace[chunk.index] ?? AceDecoder()
      ace[chunk.index] = decoder
      var r = AceBits(Array(bytes[chunk.offset..<(chunk.offset + chunk.size)]))
      let count = chunk.id == 1 ? 1 : chunk.id == 3 ? 2 : 4
      for j in 0..<count {
        guard let out = decoder.decodeFrame(&r, end: chunk.size * 8) else { break }
        while frames.count <= j { frames.append([:]) }
        frames[j][chunk.index] = out
        rate = decoder.sampleRate
      }
    }
    for index in ace.keys where !present.contains(index) { ace[index] = nil }

    let plan = DtsUhdPlan(objects: playing, points: max(frame.duration >> 9, 1),
                          samplesPerPoint: max(512 * rate / max(frame.clockRate, 1), 1),
                          aceFrames: max(frames.count, 1), scale: 1)
    if frame.sync || previousPlan == nil { adopt(DtsUhdLayout.choose(for: playing) ?? layout, rate: rate) }
    let scale = metadata.scale(fullBand: layout.fullBandCount)
    defer { previousPlan = plan.scaled(scale) }
    guard !frames.isEmpty else { return nil }

    // Each ACE frame completes the one before it: the first belongs to the previous packet.
    let width = layout.speakers.count
    var produced = 0
    pcm.removeAll(keepingCapacity: true)
    var startNs = ptsNs
    for (j, chunks) in frames.enumerated() {
      let owner: DtsUhdPlan
      let offset: Int
      if j == 0 {
        guard let previous = previousPlan else { continue }
        owner = previous
        offset = (previous.aceFrames - 1) * 1024
        startNs = ptsNs - Int64(1024.0 / Double(rate) * 1_000_000_000)
      } else {
        owner = plan.scaled(scale)
        offset = (j - 1) * 1024
      }
      render(owner, chunks, offset: offset, frames: 1024)
      pcm.append(contentsOf: mix.prefix(1024 * width))
      produced += 1024
    }
    guard produced > 0 else { return nil }
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: produced, format: outputFormat, ptsNs: startNs) }
  }

  private func adopt(_ wanted: DtsUhdLayout, rate: Int) {
    guard wanted != layout || Double(rate) != sampleRate,
          let format = NativePcm.format(rate: Double(rate), speakers: wanted.speakers) else { return }
    layout = wanted
    sampleRate = Double(rate)
    channels = wanted.speakers.count
    outputFormat = format
    lastGains = [:]
  }

  // MARK: Mixing

  /// [frames] samples of [plan]'s objects from [chunks], starting [offset] samples into the
  /// metadata frame, into [mix] (interleaved).
  private func render(_ plan: DtsUhdPlan, _ chunks: [Int: [AceStreamSetPcm]], offset: Int, frames: Int) {
    let width = layout.speakers.count
    var planar = [Float](repeating: 0, count: width * frames)
    for object in plan.objects {
      guard let sets = chunks[object.chunkIndex], object.navigationIndex < sets.count else { continue }
      let set = sets[object.navigationIndex]
      let waves = object.waveforms(in: set)
      guard !waves.isEmpty else { continue }
      for p in 0..<plan.points {
        let segStart = p * plan.samplesPerPoint - offset
        let segEnd = segStart + plan.samplesPerPoint
        let from = max(segStart, 0), to = min(segEnd, frames)
        guard from < to else { continue }
        let target = layout.gains(object, point: p, channels: waves.map(\.channel), scale: plan.scale)
        let previous = lastGains[object.id]
        let start = previous?.count == target.count ? previous! : target
        lastGains[object.id] = target
        let span = Float(to - from)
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
    if mix.count != width * frames { mix = [Float](repeating: 0, count: width * frames) }
    mix.withUnsafeMutableBufferPointer { m in
      planar.withUnsafeBufferPointer { p in
        for o in 0..<width {
          for n in 0..<frames { m[n * width + o] = p[o * frames + n] }
        }
      }
    }
  }
}

// MARK: - Rendering description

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
  let ambisonicChannels: [Int]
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
    ambisonicChannels = o.ambisonicChannels
    points = o.points
  }

  var isChannelMask: Bool { [.channelMask, .matrix2D, .matrix3D, .binaural].contains(representation) }

  struct Wave {
    let samples: [Float]
    let scale: Float
    /// The speaker of a channel-based waveform (mask bit, pair side); nil otherwise.
    let channel: (bit: Int, side: Int)?
  }

  /// The object's waveforms from its stream set. Channel masks take, in mask order, the LFE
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

// MARK: - Output layout and panning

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

  private struct Speaker {
    let speaker: NativeSpeaker
    let az: Float
    let el: Float
    /// The DTS-UHD mask bit and side the speaker stands for.
    let bit: Int
    let side: Int
  }

  private var table: [Speaker] {
    switch self {
    case .surround714:
      return [Speaker(speaker: .left, az: 30, el: 0, bit: 1, side: 0),
              Speaker(speaker: .right, az: -30, el: 0, bit: 1, side: 1),
              Speaker(speaker: .center, az: 0, el: 0, bit: 0, side: 0),
              Speaker(speaker: .lfe, az: 0, el: -15, bit: 3, side: 0),
              Speaker(speaker: .leftSurround, az: 90, el: 0, bit: 11, side: 0),
              Speaker(speaker: .rightSurround, az: -90, el: 0, bit: 11, side: 1),
              Speaker(speaker: .rearSurroundLeft, az: 150, el: 0, bit: 6, side: 0),
              Speaker(speaker: .rearSurroundRight, az: -150, el: 0, bit: 6, side: 1),
              Speaker(speaker: .verticalHeightLeft, az: 45, el: 45, bit: 5, side: 0),
              Speaker(speaker: .verticalHeightRight, az: -45, el: 45, bit: 5, side: 1),
              Speaker(speaker: .leftTopRear, az: 135, el: 45, bit: 15, side: 0),
              Speaker(speaker: .rightTopRear, az: -135, el: 45, bit: 15, side: 1)]
    case .mask(let mask):
      var out: [Speaker] = []
      let hasSurround = mask & 0x4 != 0
      for (bit, side) in DtsUhdMask.channels(mask) {
        guard let s = Self.direct(bit: bit, side: side, hasSurround: hasSurround) else { continue }
        if out.contains(where: { $0.speaker == s }) { continue }
        let g = DtsUhdMask.geometry[bit][side]
        out.append(Speaker(speaker: s, az: g.az, el: g.el, bit: bit, side: side))
      }
      let order = NativePcm.standardOrder(out.map(\.speaker))
      return order.compactMap { s in out.first { $0.speaker == s } }
    }
  }

  /// The CoreAudio speaker of a DTS-UHD mask channel (LFE2 joins LFE).
  private static func direct(bit: Int, side: Int, hasSurround: Bool) -> NativeSpeaker? {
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

  /// The output index of a DTS-UHD mask channel when the layout has its speaker.
  private func index(bit: Int, side: Int, in t: [Speaker]) -> Int? {
    if DtsUhdMask.isLfe(bit) { return t.firstIndex { $0.speaker == .lfe } }
    if let i = t.firstIndex(where: { $0.bit == bit && $0.side == side }) { return i }
    if case .mask(let m) = self, let s = Self.direct(bit: bit, side: side, hasSurround: m & 0x4 != 0) {
      return t.firstIndex { $0.speaker == s }
    }
    return nil
  }

  /// Row-major [waveform][speaker] gains of [object] at sampling point [point], for waveforms
  /// standing for [channels] (their mask speaker, for channel-based objects).
  func gains(_ object: DtsUhdRenderObject, point: Int, channels waveChannels: [(bit: Int, side: Int)?],
             scale: Float) -> [Float] {
    let t = table
    let width = t.count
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
          if let o = index(bit: c.bit, side: 0, in: t) { g[w * width + o] = level }
          continue
        }
        if let e = exception,
           let fullIndex = fullChannels.firstIndex(where: { $0.bit == c.bit && $0.side == c.side }),
           (fullIndex + 1) * e.channels <= e.matrix.count {
          for (k, rc) in reChannels.enumerated() {
            let coefficient = Float(e.matrix[fullIndex * e.channels + k]) / 32768
            guard coefficient != 0 else { continue }
            if let o = index(bit: rc.bit, side: rc.side, in: t) {
              g[w * width + o] += coefficient * level
            } else {
              let p = pan(DtsUhdMask.geometry[rc.bit][rc.side], t, snap: 0, excluded: 0)
              for o in 0..<width { g[w * width + o] += coefficient * level * p[o] }
            }
          }
        } else if let o = index(bit: c.bit, side: c.side, in: t) {
          g[w * width + o] = level
        } else {
          let p = pan(DtsUhdMask.geometry[c.bit][c.side], t, snap: 0, excluded: 0)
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
          if let o = index(bit: rc.bit, side: rc.side, in: t) { g[w * width + o] += coefficient * level }
        }
      }
      return g
    }

    switch object.representation {
    case .object3D, .monoMultiSource:
      for (i, source) in pt.sources.enumerated() where source.active {
        let w = object.representation == .monoMultiSource ? 0 : i
        guard w < waveforms else { continue }
        let p = pan((source.azimuth, source.elevation), t, snap: object.snapCap, excluded: object.excluded)
        for o in 0..<width { g[w * width + o] += level * p[o] }
      }
    case .ambisonic:
      // A first-order sampling decoder (SN3D, ACN W Y Z X) at each speaker, energy-normalized.
      let full = (0..<width).filter { t[$0].speaker != .lfe }
      let norm = (Float(full.count) / 1.5).squareRoot() / Float(max(full.count, 1))
      for (w, acn) in object.ambisonicChannels.enumerated() where w < waveforms && acn >= 0 && acn < 4 {
        for o in full {
          let az = t[o].az * .pi / 180, el = t[o].el * .pi / 180
          let y: Float = [1, sin(az) * cos(el), sin(el), cos(az) * cos(el)][acn]
          g[w * width + o] = level * norm * y
        }
      }
    default:
      break // audio tracks without a rendering exception are for the system layer
    }
    return g
  }

  /// Gains for a source at (azimuth, elevation): pairwise panning on the ear-level ring and on
  /// the height ring, crossfaded by elevation (spread evenly over the height ring toward the
  /// zenith). A snap cap moves the source to the nearest speaker within it; excluded speakers
  /// get nothing.
  private func pan(_ direction: (az: Float, el: Float), _ t: [Speaker], snap: Float, excluded: UInt32) -> [Float] {
    var g = [Float](repeating: 0, count: t.count)
    let usable = t.indices.filter { t[$0].speaker != .lfe && excluded >> UInt32(t[$0].bit) & 1 == 0 }
    guard !usable.isEmpty else { return g }
    if snap > 0 {
      let nearest = usable.min { Self.angle(direction, (t[$0].az, t[$0].el)) < Self.angle(direction, (t[$1].az, t[$1].el)) }!
      if Self.angle(direction, (t[nearest].az, t[nearest].el)) <= snap / 2 {
        g[nearest] = 1
        return g
      }
    }
    let ear = usable.filter { t[$0].el < 20 }, height = usable.filter { t[$0].el >= 20 }
    let el = max(direction.el, 0)
    if height.isEmpty || ear.isEmpty {
      for (i, v) in Self.ring(ear.isEmpty ? height : ear, t, direction.az) { g[i] += v }
      return g
    }
    let ringElevation = height.map { t[$0].el }.reduce(0, +) / Float(height.count)
    let blend = min(el / ringElevation, 1) * .pi / 2
    for (i, v) in Self.ring(ear, t, direction.az) { g[i] += v * cos(blend) }
    let zenith = el > ringElevation ? min((el - ringElevation) / (90 - ringElevation), 1) : 0
    var heightGains = [Float](repeating: 0, count: t.count)
    for (i, v) in Self.ring(height, t, direction.az) { heightGains[i] = v }
    for i in height {
      let spread = ((1 - zenith) * heightGains[i] * heightGains[i] + zenith / Float(height.count)).squareRoot()
      g[i] += spread * sin(blend)
    }
    return g
  }

  /// Constant-power panning between the two ring speakers around [az].
  private static func ring(_ ring: [Int], _ t: [Speaker], _ az: Float) -> [(Int, Float)] {
    guard ring.count > 1 else { return ring.map { ($0, 1) } }
    let sorted = ring.sorted { t[$0].az < t[$1].az }
    func wrap(_ a: Float) -> Float { var x = a.truncatingRemainder(dividingBy: 360); if x < 0 { x += 360 }; return x }
    for k in 0..<sorted.count {
      let a = sorted[k], b = sorted[(k + 1) % sorted.count]
      let span = wrap(t[b].az - t[a].az)
      let offset = wrap(az - t[a].az)
      if span > 0, offset <= span {
        let f = offset / span * .pi / 2
        return [(a, cos(f)), (b, sin(f))]
      }
    }
    return [(sorted[0], 1)]
  }

  private static func angle(_ a: (az: Float, el: Float), _ b: (az: Float, el: Float)) -> Float {
    let r: Float = .pi / 180
    let c = sin(a.el * r) * sin(b.el * r) + cos(a.el * r) * cos(b.el * r) * cos((a.az - b.az) * r)
    return acos(min(max(c, -1), 1)) / r
  }
}
