// Monkey's Audio residuals (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): the entropy layer of
// Dovo's own decoder. Three generations of coding:
//
//   - before 3.86: plain adaptive Rice codes in a bit stream. A frame's channels come one after the
//     other; the parameter is re-derived from the running sum (the first 5 values use 10 bits, the
//     next 59 the mean so far, then a 64-value sliding window with hysteresis);
//   - 3.86 to 3.89: Rice codes with one running sum per channel that moves the parameter up or down
//     a step at a time (from 3.89, every 16 zeros of the unary prefix also widen it by 4);
//   - from 3.90: a 32-bit range coder. The quotient comes from a fixed 22-entry frequency model with
//     an escape; 3.90–3.98 then read the remainder as k − 1 raw bits (k following the running sum,
//     wider escapes split in two from 3.91), 3.99 divides by a pivot of a 32nd of the running sum.
//     3.90–3.92 code each channel's whole frame in turn (restarting the coder in between, one byte
//     back); from 3.93 the channels alternate sample by sample.
// Every value ends with a zigzag fold (odd → positive).
//
// Frames are stored as little-endian 32-bit words read from the top bit down; `ApeFrameBytes` swaps
// them once into memory the decoder owns, padded with zeros. Reading past the coded bytes yields
// zeros; the range coder also flags it, which ends the frame (the samples before stay).

import Foundation

/// A frame's bytes in coding order, with zero padding after them.
final class ApeFrameBytes {
  static let padding = 32
  private(set) var base: UnsafeMutablePointer<UInt8>
  private var capacity: Int
  /// Coded bytes (the coders' end).
  private(set) var count = 0

  init() {
    capacity = 1 << 16
    base = .allocate(capacity: capacity + Self.padding)
  }

  deinit { base.deallocate() }

  /// Copies [payload]'s whole words, swapped, followed by [tail] zero bytes that still count as data
  /// (old streams read slightly past their last word).
  func load(_ payload: UnsafeRawBufferPointer, tail: Int) {
    let words = payload.count / 4
    let total = words * 4 + tail
    if total > capacity {
      base.deallocate()
      capacity = max(total, capacity * 2)
      base = .allocate(capacity: capacity + Self.padding)
    }
    if let source = payload.baseAddress {
      let out = UnsafeMutableRawPointer(base)
      for w in 0..<words {
        let v = UInt32(littleEndian: source.loadUnaligned(fromByteOffset: w * 4, as: UInt32.self))
        out.storeBytes(of: v.bigEndian, toByteOffset: w * 4, as: UInt32.self)
      }
    }
    (base + words * 4).initialize(repeating: 0, count: tail + Self.padding)
    count = total
  }
}

/// Most-significant-bit-first reading over `ApeFrameBytes` (streams before 3.90).
struct ApeBitReader {
  private let base: UnsafePointer<UInt8>
  /// Bits that count as data.
  let limit: Int
  /// The last byte an 8-byte load may start at.
  private let lastLoad: Int
  private(set) var position: Int

  init(_ bytes: ApeFrameBytes, bit: Int) {
    base = UnsafePointer(bytes.base)
    limit = bytes.count * 8
    lastLoad = bytes.count + ApeFrameBytes.padding - 8
    position = bit
  }

  var bitsLeft: Int { limit - position }

  /// The next 32 bits without moving (zeros past the data).
  @inline(__always)
  func peek32() -> UInt32 {
    let byte = position >> 3
    guard byte <= lastLoad else { return 0 }
    let w = UInt64(bigEndian: UnsafeRawPointer(base + byte).loadUnaligned(as: UInt64.self))
    return UInt32(truncatingIfNeeded: (w << UInt64(position & 7)) >> 32)
  }

  /// [n] bits, 0–32.
  @inline(__always)
  mutating func read(_ n: Int) -> UInt32 {
    guard n > 0 else { return 0 }
    let v = peek32() >> UInt32(32 - n)
    position += n
    return v
  }

