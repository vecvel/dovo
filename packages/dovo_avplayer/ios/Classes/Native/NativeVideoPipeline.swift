// OWNER: NAT-06
//
// The software video path of the player (docs/v1.2/player/NATIVE_ENGINE.md, step 5). The demux
// queue hands compressed packets over in decode order; a serial decode queue turns them into
// pictures with a `NativeVideoDecoder` and enqueues them, wrapped by `NativeSamples.picture`, on
// the same AVSampleBufferDisplayLayer the hardware path uses (so the synchronizer's clock, PiP and
// subtitles work unchanged).
//
// - Pacing: pictures are decoded about half a second ahead of the clock, so only a few decoded
//   pictures are alive at a time; compressed packets wait in an inbox (cheap) like the hardware
//   path's queue.
// - Seeking: `reset` stops the decode queue and forgets the decoder's state before the layer is
//   flushed; the player then reads from the keyframe before the target. Pictures that end before
//   the target are decoded but not shown, and disposable ones (B-pictures) are not even decoded.
// - Late frames: a picture whose time has passed is not shown; while late, disposable pictures are
//   skipped; when far behind, the inbox jumps to its next keyframe.
// - Snapshot: the pictures handed to the layer are kept until a later one is on screen, so the
//   frame at the playhead can be saved without decoding again.

import AVFoundation
import CoreVideo
import Foundation

/// A decoder that can skip a picture no other picture refers to (an MPEG B-picture) when it is not
/// going to be shown: before a seek target, or while playback is late.
protocol NativeVideoDecoderSkipping: NativeVideoDecoder {
  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool, skipDisposable: Bool) -> [NativePicture]
}

final class NativeVideoPipeline {
  /// The playback clock and whether it runs.
  typealias Clock = () -> (ns: Int64, running: Bool)

  private struct Packet {
    let data: Data
    let ptsNs: Int64
    /// The container's decode time (MPEG-TS, FLV), nil where it stores none.
    let dtsNs: Int64?
    let keyframe: Bool
  }

  private enum Item {
    case packet(Packet)
    case end
  }

  private let decoder: NativeVideoDecoder
  private let layer: AVSampleBufferDisplayLayer
  private let frameNs: Int64
  private let clock: Clock
  private let decodeQueue = DispatchQueue(label: "dovo.native.videodecode", qos: .userInitiated)

  /// Pictures are decoded this far ahead of the clock, and at most [maxReady] wait for the layer.
  private static let aheadNs: Int64 = 500_000_000
  private static let maxReady = 6
  /// The inbox holds at most this much (by time and count), like the hardware path's queue.
  private static let maxInboxNs: Int64 = 3_000_000_000
  private static let maxInboxCount = 1500
  /// Behind by more than this, the inbox jumps to its next keyframe.
  private static let catchUpNs: Int64 = 1_000_000_000

  // Shared between the demux queue, the decode queue and snapshots (under [lock]).
  private let lock = NSLock()
  private var inbox: [Item] = []
  private var inboxHead = 0
  private var generation = 0
  private var scheduled = false
  private var shown: [(ptsNs: Int64, pixels: CVPixelBuffer)] = []

  // Decode queue only.
  private var ready: [NativePicture] = []
  private var lastQueuedNs = Int64.min
  private var showFromNs: Int64 = 0

  init(decoder: NativeVideoDecoder, layer: AVSampleBufferDisplayLayer, frameNs: Int64, clock: @escaping Clock) {
    self.decoder = decoder
    self.layer = layer
    self.frameNs = max(frameNs, 1_000_000)
    self.clock = clock
  }

  // MARK: - Demux queue

  /// Whether the inbox takes more packets.
  var hasRoom: Bool {
    lock.lock()
    defer { lock.unlock() }
    let count = inbox.count - inboxHead
    guard count > 0 else { return true }
    guard count < Self.maxInboxCount else { return false }
    guard case .packet(let first) = inbox[inboxHead], let last = lastInboxPts else { return true }
    return last - first.ptsNs < Self.maxInboxNs
  }

  private var lastInboxPts: Int64? {
    for item in inbox[inboxHead...].reversed() { if case .packet(let p) = item { return p.ptsNs } }
    return nil
  }

  /// One compressed picture in decode order.
  func submit(_ data: Data, ptsNs: Int64, dtsNs: Int64? = nil, keyframe: Bool) {
    lock.lock()
    inbox.append(.packet(Packet(data: data, ptsNs: ptsNs, dtsNs: dtsNs, keyframe: keyframe)))
    lock.unlock()
  }

  /// The end of the stream: the decoder hands over the pictures it holds back.
  func endOfStream() {
    lock.lock()
    inbox.append(.end)
    lock.unlock()
    service()
  }

