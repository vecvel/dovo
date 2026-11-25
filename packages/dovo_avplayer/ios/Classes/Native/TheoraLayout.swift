// OWNER: NAT-06
//
// The block geometry of a Theora stream for Dovo's own Theora decoder
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5d), computed once per stream: planes, the coded order of
// blocks (superblocks bottom-up in raster order, Hilbert order inside each), the macroblocks in
// coded order with their luma and chroma blocks, and the padded frame stores the decoder
// reconstructs into (rows bottom-up, as Theora counts them).

import Foundation

struct TheoraPlane {
  let width: Int
  let height: Int
  let blocksWide: Int
  let blocksHigh: Int
  /// Index of the plane's first block in raster block numbering (all planes back to back).
  let firstBlock: Int
}

/// A fixed-size, zero-initialized buffer that lives as long as its owner.
final class TheoraArray<T> {
  let pointer: UnsafeMutablePointer<T>
  let count: Int

  init(_ count: Int, _ value: T) {
    self.count = count
    pointer = .allocate(capacity: max(count, 1))
    pointer.initialize(repeating: value, count: max(count, 1))
  }

  deinit {
    pointer.deinitialize(count: max(count, 1))
    pointer.deallocate()
  }
}

final class TheoraLayout {
  let planes: [TheoraPlane]
  let blockCount: Int
  let superblockCount: Int
  let macroblockCount: Int
  /// Chroma blocks per macroblock and plane (1, 2 or 4).
  let chromaPerMacroblock: Int
  /// All blocks (raster numbering) in coded order.
  let codedOrder: TheoraArray<Int32>
  /// Each superblock's range in [codedOrder] (superblockCount + 1 entries).
  let superblockStart: TheoraArray<Int32>
  /// The four luma blocks of each macroblock, in raster order (bottom-left first).
  let macroblockLuma: TheoraArray<Int32>
  /// The chroma blocks of each macroblock: Cb then Cr, [chromaPerMacroblock] each, in raster order.
  let macroblockChroma: TheoraArray<Int32>
  /// The macroblock (coded order) each block belongs to.
  let blockMacroblock: TheoraArray<Int32>

  init(_ info: TheoraInfo) {
    let sx = info.chromaShiftX, sy = info.chromaShiftY
    let lumaWide = info.frameWidthMbs * 2, lumaHigh = info.frameHeightMbs * 2
    var planes: [TheoraPlane] = []
    var first = 0
    for pli in 0..<3 {
      let bw = pli == 0 ? lumaWide : lumaWide >> sx
      let bh = pli == 0 ? lumaHigh : lumaHigh >> sy
      planes.append(TheoraPlane(width: bw * 8, height: bh * 8, blocksWide: bw, blocksHigh: bh, firstBlock: first))
      first += bw * bh
    }
    self.planes = planes
    blockCount = first
    chromaPerMacroblock = (2 >> sx) * (2 >> sy)

    // Coded order of the blocks.
    var superblocks = 0
    for p in planes { superblocks += ((p.blocksWide + 3) / 4) * ((p.blocksHigh + 3) / 4) }
    superblockCount = superblocks
    codedOrder = TheoraArray(first, 0)
    superblockStart = TheoraArray(superblocks + 1, 0)
    var coded = 0, sbi = 0
    for p in planes {
      for sby in 0..<((p.blocksHigh + 3) / 4) {
        for sbx in 0..<((p.blocksWide + 3) / 4) {
          superblockStart.pointer[sbi] = Int32(coded)
          sbi += 1
          for (x, y) in TheoraTables.superblockOrder {
            let bx = sbx * 4 + x, by = sby * 4 + y
            guard bx < p.blocksWide, by < p.blocksHigh else { continue }
            codedOrder.pointer[coded] = Int32(p.firstBlock + by * p.blocksWide + bx)
            coded += 1
          }
        }
      }
    }
    superblockStart.pointer[sbi] = Int32(coded)

    // Macroblocks in coded order.
    let mbs = info.frameWidthMbs * info.frameHeightMbs
    macroblockCount = mbs
    macroblockLuma = TheoraArray(mbs * 4, 0)
    macroblockChroma = TheoraArray(mbs * 2 * chromaPerMacroblock, 0)
    blockMacroblock = TheoraArray(first, 0)
    let luma = planes[0]
    var mbi = 0
    for sby in 0..<((luma.blocksHigh + 3) / 4) {
      for sbx in 0..<((luma.blocksWide + 3) / 4) {
        for (qx, qy) in TheoraTables.macroblockOrder {
          let mbx = sbx * 2 + qx, mby = sby * 2 + qy
          guard mbx < info.frameWidthMbs, mby < info.frameHeightMbs else { continue }
          for i in 0..<4 {
            let b = luma.firstBlock + (mby * 2 + (i >> 1)) * luma.blocksWide + mbx * 2 + (i & 1)
            macroblockLuma.pointer[mbi * 4 + i] = Int32(b)
            blockMacroblock.pointer[b] = Int32(mbi)
          }
          let cw = 2 >> sx, ch = 2 >> sy
          for pli in 1...2 {
            let p = planes[pli]
            for i in 0..<chromaPerMacroblock {
              let bx = mbx * cw + i % cw, by = mby * ch + i / cw
              let b = p.firstBlock + by * p.blocksWide + bx
              macroblockChroma.pointer[(mbi * 2 + pli - 1) * chromaPerMacroblock + i] = Int32(b)
              blockMacroblock.pointer[b] = Int32(mbi)
            }
          }
          mbi += 1
        }
      }
    }
  }
}

/// One reconstructed frame: three planes with replicated borders, rows bottom-up.
final class TheoraFrame {
  static let pad = 32

  private let storage: UnsafeMutablePointer<UInt8>
  private let size: Int
  /// The first sample of each plane (bottom-left).
  let origin: [UnsafeMutablePointer<UInt8>]
  let stride: [Int]
  private let widths: [Int]
  private let heights: [Int]

  init(_ planes: [TheoraPlane]) {
    let pad = Self.pad
    var total = 0
    var strides: [Int] = []
    var offsets: [Int] = []
    for p in planes {
      let stride = (p.width + 2 * pad + 15) & ~15
      strides.append(stride)
      offsets.append(total + pad * stride + pad)
      total += stride * (p.height + 2 * pad)
    }
    size = total
    let memory = UnsafeMutablePointer<UInt8>.allocate(capacity: total)
    memory.initialize(repeating: 0, count: total)
    storage = memory
    origin = offsets.map { memory + $0 }
    stride = strides
    widths = planes.map(\.width)
    heights = planes.map(\.height)
  }

  deinit {
    storage.deallocate()
  }

  /// Replicates [pli]'s edge samples into its padding (so motion vectors may point outside).
  func extendBorders(_ pli: Int) {
    let pad = Self.pad, w = widths[pli], h = heights[pli], s = stride[pli], o = origin[pli]
    for y in 0..<h {
      let row = o + y * s
      (row - pad).update(repeating: row[0], count: pad)
      (row + w).update(repeating: row[w - 1], count: pad)
    }
    let full = w + 2 * pad
    let bottom = o - pad, top = o + (h - 1) * s - pad
    for k in 1...pad {
      (bottom - k * s).update(from: bottom, count: full)
      (top + k * s).update(from: top, count: full)
    }
  }
}
