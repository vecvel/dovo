// Multi-clip virtual timeline reader for streamed archive sequences (`.dovomerge` manifests):
// stitches ordered container streams (MKV, MP4, MOV, TS, etc.) end-to-end on one continuous
// timeline with combined duration, cross-episode seeking, and per-episode chapter markers,
// opening only the currently playing segment's stream at a time.
//
// Nothing here logs URLs or titles (rule 30).

import Foundation

/// A virtual continuous stream joining multiple sequential remote/local clips on one timeline.
final class ArchiveSequenceReader: MediaReader, MediaChapterProviding, MediaTrackFiltering {
  struct Clip {
    let url: URL
    let title: String
  }

  private struct Manifest: Decodable {
    struct Entry: Decodable {
      let url: String
      let title: String?
    }
    let items: [Entry]
  }

  let container: MediaContainer
  private(set) var tracks: [MediaTrack] = []
  private let timelineLock = NSLock()
  private var _durationNs: Int64 = 0
  private var _chapters: [MediaChapter] = []
  private var isDisposed = false

  var durationNs: Int64 {
    timelineLock.lock()
    defer { timelineLock.unlock() }
    return _durationNs
  }

  var chapters: [MediaChapter] {
    timelineLock.lock()
    defer { timelineLock.unlock() }
    return _chapters
  }

  private let clips: [Clip]
  private var starts: [Int64] = []
  private var lengths: [Int64] = []

  private var activeIndex = 0
  private var activeReader: MediaReader?
  private var activeSource: MediaByteSource?

  /// Maps each clip track number -> canonical track number in [tracks].
  private var trackMap: [Int: Int] = [:]
  private var currentConfigs: [Int: MediaTrack] = [:]
  private var announceConfigs = Set<Int>()
  private var filteredTrackNumbers: Set<Int>?

  static func openManifest(at url: URL) -> ArchiveSequenceReader? {
    guard let clips = parseManifest(at: url) else { return nil }
    return ArchiveSequenceReader(clips: clips, probeOnly: false)
  }

  /// Lightweight probe path: inspects only clip 0 without blocking on remaining segments.
  static func openForProbe(at url: URL) -> ArchiveSequenceReader? {
    guard let clips = parseManifest(at: url) else { return nil }
    return ArchiveSequenceReader(clips: clips, probeOnly: true)
  }

