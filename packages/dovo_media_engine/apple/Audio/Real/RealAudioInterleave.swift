// OWNER: NAT-07
//
// RealAudio's block interleaving, undone (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia). Encoders
// spread the frames of a block over its rows so a lost packet costs scattered pieces instead of
// whole frames; a reader gathers the rows of a block and hands out the frames in order. Shared by
// the RealMedia reader and the Matroska reader (which carries RealAudio rows as its blocks).
//
// - `Int4` (28.8): coded frames go down two-row columns; row y fills slot y of each column.
// - `genr` (Cook, ATRAC3): sub-packet x of row y lands at column x, even rows first.
// - `sipr` (Sipro): rows stack in order, then 38 pairs of nibble runs trade places.

import Foundation

struct RealAudioDeinterleaver {
  let header: RealAudioHeader
  private var block: [UInt8]
  /// The next row of the block being gathered.
  private(set) var row = 0
  private var blockTimeNs: Int64 = 0

  /// A de-interleaver for [header]'s geometry, or nil when the stream isn't block interleaved (or
  /// its geometry doesn't hold together).
  init?(header: RealAudioHeader) {
    guard header.isBlockInterleaved, header.codecFrameSize > 0, header.frameSize * header.subPacketHeight > 0,
          header.frameSize * header.subPacketHeight <= 1 << 24,
          header.frameSize * header.subPacketHeight >= header.codecFrameSize else { return nil }
    self.header = header
    block = [UInt8](repeating: 0, count: header.frameSize * header.subPacketHeight)
  }

  /// Bytes one row takes in a stream that stores rows back to back.
  var rowBytes: Int { header.frameSize }

  /// Codec frames one block holds.
  var framesPerBlock: Int { block.count / header.codecFrameSize }

  /// Forgets a partly gathered block (after a seek).
  mutating func reset() { row = 0 }

  /// Takes one row received at [timeNs] ([startsBlock]: it is a block's first row, as a keyframe
  /// flag says); when it completes the block, the block's codec frames with their times (the
  /// block's time, then one frame duration apart).
  mutating func add(_ data: [UInt8], timeNs: Int64, startsBlock: Bool = false) -> [(data: Data, timeNs: Int64)] {
    if startsBlock { row = 0 }
    if row == 0 { blockTimeNs = timeNs }
    place(data)
    row += 1
    guard row >= header.subPacketHeight else { return [] }
    row = 0
    if header.interleaver == "sipr" { Self.unswapSipro(&block, rows: header.subPacketHeight, rowBytes: header.frameSize) }
    let size = header.codecFrameSize, frameNs = header.frameDurationNs
    var out: [(data: Data, timeNs: Int64)] = []
    var at = 0, ns = blockTimeNs
    while at + size <= block.count {
      out.append((Data(block[at..<(at + size)]), ns))
      at += size
      ns += frameNs
    }
    return out
  }

  /// Puts row [row] where it belongs in the block (missing bytes read as zeros).
  private mutating func place(_ data: [UInt8]) {
    let y = row, h = header.subPacketHeight, w = header.frameSize
    func put(_ from: Int, _ to: Int, _ n: Int) {
      guard to >= 0, n > 0, to + n <= block.count else { return }
      for k in 0..<n { block[to + k] = from + k < data.count ? data[from + k] : 0 }
    }
    switch header.interleaver {
    case "Int4":
      let size = header.codedFrameSize
      for x in 0..<(h / 2) { put(x * size, x * 2 * w + y * size, size) }
    case "genr":
      let size = header.subPacketSize
      for x in 0..<(w / size) { put(x * size, size * (h * x + ((h + 1) / 2) * (y & 1) + (y >> 1)), size) }
    default:
      put(0, y * w, w)
    }
  }

  /// Sipro's 38 nibble-run exchanges.
  private static let siproSwaps: [(UInt8, UInt8)] = [
    (0, 63), (1, 22), (2, 44), (3, 90), (5, 81), (7, 31), (8, 86), (9, 58), (10, 36), (12, 68), (13, 39),
    (14, 73), (15, 53), (16, 69), (17, 57), (19, 88), (20, 34), (21, 71), (24, 46), (25, 94), (26, 54),
    (28, 75), (29, 50), (32, 70), (33, 92), (35, 74), (38, 85), (40, 56), (42, 87), (43, 65), (45, 59),
    (48, 79), (49, 93), (51, 89), (55, 95), (61, 76), (67, 83), (77, 80),
  ]

  /// The block is 96 runs of nibbles; the listed run pairs trade places (its own inverse).
  static func unswapSipro(_ b: inout [UInt8], rows: Int, rowBytes: Int) {
    let run = rows * rowBytes * 2 / 96
    guard run > 0, run * 96 <= b.count * 2 else { return }
    func nibble(_ n: Int) -> UInt8 { (b[n >> 1] >> UInt8(4 * (n & 1))) & 0xF }
    func set(_ n: Int, _ v: UInt8) {
      let shift = UInt8(4 * (n & 1))
      b[n >> 1] = (b[n >> 1] & ~(0xF << shift)) | (v << shift)
    }
    for (p, q) in siproSwaps {
      let a = Int(p) * run, c = Int(q) * run
      for k in 0..<run {
        let x = nibble(a + k), y = nibble(c + k)
        set(a + k, y)
        set(c + k, x)
      }
    }
  }
}

extension RealAudioHeader {
  /// The header of a RealAudio track inside Matroska: there the codec decides the interleaving
  /// (blocks are always rows), not the header's interleaver field. nil for a codec without one or
  /// a geometry that doesn't hold together.
  static func matroska(codecId: String, codecPrivate: Data?) -> RealAudioHeader? {
    guard let data = codecPrivate, var h = RealAudioHeader.parse(data) else { return nil }
    switch codecId {
    case "A_REAL/28_8": h.interleaver = "Int4"
    case "A_REAL/COOK", "A_REAL/ATRC": h.interleaver = "genr"
    case "A_REAL/SIPR": h.interleaver = "sipr"
    default: return nil
    }
    guard h.codedFrameSize > 0, h.subPacketHeight > 0, h.frameSize > 0 else { return nil }
    switch h.interleaver {
    case "Int4":
      guard h.subPacketHeight & 1 == 0, 2 * h.frameSize == h.subPacketHeight * h.codedFrameSize else { return nil }
    case "genr":
      guard h.subPacketSize > 0, h.frameSize % h.subPacketSize == 0 else { return nil }
    default:
      guard h.codecFrameSize > 0 else { return nil }
    }
    return h
  }
}
