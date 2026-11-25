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

  /// Intensity compensation applied to this picture as a reference (8.3.8, 10.3.8): the standard
  /// keeps the post-compensated samples of a compensated reference for every later prediction
  /// from it (B pictures, the next field, a second compensation on top of the first). The
  /// samples stay as decoded, for display, and predictions read them through these maps: four
  /// 256-entry tables, index (parity * 2 + plane) * 256 with plane 0 luma, 1 chroma.
  let intensityMaps: UnsafeMutablePointer<UInt8>
  /// Whether field parity 0/1 has been compensated.
  private(set) var intensityInUse = [false, false]

  /// Repeat count from the picture header (RPTFRM: extra frames; RFF: one extra field) and the
  /// pan-scan windows in force, for display.
  var repeatFrames = 0
  var repeatField = false
  var panScan: [Vc1PanScanWindow] = []
  /// The coded size, and for Simple/Main multiresolution coding the RESPIC scale it was coded
  /// at (bit 0 half width, bit 1 half height; 0 full size).
  var codedWidth = 0
  var codedHeight = 0
  var multires = 0

  init(frame: VideoFrame, mbWidth: Int, mbHeight: Int) {
    self.frame = frame
    self.mbWidth = mbWidth
    self.mbHeight = mbHeight
    let n = mbWidth * mbHeight
    directMv = .allocate(capacity: 4 * n)
    directMv.initialize(repeating: .zero, count: 4 * n)
    directFlags = .allocate(capacity: 2 * n)
    directFlags.initialize(repeating: 1, count: 2 * n)
    intensityMaps = .allocate(capacity: 4 * 256)
    intensityMaps.initialize(repeating: 0, count: 4 * 256)
    resetIntensity()
  }

  deinit {
    directMv.deallocate()
    directFlags.deallocate()
    intensityMaps.deallocate()
  }

  /// Back to uncompensated (a new picture in a recycled object).
  func resetIntensity() {
    for t in 0..<4 {
      let table = intensityMaps + t * 256
      for i in 0..<256 { table[i] = UInt8(i) }
    }
    intensityInUse = [false, false]
  }

  /// Compensates field [parity] with LUMSCALE/LUMSHIFT on top of what it already has (Figure 67).
  func applyIntensity(scale lumscale: Int, shift lumshift: Int, parity: Int) {
    var scale: Int, shift: Int
    if lumscale == 0 {
      scale = -64
      shift = (255 - lumshift * 2) * 64
      if lumshift > 31 { shift += 128 << 6 }
    } else {
      scale = lumscale + 32
      shift = lumshift > 31 ? (lumshift - 64) * 64 : lumshift << 6
    }
    let luma = intensityMaps + parity * 512, chroma = luma + 256
    for i in 0..<256 {
      luma[i] = UInt8(clamping: (scale * Int(luma[i]) + shift + 32) >> 6)
      chroma[i] = UInt8(clamping: (scale * (Int(chroma[i]) - 128) + 128 * 64 + 32) >> 6)
    }
    intensityInUse[parity] = true
  }

  /// The intensity map of field [parity] for plane [plane] (0 luma, else chroma), nil when that
  /// field is uncompensated.
  @inline(__always)
  func intensityMap(parity: Int, plane: Int) -> UnsafePointer<UInt8>? {
    guard intensityInUse[parity] else { return nil }
    return UnsafePointer(intensityMaps + (parity * 2 + (plane == 0 ? 0 : 1)) * 256)
  }

  /// Copies [anchor] as a skipped picture: a P picture identical to its reference, which is the
  /// reference as predictions see it (with its intensity compensation applied).
  func copyAsSkipped(of anchor: Vc1Picture) {
    frame.copy(from: anchor.frame)
    type = .p
    fcm = anchor.fcm
    rangeReduced = anchor.rangeReduced
    rangeMapY = anchor.rangeMapY
    rangeMapUV = anchor.rangeMapUV
    codedWidth = anchor.codedWidth
    codedHeight = anchor.codedHeight
    multires = anchor.multires
    panScan = anchor.panScan
    repeatFrames = 0
    repeatField = false
    clearDirect()
    resetIntensity()
    guard anchor.intensityInUse[0] || anchor.intensityInUse[1] else { return }
    for p in 0..<3 {
      let plane = frame.plane(p)
      for y in 0..<plane.height {
        guard let map = anchor.intensityMap(parity: y & 1, plane: p) else { continue }
        let row = plane.row(y)
        for x in 0..<plane.width { row[x] = map[Int(row[x])] }
      }
    }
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
