// OWNER: NAT-05
//
// Dovo's own HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md step 4): turns a file
// the native engine reads into fragmented-MP4 HLS, made on demand while a TV plays it.
//
// - Index: segments are cut on keyframes, about 6 s each (never over 10 s: a longer GOP is split
//   between keyframes and the playlist then drops INDEPENDENT-SEGMENTS). With a keyframe index
//   (Cues) the playlists are VOD from the start, so the TV can scrub the whole file; without one a
//   background scan builds the index and the playlists are EVENT until it is done.
// - Renditions: one video playlist, one audio playlist per audio track (EXT-X-MEDIA, grouped by
//   codec, so the TV switches tracks itself) and one WebVTT playlist per text subtitle track.
// - Making a segment: one pass reads the file from the keyframe before it and builds that segment
//   for every rendition the TV is using, so a video and an audio request share the read. Passes run
//   one at a time on a serial queue; the next two segments are made ahead. Seeking is the TV asking
//   for another segment.
// - Memory: made segments sit in a cache bounded by bytes, dropping those furthest behind the
//   playhead first. Nothing runs before the first request or after stop().
//
// Thread-safe: requests arrive on the server's queues and block until their segment is made.
// Nothing is logged (rule 30).

import CoreMedia
import Foundation

final class NativeHlsPackager {
  struct Response {
    let body: Data
    let mime: String
  }

  /// Segment length aimed at, and the most a segment may span before it is split.
  static let targetNs: Int64 = 6_000_000_000
  static let maxNs: Int64 = 10_000_000_000
  /// Bytes of made segments kept.
  static let cacheBudget = 128 * 1024 * 1024

  private let source: NativeHlsSource
  private let preferredAudio: Int?
  private let preferredSubtitle: Int?

  // Set up by prepare() (then read-only).
  private var video: NativeHlsVideo?
  private var audios: [NativeHlsAudio] = []
  private var subtitles: [MkvTrack] = []
  private var videoInit = Data()
  private var audioInits: [Int: Data] = [:]
  private var index: NativeHlsIndex?
  private var durationNs: Int64 = 0
  /// The playlist NAME of each audio and subtitle track (unique within its kind).
  private(set) var audioNames: [Int: String] = [:]
  private(set) var subtitleNames: [Int: String] = [:]

  // Production (guarded by [lock]).
  private let lock = NSCondition()
  private var cache: [String: (data: Data, segment: Int)] = [:]
  private var cacheBytes = 0
  private var producing: [Int: Set<String>] = [:]
  private var failed: Set<String> = []
  private var awaited: [String: Int] = [:]
  private var lastRequest: [String: Date] = [:]
  private var playhead = 0
  private var stopped = false

  // Work queue state.
  private let work = DispatchQueue(label: "dovo.hls.produce", qos: .userInitiated)
  private let scanQueue = DispatchQueue(label: "dovo.hls.scan", qos: .utility)
  private var reader: NativeHlsReader?

  init(source: NativeHlsSource, preferredAudio: Int?, preferredSubtitle: Int?) {
    self.source = source
    self.preferredAudio = preferredAudio
    self.preferredSubtitle = preferredSubtitle
  }

