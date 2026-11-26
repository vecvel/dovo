// OWNER: NAT-06
//
// Theora header parsing for Dovo's own Theora decoder (docs/v1.2/player/NATIVE_ENGINE.md, step
// 5d), following the Theora I specification: the identification header (frame and picture
// geometry, pixel aspect, colour space, pixel format), the comment header (skipped) and the setup
// header (loop filter limits, the quantization parameters expanded into every dequantization
// matrix, and the 80 DCT token Huffman trees turned into lookup tables). Also the MSB-first bit
// reader every Theora packet is read with.

import Foundation

/// Reads MSB-first bit fields; past the end it reads zeros (corrupt data never reads out of bounds).
struct TheoraBitReader {
  private let base: UnsafePointer<UInt8>
  private let count: Int
  private var position = 0
  private var cache: UInt64 = 0
  private var available = 0

  init(_ base: UnsafePointer<UInt8>, count: Int) {
    self.base = base
    self.count = count
  }

  /// Whether more bits were read than the packet holds.
  var overrun: Bool { position * 8 - available > count * 8 }

  @inline(__always)
  private mutating func fill() {
    while available <= 56 {
      let byte: UInt64 = position < count ? UInt64(base[position]) : 0
      position += 1
      cache |= byte &<< UInt64(56 - available)
      available += 8
    }
  }

  /// The next [n] bits (1…32) without consuming them.
  @inline(__always)
  mutating func peek(_ n: Int) -> Int {
    if available < n { fill() }
    return Int(truncatingIfNeeded: cache &>> UInt64(64 - n))
  }

  @inline(__always)
  mutating func skip(_ n: Int) {
    cache = n == 64 ? 0 : cache &<< UInt64(n)
    available -= n
  }

  @inline(__always)
  mutating func read(_ n: Int) -> Int {
    guard n > 0 else { return 0 }
    if n > 32 { return read(n - 32) << 32 | read(32) }
    let value = peek(n)
    skip(n)
    return value
  }
}

/// The identification header.
struct TheoraInfo {
  var frameWidthMbs = 0
  var frameHeightMbs = 0
  var pictureWidth = 0
  var pictureHeight = 0
  var pictureX = 0
  /// Counted from the bottom of the frame.
  var pictureY = 0
  var aspectNumerator = 0
  var aspectDenominator = 0
  var colorSpace = 0
  /// 0: 4:2:0, 2: 4:2:2, 3: 4:4:4.
  var pixelFormat = 0

  var chromaShiftX: Int { pixelFormat == 3 ? 0 : 1 }
  var chromaShiftY: Int { pixelFormat == 0 ? 1 : 0 }
}

/// The setup header, expanded into the tables the frame decoder uses.
struct TheoraSetup {
  /// Loop filter limit per qi.
  var loopLimits = [Int](repeating: 0, count: 64)
  /// Dequantization factors, [qti][pli][qi][zig-zag index] (64 × 64 per qti / pli).
  var dequant = [UInt16](repeating: 0, count: 2 * 3 * 64 * 64)
  /// The 80 Huffman tables flattened: a leaf is `token | length << 8`; a link to a subtable is
  /// `0x8000_0000 | offset << 4 | bits`.
  var huffman: [UInt32] = []
  var huffmanRoot = [Int](repeating: 0, count: 80)
  var huffmanRootBits = [Int](repeating: 1, count: 80)

  static func dequantIndex(qti: Int, pli: Int, qi: Int) -> Int { ((qti * 3 + pli) * 64 + qi) * 64 }
}

enum TheoraHeaders {
  /// The three header packets of a Matroska CodecPrivate (Xiph lacing).
  static func splitXiphLaced(_ data: Data) -> [Data]? {
    let bytes = [UInt8](data)
    guard bytes.count >= 3, bytes[0] == 2 else { return nil }
    var index = 1
    var sizes: [Int] = []
    for _ in 0..<2 {
      var size = 0
      while true {
        guard index < bytes.count else { return nil }
        let b = Int(bytes[index])
        index += 1
        size += b
        if b < 255 { break }
      }
      sizes.append(size)
    }
    let last = bytes.count - index - sizes[0] - sizes[1]
    guard last > 0 else { return nil }
    sizes.append(last)
    var out: [Data] = []
    for size in sizes {
      out.append(Data(bytes[index..<(index + size)]))
      index += size
    }
    return out
  }

  static func parse(_ headers: [Data]) -> (TheoraInfo, TheoraSetup)? {
    guard headers.count >= 3 else { return nil }
    var info: TheoraInfo?
    var setup: TheoraSetup?
    for packet in headers {
      guard packet.count >= 7 else { continue }
      packet.withUnsafeBytes { raw in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
        var r = TheoraBitReader(base, count: raw.count)
        let type = r.read(8)
        for c in "theora".utf8 where r.read(8) != Int(c) { return }
        switch type {
        case 0x80: info = identification(&r)
        case 0x82: setup = setupHeader(&r)
        default: break
        }
      }
    }
    guard let info, let setup else { return nil }
    return (info, setup)
  }