  /// Zeros up to a one (consumed), but no further than the data's end: a prefix that runs into the
  /// end counts the zeros left.
  @inline(__always)
  mutating func unary() -> UInt32 {
    let room = bitsLeft
    var count = 0
    while count < room {
      let zeros = peek32().leadingZeroBitCount
      if count + zeros >= room {
        position += room - count
        return UInt32(room)
      }
      if zeros < 32 {
        position += zeros + 1
        return UInt32(count + zeros)
      }
      position += 32
      count += 32
    }
    return UInt32(max(0, count))
  }
}

/// The 32-bit range decoder of streams from 3.90 (8 extra bits at the start, renormalised a byte at a
/// time while the range is at most 2^23).
struct ApeRangeReader {
  private let base: UnsafePointer<UInt8>
  private let end: Int
  private(set) var position: Int
  private var low: UInt32 = 0
  private var range: UInt32 = 0
  /// The current symbol width (range / total).
  private var step: UInt32 = 1
  private var window: UInt32 = 0
  /// Set once a byte past the data was needed, or a symbol fell outside the model.
  var failed = false

  init(_ bytes: ApeFrameBytes, at byte: Int) {
    base = UnsafePointer(bytes.base)
    end = bytes.count
    position = byte
  }

  /// Starts (or restarts) decoding at the current byte.
  mutating func begin() {
    window = position < end + ApeFrameBytes.padding ? UInt32(base[position]) : 0
    position += 1
    low = window >> 1
    range = 1 << 7
  }

  /// Steps back one byte (the 3.90–3.92 restart between channels).
  mutating func rewind() { position -= 1 }

  @inline(__always)
  mutating func refill() {
    while range <= 1 << 23 {
      window <<= 8
      if position < end {
        window |= UInt32(base[position])
        position += 1
      } else {
        failed = true
      }
      low = (low << 8) | ((window >> 1) & 0xFF)
      range <<= 8
    }
  }

  /// Where the value falls among 2^[shift] equal parts.
  @inline(__always)
  mutating func part(shift: UInt32) -> UInt32 {
    refill()
    step = range >> shift
    return low / step
  }

  /// Where the value falls among [total] equal parts.
  @inline(__always)
  mutating func part(of total: UInt32) -> UInt32 {
    refill()
    step = range / total
    return low / step
  }

  /// Narrows to the symbol that covers [width] parts from [below].
  @inline(__always)
  mutating func take(_ width: UInt32, from below: UInt32) {
    low &-= step &* below
    range = step &* width
  }

  /// [n] uniformly coded bits (n ≤ 23).
  @inline(__always)
  mutating func bits(_ n: UInt32) -> UInt32 {
    let v = part(shift: n)
    take(1, from: v)
    return v
  }

  /// A quotient from a fixed model ([cumulative] has the model's 22 entries). Values past the
  /// model's top map one-to-one onto the symbols after it, up to the escape at 65535.
  @inline(__always)
  mutating func quotient(_ cumulative: UnsafePointer<UInt32>) -> UInt32 {
    let f = part(shift: 16)
    let top = cumulative[ApeEntropy.modelSize - 1]
    if f >= top {
      take(1, from: f)
      if f > 0xFFFF { failed = true }
      return f &- top &+ UInt32(ApeEntropy.modelSize - 1)
    }
    var s = 0
    while cumulative[s + 1] <= f { s += 1 }
    take(cumulative[s + 1] &- cumulative[s], from: cumulative[s])
    return UInt32(s)
  }
}

/// One channel's adaptive Rice state: the parameter and its running sum.
struct ApeRiceTracker {
  var k: UInt32 = 10
  var sum: UInt32 = 1 << 14
}

/// The entropy decoding of one frame (state kept across the frame's chunks).
struct ApeEntropy {
  /// Entries of the range coder's frequency models (cumulative, the last one the top).
  static let modelSize = 22
  /// The escape quotient (a wide remainder follows): the one the largest part value maps to.
  static let escape = UInt32(modelSize - 1) + 0xFFFF - ApeTables.cumulativeFrom398[modelSize - 1]

  let version: Int
  var bits: ApeBitReader
  var range: ApeRangeReader
  var first = ApeRiceTracker()
  var second = ApeRiceTracker()
  var failed = false

  init(version: Int, bits: ApeBitReader, range: ApeRangeReader) {
    self.version = version
    self.bits = bits
    self.range = range
  }