  /// Reads the index and stream headers and sets up the encoders (blocking: call off the main
  /// thread). False when the file can't be streamed.
  func prepare() -> Bool {
    guard let reader = source.open() else { return false }
    let plan = source.plan
    guard let video = NativeHlsVideo(plan: plan) else { return false }
    let videoTrack = plan.video.number

    // The keyframe index: VOD from Cues, else an EVENT playlist while a scan builds it.
    let keys = reader.keyframeTimesNs(track: videoTrack)
    let index: NativeHlsIndex
    if !keys.isEmpty, reader.durationNs > 0 {
      index = NativeHlsIndex(keyframes: keys, endNs: reader.durationNs)
    } else {
      index = NativeHlsIndex()
      startScan(index, videoTrack: videoTrack)
    }

    // The first packets of each audio track: stream headers and the decoded format.
    var probes: [Int: [MkvPacket]] = [:]
    let wanted = Set(plan.audios.map(\.track.number))
    reader.seek(toNs: 0, videoTrack: videoTrack)
    var reads = 0
    while reads < 6000, let p = reader.nextPacket() {
      reads += 1
      guard wanted.contains(p.track) else { continue }
      if probes[p.track, default: []].count < 48 { probes[p.track, default: []].append(p) }
      if wanted.allSatisfy({ probes[$0]?.count ?? 0 >= 48 }) { break }
    }
    var audios: [NativeHlsAudio] = []
    for (track, format) in plan.audios {
      if let audio = NativeHlsAudio(track: track, format: format, probe: probes[track.number] ?? []) { audios.append(audio) }
    }

    self.video = video
    self.audios = audios
    self.subtitles = source.subtitles
    self.index = index
    durationNs = reader.durationNs
    videoInit = video.initSegment()
    for audio in audios { audioInits[audio.track.number] = audio.initSegment() }
    audioNames = Self.names(audios.map(\.track), fallback: "Audio")
    subtitleNames = Self.names(subtitles, fallback: "Subtitles")
    work.sync { self.reader = reader }
    return true
  }

  /// Stops all work and lets go of the cache (blocked requests return nil).
  func stop() {
    lock.lock()
    stopped = true
    cache.removeAll()
    cacheBytes = 0
    lock.broadcast()
    lock.unlock()
    index?.cancel()
    work.async { self.reader = nil }
  }

  /// Whether the receiver is likely to need a re-encode pass (for diagnostics).
  var transcodes: (video: Bool, audio: [Int]) {
    (video?.transcoder != nil, audios.filter(\.isTranscoded).map(\.track.number))
  }

  // MARK: - Requests

  /// The response for [path] (relative to the stream's root), or nil (404).
  func respond(_ path: String) -> Response? {
    let parts = path.split(separator: "/").map(String.init)
    if parts.count == 1 {
      let name = parts[0]
      if name == "master.m3u8" { return Response(body: Data(masterPlaylist().utf8), mime: Self.playlistMime) }
      guard name.hasSuffix(".m3u8") else { return nil }
      let prefix = String(name.dropLast(5))
      guard isRendition(prefix), let text = mediaPlaylist(prefix) else { return nil }
      return Response(body: Data(text.utf8), mime: Self.playlistMime)
    }
    guard parts.count == 2, isRendition(parts[0]) else { return nil }
    let prefix = parts[0], file = parts[1]
    if file == "init.mp4" {
      if prefix == "v" { return Response(body: videoInit, mime: "video/mp4") }
      guard let number = Int(prefix.dropFirst()), let data = audioInits[number] else { return nil }
      return Response(body: data, mime: "audio/mp4")
    }
    let ext = prefix.hasPrefix("s") ? ".vtt" : ".m4s"
    guard file.hasSuffix(ext), let n = Int(file.dropLast(ext.count)), n >= 0 else { return nil }
    guard let data = segment(prefix, n) else { return nil }
    let mime = prefix == "v" ? "video/mp4" : (prefix.hasPrefix("a") ? "audio/mp4" : "text/vtt")
    return Response(body: data, mime: mime)
  }

  static let playlistMime = "application/vnd.apple.mpegurl"

  private func isRendition(_ prefix: String) -> Bool {
    if prefix == "v" { return true }
    guard let number = Int(prefix.dropFirst()) else { return false }
    if prefix.hasPrefix("a") { return audios.contains { $0.track.number == number } }
    if prefix.hasPrefix("s") { return subtitles.contains { $0.number == number } }
    return false
  }

  // MARK: - Playlists

