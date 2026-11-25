// OWNER: NAT-03
//
// The native engine's subtitles (docs/v1.2/player/NATIVE_ENGINE.md, steps 2 and 2b): the file's
// SRT, SSA/ASS, PGS, DVD (VobSub), DVB (pictures) and teletext (text) tracks plus subtitle files next to a local file (`.srt`, `.ass`, `.ssa` whose
// name contains the video's, like libmpv's `sub-auto=fuzzy`). Frames of the selected embedded track
// arrive from the demux queue; sidecar files are read whole when the file opens. The main thread
// asks for the picture at a time and a size; it is drawn once and reused until the lines change.

import CoreGraphics
import Foundation

/// The subtitle picture for a moment, sized to the video picture.
struct NativeSubtitleImage {
  let image: CGImage?
  /// Whether it changes from frame to frame (moves, fades, karaoke).
  let animated: Bool
}

final class NativeSubtitles {
  struct Track {
    let id: String
    let title: String?
    let language: String?
    let isDefault: Bool
    let isForced: Bool
    let kind: NativeFormats.SubtitleKind
    /// The Matroska track number, or nil for a sidecar file.
    let embedded: Int?
  }

  private(set) var tracks: [Track] = []
  private let lock = NSLock()
  private let attachments: [MediaAttachment]
  private var scripts: [String: AssScript] = [:]
  private var sidecarEvents: [String: [AssEvent]] = [:]
  /// Whether each sidecar SSA/ASS file needs burn-in on a TV (NativeAssClassifier), by track id.
  private var sidecarNeedsBurn: [String: Bool] = [:]
  /// Every event of the embedded text tracks, once read (NativeSubtitleIndex; under the lock).
  private var index: NativeSubtitleIndex?
  /// The selected track's events came whole from the index: a seek keeps them, and frames read
  /// during playback add nothing.
  private var selectedIndexed = false

  // The selected track (guarded by the lock: the demux queue reads it).
  private var selected: Track?
  private var events: [AssEvent] = []
  /// The selected picture track's display sets (PGS, VobSub, DVB).
  private var picture: NativePictureSubtitleTrack?
  /// Picture tracks' private data (VobSub palette and size, DVB page ids), by track id.
  private var pictureConfigs: [String: Data?] = [:]
  private var renderer: NativeAssRenderer?
  private var order = 0

  // Main-thread cache.
  private var cacheKey = ""
  private var cached: NativeSubtitleImage?

  init(embedded: [MediaTrack], attachments: [MediaAttachment], mediaURL: URL) {
    self.attachments = attachments
    for t in embedded {
      guard let kind = NativeFormats.subtitleKind(t) else { continue }
      let id = "s\(t.number)"
      tracks.append(Track(id: id, title: t.name, language: t.language, isDefault: t.isDefault, isForced: t.isForced,
                          kind: kind, embedded: t.number))
      switch kind {
      case .ass: scripts[id] = AssScript(header: t.codecPrivate.map { String(decoding: $0, as: UTF8.self) } ?? "")
      case .srt, .teletext: scripts[id] = AssScript.srt()
      case .pgs, .vobsub, .dvb: pictureConfigs[id] = .some(t.codecPrivate)
      }
    }
    for (i, url) in Self.sidecars(of: mediaURL).enumerated() {
      guard let text = Self.text(url) else { continue }
      let id = "x\(i)"
      let ext = url.pathExtension.lowercased()
      if ext == "srt" {
        scripts[id] = AssScript.srt()
        sidecarEvents[id] = Self.srtEvents(text)
      } else {
        let (script, events) = AssEvents.fromFile(text)
        scripts[id] = script
        sidecarEvents[id] = events
        sidecarNeedsBurn[id] = NativeAssClassifier.needsBurnIn(file: text)
      }
      tracks.append(Track(id: id, title: Self.sidecarTitle(url, media: mediaURL), language: nil, isDefault: false,
                          isForced: false, kind: ext == "srt" ? .srt : .ass, embedded: nil))
    }
  }

  /// Loads a subtitle file the user picked (SRT, or ASS / SSA / VTT through the ASS reader) as a new
  /// track; its id, or nil when it can't be read.
  func addFile(_ url: URL) -> String? {
    guard let text = Self.text(url) else { return nil }
    lock.lock()
    defer { lock.unlock() }
    let id = "f\(tracks.count)"
    let ext = url.pathExtension.lowercased()
    if ext == "srt" {
      let events = Self.srtEvents(text)
      guard !events.isEmpty else { return nil }
      scripts[id] = AssScript.srt()
      sidecarEvents[id] = events
    } else {
      let (script, events) = AssEvents.fromFile(text)
      guard !events.isEmpty else { return nil }
      scripts[id] = script
      sidecarEvents[id] = events
    }
    tracks.append(Track(id: id, title: url.deletingPathExtension().lastPathComponent, language: nil, isDefault: false,
                        isForced: false, kind: ext == "srt" ? .srt : .ass, embedded: nil))
    return id
  }

