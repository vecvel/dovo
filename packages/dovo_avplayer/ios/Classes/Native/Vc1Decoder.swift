// OWNER: NAT-06
//
// Dovo's own VC-1 decoder (SMPTE 421M) behind the NativeVideoDecoder interface: Windows Media
// Video 9 (WMV3, Simple and Main profiles, sequence header in the codec private data), VC-1
// Advanced profile (WVC1/WMVA, start-code delimited sequence, entry-point, frame, field and slice
// units) and the Windows Media Image sprite streams of both (WMVP, WVP2).
//
// Pictures leave in presentation order: anchors (I, P and skipped pictures) are held until the
// next anchor arrives, B and BI pictures go out at once. Each picture takes the smallest pending
// packet time; a packet that makes no picture gives its own time back, and pulldown repeats
// (RPTFRM, RFF) lengthen the picture's duration.

import CoreVideo
import Foundation

final class Vc1Decoder: NativeVideoDecoder {
  private typealias Unit = (code: UInt8, start: Int, end: Int)

  private let ctx = Vc1Context()
  private let packet = VideoPacketBuffer()
  private let output = VideoPixelBufferOutput()
  private var timestamps = VideoTimestampQueue()
  private let framePool = VideoFramePool()
  /// Display-size frames for upsampled multiresolution pictures and composed sprites.
  private let displayPool = VideoFramePool()
  private var sparePictures: [Vc1Picture] = []

  /// The newest and the previous anchor (I/P) picture.
  private var lastAnchor: Vc1Picture?
  private var prevAnchor: Vc1Picture?
  /// The newest anchor, not output yet.
  private var heldAnchor: Vc1Picture?

  // MARK: Frame threading

  /// Progressive B and BI pictures (never references) decode on worker threads beside what
  /// follows: each on its own context (the parsed header state and bitplanes copied over) and
  /// target picture. An anchor whose header signals intensity compensation waits for them first
  /// (it rewrites its references' maps), pictures they read are not recycled until they finish,
  /// and pictures leave in decode order with their times handed out on the way out, exactly as
  /// without threads. The harness turns it off to check both give identical pictures.
  nonisolated(unsafe) static var frameThreading = true

  /// Pictures smaller than this (about SD) decode faster than a worker hand-off costs.
  static let threadingMinMacroblocks = 1000

  private final class BJob {
    let picture: Vc1Picture
    let fwd: Vc1Picture?
    let bwd: Vc1Picture?
    let context: Vc1Context
    let packet: VideoPacketBuffer
    let done = DispatchGroup()
    init(picture: Vc1Picture, fwd: Vc1Picture?, bwd: Vc1Picture?, context: Vc1Context, packet: VideoPacketBuffer) {
      self.picture = picture
      self.fwd = fwd
      self.bwd = bwd
      self.context = context
      self.packet = packet
    }
  }

  /// What leaves next: a rendered picture (its time given on the way out) or a B-picture still
  /// decoding.
  private enum Pending {
    case rendered((pixels: CVPixelBuffer, durationNs: Int64?)?)
    case job(BJob)
  }

  private var pending: [Pending] = []
  private var jobs: [BJob] = []
  private var freeContexts: [(Vc1Context, VideoPacketBuffer)] = []
  private static let workers = DispatchQueue(label: "dovo.vc1.b", qos: .userInitiated, attributes: .concurrent)
  private var needKeyframe = true
  private var haveSequence = false
  private let advanced: Bool
  /// The time of the packet being decoded.
  private var packetPts: Int64 = 0

  /// Sprite streams: the newest and the previous sprite.
  private let spriteMode: Bool
  private var spriteCur: Vc1Picture?
  private var spritePrev: Vc1Picture?

  private(set) var width: Int
  private(set) var height: Int

