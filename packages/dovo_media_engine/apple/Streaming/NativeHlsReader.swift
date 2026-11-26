// OWNER: NAT-05
//
// What the HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md step 4) streams: any
// file the native engine plays, read through the same MediaReader the player uses (Matroska,
// MPEG-TS, MPEG-PS, AVI, FLV, Ogg, ASF, MP4), so every container that plays on the phone casts too.
// A reader with a keyframe index (Matroska Cues, an MP4 sample table) gives VOD playlists from the
// start; any other is scanned in the background (EVENT playlists meanwhile).

import Foundation

/// A reader that knows its keyframes without reading the file.
protocol MediaKeyframeIndex: AnyObject {
  /// Indexed keyframe presentation times of [track] in ns, ascending; empty when it has none.
  func keyframeTimesNs(track: Int) -> [Int64]
}

extension MkvDemuxer: MediaKeyframeIndex {
  func keyframeTimesNs(track: Int) -> [Int64] { cueTimesNs(track: track) }
}

/// One cue of a subtitle file next to the video, its text in SSA/ASS form (SRT files are read into
/// that form too).
struct NativeHlsCue {
  let startNs: Int64
  let endNs: Int64
  let text: String
}

/// A text subtitle the TV can show itself, as a WebVTT rendition: an embedded SRT, SSA/ASS or
/// teletext track (read from the file by each pass) or a sidecar file (all its cues in memory).
public struct NativeHlsTextTrack {
  /// The native engine's id ("s<track number>" embedded, "x<index>" sidecar), also the rendition's
  /// playlist name, so the cast and the phone speak of the same track.
  let id: String
  let title: String?
  let language: String?
  let isForced: Bool
  /// The track number of an embedded track.
  let embedded: Int?
  /// Whether the text is SSA/ASS (else SRT or teletext).
  let ass: Bool
  /// A sidecar's cues, by start time.
  let cues: [NativeHlsCue]
  /// Teletext: a page shows until the next one of its track (an empty page clears the screen).
  var untilNext = false
}

/// Everything the packager needs to stream one file: what plays, and how to open more readers
/// (each production pass and the index scan own one).
public struct NativeHlsSource {
  /// The file or link.
  let url: URL
  let plan: NativeProbe.Plan
  /// Text subtitles the receiver can show itself (embedded SRT, SSA/ASS and teletext, then
  /// sidecar files).
  let texts: [NativeHlsTextTrack]
  /// Every subtitle that can be burnt into the picture while selected (all of them, sidecars too).
  let burns: [NativeHlsBurnTrack]
  /// The file's size in bytes when known (for the playlist's bandwidth estimate).
  let byteCount: Int64?
  let open: () -> MediaReader?
  /// The canvas a burn track is drawn on (nil: that track can't burn in).
  let canvas: (NativeHlsBurnTrack) -> NativeHlsSubtitleCanvas?
  /// Every event of the embedded SRT and SSA/ASS tracks (NativeSubtitleIndex), when it can be built.
  let subtitleIndex: NativeSubtitleIndex?
  /// The SSA/ASS script header of each embedded ASS track, by track number.
  let assHeaders: [Int: String]

  /// A file or link the native engine plays, in any container it reads, with [sidecars] (subtitle
  /// files next to it, as the player found them, as WebVTT cues and as burn tracks) and [canvases]
  /// (the phone's subtitle renderer; without it only picture subtitles burn in). Nil when the
  /// engine doesn't play it.
  public static func open(_ url: URL, sidecars: [NativeHlsTextTrack] = [], sidecarBurns: [NativeHlsBurnTrack] = [],
                   canvases: NativeHlsCanvasMaker? = nil, subtitleIndex: NativeSubtitleIndex? = nil) -> NativeHlsSource? {
    guard let reader = MediaReaders.open(url), let plan = NativeProbe.plan(reader) else { return nil }
    var texts: [NativeHlsTextTrack] = []
    var burns: [NativeHlsBurnTrack] = []
    var assHeaders: [Int: String] = [:]
    for t in reader.tracks {
      guard let kind = NativeFormats.subtitleKind(t) else { continue }
      if kind == .ass { assHeaders[t.number] = t.codecPrivate.map { String(decoding: $0, as: UTF8.self) } ?? "" }
      switch kind {
      case .srt, .ass, .teletext:
        texts.append(NativeHlsTextTrack(id: "s\(t.number)", title: t.name, language: t.language, isForced: t.isForced,
                                        embedded: t.number, ass: kind == .ass, cues: [], untilNext: kind == .teletext))
      case .pgs, .vobsub, .dvb:
        break
      }
      burns.append(NativeHlsBurnTrack(id: "s\(t.number)", embedded: t.number, kind: kind, title: t.name, language: t.language))
    }
    burns += sidecarBurns.filter { $0.embedded == nil }
    var size: Int64?
    if url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
       let bytes = attributes[.size] as? NSNumber {
      size = bytes.int64Value
    }
    let tracks = reader.tracks, attachments = reader.attachments
    let maker = canvases ?? NativePictureSubtitleCanvas.maker
    // The player's index when it has one; else one of our own (the Mac harness).
    let index = subtitleIndex ?? NativeSubtitleIndex.start(url: url, tracks: tracks)
    return NativeHlsSource(url: url, plan: plan, texts: texts + sidecars.filter { $0.embedded == nil }, burns: burns,
                           byteCount: size, open: { MediaReaders.open(url) },
                           canvas: { maker($0, tracks, attachments) }, subtitleIndex: index, assHeaders: assHeaders)
  }
}
