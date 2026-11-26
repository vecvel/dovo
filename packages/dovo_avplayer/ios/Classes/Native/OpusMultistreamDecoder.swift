// OWNER: NAT-09
//
// Multichannel Opus (docs/v1.2/player/NATIVE_ENGINE.md, step 5; RFC 7845 section 5.1.1, RFC 6716
// appendix B, RFC 8486): an Opus packet of a multichannel track holds several elementary streams,
// coupled (stereo) ones first, all but the last in self-delimiting framing. This decoder splits a
// packet into its streams, rewrites each to standard framing, decodes it with AudioToolbox's Opus
// decoder (mono or stereo, which is all it takes) and maps the decoded channels to the output:
//
// - Mapping families 1 and 255 up to 8 channels: through the header's channel mapping, in the
//   Vorbis channel order (family 255 has no defined order and plays in that one too).
// - Family 255 above 8 channels: the channels have no defined meaning; the first 8 play as 7.1 and
//   the rest are spread over front left and right (NativeSpeakerLayouts.foldBeyond71).
// - Ambisonics, family 2 (channel mapping onto ACN/SN3D channels) and family 3 (a demixing matrix
//   from the coded channels to ACN/SN3D), orders 0 to 14 with optional non-diegetic stereo:
//   rendered to a 7.1.4 bed that iOS spatialises for headphones (NativeAmbisonics).
//
// Everything past the plain mapping is one matrix product per packet (vDSP), with the output gain
// folded in.

import AudioToolbox
import Accelerate
import CoreMedia
import Foundation

/// The OpusHead identification header (RFC 7845 section 5.1), Matroska's CodecPrivate.
struct OpusHead {
  let channels: Int
  let preSkip: Int
  /// Output gain in dB.
  let gainDb: Double
  let family: Int
  let streams: Int
  let coupled: Int
  /// The stream channel of each output channel (255: silent); empty for family 3.
  let mapping: [Int]
  /// Family 3: the demixing matrix from the (streams + coupled) decoded channels to the [channels]
  /// ambisonic channels, Q15, column-major (decoded channel j's column starts at j × channels).
  let demixing: [Int16]

