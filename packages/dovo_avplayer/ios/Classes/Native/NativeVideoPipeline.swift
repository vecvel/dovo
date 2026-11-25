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

import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// A decoder that can skip a picture no other picture refers to (an MPEG B-picture) when it is not
/// going to be shown: before a seek target, or while playback is late.
protocol NativeVideoDecoderSkipping: NativeVideoDecoder {
  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool, skipDisposable: Bool) -> [NativePicture]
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

  // Decode queue only.
  private var ready: [NativePicture] = []
  private var lastQueuedNs = Int64.min
  private var showFromNs: Int64 = 0
  private let interlace = InterlaceStage()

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
    prerolled = false
    let waiters = prerollWaiters
    prerollWaiters.removeAll()
    lock.unlock()
    // A wait for the old position ends (its seek is superseded).
    for waiter in waiters { waiter() }
    decodeQueue.sync {
      decoder.reset()
      interlace.reset()
      ready.removeAll()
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
      var pictures: [NativePicture]
      var ended = false
      switch item {
      case .end:
        pictures = decoder.flush()
        ended = true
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
      pictures = pictures.flatMap { interlace.push($0, frameNs: frameNs, showFromNs: showFromNs) }
      if ended { pictures += interlace.drain(frameNs: frameNs, showFromNs: showFromNs) }
      for picture in pictures where picture.ptsNs + (picture.durationNs ?? frameNs) > showFromNs {
        ready.append(picture)
      }
      if ended, ready.isEmpty { markPrerolled(gen) }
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
      interlace.reset()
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
      let pixels = adjuster.apply(picture.pixels)
      guard let sample = NativeSamples.picture(pixels, ptsNs: picture.ptsNs, durationNs: duration) else {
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