  /// The user's subtitle style over plain-text tracks (SRT, teletext, subtitle files), and over
  /// ASS ones when it overrides their own styling. Sizes follow the player's scale: 55 is the
  /// default size, borders and shadows in the same units, the position 0–100 from the top.
  func applyStyle(_ style: NativeSubtitleStyle) {
    lock.lock()
    defer { lock.unlock() }
    for track in tracks {
      guard let script = scripts[track.id], track.kind == .srt || track.kind == .teletext || style.overrideAss else {
        continue
      }
      let unit = script.playResY / 288 * CGFloat(style.scale)
      script.restyle { s in
        if !style.fontFamily.isEmpty, style.fontFamily != "Figtree" { s.font = style.fontFamily }
        s.size = 16 * CGFloat(style.fontSize / 55) * unit
        s.primary = Self.color(style.fontColor)
        s.outline = Self.color(style.borderColor)
        s.outlineWidth = 1.2 * CGFloat(style.borderSize / 3) * unit
        s.shadow = 0.8 * CGFloat(style.shadowOffset / 1.5) * unit
        let box = Self.color(style.backgroundColor)
        s.boxBorder = box.a > 0
        if box.a > 0 { s.back = box }
        // 100 is the bottom margin the plain style uses; lower values move the line up.
        s.marginV = (14 + CGFloat(100 - min(max(style.verticalPosition, 0), 100)) / 100 * 260) * script.playResY / 288
      }
    }
    cacheKey = ""
  }

  /// Moves every style to the top of the picture (bottom-left/centre/right become top), for the
  /// secondary subtitle, so it never covers the primary one at the bottom.
  func placeAtTop() {
    lock.lock()
    defer { lock.unlock() }
    for script in scripts.values {
      script.restyle { s in if (1...3).contains(s.alignment) { s.alignment += 6 } }
    }
    cacheKey = ""
  }

  private static func color(_ argb: Int64) -> AssColor {
    AssColor(r: CGFloat((argb >> 16) & 0xFF) / 255, g: CGFloat((argb >> 8) & 0xFF) / 255,
             b: CGFloat(argb & 0xFF) / 255, a: CGFloat((argb >> 24) & 0xFF) / 255)
  }

  /// libmpv's default choice: a sidecar file first, then a forced track, then one flagged default.
  var defaultTrackId: String? {
    (tracks.first { $0.embedded == nil } ?? tracks.first { $0.isForced } ?? tracks.first { $0.isDefault })?.id
  }

  var selectedId: String? {
    lock.lock()
    defer { lock.unlock() }
    return selected?.id
  }

  /// The embedded track whose frames the demux queue should hand over.
  var selectedEmbeddedTrack: Int? {
    lock.lock()
    defer { lock.unlock() }
    return selected?.embedded
  }

  func select(_ id: String?) {
    let track = id.flatMap { id in tracks.first { $0.id == id } }
    let renderer = track.flatMap { t in scripts[t.id].map { NativeAssRenderer(script: $0, attachments: attachments) } }
    lock.lock()
    selected = track
    events = track.flatMap { sidecarEvents[$0.id] } ?? []
    selectedIndexed = false
    picture = track.flatMap { t in pictureConfigs[t.id].flatMap { NativePictureSubtitleTrack(kind: t.kind, codecPrivate: $0) } }
    self.renderer = renderer
    loadIndexedEvents()
    lock.unlock()
    cacheKey = ""
    cached = nil
  }

  /// Forgets the embedded track's frames read so far (a seek reads them again). Text events stay:
  /// those from the index cover the whole file, and those met while playing still apply when the
  /// user seeks back over them (ingest skips duplicates); a long sign met before a seek isn't lost.
  func clearEmbedded() {
    lock.lock()
    if let track = selected, track.embedded != nil {
      if !selectedIndexed, track.kind != .ass, track.kind != .srt { events.removeAll() }
      picture?.reset()
    }
    lock.unlock()
  }

  /// The selected embedded text track (SRT, SSA/ASS) when the index doesn't hold it whole: a seek
  /// on a link then looks back for events that started before the target.
  var textTrackNeedingLookback: Int? {
    lock.lock()
    defer { lock.unlock() }
    guard let track = selected, let number = track.embedded, track.kind == .ass || track.kind == .srt,
          !selectedIndexed else { return nil }
    return number
  }

  /// Uses [index] for the embedded text tracks: once it is complete, the selected track (and any
  /// selected later) shows every event active at a moment, however long ago it started.
  func adopt(_ index: NativeSubtitleIndex) {
    lock.lock()
    self.index = index
    lock.unlock()
    index.whenSettled { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.loadIndexedEvents()
      self.lock.unlock()
    }
  }

