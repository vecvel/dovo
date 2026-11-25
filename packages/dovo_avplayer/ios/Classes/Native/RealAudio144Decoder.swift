// OWNER: NAT-04
//
// Dovo's own RealAudio 1.0 (14.4) decoder (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia). Placeholder until
// the decoder lands: it declines every stream, so the file stays with libmpv.

import CoreMedia
import Foundation

final class RealAudio144Decoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription

  init?(header: RealAudioHeader) { return nil }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? { nil }

  func reset() {}
}
