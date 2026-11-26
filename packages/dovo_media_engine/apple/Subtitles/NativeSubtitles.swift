// OWNER: NAT-03
//
// The native engine's subtitles (docs/v1.2/player/NATIVE_ENGINE.md, steps 2 and 2b): the file's
// SRT, WebVTT, SSA/ASS, PGS, DVD (VobSub), DVB (pictures) and teletext (text) tracks, plus subtitle
// files next to a local file (SubtitleFiles.swift: SubRip, WebVTT, SSA/ASS, MicroDVD, SubViewer,
// SAMI, TTML, LRC, SBV, MPL2, TMPlayer and VobSub .idx/.sub pairs, found by name, language suffix
// or a Subs/ folder). Frames of the selected embedded track arrive from the demux queue; text
// sidecar files are read whole when the file opens, VobSub sidecar pictures are decoded as they
// come up. The main thread asks for the picture at a time and a size; it is drawn once and reused
// until the lines change.

import CoreGraphics
import Foundation

/// The subtitle picture for a moment, sized to the video picture.
struct NativeSubtitleImage {
  let image: CGImage?
  /// Whether it changes from frame to frame (moves, fades, karaoke).
  let animated: Bool
}

public final class NativeSubtitles {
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

  /// Where a sidecar track comes from: its file, which document of it (SAMI holds one per
  /// language) and the encoding it was forced to (nil: detected).
  private struct Sidecar {
    let url: URL
    let document: Int
    var encoding: String.Encoding?
  }

  /// A VobSub sidecar track: its subpictures' times and offsets in the `.sub` file.
  private struct SidecarPictures {
    let sub: Data
    let index: Int
    let units: [(ns: Int64, position: Int64)]
    var decoded = Set<Int>()
  }

