// OWNER: NAT-06
//
// Dovo's own VP8 decoder (RFC 6386), for WebM/Matroska "V_VP8" tracks.
//
// A frame's header and probability updates are read first; then three stages run as one pipeline
// over macroblock rows (Vp8Reconstruction.swift): the macroblock modes and motion vectors of the
// first partition (Vp8Modes.swift), tokens and reconstruction as a wavefront (row r uses token
// partition r mod P), and the loop filter (Vp8LoopFilter.swift) one row behind; then the border
// extension that motion compensation relies on. Intra prediction reads unfiltered pixels, exactly
// as the reference decoder: a row is filtered only after the row below has been reconstructed. Pictures are recycled through a pool; references are
// shared pictures, so golden/altref copies cost nothing. VP8 has no frame reordering, so each shown
// frame is output at once.

import CoreVideo
import Foundation

enum Vp8Mode {
  static let dc: Int8 = 0
  static let v: Int8 = 1
  static let h: Int8 = 2
  static let tm: Int8 = 3
  static let bPred: Int8 = 4
  static let nearestMv: Int8 = 5
  static let nearMv: Int8 = 6
  static let zeroMv: Int8 = 7
  static let newMv: Int8 = 8
  static let splitMv: Int8 = 9
}

enum Vp8BMode {
  static let dc: Int8 = 0
  static let tm: Int8 = 1
  static let ve: Int8 = 2
  static let he: Int8 = 3
  static let ld: Int8 = 4
  static let rd: Int8 = 5
  static let vr: Int8 = 6
  static let vl: Int8 = 7
  static let hd: Int8 = 8
  static let hu: Int8 = 9
  static let left4x4: Int8 = 10
  static let above4x4: Int8 = 11
  static let zero4x4: Int8 = 12
  static let new4x4: Int8 = 13
}

/// A motion vector in quarter-pel units times two (eighth-pel, as the reference decoder keeps it).
struct Vp8Mv: Equatable {
  var x: Int16 = 0
  var y: Int16 = 0
  @inline(__always) var isZero: Bool { x == 0 && y == 0 }
}

/// Per-macroblock state kept across the passes (and the segment id across frames).
struct Vp8MacroblockInfo {
  var yMode: Int8 = 0
  var uvMode: Int8 = 0
  /// 0 intra, 1 last, 2 golden, 3 altref.
  var refFrame: UInt8 = 0
  var segmentId: UInt8 = 0
  var skip = false
  var mv = Vp8Mv()
}

struct Vp8Dequant {
  var y1: (Int32, Int32) = (0, 0)
  var y2: (Int32, Int32) = (0, 0)
  var uv: (Int32, Int32) = (0, 0)
}

enum Vp8Error: Error {
  case corrupt
  case unsupported
}

final class Vp8Decoder: NativeVideoDecoder {
  // MARK: Stream state

  private(set) var width: Int
  private(set) var height: Int
  private let defaultDurationNs: Int64?
  private let trackColor: MediaColour

  var mbCols = 0
  var mbRows = 0
  private var haveKeyFrame = false

  // Frame header.
  var keyFrame = false
  /// Macroblocks of the current frame whose header was lost and taken from the last picture.
  var damagedMacroblocks = 0
  var version = 0
  private var showFrame = true

  // Segmentation (9.3).
  var segmentationEnabled = false
  var updateSegmentMap = false
  private var segmentAbsolute = false
  private var segmentQuant = [Int](repeating: 0, count: 4)
  private var segmentFilterLevel = [Int](repeating: 0, count: 4)
  var segmentTreeProbs: [UInt8] = [255, 255, 255]

  // Loop filter (9.4).
  var filterSimple = false
  var filterLevel = 0
  var filterSharpness = 0
  var filterDeltaEnabled = false
  var filterRefDeltas = [Int](repeating: 0, count: 4)
  var filterModeDeltas = [Int](repeating: 0, count: 4)

  // Quantizers (9.6).
  private var qIndex = 0
  private var qDeltas = [Int](repeating: 0, count: 5)  // y1 dc, y2 dc, y2 ac, uv dc, uv ac
  var dequant = [Vp8Dequant](repeating: Vp8Dequant(), count: 4)

  // References (9.7, 9.8).
  private var refreshGolden = false
  private var refreshAltref = false
  private var copyToGolden = 0
  private var copyToAltref = 0
  var signBias: [Bool] = [false, false, false, false]
  private var refreshEntropy = true
  private var refreshLast = true