  @inline(__always)
  static func fold(_ x: UInt32) -> Int32 {
    Int32(bitPattern: ((x >> 1) ^ ((x & 1) &- 1)) &+ 1)
  }

  /// The bit length of [x] (0 for 0).
  @inline(__always)
  static func width(_ x: UInt32) -> UInt32 { UInt32(32 - x.leadingZeroBitCount) }

  // MARK: Range coded (3.90+)

  /// A 3.99 value: quotient times the pivot plus a remainder below it.
  @inline(__always)
  static func pivotValue(_ r: inout ApeRangeReader, _ rice: inout ApeRiceTracker,
                         _ model: UnsafePointer<UInt32>) -> Int32 {
    let pivot = max(rice.sum >> 5, 1)
    var q = r.quotient(model)
    if q == escape {
      q = r.bits(16) << 16
      q |= r.bits(16)
    }
    var rest: UInt32
    if pivot < 0x10000 {
      rest = r.part(of: pivot)
      r.take(1, from: rest)
    } else {
      // A pivot wider than 16 bits: its top 16 bits, then the bits below them.
      var high = pivot
      var shift: UInt32 = 0
      while high & ~0xFFFF != 0 {
        high >>= 1
        shift += 1
      }
      let top = r.part(of: high + 1)
      r.take(1, from: top)
      let bottom = r.part(of: 1 << shift)
      r.take(1, from: bottom)
      rest = (top << shift) &+ bottom
    }
    let x = rest &+ q &* pivot
    rice.sum = rice.sum &+ ((x &+ 1) >> 1) &- ((rice.sum &+ 16) >> 5)
    return fold(x)
  }

  /// A 3.90–3.98 value: quotient, then k − 1 raw bits (or an escaped width).
  @inline(__always)
  static func shiftValue(_ r: inout ApeRangeReader, _ rice: inout ApeRiceTracker, _ model: UnsafePointer<UInt32>,
                         splitWide: Bool) -> Int32 {
    var q = r.quotient(model)
    let n: UInt32
    if q == escape {
      n = r.bits(5)
      q = 0
    } else {
      n = rice.k < 1 ? 0 : rice.k - 1
    }
    var x: UInt32
    if n <= 16 || !splitWide {
      guard n <= 23 else { r.failed = true; return 0 }
      x = r.bits(n)
    } else {
      x = r.bits(16)
      x |= r.bits(n - 16) << 16
    }
    x = x &+ (q << n)
    rice.sum = rice.sum &+ ((x &+ 1) >> 1) &- ((rice.sum &+ 16) >> 5)
    if rice.sum < (rice.k != 0 ? UInt32(1) << (rice.k + 4) : 0) {
      rice.k -= 1
    } else if rice.k < 24, rice.sum >= UInt32(1) << (rice.k + 5) {
      rice.k += 1
    }
    return fold(x)
  }

  /// [n] values per channel into [a] (and [b] for stereo) from a 3.90+ stream.
  mutating func decodeRange(_ a: UnsafeMutablePointer<Int32>, _ b: UnsafeMutablePointer<Int32>?, _ n: Int) {
    var r = range
    var y = first, x = second
    if version >= 3990 {
      ApeTables.cumulativeFrom398.withUnsafeBufferPointer { model in
        let m = model.baseAddress!
        if let b {
          for i in 0..<n {
            a[i] = Self.pivotValue(&r, &y, m)
            b[i] = Self.pivotValue(&r, &x, m)
          }
        } else {
          for i in 0..<n { a[i] = Self.pivotValue(&r, &y, m) }
        }
      }
    } else {
      let split = version >= 3910
      ApeTables.cumulativeBefore398.withUnsafeBufferPointer { model in
        let m = model.baseAddress!
        if let b, version >= 3930 {
          for i in 0..<n {
            a[i] = Self.shiftValue(&r, &y, m, splitWide: split)
            b[i] = Self.shiftValue(&r, &x, m, splitWide: split)
          }
        } else {
          for i in 0..<n { a[i] = Self.shiftValue(&r, &y, m, splitWide: split) }
          if let b {
            // 3.90–3.92: the second channel restarts the coder one byte back.
            r.refill()
            r.rewind()
            r.begin()
            for i in 0..<n { b[i] = Self.shiftValue(&r, &x, m, splitWide: split) }
          }
        }
      }
    }
    range = r
    first = y
    second = x
    if r.failed { failed = true }
  }

