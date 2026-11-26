// OWNER: NAT-04
//
// PCM out of Dovo's own decoders (docs/v1.2/player/NATIVE_ENGINE.md, steps 3a/3b): every audio
// decoder (AudioToolbox's or ours: DTS, TrueHD) hands the player and the MP4 writer interleaved
// Float32 sample buffers with the stream's channel layout (5.1, 7.1, 7.1.4 …), labelled the way
// iOS's spatial renderer expects, so iOS downmixes or spatializes it for whatever plays it
// (speaker, AirPods and HomePod with spatial audio, AirPlay). Also the fast bit reader the decoders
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

  /// At the end of the stream: the PCM of what the decoder still holds (whole frames whose bits
  /// came with the last packet but that only a following packet would have released), at
  /// [ptsNs], or nil. Decoding after it starts over, as after `reset`.
  func drain(ptsNs: Int64) -> CMSampleBuffer?

  /// How much earlier than a seek target decoding has to start for the audio at the target to come
  /// out whole (overlapping transforms, pitch and filter history, Opus's 80 ms convergence).
  var preRollNs: Int64 { get }
}

extension NativePcmDecoder {
  var preRollNs: Int64 { 0 }
  func drain(ptsNs: Int64) -> CMSampleBuffer? { nil }
}

/// Speaker positions in the order a decoder writes its channels (CoreAudio channel labels).
enum NativeSpeaker: UInt32 {
  case left = 1, right, center, lfe, leftSurround, rightSurround, leftCenter, rightCenter, centerSurround
  case leftSurroundDirect = 10, rightSurroundDirect
  case topCenterSurround = 12, verticalHeightLeft, verticalHeightCenter, verticalHeightRight
  case topBackLeft = 16, topBackCenter, topBackRight
  case rearSurroundLeft = 33, rearSurroundRight
  case leftWide = 35, rightWide
  case lfe2 = 37
  /// Top middle (side height) and top rear: the labels of the Atmos layouts (5.1.2 / 7.1.4 …).
  case leftTopMiddle = 49, rightTopMiddle = 51
  case leftTopRear = 52, centerTopRear, rightTopRear

  var label: AudioChannelLabel { rawValue }
}

