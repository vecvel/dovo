// OWNER: NAT-06
//
// The 8 × 8 inverse DCT of Dovo's own MPEG-1 / MPEG-2 video decoder (docs/v1.2/player/
// NATIVE_ENGINE.md, step 5b): the MPEG-family integer transform (`M4vIdct`, NEON in
// `dovo_simd_idct.c`), which meets the IEEE 1180 accuracy ISO/IEC 13818-2 Annex A asks for and is
// the transform the reference decoder and the common encoders use, so pictures don't drift from
// theirs. A block whose only coefficient is the DC takes an exact shortcut.

import Foundation

enum Mpeg2Idct {
  private static let c4: Int32 = 16383

  /// Inverse-transforms [block] (raster order; [dcOnly] when only the first coefficient is
  /// non-zero) into [dst]: put for intra blocks, added to the prediction otherwise. Leaves [block]
  /// zeroed for the next one.
  @inline(__always)
  static func apply(_ block: UnsafeMutablePointer<Int16>, dcOnly: Bool, dst: UnsafeMutablePointer<UInt8>, stride: Int,
                    add: Bool) {
    if dcOnly {
      dcBlock(block, dst: dst, stride: stride, add: add)
    } else {
      M4vIdct.transformStore(block, to: dst, stride: stride, add: add)
    }
  }

  /// The full transform through the scalar reference, without the SIMD kernel or the DC shortcut
  /// (for the SIMD check).
  static func applyReference(_ block: UnsafeMutablePointer<Int16>, dst: UnsafeMutablePointer<UInt8>,
                             stride: Int, add: Bool) {
    M4vIdct.transformReference(block)
    M4vIdct.store(block, to: dst, stride: stride, add: add)
    block.update(repeating: 0, count: 64)
  }

  /// Clears [block] after an abandoned decode.
  @inline(__always) static func clear(_ block: UnsafeMutablePointer<Int16>) { block.update(repeating: 0, count: 64) }

  /// Only the DC: the row pass of row 0 gives one value, the column pass one value for all 64.
  private static func dcBlock(_ block: UnsafeMutablePointer<Int16>, dst: UnsafeMutablePointer<UInt8>, stride: Int,
                              add: Bool) {
    let first = Int16(truncatingIfNeeded: (c4 &* Int32(block[0]) &+ 1024) >> 11)
    block[0] = 0
    let v = SIMD8<Int16>(repeating: Int16(truncatingIfNeeded: (c4 &* Int32(first &+ 32)) >> 16) >> 4)
    let lo = SIMD8<Int16>(repeating: 0), hi = SIMD8<Int16>(repeating: 255)
    for r in 0..<8 {
      let line = dst + r * stride
      var sum = v
      if add { sum = sum &+ SIMD8<Int16>(truncatingIfNeeded: UnsafeRawPointer(line).loadUnaligned(as: SIMD8<UInt8>.self)) }
      UnsafeMutableRawPointer(line).storeBytes(of: SIMD8<UInt8>(truncatingIfNeeded: sum.clamped(lowerBound: lo, upperBound: hi)),
                                               as: SIMD8<UInt8>.self)
    }
  }
}
