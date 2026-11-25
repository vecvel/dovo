// OWNER: NAT-06
//
// Dovo's own VP9 decoder (VP9 bitstream specification v0.6), for WebM/Matroska "V_VP9" tracks on
// devices without Apple's VP9 decoder (NativeFormats routes VP9 to VideoToolbox where the system
// has it). Profiles 0-3: 8, 10 and 12 bits, 4:2:0, 4:2:2, 4:4:0 and 4:4:4 (output as 4:2:0).
//
// Per packet: superframes are split (Annex B); each frame's uncompressed and compressed headers
// are parsed here; tiles decode on Vp9TileWorker instances, the tile columns of a tile row in
// parallel; the loop filter runs as a superblock wavefront; then backward probability adaptation,
// the reference updates and the border extension. show_existing_frame outputs a reference again.
// Frame size changes and scaled references are supported; pictures are recycled through a pool.
// VP9 has no reordering at the decoder: shown frames leave in decode order, which is
// presentation order.

import CoreVideo
import Foundation

enum Vp9Error: Error {
  case corrupt
  case unsupported
}

final class Vp9Decoder: NativeVideoDecoder {
  private(set) var width: Int
  private(set) var height: Int
  private let defaultDurationNs: Int64?
  private let trackColor: MediaColour

  // Persistent stream state.
  private var refSlots: [VpxPicture<UInt16>?] = Array(repeating: nil, count: 8)
  private let frameContexts: [UnsafeMutablePointer<UInt8>]
  private let probs: UnsafeMutablePointer<UInt8>
  private let counts: UnsafeMutablePointer<UInt32>
  private let f = Vp9FrameState()
  private var workers: [Vp9TileWorker] = []
  private let pool = VpxPicturePool<UInt16>(border: 96)
  private let output = VpxPixelBufferFactory()
  private var needsKeyFrame = true

  // Colour configuration (kept for inter frames).
  private var profile = 0
  private var bitDepth = 8
  private var colorSpace = 0
  private var colorRange = 0
  private var subsamplingX = 1
  private var subsamplingY = 1

  // compute_image_size history (7.2.6).
  private var sizeInitialized = false
  private var lastWidth = 0
  private var lastHeight = 0
  private var lastShowFrame = false
  private var frameType = 0  // 0 key frame
  private var lastFrameType = 0

  // Loop filter deltas and segmentation persist across frames.
  private var lfDeltaEnabled = false
  private var lfRefDeltas: [Int] = [1, 0, -1, -1]
  private var lfModeDeltas: [Int] = [0, 0]
  private var segAbsOrDelta = false

  // The frame being decoded.
  private struct Header {
    var showExisting = false
    var showIndex = 0
    var showFrame = true
    var errorResilient = false
    var intraOnly = false
    var resetFrameContext = 0
    var refreshFlags = 0
    var refIdx = [0, 0, 0]
    var refreshFrameContext = false
    var frameParallel = true
    var contextIdx = 0
    var filterLevel = 0
    var sharpness = 0
    var baseQ = 0
    var deltaQYDc = 0
    var deltaQUvDc = 0
    var deltaQUvAc = 0
    var tileColsLog2 = 0
    var tileRowsLog2 = 0
    var headerSize = 0
  }

  init?(track: MkvTrack) {
    width = track.width
    height = track.height
    defaultDurationNs = track.defaultDurationNs
    trackColor = track.colour
    frameContexts = (0..<4).map { _ in
      let p = UnsafeMutablePointer<UInt8>.allocate(capacity: Vp9P.size)
      Vp9P.defaults.withUnsafeBufferPointer { p.initialize(from: $0.baseAddress!, count: Vp9P.size) }
      return p
    }
    probs = .allocate(capacity: Vp9P.size)
    probs.initialize(repeating: 0, count: Vp9P.size)
    counts = .allocate(capacity: Vp9C.size)
    counts.initialize(repeating: 0, count: Vp9C.size)
    f.probs = probs
  }