  // Probabilities: coefficients [1056], mv [38], y modes [4], uv modes [3].
  static let entropySize = 1056 + 38 + 4 + 3
  let entropy: UnsafeMutablePointer<UInt8>
  private let savedEntropy: UnsafeMutablePointer<UInt8>
  var coefProbs: UnsafeMutablePointer<UInt8> { entropy }
  var mvProbs: UnsafeMutablePointer<UInt8> { entropy + 1056 }
  var yModeProbs: UnsafeMutablePointer<UInt8> { entropy + 1094 }
  var uvModeProbs: UnsafeMutablePointer<UInt8> { entropy + 1098 }
  var skipEnabled = false
  var skipProb: UInt8 = 0
  var probIntra: UInt8 = 0
  var probLast: UInt8 = 0
  var probGolden: UInt8 = 0

  // Macroblock storage with a one-macroblock border on the left and top.
  var mbInfo: UnsafeMutablePointer<Vp8MacroblockInfo>?
  /// Per macroblock: any coefficient data (the loop filter skips inner edges of macroblocks without).
  var mbCoded: UnsafeMutablePointer<UInt8>?
  var bModes: UnsafeMutablePointer<Int8>?
  var subMvs: UnsafeMutablePointer<Vp8Mv>?
  var mbStride = 0
  var aboveTokens: UnsafeMutablePointer<UInt8>?
  var rowLeftTokens: UnsafeMutablePointer<UInt8>?
  var rowCoefficients: UnsafeMutablePointer<Int16>?
  var partitions: UnsafeMutablePointer<VpxBoolDecoder>
  var partitionCount = 1
  /// The first partition's reader while the macroblock pipeline runs.
  private let modeReader: UnsafeMutablePointer<VpxBoolDecoder>
  let progress = VpxProgress()

  // Loop filter tables of the frame: levels by segment, reference and mode class; parameters by level.
  let filterLevels: UnsafeMutablePointer<Int32>
  let filterParams: UnsafeMutablePointer<Vp8EdgeParams>

  // Pictures.
  private let pool = VpxPicturePool<UInt8>(border: 48)
  var current: VpxPicture<UInt8>?
  var references: [VpxPicture<UInt8>?] = [nil, nil, nil, nil]  // index by refFrame (0 unused)
  private let output = VpxPixelBufferFactory()

  init?(track: MkvTrack) {
    width = track.width
    height = track.height
    defaultDurationNs = track.defaultDurationNs
    trackColor = track.colour
    entropy = .allocate(capacity: Self.entropySize)
    entropy.initialize(repeating: 0, count: Self.entropySize)
    savedEntropy = .allocate(capacity: Self.entropySize)
    savedEntropy.initialize(repeating: 0, count: Self.entropySize)
    partitions = .allocate(capacity: 8)
    partitions.initialize(repeating: .empty, count: 8)
    modeReader = .allocate(capacity: 1)
    modeReader.initialize(to: .empty)
    filterLevels = .allocate(capacity: 80)
    filterLevels.initialize(repeating: 0, count: 80)
    filterParams = .allocate(capacity: 64)
    filterParams.initialize(repeating: Vp8EdgeParams(), count: 64)
  }

  deinit {
    entropy.deallocate()
    savedEntropy.deallocate()
    partitions.deinitialize(count: 8)
    partitions.deallocate()
    modeReader.deinitialize(count: 1)
    modeReader.deallocate()
    filterLevels.deallocate()
    filterParams.deallocate()
    freeMacroblockStorage()
  }

