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
//   This pre-roll runs with the clock stopped: the player waits (`waitForPreroll`) until the first
//   picture at the target is on the layer before it starts the clock, so a long way from the
//   keyframe never makes the first shown pictures late.
// - Interlaced pictures (the decoder names their field order) are deinterlaced on the GPU
//   (NativeDeinterlacer) one frame behind the decoder, which gives the temporal filter its next
//   frame; field rate by default, so 50i / 60i video moves at 50 / 60 pictures a second.
//   Progressive pictures pass through untouched.
// - Late frames: a picture whose time has passed is not shown; while late, disposable pictures are
//   skipped; when far behind, the inbox jumps to its next keyframe.
// - Snapshot: the pictures handed to the layer are kept until a later one is on screen, so the
//   frame at the playhead can be saved without decoding again.
// - Format changes mid-stream: `switchDecoder` puts a switch into the inbox at the packet where the
//   new configuration starts. When the decode queue reaches it, the old decoder hands over the
//   pictures it holds back (and the deinterlacer its last one), so the timeline stays continuous,
//   then the new decoder (with its own picture pool at the new size) takes the packets after it.
//   A switch to no decoder hands the stream back to the layer's hardware path.
// - Order across the two paths: every move between the layer's own decoding and this pipeline
//   opens an epoch (NativeVideoOutputOrder). Compressed frames (NativeLayerFeed) and decoded
//   pictures carry their epoch, and only the oldest unfinished epoch may hand frames to the
//   layer; an epoch finishes once its path has taken no more input and every frame of it is out.
//   So a second switch always waits for the first to complete, however close together they come,
//   and no frame ever reaches the layer out of order.
// - A seek adopts the last decoder switched to, as the reader's configuration is the last one it
//   reported, and starts the order again at the current epoch.
// - The pipeline exists for the whole session; with no decoder it waits.

import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// A decoder that can skip a picture no other picture refers to (an MPEG B-picture) when it is not
/// going to be shown: before a seek target, or while playback is late.
protocol NativeVideoDecoderSkipping: NativeVideoDecoder {
  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool, skipDisposable: Bool) -> [NativePicture]
}

/// Where frames go: the display layer (a recorder in the Mac harness).
protocol NativeVideoSink: AnyObject {
  var isReadyForMoreMediaData: Bool { get }
  func enqueue(_ sampleBuffer: CMSampleBuffer)
}

extension AVSampleBufferDisplayLayer: NativeVideoSink {}

/// The order in which the layer's own path and the picture pipeline may hand frames to the layer.
/// Each path change opens an epoch; frames of an epoch go out only once every earlier epoch has
/// finished (its path takes no more input) and has no frame left. Thread-safe.
final class NativeVideoOutputOrder {
  private let lock = NSLock()
  private var current = 0
  private var latest = 0
  private var finished: Set<Int> = []
  private var pending: [Int: Int] = [:]

  /// Opens the next epoch (a path change) and returns it.
  func open() -> Int {
    lock.lock()
    defer { lock.unlock() }
    latest += 1
    return latest
  }

  /// [epoch]'s path takes no more input.
  func finish(_ epoch: Int) {
    lock.lock()
    finished.insert(epoch)
    lock.unlock()
  }

  /// One more frame of [epoch] waits to go out.
  func add(_ epoch: Int) {
    lock.lock()
    pending[epoch, default: 0] += 1
    lock.unlock()
  }

  /// A frame of [epoch] went out (or was dropped).
  func done(_ epoch: Int) {
    lock.lock()
    if let n = pending[epoch] { pending[epoch] = n > 1 ? n - 1 : nil }
    lock.unlock()
  }

  /// Whether frames of [epoch] may go out now.
  func mayOutput(_ epoch: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    while current < latest, finished.contains(current), pending[current] == nil {
      finished.remove(current)
      current += 1
    }
    return epoch == current
  }

  /// After a seek: nothing waits, and [epoch] (the path now in use) goes first.
  func reset(to epoch: Int) {
    lock.lock()
    current = epoch
    latest = max(latest, epoch)
    finished.removeAll()
    pending.removeAll()
    lock.unlock()
  }
}