  /// A decoder for a VFW track with FourCC WMV3, WMVP, WVC1, WMVA or WVP2.
  static func make(header: VfwBitmapHeader, track: MediaTrack) -> NativeVideoDecoder? {
    let w = header.width > 0 ? header.width : track.width
    let h = abs(header.height) > 0 ? abs(header.height) : track.height
    let advanced: Bool, sprite: Bool
    switch header.fourCC {
    case "WMV3": (advanced, sprite) = (false, false)
    case "WMVP": (advanced, sprite) = (false, true)
    case "WVC1", "WMVA": (advanced, sprite) = (true, false)
    case "WVP2": (advanced, sprite) = (true, true)
    default: return nil
    }
    return Vc1Decoder(advanced: advanced, sprite: sprite, extraData: header.extraData, width: w, height: h,
                      frameDurationNs: track.defaultDurationNs)
  }

  init?(advanced: Bool, sprite: Bool = false, extraData: Data, width: Int, height: Int, frameDurationNs: Int64?) {
    // Coded sizes are at most 4096 × 4096 in every profile; a container giving more is damaged.
    guard width >= 0, height >= 0, width <= 8192, height <= 8192 else { return nil }
    self.advanced = advanced
    spriteMode = sprite
    self.width = width
    self.height = height
    timestamps.frameDurationNs = frameDurationNs
    if advanced {
      if !extraData.isEmpty { process(extraData, headersOnly: true) }
      // Sprites are coded at the entry point's size; the output keeps the track's size.
      if sprite { guard haveSequence, width > 0, height > 0 else { return nil } }
    } else {
      guard extraData.count >= 4, width > 0, height > 0 else { return nil }
      extraData.withUnsafeBytes { packet.load($0) }
      var bits = packet.reader()
      guard let seq = Vc1Sequence.parseSimpleMain(&bits, width: width, height: height),
            seq.resSprite == sprite else { return nil }
      ctx.seq = seq
      ctx.configure(width: seq.codedWidth, height: seq.codedHeight)
      haveSequence = true
    }
    if sprite {
      let sw = ctx.seq.codedWidth, sh = ctx.seq.codedHeight
      guard sw > 0, sh > 0, sw & 1 == 0, sh & 1 == 0, sw <= 1 << 14, sh <= 1 << 14,
            width <= 1 << 14, height <= 1 << 14 else { return nil }
    }
  }

  // MARK: NativeVideoDecoder

  func decode(_ data: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    packetPts = ptsNs
    timestamps.push(ptsNs)
    var out: [NativePicture] = []
    if data.isEmpty {
      noPicture()
    } else if advanced {
      process(data, headersOnly: false, into: &out)
    } else {
      decodeSimpleMain(data, into: &out)
    }
    drainPending(into: &out, wait: false)
    return out
  }

  func flush() -> [NativePicture] {
    var out: [NativePicture] = []
    drainPending(into: &out, wait: true)
    if let held = heldAnchor {
      emit(held, into: &out)
      heldAnchor = nil
    }
    return out
  }

  func reset() {
    for job in jobs { job.done.wait() }
    for case .job(let job) in pending { finish(job) }
    pending.removeAll()
    jobs.removeAll()
    lastAnchor = nil
    prevAnchor = nil
    heldAnchor = nil
    spriteCur = nil
    spritePrev = nil
    ctx.fwd = nil
    ctx.bwd = nil
    ctx.cur = nil
    ctx.pendingIntensity.removeAll()
    timestamps.removeAll()
    needKeyframe = true
  }

  /// The packet being decoded makes no picture: its time is given back.
  private func noPicture() {
    timestamps.drop(packetPts)
  }

  // MARK: Simple / Main

  private func decodeSimpleMain(_ data: Data, into out: inout [NativePicture]) {
    guard haveSequence else { noPicture(); return }
    data.withUnsafeBytes { packet.load($0) }
    ctx.bits = packet.reader()
    if spriteMode {
      decodeSprite(into: &out) { [ctx] in ctx.parseSimpleMainHeader() }
      return
    }
    if data.count <= 2 {
      // A dropped frame: a skipped P picture, the last anchor shown again.
      if let anchor = lastAnchor { repeatAnchor(anchor, into: &out) } else { noPicture() }
      return
    }
    guard ctx.parseSimpleMainHeader() else { noPicture(); return }
    ctx.rptfrm = 0
    ctx.rff = false
    decodePicture(into: &out, threaded: { c, _ in c.x8Picture ? c.decodeX8Picture() : c.decodeRows(0, c.mbHeight) }) { [ctx] in
      ctx.x8Picture ? ctx.decodeX8Picture() : ctx.decodeRows(0, ctx.mbHeight)
    }
  }

