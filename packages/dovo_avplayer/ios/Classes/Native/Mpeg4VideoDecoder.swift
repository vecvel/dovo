// OWNER: NAT-08
//
// Dovo's own MPEG-4 Part 2 visual decoder (ISO/IEC 14496-2, Simple and Advanced Simple profiles)
// with ITU-T H.263 baseline and the H.263 variant of Flash video on the same macroblock layer
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5):
//
// - VOPs: I, P, B and S (global motion compensation); not-coded VOPs repeat the last reference.
// - Macroblocks: intra with DC / AC prediction and its three scans, inter with one or four vectors,
//   half or quarter sample motion, field (interlaced) prediction and field DCT, GMC macroblocks,
//   B macroblocks in direct, forward, backward and interpolated mode.
// - Quantisation: H.263 and MPEG (matrices, mismatch control); intra DC by its own code or with
//   the AC codes (intra_dc_vlc_thr); the three escape modes.
// - Error resilience: resync markers with video packet headers (and their header extension), data
//   partitioning with or without reversible codes (the texture partition read forwards), H.263 GOB
//   headers; damaged macroblocks are concealed from the reference picture.
// - Packed bitstreams (two VOPs in one AVI chunk, then a not-coded placeholder) decode like any
//   other: every VOP of a packet is decoded in turn and its time comes from the VOP clock.
// - Pictures leave in presentation order (a reference is held until the next one arrives unless
//   the layer is low-delay); times follow the VOP clock anchored to the packets' times.
//
// Pictures are 4:2:0 bi-planar CVPixelBuffers from an IOSurface-backed pool (BiPlanarPicturePool).

import CoreVideo
import Foundation

final class Mpeg4VideoDecoder: NativeVideoDecoder {
  enum Syntax { case mpeg4, h263, flash }

  let syntax: Syntax
  private(set) var width = 0
  private(set) var height = 0
  private let defaultDurationNs: Int64?

  private let buffer = M4vPacketBuffer()
  private var vol: M4vVol?
  private var visualVerid = 1
  private var colour = MediaColour()

  // Geometry and pictures.
  private var mbW = 0, mbH = 0, mbCount = 0
  /// Where a reference's edge samples start repeating outwards: the macroblock grid (the samples
  /// decoded past the display size stay part of the reference), as encoders predict; the display
  /// size for the old encoders that padded from there.
  private var edgeWidth: Int { quirks.displayEdges ? width : mbW * 16 }
  private var edgeHeight: Int { quirks.displayEdges ? height : mbH * 16 }
  private var store: MbStore?
  private var older: M4vFrame?
  private var previous: M4vFrame?
  private var work: M4vFrame?
  private var pool: BiPlanarPicturePool?
  private var refCount = 0
  private var pendingNs: Int64?
  private var output: [NativePicture] = []

  // The VOP clock.
  private var timeBase = 0
  private var lastTimeBase = 0
  private var lastNonBTicks = 0
  private var ppTicks = 0
  private var pbTicks = 0
  private var ppFieldTicks = 4, pbFieldTicks = 2
  private var frameTicks = 0
  private var maxTicks = Int.min
  private var anchor: (ticks: Int, ns: Int64)?

  /// The encoder that wrote the stream (user data, else the container's FourCC) and the decoding
  /// behaviour that follows from it.
  private var encoder = M4vEncoder()
  private let fourCC: String?
  private var quirks = M4vQuirks()