  init?(_ data: Data) {
    let b = [UInt8](data)
    guard b.count >= 19, Array(b[0..<8]) == Array("OpusHead".utf8), b[8] >> 4 == 0 else { return nil }
    channels = Int(b[9])
    preSkip = Int(b[10]) | Int(b[11]) << 8
    gainDb = Double(Int16(bitPattern: UInt16(b[16]) | UInt16(b[17]) << 8)) / 256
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
  private let decoders: [OpusStreamDecoder]
  /// Each stream's decoded PCM (interleaved, 1 or 2 channels).
  private let streamPcm: [UnsafeMutablePointer<Float>]
  private let pcm: UnsafeMutablePointer<Float>
  private let gain: Float
  /// The map from the decoded channels (coupled pairs, then mono streams) to the output, for
  /// everything but a plain channel mapping; [coded] holds the decoded channels interleaved for it.
  private let matrix: NativeChannelMatrix?
  private let coded: UnsafeMutablePointer<Float>?
  /// One stream rewritten to standard framing.
  private var undelimited: [UInt8] = []

  /// The longest Opus packet: 120 ms at 48 kHz.
  private static let maxFrames = 5760

  init?(head: OpusHead) {
    let gain = Float(pow(10, head.gainDb / 20))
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
    var list: [OpusStreamDecoder] = []
    for s in 0..<head.streams {
      guard let decoder = OpusStreamDecoder(channels: s < head.coupled ? 2 : 1) else { return nil }
      list.append(decoder)
    }
    self.head = head
    decoders = list
    channels = speakers.count
    outputFormat = format
    streamPcm = (0..<head.streams).map { _ in .allocate(capacity: Self.maxFrames * 2) }
    pcm = .allocate(capacity: Self.maxFrames * speakers.count)
    self.gain = gain
    self.matrix = matrix?.scaled(gain)
    coded = matrix == nil ? nil : .allocate(capacity: Self.maxFrames * codedCount)
    undelimited.reserveCapacity(1500)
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
    var frames = Int.max
    let ok = packet.withUnsafeBytes { raw -> Bool in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress, !raw.isEmpty else { return false }
      var offset = 0
      for s in 0..<head.streams {
        let decoded: Int
        if s < head.streams - 1 {
          guard let used = Self.undelimit(base + offset, raw.count - offset, into: &undelimited) else { return false }
          offset += used
          decoded = undelimited.withUnsafeBufferPointer { decoders[s].decode($0.baseAddress!, $0.count, into: streamPcm[s]) }
        } else {
          guard offset < raw.count else { return false }
          decoded = decoders[s].decode(base + offset, raw.count - offset, into: streamPcm[s])
        }
        frames = min(frames, decoded)
      }
      return true
    }
    guard ok, frames > 0, frames != Int.max else { return nil }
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
    let n = vDSP_Length(frames)
    var scale = gain
    for (c, index) in head.mapping.enumerated() {
      let out = pcm + c
      if index == 255 {
        vDSP_vclr(out, channels, n)
      } else if index < 2 * head.coupled {
        vDSP_vsmul(streamPcm[index / 2] + index % 2, 2, &scale, out, channels, n)
      } else {
        vDSP_vsmul(streamPcm[head.coupled + index - 2 * head.coupled], 1, &scale, out, channels, n)
      }
    }
  }

  /// Rewrites the self-delimited packet at [p] (RFC 6716 appendix B) to standard framing in
  /// [out]; the bytes it took, or nil when it's malformed.
  static func undelimit(_ p: UnsafePointer<UInt8>, _ count: Int, into out: inout [UInt8]) -> Int? {
    guard count > 1 else { return nil }
    out.removeAll(keepingCapacity: true)
    out.append(p[0])
    var pos = 1
    func size(keep: Bool) -> Int? {
      guard pos < count else { return nil }
      let first = Int(p[pos])
      if first < 252 {
        if keep { out.append(p[pos]) }
        pos += 1
        return first
      }
      guard pos + 1 < count else { return nil }
      if keep { out.append(contentsOf: [p[pos], p[pos + 1]]) }
      pos += 2
      return first + 4 * Int(p[pos - 1])
    }
    var payload = 0
    switch p[0] & 3 {
    case 0:
      guard let n = size(keep: false) else { return nil }
      payload = n
    case 1:
      guard let n = size(keep: false) else { return nil }
      payload = 2 * n
    case 2:
      guard let first = size(keep: true), let second = size(keep: false) else { return nil }
      payload = first + second
    default:
      guard pos < count else { return nil }
      let header = p[pos]
      out.append(header)
      pos += 1
      let frameCount = Int(header & 0x3F)
      guard frameCount > 0 else { return nil }
      var padding = 0
      if header & 0x40 != 0 {
        while true {
          guard pos < count else { return nil }
          let v = Int(p[pos])
          out.append(p[pos])
          pos += 1
          padding += v == 255 ? 254 : v
          if v != 255 { break }
        }
      }
      if header & 0x80 != 0 {
        for _ in 0..<(frameCount - 1) {
          guard let n = size(keep: true) else { return nil }
          payload += n
        }
        guard let last = size(keep: false) else { return nil }
        payload += last
      } else {
        guard let n = size(keep: false) else { return nil }
        payload = n * frameCount
      }
      payload += padding
    }
    guard pos + payload <= count else { return nil }
    out.append(contentsOf: UnsafeBufferPointer(start: p + pos, count: payload))
    return pos + payload
  }
}

/// One mono or stereo Opus stream through AudioToolbox, decoding into a caller's buffer.
final class OpusStreamDecoder {
  let channels: Int
  private var converter: AudioConverterRef
  /// The packet length (in 48 kHz samples) the converter was made for; the system decoder wants
  /// it to match, so 2.5 and 5 ms packets get their own converter.
  private var framesPerPacket = 960
  private var input: UnsafeRawPointer?
  private var inputCount = 0
  private var pending = false
  private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

