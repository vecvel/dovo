// OWNER: NAT-06
//
// Dovo's own VC-1 decoder (SMPTE 421M) behind the NativeVideoDecoder interface: Windows Media
// Video 9 (WMV3, Simple and Main profiles, sequence header in the codec private data) and VC-1
// Advanced profile (WVC1/WMVA, start-code delimited sequence, entry-point, frame, field and slice
// units). Pictures leave in presentation order: anchors are held until the next anchor arrives,
// B pictures go out at once.

import CoreVideo
import Foundation

final class Vc1Decoder: NativeVideoDecoder {
  private let ctx = Vc1Context()
  private let packet = VideoPacketBuffer()
  private let output = VideoPixelBufferOutput()
  private var timestamps = VideoTimestampQueue()
  private let framePool = VideoFramePool()
  private var sparePictures: [Vc1Picture] = []

  /// The newest and the previous anchor (I/P) picture.
  private var lastAnchor: Vc1Picture?
  private var prevAnchor: Vc1Picture?
  /// The newest anchor, not output yet.
  private var heldAnchor: Vc1Picture?
  private var needKeyframe = true
  private var haveSequence = false
  private let advanced: Bool
  private var lumaExpand: [UInt8]?
  private var chromaExpand: [UInt8]?

  private(set) var width: Int
  private(set) var height: Int

  /// A decoder for a VFW track with FourCC WMV3, WVC1 or WMVA.
  static func make(header: VfwBitmapHeader, track: MediaTrack) -> NativeVideoDecoder? {
    let w = header.width > 0 ? header.width : track.width
    let h = abs(header.height) > 0 ? abs(header.height) : track.height
    switch header.fourCC {
    case "WMV3":
      return Vc1Decoder(advanced: false, extraData: header.extraData, width: w, height: h,
                        frameDurationNs: track.defaultDurationNs)
    case "WVC1", "WMVA":
      return Vc1Decoder(advanced: true, extraData: header.extraData, width: w, height: h,
                        frameDurationNs: track.defaultDurationNs)
    default:
      return nil
    }
  }

  init?(advanced: Bool, extraData: Data, width: Int, height: Int, frameDurationNs: Int64?) {
    self.advanced = advanced
    self.width = width
    self.height = height
    timestamps.frameDurationNs = frameDurationNs
    if advanced {
      if !extraData.isEmpty { process(extraData, headersOnly: true) }
    } else {
      guard extraData.count >= 4, width > 0, height > 0 else { return nil }
      extraData.withUnsafeBytes { packet.load($0) }
      var bits = packet.reader()
      guard let seq = Vc1Sequence.parseSimpleMain(&bits, width: width, height: height) else { return nil }
      if seq.resSprite { return nil }
      ctx.seq = seq
      ctx.configure(width: width, height: height)
      haveSequence = true
    }
  }

  // MARK: NativeVideoDecoder

  func decode(_ data: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    timestamps.push(ptsNs)
    var out: [NativePicture] = []
    if advanced {
      process(data, headersOnly: false, into: &out)
    } else {
      decodeSimpleMain(data, into: &out)
    }
    return out
  }

  func flush() -> [NativePicture] {
    var out: [NativePicture] = []
    if let held = heldAnchor {
      emit(held, into: &out)
      heldAnchor = nil
    }
    return out
  }

  func reset() {
    lastAnchor = nil
    prevAnchor = nil
    heldAnchor = nil
    ctx.fwd = nil
    ctx.bwd = nil
    ctx.cur = nil
    ctx.icLast = .identity
    ctx.icNext = .identity
    timestamps.removeAll()
    needKeyframe = true
  }

  // MARK: Simple / Main