  // The picture being decoded.
  private var vop = M4vVop()
  private var qpel = false
  private var interlaced = false
  private var packetSerial: Int32 = 0
  private var currentPacket: Int32 = 0
  private var running = 1
  private var scan: UnsafePointer<UInt8> = M4vDecoderScans.zigzag
  private var gmc = M4vGmc()
  /// Whether the texture being read uses the reversible codes (the texture partition of a
  /// data-partitioned packet when the layer says reversible_vlc).
  private var reversibleTexture = false
  private let blocks = UnsafeMutablePointer<Int16>.allocate(capacity: 64 * 6)
  private let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 24 * 48)

  // MARK: Frame threading

  /// B-pictures decode on worker threads beside the next anchor (they are never references): each
  /// on its own context and target frame, reading the two anchors and the macroblock store of the
  /// newer one. Anchors write the other of two stores, and an anchor waits only for B-pictures
  /// that still read the frame or store it is about to overwrite (those of two anchors back).
  /// Pictures leave in display order; a B-picture still decoding holds back what follows it.
  /// The harness turns it off to check that both ways give identical pictures.
  nonisolated(unsafe) static var frameThreading = true

  /// Pictures smaller than this (about SD) decode faster than a worker hand-off costs.
  static let threadingMinMacroblocks = 1000

  /// One B-picture decoding on a worker.
  private final class BJob {
    let frame: M4vFrame
    let past: M4vFrame
    let future: M4vFrame
    let store: MbStore
    let context: Mpeg4VideoDecoder
    let ns: Int64
    let done = DispatchGroup()
    init(frame: M4vFrame, past: M4vFrame, future: M4vFrame, store: MbStore, context: Mpeg4VideoDecoder, ns: Int64) {
      self.frame = frame
      self.past = past
      self.future = future
      self.store = store
      self.context = context
      self.ns = ns
    }
  }

  /// What leaves next, in display order: pictures ready to go and B-pictures still decoding.
  private enum Pending {
    case picture(NativePicture)
    case job(BJob)
  }

  private var pending: [Pending] = []
  private var jobs: [BJob] = []
  private var spareStore: MbStore?
  private var freeBFrames: [M4vFrame] = []
  private var freeContexts: [Mpeg4VideoDecoder] = []
  private var packetData = Data()
  /// The time-increment widths still consistent with every VOP read since the VOL's own width
  /// failed (nil while it holds); one left becomes the stream's width.
  private var timeBitsCandidates: Set<Int>?
  private static let workers = DispatchQueue(label: "dovo.m4v.b", qos: .userInitiated, attributes: .concurrent)

  init(syntax: Syntax, config: Data?, defaultDurationNs: Int64?, fourCC: String? = nil) {
    self.syntax = syntax
    self.fourCC = fourCC
    self.defaultDurationNs = defaultDurationNs
    if let config, syntax == .mpeg4 {
      buffer.load(config)
      readHeaders(in: 0..<buffer.count)
    }
  }

  deinit {
    blocks.deallocate()
    scratch.deallocate()
  }

  // MARK: - NativeVideoDecoder

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    guard !packet.isEmpty else { return [] }
    buffer.load(packet)
    packetData = packet
    output.removeAll(keepingCapacity: true)
    switch syntax {
    case .mpeg4: decodeMpeg4Packet(ptsNs: ptsNs)
    case .h263, .flash: decodeH263Packet(ptsNs: ptsNs)
    }
    drainPending(wait: false)
    return output
  }

  func flush() -> [NativePicture] {
    output.removeAll(keepingCapacity: true)
    drainPending(wait: true)
    if let ns = pendingNs, let previous { emit(previous, ns) }
    pendingNs = nil
    return output
  }

  func reset() {
    // B-pictures in flight finish first (they read frames this decoder keeps), then go unseen.
    for job in jobs { job.done.wait() }
    for case .job(let job) in pending { recycle(job) }
    pending.removeAll()
    jobs.removeAll()
    refCount = 0
    pendingNs = nil
    anchor = nil
    maxTicks = .min
  }

  // MARK: - Packets

  private func decodeMpeg4Packet(ptsNs: Int64) {
    let codes = buffer.startCodes()
    var vops: [(header: M4vVop, start: Int, end: Int, ticks: Int)] = []
    for (n, at) in codes.enumerated() {
      let end = n + 1 < codes.count ? codes[n + 1] - 3 : buffer.count
      guard at < buffer.count else { continue }
      let code = buffer.bytes[at]
      if code == 0xB6 {
        guard var vol, vol.isSupported else { continue }
        // A VOL whose time-increment width disagrees with its VOPs (some encoders wrote one):
        // the width every VOP header reads as valid with, found over a few VOPs.
        let probe = M4vBitReader(buffer, from: at + 1, to: end)
        let widths = M4vVop.plausibleTimeBits(probe, vol: vol)
        if !widths.isEmpty, !widths.contains(vol.timeIncrementBits) || timeBitsCandidates != nil {
          let narrowed = (timeBitsCandidates ?? widths).intersection(widths)
          timeBitsCandidates = narrowed.isEmpty ? widths : narrowed
          if let only = timeBitsCandidates, only.count == 1, let width = only.first {
            vol.timeIncrementBits = width
            self.vol = vol
            timeBitsCandidates = nil
          } else if let guess = timeBitsCandidates?.max(), !widths.contains(vol.timeIncrementBits) {
            // Until it settles, the widest consistent width reads this header.
            vol.timeIncrementBits = guess
          }
        }
        var r = M4vBitReader(buffer, from: at + 1, to: end)
        guard let header = M4vVop.parse(&r, vol: vol) else { continue }
        vops.append((header, r.position, end, clockTicks(header, vol)))
      } else {
        readHeaders(in: (at - 3)..<end)
      }
    }
    guard let vol, let last = vops.last else { return }
    let res = vol.timeResolution
    func ns(_ ticks: Int) -> Int64 {
      guard res > 0, let anchor else { return ptsNs }
      return anchor.ns + Int64((Double(ticks - anchor.ticks) * 1_000_000_000 / Double(res)).rounded())
    }
    if res > 0, anchor == nil || abs(ns(last.ticks) - ptsNs) > 1_000_000_000 { anchor = (last.ticks, ptsNs) }
    for v in vops {
      decodePicture(v.header, start: v.start, end: v.end, ns: ns(v.ticks), ticks: v.ticks)
    }
  }

  private func decodeH263Packet(ptsNs: Int64) {
    var r = M4vBitReader(buffer)
    let parsed = syntax == .flash ? M4vVop.parseFlash(&r) : M4vVop.parseH263(&r)
    guard let (header, w, h) = parsed else { return }
    if vol == nil || vol!.width != w || vol!.height != h { vol = M4vVol.shortHeader(width: w, height: h) }
    decodePicture(header, start: r.position, end: buffer.count, ns: ptsNs, ticks: nil)
  }

  /// Visual object sequence, visual object and video object layer headers in [range].
  private func readHeaders(in range: Range<Int>) {
    for at in buffer.startCodes(from: range.lowerBound, to: range.upperBound) where at < range.upperBound {
      var r = M4vBitReader(buffer, from: at + 1, to: range.upperBound)
      let code = buffer.bytes[at]
      switch code {
      case 0xB2:
        // user_data: up to 255 bytes of text before the next start code.
        var text: [UInt8] = []
        var i = at + 1
        while i < range.upperBound, text.count < 255, !buffer.startCode(at: i) {
          text.append(buffer.bytes[i])
          i += 1
        }
        encoder.read(text)
      case 0xB5:
        if r.flag() {
          visualVerid = r.read(4)
          r.skip(3)
        }
        if r.read(4) == 1, r.flag() { // video, video_signal_type
          r.skip(3)
          colour.fullRange = r.flag()
          if r.flag() {
            colour.primaries = r.read(8)
            colour.transfer = r.read(8)
            colour.matrix = r.read(8)
          }
        }
      case 0x20...0x2F:
        guard var parsed = M4vVol.parse(&r, visualVerid: visualVerid) else { continue }
        parsed.colour = colour
        vol = parsed
      default:
        break
      }
    }
  }

  /// The VOP's display time in ticks of the layer's time base (and the B-frame distances).
  private func clockTicks(_ v: M4vVop, _ vol: M4vVol) -> Int {
    let res = max(vol.timeResolution, 1)
    if v.type != .b {
      var base = timeBase + v.moduloTimeBase
      var t = base * res + v.timeIncrement
      // One encoder (FourCC UMP4) leaves out the second boundaries: time never runs backwards.
      if fourCC == "UMP4", t < lastNonBTicks {
        base += 1
        t += res
      }
      // The placeholder after a packed pair repeats a time already decoded and leaves the clock
      // alone; any other VOP, coded or not, moves it (a not-coded one still sets the distance the
      // next B-pictures scale by).
      if !v.coded, t <= maxTicks { return t }
      lastTimeBase = timeBase
      timeBase = base
      ppTicks = t - lastNonBTicks
      lastNonBTicks = t
      return t
    }
    let t = (lastTimeBase + v.moduloTimeBase) * res + v.timeIncrement
    pbTicks = ppTicks - (lastNonBTicks - t)
    // Field distances for direct mode on interlaced streams, in field periods counted from the
    // past reference (one frame period being the first B-picture's distance).
    if frameTicks == 0 { frameTicks = max(pbTicks, 1) }
    func fields(_ ticks: Int) -> Int { Self.roundedDiv(ticks, frameTicks) }
    let origin = fields(lastNonBTicks - ppTicks)
    ppFieldTicks = (fields(lastNonBTicks) - origin) * 2
    pbFieldTicks = (fields(t) - origin) * 2
    if ppFieldTicks <= pbFieldTicks || pbFieldTicks <= 1 {
      ppFieldTicks = 4
      pbFieldTicks = 2
    }
    return t
  }

  private static func roundedDiv(_ a: Int, _ b: Int) -> Int { (a >= 0 ? a + b / 2 : a - b / 2) / b }

  // MARK: - Pictures

  private func configure(width w: Int, height h: Int) -> Bool {
    if w == width, h == height, store != nil { return true }
    guard w > 0, h > 0, w <= 4096, h <= 4096 else { return false }
    // A new size: what is still decoding leaves first, at the old size.
    drainPending(wait: true)
    freeBFrames.removeAll()
    spareStore = nil
    width = w
    height = h
    mbW = (w + 15) / 16
    mbH = (h + 15) / 16
    mbCount = mbW * mbH
    store = MbStore(mbW: mbW, mbH: mbH)
    older = M4vFrame(width: mbW * 16, height: mbH * 16)
    previous = M4vFrame(width: mbW * 16, height: mbH * 16)
    work = M4vFrame(width: mbW * 16, height: mbH * 16)
    pool = BiPlanarPicturePool(width: w, height: h)
    refCount = 0
    pendingNs = nil
    return pool != nil
  }

  private var frameNs: Int64? {
    if let vol, vol.fixedRate, vol.fixedIncrement > 0, vol.timeResolution > 0, syntax == .mpeg4 {
      return Int64(vol.fixedIncrement) * 1_000_000_000 / Int64(vol.timeResolution)
    }
    return defaultDurationNs
  }

  private func emit(_ frame: M4vFrame, _ ns: Int64) {
    guard let pool, let pixels = pool.picture(from: frame, colour: colour) else { return }
    let picture = NativePicture(pixels: pixels, ptsNs: ns, durationNs: frameNs)
    if pending.isEmpty { output.append(picture) } else { pending.append(.picture(picture)) }
  }

  /// Moves the pictures at the front of [pending] that are ready (all of them with [wait]) to the
  /// output, in order.
  private func drainPending(wait: Bool) {
    while let first = pending.first {
      switch first {
      case .picture(let picture):
        output.append(picture)
      case .job(let job):
        if wait { job.done.wait() } else if job.done.wait(timeout: .now()) != .success { return }
        jobs.removeAll { $0 === job }
        if let pool, let pixels = pool.picture(from: job.frame, colour: colour) {
          output.append(NativePicture(pixels: pixels, ptsNs: job.ns, durationNs: frameNs))
        }
        recycle(job)
      }
      pending.removeFirst()
    }
  }

  private func recycle(_ job: BJob) {
    if job.frame.width == mbW * 16, job.frame.height == mbH * 16 { freeBFrames.append(job.frame) }
    job.context.older = nil
    job.context.previous = nil
    job.context.store = nil
    freeContexts.append(job.context)
  }

  /// Waits for the B-pictures that read [frame] or [store] (an anchor is about to overwrite them).
  private func waitForReaders(of frame: M4vFrame, _ store: MbStore?) {
    for job in jobs where job.past === frame || job.future === frame || job.store === store { job.done.wait() }
  }

  /// Starts the B-picture [header] (bits [start] ..< [end] of the current packet) on a worker.
  private func startB(_ header: M4vVop, start: Int, end: Int, ns: Int64) {
    guard let vol, let store, let past = older, let future = previous else { return }
    let frame = freeBFrames.popLast() ?? M4vFrame(width: mbW * 16, height: mbH * 16)
    let context = freeContexts.popLast() ?? Mpeg4VideoDecoder(syntax: syntax, config: nil, defaultDurationNs: nil)
    context.vol = vol
    context.visualVerid = visualVerid
    context.width = width
    context.height = height
    context.mbW = mbW
    context.mbH = mbH
    context.mbCount = mbCount
    context.store = store
    context.older = past
    context.previous = future
    context.vop = header
    context.qpel = qpel
    context.interlaced = interlaced
    context.ppTicks = ppTicks
    context.pbTicks = pbTicks
    context.ppFieldTicks = ppFieldTicks
    context.pbFieldTicks = pbFieldTicks
    context.quirks = quirks
    context.buffer.load(packetData)
    let job = BJob(frame: frame, past: past, future: future, store: store, context: context, ns: ns)
    jobs.append(job)
    pending.append(.job(job))
    let edgeWidth = edgeWidth, edgeHeight = edgeHeight
    Self.workers.async(group: job.done) {
      var r = M4vBitReader(context.buffer, from: start >> 3, to: end)
      r.seek(bit: start)
      context.decodeB(&r, into: frame)
      frame.extendEdges(visibleWidth: edgeWidth, visibleHeight: edgeHeight)
    }
  }

  private func decodePicture(_ header: M4vVop, start: Int, end: Int, ns: Int64, ticks: Int?) {
    guard let vol, configure(width: vol.width, height: vol.height) else { return }
    let lowDelay = vol.lowDelay || syntax != .mpeg4
    if let ticks {
      if !header.coded {
        // A placeholder for a picture already decoded (packed bitstreams), or a repeat.
        guard ticks > maxTicks, refCount > 0, let previous else { return }
        maxTicks = ticks
        if let pending = pendingNs { emit(previous, pending) }
        pendingNs = nil
        emit(previous, ns)
        return
      }
      if header.type != .b { maxTicks = max(maxTicks, ticks) }
    }
    if header.reducedResolution { return }
    if syntax == .mpeg4 {
      var identity = encoder
      identity.apply(fourCC: fourCC, vol: vol)
      quirks = M4vQuirks(identity)
    }
    switch header.type {
    case .i: break
    case .p, .s: guard refCount >= 1 else { return }
    case .b: guard refCount >= 2, !lowDelay else { return }
    }
    if header.droppable, refCount == 0 { return }
    guard let target = work else { return }
    vop = header
    qpel = vol.quarterSample && syntax == .mpeg4
    interlaced = vol.interlaced && syntax == .mpeg4
    if header.type == .s {
      gmc = M4vGmc(vop: header, vol: vol, qpel: qpel, edgeWidth: edgeWidth, edgeHeight: edgeHeight)
    }
    var r = M4vBitReader(buffer, from: start >> 3, to: end)
    r.seek(bit: start)
    if header.type == .b, Self.frameThreading, mbCount >= Self.threadingMinMacroblocks {
      startB(header, start: start, end: end, ns: ns)
      return
    }
    if header.type == .b {
      decodeB(&r, into: target)
      target.extendEdges(visibleWidth: edgeWidth, visibleHeight: edgeHeight)
      emit(target, ns)
      return
    }
    if Self.frameThreading {
      // This anchor writes the store of two anchors back (the newer one stays for the B-pictures
      // in flight) and the frame they may still read.
      if spareStore == nil { spareStore = MbStore(mbW: mbW, mbH: mbH) }
      swap(&store, &spareStore)
      waitForReaders(of: target, store)
    }
    decodeReference(&r, into: target)
    target.extendEdges(visibleWidth: edgeWidth, visibleHeight: edgeHeight)
    if let pending = pendingNs, let previous { emit(previous, pending) }
    pendingNs = nil
    // Rotate: the new picture becomes the newest reference.
    let freed = older
    older = previous
    previous = target
    work = freed
    refCount = min(refCount + 1, 2)
    if lowDelay { emit(target, ns) } else { pendingNs = ns }
  }

  // MARK: - I, P and S pictures

  private struct MbHeader {
    var type = 0 // 0 inter, 1 inter + q, 2 inter 4MV, 3 intra, 4 intra + q
    var cbp = 0
    var acPred = false
    var mcsel = false
    var notCoded = false
    var fieldDct = false
    var fieldPred = false
    var fieldRefs = 0
    var useDcVlc = false
    var qp = 1
    var dc: (Int, Int, Int, Int, Int, Int) = (0, 0, 0, 0, 0, 0)
    var mv = [SIMD2<Int32>](repeating: .zero, count: 4)
    var isIntra: Bool { type >= 3 }
  }

  private var resyncLength: Int {
    switch vop.type {
    case .i: return 17
    // At least 17 zeros in B-VOPs, even when both f_codes are 1 (14496-2 6.3.5.2).
    case .b: return 16 + max(vop.fcodeForward, vop.fcodeBackward, 2)
    default: return 16 + vop.fcodeForward
    }
  }

  /// A video packet header after a resync marker: the macroblock it starts at.
  private func readPacketHeader(_ r: inout M4vBitReader) -> Int? {
    guard let vol else { return nil }
    r.skipStuffing()
    r.skip(resyncLength)
    let mb = r.read(M4vVol.macroblockNumberBits(mbCount))
    let qp = r.read(vol.quantPrecision)
    if r.flag() { // header_extension_code
      while r.flag() { if r.overrun { return nil } }
      r.marker()
      r.skip(vol.timeIncrementBits)
      r.marker()
      r.skip(2) // vop_coding_type (the VOP header's stands)
      r.skip(3) // intra_dc_vlc_thr
      if vol.sprite == .gmc, vop.type == .s, vol.warpingPoints > 0 {
        _ = M4vVop.readTrajectory(&r, points: vol.warpingPoints)
      }
      if vop.type != .i { r.skip(3) }
      if vop.type == .b { r.skip(3) }
    }
    guard mb < mbCount, qp > 0, !r.overrun else { return nil }
    running = qp
    packetSerial &+= 1
    currentPacket = packetSerial
    return mb
  }

  private func decodeReference(_ r: inout M4vBitReader, into frame: M4vFrame) {
    guard let vol else { return }
    running = vop.quant
    packetSerial &+= 1
    currentPacket = packetSerial
    var mb = 0
    if vol.dataPartitioned, syntax == .mpeg4 {
      decodePartitioned(&r, into: frame)
      return
    }
    while mb < mbCount {
      let mbx = mb % mbW, mby = mb / mbW
      if mb > 0, syntax == .mpeg4, vol.resyncMarkers, r.atResyncMarker(length: resyncLength) {
        guard let next = readPacketHeader(&r) else { break }
        while mb < min(next, mbCount) {
          conceal(mb, frame)
          mb += 1
        }
        mb = next
        continue
      }
      if syntax == .h263, mbx == 0, mby > 0, vop.gobRows > 0, mby % vop.gobRows == 0 { readGobHeader(&r) }
      if !decodeMacroblock(&r, mbx: mbx, mby: mby, frame: frame) {
        // Damage: conceal up to the next video packet (or the end).
        if syntax == .mpeg4, vol.resyncMarkers, r.findResyncMarker(length: resyncLength),
           let next = readPacketHeaderAligned(&r), next > mb {
          while mb < next {
            conceal(mb, frame)
            mb += 1
          }
          continue
        }
        while mb < mbCount {
          conceal(mb, frame)
          mb += 1
        }
        break
      }
      mb += 1
    }
  }

  /// A packet header whose marker starts exactly at the reader (after a damaged packet).
  private func readPacketHeaderAligned(_ r: inout M4vBitReader) -> Int? {
    guard let vol else { return nil }
    r.skip(resyncLength)
    let mb = r.read(M4vVol.macroblockNumberBits(mbCount))
    let qp = r.read(vol.quantPrecision)
    if r.flag() {
      while r.flag() { if r.overrun { return nil } }
      r.marker()
      r.skip(vol.timeIncrementBits)
      r.marker()
      r.skip(5)
      if vol.sprite == .gmc, vop.type == .s, vol.warpingPoints > 0 {
        _ = M4vVop.readTrajectory(&r, points: vol.warpingPoints)
      }
      if vop.type != .i { r.skip(3) }
      if vop.type == .b { r.skip(3) }
    }
    guard mb < mbCount, qp > 0, !r.overrun else { return nil }
    running = qp
    packetSerial &+= 1
    currentPacket = packetSerial
    return mb
  }

  /// An H.263 GOB header at a GOB start, if one is there (it resets prediction like a packet).
  private func readGobHeader(_ r: inout M4vBitReader) {
    var probe = r
    while !probe.isByteAligned, probe.peek(1) == 0 { probe.skip(1) }
    guard probe.peek(17) == 1 else { return }
    probe.skip(17)
    probe.skip(5) // GN
    probe.skip(2) // GFID (and GSBI only with CPM, not used)
    let q = probe.read(5)
    guard q > 0 else { return }
    running = q
    r = probe
    packetSerial &+= 1
    currentPacket = packetSerial
  }

  /// Parses and reconstructs one macroblock of an I, P or S picture.
  private func decodeMacroblock(_ r: inout M4vBitReader, mbx: Int, mby: Int, frame: M4vFrame) -> Bool {
    guard let store else { return false }
    let mb = mby * mbW + mbx
    var h = MbHeader()
    if vop.type == .i {
      var code: Int
      repeat {
        guard let c = r.vlc(M4vTables.mcbpcIntra) else { return false }
        code = c
      } while code == 8
      h.type = 3 + (code >> 2)
      h.cbp = code & 3
    } else {
      var code = 20
      while code == 20 {
        if r.flag() {
          h.notCoded = true
          break
        }
        guard let c = r.vlc(M4vTables.mcbpcInter), c <= 20 else { return false }
        code = c
      }
      if h.notCoded {
        store.packet[mb] = currentPacket
        store.qp[mb] = UInt8(running)
        if vop.type == .s {
          predictGmc(mbx: mbx, mby: mby, frame: frame)
          store.type[mb] = MbKind.gmcSkipped
          let v = gmc.vector(mbx: mbx, mby: mby)
          for k in 0..<4 { store.mvs[mb * 4 + k] = v }
        } else {
          copyMacroblock(mbx: mbx, mby: mby, frame: frame)
          store.type[mb] = MbKind.skipped
          for k in 0..<4 { store.mvs[mb * 4 + k] = .zero }
        }
        return !r.overrun
      }
      h.type = code >> 2
      h.cbp = code & 3
      if vop.type == .s, h.type < 2 { h.mcsel = r.flag() }
    }
    if h.isIntra, syntax == .mpeg4 { h.acPred = r.flag() }
    guard let cbpy = r.vlc(M4vTables.cbpy) else { return false }
    h.cbp |= (h.isIntra ? cbpy : 15 - cbpy) << 2
    h.useDcVlc = running < M4vTables.intraDcThreshold[vop.intraDcThreshold]
    if h.type == 1 || h.type == 4 {
      running = max(1, min(31, running + [-1, -2, 1, 2][r.read(2)]))
    }
    h.qp = running
    if interlaced {
      if h.cbp != 0 || h.isIntra { h.fieldDct = r.flag() }
      if !h.isIntra, !h.mcsel, h.type < 2 {
        h.fieldPred = r.flag()
        if h.fieldPred { h.fieldRefs = r.read(2) }
      }
    }
    store.packet[mb] = currentPacket
    store.qp[mb] = UInt8(h.qp)
    if h.isIntra {
      store.type[mb] = MbKind.intra
      for k in 0..<4 { store.mvs[mb * 4 + k] = .zero }
      return reconstructIntra(&r, h, mbx: mbx, mby: mby, frame: frame, preread: false)
    }
    guard readVectors(&r, &h, mbx: mbx, mby: mby) else { return false }
    predictInter(h, mbx: mbx, mby: mby, frame: frame)
    return readResidual(&r, h, mbx: mbx, mby: mby, frame: frame)
  }

  /// The motion vectors of an inter macroblock (stored for prediction and for B-pictures).
  private func readVectors(_ r: inout M4vBitReader, _ h: inout MbHeader, mbx: Int, mby: Int) -> Bool {
    guard let store else { return false }
    let mb = mby * mbW + mbx
    if h.mcsel {
      store.type[mb] = MbKind.gmc
      let v = gmc.vector(mbx: mbx, mby: mby)
      for k in 0..<4 {
        h.mv[k] = v
        store.mvs[mb * 4 + k] = v
      }
      return true
    }
    let fcode = vop.fcodeForward
    if h.type == 2 {
      store.type[mb] = MbKind.inter4v
      for k in 0..<4 {
        let p = predictor(mbx: mbx, mby: mby, block: k)
        guard let v = readVector(&r, pred: p, fcode: fcode) else { return false }
        h.mv[k] = v
        store.mvs[mb * 4 + k] = v
      }
      return true
    }
    let p = predictor(mbx: mbx, mby: mby, block: 0)
    if h.fieldPred {
      store.type[mb] = MbKind.field
      // Field vectors are in field lines: the predictor's vertical part halves (towards zero).
      let fp = SIMD2<Int32>(p.x, p.y / 2)
      guard let top = readVector(&r, pred: fp, fcode: fcode), let bottom = readVector(&r, pred: fp, fcode: fcode) else {
        return false
      }
      h.mv[0] = top
      h.mv[1] = bottom
      // Neighbours predict from the two fields' mean in frame units (odd horizontal sums round
      // away from the even position); B-pictures' direct mode reads the fields themselves.
      let sx = top.x + bottom.x
      let avg = SIMD2<Int32>((sx >> 1) | (sx & 1), top.y + bottom.y)
      for k in 0..<4 { store.mvs[mb * 4 + k] = avg }
      store.fieldMvs[mb * 2] = top
      store.fieldMvs[mb * 2 + 1] = bottom
      store.fieldRefs[mb] = UInt8(h.fieldRefs)
      return true
    }
    store.type[mb] = MbKind.inter
    guard let v = readVector(&r, pred: p, fcode: fcode) else { return false }
    for k in 0..<4 {
      h.mv[k] = v
      store.mvs[mb * 4 + k] = v
    }
    return true
  }

  @inline(__always)
  private func readComponent(_ r: inout M4vBitReader, fcode: Int) -> Int? {
    guard let code = r.vlc(M4vTables.motionCode) else { return nil }
    if fcode == 1 || code == 0 { return code }
    let size = fcode - 1
    let residual = r.read(size)
    let magnitude = ((abs(code) - 1) << size) + residual + 1
    return code < 0 ? -magnitude : magnitude
  }

  @inline(__always)
  private func readVector(_ r: inout M4vBitReader, pred: SIMD2<Int32>, fcode: Int) -> SIMD2<Int32>? {
    guard let dx = readComponent(&r, fcode: fcode), let dy = readComponent(&r, fcode: fcode) else { return nil }
    let range = 64 << (fcode - 1)
    func wrap(_ v: Int) -> Int32 {
      var v = v
      if v < -range / 2 { v += range } else if v >= range / 2 { v -= range }
      return Int32(v)
    }
    return SIMD2(wrap(Int(pred.x) + dx), wrap(Int(pred.y) + dy))
  }

  /// The median predictor of luma block [block] (14496-2 §7.6.5, H.263 §6.1.1).
  private func predictor(mbx: Int, mby: Int, block: Int) -> SIMD2<Int32> {
    guard let store else { return .zero }
    let mb = mby * mbW + mbx
    // (dx, dy, block) of each candidate relative to the current macroblock.
    let table: [(Int, Int, Int)]
    switch block {
    case 0: table = [(-1, 0, 1), (0, -1, 2), (1, -1, 2)]
    case 1: table = [(0, 0, 0), (0, -1, 3), (1, -1, 2)]
    case 2: table = [(-1, 0, 3), (0, 0, 0), (0, 0, 1)]
    default: table = [(0, 0, 2), (0, 0, 0), (0, 0, 1)]
    }
    var candidates = [SIMD2<Int32>](repeating: .zero, count: 3)
    var valid = [false, false, false]
    for (i, (dx, dy, b)) in table.enumerated() {
      let x = mbx + dx, y = mby + dy
      guard x >= 0, x < mbW, y >= 0 else { continue }
      let n = y * mbW + x
      if n != mb, store.packet[n] != currentPacket { continue }
      valid[i] = true
      candidates[i] = store.mvs[n * 4 + b]
    }
    let count = valid.filter { $0 }.count
    if count == 0 { return .zero }
    if count == 1 { return candidates[valid.firstIndex(of: true)!] }
    for i in 0..<3 where !valid[i] { candidates[i] = .zero }
    let a = candidates[0], b = candidates[1], c = candidates[2]
    func median(_ x: Int32, _ y: Int32, _ z: Int32) -> Int32 { max(min(x, y), min(max(x, y), z)) }
    return SIMD2(median(a.x, b.x, c.x), median(a.y, b.y, c.y))
  }

  // MARK: Prediction

  /// Chroma half-sample vector from one luma vector (H.263 rounding: quarter positions to half).
  @inline(__always)
  private func chromaVector(_ v: Int32) -> Int32 {
    var half = v
    if qpel {
      // Quarter-sample vectors halve towards zero; some encoders rounded up, or by a table.
      switch quirks.qpelChroma {
      case 1: half = (v >> 1) | (v & 1)
      case 2: half = (v >> 1) + Self.qpelChromaRounding[Int(v & 7)]
      default: half = v / 2
      }
    }
    return (half >> 1) | (half & 1)
  }

  private static let qpelChromaRounding: [Int32] = [0, 0, 1, 1, 0, 0, 0, 1]

  /// Chroma half-sample vector of a field vector: quarter-sample vertical parts halve downwards;
  /// some encoders don't round half-sample vertical positions up.
  @inline(__always)
  private func fieldChromaVector(_ v: SIMD2<Int32>) -> SIMD2<Int32> {
    if qpel {
      let hx = v.x / 2, hy = v.y >> 1
      return SIMD2((hx >> 1) | (hx & 1), (hy >> 1) | (hy & 1))
    }
    return SIMD2((v.x >> 1) | (v.x & 1), quirks.fieldChromaFloor ? v.y >> 1 : (v.y >> 1) | (v.y & 1))
  }

  /// Chroma vector from the sum of four luma vectors.
  @inline(__always)
  private func chromaVector4(_ s: Int32) -> Int32 {
    let table: [Int32] = [0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2]
    let a = abs(s)
    let v = (a >> 4) * 2 + table[Int(a & 15)]
    return s < 0 ? -v : v
  }

  /// A clamped source pointer for a [w] × [h] block at integer position (x, y) of [plane].
  @inline(__always)
  private func source(_ plane: M4vPlane, _ x: Int, _ y: Int, _ w: Int, _ h: Int, rowStep: Int = 1) -> UnsafePointer<UInt8> {
    let margin = plane.border - 6
    let cx = max(-margin, min(x, plane.width + margin - w - 2))
    let cy = max(-margin, min(y, plane.height + margin - h * rowStep - 2 * rowStep))
    return UnsafePointer(plane.pointer(cx, cy))
  }

  /// Luma prediction of a [w] × [h] block at (x, y) from [ref] with vector [v] (half or quarter
  /// units); [field] ≥ 0 predicts one field from field [refField].
  private func predictLuma(_ ref: M4vFrame, _ dst: M4vFrame, x: Int, y: Int, w: Int, h: Int, v: SIMD2<Int32>,
                           rounding: Int, average: Bool, field: Int = -1, refField: Int = 0, clamp: Bool = false) {
    let plane = ref.y
    let shift = qpel ? 2 : 1
    var ix = x + Int(v.x >> Int32(shift)), fx = Int(v.x) & ((1 << shift) - 1)
    var fy = Int(v.y) & ((1 << shift) - 1)
    var iy = y + Int(v.y >> Int32(shift))
    if clamp {
      // An 8×8 block of a four-vector macroblock starts at most at the picture's (display) right
      // and bottom edge, where its fractional part goes, as the reference decoder does.
      ix = min(max(ix, -16), width)
      if ix == width { fx = 0 }
      iy = min(max(iy, -16), height)
      if iy == height { fy = 0 }
    }
    let srcStride = field >= 0 ? plane.stride * 2 : plane.stride
    let dstPtr = field >= 0 ? dst.y.pointer(x, y + field) : dst.y.pointer(x, y)
    let dstStride = field >= 0 ? dst.y.stride * 2 : dst.y.stride
    let src: UnsafePointer<UInt8>
    if field >= 0 {
      let fyInt = y / 2 + Int(v.y >> Int32(shift))
      let clamped = max(-(plane.border / 2 - 6), min(fyInt, plane.height / 2 + plane.border / 2 - h - 6))
      let cx = max(-(plane.border - 6), min(ix, plane.width + plane.border - 6 - w - 2))
      src = UnsafePointer(plane.pointer(cx, clamped * 2 + refField))
    } else {
      src = source(plane, ix, iy, w, h)
    }
    if qpel {
      M4vMotion.quarterPel(src, srcStride, dstPtr, dstStride, width: w, height: h, qx: fx, qy: fy, rounding: rounding,
                           average: average, scratch: scratch)
    } else {
      M4vMotion.halfPel(src, srcStride, dstPtr, dstStride, w: w, h: h, dx: fx, dy: fy, rounding: rounding, average: average)
    }
  }

  /// Chroma prediction of a [w] × [h] block at chroma position (x, y) with half-sample vector [v].
  private func predictChroma(_ ref: M4vFrame, _ dst: M4vFrame, x: Int, y: Int, w: Int, h: Int, v: SIMD2<Int32>,
                             rounding: Int, average: Bool, field: Int = -1, refField: Int = 0, clamp: Bool = false) {
    for (srcPlane, dstPlane) in [(ref.cb, dst.cb), (ref.cr, dst.cr)] {
      var ix = x + Int(v.x >> 1), fx = Int(v.x & 1), fy = Int(v.y & 1)
      var iy = y + Int(v.y >> 1)
      if clamp {
        // The four-vector chroma block is held inside the (display) picture the same way.
        ix = min(max(ix, -8), width >> 1)
        if ix == width >> 1 { fx = 0 }
        iy = min(max(iy, -8), height >> 1)
        if iy == height >> 1 { fy = 0 }
      }
      let src: UnsafePointer<UInt8>
      let srcStride: Int, dstPtr: UnsafeMutablePointer<UInt8>, dstStride: Int
      if field >= 0 {
        let fyInt = y / 2 + Int(v.y >> 1)
        let clamped = max(-(srcPlane.border / 2 - 4), min(fyInt, srcPlane.height / 2 + srcPlane.border / 2 - h - 4))
        let cx = max(-(srcPlane.border - 4), min(ix, srcPlane.width + srcPlane.border - 4 - w - 2))
        src = UnsafePointer(srcPlane.pointer(cx, clamped * 2 + refField))
        srcStride = srcPlane.stride * 2
        dstPtr = dstPlane.pointer(x, y + field)
        dstStride = dstPlane.stride * 2
      } else {
        src = source(srcPlane, ix, iy, w, h)
        srcStride = srcPlane.stride
        dstPtr = dstPlane.pointer(x, y)
        dstStride = dstPlane.stride
      }
      M4vMotion.halfPel(src, srcStride, dstPtr, dstStride, w: w, h: h, dx: fx, dy: fy, rounding: rounding, average: average)
    }
  }

  /// The prediction of an inter macroblock of a P or S picture.
  private func predictInter(_ h: MbHeader, mbx: Int, mby: Int, frame: M4vFrame) {
    guard let ref = previous else { return }
    if h.mcsel {
      predictGmc(mbx: mbx, mby: mby, frame: frame)
      return
    }
    predictMacroblock(from: ref, into: frame, mbx: mbx, mby: mby, type: h.type, fieldPred: h.fieldPred,
                      fieldRefs: h.fieldRefs, mv: h.mv, rounding: vop.rounding, average: false)
  }

  private func predictMacroblock(from ref: M4vFrame, into frame: M4vFrame, mbx: Int, mby: Int, type: Int, fieldPred: Bool,
                                 fieldRefs: Int, mv: [SIMD2<Int32>], rounding: Int, average: Bool) {
    let x = mbx * 16, y = mby * 16
    if fieldPred {
      for field in 0..<2 {
        let refField = (fieldRefs >> (1 - field)) & 1
        let v = mv[field]
        predictLuma(ref, frame, x: x, y: y, w: 16, h: 8, v: v, rounding: rounding, average: average, field: field,
                    refField: refField)
        let cv = fieldChromaVector(v)
        predictChroma(ref, frame, x: x / 2, y: y / 2, w: 8, h: 4, v: cv, rounding: rounding, average: average,
                      field: field, refField: refField)
      }
    } else if type == 2 {
      var sum = SIMD2<Int32>.zero
      for k in 0..<4 {
        predictLuma(ref, frame, x: x + (k & 1) * 8, y: y + (k >> 1) * 8, w: 8, h: 8, v: mv[k], rounding: rounding,
                    average: average, clamp: true)
        sum &+= qpel ? mv[k] / 2 : mv[k]
      }
      let cv = SIMD2<Int32>(chromaVector4(sum.x), chromaVector4(sum.y))
      predictChroma(ref, frame, x: x / 2, y: y / 2, w: 8, h: 8, v: cv, rounding: rounding, average: average, clamp: true)
    } else {
      predictLuma(ref, frame, x: x, y: y, w: 16, h: 16, v: mv[0], rounding: rounding, average: average)
      let cv = SIMD2<Int32>(chromaVector(mv[0].x), chromaVector(mv[0].y))
      predictChroma(ref, frame, x: x / 2, y: y / 2, w: 8, h: 8, v: cv, rounding: rounding, average: average)
    }
  }

  private func copyMacroblock(mbx: Int, mby: Int, frame: M4vFrame) {
    guard let ref = previous else { return }
    predictMacroblock(from: ref, into: frame, mbx: mbx, mby: mby, type: 0, fieldPred: false, fieldRefs: 0,
                      mv: [.zero, .zero, .zero, .zero], rounding: 0, average: false)
  }

  private func predictGmc(mbx: Int, mby: Int, frame: M4vFrame) {
    guard let ref = previous else { return }
    gmc.predict(from: ref, into: frame, mbx: mbx, mby: mby, rounding: vop.rounding)
  }

  /// A macroblock that could not be decoded: the reference's samples (grey without one).
  private func conceal(_ mb: Int, _ frame: M4vFrame) {
    guard let store else { return }
    let mbx = mb % mbW, mby = mb / mbW
    store.type[mb] = MbKind.skipped
    store.packet[mb] = -1
    for k in 0..<4 { store.mvs[mb * 4 + k] = .zero }
    if refCount > 0 {
      copyMacroblock(mbx: mbx, mby: mby, frame: frame)
    } else {
      for row in 0..<16 { frame.y.pointer(mbx * 16, mby * 16 + row).update(repeating: 128, count: 16) }
      for row in 0..<8 {
        frame.cb.pointer(mbx * 8, mby * 8 + row).update(repeating: 128, count: 8)
        frame.cr.pointer(mbx * 8, mby * 8 + row).update(repeating: 128, count: 8)
      }
    }
  }

  // MARK: Texture

  /// The inverse DCT the stream's encoder used: its own for the family that has one, else the
  /// MPEG-family transform.
  @inline(__always)
  private func inverseTransform(_ blk: UnsafeMutablePointer<Int16>) {
    if quirks.encoderIdct { M4vEncoderIdct.transform(blk) } else { M4vIdct.transform(blk) }
  }

  /// Where block [k] of a macroblock lies, and the line step (field DCT steps two lines).
  @inline(__always)
  private func blockTarget(_ frame: M4vFrame, mbx: Int, mby: Int, k: Int, fieldDct: Bool) -> (UnsafeMutablePointer<UInt8>, Int) {
    switch k {
    case 4: return (frame.cb.pointer(mbx * 8, mby * 8), frame.cb.stride)
    case 5: return (frame.cr.pointer(mbx * 8, mby * 8), frame.cr.stride)
    default:
      let x = mbx * 16 + (k & 1) * 8
      if fieldDct { return (frame.y.pointer(x, mby * 16 + (k >> 1)), frame.y.stride * 2) }
      return (frame.y.pointer(x, mby * 16 + (k >> 1) * 8), frame.y.stride)
    }
  }

  private func readResidual(_ r: inout M4vBitReader, _ h: MbHeader, mbx: Int, mby: Int, frame: M4vFrame) -> Bool {
    let interScan = vop.alternateVerticalScan ? M4vDecoderScans.alternateVertical : M4vDecoderScans.zigzag
    for k in 0..<6 where h.cbp & (32 >> k) != 0 {
      let blk = blocks + k * 64
      blk.update(repeating: 0, count: 64)
      guard readCoefficients(&r, blk, start: 0, intraTable: false, scan: interScan) else { return false }
      dequantInter(blk, qp: h.qp, chroma: k >= 4)
      let (dst, stride) = blockTarget(frame, mbx: mbx, mby: mby, k: k, fieldDct: h.fieldDct)
      inverseTransform(blk)
      M4vIdct.store(blk, to: dst, stride: stride, add: true)
    }
    return !r.overrun
  }

  /// Transform coefficients of one block into [blk] (raster order) from scan position [start].
  private func readCoefficients(_ r: inout M4vBitReader, _ blk: UnsafeMutablePointer<Int16>, start: Int,
                                intraTable: Bool, scan: UnsafePointer<UInt8>) -> Bool {
    if reversibleTexture { return readReversibleCoefficients(&r, blk, start: start, intraTable: intraTable, scan: scan) }
    let table = intraTable ? M4vTables.intraCoefficients : M4vTables.interCoefficients
    let intraIndex = intraTable ? 1 : 0
    var i = start
    while true {
      guard let symbol = r.vlc(table) else { return false }
      var last: Int, run: Int, level: Int
      if symbol != M4vTables.coefficientEscape {
        last = symbol >> 16
        run = (symbol >> 8) & 0xFF
        level = symbol & 0xFF
        if r.flag() { level = -level }
      } else if syntax == .mpeg4 {
        if !r.flag() {
          guard let s = r.vlc(table), s != M4vTables.coefficientEscape else { return false }
          last = s >> 16
          run = (s >> 8) & 0xFF
          level = (s & 0xFF) + M4vTables.maxLevel[intraIndex][last][run]
          if r.flag() { level = -level }
        } else if !r.flag() {
          guard let s = r.vlc(table), s != M4vTables.coefficientEscape else { return false }
          last = s >> 16
          level = s & 0xFF
          run = ((s >> 8) & 0xFF) + M4vTables.maxRun[intraIndex][last][level] + 1
          if r.flag() { level = -level }
        } else {
          last = r.read(1)
          run = r.read(6)
          r.marker()
          level = r.read(12)
          if level >= 2048 { level -= 4096 }
          r.marker()
        }
      } else if syntax == .flash, vop.flashVersion == 1 {
        let wide = r.flag()
        last = r.read(1)
        run = r.read(6)
        let bits = wide ? 11 : 7
        level = r.read(bits)
        if level >= 1 << (bits - 1) { level -= 1 << bits }
      } else {
        last = r.read(1)
        run = r.read(6)
        level = r.read(8)
        if level >= 128 { level -= 256 }
        if level == 0 { return false }
      }
      i += run
      guard i < 64 else { return false }
      blk[Int(scan[i])] = Int16(clamping: level)
      i += 1
      if last == 1 { return true }
      if r.overrun { return false }
    }
  }

  /// Transform coefficients coded with the reversible codes (14496-2 Table B-23), read forwards.
  /// An escape is followed by a marker, last, a 6-bit run, a marker, an 11-bit level magnitude, a
  /// marker, the escape again and the sign, so the code reads the same from either end.
  private func readReversibleCoefficients(_ r: inout M4vBitReader, _ blk: UnsafeMutablePointer<Int16>, start: Int,
                                          intraTable: Bool, scan: UnsafePointer<UInt8>) -> Bool {
    let table = intraTable ? M4vTables.reversibleIntraCoefficients : M4vTables.reversibleInterCoefficients
    var i = start
    while true {
      guard let symbol = r.vlc(table) else { return false }
      var last: Int, run: Int, level: Int
      if symbol != M4vTables.coefficientEscape {
        last = symbol >> 16
        run = (symbol >> 8) & 0xFF
        level = symbol & 0xFF
      } else {
        guard r.flag() else { return false }
        last = r.read(1)
        run = r.read(6)
        guard r.flag() else { return false }
        level = r.read(11)
        guard r.flag(), r.read(4) == 0, level > 0 else { return false }
      }
      if r.flag() { level = -level }
      i += run
      guard i < 64 else { return false }
      blk[Int(scan[i])] = Int16(clamping: level)
      i += 1
      if last == 1 { return true }
      if r.overrun { return false }
    }
  }

  /// Inverse quantisation of an inter block. Values keep 16 bits without the standard's saturation
  /// (valid streams never reach it; damaged ones then decode as the reference decoder does).
  @inline(__always)
  private func dequantInter(_ blk: UnsafeMutablePointer<Int16>, qp: Int, chroma: Bool) {
    if let vol, vol.mpegQuant, syntax == .mpeg4 {
      var sum = 0
      vol.interMatrix.withUnsafeBufferPointer { w in
        for i in 0..<64 where blk[i] != 0 {
          let l = Int(blk[i])
          let v = ((2 * l + (l > 0 ? 1 : -1)) * Int(w[i]) * qp) / 16
          blk[i] = Int16(truncatingIfNeeded: v)
          sum += v
        }
      }
      // Mismatch control: an even sum toggles the last coefficient's lowest bit.
      if sum & 1 == 0 { blk[63] ^= 1 }
      return
    }
    let odd = qp & 1
    for i in 0..<64 where blk[i] != 0 {
      let l = Int(blk[i])
      let m = qp * (2 * abs(l) + 1) - (1 - odd)
      blk[i] = Int16(truncatingIfNeeded: l < 0 ? -m : m)
    }
  }

  // MARK: Intra

  private func reconstructIntra(_ r: inout M4vBitReader, _ h: MbHeader, mbx: Int, mby: Int, frame: M4vFrame,
                                preread: Bool) -> Bool {
    let dcs = [h.dc.0, h.dc.1, h.dc.2, h.dc.3, h.dc.4, h.dc.5]
    for k in 0..<6 {
      let blk = blocks + k * 64
      blk.update(repeating: 0, count: 64)
      let coded = h.cbp & (32 >> k) != 0
      if syntax != .mpeg4 {
        var dc = r.read(8)
        if dc == 255 { dc = 128 }
        guard dc != 0 else { return false }
        if coded { guard readCoefficients(&r, blk, start: 1, intraTable: false, scan: M4vDecoderScans.zigzag) else { return false } }
        dequantInter(blk, qp: h.qp, chroma: k >= 4)
        blk[0] = Int16(dc * 8)
      } else {
        guard intraBlock(&r, blk, k: k, mbx: mbx, mby: mby, h: h, coded: coded, dcDiff: preread ? dcs[k] : nil) else {
          return false
        }
      }
      let (dst, stride) = blockTarget(frame, mbx: mbx, mby: mby, k: k, fieldDct: h.fieldDct)
      inverseTransform(blk)
      M4vIdct.store(blk, to: dst, stride: stride, add: false)
    }
    return !r.overrun
  }

  @inline(__always)
  private func readDcDiff(_ r: inout M4vBitReader, chroma: Bool) -> Int? {
    guard let size = r.vlc(chroma ? M4vTables.dcSizeChroma : M4vTables.dcSizeLuma) else { return nil }
    guard size > 0 else { return 0 }
    let code = r.read(size)
    if size > 8 { r.marker() }
    return code >> (size - 1) == 0 ? code - (1 << size) + 1 : code
  }

  /// One MPEG-4 intra block: DC and AC prediction (14496-2 §7.4.3), coefficients, dequantisation.
  private func intraBlock(_ r: inout M4vBitReader, _ blk: UnsafeMutablePointer<Int16>, k: Int, mbx: Int, mby: Int,
                          h: MbHeader, coded: Bool, dcDiff: Int?) -> Bool {
    guard let store else { return false }
    let chroma = k >= 4
    let qp = h.qp
    // The block and its neighbours A (left), B (above left) and C (above).
    let (bx, by, gridW, base): (Int, Int, Int, Int) = chroma
      ? (mbx, mby, mbW, 4 * mbCount + (k - 4) * mbCount)
      : (mbx * 2 + (k & 1), mby * 2 + (k >> 1), mbW * 2, 0)
    func index(_ x: Int, _ y: Int) -> Int? {
      guard x >= 0, y >= 0 else { return nil }
      let mb = chroma ? y * mbW + x : (y / 2) * mbW + x / 2
      let own = mby * mbW + mbx
      guard mb == own || (store.type[mb] == MbKind.intra && store.packet[mb] == currentPacket) else { return nil }
      return base + y * gridW + x
    }
    let a = index(bx - 1, by), b = index(bx - 1, by - 1), c = index(bx, by - 1)
    func dcOf(_ i: Int?) -> Int { i.map { Int(store.pred[$0 * 16]) } ?? 1024 }
    let fa = dcOf(a), fb = dcOf(b), fc = dcOf(c)
    let vertical = abs(fa - fb) < abs(fb - fc)
    let scanTable: UnsafePointer<UInt8>
    if vop.alternateVerticalScan {
      scanTable = M4vDecoderScans.alternateVertical
    } else if h.acPred {
      scanTable = vertical ? M4vDecoderScans.alternateHorizontal : M4vDecoderScans.alternateVertical
    } else {
      scanTable = M4vDecoderScans.zigzag
    }
    var diff = 0
    if h.useDcVlc {
      if let dcDiff {
        diff = dcDiff
      } else {
        guard let d = readDcDiff(&r, chroma: chroma) else { return false }
        diff = d
      }
    }
    if coded {
      guard readCoefficients(&r, blk, start: h.useDcVlc ? 1 : 0, intraTable: true, scan: scanTable) else { return false }
    }
    if h.useDcVlc { blk[0] = Int16(clamping: diff) }
    let scaler = M4vTables.dcScaler(qp, chroma: chroma)
    let fp = vertical ? fc : fa
    let qfDc = Int(blk[0]) + (fp + scaler / 2) / scaler
    // The block reconstructs from the scaled DC as it is; the predictor for the blocks after it is
    // kept to 0…2047 (some old encoders let it run above).
    let dc = qfDc * scaler
    let predicted = dc < 0 ? 0 : (dc > 2047 && !quirks.dcNoClip ? 2047 : dc)
    // AC prediction from the first row (above) or column (left) of the chosen neighbour.
    let source = vertical ? c : a
    if h.acPred, let source {
      let p = store.pred + source * 16
      let pq = Int(p[15])
      for i in 1..<8 {
        let v = Int(p[vertical ? i : 7 + i])
        guard v != 0 else { continue }
        let scaled = pq == qp ? v : Self.roundDiv(v * pq, qp)
        let at = vertical ? i : i * 8
        blk[at] = Int16(clamping: Int(blk[at]) + scaled)
      }
    }
    let own = store.pred + (base + by * gridW + bx) * 16
    own[0] = Int16(truncatingIfNeeded: predicted)
    for i in 1..<8 {
      own[i] = blk[i]
      own[7 + i] = blk[i * 8]
    }
    own[15] = Int16(qp)
    dequantIntra(blk, qp: qp, dc: dc)
    return true
  }

  @inline(__always)
  private static func roundDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? (a + b / 2) / b : -((-a + b / 2) / b) }

  /// Inverse quantisation of an intra block's AC coefficients, the DC set to [dc]: 16-bit values
  /// without saturation, and (as the reference decoder and the encoders that use MPEG
  /// quantisation do) no mismatch control on intra blocks.
  @inline(__always)
  private func dequantIntra(_ blk: UnsafeMutablePointer<Int16>, qp: Int, dc: Int) {
    if let vol, vol.mpegQuant {
      vol.intraMatrix.withUnsafeBufferPointer { w in
        for i in 1..<64 where blk[i] != 0 {
          blk[i] = Int16(truncatingIfNeeded: (2 * Int(blk[i]) * Int(w[i]) * qp) / 16)
        }
      }
    } else {
      let odd = qp & 1
      for i in 1..<64 where blk[i] != 0 {
        let l = Int(blk[i])
        let m = qp * (2 * abs(l) + 1) - (1 - odd)
        blk[i] = Int16(truncatingIfNeeded: l < 0 ? -m : m)
      }
    }
    blk[0] = Int16(truncatingIfNeeded: dc)
  }

  // MARK: Data partitioning

  private func decodePartitioned(_ r: inout M4vBitReader, into frame: M4vFrame) {
    var mb = 0
    var needHeader = false
    while mb < mbCount {
      if needHeader {
        var next: Int?
        if r.atResyncMarker(length: resyncLength) {
          next = readPacketHeader(&r)
        } else if r.findResyncMarker(length: resyncLength) {
          next = readPacketHeaderAligned(&r)
        }
        guard let next, next >= mb else { break }
        while mb < next {
          conceal(mb, frame)
          mb += 1
        }
      }
      needHeader = true
      let start = mb
      if let end = decodePartitionedPacket(&r, from: start, frame: frame), end > start {
        mb = end
      } else {
        conceal(start, frame)
        mb = start + 1
      }
    }
    while mb < mbCount {
      conceal(mb, frame)
      mb += 1
    }
  }

  /// One data-partitioned video packet starting at macroblock [from]; the macroblock after it.
  private func decodePartitionedPacket(_ r: inout M4vBitReader, from: Int, frame: M4vFrame) -> Int? {
    guard let store else { return nil }
    var headers: [MbHeader] = []
    let isI = vop.type == .i
    let markerLength = isI ? 19 : 17
    let marker = isI ? 0x6B001 : 0x1F001
    var mb = from
    // Partition 1: types (and DC for I), motion for P.
    while Int(r.peek(markerLength)) != marker {
      guard mb < mbCount, r.bitsLeft > 0 else { return nil }
      let mbx = mb % mbW, mby = mb / mbW
      var h = MbHeader()
      store.packet[mb] = currentPacket
      if isI {
        var code: Int
        repeat {
          guard let c = r.vlc(M4vTables.mcbpcIntra) else { return nil }
          code = c
        } while code == 8
        h.type = 3 + (code >> 2)
        h.cbp = code & 3
        h.useDcVlc = running < M4vTables.intraDcThreshold[vop.intraDcThreshold]
        if h.type == 4 { running = max(1, min(31, running + [-1, -2, 1, 2][r.read(2)])) }
        h.qp = running
        store.qp[mb] = UInt8(h.qp)
        store.type[mb] = MbKind.intra
        if h.useDcVlc {
          var d = [Int](repeating: 0, count: 6)
          for k in 0..<6 {
            guard let v = readDcDiff(&r, chroma: k >= 4) else { return nil }
            d[k] = v
          }
          h.dc = (d[0], d[1], d[2], d[3], d[4], d[5])
        }
      } else {
        var code = 20
        while code == 20 {
          if r.flag() {
            h.notCoded = true
            break
          }
          guard let c = r.vlc(M4vTables.mcbpcInter), c <= 20 else { return nil }
          code = c
        }
        if h.notCoded {
          store.type[mb] = vop.type == .s ? MbKind.gmcSkipped : MbKind.skipped
          let v = vop.type == .s ? gmc.vector(mbx: mbx, mby: mby) : .zero
          for k in 0..<4 { store.mvs[mb * 4 + k] = v }
        } else {
          h.type = code >> 2
          h.cbp = code & 3
          if vop.type == .s, h.type < 2 { h.mcsel = r.flag() }
          if h.isIntra {
            store.type[mb] = MbKind.intra
            for k in 0..<4 { store.mvs[mb * 4 + k] = .zero }
          } else {
            guard readVectors(&r, &h, mbx: mbx, mby: mby) else { return nil }
          }
        }
      }
      headers.append(h)
      mb += 1
    }
    r.skip(markerLength)
    // Partition 2.
    for n in headers.indices {
      if isI {
        headers[n].acPred = r.flag()
        guard let cbpy = r.vlc(M4vTables.cbpy) else { return nil }
        headers[n].cbp |= cbpy << 2
        continue
      }
      guard !headers[n].notCoded else { continue }
      if headers[n].isIntra { headers[n].acPred = r.flag() }
      guard let cbpy = r.vlc(M4vTables.cbpy) else { return nil }
      headers[n].cbp |= (headers[n].isIntra ? cbpy : 15 - cbpy) << 2
      headers[n].useDcVlc = running < M4vTables.intraDcThreshold[vop.intraDcThreshold]
      if headers[n].type == 1 || headers[n].type == 4 {
        running = max(1, min(31, running + [-1, -2, 1, 2][r.read(2)]))
      }
      headers[n].qp = running
      store.qp[from + n] = UInt8(running)
      if headers[n].isIntra, headers[n].useDcVlc {
        var d = [Int](repeating: 0, count: 6)
        for k in 0..<6 {
          guard let v = readDcDiff(&r, chroma: k >= 4) else { return nil }
          d[k] = v
        }
        headers[n].dc = (d[0], d[1], d[2], d[3], d[4], d[5])
      }
    }
    // Partition 3: texture, and reconstruction.
    reversibleTexture = vol?.reversibleVlc ?? false
    defer { reversibleTexture = false }
    for (n, h) in headers.enumerated() {
      let m = from + n, mbx = m % mbW, mby = m / mbW
      if h.notCoded {
        if vop.type == .s { predictGmc(mbx: mbx, mby: mby, frame: frame) } else { copyMacroblock(mbx: mbx, mby: mby, frame: frame) }
        continue
      }
      if h.isIntra {
        guard reconstructIntra(&r, h, mbx: mbx, mby: mby, frame: frame, preread: true) else { return nil }
      } else {
        predictInter(h, mbx: mbx, mby: mby, frame: frame)
        guard readResidual(&r, h, mbx: mbx, mby: mby, frame: frame) else { return nil }
      }
    }
    return mb
  }

  // MARK: - B pictures

  private func decodeB(_ r: inout M4vBitReader, into frame: M4vFrame) {
    guard let vol, let store, let past = older, let future = previous else { return }
    running = vop.quant
    var mb = 0
    // Vector predictors per direction (0 forward, 1 backward) and field (0 top, 1 bottom): a
    // frame vector sets both fields' predictors; a field vector its own, in frame lines.
    var preds = [SIMD2<Int32>](repeating: .zero, count: 4)
    while mb < mbCount {
      let mbx = mb % mbW, mby = mb / mbW
      if mbx == 0 { for i in 0..<4 { preds[i] = .zero } }
      if mb > 0, vol.resyncMarkers, r.atResyncMarker(length: resyncLength) {
        guard let next = readPacketHeader(&r) else { break }
        while mb < next { bConceal(mb, past, frame); mb += 1 }
        mb = next
        // A new packet resets the frame predictors (the field ones carry on).
        preds[0] = .zero
        preds[2] = .zero
        continue
      }
      let colocated = store.type[mb]
      // A macroblock skipped in the future reference skips here too; a not-coded GMC macroblock of
      // an S-VOP is not skipped (it moved with the global motion), so it predicts as usual.
      if colocated == MbKind.skipped {
        predictMacroblock(from: past, into: frame, mbx: mbx, mby: mby, type: 0, fieldPred: false, fieldRefs: 0,
                          mv: [.zero, .zero, .zero, .zero], rounding: 0, average: false)
        mb += 1
        continue
      }
      var ok = true
      // modb, mb_type, cbpb, dbquant. modb '1': direct with no delta and no residual.
      var type = 0 // 0 direct, 1 interpolate, 2 backward, 3 forward
      var cbp = 0
      var directDelta = true
      if r.flag() {
        directDelta = false
      } else {
        let hasCbp = !r.flag()
        var t = 0
        while t < 3, !r.flag() { t += 1 }
        if t == 3, !r.flag() { ok = false } // "0000" is not a type
        type = t
        if hasCbp { cbp = r.read(6) }
        if type != 0, cbp != 0 {
          if r.flag() { running = max(1, min(31, running + (r.flag() ? 2 : -2))) }
        }
      }
      var fieldDct = false, fieldPred = false, fieldRefs = 0
      if interlaced, directDelta {
        if cbp != 0 { fieldDct = r.flag() }
        if type != 0 {
          fieldPred = r.flag()
          if fieldPred {
            if type != 2 { fieldRefs = r.read(2) }
            if type != 3 { fieldRefs |= r.read(2) << 2 }
          }
        }
      }
      guard ok else {
        while mb < mbCount { bConceal(mb, past, frame); mb += 1 }
        break
      }
      var forward = [SIMD2<Int32>](repeating: .zero, count: 4)
      var backward = [SIMD2<Int32>](repeating: .zero, count: 4)
      func vectors(_ dir: Int, _ fcode: Int) -> [SIMD2<Int32>]? {
        if fieldPred {
          var v = [SIMD2<Int32>](repeating: .zero, count: 4)
          for f in 0..<2 {
            let p = preds[dir * 2 + f]
            guard let m = readVector(&r, pred: SIMD2(p.x, p.y / 2), fcode: fcode) else { return nil }
            preds[dir * 2 + f] = SIMD2(m.x, m.y &* 2)
            v[f] = m
            v[f + 2] = m
          }
          return v
        }
        guard let m = readVector(&r, pred: preds[dir * 2], fcode: fcode) else { return nil }
        preds[dir * 2] = m
        preds[dir * 2 + 1] = m
        return [m, m, m, m]
      }
      var blockType = 0 // as predictMacroblock: 0 one vector, 2 four vectors
      var directField = false
      var directRefs = (forward: 0, backward: 0)
      switch type {
      case 1, 3:
        guard let f = vectors(0, vop.fcodeForward) else { ok = false; break }
        forward = f
        if type == 1 {
          guard let b = vectors(1, vop.fcodeBackward) else { ok = false; break }
          backward = b
        }
      case 2:
        guard let b = vectors(1, vop.fcodeBackward) else { ok = false; break }
        backward = b
      default:
        var delta = SIMD2<Int32>.zero
        if directDelta {
          guard let d = readVector(&r, pred: .zero, fcode: 1) else { ok = false; break }
          delta = d
        }
        if colocated == MbKind.field {
          directField = true
          directRefs = directFieldVectors(mb, delta, &forward, &backward)
        } else {
          let four = colocated == MbKind.inter4v
          for k in 0..<(four ? 4 : 1) {
            let col = colocated == MbKind.intra ? SIMD2<Int32>.zero : store.mvs[mb * 4 + k]
            (forward[k], backward[k]) = directVectors(col, delta, pp: ppTicks, pb: pbTicks)
          }
          if !four {
            for k in 1..<4 {
              forward[k] = forward[0]
              backward[k] = backward[0]
            }
          }
          // One colocated vector predicts 16×16, except in quarter-sample streams, where the
          // four (equal) vectors predict as 8×8 blocks with the four-vector chroma, whatever the
          // encoder (the reference decoder never takes the 16×16 variant of the old encoders).
          blockType = four || qpel ? 2 : 0
        }
      }
      guard ok else {
        while mb < mbCount { bConceal(mb, past, frame); mb += 1 }
        break
      }
      switch type {
      case 3:
        predictMacroblock(from: past, into: frame, mbx: mbx, mby: mby, type: 0, fieldPred: fieldPred,
                          fieldRefs: fieldRefs & 3, mv: forward, rounding: 0, average: false)
      case 2:
        predictMacroblock(from: future, into: frame, mbx: mbx, mby: mby, type: 0, fieldPred: fieldPred,
                          fieldRefs: fieldRefs >> 2, mv: backward, rounding: 0, average: false)
      case 1:
        predictMacroblock(from: past, into: frame, mbx: mbx, mby: mby, type: 0, fieldPred: fieldPred,
                          fieldRefs: fieldRefs & 3, mv: forward, rounding: 0, average: false)
        predictMacroblock(from: future, into: frame, mbx: mbx, mby: mby, type: 0, fieldPred: fieldPred,
                          fieldRefs: fieldRefs >> 2, mv: backward, rounding: 0, average: true)
      default:
        predictMacroblock(from: past, into: frame, mbx: mbx, mby: mby, type: blockType, fieldPred: directField,
                          fieldRefs: directRefs.forward, mv: forward, rounding: 0, average: false)
        predictMacroblock(from: future, into: frame, mbx: mbx, mby: mby, type: blockType, fieldPred: directField,
                          fieldRefs: directRefs.backward, mv: backward, rounding: 0, average: true)
      }
      var h = MbHeader()
      h.cbp = cbp
      h.qp = running
      h.fieldDct = fieldDct
      if cbp != 0, !readResidual(&r, h, mbx: mbx, mby: mby, frame: frame) {
        mb += 1
        while mb < mbCount { bConceal(mb, past, frame); mb += 1 }
        break
      }
      mb += 1
    }
  }

  /// Direct-mode vectors from a colocated vector [col] (14496-2 §7.6.9.5): the forward one scaled
  /// by pb / pp plus the delta; the backward one scaled by (pb − pp) / pp without a delta, else the
  /// forward one minus [col]. Divisions truncate.
  @inline(__always)
  private func directVectors(_ col: SIMD2<Int32>, _ delta: SIMD2<Int32>, pp: Int, pb: Int)
    -> (SIMD2<Int32>, SIMD2<Int32>) {
    let pp = Int32(max(pp, 1)), pb = Int32(pb)
    let f = SIMD2<Int32>(col.x &* pb / pp &+ delta.x, col.y &* pb / pp &+ delta.y)
    let b = SIMD2<Int32>(delta.x == 0 ? col.x &* (pb - pp) / pp : f.x &- col.x,
                         delta.y == 0 ? col.y &* (pb - pp) / pp : f.y &- col.y)
    return (f, b)
  }

  /// Direct mode over a field-predicted colocated macroblock: each field of this picture scales
  /// the colocated field vector by the distances between the fields involved (the forward
  /// prediction from the field the colocated one used, the backward one from the same field).
  /// Returns the forward and backward field selects (bit 1 top, bit 0 bottom).
  private func directFieldVectors(_ mb: Int, _ delta: SIMD2<Int32>, _ forward: inout [SIMD2<Int32>],
                                  _ backward: inout [SIMD2<Int32>]) -> (forward: Int, backward: Int) {
    guard let store else { return (0, 1) }
    let refs = Int(store.fieldRefs[mb])
    for f in 0..<2 {
      let select = (refs >> (1 - f)) & 1
      let shift = vop.topFieldFirst ? f - select : select - f
      let pp = UInt16(truncatingIfNeeded: ppFieldTicks + shift), pb = UInt16(truncatingIfNeeded: pbFieldTicks + shift)
      (forward[f], backward[f]) = directVectors(store.fieldMvs[mb * 2 + f], delta, pp: Int(pp), pb: Int(pb))
    }
    return (refs, 1)
  }

  private func bConceal(_ mb: Int, _ past: M4vFrame, _ frame: M4vFrame) {
    predictMacroblock(from: past, into: frame, mbx: mb % mbW, mby: mb / mbW, type: 0, fieldPred: false, fieldRefs: 0,
                      mv: [.zero, .zero, .zero, .zero], rounding: 0, average: false)
  }
}

