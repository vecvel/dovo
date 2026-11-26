// OWNER: NAT-09
//
// Opus tracks of every channel count (RFC 7845 section 5.1.1, RFC 6716 appendix B, RFC 8486): a
// packet holds one elementary stream per coupled pair or mono channel, coupled ones first, all but
// the last in self-delimited framing. Each stream goes through Dovo's own Opus decoder
// (OpusDecoder.swift) and the decoded channels are mapped to the output:
//
// - Mapping family 0 (mono or stereo, one stream) and families 1 and 255 up to 8 channels: through
//   the header's channel mapping, in the Vorbis channel order (family 255 has no defined order and
//   plays in that one too).
// - Family 255 above 8 channels: the channels have no defined meaning; the first 8 play as 7.1 and
//   the rest are spread over front left and right (NativeSpeakerLayouts.foldBeyond71).
// - Ambisonics, family 2 (channel mapping onto ACN/SN3D channels) and family 3 (a demixing matrix
//   from the coded channels to ACN/SN3D), orders 0 to 14 with optional non-diegetic stereo:
//   rendered to a 7.1.4 bed that iOS spatialises for headphones (NativeAmbisonics).
//
// The header's output gain is applied by each stream decoder; everything past the plain mapping is
// one matrix product per packet (vDSP).

import Accelerate
import CoreMedia
import Foundation

/// The OpusHead identification header (RFC 7845 section 5.1), Matroska's CodecPrivate.
struct OpusHead {
  let channels: Int
  /// Output gain in 1/256 dB.
  let gainQ8: Int
  let family: Int
  let streams: Int
  let coupled: Int
  /// The stream channel of each output channel (255: silent); empty for family 3.
  let mapping: [Int]
  /// Family 3: the demixing matrix from the (streams + coupled) decoded channels to the [channels]
  /// ambisonic channels, Q15, column-major (decoded channel j's column starts at j × channels).
  let demixing: [Int16]

  /// A mono or stereo stream without a header (mapping family 0, no gain).
  init?(channels: Int) {
    guard channels == 1 || channels == 2 else { return nil }
    self.channels = channels
    gainQ8 = 0
    family = 0
    streams = 1
    coupled = channels - 1
    mapping = Array(0..<channels)
    demixing = []
  }

  init?(_ data: Data) {
    let b = [UInt8](data)
    guard b.count >= 19, Array(b[0..<8]) == Array("OpusHead".utf8), b[8] >> 4 == 0 else { return nil }
    channels = Int(b[9])
    gainQ8 = Int(Int16(bitPattern: UInt16(b[16]) | UInt16(b[17]) << 8))
    family = Int(b[18])
    guard channels > 0 else { return nil }
    if family == 0 {
      demixing = []
      guard channels <= 2 else { return nil }
      streams = 1
      coupled = channels - 1
      mapping = Array(0..<channels)
    } else if family == 3 {
      guard b.count >= 21 else { return nil }
      streams = Int(b[19])
      coupled = Int(b[20])
      let coded = streams + coupled
      guard streams > 0, coupled <= streams, coded <= 255, b.count >= 21 + 2 * channels * coded,
            NativeAmbisonics.order(channels: channels) != nil else { return nil }
      mapping = []
      demixing = (0..<(channels * coded)).map { Int16(bitPattern: UInt16(b[21 + 2 * $0]) | UInt16(b[22 + 2 * $0]) << 8) }
    } else {
      demixing = []
      guard b.count >= 21 + channels else { return nil }
      streams = Int(b[19])
      coupled = Int(b[20])
      mapping = b[21..<(21 + channels)].map(Int.init)
      guard streams > 0, coupled <= streams, streams + coupled <= 255,
            mapping.allSatisfy({ $0 == 255 || $0 < streams + coupled }) else { return nil }
      if family == 2 { guard NativeAmbisonics.order(channels: channels) != nil else { return nil } }
    }
  }
}

final class OpusMultistreamDecoder: NativePcmDecoder {
  let sampleRate: Double = 48000
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  private let head: OpusHead
  private let decoders: [OpusDecoder]
  /// Each stream's decoded PCM (interleaved, 1 or 2 channels).
  private let streamPcm: [UnsafeMutablePointer<Float>]
  private let pcm: UnsafeMutablePointer<Float>
  /// The map from the decoded channels (coupled pairs, then mono streams) to the output, for
  /// everything but a plain channel mapping; [coded] holds the decoded channels interleaved for it.
  private let matrix: NativeChannelMatrix?
  private let coded: UnsafeMutablePointer<Float>?
  /// Samples of the last packet, for concealing a missing one.
  private var lastSamples = 960

  private static let maxFrames = OpusDecoder.maxFrames