  /// Replaces the selected embedded text track's events with all of its indexed ones (lock held).
  private func loadIndexedEvents() {
    guard !selectedIndexed, let track = selected, let number = track.embedded, track.kind == .ass || track.kind == .srt,
          let all = index?.packets(track: number) else { return }
    var made: [AssEvent] = []
    made.reserveCapacity(all.count)
    var seen = Set<String>()
    for p in all {
      guard let event = event(p, kind: track.kind), seen.insert("\(event.startNs)|\(event.text)").inserted else { continue }
      made.append(event)
    }
    events = made
    selectedIndexed = true
  }

  /// An SRT or SSA/ASS frame as an event (lock held).
  private func event(_ p: MediaPacket, kind: NativeFormats.SubtitleKind) -> AssEvent? {
    let end = p.ptsNs + (p.durationNs ?? 4_000_000_000)
    if kind == .ass { return AssEvents.fromBlock(p.data, startNs: p.ptsNs, endNs: end) }
    order += 1
    return AssEvents.fromSrt(String(decoding: p.data, as: UTF8.self), startNs: p.ptsNs, endNs: end, order: order)
  }

  /// One frame of the selected embedded track (demux queue).
  func ingest(_ p: MediaPacket) {
    lock.lock()
    defer { lock.unlock() }
    guard let track = selected, track.embedded == p.track else { return }
    switch track.kind {
    case .pgs, .vobsub, .dvb:
      picture?.ingest(p)
    case .ass, .srt:
      // The index already holds every event of the track.
      guard !selectedIndexed else { return }
      guard let event = event(p, kind: track.kind),
            !events.contains(where: { $0.startNs == event.startNs && $0.text == event.text }) else { return }
      events.append(event)
      if events.count > 3000 { events.removeFirst(events.count - 3000) }
    case .teletext:
      // A page shows until the next one of its track (an empty page clears the screen).
      for (i, e) in events.enumerated() where e.startNs < p.ptsNs && e.endNs > p.ptsNs {
        events[i] = AssEvent(startNs: e.startNs, endNs: p.ptsNs, layer: e.layer, order: e.order, style: e.style,
                             marginL: e.marginL, marginR: e.marginR, marginV: e.marginV, text: e.text)
      }
      let text = String(decoding: p.data, as: UTF8.self)
      guard !text.isEmpty, !events.contains(where: { $0.startNs == p.ptsNs }) else { return }
      order += 1
      events.append(AssEvents.fromSrt(text, startNs: p.ptsNs, endNs: p.ptsNs + (p.durationNs ?? 12_000_000_000), order: order))
      if events.count > 3000 { events.removeFirst(events.count - 3000) }
    }
  }

  /// The subtitle picture at [ns] for a video picture of [size] pixels (main thread).
  func image(atNs ns: Int64, size: CGSize) -> NativeSubtitleImage? {
    guard size.width >= 1, size.height >= 1 else { return nil }
    lock.lock()
    let hasTrack = selected != nil
    let renderer = self.renderer
    let active = events.filter { $0.startNs <= ns && ns < $0.endNs }
    let set = picture?.shown(atNs: ns)
    let isPicture = picture != nil
    lock.unlock()
    guard hasTrack else { return nil }
    let sizeKey = "\(Int(size.width))x\(Int(size.height))"
    if isPicture {
      // A display set shows until the next one (an empty one clears the screen); 10 s at most, or
      // the DVB page time-out (NativePictureSubtitleTrack).
      guard let set else { return remember("", nil) }
      let key = "p\(set.startNs)|\(sizeKey)"
      if key == cacheKey { return cached }
      return remember(key, NativeSubtitleImage(image: set.set.render(size: size), animated: false))
    }
    guard !active.isEmpty, let renderer else { return remember("", nil) }
    let animated = NativeAssRenderer.animated(active)
    var key = active.map { "\($0.startNs):\($0.order)" }.joined(separator: ",") + "|" + sizeKey
    if animated { key += "|\(ns / 33_000_000)" }
    if key == cacheKey { return cached }
    return remember(key, NativeSubtitleImage(image: renderer.render(active, atNs: ns, size: size), animated: animated))
  }

  private func remember(_ key: String, _ image: NativeSubtitleImage?) -> NativeSubtitleImage? {
    cacheKey = key
    cached = image
    return image
  }

  // MARK: - AirPlay

