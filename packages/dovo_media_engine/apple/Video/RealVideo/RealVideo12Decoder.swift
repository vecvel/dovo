// OWNER: NAT-06
//
// Dovo's own RealVideo 1.0 and 2.0 decoder (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia). Both are
// H.263 underneath, so the macroblock layer, the baseline code tables, the inverse transform and
// the half-sample motion compensation are the ones of the MPEG-4 Part 2 / H.263 decoder; what is
// RealVideo's own lives here:
//
// - Frames: a slice table (the layout the RealMedia reader writes); each slice starts with a
//   picture header and the macroblock it starts at. A slice may read on into the next one, which
//   is then skipped.
// - RealVideo 1.0: I and P pictures; intra DC coded as a difference from the previous block's in
//   the later stream versions; 12-bit escape levels; long motion vectors when the stream says so.
// - RealVideo 2.0: I, P and B pictures with a picture clock, picture sizes picked from the stream's
//   list (reference picture resampling headers), advanced intra coding with DC / AC prediction and
//   its own coefficient table in I pictures, modified quantisation with its chroma quantiser, the
//   in-loop deblocking filter, and B pictures with direct, forward, backward and bidirectional
//   macroblocks whose direct vectors scale the next reference's by the picture distances.
// - Damage: a slice that can't be read is concealed from the reference picture.
//
// Pictures leave in presentation order: with B pictures a reference waits for the next one. Times
// follow the picture clock (RealVideo 2.0) anchored to the packets' times.

import CoreVideo
import Foundation

final class RealVideo12Decoder: NativeVideoDecoder {
  private(set) var width = 0
  private(set) var height = 0

  private let isVersion2: Bool
  /// The stream's sub-version word (major in the top nibble, minor in the next byte).
  private let subVersion: UInt32
  private var minorVersion: Int { Int(subVersion >> 20) & 0xFF }
  private let longVectors: Bool
  /// RealVideo 1.0 streams after the first version code intra DC as differences.
  private let dcDifferences: Bool
  private let hasBPictures: Bool
  /// Extra picture sizes (reference picture resampling): index 1… of the size field.
  private let sizeCount: Int
  private let sizes: [(Int, Int)]
  private let baseSize: (Int, Int)
  private let defaultDurationNs: Int64?

  // Geometry.
  private var mbW = 0, mbH = 0, mbCount = 0
  private var pool: BiPlanarPicturePool?
  private let buffer = M4vPacketBuffer()

  // Pictures: [work] is being decoded; [next] is the newest reference, [past] the one before it.
  private var work: M4vFrame?
  private var next: M4vFrame?
  private var past: M4vFrame?
  private var refCount = 0
  private var pendingNs: Int64?
  private var output: [NativePicture] = []

  // The picture being decoded.
  private enum PictureType { case i, p, b }
  private var type = PictureType.i
  private var started = false
  private var decodedMbs = 0
  private var qscale = 1
  private var noRounding = false
  private var advancedIntra = false
  private var loopFilter = false
  private var mbX = 0, mbY = 0
  private var firstSliceLine = true
  private var resyncX = 0
  private var lastDc = [0, 0, 0]
  private var dcCoded = [false, false, false]

  // The picture clock (RealVideo 2.0) and B-picture distances.
  private var time = 0
  private var lastReferenceTime = 0
  private var referenceDistance = 0
  private var bDistance = 0
  private var anchor: (time: Int, ns: Int64)?

  // Per-macroblock state of the picture being decoded.
  private var mbQuant: [UInt8] = []
  private var mbSkipped: [Bool] = []
  /// Vectors per 8×8 block on a grid with a zero border column on each side and a zero row on top:
  /// forward (P and B pictures) and backward (B pictures).
  private var forward: [SIMD2<Int32>] = []
  private var backward: [SIMD2<Int32>] = []
  private var gridStride = 0
  /// The newest reference's vectors and which of its macroblocks had four (B direct mode).
  private var nextVectors: [SIMD2<Int32>] = []
  private var nextFour: [Bool] = []
  private var currentFour: [Bool] = []

  /// Advanced intra prediction: DC and the first row / column of each block's quantised levels.
  private var intraPredictor: H263IntraPredictor?

  private let block = UnsafeMutablePointer<Int16>.allocate(capacity: 64)

  private static let intraVlc: M4vVlc = codeTable(RealVideo12Tables.intraCodes, RealVideo12Tables.intraLengths,
                                                  symbols: Array(0..<103))
  private static let bTypeVlc: M4vVlc = codeTable(RealVideo12Tables.bTypeCodes, RealVideo12Tables.bTypeLengths,
                                                  symbols: Array(0..<15))
  private static let bChromaVlc: M4vVlc = codeTable(RealVideo12Tables.bChromaCodes, RealVideo12Tables.bChromaLengths,
                                                    symbols: Array(0..<4))
  private static let dcLumaVlc = canonicalTable(RealVideo12Tables.dcLumaLengths, RealVideo12Tables.dcLumaSymbols)
  private static let dcChromaVlc = canonicalTable(RealVideo12Tables.dcChromaLengths, RealVideo12Tables.dcChromaSymbols)

