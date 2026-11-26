// OWNER: NAT-09
//
// Bink video, first generation (revisions b to k; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro
// and game video"). A frame codes 4:2:0 planes (and an optional alpha plane) of 8×8 blocks, row by
// row. Each row first fills "bundles" of values (block types, colours, patterns, motion offsets,
// DC values, run lengths), coded with one of sixteen fixed 4-bit trees remapped per bundle; the
// blocks then take values from them: skip (copy the previous frame), 16×16 scaled blocks, motion
// copies, runs along one of sixteen scan patterns, motion plus a residue of bit-plane coded
// coefficients, intra and inter DCT blocks with the codec's integer transform, fills, two-colour
// patterns and raw blocks. Revision b has its own fixed-width bundles and predicts within the
// frame being decoded. Bits are read LSB first; every plane starts on a 32-bit boundary.

import Foundation

/// LSB-first bits with peeking, over a padded byte array.
private struct BinkBits {
  private let bytes: [UInt8]
  let size: Int
  private(set) var position = 0

  init(_ data: [UInt8]) {
    bytes = data + [UInt8](repeating: 0, count: 8)
    size = data.count * 8
  }

  var left: Int { size - position }

  @inline(__always)
  func peek(_ n: Int) -> Int {
    var v = 0
    var got = 0
    var at = position
    while got < n {
      let byte = at >> 3
      guard byte < bytes.count else { break }
      let shift = at & 7
      let take = min(8 - shift, n - got)
      v |= (Int(bytes[byte]) >> shift & ((1 << take) - 1)) << got
      got += take
      at += take
    }
    return v
  }

  @inline(__always)
  mutating func read(_ n: Int) -> Int {
    guard n > 0 else { return 0 }
    let v = peek(n)
    position += n
    return v
  }

  @inline(__always)
  mutating func bit() -> Int { read(1) }

  mutating func skip(_ n: Int) { position += n }

  mutating func align32() { position = (position + 31) & ~31 }
}

/// One of the sixteen fixed 4-bit trees, as a lookup by the next (up to 7) bits.
private struct BinkTree {
  let bits: Int
  let symbol: [UInt8]
  let length: [UInt8]

  init(_ n: Int) {
    let codes = ClassicVideoTables.binkTreeCodes[(n * 16)..<(n * 16 + 16)]
    let lengths = ClassicVideoTables.binkTreeLengths[(n * 16)..<(n * 16 + 16)]
    bits = Int(lengths.max() ?? 4)
    var s = [UInt8](repeating: 0, count: 1 << bits), l = [UInt8](repeating: 0, count: 1 << bits)
    for k in 0..<16 {
      let code = Int(codes[codes.startIndex + k]), len = Int(lengths[lengths.startIndex + k])
      for high in 0..<(1 << (bits - len)) {
        s[code | high << len] = UInt8(k)
        l[code | high << len] = UInt8(len)
      }
    }
    symbol = s
    length = l
  }

  static let all = (0..<16).map { BinkTree($0) }
}

/// A tree number with its symbol remapping.
private struct BinkHuffman {
  var tree = 0
  var map: [Int] = Array(0..<16)

  func decode(_ r: inout BinkBits) -> Int {
    let t = BinkTree.all[tree]
    let i = r.peek(t.bits)
    r.skip(Int(t.length[i]))
    return map[Int(t.symbol[i])]
  }

  /// Reads a tree choice and its remapping: listed symbols first (the rest in order), or a merge
  /// sort network driven by bits.
  static func read(_ r: inout BinkBits) -> BinkHuffman {
    var h = BinkHuffman()
    h.tree = r.read(4)
    guard h.tree != 0 else { return h }
    if r.bit() == 1 {
      var count = r.read(3)
      var used = [Bool](repeating: false, count: 16)
      for i in 0...count {
        h.map[i] = r.read(4)
        used[h.map[i]] = true
      }
      for i in 0..<16 where count < 15 && !used[i] {
        count += 1
        h.map[count] = i
      }
    } else {
      let depth = r.read(2)
      var input = Array(0..<16)
      for level in 0...depth {
        let size = 1 << level
        var output = [Int](repeating: 0, count: 16)
        for start in stride(from: 0, to: 16, by: size << 1) {
          var a = start, b = start + size, o = start
          var leftA = size, leftB = size
          repeat {
            if r.bit() == 0 {
              output[o] = input[a]; a += 1; leftA -= 1
            } else {
              output[o] = input[b]; b += 1; leftB -= 1
            }
            o += 1
          } while leftA > 0 && leftB > 0
          while leftA > 0 { output[o] = input[a]; a += 1; o += 1; leftA -= 1 }
          while leftB > 0 { output[o] = input[b]; b += 1; o += 1; leftB -= 1 }
        }
        input = output
      }
      h.map = input
    }
    return h
  }
}

