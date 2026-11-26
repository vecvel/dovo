// OWNER: NAT-06
//
// Bitstream reading shared by the software video decoders (NativeVideoDecoder.swift): a fast
// big-endian bit reader over a padded packet buffer, and multi-level lookup tables for variable
// length codes.

import Foundation

/// Bytes of zero padding kept after every buffer a `VideoBitReader` reads, so a 64-bit window
/// load never runs past the allocation.
let videoBitPadding = 16

/// A reusable, padded copy of a packet (no allocation per packet once it has grown).
final class VideoPacketBuffer {
  private(set) var bytes: UnsafeMutablePointer<UInt8>
  private(set) var capacity: Int
  /// The payload length (the padding after it is zero).
  private(set) var count = 0

  init(capacity: Int = 64 * 1024) {
    self.capacity = max(capacity, 64)
    bytes = .allocate(capacity: self.capacity + videoBitPadding)
    bytes.initialize(repeating: 0, count: self.capacity + videoBitPadding)
  }

  deinit { bytes.deallocate() }

  private func reserve(_ n: Int) {
    guard n > capacity else { return }
    bytes.deallocate()
    capacity = max(n, capacity * 2)
    bytes = .allocate(capacity: capacity + videoBitPadding)
    bytes.initialize(repeating: 0, count: capacity + videoBitPadding)
  }

  /// Copies [source] in as is.
  func load(_ source: UnsafeRawBufferPointer) {
    reserve(source.count)
    if let base = source.baseAddress { memcpy(bytes, base, source.count) }
    count = source.count
    memset(bytes + count, 0, videoBitPadding)
  }

  /// Copies [source] in, dropping start-code emulation prevention bytes (0x03 after two zero
  /// bytes, when the next byte is 0–3), as SMPTE 421M Annex E and H.26x streams use.
  func loadUnescaped(_ source: UnsafeRawBufferPointer) {
    reserve(source.count)
    let n = source.count
    var out = 0
    var zeros = 0
    var i = 0
    while i < n {
      let b = source[i]
      if zeros >= 2, b == 3, i + 1 < n, source[i + 1] <= 3 {
        zeros = 0
        i += 1
        continue
      }
      bytes[out] = b
      out += 1
      zeros = b == 0 ? zeros + 1 : 0
      i += 1
    }
    count = out
    memset(bytes + count, 0, videoBitPadding)
  }

  func reader(bitOffset: Int = 0) -> VideoBitReader {
    VideoBitReader(UnsafePointer(bytes), count: count, bitOffset: bitOffset)
  }
}

/// Reads big-endian bit fields from a buffer padded with `videoBitPadding` zero bytes. Reads past
/// the end return zeros (callers check `bitsLeft` where an overrun matters).
struct VideoBitReader {
  let base: UnsafePointer<UInt8>
  let count: Int
  var position: Int

  init(_ base: UnsafePointer<UInt8>, count: Int, bitOffset: Int = 0) {
    self.base = base
    self.count = count
    position = bitOffset
  }

  var bitCount: Int { count &* 8 }
  var bitsLeft: Int { bitCount &- position }

  /// The next 64 bits, MSB first.
  @inline(__always)
  func window() -> UInt64 {
    let byte = min(position &>> 3, count)
    let raw = UnsafeRawPointer(base + byte).loadUnaligned(as: UInt64.self)
    return UInt64(bigEndian: raw) &<< UInt64(position & 7)
  }

  /// [n] bits (1–32) without moving.
  @inline(__always)
  func peek(_ n: Int) -> Int {
    Int(truncatingIfNeeded: window() &>> UInt64(64 &- n))
  }

  /// [n] bits (0–32).
  @inline(__always)
  mutating func read(_ n: Int) -> Int {
    guard n > 0 else { return 0 }
    let v = peek(n)
    position &+= n
    return v
  }

  @inline(__always)
  mutating func bit() -> Int {
    let v = Int(base[min(position &>> 3, count)] &>> UInt8(7 &- (position & 7))) & 1
    position &+= 1
    return v
  }

  @inline(__always)
  mutating func flag() -> Bool { bit() != 0 }

  @inline(__always)
  mutating func skip(_ n: Int) { position &+= n }

  mutating func alignToByte() { position = (position &+ 7) & ~7 }

  /// "0" → 0, "10" → 1, "11" → 2.
  @inline(__always)
  mutating func decode012() -> Int {
    bit() == 0 ? 0 : bit() &+ 1
  }

