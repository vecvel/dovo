// OWNER: NAT-09
//
// Bit readers over borrowed bytes for the phase-5 audio decoders (docs/v1.2/player/NATIVE_ENGINE.md):
// they read straight from a packet's memory (no copy per packet), loading one 64-bit window per
// read. Vorbis packs its fields least-significant bit first (`NativeLsbBits`); WMA packs them most
// significant first (`NativeMsbBits`). Reading past the end yields zeros and marks the reader
// exhausted, which the decoders treat as the end of the packet.
//
// The pointers are only valid while the bytes they borrow are (inside `withUnsafeBytes`, or a
// buffer the decoder owns).

import Foundation

/// Least-significant-bit-first fields (Vorbis I, section 2).
struct NativeLsbBits {
  private let base: UnsafePointer<UInt8>
  private let count: Int
  /// The position in bits.
  private(set) var position = 0

  init(_ base: UnsafePointer<UInt8>, count: Int) {
    self.base = base
    self.count = count
  }

  var bitCount: Int { count * 8 }
  /// True once a read went past the end (the Vorbis end-of-packet condition).
  var exhausted: Bool { position > count * 8 }

  /// The next 64 bits from the byte holding [position], least significant first.
  @inline(__always)
  private func window(_ byte: Int) -> UInt64 {
    if byte + 8 <= count {
      return UInt64(littleEndian: UnsafeRawPointer(base + byte).loadUnaligned(as: UInt64.self))
    }
    var w: UInt64 = 0
    var k = 0
    while byte + k < count, k < 8 {
      w |= UInt64(base[byte + k]) << UInt64(8 * k)
      k += 1
    }
    return w
  }

  /// [n] bits (0–32) without moving.
  @inline(__always)
  func peek(_ n: Int) -> UInt32 {
    let byte = position >> 3
    guard n > 0, byte < count else { return 0 }
    let w = window(byte) >> UInt64(position & 7)
    return UInt32(truncatingIfNeeded: w & ((1 << UInt64(n)) - 1))
  }

  /// [n] bits (0–32); past the end the missing bits read as zeros.
  @inline(__always)
  mutating func read(_ n: Int) -> UInt32 {
    let value = peek(n)
    position += n
    return value
  }

  @inline(__always)
  mutating func bit() -> Bool { read(1) == 1 }

  @inline(__always)
  mutating func skip(_ n: Int) { position += n }
}

/// Most-significant-bit-first fields (WMA).
struct NativeMsbBits {
  private let base: UnsafePointer<UInt8>
  private let count: Int
  /// Bits that may be read (≤ count × 8).
  let limit: Int
  /// The position in bits.
  private(set) var position: Int

  init(_ base: UnsafePointer<UInt8>, count: Int, bitLimit: Int? = nil, bitOffset: Int = 0) {
    self.base = base
    self.count = count
    limit = min(bitLimit ?? count * 8, count * 8)
    position = bitOffset
  }

  var bitsLeft: Int { limit - position }
  var exhausted: Bool { position > limit }

  @inline(__always)
  private func window(_ byte: Int) -> UInt64 {
    if byte + 8 <= count {
      return UInt64(bigEndian: UnsafeRawPointer(base + byte).loadUnaligned(as: UInt64.self))
    }
    var w: UInt64 = 0
    for k in 0..<8 {
      w = w << 8 | (byte + k < count ? UInt64(base[byte + k]) : 0)
    }
    return w
  }

  /// [n] bits (0–32) without moving.
  @inline(__always)
  func peek(_ n: Int) -> UInt32 {
    let byte = position >> 3
    guard n > 0, byte < count else { return 0 }
    return UInt32(truncatingIfNeeded: (window(byte) << UInt64(position & 7)) >> UInt64(64 - n))
  }

  @inline(__always)
  mutating func read(_ n: Int) -> UInt32 {
    let value = peek(n)
    position += n
    return value
  }

  /// [n] bits (0–32) as an Int.
  @inline(__always)
  mutating func int(_ n: Int) -> Int { Int(read(n)) }

  /// [n] bits as a two's complement value.
  @inline(__always)
  mutating func readSigned(_ n: Int) -> Int {
    guard n > 0 else { return 0 }
    let raw = Int(read(n))
    return raw >= 1 << (n - 1) ? raw - (1 << n) : raw
  }

  @inline(__always)
  mutating func bit() -> Bool { read(1) == 1 }

  @inline(__always)
  mutating func skip(_ n: Int) { position += n }

  mutating func seek(toBit bit: Int) { position = bit }
}

/// Collects bit runs MSB first into a buffer the decoder owns (the WMA bit reservoirs, where a
/// frame continues in the next packet).
final class NativeBitReservoir {
  let capacity: Int
  let bytes: UnsafeMutablePointer<UInt8>
  /// Valid bits, counted from the start of the buffer.
  private(set) var bitCount = 0

  init(capacity: Int) {
    self.capacity = capacity
    bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity + 8)
    bytes.initialize(repeating: 0, count: capacity + 8)
  }

  deinit { bytes.deallocate() }

  /// Empties the buffer and leaves [lead] zero bits at its start (so a copy keeps the source's
  /// alignment within a byte).
  func reset(lead: Int = 0) {
    bitCount = 0
    if lead > 0 { bytes[0] = 0 }
    bitCount = lead
  }

  /// Whether [bits] more fit.
  func fits(_ bits: Int) -> Bool { (bitCount + bits + 7) >> 3 <= capacity }

  /// Appends [n] bits read from [source].
  func append(_ source: inout NativeMsbBits, _ n: Int) {
    var left = n
    while left > 0 {
      let take = min(left, 24)
      write(source.read(take), take)
      left -= take
    }
  }

  /// Appends the low [n] (≤ 24) bits of [value].
  @inline(__always)
  func write(_ value: UInt32, _ n: Int) {
    var left = n
    while left > 0 {
      let byte = bitCount >> 3, used = bitCount & 7
      let room = 8 - used
      let take = min(room, left)
      let chunk = UInt8(truncatingIfNeeded: (value >> UInt32(left - take)) & ((1 << UInt32(take)) - 1))
      let shifted = chunk << UInt8(room - take)
      bytes[byte] = used == 0 ? shifted : bytes[byte] | shifted
      bitCount += take
      left -= take
    }
    bytes[(bitCount + 7) >> 3] = 0
  }

  /// A reader over the collected bits, starting at [offset].
  func reader(from offset: Int) -> NativeMsbBits {
    NativeMsbBits(UnsafePointer(bytes), count: (bitCount + 7) >> 3, bitLimit: bitCount, bitOffset: offset)
  }
}