  /// The sidecar files as WebVTT-ready cues for an AirPlay cast (the packager reads embedded
  /// tracks from the file itself). Read-only after init, so no lock.
  var castSidecars: [NativeHlsTextTrack] {
    tracks.compactMap { t in
      guard t.embedded == nil, let events = sidecarEvents[t.id] else { return nil }
      let cues = events.sorted { $0.startNs < $1.startNs }.map { NativeHlsCue(startNs: $0.startNs, endNs: $0.endNs, text: $0.text) }
      return NativeHlsTextTrack(id: t.id, title: t.title, language: t.language, isForced: false, embedded: nil,
                                ass: true, cues: cues)
    }
  }

  /// What an AirPlay cast can burn in: every track this player shows (the packager reads embedded
  /// tracks from the file; sidecar files are held here). Read-only after init, so no lock.
  var castBurnTracks: [NativeHlsBurnTrack] {
    tracks.map {
      NativeHlsBurnTrack(id: $0.id, embedded: $0.embedded, kind: $0.kind, title: $0.title, language: $0.language,
                         sidecarNeedsBurn: sidecarNeedsBurn[$0.id])
    }
  }

  /// Makes the canvases an AirPlay burn-in draws with: each one its own NativeSubtitles over the
  /// same file, so the TV's subtitle comes from the very decoders and renderer the phone uses.
  static func castCanvases(mediaURL: URL, index: NativeSubtitleIndex?) -> NativeHlsCanvasMaker {
    { track, embedded, attachments in
      let subtitles = NativeSubtitles(embedded: embedded, attachments: attachments, mediaURL: mediaURL)
      if let index { subtitles.adopt(index) }
      return NativeSubtitleCanvas(subtitles: subtitles, id: track.id)
    }
  }

  // MARK: - Sidecar files

  static let sidecarExtensions: Set<String> = ["srt", "ass", "ssa"]

  /// Subtitle files next to a local [media] file whose names contain its name (libmpv's fuzzy rule).
  static func sidecars(of media: URL) -> [URL] {
    guard media.isFileURL else { return [] }
    let dir = media.deletingLastPathComponent()
    let stem = media.deletingPathExtension().lastPathComponent.lowercased()
    guard !stem.isEmpty, let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
    return names.filter { name in
      let url = URL(fileURLWithPath: name)
      return sidecarExtensions.contains(url.pathExtension.lowercased())
        && url.deletingPathExtension().lastPathComponent.lowercased().contains(stem)
    }.sorted().map { dir.appendingPathComponent($0) }
  }

  private static func sidecarTitle(_ url: URL, media: URL) -> String? {
    // "movie.en.srt" → "en"; otherwise the file's extension in capitals.
    let stem = media.deletingPathExtension().lastPathComponent
    let rest = url.deletingPathExtension().lastPathComponent.dropFirst(stem.count).trimmingCharacters(in: CharacterSet(charactersIn: ". _-"))
    return rest.isEmpty ? url.pathExtension.uppercased() : rest
  }

  private static func text(_ url: URL) -> String? {
    guard let data = try? Data(contentsOf: url), data.count < 20 * 1024 * 1024 else { return nil }
    var bytes = data
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
    return String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .utf16)
      ?? String(data: bytes, encoding: .windowsCP1252)
  }

  /// The cues of an SRT file.
  static func srtEvents(_ text: String) -> [AssEvent] {
    var out: [AssEvent] = []
    let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
    for block in blocks {
      let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
      guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
      let parts = lines[timing].components(separatedBy: "-->")
      guard parts.count == 2, let start = srtTime(parts[0]), let end = srtTime(parts[1]) else { continue }
      let body = lines[(timing + 1)...].joined(separator: "\n")
      guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
      out.append(AssEvents.fromSrt(body, startNs: start, endNs: end, order: out.count))
    }
    return out
  }

  /// `HH:MM:SS,mmm` (or `.mmm`) in ns.
  private static func srtTime(_ raw: String) -> Int64? {
    let s = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
    let parts = s.replacingOccurrences(of: ",", with: ".").split(separator: ":")
    guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
    return Int64(((h * 60 + m) * 60 + sec) * 1_000_000_000)
  }
}

/// One subtitle track drawn for the AirPlay burn-in (NativeHlsBurner) by a NativeSubtitles of its
/// own: the same picture decoders, the same CoreText renderer and fonts, the same timing.
final class NativeSubtitleCanvas: NativeHlsSubtitleCanvas {
  private let subtitles: NativeSubtitles

  init?(subtitles: NativeSubtitles, id: String) {
    guard subtitles.tracks.contains(where: { $0.id == id }) else { return nil }
    self.subtitles = subtitles
    subtitles.select(id)
  }

  /// A new pass: the embedded track's frames read so far go (a sidecar file's cues stay).
  func reset() { subtitles.clearEmbedded() }

  func ingest(_ p: MediaPacket) { subtitles.ingest(p) }

  func image(atNs ns: Int64, size: CGSize) -> CGImage? { subtitles.image(atNs: ns, size: size)?.image }
}
