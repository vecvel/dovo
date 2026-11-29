// OWNER: NAT-05
//
// Dovo's own HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md step 4): turns a file
// the native engine reads into fragmented-MP4 HLS, made on demand while a TV plays it.
//
// - Index: segments are cut on keyframes, about 6 s each. A video that goes to the TV as it is never
//   has a segment start between keyframes (its pictures there would need the GOP before): a GOP
//   longer than 6 s makes a longer segment, with its exact length in the playlist. A file whose
//   longest GOP is over a minute (less at high bit rates, see passThroughSegmentBytes) re-encodes
//   instead, as one huge segment would take too much memory and seeking; re-encoded video starts
//   every segment on an IDR picture, so its long GOPs are split at 6 s steps (never over 10 s).
// - Where the keyframes come from: the reader's own index when it has one (Matroska Cues, the MP4
//   sample table, the AVI `idx1` / OpenDML index, the ASF Simple Index, FLV's keyframe metadata),
//   else a scan of the file (NativeHlsScan; MPEG-TS has a fast pass that reads only headers). A
//   local file's scan gets a few seconds before the playlists go out; if it isn't done by then (a
//   very large file, or a link, which is never read whole), the playlists are VOD at once on a
//   nominal 6 s grid, so the TV can seek anywhere straight away: each grid segment starts at the
//   first keyframe inside its 6 s (found from the scan when it got there, else by reading that
//   stretch), or, when there is none, carries on the GOP before. Every segment holds its pictures
//   at their own times, so a seek never lands at a wrong position, at most up to a keyframe later.
//   Only a file of unknown length gets EVENT playlists that grow with the scan.
// - Configuration changes mid-stream (a new programme or sequence header, another MP4 sample
//   description, a chained Ogg link): each configuration is a period with its own video and audio
//   init segments, starting at a keyframe that is always a segment boundary; the media playlists
//   put EXT-X-DISCONTINUITY and the next EXT-X-MAP there, in every rendition at the same segment.
//   Each period passes through or re-encodes on its own; burn-in variants re-encode each period
//   with an encoder of its own. A change the playlists don't know yet (the scan finds it later, or
//   a link meets it while playing) isn't sent wrong: the segments after it wait, and `onRefine`
//   asks the cast to swap to a packager made with the full picture.
// - Renditions: one video playlist, one audio playlist per audio track (EXT-X-MEDIA, grouped by
//   codec, so the TV switches tracks itself) and one WebVTT playlist per text subtitle (SRT,
//   SSA/ASS, teletext), embedded or a subtitle file next to the video. Every subtitle, pictures
//   and text alike, also has a second master playlist whose video has it burnt in
//   (`master-p<id>.m3u8`, made on first use, see NativeHlsBurner); the cast plays that one only
//   for subtitles the TV can't draw itself (needsBurnIn).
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

public final class NativeHlsPackager {
  public struct Response {
    public let body: Data
    public let mime: String
  }

  /// Segment length aimed at, and the most a segment between two keyframes may span before it is
  /// cut at an earlier keyframe.
  static let targetNs: Int64 = 6_000_000_000

  /// The widest nominal grid: past it seeking on the TV gets too coarse; such rare streams keep
  /// segments that can start mid-GOP.
  static let maxGridNs: Int64 = 30_000_000_000

  /// The nominal grid step for a passed-through stream whose keyframes aren't known: 6 s, or the
  /// longest keyframe gap of its first 30 s plus a quarter, up to [maxGridNs]. Reads with its own
  /// reader (a link's head is already in the shared link source, so nothing is fetched twice).
  static func nominalGridNs(url: URL, videoTrack: Int) -> Int64 {
    guard let reader = MediaReaders.open(url) else { return targetNs }
    (reader as? MediaTrackFiltering)?.trackFilter = [videoTrack]
    var keys: [Int64] = []
    var count = 0
    var lastNs: Int64 = 0
    while let p = reader.nextPacket(), count < 20_000 {
      count += 1
      guard p.track == videoTrack else { continue }
      lastNs = max(lastNs, p.ptsNs)
      if p.keyframe { keys.append(p.ptsNs) }
      if p.ptsNs > maxGridNs { break }
    }
    keys.sort()
    // One keyframe in the whole sample: the GOP is at least the sample.
    let gap = keys.count >= 2 ? zip(keys.dropFirst(), keys).map { $0 - $1 }.max() ?? 0 : max(lastNs, targetNs)
    return min(maxGridNs, max(targetNs, gap + gap / 4))
  }
  static let maxNs: Int64 = 10_000_000_000
  /// The longest GOP a pass-through video keeps whole (VOD; longer ones re-encode): a minute, and
  /// no more than [passThroughSegmentBytes] at the file's average bit rate, as a pass holds a whole
  /// segment twice (its frames, then the segment). And the target duration of an EVENT playlist
  /// (its GOPs are not known in advance).
  static let passThroughGopNs: Int64 = 60_000_000_000
  static let passThroughSegmentBytes: Int64 = 96 * 1024 * 1024
  static let eventSegmentNs: Int64 = 30_000_000_000
  /// Bytes of made segments kept.
  static let cacheBudget = 128 * 1024 * 1024
  /// How long a local file's scan may take before the playlists go out on the nominal grid.
  static let prescanBudget: TimeInterval = 6

  /// One configuration of the file: from [startNs] (a keyframe) to the next period.
  private struct Period {
    let startNs: Int64
    let video: MediaTrack
    var audio: [Int: MediaTrack]
    var firstKeyframe: MediaPacket?
    var probes: [Int: [MediaPacket]] = [:]
  }

  private let source: NativeHlsSource
  private let preferredAudio: Int?
  private let preferredSubtitle: String?
  /// What an earlier scan or packager found (a refined packager starts from it).
  private let known: NativeHlsScanResult?
  /// Called (on any thread, at most once) when the file turns out to change configuration where
  /// these playlists don't say so; the cast then swaps to a packager made from the result.
  public var onRefine: ((NativeHlsScanResult) -> Void)?

  // Set up by prepare() (then read-only).
  private var periods: [Period] = []
  /// The main video rendition and its init segment, per period.
  private var videos: [NativeHlsVideo] = []
  private var videoInits: [Data] = []
  /// The audio renditions (the first period's, which name the playlists) and, per period, the
  /// rendition of each track and its init segment.
  private var audios: [NativeHlsAudio] = []
  private var periodAudios: [[Int: NativeHlsAudio]] = []
  private var audioInits: [[Int: Data]] = []
  private var texts: [NativeHlsTextTrack] = []
  private var burns: [NativeHlsBurnTrack] = []
  private var index: NativeHlsIndex?
  private var durationNs: Int64 = 0
  private var keyframesNs: [Int64] = []
  /// Per period: whether keyframes may be followed by leading pictures that reference the GOP
  /// before (open GOPs): a re-encode then decodes that GOP too, so they come out whole.
  private var openGops: [Bool] = []
  /// The scan still running (or done), when the reader had no index or may change unseen.
  private var scan: NativeHlsScan?
  /// Whether the container can change configuration mid-stream (segments past a running scan then
  /// wait for it).
  private var mayChange = false
  /// The playlist NAME of each audio track and subtitle (unique within its kind; subtitles by
  /// their native id, burn-only picture subtitles included).
  public private(set) var audioNames: [Int: String] = [:]
  public private(set) var subtitleNames: [String: String] = [:]

  // Burn-in variants, made on first use (guarded by [variantLock]).
  private let variantLock = NSLock()
  private var burnVideos: [String: (videos: [NativeHlsVideo], burner: NativeHlsBurner, inits: [Data])] = [:]
  private var burnFailed: Set<String> = []
  private var burnVerdicts: [String: Bool] = [:]
  private var decodePaths: [Int: NativeVideoTranscoder.Decode?] = [:]

  // Production (guarded by [lock]).
  private let lock = NSCondition()
  private var cache: [String: (data: Data, segment: Int)] = [:]
  private var cacheBytes = 0
  private var producing: [Int: Set<String>] = [:]
  private var failed: Set<String> = []
  /// Segments that wait for a refined packager (a configuration change they can't show).
  private var deferred: Set<String> = []
  private var refineSent = false
  private var awaited: [String: Int] = [:]
  private var lastRequest: [String: Date] = [:]
  private var playhead = 0
  private var stopped = false

  // Work queue state.
  private let work = DispatchQueue(label: "dovo.hls.produce", qos: .userInitiated)
  private var reader: MediaReader?

