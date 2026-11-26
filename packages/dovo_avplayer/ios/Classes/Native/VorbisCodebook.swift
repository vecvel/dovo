// OWNER: NAT-09
//
// Vorbis codebooks (Vorbis I specification, section 3): the entry lengths, the Huffman tree they
// imply, and the vector lookup table (types 1 and 2), unpacked once from the setup header. Decoding
// an entry is one table read for codes up to `fastBits` long and a short tree walk beyond.

import Foundation

final class VorbisCodebook {
  let dimensions: Int
  let entries: Int
  /// Entry values, `dimensions` floats per entry (empty without a lookup table).
  private(set) var vectors: [Float] = []
  var hasLookup: Bool { !vectors.isEmpty }

  private static let fastBits = 10
  /// Indexed by the next `fastBits` bits (first bit read in bit 0): entry << 5 | length, or -1.
  private var fast = [Int32](repeating: -1, count: 1 << VorbisCodebook.fastBits)
  /// The tree for longer codes: two slots per node; > 0 a child node, < 0 a leaf −(entry + 1).
  private var tree: [Int32] = [0, 0]
  /// The only entry of a single-entry codebook (decodes it from one bit).
  private var single: Int?

  enum SetupError: Error { case invalid }

  /// Reads one codebook from the setup header.
  init(_ b: inout NativeLsbBits) throws {
    guard b.read(24) == 0x564342 else { throw SetupError.invalid }
    dimensions = Int(b.read(16))
    entries = Int(b.read(24))
    guard entries > 0 else { throw SetupError.invalid }
    var lengths = [UInt8](repeating: 0, count: entries)
    if b.bit() {
      // Ordered: runs of entries with increasing lengths.
      var entry = 0
      var length = Int(b.read(5)) + 1
      while entry < entries {
        let count = Int(b.read(Self.ilog(entries - entry)))
        guard entry + count <= entries, length <= 32 else { throw SetupError.invalid }
        for i in entry..<(entry + count) { lengths[i] = UInt8(length) }
        entry += count
        length += 1
      }
    } else {
      let sparse = b.bit()
      for i in 0..<entries where !sparse || b.bit() {
        lengths[i] = UInt8(b.read(5) + 1)
      }
    }
    let lookup = Int(b.read(4))
    if lookup == 1 || lookup == 2 {
      let minimum = Self.unpackFloat(b.read(32))
      let delta = Self.unpackFloat(b.read(32))
      let valueBits = Int(b.read(4)) + 1
      let sequenceP = b.bit()
      let values = lookup == 1 ? Self.lookup1Values(entries, dimensions) : entries * dimensions
      guard values >= 0, values <= 1 << 24, dimensions > 0 else { throw SetupError.invalid }
      var multiplicands = [UInt32](repeating: 0, count: values)
      for i in 0..<values { multiplicands[i] = b.read(valueBits) }
      guard !b.exhausted else { throw SetupError.invalid }
      try unpackVectors(lookup: lookup, lengths: lengths, multiplicands: multiplicands, minimum: minimum,
                        delta: delta, sequenceP: sequenceP, values: values)
    } else if lookup != 0 {
      throw SetupError.invalid
    }
    guard !b.exhausted else { throw SetupError.invalid }
    try buildDecoder(lengths)
  }

  // MARK: - Setup

  /// The number of bits needed to hold [x] (`ilog` in the specification).
  static func ilog(_ x: Int) -> Int { x <= 0 ? 0 : Int.bitWidth - x.leadingZeroBitCount }

  /// `float32_unpack` (section 9.2.2).
  static func unpackFloat(_ x: UInt32) -> Float {
    var mantissa = Double(x & 0x1F_FFFF)
    if x & 0x8000_0000 != 0 { mantissa = -mantissa }
    let exponent = Int((x & 0x7FE0_0000) >> 21)
    return Float(mantissa * pow(2.0, Double(exponent - 788)))
  }

  /// `lookup1_values`: the largest r with r^dimensions ≤ entries.
  static func lookup1Values(_ entries: Int, _ dimensions: Int) -> Int {
    guard dimensions > 0 else { return 0 }
    var r = Int(pow(Double(entries), 1.0 / Double(dimensions)))
    func fits(_ v: Int) -> Bool {
      var p = 1
      for _ in 0..<dimensions {
        p *= v
        if p > entries { return false }
      }
      return true
    }
    while fits(r + 1) { r += 1 }
    while r > 0, !fits(r) { r -= 1 }
    return r
  }