  /// "1" → 0, "01" → 1, "00" → 2.
  @inline(__always)
  mutating func decode210() -> Int {
    bit() == 1 ? 0 : 2 &- bit()
  }

  /// Counts bits until one equal to [stop] is read (and consumed), reading at most [limit] bits.
  @inline(__always)
  mutating func unary(stop: Int, limit: Int) -> Int {
    var n = 0
    while n < limit, bit() != stop { n &+= 1 }
    return n
  }

  /// Decodes one code of [vlc]; -1 for a code not in the table.
  @inline(__always)
  mutating func vlc(_ table: VideoVlc) -> Int {
    var bits = table.rootBits
    var index = peek(bits)
    var entry = table.entries[index]
    while entry < 0 {
      // A subtable: its index is the low 24 bits, its width the next 7.
      position &+= bits
      bits = Int((entry &>> 24) & 0x7F)
      index = Int(entry & 0xFFFFFF) &+ peek(bits)
      entry = table.entries[index]
    }
    let length = Int(entry & 0xFF)
    if length == 0 { return -1 }
    position &+= length
    return Int(entry &>> 8)
  }
}

/// A lookup table for a set of prefix codes: a root table indexed by the next [rootBits] bits, and
/// subtables for longer codes. Entries pack `symbol << 8 | length` (length 0 marks an invalid code)
/// or, negative, a subtable reference. Built once per code set and shared.
final class VideoVlc {
  let rootBits: Int
  let entries: UnsafeMutablePointer<Int32>
  let entryCount: Int

  /// [codes]/[lengths] give each symbol's code (right-aligned) and length; a length of 0 means the
  /// symbol is unused. [symbols] maps positions to symbol values (default: the position).
  init(codes: [UInt32], lengths: [UInt8], symbols: [Int]? = nil, rootBits: Int) {
    precondition(codes.count == lengths.count)
    var list: [(code: UInt32, length: Int, symbol: Int)] = []
    for i in codes.indices where lengths[i] > 0 {
      list.append((codes[i], Int(lengths[i]), symbols?[i] ?? i))
    }
    self.rootBits = rootBits
    var table: [Int32] = []
    VideoVlc.build(list, prefix: 0, prefixLength: 0, bits: rootBits, into: &table)
    entryCount = table.count
    entries = .allocate(capacity: table.count)
    entries.initialize(from: table, count: table.count)
  }

  /// Convenience for tables stored as [code, length] pairs.
  convenience init(pairs: [(UInt32, UInt8)], rootBits: Int) {
    self.init(codes: pairs.map { $0.0 }, lengths: pairs.map { $0.1 }, rootBits: rootBits)
  }

  deinit { entries.deallocate() }

  private static func build(_ codes: [(code: UInt32, length: Int, symbol: Int)], prefix: UInt32,
                            prefixLength: Int, bits: Int, into table: inout [Int32]) {
    let start = table.count
    table.append(contentsOf: repeatElement(0, count: 1 << bits))
    var longer: [Int: [(code: UInt32, length: Int, symbol: Int)]] = [:]
    for c in codes {
      let rest = c.length - prefixLength
      guard rest > 0 else { continue }
      // Keep only the codes under this prefix.
      if prefixLength > 0, c.code >> UInt32(rest) != prefix { continue }
      let tail = c.code & ((UInt32(1) << UInt32(rest)) - 1)
      if rest <= bits {
        let first = Int(tail) << (bits - rest)
        let value = Int32(c.symbol) << 8 | Int32(rest)
        for k in 0..<(1 << (bits - rest)) where table[start + first + k] == 0 {
          table[start + first + k] = value
        }
      } else {
        let slot = Int(tail >> UInt32(rest - bits))
        longer[slot, default: []].append(c)
      }
    }
    for (slot, group) in longer.sorted(by: { $0.key < $1.key }) {
      let subPrefixLength = prefixLength + bits
      let maxRest = group.map { $0.length - subPrefixLength }.max() ?? 1
      let subBits = min(maxRest, max(bits, 6))
      let subPrefix = (prefixLength > 0 ? prefix << UInt32(bits) : 0) | UInt32(slot)
      let offset = table.count
      build(group, prefix: subPrefix, prefixLength: subPrefixLength, bits: subBits, into: &table)
      table[start + slot] = Int32(bitPattern: 0x8000_0000 | UInt32(subBits) << 24 | UInt32(offset))
    }
  }
}