  /// Who plays the stream (an AirPlay TV, or a browser of Share on Wi-Fi).
  let receiver: NativeHlsReceiver

  public init(source: NativeHlsSource, preferredAudio: Int?, preferredSubtitle: String?, known: NativeHlsScanResult? = nil,
       receiver: NativeHlsReceiver = .tv) {
    self.receiver = receiver
    self.source = source
    self.preferredAudio = preferredAudio
    self.preferredSubtitle = preferredSubtitle
    self.known = known
  }

  /// Containers whose readers may hand out a new configuration mid-stream.
  private static func mayChangeFormat(_ container: MediaContainer) -> Bool {
    [.mpegTs, .mpegPs, .ogg, .asf, .flv].contains(container)
  }

  /// Reads the index and stream headers and sets up the encoders (blocking: call off the main
  /// thread). False when the file can't be streamed (the phone then plays on).
  public func prepare() -> Bool {
    guard let reader = source.open() else { return false }
    let plan = source.plan
    let videoTrack = plan.videoTrack.number
    durationNs = reader.durationNs
    mayChange = Self.mayChangeFormat(reader.container)

    // Keyframes and configuration periods: known already, from the reader's own index, or from a
    // scan (given a few seconds on a local file).
    var keys: [Int64] = []
    var starts: [NativeHlsPeriodStart] = []
    var exact = false
    var growing = false
    if let known {
      keys = known.keyframesNs
      starts = known.periods
      durationNs = max(durationNs, known.endNs)
      exact = !keys.isEmpty && durationNs > 0
    } else {
      keys = (reader as? MediaKeyframeIndex)?.keyframeTimesNs(track: videoTrack) ?? []
      starts = (reader as? MediaFormatChangeIndex)?.formatChanges(videoTrack: videoTrack, audioTracks: plan.audios.map(\.track.number)) ?? []
      exact = !keys.isEmpty && durationNs > 0
      let local = source.url.isFileURL
      if !exact && durationNs <= 0 {
        // Unknown length: EVENT playlists that grow with the scan (even over a link).
        growing = true
      } else if local, !exact || Self.mayChangeFormat(reader.container) {
        let scan = NativeHlsScan.start(url: source.url, video: plan.videoTrack, audios: plan.audios.map(\.track))
        self.scan = scan
        if !exact, let done = scan.wait(timeout: Self.prescanBudget), !done.keyframesNs.isEmpty {
          keys = done.keyframesNs
          starts = done.periods
          durationNs = max(durationNs, done.endNs)
          exact = true
        }
      }
    }
    keyframesNs = keys

    // The periods: the file's first configuration, then each change.
    var periods = [Period(startNs: 0, video: plan.videoTrack,
                          audio: Dictionary(uniqueKeysWithValues: plan.audios.map { ($0.track.number, $0.track) }))]
    for s in starts.sorted(by: { $0.ns < $1.ns }) where s.ns > (periods.last?.startNs ?? 0) {
      let before = periods[periods.count - 1]
      periods.append(Period(startNs: s.ns, video: s.video ?? before.video, audio: before.audio.merging(s.audio) { $1 }))
    }
    for i in periods.indices { probe(&periods[i], first: i == 0, reader: reader, videoTrack: videoTrack) }
    self.periods = periods
    openGops = periods.map { p in p.firstKeyframe.map { NativeHlsVideo.opensGop(p.video, keyframe: $0.data) } ?? false }

    // Pass-through unless the TV can't decode a period's video or a GOP is too long to keep whole.
    var gopLimit = Self.passThroughGopNs
    if let bytes = source.byteCount, bytes > 0, durationNs > 0 {
      let bytesPerSecond = Double(bytes) / (Double(durationNs) / 1e9)
      gopLimit = min(gopLimit, max(Self.maxNs, Int64(Double(Self.passThroughSegmentBytes) / bytesPerSecond * 1e9)))
    } else {
      gopLimit = Self.eventSegmentNs // a link: its size (and so its bit rate) is unknown
    }
    let longGops = exact && Self.longestGapNs(keys, endNs: durationNs) > gopLimit
    var videos: [NativeHlsVideo] = []
    for (i, p) in periods.enumerated() {
      let transcode = longGops || !NativeHlsVideo.passesThrough(p.video, for: receiver)
      // A stream whose size is only in its pictures (MPEG-1/2 in a transport stream) is measured
      // on its first keyframe, so the encoder can start.
      // (The period keeps the configuration as the reader reports it, to tell real changes apart.)
      var track = p.video
      if transcode, track.width <= 0 || track.height <= 0, let key = p.firstKeyframe,
         let size = Self.pictureSize(track, keyframe: key) {
        (track.width, track.height) = size
      }
      guard let video = NativeHlsVideo(track: track, transcode: transcode, decode: transcode ? decoder(i) : nil,
                                       receiver: receiver) else {
        return false
      }
      videos.append(video)
    }
    let splits = videos.allSatisfy { $0.transcoder != nil }

    // The segment index.
    let periodStarts = periods.dropFirst().map(\.startNs)
    let index: NativeHlsIndex
    if exact {
      index = NativeHlsIndex(keyframes: keys, endNs: durationNs, splitAfterNs: splits ? Self.maxNs : gopLimit,
                             splitsIndependent: splits, periodStarts: periodStarts)
    } else if !growing {
      // Pass-through segments must start on keyframes: the grid is as wide as the stream's GOP
      // needs (sampled from its first half minute), so no window lacks one.
      let grid = splits ? Self.targetNs : Self.nominalGridNs(url: source.url, videoTrack: videoTrack)
      index = NativeHlsIndex(nominalEndNs: durationNs, periodStarts: periodStarts, splitsIndependent: splits,
                             gridNs: grid)
    } else {
      index = NativeHlsIndex(splitAfterNs: splits ? Self.maxNs : Self.eventSegmentNs, splitsIndependent: splits)
      let scan = NativeHlsScan.start(url: source.url, video: plan.videoTrack, audios: []) { ns in index.add(keyframe: ns) }
      scan.whenDone { result in index.finish(endNs: result?.endNs ?? 0) }
      self.scan = scan
    }

    // Audio: each period's rendition of each track (the same one while its configuration holds).
    var periodAudios: [[Int: NativeHlsAudio]] = []
    for (i, p) in periods.enumerated() {
      var map: [Int: NativeHlsAudio] = [:]
      for (track, _) in plan.audios {
        let number = track.number
        guard let config = p.audio[number] else { continue }
        if i > 0, let before = periodAudios[i - 1][number], NativeHlsScan.sameAudio(before.track, config) {
          map[number] = before
          continue
        }
        guard let format = NativeFormats.audio(config),
              let audio = NativeHlsAudio(track: config, format: format, probe: p.probes[number] ?? [],
                                         receiver: receiver) else { continue }
        map[number] = audio
      }
      periodAudios.append(map)
    }

    self.videos = videos
    self.periodAudios = periodAudios
    audios = plan.audios.compactMap { periodAudios.first?[$0.track.number] }
    texts = source.texts
    burns = source.burns
    self.index = index
    videoInits = videos.map { $0.initSegment() }
    audioInits = periodAudios.map { $0.mapValues { $0.initSegment() } }
    let audioEntries: [NameEntry] = audios.map {
      NameEntry(key: "\($0.track.number)", title: $0.track.name, language: $0.track.language,
                qualifier: NativeMediaNames.channels($0.track.channels))
    }
    audioNames = Self.names(audioEntries, fallback: "Audio").reduce(into: [Int: String]()) { $0[Int($1.key) ?? 0] = $1.value }
    let textIds = Set(texts.map(\.id))
    let subtitleEntries: [NameEntry] = texts.map {
      NameEntry(key: $0.id, title: $0.title, language: $0.language, qualifier: $0.isForced ? "Forced" : nil)
    } + burns.filter { !textIds.contains($0.id) }.map {
      NameEntry(key: $0.id, title: $0.title, language: $0.language, qualifier: nil)
    }
    subtitleNames = Self.names(subtitleEntries, fallback: "Subtitles")
    work.sync { self.reader = reader }

    // A scan still running: its keyframes place the nominal grid's segments; a change it finds
    // that these playlists don't know asks for a refined packager.
    if let scan, !growing {
      let knownStarts = Set(periodStarts)
      scan.whenDone { [weak self] result in
        guard let self else { return }
        if let result, result.periods.contains(where: { !knownStarts.contains($0.ns) }) {
          self.refine(with: result)
        } else {
          self.releaseDeferred()
        }
      }
    }
    return true
  }