  // MARK: NativeVideoDecoder

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    let shown: Bool
    do {
      shown = try packet.withUnsafeBytes { raw -> Bool in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw Vp8Error.corrupt }
        return try decodeFrame(base, count: raw.count)
      }
    } catch {
      return []
    }
    guard shown, let picture = current,
          let pixels = VpxPixelOutput.make(from: picture, width: width, height: height, bitDepth: 8, rgb: false,
                                          color: VpxColor(matrix: 6, primaries: 6, transfer: 6).overridden(by: trackColor),
                                          factory: output)
    else { return [] }
    return [NativePicture(pixels: pixels, ptsNs: ptsNs, durationNs: defaultDurationNs)]
  }

  func flush() -> [NativePicture] { [] }

  func reset() {
    haveKeyFrame = false
    references = [nil, nil, nil, nil]
    current = nil
  }

  // MARK: Frame

  /// Decodes one frame; returns whether it is to be shown.
  private func decodeFrame(_ data: UnsafePointer<UInt8>, count: Int) throws -> Bool {
    guard count >= 3 else { throw Vp8Error.corrupt }
    let tag = Int(data[0]) | Int(data[1]) << 8 | Int(data[2]) << 16
    keyFrame = tag & 1 == 0
    version = (tag >> 1) & 7
    showFrame = (tag >> 4) & 1 == 1
    let firstPartSize = (tag >> 5) & 0x7FFFF
    var offset = 3
    if keyFrame {
      guard count >= 10, data[3] == 0x9D, data[4] == 0x01, data[5] == 0x2A else { throw Vp8Error.corrupt }
      let w = (Int(data[6]) | Int(data[7]) << 8) & 0x3FFF
      let h = (Int(data[8]) | Int(data[9]) << 8) & 0x3FFF
      // Beyond 8K a picture is damage here: decoding one would take seconds and gigabytes.
      guard w > 0, h > 0, w <= 8192, h <= 8192 else { throw Vp8Error.corrupt }
      // Every key frame macroblock codes its luma mode with fixed probabilities, at least 0.8
      // bits: a first partition under half a bit per macroblock can't hold the frame, and a
      // damaged size field would have every following frame concealed at that size.
      guard firstPartSize * 16 >= ((w + 15) >> 4) * ((h + 15) >> 4) else { throw Vp8Error.corrupt }
      offset = 10
      if w != width || h != height || mbInfo == nil {
        width = w
        height = h
      }
      setupFrameSize()
    } else {
      guard haveKeyFrame, mbInfo != nil else { throw Vp8Error.corrupt }
      // An inter macroblock costs a few hundredths of a bit at the very least; a first partition
      // smaller than that for the whole frame is damage (dropped: the last picture stays).
      guard firstPartSize * 800 >= mbCols * mbRows else { throw Vp8Error.corrupt }
    }
    guard version <= 3, count - offset > firstPartSize else { throw Vp8Error.corrupt }

    var bool = VpxBoolDecoder(data + offset, count: firstPartSize)
    if keyFrame {
      _ = bool.bit()  // colour space
      _ = bool.bit()  // clamping type: reconstruction always clamps
    }
    parseSegmentation(&bool)
    parseLoopFilter(&bool)
    try setupPartitions(&bool, data + offset + firstPartSize, count: count - offset - firstPartSize)
    parseQuantizers(&bool)
    parseReferenceUpdates(&bool)
    if keyFrame {
      Vp8Tables.defaultCoefProbs.withUnsafeBufferPointer { coefProbs.update(from: $0.baseAddress!, count: 1056) }
      Vp8Tables.defaultMvProbs.withUnsafeBufferPointer { mvProbs.update(from: $0.baseAddress!, count: 38) }
      Vp8Tables.defaultYModeProbs.withUnsafeBufferPointer { yModeProbs.update(from: $0.baseAddress!, count: 4) }
      Vp8Tables.defaultUvModeProbs.withUnsafeBufferPointer { uvModeProbs.update(from: $0.baseAddress!, count: 3) }
    }
    if !refreshEntropy { savedEntropy.update(from: entropy, count: Self.entropySize) }
    parseEntropyUpdates(&bool)
    computeDequantizers()

    // Picture to decode into.
    let picture = pool.acquire(alignedWidth: mbCols * 16, alignedHeight: mbRows * 16, chromaShiftX: 1, chromaShiftY: 1)
    picture.width = width
    picture.height = height
    current = picture
    prepareIntraBorders(picture)

    modeReader.pointee = bool
    damagedMacroblocks = 0
    decodeMacroblocks(picture, modes: modeReader)
    picture.extendEdges(visibleWidth: mbCols * 16, visibleHeight: mbRows * 16)

    if !refreshEntropy { entropy.update(from: savedEntropy, count: Self.entropySize) }
    updateReferences(picture)
    haveKeyFrame = true
    return showFrame
  }

  private func setupFrameSize() {
    let cols = (width + 15) >> 4
    let rows = (height + 15) >> 4
    if cols == mbCols && rows == mbRows && mbInfo != nil { return }
    freeMacroblockStorage()
    mbCols = cols
    mbRows = rows
    mbStride = cols + 1
    let count = (cols + 1) * (rows + 1)
    mbInfo = .allocate(capacity: count)
    mbInfo!.initialize(repeating: Vp8MacroblockInfo(), count: count)
    mbCoded = .allocate(capacity: count)
    mbCoded!.initialize(repeating: 0, count: count)
    bModes = .allocate(capacity: count * 16)
    bModes!.initialize(repeating: 0, count: count * 16)
    subMvs = .allocate(capacity: count * 16)
    subMvs!.initialize(repeating: Vp8Mv(), count: count * 16)
    aboveTokens = .allocate(capacity: cols * 9)
    aboveTokens!.initialize(repeating: 0, count: cols * 9)
    rowLeftTokens = .allocate(capacity: rows * 9)
    rowLeftTokens!.initialize(repeating: 0, count: rows * 9)
    rowCoefficients = .allocate(capacity: rows * 400)
    rowCoefficients!.initialize(repeating: 0, count: rows * 400)
    references = [nil, nil, nil, nil]
    pool.removeAll()
    output.reset()
  }

  private func freeMacroblockStorage() {
    mbInfo?.deallocate(); mbInfo = nil
    mbCoded?.deallocate(); mbCoded = nil
    bModes?.deallocate(); bModes = nil
    subMvs?.deallocate(); subMvs = nil
    aboveTokens?.deallocate(); aboveTokens = nil
    rowLeftTokens?.deallocate(); rowLeftTokens = nil
    rowCoefficients?.deallocate(); rowCoefficients = nil
  }

  /// Index of macroblock (row, col) in the bordered storage (row and col may be -1).
  @inline(__always)
  func mbIndex(_ row: Int, _ col: Int) -> Int { (row + 1) * mbStride + col + 1 }

  // MARK: Header parts

  private func parseSegmentation(_ bool: inout VpxBoolDecoder) {
    if keyFrame {
      segmentationEnabled = false
      segmentAbsolute = false
      for i in 0..<4 { segmentQuant[i] = 0; segmentFilterLevel[i] = 0 }
      segmentTreeProbs = [255, 255, 255]
    }
    segmentationEnabled = bool.bit() == 1
    if segmentationEnabled {
      updateSegmentMap = bool.bit() == 1
      let updateData = bool.bit() == 1
      if updateData {
        segmentAbsolute = bool.bit() == 1
        for i in 0..<4 { segmentQuant[i] = optionalSigned(&bool, 7) }
        for i in 0..<4 { segmentFilterLevel[i] = optionalSigned(&bool, 6) }
      }
      if updateSegmentMap {
        for i in 0..<3 { segmentTreeProbs[i] = bool.bit() == 1 ? UInt8(bool.literal(8)) : 255 }
      }
    } else {
      updateSegmentMap = false
    }
  }

  private func parseLoopFilter(_ bool: inout VpxBoolDecoder) {
    if keyFrame {
      for i in 0..<4 { filterRefDeltas[i] = 0; filterModeDeltas[i] = 0 }
    }
    filterSimple = bool.bit() == 1
    filterLevel = bool.literal(6)
    filterSharpness = bool.literal(3)
    filterDeltaEnabled = bool.bit() == 1
    if filterDeltaEnabled && bool.bit() == 1 {
      for i in 0..<4 where bool.bit() == 1 { filterRefDeltas[i] = signedMagnitude(&bool, 6) }
      for i in 0..<4 where bool.bit() == 1 { filterModeDeltas[i] = signedMagnitude(&bool, 6) }
    }
  }

  private func setupPartitions(_ bool: inout VpxBoolDecoder, _ data: UnsafePointer<UInt8>, count: Int) throws {
    partitionCount = 1 << bool.literal(2)
    let sizesLength = 3 * (partitionCount - 1)
    guard count >= sizesLength else { throw Vp8Error.corrupt }
    var p = data + sizesLength
    var remaining = count - sizesLength
    for i in 0..<partitionCount {
      var size = remaining
      if i < partitionCount - 1 {
        let s = data + 3 * i
        size = Int(s[0]) | Int(s[1]) << 8 | Int(s[2]) << 16
      }
      // A truncated partition is read as far as it goes (the rest decodes as zeros).
      size = min(size, remaining)
      partitions[i] = VpxBoolDecoder(p, count: size)
      p += size
      remaining -= size
    }
  }

  private func parseQuantizers(_ bool: inout VpxBoolDecoder) {
    qIndex = bool.literal(7)
    for i in 0..<5 { qDeltas[i] = optionalSigned(&bool, 4) }
  }

  private func parseReferenceUpdates(_ bool: inout VpxBoolDecoder) {
    if keyFrame {
      refreshGolden = true
      refreshAltref = true
      copyToGolden = 0
      copyToAltref = 0
      signBias = [false, false, false, false]
      refreshEntropy = bool.bit() == 1
      refreshLast = true
    } else {
      refreshGolden = bool.bit() == 1
      refreshAltref = bool.bit() == 1
      copyToGolden = refreshGolden ? 0 : bool.literal(2)
      copyToAltref = refreshAltref ? 0 : bool.literal(2)
      signBias[2] = bool.bit() == 1
      signBias[3] = bool.bit() == 1
      refreshEntropy = bool.bit() == 1
      refreshLast = bool.bit() == 1
    }
  }

  private func parseEntropyUpdates(_ bool: inout VpxBoolDecoder) {
    Vp8Tables.coefUpdateProbs.withUnsafeBufferPointer { update in
      for i in 0..<1056 where bool.read(update[i]) {
        coefProbs[i] = UInt8(bool.literal(8))
      }
    }
    skipEnabled = bool.bit() == 1
    skipProb = skipEnabled ? UInt8(bool.literal(8)) : 0
    if !keyFrame {
      probIntra = UInt8(bool.literal(8))
      probLast = UInt8(bool.literal(8))
      probGolden = UInt8(bool.literal(8))
      if bool.bit() == 1 { for i in 0..<4 { yModeProbs[i] = UInt8(bool.literal(8)) } }
      if bool.bit() == 1 { for i in 0..<3 { uvModeProbs[i] = UInt8(bool.literal(8)) } }
      Vp8Tables.mvUpdateProbs.withUnsafeBufferPointer { update in
        for i in 0..<38 where bool.read(update[i]) {
          let x = bool.literal(7)
          mvProbs[i] = x != 0 ? UInt8(x << 1) : 1
        }
      }
    }
  }

  /// A flag, then (if set) a magnitude and a sign; 0 when the flag is clear.
  private func optionalSigned(_ bool: inout VpxBoolDecoder, _ bits: Int) -> Int {
    bool.bit() == 1 ? signedMagnitude(&bool, bits) : 0
  }

  private func signedMagnitude(_ bool: inout VpxBoolDecoder, _ bits: Int) -> Int {
    let v = bool.literal(bits)
    return bool.bit() == 1 ? -v : v
  }

  private func computeDequantizers() {
    func dc(_ q: Int) -> Int32 { Vp8Tables.dcQuant[min(max(q, 0), 127)] }
    func ac(_ q: Int) -> Int32 { Vp8Tables.acQuant[min(max(q, 0), 127)] }
    for s in 0..<4 {
      var q = qIndex
      if segmentationEnabled {
        q = segmentAbsolute ? segmentQuant[s] : qIndex + segmentQuant[s]
        q = min(max(q, 0), 127)
      }
      var d = Vp8Dequant()
      d.y1 = (dc(q + qDeltas[0]), ac(q))
      d.y2 = (dc(q + qDeltas[1]) * 2, max(ac(q + qDeltas[2]) * 155 / 100, 8))
      d.uv = (min(dc(q + qDeltas[3]), 132), ac(q + qDeltas[4]))
      dequant[s] = d
    }
  }

  /// Loop filter level of segment `s` before the mode and reference deltas.
  func segmentFilterBase(_ s: Int) -> Int {
    var level = filterLevel
    if segmentationEnabled {
      level = segmentAbsolute ? segmentFilterLevel[s] : filterLevel + segmentFilterLevel[s]
    }
    return min(max(level, 0), 63)
  }

  // MARK: References

  private func updateReferences(_ picture: VpxPicture<UInt8>) {
    if copyToAltref == 1 { references[3] = references[1] } else if copyToAltref == 2 { references[3] = references[2] }
    if copyToGolden == 1 { references[2] = references[1] } else if copyToGolden == 2 { references[2] = references[3] }
    if refreshGolden { references[2] = picture }
    if refreshAltref { references[3] = picture }
    if refreshLast { references[1] = picture }
  }

  /// Out-of-picture pixels intra prediction sees (RFC 6386, 12.2-12.3): 127 above (including the
  /// above-left corner and above-right), 129 to the left.
  private func prepareIntraBorders(_ picture: VpxPicture<UInt8>) {
    for plane in [picture.y, picture.u, picture.v] {
      (plane.row(-1) - 1).update(repeating: 127, count: plane.width + plane.border)
      for y in 0..<plane.height { plane.row(y)[-1] = 129 }
    }
  }
}
