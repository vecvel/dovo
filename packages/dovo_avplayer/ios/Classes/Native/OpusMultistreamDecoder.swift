// OWNER: NAT-09
//
// Multichannel Opus (docs/v1.2/player/NATIVE_ENGINE.md, step 5; RFC 7845 section 5.1.1, RFC 6716
// appendix B): an Opus packet of a 5.1 or 7.1 track holds several elementary streams, coupled
// (stereo) ones first, all but the last in self-delimiting framing. This decoder splits a packet
// into its streams, rewrites each to standard framing, decodes it with AudioToolbox's Opus decoder
// (mono or stereo, which is all it takes) and maps the decoded channels to the output channels
// through the header's channel mapping, in the Vorbis channel order of mapping family 1.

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
  /// The stream channel of each output channel (255: silent).
  let mapping: [Int]

  init?(_ data: Data) {
    let b = [UInt8](data)
    guard b.count >= 19, Array(b[0..<8]) == Array("OpusHead".utf8), b[8] >> 4 == 0 else { return nil }
    channels = Int(b[9])
    preSkip = Int(b[10]) | Int(b[11]) << 8
    gainDb = Double(Int16(bitPattern: UInt16(b[16]) | UInt16(b[17]) << 8)) / 256
    family = Int(b[18])
    guard channels > 0 else { return nil }
    if family == 0 {
      guard channels <= 2 else { return nil }
      streams = 1
      coupled = channels - 1
      mapping = Array(0..<channels)
    } else {
      guard b.count >= 21 + channels else { return nil }
      streams = Int(b[19])
      coupled = Int(b[20])
      mapping = b[21..<(21 + channels)].map(Int.init)
      guard streams > 0, coupled <= streams, streams + coupled <= 255,
            mapping.allSatisfy({ $0 == 255 || $0 < streams + coupled }) else { return nil }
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
  /// One stream rewritten to standard framing.
  private var undelimited: [UInt8] = []

  /// The longest Opus packet: 120 ms at 48 kHz.
  private static let maxFrames = 5760

  init?(head: OpusHead) {
    // Families 0, 1 (Vorbis order) and 255 (unidentified, played in the Vorbis order); the
    // ambisonic families can't be played as speakers.
    guard [0, 1, 255].contains(head.family), head.channels <= 8,
          let speakers = NativeSpeakerLayouts.vorbis(head.channels),
          let format = NativePcm.format(rate: 48000, speakers: speakers) else { return nil }
    var list: [OpusStreamDecoder] = []
    for s in 0..<head.streams {
      guard let decoder = OpusStreamDecoder(channels: s < head.coupled ? 2 : 1) else { return nil }
      list.append(decoder)
    }
    self.head = head
    decoders = list
    channels = head.channels
    outputFormat = format
    streamPcm = (0..<head.streams).map { _ in .allocate(capacity: Self.maxFrames * 2) }
    pcm = .allocate(capacity: Self.maxFrames * head.channels)
    gain = Float(pow(10, head.gainDb / 20))
    undelimited.reserveCapacity(1500)
  }

  deinit {
    streamPcm.forEach { $0.deallocate() }
    pcm.deallocate()
  }

  func reset() { decoders.forEach { $0.reset() } }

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
    mix(frames)
    return NativePcm.sample(UnsafeBufferPointer(start: pcm, count: frames * channels), frames: frames,
                            format: outputFormat, ptsNs: ptsNs)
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
  private let converter: AudioConverterRef
  private var input: UnsafeRawPointer?
  private var inputCount = 0
  private var pending = false
  private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

  private static let maxFrames: UInt32 = 5760
  private static let drained: OSStatus = 0x6472_6E64 // 'drnd'

  init?(channels: Int) {
    var source = AudioStreamBasicDescription(
      mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
      mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
    var pcm = AudioStreamBasicDescription(
      mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
      mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    var ref: AudioConverterRef?
    guard AudioConverterNew(&source, &pcm, &ref) == noErr, let ref else {
      description.deallocate()
      return nil
    }
    converter = ref
    self.channels = channels
  }

  deinit {
    AudioConverterDispose(converter)
    description.deallocate()
  }

  func reset() { AudioConverterReset(converter) }

  /// Decodes one standard-framed packet into [output] (room for 5760 frames); the frames.
  func decode(_ packet: UnsafePointer<UInt8>, _ count: Int, into output: UnsafeMutablePointer<Float>) -> Int {
    guard count > 0 else { return 0 }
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
