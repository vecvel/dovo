// Placeholder until the Musepack reader and decoder land.

import Foundation

final class MusepackFileDemuxer: RawAudioDemuxer {
  static func matches(_ head: [UInt8]) -> Bool { false }
  init?(input: RawAudioInput) { return nil }
  var track: MediaTrack { MediaTrack() }
  var durationNs: Int64 { 0 }
  func seek(toNs ns: Int64) {}
  func nextPacket() -> MediaPacket? { nil }
}

enum MusepackRouting {
  /// The decoder for a Musepack track, or nil when [t] is not one.
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? { nil }
}
