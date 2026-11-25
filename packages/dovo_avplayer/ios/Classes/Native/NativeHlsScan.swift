// OWNER: NAT-05
//
// The keyframe and format scan of the HLS packager (AirPlay to a TV, docs/v1.2/player/
// NATIVE_ENGINE.md step 4), for files whose reader has no keyframe index of its own, and to find
// where a file's video or audio configuration changes mid-stream (a broadcast's next programme, a
// new sequence header, the next link of a chained Ogg file).
//
// - MPEG-TS has a fast pass of its own (MpegTsDemuxer.scanKeyframes): it reads only packet headers,
//   PES headers and the first bytes of each video access unit, never reassembling payload.
// - Every other container is read with a reader of its own, packets in storage order (a Matroska
//   or MP4 reader skips audio and subtitle payload there).
// - A change point is always a video keyframe: the format packet's track (or, for the TS pass, a
//   fresh reader opened at the point) gives the new configuration of each track.
//
// Thread-safe results; the scan itself runs on one background queue. Nothing is logged (rule 30).

import Foundation

/// Where a file's configuration changes, and what it changes to.
struct NativeHlsPeriodStart {
  /// The video keyframe (presentation time) where the new configuration starts.
  let ns: Int64
  /// The new video configuration (nil: unchanged).
  var video: MediaTrack?
  /// New audio configurations by track number.
  var audio: [Int: MediaTrack]
}

/// What a scan found.
struct NativeHlsScanResult {
  var keyframesNs: [Int64] = []
  var periods: [NativeHlsPeriodStart] = []
  var endNs: Int64 = 0
}

/// A reader with a faster keyframe pass than reading every packet.
protocol MediaKeyframeScanning: AnyObject {
  /// Keyframe times of [videoTrack] and the points where a configuration may change (ns), and the
  /// stream's end; [progress] hears each keyframe as it is found (return false to stop the pass).
  func scanKeyframes(videoTrack: Int, progress: (Int64) -> Bool) -> (keys: [Int64], changes: [Int64], endNs: Int64)?
}

/// A scan in progress: its keyframes so far and, once done, the whole result. Thread-safe.
final class NativeHlsScan {
  private let lock = NSCondition()
  private var keys: [Int64] = []
  private var progressNs: Int64 = 0
  private var result: NativeHlsScanResult?
  private var done = false
  private var cancelled = false
  private var finishers: [(NativeHlsScanResult?) -> Void] = []
  /// How long the pass took, for diagnostics and the harness.
  private(set) var seconds: Double = 0

  /// Starts scanning [url]'s [video] track on a background queue.
  static func start(url: URL, video: MediaTrack, audios: [MediaTrack]) -> NativeHlsScan {
    let scan = NativeHlsScan()
    DispatchQueue.global(qos: .utility).async {
      let started = Date()
      let result = scan.run(url: url, video: video, audios: audios)
      scan.seconds = Date().timeIntervalSince(started)
      scan.finish(result)
    }
    return scan
  }

  var isDone: Bool {
    lock.lock()
    defer { lock.unlock() }
    return done
  }

  /// The complete result (nil while running, or when the scan failed).
  var completed: NativeHlsScanResult? {
    lock.lock()
    defer { lock.unlock() }
    return result
  }

  /// Waits up to [timeout] seconds for the scan; the result when it completed.
  func wait(timeout: TimeInterval) -> NativeHlsScanResult? {
    let deadline = Date().addingTimeInterval(timeout)
    lock.lock()
    defer { lock.unlock() }
    while !done {
      if !lock.wait(until: deadline) { break }
    }
    return result
  }

  /// Waits until the scan has passed [ns] (or ended), [timeout] seconds at the most.
  @discardableResult
  func wait(past ns: Int64, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    lock.lock()
    defer { lock.unlock() }
    while !done, progressNs < ns {
      if !lock.wait(until: deadline) { break }
    }
    return done || progressNs >= ns
  }

