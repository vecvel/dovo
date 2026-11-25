// OWNER: NAT-02
//
// The decoded-audio path (docs/v1.2/player/NATIVE_ENGINE.md, foundation): compressed packets in,
// interleaved Float32 PCM sample buffers out, through an AudioToolbox converter. The player uses it
// for codecs the audio renderer can't take compressed (FLAC, Opus, ALAC), the MP4 writer for
// re-encoding audio to AAC; our own decoders (DTS, TrueHD, …) will produce the same PCM buffers.

import AudioToolbox
import CoreMedia
import Foundation

/// What a decoder needs to know about a compressed stream.
struct NativeAudioInput {
  var asbd: AudioStreamBasicDescription
  /// Magic cookie candidates, tried in order (formats whose cookie layout varies between muxers).
  var cookies: [Data?]
}

final class NativeAudioDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  /// Interleaved Float32 at [sampleRate] × [channels].
  let outputFormat: CMAudioFormatDescription
  private let converter: AudioConverterRef
  private let output: UnsafeMutableRawPointer
  private let outputCapacity: Int
  private let feed = Feed()
  private let formatID: AudioFormatID

  /// The largest packet any supported codec decodes to (FLAC allows 65535 frames).
  private static let maxFrames = 65536

  init?(_ input: NativeAudioInput) {
    var source = input.asbd
    let channels = Int(source.mChannelsPerFrame)
    guard channels > 0, channels <= 8, source.mSampleRate > 0 else { return nil }
    var pcm = AudioStreamBasicDescription(
      mSampleRate: source.mSampleRate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
      mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    var made: AudioConverterRef?
    for cookie in input.cookies {
      var ref: AudioConverterRef?
      guard AudioConverterNew(&source, &pcm, &ref) == noErr, let ref else { continue }
      if let cookie, !cookie.isEmpty {
        let status = cookie.withUnsafeBytes {
          AudioConverterSetProperty(ref, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), $0.baseAddress!)
        }
        if status != noErr {
          AudioConverterDispose(ref)
          continue
        }
      }
      made = ref
      break
    }
    guard let made else { return nil }
    // Multichannel PCM carries the converter's channel layout, so iOS maps 5.1 / 7.1 right.
    var format: CMAudioFormatDescription?
    var layoutSize: UInt32 = 0
    var layout: UnsafeMutableRawPointer?
    if channels > 2, AudioConverterGetPropertyInfo(made, kAudioConverterOutputChannelLayout, &layoutSize, nil) == noErr,
       layoutSize > 0 {
      let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(layoutSize), alignment: 8)
      if AudioConverterGetProperty(made, kAudioConverterOutputChannelLayout, &layoutSize, raw) == noErr {
        layout = raw
      } else {
        raw.deallocate()
      }
    }
    defer { layout?.deallocate() }
    guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &pcm, layoutSize: layout == nil ? 0 : Int(layoutSize),
                                         layout: layout?.assumingMemoryBound(to: AudioChannelLayout.self),
                                         magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                         formatDescriptionOut: &format) == noErr, let format else {
      AudioConverterDispose(made)
      return nil
    }
    converter = made
    formatID = input.asbd.mFormatID
    sampleRate = source.mSampleRate
    self.channels = channels
    outputFormat = format
    outputCapacity = Self.maxFrames * 4 * channels
    output = UnsafeMutableRawPointer.allocate(byteCount: outputCapacity, alignment: 16)
  }

  deinit {
    AudioConverterDispose(converter)
    output.deallocate()
    feed.release()
  }

  /// Forgets the decoder's state (after a seek).
  func reset() { AudioConverterReset(converter) }

  /// Opus needs 80 ms of pre-roll before a seek target (RFC 7845 section 4.6).
  var preRollNs: Int64 { formatID == kAudioFormatOpus ? 80_000_000 : 0 }

  /// The PCM of one packet at [ptsNs], or nil when it decodes to nothing (priming, a bad packet).
  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard !packet.isEmpty else { return nil }
    feed.load(packet, channels: UInt32(channels))
    var frames = UInt32(Self.maxFrames)
    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
      mNumberChannels: UInt32(channels), mDataByteSize: UInt32(outputCapacity), mData: output))
    let status = AudioConverterFillComplexBuffer(converter, Feed.proc, Unmanaged.passUnretained(feed).toOpaque(),
                                                 &frames, &list, nil)
    guard status == noErr || status == Feed.drained, frames > 0 else { return nil }
    return NativeSamples.pcm(output, byteCount: Int(frames) * 4 * channels, frames: Int(frames),
                             format: outputFormat, ptsNs: ptsNs)
  }

  /// Hands the converter exactly one packet per call.
  private final class Feed {
    static let drained: OSStatus = 0x6472_6E64 // 'drnd': no more input for this call

    private var bytes: UnsafeMutableRawPointer?
    private var capacity = 0
    private var count = 0
    private var channels: UInt32 = 1
    private var consumed = true
    /// A stable address the converter may keep while it decodes the packet.
    private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

    func load(_ packet: Data, channels: UInt32) {
      if packet.count > capacity {
        bytes?.deallocate()
        capacity = max(packet.count, 4096)
        bytes = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
      }
      packet.withUnsafeBytes { bytes?.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
      count = packet.count
      self.channels = channels
      consumed = false
      description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                         mDataByteSize: UInt32(packet.count))
    }

    func release() {
      bytes?.deallocate()
      bytes = nil
      description.deallocate()
    }

    static let proc: AudioConverterComplexInputDataProc = { _, packets, data, descriptions, user in
      let feed = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
      guard !feed.consumed, let bytes = feed.bytes else {
        packets.pointee = 0
        return Feed.drained
      }
      feed.consumed = true
      packets.pointee = 1
      data.pointee.mNumberBuffers = 1
      data.pointee.mBuffers.mData = bytes
      data.pointee.mBuffers.mDataByteSize = UInt32(feed.count)
      data.pointee.mBuffers.mNumberChannels = feed.channels
      descriptions?.pointee = feed.description
      return noErr
    }
  }
}
