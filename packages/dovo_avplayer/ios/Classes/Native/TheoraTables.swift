// OWNER: NAT-06
//
// Constant tables of the Theora I specification for Dovo's own Theora decoder
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5d): the zig-zag order, the block order inside a
// superblock, the macroblock coding mode alphabets and the motion vector code.

import Foundation

enum TheoraTables {
  /// Natural (raster) coefficient index for each zig-zag index.
  static let zigzag: [Int] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
  ]

  /// The blocks of a superblock in coded order (a Hilbert curve), as (x, y) with y counted up.
  static let superblockOrder: [(x: Int, y: Int)] = [
    (0, 0), (1, 0), (1, 1), (0, 1), (0, 2), (0, 3), (1, 3), (1, 2),
    (2, 2), (2, 3), (3, 3), (3, 2), (3, 1), (2, 1), (2, 0), (3, 0),
  ]

  /// The macroblocks of a superblock in coded order, as (x, y) with y counted up.
  static let macroblockOrder: [(x: Int, y: Int)] = [(0, 0), (0, 1), (1, 1), (1, 0)]

  // Macroblock coding modes.
  static let interNoMv = 0
  static let intra = 1
  static let interMv = 2
  static let interMvLast = 3
  static let interMvLast2 = 4
  static let goldenNoMv = 5
  static let goldenMv = 6
  static let interMvFour = 7

  /// The mode for each rank, for mode schemes 1 to 7 (scheme 0 sends its own alphabet).
  static let modeAlphabets: [[Int]] = [
    [3, 4, 2, 0, 1, 5, 6, 7],
    [3, 4, 0, 2, 1, 5, 6, 7],
    [3, 2, 4, 0, 1, 5, 6, 7],
    [3, 2, 0, 4, 1, 5, 6, 7],
    [0, 3, 4, 2, 1, 5, 6, 7],
    [0, 5, 3, 4, 2, 1, 6, 7],
    [0, 1, 2, 3, 4, 5, 6, 7],
  ]

  /// The reference frame of each mode: 0 none (intra), 1 the previous frame, 2 the golden frame.
  static let modeReference: [UInt8] = [1, 0, 1, 1, 1, 2, 2, 1]

  /// The motion vector component code, indexed by the next 8 bits: `value + 32 | length << 8`.
  static let motionCode: [UInt16] = {
    var table = [UInt16](repeating: 0, count: 256)
    func put(_ code: Int, _ length: Int, _ value: Int) {
      let shift = 8 - length
      for i in 0..<(1 << shift) { table[(code << shift) | i] = UInt16(value + 32) | UInt16(length) << 8 }
    }
    put(0b000, 3, 0)
    put(0b001, 3, 1)
    put(0b010, 3, -1)
    put(0b0110, 4, 2)
    put(0b0111, 4, -2)
    put(0b1000, 4, 3)
    put(0b1001, 4, -3)
    for m in 0..<4 {
      put(0b101000 | m << 1, 6, 4 + m)
      put(0b101001 | m << 1, 6, -(4 + m))
    }
    for m in 0..<8 {
      put(0b1100000 | m << 1, 7, 8 + m)
      put(0b1100001 | m << 1, 7, -(8 + m))
    }
    for m in 0..<16 {
      put(0b1110_0000 | m << 1, 8, 16 + m)
      put(0b1110_0001 | m << 1, 8, -(16 + m))
    }
    return table
  }()
}
