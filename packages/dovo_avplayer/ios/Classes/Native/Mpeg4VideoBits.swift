// OWNER: NAT-08
//
// Bit-level reading for Dovo's MPEG-4 Part 2 / H.263 decoder (Mpeg4VideoDecoder): a big-endian bit
// reader over a zero-padded copy of a packet (so the hot path never checks bounds) and the start
// code scan that splits a packet into its headers and pictures.

import Foundation

/// A packet copied into memory with zero bytes behind it, so a reader may look 8 bytes past its end.
final class M4vPacketBuffer {
  private(set) var bytes: UnsafeMutablePointer<UInt8>
  private(set) var count = 0
  private var capacity: Int

  static let padding = 16

  init(capacity: Int = 64 * 1024) {
    self.capacity = capacity
    bytes = .allocate(capacity: capacity + Self.padding)
    bytes.initialize(repeating: 0, count: capacity + Self.padding)
  }

  deinit { bytes.deallocate() }

  func load(_ data: Data) {
    if data.count > capacity {
      bytes.deallocate()
      capacity = data.count + data.count / 2
      bytes = .allocate(capacity: capacity + Self.padding)
    }
    count = data.count
    data.withUnsafeBytes { raw in
      if let base = raw.baseAddress { bytes.update(from: base.assumingMemoryBound(to: UInt8.self), count: count) }
    }
    (bytes + count).initialize(repeating: 0, count: Self.padding)
  }

  /// Offsets of the bytes after each 0x000001 prefix (the start code value's position).
  func startCodes(from: Int = 0, to end: Int? = nil) -> [Int] {
    let end = min(end ?? count, count)
    var out: [Int] = []
    var i = from
    while i + 3 <= end {
      if bytes[i + 2] > 1 {
        i += 3
      } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
        out.append(i + 3)
        i += 3
      } else {
        i += 1
      }
    }
    return out
  }

  /// Whether 23 zero bits (a start code prefix, or stuffing before one) begin at byte [i].
  func startCode(at i: Int) -> Bool {
    i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] < 2
  }
}

/// Reads big-endian bit fields from [start, end) of a padded buffer.
struct M4vBitReader {
  private let base: UnsafePointer<UInt8>
  /// The bit just past the readable data.
  let endBit: Int
  private(set) var position: Int

  init(_ buffer: M4vPacketBuffer, from byte: Int = 0, to end: Int? = nil) {
    base = UnsafePointer(buffer.bytes)
    position = byte * 8
    endBit = min(end ?? buffer.count, buffer.count) * 8
  }

  var bitsLeft: Int { endBit - position }
  var overrun: Bool { position > endBit }
  var isByteAligned: Bool { position & 7 == 0 }
  var bytePosition: Int { position >> 3 }

  /// The next [n] bits (n ≤ 32) without moving; zeros past the end of the data.
  @inline(__always)
  func peek(_ n: Int) -> UInt32 {
    let byte = position >> 3
    guard byte < (endBit >> 3) + 8 else { return 0 }
    let word = UInt64(bigEndian: UnsafeRawPointer(base + byte).loadUnaligned(as: UInt64.self))
    return UInt32(truncatingIfNeeded: (word << UInt64(position & 7)) >> UInt64(64 - n))
  }

  @inline(__always)
  mutating func skip(_ n: Int) { position += n }

  @inline(__always)
  mutating func read(_ n: Int) -> Int {
    guard n > 0 else { return 0 }
    let v = Int(peek(n))
    position += n
    return v
  }

  @inline(__always)
  mutating func flag() -> Bool { read(1) == 1 }

  /// Skips one marker bit (its value isn't checked: damaged streams still decode).
  @inline(__always)
  mutating func marker() { position += 1 }

  mutating func alignToByte() { position = (position + 7) & ~7 }

  mutating func seek(bit: Int) { position = bit }

  /// MPEG-4 next_start_code alignment: a 0 bit then 1 bits to the byte boundary.
  mutating func skipStuffing() {
    position += 1
    alignToByte()
  }

  /// Whether the next bits are a resync marker of [length] bits (length − 1 zeros then a one)
  /// after the byte-alignment stuffing (a 0 and then ones).
  func atResyncMarker(length: Int) -> Bool {
    var r = self
    // next_resync_marker: stuffing is "0" followed by "1"s up to the byte boundary.
    let stuffing = 8 - (r.position & 7)
    let s = Int(r.peek(stuffing))
    guard s == (1 << (stuffing - 1)) - 1 else { return false }
    r.skip(stuffing)
    return r.bitsLeft >= length && Int(r.peek(length)) == 1
  }

  /// Moves to the next byte position holding a resync marker of [length] bits, returning false at
  /// the end of the data.
  mutating func findResyncMarker(length: Int) -> Bool {
    var byte = (position + 7) >> 3
    while byte * 8 + length <= endBit {
      var probe = self
      probe.position = byte * 8
      if Int(probe.peek(length)) == 1 {
        position = byte * 8
        return true
      }
      byte += 1
    }
    return false
  }

  /// Reads a variable-length code from [vlc].
  @inline(__always)
  mutating func vlc(_ table: M4vVlc) -> Int? { table.read(&self) }
}