// MARK: - Support

/// Macroblock kinds kept per macroblock of the newest reference picture.
enum MbKind {
  static let intra: UInt8 = 0
  static let inter: UInt8 = 1
  static let inter4v: UInt8 = 2
  static let skipped: UInt8 = 3
  static let gmc: UInt8 = 4
  static let field: UInt8 = 5
  static let gmcSkipped: UInt8 = 6
}

/// Per-macroblock state: kind, video packet, quantiser, four vectors, and the DC / AC predictors
/// of every block (16 values each: DC, first row 1…7, first column 1…7, quantiser).
private final class MbStore {
  let type: UnsafeMutablePointer<UInt8>
  let packet: UnsafeMutablePointer<Int32>
  let qp: UnsafeMutablePointer<UInt8>
  let mvs: UnsafeMutablePointer<SIMD2<Int32>>
  /// A field-predicted macroblock's top and bottom field vectors and its field selects (bit 1:
  /// the top field's reference field, bit 0: the bottom's).
  let fieldMvs: UnsafeMutablePointer<SIMD2<Int32>>
  let fieldRefs: UnsafeMutablePointer<UInt8>
  let pred: UnsafeMutablePointer<Int16>
  private let count: Int

  init(mbW: Int, mbH: Int) {
    count = mbW * mbH
    type = .allocate(capacity: count)
    type.initialize(repeating: MbKind.intra, count: count)
    packet = .allocate(capacity: count)
    packet.initialize(repeating: -1, count: count)
    qp = .allocate(capacity: count)
    qp.initialize(repeating: 1, count: count)
    mvs = .allocate(capacity: count * 4)
    mvs.initialize(repeating: .zero, count: count * 4)
    fieldMvs = .allocate(capacity: count * 2)
    fieldMvs.initialize(repeating: .zero, count: count * 2)
    fieldRefs = .allocate(capacity: count)
    fieldRefs.initialize(repeating: 0, count: count)
    pred = .allocate(capacity: count * 6 * 16)
    pred.initialize(repeating: 0, count: count * 6 * 16)
  }