/// Values decoded ahead for a plane's rows.
private struct BinkBundle {
  var bits = 0
  var tree = BinkHuffman()
  var values: [Int] = []
  /// Where decoding continues (nil: the bundle is exhausted for this plane).
  var decoded: Int? = 0
  var read = 0

  mutating func reset(capacity: Int) {
    if values.count < capacity { values = [Int](repeating: 0, count: capacity) }
    decoded = 0
    read = 0
  }

  /// How many values to decode now, or nil when nothing is to be read this row.
  mutating func count(_ r: inout BinkBits) -> Int? {
    guard let d = decoded, d <= read else { return nil }
    let n = r.read(bits)
    if n == 0 {
      decoded = nil
      return nil
    }
    return n
  }

  mutating func next() -> Int {
    guard read < values.count else { return 0 }
    let v = values[read]
    read += 1
    return v
  }
}

final class BinkVideoCodec: FrameCodec {
  private let width: Int
  private let height: Int
  private let revision: UInt8
  private let alpha: Bool
  private let swapPlanes: Bool
  /// Plane buffers padded to whole 8×8 (chroma 16×16-luma) blocks: current and previous.
  private var planes: [[UInt8]]
  private var previous: [[UInt8]]
  private var strides: [Int]
  private var frames = 0

  private enum Source: Int { case blockTypes, subBlockTypes, colours, pattern, xOffset, yOffset, intraDc, interDc, run }
  private var bundles = [BinkBundle](repeating: BinkBundle(), count: 10)
  private var colourHigh = [BinkHuffman](repeating: BinkHuffman(), count: 16)
  private var lastHigh = 0