  private func masterPlaylist() -> String {
    guard let video else { return "#EXTM3U\n" }
    var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"]
    // Audio renditions, one group per codec (a variant's CODECS names every codec it may play).
    var groups: [String: [NativeHlsAudio]] = [:]
    for audio in audios { groups[audio.codecs, default: []].append(audio) }
    let defaultAudio = audios.first { $0.track.number == preferredAudio }?.track.number ?? audios.first?.track.number
    let groupNames = groups.keys.sorted()
    for codec in groupNames {
      for audio in groups[codec] ?? [] {
        let number = audio.track.number
        var attributes = ["TYPE=AUDIO", "GROUP-ID=\"a-\(Self.token(codec))\"", "NAME=\"\(audioNames[number] ?? "Audio")\""]
        if let language = Self.language(audio.track.language) { attributes.append("LANGUAGE=\"\(language)\"") }
        attributes.append("DEFAULT=\(number == defaultAudio ? "YES" : "NO")")
        attributes.append("AUTOSELECT=YES")
        attributes.append("CHANNELS=\"\(audio.channels)\"")
        attributes.append("URI=\"a\(number).m3u8\"")
        lines.append("#EXT-X-MEDIA:" + attributes.joined(separator: ","))
      }
    }
    for track in subtitles {
      var attributes = ["TYPE=SUBTITLES", "GROUP-ID=\"subs\"", "NAME=\"\(subtitleNames[track.number] ?? "Subtitles")\""]
      if let language = Self.language(track.language) { attributes.append("LANGUAGE=\"\(language)\"") }
      attributes.append("DEFAULT=\(track.number == preferredSubtitle ? "YES" : "NO")")
      attributes.append("AUTOSELECT=YES")
      attributes.append("FORCED=\(track.isForced ? "YES" : "NO")")
      attributes.append("URI=\"s\(track.number).m3u8\"")
      lines.append("#EXT-X-MEDIA:" + attributes.joined(separator: ","))
    }
    let size = video.displaySize
    let durationS = max(1, Double(index?.endNsValue ?? durationNs) / 1e9)
    let average = source.byteCount.map { Int(Double($0) * 8 / durationS) } ?? 20_000_000
    // The default audio's group comes first, so the TV starts on it.
    let ordered = groupNames.sorted { a, b in
      (groups[a]?.contains { $0.track.number == defaultAudio } ?? false) && !(groups[b]?.contains { $0.track.number == defaultAudio } ?? false)
    }
    for codec in ordered.isEmpty ? [""] : ordered {
      var attributes = ["BANDWIDTH=\(average * 2)", "AVERAGE-BANDWIDTH=\(average)"]
      attributes.append("CODECS=\"\(codec.isEmpty ? video.codecs : video.codecs + "," + codec)\"")
      if let supplemental = video.supplementalCodecs { attributes.append("SUPPLEMENTAL-CODECS=\"\(supplemental)\"") }
      attributes.append("RESOLUTION=\(Int(size.width))x\(Int(size.height))")
      attributes.append(String(format: "FRAME-RATE=%.3f", video.frameRate))
      attributes.append("VIDEO-RANGE=\(video.videoRange)")
      if !codec.isEmpty { attributes.append("AUDIO=\"a-\(Self.token(codec))\"") }
      if !subtitles.isEmpty { attributes.append("SUBTITLES=\"subs\"") }
      attributes.append("CLOSED-CAPTIONS=NONE")
      lines.append("#EXT-X-STREAM-INF:" + attributes.joined(separator: ","))
      lines.append("v.m3u8")
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private func mediaPlaylist(_ prefix: String) -> String? {
    guard let index else { return nil }
    let snapshot = index.snapshot()
    var lines = ["#EXTM3U", "#EXT-X-VERSION:7"]
    let durations = snapshot.durationsNs.map { Double($0) / 1e9 }
    let target = snapshot.isVod ? max(1, Int((durations.max() ?? 6).rounded(.up))) : Int(Self.maxNs / 1_000_000_000) + 1
    lines.append("#EXT-X-TARGETDURATION:\(target)")
    lines.append("#EXT-X-MEDIA-SEQUENCE:0")
    lines.append("#EXT-X-PLAYLIST-TYPE:\(snapshot.isVod ? "VOD" : "EVENT")")
    if snapshot.isVod && snapshot.independent { lines.append("#EXT-X-INDEPENDENT-SEGMENTS") }
    let ext = prefix.hasPrefix("s") ? "vtt" : "m4s"
    if ext == "m4s" { lines.append("#EXT-X-MAP:URI=\"\(prefix)/init.mp4\"") }
    for (n, seconds) in durations.enumerated() {
      lines.append(String(format: "#EXTINF:%.5f,", seconds))
      lines.append("\(prefix)/\(n).\(ext)")
    }
    if snapshot.complete { lines.append("#EXT-X-ENDLIST") }
    return lines.joined(separator: "\n") + "\n"
  }

  private static func token(_ codec: String) -> String {
    String(codec.map { $0.isLetter || $0.isNumber ? $0 : "-" })
  }

  /// RFC 5646 from a Matroska language (ISO 639-2), nil when undetermined.
  private static func language(_ code: String?) -> String? {
    guard let code, !code.isEmpty, code != "und" else { return nil }
    let canonical = Locale.canonicalLanguageIdentifier(from: code)
    return canonical.isEmpty ? nil : canonical.replacingOccurrences(of: "_", with: "-")
  }

  /// Readable, unique NAMEs: the track's title, else its language, else [fallback] and a number.
  private static func names(_ tracks: [MkvTrack], fallback: String) -> [Int: String] {
    var out: [Int: String] = [:]
    var used: Set<String> = []
    for (i, track) in tracks.enumerated() {
      var name = track.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if name.isEmpty, let code = language(track.language) {
        name = Locale.current.localizedString(forLanguageCode: code) ?? code
      }
      if name.isEmpty { name = "\(fallback) \(i + 1)" }
      name = name.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
      if used.contains(name) { name += " \(i + 1)" }
      used.insert(name)
      out[track.number] = name
    }
    return out
  }

  // MARK: - Segments

  /// Segment [n] of rendition [prefix], made now or taken from the cache.
  private func segment(_ prefix: String, _ n: Int) -> Data? {
    guard let index, n < index.snapshot().durationsNs.count else { return nil }
    let key = "\(prefix)/\(n)"
    lock.lock()
    defer { lock.unlock() }
    lastRequest[prefix] = Date()
    if prefix == "v" || !lastRequest.keys.contains("v") { playhead = n }
    awaited[key, default: 0] += 1
    defer {
      awaited[key, default: 1] -= 1
      if awaited[key] == 0 { awaited[key] = nil }
    }
    let deadline = Date().addingTimeInterval(45)
    while !stopped {
      if let hit = cache[key] {
        prefetch(after: n)
        return hit.data
      }
      if failed.contains(key) { return nil }
      if producing[n]?.contains(prefix) != true { enqueue(n, demanded: prefix) }
      if !lock.wait(until: deadline) { return nil }
    }
    return nil
  }

  /// The renditions a pass makes: the one asked for, the video, and those asked for lately.
  private func activePrefixes(including prefix: String?) -> Set<String> {
    var out: Set<String> = ["v"]
    if let prefix { out.insert(prefix) }
    let recent = Date().addingTimeInterval(-20)
    var hasAudio = false
    for (p, at) in lastRequest where at > recent && p != "v" {
      out.insert(p)
      if p.hasPrefix("a") { hasAudio = true }
    }
    if !hasAudio, let first = audios.first(where: { $0.track.number == preferredAudio }) ?? audios.first {
      out.insert("a\(first.track.number)")
    }
    return out
  }

  /// Queues a pass for segment [n] (lock held).
  private func enqueue(_ n: Int, demanded: String?) {
    let wanted = activePrefixes(including: demanded).filter { cache["\($0)/\(n)"] == nil && producing[n]?.contains($0) != true }
    guard !wanted.isEmpty else { return }
    for p in wanted { failed.remove("\(p)/\(n)") }
    producing[n, default: []].formUnion(wanted)
    let isDemanded = demanded != nil
    work.async { [weak self] in self?.run(n, wanted, demanded: isDemanded) }
  }

  /// Makes the next two segments ahead of [n] (lock held).
  private func prefetch(after n: Int) {
    guard let count = index?.snapshot().durationsNs.count else { return }
    for next in (n + 1)...(n + 2) where next < count {
      enqueue(next, demanded: nil)
    }
  }

  private func run(_ n: Int, _ prefixes: Set<String>, demanded: Bool) {
    lock.lock()
    // A read-ahead the TV has moved away from (it seeked) is skipped.
    let stale = !demanded && (n < playhead - 1 || n > playhead + 3)
    let skip = stopped || stale
    lock.unlock()
    var made: [String: Data] = [:]
    if !skip, let reader { made = produce(n, prefixes, reader: reader) }
    lock.lock()
    producing[n]?.subtract(prefixes)
    if producing[n]?.isEmpty == true { producing[n] = nil }
    if !skip {
      for p in prefixes {
        let key = "\(p)/\(n)"
        if let data = made[key] {
          if cache[key] == nil {
            cache[key] = (data, n)
            cacheBytes += data.count
          }
        } else {
          failed.insert(key)
        }
      }
      trimCache()
    }
    lock.broadcast()
    lock.unlock()
  }

  /// Drops made segments over the budget, furthest behind the playhead first (lock held).
  private func trimCache() {
    while cacheBytes > Self.cacheBudget {
      let candidates = cache.filter { awaited[$0.key] == nil && $0.value.segment != playhead }
      guard let victim = candidates.max(by: { distance($0.value.segment) < distance($1.value.segment) }) else { return }
      cacheBytes -= victim.value.data.count
      cache[victim.key] = nil
    }
  }

  private func distance(_ segment: Int) -> Int {
    segment < playhead ? (playhead - segment) * 2 : segment - playhead
  }

  // MARK: - One pass

  private func produce(_ n: Int, _ prefixes: Set<String>, reader: NativeHlsReader) -> [String: Data] {
    guard let index, let video, let range = index.range(n) else { return [:] }
    let plan = source.plan
    let videoTrack = plan.video.number
    let wantsVideo = prefixes.contains("v")
    let audioWork = audios.filter { prefixes.contains("a\($0.track.number)") }
    let subtitleWork = subtitles.filter { prefixes.contains("s\($0.number)") }
    let windows = Dictionary(uniqueKeysWithValues: audioWork.map {
      ($0.track.number, $0.readWindow(startNs: range.startNs, endNs: range.endNs))
    })
    // Start at the keyframe that opens this segment's GOP, early enough for every audio window.
    var from = range.keyStartNs
    for (_, w) in windows { from = min(from, w.from) }
    if !subtitleWork.isEmpty { from = min(from, range.startNs - 2_000_000_000) }
    reader.seek(toNs: max(0, from - 100_000_000), videoTrack: videoTrack)

    var walker = NativeHlsVideoWalker(index: index, target: n, keyStart: range.keyStartIndex)
    var frames: [NativeHlsVideoFrame] = []
    var audioPackets: [Int: [MkvPacket]] = [:]
    var subtitlePackets: [Int: [MkvPacket]] = [:]
    var audioDone = Set<Int>()
    let subtitleNumbers = Set(subtitleWork.map(\.number))
    var reads = 0
    while let p = reader.nextPacket() {
      reads += 1
      if p.track == videoTrack {
        switch walker.place(p) {
        case .before: break
        case .inside:
          frames.append(NativeHlsVideoFrame(data: p.data, ptsNs: p.ptsNs, keyframe: p.keyframe, encode: true))
        case .lead:
          // A re-encode needs the GOP's earlier frames to decode from; they aren't sent.
          if video.transcoder != nil {
            frames.append(NativeHlsVideoFrame(data: p.data, ptsNs: p.ptsNs, keyframe: p.keyframe, encode: false))
          }
        case .after: break
        }
      } else if let w = windows[p.track] {
        if p.ptsNs > w.to { audioDone.insert(p.track) } else if p.ptsNs >= w.from { audioPackets[p.track, default: []].append(p) }
      } else if subtitleNumbers.contains(p.track) {
        let end = p.ptsNs + (p.durationNs ?? 2_000_000_000)
        if p.ptsNs < range.endNs && end > range.startNs { subtitlePackets[p.track, default: []].append(p) }
      }
      let videoDone = walker.isDone || !wantsVideo && walker.isPast(range.endNs)
      if videoDone && audioDone.count == windows.count && (subtitleNumbers.isEmpty || p.ptsNs > range.endNs) { break }
      // A packet far past the segment ends the pass whatever is missing (a damaged index).
      if p.ptsNs > range.endNs + 5_000_000_000 || reads > 400_000 { break }
    }

    var out: [String: Data] = [:]
    if wantsVideo, let data = videoSegment(n, frames: frames, range: range, video: video) { out["v/\(n)"] = data }
    for audio in audioWork {
      let samples = audio.samples(audioPackets[audio.track.number] ?? [], startNs: range.startNs, endNs: range.endNs)
      // Silence (no packets in this span) is an empty segment the TV skips over.
      out["a\(audio.track.number)/\(n)"] = samples.isEmpty ? Data() : NativeFmp4.mediaSegment(sequence: n + 1, samples: samples)
    }
    for track in subtitleWork {
      out["s\(track.number)/\(n)"] = Data(NativeHlsWebVtt.segment(subtitlePackets[track.number] ?? [], track: track).utf8)
    }
    return out
  }

  /// Video timing: decode times spread evenly over the segment's span (exact at both ends, so
  /// separately made segments join), each frame's presentation time kept; everything sits
  /// [reorderNs] later in decode time so B-frames keep positive composition offsets.
  private func videoSegment(_ n: Int, frames: [NativeHlsVideoFrame], range: NativeHlsIndex.Range,
                            video: NativeHlsVideo) -> Data? {
    var coded: [(data: Data, ptsNs: Int64, keyframe: Bool)]
    if let transcoder = video.transcoder {
      guard let encoded = transcoder.transcode(frames) else { return nil }
      coded = encoded.map { ($0.data, $0.ptsNs, $0.keyframe) }
    } else {
      coded = frames.filter(\.encode).map { ($0.data, $0.ptsNs, $0.keyframe) }
    }
    guard !coded.isEmpty else { return nil }
    let reorderNs = video.frameNs * 4
    func ticks(_ ns: Int64) -> Int64 { (ns + NativeHlsTimeline.offsetNs) * 9 / 100_000 }
    let first = ticks(range.startNs - reorderNs)
    let span = ticks(range.endNs) - ticks(range.startNs)
    let count = Int64(coded.count)
    var samples: [Fmp4Sample] = []
    samples.reserveCapacity(coded.count)
    for (i, frame) in coded.enumerated() {
      let dts = first + Int64(i) * span / count
      let next = first + Int64(i + 1) * span / count
      samples.append(Fmp4Sample(data: frame.data, dts: dts, duration: Int(next - dts),
                                compositionOffset: Int(ticks(frame.ptsNs) - dts), keyframe: frame.keyframe))
    }
    return NativeFmp4.mediaSegment(sequence: n + 1, samples: samples)
  }

  // MARK: - Index scan

  /// Builds the index of a file without Cues by reading its keyframes (EVENT playlists meanwhile).
  private func startScan(_ index: NativeHlsIndex, videoTrack: Int) {
    let open = source.open
    scanQueue.async {
      guard let reader = open() else {
        index.finish(endNs: 0)
        return
      }
      reader.seek(toNs: 0, videoTrack: videoTrack)
      var last: Int64 = 0
      var count = 0
      while let p = reader.nextPacket() {
        count += 1
        last = max(last, p.ptsNs + (p.durationNs ?? 0))
        if p.track == videoTrack && p.keyframe { index.add(keyframe: p.ptsNs) }
        if count % 512 == 0 && index.isCancelled { return }
      }
      index.finish(endNs: max(last, reader.durationNs))
    }
  }
}

// MARK: - Index

/// Segment boundaries: each segment starts at a keyframe, or (inside an over-long GOP) at a split.
final class NativeHlsIndex {
  struct Boundary {
    let ns: Int64
    let keyframe: Bool
  }

  struct Range {
    let startNs: Int64
    let endNs: Int64
    /// The boundary whose keyframe opens this segment's GOP, and its time.
    let keyStartIndex: Int
    let keyStartNs: Int64
  }

  struct Snapshot {
    let durationsNs: [Int64]
    let complete: Bool
    let isVod: Bool
    let independent: Bool
  }

  private let lock = NSLock()
  private var starts: [Boundary] = [Boundary(ns: 0, keyframe: true)]
  private var pending: Int64?
  private var endNs: Int64?
  private var cancelled = false
  let isVod: Bool

  /// A complete index from a keyframe list.
  init(keyframes: [Int64], endNs: Int64) {
    isVod = true
    for k in keyframes { consider(k) }
    close(endNs)
  }

  /// An index that grows as keyframes are found.
  init() { isVod = false }

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }

  /// The file's end, once known.
  var endNsValue: Int64? {
    lock.lock()
    defer { lock.unlock() }
    return endNs
  }

  func add(keyframe ns: Int64) {
    lock.lock()
    consider(ns)
    lock.unlock()
  }

  func finish(endNs: Int64) {
    lock.lock()
    close(endNs)
    lock.unlock()
  }

  // Lock held (or during init).
  private func consider(_ k: Int64) {
    guard let current = starts.last?.ns, k > current else { return }
    var cur = current
    if k - cur > NativeHlsPackager.maxNs, let p = pending, p > cur {
      starts.append(Boundary(ns: p, keyframe: true))
      cur = p
      pending = nil
    }
    while k - cur > NativeHlsPackager.maxNs {
      cur += NativeHlsPackager.targetNs
      starts.append(Boundary(ns: cur, keyframe: false))
    }
    if k - cur >= NativeHlsPackager.targetNs {
      starts.append(Boundary(ns: k, keyframe: true))
      pending = nil
    } else {
      pending = k
    }
  }

  private func close(_ end: Int64) {
    guard endNs == nil else { return }
    var cur = starts.last?.ns ?? 0
    var final = max(end, cur + 1_000_000)
    if final - cur > NativeHlsPackager.maxNs, let p = pending, p > cur {
      starts.append(Boundary(ns: p, keyframe: true))
      cur = p
    }
    while final - cur > NativeHlsPackager.maxNs {
      cur += NativeHlsPackager.targetNs
      starts.append(Boundary(ns: cur, keyframe: false))
    }
    // A last sliver under a second joins the segment before it (VOD only: an EVENT playlist
    // has already listed that segment).
    if isVod, starts.count > 1, final - cur < 1_000_000_000 {
      starts.removeLast()
      final = max(final, cur)
    }
    endNs = final
  }

  /// The segments listed so far (all of them once complete).
  func snapshot() -> Snapshot {
    lock.lock()
    defer { lock.unlock() }
    var bounds = starts.map(\.ns)
    if let endNs { bounds.append(endNs) }
    let durations = zip(bounds.dropFirst(), bounds).map { $0 - $1 }
    return Snapshot(durationsNs: durations, complete: endNs != nil, isVod: isVod,
                    independent: starts.allSatisfy(\.keyframe))
  }

  func range(_ n: Int) -> Range? {
    lock.lock()
    defer { lock.unlock() }
    guard n >= 0, n < starts.count else { return nil }
    let end: Int64
    if n + 1 < starts.count { end = starts[n + 1].ns } else if let endNs { end = endNs } else { return nil }
    var key = n
    while key > 0 && !starts[key].keyframe { key -= 1 }
    return Range(startNs: starts[n].ns, endNs: end, keyStartIndex: key, keyStartNs: starts[key].ns)
  }

  /// The boundaries (for the video walker).
  func boundaries() -> [Boundary] {
    lock.lock()
    defer { lock.unlock() }
    return starts
  }
}

/// Assigns video frames, in storage order from a GOP's keyframe, to segments: a keyframe at a
/// boundary opens its segment; inside a split GOP the first frame at or past a split opens the next.
/// Every pass walks the same way, so neighbouring segments share no frame and miss none.
struct NativeHlsVideoWalker {
  enum Place { case before, lead, inside, after }