  private func decodeSimpleMain(_ data: Data, into out: inout [NativePicture]) {
    guard haveSequence else { return }
    if data.count <= 2 {
      // A dropped frame: show the last anchor again.
      if let anchor = lastAnchor { repeatAnchor(anchor, into: &out) } else { timestamps.dropOne() }
      return
    }
    data.withUnsafeBytes { packet.load($0) }
    ctx.bits = packet.reader()
    guard ctx.parseSimpleMainHeader() else { timestamps.dropOne(); return }
    decodePicture(into: &out) { [ctx] in ctx.decodeRows(0, ctx.mbHeight) }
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
      var units: [(code: UInt8, start: Int, end: Int)] = []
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
      var frameUnits: [(code: UInt8, start: Int, end: Int)] = []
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
            width = ctx.seq.codedWidth
            height = ctx.seq.codedHeight
            ctx.configure(width: width, height: height)
          }
        case .frame, .field, .slice:
          frameUnits.append(u)
        default:
          break
        }
      }
      guard !headersOnly, !frameUnits.isEmpty else { return }
      decodeAdvancedFrame(raw, units: frameUnits, into: &out)
    }
  }

  private func decodeAdvancedFrame(_ raw: UnsafeRawBufferPointer, units: [(code: UInt8, start: Int, end: Int)],
                                   into out: inout [NativePicture]) {
    guard haveSequence, ctx.seq.hasEntryPoint || ctx.seq.codedWidth > 0 else { timestamps.dropOne(); return }
    if ctx.mbWidth == 0 {
      width = ctx.seq.codedWidth
      height = ctx.seq.codedHeight
      ctx.configure(width: width, height: height)
    }
    // Group: the frame unit with its slices, then optionally a field unit with its slices.
    var first: [(code: UInt8, start: Int, end: Int)] = []
    var second: [(code: UInt8, start: Int, end: Int)] = []
    for u in units {
      if u.code == Vc1StartCode.field.rawValue { second.append(u); continue }
      if second.isEmpty { first.append(u) } else { second.append(u) }
    }
    guard let head = first.first, head.code == Vc1StartCode.frame.rawValue else { timestamps.dropOne(); return }
    packet.loadUnescaped(UnsafeRawBufferPointer(rebasing: raw[head.start..<head.end]))
    ctx.bits = packet.reader()
    guard ctx.parseAdvancedHeader(second: false) else { timestamps.dropOne(); return }
    if ctx.skippedPicture {
      if let anchor = lastAnchor { repeatAnchor(anchor, into: &out) } else { timestamps.dropOne() }
      return
    }
    decodePicture(into: &out) { [self] in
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
  private func decodeSlices(_ raw: UnsafeRawBufferPointer, _ units: [(code: UInt8, start: Int, end: Int)]) -> Bool {
    var bounds: [(row: Int, unit: Int)] = [(0, 0)]
    // Slice units: SLICE_ADDR (9 bits) gives the first row.
    var sliceReaders: [Int: (Int, Bool)] = [:]
    for (k, u) in units.enumerated() where k > 0 && u.code == Vc1StartCode.slice.rawValue {
      guard u.end - u.start >= 2 else { continue }
      let addr = (Int(raw[u.start]) << 1) | Int(raw[u.start + 1] >> 7)
      bounds.append((addr, k))
      sliceReaders[k] = (addr, raw[u.start + 1] & 0x40 != 0)
    }
    var ok = true
    for (index, b) in bounds.enumerated() {
      let end = index + 1 < bounds.count ? bounds[index + 1].row : ctx.mbHeight
      if b.unit != 0 {
        let u = units[b.unit]
        packet.loadUnescaped(UnsafeRawBufferPointer(rebasing: raw[u.start..<u.end]))
        ctx.bits = packet.reader(bitOffset: 10)
        if sliceReaders[b.unit]?.1 == true {
          guard ctx.parseAdvancedHeader(second: ctx.secondField) else { return false }
        }
      }
      if !ctx.decodeRows(b.row, end) { ok = false }
    }
    return ok
  }

  // MARK: Pictures

  private func newPicture() -> Vc1Picture {
    let w = ctx.mbWidth, h = ctx.mbHeightFrame
    if let i = sparePictures.firstIndex(where: { $0.mbWidth == w && $0.mbHeight == h }) {
      return sparePictures.remove(at: i)
    }
    return Vc1Picture(frame: framePool.frame(width: w * 16, height: h * 16), mbWidth: w, mbHeight: h)
  }

  private func recycle(_ picture: Vc1Picture?) {
    guard let picture, picture !== lastAnchor, picture !== prevAnchor, picture !== heldAnchor,
          sparePictures.count < 4 else { return }
    sparePictures.append(picture)
  }

  /// Per-field setup after a header has been parsed.
  private func startField() {
    ctx.resetPictureState()
    ctx.prepareReferenceMaps()
  }

  /// Sets up references for the parsed picture header, runs [body] (the macroblock rows of all
  /// fields), finishes and emits the picture in presentation order.
  private func decodePicture(into out: inout [NativePicture], _ body: () -> Bool) {
    let isB = ctx.pictType == .b
    let intra = ctx.pictType == .i || ctx.isBI
    if needKeyframe {
      guard intra && !isB else { timestamps.dropOne(); return }
      needKeyframe = false
    }
    if isB && !ctx.isBI {
      guard prevAnchor != nil || ctx.fcm == .field, lastAnchor != nil else { timestamps.dropOne(); return }
      ctx.fwd = prevAnchor ?? lastAnchor
      ctx.bwd = lastAnchor
    } else {
      ctx.fwd = lastAnchor
      ctx.bwd = nil
      if ctx.pictType == .p && lastAnchor == nil { timestamps.dropOne(); return }
    }
    let picture = newPicture()
    picture.type = ctx.pictType
    picture.fcm = ctx.fcm
    picture.rangeReduced = ctx.rangeredfrm
    picture.rangeMapY = ctx.seq.rangeMapY
    picture.rangeMapUV = ctx.seq.rangeMapUV
    if intra { picture.clearDirect() }
    ctx.cur = picture
    startField()
    _ = body()
    ctx.finishPicture()
    ctx.cur = nil
    if isB {
      emit(picture, into: &out)
      recycle(picture)
    } else {
      if let held = heldAnchor { emit(held, into: &out) }
      let dropped = prevAnchor
      prevAnchor = lastAnchor
      lastAnchor = picture
      heldAnchor = picture
      recycle(dropped)
    }
  }

  /// A skipped picture: the last anchor shown again (as a new anchor for what follows).
  private func repeatAnchor(_ anchor: Vc1Picture, into out: inout [NativePicture]) {
    let picture = newPicture()
    picture.frame.copy(from: anchor.frame)
    picture.type = .p
    picture.fcm = anchor.fcm
    picture.rangeReduced = anchor.rangeReduced
    picture.rangeMapY = anchor.rangeMapY
    picture.rangeMapUV = anchor.rangeMapUV
    picture.clearDirect()
    if let held = heldAnchor { emit(held, into: &out) }
    let dropped = prevAnchor
    prevAnchor = lastAnchor
    lastAnchor = picture
    heldAnchor = picture
    recycle(dropped)
  }

  /// Converts [picture] to a pixel buffer with the next presentation time.
  private func emit(_ picture: Vc1Picture, into out: inout [NativePicture]) {
    let pts = timestamps.pop()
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
    let buffer: CVPixelBuffer? = lumaMap.withOptionalPointer { lp in
      chromaMap.withOptionalPointer { cp in
        output.pixelBuffer(picture.frame, width: width, height: height, lumaMap: lp, chromaMap: cp)
      }
    }
    guard let buffer else { return }
    out.append(NativePicture(pixels: buffer, ptsNs: pts, durationNs: timestamps.frameDurationNs))
  }
}

private extension Optional where Wrapped == [UInt8] {
  func withOptionalPointer<R>(_ body: (UnsafePointer<UInt8>?) -> R) -> R {
    guard let array = self else { return body(nil) }
    return array.withUnsafeBufferPointer { body($0.baseAddress) }
  }
}