  private(set) var tracks: [Track] = []
  private let lock = NSLock()
  private let attachments: [MediaAttachment]
  private var scripts: [String: AssScript] = [:]
  private var sidecarEvents: [String: [AssEvent]] = [:]
  /// Whether each sidecar SSA/ASS file needs burn-in on a TV (NativeAssClassifier), by track id.
  private var sidecarNeedsBurn: [String: Bool] = [:]
  private var sidecarSources: [String: Sidecar] = [:]
  /// Frame rate for frame-based files (MicroDVD) that don't state theirs.
  private var videoFps: Double?
  /// VobSub sidecars (guarded by the lock, like the selection).
  private var sidecarPictures: [String: SidecarPictures] = [:]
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
    videoFps = embedded.first { $0.kind == .video }?.defaultDurationNs.flatMap { $0 > 0 ? 1e9 / Double($0) : nil }
    var n = 0
    for sidecar in SubtitleSidecars.find(for: mediaURL) {
      if let pictures = sidecar.pictures {
        // VobSub: one track per sub-stream of the index.
        guard let data = try? Data(contentsOf: sidecar.url), data.count < 4 << 20,
              let index = VobSubIndex(idx: String(decoding: data, as: UTF8.self)),
              let sub = try? Data(contentsOf: pictures, options: .alwaysMapped) else { continue }
        for t in index.tracks {
          let id = "x\(n)"
          n += 1
          pictureConfigs[id] = .some(index.config)
          sidecarPictures[id] = SidecarPictures(sub: sub, index: t.index, units: t.entries.sorted { $0.ns < $1.ns })
          tracks.append(Track(id: id, title: sidecar.label ?? t.language?.uppercased() ?? "VobSub",
                              language: t.language ?? sidecar.language, isDefault: index.defaultIndex == t.index,
                              isForced: sidecar.forced, kind: .vobsub, embedded: nil))
        }
        continue
      }
      guard let data = try? Data(contentsOf: sidecar.url), data.count < 20 * 1024 * 1024 else { continue }
      let documents = SubtitleFiles.parse(data, extension: sidecar.url.pathExtension, fps: videoFps)
      for (k, document) in documents.enumerated() where !document.cues.isEmpty {
        let id = "x\(n)"
        n += 1
        sidecarSources[id] = Sidecar(url: sidecar.url, document: k, encoding: nil)
        load(document, id: id)
        let title = documents.count > 1 ? document.title ?? sidecar.label : sidecar.label ?? document.title
        tracks.append(Track(id: id, title: title ?? sidecar.url.pathExtension.uppercased(),
                            language: document.language ?? sidecar.language, isDefault: false, isForced: sidecar.forced,
                            kind: document.header == nil ? .srt : .ass, embedded: nil))
      }
    }
  }

  /// A sidecar document's script and lines under [id].
  private func load(_ document: SubtitleDocument, id: String) {
    scripts[id] = document.header.map { AssScript(header: $0) } ?? AssScript.srt()
    sidecarEvents[id] = Self.events(document)
    if let header = document.header {
      sidecarNeedsBurn[id] = NativeAssClassifier.needsBurnIn(file: header + "\n" + document.cues.map(\.text).joined(separator: "\n"))
    }
  }

  private static func events(_ document: SubtitleDocument) -> [AssEvent] {
    document.cues.enumerated().map { k, c in
      AssEvent(startNs: c.startNs, endNs: c.endNs, layer: c.layer, order: k, style: c.style,
               marginL: c.marginL.map { CGFloat($0) }, marginR: c.marginR.map { CGFloat($0) },
               marginV: c.marginV.map { CGFloat($0) }, text: c.text)
    }
  }

  /// The character sets a user can choose for a text sidecar.
  static var encodingChoices: [(name: String, encoding: String.Encoding)] { SubtitleTextEncoding.choices }

  /// Reads text sidecar track [id] again in [encoding] (the manual override when the guess was
  /// wrong; nil detects again). The other tracks of the same file follow. False when the file
  /// doesn't decode in it.
  @discardableResult
  func reloadSidecar(_ id: String, encoding: String.Encoding?) -> Bool {
    guard let source = sidecarSources[id], let data = try? Data(contentsOf: source.url) else { return false }
    let documents = SubtitleFiles.parse(data, extension: source.url.pathExtension, fps: videoFps, encoding: encoding)
    guard !documents.isEmpty else { return false }
    let current = selectedId
    lock.lock()
    for (other, s) in sidecarSources where s.url == source.url && s.document < documents.count {
      load(documents[s.document], id: other)
      sidecarSources[other]?.encoding = encoding
    }
    lock.unlock()
    if let current, sidecarSources[current]?.url == source.url { select(current) }
    return true
  }

  /// The encoding text sidecar track [id] was forced to; nil when it was detected.
  func sidecarEncoding(_ id: String) -> String.Encoding? { sidecarSources[id]?.encoding }

  /// Loads a subtitle file the user picked (SRT, or ASS / SSA / VTT through the ASS reader) as a new
  /// track; its id, or nil when it can't be read.
  func addFile(_ url: URL) -> String? {
    guard let data = try? Data(contentsOf: url), data.count < 20 * 1024 * 1024 else { return nil }
    let documents = SubtitleFiles.parse(data, extension: url.pathExtension, fps: videoFps)
    guard let k = documents.firstIndex(where: { !$0.cues.isEmpty }) else { return nil }
    let document = documents[k]
    lock.lock()
    defer { lock.unlock() }
    let id = "f\(tracks.count)"
    sidecarSources[id] = Sidecar(url: url, document: k, encoding: nil)
    load(document, id: id)
    tracks.append(Track(id: id, title: url.deletingPathExtension().lastPathComponent, language: document.language,
                        isDefault: false, isForced: false, kind: document.header == nil ? .srt : .ass, embedded: nil))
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

  /// libmpv's default choice: a sidecar file first (one the index marks, else a full one before a
  /// forced one), then a forced track, then one flagged default.
  var defaultTrackId: String? {
    let sidecars = tracks.filter { $0.embedded == nil }
    return (sidecars.first { $0.isDefault } ?? sidecars.first { !$0.isForced } ?? sidecars.first
      ?? tracks.first { $0.isForced } ?? tracks.first { $0.isDefault })?.id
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
    for key in Array(sidecarPictures.keys) { sidecarPictures[key]?.decoded.removeAll() }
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
    preparePictures(atNs: ns)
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

  /// A VobSub sidecar: decodes the subpictures around [ns] into the picture track (lock held).
  private func preparePictures(atNs ns: Int64) {
    guard let id = selected?.id, var pictures = sidecarPictures[id], let picture else { return }
    var lo = 0, hi = pictures.units.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if pictures.units[mid].ns <= ns { lo = mid + 1 } else { hi = mid }
    }
    // The unit showing now and the one before it (whose stop may still be ahead).
    for k in [lo - 2, lo - 1] where k >= 0 && !pictures.decoded.contains(k) {
      pictures.decoded.insert(k)
      let unit = pictures.units[k]
      guard let data = VobSubIndex.unit(pictures.sub, at: unit.position, index: pictures.index) else { continue }
      picture.ingest(MediaPacket(track: 0, ptsNs: unit.ns, durationNs: nil, keyframe: true, data: data))
    }
    if pictures.decoded.count > 256 { pictures.decoded.removeAll() }
    sidecarPictures[id] = pictures
  }

  private func remember(_ key: String, _ image: NativeSubtitleImage?) -> NativeSubtitleImage? {
    cacheKey = key
    cached = image
    return image
  }

  // MARK: - AirPlay

  /// The sidecar files as WebVTT-ready cues for an AirPlay cast (the packager reads embedded
  /// tracks from the file itself; VobSub sidecars aren't cast). Changed only on the main thread
  /// (init, reloadSidecar), so no lock.
  var castSidecars: [NativeHlsTextTrack] {
    tracks.compactMap { t in
      guard t.embedded == nil, let events = sidecarEvents[t.id] else { return nil }
      let cues = events.sorted { $0.startNs < $1.startNs }.map { NativeHlsCue(startNs: $0.startNs, endNs: $0.endNs, text: $0.text) }
      return NativeHlsTextTrack(id: t.id, title: t.title, language: t.language, isForced: t.isForced, embedded: nil,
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
  public static func castCanvases(mediaURL: URL, index: NativeSubtitleIndex?) -> NativeHlsCanvasMaker {
    { track, embedded, attachments in
      let subtitles = NativeSubtitles(embedded: embedded, attachments: attachments, mediaURL: mediaURL)
      if let index { subtitles.adopt(index) }
      return NativeSubtitleCanvas(subtitles: subtitles, id: track.id)
    }
  }

  // MARK: - Sidecar files

  static var sidecarExtensions: Set<String> { SubtitleFiles.extensions }

  /// Subtitle files for a local [media] file (SubtitleSidecars: same name, language suffixes, Subs/).
  static func sidecars(of media: URL) -> [URL] { SubtitleSidecars.find(for: media).map(\.url) }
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
