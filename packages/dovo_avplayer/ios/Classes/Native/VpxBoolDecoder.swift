// OWNER: NAT-06
//
// The entropy readers shared by Dovo's VP8 and VP9 decoders:
//
// - `VpxBoolDecoder`: the boolean (binary arithmetic) decoder of RFC 6386 section 7 and of the VP9
//   bitstream specification section 9.2. Both formats use the same arithmetic; VP9 additionally
//   reads a marker bit after initialisation. The value is kept in a 64-bit window that is refilled
//   eight bytes at a time, so most reads touch no memory. Reading past the end of the data yields
//   zero bits, as both specifications require.
// - `VpxBitReader`: the plain MSB-first bit reader of VP9's uncompressed header (f(n), s(n)).

import Foundation

struct VpxBoolDecoder {
  private var value: UInt64 = 0
  /// Number of valid stream bits at the top of `value`.
  private var bits = 0
  private var range: UInt32 = 255
  private var ptr: UnsafePointer<UInt8>
  private let end: UnsafePointer<UInt8>
  /// The stream bits still in the window when the data ran out (see `overrunBits`).
  private var spare = 0

  /// A reader over `count` bytes at `data` (VP8 initialisation: no marker bit).
  init(_ data: UnsafePointer<UInt8>, count: Int) {
    ptr = data
    end = data + max(count, 0)
    refill()
  }

  /// VP9 `init_bool( sz )`: initialises and consumes the marker bit. Returns nil when the marker
  /// is set (a corrupt partition).
  static func vp9(_ data: UnsafePointer<UInt8>, count: Int) -> VpxBoolDecoder? {
    guard count >= 1 else { return nil }
    var reader = VpxBoolDecoder(data, count: count)
    return reader.read(128) ? nil : reader
  }

  /// An empty reader (only zero bits); placeholder for unused slots.
  static var empty: VpxBoolDecoder {
    VpxBoolDecoder(emptyByte, count: 0)
  }
  private static let emptyByte: UnsafePointer<UInt8> = {
    let p = UnsafeMutablePointer<UInt8>.allocate(capacity: 8)
    p.initialize(repeating: 0, count: 8)
    return UnsafePointer(p)
  }()

  @inline(__always)
  private mutating func refill() {
    if end - ptr >= 8 {
      let raw = UInt64(bigEndian: UnsafeRawPointer(ptr).loadUnaligned(as: UInt64.self))
      value |= raw >> UInt64(bits)
      let take = (64 - bits) >> 3
      ptr += take
      bits += take << 3
    } else {
      while bits <= 56 {
        if ptr < end {
          value |= UInt64(ptr.pointee) << UInt64(56 - bits)
          ptr += 1
          bits += 8
        } else {
          // Past the end: only zero bits follow, so never refill again.
          spare = bits
          bits = 1 << 30
          return
        }
      }
    }
  }

  /// How many bits the reads so far took beyond the end of the data. The arithmetic decoder looks a
  /// little ahead, so a few bits past the end are normal at the end of a partition; many more mean
  /// the data was cut short or damaged and what was read from there on is not the stream.
  var overrunBits: Int { bits >= 1 << 29 ? max(0, (1 << 30) - bits - spare) : 0 }

  /// Whether the reads ran clearly past the end of the data (damage).
  var overran: Bool { overrunBits > 64 }

  /// `read_bool( p )`: one bool whose probability of being 0 is `prob` / 256.
  @inline(__always)
  mutating func read(_ prob: Int) -> Bool {
    if bits < 16 { refill() }
    let split = 1 &+ (((range &- 1) &* UInt32(truncatingIfNeeded: prob)) >> 8)
    let bigSplit = UInt64(split) << 56
    let bit: Bool
    if value >= bigSplit {
      range = range &- split
      value = value &- bigSplit
      bit = true
    } else {
      range = split
      bit = false
    }
    let shift = range.leadingZeroBitCount &- 24
    range <<= UInt32(truncatingIfNeeded: shift)
    value <<= UInt64(truncatingIfNeeded: shift)
    bits &-= shift
    return bit
  }

  @inline(__always)
  mutating func read(_ prob: UInt8) -> Bool { read(Int(prob)) }

  /// An equiprobable bit.
  @inline(__always)
  mutating func bit() -> Int { read(128) ? 1 : 0 }

  /// `L(n)`: an n-bit unsigned literal, most significant bit first.
  @inline(__always)
  mutating func literal(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n { v = (v << 1) | bit() }
    return v
  }

  /// A tree-coded value: `tree` holds pairs of entries, positive ones index the next pair and the
  /// others are negated leaf values; `probs[i >> 1]` is the probability at node `i`.
  @inline(__always)
  mutating func tree(_ tree: UnsafePointer<Int8>, _ probs: UnsafePointer<UInt8>) -> Int {
    var i = 0
    repeat {
      i = Int(tree[i + (read(probs[i >> 1]) ? 1 : 0)])
    } while i > 0
    return -i
  }

  /// Like `tree`, starting at node index `start` (used where the first decision was already made).
  @inline(__always)
  mutating func tree(_ tree: UnsafePointer<Int8>, _ probs: UnsafePointer<UInt8>, from start: Int) -> Int {
    var i = start
    repeat {
      i = Int(tree[i + (read(probs[i >> 1]) ? 1 : 0)])
    } while i > 0
    return -i
  }
}

/// MSB-first bit reader (VP9 `f(n)` and `s(n)` descriptors).
struct VpxBitReader {
  private let data: UnsafePointer<UInt8>
  private let count: Int
  private(set) var position = 0  // in bits

  init(_ data: UnsafePointer<UInt8>, count: Int) {
    self.data = data
    self.count = count
  }

  /// True when a read went past the end of the data.
  var overrun: Bool { position > count * 8 }

  var bytePosition: Int { (position + 7) >> 3 }

  mutating func f(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n {
      let byte = position >> 3
      let b = byte < count ? Int(data[byte] >> UInt8(7 - (position & 7))) & 1 : 0
      v = (v << 1) | b
      position += 1
    }
    return v
  }

  mutating func flag() -> Bool { f(1) == 1 }

  /// `s(n)`: n bits of magnitude followed by a sign bit.
  mutating func s(_ n: Int) -> Int {
    let v = f(n)
    return f(1) == 1 ? -v : v
  }

  mutating func byteAlign() { position = (position + 7) & ~7 }
}

extension Array {
  /// A copy that is never freed, for constant tables read in hot loops through a pointer.
  func permanentCopy() -> UnsafePointer<Element> {
    let p = UnsafeMutablePointer<Element>.allocate(capacity: Swift.max(count, 1))
    withUnsafeBufferPointer { buffer in
      if let base = buffer.baseAddress { p.initialize(from: base, count: count) }
    }
    return UnsafePointer(p)
  }
}
