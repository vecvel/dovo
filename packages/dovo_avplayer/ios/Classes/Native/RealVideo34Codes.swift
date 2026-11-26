// OWNER: NAT-06
//
// The variable-length codes of RealVideo 3.0 and 4.0 (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia):
// the code sets chosen by the quantiser (coded block patterns, the coefficient patterns of the
// first, middle and last 2×2 groups of a 4×4 block, and large coefficients), RealVideo 4.0's
// intra mode and macroblock type codes, and the interleaved exponential-Golomb numbers both
// versions use for vectors, macroblock types and skip runs.
//
// Every table is built once into a two-level lookup: one read of the first nine bits resolves
// most codes; longer ones take a second, smaller read.

import Foundation

/// A prefix code decoded through a two-level lookup.
struct RealVideo34Code {
  private static let rootBits = 9
  /// Entry: symbol << 8 | length for a code that ends in this level; for a second-level table,
  /// offset << 8 | 0x80 | its index width.
  private let table: [Int32]

  /// Codes with their lengths and symbols (codes up to 25 bits).
  init(codes: [(code: UInt32, length: Int, symbol: Int)]) {
    let root = Self.rootBits
    var table = [Int32](repeating: 0, count: 1 << root)
    // Codes that fit the first level fill every entry they prefix.
    for c in codes where c.length <= root {
      let base = Int(c.code) << (root - c.length)
      for k in 0..<(1 << (root - c.length)) { table[base + k] = Int32(c.symbol) << 8 | Int32(c.length) }
    }
    // Longer codes: one second-level table per first-level prefix, as wide as its longest code.
    var groups: [Int: [(code: UInt32, length: Int, symbol: Int)]] = [:]
    for c in codes where c.length > root { groups[Int(c.code >> UInt32(c.length - root)), default: []].append(c) }
    for (prefix, list) in groups.sorted(by: { $0.key < $1.key }) {
      let width = list.map(\.length).max()! - root
      let offset = table.count
      table += [Int32](repeating: 0, count: 1 << width)
      for c in list {
        let rest = Int(c.code) & ((1 << (c.length - root)) - 1)
        let base = rest << (width - (c.length - root))
        for k in 0..<(1 << (width - (c.length - root))) {
          table[offset + base + k] = Int32(c.symbol) << 8 | Int32(c.length - root)
        }
      }
      table[prefix] = Int32(offset) << 8 | 0x80 | Int32(width)
    }
    self.table = table
  }

  /// Canonical codes from lengths in symbol order: shorter codes first, equal lengths in symbol
  /// order (a length of 0: no code). [symbols] maps an index to its symbol.
  init(lengths: [Int], symbols: (Int) -> Int) {
    var counts = [Int](repeating: 0, count: 33)
    for l in lengths where l > 0 { counts[l] += 1 }
    var next = [UInt32](repeating: 0, count: 33)
    for l in 1..<33 { next[l] = (next[l - 1] + UInt32(counts[l - 1])) << 1 }
    var codes: [(UInt32, Int, Int)] = []
    for (i, l) in lengths.enumerated() where l > 0 {
      codes.append((next[l], l, symbols(i)))
      next[l] += 1
    }
    self.init(codes: codes.map { (code: $0.0, length: $0.1, symbol: $0.2) })
  }

  /// Codes in code order given by their lengths (each the next value at its length).
  init(orderedLengths: [Int], symbols: [Int]) {
    var accumulator: UInt64 = 0
    var codes: [(code: UInt32, length: Int, symbol: Int)] = []
    for (i, l) in orderedLengths.enumerated() where l > 0 {
      codes.append((UInt32(accumulator >> UInt64(32 - l)), l, symbols[i]))
      accumulator += 1 << UInt64(32 - l)
    }
    self.init(codes: codes)
  }

  /// The next symbol, or nil for bits that are no code.
  @inline(__always)
  func read(_ r: inout M4vBitReader) -> Int? {
    let root = Self.rootBits
    var entry = table.withUnsafeBufferPointer { $0[Int(r.peek(root))] }
    if entry & 0x80 != 0 {
      r.skip(root)
      let width = Int(entry & 0x7F)
      entry = table.withUnsafeBufferPointer { $0[Int(entry >> 8) + Int(r.peek(width))] }
    }
    let length = Int(entry & 0x7F)
    guard length > 0 else { return nil }
    r.skip(length)
    return Int(entry >> 8)
  }
}

extension M4vBitReader {
  /// An interleaved exponential-Golomb number: each data bit follows a 0, a 1 ends it.
  @inline(__always)
  mutating func interleavedGolomb() -> Int? {
    var value = 1
    while read(1) == 0 {
      value = value << 1 | read(1)
      guard value < 1 << 30, !overrun else { return nil }
    }
    return value - 1
  }

  /// The signed form: 1, −1, 2, −2, … for 1, 2, 3, 4, ….
  @inline(__always)
  mutating func interleavedSignedGolomb() -> Int? {
    guard let k = interleavedGolomb() else { return nil }
    return k & 1 != 0 ? (k + 1) >> 1 : -(k >> 1)
  }
}

/// One quantiser's code set.
final class RealVideo34CodeSet {
  /// Coded block pattern: the pattern code ([0] normal, [1] 16×16 intra) and the codes of the
  /// 2×2 groups by the number of groups coded.
  let pattern: [RealVideo34Code]
  let groups: [[RealVideo34Code]]
  /// The first 2×2 group's code per block kind, then the middle and last groups' per luma / chroma.
  let first: [RealVideo34Code]
  let second: [RealVideo34Code]
  let third: [RealVideo34Code]
  let coefficient: RealVideo34Code