/// The layer path's compressed frames waiting for their turn (demux queue only).
final class NativeLayerFeed {
  private let sink: NativeVideoSink
  private let order: NativeVideoOutputOrder
  private var frames: [(sample: CMSampleBuffer, epoch: Int)] = []

  init(sink: NativeVideoSink, order: NativeVideoOutputOrder) {
    self.sink = sink
    self.order = order
  }

  var isEmpty: Bool { frames.isEmpty }

  func append(_ sample: CMSampleBuffer, epoch: Int) {
    frames.append((sample, epoch))
    order.add(epoch)
  }

  /// Hands the sink what it takes, in order, while their epoch may go out.
  func drain() {
    var taken = 0
    while taken < frames.count, sink.isReadyForMoreMediaData, order.mayOutput(frames[taken].epoch) {
      sink.enqueue(frames[taken].sample)
      order.done(frames[taken].epoch)
      taken += 1
    }
    if taken > 0 { frames.removeFirst(taken) }
  }

  /// Forgets every frame (a seek; the caller resets the order).
  func removeAll() { frames.removeAll() }

  /// Whether more fit: under [maxNs] of media and [maxCount] frames.
  func hasRoom(maxNs: Int64, maxCount: Int) -> Bool {
    guard let first = frames.first?.sample, let last = frames.last?.sample else { return true }
    guard frames.count < maxCount else { return false }
    let span = NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(last)) - NativeSamples.ns(CMSampleBufferGetPresentationTimeStamp(first))
    return span < maxNs
  }
}

/// The demux side of the two video paths (demux queue only): which one decodes now, the epoch its
/// frames carry, and the bookkeeping when a new configuration moves the stream between them.
final class NativeVideoPaths {
  let order = NativeVideoOutputOrder()
  let feed: NativeLayerFeed
  let pipeline: NativeVideoPipeline
  /// Whether the picture pipeline decodes the current configuration.
  private(set) var software: Bool
  private(set) var epoch = 0

  init(sink: NativeVideoSink, decoder: NativeVideoDecoder?, frameNs: Int64, clock: @escaping NativeVideoPipeline.Clock) {
    feed = NativeLayerFeed(sink: sink, order: order)
    pipeline = NativeVideoPipeline(decoder: decoder, sink: sink, order: order, frameNs: frameNs, clock: clock)
    software = decoder != nil
  }

  /// From the next packet on, [decoder] decodes in the pipeline (nil: the layer decodes). A move
  /// between the paths opens an epoch, so its frames wait for the path before to finish.
  func switchTo(_ decoder: NativeVideoDecoder?, frameNs: Int64) {
    let toSoftware = decoder != nil
    if toSoftware != software {
      // The layer's epoch takes no more frames (the pipeline closes its own when it gets there).
      if !software { order.finish(epoch) }
      epoch = order.open()
    }
    if toSoftware || software { pipeline.switchDecoder(decoder, frameNs: frameNs, epoch: epoch) }
    software = toSoftware
  }

  /// A compressed frame for the layer's own decoding, in the current epoch.
  func appendLayer(_ sample: CMSampleBuffer) { feed.append(sample, epoch: epoch) }

  /// Forgets everything queued on both paths (a seek or the background), keeping the current path.
  func reset(showFromNs ns: Int64) {
    pipeline.reset(showFromNs: ns)
    feed.removeAll()
    order.reset(to: epoch)
  }
}

final class NativeVideoPipeline {
  /// Picture adjustments (decode queue).
  private let adjuster = NativePictureAdjuster(nil)
  /// The playback clock and whether it runs.
  typealias Clock = () -> (ns: Int64, running: Bool)

  private struct Packet {
    let data: Data
    let ptsNs: Int64
    /// The container's decode time (MPEG-TS, FLV), nil where it stores none.
    let dtsNs: Int64?
    let keyframe: Bool
    /// Decoded only so later pictures decode: its picture isn't shown.
    let hidden: Bool
  }

  private enum Item {
    case packet(Packet)
    case end
    /// A new configuration from the next packet on: its decoder (nil: the layer decodes it) and
    /// frame period.
    case switchTo(NativeVideoDecoder?, frameNs: Int64, epoch: Int)
  }

  private let sink: NativeVideoSink
  private let order: NativeVideoOutputOrder
  private let clock: Clock
  private let decodeQueue = DispatchQueue(label: "dovo.native.videodecode", qos: .userInitiated)