  /// The picture size [keyframe] of [track] decodes to (software decoder, else VideoToolbox).
  private static func pictureSize(_ track: MediaTrack, keyframe: MediaPacket) -> (Int, Int)? {
    var decoder: NativeVideoDecoder? = NativeVideoDecoders.make(for: track)
    if decoder == nil, let format = NativeFormats.video(track) {
      decoder = NativeSnapshotVtDecoder(format: format, keyframePrefix: NativeFormats.mpegSequenceHeader(track))
    }
    guard let decoder else { return nil }
    let pictures = decoder.decode(keyframe.data, ptsNs: keyframe.ptsNs, dtsNs: nil, keyframe: true) + decoder.flush()
    guard let first = pictures.first else { return nil }
    let w = CVPixelBufferGetWidth(first.pixels), h = CVPixelBufferGetHeight(first.pixels)
    return w > 0 && h > 0 ? (w, h) : nil
  }

  /// The first keyframe and audio packets of [period] (stream headers, decoded formats).
  private func probe(_ period: inout Period, first: Bool, reader: MediaReader, videoTrack: Int) {
    let wanted = Set(period.audio.keys)
    reader.seek(toNs: period.startNs, videoTrack: videoTrack)
    var reads = 0
    let from = first ? Int64.min : period.startNs - 1_000_000
    while reads < 6000, let p = reader.nextPacket() {
      reads += 1
      guard p.ptsNs >= from else { continue }
      if p.track == videoTrack, p.keyframe, period.firstKeyframe == nil { period.firstKeyframe = p }
      if wanted.contains(p.track), period.probes[p.track, default: []].count < 48 { period.probes[p.track, default: []].append(p) }
      if period.firstKeyframe != nil && wanted.allSatisfy({ period.probes[$0]?.count ?? 0 >= 48 }) { break }
    }
  }

  /// Stops all work and lets go of the cache (blocked requests return nil).
  public func stop() {
    lock.lock()
    stopped = true
    cache.removeAll()
    cacheBytes = 0
    lock.broadcast()
    lock.unlock()
    index?.cancel()
    scan?.cancel()
    work.async { self.reader = nil }
  }

  /// Whether the receiver is likely to need a re-encode pass (for diagnostics).
  var transcodes: (video: Bool, audio: [Int]) {
    (videos.contains { $0.transcoder != nil }, audios.filter(\.isTranscoded).map(\.track.number))
  }

  /// What this packager knows of the file (for a refined one, and the harness).
  var knowledge: (keyframes: Int, periods: [Int64], nominal: Bool, scanning: Bool) {
    (keyframesNs.count, periods.dropFirst().map(\.startNs), index?.isNominal ?? false, scan.map { !$0.isDone } ?? false)
  }

  /// The longest stretch between two keyframes (or the last one and the end).
  private static func longestGapNs(_ keys: [Int64], endNs: Int64) -> Int64 {
    var longest: Int64 = 0
    var previous: Int64 = 0
    for k in keys + [endNs] where k > previous {
      longest = max(longest, k - previous)
      previous = k
    }
    return longest
  }

  /// Where re-encoded pictures of period [i] come from on this device: VideoToolbox when it decodes
  /// the period's first keyframe, else the engine's software decoder for the codec, else nowhere
  /// (asked once per period).
  private func decoder(_ i: Int) -> NativeVideoTranscoder.Decode? {
    variantLock.lock()
    defer { variantLock.unlock() }
    if let known = decodePaths[i] { return known }
    let track = periods[i].video
    let format = NativeFormats.video(track)
    var path: NativeVideoTranscoder.Decode?
    if let key = periods[i].firstKeyframe {
      if let format, NativeVideoTranscoder.hardwareDecodes(format, keyframe: key.data, ptsNs: key.ptsNs) {
        path = .hardware(format)
      } else if NativeVideoDecoders.handles(track) {
        path = .software { NativeVideoDecoders.make(for: track) }
      }
    } else if let format {
      // No keyframe to try (a damaged start): VideoToolbox, and a failed segment ends the cast.
      path = .hardware(format)
    }
    decodePaths[i] = .some(path)
    return path
  }

  // MARK: - Refinement

  /// Asks the cast (once) for a packager made from [result], and keeps the segments it would show
  /// wrong waiting until then.
  private func refine(with result: NativeHlsScanResult) {
    lock.lock()
    let first = !refineSent
    refineSent = true
    lock.unlock()
    if first { onRefine?(result) }
  }

  /// The scan found nothing new: segments held back for it are made after all.
  private func releaseDeferred() {
    lock.lock()
    deferred.removeAll()
    lock.broadcast()
    lock.unlock()
  }

  /// Whether segment range [range] may show a configuration these playlists don't know (waits for
  /// a running scan to get past it first).
  private func unknownChange(in range: NativeHlsIndex.Range) -> Bool {
    guard let scan, mayChange, !(index?.isGrowing ?? false) else { return false }
    let knownStarts = Set(periods.dropFirst().map(\.startNs))
    if !scan.isDone { scan.wait(past: range.endNs, timeout: 30) }
    if let done = scan.completed {
      return done.periods.contains { !knownStarts.contains($0.ns) && $0.ns < range.endNs }
    }
    return scan.changes(upTo: range.endNs).contains { !knownStarts.contains($0) }
  }

  // MARK: - Burn-in variants

  /// Whether subtitle [id] ("s<track>" embedded, "x<index>" a file) can be burnt in (its variant
  /// is made now if needed: blocking, call off the main thread).
  public func canBurn(_ id: String) -> Bool { burnVariant(id) != nil }

  /// Whether subtitle [id] is also a WebVTT rendition the TV shows itself.
  public func isTextRendition(_ id: String) -> Bool { isText(id) }

  /// Whether subtitle [id] has to be burnt into the picture (blocking: an embedded SSA/ASS track
  /// waits for the subtitle index, call off the main thread). Pictures always; SRT and teletext
  /// never (the TV draws them, the video passes through untouched); SSA/ASS when its styles or
  /// any event use more than WebVTT carries (NativeAssClassifier), decided once per track.
  public func needsBurnIn(_ id: String) -> Bool {
    guard let track = burns.first(where: { $0.id == id }) else { return true }
    switch track.kind {
    case .pgs, .vobsub, .dvb: return true
    case .srt, .teletext: return !isText(id)
    case .ass:
      guard isText(id) else { return true }
      if let known = track.sidecarNeedsBurn { return known }
      variantLock.lock()
      let decided = burnVerdicts[id]
      variantLock.unlock()
      if let decided { return decided }
      // Until the index is complete the events aren't all known: burn in to be safe.
      var verdict = true
      if let number = track.embedded, let index = source.subtitleIndex, index.wait(timeout: 20),
         let packets = index.packets(track: number) {
        verdict = NativeAssClassifier.needsBurnIn(header: source.assHeaders[number] ?? "", blocks: packets.map(\.data))
      }
      variantLock.lock()
      burnVerdicts[id] = verdict
      variantLock.unlock()
      return verdict
    }
  }

  private func burnVariant(_ id: String) -> (videos: [NativeHlsVideo], burner: NativeHlsBurner, inits: [Data])? {
    guard let track = burns.first(where: { $0.id == id }) else { return nil }
    variantLock.lock()
    if let made = burnVideos[id] {
      variantLock.unlock()
      return made
    }
    let refused = burnFailed.contains(id)
    variantLock.unlock()
    guard !refused else { return nil }
    let plan = source.plan
    // The same encoder settings as a re-encoded main video, one encoder per period; made outside
    // the lock (probe decodes, encoder starts, the subtitle's renderer), then kept by whoever
    // comes first.
    var made: [NativeHlsVideo] = []
    var ok = source.canvas(track) != nil
    if ok {
      for i in periods.indices {
        // Dolby Vision profile 5 stays Dolby Vision: its base layer decodes as plain HEVC.
        let track = periods[i].video
        let dolbyVision = NativeHlsVideo.isDolbyVision5(track)
        let decode = dolbyVision ? NativeFormats.video(track, baseLayer: true).map { .hardware($0) } : decoder(i)
        guard let decode, let video = NativeHlsVideo(track: track, transcode: true, decode: decode,
                                                     keepDolbyVision: dolbyVision) else {
          ok = false
          break
        }
        made.append(video)
      }
    }
    guard ok, let canvas = source.canvas(track) else {
      variantLock.lock()
      burnFailed.insert(id)
      variantLock.unlock()
      return nil
    }
    let burner = NativeHlsBurner(track: track, canvas: canvas, video: plan.videoTrack)
    let variant = (videos: made, burner: burner, inits: made.map { $0.initSegment() })
    variantLock.lock()
    defer { variantLock.unlock() }
    if let existing = burnVideos[id] { return existing }
    burnVideos[id] = variant
    return variant
  }