  private static func identification(_ r: inout TheoraBitReader) -> TheoraInfo? {
    let major = r.read(8), minor = r.read(8)
    _ = r.read(8)
    guard major == 3, minor == 2 else { return nil }
    var i = TheoraInfo()
    i.frameWidthMbs = r.read(16)
    i.frameHeightMbs = r.read(16)
    i.pictureWidth = r.read(24)
    i.pictureHeight = r.read(24)
    i.pictureX = r.read(8)
    i.pictureY = r.read(8)
    _ = r.read(32) // frame rate numerator
    _ = r.read(32) // frame rate denominator
    i.aspectNumerator = r.read(24)
    i.aspectDenominator = r.read(24)
    i.colorSpace = r.read(8)
    _ = r.read(24) // nominal bitrate
    _ = r.read(6) // quality
    _ = r.read(5) // keyframe granule shift
    i.pixelFormat = r.read(2)
    guard !r.overrun, i.pixelFormat != 1, i.frameWidthMbs > 0, i.frameHeightMbs > 0,
          i.frameWidthMbs <= 1024, i.frameHeightMbs <= 1024,
          i.pictureWidth > 0, i.pictureHeight > 0,
          i.pictureX + i.pictureWidth <= i.frameWidthMbs * 16,
          i.pictureY + i.pictureHeight <= i.frameHeightMbs * 16 else { return nil }
    return i
  }

  private static func ilog(_ v: Int) -> Int {
    var n = 0, x = v
    while x > 0 { n += 1; x >>= 1 }
    return n
  }

  private static func setupHeader(_ r: inout TheoraBitReader) -> TheoraSetup? {
    // Loop filter limits.
    let lfBits = r.read(3)
    var loopLimits = [Int](repeating: 0, count: 64)
    for qi in 0..<64 { loopLimits[qi] = r.read(lfBits) }
    // Quantization parameters.
    let acBits = r.read(4) + 1
    var acScale = [Int](repeating: 0, count: 64)
    for qi in 0..<64 { acScale[qi] = r.read(acBits) }
    let dcBits = r.read(4) + 1
    var dcScale = [Int](repeating: 0, count: 64)
    for qi in 0..<64 { dcScale[qi] = r.read(dcBits) }
    let matrixCount = r.read(9) + 1
    var bases = [Int](repeating: 0, count: matrixCount * 64)
    for i in 0..<(matrixCount * 64) { bases[i] = r.read(8) }
    var sizes = [[Int]](repeating: [], count: 6)
    var matrices = [[Int]](repeating: [], count: 6)
    let indexBits = ilog(matrixCount - 1)
    for qti in 0..<2 {
      for pli in 0..<3 {
        let k = qti * 3 + pli
        let fresh = (qti == 0 && pli == 0) ? 1 : r.read(1)
        if fresh == 0 {
          let repeatPrevious = qti > 0 ? r.read(1) : 0
          let (qtj, plj) = repeatPrevious == 1 ? (qti - 1, pli) : ((3 * qti + pli - 1) / 3, (pli + 2) % 3)
          let j = qtj * 3 + plj
          sizes[k] = sizes[j]
          matrices[k] = matrices[j]
        } else {
          var qi = 0
          var m = [r.read(indexBits)]
          var z: [Int] = []
          guard m[0] < matrixCount else { return nil }
          while qi < 63 {
            let size = r.read(ilog(62 - qi)) + 1
            qi += size
            z.append(size)
            let bmi = r.read(indexBits)
            guard bmi < matrixCount else { return nil }
            m.append(bmi)
          }
          guard qi == 63 else { return nil }
          sizes[k] = z
          matrices[k] = m
        }
      }
    }
    // Huffman trees.
    var trees: [[TheoraCode]] = []
    for _ in 0..<80 {
      var codes: [TheoraCode] = []
      guard readTree(&r, code: 0, length: 0, into: &codes), !codes.isEmpty else { return nil }
      trees.append(codes)
    }
    guard !r.overrun else { return nil }
    return makeSetup(loopLimits: loopLimits, acScale: acScale, dcScale: dcScale, bases: bases, sizes: sizes,
                     matrices: matrices, trees: trees)
  }