  /// Pictures are decoded this far ahead of the clock, and at most [maxReady] wait for the layer.
  private static let aheadNs: Int64 = 500_000_000
  private static let maxReady = 8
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
  private var prerolled = false
  private var prerollWaiters: [() -> Void] = []
  /// The decoder of the last switch handed in (what a seek starts with), its frame period and
  /// output epoch.
  private var submittedDecoder: NativeVideoDecoder?
  private var submittedFrameNs: Int64
  private var submittedEpoch = 0
  /// Decoders switched to so far (diagnostics and the harness self-check).
  private var switchCount = 0

  // Decode queue only.
  private var decoder: NativeVideoDecoder?
  private var epoch = 0
  private var frameNs: Int64
  private var ready: [(picture: NativePicture, epoch: Int)] = []
  private var lastQueuedNs = Int64.min
  private var showFromNs: Int64 = 0
  private let interlace = InterlaceStage()

  /// A pipeline starting with [decoder] (nil: waiting until a switch brings one) in epoch 0.
  init(decoder: NativeVideoDecoder?, sink: NativeVideoSink, order: NativeVideoOutputOrder, frameNs: Int64,
       clock: @escaping Clock) {
    self.decoder = decoder
    self.sink = sink
    self.order = order
    self.frameNs = max(frameNs, 1_000_000)
    self.clock = clock
    submittedDecoder = decoder
    submittedFrameNs = self.frameNs
    prerolled = decoder == nil
  }

  // MARK: - Path (any thread)

  /// Whether packets go to a decoder here (after the last switch handed in), not to the layer.
  var isActive: Bool {
    lock.lock()
    defer { lock.unlock() }
    return submittedDecoder != nil
  }

  /// How many decoder switches the decode queue has carried out.
  var decoderSwitches: Int {
    lock.lock()
    defer { lock.unlock() }
    return switchCount
  }

  // MARK: - Demux queue

