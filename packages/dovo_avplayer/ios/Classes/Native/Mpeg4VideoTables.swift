// OWNER: NAT-08
//
// The code tables of ISO/IEC 14496-2 (MPEG-4 Part 2 visual, Annex B) and ITU-T H.263, which share
// their macroblock layer: macroblock type and chroma pattern (MCBPC), luma pattern (CBPY), motion
// vector differences, intra DC sizes, the transform coefficient tables (H.263 Table 16 = 14496-2
// Table B-17 for inter blocks, Table B-16 for intra blocks), the sprite trajectory lengths, the
// scans, the default quantiser matrices and the DC scalers. Each variable-length table becomes one
// flat lookup on first use (M4vVlc).

import Foundation

/// A variable-length code table read through one lookup of its longest code's width.
struct M4vVlc {
  let width: Int
  /// value << 8 | code length; length 0 marks a code that isn't in the table.
  private let table: [Int32]

  /// [codes]: each code as a string of 0 and 1 (spaces ignored) and the value it stands for.
  init(_ codes: [(String, Int)]) {
    let cleaned = codes.map { (Array($0.0.filter { $0 == "0" || $0 == "1" }), $0.1) }
    let width = cleaned.map(\.0.count).max() ?? 1
    var table = [Int32](repeating: 0, count: 1 << width)
    for (bits, value) in cleaned {
      var code = 0
      for b in bits { code = code << 1 | (b == "1" ? 1 : 0) }
      let shift = width - bits.count
      let entry = Int32(value) << 8 | Int32(bits.count)
      for fill in 0..<(1 << shift) { table[code << shift | fill] = entry }
    }
    self.width = width
    self.table = table
  }

  /// The next code's value (the reader moves past it), or nil for a code not in the table.
  @inline(__always)
  func read(_ r: inout M4vBitReader) -> Int? {
    let entry = table.withUnsafeBufferPointer { $0[Int(r.peek(width))] }
    let length = Int(entry & 0xFF)
    guard length > 0 else { return nil }
    r.skip(length)
    return Int(entry >> 8)
  }
}

enum M4vTables {
  // MARK: Macroblock type and coded block pattern

  /// MCBPC of I pictures: value = (type - 3) << 2 | cbpc (types 3 intra, 4 intra + dquant); 8 = stuffing.
  static let mcbpcIntra = M4vVlc([
    ("1", 0), ("001", 1), ("010", 2), ("011", 3),
    ("0001", 4), ("000001", 5), ("000010", 6), ("000011", 7),
    ("000000001", 8),
  ])

  /// MCBPC of P pictures: value = type << 2 | cbpc (0 inter, 1 inter + dquant, 2 inter 4 vectors,
  /// 3 intra, 4 intra + dquant); 20 = stuffing.
  static let mcbpcInter = M4vVlc([
    ("1", 0), ("0011", 1), ("0010", 2), ("000101", 3),
    ("011", 4), ("0000111", 5), ("0000110", 6), ("000000101", 7),
    ("010", 8), ("0000101", 9), ("0000100", 10), ("00000101", 11),
    ("00011", 12), ("00000100", 13), ("00000011", 14), ("0000011", 15),
    ("000100", 16), ("000000100", 17), ("000000011", 18), ("000000010", 19),
    ("000000001", 20),
  ])

  /// CBPY as coded for intra macroblocks (inter macroblocks use 15 minus the value).
  static let cbpy = M4vVlc([
    ("0011", 0), ("00101", 1), ("00100", 2), ("1001", 3),
    ("00011", 4), ("0111", 5), ("000010", 6), ("1011", 7),
    ("00010", 8), ("000011", 9), ("0101", 10), ("1010", 11),
    ("0100", 12), ("1000", 13), ("0110", 14), ("11", 15),
  ])

  // MARK: Motion vectors

  /// motion_code (14496-2 Table B-12, H.263 Table 14): −32…32 with the sign bit inside the code.
  static let motionCode: M4vVlc = {
    let magnitudes: [String] = [
      "1", "01", "001", "0001", "000011", "0000101", "0000100", "0000011",
      "000001011", "000001010", "000001001", "0000010001", "0000010000", "0000001111", "0000001110", "0000001101",
      "0000001100", "00000010111", "00000010110", "00000010101", "00000010100", "00000010011", "00000010010",
      "00000010001", "00000010000", "000000011111", "000000011110", "000000011101", "000000011100",
      "000000011011", "000000011010", "000000011001", "000000011000",
    ]
    var codes: [(String, Int)] = [(magnitudes[0], 0)]
    for k in 1..<magnitudes.count {
      codes.append((magnitudes[k] + "0", k))
      codes.append((magnitudes[k] + "1", -k))
    }
    return M4vVlc(codes)
  }()

