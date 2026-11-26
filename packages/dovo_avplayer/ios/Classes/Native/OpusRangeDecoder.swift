// OWNER: NAT-09
//
// The Opus range decoder (RFC 6716 section 4.1): symbols are read from the front of a frame, raw
// bits from its end. Both the SILK and the CELT layer of one frame read through the same decoder.
// It never reads outside its buffer: past either end it sees zeros, as the RFC specifies.

struct OpusRangeDecoder {
  private let buffer: UnsafePointer<UInt8>
  /// Bytes the decoder may read; the hybrid redundancy frame shrinks it (its bytes are CELT's).
  var storage: Int
  private var frontOffset = 0
  private var backOffset = 0
  private var backWindow: UInt32 = 0
  private var backBits = 0
  /// Bits consumed so far (the "tell" bookkeeping of RFC 6716 section 4.1.6).
  private(set) var totalBits: Int
  private(set) var range: UInt32
  private var value: UInt32
  private var remainder: Int
  private var scale: UInt32 = 0
  /// Set when an integer read past its range (a damaged frame).
  private(set) var failed = false

  init(_ buffer: UnsafePointer<UInt8>, count: Int) {
    self.buffer = buffer
    storage = count
    totalBits = 33 - 24 // 32-bit code, 8-bit symbols, 7 extra bits (RFC 6716 4.1.1)
    range = 128
    remainder = count > 0 ? Int(buffer[0]) : 0
    frontOffset = count > 0 ? 1 : 0
    value = 127 - UInt32(remainder >> 1)
    normalize()
  }

  private mutating func nextByte() -> Int {
    guard frontOffset < storage else { return 0 }
    defer { frontOffset += 1 }
    return Int(buffer[frontOffset])
  }

  private mutating func nextBackByte() -> UInt32 {
    guard backOffset < storage else { return 0 }
    backOffset += 1
    return UInt32(buffer[storage - backOffset])
  }

  private mutating func normalize() {
    while range <= 1 << 23 {
      totalBits += 8
      range <<= 8
      let symbol = remainder
      remainder = nextByte()
      let bits = ((symbol << 8) | remainder) >> 1
      value = ((value << 8) &+ UInt32(255 & ~bits)) & 0x7FFF_FFFF
    }
  }

  /// The cumulative frequency of the next symbol out of [total] (call update next).
  mutating func decode(_ total: UInt32) -> UInt32 {
    scale = range / total
    let s = value / scale
    return total - min(s + 1, total)
  }

  /// decode() for a total of 2^bits.
  mutating func decodeBinary(_ bits: Int) -> UInt32 {
    scale = range >> UInt32(bits)
    let s = value / scale
    return (1 << UInt32(bits)) - min(s + 1, 1 << UInt32(bits))
  }

  /// Consumes the symbol occupying [low, high) of [total].
  mutating func update(_ low: UInt32, _ high: UInt32, _ total: UInt32) {
    let s = scale &* (total &- high)
    value = value &- s
    range = low > 0 ? scale &* (high &- low) : range &- s
    normalize()
  }

  /// A bit that is 1 with probability 1 / 2^logp.
  mutating func bit(logp: Int) -> Bool {
    let s = range >> UInt32(logp)
    let one = value < s
    if !one { value -= s }
    range = one ? s : range - s
    normalize()
    return one
  }

  /// A symbol from an 8-bit inverse CDF (table[0] is the first threshold, the last entry 0).
  mutating func icdf(_ table: UnsafePointer<UInt8>, bits: Int) -> Int {
    var s = range
    let d = value
    let r = s >> UInt32(bits)
    var symbol = -1
    var t: UInt32
    repeat {
      t = s
      symbol += 1
      s = r &* UInt32(table[symbol])
    } while d < s
    value = d &- s
    range = t &- s
    normalize()
    return symbol
  }

  mutating func icdf(_ table: [UInt8], offset: Int = 0, bits: Int = 8) -> Int {
    table.withUnsafeBufferPointer { icdf($0.baseAddress! + offset, bits: bits) }
  }

  /// A uniform integer in 0..<total (total ≥ 2), its low bits raw (RFC 6716 4.1.5).
  mutating func uniform(_ total: UInt32) -> UInt32 {
    let top = total - 1
    var bits = 32 - top.leadingZeroBitCount
    if bits > 8 {
      bits -= 8
      let ft = (top >> UInt32(bits)) + 1
      let s = decode(ft)
      update(s, s + 1, ft)
      let t = s << UInt32(bits) | rawBits(bits)
      if t <= top { return t }
      failed = true
      return top
    }
    let s = decode(total)
    update(s, s + 1, total)
    return s
  }

  /// [count] raw bits from the end of the frame (count ≤ 25).
  mutating func rawBits(_ count: Int) -> UInt32 {
    var window = backWindow
    var available = backBits
    if available < count {
      repeat {
        window |= nextBackByte() << UInt32(available)
        available += 8
      } while available <= 24
    }
    let result = window & ((1 << UInt32(count)) &- 1)
    backWindow = window >> UInt32(count)
    backBits = available - count
    totalBits += count
    return result
  }

  /// Whole bits used so far, rounded up.
  var tell: Int { totalBits - (32 - range.leadingZeroBitCount) }

  /// Bits used so far in 1/8 bit (RFC 6716 4.1.6).
  var tellFraction: Int {
    var lg = 32 - range.leadingZeroBitCount
    var r = range >> UInt32(lg - 16)
    for _ in 0..<3 {
      r = (r &* r) >> 15
      let b = Int(r >> 16)
      lg = lg << 1 | b
      r >>= UInt32(b)
    }
    return totalBits << 3 - lg
  }

  /// Marks the rest of the frame as read (a silence frame).
  mutating func skipToEnd(bits: Int) { totalBits += bits - tell }
}