  private let starts: [NativeHlsIndex.Boundary]
  private let target: Int
  private let keyStart: Int
  private var current: Int?
  private var lastPts: Int64 = .min
  private static let tolerance: Int64 = 1_000_000

  init(index: NativeHlsIndex, target: Int, keyStart: Int) {
    starts = index.boundaries()
    self.target = target
    self.keyStart = keyStart
  }

  var isDone: Bool { (current ?? -1) > target }

  func isPast(_ ns: Int64) -> Bool { lastPts >= ns }

  mutating func place(_ p: MkvPacket) -> Place {
    lastPts = max(lastPts, p.ptsNs)
    guard var cur = current else {
      // The pass starts at the keyframe opening the GOP (the file's first keyframe for segment 0).
      guard p.keyframe, keyStart == 0 || p.ptsNs >= starts[keyStart].ns - Self.tolerance else { return .before }
      current = keyStart
      return advance(p)
    }
    if p.keyframe {
      while cur + 1 < starts.count && p.ptsNs >= starts[cur + 1].ns - Self.tolerance { cur += 1 }
    } else {
      while cur + 1 < starts.count && !starts[cur + 1].keyframe && p.ptsNs >= starts[cur + 1].ns { cur += 1 }
    }
    current = cur
    return cur < target ? .lead : (cur == target ? .inside : .after)
  }