  /// dmv_length of sprite trajectories (Table B-33).
  static let spriteLength = M4vVlc([
    ("00", 0), ("010", 1), ("011", 2), ("100", 3), ("101", 4), ("110", 5), ("1110", 6), ("11110", 7),
    ("111110", 8), ("1111110", 9), ("11111110", 10), ("111111110", 11), ("1111111110", 12),
    ("11111111110", 13), ("111111111110", 14),
  ])

  // MARK: Intra DC

  /// dct_dc_size_luminance (Table B-13).
  static let dcSizeLuma = M4vVlc([
    ("011", 0), ("11", 1), ("10", 2), ("010", 3), ("001", 4), ("0001", 5), ("00001", 6), ("000001", 7),
    ("0000001", 8), ("00000001", 9), ("000000001", 10), ("0000000001", 11), ("00000000001", 12),
  ])

  /// dct_dc_size_chrominance (Table B-14).
  static let dcSizeChroma = M4vVlc([
    ("11", 0), ("10", 1), ("01", 2), ("001", 3), ("0001", 4), ("00001", 5), ("000001", 6), ("0000001", 7),
    ("00000001", 8), ("000000001", 9), ("0000000001", 10), ("00000000001", 11), ("000000000001", 12),
  ])

  // MARK: Transform coefficients

