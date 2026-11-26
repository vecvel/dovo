// OWNER: NAT-06
//
// Dovo's own RealVideo 3.0 and 4.0 decoder (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia).
//
// - Frames: a slice table (the layout the RealMedia reader writes); each slice header states the
//   picture type, the quantiser (and RealVideo 4.0's code set modifier), a 13-bit picture clock,
//   the picture size (RealVideo 3.0 by an index into the stream's size list, RealVideo 4.0 coded
//   or kept) and the first macroblock. Slices are decoded in order; what no slice reaches is
//   concealed from the reference.
// - Macroblocks: intra 4×4 (nine modes, coded from the neighbours' modes: RealVideo 3.0 through a
//   context table, RealVideo 4.0 through pair and single mode codes), intra 16×16 with a separate
//   DC block, P 16×16 / 16×8 / 8×16 / 8×8 and a 16×16 with separate DC, skip runs (RealVideo 4.0)
//   or skip types, and B forward / backward / bidirectional / direct.
// - Residual: coded block patterns and coefficients through the quantiser's code set, 2×2 groups
//   of a 4×4 block with escape-coded large values, the 4×4 integer transform.
// - Motion: median vector prediction (B pictures of RealVideo 4.0 with their own rules), third
//   (3.0) or quarter (4.0) sample luma, eighth sample chroma, direct vectors scaled from the next
//   reference by the picture distances, RealVideo 4.0's distance-weighted blending.
// - Deblocking per macroblock row: RealVideo 3.0's light filter on coded and moving edges,
//   RealVideo 4.0's adaptive normal / strong filter.
// - Order and time: a reference is shown when the next one arrives; B pictures at once. A
//   reference keeps its packet's time; a B picture's time is its clock's distance before the last
//   reference.
//
// Every stage is integer and matches the format bit for bit.

import CoreVideo
import Foundation

final class RealVideo34Decoder: NativeVideoDecoder {
  private(set) var width = 0
  private(set) var height = 0

  private let isVersion3: Bool
  private let baseSize: (Int, Int)
  /// RealVideo 3.0's extra picture sizes (size index 1…).
  private let sizes: [(Int, Int)]
  private let sizeIndexBits: Int
  private let defaultDurationNs: Int64?

  // Geometry and pictures.
  private var mbW = 0, mbH = 0, mbCount = 0
  private var pool: BiPlanarPicturePool?
  private let buffer = M4vPacketBuffer()
  private var work: M4vFrame?
  /// The newest reference and the one before it.
  private var next: M4vFrame?
  private var past: M4vFrame?
  private var refCount = 0
  private var pending: (frame: M4vFrame, ns: Int64)?
  private var output: [NativePicture] = []

  // The picture being decoded.
  private struct Slice {
    var type = 0 // 0 intra, 2 P, 3 B
    var quant = 0
    var codeSet = 0
    var start = 0
    var width = 0
    var height = 0
    var clock = 0
  }

  private var slice = Slice()
  private var pictureType = 0
  private var mbX = 0, mbY = 0
  private var resyncX = 0, resyncY = 0
  private var firstSliceLine = true
  private var mbsLeft = 0
  private var skipRun = 0
  private var decoded: [Bool] = []

  // Clocks and B-picture weights.
  private var lastClock = 0, nextClock = 0
  private var lastReferenceNs: Int64 = 0
  private var mvWeight1 = 8192, mvWeight2 = 8192
  private var weight1 = 8192, weight2 = 8192
  private var scaledWeight = false

  // Per macroblock: kind flags, the stream's type, quantiser, coded patterns, edges to deblock.
  private var kinds: [UInt16] = []
  private var types: [UInt8] = []
  private var quants: [UInt8] = []
  private var cbpLuma: [UInt16] = []
  private var cbpChroma: [UInt8] = []
  private var deblockMask: [UInt16] = []
  /// Vectors per 8×8 block, forward and backward, on a grid with a border row and columns.
  private var vectors: [[SIMD2<Int32>]] = [[], []]
  private var gridStride = 0
  /// The newest reference's kinds and forward vectors (B direct mode).
  private var nextKinds: [UInt16] = []
  private var nextVectors: [SIMD2<Int32>] = []
  /// 4×4 intra modes: four rows of the previous macroblock row, four of the current.
  private var modes: [Int8] = []
  private var modeStride = 0
  /// Neighbour availability around the current macroblock (kinds of the neighbours; 1 inside).
  private var neighbours = [Int](repeating: 0, count: 12)

  // The current macroblock.
  private var codes: RealVideo34CodeSet = RealVideo34CodeSet.intra[0]
  private var lumaTable = 0
  private var chromaTable = 0
  private var is16 = false
  private var dmv = [SIMD2<Int32>](repeating: .zero, count: 4)

