// Placeholder until the Ac4 reader and decoder land.

import Foundation

final class Ac4FileDemuxer: RawAudioDemuxer {
  static func matches(_ head: [UInt8], ext: String) -> Bool { false }
  init?(input: RawAudioInput) { return nil }
  var track: MediaTrack { MediaTrack() }
  var durationNs: Int64 { 0 }
  func seek(toNs ns: Int64) {}
  func nextPacket() -> MediaPacket? { nil }
}

enum Ac4Routing {
  /// The decoder for a Ac4 track, or nil when [t] is not one.
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? { nil }
}