  /// The 102 coefficient codes (without their sign bit) in the order of H.263 Table 16, with what
  /// each means in an inter block (last, run, level) and in an MPEG-4 intra block.
  private static let coefficientCodes: [(code: String, inter: (Int, Int, Int), intra: (Int, Int, Int))] = [
    ("10", (0, 0, 1), (0, 0, 1)), ("1111", (0, 0, 2), (0, 0, 3)), ("010101", (0, 0, 3), (0, 0, 6)),
    ("0010111", (0, 0, 4), (0, 0, 9)), ("00011111", (0, 0, 5), (0, 0, 10)), ("000100101", (0, 0, 6), (0, 0, 13)),
    ("000100100", (0, 0, 7), (0, 0, 14)), ("0000100001", (0, 0, 8), (0, 0, 17)), ("0000100000", (0, 0, 9), (0, 0, 18)),
    ("00000000111", (0, 0, 10), (0, 0, 21)), ("00000000110", (0, 0, 11), (0, 0, 22)),
    ("00000100000", (0, 0, 12), (0, 0, 23)),
    ("110", (0, 1, 1), (0, 0, 2)), ("010100", (0, 1, 2), (0, 1, 2)), ("00011110", (0, 1, 3), (0, 0, 11)),
    ("0000001111", (0, 1, 4), (0, 0, 19)), ("00000100001", (0, 1, 5), (0, 0, 24)),
    ("000001010000", (0, 1, 6), (0, 0, 25)),
    ("1110", (0, 2, 1), (0, 1, 1)), ("00011101", (0, 2, 2), (0, 0, 12)), ("0000001110", (0, 2, 3), (0, 0, 20)),
    ("000001010001", (0, 2, 4), (0, 0, 26)),
    ("01101", (0, 3, 1), (0, 0, 4)), ("000100011", (0, 3, 2), (0, 0, 15)), ("0000001101", (0, 3, 3), (0, 1, 7)),
    ("01100", (0, 4, 1), (0, 0, 5)), ("000100010", (0, 4, 2), (0, 4, 2)), ("000001010010", (0, 4, 3), (0, 0, 27)),
    ("01011", (0, 5, 1), (0, 2, 1)), ("0000001100", (0, 5, 2), (0, 2, 4)), ("000001010011", (0, 5, 3), (0, 1, 9)),
    ("010011", (0, 6, 1), (0, 0, 7)), ("0000001011", (0, 6, 2), (0, 3, 4)), ("000001010100", (0, 6, 3), (0, 6, 3)),
    ("010010", (0, 7, 1), (0, 0, 8)), ("0000001010", (0, 7, 2), (0, 4, 3)),
    ("010001", (0, 8, 1), (0, 3, 1)), ("0000001001", (0, 8, 2), (0, 8, 2)),
    ("010000", (0, 9, 1), (0, 4, 1)), ("0000001000", (0, 9, 2), (0, 5, 3)),
    ("0010110", (0, 10, 1), (0, 1, 3)), ("000001010101", (0, 10, 2), (0, 1, 10)),
    ("0010101", (0, 11, 1), (0, 2, 2)), ("0010100", (0, 12, 1), (0, 7, 1)), ("00011100", (0, 13, 1), (0, 1, 4)),
    ("00011011", (0, 14, 1), (0, 3, 2)), ("000100001", (0, 15, 1), (0, 0, 16)), ("000100000", (0, 16, 1), (0, 1, 5)),
    ("000011111", (0, 17, 1), (0, 1, 6)), ("000011110", (0, 18, 1), (0, 2, 3)), ("000011101", (0, 19, 1), (0, 3, 3)),
    ("000011100", (0, 20, 1), (0, 5, 2)), ("000011011", (0, 21, 1), (0, 6, 2)), ("000011010", (0, 22, 1), (0, 7, 2)),
    ("00000100010", (0, 23, 1), (0, 1, 8)), ("00000100011", (0, 24, 1), (0, 9, 2)),
    ("000001010110", (0, 25, 1), (0, 2, 5)), ("000001010111", (0, 26, 1), (0, 7, 3)),
    ("0111", (1, 0, 1), (1, 0, 1)), ("000011001", (1, 0, 2), (0, 11, 1)), ("00000000101", (1, 0, 3), (1, 0, 6)),
    ("001111", (1, 1, 1), (1, 1, 1)), ("00000000100", (1, 1, 2), (1, 0, 7)),
    ("001110", (1, 2, 1), (1, 2, 1)), ("001101", (1, 3, 1), (0, 5, 1)), ("001100", (1, 4, 1), (1, 0, 2)),
    ("0010011", (1, 5, 1), (1, 5, 1)), ("0010010", (1, 6, 1), (0, 6, 1)), ("0010001", (1, 7, 1), (1, 3, 1)),
    ("0010000", (1, 8, 1), (1, 4, 1)), ("00011010", (1, 9, 1), (1, 9, 1)), ("00011001", (1, 10, 1), (0, 8, 1)),
    ("00011000", (1, 11, 1), (0, 9, 1)), ("00010111", (1, 12, 1), (0, 10, 1)), ("00010110", (1, 13, 1), (1, 0, 3)),
    ("00010101", (1, 14, 1), (1, 6, 1)), ("00010100", (1, 15, 1), (1, 7, 1)), ("00010011", (1, 16, 1), (1, 8, 1)),
    ("000011000", (1, 17, 1), (0, 12, 1)), ("000010111", (1, 18, 1), (1, 0, 4)), ("000010110", (1, 19, 1), (1, 1, 2)),
    ("000010101", (1, 20, 1), (1, 10, 1)), ("000010100", (1, 21, 1), (1, 11, 1)), ("000010011", (1, 22, 1), (1, 12, 1)),
    ("000010010", (1, 23, 1), (1, 13, 1)), ("000010001", (1, 24, 1), (1, 14, 1)),
    ("0000000111", (1, 25, 1), (0, 13, 1)), ("0000000110", (1, 26, 1), (1, 0, 5)), ("0000000101", (1, 27, 1), (1, 1, 3)),
    ("0000000100", (1, 28, 1), (1, 2, 2)), ("00000100100", (1, 29, 1), (1, 3, 2)), ("00000100101", (1, 30, 1), (1, 4, 2)),
    ("00000100110", (1, 31, 1), (1, 15, 1)), ("00000100111", (1, 32, 1), (1, 16, 1)),
    ("000001011000", (1, 33, 1), (0, 14, 1)), ("000001011001", (1, 34, 1), (1, 0, 8)),
    ("000001011010", (1, 35, 1), (1, 5, 2)), ("000001011011", (1, 36, 1), (1, 6, 2)),
    ("000001011100", (1, 37, 1), (1, 17, 1)), ("000001011101", (1, 38, 1), (1, 18, 1)),
    ("000001011110", (1, 39, 1), (1, 19, 1)), ("000001011111", (1, 40, 1), (1, 20, 1)),
  ]

  /// The escape code that starts every coefficient outside the table.
  static let coefficientEscape = -1

  /// Coefficient symbols packed as last << 16 | run << 8 | level (sign bit not read), escape = −1.
  static let interCoefficients = coefficientVlc { $0.inter }
  static let intraCoefficients = coefficientVlc { $0.intra }

