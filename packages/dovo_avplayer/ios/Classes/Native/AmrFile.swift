// Placeholder until the Amr reader and decoder land.

import Foundation

final class AmrFileDemuxer: RawAudioDemuxer {
  static func matches(_ head: [UInt8]) -> Bool { false }
  init?(input: RawAudioInput) { return nil }
  var track: MediaTrack { MediaTrack() }
  var durationNs: Int64 { 0 }
  func seek(toNs ns: Int64) {}
  func nextPacket() -> MediaPacket? { nil }
}

enum AmrRouting {
  /// The decoder for a Amr track, or nil when [t] is not one.
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? { nil }
}