  private func isVideo(_ prefix: String) -> Bool { prefix == "v" || prefix.hasPrefix("p") }

  /// The video of rendition [prefix] ("v", or "p<subtitle id>" with that subtitle burnt in) in
  /// [period].
  private func videoVariant(_ prefix: String, period: Int) -> (video: NativeHlsVideo, burner: NativeHlsBurner?)? {
    if prefix == "v" { return period < videos.count ? (videos[period], nil) : nil }
    guard prefix.hasPrefix("p"), let made = burnVariant(String(prefix.dropFirst())), period < made.videos.count else { return nil }
    return (made.videos[period], made.burner)
  }

  /// Every period's video of rendition [prefix] (for the master playlist).
  private func videoVariants(_ prefix: String) -> [NativeHlsVideo] {
    if prefix == "v" { return videos }
    return burnVariant(String(prefix.dropFirst()))?.videos ?? []
  }

  // MARK: - Requests

  /// The response for [path] (relative to the stream's root), or nil (404).
  public func respond(_ path: String) -> Response? {
    let parts = path.split(separator: "/").map(String.init)
    if parts.count == 1 {
      let name = parts[0]
      guard name.hasSuffix(".m3u8") else { return nil }
      let stem = String(name.dropLast(5))
      if stem == "master" { return Response(body: Data(masterPlaylist(videoPrefix: "v").utf8), mime: Self.playlistMime) }
      if stem.hasPrefix("master-") {
        let prefix = String(stem.dropFirst(7))
        guard prefix.hasPrefix("p"), isRendition(prefix) else { return nil }
        return Response(body: Data(masterPlaylist(videoPrefix: prefix).utf8), mime: Self.playlistMime)
      }
      guard isRendition(stem), let text = mediaPlaylist(stem) else { return nil }
      return Response(body: Data(text.utf8), mime: Self.playlistMime)
    }
    guard parts.count == 2, isRendition(parts[0]) else { return nil }
    let prefix = parts[0], file = parts[1]
    if file.hasPrefix("init"), file.hasSuffix(".mp4") {
      // "init.mp4" is the first period's, "init-<k>.mp4" period k's.
      let middle = file.dropFirst(4).dropLast(4)
      let parsed: Int? = middle.isEmpty ? 0 : (middle.hasPrefix("-") ? Int(middle.dropFirst()) : nil)
      guard let period = parsed, period >= 0 else { return nil }
      if prefix == "v" {
        return period < videoInits.count ? Response(body: videoInits[period], mime: "video/mp4") : nil
      }
      if prefix.hasPrefix("p"), let made = burnVariant(String(prefix.dropFirst())) {
        return period < made.inits.count ? Response(body: made.inits[period], mime: "video/mp4") : nil
      }
      guard prefix.hasPrefix("a"), let number = Int(prefix.dropFirst()), period < audioInits.count,
            let data = audioInits[period][number] else { return nil }
      return Response(body: data, mime: "audio/mp4")
    }
    let text = isText(prefix)
    let ext = text ? ".vtt" : ".m4s"
    guard file.hasSuffix(ext), let n = Int(file.dropLast(ext.count)), n >= 0 else { return nil }
    if let sidecar = texts.first(where: { $0.id == prefix && $0.embedded == nil }) {
      // A subtitle file is in memory: no pass needed.
      guard let range = index?.range(n) else { return nil }
      return Response(body: Data(NativeHlsWebVtt.segment(sidecar.cues, startNs: range.startNs, endNs: range.endNs).utf8),
                      mime: "text/vtt")
    }
    guard let data = segment(prefix, n) else { return nil }
    let mime = isVideo(prefix) ? "video/mp4" : (text ? "text/vtt" : "audio/mp4")
    return Response(body: data, mime: mime)
  }

  static let playlistMime = "application/vnd.apple.mpegurl"

  private func isText(_ prefix: String) -> Bool { texts.contains { $0.id == prefix } }

  private func isRendition(_ prefix: String) -> Bool {
    if prefix == "v" || isText(prefix) { return true }
    if prefix.hasPrefix("p") { return burnVariant(String(prefix.dropFirst())) != nil }
    guard prefix.hasPrefix("a"), let number = Int(prefix.dropFirst()) else { return false }
    return audios.contains { $0.track.number == number }
  }

  // MARK: - Playlists