  /// B-picture macroblock kinds by code index (H.263 Annex O as RealVideo 2.0 uses it).
  private struct BKind {
    let direct: Bool
    let forward: Bool
    let backward: Bool
    let coded: Bool
    let quant: Bool
    let intra: Bool
  }

  private static let bKinds: [BKind?] = [
    BKind(direct: true, forward: true, backward: true, coded: false, quant: false, intra: false),
    BKind(direct: true, forward: true, backward: true, coded: true, quant: false, intra: false),
    BKind(direct: true, forward: true, backward: true, coded: true, quant: true, intra: false),
    BKind(direct: false, forward: true, backward: false, coded: false, quant: false, intra: false),
    BKind(direct: false, forward: true, backward: false, coded: true, quant: false, intra: false),
    BKind(direct: false, forward: true, backward: false, coded: true, quant: true, intra: false),
    BKind(direct: false, forward: false, backward: true, coded: false, quant: false, intra: false),
    BKind(direct: false, forward: false, backward: true, coded: true, quant: false, intra: false),
    BKind(direct: false, forward: false, backward: true, coded: true, quant: true, intra: false),
    BKind(direct: false, forward: true, backward: true, coded: false, quant: false, intra: false),
    BKind(direct: false, forward: true, backward: true, coded: true, quant: false, intra: false),
    BKind(direct: false, forward: true, backward: true, coded: true, quant: true, intra: false),
    nil, // stuffing
    BKind(direct: false, forward: false, backward: false, coded: true, quant: false, intra: true),
    BKind(direct: false, forward: false, backward: false, coded: true, quant: true, intra: true),
  ]

  convenience init?(track: MediaTrack) {
    guard let config = track.codecPrivate, let header = RealVideoHeader.parse(config) else { return nil }
    self.init(header: header, defaultDurationNs: track.defaultDurationNs)
  }

  init?(header: RealVideoHeader, defaultDurationNs: Int64?) {
    let config = [UInt8](header.config)
    guard config.count >= 8, header.width > 0, header.height > 0, header.width <= 4096, header.height <= 4096 else {
      return nil
    }
    isVersion2 = header.fourCC != "RV10"
    subVersion = UInt32(config[4]) << 24 | UInt32(config[5]) << 16 | UInt32(config[6]) << 8 | UInt32(config[7])
    longVectors = config[3] & 1 != 0
    let major = Int(subVersion >> 28), micro = Int(subVersion >> 12) & 0xFF
    switch major {
    case 1:
      dcDifferences = micro != 0
      hasBPictures = false
    case 2:
      dcDifferences = false
      hasBPictures = (Int(subVersion >> 20) & 0xFF) >= 2
    default:
      return nil
    }
    sizeCount = Int(config[1] & 7)
    var list: [(Int, Int)] = []
    if sizeCount > 0 {
      for f in 1...sizeCount where 7 + 2 * f < config.count {
        list.append((4 * Int(config[6 + 2 * f]), 4 * Int(config[7 + 2 * f])))
      }
    }
    sizes = list
    baseSize = (header.width, header.height)
    self.defaultDurationNs = defaultDurationNs
    guard configure(width: header.width, height: header.height) else { return nil }
  }

  deinit { block.deallocate() }

