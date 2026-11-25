// OWNER: NAT-06
//
// One decoded VC-1 picture: its samples and what later pictures need from it (the motion vectors
// B pictures predict direct mode from, the range it was coded at, whether it is interlaced).

import Foundation

final class Vc1Picture {
  let frame: VideoFrame
  let mbWidth: Int
  let mbHeight: Int
  var type: Vc1PictureType = .i
  var fcm: Vc1FrameCoding = .progressive
  /// Simple/Main RANGEREDFRM: the samples are at reduced range.
  var rangeReduced = false
  /// Advanced RANGE_MAPY / RANGE_MAPUV in force when it was coded.
  var rangeMapY: Int?
  var rangeMapUV: Int?
  /// Display order key (anchors and B pictures interleave by decode position).
  var ptsNs: Int64 = 0

  /// Direct-mode co-located data, per field index (0 for frames) and macroblock: the motion
  /// vectors of blocks 0 and 2, and flags (bit 0 intra, bit 1 opposite-field reference).
  let directMv: UnsafeMutablePointer<SIMD2<Int16>>
  let directFlags: UnsafeMutablePointer<UInt8>

  init(frame: VideoFrame, mbWidth: Int, mbHeight: Int) {
    self.frame = frame
    self.mbWidth = mbWidth
    self.mbHeight = mbHeight
    let n = mbWidth * mbHeight
    directMv = .allocate(capacity: 4 * n)
    directMv.initialize(repeating: .zero, count: 4 * n)
    directFlags = .allocate(capacity: 2 * n)
    directFlags.initialize(repeating: 1, count: 2 * n)
  }

  deinit {
    directMv.deallocate()
    directFlags.deallocate()
  }

  /// Interlaced pictures replicate their edges per field when referenced.
  var interlaced: Bool { fcm != .progressive }

  @inline(__always)
  func directIndex(field: Int, mb: Int) -> Int { field * mbWidth * mbHeight + mb }

  /// Marks every macroblock intra with zero motion (an I picture as a direct-mode co-located).
  func clearDirect() {
    let n = mbWidth * mbHeight
    directMv.update(repeating: .zero, count: 4 * n)
    directFlags.update(repeating: 1, count: 2 * n)
  }
}