  deinit {
    frameContexts.forEach { $0.deallocate() }
    probs.deallocate()
    counts.deallocate()
  }

  // MARK: NativeVideoDecoder

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    var shown: [VpxPicture<UInt16>] = []
    packet.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else { return }
      for (offset, size) in Self.superframeFrames(base, count: raw.count) {
        do {
          if let picture = try decodeFrame(base + offset, count: size) { shown.append(picture) }
        } catch {
          needsKeyFrame = true
          break
        }
      }
    }
    var out: [NativePicture] = []
    for (i, picture) in shown.enumerated() {
      guard let pixels = makePixels(picture) else { continue }
      let pts = ptsNs + Int64(i) * (defaultDurationNs ?? 0)
      out.append(NativePicture(pixels: pixels, ptsNs: pts, durationNs: defaultDurationNs))
    }
    return out
  }

  func flush() -> [NativePicture] { [] }

  func reset() {
    needsKeyFrame = true
    refSlots = Array(repeating: nil, count: 8)
    f.references = [nil, nil, nil]
    f.current = nil
  }

  private func makePixels(_ picture: VpxPicture<UInt16>) -> CVPixelBuffer? {
    var color = VpxColor()
    switch colorSpace {
    case 1, 3: color = VpxColor(matrix: 6, primaries: 6, transfer: 6)
    case 2: color = VpxColor(matrix: 1, primaries: 1, transfer: 1)
    case 4: color = VpxColor(matrix: 7, primaries: 7, transfer: 7)
    case 5: color = VpxColor(matrix: 9, primaries: 9, transfer: picture.bitDepth > 8 ? 14 : 1)
    default: break
    }
    color.fullRange = colorRange == 1
    color = color.overridden(by: trackColor)
    return VpxPixelOutput.make(from: picture, width: picture.width, height: picture.height, bitDepth: picture.bitDepth,
                               color: color, factory: output)
  }

  /// Splits a packet into its frames (Annex B); a packet without a superframe index is one frame.
  static func superframeFrames(_ data: UnsafePointer<UInt8>, count: Int) -> [(Int, Int)] {
    let last = data[count - 1]
    if last & 0xE0 == 0xC0 {
      let frames = Int(last & 7) + 1
      let sizeBytes = Int((last >> 3) & 3) + 1
      let indexSize = 2 + frames * sizeBytes
      if count >= indexSize && data[count - indexSize] == last {
        var result: [(Int, Int)] = []
        var p = count - indexSize + 1
        var offset = 0
        for _ in 0..<frames {
          var size = 0
          for j in 0..<sizeBytes { size |= Int(data[p + j]) << (8 * j) }
          p += sizeBytes
          guard offset + size <= count - indexSize else { break }
          if size > 0 { result.append((offset, size)) }
          offset += size
        }
        return result
      }
    }
    return [(0, count)]
  }

  // MARK: Frame (6.1)

  /// Decodes one frame; returns the picture to show, if any.
  private func decodeFrame(_ data: UnsafePointer<UInt8>, count: Int) throws -> VpxPicture<UInt16>? {
    var r = VpxBitReader(data, count: count)
    var h = Header()
    try parseUncompressedHeader(&r, &h)
    if h.showExisting {
      guard let picture = refSlots[h.showIndex], !needsKeyFrame else { return nil }
      return picture
    }
    r.byteAlign()
    let compressedStart = r.bytePosition
    guard h.headerSize > 0, compressedStart + h.headerSize <= count, !r.overrun else { throw Vp9Error.corrupt }

    // Probabilities: load_probs + load_probs2, clear_counts.
    probs.update(from: frameContexts[h.contextIdx], count: Vp9P.size)
    let adapt = !h.errorResilient && !h.frameParallel
    f.countsEnabled = adapt
    if adapt { counts.update(repeating: 0, count: Vp9C.size) }

    guard var bool = VpxBoolDecoder.vp9(data + compressedStart, count: h.headerSize) else { throw Vp9Error.corrupt }
    parseCompressedHeader(&bool)

    // Picture and references (drop the previous frame's first so its pictures can be recycled).
    f.references = [nil, nil, nil]
    f.current = nil
    let picture = pool.acquire(alignedWidth: f.sb64Cols * 64, alignedHeight: f.sb64Rows * 64,
                               chromaShiftX: subsamplingX, chromaShiftY: subsamplingY)
    picture.width = f.width
    picture.height = f.height
    picture.bitDepth = bitDepth
    f.current = picture
    try setupReferences(h)

    try decodeTiles(data + compressedStart + h.headerSize, count: count - compressedStart - h.headerSize, h)

    if h.filterLevel > 0 { Vp9LoopFilter.filterFrame(f, loopFilterLevels(h)) }

    // refresh_probs (6.1.2).
    if adapt {
      let saved = frameContexts[h.contextIdx]
      for range in Vp9P.loadRanges { (probs + range.lowerBound).update(from: saved + range.lowerBound, count: range.count) }
      let updateFactor = f.frameIsIntra ? 112 : (lastFrameType == 0 ? 128 : 112)
      Vp9Adaptation.adaptCoefficients(probs, counts, updateFactor: updateFactor)
      if !f.frameIsIntra {
        for range in Vp9P.load2Ranges { (probs + range.lowerBound).update(from: saved + range.lowerBound, count: range.count) }
        Vp9Adaptation.adaptNonCoefficients(probs, counts, interpSwitchable: f.interpFilter == Vp9.switchable,
                                           txModeSelect: f.txMode == Vp9.txModeSelect,
                                           allowHighPrecisionMv: f.allowHighPrecisionMv)
      }
    }
    if h.refreshFrameContext { frameContexts[h.contextIdx].update(from: probs, count: Vp9P.size) }

    // Segmentation map, references and motion vectors for the next frame (8.1, 8.10).
    if f.segmentationEnabled && f.segmentationUpdateMap { f.saveSegmentation() }
    picture.extendEdges(visibleWidth: f.width, visibleHeight: f.height)
    for i in 0..<8 where (h.refreshFlags >> i) & 1 == 1 { refSlots[i] = picture }
    f.saveMotionVectors()
    if f.frameIsIntra { needsKeyFrame = false }
    return h.showFrame ? picture : nil
  }

  // MARK: Uncompressed header (6.2)

  private func parseUncompressedHeader(_ r: inout VpxBitReader, _ h: inout Header) throws {
    guard r.f(2) == 2 else { throw Vp9Error.corrupt }
    let low = r.f(1), high = r.f(1)
    profile = (high << 1) + low
    if profile == 3 { _ = r.f(1) }
    h.showExisting = r.flag()
    if h.showExisting {
      h.showIndex = r.f(3)
      return
    }
    lastFrameType = frameType
    frameType = r.f(1)
    h.showFrame = r.flag()
    h.errorResilient = r.flag()
    let width: Int, height: Int
    if frameType == 0 {
      try frameSyncCode(&r)
      try colorConfig(&r)
      (width, height) = frameSize(&r)
      renderSize(&r)
      h.refreshFlags = 0xFF
      f.frameIsIntra = true
    } else {
      h.intraOnly = h.showFrame ? false : r.flag()
      f.frameIsIntra = h.intraOnly
      h.resetFrameContext = h.errorResilient ? 0 : r.f(2)
      if h.intraOnly {
        try frameSyncCode(&r)
        if profile > 0 {
          try colorConfig(&r)
        } else {
          colorSpace = 1
          subsamplingX = 1
          subsamplingY = 1
          bitDepth = 8
        }
        h.refreshFlags = r.f(8)
        (width, height) = frameSize(&r)
        renderSize(&r)
      } else {
        guard !needsKeyFrame else { throw Vp9Error.corrupt }
        h.refreshFlags = r.f(8)
        for i in 0..<3 {
          h.refIdx[i] = r.f(3)
          f.signBias[1 + i] = r.flag()
        }
        // frame_size_with_refs
        var foundRef = false
        var size = (0, 0)
        for i in 0..<3 where r.flag() {
          guard let ref = refSlots[h.refIdx[i]] else { throw Vp9Error.corrupt }
          size = (ref.width, ref.height)
          foundRef = true
          break
        }
        (width, height) = foundRef ? size : frameSize(&r)
        renderSize(&r)
        f.allowHighPrecisionMv = r.flag()
        f.interpFilter = r.flag() ? Vp9.switchable : Vp9.literalToType[r.f(2)]
      }
    }
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { throw Vp9Error.corrupt }
    computeImageSize(width: width, height: height, h)

    if !h.errorResilient {
      h.refreshFrameContext = r.flag()
      h.frameParallel = r.flag()
    } else {
      h.refreshFrameContext = false
      h.frameParallel = true
    }
    h.contextIdx = r.f(2)
    if f.frameIsIntra || h.errorResilient {
      setupPastIndependence()
      if frameType == 0 || h.errorResilient || h.resetFrameContext == 3 {
        for c in frameContexts { Vp9P.defaults.withUnsafeBufferPointer { c.update(from: $0.baseAddress!, count: Vp9P.size) } }
      } else if h.resetFrameContext == 2 {
        Vp9P.defaults.withUnsafeBufferPointer { frameContexts[h.contextIdx].update(from: $0.baseAddress!, count: Vp9P.size) }
      }
      h.contextIdx = 0
    }
    // Loop filter (6.2.8).
    h.filterLevel = r.f(6)
    h.sharpness = r.f(3)
    lfDeltaEnabled = r.flag()
    if lfDeltaEnabled && r.flag() {
      for i in 0..<4 where r.flag() { lfRefDeltas[i] = r.s(6) }
      for i in 0..<2 where r.flag() { lfModeDeltas[i] = r.s(6) }
    }
    // Quantization (6.2.9).
    h.baseQ = r.f(8)
    h.deltaQYDc = r.flag() ? r.s(4) : 0
    h.deltaQUvDc = r.flag() ? r.s(4) : 0
    h.deltaQUvAc = r.flag() ? r.s(4) : 0
    f.lossless = h.baseQ == 0 && h.deltaQYDc == 0 && h.deltaQUvDc == 0 && h.deltaQUvAc == 0
    parseSegmentation(&r)
    computeDequantizers(h)
    // Tile info (6.2.13).
    var minLog2 = 0
    while (64 << minLog2) < f.sb64Cols { minLog2 += 1 }
    var maxLog2 = 1
    while (f.sb64Cols >> maxLog2) >= 4 { maxLog2 += 1 }
    maxLog2 -= 1
    h.tileColsLog2 = minLog2
    while h.tileColsLog2 < maxLog2 {
      if r.flag() { h.tileColsLog2 += 1 } else { break }
    }
    h.tileRowsLog2 = r.f(1)
    if h.tileRowsLog2 == 1 { h.tileRowsLog2 += r.f(1) }
    h.headerSize = r.f(16)
    guard !r.overrun else { throw Vp9Error.corrupt }
  }

  private func frameSyncCode(_ r: inout VpxBitReader) throws {
    guard r.f(8) == 0x49, r.f(8) == 0x83, r.f(8) == 0x42 else { throw Vp9Error.corrupt }
  }

  private func colorConfig(_ r: inout VpxBitReader) throws {
    bitDepth = profile >= 2 ? (r.flag() ? 12 : 10) : 8
    colorSpace = r.f(3)
    if colorSpace != 7 {
      colorRange = r.f(1)
      if profile == 1 || profile == 3 {
        subsamplingX = r.f(1)
        subsamplingY = r.f(1)
        _ = r.f(1)
      } else {
        subsamplingX = 1
        subsamplingY = 1
      }
    } else {
      colorRange = 1
      if profile == 1 || profile == 3 {
        subsamplingX = 0
        subsamplingY = 0
        _ = r.f(1)
      } else {
        throw Vp9Error.unsupported  // sRGB requires profile 1 or 3
      }
    }
  }

  private func frameSize(_ r: inout VpxBitReader) -> (Int, Int) {
    let w = r.f(16) + 1
    let h = r.f(16) + 1
    return (w, h)
  }

  private func renderSize(_ r: inout VpxBitReader) {
    if r.flag() { _ = r.f(16); _ = r.f(16) }
  }

  /// compute_image_size (7.2.6).
  private func computeImageSize(width: Int, height: Int, _ h: Header) {
    let changed = !sizeInitialized || width != lastWidth || height != lastHeight
    f.width = width
    f.height = height
    f.miCols = (width + 7) >> 3
    f.miRows = (height + 7) >> 3
    f.sb64Cols = (f.miCols + 7) >> 3
    f.sb64Rows = (f.miRows + 7) >> 3
    f.subsamplingX = subsamplingX
    f.subsamplingY = subsamplingY
    f.bitDepth = bitDepth
    f.allocate()
    if changed { f.clearSegmentation(previousOnly: false) }
    f.usePrevFrameMvs = sizeInitialized && !changed && lastShowFrame && !h.errorResilient && !f.frameIsIntra
    sizeInitialized = true
    lastWidth = width
    lastHeight = height
    lastShowFrame = h.showFrame
    self.width = width
    self.height = height
  }

  /// setup_past_independence (7.2).
  private func setupPastIndependence() {
    for i in 0..<32 { f.featureData[i] = 0; f.featureEnabled[i] = false }
    segAbsOrDelta = false
    f.clearSegmentation(previousOnly: true)
    lfDeltaEnabled = true
    lfRefDeltas = [1, 0, -1, -1]
    lfModeDeltas = [0, 0]
    f.signBias = [false, false, false, false]
  }

  private func parseSegmentation(_ r: inout VpxBitReader) {
    f.segmentationEnabled = r.flag()
    f.segmentationUpdateMap = false
    f.segmentationTemporalUpdate = false
    guard f.segmentationEnabled else { return }
    f.segmentationUpdateMap = r.flag()
    if f.segmentationUpdateMap {
      for i in 0..<7 { f.segmentationTreeProbs[i] = r.flag() ? UInt8(r.f(8)) : 255 }
      f.segmentationTemporalUpdate = r.flag()
      for i in 0..<3 {
        f.segmentationPredProbs[i] = f.segmentationTemporalUpdate ? (r.flag() ? UInt8(r.f(8)) : 255) : 255
      }
    }
    if r.flag() {
      segAbsOrDelta = r.flag()
      for i in 0..<8 {
        for j in 0..<4 {
          var value = 0
          let enabled = r.flag()
          f.featureEnabled[i * 4 + j] = enabled
          if enabled {
            value = r.f(Vp9.segmentationFeatureBits[j])
            if Vp9.segmentationFeatureSigned[j] && r.flag() { value = -value }
          }
          f.featureData[i * 4 + j] = value
        }
      }
    }
  }

  private func computeDequantizers(_ h: Header) {
    let table = (bitDepth - 8) >> 1
    func dc(_ q: Int) -> Int32 { Vp9Tables.dcQLookup[table * 256 + min(max(q, 0), 255)] }
    func ac(_ q: Int) -> Int32 { Vp9Tables.acQLookup[table * 256 + min(max(q, 0), 255)] }
    for s in 0..<8 {
      var q = h.baseQ
      if f.segFeatureActive(s, Vp9.segLvlAltQ) {
        let data = f.featureData[s * 4 + Vp9.segLvlAltQ]
        q = min(max(segAbsOrDelta ? data : h.baseQ + data, 0), 255)
      }
      f.dequant[s * 4] = dc(q + h.deltaQYDc)
      f.dequant[s * 4 + 1] = ac(q)
      f.dequant[s * 4 + 2] = dc(q + h.deltaQUvDc)
      f.dequant[s * 4 + 3] = ac(q + h.deltaQUvAc)
    }
  }

  /// LvlLookup (8.8.1).
  private func loopFilterLevels(_ h: Header) -> Vp9LoopFilterLevels {
    var out = Vp9LoopFilterLevels()
    out.sharpness = h.sharpness
    let shift = h.filterLevel >> 5
    for s in 0..<8 {
      var lvlSeg = h.filterLevel
      if f.segFeatureActive(s, Vp9.segLvlAltL) {
        let data = f.featureData[s * 4 + Vp9.segLvlAltL]
        lvlSeg = min(max(segAbsOrDelta ? data : h.filterLevel + data, 0), 63)
      }
      if !lfDeltaEnabled {
        for i in 0..<8 { out.levels[s * 8 + i] = UInt8(lvlSeg) }
      } else {
        let intra = lvlSeg + (lfRefDeltas[0] << shift)
        out.levels[s * 8] = UInt8(min(max(intra, 0), 63))
        out.levels[s * 8 + 1] = UInt8(min(max(intra, 0), 63))
        for ref in 1..<4 {
          for mode in 0..<2 {
            let level = lvlSeg + (lfRefDeltas[ref] << shift) + (lfModeDeltas[mode] << shift)
            out.levels[s * 8 + ref * 2 + mode] = UInt8(min(max(level, 0), 63))
          }
        }
      }
    }
    return out
  }

  // MARK: Compressed header (6.3)

  private func parseCompressedHeader(_ b: inout VpxBoolDecoder) {
    // Transform mode.
    if f.lossless {
      f.txMode = 0
    } else {
      f.txMode = b.literal(2)
      if f.txMode == 3 { f.txMode += b.literal(1) }
    }
    if f.txMode == Vp9.txModeSelect {
      for i in 0..<2 { diffUpdate(&b, Vp9P.tx8 + i) }
      for i in 0..<2 { for j in 0..<2 { diffUpdate(&b, Vp9P.tx16 + i * 2 + j) } }
      for i in 0..<2 { for j in 0..<3 { diffUpdate(&b, Vp9P.tx32 + i * 3 + j) } }
    }
    // Coefficient probabilities.
    let maxTx = Vp9.txModeToBiggestTxSize[f.txMode]
    for txSz in 0...maxTx where b.literal(1) == 1 {
      for i in 0..<2 {
        for j in 0..<2 {
          for k in 0..<6 {
            for l in 0..<(k == 0 ? 3 : 6) {
              for m in 0..<3 {
                diffUpdate(&b, Vp9P.coef + ((((txSz * 2 + i) * 2 + j) * 6 + k) * 6 + l) * 3 + m)
              }
            }
          }
        }
      }
    }
    for i in 0..<3 { diffUpdate(&b, Vp9P.skip + i) }
    guard !f.frameIsIntra else {
      f.referenceMode = Vp9.singleReference
      return
    }
    for i in 0..<21 { diffUpdate(&b, Vp9P.interMode + i) }
    if f.interpFilter == Vp9.switchable {
      for i in 0..<8 { diffUpdate(&b, Vp9P.interpFilter + i) }
    }
    for i in 0..<4 { diffUpdate(&b, Vp9P.isInter + i) }
    // Reference mode (6.3.12).
    var compoundAllowed = false
    for i in 1..<3 where f.signBias[i + 1] != f.signBias[1] { compoundAllowed = true }
    f.referenceMode = Vp9.singleReference
    if compoundAllowed {
      if b.literal(1) == 1 {
        f.referenceMode = b.literal(1) == 1 ? Vp9.referenceModeSelect : Vp9.compoundReference
      }
      // setup_compound_reference_mode
      if f.signBias[1] == f.signBias[2] {
        f.compFixedRef = Vp9.altrefFrame; f.compVarRef = (Vp9.lastFrame, Vp9.goldenFrame)
      } else if f.signBias[1] == f.signBias[3] {
        f.compFixedRef = Vp9.goldenFrame; f.compVarRef = (Vp9.lastFrame, Vp9.altrefFrame)
      } else {
        f.compFixedRef = Vp9.lastFrame; f.compVarRef = (Vp9.goldenFrame, Vp9.altrefFrame)
      }
    }
    if f.referenceMode == Vp9.referenceModeSelect {
      for i in 0..<5 { diffUpdate(&b, Vp9P.compMode + i) }
    }
    if f.referenceMode != Vp9.compoundReference {
      for i in 0..<5 {
        diffUpdate(&b, Vp9P.singleRef + i * 2)
        diffUpdate(&b, Vp9P.singleRef + i * 2 + 1)
      }
    }
    if f.referenceMode != Vp9.singleReference {
      for i in 0..<5 { diffUpdate(&b, Vp9P.compRef + i) }
    }
    for i in 0..<36 { diffUpdate(&b, Vp9P.yMode + i) }
    for i in 0..<48 { diffUpdate(&b, Vp9P.partition + i) }
    // Motion vector probabilities (6.3.16).
    for j in 0..<3 { mvUpdate(&b, Vp9P.mvJoint + j) }
    for i in 0..<2 {
      mvUpdate(&b, Vp9P.mvSign + i)
      for j in 0..<10 { mvUpdate(&b, Vp9P.mvClass + i * 10 + j) }
      mvUpdate(&b, Vp9P.mvClass0Bit + i)
      for j in 0..<10 { mvUpdate(&b, Vp9P.mvBits + i * 10 + j) }
    }
    for i in 0..<2 {
      for j in 0..<2 { for k in 0..<3 { mvUpdate(&b, Vp9P.mvClass0Fr + (i * 2 + j) * 3 + k) } }
      for k in 0..<3 { mvUpdate(&b, Vp9P.mvFr + i * 3 + k) }
    }
    if f.allowHighPrecisionMv {
      for i in 0..<2 {
        mvUpdate(&b, Vp9P.mvClass0Hp + i)
        mvUpdate(&b, Vp9P.mvHp + i)
      }
    }
  }

  /// diff_update_prob (6.3.3-6.3.6).
  private func diffUpdate(_ b: inout VpxBoolDecoder, _ index: Int) {
    guard b.read(252) else { return }
    // decode_term_subexp
    var delta: Int
    if b.literal(1) == 0 {
      delta = b.literal(4)
    } else if b.literal(1) == 0 {
      delta = b.literal(4) + 16
    } else if b.literal(1) == 0 {
      delta = b.literal(5) + 32
    } else {
      let v = b.literal(7)
      delta = v < 65 ? v + 64 : (v << 1) - 1 + b.literal(1)
    }
    // inv_remap_prob
    guard delta < 255 else { return }
    let v = Int(Vp9Tables.invMapTable[delta])
    var m = Int(probs[index]) - 1
    if (m << 1) <= 255 {
      m = 1 + invRecenterNonneg(v, m)
    } else {
      m = 255 - invRecenterNonneg(v, 255 - 1 - m)
    }
    probs[index] = UInt8(truncatingIfNeeded: min(max(m, 1), 255))
  }

  private func invRecenterNonneg(_ v: Int, _ m: Int) -> Int {
    if v > 2 * m { return v }
    if v & 1 == 1 { return m - ((v + 1) >> 1) }
    return m + (v >> 1)
  }

  private func mvUpdate(_ b: inout VpxBoolDecoder, _ index: Int) {
    if b.read(252) { probs[index] = UInt8((b.literal(7) << 1) | 1) }
  }

  // MARK: References

  private func setupReferences(_ h: Header) throws {
    f.references = [nil, nil, nil]
    guard !f.frameIsIntra else { return }
    for i in 0..<3 {
      guard let ref = refSlots[h.refIdx[i]] else { continue }
      // Conformance: same format, and at most 2x smaller or 16x larger.
      guard ref.chromaShiftX == subsamplingX, ref.chromaShiftY == subsamplingY, ref.bitDepth == bitDepth,
            2 * f.width >= ref.width, 2 * f.height >= ref.height,
            f.width <= 16 * ref.width, f.height <= 16 * ref.height else { continue }
      f.references[i] = Vp9Reference(picture: ref, width: ref.width, height: ref.height,
                                     xScale: (ref.width << 14) / f.width, yScale: (ref.height << 14) / f.height)
    }
  }

  // MARK: Tiles (6.4)

  private func decodeTiles(_ data: UnsafePointer<UInt8>, count: Int, _ h: Header) throws {
    let tileCols = 1 << h.tileColsLog2
    let tileRows = 1 << h.tileRowsLog2
    f.clearAboveContext()
    while workers.count < tileCols { workers.append(Vp9TileWorker(frame: f)) }
    for w in workers.prefix(tileCols) {
      w.p = probs
      w.countsOn = f.countsEnabled
      if f.countsEnabled { w.counts.update(repeating: 0, count: Vp9C.size) }
    }
    func offset(_ n: Int, _ mis: Int, _ log2: Int) -> Int {
      let sbs = (mis + 7) >> 3
      return min(((n * sbs) >> log2) << 3, mis)
    }
    var p = 0
    var remaining = count
    var corrupt = false
    for row in 0..<tileRows {
      // Tile sizes of this row, then its columns in parallel.
      var ranges: [(Int, Int)] = []
      for col in 0..<tileCols {
        let lastTile = row == tileRows - 1 && col == tileCols - 1
        var size = remaining
        if !lastTile {
          guard remaining >= 4 else { throw Vp9Error.corrupt }
          size = Int(data[p]) << 24 | Int(data[p + 1]) << 16 | Int(data[p + 2]) << 8 | Int(data[p + 3])
          p += 4
          remaining -= 4
          guard size <= remaining else { throw Vp9Error.corrupt }
        }
        ranges.append((p, size))
        p += size
        remaining -= size
      }
      let rowStart = offset(row, f.miRows, h.tileRowsLog2)
      let rowEnd = offset(row + 1, f.miRows, h.tileRowsLog2)
      for col in 0..<tileCols {
        let w = workers[col]
        w.miRowStart = rowStart
        w.miRowEnd = rowEnd
        w.miColStart = offset(col, f.miCols, h.tileColsLog2)
        w.miColEnd = offset(col + 1, f.miCols, h.tileColsLog2)
        w.corrupt = false
        if let reader = VpxBoolDecoder.vp9(data + ranges[col].0, count: ranges[col].1) {
          w.bool = reader
        } else {
          w.bool = .empty
          if w.miRowEnd > w.miRowStart && w.miColEnd > w.miColStart { w.corrupt = true }
        }
      }
      let active = workers.prefix(tileCols).map { $0 }
      VpxParallel.forEach(tileCols) { col in
        let w = active[col]
        if !w.corrupt { w.decodeTile() }
      }
      if active.contains(where: { $0.corrupt }) { corrupt = true }
    }
    if f.countsEnabled {
      for w in workers.prefix(tileCols) {
        for i in 0..<Vp9C.size { counts[i] &+= w.counts[i] }
      }
    }
    if corrupt { throw Vp9Error.corrupt }
  }
}
