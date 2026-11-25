// OWNER: NAT-04
//
// PCM out of Dovo's own decoders (docs/v1.2/player/NATIVE_ENGINE.md, steps 3a/3b): every audio
// decoder (AudioToolbox's or ours: DTS, TrueHD) hands the player and the MP4 writer interleaved
// Float32 sample buffers with the stream's channel layout, so iOS downmixes 5.1 / 7.1 to whatever
// plays it (speaker, AirPods with spatial audio, AirPlay). Also the fast bit reader the decoders
// share.

import AudioToolbox
import CoreMedia
import Foundation

/// A decoder that turns compressed packets into PCM sample buffers.
protocol NativePcmDecoder: AnyObject {
  var sampleRate: Double { get }
  var channels: Int { get }
  /// Interleaved Float32 at [sampleRate] × [channels] (with a channel layout for > 2 channels).
  var outputFormat: CMAudioFormatDescription { get }

  /// The PCM of one packet at [ptsNs], or nil when it decodes to nothing.
  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer?

  /// Forgets the decoder's state (after a seek).
  func reset()

  /// How much earlier than a seek target decoding has to start for the audio at the target to come
  /// out whole (overlapping transforms, pitch and filter history, Opus's 80 ms convergence).
  var preRollNs: Int64 { get }
}

extension NativePcmDecoder {
  var preRollNs: Int64 { 0 }
}

/// Speaker positions in the order a decoder writes its channels.
enum NativeSpeaker: UInt32 {
  case left = 1, right, center, lfe, leftSurround, rightSurround, leftCenter, rightCenter, centerSurround
  case leftSurroundDirect = 10, rightSurroundDirect
  case topCenterSurround = 12, verticalHeightLeft, verticalHeightCenter, verticalHeightRight
  case topBackLeft = 16, topBackCenter, topBackRight
  case rearSurroundLeft = 33, rearSurroundRight
  case leftWide = 35, rightWide
  case lfe2 = 37
  case leftTopRear = 52, rightTopRear = 54

  var label: AudioChannelLabel { rawValue }
}

enum NativePcm {
  /// The interleaved Float32 format of [speakers] at [rate] (a channel layout from 3 channels up).
  static func format(rate: Double, speakers: [NativeSpeaker]) -> CMAudioFormatDescription? {
    let n = speakers.count
    guard n > 0, rate > 0 else { return nil }
    var asbd = AudioStreamBasicDescription(
      mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: UInt32(4 * n), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * n),
      mChannelsPerFrame: UInt32(n), mBitsPerChannel: 32, mReserved: 0)
    var description: CMAudioFormatDescription?
    if n <= 2 {
      CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                     magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                     formatDescriptionOut: &description)
      return description
    }
    // An AudioChannelLayout with one description per channel.
    let size = MemoryLayout<AudioChannelLayout>.size + (n - 1) * MemoryLayout<AudioChannelDescription>.size
    let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioChannelLayout>.alignment)
    defer { raw.deallocate() }
    raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
    layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
    layout.pointee.mNumberChannelDescriptions = UInt32(n)
    withUnsafeMutablePointer(to: &layout.pointee.mChannelDescriptions) { first in
      let descriptions = UnsafeMutableRawPointer(first).assumingMemoryBound(to: AudioChannelDescription.self)
      for (i, speaker) in speakers.enumerated() {
        descriptions[i] = AudioChannelDescription(mChannelLabel: speaker.label, mChannelFlags: [], mCoordinates: (0, 0, 0))
      }
    }
    CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: size, layout: layout,
                                   magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                   formatDescriptionOut: &description)
    return description
  }

  /// [sample] (decoded PCM) without its audio before [fromNs] and without [endPaddingNs] at its end,
  /// cut to [stated] length when the container states the packet's length (and the decoded audio
  /// is longer by more than the statement's precision); [sample] itself when nothing is cut, nil
  /// when nothing is left.
  static func trim(_ sample: CMSampleBuffer, fromNs: Int64, endPaddingNs: Int64 = 0,
                   stated: (ns: Int64, precisionNs: Int64)? = nil) -> CMSampleBuffer? {
    let frames = CMSampleBufferGetNumSamples(sample)
    guard frames > 0, let format = CMSampleBufferGetFormatDescription(sample),
          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
          asbd.mSampleRate > 0, asbd.mFramesPerPacket == 1 else { return sample }
    let rate = asbd.mSampleRate
    let ptsNs = NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(sample))
    var first = 0
    if fromNs > ptsNs { first = Int((Double(fromNs - ptsNs) * rate / 1e9).rounded()) }
    var last = frames
    if endPaddingNs > 0 { last -= Int((Double(endPaddingNs) * rate / 1e9).rounded()) }
    if let stated {
      let decodedNs = Int64(Double(frames) / rate * 1e9)
      if decodedNs - stated.ns > stated.precisionNs { last = min(last, Int((Double(stated.ns) * rate / 1e9).rounded())) }
    }
    first = max(0, first)
    last = min(frames, last)
    if first == 0 && last == frames { return sample }
    guard last > first else { return nil }
    var out: CMSampleBuffer?
    guard CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                                                 sampleRange: CFRange(location: first, length: last - first),
                                                 sampleBufferOut: &out) == noErr else { return sample }
    return out
  }

  /// [frames] × channels interleaved floats as a sample buffer of [format].
  static func sample(_ samples: UnsafeBufferPointer<Float>, frames: Int, format: CMAudioFormatDescription,
                     ptsNs: Int64) -> CMSampleBuffer? {
    guard frames > 0, let base = samples.baseAddress else { return nil }
    return NativeSamples.pcm(base, byteCount: samples.count * 4, frames: frames, format: format, ptsNs: ptsNs)
  }
}