  private static let oldBits = [4, 8, 8, 5, 5, 11, 11, 4, 4, 7]
  private static let oldSigned = [false, false, false, true, true, false, true, false, false, false]
  private static let oldQuant: (intra: [[Int32]], inter: [[Int32]]) = {
    var inverse = [Int](repeating: 0, count: 64)
    for i in 0..<64 { inverse[Int(ClassicVideoTables.binkScan[i])] = i }
    var intra = [[Int32]](repeating: [Int32](repeating: 0, count: 64), count: 16)
    var inter = intra
    let unit = Int64(1) << 18
    for j in 0..<16 {
      for i in 0..<64 {
        let k = inverse[i], s = ClassicVideoTables.binkOldScale[i]
        let num = Int64(ClassicVideoTables.binkOldNumerators[j]), den = Int64(ClassicVideoTables.binkOldDenominators[j])
        intra[j][k] = Int32(truncatingIfNeeded: Int64(ClassicVideoTables.binkOldIntraSeed[i]) * s * num / (den * unit))
        inter[j][k] = Int32(truncatingIfNeeded: Int64(ClassicVideoTables.binkOldInterSeed[i]) * s * num / (den * unit))
      }
    }
    return (intra, inter)
  }()

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    let e = [UInt8](config.extra)
    guard width > 0, height > 0, width <= 7680, height <= 4800, e.count >= 8, e[0] == 0x42 else { return nil }
    revision = e[3]
    let flags = Bytes.u32le(e, 4)
    alpha = flags & 0x10_0000 != 0
    swapPlanes = revision >= 0x68
    let lumaStride = ((width + 7) >> 3) * 8, lumaRows = ((height + 7) >> 3) * 8
    let chromaStride = ((width + 15) >> 4) * 8, chromaRows = ((height + 15) >> 4) * 8
    strides = [lumaStride, chromaStride, chromaStride, lumaStride]
    let sizes = [lumaStride * lumaRows, chromaStride * chromaRows, chromaStride * chromaRows, lumaStride * lumaRows]
    planes = (0..<(alpha ? 4 : 3)).map { [UInt8](repeating: 0, count: sizes[$0]) }
    previous = planes
  }

  func resetCodec() { frames = 0 }

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    var r = BinkBits([UInt8](packet))
    if revision > 0x62 { swap(&planes, &previous) }
    frames += 1
    if alpha {
      if revision >= 0x69 { r.skip(32) }
      guard decodePlane(&r, 3, chroma: false) else { return nil }
    }
    if revision >= 0x69 { r.skip(32) }
    for plane in 0..<3 {
      let index = plane == 0 || !swapPlanes ? plane : plane ^ 3
      let ok = revision > 0x62 ? decodePlane(&r, index, chroma: plane != 0) : decodeOldPlane(&r, index, chroma: plane != 0)
      guard ok else { return nil }
      if r.left <= 0 { break }
    }
    return output()
  }

  private func output() -> DecodedFrame {
    var f = DecodedFrame.blank(.yuv(shiftX: 1, shiftY: 1), width: width, height: height, alpha: alpha)
    for p in 0..<planes.count {
      let w = f.planeWidth(p), h = f.planeHeight(p), stride = strides[p]
      for y in 0..<h { for x in 0..<w { f.planes8[p][y * w + x] = planes[p][y * stride + x] } }
    }
    return f
  }

  // MARK: Bundles

  private static func lengthBits(_ v: Int) -> Int { Int.bitWidth - v.leadingZeroBitCount }

  private func readRow(_ r: inout BinkBits, _ s: Source) -> Bool {
    var b = bundles[s.rawValue]
    defer { bundles[s.rawValue] = b }
    guard let count = b.count(&r), var at = b.decoded else { return true }
    // Block type counts are checked after revision k's scrambling.
    guard s == .blockTypes || s == .subBlockTypes || at + count <= b.values.count else { return false }
    switch s {
    case .blockTypes, .subBlockTypes:
      var n = count
      if revision == 0x6B {
        n ^= 0xBB
        if n == 0 {
          b.decoded = nil
          return true
        }
      }
      let end = at + n
      guard end <= b.values.count else { return false }
      if r.bit() == 1 {
        let v = r.read(4)
        for k in at..<end { b.values[k] = v }
        at = end
      } else {
        var last = 0
        while at < end {
          let v = b.tree.decode(&r)
          if v < 12 {
            last = v
            b.values[at] = v
            at += 1
          } else {
            let run = [4, 8, 12, 32][v - 12]
            guard end - at >= run else { return false }
            for k in at..<(at + run) { b.values[k] = last }
            at += run
          }
          if r.left < 0 { return false }
        }
      }
    case .colours:
      func colour(_ r: inout BinkBits) -> Int {
        lastHigh = colourHigh[lastHigh].decode(&r)
        var v = lastHigh << 4 | b.tree.decode(&r)
        if revision < 0x69 {
          // Older revisions store a signed value around 128.
          let negative = v & 0x80 != 0
          v = (negative ? -(v & 0x7F) : v & 0x7F) + 0x80
          v &= 0xFF
        }
        return v
      }
      if r.bit() == 1 {
        let v = colour(&r)
        for k in at..<(at + count) { b.values[k] = v }
        at += count
      } else {
        for _ in 0..<count {
          b.values[at] = colour(&r)
          at += 1
          if r.left < 0 { return false }
        }
      }
    case .pattern:
      for _ in 0..<count {
        b.values[at] = b.tree.decode(&r) | b.tree.decode(&r) << 4
        at += 1
        if r.left < 0 { return false }
      }
    case .xOffset, .yOffset:
      func signed(_ v: Int, _ r: inout BinkBits) -> Int { v != 0 && r.bit() == 1 ? -v : v }
      if r.bit() == 1 {
        let v = signed(r.read(4), &r)
        for k in at..<(at + count) { b.values[k] = v }
        at += count
      } else {
        for _ in 0..<count {
          b.values[at] = signed(b.tree.decode(&r), &r)
          at += 1
          if r.left < 0 { return false }
        }
      }
    case .intraDc, .interDc:
      let hasSign = s == .interDc
      var v = r.read(11 - (hasSign ? 1 : 0))
      if hasSign, v != 0, r.bit() == 1 { v = -v }
      b.values[at] = v
      at += 1
      var i = 0
      let rest = count - 1
      while i < rest {
        let n = min(rest - i, 8)
        let size = r.read(4)
        for _ in 0..<n {
          if size > 0 {
            var d = r.read(size)
            if d != 0, r.bit() == 1 { d = -d }
            v += d
            guard v >= -32768, v <= 32767 else { return false }
          }
          b.values[at] = v
          at += 1
        }
        i += 8
      }
    case .run:
      if r.bit() == 1 {
        let v = r.read(4)
        for k in at..<(at + count) { b.values[k] = v }
        at += count
      } else {
        for _ in 0..<count {
          b.values[at] = b.tree.decode(&r)
          at += 1
          if r.left < 0 { return false }
        }
      }
    }
    b.decoded = at
    return true
  }

  // MARK: Coefficients

  /// Reads a DCT block's coefficients by bit planes over groups of four; returns the quantizer
  /// index ([fixed] when the caller supplies it) and the positions set.
  private func readCoefficients(_ r: inout BinkBits, _ block: inout [Int32], fixed: Int?) -> (Int, [Int])? {
    var coefficients = [Int](repeating: 0, count: 128), modes = [Int](repeating: 0, count: 128)
    var start = 64, end = 64
    for (c, m) in [(4, 0), (24, 0), (44, 0), (1, 3), (2, 3), (3, 3)] {
      coefficients[end] = c
      modes[end] = m
      end += 1
    }
    var set: [Int] = []
    let scan = ClassicVideoTables.binkScan
    func value(_ bits: Int, _ r: inout BinkBits) -> Int32 {
      if bits == 0 { return r.bit() == 1 ? -1 : 1 }
      let t = r.read(bits) | 1 << bits
      return Int32(r.bit() == 1 ? -t : t)
    }
    guard r.left >= 4 else { return nil }
    var bits = r.read(4) - 1
    while bits >= 0 {
      var pos = start
      while pos < end {
        if coefficients[pos] | modes[pos] == 0 || r.bit() == 0 {
          pos += 1
          continue
        }
        var c = coefficients[pos]
        let mode = modes[pos]
        switch mode {
        case 0, 2:
          if mode == 0 {
            coefficients[pos] = c + 4
            modes[pos] = 1
          } else {
            coefficients[pos] = 0
            modes[pos] = 0
            pos += 1
          }
          for _ in 0..<4 {
            if r.bit() == 1 {
              start -= 1
              coefficients[start] = c
              modes[start] = 3
            } else {
              block[Int(scan[c])] = value(bits, &r)
              set.append(c)
            }
            c += 1
          }
        case 1:
          modes[pos] = 2
          for _ in 0..<3 {
            c += 4
            coefficients[end] = c
            modes[end] = 2
            end += 1
          }
        default:
          block[Int(scan[c])] = value(bits, &r)
          set.append(c)
          coefficients[pos] = 0
          modes[pos] = 0
          pos += 1
        }
        if r.left < 0 || start < 1 || end > 127 { return nil }
      }
      bits -= 1
    }
    let q = fixed ?? r.read(4)
    guard q >= 0, q <= 15 else { return nil }
    return (q, set)
  }

  private func dequantize(_ block: inout [Int32], _ quant: [Int32], _ set: [Int]) {
    let scan = ClassicVideoTables.binkScan
    block[0] = Int32(truncatingIfNeeded: Int64(block[0]) &* Int64(quant[0])) >> 11
    for c in set {
      let i = Int(scan[c])
      block[i] = Int32(truncatingIfNeeded: Int64(block[i]) &* Int64(quant[c])) >> 11
    }
  }

  /// A motion residue: coefficients by bit planes from a starting mask, [count] values at most.
  private func readResidue(_ r: inout BinkBits, _ block: inout [Int16], _ budget: Int) {
    var count = budget
    var coefficients = [Int](repeating: 0, count: 128), modes = [Int](repeating: 0, count: 128)
    var start = 64, end = 64
    for (c, m) in [(4, 0), (24, 0), (44, 0), (0, 2)] {
      coefficients[end] = c
      modes[end] = m
      end += 1
    }
    var nonZero: [Int] = []
    let scan = ClassicVideoTables.binkScan
    var mask = 1 << r.read(3)
    while mask > 0 {
      for i in nonZero where r.bit() == 1 {
        block[i] = block[i] < 0 ? block[i] - Int16(mask) : block[i] + Int16(mask)
        count -= 1
        if count < 0 { return }
      }
      var pos = start
      while pos < end {
        if coefficients[pos] | modes[pos] == 0 || r.bit() == 0 {
          pos += 1
          continue
        }
        var c = coefficients[pos]
        let mode = modes[pos]
        switch mode {
        case 0, 2:
          if mode == 0 {
            coefficients[pos] = c + 4
            modes[pos] = 1
          } else {
            coefficients[pos] = 0
            modes[pos] = 0
            pos += 1
          }
          for _ in 0..<4 {
            if r.bit() == 1 {
              start -= 1
              coefficients[start] = c
              modes[start] = 3
            } else {
              let i = Int(scan[c])
              nonZero.append(i)
              block[i] = Int16(r.bit() == 1 ? -mask : mask)
              count -= 1
              if count < 0 { return }
            }
            c += 1
          }
        case 1:
          modes[pos] = 2
          for _ in 0..<3 {
            c += 4
            coefficients[end] = c
            modes[end] = 2
            end += 1
          }
        default:
          let i = Int(scan[c])
          nonZero.append(i)
          block[i] = Int16(r.bit() == 1 ? -mask : mask)
          coefficients[pos] = 0
          modes[pos] = 0
          pos += 1
          count -= 1
          if count < 0 { return }
        }
        if r.left < 0 || start < 1 || end > 127 { return }
      }
      mask >>= 1
    }
  }

  // MARK: Transform

  @inline(__always)
  private static func mul(_ x: Int32, _ y: Int32) -> Int32 {
    Int32(bitPattern: UInt32(bitPattern: x) &* UInt32(bitPattern: y)) >> 11
  }

  /// The codec's 8-point integer transform over [s] at [stride] (rows round with +127 >> 8).
  @inline(__always)
  private static func butterfly(_ s: (Int) -> Int32, _ out: (Int, Int32) -> Void) {
    let a0 = s(0) &+ s(4), a1 = s(0) &- s(4)
    let a2 = s(2) &+ s(6), a3 = mul(2896, s(2) &- s(6))
    let a4 = s(5) &+ s(3), a5 = s(5) &- s(3)
    let a6 = s(1) &+ s(7), a7 = s(1) &- s(7)
    let b0 = a4 &+ a6
    let b1 = mul(3784, a5 &+ a7)
    let b2 = mul(-5352, a5) &- b0 &+ b1
    let b3 = mul(2896, a6 &- a4) &- b2
    let b4 = mul(2217, a7) &+ b3 &- b1
    out(0, a0 &+ a2 &+ b0)
    out(1, a1 &+ a3 &- a2 &+ b2)
    out(2, a1 &- a3 &+ a2 &+ b3)
    out(3, a0 &- a2 &- b4)
    out(4, a0 &- a2 &+ b4)
    out(5, a1 &- a3 &+ a2 &- b3)
    out(6, a1 &+ a3 &- a2 &- b2)
    out(7, a0 &+ a2 &- b0)
  }

  /// The inverse transform of [block]: columns, then rows rounded to pixels.
  private static func inverse(_ block: [Int32]) -> [Int32] {
    var temp = [Int32](repeating: 0, count: 64)
    for c in 0..<8 {
      var empty = true
      for k in 1..<8 where block[k * 8 + c] != 0 { empty = false; break }
      if empty {
        for k in 0..<8 { temp[k * 8 + c] = block[c] }
      } else {
        butterfly({ block[$0 * 8 + c] }, { temp[$0 * 8 + c] = $1 })
      }
    }
    var out = [Int32](repeating: 0, count: 64)
    for row in 0..<8 {
      butterfly({ temp[row * 8 + $0] }, { out[row * 8 + $0] = ($1 &+ 0x7F) >> 8 })
    }
    return out
  }

  // MARK: Planes

  private func copyBlock(_ p: Int, from src: [UInt8], _ sx: Int, _ sy: Int, to dx: Int, _ dy: Int) {
    let stride = strides[p]
    for y in 0..<8 { for x in 0..<8 { planes[p][(dy + y) * stride + dx + x] = src[(sy + y) * stride + sx + x] } }
  }

  private func decodePlane(_ r: inout BinkBits, _ p: Int, chroma: Bool) -> Bool {
    let stride = strides[p]
    let bw = chroma ? (width + 15) >> 4 : (width + 7) >> 3
    let bh = chroma ? (height + 15) >> 4 : (height + 7) >> 3
    let planeW = width >> (chroma ? 1 : 0), planeH = height >> (chroma ? 1 : 0)
    if revision == 0x6B, r.bit() == 1 {
      let fill = UInt8(r.read(8))
      for y in 0..<planeH { for x in 0..<planeW { planes[p][y * stride + x] = fill } }
      r.align32()
      return true
    }
    let aligned = (max(planeW, 8) + 7) & ~7
    let blockBits = Self.lengthBits((aligned >> 3) + 511)
    bundles[Source.blockTypes.rawValue].bits = blockBits
    bundles[Source.subBlockTypes.rawValue].bits = Self.lengthBits((aligned >> 4) + 511)
    bundles[Source.colours.rawValue].bits = Self.lengthBits(bw * 64 + 511)
    for s in [Source.intraDc, .interDc, .xOffset, .yOffset] { bundles[s.rawValue].bits = blockBits }
    bundles[Source.pattern.rawValue].bits = Self.lengthBits((bw << 3) + 511)
    bundles[Source.run.rawValue].bits = Self.lengthBits(bw * 48 + 511)
    let capacity = ((width + 7) >> 3) * ((height + 7) >> 3) * 64
    for s in 0..<9 {
      if s == Source.colours.rawValue {
        for i in 0..<16 { colourHigh[i] = BinkHuffman.read(&r) }
        lastHigh = 0
      }
      if s != Source.intraDc.rawValue, s != Source.interDc.rawValue { bundles[s].tree = BinkHuffman.read(&r) }
      bundles[s].reset(capacity: capacity)
    }
    let reference = previous[p]
    let limitX = (bw - 1) * 8, limitY = (bh - 1) * 8
    func value(_ s: Source) -> Int { bundles[s.rawValue].next() }
    func motion(_ x: Int, _ y: Int) -> Bool {
      let sx = x + value(.xOffset), sy = y + value(.yOffset)
      // The source block must start inside the picture area the format allows.
      let offset = sy * stride + sx
      guard offset >= 0, offset <= limitY * stride + limitX else { return false }
      copyBlock(p, from: reference, sx, sy, to: x, y)
      return true
    }
    for by in 0..<bh {
      for s in [Source.blockTypes, .subBlockTypes, .colours, .pattern, .xOffset, .yOffset, .intraDc, .interDc, .run] {
        guard readRow(&r, s) else { return false }
      }
      var bx = 0
      while bx < bw {
        let x = bx * 8, y = by * 8
        var type = value(.blockTypes)
        if (by & 1 == 1 || bx & 1 == 1), type == 1 {
          bx += 2
          continue
        }
        switch type {
        case 0:
          copyBlock(p, from: reference, x, y, to: x, y)
        case 1:
          // A 16×16 block from an 8×8 one.
          var small = [UInt8](repeating: 0, count: 64)
          type = value(.subBlockTypes)
          switch type {
          case 3:
            guard r.left >= 4 else { return false }
            guard runFill(&r, &small, 8, 0) else { return false }
          case 5:
            var block = [Int32](repeating: 0, count: 64)
            block[0] = Int32(value(.intraDc))
            guard let (q, set) = readCoefficients(&r, &block, fixed: nil) else { return false }
            dequantize(&block, Array(ClassicVideoTables.binkIntraQuant[(q * 64)..<(q * 64 + 64)]), set)
            let pixels = Self.inverse(block)
            for i in 0..<64 { small[i] = UInt8(truncatingIfNeeded: pixels[i]) }
          case 6:
            let v = UInt8(truncatingIfNeeded: value(.colours))
            for yy in 0..<16 { for xx in 0..<16 { planes[p][(y + yy) * stride + x + xx] = v } }
          case 8:
            let colours = [UInt8(truncatingIfNeeded: value(.colours)), UInt8(truncatingIfNeeded: value(.colours))]
            for j in 0..<8 {
              var v = value(.pattern)
              for i in 0..<8 {
                small[j * 8 + i] = colours[v & 1]
                v >>= 1
              }
            }
          case 9:
            for i in 0..<64 { small[i] = UInt8(truncatingIfNeeded: value(.colours)) }
          default:
            return false
          }
          if type != 6 {
            for yy in 0..<16 { for xx in 0..<16 { planes[p][(y + yy) * stride + x + xx] = small[(yy >> 1) * 8 + (xx >> 1)] } }
          }
          bx += 2
          continue
        case 2:
          guard motion(x, y) else { return false }
        case 3:
          guard runFillPlane(&r, p, x, y) else { return false }
        case 4:
          guard motion(x, y) else { return false }
          var block = [Int16](repeating: 0, count: 64)
          readResidue(&r, &block, r.read(7))
          for i in 0..<64 {
            let o = (y + i / 8) * stride + x + i % 8
            planes[p][o] = UInt8(truncatingIfNeeded: Int(planes[p][o]) + Int(block[i]))
          }
        case 5:
          var block = [Int32](repeating: 0, count: 64)
          block[0] = Int32(value(.intraDc))
          guard let (q, set) = readCoefficients(&r, &block, fixed: nil) else { return false }
          dequantize(&block, Array(ClassicVideoTables.binkIntraQuant[(q * 64)..<(q * 64 + 64)]), set)
          let pixels = Self.inverse(block)
          for i in 0..<64 { planes[p][(y + i / 8) * stride + x + i % 8] = UInt8(truncatingIfNeeded: pixels[i]) }
        case 6:
          let v = UInt8(truncatingIfNeeded: value(.colours))
          for yy in 0..<8 { for xx in 0..<8 { planes[p][(y + yy) * stride + x + xx] = v } }
        case 7:
          guard motion(x, y) else { return false }
          var block = [Int32](repeating: 0, count: 64)
          block[0] = Int32(value(.interDc))
          guard let (q, set) = readCoefficients(&r, &block, fixed: nil) else { return false }
          dequantize(&block, Array(ClassicVideoTables.binkInterQuant[(q * 64)..<(q * 64 + 64)]), set)
          let pixels = Self.inverse(block)
          for i in 0..<64 {
            let o = (y + i / 8) * stride + x + i % 8
            planes[p][o] = UInt8(truncatingIfNeeded: Int32(planes[p][o]) &+ pixels[i])
          }
        case 8:
          let colours = [UInt8(truncatingIfNeeded: value(.colours)), UInt8(truncatingIfNeeded: value(.colours))]
          for j in 0..<8 {
            var v = value(.pattern)
            for i in 0..<8 {
              planes[p][(y + j) * stride + x + i] = colours[v & 1]
              v >>= 1
            }
          }
        case 9:
          for i in 0..<64 { planes[p][(y + i / 8) * stride + x + i % 8] = UInt8(truncatingIfNeeded: value(.colours)) }
        default:
          return false
        }
        bx += 1
      }
    }
    r.align32()
    return true
  }

  /// A run block into an 8×8 array ([stride] 8) along one of the scan patterns.
  private func runFill(_ r: inout BinkBits, _ out: inout [UInt8], _ stride: Int, _ base: Int) -> Bool {
    let pattern = r.read(4) * 64
    var i = 0, k = 0
    repeat {
      let run = bundles[Source.run.rawValue].next() + 1
      i += run
      guard i <= 64 else { return false }
      if r.bit() == 1 {
        let v = UInt8(truncatingIfNeeded: bundles[Source.colours.rawValue].next())
        for _ in 0..<run {
          let s = Int(ClassicVideoTables.binkPatterns[pattern + k])
          out[base + (s >> 3) * stride + (s & 7)] = v
          k += 1
        }
      } else {
        for _ in 0..<run {
          let s = Int(ClassicVideoTables.binkPatterns[pattern + k])
          out[base + (s >> 3) * stride + (s & 7)] = UInt8(truncatingIfNeeded: bundles[Source.colours.rawValue].next())
          k += 1
        }
      }
    } while i < 63
    if i == 63 {
      let s = Int(ClassicVideoTables.binkPatterns[pattern + k])
      out[base + (s >> 3) * stride + (s & 7)] = UInt8(truncatingIfNeeded: bundles[Source.colours.rawValue].next())
    }
    return true
  }

  private func runFillPlane(_ r: inout BinkBits, _ p: Int, _ x: Int, _ y: Int) -> Bool {
    var plane = planes[p]
    planes[p] = []
    let ok = runFill(&r, &plane, strides[p], y * strides[p] + x)
    planes[p] = plane
    return ok
  }

  // MARK: Revision b

  private func decodeOldPlane(_ r: inout BinkBits, _ p: Int, chroma: Bool) -> Bool {
    let stride = strides[p]
    let bw = chroma ? (width + 15) >> 4 : (width + 7) >> 3
    let bh = chroma ? (height + 15) >> 4 : (height + 7) >> 3
    let yBias = frames == 1 ? -15 : 0
    let capacity = ((width + 7) >> 3) * ((height + 7) >> 3) * 64
    var old = [BinkBundle](repeating: BinkBundle(), count: 10)
    for i in 0..<10 {
      old[i].bits = 13
      old[i].reset(capacity: capacity)
    }
    let limit = ((bh - 1) * stride + bw - 1) * 8
    func value(_ i: Int) -> Int { old[i].next() }
    func copy(_ x: Int, _ y: Int) {
      let sx = x + value(3), sy = y + value(4) + yBias
      let offset = sy * stride + sx
      // Out-of-range references leave the block as it was.
      guard offset >= 0, offset <= limit else { return }
      var temp = [UInt8](repeating: 0, count: 64)
      for yy in 0..<8 { for xx in 0..<8 { temp[yy * 8 + xx] = planes[p][(sy + yy) * stride + sx + xx] } }
      for yy in 0..<8 { for xx in 0..<8 { planes[p][(y + yy) * stride + x + xx] = temp[yy * 8 + xx] } }
    }
    for by in 0..<bh {
      for i in 0..<10 {
        guard let n = old[i].count(&r), let at = old[i].decoded else { continue }
        guard at + n <= old[i].values.count else { return false }
        let bits = Self.oldBits[i], half = 1 << (bits - 1)
        for k in 0..<n {
          var v = r.read(bits)
          if Self.oldSigned[i] { v -= half }
          if !Self.oldSigned[i], bits <= 8 { v &= 0xFF }
          old[i].values[at + k] = v
        }
        old[i].decoded = at + n
      }
      for bx in 0..<bw {
        let x = bx * 8, y = by * 8
        switch value(0) {
        case 0:
          break
        case 1:
          let pattern = r.read(4) * 64
          var i = 0, k = 0
          repeat {
            let fill = r.bit() == 1
            let run = r.read(Int(ClassicVideoTables.binkOldRunBits[i])) + 1
            i += run
            guard i <= 64 else { return false }
            let colour = fill ? value(1) : 0
            for _ in 0..<run {
              let s = Int(ClassicVideoTables.binkPatterns[pattern + k])
              planes[p][(y + (s >> 3)) * stride + x + (s & 7)] = UInt8(truncatingIfNeeded: fill ? colour : value(1))
              k += 1
            }
          } while i < 63
          if i == 63 {
            let s = Int(ClassicVideoTables.binkPatterns[pattern + k])
            planes[p][(y + (s >> 3)) * stride + x + (s & 7)] = UInt8(truncatingIfNeeded: value(1))
          }
        case 2:
          var block = [Int32](repeating: 0, count: 64)
          block[0] = Int32(value(5))
          let q = value(7)
          guard let (quant, set) = readCoefficients(&r, &block, fixed: q) else { return false }
          dequantize(&block, Self.oldQuant.intra[quant], set)
          let pixels = Self.inverse(block)
          for i in 0..<64 { planes[p][(y + i / 8) * stride + x + i % 8] = UInt8(truncatingIfNeeded: pixels[i]) }
        case 3:
          copy(x, y)
          var block = [Int16](repeating: 0, count: 64)
          readResidue(&r, &block, value(9))
          for i in 0..<64 {
            let o = (y + i / 8) * stride + x + i % 8
            planes[p][o] = UInt8(truncatingIfNeeded: Int(planes[p][o]) + Int(block[i]))
          }
        case 4:
          copy(x, y)
          var block = [Int32](repeating: 0, count: 64)
          block[0] = Int32(value(6))
          let q = value(8)
          guard let (quant, set) = readCoefficients(&r, &block, fixed: q) else { return false }
          dequantize(&block, Self.oldQuant.inter[quant], set)
          let pixels = Self.inverse(block)
          for i in 0..<64 {
            let o = (y + i / 8) * stride + x + i % 8
            planes[p][o] = UInt8(truncatingIfNeeded: Int32(planes[p][o]) &+ pixels[i])
          }
        case 5:
          let v = UInt8(truncatingIfNeeded: value(1))
          for yy in 0..<8 { for xx in 0..<8 { planes[p][(y + yy) * stride + x + xx] = v } }
        case 6:
          let colours = [UInt8(truncatingIfNeeded: value(1)), UInt8(truncatingIfNeeded: value(1))]
          for j in 0..<8 {
            var v = value(2)
            for i in 0..<8 {
              planes[p][(y + j) * stride + x + i] = colours[v & 1]
              v >>= 1
            }
          }
        case 7:
          copy(x, y)
        case 8:
          for i in 0..<64 { planes[p][(y + i / 8) * stride + x + i % 8] = UInt8(truncatingIfNeeded: value(1)) }
        default:
          return false
        }
      }
    }
    r.align32()
    return true
  }
}