  deinit {
    type.deallocate()
    packet.deallocate()
    qp.deallocate()
    mvs.deallocate()
    fieldMvs.deallocate()
    fieldRefs.deallocate()
    pred.deallocate()
  }
}

/// The three scans as stable pointers.
enum M4vDecoderScans {
  private static func make(_ table: [UInt8]) -> UnsafePointer<UInt8> {
    let p = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    p.initialize(from: table, count: 64)
    return UnsafePointer(p)
  }

  static let zigzag = make(M4vTables.zigzag)
  static let alternateHorizontal = make(M4vTables.alternateHorizontal)
  static let alternateVertical = make(M4vTables.alternateVertical)
}

/// Global motion compensation of an S-VOP (14496-2 §7.8). The warping points give the sprite
/// reference points; the integer warp of §7.8.4/§7.8.5 maps every sample (i, j) of the picture to
/// a position in 1/s sample units (s = 2 << sprite_warping_accuracy):
///
///   x = (offset.x + dxx·i + dxy·j) >> shift,  y = (offset.y + dyx·i + dyy·j) >> shift
///
/// which is then read with s-step bilinear interpolation, positions held inside the reference
/// picture. One point (or a warp that comes out as a pure translation) is a translation at
/// sprite precision; two points a rotation and zoom; three points a full affine warp. Chroma uses
/// its own offset and two more bits of shift (its samples sit between luma samples).
struct M4vGmc {
  /// Whether the warp is a translation ([lumaOffset] / [chromaOffset] in 1/s units).
  private var translation = true
  private var lumaOffset = SIMD2<Int>.zero
  private var chromaOffset = SIMD2<Int>.zero
  /// The affine warp: luma and chroma offsets and the shared per-sample steps.
  private var lumaOrigin = SIMD2<Int>.zero
  private var chromaOrigin = SIMD2<Int>.zero
  private var dxx = 0, dxy = 0, dyx = 0, dyy = 0
  private var shift = 0
  /// log2(s): the interpolation precision.
  private var precision = 1
  /// The picture's display size (a translation's block is held inside it) and where the
  /// reference's edge samples start repeating (a warped position is held inside that).
  private var width = 0
  private var height = 0
  private var edgeWidth = 0
  private var edgeHeight = 0
  private var qpel = false
  /// Prediction vectors are clipped to the forward f_code range.
  private var vectorRange = 32

