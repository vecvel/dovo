// OWNER: NAT-07
//
// Which of Dovo's own decoders plays each RealMedia stream (docs/v1.2/player/NATIVE_ENGINE.md,
// RealMedia). Tracks use the Matroska codec ids, so a RealMedia stream inside Matroska takes the
// same path:
//
// - Video: RealVideo 1.0 and 2.0 (V_REAL/RV10, V_REAL/RV20), 3.0 and 4.0 (V_REAL/RV30, V_REAL/RV40).
// - Audio: Cook (A_REAL/COOK), ATRAC3 (A_REAL/ATRC), RealAudio 1.0 / 14.4 (A_REAL/14_4), 2.0 / 28.8
//   (A_REAL/28_8) and Sipro (A_REAL/SIPR). AAC and AC-3 in RealMedia leave the reader as A_AAC and
//   A_AC3 and play like any other. RealAudio Lossless (A_REAL/RALF) has no decoder yet.
//
// Each decoder reads its parameters from the RealAudio / RealVideo header the track carries
// (RealMediaHeaders).

import Foundation

enum RealMediaCodecs {
  /// The software video decoders, by codec id (merged into NativeVideoDecoders).
  static let video: [String: NativeVideoDecoders.Factory] = [
    "V_REAL/RV10": { RealVideo12Decoder(track: $0) },
    "V_REAL/RV20": { RealVideo12Decoder(track: $0) },
    "V_REAL/RV30": { RealVideo34Decoder(track: $0) },
    "V_REAL/RV40": { RealVideo34Decoder(track: $0) },
  ]

  /// How a RealAudio track plays: through one of Dovo's decoders, to PCM.
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? {
    guard let config = t.codecPrivate, let header = RealAudioHeader.parse(config) ?? RealAudioHeader.parse(config, standalone: true) else {
      return nil
    }
    let make: () -> NativePcmDecoder?
    switch t.codecId {
    case "A_REAL/COOK": make = { CookDecoder(header: header) }
    case "A_REAL/ATRC": make = { Atrac3Decoder(header: header) }
    case "A_REAL/14_4": make = { RealAudio144Decoder(header: header) }
    case "A_REAL/28_8": make = { RealAudio288Decoder(header: header) }
    case "A_REAL/SIPR": make = { SiproDecoder(header: header) }
    default: return nil
    }
    guard let probe = make() else { return nil }
    return NativeFormats.Audio(decoderFactory: make, passthrough: nil, sampleRate: probe.sampleRate,
                               framesPerPacket: header.samplesPerFrame, isAac: false, delayNs: 0)
  }
}