/// Reads big-endian bit fields from a byte buffer, fast: each read loads one 64-bit window (the
/// buffer is padded so no read runs past it), so the decoders' inner loops cost a few instructions.
struct NativeBits {
  private let bytes: [UInt8]
  private let count: Int
  /// The position in bits.
  private(set) var position = 0

  init(_ data: Data, offset: Int = 0) {
    self.init([UInt8](data), bitOffset: offset * 8)
  }

  init(_ bytes: [UInt8], bitOffset: Int = 0) {
    count = bytes.count
    self.bytes = bytes + [UInt8](repeating: 0, count: 8)
    position = bitOffset
  }

  var bitCount: Int { count * 8 }
  var bitsLeft: Int { bitCount - position }

  /// The next 64 bits from the current position (zeros past the end), without moving.
  @inline(__always)
  private func window() -> UInt64 {
    let byte = position >> 3
    guard byte < count else { return 0 }
    var w: UInt64 = 0
    for k in 0..<8 { w = w << 8 | UInt64(bytes[byte + k]) }
    return w << UInt64(position & 7)
  }

  /// [n] bits (0–32) as an unsigned value, without moving.
  @inline(__always)
  func peek(_ n: Int) -> UInt32 {
    n == 0 ? 0 : UInt32(truncatingIfNeeded: window() >> UInt64(64 - n))
  }

  /// [n] bits (0–32) as an unsigned value; reads past the end as zeros.
  @inline(__always)
  mutating func read(_ n: Int) -> UInt32 {
    let value = peek(n)
    position += n
    return value
  }

  /// [n] bits as a two's complement signed value.
  @inline(__always)
  mutating func readSigned(_ n: Int) -> Int32 {
    let raw = read(n)
    guard n > 0, n < 32 else { return Int32(bitPattern: raw) }
    let sign = UInt32(1) << UInt32(n - 1)
    return raw & sign != 0 ? Int32(raw) - Int32(1 << n) : Int32(raw)
  }

  @inline(__always)
  mutating func bit() -> Bool { read(1) == 1 }

  mutating func skip(_ n: Int) { position += n }

  mutating func align() { position = (position + 7) & ~7 }

  mutating func seek(toBit bit: Int) { position = bit }
}