  init() {}

  init(vop: M4vVop, vol: M4vVol, qpel: Bool, edgeWidth: Int, edgeHeight: Int) {
    let accuracy = vol.warpingAccuracy
    precision = accuracy + 1
    let s = 2 << accuracy
    width = max(vol.width, 1)
    height = max(vol.height, 1)
    self.edgeWidth = max(edgeWidth, 1)
    self.edgeHeight = max(edgeHeight, 1)
    self.qpel = qpel
    vectorRange = 1 << (vop.fcodeForward + 4)
    let count = min(vop.warp.count, vol.warpingPoints, 3)
    var d = [SIMD2<Int>](repeating: .zero, count: 3)
    for k in 0..<count { d[k] = SIMD2<Int>(vop.warp[k].du, vop.warp[k].dv) }
    // Sprite reference points (1/s units) of the picture's corners (0, 0), (W, 0), (0, H).
    let half = s >> 1
    let p0 = d[0] &* half
    guard count >= 2 else {
      setTranslation(luma: p0, chroma: SIMD2<Int>((p0.x >> 1) | (p0.x & 1), (p0.y >> 1) | (p0.y & 1)))
      return
    }
    let w = width, h = height
    let p1 = SIMD2<Int>(2 * w + d[0].x + d[1].x, d[0].y + d[1].y) &* half
    let p2 = SIMD2<Int>(d[0].x + d[2].x, 2 * h + d[0].y + d[2].y) &* half
    // Powers of two at or above the picture size, and r = 16 / s = 2^rho.
    var alpha = 0, beta = 0
    while 1 << alpha < w { alpha += 1 }
    while 1 << beta < h { beta += 1 }
    let wv = 1 << alpha, hv = 1 << beta
    let rho = 3 - accuracy, r = 1 << rho
    // Virtual sprite points at distance W' to the right of and H' below the origin (1/16 units).
    let v1 = SIMD2<Int>(16 * wv + Self.divideRounded((w - wv) * r * p0.x + wv * (r * p1.x - 16 * w), w),
                   Self.divideRounded((w - wv) * r * p0.y + wv * r * p1.y, w))
    let v2 = SIMD2<Int>(Self.divideRounded((h - hv) * r * p0.x + hv * r * p2.x, h),
                   16 * hv + Self.divideRounded((h - hv) * r * p0.y + hv * (r * p2.y - 16 * h), h))
    let e1 = v1 &- p0 &* r
    if count == 2 {
      shift = alpha + rho
      dxx = e1.x; dxy = -e1.y
      dyx = e1.y; dyy = e1.x
    } else {
      let common = min(alpha, beta)
      let w3 = wv >> common, h3 = hv >> common
      let e2 = v2 &- p0 &* r
      shift = alpha + beta + rho - common
      dxx = e1.x * h3; dxy = e2.x * w3
      dyx = e1.y * h3; dyy = e2.y * w3
    }
    lumaOrigin = (p0 &<< shift) &+ (1 << (shift - 1))
    let chromaBias = (1 << (shift + 1)) - (1 << (shift - rho + 4))
    chromaOrigin = SIMD2<Int>(dxx + dxy, dyx + dyy) &+ (p0 &<< (shift + 1)) &+ chromaBias
    // A warp with unit steps is a translation.
    if dxx == s << shift, dyy == s << shift, dxy == 0, dyx == 0 {
      setTranslation(luma: lumaOrigin &>> shift, chroma: chromaOrigin &>> (shift + 2))
      return
    }
    translation = false
  }

