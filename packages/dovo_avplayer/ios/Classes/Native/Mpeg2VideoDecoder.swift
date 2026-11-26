// OWNER: NAT-06
//
// Dovo's own MPEG-1 / MPEG-2 video decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5b): ISO/IEC
// 13818-2 up to Main Profile at High Level (and 4:2:2 / 4:4:4 streams), plus ISO/IEC 11172-2. The
// player uses VideoToolbox where the system decodes MPEG-2 and this decoder elsewhere.
//
// - Packets: one Matroska block holds a picture, possibly with sequence / GOP headers before it,
//   or both field pictures of a frame; start codes split it. CodecPrivate carries the sequence
//   header (and its extensions).
// - Pictures: I, P and B (and MPEG-1 D pictures); frame or field pictures (two fields make one
//   frame, woven, with the field order handed to the pipeline, which deinterlaces); slices decode
//   in parallel (Mpeg2VideoSlice). 4:2:2 and 4:4:4 streams leave at their own chroma resolution.
// - Timing: a frame lasts two fields, three with repeat_first_field (3:2 pulldown), or two or
//   three frame periods in a progressive sequence (6.3.10); frames that share a packet follow one
//   another by those durations. The frame rate includes frame_rate_extension_n / _d.
// - Scalability: the base layer of a scalable stream decodes as it is; a stream that carries a
//   sequence_scalable_extension in another mode than data partitioning is an enhancement layer
//   that needs a lower layer this decoder never sees, so its pictures are skipped (every
//   extension is parsed or skipped by its start code). The base partition of a data-partitioned
//   stream decodes up to each slice's priority_breakpoint.
// - Order: B frames leave at once; I and P frames wait for the next I or P (low-delay streams
//   leave at once). Each frame carries the timestamp of the packet its first field came in.
// - After a seek, P and B pictures whose references are missing are skipped rather than shown
//   broken; B pictures the player won't show are skipped without decoding.

import CoreVideo
import Foundation

final class Mpeg2VideoDecoder: NativeVideoDecoderSkipping {
  private let pool: NativePicturePool
  private let trackWidth: Int
  private let trackHeight: Int