  private let coefficients = UnsafeMutablePointer<Int16>.allocate(capacity: 16)
  private let dcBlock = UnsafeMutablePointer<Int16>.allocate(capacity: 16)
  private let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 16 * 24)
  private var edgeBuffer: UnsafeMutablePointer<UInt8>?
  private var blendBuffers: [UnsafeMutablePointer<UInt8>] = []

  // Kind flags.
  static let intra4: UInt16 = 1, intra16: UInt16 = 2, skip: UInt16 = 4, forward: UInt16 = 8, backward: UInt16 = 16
  static let whole: UInt16 = 32, wide: UInt16 = 64, tall: UInt16 = 128, quarters: UInt16 = 256, direct: UInt16 = 512
  static let separateDc: UInt16 = 1024
  static let intra: UInt16 = intra4 | intra16

  // Stream macroblock types.
  private enum T {
    static let intra = 0, intra16 = 1, p16x16 = 2, p8x8 = 3, bForward = 4, bBackward = 5, skip = 6, bDirect = 7
    static let p16x8 = 8, p8x16 = 9, bBidirectional = 10, pMix = 11
  }

  private static let typeKinds: [UInt16] = [
    intra4, intra16 | separateDc, whole | forward, quarters | forward, whole | forward, whole | backward, skip,
    direct | whole, wide | forward, tall | forward, whole | forward | backward, whole | forward | separateDc,
  ]
  private static let partWidth = [2, 2, 2, 1, 2, 2, 2, 2, 2, 1, 2, 2]
  private static let partHeight = [2, 2, 2, 1, 2, 2, 2, 2, 1, 2, 2, 2]
  private static let vectorCount = [0, 0, 1, 4, 1, 1, 0, 0, 2, 2, 2, 1]
  private static let blockIndex = [6, 7, 10, 11]

  convenience init?(track: MediaTrack) {
    guard let config = track.codecPrivate, let header = RealVideoHeader.parse(config) else { return nil }
    self.init(header: header, defaultDurationNs: track.defaultDurationNs)
  }

  init?(header: RealVideoHeader, defaultDurationNs: Int64?) {
    guard header.fourCC == "RV30" || header.fourCC == "RV40", header.width > 0, header.height > 0,
          header.width <= 4096, header.height <= 4096 else { return nil }
    isVersion3 = header.fourCC == "RV30"
    let config = [UInt8](header.config)
    baseSize = (header.width, header.height)
    var list: [(Int, Int)] = []
    var maxIndex = 0
    if isVersion3 {
      guard config.count >= 2 else { return nil }
      maxIndex = Int(config[1] & 7)
      if maxIndex > 0 {
        for k in 1...maxIndex where 7 + 2 * k < config.count {
          list.append((Int(config[6 + 2 * k]) << 2, Int(config[7 + 2 * k]) << 2))
        }
      }
    }
    sizes = list
    sizeIndexBits = Int.bitWidth - max(1, maxIndex).leadingZeroBitCount
    self.defaultDurationNs = defaultDurationNs
    guard configure(width: header.width, height: header.height) else { return nil }
  }

  deinit {
    coefficients.deallocate()
    dcBlock.deallocate()
    scratch.deallocate()
    edgeBuffer?.deallocate()
    for b in blendBuffers { b.deallocate() }
  }

  // MARK: - NativeVideoDecoder

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    output.removeAll(keepingCapacity: true)
    decodeFrame([UInt8](packet), ns: ptsNs)
    return output
  }

  func flush() -> [NativePicture] {
    output.removeAll(keepingCapacity: true)
    if let p = pending { emit(p.frame, p.ns) }
    pending = nil
    return output
  }

  func reset() {
    refCount = 0
    pending = nil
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
    pending = nil
    kinds = [UInt16](repeating: 0, count: mbCount)
    nextKinds = kinds
    types = [UInt8](repeating: 0, count: mbCount)
    quants = types
    cbpChroma = types
    cbpLuma = kinds
    deblockMask = kinds
    decoded = [Bool](repeating: false, count: mbCount)
    gridStride = 2 * mbW + 2
    vectors = [[SIMD2<Int32>](repeating: .zero, count: gridStride * (2 * mbH + 2)),
               [SIMD2<Int32>](repeating: .zero, count: gridStride * (2 * mbH + 2))]
    nextVectors = vectors[0]
    modeStride = 4 * mbW + 4
    modes = [Int8](repeating: -1, count: modeStride * 8)
    edgeBuffer?.deallocate()
    guard let frame = work else { return false }
    edgeBuffer = .allocate(capacity: frame.y.stride * 24)
    for b in blendBuffers { b.deallocate() }
    blendBuffers = [frame.y.stride * 16, frame.y.stride * 16, frame.cb.stride * 8, frame.cb.stride * 8,
                    frame.cb.stride * 8, frame.cb.stride * 8].map { UnsafeMutablePointer<UInt8>.allocate(capacity: $0) }
    return pool != nil
  }

  private func emit(_ frame: M4vFrame, _ ns: Int64) {
    guard let pool, let pixels = pool.picture(from: frame) else { return }
    output.append(NativePicture(pixels: pixels, ptsNs: ns, durationNs: defaultDurationNs))
  }

  // MARK: - Frames and slices

  private func sliceOffset(_ b: [UInt8], _ n: Int, count: Int, size: Int) -> Int {
    guard n < count else { return size }
    let marker = 1 + 8 * n, at = marker + 4
    let le = Int(b[at]) | Int(b[at + 1]) << 8 | Int(b[at + 2]) << 16 | Int(b[at + 3]) << 24
    let littleMarker = b[marker] == 1 && b[marker + 1] == 0 && b[marker + 2] == 0 && b[marker + 3] == 0
    if littleMarker { return le }
    return Int(b[at]) << 24 | Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3])
  }

  private func decodeFrame(_ b: [UInt8], ns: Int64) {
    guard b.count > 1 else { return }
    let count = Int(b[0]) + 1
    let dataStart = 1 + 8 * count
    guard dataStart < b.count else { return }
    let size = b.count - dataStart
    buffer.load(Data(b[dataStart...]))
    let first = sliceOffset(b, 0, count: count, size: size)
    guard first >= 0, first < size else { return }
    var r = M4vBitReader(buffer, from: first, to: size)
    guard let header = parseSliceHeader(&r), header.start == 0 else { return }
    if header.type == 3, refCount < 2 { return }
    if header.type == 2, refCount < 1 { return }
    if header.width != width || header.height != height {
      guard configure(width: header.width, height: header.height), header.type == 0 else { return }
    }
    startPicture(header)
    var last = false
    for i in 0..<count {
      let offset = sliceOffset(b, i, count: count, size: size)
      let offset1 = sliceOffset(b, i + 1, count: count, size: size)
      guard offset >= 0, offset <= offset1, offset1 <= size else { break }
      var length = offset1 - offset
      var end = mbCount
      if i + 1 < count {
        let offset2 = sliceOffset(b, i + 2, count: count, size: size)
        guard offset2 >= offset1, offset2 <= size else { break }
        var probe = M4vBitReader(buffer, from: offset1, to: size)
        if let following = parseSliceHeader(&probe) {
          end = following.start
        } else {
          length = offset2 - offset
        }
      }
      last = decodeSlice(from: offset, length: length, end: end)
      if last { break }
    }
    finishPicture(ns: ns)
  }

  private func parseSliceHeader(_ r: inout M4vBitReader) -> Slice? {
    var s = Slice()
    var w = width, h = height
    if isVersion3 {
      guard r.read(3) == 0 else { return nil }
      s.type = r.read(2)
      if s.type == 1 { s.type = 0 }
      guard r.read(1) == 0 else { return nil }
      s.quant = r.read(5)
      r.skip(1)
      s.clock = r.read(13)
      let index = r.read(sizeIndexBits)
      if index > 0 {
        guard index <= sizes.count else { return nil }
        (w, h) = sizes[index - 1]
      } else {
        (w, h) = baseSize
      }
    } else {
      guard r.read(1) == 0 else { return nil }
      s.type = r.read(2)
      if s.type == 1 { s.type = 0 }
      s.quant = r.read(5)
      guard r.read(2) == 0 else { return nil }
      s.codeSet = r.read(2)
      r.skip(1)
      s.clock = r.read(13)
      if s.type == 0 || r.read(1) == 0 {
        guard let pw = dimension(&r, RealVideo34Tables.rv40Widths),
              let ph = dimension(&r, RealVideo34Tables.rv40Heights) else { return nil }
        (w, h) = (pw, ph)
      }
    }
    guard w > 0, h > 0, w <= 4096, h <= 4096 else { return nil }
    s.width = w
    s.height = h
    let blocks = ((w + 15) >> 4) * ((h + 15) >> 4)
    let limits = [0x2F, 0x62, 0x18B, 0x62F, 0x18BF, 0x23FF], bits = [6, 7, 9, 11, 13, 14]
    var k = 0
    while k < 5, limits[k] < blocks - 1 { k += 1 }
    s.start = r.read(bits[k])
    if isVersion3 { r.skip(1) }
    guard !r.overrun, s.start < blocks else { return nil }
    return s
  }

  /// A RealVideo 4.0 picture dimension: an index into the standard sizes, or coded in steps of 4.
  private func dimension(_ r: inout M4vBitReader, _ table: [Int]) -> Int? {
    var value = table[r.read(3)]
    if value < 0 { value = table[r.read(1) - value] }
    if value == 0 {
      var t = 0
      repeat {
        guard r.bitsLeft >= 8 else { return nil }
        t = r.read(8)
        value += t << 2
      } while t == 0xFF
    }
    return value
  }

  private func startPicture(_ header: Slice) {
    pictureType = header.type
    for i in 0..<mbCount {
      kinds[i] = 0
      types[i] = 0
      cbpLuma[i] = 0
      cbpChroma[i] = 0
      deblockMask[i] = 0
      quants[i] = 0
      decoded[i] = false
    }
    for d in 0..<2 { for i in vectors[d].indices { vectors[d][i] = .zero } }
    if pictureType != 3 {
      lastClock = nextClock
      nextClock = header.clock
    } else {
      func distance(_ a: Int, _ b: Int) -> Int { (a - b + 8192) & 0x1FFF }
      let reference = distance(nextClock, lastClock)
      let d0 = distance(header.clock, lastClock), d1 = distance(nextClock, header.clock)
      if reference == 0 {
        (mvWeight1, mvWeight2, weight1, weight2) = (8192, 8192, 8192, 8192)
        scaledWeight = false
      } else {
        mvWeight1 = (d0 << 14) / reference
        mvWeight2 = (d1 << 14) / reference
        if (mvWeight1 | mvWeight2) & 511 != 0 {
          (weight1, weight2) = (mvWeight1, mvWeight2)
          scaledWeight = false
        } else {
          (weight1, weight2) = (mvWeight1 >> 9, mvWeight2 >> 9)
          scaledWeight = true
        }
      }
    }
    slice = header
    mbX = 0
    mbY = 0
  }

  private func finishPicture(ns packetNs: Int64) {
    guard let target = work else { return }
    // Macroblocks no slice reached come from the newest reference.
    if let ref = next, refCount > 0 {
      for mb in 0..<mbCount where !decoded[mb] { copyMacroblock(mb, from: ref, into: target) }
    }
    deblockRow(mbH - 1)
    target.extendEdges(visibleWidth: mbW * 16, visibleHeight: mbH * 16)
    if pictureType == 3 {
      // Its clock's distance before the last reference.
      let back = Int64((nextClock - slice.clock) & 0x1FFF)
      emit(target, lastReferenceNs - back * 1_000_000)
      return
    }
    if let p = pending { emit(p.frame, p.ns) }
    pending = (target, packetNs)
    lastReferenceNs = packetNs
    let freed = past
    past = next
    next = target
    work = freed
    refCount = min(refCount + 1, 2)
    swap(&nextKinds, &kinds)
    swap(&nextVectors, &vectors[0])
  }

  private func copyMacroblock(_ mb: Int, from ref: M4vFrame, into frame: M4vFrame) {
    let x = mb % mbW, y = mb / mbW
    for row in 0..<16 { frame.y.pointer(x * 16, y * 16 + row).update(from: ref.y.pointer(x * 16, y * 16 + row), count: 16) }
    for row in 0..<8 {
      frame.cb.pointer(x * 8, y * 8 + row).update(from: ref.cb.pointer(x * 8, y * 8 + row), count: 8)
      frame.cr.pointer(x * 8, y * 8 + row).update(from: ref.cr.pointer(x * 8, y * 8 + row), count: 8)
    }
  }

  /// Decodes one slice; true when the picture is complete.
  private func decodeSlice(from offset: Int, length: Int, end: Int) -> Bool {
    var r = M4vBitReader(buffer, from: offset, to: offset + length)
    guard let header = parseSliceHeader(&r), header.type == pictureType, header.width == width,
          header.height == height else { return false }
    slice = header
    mbsLeft = end - header.start
    skipRun = 0
    if header.start != mbY * mbW + mbX {
      mbX = header.start % mbW
      mbY = header.start / mbW
    }
    for i in modes.indices { modes[i] = -1 }
    firstSliceLine = true
    resyncX = mbX
    resyncY = mbY
    while !sliceEnded(&r) {
      let ok = pictureType == 0 ? decodeIntraMacroblock(&r) : decodeInterMacroblock(&r)
      guard ok, !r.overrun else { return false }
      decoded[mbY * mbW + mbX] = true
      mbX += 1
      if mbX == mbW {
        mbX = 0
        mbY += 1
        // The finished row's modes move up; the new row starts unknown.
        for i in 0..<(4 * modeStride) {
          modes[i] = modes[4 * modeStride + i]
          modes[4 * modeStride + i] = -1
        }
        if mbY >= 2 { deblockRow(mbY - 2) }
      }
      if mbX == resyncX { firstSliceLine = false }
      mbsLeft -= 1
    }
    return mbY == mbH
  }

  private func sliceEnded(_ r: inout M4vBitReader) -> Bool {
    if mbY >= mbH || mbsLeft <= 0 { return true }
    if skipRun > 1 { return false }
    let bits = r.bitsLeft
    return bits <= 0 || (bits < 8 && r.peek(bits) == 0)
  }

  // MARK: - Macroblock headers

  private func setNeighbours() {
    let mb = mbY * mbW + mbX
    for i in 0..<12 { neighbours[i] = 0 }
    for i in Self.blockIndex { neighbours[i] = 1 }
    let distance = (mbX - resyncX) + (mbY - resyncY) * mbW
    if mbX > 0, distance > 0 {
      neighbours[5] = Int(kinds[mb - 1])
      neighbours[9] = neighbours[5]
    }
    if distance >= mbW {
      neighbours[2] = Int(kinds[mb - mbW])
      neighbours[3] = neighbours[2]
    }
    if mbX + 1 < mbW, distance >= mbW - 1 { neighbours[4] = Int(kinds[mb - mbW + 1]) }
    if mbX > 0, distance > mbW { neighbours[1] = Int(kinds[mb - mbW - 1]) }
  }

  /// The index of the current macroblock's first 4×4 mode.
  private var modeBase: Int { 4 * modeStride + 4 * mbX + 4 }

  private func fillModes(_ v: Int8) {
    let base = modeBase
    for j in 0..<4 { for i in 0..<4 { modes[base + j * modeStride + i] = v } }
  }

  private func decodeIntraMacroblock(_ r: inout M4vBitReader) -> Bool {
    let mb = mbY * mbW + mbX
    setNeighbours()
    is16 = r.read(1) == 1
    if is16 {
      kinds[mb] = Self.intra16 | Self.separateDc
      types[mb] = UInt8(T.intra16)
      fillModes(Int8(r.read(2)))
      lumaTable = 2
    } else {
      if !isVersion3 { r.skip(1) } // a quantiser change flag; the quantiser stays the slice's
      kinds[mb] = Self.intra4
      types[mb] = UInt8(T.intra)
      guard readModes(&r) else { return false }
      lumaTable = 1
    }
    chromaTable = 0
    codes = RealVideo34CodeSet.choose(quant: slice.quant, modifier: slice.codeSet, inter: false)
    guard let cbp = readCodedPattern(&r, table: is16 ? 1 : 0) else { return false }
    cbpLuma[mb] = UInt16(cbp & 0xFFFF)
    cbpChroma[mb] = UInt8((cbp >> 16) & 0xFF)
    deblockMask[mb] = 0xFFFF
    quants[mb] = UInt8(slice.quant)
    if is16 { return intra16(&r, cbp: cbp) }
    return intra4(&r, cbp: cbp)
  }

  private func decodeInterMacroblock(_ r: inout M4vBitReader) -> Bool {
    let mb = mbY * mbW + mbX
    setNeighbours()
    guard let type = readMacroblockType(&r) else { return false }
    kinds[mb] = Self.typeKinds[type]
    var stored = type
    if type == T.skip { stored = pictureType == 2 ? T.p16x16 : T.bDirect }
    types[mb] = UInt8(stored)
    is16 = kinds[mb] & Self.intra16 != 0
    guard motion(&r, type: type) else { return false }
    var cbp = 0
    if type == T.skip {
      fillModes(0)
    } else {
      chromaTable = 1
      lumaTable = 0
      if kinds[mb] & Self.intra != 0 {
        if is16 {
          fillModes(Int8(r.read(2)))
          lumaTable = 2
        } else {
          guard readModes(&r) else { return false }
          lumaTable = 1
        }
        chromaTable = 0
        codes = RealVideo34CodeSet.choose(quant: slice.quant, modifier: slice.codeSet, inter: false)
      } else {
        fillModes(0)
        codes = RealVideo34CodeSet.choose(quant: slice.quant, modifier: slice.codeSet, inter: true)
        if type == T.pMix {
          is16 = true
          chromaTable = 1
          lumaTable = 2
          codes = RealVideo34CodeSet.choose(quant: slice.quant, modifier: slice.codeSet, inter: false)
        }
      }
      guard let c = readCodedPattern(&r, table: is16 ? 1 : 0) else { return false }
      cbp = c
    }
    cbpLuma[mb] = UInt16(cbp & 0xFFFF)
    cbpChroma[mb] = UInt8((cbp >> 16) & 0xFF)
    deblockMask[mb] = motionEdges() | cbpLuma[mb]
    quants[mb] = UInt8(slice.quant)
    if kinds[mb] & Self.intra != 0 { return is16 ? intra16(&r, cbp: cbp) : intra4(&r, cbp: cbp) }
    return interResidual(&r, cbp: cbp)
  }

  private func readMacroblockType(_ r: inout M4vBitReader) -> Int? {
    if isVersion3 {
      guard var code = r.interleavedGolomb(), code <= 11 else { return nil }
      if code > 5 { code -= 6 } // a quantiser change: the slice's quantiser stays
      let p = [T.skip, T.p16x16, T.p8x8, -1, T.intra, T.intra16]
      let b = [T.skip, T.bDirect, T.bForward, T.bBackward, T.intra, T.intra16]
      let type = pictureType == 3 ? b[code] : p[code]
      return type < 0 ? nil : type
    }
    if skipRun == 0 {
      guard let run = r.interleavedGolomb(), run + 1 <= mbCount else { return nil }
      skipRun = run + 1
    }
    skipRun -= 1
    if skipRun > 0 { return T.skip }
    // The most common type among the neighbours picks the code table.
    let mb = mbY * mbW + mbX
    var previous = 0
    if neighbours[2] != 0 {
      var counts = [Int](repeating: 0, count: 12)
      if neighbours[5] != 0 { counts[Int(types[mb - 1])] += 1 }
      counts[Int(types[mb - mbW])] += 1
      if neighbours[4] != 0 { counts[Int(types[mb - mbW + 1])] += 1 }
      if neighbours[1] != 0 { counts[Int(types[mb - mbW - 1])] += 1 }
      var best = 0
      for i in 0..<12 where counts[i] > best {
        best = counts[i]
        previous = i
        if best > 1 { break }
      }
    } else if neighbours[5] != 0 {
      previous = Int(types[mb - 1])
    }
    let table: RealVideo34Code
    if pictureType == 2 {
      table = RealVideo40Codes.pTypes[Int(RealVideo34Tables.rv40PTypeContext[previous])]
    } else {
      table = RealVideo40Codes.bTypes[Int(RealVideo34Tables.rv40BTypeContext[previous])]
    }
    guard var q = table.read(&r) else { return nil }
    if q == 255 {
      // A quantiser change: the type follows; the slice's quantiser stays.
      guard let again = table.read(&r), again != 255 else { return nil }
      q = again
    }
    return q < 12 ? q : nil
  }

  /// The 4×4 intra modes of the macroblock.
  private func readModes(_ r: inout M4vBitReader) -> Bool {
    let base = modeBase, s = modeStride
    if isVersion3 {
      for row in 0..<4 {
        for pair in 0..<2 {
          guard let golomb = r.interleavedGolomb(), golomb <= 80 else { return false }
          let code = golomb << 1
          for k in 0..<2 {
            let at = base + row * s + pair * 2 + k
            let above = Int(modes[at - s]) + 1, left = Int(modes[at - 1]) + 1
            let mode = RealVideo34Tables.rv30ModeFromContext[above * 90 + left * 9 + Int(RealVideo34Tables.rv30ModeCode[code + k])]
            guard mode != 9 else { return false }
            modes[at] = Int8(mode)
          }
        }
      }
      return true
    }
    for row in 0..<4 {
      let rowBase = base + row * s
      if row == 0 && firstSliceLine {
        guard let pattern = RealVideo40Codes.topModes.read(&r) else { return false }
        modes[rowBase] = Int8((pattern >> 2) & 2)
        modes[rowBase + 1] = Int8((pattern >> 1) & 2)
        modes[rowBase + 2] = Int8(pattern & 2)
        modes[rowBase + 3] = Int8((pattern << 1) & 2)
        continue
      }
      var j = 0
      while j < 4 {
        let at = rowBase + j
        let a = Int(modes[at - s + 1]), b = Int(modes[at - s]), c = Int(modes[at - 1])
        let key = a + b * 16 + c * 256
        if j < 3, let k = RealVideo34Tables.rv40ModePatterns.firstIndex(of: key) {
          guard let pair = RealVideo40Codes.pairModes[k].read(&r) else { return false }
          modes[at] = Int8(pair >> 4)
          modes[at + 1] = Int8(pair & 0xF)
          j += 2
          continue
        }
        var v = 0
        if b != -1 && c != -1 {
          guard let table = RealVideo40Codes.singleModes[b + c * 10], let m = table.read(&r) else { return false }
          v = m
        } else {
          switch c {
          case -1: if b < 2 { v = Int(r.read(1) ^ 1) }
          case 0, 2: v = Int(r.read(1) ^ 1) << 1
          default: break
          }
        }
        modes[at] = Int8(v)
        j += 1
      }
    }
    return true
  }

  /// The coded block pattern: luma 4×4 blocks in bits 0…15, chroma in 16…23.
  private func readCodedPattern(_ r: inout M4vBitReader, table: Int) -> Int? {
    guard table < codes.pattern.count, let code = codes.pattern[table].read(&r) else { return nil }
    let pattern = code & 0xF
    let fields = code >> 4
    let ones = [0, 0, 0, 1, 0, 1, 1, 2, 0, 1, 1, 2, 1, 2, 2, 3][pattern]
    var cbp = 0
    let shifts = [0, 2, 8, 10]
    var mask = 8, k = 0
    while mask > 0 {
      if pattern & mask != 0 {
        guard let v = codes.groups[table][ones].read(&r) else { return nil }
        cbp |= v << shifts[k]
      }
      mask >>= 1
      k += 1
    }
    for i in 0..<4 {
      let t = (fields >> (6 - 2 * i)) & 3
      if t == 1 { cbp |= (r.read(1) == 1 ? 0x010000 : 0x100000) << i }
      if t == 2 { cbp |= 0x110000 << i }
    }
    return cbp
  }

  // MARK: - Coefficients

  /// One coefficient of a 2×2 group: [level] from the group code, [escape] the value that sends
  /// it to the coefficient code.
  @inline(__always)
  private func coefficient(_ r: inout M4vBitReader, _ at: Int, _ level: Int, _ escape: Int, _ q: Int) -> Bool {
    guard level != 0 else { return true }
    var v = level
    if v == escape {
      guard var c = codes.coefficient.read(&r) else { return false }
      if c > 23 {
        c -= 23
        c = 22 + ((1 << c) | r.read(c))
      }
      v = c + escape
    }
    if r.read(1) == 1 { v = -v }
    coefficients[at] = Int16(truncatingIfNeeded: (v * q + 8) >> 4)
    return true
  }

  /// A 2×2 group at [base] (raster index in the 4×4 block); [swapped]: its second and third
  /// coefficients come in the other order.
  @inline(__always)
  private func group(_ r: inout M4vBitReader, _ base: Int, _ flags: Int, swapped: Bool, _ q: Int) -> Bool {
    coefficient(&r, base, flags >> 6, 3, q)
      && coefficient(&r, base + (swapped ? 4 : 1), (flags >> 4) & 3, 2, q)
      && coefficient(&r, base + (swapped ? 1 : 4), (flags >> 2) & 3, 2, q)
      && coefficient(&r, base + 5, flags & 3, 2, q)
  }

  /// Reads a 4×4 block into [coefficients] (cleared before); whether it has more than its DC, or
  /// nil on bad bits.
  private func readBlock(_ r: inout M4vBitReader, first: Int, other: Int, qDc: Int, qAc1: Int, qAc2: Int) -> Bool? {
    guard first < codes.first.count, var flags = codes.first[first].read(&r) else { return nil }
    let pattern = flags & 7
    flags >>= 3
    if flags & 0x3F != 0 {
      guard coefficient(&r, 0, flags >> 6, 3, qDc), coefficient(&r, 1, (flags >> 4) & 3, 2, qAc1),
            coefficient(&r, 4, (flags >> 2) & 3, 2, qAc1), coefficient(&r, 5, flags & 3, 2, qAc2) else { return nil }
    } else {
      guard coefficient(&r, 0, flags >> 6, 3, qDc) else { return nil }
      if pattern == 0 { return false }
    }
    if pattern & 4 != 0 {
      guard let f = codes.second[other].read(&r), group(&r, 2, f, swapped: false, qAc2) else { return nil }
    }
    if pattern & 2 != 0 {
      guard let f = codes.second[other].read(&r), group(&r, 8, f, swapped: true, qAc2) else { return nil }
    }
    if pattern & 1 != 0 {
      guard let f = codes.third[other].read(&r), group(&r, 10, f, swapped: false, qAc2) else { return nil }
    }
    return true
  }

  private func clearCoefficients() { for k in 0..<16 { coefficients[k] = 0 } }

  /// Decodes a block and adds it to the samples at [dst].
  private func residualBlock(_ r: inout M4vBitReader, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, first: Int,
                             other: Int, qDc: Int, qAc: Int) -> Bool {
    clearCoefficients()
    guard let hasAc = readBlock(&r, first: first, other: other, qDc: qDc, qAc1: qAc, qAc2: qAc) else { return false }
    if hasAc {
      RealVideo34Dsp.addTransform(dst, stride, coefficients)
    } else {
      RealVideo34Dsp.addDc(dst, stride, Int(coefficients[0]))
    }
    return true
  }

  private var lumaQuant: Int { Int(RealVideo34Tables.quantScale[slice.quant]) }
  private var chromaDcQuant: Int { Int(RealVideo34Tables.quantScale[Int(RealVideo34Tables.chromaQuant[32 + slice.quant])]) }
  private var chromaAcQuant: Int { Int(RealVideo34Tables.quantScale[Int(RealVideo34Tables.chromaQuant[slice.quant])]) }

  private func lumaDcQuant(intra: Bool) -> Int {
    let index = isVersion3 ? Int(RealVideo34Tables.rv30LumaDcQuant[slice.quant])
      : Int(RealVideo34Tables.rv40LumaDcQuant[(intra ? 0 : 32) + slice.quant])
    return Int(RealVideo34Tables.quantScale[index])
  }

  // MARK: - Intra reconstruction

  private func intra4(_ r: inout M4vBitReader, cbp code: Int) -> Bool {
    guard let frame = work else { return false }
    var cbp = code
    var avail = [Bool](repeating: false, count: 48)
    if neighbours[1] != 0 { avail[0] = true }
    if neighbours[2] != 0 { avail[1] = true; avail[2] = true }
    if neighbours[3] != 0 { avail[3] = true; avail[4] = true }
    if neighbours[4] != 0 { avail[5] = true }
    if neighbours[5] != 0 { avail[8] = true; avail[16] = true }
    if neighbours[9] != 0 { avail[24] = true; avail[32] = true }
    let s = frame.y.stride
    let base = modeBase
    let q = lumaQuant
    for j in 0..<4 {
      for i in 0..<4 {
        let idx = 9 + j * 8 + i
        let dst = frame.y.pointer(mbX * 16 + 4 * i, mbY * 16 + 4 * j)
        RealVideo34Dsp.predict4(dst, s, Int(modes[base + j * modeStride + i]), up: avail[idx - 8], left: avail[idx - 1],
                                down: avail[idx + 7], right: avail[idx - 7])
        avail[idx] = true
        if cbp & 1 != 0 {
          guard residualBlock(&r, dst, s, first: lumaTable, other: 0, qDc: q, qAc: q) else { return false }
        }
        cbp >>= 1
      }
    }
    let qDc = chromaDcQuant, qAc = chromaAcQuant
    for plane in [frame.cb, frame.cr] {
      let cs = plane.stride
      var cache = neighbours
      for i in Self.blockIndex { cache[i] = 0 }
      for j in 0..<2 {
        for i in 0..<2 {
          let at = 6 + j * 4 + i
          let mode = Int(modes[base + i * 2 + j * 2 * modeStride])
          let dst = plane.pointer(mbX * 8 + 4 * i, mbY * 8 + 4 * j)
          RealVideo34Dsp.predict4(dst, cs, mode, up: cache[at - 4] != 0, left: cache[at - 1] != 0, down: i == 0 && j == 0,
                                  right: cache[at - 3] != 0)
          cache[at] = 1
          if cbp & 1 != 0 {
            guard residualBlock(&r, dst, cs, first: chromaTable, other: 1, qDc: qDc, qAc: qAc) else { return false }
          }
          cbp >>= 1
        }
      }
    }
    return true
  }

  private func intra16(_ r: inout M4vBitReader, cbp code: Int) -> Bool {
    guard let frame = work else { return false }
    let s = frame.y.stride
    let up = neighbours[2] != 0, left = neighbours[5] != 0
    let mode = Int(modes[modeBase])
    RealVideo34Dsp.predictBlock(frame.y.pointer(mbX * 16, mbY * 16), s, size: 16, mode: mode, up: up, left: left)
    guard lumaWithDcBlock(&r, cbp: code, dcQuant: lumaDcQuant(intra: true)) else { return false }
    var cbp = code >> 16
    let qDc = chromaDcQuant, qAc = chromaAcQuant
    for plane in [frame.cb, frame.cr] {
      RealVideo34Dsp.predictBlock(plane.pointer(mbX * 8, mbY * 8), plane.stride, size: 8, mode: mode, up: up, left: left)
      for i in 0..<4 {
        if cbp & 1 != 0 {
          let dst = plane.pointer(mbX * 8 + (i & 1) * 4, mbY * 8 + (i >> 1) * 4)
          guard residualBlock(&r, dst, plane.stride, first: chromaTable, other: 1, qDc: qDc, qAc: qAc) else { return false }
        }
        cbp >>= 1
      }
    }
    return true
  }

  /// Luma of a macroblock with a separate DC block: the DCs transformed first, then each 4×4
  /// block's other coefficients around its DC.
  private func lumaWithDcBlock(_ r: inout M4vBitReader, cbp code: Int, dcQuant: Int) -> Bool {
    guard let frame = work else { return false }
    let s = frame.y.stride, q = lumaQuant
    for k in 0..<16 { coefficients[k] = 0 }
    guard let full = readBlock(&r, first: 3, other: 0, qDc: dcQuant, qAc1: dcQuant, qAc2: q) else { return false }
    for k in 0..<16 { dcBlock[k] = coefficients[k] }
    if full { RealVideo34Dsp.dcBlockTransform(dcBlock) } else { RealVideo34Dsp.dcBlockDcOnly(dcBlock) }
    var cbp = code
    for j in 0..<4 {
      for i in 0..<4 {
        let dc = Int(dcBlock[i + j * 4])
        let dst = frame.y.pointer(mbX * 16 + 4 * i, mbY * 16 + 4 * j)
        var hasAc = false
        if cbp & 1 != 0 {
          clearCoefficients()
          guard let h = readBlock(&r, first: lumaTable, other: 0, qDc: q, qAc1: q, qAc2: q) else { return false }
          hasAc = h
        }
        if hasAc {
          coefficients[0] = Int16(truncatingIfNeeded: dc)
          RealVideo34Dsp.addTransform(dst, s, coefficients)
        } else {
          RealVideo34Dsp.addDc(dst, s, dc)
        }
        cbp >>= 1
      }
    }
    return true
  }

  private func interResidual(_ r: inout M4vBitReader, cbp code: Int) -> Bool {
    guard let frame = work else { return false }
    let s = frame.y.stride
    var cbp = code
    if is16 {
      guard lumaWithDcBlock(&r, cbp: cbp, dcQuant: lumaDcQuant(intra: false)) else { return false }
      cbp >>= 16
      codes = RealVideo34CodeSet.choose(quant: slice.quant, modifier: slice.codeSet, inter: true)
    } else {
      let q = lumaQuant
      for j in 0..<4 {
        for i in 0..<4 {
          if cbp & 1 != 0 {
            let dst = frame.y.pointer(mbX * 16 + 4 * i, mbY * 16 + 4 * j)
            guard residualBlock(&r, dst, s, first: lumaTable, other: 0, qDc: q, qAc: q) else { return false }
          }
          cbp >>= 1
        }
      }
    }
    let qDc = chromaDcQuant, qAc = chromaAcQuant
    for plane in [frame.cb, frame.cr] {
      for i in 0..<4 {
        if cbp & 1 != 0 {
          let dst = plane.pointer(mbX * 8 + (i & 1) * 4, mbY * 8 + (i >> 1) * 4)
          guard residualBlock(&r, dst, plane.stride, first: chromaTable, other: 1, qDc: qDc, qAc: qAc) else { return false }
        }
        cbp >>= 1
      }
    }
    return true
  }

  // MARK: - Motion vectors

  private func grid(_ k: Int) -> Int { (2 * mbY + (k >> 1) + 1) * gridStride + 2 * mbX + (k & 1) + 1 }

  private func zeroVectors(_ dir: Int) {
    for k in 0..<4 { vectors[dir][grid(k)] = .zero }
  }

  @inline(__always)
  private func median(_ a: Int32, _ b: Int32, _ c: Int32) -> Int32 { max(min(a, b), min(max(a, b), c)) }

  /// P-picture prediction of the partition starting at 8×8 block [sub], plus difference [d].
  private func predictP(type: Int, sub: Int, d: Int) {
    let pos = grid(sub)
    let a0 = Self.blockIndex[sub]
    var cOffset = Self.partWidth[type]
    if sub == 3 { cOffset = -1 }
    let v = vectors[0]
    let a = neighbours[a0 - 1] != 0 ? v[pos - 1] : .zero
    let b = neighbours[a0 - 4] != 0 ? v[pos - gridStride] : a
    let c: SIMD2<Int32>
    if neighbours[a0 + cOffset - 4] == 0 {
      if neighbours[a0 - 4] != 0, neighbours[a0 - 1] != 0 || isVersion3 {
        c = v[pos - gridStride - 1]
      } else {
        c = a
      }
    } else {
      c = v[pos - gridStride + cOffset]
    }
    let m = SIMD2(median(a.x, b.x, c.x), median(a.y, b.y, c.y)) &+ dmv[d]
    for j in 0..<Self.partHeight[type] {
      for i in 0..<Self.partWidth[type] { vectors[0][pos + i + j * gridStride] = m }
    }
  }

  /// RealVideo 4.0 B-picture prediction in direction [dir].
  private func predictB(type: Int, dir: Int) {
    let mb = mbY * mbW + mbX
    let pos = grid(0)
    let mask = dir == 1 ? Int(Self.backward) : Int(Self.forward)
    let current = Int(kinds[mb])
    let v = vectors[dir]
    var a = SIMD2<Int32>.zero, b = SIMD2<Int32>.zero, c = SIMD2<Int32>.zero
    var have = 0
    if neighbours[5] & current & mask != 0 {
      a = v[pos - 1]
      have += 1
    }
    if neighbours[2] & current & mask != 0 {
      b = v[pos - gridStride]
      have += 1
    }
    if neighbours[2] != 0, neighbours[4] & current & mask != 0 {
      c = v[pos - gridStride + 2]
      have += 1
    } else if mbX + 1 == mbW, neighbours[1] & current & mask != 0 {
      c = v[pos - gridStride - 1]
      have += 1
    }
    var m: SIMD2<Int32>
    if have != 3 {
      m = a &+ b &+ c
      if have == 2 { m = SIMD2(m.x / 2, m.y / 2) }
    } else {
      m = SIMD2(median(a.x, b.x, c.x), median(a.y, b.y, c.y))
    }
    m &+= dmv[dir]
    for j in 0..<2 { for i in 0..<2 { vectors[dir][pos + i + j * gridStride] = m } }
    if type == T.bForward || type == T.bBackward { zeroVectors(1 - dir) }
  }

  /// RealVideo 3.0 B-picture prediction (forward or backward): one vector for both directions.
  private func predictVersion3B() {
    let pos = grid(0)
    let v = vectors[0]
    let a = neighbours[5] != 0 ? v[pos - 1] : .zero
    let b = neighbours[2] != 0 ? v[pos - gridStride] : a
    let c: SIMD2<Int32>
    if neighbours[4] == 0 {
      c = neighbours[2] != 0 && neighbours[5] != 0 ? v[pos - gridStride - 1] : a
    } else {
      c = v[pos - gridStride + 2]
    }
    let m = SIMD2(median(a.x, b.x, c.x), median(a.y, b.y, c.y)) &+ dmv[0]
    for d in 0..<2 { for j in 0..<2 { for i in 0..<2 { vectors[d][pos + i + j * gridStride] = m } } }
  }

  /// Reads the vector differences, builds the vectors and predicts the macroblock.
  private func motion(_ r: inout M4vBitReader, type: Int) -> Bool {
    for i in 0..<4 { dmv[i] = .zero }
    for i in 0..<Self.vectorCount[type] {
      guard let x = r.interleavedSignedGolomb(), let y = r.interleavedSignedGolomb() else { return false }
      dmv[i] = SIMD2(Int32(clamping: x), Int32(clamping: y))
    }
    switch type {
    case T.intra, T.intra16:
      zeroVectors(0)
    case T.skip where pictureType == 2:
      zeroVectors(0)
      compensate(xoff: 0, yoff: 0, sub: 0, w: 2, h: 2, dir: 0, weighted: false, average: false)
    case T.skip, T.bDirect:
      direct()
    case T.p16x16, T.pMix:
      predictP(type: type, sub: 0, d: 0)
      compensate(xoff: 0, yoff: 0, sub: 0, w: 2, h: 2, dir: 0, weighted: false, average: false)
    case T.bForward, T.bBackward:
      let dir = type == T.bBackward ? 1 : 0
      dmv[1] = dmv[0]
      if isVersion3 { predictVersion3B() } else { predictB(type: type, dir: dir) }
      compensate(xoff: 0, yoff: 0, sub: 0, w: 2, h: 2, dir: dir, weighted: false, average: false)
    case T.p16x8:
      predictP(type: type, sub: 0, d: 0)
      predictP(type: type, sub: 2, d: 1)
      compensate(xoff: 0, yoff: 0, sub: 0, w: 2, h: 1, dir: 0, weighted: false, average: false)
      compensate(xoff: 0, yoff: 8, sub: 2, w: 2, h: 1, dir: 0, weighted: false, average: false)
    case T.p8x16:
      predictP(type: type, sub: 0, d: 0)
      predictP(type: type, sub: 1, d: 1)
      compensate(xoff: 0, yoff: 0, sub: 0, w: 1, h: 2, dir: 0, weighted: false, average: false)
      compensate(xoff: 8, yoff: 0, sub: 1, w: 1, h: 2, dir: 0, weighted: false, average: false)
    case T.bBidirectional:
      predictB(type: type, dir: 0)
      predictB(type: type, dir: 1)
      bothDirections(whole: true, blendAllowed: false)
    case T.p8x8:
      for i in 0..<4 {
        predictP(type: type, sub: i, d: i)
        compensate(xoff: (i & 1) << 3, yoff: (i & 2) << 2, sub: i, w: 1, h: 1, dir: 0, weighted: false, average: false)
      }
    default:
      return false
    }
    return true
  }

  /// Direct mode: the next reference's vectors scaled by the distances, both directions.
  private func direct() {
    let mb = mbY * mbW + mbX
    let colocated = nextKinds[mb]
    if colocated & (Self.intra | Self.skip) != 0 {
      zeroVectors(0)
      zeroVectors(1)
    } else {
      for k in 0..<4 {
        let v = nextVectors[grid(k)]
        func scale(_ x: Int32, _ mul: Int) -> Int32 { Int32(truncatingIfNeeded: (Int(x) * mul + 0x2000) >> 14) }
        vectors[0][grid(k)] = SIMD2(scale(v.x, mvWeight1), scale(v.y, mvWeight1))
        vectors[1][grid(k)] = SIMD2(scale(v.x, -mvWeight2), scale(v.y, -mvWeight2))
      }
    }
    bothDirections(whole: colocated & (Self.wide | Self.tall | Self.quarters) == 0, blendAllowed: true)
    zeroVectors(0)
  }

  /// Forward then backward prediction, averaged (or blended by distance in RealVideo 4.0).
  private func bothDirections(whole: Bool, blendAllowed: Bool) {
    let weighted = !isVersion3 && blendAllowed && weight1 != 8192
    if whole {
      compensate(xoff: 0, yoff: 0, sub: 0, w: 2, h: 2, dir: 0, weighted: weighted, average: false)
      compensate(xoff: 0, yoff: 0, sub: 0, w: 2, h: 2, dir: 1, weighted: weighted, average: !weighted)
    } else {
      for j in 0..<2 {
        for i in 0..<2 {
          compensate(xoff: i * 8, yoff: j * 8, sub: i + 2 * j, w: 1, h: 1, dir: 0, weighted: weighted, average: false)
          compensate(xoff: i * 8, yoff: j * 8, sub: i + 2 * j, w: 1, h: 1, dir: 1, weighted: weighted, average: !weighted)
        }
      }
    }
    if weighted { blend() }
  }

  private func blend() {
    guard let frame = work else { return }
    let ys = frame.y.stride, cs = frame.cb.stride
    RealVideo34Dsp.blend(frame.y.pointer(mbX * 16, mbY * 16), blendBuffers[0], blendBuffers[1], ys, size: 16,
                         w1: weight1, w2: weight2, scaled: scaledWeight)
    RealVideo34Dsp.blend(frame.cb.pointer(mbX * 8, mbY * 8), blendBuffers[2], blendBuffers[4], cs, size: 8,
                         w1: weight1, w2: weight2, scaled: scaledWeight)
    RealVideo34Dsp.blend(frame.cr.pointer(mbX * 8, mbY * 8), blendBuffers[3], blendBuffers[5], cs, size: 8,
                         w1: weight1, w2: weight2, scaled: scaledWeight)
  }

  /// The reference a direction predicts from.
  private func reference(_ dir: Int) -> M4vFrame? { pictureType == 3 && dir == 0 ? past : next }

  /// A source pointer for a [w] × [h] block at (x, y) of [plane] with [margin] samples readable
  /// around it: the plane itself, or (beyond its border) a copy with the edges replicated.
  private func source(_ plane: M4vPlane, _ x: Int, _ y: Int, w: Int, h: Int, into buffer: UnsafeMutablePointer<UInt8>)
    -> UnsafePointer<UInt8> {
    let margin = 3
    if x - margin >= -plane.border, y - margin >= -plane.border, x + w + margin <= plane.width + plane.border,
       y + h + margin <= plane.height + plane.border {
      return UnsafePointer(plane.pointer(x, y))
    }
    // Replicates the picture edge (the plane extends from its full macroblock area).
    let s = plane.stride
    for row in 0..<(h + 2 * margin) {
      let sy = max(0, min(plane.height - 1, y - margin + row))
      for col in 0..<(w + 2 * margin) {
        let sx = max(0, min(plane.width - 1, x - margin + col))
        buffer[row * s + col] = plane.pointer(sx, sy).pointee
      }
    }
    return UnsafePointer(buffer + margin * s + margin)
  }

  /// Motion compensation of a partition of [w] × [h] 8×8 blocks at ([xoff], [yoff]) in the
  /// macroblock with the vector of block [sub].
  private func compensate(xoff: Int, yoff: Int, sub: Int, w: Int, h: Int, dir: Int, weighted: Bool, average: Bool) {
    guard let frame = work, let ref = reference(dir), let edge = edgeBuffer else { return }
    let v = vectors[dir][grid(sub)]
    let mvx = Int(v.x), mvy = Int(v.y)
    var mx: Int, my: Int, lx: Int, ly: Int, umx: Int, umy: Int, uvx: Int, uvy: Int
    if isVersion3 {
      // Thirds of a sample; chroma at half the vector, in eighths 0, 3 or 5.
      mx = Self.floorDiv(mvx, 3)
      my = Self.floorDiv(mvy, 3)
      lx = mvx - 3 * mx
      ly = mvy - 3 * my
      let cx = mvx / 2, cy = mvy / 2
      umx = Self.floorDiv(cx, 3)
      umy = Self.floorDiv(cy, 3)
      uvx = [0, 3, 5][cx - 3 * umx]
      uvy = [0, 3, 5][cy - 3 * umy]
    } else {
      mx = mvx >> 2
      my = mvy >> 2
      lx = mvx & 3
      ly = mvy & 3
      let cx = mvx / 2, cy = mvy / 2
      umx = cx >> 2
      umy = cy >> 2
      uvx = (cx & 3) << 1
      uvy = (cy & 3) << 1
      if uvx == 6 && uvy == 6 {
        uvx = 4
        uvy = 4
      }
    }
    let ys = frame.y.stride, cs = frame.cb.stride
    let bw = w * 8, bh = h * 8
    let srcX = mbX * 16 + xoff + mx, srcY = mbY * 16 + yoff + my
    let lumaDst = weighted ? blendBuffers[dir] + xoff + yoff * ys : frame.y.pointer(mbX * 16 + xoff, mbY * 16 + yoff)
    let src = source(ref.y, srcX, srcY, w: bw, h: bh, into: edge)
    if isVersion3 {
      RealVideo34Dsp.lumaThird(lumaDst, src, ys, w: bw, h: bh, tx: lx, ty: ly, average: average)
    } else {
      RealVideo34Dsp.lumaQuarter(lumaDst, src, ys, w: bw, h: bh, qx: lx, qy: ly, average: average, scratch: scratch)
    }
    let cw = w * 4, ch = h * 4
    let cX = mbX * 8 + (xoff >> 1) + umx, cY = mbY * 8 + (yoff >> 1) + umy
    let bias = isVersion3 ? 32 : Int(RealVideo34Tables.rv40ChromaBias[(uvy >> 1) * 4 + (uvx >> 1)])
    for (k, (plane, out)) in [(ref.cb, frame.cb), (ref.cr, frame.cr)].enumerated() {
      let dst = weighted ? blendBuffers[2 + 2 * dir + k] + (xoff >> 1) + (yoff >> 1) * cs
        : out.pointer(mbX * 8 + (xoff >> 1), mbY * 8 + (yoff >> 1))
      let csrc = source(plane, cX, cY, w: cw, h: ch, into: edge)
      RealVideo34Dsp.chroma(dst, csrc, cs, w: cw, h: ch, x: uvx, y: uvy, bias: bias, average: average)
    }
  }

  @inline(__always)
  private static func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }

  /// Which luma 4×4 edges border a vector change of more than 3 (in the format's units).
  private func motionEdges() -> UInt16 {
    var h = 0, v = 0
    let vec = vectors[0]
    for j in 0..<2 {
      for i in 0..<2 {
        let pos = grid(i + 2 * j)
        func far(_ other: Int) -> Bool {
          let d = vec[pos] &- vec[other]
          return d.x < -3 || d.x > 3 || d.y < -3 || d.y > 3
        }
        if far(pos - 1) { v |= 0x11 << (8 * j + i * 2) }
        if (j > 0 || mbY > 0) && far(pos - gridStride) { h |= 0x03 << (8 * j + i * 2) }
      }
    }
    if firstSliceLine { h &= ~0x000F }
    if mbX == 0 { v &= ~0x1111 }
    if isVersion3 {
      // Both blocks beside an edge are filtered: mark the neighbours' sides too.
      v |= (v & 0x4444) >> 1
      h |= (h & 0x0F00) >> 4
      let mb = mbY * mbW + mbX
      if mbX > 0 { deblockMask[mb - 1] |= UInt16(truncatingIfNeeded: (v & 0x1111) << 3) }
      if !firstSliceLine { deblockMask[mb - mbW] |= UInt16(truncatingIfNeeded: (h & 0xF) << 12) }
    }
    return UInt16(truncatingIfNeeded: h | v)
  }

  // MARK: - Deblocking

  /// Filters macroblock row [row] (after the row below it is decoded).
  private func deblockRow(_ row: Int) {
    guard row >= 0, row < mbH, let frame = work else { return }
    if isVersion3 { deblockVersion3(row, frame) } else { deblockVersion4(row, frame) }
  }

  private func deblockVersion3(_ row: Int, _ frame: M4vFrame) {
    let ys = frame.y.stride, cs = frame.cb.stride
    for x in 0..<mbW {
      let mb = row * mbW + x
      if kinds[mb] & (Self.intra | Self.separateDc) != 0 { deblockMask[mb] = 0xFFFF }
      if kinds[mb] & Self.intra != 0 { cbpChroma[mb] = 0xFF }
    }
    func limit(_ mb: Int) -> Int { Int(RealVideo34Tables.rv30FilterLimit[Int(quants[mb])]) }
    // Vertical edges first.
    for x in 0..<mbW {
      let mb = row * mbW + x
      let current = limit(mb), left = x > 0 ? limit(mb - 1) : 0
      for j in stride(from: 0, to: 16, by: 4) {
        for i in (x == 0 ? 1 : 0)..<4 {
          let ij = i + j
          var lim = 0
          if Int(deblockMask[mb]) & (1 << ij) != 0 {
            lim = current
          } else if i == 0, Int(deblockMask[mb - 1]) & (1 << (ij + 3)) != 0 {
            lim = left
          } else if i > 0, Int(deblockMask[mb]) & (1 << (ij - 1)) != 0 {
            lim = current
          }
          if lim > 0 { Self.lightFilter(frame.y.pointer(x * 16 + 4 * i, row * 16 + j), step: 1, along: ys, lim) }
        }
      }
      for (k, plane) in [frame.cb, frame.cr].enumerated() {
        let cur = (Int(cbpChroma[mb]) >> (4 * k)) & 0xF
        let leftCbp = x > 0 ? (Int(cbpChroma[mb - 1]) >> (4 * k)) & 0xF : 0
        for j in stride(from: 0, to: 8, by: 4) {
          for i in (x == 0 ? 1 : 0)..<2 {
            let ij = i + (j >> 1)
            var lim = 0
            if cur & (1 << ij) != 0 {
              lim = current
            } else if i == 0, leftCbp & (1 << (ij + 1)) != 0 {
              lim = left
            } else if i > 0, cur & (1 << (ij - 1)) != 0 {
              lim = current
            }
            if lim > 0 { Self.lightFilter(plane.pointer(x * 8 + 4 * i, row * 8 + j), step: 1, along: cs, lim) }
          }
        }
      }
    }
    // Then the horizontal edges.
    for x in 0..<mbW {
      let mb = row * mbW + x
      let current = limit(mb), top = row > 0 ? limit(mb - mbW) : 0
      for j in stride(from: row == 0 ? 4 : 0, to: 16, by: 4) {
        for i in 0..<4 {
          let ij = i + j
          var lim = 0
          if Int(deblockMask[mb]) & (1 << ij) != 0 {
            lim = current
          } else if j == 0, Int(deblockMask[mb - mbW]) & (1 << (ij + 12)) != 0 {
            lim = top
          } else if j > 0, Int(deblockMask[mb]) & (1 << (ij - 4)) != 0 {
            lim = current
          }
          if lim > 0 { Self.lightFilter(frame.y.pointer(x * 16 + 4 * i, row * 16 + j), step: ys, along: 1, lim) }
        }
      }
      for (k, plane) in [frame.cb, frame.cr].enumerated() {
        let cur = (Int(cbpChroma[mb]) >> (4 * k)) & 0xF
        let topCbp = row > 0 ? (Int(cbpChroma[mb - mbW]) >> (4 * k)) & 0xF : 0
        for j in stride(from: row == 0 ? 4 : 0, to: 8, by: 4) {
          for i in 0..<2 {
            let ij = i + (j >> 1)
            var lim = 0
            if Int(cbpChroma[mb]) & (1 << ij) != 0 {
              lim = current
            } else if j == 0, topCbp & (1 << (ij + 2)) != 0 {
              lim = top
            } else if j > 0, cur & (1 << (ij - 2)) != 0 {
              lim = current
            }
            if lim > 0 { Self.lightFilter(plane.pointer(x * 8 + 4 * i, row * 8 + j), step: cs, along: 1, lim) }
          }
        }
      }
    }
  }

  /// RealVideo 3.0's filter across one 4-sample edge: [p] is the first sample past the edge.
  private static func lightFilter(_ p: UnsafeMutablePointer<UInt8>, step: Int, along: Int, _ lim: Int) {
    var q = p
    for _ in 0..<4 {
      let diff = ((Int(q[-2 * step]) - Int(q[step])) - (Int(q[-step]) - Int(q[0])) * 4) >> 3
      let d = max(-lim, min(lim, diff))
      q[-step] = RealVideo34Dsp.clip(Int(q[-step]) + d)
      q[0] = RealVideo34Dsp.clip(Int(q[0]) - d)
      q += along
    }
  }

  private func deblockVersion4(_ row: Int, _ frame: M4vFrame) {
    for x in 0..<mbW {
      let mb = row * mbW + x
      if kinds[mb] & (Self.intra | Self.separateDc) != 0 {
        cbpLuma[mb] = 0xFFFF
        deblockMask[mb] = 0xFFFF
      }
      if kinds[mb] & Self.intra != 0 { cbpChroma[mb] = 0xFF }
    }
    let ys = frame.y.stride, cs = frame.cb.stride
    let small = width * height <= 176 * 144
    // Neighbour order: current, top, left, bottom.
    let offsets = [(0, 0), (0, -1), (-1, 0), (0, 1)]
    for x in 0..<mbW {
      let mb = row * mbW + x
      let q = Int(quants[mb])
      let alpha = Int(RealVideo34Tables.rv40Alpha[q]), beta = Int(RealVideo34Tables.rv40Beta[q])
      var betaY = beta * 3
      let betaC = beta * 3
      if small { betaY += beta }
      let exists = [true, row > 0, x > 0, row < mbH - 1]
      var masks = [Int](repeating: 0, count: 4), kind = [UInt16](repeating: 0, count: 4)
      var cbp = [Int](repeating: 0, count: 4), uv = [[Int]](repeating: [0, 0], count: 4)
      var strong = [Bool](repeating: false, count: 4), clip = [Int](repeating: 0, count: 4)
      for i in 0..<4 {
        if exists[i] {
          let n = mb + offsets[i].0 + offsets[i].1 * mbW
          masks[i] = Int(deblockMask[n])
          kind[i] = kinds[n]
          cbp[i] = Int(cbpLuma[n])
          uv[i] = [Int(cbpChroma[n]) & 0xF, Int(cbpChroma[n]) >> 4]
        } else {
          kind[i] = kind[0]
        }
        strong[i] = kind[i] & (Self.intra | Self.separateDc) != 0
        clip[i] = Int(RealVideo34Tables.rv40Clip[(strong[i] ? 2 : 1) * 32 + q])
      }
      let toDeblock = masks[0] | masks[3] << 16
      var hEdges = toDeblock | ((cbp[0] << 4) & ~0x000F) | ((cbp[1] & 0xF000) >> 12)
      var vEdges = toDeblock | ((cbp[0] << 1) & ~0x1111) | ((cbp[2] & 0x8888) >> 3)
      if x == 0 { vEdges &= ~0x1111 }
      if row == 0 { hEdges &= ~0x000F }
      if row == mbH - 1 || strong[0] || strong[3] { hEdges &= ~(0x000F << 16) }
      var cDeblock = [0, 0], cV = [0, 0], cH = [0, 0]
      for i in 0..<2 {
        cDeblock[i] = uv[3][i] << 4 | uv[0][i]
        cV[i] = cDeblock[i] | ((uv[0][i] << 1) & ~0x5) | ((uv[2][i] & 0xA) >> 1)
        cH[i] = cDeblock[i] | ((uv[1][i] & 0xC) >> 2) | (uv[0][i] << 2)
        if x == 0 { cV[i] &= ~0x5 }
        if row == 0 { cH[i] &= ~0x3 }
        if row == mbH - 1 || strong[0] || strong[3] { cH[i] &= ~(0x3 << 4) }
      }
      let edgeStrong = strong[0] || strong[2], topStrong = strong[0] || strong[1]
      for j in stride(from: 0, to: 16, by: 4) {
        for i in 0..<4 {
          let ij = i + j
          let p = frame.y.pointer(x * 16 + 4 * i, row * 16 + j)
          let clipCur = toDeblock & (1 << ij) != 0 ? clip[0] : 0
          let dither = j > 0 ? ij : i * 4
          if hEdges & (0x10 << ij) != 0 {
            Self.adaptiveFilter(p + 4 * ys, ys, dither: dither, limQ1: toDeblock & (0x10 << ij) != 0 ? clip[0] : 0,
                                limP1: clipCur, alpha: alpha, beta: beta, beta2: betaY, chroma: false, edge: false,
                                vertical: false)
          }
          if vEdges & (1 << ij) != 0, i > 0 || !edgeStrong {
            let clipLeft = i == 0 ? (masks[2] & (8 << j) != 0 ? clip[2] : 0) : (toDeblock & (1 << (ij - 1)) != 0 ? clip[0] : 0)
            Self.adaptiveFilter(p, ys, dither: dither, limQ1: clipCur, limP1: clipLeft, alpha: alpha, beta: beta,
                                beta2: betaY, chroma: false, edge: false, vertical: true)
          }
          if j == 0, hEdges & (1 << i) != 0, topStrong {
            Self.adaptiveFilter(p, ys, dither: dither, limQ1: clipCur, limP1: masks[1] & (0x1000 << i) != 0 ? clip[1] : 0,
                                alpha: alpha, beta: beta, beta2: betaY, chroma: false, edge: true, vertical: false)
          }
          if vEdges & (1 << ij) != 0, i == 0, edgeStrong {
            let clipLeft = masks[2] & (8 << j) != 0 ? clip[2] : 0
            Self.adaptiveFilter(p, ys, dither: dither, limQ1: clipCur, limP1: clipLeft, alpha: alpha, beta: beta,
                                beta2: betaY, chroma: false, edge: true, vertical: true)
          }
        }
      }
      for (k, plane) in [frame.cb, frame.cr].enumerated() {
        for j in 0..<2 {
          for i in 0..<2 {
            let ij = i + j * 2
            let p = plane.pointer(x * 8 + 4 * i, row * 8 + j * 4)
            let clipCur = cDeblock[k] & (1 << ij) != 0 ? clip[0] : 0
            if cH[k] & (1 << (ij + 2)) != 0 {
              let clipBottom = cDeblock[k] & (1 << (ij + 2)) != 0 ? clip[0] : 0
              Self.adaptiveFilter(p + 4 * cs, cs, dither: i * 8, limQ1: clipBottom, limP1: clipCur, alpha: alpha,
                                  beta: beta, beta2: betaC, chroma: true, edge: false, vertical: false)
            }
            if cV[k] & (1 << ij) != 0, i > 0 || !edgeStrong {
              let clipLeft = i == 0 ? (uv[2][k] & (1 << (2 * j + 1)) != 0 ? clip[2] : 0)
                : (cDeblock[k] & (1 << (ij - 1)) != 0 ? clip[0] : 0)
              Self.adaptiveFilter(p, cs, dither: j * 8, limQ1: clipCur, limP1: clipLeft, alpha: alpha, beta: beta,
                                  beta2: betaC, chroma: true, edge: false, vertical: true)
            }
            if j == 0, cH[k] & (1 << ij) != 0, topStrong {
              let clipTop = uv[1][k] & (1 << (ij + 2)) != 0 ? clip[1] : 0
              Self.adaptiveFilter(p, cs, dither: i * 8, limQ1: clipCur, limP1: clipTop, alpha: alpha, beta: beta,
                                  beta2: betaC, chroma: true, edge: true, vertical: false)
            }
            if cV[k] & (1 << ij) != 0, i == 0, edgeStrong {
              let clipLeft = uv[2][k] & (1 << (2 * j + 1)) != 0 ? clip[2] : 0
              Self.adaptiveFilter(p, cs, dither: j * 8, limQ1: clipCur, limP1: clipLeft, alpha: alpha, beta: beta,
                                  beta2: betaC, chroma: true, edge: true, vertical: true)
            }
          }
        }
      }
    }
  }

  /// RealVideo 4.0's filter on one 4-sample edge ([vertical] edges are crossed horizontally): the
  /// edge's activity picks the strong filter (on macroblock edges of intra blocks), the normal one
  /// on both sides, or on one side.
  private static func adaptiveFilter(_ p: UnsafeMutablePointer<UInt8>, _ stride: Int, dither: Int, limQ1: Int, limP1: Int,
                                     alpha: Int, beta: Int, beta2: Int, chroma: Bool, edge: Bool, vertical: Bool) {
    let step = vertical ? 1 : stride, along = vertical ? stride : 1
    var sumP1P0 = 0, sumQ1Q0 = 0
    for n in 0..<4 {
      let q = p + n * along
      sumP1P0 += Int(q[-2 * step]) - Int(q[-step])
      sumQ1Q0 += Int(q[step]) - Int(q[0])
    }
    let filterP1 = abs(sumP1P0) < beta << 2, filterQ1 = abs(sumQ1Q0) < beta << 2
    guard filterP1 || filterQ1 else { return }
    var strongEdge = false
    if edge {
      var sumP1P2 = 0, sumQ1Q2 = 0
      for n in 0..<4 {
        let q = p + n * along
        sumP1P2 += Int(q[-2 * step]) - Int(q[-3 * step])
        sumQ1Q2 += Int(q[step]) - Int(q[2 * step])
      }
      strongEdge = filterP1 && abs(sumP1P2) < beta2 && filterQ1 && abs(sumQ1Q2) < beta2
    }
    let lims = (filterP1 ? 1 : 0) + (filterQ1 ? 1 : 0) + ((limQ1 + limP1) >> 1) + 1
    if strongEdge {
      strongFilter(p, step: step, along: along, alpha: alpha, lims: lims, dither: dither, chroma: chroma)
    } else if filterP1 && filterQ1 {
      weakFilter(p, step: step, along: along, p1: true, q1: true, alpha: alpha, beta: beta, limP0Q0: lims, limQ1: limQ1,
                 limP1: limP1)
    } else {
      weakFilter(p, step: step, along: along, p1: filterP1, q1: filterQ1, alpha: alpha, beta: beta, limP0Q0: lims >> 1,
                 limQ1: limQ1 >> 1, limP1: limP1 >> 1)
    }
  }

  private static func weakFilter(_ p: UnsafeMutablePointer<UInt8>, step: Int, along: Int, p1 filterP1: Bool,
                                 q1 filterQ1: Bool, alpha: Int, beta: Int, limP0Q0: Int, limQ1: Int, limP1: Int) {
    for n in 0..<4 {
      let s = p + n * along
      let p2 = Int(s[-3 * step]), p1 = Int(s[-2 * step]), p0 = Int(s[-step])
      let q0 = Int(s[0]), q1 = Int(s[step]), q2 = Int(s[2 * step])
      var t = q0 - p0
      guard t != 0 else { continue }
      let u = (alpha * abs(t)) >> 7
      if u > 3 - (filterP1 && filterQ1 ? 1 : 0) { continue }
      t <<= 2
      if filterP1 && filterQ1 { t += p1 - q1 }
      let diff = max(-limP0Q0, min(limP0Q0, (t + 4) >> 3))
      s[-step] = RealVideo34Dsp.clip(p0 + diff)
      s[0] = RealVideo34Dsp.clip(q0 - diff)
      if filterP1, abs(p1 - p2) <= beta {
        let v = (p1 - p0 + p1 - p2 - diff) >> 1
        s[-2 * step] = RealVideo34Dsp.clip(p1 - max(-limP1, min(limP1, v)))
      }
      if filterQ1, abs(q1 - q2) <= beta {
        let v = (q1 - q0 + q1 - q2 + diff) >> 1
        s[step] = RealVideo34Dsp.clip(q1 - max(-limQ1, min(limQ1, v)))
      }
    }
  }

  private static func strongFilter(_ p: UnsafeMutablePointer<UInt8>, step: Int, along: Int, alpha: Int, lims: Int,
                                   dither: Int, chroma: Bool) {
    for n in 0..<4 {
      let s = p + n * along
      let t = Int(s[0]) - Int(s[-step])
      guard t != 0 else { continue }
      let flag = (alpha * abs(t)) >> 7
      if flag > 1 { continue }
      let dl = Int(RealVideo34Tables.rv40DitherLeft[dither + n]), dr = Int(RealVideo34Tables.rv40DitherRight[dither + n])
      let m4 = Int(s[-4 * step]), m3 = Int(s[-3 * step]), m2 = Int(s[-2 * step]), m1 = Int(s[-step])
      let z0 = Int(s[0]), z1 = Int(s[step]), z2 = Int(s[2 * step]), z3 = Int(s[3 * step])
      var np0 = (25 * m3 + 26 * m2 + 26 * m1 + 26 * z0 + 25 * z1 + dl) >> 7
      var nq0 = (25 * m2 + 26 * m1 + 26 * z0 + 26 * z1 + 25 * z2 + dr) >> 7
      if flag != 0 {
        np0 = max(m1 - lims, min(m1 + lims, np0))
        nq0 = max(z0 - lims, min(z0 + lims, nq0))
      }
      var np1 = (25 * m4 + 26 * m3 + 26 * m2 + 26 * np0 + 25 * z0 + dl) >> 7
      var nq1 = (25 * m1 + 26 * nq0 + 26 * z1 + 26 * z2 + 25 * z3 + dr) >> 7
      if flag != 0 {
        np1 = max(m2 - lims, min(m2 + lims, np1))
        nq1 = max(z1 - lims, min(z1 + lims, nq1))
      }
      s[-2 * step] = UInt8(truncatingIfNeeded: np1)
      s[-step] = UInt8(truncatingIfNeeded: np0)
      s[0] = UInt8(truncatingIfNeeded: nq0)
      s[step] = UInt8(truncatingIfNeeded: nq1)
      if !chroma {
        s[-3 * step] = UInt8(truncatingIfNeeded: (25 * Int(s[-step]) + 26 * Int(s[-2 * step]) + 51 * m3 + 26 * m4 + 64) >> 7)
        s[2 * step] = UInt8(truncatingIfNeeded: (25 * Int(s[0]) + 26 * Int(s[step]) + 51 * z2 + 26 * z3 + 64) >> 7)
      }
    }
  }
}