  // MARK: Advanced

  /// Splits [data] into start-code units and handles them; a frame without start codes is one
  /// frame unit.
  private func process(_ data: Data, headersOnly: Bool) {
    var sink: [NativePicture] = []
    process(data, headersOnly: headersOnly, into: &sink)
  }

  private func process(_ data: Data, headersOnly: Bool, into out: inout [NativePicture]) {
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      let n = raw.count
      var units: [Unit] = []
      var i = 0
      var current: (UInt8, Int)?
      while i + 3 < n {
        if raw[i] == 0, raw[i + 1] == 0, raw[i + 2] == 1 {
          if let c = current { units.append((c.0, c.1, i)) }
          current = (raw[i + 3], i + 4)
          i += 4
        } else {
          i += 1
        }
      }
      if let c = current { units.append((c.0, c.1, n)) }
      if units.isEmpty && !headersOnly {
        units = [(Vc1StartCode.frame.rawValue, 0, n)]
      } else if !units.isEmpty && units[0].start > 4 && !headersOnly && raw[0] != 0 {
        // Frame data before the first start code (a frame header without its own code).
        units.insert((Vc1StartCode.frame.rawValue, 0, units[0].start - 4), at: 0)
      }
      var frameUnits: [Unit] = []
      for u in units {
        let slice = UnsafeRawBufferPointer(rebasing: raw[u.start..<u.end])
        switch Vc1StartCode(rawValue: u.code) {
        case .sequence:
          packet.loadUnescaped(slice)
          var bits = packet.reader()
          if var seq = Vc1Sequence.parseAdvanced(&bits) {
            seq.hasEntryPoint = false
            ctx.seq = seq
            haveSequence = true
          }
        case .entryPoint:
          guard haveSequence else { continue }
          packet.loadUnescaped(slice)
          var bits = packet.reader()
          ctx.seq.parseEntryPoint(&bits)
          if ctx.seq.codedWidth > 0, ctx.seq.codedHeight > 0 {
            if !spriteMode {
              width = ctx.seq.codedWidth
              height = ctx.seq.codedHeight
            }
            ctx.configure(width: ctx.seq.codedWidth, height: ctx.seq.codedHeight)
          }
        case .frame, .field, .slice:
          frameUnits.append(u)
        default:
          break
        }
      }
      guard !headersOnly else { return }
      guard !frameUnits.isEmpty else { noPicture(); return }
      decodeAdvancedFrame(raw, units: frameUnits, into: &out)
    }
  }

  private func decodeAdvancedFrame(_ raw: UnsafeRawBufferPointer, units: [Unit], into out: inout [NativePicture]) {
    guard haveSequence, ctx.seq.hasEntryPoint || ctx.seq.codedWidth > 0 else { noPicture(); return }
    if ctx.mbWidth == 0 {
      if !spriteMode {
        width = ctx.seq.codedWidth
        height = ctx.seq.codedHeight
      }
      ctx.configure(width: ctx.seq.codedWidth, height: ctx.seq.codedHeight)
    }
    // Group: the frame unit with its slices, then optionally a field unit with its slices.
    var first: [Unit] = []
    var second: [Unit] = []
    for u in units {
      if u.code == Vc1StartCode.field.rawValue { second.append(u); continue }
      if second.isEmpty { first.append(u) } else { second.append(u) }
    }
    guard let head = first.first, head.code == Vc1StartCode.frame.rawValue else { noPicture(); return }
    packet.loadUnescaped(UnsafeRawBufferPointer(rebasing: raw[head.start..<head.end]))
    ctx.bits = packet.reader()
    if spriteMode {
      decodeSprite(into: &out) { [ctx] in ctx.parseAdvancedHeader(second: false) && ctx.fcm != .field }
      return
    }
    guard ctx.parseAdvancedHeader(second: false) else { noPicture(); return }
    if ctx.skippedPicture {
      if let anchor = lastAnchor { repeatAnchor(anchor, into: &out) } else { noPicture() }
      return
    }
    // A progressive B-picture's units, owned, for a worker.
    var threaded: ((Vc1Context, VideoPacketBuffer) -> Bool)?
    if Self.frameThreading, ctx.pictType == .b, !ctx.fieldMode, second.isEmpty {
      let owned = Data(raw)
      threaded = { c, packet in owned.withUnsafeBytes { Self.decodeSlices($0, first, ctx: c, packet: packet) } }
    }
    decodePicture(into: &out, threaded: threaded) { [self] in
      guard decodeSlices(raw, first) else { return false }
      if ctx.fieldMode {
        // Second field.
        ctx.finishPicture()
        guard let fieldHead = second.first else { return false }
        packet.loadUnescaped(UnsafeRawBufferPointer(rebasing: raw[fieldHead.start..<fieldHead.end]))
        ctx.bits = packet.reader()
        guard ctx.parseAdvancedHeader(second: true) else { return false }
        startField()
        return decodeSlices(raw, second)
      }
      return true
    }
  }

  /// Decodes the rows of a picture's first unit (already parsed into `ctx.bits`) and its slices.
  /// A slice starts at SLICE_ADDR (counted in frame rows of the whole picture for the second
  /// field of a field pair) and may repeat the picture header (PIC_HEADER_FLAG).
  private func decodeSlices(_ raw: UnsafeRawBufferPointer, _ units: [Unit]) -> Bool {
    Self.decodeSlices(raw, units, ctx: ctx, packet: packet)
  }

  private static func decodeSlices(_ raw: UnsafeRawBufferPointer, _ units: [Unit], ctx: Vc1Context,
                                   packet: VideoPacketBuffer) -> Bool {
    var bounds: [(row: Int, unit: Int)] = [(0, 0)]
    for (k, u) in units.enumerated() where k > 0 && u.code == Vc1StartCode.slice.rawValue {
      guard u.end - u.start >= 2 else { continue }
      let address = (Int(raw[u.start]) << 1) | Int(raw[u.start + 1] >> 7)
      let row = ctx.fieldMode ? address % ctx.mbHeight : address
      guard row > bounds[bounds.count - 1].row, row < ctx.mbHeight else { continue }
      bounds.append((row, k))
    }
    var ok = true
    for (index, b) in bounds.enumerated() {
      let end = index + 1 < bounds.count ? bounds[index + 1].row : ctx.mbHeight
      if b.unit != 0 {
        let u = units[b.unit]
        packet.loadUnescaped(UnsafeRawBufferPointer(rebasing: raw[u.start..<u.end]))
        ctx.bits = packet.reader(bitOffset: 9)
        if ctx.bits.flag() {
          guard ctx.parseRepeatedHeader() else { ok = false; continue }
        }
        // Escape mode 3 lengths are signalled again by the first escape of each slice.
        ctx.esc3LevelLength = 0
        ctx.esc3RunLength = 0
      }
      if !ctx.decodeRows(b.row, end) { ok = false }
    }
    return ok
  }

  // MARK: Pictures

  private func newPicture() -> Vc1Picture {
    let w = ctx.mbWidth, h = ctx.mbHeightFrame
    let picture: Vc1Picture
    if let i = sparePictures.firstIndex(where: { $0.mbWidth == w && $0.mbHeight == h }) {
      picture = sparePictures.remove(at: i)
      picture.resetIntensity()
    } else {
      picture = Vc1Picture(frame: framePool.frame(width: w * 16, height: h * 16), mbWidth: w, mbHeight: h)
    }
    picture.codedWidth = ctx.width
    picture.codedHeight = ctx.height
    picture.repeatFrames = ctx.rptfrm
    picture.repeatField = ctx.rff
    picture.panScan = ctx.panScan
    return picture
  }

  private func recycle(_ picture: Vc1Picture?) {
    guard let picture, picture !== lastAnchor, picture !== prevAnchor, picture !== heldAnchor,
          picture !== spriteCur, picture !== spritePrev, sparePictures.count < 4,
          !jobs.contains(where: { $0.picture === picture || $0.fwd === picture || $0.bwd === picture }) else { return }
    sparePictures.append(picture)
  }

  /// Whether [picture] can serve as a reference of the picture being decoded (same coded size).
  private func usable(_ picture: Vc1Picture?) -> Vc1Picture? {
    guard let picture, picture.mbWidth == ctx.mbWidth, picture.mbHeight == ctx.mbHeightFrame else { return nil }
    return picture
  }

  /// Per-field setup after a header has been parsed.
  private func startField() {
    ctx.resetPictureState()
    ctx.applyPendingIntensity()
    ctx.prepareReferenceMaps()
  }

  /// Sets up references for the parsed picture header, runs [body] (the macroblock rows of all
  /// fields), finishes and emits the picture in presentation order.
  private func decodePicture(into out: inout [NativePicture],
                             threaded: ((Vc1Context, VideoPacketBuffer) -> Bool)? = nil, _ body: () -> Bool) {
    let isB = ctx.pictType == .b
    let intra = ctx.pictType == .i || ctx.isBI
    if needKeyframe {
      guard intra && !isB else { noPicture(); return }
      needKeyframe = false
    }
    let last = usable(lastAnchor), prev = usable(prevAnchor)
    if isB && !ctx.isBI {
      guard prev != nil || ctx.fcm == .field, last != nil else { noPicture(); return }
      ctx.fwd = prev ?? last
      ctx.bwd = last
    } else {
      ctx.fwd = last
      ctx.bwd = nil
      if ctx.pictType == .p && last == nil { noPicture(); return }
    }
    let picture = newPicture()
    picture.type = ctx.pictType
    picture.fcm = ctx.fcm
    picture.rangeReduced = ctx.rangeredfrm
    picture.rangeMapY = ctx.seq.rangeMapY
    picture.rangeMapUV = ctx.seq.rangeMapUV
    picture.multires = ctx.seq.multires ? ctx.multiresScale : 0
    if intra { picture.clearDirect() }
    if isB, let threaded, Self.frameThreading, ctx.mbWidth * ctx.mbHeightFrame >= Self.threadingMinMacroblocks, !ctx.fieldMode, ctx.pendingIntensity.isEmpty, !ctx.intcomp, !spriteMode {
      startB(picture, threaded)
      return
    }
    // Intensity compensation rewrites the references' maps, which B-pictures in flight read.
    if !ctx.pendingIntensity.isEmpty { for job in jobs { job.done.wait() } }
    ctx.cur = picture
    startField()
    _ = body()
    ctx.finishPicture()
    ctx.cur = nil
    ctx.fwd = nil
    ctx.bwd = nil
    if isB {
      emit(picture, into: &out)
      recycle(picture)
    } else {
      pushAnchor(picture, into: &out)
    }
  }

  /// Makes [picture] the newest anchor and lets the one before it go out.
  private func pushAnchor(_ picture: Vc1Picture, into out: inout [NativePicture]) {
    if let held = heldAnchor { emit(held, into: &out) }
    let dropped = prevAnchor
    prevAnchor = lastAnchor
    lastAnchor = picture
    heldAnchor = picture
    recycle(dropped)
  }

  /// A skipped picture (8.4.1): a P picture identical to its reference, which it becomes for what
  /// follows; shown for its own packet's time.
  private func repeatAnchor(_ anchor: Vc1Picture, into out: inout [NativePicture]) {
    let picture = newPicture()
    picture.copyAsSkipped(of: anchor)
    picture.repeatFrames = ctx.rptfrm
    picture.repeatField = ctx.rff
    pushAnchor(picture, into: &out)
  }

  // MARK: Sprites

  /// A sprite packet: two flags (new sprite, two sprites), the new sprite's I picture when there
  /// is one ([parseHeader] reads its header), then the placement data. Emits the composed output.
  private func decodeSprite(into out: inout [NativePicture], parseHeader: () -> Bool) {
    let newSprite = !ctx.bits.flag()
    var twoSprites = ctx.bits.flag()
    if newSprite {
      guard parseHeader(), ctx.pictType == .i, !ctx.isBI else { noPicture(); return }
      let picture = newPicture()
      picture.type = .i
      picture.fcm = ctx.fcm
      picture.clearDirect()
      ctx.fwd = nil
      ctx.bwd = nil
      ctx.cur = picture
      startField()
      _ = ctx.x8Picture ? ctx.decodeX8Picture() : ctx.decodeRows(0, ctx.mbHeight)
      ctx.finishPicture()
      ctx.cur = nil
      let dropped = spritePrev
      spritePrev = spriteCur
      spriteCur = picture
      recycle(dropped)
    }
    guard let current = spriteCur, let transforms = Vc1Sprites.parse(&ctx.bits, twoSprites: twoSprites) else {
      noPicture()
      return
    }
    if twoSprites && spritePrev == nil { twoSprites = false }
    let sprites = twoSprites ? [current.frame, spritePrev!.frame] : [current.frame]
    let frame = displayPool.frame(width: (width + 15) & ~15, height: (height + 15) & ~15)
    Vc1Sprites.draw(into: frame, width: width, height: height, sprites: sprites,
                    spriteWidth: ctx.seq.codedWidth, spriteHeight: ctx.seq.codedHeight,
                    transforms: Array(transforms.prefix(sprites.count)))
    let pts = timestamps.pop()
    if let buffer = output.pixelBuffer(frame, width: width, height: height) {
      out.append(NativePicture(pixels: buffer, ptsNs: pts, durationNs: timestamps.frameDurationNs))
    }
    displayPool.recycle(frame)
  }

  // MARK: Output

  /// The display duration of one frame: the track's, else the sequence frame rate's.
  private var frameDuration: Int64? {
    if let d = timestamps.frameDurationNs { return d }
    if let rate = ctx.seq.frameRate, rate.num > 0 { return Int64(rate.den) * 1_000_000_000 / Int64(rate.num) }
    return nil
  }

  /// Starts the B-picture [picture] (its header parsed into `ctx`) on a worker: [body] decodes its
  /// rows on the worker's context.
  private func startB(_ picture: Vc1Picture, _ body: @escaping (Vc1Context, VideoPacketBuffer) -> Bool) {
    let (context, packetCopy) = freeContexts.popLast() ?? (Vc1Context(), VideoPacketBuffer())
    context.adoptPictureState(from: ctx)
    // The frame unit as parsed so far, read on from where the header ended.
    packetCopy.load(UnsafeRawBufferPointer(start: packet.bytes, count: packet.count))
    context.bits = packetCopy.reader(bitOffset: ctx.bits.position)
    context.fwd = ctx.fwd
    context.bwd = ctx.bwd
    context.cur = picture
    ctx.fwd = nil
    ctx.bwd = nil
    let job = BJob(picture: picture, fwd: context.fwd, bwd: context.bwd, context: context, packet: packetCopy)
    jobs.append(job)
    pending.append(.job(job))
    Self.workers.async(group: job.done) {
      context.resetPictureState()
      context.applyPendingIntensity()
      context.prepareReferenceMaps()
      _ = body(context, packetCopy)
      context.finishPicture()
    }
  }

  /// Moves what is ready at the front of [pending] (all of it with [wait]) to [out], in order.
  private func drainPending(into out: inout [NativePicture], wait: Bool) {
    while let first = pending.first {
      switch first {
      case .rendered(let rendered):
        deliver(rendered, into: &out)
      case .job(let job):
        if wait { job.done.wait() } else if job.done.wait(timeout: .now()) != .success { return }
        jobs.removeAll { $0 === job }
        deliver(render(job.picture), into: &out)
        finish(job)
      }
      pending.removeFirst()
    }
  }

  /// Lets a finished job's context and pictures go back to their pools.
  private func finish(_ job: BJob) {
    job.context.cur = nil
    job.context.fwd = nil
    job.context.bwd = nil
    if freeContexts.count < 4 { freeContexts.append((job.context, job.packet)) }
    jobs.removeAll { $0 === job }
    recycle(job.picture)
    recycle(job.fwd)
    recycle(job.bwd)
  }

  /// [picture] (or nothing) out with the next presentation time.
  private func deliver(_ rendered: (pixels: CVPixelBuffer, durationNs: Int64?)?, into out: inout [NativePicture]) {
    let pts = timestamps.pop()
    guard let rendered else { return }
    out.append(NativePicture(pixels: rendered.pixels, ptsNs: pts, durationNs: rendered.durationNs))
  }

  /// Converts [picture] to a pixel buffer with the next presentation time (after the B-pictures
  /// still decoding before it).
  private func emit(_ picture: Vc1Picture, into out: inout [NativePicture]) {
    let rendered = render(picture)
    if pending.isEmpty { deliver(rendered, into: &out) } else { pending.append(.rendered(rendered)) }
  }

  /// [picture] as a pixel buffer and its display duration.
  private func render(_ picture: Vc1Picture) -> (pixels: CVPixelBuffer, durationNs: Int64?)? {
    var lumaMap: [UInt8]?, chromaMap: [UInt8]?
    if picture.rangeReduced {
      let expand: [UInt8] = (0..<256).map { UInt8(clamping: (($0 - 128) << 1) + 128) }
      lumaMap = expand
      chromaMap = expand
    }
    if let y = picture.rangeMapY {
      lumaMap = (0..<256).map { UInt8(clamping: ((($0 - 128) * (y + 9) + 4) >> 3) + 128) }
    }
    if let uv = picture.rangeMapUV {
      chromaMap = (0..<256).map { UInt8(clamping: ((($0 - 128) * (uv + 9) + 4) >> 3) + 128) }
    }
    if let m = ctx.seq.colourMatrix {
      output.matrix = m == 1 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : (m == 6 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : nil)
    }
    // Multiresolution pictures are upsampled to the display size (Annex B).
    var source = picture.frame
    var upsampled: VideoFrame?
    if picture.multires != 0 {
      let frame = displayPool.frame(width: (width + 15) & ~15, height: (height + 15) & ~15)
      frame.upsample(from: picture.frame, lumaWidth: picture.codedWidth, lumaHeight: picture.codedHeight,
                     horizontal: picture.multires & 1 != 0, vertical: picture.multires & 2 != 0)
      source = frame
      upsampled = frame
    }
    // Each picture at its own coded size: an entry point may change the size while earlier
    // pictures still wait for output (multiresolution pictures were upsampled to the full size).
    let outWidth = picture.multires == 0 && picture.codedWidth > 0 ? picture.codedWidth : width
    let outHeight = picture.multires == 0 && picture.codedHeight > 0 ? picture.codedHeight : height
    let buffer: CVPixelBuffer? = lumaMap.withOptionalPointer { lp in
      chromaMap.withOptionalPointer { cp in
        output.pixelBuffer(source, width: outWidth, height: outHeight, lumaMap: lp, chromaMap: cp)
      }
    }
    if let upsampled { displayPool.recycle(upsampled) }
    guard let buffer else { return nil }
    // Pulldown: RPTFRM repeats the frame, RFF one field.
    var duration = frameDuration
    if let d = duration {
      if picture.repeatFrames > 0 {
        duration = d * Int64(1 + picture.repeatFrames)
      } else if picture.repeatField {
        duration = d + d / 2
      }
    }
    return (buffer, duration)
  }
}

private extension Optional where Wrapped == [UInt8] {
  func withOptionalPointer<R>(_ body: (UnsafePointer<UInt8>?) -> R) -> R {
    guard let array = self else { return body(nil) }
    return array.withUnsafeBufferPointer { body($0.baseAddress) }
  }
}