  /// The decoder's tables from the setup parameters: the 80 code tables and every dequantization
  /// matrix (in zig-zag order) interpolated between the base matrices of each quantizer range.
  private static func makeSetup(loopLimits: [Int], acScale: [Int], dcScale: [Int], bases: [Int], sizes: [[Int]],
                                matrices: [[Int]], trees: [[TheoraCode]]) -> TheoraSetup {
    var s = TheoraSetup()
    s.loopLimits = loopLimits
    var tables: [UInt32] = []
    for (hti, codes) in trees.enumerated() {
      let (offset, bits) = buildTable(codes, into: &tables)
      s.huffmanRoot[hti] = offset
      s.huffmanRootBits[hti] = bits
    }
    s.huffman = tables
    for qti in 0..<2 {
      for pli in 0..<3 {
        let k = qti * 3 + pli
        for qi in 0..<64 {
          var start = 0, qri = 0
          while qri < sizes[k].count - 1, qi > start + sizes[k][qri] { start += sizes[k][qri]; qri += 1 }
          let size = sizes[k][qri], end = start + size
          let bmi = matrices[k][qri], bmj = matrices[k][qri + 1]
          let out = TheoraSetup.dequantIndex(qti: qti, pli: pli, qi: qi)
          for zz in 0..<64 {
            let ci = TheoraTables.zigzag[zz]
            let bm = (2 * (end - qi) * bases[bmi * 64 + ci] + 2 * (qi - start) * bases[bmj * 64 + ci] + size) / (2 * size)
            let qmin = ci == 0 ? (qti == 0 ? 16 : 32) : (qti == 0 ? 8 : 16)
            let scale = ci == 0 ? dcScale[qi] : acScale[qi]
            s.dequant[out + zz] = UInt16(max(qmin, min((scale * bm / 100) * 4, 4096)))
          }
        }
      }
    }
    return s
  }

  /// The stream description and setup of a VP3 stream ([width] × [height], no headers of its
  /// own): the frame covers whole macroblocks, the picture its top-left corner (Theora counts
  /// rows from the bottom), with VP3's fixed tables: one quantizer range per matrix (intra luma,
  /// intra chroma, and one inter matrix for all planes).
  static func vp3(width: Int, height: Int) -> (TheoraInfo, TheoraSetup)? {
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    var info = TheoraInfo()
    info.frameWidthMbs = (width + 15) / 16
    info.frameHeightMbs = (height + 15) / 16
    info.pictureWidth = width
    info.pictureHeight = height
    info.pictureY = info.frameHeightMbs * 16 - height
    info.aspectNumerator = 1
    info.aspectDenominator = 1
    let bases = (Vp3Tables.intraLuma + Vp3Tables.intraChroma + Vp3Tables.inter).map(Int.init)
    let matrices = [[0, 0], [1, 1], [1, 1], [2, 2], [2, 2], [2, 2]]
    var trees: [[TheoraCode]] = []
    for table in 0..<80 {
      // Codes follow from the lengths in order: each the next value at its length.
      var next: UInt64 = 0
      var codes: [TheoraCode] = []
      for i in 0..<32 {
        let token = Int(Vp3Tables.codes[(table * 32 + i) * 2]), length = Int(Vp3Tables.codes[(table * 32 + i) * 2 + 1])
        codes.append(TheoraCode(value: next >> UInt64(32 - length), length: length, token: token))
        next += 1 << UInt64(32 - length)
      }
      trees.append(codes)
    }
    let setup = makeSetup(loopLimits: Vp3Tables.loopLimits.map(Int.init), acScale: Vp3Tables.acScale.map(Int.init),
                          dcScale: Vp3Tables.dcScale.map(Int.init), bases: bases,
                          sizes: [[Int]](repeating: [63], count: 6), matrices: matrices, trees: trees)
    return (info, setup)
  }

  struct TheoraCode {
    let value: UInt64
    let length: Int
    let token: Int
  }

  private static func readTree(_ r: inout TheoraBitReader, code: UInt64, length: Int,
                               into codes: inout [TheoraCode]) -> Bool {
    guard length <= 32 else { return false }
    if r.read(1) == 1 {
      guard codes.count < 32 else { return false }
      codes.append(TheoraCode(value: code, length: length, token: r.read(5)))
      return true
    }
    return readTree(&r, code: code << 1, length: length + 1, into: &codes)
      && readTree(&r, code: code << 1 | 1, length: length + 1, into: &codes)
  }

  /// A lookup table of up to 8 bits per level for [codes]; returns its offset and bit count.
  private static func buildTable(_ codes: [TheoraCode], into out: inout [UInt32]) -> (Int, Int) {
    let longest = codes.map(\.length).max() ?? 0
    let bits = max(1, min(8, longest))
    let start = out.count
    out.append(contentsOf: repeatElement(0, count: 1 << bits))
    var longer: [Int: [TheoraCode]] = [:]
    for c in codes {
      if c.length <= bits {
        let shift = bits - c.length
        let first = Int(c.value) << shift
        for i in 0..<(1 << shift) { out[start + first + i] = UInt32(c.token) | UInt32(c.length) << 8 }
      } else {
        let rest = c.length - bits
        let prefix = Int(c.value >> UInt64(rest))
        longer[prefix, default: []].append(TheoraCode(value: c.value & ((1 << UInt64(rest)) - 1), length: rest, token: c.token))
      }
    }
    for prefix in longer.keys.sorted() {
      let (offset, subBits) = buildTable(longer[prefix]!, into: &out)
      out[start + prefix] = 0x8000_0000 | UInt32(offset) << 4 | UInt32(subBits)
    }
    return (start, bits)
  }
}
