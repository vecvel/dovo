// A Blu-ray playlist as one continuous file (docs/v1.2/player/NATIVE_ENGINE.md, "Blu-ray and DVD
// discs"): the play items' clips (`.m2ts`, read by MpegTsDemuxer) one after another on a single
// timeline, so the player, the AirPlay packager and the subtitle index see one reader.
//
// - Timeline: each play item starts where the one before ended (the sum of earlier items' out −
//   in times). A packet's time is its clip time minus the item's in time plus the item's start, so
//   timestamps run on across clips whatever each clip's own clock does (seamless connections,
//   condition 5 and 6, and plain ones, condition 1, alike).
// - In and out times: a clip is entered at its in time (through the EP map when it isn't the
//   clip's start) and left once every audio and video track has passed the out time; packets
//   before in or at and after out are dropped (leading pictures of an open GOP at a clip start
//   can't be decoded anyway). After a seek, the pictures from the keyframe on are kept, as
//   any reader hands them out.
// - Seeking: the item holding the target, then the CLPI EP map's last entry point at or before
//   the target on the video PID (exact: it is the keyframe's first packet); a clip without an EP
//   map falls back to the transport stream reader's own bisection.
// - Tracks: the first clip's, matched to the playlist's STN table by PID. The STN decides what is
//   offered (streams it doesn't list, interactive graphics, secondary audio and video are left
//   out), in which order, and in which language; the first primary audio is the default and no
//   subtitle is on by default. A later clip whose stream configuration differs hands its new
//   format out with its first packet, as a mid-file change would.
// - Chapters: the playlist's entry marks.
// - Angles: the main angle only; [angles] says how many there are.
//
// One reader belongs to one queue. Nothing is logged (rule 30).

import Foundation

final class BluRayPlaylistReader: MediaReader, MediaChapterProviding, MediaDiscInfo, MediaKeyframeScanning {
  let container = MediaContainer.mpegTs
  private(set) var tracks: [MediaTrack] = []
  let durationNs: Int64
  let chapters: [MediaChapter]
  let disc: BluRayDisc
  let title: BluRayTitle
  var angles: Int { title.angles }
  var discName: String { "Blu-ray" }
  var discBytes: Int64 { disc.location.files.totalBytes }

  private let playlist: BdPlaylist
  /// Each item's start on the playlist timeline and its length (ns).
  private let starts: [Int64]
  private let lengths: [Int64]
  /// PID → the track the STN offers there (language, order, default).
  private var offered: [Int: MediaTrack] = [:]

  // Reading.
  private var index = 0
  private var demuxer: MpegTsDemuxer?
  private var demuxers: [(clip: String, reader: MpegTsDemuxer)] = []
  /// ns to add to a packet of the current clip to get its time since the item's in time.
  private var shiftNs: Int64 = 0
  /// Positioned by a seek (keep pictures from the keyframe on) rather than entered at in.
  private var fromSeek = false
  /// Audio and video tracks of the current item that have passed its out time, and those seen.
  private var passed = Set<Int>()
  private var seen = Set<Int>()
  /// The configuration of each track as last handed out, to announce changes at clip switches.
  private var current: [Int: MediaTrack] = [:]
  private var announce = Set<Int>()

  /// The main title of [disc], or the playlist named [playlist].
  init(disc: BluRayDisc, playlist name: String? = nil) throws {
    self.disc = disc
    let chosen = name.flatMap { n in disc.titles.first { $0.playlist == n } } ?? disc.mainTitle
    guard let playlist = disc.playlist(chosen.playlist) else { throw DiscError.noTitle }
    title = chosen
    self.playlist = playlist
    var starts: [Int64] = []
    var lengths: [Int64] = []
    var at: Int64 = 0
    for item in playlist.items {
      starts.append(at)
      let length = BluRayDisc.ns45k(item.length45k)
      lengths.append(length)
      at += length
    }
    self.starts = starts
    self.lengths = lengths
    durationNs = at
    // Entry marks become chapters, on the playlist timeline.
    var marks: [Int64] = []
    for m in playlist.chapters where m.item < playlist.items.count {
      let item = playlist.items[m.item]
      let ns = starts[m.item] + BluRayDisc.ns45k(max(0, m.time - item.inTime))
      if ns < at, ns >= (marks.last ?? -1) + 1_000_000_000 || marks.isEmpty { marks.append(ns) }
    }
    if let first = marks.first, first > 0, first < 1_000_000_000 { marks[0] = 0 }
    chapters = marks.enumerated().map { MediaChapter(startNs: $1, title: nil) }
    guard let first = open(item: 0) else { throw DiscError.noTitle }
    tracks = offeredTracks(first.tracks, streams: playlist.streams)
    for t in tracks { current[t.number] = t }
    enter(item: 0)
  }