  private mutating func setTranslation(luma: SIMD2<Int>, chroma: SIMD2<Int>) {
    translation = true
    lumaOffset = luma
    chromaOffset = chroma
  }

  /// Integer division rounded to the nearest, halves away from zero (the standard's //).
  private static func divideRounded(_ a: Int, _ b: Int) -> Int {
    a >= 0 ? (a + b / 2) / b : (a - b / 2) / b
  }

  /// A division by 2^[bits] rounded to the nearest, halves away from zero.
  private static func shiftRounded(_ a: Int, _ bits: Int) -> Int {
    guard bits > 0 else { return a << -bits }
    let half = 1 << (bits - 1)
    return a > 0 ? (a + half) >> bits : (a + half - 1) >> bits
  }

  /// The vector a GMC macroblock contributes to motion vector prediction (half or quarter units):
  /// the mean displacement of its 256 luma samples, clipped to the f_code range.
  func vector(mbx: Int, mby: Int) -> SIMD2<Int32> {
    let units = qpel ? 1 : 0
    var sum = SIMD2<Int>.zero
    if translation {
      sum = SIMD2<Int>(Self.shiftRounded(lumaOffset.x << units, precision - 1),
                  Self.shiftRounded(lumaOffset.y << units, precision - 1))
    } else {
      let unit = (1 << precision) << shift
      let x0 = mbx * 16, y0 = mby * 16
      var total = SIMD2<Int>.zero
      for j in 0..<16 {
        var vx = lumaOrigin.x + (dxx - unit) * x0 + dxy * (y0 + j)
        var vy = lumaOrigin.y + dyx * x0 + (dyy - unit) * (y0 + j)
        for _ in 0..<16 {
          total.x += vx >> shift
          total.y += vy >> shift
          vx += dxx - unit
          vy += dyx
        }
      }
      sum = SIMD2<Int>(Self.shiftRounded(total.x, precision - 1 + 8 - units),
                  Self.shiftRounded(total.y, precision - 1 + 8 - units))
    }
    let clipped = sum.clamped(lowerBound: SIMD2<Int>(repeating: -vectorRange), upperBound: SIMD2<Int>(repeating: vectorRange - 1))
    return SIMD2<Int32>(Int32(clipped.x), Int32(clipped.y))
  }

