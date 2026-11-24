// OWNER: NAT-06
//
// Tables of Dovo's own MPEG-1 / MPEG-2 video decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5b):
// the variable-length codes of ISO/IEC 13818-2 Annex B (shared with ISO/IEC 11172-2), the scans,
// the default quantiser matrices and the non-linear quantiser scale, plus the bit reader the
// decoder parses with.

import Foundation

/// A big-endian bit reader over a buffer that is padded with at least 8 zero bytes past [limit]
/// (reads past the end return zeros, so corrupt streams never read out of bounds).
struct Mpeg2Bits {
  let data: UnsafePointer<UInt8>
  /// Bytes of real data in the buffer.
  let limit: Int
  /// The bit position.
  var pos: Int

  init(_ data: UnsafePointer<UInt8>, limit: Int, byteOffset: Int) {
    self.data = data
    self.limit = limit
    pos = byteOffset << 3
  }

  /// Whether the reader ran past the end of the data.
  @inline(__always) var overrun: Bool { pos > limit << 3 }

  /// The next 32 bits (zeros past the end).
  @inline(__always) func peek32() -> UInt32 {
    let byte = pos >> 3
    guard byte < limit, byte >= 0 else { return 0 }
    let word = UInt64(bigEndian: UnsafeRawPointer(data + byte).loadUnaligned(as: UInt64.self))
    return UInt32(truncatingIfNeeded: (word << UInt64(pos & 7)) >> 32)
  }

  /// The next [n] bits (1…32) without consuming them.
  @inline(__always) func peek(_ n: Int) -> Int { Int(peek32() >> UInt32(32 - n)) }

  @inline(__always) mutating func skip(_ n: Int) { pos += n }

  @inline(__always) mutating func read(_ n: Int) -> Int {
    let value = peek(n)
    pos += n
    return value
  }

  @inline(__always) mutating func flag() -> Bool { read(1) == 1 }
}

/// A prefix-code lookup table with up to two levels: [rootBits] index the root, longer codes
/// continue in sub-tables. Entries: `value << 8 | length` for a code, `offset << 8 | 0x80 | bits`
/// for a sub-table, 0 for an invalid code.
final class Mpeg2Vlc {
  static let invalid = Int.min

  private let entries: UnsafeMutablePointer<Int32>
  private let rootBits: Int

  init(_ codes: [(String, Int)], rootBits: Int) {
    self.rootBits = rootBits
    var table = [Int32](repeating: 0, count: 1 << rootBits)
    var long: [Int: [(rest: Int, restLength: Int, value: Int)]] = [:]
    for (code, value) in codes {
      let length = code.count
      guard let bits = Int(code, radix: 2) else { continue }
      if length <= rootBits {
        let shift = rootBits - length
        let start = bits << shift
        for i in 0..<(1 << shift) { table[start + i] = Int32(value) << 8 | Int32(length) }
      } else {
        let restLength = length - rootBits
        long[bits >> restLength, default: []].append((bits & ((1 << restLength) - 1), restLength, value))
      }
    }
    for prefix in long.keys.sorted() {
      let group = long[prefix] ?? []
      let sub = group.map(\.restLength).max() ?? 1
      let offset = table.count
      table.append(contentsOf: [Int32](repeating: 0, count: 1 << sub))
      table[prefix] = Int32(offset) << 8 | 0x80 | Int32(sub)
      for entry in group {
        let shift = sub - entry.restLength
        let start = offset + (entry.rest << shift)
        for i in 0..<(1 << shift) {
          table[start + i] = Int32(entry.value) << 8 | Int32(rootBits + entry.restLength)
        }
      }
    }
    entries = .allocate(capacity: table.count)
    entries.initialize(from: table, count: table.count)
  }

  /// Reads one code; [invalid] for a code that is not in the table.
  @inline(__always) func read(_ bits: inout Mpeg2Bits) -> Int {
    let word = bits.peek32()
    var entry = entries[Int(word >> UInt32(32 - rootBits))]
    if entry & 0x80 != 0 {
      let sub = Int(entry & 0x7F)
      let index = Int((word << UInt32(rootBits)) >> UInt32(32 - sub))
      entry = entries[Int(entry >> 8) + index]
    }
    let length = Int(entry & 0x7F)
    guard length > 0 else { return Self.invalid }
    bits.pos += length
    return Int(entry >> 8)
  }
}

enum Mpeg2Tables {
  // MARK: - Macroblock layer (Tables B.1 – B.4, B.9 – B.13)

  static let incrementStuffing = 34
  static let incrementEscape = 35