  private static let maxFrames: UInt32 = 5760
  private static let drained: OSStatus = 0x6472_6E64 // 'drnd'

  init?(channels: Int) {
    guard let ref = Self.makeConverter(channels: channels, framesPerPacket: 960) else {
      description.deallocate()
      return nil
    }
    converter = ref
    self.channels = channels
  }

  private static func makeConverter(channels: Int, framesPerPacket: Int) -> AudioConverterRef? {
    var source = AudioStreamBasicDescription(
      mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
      mFramesPerPacket: UInt32(framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
      mBitsPerChannel: 0, mReserved: 0)
    var pcm = AudioStreamBasicDescription(
      mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
      mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    var ref: AudioConverterRef?
    guard AudioConverterNew(&source, &pcm, &ref) == noErr else { return nil }
    return ref
  }

  /// The 48 kHz samples of the standard-framed packet at [p] (RFC 6716 section 3.1), or nil.
  static func samples(_ p: UnsafePointer<UInt8>, _ count: Int) -> Int? {
    guard count >= 1 else { return nil }
    let config = Int(p[0] >> 3)
    let perFrame: Int
    switch config {
    case 0...11: perFrame = [480, 960, 1920, 2880][config & 3]
    case 12...15: perFrame = config & 1 == 0 ? 480 : 960
    default: perFrame = [120, 240, 480, 960][config & 3]
    }
    switch p[0] & 3 {
    case 0: return perFrame
    case 1, 2: return 2 * perFrame
    default:
      guard count >= 2, p[1] & 0x3F > 0, Int(p[1] & 0x3F) * perFrame <= 5760 else { return nil }
      return Int(p[1] & 0x3F) * perFrame
    }
  }

  deinit {
    AudioConverterDispose(converter)
    description.deallocate()
  }

  func reset() { AudioConverterReset(converter) }

  /// Decodes one standard-framed packet into [output] (room for 5760 frames); the frames.
  func decode(_ packet: UnsafePointer<UInt8>, _ count: Int, into output: UnsafeMutablePointer<Float>) -> Int {
    guard count > 0 else { return 0 }
    let frames = convert(packet, count, into: output)
    // The system decoder refuses packets much shorter than the length its converter was made for
    // (2.5 ms CELT frames): such a stream gets a converter made for its own length.
    guard frames == 0, let length = Self.samples(packet, count), length != framesPerPacket,
          let made = Self.makeConverter(channels: channels, framesPerPacket: length) else { return frames }
    AudioConverterDispose(converter)
    converter = made
    framesPerPacket = length
    return convert(packet, count, into: output)
  }

  private func convert(_ packet: UnsafePointer<UInt8>, _ count: Int, into output: UnsafeMutablePointer<Float>) -> Int {
    input = UnsafeRawPointer(packet)
    inputCount = count
    pending = true
    description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                       mDataByteSize: UInt32(count))
    var frames = Self.maxFrames
    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
      mNumberChannels: UInt32(channels), mDataByteSize: frames * UInt32(4 * channels), mData: output))
    let status = AudioConverterFillComplexBuffer(converter, Self.proc, Unmanaged.passUnretained(self).toOpaque(),
                                                 &frames, &list, nil)
    input = nil
    guard status == noErr || status == Self.drained else { return 0 }
    return Int(frames)
  }

  private static let proc: AudioConverterComplexInputDataProc = { _, packets, data, descriptions, user in
    let me = Unmanaged<OpusStreamDecoder>.fromOpaque(user!).takeUnretainedValue()
    guard me.pending, let input = me.input else {
      packets.pointee = 0
      return OpusStreamDecoder.drained
    }
    me.pending = false
    packets.pointee = 1
    data.pointee.mNumberBuffers = 1
    data.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: input)
    data.pointee.mBuffers.mDataByteSize = UInt32(me.inputCount)
    data.pointee.mBuffers.mNumberChannels = UInt32(me.channels)
    descriptions?.pointee = me.description
    return noErr
  }
}
