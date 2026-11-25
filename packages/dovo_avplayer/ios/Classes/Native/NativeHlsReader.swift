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

/// One cue of a subtitle file next to the video, its text in SSA/ASS form (SRT files are read into
/// that form too).
struct NativeHlsCue {
  let startNs: Int64
  let endNs: Int64
  let text: String
}

/// A text subtitle the TV shows itself, as a WebVTT rendition: an embedded SRT or SSA/ASS track
/// (read from the file by each pass) or a sidecar file (all its cues in memory).
struct NativeHlsTextTrack {
  /// The native engine's id ("s<track number>" embedded, "x<index>" sidecar), also the rendition's
  /// playlist name, so the cast and the phone speak of the same track.
  let id: String
  let title: String?
  let language: String?
  let isForced: Bool
  /// The track number of an embedded track.
  let embedded: Int?
  /// Whether the text is SSA/ASS (else SRT).
  let ass: Bool
  /// A sidecar's cues, by start time.
  let cues: [NativeHlsCue]
}

/// A picture subtitle (PGS) the TV can't take as a rendition: it is burnt into a re-encoded video
/// variant while it is selected (NativeHlsBurner).
struct NativeHlsPictureTrack {
  /// "s<track number>", as the native engine calls it.
  let id: String
  let number: Int
  let title: String?
  let language: String?
}

/// Everything the packager needs to stream one file: what plays, and how to open more readers
/// (each production pass and the index scan own one).
struct NativeHlsSource {
  let plan: NativeMkvProbe.Plan
  /// Text subtitles the receiver shows itself (embedded SRT and SSA/ASS, then sidecar files).
  let texts: [NativeHlsTextTrack]
  /// Picture subtitles, burnt in while selected.
  let pictures: [NativeHlsPictureTrack]
  /// The file's size in bytes when known (for the playlist's bandwidth estimate).
  let byteCount: Int64?
  let open: () -> NativeHlsReader?

  /// A Matroska file or link that the native engine plays, with [sidecars] (subtitle files next to
  /// it, as the player found them); nil otherwise.
  static func matroska(_ url: URL, sidecars: [NativeHlsTextTrack] = []) -> NativeHlsSource? {
    guard let demuxer = MkvDemuxer(url: url), let plan = NativeMkvProbe.plan(demuxer) else { return nil }
    var texts: [NativeHlsTextTrack] = []
    var pictures: [NativeHlsPictureTrack] = []
    for t in demuxer.tracks {
      switch NativeFormats.subtitleKind(t) {
      case .srt?, .ass?:
        texts.append(NativeHlsTextTrack(id: "s\(t.number)", title: t.name, language: t.language, isForced: t.isForced,
                                        embedded: t.number, ass: NativeFormats.subtitleKind(t) == .ass, cues: []))
      case .pgs?:
        pictures.append(NativeHlsPictureTrack(id: "s\(t.number)", number: t.number, title: t.name, language: t.language))
      case .vobsub?, .dvb?, .teletext?, nil:
        // VobSub and DVB pictures aren't burnt in yet; teletext is MPEG-TS only.
        break
      }
    }
    var size: Int64?
    if url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
       let bytes = attributes[.size] as? NSNumber {
      size = bytes.int64Value
    }
    return NativeHlsSource(plan: plan, texts: texts + sidecars.filter { $0.embedded == nil }, pictures: pictures,
                           byteCount: size) { MkvDemuxer(url: url) }
  }
}