  func predict(from ref: M4vFrame, into dst: M4vFrame, mbx: Int, mby: Int, rounding: Int) {
    let x = mbx * 16, y = mby * 16
    if translation {
      predictTranslation(ref.y, dst.y, x: x, y: y, size: 16, offset: lumaOffset, limit: SIMD2(width, height),
                         rounding: rounding)
      let chromaLimit = SIMD2<Int>(width >> 1, height >> 1)
      predictTranslation(ref.cb, dst.cb, x: x / 2, y: y / 2, size: 8, offset: chromaOffset, limit: chromaLimit,
                         rounding: rounding)
      predictTranslation(ref.cr, dst.cr, x: x / 2, y: y / 2, size: 8, offset: chromaOffset, limit: chromaLimit,
                         rounding: rounding)
      return
    }
    let chromaW = (edgeWidth + 1) >> 1, chromaH = (edgeHeight + 1) >> 1
    predictAffine(ref.y, dst.y, x: x, y: y, size: 16, origin: lumaOrigin, steps: 1, shift: shift,
                  width: edgeWidth, height: edgeHeight, rounding: rounding)
    predictAffine(ref.cb, dst.cb, x: x / 2, y: y / 2, size: 8, origin: chromaOrigin, steps: 4, shift: shift + 2,
                  width: chromaW, height: chromaH, rounding: rounding)
    predictAffine(ref.cr, dst.cr, x: x / 2, y: y / 2, size: 8, origin: chromaOrigin, steps: 4, shift: shift + 2,
                  width: chromaW, height: chromaH, rounding: rounding)
  }

