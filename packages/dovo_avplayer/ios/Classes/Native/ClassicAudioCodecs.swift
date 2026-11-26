// OWNER: NAT-09
//
// The audio of the game formats (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"):
// Smacker's packed DPCM and Bink audio, from the Smacker and Bink readers. NativeFormats.audio
// asks here for codec ids it doesn't know.

import Foundation

enum ClassicAudioCodecs {
  static let smackerAudioId = "A_SMACKER"
  /// Codec data: one byte, 0 for the transform of real-valued samples, 1 for the DCT variant.
  static let binkAudioId = "A_BINK"

  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? {
    let rate = t.sampleRate, channels = t.channels, bits = t.bitDepth ?? 16
    switch t.codecId {
    case smackerAudioId:
      guard SmackerAudioDecoder(sampleRate: rate, channels: channels, bits: bits) != nil else { return nil }
      return NativeFormats.Audio(decoderFactory: { SmackerAudioDecoder(sampleRate: rate, channels: channels, bits: bits) },
                                 passthrough: nil, sampleRate: rate, framesPerPacket: 0, isAac: false, delayNs: 0)
    case binkAudioId:
      let dct = t.codecPrivate?.first == 1
      let version = t.codecPrivate.map { $0.count > 1 ? Int($0[$0.startIndex + 1]) : 0 } ?? 0
      guard BinkAudioDecoder(sampleRate: rate, channels: channels, dct: dct, version: version) != nil else { return nil }
      return NativeFormats.Audio(decoderFactory: { BinkAudioDecoder(sampleRate: rate, channels: channels, dct: dct, version: version) },
                                 passthrough: nil, sampleRate: rate, framesPerPacket: 0, isAac: false, delayNs: 0)
    default:
      return nil
    }
  }
}