  // Sequence state.
  private var horizontalSize = 0
  private var verticalSize = 0
  private var mpeg2 = false
  private var progressiveSequence = true
  private var chromaFormat = 1
  private var lowDelay = false
  private var aspectCode = 0
  private var frameRateCode = 0
  private var frameRateExtension = (n: 0, d: 0)
  /// sequence_scalable_extension: the base partition of data partitioning (decodable), or an
  /// enhancement layer (undecodable alone).
  private var dataPartitioning = false
  private var enhancementLayer = false
  private var displayWidth = 0
  private var displayHeight = 0
  private var closedGop = false
  /// Quantiser matrices in raster order: intra, non-intra, chroma intra, chroma non-intra.
  private let matrices = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)

  // The picture being collected (header and coding extension).
  private var codingType = 0
  private var structure = 3
  private var fcode = (1, 1, 1, 1)
  private var fullPelForward = false
  private var fullPelBackward = false
  private var intraDcPrecision = 0
  private var topFieldFirst = true
  private var framePredFrameDct = true
  private var concealment = false
  private var qScaleType = false
  private var intraVlc = false
  private var alternateScan = false
  private var progressiveFrame = true
  private var repeatFirstField = false
  private var slices: [Int] = []

  // Frames.
  private var frames: [Mpeg2Frame] = []
  private var older: Mpeg2Frame?
  private var newer: Mpeg2Frame?
  private var firstField: (frame: Mpeg2Frame, structure: Int, codingType: Int)?
  private var skippedFirstField: Int?
  private let workers: [Mpeg2SliceWorker]
  /// The picture's macroblock map for concealment (see `Mpeg2PictureParams.map`).
  private var concealmentMap: UnsafeMutablePointer<Int32>?
  private var concealmentMapSize = 0
  /// Macroblocks hidden by concealment so far (damaged or missing slices).
  private(set) var concealedMacroblocks = 0

  // The packet being parsed (padded with zeros for the bit reader).
  private var buffer: UnsafeMutablePointer<UInt8>
  private var capacity = 0
  private var length = 0
  private var startCodes: [Int] = []

  /// Larger pictures (beyond every MPEG-2 level) are taken for corrupt headers.
  private static let maxSize = 4096

  private enum Context { case none, sequence, gop, picture }
  private var context = Context.none

  init?(track: MkvTrack) {
    guard track.codecId == "V_MPEG2" || track.codecId == "V_MPEG1" else { return nil }
    pool = NativePicturePool(track: track, siting: track.codecId == "V_MPEG1" ? .center : .left)
    trackWidth = track.width
    trackHeight = track.height
    capacity = 64 * 1024
    buffer = .allocate(capacity: capacity + 16)
    let count = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
    workers = (0..<count).map { _ in Mpeg2SliceWorker() }
    resetMatrices(loadIntra: false, loadNonIntra: false)
    if let config = track.codecPrivate, !config.isEmpty {
      _ = parse(config, ptsNs: 0, skipDisposable: true, headersOnly: true)
      if horizontalSize == 0, trackWidth <= 0 || trackHeight <= 0 { return nil }
    }
  }

  deinit {
    buffer.deallocate()
    matrices.deallocate()
    concealmentMap?.deallocate()
  }

  var width: Int { horizontalSize > 0 ? horizontalSize : trackWidth }
  var height: Int { verticalSize > 0 ? verticalSize : trackHeight }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    parse(packet, ptsNs: ptsNs, skipDisposable: false, headersOnly: false)
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool, skipDisposable: Bool) -> [NativePicture] {
    parse(packet, ptsNs: ptsNs, skipDisposable: skipDisposable, headersOnly: false)
  }

  func flush() -> [NativePicture] {
    var out: [NativePicture] = []
    if let first = firstField {
      firstField = nil
      complete(first.frame, codingType: first.codingType, &out)
    }
    if let frame = newer, !frame.shown { emit(frame, &out) }
    return out
  }

  func reset() {
    older = nil
    newer = nil
    firstField = nil
    skippedFirstField = nil
    for frame in frames { frame.shown = true }
  }

  // MARK: - Packet

  private func parse(_ packet: Data, ptsNs: Int64, skipDisposable: Bool, headersOnly: Bool) -> [NativePicture] {
    load(packet)
    findStartCodes()
    var out: [NativePicture] = []
    var nextPtsNs = ptsNs
    var collecting = false
    func finish() {
      guard collecting else { return }
      collecting = false
      if !headersOnly { finishPicture(nextPtsNs: &nextPtsNs, skipDisposable: skipDisposable, &out) }
    }
    for entry in startCodes {
      let start = entry >> 8, code = entry & 0xFF
      if code >= 0x01 && code <= 0xAF {
        if collecting { slices.append(start << 8 | code) }
        continue
      }
      if code == 0xB5 {
        parseExtension(start + 4)
        continue
      }
      if code == 0xB2 { continue }
      finish()
      switch code {
      case 0xB3:
        parseSequenceHeader(start + 4)
      case 0xB8:
        var bits = Mpeg2Bits(buffer, limit: length, byteOffset: start + 4)
        bits.skip(25)
        closedGop = bits.flag()
        context = .gop
      case 0x00:
        collecting = parsePictureHeader(start + 4)
        slices.removeAll(keepingCapacity: true)
      default:
        context = .none
      }
    }
    finish()
    return out
  }

  /// Copies [packet] into the padded parse buffer.
  private func load(_ packet: Data) {
    if packet.count > capacity {
      buffer.deallocate()
      capacity = packet.count + packet.count / 2
      buffer = .allocate(capacity: capacity + 16)
    }
    length = packet.count
    packet.withUnsafeBytes { raw in
      if let base = raw.baseAddress { buffer.update(from: base.assumingMemoryBound(to: UInt8.self), count: length) }
    }
    (buffer + length).initialize(repeating: 0, count: 16)
  }

  /// Every start code as `offset << 8 | code`.
  private func findStartCodes() {
    startCodes.removeAll(keepingCapacity: true)
    let b = buffer, n = length
    var i = 0
    while i + 3 < n {
      let c = b[i + 2]
      if c > 1 {
        i += 3
      } else if c == 1, b[i] == 0, b[i + 1] == 0 {
        startCodes.append(i << 8 | Int(b[i + 3]))
        i += 4
      } else {
        i += 1
      }
    }
  }

  // MARK: - Headers (6.2.2, 6.2.3)

  private func parseSequenceHeader(_ offset: Int) {
    var bits = Mpeg2Bits(buffer, limit: length, byteOffset: offset)
    let h = bits.read(12), v = bits.read(12)
    let aspect = bits.read(4), rate = bits.read(4)
    bits.skip(18 + 1 + 10 + 1)
    guard h > 0, v > 0, !bits.overrun else { return }
    horizontalSize = h
    verticalSize = v
    aspectCode = aspect
    frameRateCode = rate
    let loadIntra = bits.flag()
    if loadIntra { readMatrix(&bits, into: matrices) }
    let loadNonIntra = bits.flag()
    if loadNonIntra { readMatrix(&bits, into: matrices + 64) }
    resetMatrices(loadIntra: loadIntra, loadNonIntra: loadNonIntra)
    mpeg2 = false
    progressiveSequence = true
    chromaFormat = 1
    lowDelay = false
    frameRateExtension = (0, 0)
    dataPartitioning = false
    enhancementLayer = false
    displayWidth = 0
    displayHeight = 0
    context = .sequence
  }

  /// Defaults for the matrices not loaded; chroma takes the luma matrices.
  private func resetMatrices(loadIntra: Bool, loadNonIntra: Bool) {
    if !loadIntra { matrices.update(from: Mpeg2Tables.defaultIntra, count: 64) }
    if !loadNonIntra { (matrices + 64).update(repeating: 16, count: 64) }
    (matrices + 128).update(from: matrices, count: 128)
  }

  /// 64 matrix values in zigzag order, stored in raster order.
  private func readMatrix(_ bits: inout Mpeg2Bits, into m: UnsafeMutablePointer<UInt8>) {
    for i in 0..<64 { m[Int(Mpeg2Tables.zigzag[i])] = UInt8(max(bits.read(8), 1)) }
  }

  private func parseExtension(_ offset: Int) {
    var bits = Mpeg2Bits(buffer, limit: length, byteOffset: offset)
    let id = bits.read(4)
    switch (id, context) {
    case (1, .sequence):
      bits.skip(8)
      progressiveSequence = bits.flag()
      let chroma = bits.read(2)
      chromaFormat = chroma == 0 ? 1 : chroma
      let hExt = bits.read(2), vExt = bits.read(2)
      bits.skip(12 + 1 + 8)
      lowDelay = bits.flag()
      frameRateExtension = (bits.read(2), bits.read(5))
      horizontalSize = horizontalSize & 0xFFF | hExt << 12
      verticalSize = verticalSize & 0xFFF | vExt << 12
      mpeg2 = true
    case (2, .sequence):
      bits.skip(3)
      if bits.flag() {
        let primaries = bits.read(8), transfer = bits.read(8), matrix = bits.read(8)
        pool.setStreamColour(NativePicturePool.Colour(primaries: primaries, transfer: transfer, matrix: matrix))
      }
      displayWidth = bits.read(14)
      bits.skip(1)
      displayHeight = bits.read(14)
    case (5, .sequence):
      // sequence_scalable_extension: scalable_mode and layer_id (the rest describes the layering).
      let mode = bits.read(2), layer = bits.read(4)
      dataPartitioning = mode == 0 && layer == 0
      enhancementLayer = !dataPartitioning
    case (3, _):
      if bits.flag() {
        readMatrix(&bits, into: matrices)
        (matrices + 128).update(from: matrices, count: 64)
      }
      if bits.flag() {
        readMatrix(&bits, into: matrices + 64)
        (matrices + 192).update(from: matrices + 64, count: 64)
      }
      if bits.flag() { readMatrix(&bits, into: matrices + 128) }
      if bits.flag() { readMatrix(&bits, into: matrices + 192) }
    case (8, .picture):
      fcode = (bits.read(4), bits.read(4), bits.read(4), bits.read(4))
      intraDcPrecision = bits.read(2)
      let s = bits.read(2)
      structure = s == 0 ? 3 : s
      topFieldFirst = bits.flag()
      framePredFrameDct = bits.flag()
      concealment = bits.flag()
      qScaleType = bits.flag()
      intraVlc = bits.flag()
      alternateScan = bits.flag()
      repeatFirstField = bits.flag()
      bits.skip(1) // chroma_420_type
      progressiveFrame = bits.flag()
    default:
      break
    }
  }

  /// The picture header; false for pictures this decoder does not take (corrupt headers, D
  /// pictures outside MPEG-1).
  private func parsePictureHeader(_ offset: Int) -> Bool {
    var bits = Mpeg2Bits(buffer, limit: length, byteOffset: offset)
    bits.skip(10)
    codingType = bits.read(3)
    bits.skip(16)
    var forwardCode = 7, backwardCode = 7
    fullPelForward = false
    fullPelBackward = false
    if codingType == 2 || codingType == 3 {
      fullPelForward = bits.flag()
      forwardCode = bits.read(3)
    }
    if codingType == 3 {
      fullPelBackward = bits.flag()
      backwardCode = bits.read(3)
    }
    // MPEG-1 values; an MPEG-2 picture coding extension replaces them.
    fcode = (forwardCode, forwardCode, backwardCode, backwardCode)
    structure = 3
    intraDcPrecision = 0
    topFieldFirst = true
    framePredFrameDct = true
    concealment = false
    qScaleType = false
    intraVlc = false
    alternateScan = false
    progressiveFrame = true
    repeatFirstField = false
    context = .picture
    return ((1...3).contains(codingType) || (codingType == 4 && !mpeg2)) && !bits.overrun
  }

  // MARK: - Pictures

  private func finishPicture(nextPtsNs: inout Int64, skipDisposable: Bool, _ out: inout [NativePicture]) {
    guard horizontalSize > 0, verticalSize > 0, horizontalSize <= Self.maxSize, verticalSize <= Self.maxSize,
          !slices.isEmpty, !enhancementLayer else { return }
    let mbWidth = (horizontalSize + 15) / 16
    let frameRows = !mpeg2 || progressiveSequence ? (verticalSize + 15) / 16 : 2 * ((verticalSize + 31) / 32)
    ensureFrames(width: mbWidth * 16, height: frameRows * 16)
    pool.setChromaSiting(mpeg2 ? .left : .center)
    updateAspect()
    let isField = mpeg2 && structure != 3
    if !isField { structure = 3 }

    // The second field of a frame whose first field was skipped is skipped too.
    if isField, let skipped = skippedFirstField, skipped != structure {
      skippedFirstField = nil
      return
    }
    skippedFirstField = nil

    let frame: Mpeg2Frame
    let second: Bool
    // A frame's type is its first field's (an I frame may have a P second field).
    var frameType = codingType
    if isField, let first = firstField, first.structure != structure {
      frame = first.frame
      second = true
      frameType = first.codingType
      firstField = nil
    } else {
      if let first = firstField {
        // A lone field: the frame ends with what it has.
        firstField = nil
        complete(first.frame, codingType: first.codingType, &out)
      }
      let missing: Bool = switch codingType {
      case 2: newer == nil
      case 3: skipDisposable || newer == nil || (older == nil && !closedGop)
      case 4: skipDisposable
      default: false
      }
      if missing {
        if isField { skippedFirstField = structure }
        return
      }
      if codingType == 1 || codingType == 2, let previous = newer, !previous.shown { emit(previous, &out) }
      guard let free = frames.first(where: { $0 !== older && $0 !== newer }) else { return }
      frame = free
      frame.ptsNs = nextPtsNs
      frame.durationNs = frameDurationNs(field: isField)
      nextPtsNs += frame.durationNs
      frame.shown = false
      frame.progressive = !mpeg2 || progressiveFrame
      frame.topFirst = isField ? structure == 1 : topFieldFirst
      // Field pictures never repeat a field; a progressive frame's repeat is in its duration.
      frame.repeatFirstField = !isField && !frame.progressive && repeatFirstField
      second = false
    }

    var p = Mpeg2PictureParams(
      intraQ: matrices, nonIntraQ: matrices + 64, chromaIntraQ: matrices + 128, chromaNonIntraQ: matrices + 192,
      current: frame)
    p.mpeg2 = mpeg2
    p.codingType = codingType
    p.structure = structure
    p.secondField = second
    (p.fcode00, p.fcode01, p.fcode10, p.fcode11) = fcode
    p.fullPelForward = fullPelForward
    p.fullPelBackward = fullPelBackward
    p.intraDcPrecision = mpeg2 ? intraDcPrecision : 0
    p.framePredFrameDct = framePredFrameDct
    p.concealment = concealment
    p.qScaleType = qScaleType
    p.intraVlc = intraVlc
    p.alternateScan = alternateScan
    p.topFieldFirst = topFieldFirst
    p.chroma = mpeg2 ? chromaFormat : 1
    p.mbWidth = mbWidth
    p.mbRows = isField ? frameRows / 2 : frameRows
    p.verticalExtension = verticalSize > 2800
    p.dataPartitioning = dataPartitioning
    switch codingType {
    case 2:
      p.forward = newer ?? frame
    case 3:
      p.forward = older ?? newer
      p.backward = newer
    default:
      break
    }
    let macroblocks = p.mbWidth * p.mbRows
    if concealmentMapSize < macroblocks {
      concealmentMap?.deallocate()
      concealmentMap = .allocate(capacity: macroblocks * 3)
      concealmentMapSize = macroblocks
    }
    concealmentMap?.initialize(repeating: 0, count: macroblocks * 3)
    p.map = concealmentMap
    decodeSlices(p)
    // A reference of the right size for an I picture's lost macroblocks: the latest one.
    let previous = newer.flatMap { $0 === frame ? older : $0 }
    concealedMacroblocks += Mpeg2Concealment.conceal(p, previous: previous)

    if isField, !second {
      firstField = (frame, structure, codingType)
      return
    }
    complete(frame, codingType: frameType, &out)
  }

  private func complete(_ frame: Mpeg2Frame, codingType type: Int, _ out: inout [NativePicture]) {
    // B and D pictures are never references.
    if type == 3 || type == 4 {
      emit(frame, &out)
      return
    }
    older = newer
    newer = frame
    if lowDelay { emit(frame, &out) }
  }

  private func emit(_ frame: Mpeg2Frame, _ out: inout [NativePicture]) {
    frame.shown = true
    // The frame's own layout: a damaged sequence extension may have changed the chroma format
    // since it was allocated (a frame handed out at a flush), and its planes are what they are.
    let shiftX = frame.chromaWidth == frame.width ? 0 : 1
    let shiftY = frame.chromaHeight == frame.height ? 0 : 1
    let picture = NativePlanarPicture(
      y: NativePlane(base: UnsafePointer(frame.y), stride: frame.width),
      cb: NativePlane(base: UnsafePointer(frame.cb), stride: frame.chromaWidth),
      cr: NativePlane(base: UnsafePointer(frame.cr), stride: frame.chromaWidth),
      chromaShiftX: shiftX, chromaShiftY: shiftY)
    let w = min(horizontalSize, frame.width), h = min(verticalSize, frame.height)
    guard let pixels = pool.write(picture, width: w, height: h) else { return }
    var shown = NativePicture(pixels: pixels, ptsNs: frame.ptsNs, durationNs: frame.durationNs > 0 ? frame.durationNs : nil)
    if !frame.progressive {
      NativePicturePool.markInterlaced(pixels, topFirst: frame.topFirst)
      shown.fieldOrder = frame.topFirst ? .topFirst : .bottomFirst
      shown.repeatFirstField = frame.repeatFirstField
    }
    out.append(shown)
  }

  /// How long the frame starting now is shown (6.3.10): two fields, three with
  /// repeat_first_field; in a progressive sequence one frame period, two with repeat_first_field,
  /// three with top_field_first as well. 0 when the frame rate is unknown.
  private func frameDurationNs(field: Bool) -> Int64 {
    guard frameRateCode > 0, frameRateCode < Mpeg2Tables.framePeriodNs.count else { return 0 }
    var period = Mpeg2Tables.framePeriodNs[frameRateCode]
    if mpeg2, frameRateExtension != (0, 0) {
      period = period * Int64(frameRateExtension.d + 1) / Int64(frameRateExtension.n + 1)
    }
    guard mpeg2, !field, repeatFirstField else { return period }
    return progressiveSequence ? period * (topFieldFirst ? 3 : 2) : period * 3 / 2
  }

  /// Three frame stores for the current size and chroma format (references are dropped on a change).
  private func ensureFrames(width: Int, height: Int) {
    let chroma = mpeg2 ? chromaFormat : 1
    if let f = frames.first, f.width == width, f.height == height,
       f.chromaWidth == (chroma == 3 ? width : width >> 1), f.chromaHeight == (chroma == 1 ? height >> 1 : height) {
      return
    }
    frames = (0..<3).map { _ in Mpeg2Frame(width: width, height: height, chroma: chroma) }
    older = nil
    newer = nil
    firstField = nil
  }

  /// The sample aspect ratio from aspect_ratio_information (a display ratio in MPEG-2, the pel
  /// aspect in MPEG-1).
  private func updateAspect() {
    if mpeg2 {
      let w = displayWidth > 0 ? displayWidth : horizontalSize
      let h = displayHeight > 0 ? displayHeight : verticalSize
      switch aspectCode {
      case 1: pool.setStreamAspect(h: 1, v: 1)
      case 2: pool.setStreamAspect(h: 4 * h, v: 3 * w)
      case 3: pool.setStreamAspect(h: 16 * h, v: 9 * w)
      case 4: pool.setStreamAspect(h: 221 * h, v: 100 * w)
      default: break
      }
    } else if aspectCode > 0, aspectCode < Mpeg2Tables.mpeg1PelAspect.count {
      pool.setStreamAspect(h: 10000, v: Mpeg2Tables.mpeg1PelAspect[aspectCode])
    }
  }

  /// Decodes the collected slices, in parallel when there are several.
  private func decodeSlices(_ p: Mpeg2PictureParams) {
    let count = slices.count
    let data = UnsafePointer(buffer), limit = length
    let workerCount = min(workers.count, count)
    slices.withUnsafeBufferPointer { list in
      if workerCount <= 1 {
        for entry in list { workers[0].decodeSlice(at: entry >> 8, code: entry & 0xFF, data: data, limit: limit, p) }
        return
      }
      DispatchQueue.concurrentPerform(iterations: workerCount) { w in
        let worker = workers[w]
        var i = w
        while i < count {
          let entry = list[i]
          worker.decodeSlice(at: entry >> 8, code: entry & 0xFF, data: data, limit: limit, p)
          i += workerCount
        }
      }
    }
  }
}
