// OWNER: NAT-04
//
// Dovo's own ATRAC3 as carried in RealMedia decoder (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia). Placeholder until
// the decoder lands: it declines every stream, so the file stays with libmpv.

import CoreMedia
import Foundation

final class Atrac3Decoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription

  init?(header: RealAudioHeader) { return nil }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? { nil }

  func reset() {}
}