  private static func parseManifest(at url: URL) -> [Clip]? {
    guard let data = fetchManifestData(url),
          let decoded = try? JSONDecoder().decode(Manifest.self, from: data),
          !decoded.items.isEmpty else {
      return nil
    }
    let clips: [Clip] = decoded.items.compactMap { entry in
      guard let parsed = URL(string: entry.url) else { return nil }
      let label = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines)
      return Clip(url: parsed, title: (label?.isEmpty == false ? label! : parsed.lastPathComponent))
    }
    guard clips.count == decoded.items.count, !clips.isEmpty else { return nil }
    return clips
  }

  private static func fetchManifestData(_ url: URL) -> Data? {
    if url.isFileURL {
      return try? Data(contentsOf: url)
    }
    let sem = DispatchSemaphore(value: 0)
    var out: Data?
    var req = URLRequest(url: url, timeoutInterval: 5)
    req.cachePolicy = .reloadIgnoringLocalCacheData
    URLSession.shared.dataTask(with: req) { data, response, _ in
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      if (200..<300).contains(status) {
        out = data
      }
      sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 5)
    return out
  }

  init?(clips: [Clip], probeOnly: Bool = false) {
    guard !clips.isEmpty else { return nil }
    self.clips = clips

    guard let first = Self.openClip(clips[0].url, prefetch: !probeOnly) else {
      return nil
    }
    self.container = first.reader.container
    self.tracks = first.reader.tracks
    for t in tracks {
      currentConfigs[t.number] = t
    }

    var durations = Array<Int64>(repeating: 0, count: clips.count)
    durations[0] = max(0, first.reader.durationNs)

    Self.buildTimeline(
      clips: clips,
      durations: durations,
      starts: &self.starts,
      lengths: &self.lengths,
      durationNs: &self._durationNs,
      chapters: &self._chapters
    )

    if probeOnly {
      Self.closeSource(first.source)
      return
    }

    self.activeIndex = 0
    self.activeSource = first.source
    self.activeReader = first.reader
    self.trackMap = Self.buildTrackMap(clipTracks: first.reader.tracks, canonical: self.tracks)
    first.reader.seek(toNs: 0, videoTrack: nil)

    if clips.count > 1 {
      let gate = DispatchSemaphore(value: 4)
      let group = DispatchGroup()
      let durLock = NSLock()
      var probedDurations = durations
      for idx in 1..<clips.count {
        group.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
          gate.wait()
          defer {
            gate.signal()
            group.leave()
          }
          guard let self else { return }
          self.timelineLock.lock()
          let cancelled = self.isDisposed
          self.timelineLock.unlock()
          if cancelled { return }

          if let probed = Self.openClip(clips[idx].url, prefetch: false) {
            let d = max(0, probed.reader.durationNs)
            Self.closeSource(probed.source)
            durLock.lock()
            probedDurations[idx] = d
            durLock.unlock()
          }
        }
      }
      group.notify(queue: DispatchQueue.global(qos: .utility)) { [weak self] in
        guard let self else { return }
        durLock.lock()
        let finalDurations = probedDurations
        durLock.unlock()
        self.timelineLock.lock()
        defer { self.timelineLock.unlock() }
        guard !self.isDisposed else { return }
        Self.buildTimeline(
          clips: self.clips,
          durations: finalDurations,
          starts: &self.starts,
          lengths: &self.lengths,
          durationNs: &self._durationNs,
          chapters: &self._chapters
        )
      }
    }
  }

  private static func buildTimeline(
    clips: [Clip],
    durations: [Int64],
    starts: inout [Int64],
    lengths: inout [Int64],
    durationNs: inout Int64,
    chapters: inout [MediaChapter]
  ) {
    let fallbackDur = durations[0] > 0 ? durations[0] : 1_000_000_000
    var newStarts: [Int64] = []
    var newLengths: [Int64] = []
    var newChapters: [MediaChapter] = []
    newStarts.reserveCapacity(clips.count)
    newLengths.reserveCapacity(clips.count)
    newChapters.reserveCapacity(clips.count)
    var cursor: Int64 = 0
    for idx in 0..<clips.count {
      let len = durations[idx] > 0 ? durations[idx] : fallbackDur
      newStarts.append(cursor)
      newLengths.append(len)
      newChapters.append(MediaChapter(startNs: cursor, title: clips[idx].title))
      cursor += len
    }
    starts = newStarts
    lengths = newLengths
    durationNs = cursor
    chapters = newChapters
  }

  deinit {
    timelineLock.lock()
    isDisposed = true
    timelineLock.unlock()
    Self.closeSource(activeSource)
  }

  private static func closeSource(_ source: MediaByteSource?) {
    (source as? HttpByteSource)?.close()
  }

  private static func openClip(_ url: URL, prefetch: Bool) -> (source: MediaByteSource, reader: MediaReader)? {
    let ext = url.pathExtension.lowercased()
    let source: MediaByteSource?
    if url.isFileURL {
      source = ByteSources.open(url)
    } else {
      source = HttpByteSource(url: url, prefetch: prefetch)
    }
    guard let byteSource = source,
          let reader = MediaReaders.open(byteSource, extension: ext, reopen: nil) else {
      Self.closeSource(source)
      return nil
    }
    return (byteSource, reader)
  }

  private static func sameConfiguration(_ a: MediaTrack, _ b: MediaTrack) -> Bool {
    a.codecId == b.codecId &&
      a.codecPrivate == b.codecPrivate &&
      a.sampleRate == b.sampleRate &&
      a.channels == b.channels &&
      a.width == b.width &&
      a.height == b.height
  }

  private static func buildTrackMap(clipTracks: [MediaTrack], canonical: [MediaTrack]) -> [Int: Int] {
    var map: [Int: Int] = [:]
    for kind in [MediaTrack.Kind.video, .audio, .subtitle, .other] {
      let cGroup = canonical.filter { $0.kind == kind }
      let tGroup = clipTracks.filter { $0.kind == kind }
      for (idx, t) in tGroup.enumerated() where idx < cGroup.count {
        map[t.number] = cGroup[idx].number
      }
    }
    return map
  }

  private func switchToClip(_ idx: Int, localSeekNs: Int64?, videoTrack: Int?) -> Bool {
    guard idx >= 0, idx < clips.count else { return false }
    if idx != activeIndex || activeReader == nil {
      Self.closeSource(activeSource)
      activeSource = nil
      activeReader = nil
      guard let opened = Self.openClip(clips[idx].url, prefetch: true) else { return false }
      activeIndex = idx
      activeSource = opened.source
      activeReader = opened.reader
      trackMap = Self.buildTrackMap(clipTracks: opened.reader.tracks, canonical: tracks)
      applyTrackFilter(to: opened.reader)
      for t in opened.reader.tracks {
        guard let canonicalNum = trackMap[t.number],
              let cur = currentConfigs[canonicalNum] else { continue }
        if !Self.sameConfiguration(cur, t) {
          var updated = cur
          updated.codecId = t.codecId
          updated.codecPrivate = t.codecPrivate
          updated.fourCC = t.fourCC
          updated.width = t.width
          updated.height = t.height
          updated.displayWidth = t.displayWidth
          updated.displayHeight = t.displayHeight
          updated.sampleRate = t.sampleRate
          updated.outputSampleRate = t.outputSampleRate
          updated.channels = t.channels
          updated.bitDepth = t.bitDepth
          updated.strippedHeader = t.strippedHeader
          updated.codecDelayNs = t.codecDelayNs
          updated.colour = t.colour
          updated.dolbyVision = t.dolbyVision
          currentConfigs[canonicalNum] = updated
          announceConfigs.insert(canonicalNum)
        }
      }
    }
    if let reader = activeReader {
      let mappedVideo = videoTrack.flatMap { canon in
        trackMap.first(where: { $0.value == canon })?.key
      }
      reader.seek(toNs: max(0, localSeekNs ?? 0), videoTrack: mappedVideo)
    }
    return activeReader != nil
  }

  // MARK: - MediaTrackFiltering

  var trackFilter: Set<Int>? {
    get { filteredTrackNumbers }
    set {
      filteredTrackNumbers = newValue
      if let reader = activeReader {
        applyTrackFilter(to: reader)
      }
    }
  }

  private func applyTrackFilter(to reader: MediaReader) {
    guard let filterable = reader as? MediaTrackFiltering else { return }
    guard let wanted = filteredTrackNumbers else {
      filterable.trackFilter = nil
      return
    }
    filterable.trackFilter = Set(trackMap.compactMap { wanted.contains($0.value) ? $0.key : nil })
  }

  // MARK: - MediaReader

  var attachments: [MediaAttachment] {
    activeReader?.attachments ?? []
  }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    timelineLock.lock()
    let total = _durationNs
    let snapshotStarts = starts
    timelineLock.unlock()
    let clamped = max(0, min(ns, max(0, total - 1)))
    let idx = snapshotStarts.lastIndex(where: { $0 <= clamped }) ?? 0
    _ = switchToClip(idx, localSeekNs: clamped - snapshotStarts[idx], videoTrack: videoTrack)
  }

  private func startOffset(for index: Int) -> Int64 {
    timelineLock.lock()
    defer { timelineLock.unlock() }
    return index < starts.count ? starts[index] : 0
  }

  func nextPacket() -> MediaPacket? {
    while let reader = activeReader {
      if let packet = reader.nextPacket() {
        let mappedTrack = trackMap[packet.track] ?? packet.track
        if let wanted = filteredTrackNumbers, !wanted.contains(mappedTrack) {
          continue
        }
        let baseNs = startOffset(for: activeIndex)
        let pts = baseNs + max(0, packet.ptsNs)
        let dts = packet.dtsNs.map { baseNs + max(0, $0) }
        var fmt = packet.format
        if fmt == nil, announceConfigs.remove(mappedTrack) != nil {
          fmt = currentConfigs[mappedTrack]
        }
        return MediaPacket(
          track: mappedTrack,
          ptsNs: pts,
          durationNs: packet.durationNs,
          keyframe: packet.keyframe,
          data: packet.data,
          dtsNs: dts,
          discardPaddingNs: packet.discardPaddingNs,
          decodeOnly: packet.decodeOnly,
          trimBeforeNs: packet.trimBeforeNs.map { baseNs + max(0, $0) },
          statedDuration: packet.statedDuration,
          format: fmt
        )
      }
      guard activeIndex + 1 < clips.count else {
        Self.closeSource(activeSource)
        activeSource = nil
        activeReader = nil
        return nil
      }
      if !switchToClip(activeIndex + 1, localSeekNs: 0, videoTrack: nil) {
        return nil
      }
    }
    return nil
  }
}
