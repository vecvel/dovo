// OWNER: NAT-06
//
// Decoded-picture storage shared by the VP8 and VP9 decoders: three planes with a replicated
// border, so motion compensation can read outside the picture without per-pixel clamping, and a
// small pool that recycles pictures once no reference slot holds them. Pictures store samples
// natively: 8-bit video in bytes, deeper video in 16-bit words.

import Foundation

/// A stored sample type: `UInt8` for 8-bit pictures, `UInt16` for 10- and 12-bit ones.
protocol VpxSample: FixedWidthInteger & UnsignedInteger & SIMDScalar & Codable {}
extension UInt8: VpxSample {}
extension UInt16: VpxSample {}

/// The format of a picture whatever its sample type (reference slots hold either kind).
protocol VpxAnyPicture: AnyObject {
  var width: Int { get }
  var height: Int { get }
  var bitDepth: Int { get }
  var chromaShiftX: Int { get }
  var chromaShiftY: Int { get }
}

/// One plane: `origin` points at sample (0, 0); rows are `stride` samples apart; `border` samples
/// are addressable on every side of the `width` x `height` area.
struct VpxPlane<Pixel: VpxSample> {
  let origin: UnsafeMutablePointer<Pixel>
  let stride: Int
  let width: Int
  let height: Int
  let border: Int

  @inline(__always)
  func row(_ y: Int) -> UnsafeMutablePointer<Pixel> { origin + y * stride }

  @inline(__always)
  func pointer(_ x: Int, _ y: Int) -> UnsafeMutablePointer<Pixel> { origin + y * stride + x }

  /// Replicates the edge samples of the `visibleWidth` x `visibleHeight` area into everything
  /// outside it (including the decoded area past the visible size), as both formats' motion
  /// compensation expects.
  func extendEdges(visibleWidth: Int, visibleHeight: Int) {
    let w = min(max(visibleWidth, 1), width)
    let h = min(max(visibleHeight, 1), height)
    let right = width + border - w
    for y in 0..<h {
      let row = origin + y * stride
      let left = row[0]
      let last = row[w - 1]
      (row - border).update(repeating: left, count: border)
      (row + w).update(repeating: last, count: right)
    }
    let full = width + 2 * border
    let top = origin - border
    let bottomSource = origin + (h - 1) * stride - border
    for y in 1...border {
      (top - y * stride).update(from: top, count: full)
    }
    for y in h..<(height + border) {
      (origin + y * stride - border).update(from: bottomSource, count: full)
    }
  }

  /// Fills the whole plane, borders included.
  func fill(_ value: Pixel) {
    let full = width + 2 * border
    for y in -border..<(height + border) {
      (origin + y * stride - border).update(repeating: value, count: full)
    }
  }
}

/// A picture with three planes of `Pixel` samples.
final class VpxPicture<Pixel: VpxSample>: VpxAnyPicture {
  /// The decoded area of the luma plane (whole macroblocks or superblocks).
  let alignedWidth: Int
  let alignedHeight: Int
  let chromaShiftX: Int
  let chromaShiftY: Int
  let border: Int
  let y: VpxPlane<Pixel>
  let u: VpxPlane<Pixel>
  let v: VpxPlane<Pixel>

  // Per-use metadata, set by the decoder each time the picture is (re)used.
  var width = 0
  var height = 0
  var bitDepth = 8

  private let storage: UnsafeMutablePointer<Pixel>

  init(alignedWidth: Int, alignedHeight: Int, chromaShiftX: Int, chromaShiftY: Int, border: Int) {
    self.alignedWidth = alignedWidth
    self.alignedHeight = alignedHeight
    self.chromaShiftX = chromaShiftX
    self.chromaShiftY = chromaShiftY
    self.border = border
    let cw = (alignedWidth + chromaShiftX) >> chromaShiftX
    let ch = (alignedHeight + chromaShiftY) >> chromaShiftY
    // Strides rounded to 64 samples keep rows cache-line aligned.
    let lumaStride = (alignedWidth + 2 * border + 63) & ~63
    let chromaStride = (cw + 2 * border + 63) & ~63
    let lumaCount = lumaStride * (alignedHeight + 2 * border)
    let chromaCount = chromaStride * (ch + 2 * border)
    let total = lumaCount + 2 * chromaCount + 64
    storage = UnsafeMutablePointer<Pixel>.allocate(capacity: total)
    storage.initialize(repeating: 0, count: total)
    let yOrigin = storage + border * lumaStride + border
    let uOrigin = storage + lumaCount + border * chromaStride + border
    let vOrigin = storage + lumaCount + chromaCount + border * chromaStride + border
    y = VpxPlane(origin: yOrigin, stride: lumaStride, width: alignedWidth, height: alignedHeight, border: border)
    u = VpxPlane(origin: uOrigin, stride: chromaStride, width: cw, height: ch, border: border)
    v = VpxPlane(origin: vOrigin, stride: chromaStride, width: cw, height: ch, border: border)
  }

  deinit { storage.deallocate() }

  @inline(__always)
  func plane(_ index: Int) -> VpxPlane<Pixel> {
    index == 0 ? y : (index == 1 ? u : v)
  }

  func matches(alignedWidth: Int, alignedHeight: Int, chromaShiftX: Int, chromaShiftY: Int) -> Bool {
    self.alignedWidth == alignedWidth && self.alignedHeight == alignedHeight
      && self.chromaShiftX == chromaShiftX && self.chromaShiftY == chromaShiftY
  }

  /// Replicates the visible picture's edges into the borders (and the decoded area past the
  /// visible size); call once the picture is final and before it is used as a reference.
  func extendEdges(visibleWidth: Int, visibleHeight: Int) {
    let cw = (visibleWidth + chromaShiftX) >> chromaShiftX
    let ch = (visibleHeight + chromaShiftY) >> chromaShiftY
    VpxParallel.forEach(3) { p in
      if p == 0 {
        self.y.extendEdges(visibleWidth: visibleWidth, visibleHeight: visibleHeight)
      } else {
        self.plane(p).extendEdges(visibleWidth: cw, visibleHeight: ch)
      }
    }
  }
}

/// Recycles pictures: a picture is free when only the pool holds it.
final class VpxPicturePool<Pixel: VpxSample> {
  private var pictures: [VpxPicture<Pixel>] = []
  let border: Int

  init(border: Int) { self.border = border }

  /// A picture of the given layout that no reference slot or caller still holds.
  func acquire(alignedWidth: Int, alignedHeight: Int, chromaShiftX: Int, chromaShiftY: Int) -> VpxPicture<Pixel> {
    for i in pictures.indices where isKnownUniquelyReferenced(&pictures[i]) {
      if pictures[i].matches(alignedWidth: alignedWidth, alignedHeight: alignedHeight,
                             chromaShiftX: chromaShiftX, chromaShiftY: chromaShiftY) {
        return pictures[i]
      }
    }
    // Drop free pictures of another layout before allocating.
    var i = 0
    while i < pictures.count {
      if isKnownUniquelyReferenced(&pictures[i]) {
        pictures.remove(at: i)
      } else {
        i += 1
      }
    }
    let picture = VpxPicture<Pixel>(alignedWidth: alignedWidth, alignedHeight: alignedHeight,
                                    chromaShiftX: chromaShiftX, chromaShiftY: chromaShiftY, border: border)
    pictures.append(picture)
    return picture
  }

  func removeAll() { pictures.removeAll() }
}
