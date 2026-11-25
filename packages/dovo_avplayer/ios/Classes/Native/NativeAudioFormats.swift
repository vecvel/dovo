// Routing for the audio formats added with the standalone readers (docs/v1.2/player/NATIVE_ENGINE.md,
// audio formats). NativeFormats.audio asks here for every codec id it does not know; each format's
// own file decides whether a track is its own and builds the decoder.
//
// Codec ids (Matroska's where it has one):
//   A_AMR/NB, A_AMR/WB                 AMR speech (3GP `samr` / `sawb`, raw .amr / .awb)
//   A_APE                              Monkey's Audio
//   A_WAVPACK4                         WavPack (correction blocks travel with their blocks)
//   A_TTA1                             TTA
//   A_MPC/SV7, A_MPC/SV8               Musepack
//   A_DSD/LSBF, A_DSD/MSBF, A_DST      DSD (DSF, DFF; DST-compressed DFF)
//   A_AC4                              AC-4 (MP4 `ac-4` with its dac4 box, TS, raw .ac4)
//   A_MPEGH/MHA1, A_MPEGH/MHM1         MPEG-H 3D Audio (MP4 `mha1` / `mhm1` with mhaC, TS MHAS)

import Foundation

enum NativeAudioFormats {
  /// The MP4 sample entries these formats arrive as, with the codec id they map to.
  static let mp4Entries: [String: String] = [
    "samr": "A_AMR/NB", "sawb": "A_AMR/WB", "ac-4": "A_AC4", "mha1": "A_MPEGH/MHA1", "mhm1": "A_MPEGH/MHM1",
    "mha2": "A_MPEGH/MHA1", "mhm2": "A_MPEGH/MHM1",
  ]

  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? {
    var t = t
    if t.codecId.hasPrefix("A_QUICKTIME/"), let id = mp4Entries[String(t.codecId.dropFirst(12))] { t.codecId = id }
    return AmrRouting.audio(t) ?? ApeRouting.audio(t) ?? WavPackRouting.audio(t) ?? TtaRouting.audio(t)
      ?? MusepackRouting.audio(t) ?? DsdRouting.audio(t) ?? Ac4Routing.audio(t) ?? MpeghRouting.audio(t)
  }

  /// A decoder-backed Audio for [make] (nil when the decoder can't be built for this track).
  static func decoded(_ make: @escaping () -> NativePcmDecoder?) -> NativeFormats.Audio? {
    guard let probe = make() else { return nil }
    return NativeFormats.Audio(decoderFactory: make, passthrough: nil, sampleRate: probe.sampleRate, framesPerPacket: 0,
                               isAac: false, delayNs: 0)
  }
}
