// OWNER: NAT-09
//
// The WAVEFORMATEX a WMA stream is described by (docs/v1.2/player/NATIVE_ENGINE.md, step 5d):
// Matroska's "A_MS/ACM" CodecPrivate and an ASF stream properties object both carry it. The
// format tag picks the codec; the codec-specific bytes after it hold the encoder's flags.

import Foundation

struct WmaFormat {
  enum Codec {
    /// WMA 7 (0x0160) and WMA 8 (0x0161).
    case v1, v2
    /// WMA 9 Professional (0x0162).
    case pro
    /// WMA 9 Lossless (0x0163).
    case lossless
    /// WMA 9 Voice (0x000A).
    case voice
  }

  let codec: Codec
  let channels: Int
  let sampleRate: Int
  /// Bits per second (the average byte rate × 8).
  let bitRate: Int
  /// Bytes per WMA packet: each packet is decoded on its own.
  let blockAlign: Int
  let bitsPerSample: Int
  /// The codec-specific bytes.
  let extra: [UInt8]

  static func codec(tag: UInt16) -> Codec? {
    switch tag {
    case 0x0160: return .v1
    case 0x0161: return .v2
    case 0x0162: return .pro
    case 0x0163: return .lossless
    case 0x000A: return .voice
    default: return nil
    }
  }

  /// A WAVEFORMATEX (little-endian: tag, channels, rate, byte rate, block align, bits, extra size,
  /// extra bytes).
  init?(waveFormat data: Data) {
    let b = [UInt8](data)
    guard b.count >= 16 else { return nil }
    func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
    func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
    guard let codec = Self.codec(tag: UInt16(u16(0))) else { return nil }
    self.codec = codec
    channels = u16(2)
    sampleRate = u32(4)
    bitRate = u32(8) * 8
    blockAlign = u16(12)
    bitsPerSample = u16(14)
    if b.count >= 18 {
      let size = min(u16(16), b.count - 18)
      extra = Array(b[18..<(18 + size)])
    } else {
      extra = []
    }
    guard channels > 0, sampleRate > 0, blockAlign > 0 else { return nil }
  }

  /// A little-endian 16-bit field of the codec-specific bytes.
  func extra16(_ offset: Int) -> Int? {
    offset + 2 <= extra.count ? Int(extra[offset]) | Int(extra[offset + 1]) << 8 : nil
  }

  func extra32(_ offset: Int) -> UInt32? {
    guard let lo = extra16(offset), let hi = extra16(offset + 2) else { return nil }
    return UInt32(lo) | UInt32(hi) << 16
  }

  /// log2 of the samples per frame (shared by every WMA generation; [flags] are WMA 9's decode
  /// flags, which can double or shrink the frame).
  static func frameLengthBits(sampleRate: Int, version: Int, flags: Int = 0) -> Int {
    var bits: Int
    if sampleRate <= 16000 {
      bits = 9
    } else if sampleRate <= 22050 || (sampleRate <= 32000 && version == 1) {
      bits = 10
    } else if sampleRate <= 48000 || version < 3 {
      bits = 11
    } else if sampleRate <= 96000 {
      bits = 12
    } else {
      bits = 13
    }
    if version == 3 {
      switch flags & 0x6 {
      case 0x2: bits += 1
      case 0x4: bits -= 1
      case 0x6: bits -= 2
      default: break
      }
    }
    return bits
  }

  /// Dovo's decoder for this stream; [dynamicRangeControl] compresses WMA Pro's dynamic range
  /// (off unless asked for).
  func makeDecoder(dynamicRangeControl: Bool = false) -> NativePcmDecoder? {
    switch codec {
    case .v1, .v2: return WmaDecoder(format: self)
    case .pro: return WmaProDecoder(format: self, dynamicRangeControl: dynamicRangeControl)
    case .lossless: return WmaLosslessDecoder(format: self)
    case .voice: return WmaVoiceDecoder(format: self)
    }
  }

  /// The speakers of a WMA 9 stream: its channel mask, else the usual layout for its count.
  static func speakers(mask: UInt32, channels: Int) -> [NativeSpeaker]? {
    NativeSpeakerLayouts.wave(mask: mask, channels: channels) ?? NativeSpeakerLayouts.waveDefault(channels)
  }
}