  /// From the next packet on, [decoder] decodes (nil: the layer's hardware path does), with
  /// pictures of [frameNs] by default, in output [epoch] (a new one when the path changes). The
  /// current decoder first hands over what it holds back.
  func switchDecoder(_ decoder: NativeVideoDecoder?, frameNs: Int64, epoch: Int) {
    lock.lock()
    let wasLayer = submittedDecoder == nil
    submittedDecoder = decoder
    submittedFrameNs = max(frameNs, 1_000_000)
    submittedEpoch = epoch
    // Coming from the layer's path: a pre-roll wait (a seek into this configuration) waits for
    // this decoder's first picture.
    if decoder != nil, wasLayer { prerolled = false }
    inbox.append(.switchTo(decoder, frameNs: submittedFrameNs, epoch: epoch))
    lock.unlock()
    service()
  }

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
  func submit(_ data: Data, ptsNs: Int64, dtsNs: Int64? = nil, keyframe: Bool, decodeOnly: Bool = false) {
    lock.lock()
    inbox.append(.packet(Packet(data: data, ptsNs: ptsNs, dtsNs: dtsNs, keyframe: keyframe, hidden: decodeOnly)))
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
  /// Decoding goes on with the decoder and epoch of the last switch handed in (switches still
  /// queued are dropped with the packets); the caller then resets the output order to that epoch.
  func reset(showFromNs ns: Int64) {
    lock.lock()
    generation += 1
    inbox.removeAll(keepingCapacity: true)
    inboxHead = 0
    shown.removeAll()
    readyIsEmptyHint = true
    let next = submittedDecoder
    let nextFrameNs = submittedFrameNs
    let nextEpoch = submittedEpoch
    // On the layer's path there is nothing to pre-roll here.
    prerolled = next == nil
    let waiters = prerollWaiters
    prerollWaiters.removeAll()
    lock.unlock()
    // A wait for the old position ends (its seek is superseded).
    for waiter in waiters { waiter() }
    decodeQueue.sync {
      decoder = next
      frameNs = nextFrameNs
      epoch = nextEpoch
      decoder?.reset()
      interlace.reset()
      ready.removeAll()
      hiddenPts.removeAll()
      lastQueuedNs = .min
      showFromNs = ns
    }
  }

  /// How interlaced pictures are shown (field rate unless set).
  func setDeinterlace(_ mode: NativeDeinterlaceMode) {
    decodeQueue.async { [self] in interlace.mode = mode }
  }

  /// The user's picture adjustments, applied to every picture from here on.
  func setAdjust(_ adjust: NativeVideoAdjust?) {
    decodeQueue.async { [self] in adjuster.set(adjust) }
  }

  /// Deinterlaces progressive-flagged pictures too (as top field first): for interlaced video a
  /// muxer or encoder mislabelled, which the user turns on by hand.
  func setForceDeinterlace(_ on: Bool) {
    decodeQueue.async { [self] in interlace.forceAll = on }
  }

  // MARK: - Pre-roll (any thread)

  /// Returns once the first picture at the position of the last `reset` is on the layer (or the
  /// stream ended, or a later reset superseded it), or after [timeout] seconds at the most.
  func waitForPreroll(timeout: TimeInterval) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let once = Once()
      let resume: @Sendable () -> Void = { once.run { continuation.resume() } }
      lock.lock()
      if prerolled {
        lock.unlock()
        resume()
        return
      }
      prerollWaiters.append(resume)
      lock.unlock()
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: resume)
    }
  }

  private func markPrerolled(_ gen: Int) {
    lock.lock()
    guard gen == generation, !prerolled else {
      lock.unlock()
      return
    }
    prerolled = true
    let waiters = prerollWaiters
    prerollWaiters.removeAll()
    lock.unlock()
    for waiter in waiters { waiter() }
  }

  /// Runs a body once, whichever caller comes first.
  private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
      lock.lock()
      let first = !done
      done = true
      lock.unlock()
      if first { body() }
    }
  }

  // MARK: - Snapshot (any thread)

  /// The picture on screen at [ns] (the last one handed to the layer that starts at or before it,
  /// else the first one waiting), or nil when none was decoded yet.
  func picture(atNs ns: Int64) -> CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    // On the layer's path the pictures kept here are from an earlier configuration.
    guard submittedDecoder != nil else { return nil }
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
      switch item {
      case .end:
        keep(drainDecoder())
        if ready.isEmpty { markPrerolled(gen) }
      case .packet(let p):
        guard let decoder else { continue }
        let hidden = p.ptsNs + frameNs <= showFromNs || p.hidden
        let late = running && now - p.ptsNs > frameNs
        let pictures: [NativePicture]
        if let skipping = decoder as? NativeVideoDecoderSkipping {
          pictures = skipping.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe,
                                     skipDisposable: hidden || late)
        } else {
          pictures = decoder.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe)
        }
        if p.hidden { hiddenPts.insert(p.ptsNs) }
        keep(visible(pictures).flatMap { interlace.push($0, frameNs: frameNs, showFromNs: showFromNs) })
      case .switchTo(let nextDecoder, let nextFrameNs, let nextEpoch):
        // The configuration before ends whole (each picture keeps its own length), then the new
        // decoder starts from a clean deinterlacer. Leaving this path closes its epoch.
        keep(drainDecoder())
        interlace.reset()
        if decoder != nil, nextEpoch != epoch { order.finish(epoch) }
        decoder = nextDecoder
        frameNs = nextFrameNs
        epoch = nextEpoch
        lock.lock()
        switchCount += 1
        lock.unlock()
        // Back to the layer: nothing of this configuration is pre-rolled here.
        if nextDecoder == nil, ready.isEmpty { markPrerolled(gen) }
      }
    }
    lock.lock()
    readyIsEmptyHint = ready.isEmpty
    lock.unlock()
  }

  /// What the current decoder and the deinterlacer still hold, each picture with its length set
  /// (the frame period may change next).
  private func drainDecoder() -> [NativePicture] {
    let held = visible(decoder?.flush() ?? []).flatMap { interlace.push($0, frameNs: frameNs, showFromNs: showFromNs) }
      + interlace.drain(frameNs: frameNs, showFromNs: showFromNs)
    return held.map { p in
      guard p.durationNs == nil else { return p }
      var out = NativePicture(pixels: p.pixels, ptsNs: p.ptsNs, durationNs: frameNs)
      out.fieldOrder = p.fieldOrder
      out.repeatFirstField = p.repeatFirstField
      return out
    }
  }

  /// Times of decode-only packets whose pictures are still to come out of the decoder (decode queue).
  private var hiddenPts: Set<Int64> = []

  /// [pictures] without those of decode-only packets (each such time hides one picture).
  private func visible(_ pictures: [NativePicture]) -> [NativePicture] {
    guard !hiddenPts.isEmpty else { return pictures }
    let out = pictures.filter { hiddenPts.remove($0.ptsNs) == nil }
    // A decode-only picture the decoder skipped leaves its time behind: forget times long past.
    if let last = out.last?.ptsNs { hiddenPts = hiddenPts.filter { $0 > last - 10_000_000_000 } }
    return out
  }

  /// Queues [pictures] for the layer in the current epoch, except those that end before the
  /// position shown from.
  private func keep(_ pictures: [NativePicture]) {
    for picture in pictures where picture.ptsNs + (picture.durationNs ?? frameNs) > showFromNs {
      ready.append((picture, epoch))
      order.add(epoch)
    }
  }

  /// Drops every waiting picture.
  private func dropReady() {
    for item in ready { order.done(item.epoch) }
    ready.removeAll()
  }

  /// The next item, jumping to the inbox's next keyframe when playback is far behind (never past a
  /// decoder switch, which must happen where it is).
  private func next(_ gen: Int, now: Int64, running: Bool) -> Item? {
    lock.lock()
    defer { lock.unlock() }
    guard gen == generation, inboxHead < inbox.count else { return nil }
    if running, decoder != nil, case .packet(let p) = inbox[inboxHead], now - p.ptsNs > Self.catchUpNs {
      var key: Int?
      for i in (inboxHead + 1)..<inbox.count {
        if case .packet(let q) = inbox[i] {
          if q.keyframe && q.ptsNs > now {
            key = i
            break
          }
        } else {
          break
        }
      }
      if let key {
        inboxHead = key
        decoder?.reset()
        interlace.reset()
        dropReady()
      }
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
      let (picture, pictureEpoch) = ready[index]
      // Earlier epochs (the layer's own frames before a switch) go first.
      guard order.mayOutput(pictureEpoch) else { break }
      let duration = picture.durationNs ?? frameNs
      if running, picture.ptsNs + duration < now {
        order.done(pictureEpoch)
        index += 1
        continue
      }
      guard sink.isReadyForMoreMediaData else { break }
      let pixels = adjuster.apply(picture.pixels)
      guard let sample = NativeSamples.picture(pixels, ptsNs: picture.ptsNs, durationNs: duration) else {
        order.done(pictureEpoch)
        index += 1
        continue
      }
      lock.lock()
      guard gen == generation else {
        lock.unlock()
        return false
      }
      sink.enqueue(sample)
      order.done(pictureEpoch)
      remember(picture, now: now)
      lock.unlock()
      markPrerolled(gen)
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

/// Deinterlacing between the decoder and the layer (decode queue only): each interlaced picture is
/// held until the next one arrives, then rendered with its neighbours as temporal references.
private final class InterlaceStage {
  var mode = NativeDeinterlaceMode.fieldRate
  /// Treat progressive-flagged pictures as interlaced (top field first).
  var forceAll = false
  private var deinterlacer: NativeDeinterlacer?
  private var unavailable = false
  private var previous: CVPixelBuffer?
  private var held: NativePicture?

  /// The pictures [picture] lets out, in presentation order.
  func push(_ picture: NativePicture, frameNs: Int64, showFromNs: Int64) -> [NativePicture] {
    var out: [NativePicture] = []
    if let current = held {
      held = nil
      out += render(current, next: picture.pixels, frameNs: frameNs, showFromNs: showFromNs)
    }
    if picture.fieldOrder.isInterlaced || forceAll, mode != .off, prepared(picture.pixels) {
      var picture = picture
      if !picture.fieldOrder.isInterlaced { picture.fieldOrder = .topFirst }
      held = picture
    } else {
      out.append(picture)
      previous = picture.pixels
    }
    return out
  }

  /// The held picture at the end of the stream.
  func drain(frameNs: Int64, showFromNs: Int64) -> [NativePicture] {
    guard let current = held else { return [] }
    held = nil
    return render(current, next: nil, frameNs: frameNs, showFromNs: showFromNs)
  }

  func reset() {
    held = nil
    previous = nil
    deinterlacer?.flush()
  }

  /// Whether [pixels] can be deinterlaced (the GPU engine is made on the first interlaced picture).
  private func prepared(_ pixels: CVPixelBuffer) -> Bool {
    guard NativeDeinterlacer.handles(CVPixelBufferGetPixelFormatType(pixels)) else { return false }
    if deinterlacer == nil, !unavailable {
      deinterlacer = NativeDeinterlacer()
      unavailable = deinterlacer == nil
    }
    return deinterlacer != nil
  }

  private func render(_ current: NativePicture, next: CVPixelBuffer?, frameNs: Int64, showFromNs: Int64) -> [NativePicture] {
    defer { previous = current.pixels }
    let duration = current.durationNs ?? frameNs
    // Hidden pictures (before a seek target) only serve as the next one's reference.
    guard current.ptsNs + duration > showFromNs, let deinterlacer else { return [] }
    let first = current.fieldOrder == .topFirst ? 0 : 1
    var fields = [NativeDeinterlacer.Field(parity: first, later: false)]
    if mode == .fieldRate {
      fields.append(NativeDeinterlacer.Field(parity: 1 - first, later: true))
      if current.repeatFirstField { fields.append(NativeDeinterlacer.Field(parity: first, later: true)) }
    }
    guard let outputs = deinterlacer.render(previous: previous, current: current.pixels, next: next, fields: fields) else {
      return [current]
    }
    let count = Int64(outputs.count)
    let step = duration / count
    return outputs.enumerated().map { index, pixels in
      let i = Int64(index)
      let length = i == count - 1 ? duration - step * i : step
      return NativePicture(pixels: pixels, ptsNs: current.ptsNs + step * i, durationNs: length)
    }
  }
}

/// The user's picture adjustments (brightness, contrast, saturation, gamma, hue; each -100…100)
/// applied to decoded pictures on the GPU before they reach the layer, matching the player's
/// colour controls on the other platforms. Pictures keep their format and size (a pool per format).
final class NativePictureAdjuster {
  private let context = CIContext(options: [.cacheIntermediates: false])
  private var pool: CVPixelBufferPool?
  private var poolKey = ""
  private(set) var adjust: NativeVideoAdjust?

  init(_ adjust: NativeVideoAdjust?) { set(adjust) }

  /// Whether any control is away from neutral.
  static func isNeutral(_ a: NativeVideoAdjust?) -> Bool {
    guard let a else { return true }
    return [a.brightness, a.contrast, a.saturation, a.gamma, a.hue].allSatisfy { abs($0) < 0.5 }
  }

  func set(_ adjust: NativeVideoAdjust?) { self.adjust = Self.isNeutral(adjust) ? nil : adjust }

  /// [pixels] adjusted, or as they are when neutral or the render fails.
  func apply(_ pixels: CVPixelBuffer) -> CVPixelBuffer {
    guard let a = adjust else { return pixels }
    var image = CIImage(cvPixelBuffer: pixels)
    if a.hue != 0 {
      image = image.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: a.hue / 100 * Double.pi])
    }
    if a.brightness != 0 || a.contrast != 0 || a.saturation != 0 {
      image = image.applyingFilter("CIColorControls", parameters: [
        kCIInputBrightnessKey: a.brightness / 100 * 0.5,
        kCIInputContrastKey: (a.contrast + 100) / 100,
        kCIInputSaturationKey: (a.saturation + 100) / 100,
      ])
    }
    if a.gamma != 0 {
      image = image.applyingFilter("CIGammaAdjust", parameters: ["inputPower": pow(2, -a.gamma / 100)])
    }
    guard let out = makeBuffer(like: pixels) else { return pixels }
    context.render(image, to: out)
    CVBufferPropagateAttachments(pixels, out)
    return out
  }

  private func makeBuffer(like pixels: CVPixelBuffer) -> CVPixelBuffer? {
    let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
    let format = CVPixelBufferGetPixelFormatType(pixels)
    let key = "\(width)x\(height)x\(format)"
    if key != poolKey {
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      ]
      var made: CVPixelBufferPool?
      CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &made)
      pool = made
      poolKey = key
    }
    guard let pool else { return nil }
    var out: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
    return out
  }
}