  /// macroblock_address_increment (Table B.1), with the MPEG-1 stuffing code.
  static let addressIncrement = Mpeg2Vlc([
    ("1", 1), ("011", 2), ("010", 3), ("0011", 4), ("0010", 5), ("00011", 6), ("00010", 7),
    ("0000111", 8), ("0000110", 9), ("00001011", 10), ("00001010", 11), ("00001001", 12),
    ("00001000", 13), ("00000111", 14), ("00000110", 15), ("0000010111", 16), ("0000010110", 17),
    ("0000010101", 18), ("0000010100", 19), ("0000010011", 20), ("0000010010", 21),
    ("00000100011", 22), ("00000100010", 23), ("00000100001", 24), ("00000100000", 25),
    ("00000011111", 26), ("00000011110", 27), ("00000011101", 28), ("00000011100", 29),
    ("00000011011", 30), ("00000011010", 31), ("00000011001", 32), ("00000011000", 33),
    ("00000001111", incrementStuffing), ("00000001000", incrementEscape),
  ], rootBits: 11)

  // macroblock_type flags.
  static let mbQuant = 1
  static let mbForward = 2
  static let mbBackward = 4
  static let mbPattern = 8
  static let mbIntra = 16

  /// macroblock_type in I pictures (Table B.2).
  static let typeI = Mpeg2Vlc([("1", mbIntra), ("01", mbIntra | mbQuant)], rootBits: 2)

  /// macroblock_type in P pictures (Table B.3).
  static let typeP = Mpeg2Vlc([
    ("1", mbForward | mbPattern), ("01", mbPattern), ("001", mbForward), ("00011", mbIntra),
    ("00010", mbQuant | mbForward | mbPattern), ("00001", mbQuant | mbPattern), ("000001", mbQuant | mbIntra),
  ], rootBits: 6)

  /// macroblock_type in B pictures (Table B.4).
  static let typeB = Mpeg2Vlc([
    ("10", mbForward | mbBackward), ("11", mbForward | mbBackward | mbPattern), ("010", mbBackward),
    ("011", mbBackward | mbPattern), ("0010", mbForward), ("0011", mbForward | mbPattern), ("00011", mbIntra),
    ("00010", mbQuant | mbForward | mbBackward | mbPattern), ("000011", mbQuant | mbForward | mbPattern),
    ("000010", mbQuant | mbBackward | mbPattern), ("000001", mbQuant | mbIntra),
  ], rootBits: 6)

  /// coded_block_pattern_420 (Table B.9).
  static let codedBlockPattern = Mpeg2Vlc([
    ("111", 60), ("1101", 4), ("1100", 8), ("1011", 16), ("1010", 32), ("10011", 12), ("10010", 48),
    ("10001", 20), ("10000", 40), ("01111", 28), ("01110", 44), ("01101", 52), ("01100", 56),
    ("01011", 1), ("01010", 61), ("01001", 2), ("01000", 62), ("001111", 24), ("001110", 36),
    ("001101", 3), ("001100", 63), ("0010111", 5), ("0010110", 9), ("0010101", 17), ("0010100", 33),
    ("0010011", 6), ("0010010", 10), ("0010001", 18), ("0010000", 34), ("00011111", 7), ("00011110", 11),
    ("00011101", 19), ("00011100", 35), ("00011011", 13), ("00011010", 49), ("00011001", 21),
    ("00011000", 41), ("00010111", 14), ("00010110", 50), ("00010101", 22), ("00010100", 42),
    ("00010011", 15), ("00010010", 51), ("00010001", 23), ("00010000", 43), ("00001111", 25),
    ("00001110", 37), ("00001101", 26), ("00001100", 38), ("00001011", 29), ("00001010", 45),
    ("00001001", 53), ("00001000", 57), ("00000111", 30), ("00000110", 46), ("00000101", 54),
    ("00000100", 58), ("000000111", 31), ("000000110", 47), ("000000101", 55), ("000000100", 59),
    ("000000011", 27), ("000000010", 39), ("000000001", 0),
  ], rootBits: 9)

  /// motion_code with its sign bit (Table B.10).
  static let motionCode: Mpeg2Vlc = {
    let magnitudes = ["01", "001", "0001", "000011", "0000101", "0000100", "0000011", "000001011",
                      "000001010", "000001001", "0000010001", "0000010000", "0000001111", "0000001110",
                      "0000001101", "0000001100"]
    var codes: [(String, Int)] = [("1", 0)]
    for (i, code) in magnitudes.enumerated() {
      codes.append((code + "0", i + 1))
      codes.append((code + "1", -(i + 1)))
    }
    return Mpeg2Vlc(codes, rootBits: 11)
  }()

  /// dmvector (Table B.11).
  static let dmVector = Mpeg2Vlc([("0", 0), ("10", 1), ("11", -1)], rootBits: 2)