  // MARK: - Tracks

  /// [clipTracks] as the STN table offers them.
  private func offeredTracks(_ clipTracks: [MediaTrack], streams: [BdStream]) -> [MediaTrack] {
    let listed = streams.filter { $0.pid != nil && [.video, .audio, .subtitle].contains($0.kind) }
    guard !listed.isEmpty else { return clipTracks }
    var out: [MediaTrack] = []
    var audioSeen = false
    for kind in [BdStream.Kind.video, .audio, .subtitle] {
      for s in listed where s.kind == kind {
        guard var t = clipTracks.first(where: { $0.number == s.pid }), !out.contains(where: { $0.number == t.number }) else { continue }
        if let language = s.language { t.language = language }
        switch kind {
        case .audio:
          t.isDefault = !audioSeen
          audioSeen = true
        case .subtitle:
          t.isDefault = false
          t.isForced = false
        default: break
        }
        offered[t.number] = t
        out.append(t)
      }
    }
    // A clip stream the STN lists under a kind the reader didn't recognise stays out; when the STN
    // names nothing the clip has, the clip's own tracks are better than none.
    return out.isEmpty ? clipTracks : out
  }

  /// [t] (a clip's track) with what the STN says about it.
  private func dressed(_ t: MediaTrack) -> MediaTrack {
    guard let o = offered[t.number] else { return t }
    var d = t
    d.language = o.language
    d.isDefault = o.isDefault
    d.isForced = o.isForced
    return d
  }

  private static func sameConfiguration(_ a: MediaTrack, _ b: MediaTrack) -> Bool {
    a.codecId == b.codecId && a.codecPrivate == b.codecPrivate && a.sampleRate == b.sampleRate && a.channels == b.channels
      && a.width == b.width && a.height == b.height
  }

  // MARK: - Clips

  /// The reader of item [i]'s clip (kept for the last few clips).
  private func open(item i: Int) -> MpegTsDemuxer? {
    let clip = playlist.items[i].clip
    if let hit = demuxers.first(where: { $0.clip == clip }) { return hit.reader }
    guard let source = disc.clipSource(clip), let reader = MpegTsDemuxer(source: source) else { return nil }
    demuxers.append((clip, reader))
    if demuxers.count > 3 { demuxers.removeFirst() }
    return reader
  }

  /// The clip's 90 kHz time [ns] after the item's in time.
  private func clipTarget90k(item i: Int, offsetNs: Int64) -> Int64 {
    playlist.items[i].inTime * 2 + offsetNs * 9 / 100_000
  }

  /// Makes item [i] current, positioned [offsetNs] after its in time (by a seek when given).
  @discardableResult
  private func enter(item i: Int, offsetNs: Int64? = nil) -> Bool {
    guard i < playlist.items.count, let reader = open(item: i) else { return false }
    let previous = demuxer
    index = i
    demuxer = reader
    passed.removeAll()
    seen.removeAll()
    fromSeek = offsetNs != nil
    let item = playlist.items[i]
    // Clip time since in = packet time + (clip start − in), wrap-aware on the 33-bit clock.
    let delta90 = Self.signedDelta(reader.startPts90k, item.inTime * 2)
    shiftNs = delta90 * 100_000 / 9
    let target = clipTarget90k(item: i, offsetNs: offsetNs ?? 0)
    if Self.signedDelta(target, reader.startPts90k) <= 0 {
      reader.seek(toNs: 0, videoTrack: nil)
    } else if !seekByEntryPoints(reader, clip: item.clip, target90k: target) {
      reader.seek(toNs: Self.signedDelta(target, reader.startPts90k) * 100_000 / 9, videoTrack: nil)
    }
    // A new clip (or a seek back from a later one) may carry another configuration for a track
    // than the one handed out last.
    if previous !== reader || offsetNs != nil {
      for t in reader.tracks where offered[t.number] != nil || offered.isEmpty {
        if let c = current[t.number], !Self.sameConfiguration(c, t) {
          announce.insert(t.number)
          current[t.number] = dressed(t)
        }
      }
    }
    return true
  }