  private static func coefficientVlc(_ meaning: ((code: String, inter: (Int, Int, Int), intra: (Int, Int, Int))) -> (Int, Int, Int)) -> M4vVlc {
    var codes = coefficientCodes.map { entry -> (String, Int) in
      let (last, run, level) = meaning(entry)
      return (entry.code, last << 16 | run << 8 | level)
    }
    codes.append(("0000011", coefficientEscape))
    return M4vVlc(codes)
  }

  /// The largest level per run (and the largest run per level) of each table, for escape modes
  /// 1 and 2: [intra][last][run] and [intra][last][level].
  static let maxLevel: [[[Int]]] = limits { ($0.1, $0.2) }
  static let maxRun: [[[Int]]] = limits { ($0.2, $0.1) }

  private static func limits(_ key: ((Int, Int, Int)) -> (Int, Int)) -> [[[Int]]] {
    var out = [[[Int]]](repeating: [[Int]](repeating: [Int](repeating: 0, count: 64), count: 2), count: 2)
    for entry in coefficientCodes {
      for (table, meaning) in [(0, entry.inter), (1, entry.intra)] {
        let (index, value) = key(meaning)
        out[table][meaning.0][index] = max(out[table][meaning.0][index], value)
      }
    }
    return out
  }

  // MARK: Scans

  static let zigzag: [UInt8] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47,
    55, 62, 63,
  ]

  static let alternateHorizontal: [UInt8] = [
    0, 1, 2, 3, 8, 9, 16, 17, 10, 11, 4, 5, 6, 7, 15, 14, 13, 12, 19, 18, 24, 25, 32, 33, 26, 27, 20, 21, 22, 23, 28, 29,
    30, 31, 34, 35, 40, 41, 48, 49, 42, 43, 36, 37, 38, 39, 44, 45, 46, 47, 50, 51, 56, 57, 58, 59, 52, 53, 54, 55, 60,
    61, 62, 63,
  ]

  static let alternateVertical: [UInt8] = [
    0, 8, 16, 24, 1, 9, 2, 10, 17, 25, 32, 40, 48, 56, 57, 49, 41, 33, 26, 18, 3, 11, 4, 12, 19, 27, 34, 42, 50, 58, 35,
    43, 51, 59, 20, 28, 5, 13, 6, 14, 21, 29, 36, 44, 52, 60, 37, 45, 53, 61, 22, 30, 7, 15, 23, 31, 38, 46, 54, 62, 39,
    47, 55, 63,
  ]

  // MARK: Quantisation

  /// The default intra and non-intra matrices of MPEG quantisation, in raster order.
  static let defaultIntraMatrix: [UInt8] = [
    8, 17, 18, 19, 21, 23, 25, 27, 17, 18, 19, 21, 23, 25, 27, 28, 20, 21, 22, 23, 24, 26, 28, 30, 21, 22, 23, 24, 26,
    28, 30, 32, 22, 23, 24, 26, 28, 30, 32, 35, 23, 24, 26, 28, 30, 32, 35, 38, 25, 26, 28, 30, 32, 35, 38, 41, 27, 28,
    30, 32, 35, 38, 41, 45,
  ]

  static let defaultInterMatrix: [UInt8] = [
    16, 17, 18, 19, 20, 21, 22, 23, 17, 18, 19, 20, 21, 22, 23, 24, 18, 19, 20, 21, 22, 23, 24, 25, 19, 20, 21, 22, 23,
    24, 26, 27, 20, 21, 22, 23, 25, 26, 27, 28, 21, 22, 23, 24, 26, 27, 28, 30, 22, 23, 24, 26, 27, 28, 30, 31, 23, 24,
    25, 27, 28, 30, 31, 33,
  ]

  /// The intra DC scaler for a quantiser (1…31): [luma, chroma].
  @inline(__always)
  static func dcScaler(_ qp: Int, chroma: Bool) -> Int {
    if qp < 5 { return 8 }
    if chroma { return qp < 25 ? (qp + 13) >> 1 : qp - 6 }
    if qp < 9 { return 2 * qp }
    return qp < 25 ? qp + 8 : 2 * qp - 16
  }

  /// The quantiser below which intra DC uses its own code, per intra_dc_vlc_thr.
  static let intraDcThreshold = [32, 13, 15, 17, 19, 21, 23, 1]
}