  // MARK: - NativeVideoDecoder

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    output.removeAll(keepingCapacity: true)
    let bytes = [UInt8](packet)
    guard bytes.count > 9 else { return [] }
    let slices = Int(bytes[0]) + 1
    let dataStart = 1 + 8 * slices
    guard dataStart < bytes.count else { return [] }
    let size = bytes.count - dataStart
    func offset(_ k: Int) -> Int {
      let at = 1 + 8 * k + 4
      return Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
    }
    buffer.load(Data(bytes[dataStart...]))
    started = false
    decodedMbs = 0
    var k = 0
    while k < slices {
      let start = offset(k)
      guard start < size else { break }
      let end = k + 1 < slices ? min(size, max(start, offset(k + 1))) : size
      let end2 = k + 2 < slices ? min(size, max(end, offset(k + 2))) : size
      guard end > start else {
        k += 1
        continue
      }
      let used = decodeSlice(start: start, end: end, end2: end2, ns: ptsNs)
      // A slice that read on into the next one stands for both.
      if let used, used > (end - start) * 8 { k += 1 }
      k += 1
    }
    if started { finishPicture(ns: ptsNs) }
    return output
  }

  func flush() -> [NativePicture] {
    output.removeAll(keepingCapacity: true)
    if let ns = pendingNs, let next { emit(next, ns) }
    pendingNs = nil
    return output
  }

  func reset() {
    refCount = 0
    pendingNs = nil
    anchor = nil
    started = false
  }

  // MARK: - Setup

  private func configure(width w: Int, height h: Int) -> Bool {
    if w == width, h == height, work != nil { return true }
    guard w > 0, h > 0, w <= 4096, h <= 4096 else { return false }
    width = w
    height = h
    mbW = (w + 15) / 16
    mbH = (h + 15) / 16
    mbCount = mbW * mbH
    work = M4vFrame(width: mbW * 16, height: mbH * 16)
    next = M4vFrame(width: mbW * 16, height: mbH * 16)
    past = M4vFrame(width: mbW * 16, height: mbH * 16)
    pool = BiPlanarPicturePool(width: w, height: h)
    refCount = 0
    pendingNs = nil
    mbQuant = [UInt8](repeating: 0, count: mbCount)
    mbSkipped = [Bool](repeating: false, count: mbCount)
    currentFour = [Bool](repeating: false, count: mbCount)
    nextFour = [Bool](repeating: false, count: mbCount)
    gridStride = 2 * mbW + 2
    let gridSize = gridStride * (2 * mbH + 1)
    forward = [SIMD2<Int32>](repeating: .zero, count: gridSize)
    backward = forward
    nextVectors = forward
    intraPredictor = H263IntraPredictor(mbW: mbW, mbH: mbH)
    return pool != nil
  }

  private static func codeTable(_ codes: [UInt32], _ lengths: [UInt8], symbols: [Int]) -> M4vVlc {
    var list: [(String, Int)] = []
    for (i, code) in codes.enumerated() where i < lengths.count && lengths[i] > 0 {
      let n = Int(lengths[i])
      let text = String(String(code, radix: 2).leftPad(n).suffix(n))
      list.append((text, symbols[i]))
    }
    return M4vVlc(list)
  }

  /// A code table whose codes follow from the lengths in listed order (each code the next value
  /// at its length).
  private static func canonicalTable(_ lengths: [UInt8], _ symbols: [UInt8]) -> M4vVlc {
    var list: [(String, Int)] = []
    var next: UInt64 = 0
    for (i, length) in lengths.enumerated() {
      let n = Int(length)
      let code = next >> UInt64(32 - n)
      list.append((String(String(code, radix: 2).leftPad(n).suffix(n)), Int(symbols[i])))
      next += 1 << UInt64(32 - n)
    }
    return M4vVlc(list)
  }

  // MARK: - Pictures

  private func emit(_ frame: M4vFrame, _ ns: Int64) {
    guard let pool, let pixels = pool.picture(from: frame) else { return }
    output.append(NativePicture(pixels: pixels, ptsNs: ns, durationNs: defaultDurationNs))
  }

  /// The presentation time of the picture at clock [t] (quarter milliseconds), anchored to the packets.
  private func presentation(_ t: Int, packetNs: Int64) -> Int64 {
    guard isVersion2 else { return packetNs }
    let ns = anchor.map { $0.ns + Int64(t - $0.time) * 250_000 }
    if let ns, abs(ns - packetNs) < 1_000_000_000 { return ns }
    if type != .b || anchor == nil { anchor = (t, packetNs) }
    return ns ?? packetNs
  }

  private func startPicture() {
    started = true
    decodedMbs = 0
    for i in 0..<mbCount {
      mbSkipped[i] = false
      currentFour[i] = false
    }
    for i in forward.indices {
      forward[i] = .zero
      backward[i] = .zero
    }
    intraPredictor?.reset()
  }

  private func finishPicture(ns packetNs: Int64) {
    started = false
    guard let target = work else { return }
    // Macroblocks no slice reached come from the reference.
    if decodedMbs < mbCount, refCount > 0, type != .b {
      for mb in 0..<mbCount where mbQuant[mb] == 0 { conceal(mb: mb, into: target) }
    }
    // References extend from the whole macroblock area, as the format predicts from it.
    target.extendEdges(visibleWidth: mbW * 16, visibleHeight: mbH * 16)
    let ns = presentation(time, packetNs: packetNs)
    if type == .b {
      emit(target, ns)
      return
    }
    if !hasBPictures {
      emit(target, ns)
    } else {
      if let pending = pendingNs, let next { emit(next, pending) }
      pendingNs = ns
    }
    // The new picture becomes the newest reference; its vectors serve the next B pictures.
    let freed = past
    past = next
    next = target
    work = freed
    refCount = min(refCount + 1, 2)
    swap(&nextVectors, &forward)
    swap(&nextFour, &currentFour)
    if type == .i {
      for i in nextVectors.indices { nextVectors[i] = .zero }
      for i in nextFour.indices { nextFour[i] = false }
    }
  }

  private func conceal(mb: Int, into frame: M4vFrame) {
    guard let ref = next else { return }
    let x = mb % mbW, y = mb / mbW
    for row in 0..<16 { frame.y.pointer(x * 16, y * 16 + row).update(from: ref.y.pointer(x * 16, y * 16 + row), count: 16) }
    for row in 0..<8 {
      frame.cb.pointer(x * 8, y * 8 + row).update(from: ref.cb.pointer(x * 8, y * 8 + row), count: 8)
      frame.cr.pointer(x * 8, y * 8 + row).update(from: ref.cr.pointer(x * 8, y * 8 + row), count: 8)
    }
  }

  // MARK: - Slices

  /// Decodes the slice in bytes [start, end) (allowed to run on to [end2]); the bits it used, or
  /// nil when its header couldn't be read.
  private func decodeSlice(start: Int, end: Int, end2: Int, ns: Int64) -> Int? {
    var r = M4vBitReader(buffer, from: start, to: end2)
    let origin = r.position
    guard let count = isVersion2 ? readVersion2Header(&r, size: end - start) : readVersion1Header(&r) else { return nil }
    guard mbX < mbW, mbY < mbH, let frame = work else { return nil }
    let position = mbY * mbW + mbX
    guard count > 0, count <= mbCount - position else { return nil }
    switch type {
    case .p: guard refCount >= 1 else { return nil }
    case .b: guard refCount >= 2 else { return nil }
    case .i: break
    }
    if !started || position == 0 {
      if started { finishPicture(ns: ns) }
      startPicture()
      for i in 0..<mbCount { mbQuant[i] = 0 }
    }
    if isVersion2 {
      firstSliceLine = true
      resyncX = mbX
    } else if mbY == 0 {
      firstSliceLine = true
    }
    dcCoded = [false, false, false]
    var activeEnd = end * 8
    var left = count
    while left > 0 {
      let mb = mbY * mbW + mbX
      let ok: Bool
      switch type {
      case .b: ok = decodeBMacroblock(&r, frame: frame)
      default: ok = decodeMacroblock(&r, frame: frame)
      }
      guard ok, r.position <= r.endBit else { break }
      mbQuant[mb] = UInt8(max(1, qscale))
      decodedMbs += 1
      if loopFilter { deblock(mb: mb, frame: frame) }
      left -= 1
      mbX += 1
      if mbX == mbW {
        mbX = 0
        mbY += 1
      }
      if mbX == resyncX { firstSliceLine = false }
      if mbY >= mbH { break }
      // The slice ends where only zero bits are left.
      if r.position <= activeEnd {
        let remaining = activeEnd - r.position
        var probe = Int(r.peek(16))
        if remaining < 16 { probe = remaining <= 0 ? 0 : probe >> (16 - remaining) }
        if probe == 0 { break }
      } else if r.position <= end2 * 8 {
        activeEnd = end2 * 8
      } else {
        break
      }
    }
    return r.position - origin
  }

  /// RealVideo 1.0's picture header; the slice's macroblock count.
  private func readVersion1Header(_ r: inout M4vBitReader) -> Int? {
    r.skip(1) // marker
    type = r.flag() ? .p : .i
    guard !r.flag() else { return nil } // PB pictures aren't used by RealVideo
    qscale = r.read(5)
    guard qscale > 0 else { return nil }
    if type == .i, dcDifferences {
      lastDc = [r.read(8), r.read(8), r.read(8)]
    }
    let position = started ? mbY * mbW + mbX : 0
    var count = mbCount
    if r.peek(12) == 0 || (position > 0 && position < mbCount) {
      mbX = r.read(6)
      mbY = r.read(6)
      count = r.read(12)
    } else {
      mbX = 0
      mbY = 0
    }
    r.skip(3)
    if !started || mbX == 0 && mbY == 0 { resyncX = 0 }
    advancedIntra = false
    loopFilter = false
    noRounding = false
    return r.overrun ? nil : count
  }

  /// RealVideo 2.0's picture header; the slice's macroblock count.
  private func readVersion2Header(_ r: inout M4vBitReader, size: Int) -> Int? {
    switch r.read(2) {
    case 0, 1: type = .i
    case 2: type = .p
    default: type = .b
    }
    if type == .b, !hasBPictures { return nil }
    guard !r.flag() else { return nil } // reserved
    qscale = r.read(5)
    guard qscale > 0 else { return nil }
    if minorVersion >= 2 { r.skip(1) } // deblocking flag: the filter is always on
    var t = minorVersion <= 1 ? r.read(8) << 7 : r.read(13) << 2
    if sizeCount > 0 {
      let bits = Int.bitWidth - sizeCount.leadingZeroBitCount
      let f = r.read(bits)
      var size = baseSize
      if f > 0 {
        guard f <= sizes.count else { return nil }
        size = sizes[f - 1]
      }
      if size.0 != width || size.1 != height {
        guard configure(width: size.0, height: size.1) else { return nil }
      }
    }
    // The slice's first macroblock: an address as wide as the picture needs.
    var index = 0
    while index < RealVideo12Tables.addressLimit.count, mbCount - 1 > Int(RealVideo12Tables.addressLimit[index]) { index += 1 }
    let position = r.read(Int(RealVideo12Tables.addressBits[min(index, RealVideo12Tables.addressBits.count - 1)]))
    guard position < mbCount else { return nil }
    mbX = position % mbW
    mbY = position / mbW
    // The clock: 15 bits that wrap; the nearest value to the last time.
    t |= time & ~0x7FFF
    if t - time > 0x4000 { t -= 0x8000 }
    if t - time < -0x4000 { t += 0x8000 }
    if t != time {
      if type != .b {
        time = t
        referenceDistance = time - lastReferenceTime
        lastReferenceTime = time
      } else {
        time = t
        bDistance = referenceDistance - (lastReferenceTime - time)
      }
    }
    if type == .b {
      // A B picture whose distances make no sense (after a seek) is dropped.
      guard referenceDistance > bDistance, bDistance > 0, referenceDistance > 0 else { return nil }
    }
    noRounding = r.flag()
    if minorVersion <= 1, type == .b { r.skip(5) }
    advancedIntra = type == .i
    loopFilter = true
    return r.overrun ? nil : mbCount - position
  }

  // MARK: - Macroblocks of I and P pictures

  private func gridIndex(_ mbx: Int, _ mby: Int, _ k: Int) -> Int {
    (2 * mby + (k >> 1) + 1) * gridStride + 2 * mbx + (k & 1) + 1
  }

  private func median(_ a: Int32, _ b: Int32, _ c: Int32) -> Int32 { max(min(a, b), min(max(a, b), c)) }

  /// H.263's vector prediction for block [k] of the current macroblock from [grid].
  private func predict(_ grid: inout [SIMD2<Int32>], _ k: Int) -> SIMD2<Int32> {
    let i = gridIndex(mbX, mbY, k)
    let a = grid[i - 1]
    let cOffset = [2, 1, 1, -1][k]
    if firstSliceLine, k < 3 {
      switch k {
      case 0: return mbX == resyncX ? .zero : a
      case 1: return a
      default:
        if mbX == resyncX { grid[i - 1] = .zero }
        let left = grid[i - 1], b = grid[i - gridStride], c = grid[i - gridStride + cOffset]
        return SIMD2(median(left.x, b.x, c.x), median(left.y, b.y, c.y))
      }
    }
    let b = grid[i - gridStride], c = grid[i - gridStride + cOffset]
    return SIMD2(median(a.x, b.x, c.x), median(a.y, b.y, c.y))
  }

  private func readComponent(_ r: inout M4vBitReader, _ prediction: Int32) -> Int32? {
    guard let code = r.vlc(M4vTables.motionCode) else { return nil }
    var v = prediction + Int32(code)
    if !longVectors {
      v = ((v + 32) & 63) - 32
    } else {
      if prediction < -31, v < -63 { v += 64 }
      if prediction > 32, v > 63 { v -= 64 }
    }
    return v
  }

  private func readVector(_ r: inout M4vBitReader, _ prediction: SIMD2<Int32>) -> SIMD2<Int32>? {
    guard let x = readComponent(&r, prediction.x), let y = readComponent(&r, prediction.y) else { return nil }
    return SIMD2(x, y)
  }

  private func changeQuant(_ r: inout M4vBitReader) {
    if isVersion2 {
      if r.flag() {
        let table = r.flag() ? RealVideo12Tables.modifiedQuantUp : RealVideo12Tables.modifiedQuantDown
        qscale = Int(table[qscale])
      } else {
        qscale = r.read(5)
      }
    } else {
      qscale += [-1, -2, 1, 2][r.read(2)]
    }
    qscale = max(1, min(31, qscale))
  }

  private var chromaQuant: Int { isVersion2 ? Int(RealVideo12Tables.chromaQuant[qscale]) : qscale }

  private func setVectors(_ grid: inout [SIMD2<Int32>], _ v: SIMD2<Int32>) {
    for k in 0..<4 { grid[gridIndex(mbX, mbY, k)] = v }
  }

  private func decodeMacroblock(_ r: inout M4vBitReader, frame: M4vFrame) -> Bool {
    let mb = mbY * mbW + mbX
    var intra = false, quant = false, four = false, cbp = 0
    if type == .p {
      var code = 20
      while code == 20 {
        if r.flag() {
          // Skipped: the reference's macroblock as it is.
          mbSkipped[mb] = true
          setVectors(&forward, .zero)
          predict16(from: next, into: frame, v: .zero, average: false)
          return !r.overrun
        }
        guard let c = r.vlc(H263Tools.interTypes) else { return false }
        code = c
      }
      intra = code & 4 != 0
      quant = code & 8 != 0
      four = code & 16 != 0
      cbp = code & 3
    } else {
      var code = 8
      while code == 8 {
        guard let c = r.vlc(M4vTables.mcbpcIntra) else { return false }
        code = c
      }
      intra = true
      quant = code & 4 != 0
      cbp = code & 3
    }
    if intra {
      setVectors(&forward, .zero)
      return intraMacroblock(&r, cbpc: cbp, quant: quant, frame: frame)
    }
    guard let cbpy = r.vlc(M4vTables.cbpy) else { return false }
    cbp |= (cbpy ^ 15) << 2
    if quant { changeQuant(&r) }
    if four {
      currentFour[mb] = true
      for k in 0..<4 {
        let prediction = predict(&forward, k)
        guard let v = readVector(&r, prediction) else { return false }
        forward[gridIndex(mbX, mbY, k)] = v
      }
      predict8x8(from: next, into: frame, vectors: (0..<4).map { forward[gridIndex(mbX, mbY, $0)] }, average: false)
    } else {
      let prediction = predict(&forward, 0)
      guard let v = readVector(&r, prediction) else { return false }
      setVectors(&forward, v)
      predict16(from: next, into: frame, v: v, average: false)
    }
    return residual(&r, cbp: cbp, frame: frame)
  }

  private func intraMacroblock(_ r: inout M4vBitReader, cbpc: Int, quant: Bool, frame: M4vFrame) -> Bool {
    var acPrediction = false, leftPrediction = false
    if advancedIntra {
      acPrediction = r.flag()
      if acPrediction { leftPrediction = r.flag() }
    }
    guard let cbpy = r.vlc(M4vTables.cbpy) else { return false }
    let cbp = cbpc | cbpy << 2
    if quant { changeQuant(&r) }
    for k in 0..<6 {
      let coded = cbp & (32 >> k) != 0
      for i in 0..<64 { block[i] = 0 }
      let chroma = k >= 4
      let q = chroma ? chromaQuant : qscale
      if advancedIntra {
        guard !coded || readCoefficients(&r, start: 0, table: Self.intraVlc, advanced: true,
                                          scan: acPrediction ? (leftPrediction ? M4vTables.alternateVertical
                                                                                : M4vTables.alternateHorizontal)
                                            : M4vTables.zigzag) else { return false }
        intraPredictor?.predict(block, k: k, mbX: mbX, mbY: mbY, acPrediction: acPrediction, left: leftPrediction,
                                scale: 2 * q, firstSliceLine: firstSliceLine, resyncX: resyncX)
        for i in 1..<64 where block[i] != 0 { block[i] = Int16(clamping: Int(block[i]) * 2 * q) }
      } else {
        var dc: Int
        if !isVersion2, dcDifferences, type == .i {
          let component = chroma ? k - 3 : 0
          dc = lastDc[component]
          if dcCoded[component] {
            guard let diff = r.vlc(chroma ? Self.dcChromaVlc : Self.dcLumaVlc) else { return false }
            dc = (dc + diff) & 0xFF
            lastDc[component] = dc
          } else {
            dcCoded[component] = true
          }
        } else {
          dc = r.read(8)
          if dc == 255 { dc = 128 }
        }
        guard !coded || readCoefficients(&r, start: 1, table: M4vTables.interCoefficients, advanced: false,
                                          scan: M4vTables.zigzag) else { return false }
        block[0] = Int16(dc * 8)
        dequantise(from: 1, q: q)
      }
      put(k, frame: frame, add: false)
    }
    return !r.overrun
  }

  /// Reads one block's coefficients into [block] from position [start] in [scan].
  private func readCoefficients(_ r: inout M4vBitReader, start: Int, table: M4vVlc, advanced: Bool,
                                scan: [UInt8]) -> Bool {
    var i = start
    while true {
      guard let code = r.vlc(table) else { return false }
      var last: Bool, run: Int, level: Int
      let escape = advanced ? code == 102 : code == M4vTables.coefficientEscape
      if escape {
        last = r.flag()
        run = r.read(6)
        level = Int(Int8(truncatingIfNeeded: r.read(8)))
        if level == -128 {
          if isVersion2 {
            let low = r.read(5)
            let high = Int(Int32(truncatingIfNeeded: UInt32(r.read(6)) << 26) >> 26)
            level = low | high << 5
          } else {
            level = Int(Int32(truncatingIfNeeded: UInt32(r.read(12)) << 20) >> 20)
          }
        }
      } else if advanced {
        last = code >= RealVideo12Tables.intraLastStart
        run = Int(RealVideo12Tables.intraRun[code])
        level = Int(RealVideo12Tables.intraLevel[code])
        if r.flag() { level = -level }
      } else {
        last = code >> 16 != 0
        run = (code >> 8) & 0xFF
        level = code & 0xFF
        if r.flag() { level = -level }
      }
      i += run
      guard i < 64, !r.overrun else { return false }
      block[Int(scan[i])] = Int16(clamping: level)
      i += 1
      if last { return true }
    }
  }

  /// H.263 inverse quantisation of the levels from [from] on.
  private func dequantise(from: Int, q: Int) {
    let mul = 2 * q, add = (q - 1) | 1
    for i in from..<64 {
      let level = Int(block[i])
      if level > 0 {
        block[i] = Int16(clamping: level * mul + add)
      } else if level < 0 {
        block[i] = Int16(clamping: level * mul - add)
      }
    }
  }

  private func residual(_ r: inout M4vBitReader, cbp: Int, frame: M4vFrame) -> Bool {
    for k in 0..<6 where cbp & (32 >> k) != 0 {
      for i in 0..<64 { block[i] = 0 }
      guard readCoefficients(&r, start: 0, table: M4vTables.interCoefficients, advanced: false,
                             scan: M4vTables.zigzag) else { return false }
      dequantise(from: 0, q: k >= 4 ? chromaQuant : qscale)
      put(k, frame: frame, add: true)
    }
    return !r.overrun
  }

  /// Transforms [block] and writes it to block [k] of the current macroblock.
  private func put(_ k: Int, frame: M4vFrame, add: Bool) {
    M4vIdct.transform(block)
    let (dst, stride): (UnsafeMutablePointer<UInt8>, Int)
    switch k {
    case 4: (dst, stride) = (frame.cb.pointer(mbX * 8, mbY * 8), frame.cb.stride)
    case 5: (dst, stride) = (frame.cr.pointer(mbX * 8, mbY * 8), frame.cr.stride)
    default: (dst, stride) = (frame.y.pointer(mbX * 16 + (k & 1) * 8, mbY * 16 + (k >> 1) * 8), frame.y.stride)
    }
    M4vIdct.store(block, to: dst, stride: stride, add: add)
  }

  // MARK: - B pictures

  private func decodeBMacroblock(_ r: inout M4vBitReader, frame: M4vFrame) -> Bool {
    let mb = mbY * mbW + mbX
    for k in 0..<4 {
      forward[gridIndex(mbX, mbY, k)] = .zero
      backward[gridIndex(mbX, mbY, k)] = .zero
    }
    var kind: BKind?
    while kind == nil {
      guard let code = r.vlc(Self.bTypeVlc) else { return false }
      kind = Self.bKinds[code]
    }
    guard let kind else { return false }
    var cbp = 0
    if kind.coded {
      guard let cbpc = r.vlc(Self.bChromaVlc) else { return false }
      if kind.intra { return intraMacroblock(&r, cbpc: cbpc, quant: kind.quant, frame: frame) }
      guard let cbpy = r.vlc(M4vTables.cbpy) else { return false }
      cbp = cbpc | (cbpy ^ 15) << 2
    }
    if kind.quant { changeQuant(&r) }
    if kind.direct {
      // The next reference's vectors scaled by the picture distances, per 8×8 block.
      var fwd: [SIMD2<Int32>] = [], bwd: [SIMD2<Int32>] = []
      let pp = Int32(referenceDistance), pb = Int32(bDistance)
      for k in 0..<4 {
        let source = nextVectors[gridIndex(mbX, mbY, nextFour[mb] ? k : 0)]
        fwd.append(source &* pb / pp)
        bwd.append(source &* (pb - pp) / pp)
      }
      predict8x8(from: past, into: frame, vectors: fwd, average: false)
      predict8x8(from: next, into: frame, vectors: bwd, average: true)
    } else {
      var fwd: SIMD2<Int32>?, bwd: SIMD2<Int32>?
      if kind.forward {
        let prediction = predict(&forward, 0)
        guard let v = readVector(&r, prediction) else { return false }
        setVectors(&forward, v)
        fwd = v
      }
      if kind.backward {
        let prediction = predict(&backward, 0)
        guard let v = readVector(&r, prediction) else { return false }
        setVectors(&backward, v)
        bwd = v
      }
      if let fwd { predict16(from: past, into: frame, v: fwd, average: false) }
      if let bwd { predict16(from: next, into: frame, v: bwd, average: fwd != nil) }
    }
    return residual(&r, cbp: cbp, frame: frame)
  }

  // MARK: - Motion compensation

  private var rounding: Int { noRounding ? 1 : 0 }

  private func source(_ plane: M4vPlane, _ x: Int, _ y: Int, _ size: Int) -> UnsafePointer<UInt8> {
    let margin = plane.border - 2
    let cx = max(-margin, min(x, plane.width + margin - size - 1))
    let cy = max(-margin, min(y, plane.height + margin - size - 1))
    return UnsafePointer(plane.pointer(cx, cy))
  }

  /// One vector for the whole macroblock: chroma at half the vector, any fraction a half sample.
  private func predict16(from ref: M4vFrame?, into frame: M4vFrame, v: SIMD2<Int32>, average: Bool) {
    guard let ref else { return }
    let mx = Int(v.x), my = Int(v.y)
    let x = mbX * 16 + (mx >> 1), y = mbY * 16 + (my >> 1)
    M4vMotion.halfPel(source(ref.y, x, y, 16), ref.y.stride, frame.y.pointer(mbX * 16, mbY * 16), frame.y.stride,
                      w: 16, h: 16, dx: mx & 1, dy: my & 1, rounding: rounding, average: average)
    let cx = x >> 1, cy = y >> 1
    let dx = (mx & 1) | ((mx & 2) >> 1), dy = (my & 1) | ((my & 2) >> 1)
    for (src, dst) in [(ref.cb, frame.cb), (ref.cr, frame.cr)] {
      M4vMotion.halfPel(source(src, cx, cy, 8), src.stride, dst.pointer(mbX * 8, mbY * 8), dst.stride,
                        w: 8, h: 8, dx: dx, dy: dy, rounding: rounding, average: average)
    }
  }

  /// One vector per 8×8 luma block; chroma from their sum with H.263's rounding.
  private func predict8x8(from ref: M4vFrame?, into frame: M4vFrame, vectors: [SIMD2<Int32>], average: Bool) {
    guard let ref else { return }
    var sx = 0, sy = 0
    for k in 0..<4 {
      let mx = Int(vectors[k].x), my = Int(vectors[k].y)
      sx += mx
      sy += my
      let x = mbX * 16 + (k & 1) * 8 + (mx >> 1), y = mbY * 16 + (k >> 1) * 8 + (my >> 1)
      M4vMotion.halfPel(source(ref.y, x, y, 8), ref.y.stride,
                        frame.y.pointer(mbX * 16 + (k & 1) * 8, mbY * 16 + (k >> 1) * 8), frame.y.stride,
                        w: 8, h: 8, dx: mx & 1, dy: my & 1, rounding: rounding, average: average)
    }
    let cmx = Self.roundChroma(sx), cmy = Self.roundChroma(sy)
    var dx = cmx & 1, dy = cmy & 1
    var cx = mbX * 8 + (cmx >> 1), cy = mbY * 8 + (cmy >> 1)
    cx = max(-8, min(cx, width >> 1))
    if cx == width >> 1 { dx = 0 }
    cy = max(-8, min(cy, height >> 1))
    if cy == height >> 1 { dy = 0 }
    for (src, dst) in [(ref.cb, frame.cb), (ref.cr, frame.cr)] {
      M4vMotion.halfPel(source(src, cx, cy, 8), src.stride, dst.pointer(mbX * 8, mbY * 8), dst.stride,
                        w: 8, h: 8, dx: dx, dy: dy, rounding: rounding, average: average)
    }
  }

  /// The chroma vector of four luma vectors' sum (H.263's table for sixteenths).
  private static let chromaRounding = [0, 0, 0, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 1, 1]

  private static func roundChroma(_ sum: Int) -> Int { chromaRounding[sum & 15] + (sum >> 3) }

  // MARK: - Deblocking

  /// H.263's in-loop filter on the edges of the macroblock just reconstructed (and those it shares
  /// with the macroblocks above and to the left), in decoding order.
  private func deblock(mb: Int, frame: M4vFrame) {
    H263Tools.deblock(frame, mbX: mbX, mbY: mbY, mbW: mbW, mbH: mbH, current: mbSkipped[mb] ? 0 : qscale,
                      quant: { Int(self.mbQuant[$0]) }, skipped: { self.mbSkipped[$0] },
                      chroma: { Int(RealVideo12Tables.chromaQuant[$0]) })
  }
}

private extension String {
  func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: "0", count: n - count) + self }
}
