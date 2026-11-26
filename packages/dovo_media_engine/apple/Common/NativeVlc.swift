// OWNER: NAT-09
//
// Prefix-code (Huffman) tables read most significant bit first, for the WMA decoders
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5): a primary lookup of a few bits plus sub-tables
// for longer codes, so a symbol costs one or two table reads.

import Foundation

final class NativeVlc {
  /// Returned for a bit pattern no code starts with.
  static let invalid = Int32.min

  /// Per entry: a symbol (or a sub-table offset) and the bits it takes (negative: a sub-table
  /// indexed by that many more bits; zero: no code).
  private var symbols: [Int32] = []
  private var lengths: [Int8] = []
  private let bits: Int

  /// Codes given as right-aligned values of their lengths; [symbols] default to the indices.
  init(codes: [UInt32], lengths: [UInt8], symbols: [Int32]? = nil, bits: Int = 9) {
    self.bits = bits
    var list: [(code: UInt32, length: Int, symbol: Int32)] = []
    for i in codes.indices where lengths[i] > 0 {
      list.append((codes[i], Int(lengths[i]), symbols?[i] ?? Int32(i)))
    }
    self.symbols = [Int32](repeating: 0, count: 1 << bits)
    self.lengths = [Int8](repeating: 0, count: 1 << bits)
    build(offset: 0, bits: bits, list)
  }

  /// Codes assigned in table order: each entry takes the next free code of its length after the
  /// previous entry's code (tables listed leaf by leaf, left to right). [offset] is added to every
  /// symbol.
  convenience init(lengthsInOrder lengths: [UInt8], symbols: [Int32], offset: Int32 = 0, bits: Int = 9) {
    var codes = [UInt32](repeating: 0, count: lengths.count)
    var next: UInt64 = 0
    for (i, length) in lengths.enumerated() where length > 0 {
      codes[i] = UInt32(truncatingIfNeeded: next >> UInt64(32 - Int(length)))
      next += 1 << UInt64(32 - Int(length))
    }
    self.init(codes: codes, lengths: lengths, symbols: symbols.map { $0 + offset }, bits: bits)
  }

  /// `[symbol, length]` pairs in table order.
  convenience init(pairs: [[Int]], offset: Int32 = 0, bits: Int = 9) {
    self.init(lengthsInOrder: pairs.map { UInt8($0[1]) }, symbols: pairs.map { Int32($0[0]) }, offset: offset, bits: bits)
  }

  private func build(offset: Int, bits: Int, _ list: [(code: UInt32, length: Int, symbol: Int32)]) {
    var longer: [UInt32: [(code: UInt32, length: Int, symbol: Int32)]] = [:]
    for entry in list {
      if entry.length <= bits {
        let first = offset + Int(entry.code << UInt32(bits - entry.length))
        for i in first..<(first + (1 << (bits - entry.length))) {
          symbols[i] = entry.symbol
          lengths[i] = Int8(entry.length)
        }
      } else {
        let rest = entry.length - bits
        let prefix = entry.code >> UInt32(rest)
        longer[prefix, default: []].append((entry.code & ((1 << UInt32(rest)) - 1), rest, entry.symbol))
      }
    }
    for (prefix, group) in longer.sorted(by: { $0.key < $1.key }) {
      let subBits = min(group.map(\.length).max() ?? 1, self.bits)
      let subOffset = symbols.count
      symbols += [Int32](repeating: 0, count: 1 << subBits)
      lengths += [Int8](repeating: 0, count: 1 << subBits)
      symbols[offset + Int(prefix)] = Int32(subOffset)
      lengths[offset + Int(prefix)] = Int8(-subBits)
      build(offset: subOffset, bits: subBits, group)
    }
  }

  /// The next symbol, or [invalid].
  @inline(__always)
  func read(_ b: inout NativeMsbBits) -> Int32 {
    var offset = 0, n = bits
    while true {
      let i = offset + Int(b.peek(n))
      let length = lengths[i]
      if length > 0 {
        b.skip(Int(length))
        return symbols[i]
      }
      b.skip(n)
      if length == 0 { return Self.invalid }
      offset = Int(symbols[i])
      n = Int(-length)
    }
  }
}