  /// Seeks [reader] to the last EP map entry point at or before [target90k] on its video PID.
  private func seekByEntryPoints(_ reader: MpegTsDemuxer, clip: String, target90k: Int64) -> Bool {
    guard let video = reader.tracks.first(where: { $0.kind == .video })?.number,
          let points = disc.clipInfo(clip)?.entryPoints[video], !points.isEmpty else { return false }
    var lo = 0, hi = points.count - 1
    guard Self.signedDelta(points[0].pts, target90k) <= 0 else {
      reader.seek(toByteOffset: points[0].packet * 192)
      return true
    }
    while lo < hi {
      let mid = (lo + hi + 1) / 2
      if Self.signedDelta(points[mid].pts, target90k) <= 0 { lo = mid } else { hi = mid - 1 }
    }
    reader.seek(toByteOffset: points[lo].packet * 192)
    return true
  }

  private static func signedDelta(_ a: Int64, _ b: Int64) -> Int64 {
    let d = (a - b) & ((1 << 33) - 1)
    return d >= (1 << 32) ? d - (1 << 33) : d
  }

  // MARK: - MediaReader

  func seek(toNs ns: Int64, videoTrack: Int?) {
    let target = max(0, min(ns, max(0, durationNs - 1)))
    let i = starts.lastIndex { $0 <= target } ?? 0
    enter(item: i, offsetNs: target - starts[i])
  }

  func nextPacket() -> MediaPacket? {
    while let reader = demuxer {
      guard let p = reader.nextPacket() else {
        guard index + 1 < playlist.items.count, enter(item: index + 1) else {
          demuxer = nil
          return nil
        }
        continue
      }
      guard offered.isEmpty || offered[p.track] != nil else { continue }
      let inItem = p.ptsNs + shiftNs
      let kind = current[p.track]?.kind ?? .other
      let tracked = kind == .video || kind == .audio
      if tracked { seen.insert(p.track) }
      if inItem >= lengths[index] {
        // Past the out time: once every audio and video track is clearly past it (pictures come
        // in decode order, so a little later), the next item takes over.
        if tracked, inItem >= lengths[index] + 500_000_000 { passed.insert(p.track) }
        if !seen.isEmpty, passed.isSuperset(of: seen) {
          guard index + 1 < playlist.items.count, enter(item: index + 1) else {
            demuxer = nil
            return nil
          }
        }
        continue
      }
      if inItem < 0, !(fromSeek && kind == .video) { continue }
      let base = starts[index] + shiftNs
      var format = p.format.map(dressed)
      if format != nil { announce.remove(p.track) } else if announce.contains(p.track) {
        format = current[p.track]
        announce.remove(p.track)
      }
      if let f = format { current[p.track] = f }
      var out = MediaPacket(track: p.track, ptsNs: p.ptsNs + base, durationNs: p.durationNs, keyframe: p.keyframe, data: p.data,
                            dtsNs: p.dtsNs.map { $0 + base }, discardPaddingNs: p.discardPaddingNs,
                            statedDuration: p.statedDuration)
      out.format = format
      return out
    }
    return nil
  }

  // MARK: - Keyframes (AirPlay)

  /// Keyframes straight from the EP maps (every entry point is one), else from each clip's own
  /// scan; every item start after the first may change the configuration.
  func scanKeyframes(videoTrack: Int, progress: (Int64, Bool) -> Bool) -> (keys: [Int64], changes: [Int64], endNs: Int64)? {
    var keys: [Int64] = []
    var changes: [Int64] = []
    for (i, item) in playlist.items.enumerated() {
      guard let source = disc.clipSource(item.clip), let reader = MpegTsDemuxer(source: source) else { return nil }
      let shift = Self.signedDelta(reader.startPts90k, item.inTime * 2) * 100_000 / 9
      var found: [Int64] = []
      if let points = disc.clipInfo(item.clip)?.entryPoints[videoTrack], !points.isEmpty {
        found = points.map { Self.signedDelta($0.pts, reader.startPts90k) * 100_000 / 9 }
      } else {
        guard let scanned = reader.scanKeyframes(videoTrack: videoTrack, progress: { _, _ in true }) else { return nil }
        found = scanned.keys
      }
      var first = true
      for k in found.sorted() {
        let inItem = k + shift
        guard inItem >= 0, inItem < lengths[i] else { continue }
        let ns = starts[i] + inItem
        guard ns > (keys.last ?? -1) else { continue }
        keys.append(ns)
        let change = first && i > 0
        if change { changes.append(ns) }
        first = false
        if !progress(ns, change) { return nil }
      }
    }
    return (keys, changes, durationNs)
  }
}