  private init(pattern: [RealVideo34Code], groups: [[RealVideo34Code]], first: [RealVideo34Code],
               second: [RealVideo34Code], third: [RealVideo34Code], coefficient: RealVideo34Code) {
    self.pattern = pattern
    self.groups = groups
    self.first = first
    self.second = second
    self.third = third
    self.coefficient = coefficient
  }

  /// Four coefficient-level fields (0…2 each) of a base-3 number, two bits each.
  private static func fields(_ v: Int) -> Int {
    (v / 27) << 6 | (v / 9 % 3) << 4 | (v / 3 % 3) << 2 | v % 3
  }

  private static func lengths(_ text: String) -> [Int] { text.utf8.map { Int($0) - 97 } }

  private static func patternCode(_ text: String) -> RealVideo34Code {
    RealVideo34Code(lengths: lengths(text)) { fields($0 >> 4) << 4 | ($0 & 15) }
  }

  private static func firstCode(_ text: String) -> RealVideo34Code {
    RealVideo34Code(lengths: lengths(text)) { fields($0 >> 3) << 3 | ($0 & 7) }
  }

  private static func groupCode(_ text: String) -> RealVideo34Code {
    RealVideo34Code(lengths: lengths(text)) { fields($0) }
  }

  private static func cbpCode(_ text: String) -> RealVideo34Code {
    RealVideo34Code(lengths: lengths(text)) { Int(RealVideo34Tables.cbpCode[$0]) }
  }

  private static func plainCode(_ text: String) -> RealVideo34Code {
    RealVideo34Code(lengths: lengths(text)) { $0 }
  }

  /// The intra sets (five), built on first use.
  static let intra: [RealVideo34CodeSet] = (0..<5).map { i in
    let t = RealVideo34Tables.self
    return RealVideo34CodeSet(
      pattern: (0..<2).map { patternCode(t.intraPatternLengths[i * 2 + $0]) },
      groups: (0..<2).map { j in (0..<4).map { k in cbpCode(t.intraCbpLengths[i * 8 + j + k * 2]) } },
      first: (0..<4).map { firstCode(t.intraFirstLengths[i * 4 + $0]) },
      second: (0..<2).map { groupCode(t.intraSecondLengths[i * 2 + $0]) },
      third: (0..<2).map { groupCode(t.intraThirdLengths[i * 2 + $0]) },
      coefficient: plainCode(t.intraCoefficientLengths[i]))
  }

  /// The inter sets (seven), built on first use.
  static let inter: [RealVideo34CodeSet] = (0..<7).map { i in
    let t = RealVideo34Tables.self
    return RealVideo34CodeSet(
      pattern: [patternCode(t.interPatternLengths[i])],
      groups: [(0..<4).map { cbpCode(t.interCbpLengths[i * 4 + $0]) }],
      first: (0..<2).map { firstCode(t.interFirstLengths[i * 2 + $0]) },
      second: (0..<2).map { groupCode(t.interSecondLengths[i * 2 + $0]) },
      third: (0..<2).map { groupCode(t.interThirdLengths[i * 2 + $0]) },
      coefficient: plainCode(t.interCoefficientLengths[i]))
  }

  /// The set for a quantiser, the slice's set modifier and the block kind.
  static func choose(quant: Int, modifier: Int, inter: Bool) -> RealVideo34CodeSet {
    var q = quant
    if modifier == 2, q < 19 {
      q += 10
    } else if modifier != 0, q < 26 {
      q += 5
    }
    q = max(0, min(31, q))
    let index = Int(RealVideo34Tables.quantToSet[(inter ? 32 : 0) + q])
    return inter ? Self.inter[min(index, 6)] : Self.intra[min(index, 4)]
  }
}

/// RealVideo 4.0's intra mode and macroblock type codes.
enum RealVideo40Codes {
  private static func pairs(_ list: [UInt8], from: Int, count: Int) -> RealVideo34Code {
    let slice = Array(list[from..<(from + 2 * count)])
    return RealVideo34Code(orderedLengths: stride(from: 1, to: slice.count, by: 2).map { Int(slice[$0]) },
                           symbols: stride(from: 0, to: slice.count, by: 2).map { Int(slice[$0]) })
  }

  /// The four top-row modes of a macroblock on a slice's first row, as a 4-bit pattern.
  static let topModes = pairs(RealVideo34Tables.rv40TopModes, from: 0, count: 16)

  /// Two modes at once for the 20 common neighbour patterns: symbol = first << 4 | second.
  static let pairModes: [RealVideo34Code] = (0..<20).map { k in
    RealVideo34Code(orderedLengths: (0..<81).map { Int(RealVideo34Tables.rv40PairLengths[k * 81 + $0]) },
                    symbols: (0..<81).map { Int(RealVideo34Tables.rv40PairSymbols[k * 81 + $0]) })
  }

  /// One mode by (top mode + 10 × left mode); every tenth table is unused.
  static let singleModes: [RealVideo34Code?] = (0..<90).map { $0 % 10 == 9 ? nil : pairs(RealVideo34Tables.rv40SingleModes, from: $0 * 18, count: 9) }

  static let pTypes: [RealVideo34Code] = (0..<7).map { pairs(RealVideo34Tables.rv40PTypes, from: $0 * 16, count: 8) }
  static let bTypes: [RealVideo34Code] = (0..<6).map { pairs(RealVideo34Tables.rv40BTypes, from: $0 * 14, count: 7) }
}
