// OWNER: NAT-06
//
// Dovo's own RealVideo 1.0 and 2.0 decoder (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia). Placeholder until
// the decoder lands: it declines every stream, so the file stays with libmpv.

import Foundation

final class RealVideo12Decoder: NativeVideoDecoder {
  let width = 0
  let height = 0

  init?(track: MediaTrack) { return nil }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] { [] }

  func flush() -> [NativePicture] { [] }

  func reset() {}
}