  /// A master playlist whose variant plays video rendition [videoPrefix].
  private func masterPlaylist(videoPrefix: String) -> String {
    let variants = videoVariants(videoPrefix)
    guard let video = variants.first else { return "#EXTM3U\n" }
    var lines = ["#EXTM3U", "#EXT-X-VERSION:7"]
    // Every segment starts decodable for good only when the index is complete or splits re-encode.
    if let index, index.snapshot().independent, index.isVod || index.splitsIndependent {
      lines.append("#EXT-X-INDEPENDENT-SEGMENTS")
    }
    // Audio renditions, one group per codec (a variant's CODECS names every codec it may play,
    // later periods' too).
    var groups: [String: [NativeHlsAudio]] = [:]
    for audio in audios { groups[audio.codecs, default: []].append(audio) }
    var laterAudioCodecs: [String: Set<String>] = [:]
    for (codec, members) in groups {
      for audio in members {
        for period in periodAudios.dropFirst() {
          if let other = period[audio.track.number], other.codecs != codec { laterAudioCodecs[codec, default: []].insert(other.codecs) }
        }
      }
    }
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
    // Text subtitles (none is on by default under a burnt-in subtitle).
    let burning = videoPrefix != "v"
    for track in texts {
      var attributes = ["TYPE=SUBTITLES", "GROUP-ID=\"subs\"", "NAME=\"\(subtitleNames[track.id] ?? "Subtitles")\""]
      if let language = Self.language(track.language) { attributes.append("LANGUAGE=\"\(language)\"") }
      attributes.append("DEFAULT=\(!burning && track.id == preferredSubtitle ? "YES" : "NO")")
      attributes.append("AUTOSELECT=YES")
      attributes.append("FORCED=\(track.isForced ? "YES" : "NO")")
      attributes.append("URI=\"\(track.id).m3u8\"")
      lines.append("#EXT-X-MEDIA:" + attributes.joined(separator: ","))
    }
    var videoCodecs: [String] = []
    for v in variants where !videoCodecs.contains(v.codecs) { videoCodecs.append(v.codecs) }
    let width = variants.map { Int($0.displaySize.width) }.max() ?? Int(video.displaySize.width)
    let height = variants.map { Int($0.displaySize.height) }.max() ?? Int(video.displaySize.height)
    let durationS = max(1, Double(index?.endNsValue ?? durationNs) / 1e9)
    var average = source.byteCount.map { Int(Double($0) * 8 / durationS) } ?? 20_000_000
    if video.transcoder != nil { average = max(average / 2, 4_000_000) }
    // The default audio's group comes first, so the TV starts on it.
    let ordered = groupNames.sorted { a, b in
      (groups[a]?.contains { $0.track.number == defaultAudio } ?? false) && !(groups[b]?.contains { $0.track.number == defaultAudio } ?? false)
    }
    for codec in ordered.isEmpty ? [""] : ordered {
      var attributes = ["BANDWIDTH=\(average * 2)", "AVERAGE-BANDWIDTH=\(average)"]
      let audioCodecs = codec.isEmpty ? [] : [codec] + (laterAudioCodecs[codec].map { $0.sorted() } ?? [])
      attributes.append("CODECS=\"\((videoCodecs + audioCodecs).joined(separator: ","))\"")
      if let supplemental = video.supplementalCodecs { attributes.append("SUPPLEMENTAL-CODECS=\"\(supplemental)\"") }
      attributes.append("RESOLUTION=\(width)x\(height)")
      attributes.append(String(format: "FRAME-RATE=%.3f", video.frameRate))
      attributes.append("VIDEO-RANGE=\(video.videoRange)")
      if !codec.isEmpty { attributes.append("AUDIO=\"a-\(Self.token(codec))\"") }
      if !texts.isEmpty { attributes.append("SUBTITLES=\"subs\"") }
      attributes.append("CLOSED-CAPTIONS=NONE")
      lines.append("#EXT-X-STREAM-INF:" + attributes.joined(separator: ","))
      lines.append("\(videoPrefix).m3u8")
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private func mediaPlaylist(_ prefix: String) -> String? {
    guard let index else { return nil }
    let snapshot = index.snapshot()
    var lines = ["#EXTM3U", "#EXT-X-VERSION:7"]
    let durations = snapshot.durationsNs.map { Double($0) / 1e9 }
    // EXTINF rounded to the nearest second may not exceed the target (RFC 8216 §4.3.3.1); an
    // EVENT playlist's target can't change, so it covers the longest segment it may list.
    let target = snapshot.isVod ? max(1, Int((durations.max() ?? 6).rounded(.up))) : Int(index.splitAfterNs / 1_000_000_000) + 1
    lines.append("#EXT-X-TARGETDURATION:\(target)")
    lines.append("#EXT-X-MEDIA-SEQUENCE:0")
    lines.append("#EXT-X-PLAYLIST-TYPE:\(snapshot.isVod ? "VOD" : "EVENT")")
    if snapshot.independent { lines.append("#EXT-X-INDEPENDENT-SEGMENTS") }
    let ext = isText(prefix) ? "vtt" : "m4s"
    if ext == "m4s" { lines.append("#EXT-X-MAP:URI=\"\(prefix)/init.mp4\"") }
    for (n, seconds) in durations.enumerated() {
      // A new configuration: the same discontinuity in every rendition, and its own init segment.
      let period = n < snapshot.periods.count ? snapshot.periods[n] : 0
      if n > 0, n < snapshot.periods.count, period != snapshot.periods[n - 1] {
        lines.append("#EXT-X-DISCONTINUITY")
        if ext == "m4s" { lines.append("#EXT-X-MAP:URI=\"\(prefix)/init\(period == 0 ? "" : "-\(period)").mp4\"") }
      }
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

  private struct NameEntry {
    let key: String
    let title: String?
    let language: String?
    let qualifier: String?
  }

  /// Readable, unique NAMEs by key: resolved language first (disambiguated by non-title signals
  /// or numbering when repeated), else title, else [fallback] and a number.
  private static func names(_ tracks: [NameEntry], fallback: String) -> [String: String] {
    var baseNames: [String] = []
    var baseCounts: [String: Int] = [:]
    for (i, track) in tracks.enumerated() {
      let base: String
      if let localized = NativeMediaNames.localizedLanguage(track.language) {
        base = localized
      } else if let langCode = language(track.language)?.uppercased(), !langCode.isEmpty {
        base = langCode
      } else if let title = track.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
        base = title
      } else {
        base = "\(fallback) \(i + 1)"
      }
      baseNames.append(base)
      baseCounts[base, default: 0] += 1
    }

    var out: [String: String] = [:]
    var used: Set<String> = []
    for (i, track) in tracks.enumerated() {
      var name = baseNames[i]
      if (baseCounts[name] ?? 0) > 1, let q = track.qualifier, !q.isEmpty {
        name = "\(name) · \(q)"
      }
      name = name.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
      if used.contains(name) {
        var n = 2
        while used.contains("\(name) \(n)") { n += 1 }
        name = "\(name) \(n)"
      }
      used.insert(name)
      out[track.key] = name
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
    let hadVideo = lastRequest.keys.contains(where: isVideo)
    lastRequest[prefix] = Date()
    if isVideo(prefix) || !hadVideo { playhead = n }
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
      // Held back for a refined packager: wait (the cast swaps to it, or the scan clears it).
      if !deferred.contains(key), producing[n]?.contains(prefix) != true { enqueue(n, demanded: prefix) }
      if !lock.wait(until: deadline) { return nil }
    }
    return nil
  }

  /// The renditions a pass makes: the one asked for, the video variant the TV plays (the one asked
  /// for last), and the other renditions asked for lately (lock held).
  private func activePrefixes(including prefix: String?) -> Set<String> {
    var out: Set<String> = []
    if let prefix { out.insert(prefix) }
    if !out.contains(where: isVideo) {
      let latest = lastRequest.filter { isVideo($0.key) }.max { $0.value < $1.value }?.key
      out.insert(latest ?? "v")
    }
    let recent = Date().addingTimeInterval(-20)
    var hasAudio = out.contains { $0.hasPrefix("a") }
    for (p, at) in lastRequest where at > recent && !isVideo(p) && !texts.contains(where: { $0.id == p && $0.embedded == nil }) {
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
    let wanted = activePrefixes(including: demanded).filter {
      cache["\($0)/\(n)"] == nil && producing[n]?.contains($0) != true && !deferred.contains("\($0)/\(n)")
    }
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
    var hold = false
    if !skip, let reader, let index, let range = index.range(n) {
      if unknownChange(in: range) {
        // A configuration these playlists don't know: wait for the refined packager.
        hold = true
      } else {
        resolve(n, reader: reader)
        let result = produce(n, prefixes, reader: reader)
        made = result.made
        if let discovered = result.discovered {
          hold = true
          refine(with: discovered)
        }
      }
    }
    lock.lock()
    producing[n]?.subtract(prefixes)
    if producing[n]?.isEmpty == true { producing[n] = nil }
    if !skip {
      for p in prefixes {
        let key = "\(p)/\(n)"
        if hold {
          deferred.insert(key)
        } else if let data = made[key] {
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

  // MARK: - Nominal grid

  /// Places segment [n]'s start and the next one's on the nominal grid: the first keyframe inside
  /// each 6 s step (from the scan when it got there, else by reading that stretch), or the step's
  /// own time when it holds none (work queue).
  private func resolve(_ n: Int, reader: MediaReader) {
    guard let index, index.isNominal else { return }
    let videoTrack = source.plan.videoTrack.number
    for j in [n, n + 1] where !index.isResolved(j) {
      guard let span = index.nominalSpan(j) else { continue }
      if let known = scan?.firstKeyframe(in: span.startNs, span.endNs) {
        index.resolve(j, keyframeNs: known)
        continue
      }
      reader.seek(toNs: span.startNs, videoTrack: videoTrack)
      var found: Int64?
      var reads = 0
      // Every frame decoded before a keyframe shows before it: once a frame at or past the step's
      // end is read, no keyframe inside the step can follow.
      while reads < 200_000, let p = reader.nextPacket() {
        reads += 1
        guard p.track == videoTrack else { continue }
        if p.keyframe, p.ptsNs >= span.startNs, p.ptsNs < span.endNs, found.map({ p.ptsNs < $0 }) ?? true { found = p.ptsNs }
        if p.ptsNs >= span.endNs { break }
      }
      index.resolve(j, keyframeNs: found)
    }
  }

  // MARK: - One pass

  private func produce(_ n: Int, _ prefixes: Set<String>, reader: MediaReader) -> (made: [String: Data], discovered: NativeHlsScanResult?) {
    guard let index, let range = index.range(n) else { return ([:], nil) }
    let plan = source.plan
    let videoTrack = plan.videoTrack.number
    let period = min(range.period, periods.count - 1)
    let config = periods[period]
    let videoWork = prefixes.filter(isVideo).compactMap { p in
      videoVariant(p, period: period).map { (prefix: p, video: $0.video, burner: $0.burner) }
    }
    let wantsVideo = !videoWork.isEmpty
    let decodesLead = videoWork.contains { $0.video.transcoder != nil }
    let audioWork = audios.filter { prefixes.contains("a\($0.track.number)") }
    let textWork = texts.filter { $0.embedded != nil && prefixes.contains($0.id) }
    let burnNumbers = Set(videoWork.compactMap { $0.burner?.track.embedded })
    let windows = Dictionary(uniqueKeysWithValues: audioWork.map {
      ($0.track.number, (periodAudios[period][$0.track.number] ?? $0).readWindow(startNs: range.startNs, endNs: range.endNs))
    })
    // Start at the keyframe that opens this segment's GOP (a re-encode of an open-GOP stream: the
    // one before, whose pictures its leading ones reference, when it is of the same period), early
    // enough for every audio window and for the subtitles shown at its start.
    var keyStart = (index: range.keyStartIndex, ns: range.keyStartNs)
    if decodesLead, openGops[period], let earlier = index.keyframeBoundary(before: range.keyStartIndex),
       index.period(ofBoundary: earlier.index) == period {
      keyStart = earlier
    }
    var from = range.nominal ? range.videoStartNs : keyStart.ns
    for (_, w) in windows { from = min(from, w.from) }
    if !textWork.isEmpty {
      from = min(from, range.startNs - (textWork.contains(where: \.untilNext) ? NativeHlsBurner.leadNs : 2_000_000_000))
    }
    if !burnNumbers.isEmpty { from = min(from, range.startNs - NativeHlsBurner.leadNs) }
    reader.seek(toNs: max(0, from - 100_000_000), videoTrack: videoTrack)

    var walker = NativeHlsVideoWalker(index: index, target: n, keyStart: keyStart.index)
    var frames: [NativeHlsVideoFrame] = []
    var audioPackets: [Int: [MkvPacket]] = [:]
    var textPackets: [Int: [MkvPacket]] = [:]
    var burnPackets: [Int: [MkvPacket]] = [:]
    var audioDone = Set<Int>()
    let textNumbers = Set(textWork.compactMap(\.embedded))
    let untilNextNumbers = Set(textWork.filter(\.untilNext).compactMap(\.embedded))
    let waitsForSubtitles = !textNumbers.isEmpty || !burnNumbers.isEmpty
    // Configurations the reader announces during the pass: audio of another configuration than
    // this period's is left out; video of one inside the segment is a change nobody knew of.
    var announcedAudio: [Int: MediaTrack] = [:]
    var discovered: NativeHlsPeriodStart?
    var reads = 0
    while let p = reader.nextPacket() {
      reads += 1
      if p.track == videoTrack {
        let place = walker.place(p)
        if let format = p.format, place == .inside, p.ptsNs >= range.startNs, discovered == nil,
           !NativeHlsScan.sameStream(format, config.video) {
          discovered = NativeHlsPeriodStart(ns: p.ptsNs, video: format, audio: announcedAudio)
        }
        switch place {
        case .before: break
        case .inside:
          frames.append(NativeHlsVideoFrame(data: p.data, ptsNs: p.ptsNs, keyframe: p.keyframe, encode: true))
        case .lead:
          // A re-encode needs the GOP's earlier frames to decode from; they aren't sent.
          if decodesLead {
            frames.append(NativeHlsVideoFrame(data: p.data, ptsNs: p.ptsNs, keyframe: p.keyframe, encode: false))
          }
        case .after: break
        }
      } else if let w = windows[p.track] {
        if let format = p.format { announcedAudio[p.track] = format }
        let other = announcedAudio[p.track].map { a in config.audio[p.track].map { !NativeHlsScan.sameAudio($0, a) } ?? true } ?? false
        if p.ptsNs > w.to {
          audioDone.insert(p.track)
        } else if p.ptsNs >= w.from, !other {
          audioPackets[p.track, default: []].append(p)
        }
      } else if textNumbers.contains(p.track) {
        // Teletext keeps every page from the lead on (the next page ends the one before).
        let end = p.ptsNs + (p.durationNs ?? 2_000_000_000)
        if p.ptsNs < range.endNs && (end > range.startNs || untilNextNumbers.contains(p.track)) {
          textPackets[p.track, default: []].append(p)
        }
      } else if burnNumbers.contains(p.track) {
        if p.ptsNs < range.endNs && p.ptsNs >= range.startNs - NativeHlsBurner.leadNs { burnPackets[p.track, default: []].append(p) }
      }
      let videoDone = walker.isDone || !wantsVideo && walker.isPast(range.endNs)
      if videoDone && audioDone.count == windows.count && (!waitsForSubtitles || p.ptsNs > range.endNs) { break }
      // A packet far past the segment ends the pass whatever is missing (a damaged index).
      if p.ptsNs > range.endNs + 5_000_000_000 || reads > 400_000 { break }
    }
    if let discovered {
      // What is known, plus the change just met: the cast swaps to a packager made from it.
      var result = scan?.completed ?? NativeHlsScanResult(keyframesNs: keyframesNs, periods: [], endNs: durationNs)
      result.periods = periods.dropFirst().map { NativeHlsPeriodStart(ns: $0.startNs, video: $0.video, audio: $0.audio) }
      result.periods.append(discovered)
      result.periods.sort { $0.ns < $1.ns }
      return ([:], result)
    }

    var out: [String: Data] = [:]
    for job in videoWork {
      let overlay = job.burner.map { $0.overlay($0.track.embedded.flatMap { burnPackets[$0] } ?? []) }
      if let data = videoSegment(n, frames: frames, range: range, video: job.video, overlay: overlay) {
        out["\(job.prefix)/\(n)"] = data
      }
    }
    for audio in audioWork {
      let rendition = periodAudios[period][audio.track.number]
      let samples = rendition?.samples(audioPackets[audio.track.number] ?? [], startNs: range.startNs, endNs: range.endNs) ?? []
      // Silence (no packets in this span) is an empty segment the TV skips over.
      out["a\(audio.track.number)/\(n)"] = samples.isEmpty ? Data() : NativeFmp4.mediaSegment(sequence: n + 1, samples: samples)
    }
    for track in textWork {
      guard let number = track.embedded else { continue }
      // An indexed track has every event shown in the segment, however early it started.
      let packets = source.subtitleIndex?.packets(track: number, overlapping: range.startNs, range.endNs,
                                                  defaultNs: 2_000_000_000) ?? textPackets[number] ?? []
      out["\(track.id)/\(n)"] = Data(NativeHlsWebVtt.segment(packets, ass: track.ass, untilNext: track.untilNext,
                                                             startNs: range.startNs, endNs: range.endNs).utf8)
    }
    return (out, nil)
  }

  /// Video timing: decode times spread evenly over the segment's span (exact at both ends, so
  /// separately made segments join), each frame's presentation time kept; everything sits
  /// [reorderNs] later in decode time so B-frames keep positive composition offsets.
  private func videoSegment(_ n: Int, frames: [NativeHlsVideoFrame], range: NativeHlsIndex.Range,
                            video: NativeHlsVideo, overlay: NativeVideoTranscoder.Overlay?) -> Data? {
    var coded: [(data: Data, ptsNs: Int64, keyframe: Bool)]
    var leading: [Int] = []
    if let transcoder = video.transcoder {
      guard let encoded = transcoder.transcode(frames, overlay: overlay) else { return nil }
      coded = encoded.map { ($0.data, $0.ptsNs, $0.keyframe) }
    } else {
      coded = frames.filter(\.encode).map { ($0.data, $0.ptsNs, $0.keyframe) }
      leading = video.leading(coded)
    }
    guard !coded.isEmpty else { return nil }
    let reorderNs = video.frameNs * 4
    func ticks(_ ns: Int64) -> Int64 { (ns + NativeHlsTimeline.offsetNs) * 9 / 100_000 }
    // Decode times span where this segment's video starts and where the next one's does (on the
    // nominal grid those are keyframes, not the 6 s steps).
    let first = ticks(range.videoStartNs - reorderNs)
    let span = max(1, ticks(range.videoEndNs) - ticks(range.videoStartNs))
    let count = Int64(coded.count)
    var samples: [Fmp4Sample] = []
    samples.reserveCapacity(coded.count)
    for (i, frame) in coded.enumerated() {
      let dts = first + Int64(i) * span / count
      let next = first + Int64(i + 1) * span / count
      samples.append(Fmp4Sample(data: frame.data, dts: dts, duration: Int(next - dts),
                                compositionOffset: Int(ticks(frame.ptsNs) - dts), keyframe: frame.keyframe,
                                leading: i < leading.count ? leading[i] : 0))
    }
    return NativeFmp4.mediaSegment(sequence: n + 1, samples: samples)
  }
}

// MARK: - Index

/// Segment boundaries: each segment starts at a keyframe, or (inside a GOP longer than
/// [splitAfterNs]) at a split. On the nominal grid the boundaries sit every 6 s and each is placed
/// on the first keyframe in its step once known (`resolve`); the playlist keeps the grid times.
/// Configuration changes (`periodStarts`) are always keyframe boundaries.
final class NativeHlsIndex {
  struct Boundary {
    /// Where the segment's video starts (a keyframe, or a split).
    var ns: Int64
    var keyframe: Bool
    /// The playlist's time for the boundary (the grid time on the nominal grid, else [ns]).
    var nominalNs: Int64
    var resolved: Bool
  }

  struct Range {
    /// The segment's span on the playlist (and for its audio and subtitles).
    let startNs: Int64
    let endNs: Int64
    /// Where its video starts and the next segment's does.
    let videoStartNs: Int64
    let videoEndNs: Int64
    /// The boundary whose keyframe opens this segment's GOP, and its time.
    let keyStartIndex: Int
    let keyStartNs: Int64
    /// The configuration period it belongs to.
    let period: Int
    /// Whether it is on the nominal grid.
    let nominal: Bool
  }

  struct Snapshot {
    let durationsNs: [Int64]
    let complete: Bool
    let isVod: Bool
    let independent: Bool
    /// The period of each segment.
    let periods: [Int]
  }

  private let lock = NSLock()
  private var starts: [Boundary] = [Boundary(ns: 0, keyframe: true, nominalNs: 0, resolved: true)]
  private var pending: Int64?
  private var endNs: Int64?
  private var cancelled = false
  private let periodStarts: [Int64]
  let isVod: Bool
  let isNominal: Bool
  var isGrowing: Bool { !isVod }
  /// The longest stretch without a boundary: a GOP longer than this is split.
  let splitAfterNs: Int64
  /// Whether a split segment still starts decodable (re-encoded video starts each on an IDR).
  let splitsIndependent: Bool

  /// A complete index from a keyframe list, with a boundary at every period start.
  public init(keyframes: [Int64], endNs: Int64, splitAfterNs: Int64, splitsIndependent: Bool, periodStarts: [Int64] = []) {
    isVod = true
    isNominal = false
    self.periodStarts = periodStarts.sorted()
    self.splitAfterNs = max(splitAfterNs, NativeHlsPackager.maxNs)
    self.splitsIndependent = splitsIndependent
    let forced = Set(periodStarts)
    for k in Set(keyframes + periodStarts).sorted() { consider(k, forced: forced.contains(k)) }
    close(endNs)
  }

  /// A VOD index on a nominal grid ([gridNs], 6 s by default) up to [nominalEndNs], with a keyframe boundary at every
  /// period start. Re-encoded video splits at the grid times as they are; passed-through video
  /// places each boundary on a keyframe once `resolve` knows it.
  public init(nominalEndNs end: Int64, periodStarts: [Int64], splitsIndependent: Bool,
       gridNs: Int64 = NativeHlsPackager.targetNs) {
    isVod = true
    isNominal = true
    self.periodStarts = periodStarts.sorted()
    splitAfterNs = NativeHlsPackager.maxNs
    self.splitsIndependent = splitsIndependent
    var points: [Boundary] = []
    var t = gridNs
    while t < end - 1_000_000_000 {
      if !periodStarts.contains(where: { abs($0 - t) < 1_000_000_000 }) {
        points.append(Boundary(ns: t, keyframe: false, nominalNs: t, resolved: splitsIndependent))
      }
      t += gridNs
    }
    for p in periodStarts where p > 0 && p < end { points.append(Boundary(ns: p, keyframe: true, nominalNs: p, resolved: true)) }
    starts += points.sorted { $0.nominalNs < $1.nominalNs }
    endNs = max(end, (starts.last?.nominalNs ?? 0) + 1_000_000)
  }

  /// An index that grows as keyframes are found.
  public init(splitAfterNs: Int64, splitsIndependent: Bool) {
    isVod = false
    isNominal = false
    periodStarts = []
    self.splitAfterNs = max(splitAfterNs, NativeHlsPackager.maxNs)
    self.splitsIndependent = splitsIndependent
  }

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
    consider(ns, forced: false)
    lock.unlock()
  }

  func finish(endNs: Int64) {
    lock.lock()
    close(endNs)
    lock.unlock()
  }

  // Lock held (or during init).
  private func consider(_ k: Int64, forced: Bool) {
    guard let current = starts.last?.ns, k > current else { return }
    var cur = current
    // Over 10 s since the last boundary: cut at the keyframe before this one if there is one.
    if k - cur > NativeHlsPackager.maxNs, let p = pending, p > cur {
      starts.append(Boundary(ns: p, keyframe: true, nominalNs: p, resolved: true))
      cur = p
      pending = nil
    }
    while k - cur > splitAfterNs {
      cur += NativeHlsPackager.targetNs
      starts.append(Boundary(ns: cur, keyframe: false, nominalNs: cur, resolved: true))
    }
    if forced || k - cur >= NativeHlsPackager.targetNs {
      starts.append(Boundary(ns: k, keyframe: true, nominalNs: k, resolved: true))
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
      starts.append(Boundary(ns: p, keyframe: true, nominalNs: p, resolved: true))
      cur = p
    }
    while final - cur > splitAfterNs {
      cur += NativeHlsPackager.targetNs
      starts.append(Boundary(ns: cur, keyframe: false, nominalNs: cur, resolved: true))
    }
    // A last sliver under a second joins the segment before it (VOD only: an EVENT playlist
    // has already listed that segment), unless it starts a period.
    if isVod, starts.count > 1, final - cur < 1_000_000_000, !periodStarts.contains(cur) {
      starts.removeLast()
      final = max(final, cur)
    }
    endNs = final
  }

  /// The period of boundary [i] (lock held or not needed: period starts never change).
  private func periodOf(_ ns: Int64) -> Int {
    var count = 0
    for p in periodStarts where p <= ns + 1_000_000 { count += 1 }
    return count
  }

  func period(ofBoundary i: Int) -> Int {
    lock.lock()
    defer { lock.unlock() }
    guard i >= 0, i < starts.count else { return 0 }
    return periodOf(starts[i].nominalNs)
  }

  /// The segments listed so far (all of them once complete).
  func snapshot() -> Snapshot {
    lock.lock()
    defer { lock.unlock() }
    var bounds = starts.map(\.nominalNs)
    if let endNs { bounds.append(endNs) }
    let durations = zip(bounds.dropFirst(), bounds).map { $0 - $1 }
    // On the nominal grid with video passed through, a segment may start inside a GOP.
    let independent = splitsIndependent || (!isNominal && starts.allSatisfy(\.keyframe))
    return Snapshot(durationsNs: durations, complete: endNs != nil, isVod: isVod, independent: independent,
                    periods: starts.prefix(durations.count).map { periodOf($0.nominalNs) })
  }

  func range(_ n: Int) -> Range? {
    lock.lock()
    defer { lock.unlock() }
    guard n >= 0, n < starts.count else { return nil }
    let end: Int64
    let videoEnd: Int64
    if n + 1 < starts.count {
      end = starts[n + 1].nominalNs
      videoEnd = starts[n + 1].ns
    } else if let endNs {
      end = endNs
      videoEnd = endNs
    } else {
      return nil
    }
    var key = n
    while key > 0 && !starts[key].keyframe { key -= 1 }
    return Range(startNs: starts[n].nominalNs, endNs: end, videoStartNs: starts[n].ns, videoEndNs: videoEnd,
                 keyStartIndex: key, keyStartNs: starts[key].ns, period: periodOf(starts[n].nominalNs), nominal: isNominal)
  }

  /// The last keyframe boundary before boundary [i], and its time.
  func keyframeBoundary(before i: Int) -> (index: Int, ns: Int64)? {
    lock.lock()
    defer { lock.unlock() }
    var k = min(i, starts.count) - 1
    while k >= 0 && !starts[k].keyframe { k -= 1 }
    return k >= 0 ? (k, starts[k].ns) : nil
  }

  /// The boundaries (for the video walker).
  func boundaries() -> [Boundary] {
    lock.lock()
    defer { lock.unlock() }
    return starts
  }

  // MARK: Nominal grid

  func isResolved(_ i: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return i < 0 || i >= starts.count || starts[i].resolved
  }

  /// The grid step of boundary [i]: from its time to the next boundary's.
  func nominalSpan(_ i: Int) -> (startNs: Int64, endNs: Int64)? {
    lock.lock()
    defer { lock.unlock() }
    guard i >= 0, i < starts.count else { return nil }
    let end = i + 1 < starts.count ? starts[i + 1].nominalNs : (endNs ?? starts[i].nominalNs + NativeHlsPackager.targetNs)
    return (starts[i].nominalNs, end)
  }

  /// Places boundary [i] on [keyframeNs] (nil: the step holds no keyframe, a split at its time).
  func resolve(_ i: Int, keyframeNs: Int64?) {
    lock.lock()
    defer { lock.unlock() }
    guard i > 0, i < starts.count, !starts[i].resolved else { return }
    if let keyframeNs {
      starts[i].ns = keyframeNs
      starts[i].keyframe = true
    }
    starts[i].resolved = true
  }
}

/// Assigns video frames, in storage order from a GOP's keyframe, to segments: a keyframe at a
/// boundary opens its segment; inside a split GOP the first frame at or past a split opens the next.
/// Every pass walks the same way, so neighbouring segments share no frame and miss none.
///
/// On the nominal grid the pass may start at any keyframe before the segment: the first keyframe
/// read belongs to the boundary whose time it has reached. And should a reader not flag a keyframe
/// its index lists (the two disagree), a frame half a second past the boundary still opens the
/// segment, so no segment ever swallows the next.
struct NativeHlsVideoWalker {
  enum Place { case before, lead, inside, after }

  private let starts: [NativeHlsIndex.Boundary]
  private let target: Int
  private let keyStart: Int
  private let nominal: Bool
  private var current: Int?
  private var lastPts: Int64 = .min
  private static let tolerance: Int64 = 1_000_000
  private static let missedKeyframeNs: Int64 = 500_000_000

  public init(index: NativeHlsIndex, target: Int, keyStart: Int) {
    starts = index.boundaries()
    self.target = target
    self.keyStart = keyStart
    nominal = index.isNominal
  }

  var isDone: Bool { (current ?? -1) > target }

  func isPast(_ ns: Int64) -> Bool { lastPts >= ns }

  mutating func place(_ p: MkvPacket) -> Place {
    lastPts = max(lastPts, p.ptsNs)
    guard var cur = current else {
      guard p.keyframe else { return .before }
      if nominal {
        // The boundary whose time this keyframe has reached (up to the one after the target).
        var j = 0
        while j + 1 < min(starts.count, target + 2) && p.ptsNs >= starts[j + 1].ns - Self.tolerance { j += 1 }
        current = j
        return advance(p)
      }
      // The pass starts at the keyframe opening the GOP (the file's first keyframe for segment 0).
      guard keyStart == 0 || p.ptsNs >= starts[keyStart].ns - Self.tolerance else { return .before }
      current = keyStart
      return advance(p)
    }
    if p.keyframe {
      while cur + 1 < starts.count && p.ptsNs >= starts[cur + 1].ns - Self.tolerance { cur += 1 }
    } else {
      while cur + 1 < starts.count,
            !starts[cur + 1].keyframe && p.ptsNs >= starts[cur + 1].ns
              || starts[cur + 1].keyframe && p.ptsNs >= starts[cur + 1].ns + Self.missedKeyframeNs {
        cur += 1
      }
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

/// Text subtitles as WebVTT segments on the HLS timeline.
///
/// Timing (RFC 8216 §3.5, and its second edition for fMP4 media): every segment's header maps its
/// cue times to the media timeline with X-TIMESTAMP-MAP, whose MPEGTS is a 90 kHz media time even
/// when the other renditions are fMP4. Cue times here are file times (LOCAL 0 = file time 0) and
/// the fMP4 renditions present file time t at t + NativeHlsTimeline.offsetNs (video at 90 kHz,
/// audio at its rate, no edit lists), so MPEGTS is that offset in 90 kHz ticks. The values stay far
/// below 2^33, so no MPEG-2 wrap applies. Apple's receivers take WebVTT for HLS subtitles as text
/// segments, not as ISO/IEC 14496-30 `wvtt` samples in fMP4, so no `wvtt` boxes are written.
///
/// Text: SRT keeps italic, bold and underline; SSA/ASS keeps the same from its override tags and
/// drops the rest of its styling. Markup characters are escaped (so "-->" can't end a cue early)
/// and blank lines inside a cue, which would end it, are dropped.
enum NativeHlsWebVtt {
  private static var header: String {
    "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:\(NativeHlsTimeline.offsetNs * 9 / 100_000),LOCAL:00:00:00.000\n\n"
  }

  /// A segment from an embedded track's packets. [untilNext] (teletext): each cue also ends where
  /// the next packet starts, and only cues overlapping [startNs, endNs) are kept.
  static func segment(_ packets: [MkvPacket], ass: Bool, untilNext: Bool = false, startNs: Int64 = .min,
                      endNs: Int64 = .max) -> String {
    var cues: [(start: Int64, end: Int64, text: String)] = []
    let ordered = untilNext ? packets.sorted { $0.ptsNs < $1.ptsNs } : packets
    for (i, p) in ordered.enumerated() {
      guard let raw = String(data: p.data, encoding: .utf8) else { continue }
      var end = p.ptsNs + (p.durationNs ?? 2_000_000_000)
      if untilNext {
        if i + 1 < ordered.count { end = min(end, ordered[i + 1].ptsNs) }
        guard end > startNs, p.ptsNs < endNs else { continue }
      }
      cues.append((p.ptsNs, end, ass ? assText(eventText(raw)) : srtText(raw)))
    }
    return body(cues)
  }

  /// A segment of [startNs, endNs) from a subtitle file's cues (SSA/ASS form).
  static func segment(_ cues: [NativeHlsCue], startNs: Int64, endNs: Int64) -> String {
    body(cues.filter { $0.startNs < endNs && $0.endNs > startNs }.map { ($0.startNs, $0.endNs, assText($0.text)) })
  }

  private static func body(_ cues: [(start: Int64, end: Int64, text: String)]) -> String {
    var out = header
    // Cues in order of their start (WebVTT requires it); ties keep their order.
    for cue in cues.enumerated().sorted(by: { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }).map(\.element) {
      let lines = cue.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
      guard !lines.isEmpty, cue.end > cue.start else { continue }
      out += "\(timestamp(cue.start)) --> \(timestamp(cue.end))\n\(lines.joined(separator: "\n"))\n\n"
    }
    return out
  }

  private static func timestamp(_ ns: Int64) -> String {
    let ms = max(0, ns / 1_000_000)
    return String(format: "%02lld:%02lld:%02lld.%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
  }

  private static func escape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
  }

  /// SRT keeps its italic, bold and underline tags; everything else is escaped.
  private static func srtText(_ text: String) -> String {
    // SSA-style override blocks some SRT files carry ({\an8}) are dropped.
    let plain = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\\{\\\\[^}]*\\}", with: "", options: .regularExpression)
    var s = escape(plain)
    for tag in ["i", "b", "u"] {
      s = s.replacingOccurrences(of: "&lt;\(tag)&gt;", with: "<\(tag)>", options: .caseInsensitive)
      s = s.replacingOccurrences(of: "&lt;/\(tag)&gt;", with: "</\(tag)>", options: .caseInsensitive)
    }
    // Leftover markup such as font colours is dropped.
    return s.replacingOccurrences(of: "&lt;/?font[^&]*&gt;", with: "", options: [.regularExpression, .caseInsensitive])
  }

  /// The text field of a Matroska SSA/ASS event (after its eighth comma).
  private static func eventText(_ line: String) -> String {
    var commas = 0
    for i in line.indices where line[i] == "," {
      commas += 1
      if commas == 8 { return String(line[line.index(after: i)...]) }
    }
    return line
  }

  /// SSA/ASS text as WebVTT: \i, \b and \u become properly nested tags (closed and reopened in
  /// one order whenever one changes, \r resets them), other override blocks go, \N and \n break
  /// the line and \h is a no-break space.
  private static func assText(_ text: String) -> String {
    var out = ""
    var active: [Character: Bool] = ["b": false, "i": false, "u": false]
    var open: [Character] = []
    func apply() {
      let wanted = ["b", "i", "u"].map(Character.init).filter { active[$0] == true }
      guard wanted != open else { return }
      for tag in open.reversed() { out += "</\(tag)>" }
      for tag in wanted { out += "<\(tag)>" }
      open = wanted
    }
    var plain = ""
    func flush() {
      guard !plain.isEmpty else { return }
      apply()
      out += escape(plain)
      plain = ""
    }
    var i = text.startIndex
    while i < text.endIndex {
      let c = text[i]
      if c == "{", let close = text[i...].firstIndex(of: "}") {
        flush()
        let block = text[text.index(after: i)..<close]
        for part in block.split(separator: "\\").map(String.init) {
          if part == "r" || part.hasPrefix("r") && !part.hasPrefix("rot") {
            active = ["b": false, "i": false, "u": false]
          } else if let tag = part.first, "biu".contains(tag), part.count >= 2,
                    let value = Int(part.dropFirst()) {
            active[tag] = value != 0
          }
        }
        i = text.index(after: close)
        continue
      }
      if c == "\\", let next = text.index(i, offsetBy: 1, limitedBy: text.endIndex), next < text.endIndex {
        switch text[next] {
        case "N", "n":
          flush()
          out += "\n"
          i = text.index(after: next)
          continue
        case "h":
          plain.append("\u{00A0}")
          i = text.index(after: next)
          continue
        default:
          break
        }
      }
      plain.append(c == "\r" ? "\n" : c)
      i = text.index(after: i)
    }
    flush()
    for tag in open.reversed() { out += "</\(tag)>" }
    return out
  }
}