  init?(head: OpusHead) {
    let codedCount = head.streams + head.coupled
    var matrix: NativeChannelMatrix?
    let speakers: [NativeSpeaker]
    switch head.family {
    case 0, 1:
      guard let layout = NativeSpeakerLayouts.vorbis(head.channels) else { return nil }
      speakers = layout
    case 255 where head.channels <= 8:
      guard let layout = NativeSpeakerLayouts.vorbis(head.channels) else { return nil }
      speakers = layout
    case 255:
      guard let fold = NativeSpeakerLayouts.foldBeyond71(head.channels),
            let routed = fold.after(Self.routing(head)), let layout = NativeSpeakerLayouts.vorbis(8) else { return nil }
      matrix = routed
      speakers = layout
    case 2:
      guard let render = NativeAmbisonics.decoder(channels: head.channels), let routed = render.after(Self.routing(head))
      else { return nil }
      matrix = routed
      speakers = NativeSpeakerLayouts.atmos714
    case 3:
      let demix = NativeChannelMatrix(inputs: codedCount, outputs: head.channels,
                                      coefficients: head.demixing.map { Float($0) / 32768 })
      guard let demix, let render = NativeAmbisonics.decoder(channels: head.channels), let routed = render.after(demix)
      else { return nil }
      matrix = routed
      speakers = NativeSpeakerLayouts.atmos714
    default:
      return nil
    }
    guard let format = NativePcm.format(rate: 48000, speakers: speakers) else { return nil }
    decoders = (0..<head.streams).map { s in
      let decoder = OpusDecoder(channels: s < head.coupled ? 2 : 1)
      decoder.gainQ8 = head.gainQ8
      return decoder
    }
    self.head = head
    channels = speakers.count
    outputFormat = format
    streamPcm = (0..<head.streams).map { _ in .allocate(capacity: Self.maxFrames * 2) }
    pcm = .allocate(capacity: Self.maxFrames * speakers.count)
    self.matrix = matrix
    coded = matrix == nil ? nil : .allocate(capacity: Self.maxFrames * codedCount)
  }

  deinit {
    streamPcm.forEach { $0.deallocate() }
    pcm.deallocate()
    coded?.deallocate()
  }

  func reset() { decoders.forEach { $0.reset() } }

  /// RFC 7845 section 4.6: 80 ms of pre-roll before a seek target.
  var preRollNs: Int64 { 80_000_000 }

  /// The header's channel mapping as a matrix from the decoded channels to the stream's channels.
  private static func routing(_ head: OpusHead) -> NativeChannelMatrix {
    let coded = head.streams + head.coupled
    var m = [Float](repeating: 0, count: coded * head.channels)
    for (c, index) in head.mapping.enumerated() where index != 255 { m[index * head.channels + c] = 1 }
    return NativeChannelMatrix(inputs: coded, outputs: head.channels, coefficients: m)!
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    var frames = 0
    let ok = packet.withUnsafeBytes { raw -> Bool in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress, !raw.isEmpty else {
        // A missing packet: every stream conceals as long as the last one lasted.
        for (s, decoder) in decoders.enumerated() {
          guard let n = decoder.decode(nil, count: 0, lostFrames: lastSamples, into: streamPcm[s]) else { return false }
          frames = n
        }
        return true
      }
      // RFC 7845 5.1.1: every stream but the last is self-delimited; all must last as long.
      var packets: [(Int, OpusDecoder.Packet)] = []
      var offset = 0
      for s in 0..<head.streams {
        guard offset < raw.count,
              let p = OpusDecoder.Packet(base + offset, count: raw.count - offset, selfDelimited: s < head.streams - 1),
              packets.first.map({ $0.1.samples == p.samples }) ?? true else { return false }
        packets.append((offset, p))
        offset += p.consumed
      }
      for (s, (start, p)) in packets.enumerated() {
        guard let n = decoders[s].decode(base + start, count: raw.count - start, packet: p, into: streamPcm[s]) else {
          return false
        }
        frames = n
      }
      return true
    }
    guard ok, frames > 0 else { return nil }
    lastSamples = frames
    if let matrix, let coded {
      gather(frames, into: coded)
      matrix.apply(coded, frames: frames, into: pcm)
    } else {
      mix(frames)
    }
    return NativePcm.sample(UnsafeBufferPointer(start: pcm, count: frames * channels), frames: frames,
                            format: outputFormat, ptsNs: ptsNs)
  }

  /// Interleaves the decoded channels (coupled pairs first, then the mono streams) into [out].
  private func gather(_ frames: Int, into out: UnsafeMutablePointer<Float>) {
    let stride = vDSP_Length(head.streams + head.coupled)
    var column = 0
    for (s, decoder) in decoders.enumerated() {
      vDSP_mmov(streamPcm[s], out + column, vDSP_Length(decoder.channels), vDSP_Length(frames),
                vDSP_Length(decoder.channels), stride)
      column += decoder.channels
    }
  }

  /// Routes each stream channel to its output channels (RFC 7845 section 5.1.1).
  private func mix(_ frames: Int) {
    for (c, index) in head.mapping.enumerated() {
      let out = pcm + c
      if index == 255 {
        for i in 0..<frames { out[i * channels] = 0 }
      } else if index < 2 * head.coupled {
        let source = streamPcm[index / 2] + index % 2
        for i in 0..<frames { out[i * channels] = source[2 * i] }
      } else {
        let source = streamPcm[head.coupled + index - 2 * head.coupled]
        for i in 0..<frames { out[i * channels] = source[i] }
      }
    }
  }
}
