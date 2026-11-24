// OWNER: NAT-05
//
// What the HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md step 4) needs from a
// container reader: its tracks, length, keyframe index and packets in storage order. Kept this
// small on purpose, so any reader of the native engine (Matroska today, more containers later)
// can feed AirPlay by conforming to it.

import Foundation

protocol NativeHlsReader: AnyObject {
  var durationNs: Int64 { get }
  var tracks: [MkvTrack] { get }
  /// Indexed keyframe times of [track] in ns, ascending; empty when the container indexes none
  /// (the packager then scans the file).
  func keyframeTimesNs(track: Int) -> [Int64]
  /// Moves to the indexed keyframe at or before [ns] (the start when there is none).
  func seek(toNs ns: Int64, videoTrack: Int?)
  /// The next packet in storage order, or nil at the end.
  func nextPacket() -> MkvPacket?
}

extension MkvDemuxer: NativeHlsReader {
  func keyframeTimesNs(track: Int) -> [Int64] { cueTimesNs(track: track) }
}

/// Everything the packager needs to stream one file: what plays, and how to open more readers
/// (each production pass and the index scan own one).
struct NativeHlsSource {
  let plan: NativeMkvProbe.Plan
  /// Text subtitle tracks the receiver can show (SRT, SSA/ASS as plain text).
  let subtitles: [MkvTrack]
  /// The file's size in bytes when known (for the playlist's bandwidth estimate).
  let byteCount: Int64?
  let open: () -> NativeHlsReader?

  /// A Matroska file or link that the native engine plays; nil otherwise.
  static func matroska(_ url: URL) -> NativeHlsSource? {
    guard let demuxer = MkvDemuxer(url: url), let plan = NativeMkvProbe.plan(demuxer) else { return nil }
    let subtitles = demuxer.tracks.filter { t in
      guard let kind = NativeFormats.subtitleKind(t) else { return false }
      return kind == .srt || kind == .ass
    }
    var size: Int64?
    if url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
       let bytes = attributes[.size] as? NSNumber {
      size = bytes.int64Value
    }
    return NativeHlsSource(plan: plan, subtitles: subtitles, byteCount: size) { MkvDemuxer(url: url) }
  }
}