  /// dct_dc_size_luminance (Table B.12).
  static let dcSizeLuma = Mpeg2Vlc([
    ("100", 0), ("00", 1), ("01", 2), ("101", 3), ("110", 4), ("1110", 5), ("11110", 6), ("111110", 7),
    ("1111110", 8), ("11111110", 9), ("111111110", 10), ("111111111", 11),
  ], rootBits: 9)

  /// dct_dc_size_chrominance (Table B.13).
  static let dcSizeChroma = Mpeg2Vlc([
    ("00", 0), ("01", 1), ("10", 2), ("110", 3), ("1110", 4), ("11110", 5), ("111110", 6), ("1111110", 7),
    ("11111110", 8), ("111111110", 9), ("1111111110", 10), ("1111111111", 11),
  ], rootBits: 10)

  // MARK: - DCT coefficients (Tables B.14 and B.15)

  /// Decoded coefficient entries are `level * 64 + run`; these two values mark the end of the
  /// block and the escape.
  static let endOfBlock = 63
  static let escape = 62

  /// Codes of 12 bits and more that both tables share (run, level).
  private static let sharedLong: [(String, Int, Int)] = [
    ("000000011100", 3, 3), ("000000010010", 4, 3), ("000000011110", 6, 2), ("000000010101", 7, 2),
    ("000000010001", 8, 2), ("000000011111", 17, 1), ("000000011010", 18, 1), ("000000011001", 19, 1),
    ("000000010111", 20, 1), ("000000010110", 21, 1),
    ("0000000010110", 1, 6), ("0000000010101", 1, 7), ("0000000010100", 2, 5), ("0000000010011", 3, 4),
    ("0000000010010", 5, 3), ("0000000010001", 9, 2), ("0000000010000", 10, 2), ("0000000011111", 22, 1),
    ("0000000011110", 23, 1), ("0000000011101", 24, 1), ("0000000011100", 25, 1), ("0000000011011", 26, 1),
    ("00000000011111", 0, 16), ("00000000011110", 0, 17), ("00000000011101", 0, 18), ("00000000011100", 0, 19),
    ("00000000011011", 0, 20), ("00000000011010", 0, 21), ("00000000011001", 0, 22), ("00000000011000", 0, 23),
    ("00000000010111", 0, 24), ("00000000010110", 0, 25), ("00000000010101", 0, 26), ("00000000010100", 0, 27),
    ("00000000010011", 0, 28), ("00000000010010", 0, 29), ("00000000010001", 0, 30), ("00000000010000", 0, 31),
    ("000000000011000", 0, 32), ("000000000010111", 0, 33), ("000000000010110", 0, 34), ("000000000010101", 0, 35),
    ("000000000010100", 0, 36), ("000000000010011", 0, 37), ("000000000010010", 0, 38), ("000000000010001", 0, 39),
    ("000000000010000", 0, 40), ("000000000011111", 1, 8), ("000000000011110", 1, 9), ("000000000011101", 1, 10),
    ("000000000011100", 1, 11), ("000000000011011", 1, 12), ("000000000011010", 1, 13), ("000000000011001", 1, 14),
    ("0000000000010011", 1, 15), ("0000000000010010", 1, 16), ("0000000000010001", 1, 17),
    ("0000000000010000", 1, 18), ("0000000000010100", 6, 3), ("0000000000011010", 11, 2),
    ("0000000000011001", 12, 2), ("0000000000011000", 13, 2), ("0000000000010111", 14, 2),
    ("0000000000010110", 15, 2), ("0000000000010101", 16, 2), ("0000000000011111", 27, 1),
    ("0000000000011110", 28, 1), ("0000000000011101", 29, 1), ("0000000000011100", 30, 1),
    ("0000000000011011", 31, 1),
  ]

  /// Table B.14 (the "11s" code for run 0, level 1: the first coefficient of a non-intra block
  /// uses "1s", handled by the block decoder).
  static let coefficientsZero = coefficientTable(endOfBlock: "10", [
    ("11", 0, 1), ("011", 1, 1), ("0100", 0, 2), ("0101", 2, 1), ("00101", 0, 3), ("00111", 3, 1),
    ("00110", 4, 1), ("000110", 1, 2), ("000111", 5, 1), ("000101", 6, 1), ("000100", 7, 1),
    ("0000110", 0, 4), ("0000100", 2, 2), ("0000111", 8, 1), ("0000101", 9, 1),
    ("00100110", 0, 5), ("00100001", 0, 6), ("00100101", 1, 3), ("00100100", 3, 2), ("00100111", 10, 1),
    ("00100011", 11, 1), ("00100010", 12, 1), ("00100000", 13, 1),
    ("0000001010", 0, 7), ("0000001100", 1, 4), ("0000001011", 2, 3), ("0000001111", 4, 2),
    ("0000001001", 5, 2), ("0000001110", 14, 1), ("0000001101", 15, 1), ("0000001000", 16, 1),
    ("000000011101", 0, 8), ("000000011000", 0, 9), ("000000010011", 0, 10), ("000000010000", 0, 11),
    ("000000011011", 1, 5), ("000000010100", 2, 4),
    ("0000000011010", 0, 12), ("0000000011001", 0, 13), ("0000000011000", 0, 14), ("0000000010111", 0, 15),
  ] + sharedLong)

