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
  private var sidecarSources: [String: Sidecar] = [:]
  /// Frame rate for frame-based files (MicroDVD) that don't state theirs.
  private var videoFps: Double?
  /// VobSub sidecars (guarded by the lock, like the selection).
  private var sidecarPictures: [String: SidecarPictures] = [:]

  // The selected track (guarded by the lock: the demux queue reads it).
  private var selected: Track?
  private var events: [AssEvent] = []
  private var pgs: [(startNs: Int64, set: PgsDisplaySet)] = []
  private var pgsDecoder = NativePgsDecoder()
  private var vobsubConfigs: [String: Data] = [:]
  private var vobsubDecoder: NativeVobSubDecoder?
  private var dvbDecoder = NativeDvbSubtitleDecoder()
  /// DVB tracks' page ids (Matroska S_DVBSUB private data), by track id.
  private var dvbPages: [String: Data] = [:]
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
      case .dvb: dvbPages[id] = t.codecPrivate
      case .pgs: break
      case .vobsub: vobsubConfigs[id] = t.codecPrivate ?? Data()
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
          vobsubConfigs[id] = index.config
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
    sidecarEvents[id] = document.cues.enumerated().map { k, c in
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
    pgs = []
    for key in Array(sidecarPictures.keys) { sidecarPictures[key]?.decoded.removeAll() }
    resetDecoders()
    self.renderer = renderer
    lock.unlock()
    cacheKey = ""
    cached = nil
  }

  /// Fresh picture decoders for the selected track (lock held).
  private func resetDecoders() {
    pgsDecoder = NativePgsDecoder()
    dvbDecoder = NativeDvbSubtitleDecoder(codecPrivate: selected.flatMap { dvbPages[$0.id] })
    vobsubDecoder = selected.flatMap { t in vobsubConfigs[t.id].map { NativeVobSubDecoder(config: $0) } }
  }

  /// Forgets the embedded track's frames read so far (a seek reads them again).
  func clearEmbedded() {
    lock.lock()
    if selected?.embedded != nil {
      events.removeAll()
      pgs.removeAll()
      resetDecoders()
    }
    lock.unlock()
  }

  /// One frame of the selected embedded track (demux queue).
  func ingest(_ p: MediaPacket) {
    lock.lock()
    defer { lock.unlock() }
    guard let track = selected, track.embedded == p.track else { return }
    switch track.kind {
    case .pgs, .dvb:
      guard let set = track.kind == .pgs ? pgsDecoder.decode(p.data) : dvbDecoder.decode(p.data) else { return }
      pgs.removeAll { $0.startNs == p.ptsNs }
      pgs.append((p.ptsNs, set))
      pgs.sort { $0.startNs < $1.startNs }
      if pgs.count > 600 { pgs.removeFirst(pgs.count - 600) }
    case .vobsub:
      guard let decoded = vobsubDecoder?.decode(p.data, ptsNs: p.ptsNs), !decoded.isEmpty else { return }
      for (start, set) in decoded {
        pgs.removeAll { $0.startNs == start }
        pgs.append((start, set))
      }
      pgs.sort { $0.startNs < $1.startNs }
      if pgs.count > 600 { pgs.removeFirst(pgs.count - 600) }
    case .ass, .srt:
      let end = p.ptsNs + (p.durationNs ?? 4_000_000_000)
      let event: AssEvent?
      if track.kind == .ass {
        event = AssEvents.fromBlock(p.data, startNs: p.ptsNs, endNs: end)
      } else {
        order += 1
        event = AssEvents.fromSrt(String(decoding: p.data, as: UTF8.self), startNs: p.ptsNs, endNs: end, order: order)
      }
      guard let event, !events.contains(where: { $0.startNs == event.startNs && $0.text == event.text }) else { return }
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
    let track = selected
    let renderer = self.renderer
    let active = events.filter { $0.startNs <= ns && ns < $0.endNs }
    let set = pgs.last { $0.startNs <= ns }
    lock.unlock()
    guard let track else { return nil }
    let sizeKey = "\(Int(size.width))x\(Int(size.height))"
    if track.kind == .pgs || track.kind == .vobsub || track.kind == .dvb {
      // A display set shows until the next one (an empty one clears the screen); 10 s at most, or
      // the DVB page time-out.
      guard let set, ns - set.startNs < (set.set.timeoutNs ?? 10_000_000_000), !set.set.pictures.isEmpty else {
        return remember("", nil)
      }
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

  /// A VobSub sidecar: decodes the subpictures around [ns] into the display sets (lock held).
  private func preparePictures(atNs ns: Int64) {
    guard let id = selected?.id, var pictures = sidecarPictures[id], let decoder = vobsubDecoder else { return }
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
      for (start, set) in decoder.decode(data, ptsNs: unit.ns) {
        pgs.removeAll { $0.startNs == start }
        pgs.append((start, set))
      }
      pgs.sort { $0.startNs < $1.startNs }
      if pgs.count > 64 { pgs.removeFirst(pgs.count - 64) }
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

  // MARK: - Sidecar files

  static var sidecarExtensions: Set<String> { SubtitleFiles.extensions }

  /// Subtitle files for a local [media] file (SubtitleSidecars: same name, language suffixes, Subs/).
  static func sidecars(of media: URL) -> [URL] { SubtitleSidecars.find(for: media).map(\.url) }
}