  private func unpackVectors(lookup: Int, lengths: [UInt8], multiplicands: [UInt32], minimum: Float, delta: Float,
                             sequenceP: Bool, values: Int) throws {
    guard entries * dimensions <= 1 << 22 else { throw SetupError.invalid }
    var out = [Float](repeating: 0, count: entries * dimensions)
    for entry in 0..<entries where lengths[entry] > 0 {
      var last: Float = 0
      if lookup == 1 {
        var divisor = 1
        for i in 0..<dimensions {
          let offset = (entry / divisor) % values
          let value = Float(multiplicands[offset]) * delta + minimum + last
          out[entry * dimensions + i] = value
          if sequenceP { last = value }
          divisor *= values
        }
      } else {
        for i in 0..<dimensions {
          let value = Float(multiplicands[entry * dimensions + i]) * delta + minimum + last
          out[entry * dimensions + i] = value
          if sequenceP { last = value }
        }
      }
    }
    vectors = out
  }

  /// Assigns codewords in entry order (each entry takes the lowest free codeword of its length)
  /// and builds the lookup table and tree.
  private func buildDecoder(_ lengths: [UInt8]) throws {
    let used = lengths.indices.filter { lengths[$0] > 0 }
    if used.count == 1 {
      single = used[0]
      return
    }
    guard !used.isEmpty else { return }
    // available[l]: the lowest free codeword of length l, left-aligned in 32 bits (0: none).
    var available = [UInt32](repeating: 0, count: 33)
    var first = true
    for entry in used {
      let length = Int(lengths[entry])
      var code: UInt32 = 0
      if first {
        for l in 1...length { available[l] = l == 32 ? 1 : 1 << UInt32(32 - l) }
        first = false
      } else {
        var z = length
        while z > 0, available[z] == 0 { z -= 1 }
        guard z > 0 else { throw SetupError.invalid }
        code = available[z]
        available[z] = 0
        if z != length {
          var y = length
          while y > z {
            available[y] = code &+ (y == 32 ? 1 : 1 << UInt32(32 - y))
            y -= 1
          }
        }
      }
      insert(code: code, length: length, entry: entry)
    }
  }

  private func insert(code: UInt32, length: Int, entry: Int) {
    if length <= Self.fastBits {
      // Bit-reversed so the first bit read indexes bit 0.
      var reversed = 0
      for k in 0..<length where code & (1 << UInt32(31 - k)) != 0 { reversed |= 1 << k }
      let value = Int32(entry << 5 | length)
      for fill in 0..<(1 << (Self.fastBits - length)) { fast[reversed | fill << length] = value }
    }
    var node = 0
    for k in 0..<length {
      let bit = Int((code >> UInt32(31 - k)) & 1)
      let slot = node * 2 + bit
      if k == length - 1 {
        tree[slot] = -Int32(entry + 1)
      } else {
        if tree[slot] <= 0 {
          tree[slot] = Int32(tree.count / 2)
          tree += [0, 0]
        }
        node = Int(tree[slot])
      }
    }
  }

  // MARK: - Decoding

  /// The next entry number, or -1 at the end of the packet or on an invalid code.
  @inline(__always)
  func decode(_ b: inout NativeLsbBits) -> Int {
    if let single {
      b.skip(1)
      return b.exhausted ? -1 : single
    }
    let hit = fast[Int(b.peek(Self.fastBits))]
    if hit >= 0 {
      b.skip(Int(hit & 31))
      return b.exhausted ? -1 : Int(hit >> 5)
    }
    var node = 0
    for _ in 0..<32 {
      let next = tree[node * 2 + Int(b.read(1))]
      if b.exhausted { return -1 }
      if next < 0 { return Int(-next - 1) }
      if next == 0 { return -1 }
      node = Int(next)
    }
    return -1
  }

  /// The first value of the vector of [entry] (its `dimensions` values follow).
  @inline(__always)
  func vectorStart(_ entry: Int) -> Int { entry * dimensions }
}