  /// Table B.15 (intra blocks with intra_vlc_format).
  static let coefficientsOne = coefficientTable(endOfBlock: "0110", [
    ("10", 0, 1), ("010", 1, 1), ("110", 0, 2), ("00101", 2, 1), ("0111", 0, 3), ("00111", 3, 1),
    ("000110", 4, 1), ("00110", 1, 2), ("000111", 5, 1), ("0000110", 6, 1), ("0000100", 7, 1),
    ("11100", 0, 4), ("0000111", 2, 2), ("0000101", 8, 1), ("1111000", 9, 1), ("11101", 0, 5),
    ("000101", 0, 6), ("1111001", 1, 3), ("00100110", 3, 2), ("1111010", 10, 1), ("00100001", 11, 1),
    ("00100101", 12, 1), ("00100100", 13, 1), ("000100", 0, 7), ("00100111", 1, 4), ("11111100", 2, 3),
    ("11111101", 4, 2), ("000000100", 5, 2), ("000000101", 14, 1), ("000000111", 15, 1),
    ("0000001101", 16, 1), ("1111011", 0, 8), ("1111100", 0, 9), ("00100011", 0, 10), ("00100010", 0, 11),
    ("00100000", 1, 5), ("0000001100", 2, 4), ("11111010", 0, 12), ("11111011", 0, 13), ("11111110", 0, 14),
    ("11111111", 0, 15),
  ] + sharedLong)

  private static func coefficientTable(endOfBlock eob: String, _ entries: [(String, Int, Int)]) -> Mpeg2Vlc {
    var codes: [(String, Int)] = [(eob, endOfBlock), ("000001", escape)]
    for (code, run, level) in entries {
      codes.append((code + "0", level * 64 + run))
      codes.append((code + "1", -level * 64 + run))
    }
    return Mpeg2Vlc(codes, rootBits: 9)
  }

  // MARK: - Scans, matrices, quantiser scale

  /// Raster position of the n-th coefficient: zigzag and alternate scan.
  static let zigzag: UnsafeMutablePointer<UInt8> = table([
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
  ])

  static let alternate: UnsafeMutablePointer<UInt8> = table([
    0, 8, 16, 24, 1, 9, 2, 10, 17, 25, 32, 40, 48, 56, 57, 49, 41, 33, 26, 18, 3, 11, 4, 12, 19, 27, 34, 42, 50, 58, 35, 43,
    51, 59, 20, 28, 5, 13, 6, 14, 21, 29, 36, 44, 52, 60, 37, 45, 53, 61, 22, 30, 7, 15, 23, 31, 38, 46, 54, 62, 39, 47, 55, 63,
  ])

  /// The default intra quantiser matrix in raster order.
  static let defaultIntra: [UInt8] = [
    8, 16, 19, 22, 26, 27, 29, 34, 16, 16, 22, 24, 27, 29, 34, 37, 19, 22, 26, 27, 29, 34, 34, 38,
    22, 22, 26, 27, 29, 34, 37, 40, 22, 26, 27, 29, 32, 35, 40, 48, 26, 27, 29, 32, 35, 40, 48, 58,
    26, 27, 29, 34, 38, 46, 56, 69, 27, 29, 35, 38, 46, 56, 69, 83,
  ]

  /// quantiser_scale for q_scale_type 1 (Table 7-6).
  static let nonLinearScale: [Int] = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 18, 20, 22, 24, 28, 32, 36, 40, 44, 48, 52, 56, 64, 72, 80, 88, 96, 104, 112,
  ]

  /// Frame period in ns by frame_rate_code (0 when unknown).
  static let framePeriodNs: [Int64] = [
    0, 41_708_333, 41_666_667, 40_000_000, 33_366_667, 33_333_333, 20_000_000, 16_683_333, 16_666_667,
  ]

  /// MPEG-1 pel aspect ratio (height / width × 10000) by aspect_ratio_information.
  static let mpeg1PelAspect: [Int] = [
    0, 10000, 6735, 7031, 7615, 8055, 8437, 8935, 9157, 9815, 10255, 10695, 10950, 11575, 12015,
  ]

  private static func table(_ values: [UInt8]) -> UnsafeMutablePointer<UInt8> {
    let p = UnsafeMutablePointer<UInt8>.allocate(capacity: values.count)
    p.initialize(from: values, count: values.count)
    return p
  }
}