  /// The translated block: its top-left sample held within [-size, limit] (the display size), the
  /// fraction dropped on an axis held at its limit; the edge-extended reference supplies the rest.
  private func predictTranslation(_ src: M4vPlane, _ dst: M4vPlane, x: Int, y: Int, size: Int, offset: SIMD2<Int>,
                                  limit: SIMD2<Int>, rounding: Int) {
    var ix = x + (offset.x >> precision), iy = y + (offset.y >> precision)
    var fx = offset.x & ((1 << precision) - 1), fy = offset.y & ((1 << precision) - 1)
    ix = max(-size, min(ix, limit.x))
    iy = max(-size, min(iy, limit.y))
    if ix == limit.x { fx = 0 }
    if iy == limit.y { fy = 0 }
    M4vMotion.bilinear(src.pointer(ix, iy), src.stride, dst.pointer(x, y), dst.stride, w: size, h: size, fx: fx, fy: fy,
                       shift: precision, rounding: rounding)
  }

  /// The warped block: each sample's position from the affine warp ([steps] scales the per-sample
  /// steps: 4 for chroma), read bilinearly at 1/s precision. The references are edge-extended past
  /// the visible picture, so holding the top-left sample inside [-1, size - 1] reads exactly the
  /// edge-replicated picture the standard defines.
  private func predictAffine(_ src: M4vPlane, _ dst: M4vPlane, x: Int, y: Int, size: Int, origin: SIMD2<Int>,
                             steps: Int, shift: Int, width: Int, height: Int, rounding: Int) {
    let s = 1 << precision, mask = s - 1
    let bias = (1 << (2 * precision - 1)) - rounding
    let sxx = dxx * steps, sxy = dxy * steps, syx = dyx * steps, syy = dyy * steps
    for j in 0..<size {
      let out = dst.pointer(x, y + j)
      var vx = origin.x + sxx * x + sxy * (y + j)
      var vy = origin.y + syx * x + syy * (y + j)
      for i in 0..<size {
        let px = vx >> shift, py = vy >> shift
        let fx = px & mask, fy = py & mask
        let ix = max(-1, min(px >> precision, width - 1))
        let iy = max(-1, min(py >> precision, height - 1))
        let p = src.pointer(ix, iy)
        let top = (s - fx) * Int(p[0]) + fx * Int(p[1])
        let bottom = (s - fx) * Int(p[src.stride]) + fx * Int(p[src.stride + 1])
        out[i] = UInt8(truncatingIfNeeded: ((s - fy) * top + fy * bottom + bias) >> (2 * precision))
        vx += sxx
        vy += syx
      }
    }
  }
}
