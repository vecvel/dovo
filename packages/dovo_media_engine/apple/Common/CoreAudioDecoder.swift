import CoreMedia
import DovoCore
import Foundation

/// Rust software audio decoder wrapped behind `NativePcmDecoder`.
final class CoreAudioDecoder: NativePcmDecoder {
  private let handle: OpaquePointer
  private(set) var sampleRate: Double
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription
  private var lastSpeakers: [UInt32] = []
  let framesPerPacket: Int
  let preRollNs: Int64

  convenience init?(track t: MediaTrack) {
    self.init(
      codecId: t.codecId,
      codecPrivate: t.codecPrivate,
      sampleRate: t.sampleRate,
      channels: t.channels,
      bitDepth: t.bitDepth,
      codecDelayNs: t.codecDelayNs
    )
  }

  init?(codecId: String, codecPrivate: Data?, sampleRate: Double, channels: Int, bitDepth: Int?, codecDelayNs: Int64) {
    let cid = Data(codecId.utf8)
    let made: OpaquePointer? = cid.withUnsafeBytes { (cidBuf: UnsafeRawBufferPointer) in
      let cidPtr = cidBuf.bindMemory(to: UInt8.self).baseAddress
      let openWithPriv: (UnsafePointer<UInt8>?, Int) -> OpaquePointer? = { privPtr, privLen in
        dovo_audio_decoder_open(
          cidPtr, cid.count,
          privPtr, privLen,
          sampleRate, Int64(channels),
          bitDepth.map(Int64.init) ?? Int64.min,
          codecDelayNs
        )
      }
      if let codecPrivate, !codecPrivate.isEmpty {
        return codecPrivate.withUnsafeBytes { (pBuf: UnsafeRawBufferPointer) in
          openWithPriv(pBuf.bindMemory(to: UInt8.self).baseAddress, codecPrivate.count)
        }
      }
      return openWithPriv(nil, 0)
    }
    guard let handle = made else { return nil }
    let rate = dovo_audio_decoder_sample_rate(handle)
    let sp = Self.readSpeakers(handle)
    guard rate > 0, !sp.isEmpty,
          let format = NativePcm.format(rate: rate, speakers: sp.compactMap(NativeSpeaker.init(rawValue:))),
          sp.count == sp.compactMap(NativeSpeaker.init(rawValue:)).count else {
      dovo_audio_decoder_free(handle)
      return nil
    }
    self.handle = handle
    self.sampleRate = rate
    self.channels = sp.count
    self.lastSpeakers = sp
    self.outputFormat = format
    self.framesPerPacket = Int(dovo_audio_decoder_frames_per_packet(handle))
    self.preRollNs = dovo_audio_decoder_pre_roll_ns(handle)
  }

  deinit {
    dovo_audio_decoder_free(handle)
  }

  private static func readSpeakers(_ handle: OpaquePointer) -> [UInt32] {
    let n = Int(dovo_audio_decoder_speakers(handle, nil, 0))
    guard n > 0 else { return [] }
    var sp = [UInt32](repeating: 0, count: n)
    _ = sp.withUnsafeMutableBufferPointer { buf in
      dovo_audio_decoder_speakers(handle, buf.baseAddress, Int32(n))
    }
    return sp
  }

  /// Follows a layout or rate change mid-stream (TrueHD and DTS change theirs): true when the
  /// output format describes a buffer of [bufferChannels], false when the decoder's new layout
  /// can't be described (the buffer is then dropped rather than played with the wrong channels).
  private func formatMatches(bufferChannels: Int) -> Bool {
    let rate = dovo_audio_decoder_sample_rate(handle)
    let sp = Self.readSpeakers(handle)
    if rate > 0, !sp.isEmpty, rate != sampleRate || sp != lastSpeakers {
      let mapped = sp.compactMap(NativeSpeaker.init(rawValue:))
      if mapped.count == sp.count, let format = NativePcm.format(rate: rate, speakers: mapped) {
        sampleRate = rate
        channels = sp.count
        lastSpeakers = sp
        outputFormat = format
      }
    }
    return bufferChannels == channels
  }

  func reset() {
    dovo_audio_decoder_reset(handle)
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    var frames = 0, ch = 0
    let ptr: UnsafePointer<Float>? = packet.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      dovo_audio_decoder_decode(handle, raw.bindMemory(to: UInt8.self).baseAddress, packet.count, &frames, &ch)
    }
    let outPts = dovo_audio_decoder_output_pts_ns(handle, ptsNs, frames)
    guard let ptr, frames > 0, formatMatches(bufferChannels: ch) else { return nil }
    return NativePcm.sample(UnsafeBufferPointer(start: ptr, count: frames * ch), frames: frames, format: outputFormat, ptsNs: outPts)
  }

  func drain(ptsNs: Int64) -> CMSampleBuffer? {
    var frames = 0, ch = 0
    guard let ptr = dovo_audio_decoder_drain(handle, &frames, &ch), frames > 0,
          formatMatches(bufferChannels: ch) else { return nil }
    return NativePcm.sample(UnsafeBufferPointer(start: ptr, count: frames * ch), frames: frames, format: outputFormat, ptsNs: ptsNs)
  }

  /// Bits per sample of the decoder's integer output (lossless codecs), nil when it has Float32
  /// output only.
  var integerBits: Int? {
    let bits = Int(dovo_audio_decoder_integer_bits(handle))
    return bits > 0 ? bits : nil
  }

  /// The integer PCM of one packet, bit-exact for lossless codecs: interleaved Int32 with each
  /// sample's top bit at bit 31, and its channel count ([outputFormat] follows its layout). Nil when the packet decodes to nothing or
  /// the decoder has no integer output ([integerBits]); decode a stream through this or
  /// [decode], not both.
  func decodeIntegers(_ packet: Data) -> (samples: [Int32], channels: Int)? {
    var frames = 0, ch = 0
    let ptr: UnsafePointer<Int32>? = packet.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      dovo_audio_decoder_decode_i32(handle, raw.bindMemory(to: UInt8.self).baseAddress, packet.count, &frames, &ch)
    }
    guard let ptr, frames > 0, ch > 0 else { return nil }
    _ = formatMatches(bufferChannels: ch)
    return (Array(UnsafeBufferPointer(start: ptr, count: frames * ch)), ch)
  }

  /// Dynamic range compression profiles of [setLoudness].
  enum DynamicRange: Int32 {
    case low = 0
    case medium = 1
    case high = 2
  }

  /// The programme loudness (LKFS) the stream's metadata states (DTS:X), once decoding has read
  /// it; nil when it states none.
  var statedLoudness: Double? {
    let lkfs = dovo_audio_decoder_stated_loudness(handle)
    return lkfs.isNaN ? nil : lkfs
  }

  /// Normalises the loudness to `targetLkfs` and compresses the dynamic range with `dynamicRange`,
  /// driven by the stream's loudness metadata for codecs that carry it; nil turns each off (the
  /// default: the stream as mastered).
  func setLoudness(targetLkfs: Double?, dynamicRange: DynamicRange?) {
    dovo_audio_decoder_set_loudness(handle, targetLkfs ?? .nan, dynamicRange?.rawValue ?? -1)
  }

  /// [drain] for [decodeIntegers].
  func drainIntegers() -> (samples: [Int32], channels: Int)? {
    var frames = 0, ch = 0
    guard let ptr = dovo_audio_decoder_drain_i32(handle, &frames, &ch), frames > 0, ch > 0 else { return nil }
    _ = formatMatches(bufferChannels: ch)
    return (Array(UnsafeBufferPointer(start: ptr, count: frames * ch)), ch)
  }
}