  /// The first keyframe in [startNs, endNs), when the scan has passed [endNs]: .some(nil) when
  /// there is none, nil when not known yet.
  func firstKeyframe(in startNs: Int64, _ endNs: Int64) -> Int64?? {
    lock.lock()
    defer { lock.unlock() }
    guard done || progressNs >= endNs else { return nil }
    var lo = 0, hi = keys.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if keys[mid] < startNs { lo = mid + 1 } else { hi = mid }
    }
    return .some(lo < keys.count && keys[lo] < endNs ? keys[lo] : nil)
  }

  /// Runs [body] with the result once done (at once when it is).
  func whenDone(_ body: @escaping (NativeHlsScanResult?) -> Void) {
    lock.lock()
    if !done {
      finishers.append(body)
      lock.unlock()
      return
    }
    let r = result
    lock.unlock()
    body(r)
  }

  func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }

  private var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  private func note(key ns: Int64?, progress: Int64) {
    lock.lock()
    if let ns, ns > (keys.last ?? .min) { keys.append(ns) }
    if progress > progressNs { progressNs = progress }
    lock.broadcast()
    lock.unlock()
  }

  private func finish(_ r: NativeHlsScanResult?) {
    lock.lock()
    result = r
    if let r { keys = r.keyframesNs }
    done = true
    let run = finishers
    finishers.removeAll()
    lock.broadcast()
    lock.unlock()
    for body in run { body(r) }
  }

  // MARK: - Passes

  private func run(url: URL, video: MediaTrack, audios: [MediaTrack]) -> NativeHlsScanResult? {
    guard let reader = MediaReaders.open(url) else { return nil }
    if let fast = reader as? MediaKeyframeScanning {
      guard let found = fast.scanKeyframes(videoTrack: video.number, progress: { [self] key in
        note(key: key, progress: key)
        return !isCancelled
      }) else { return nil }
      var result = NativeHlsScanResult(keyframesNs: found.keys, periods: [], endNs: found.endNs)
      // Each candidate point: what a fresh reader says the configuration is there.
      var current = (video: video, audio: Dictionary(uniqueKeysWithValues: audios.map { ($0.number, $0) }))
      for point in found.changes {
        if isCancelled { return nil }
        guard let at = Self.configuration(url: url, atNs: point, video: video, audios: audios) else { continue }
        var start = NativeHlsPeriodStart(ns: point, video: nil, audio: [:])
        if !NativeVideoRoute.sameConfiguration(at.video, current.video) { start.video = at.video }
        for (number, track) in at.audio where current.audio[number].map({ !Self.sameAudio($0, track) }) ?? true {
          start.audio[number] = track
        }
        guard start.video != nil || !start.audio.isEmpty else { continue }
        result.periods.append(start)
        current.video = at.video
        for (number, track) in at.audio { current.audio[number] = track }
      }
      return result
    }
    return generic(reader, video: video, audios: Set(audios.map(\.number)))
  }

  /// Every packet in storage order: video keyframes and the format packets.
  private func generic(_ reader: MediaReader, video: MediaTrack, audios: Set<Int>) -> NativeHlsScanResult? {
    (reader as? MediaTrackFiltering)?.trackFilter = audios.union([video.number])
    reader.seek(toNs: 0, videoTrack: video.number)
    var result = NativeHlsScanResult()
    var pendingVideo: MediaTrack?
    var pendingAudio: [Int: MediaTrack] = [:]
    var count = 0
    var end: Int64 = 0
    var sawKey = false
    while let p = reader.nextPacket() {
      count += 1
      end = max(end, p.ptsNs + (p.durationNs ?? 0))
      if p.track == video.number {
        if let format = p.format { pendingVideo = format }
        if p.keyframe {
          // A change takes effect at the first keyframe from its packet on (the first keyframe of
          // the file starts the first period).
          if sawKey, pendingVideo != nil || !pendingAudio.isEmpty {
            result.periods.append(NativeHlsPeriodStart(ns: p.ptsNs, video: pendingVideo, audio: pendingAudio))
          }
          pendingVideo = nil
          pendingAudio.removeAll()
          sawKey = true
          if p.ptsNs > (result.keyframesNs.last ?? .min) { result.keyframesNs.append(p.ptsNs) }
          note(key: p.ptsNs, progress: p.ptsNs)
        }
      } else if audios.contains(p.track), let format = p.format {
        pendingAudio[p.track] = format
      }
      if count % 2048 == 0 {
        note(key: nil, progress: end)
        if isCancelled { return nil }
      }
    }
    result.endNs = max(end, reader.durationNs)
    return result
  }

  /// The configuration a fresh reader reports at [ns]: the first video packet's format there (or
  /// the file's first configuration), and each audio track's.
  static func configuration(url: URL, atNs ns: Int64, video: MediaTrack,
                            audios: [MediaTrack]) -> (video: MediaTrack, audio: [Int: MediaTrack])? {
    guard let reader = MediaReaders.open(url) else { return nil }
    reader.seek(toNs: ns, videoTrack: video.number)
    var seenVideo: MediaTrack?
    var audio: [Int: MediaTrack] = [:]
    let wanted = Set(audios.map(\.number))
    var reads = 0
    while reads < 20_000, let p = reader.nextPacket() {
      reads += 1
      if p.track == video.number, seenVideo == nil, p.ptsNs >= ns - 1_000_000 { seenVideo = p.format ?? video }
      if wanted.contains(p.track), audio[p.track] == nil, p.ptsNs >= ns - 1_000_000 {
        audio[p.track] = p.format ?? audios.first { $0.number == p.track }
      }
      if seenVideo != nil, audio.count == wanted.count { break }
    }
    guard let seenVideo else { return nil }
    return (seenVideo, audio)
  }

  static func sameAudio(_ a: MediaTrack, _ b: MediaTrack) -> Bool {
    a.codecId == b.codecId && a.codecPrivate == b.codecPrivate && a.sampleRate == b.sampleRate && a.channels == b.channels
  }
}