  // MARK: Rice coded (before 3.90)

  /// [n] values per channel, the first channel's run then the second's.
  mutating func decodeRice(_ a: UnsafeMutablePointer<Int32>, _ b: UnsafeMutablePointer<Int32>?, _ n: Int) {
    if version < 3860 {
      guard runFromSums(a, n), b.map({ runFromSums($0, n) }) ?? true else { failed = true; return }
    } else {
      var r = bits
      var y = first, x = second
      let widenOnLongPrefix = version > 3880
      for i in 0..<n { a[i] = Self.stepValue(&r, &y, widenOnLongPrefix, &failed) }
      if let b {
        for i in 0..<n { b[i] = Self.stepValue(&r, &x, widenOnLongPrefix, &failed) }
      }
      bits = r
      first = y
      second = x
    }
  }

  /// A 3.86–3.89 value: unary quotient, k raw bits, then a one-step parameter update.
  @inline(__always)
  static func stepValue(_ r: inout ApeBitReader, _ rice: inout ApeRiceTracker, _ widen: Bool,
                        _ failed: inout Bool) -> Int32 {
    var q = r.unary()
    if widen, q >= 16 {
      rice.k &+= 4 * (q / 16)
      q %= 16
    }
    var x: UInt32
    if rice.k == 0 {
      x = q
    } else if rice.k <= 25 {
      x = (q << rice.k) &+ r.read(Int(rice.k))
    } else {
      failed = true
      return 0
    }
    rice.sum = rice.sum &+ x &- ((rice.sum &+ 8) >> 4)
    if rice.sum < (rice.k != 0 ? UInt32(1) << (rice.k + 4) : 0) {
      rice.k -= 1
    } else if rice.k < 24, rice.sum >= UInt32(1) << (rice.k + 5) {
      rice.k += 1
    }
    return fold(x)
  }

  /// A pre-3.86 code: unary quotient and [k] raw bits.
  @inline(__always)
  static func code(_ r: inout ApeBitReader, _ k: UInt32) -> UInt32 {
    let q = r.unary()
    return k > 0 ? (q << k) | r.read(Int(k)) : q
  }

  /// One channel's run of pre-3.86 values; false on a broken stream.
  mutating func runFromSums(_ out: UnsafeMutablePointer<Int32>, _ n: Int) -> Bool {
    var r = bits
    defer { bits = r }
    var sum: UInt32 = 0
    var i = 0
    // The first five values use a fixed 10-bit remainder.
    while i < min(n, 5) {
      let v = Self.code(&r, 10)
      out[i] = Int32(bitPattern: v)
      sum &+= v
      i += 1
    }
    if n > 5 {
      // Up to 64: the remainder width follows the mean so far.
      var k = Self.width(sum / 10)
      guard k < 24 else { return false }
      while i < min(n, 64) {
        let v = Self.code(&r, k)
        out[i] = Int32(bitPattern: v)
        sum &+= v
        k = Self.width(sum / UInt32((i + 1) * 2))
        guard k < 24 else { return false }
        i += 1
      }
      if n > 64 {
        // Then a sliding sum over the last 64, with the width moving between two bounds.
        k = Self.width(sum >> 7)
        guard k <= 24 else { return false }
        var upper = UInt32(1) << (k + 7)
        var lower: UInt32 = k != 0 ? UInt32(1) << (k + 6) : 0
        while i < n {
          guard r.bitsLeft >= 1 else { return false }
          let v = Self.code(&r, k)
          out[i] = Int32(bitPattern: v)
          sum = sum &+ v &- UInt32(bitPattern: out[i - 64])
          while sum < lower {
            k -= 1
            lower = k != 0 ? lower >> 1 : 0
            upper >>= 1
          }
          while sum >= upper {
            k += 1
            guard k <= 24 else { return false }
            upper <<= 1
            lower = lower != 0 ? lower << 1 : 128
          }
          i += 1
        }
      }
    }
    for j in 0..<n {
      let v = out[j]
      out[j] = ((v >> 1) ^ ((v & 1) &- 1)) &+ 1
    }
    return true
  }
}
