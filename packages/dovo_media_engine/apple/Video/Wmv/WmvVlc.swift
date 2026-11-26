// OWNER: NAT-08
//
// Multi-level variable-length code lookup for codes up to 32 bits (Dovo's Windows Media Video 7/8
// decoder: macroblock patterns run to 21 bits, motion vectors to 17, J-frame tables to 16). A root
// table of a few bits resolves the short, common codes in one step; longer codes walk sub-tables.

import Foundation

struct WmvVlc {
  private struct Entry {
    /// The symbol (leaf) or the sub-table's offset (link).
    var value: Int32 = 0
    /// Bits a leaf consumes at its level; 0 for a link or an empty entry.
    var length: UInt8 = 0
    /// A link's sub-table width; 0 for a leaf or an empty entry.
    var subBits: UInt8 = 0
  }

  private var entries: [Entry] = []
  private let rootBits: Int

  /// [codes] and [lengths] per symbol; [symbols] gives each one's value (its index by default).
  init(codes: [UInt32], lengths: [UInt8], symbols: [Int]? = nil, rootBits: Int = 9) {
    var list: [(code: UInt32, length: Int, symbol: Int)] = []
    for i in codes.indices where lengths[i] > 0 {
      list.append((codes[i], Int(lengths[i]), symbols?[i] ?? i))
    }
    self.rootBits = rootBits
    _ = build(list, bits: rootBits)
  }

  /// Codes assigned in list order from their lengths alone (each next code follows the previous).
  init(symbols: [Int], lengths: [UInt8], rootBits: Int = 9) {
    var codes: [UInt32] = []
    var next: UInt64 = 0
    for length in lengths {
      let n = UInt64(length)
      codes.append(n == 0 ? 0 : UInt32(truncatingIfNeeded: next >> (32 - n)))
      if n > 0 { next += 1 << (32 - n) }
    }
    self.init(codes: codes, lengths: lengths, symbols: symbols, rootBits: rootBits)
  }

  /// Builds the table for [list] (codes relative to this level) and returns its offset.
  private mutating func build(_ list: [(code: UInt32, length: Int, symbol: Int)], bits: Int) -> Int {
    let offset = entries.count
    entries.append(contentsOf: repeatElement(Entry(), count: 1 << bits))
    var longer: [Int: [(code: UInt32, length: Int, symbol: Int)]] = [:]
    for item in list {
      if item.length <= bits {
        let base = Int(item.code) << (bits - item.length)
        for fill in 0..<(1 << (bits - item.length)) {
          entries[offset + base + fill] = Entry(value: Int32(item.symbol), length: UInt8(item.length), subBits: 0)
        }
      } else {
        let rest = item.length - bits
        let prefix = Int(item.code >> UInt32(rest))
        let suffix = item.code & ((1 << UInt32(rest)) - 1)
        longer[prefix, default: []].append((suffix, rest, item.symbol))
      }
    }
    for (prefix, group) in longer.sorted(by: { $0.key < $1.key }) {
      let sub = min(group.map(\.length).max() ?? 1, 8)
      let at = build(group, bits: sub)
      entries[offset + prefix] = Entry(value: Int32(at), length: 0, subBits: UInt8(sub))
    }
    return offset
  }

  /// The next code's symbol (the reader moves past it), or nil for a code not in the table.
  @inline(__always)
  func read(_ r: inout M4vBitReader) -> Int? {
    var offset = 0
    var bits = rootBits
    while true {
      let e = entries[offset + Int(r.peek(bits))]
      if e.length > 0 {
        r.skip(Int(e.length))
        return Int(e.value)
      }
      guard e.subBits > 0 else { return nil }
      r.skip(bits)
      offset = Int(e.value)
      bits = Int(e.subBits)
    }
  }
}