  /// Lets the decode queue work (called on every pump).
  func service() {
    lock.lock()
    let start = !scheduled && (inbox.count > inboxHead || !readyIsEmptyHint)
    if start { scheduled = true }
    lock.unlock()
    if start { decodeQueue.async { [self] in work() } }
  }

  /// Set by the decode queue when pictures wait for the layer (read under [lock]).
  private var readyIsEmptyHint = true

  /// Forgets everything queued and the decoder's state; pictures that end before [showFromNs] are
  /// not shown. Call before flushing the layer: no picture of the old position reaches it after.
  func reset(showFromNs ns: Int64) {
    lock.lock()
    generation += 1
    inbox.removeAll(keepingCapacity: true)
    inboxHead = 0
    shown.removeAll()
    readyIsEmptyHint = true
    lock.unlock()
    decodeQueue.sync {
      decoder.reset()
      ready.removeAll()
      lastQueuedNs = .min
      showFromNs = ns
    }
  }

  // MARK: - Snapshot (any thread)

  /// The picture on screen at [ns] (the last one handed to the layer that starts at or before it,
  /// else the first one waiting), or nil when none was decoded yet.
  func picture(atNs ns: Int64) -> CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    return shown.last(where: { $0.ptsNs <= ns })?.pixels ?? shown.first?.pixels
  }

  // MARK: - Decode queue

  private func work() {
    lock.lock()
    scheduled = false
    let gen = generation
    lock.unlock()
    while true {
      guard enqueueReady(gen) else { return }
      let (now, running) = clock()
      if ready.count >= Self.maxReady || (lastQueuedNs != .min && lastQueuedNs - now > Self.aheadNs) { break }
      guard let item = next(gen, now: now, running: running) else { break }
      let pictures: [NativePicture]
      switch item {
      case .end:
        pictures = decoder.flush()
      case .packet(let p):
        let hidden = p.ptsNs + frameNs <= showFromNs
        let late = running && now - p.ptsNs > frameNs
        if let skipping = decoder as? NativeVideoDecoderSkipping {
          pictures = skipping.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe,
                                     skipDisposable: hidden || late)
        } else {
          pictures = decoder.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe)
        }
      }
      for picture in pictures where picture.ptsNs + (picture.durationNs ?? frameNs) > showFromNs {
        ready.append(picture)
      }
    }
    lock.lock()
    readyIsEmptyHint = ready.isEmpty
    lock.unlock()
  }

  /// The next item, jumping to the inbox's next keyframe when playback is far behind.
  private func next(_ gen: Int, now: Int64, running: Bool) -> Item? {
    lock.lock()
    defer { lock.unlock() }
    guard gen == generation, inboxHead < inbox.count else { return nil }
    if running, case .packet(let p) = inbox[inboxHead], now - p.ptsNs > Self.catchUpNs,
       let key = inbox[(inboxHead + 1)...].firstIndex(where: { if case .packet(let q) = $0 { return q.keyframe && q.ptsNs > now } else { return false } }) {
      inboxHead = key
      decoder.reset()
      ready.removeAll()
    }
    let item = inbox[inboxHead]
    inboxHead += 1
    if inboxHead >= 256, inboxHead * 2 >= inbox.count {
      inbox.removeFirst(inboxHead)
      inboxHead = 0
    }
    return item
  }

  /// Hands waiting pictures to the layer (late ones are dropped); false when the position changed.
  private func enqueueReady(_ gen: Int) -> Bool {
    guard !ready.isEmpty else { return isCurrent(gen) }
    let (now, running) = clock()
    var index = 0
    while index < ready.count {
      let picture = ready[index]
      let duration = picture.durationNs ?? frameNs
      if running, picture.ptsNs + duration < now {
        index += 1
        continue
      }
      guard layer.isReadyForMoreMediaData else { break }
      guard let sample = NativeSamples.picture(picture.pixels, ptsNs: picture.ptsNs, durationNs: duration) else {
        index += 1
        continue
      }
      lock.lock()
      guard gen == generation else {
        lock.unlock()
        return false
      }
      layer.enqueue(sample)
      remember(picture, now: now)
      lock.unlock()
      lastQueuedNs = max(lastQueuedNs, picture.ptsNs)
      index += 1
    }
    ready.removeFirst(index)
    return isCurrent(gen)
  }

  /// Keeps [picture] for snapshots, dropping the ones a later picture already covers (under [lock]).
  private func remember(_ picture: NativePicture, now: Int64) {
    shown.append((picture.ptsNs, picture.pixels))
    var drop = 0
    while drop + 1 < shown.count, shown[drop + 1].ptsNs <= now { drop += 1 }
    if shown.count - drop > 64 { drop = shown.count - 64 }
    if drop > 0 { shown.removeFirst(drop) }
  }

  private func isCurrent(_ gen: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return gen == generation
  }
}