  private mutating func advance(_ p: MkvPacket) -> Place {
    var cur = current ?? keyStart
    while cur + 1 < starts.count && !starts[cur + 1].keyframe && p.ptsNs >= starts[cur + 1].ns { cur += 1 }
    current = cur
    return cur < target ? .lead : (cur == target ? .inside : .after)
  }
}

// MARK: - WebVTT

/// Text subtitles as WebVTT segments on the HLS timeline (SRT as it is, SSA/ASS as plain text).
enum NativeHlsWebVtt {
  static func segment(_ packets: [MkvPacket], track: MkvTrack) -> String {
    let offset90k = NativeHlsTimeline.offsetNs * 9 / 100_000
    var out = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:\(offset90k),LOCAL:00:00:00.000\n\n"
    let ass = NativeFormats.subtitleKind(track) == .ass
    for p in packets {
      guard var text = String(data: p.data, encoding: .utf8) else { continue }
      text = ass ? assText(text) : srtText(text)
      text = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { continue }
      let end = p.ptsNs + (p.durationNs ?? 2_000_000_000)
      out += "\(timestamp(p.ptsNs)) --> \(timestamp(end))\n\(text)\n\n"
    }
    return out
  }

  private static func timestamp(_ ns: Int64) -> String {
    let ms = max(0, ns / 1_000_000)
    return String(format: "%02lld:%02lld:%02lld.%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
  }

  /// SRT keeps its italic, bold and underline tags; everything else is escaped.
  private static func srtText(_ text: String) -> String {
    var s = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "&", with: "&amp;")
    s = s.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    for tag in ["i", "b", "u"] {
      s = s.replacingOccurrences(of: "&lt;\(tag)&gt;", with: "<\(tag)>", options: .caseInsensitive)
      s = s.replacingOccurrences(of: "&lt;/\(tag)&gt;", with: "</\(tag)>", options: .caseInsensitive)
    }
    // Leftover markup such as font colours is dropped.
    return s.replacingOccurrences(of: "&lt;/?font[^&]*&gt;", with: "", options: [.regularExpression, .caseInsensitive])
  }

  /// The text field of a Matroska SSA/ASS event (after the eighth comma), without override blocks.
  private static func assText(_ line: String) -> String {
    var commas = 0
    var start = line.startIndex
    for i in line.indices where line[i] == "," {
      commas += 1
      if commas == 8 {
        start = line.index(after: i)
        break
      }
    }
    var s = commas >= 8 ? String(line[start...]) : line
    s = s.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
    s = s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    return s
  }
}