enum NativePcm {
  /// The interleaved Float32 format of [speakers] at [rate] (a channel layout from 3 channels up).
  ///
  /// The layout is spatial-ready: labels are the ones iOS's spatial renderer (AirPods, HomePod,
  /// Atmos-capable outputs) places on its speaker map. A 7.1 layout's side pair is Ls / Rs, top rear
  /// heights are Ltr / Rtr, and a layout that is a standard one in standard order (5.1, 7.1, 5.1.2,
  /// 5.1.4, 7.1.2, 7.1.4, 9.1.6) is tagged as such; any other carries one description per channel.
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
    let labels = spatialLabels(speakers)
    if let tag = standardTags.first(where: { $0.labels == labels })?.tag {
      var layout = AudioChannelLayout()
      layout.mChannelLayoutTag = tag
      CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                     layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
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
      for (i, label) in labels.enumerated() {
        descriptions[i] = AudioChannelDescription(mChannelLabel: label, mChannelFlags: [], mCoordinates: (0, 0, 0))
      }
    }
    CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: size, layout: layout,
                                   magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                   formatDescriptionOut: &description)
    return description
  }

  /// The CoreAudio labels of [speakers] as the spatial renderer expects them: a side surround pair
  /// without a Ls / Rs pair beside it is the layout's Ls / Rs (CoreAudio's 7.1 is L R C LFE Ls Rs
  /// Rls Rrs, Ls / Rs at the sides), and top back speakers are the Atmos top rear pair.
  static func spatialLabels(_ speakers: [NativeSpeaker]) -> [AudioChannelLabel] {
    let sideIsSurround = speakers.contains(.leftSurroundDirect) && !speakers.contains(.leftSurround)
      && speakers.contains(.rightSurroundDirect) && !speakers.contains(.rightSurround)
    return speakers.map { speaker in
      switch speaker {
      case .leftSurroundDirect where sideIsSurround: return NativeSpeaker.leftSurround.label
      case .rightSurroundDirect where sideIsSurround: return NativeSpeaker.rightSurround.label
      case .topBackLeft: return NativeSpeaker.leftTopRear.label
      case .topBackCenter: return NativeSpeaker.centerTopRear.label
      case .topBackRight: return NativeSpeaker.rightTopRear.label
      default: return speaker.label
      }
    }
  }

  /// [speakers] in CoreAudio's standard order (L R C LFE, surrounds, then heights front to back),
  /// so a decoder that is free to order its channels can hit a standard layout tag.
  static func standardOrder(_ speakers: [NativeSpeaker]) -> [NativeSpeaker] {
    speakers.sorted { (rank[$0] ?? 99, $0.rawValue) < (rank[$1] ?? 99, $1.rawValue) }
  }

  private static let rank: [NativeSpeaker: Int] = [
    .left: 0, .right: 1, .center: 2, .lfe: 3, .leftSurround: 4, .rightSurround: 5, .rearSurroundLeft: 6,
    .rearSurroundRight: 7, .leftWide: 8, .rightWide: 9, .leftSurroundDirect: 10, .rightSurroundDirect: 11,
    .leftCenter: 12, .rightCenter: 13, .centerSurround: 14, .verticalHeightLeft: 15, .verticalHeightRight: 16,
    .verticalHeightCenter: 17, .leftTopMiddle: 18, .rightTopMiddle: 19, .topCenterSurround: 20,
    .leftTopRear: 21, .rightTopRear: 22, .topBackLeft: 21, .topBackRight: 22, .centerTopRear: 23,
    .topBackCenter: 23, .lfe2: 24,
  ]

  private static func labels(_ speakers: [NativeSpeaker]) -> [AudioChannelLabel] { speakers.map(\.label) }

  /// The standard layouts a decoder's channels are tagged with when they match label for label.
  private static let standardTags: [(tag: AudioChannelLayoutTag, labels: [AudioChannelLabel])] = [
    (kAudioChannelLayoutTag_MPEG_5_1_A, labels([.left, .right, .center, .lfe, .leftSurround, .rightSurround])),
    (kAudioChannelLayoutTag_MPEG_7_1_C, labels([.left, .right, .center, .lfe, .leftSurround, .rightSurround,
                                                .rearSurroundLeft, .rearSurroundRight])),
    (kAudioChannelLayoutTag_Atmos_5_1_2, labels([.left, .right, .center, .lfe, .leftSurround, .rightSurround,
                                                 .leftTopMiddle, .rightTopMiddle])),
    (kAudioChannelLayoutTag_Atmos_5_1_4, labels([.left, .right, .center, .lfe, .leftSurround, .rightSurround,
                                                 .verticalHeightLeft, .verticalHeightRight, .leftTopRear,
                                                 .rightTopRear])),
    (kAudioChannelLayoutTag_Atmos_7_1_2, labels([.left, .right, .center, .lfe, .leftSurround, .rightSurround,
                                                 .rearSurroundLeft, .rearSurroundRight, .leftTopMiddle,
                                                 .rightTopMiddle])),
    (kAudioChannelLayoutTag_Atmos_7_1_4, labels([.left, .right, .center, .lfe, .leftSurround, .rightSurround,
                                                 .rearSurroundLeft, .rearSurroundRight, .verticalHeightLeft,
                                                 .verticalHeightRight, .leftTopRear, .rightTopRear])),
    (kAudioChannelLayoutTag_Atmos_9_1_6, labels([.left, .right, .center, .lfe, .leftSurround, .rightSurround,
                                                 .rearSurroundLeft, .rearSurroundRight, .leftWide, .rightWide,
                                                 .verticalHeightLeft, .verticalHeightRight, .leftTopMiddle,
                                                 .rightTopMiddle, .leftTopRear, .rightTopRear])),
  ]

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
    // Frame counts from times: clamped, so a damaged time or rate can't trap the conversion.
    func count(_ ns: Int64) -> Int { Int(max(-1e15, min(1e15, (Double(ns) * rate / 1e9).rounded()))) }
    if fromNs > ptsNs { first = count(fromNs - ptsNs) }
    var last = frames
    if endPaddingNs > 0 { last -= count(endPaddingNs) }
    if let stated {
      let decodedNs = Bytes.ns(Double(frames) / rate * 1e9)
      if decodedNs - stated.ns > stated.precisionNs { last = min(last, count(stated.ns)) }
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
    // Sign-extend by moving the field's top bit to bit 31 and shifting back arithmetically.
    let unused = UInt32(32 - n)
    return Int32(bitPattern: raw << unused) >> Int32(unused)
  }

  @inline(__always)
  mutating func bit() -> Bool { read(1) == 1 }

  mutating func skip(_ n: Int) { position += n }

  mutating func align() { position = (position + 7) & ~7 }

  mutating func seek(toBit bit: Int) { position = bit }
}
