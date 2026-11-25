// OWNER: NAT-06
//
// Picture memory shared by the software video decoders: planar 4:2:0 frames the decoders work in,
// the conversion to IOSurface-backed bi-planar CVPixelBuffers for the display layer, and the
// timestamp queue that hands pictures their presentation times.

import CoreVideo
import Foundation

/// One 8-bit sample plane. The pointer is owned by the `VideoFrame` it belongs to.
struct VideoPlane {
  let data: UnsafeMutablePointer<UInt8>
  let stride: Int
  let width: Int
  let height: Int

  @inline(__always)
  func row(_ y: Int) -> UnsafeMutablePointer<UInt8> { data + y * stride }
}

/// A decoded 4:2:0 picture in three planes, sized to whole macroblocks. Frames are recycled by a
/// `VideoFramePool`, so a steady stream allocates nothing.
final class VideoFrame {
  let width: Int
  let height: Int
  let luma: VideoPlane
  let cb: VideoPlane
  let cr: VideoPlane
  private let storage: UnsafeMutableRawPointer

  init(width: Int, height: Int) {
    self.width = width
    self.height = height
    let lumaStride = (width + 63) & ~63
    let chromaStride = ((width >> 1) + 63) & ~63
    let lumaBytes = lumaStride * height
    let chromaBytes = chromaStride * (height >> 1)
    storage = .allocate(byteCount: lumaBytes + 2 * chromaBytes + 64, alignment: 64)
    memset(storage, 0, lumaBytes + 2 * chromaBytes + 64)
    let base = storage.assumingMemoryBound(to: UInt8.self)
    luma = VideoPlane(data: base, stride: lumaStride, width: width, height: height)
    cb = VideoPlane(data: base + lumaBytes, stride: chromaStride, width: width >> 1, height: height >> 1)
    cr = VideoPlane(data: base + lumaBytes + chromaBytes, stride: chromaStride, width: width >> 1,
                    height: height >> 1)
  }

  deinit { storage.deallocate() }

  /// Plane 0 (luma), 1 (Cb) or 2 (Cr).
  @inline(__always)
  func plane(_ index: Int) -> VideoPlane { index == 0 ? luma : (index == 1 ? cb : cr) }

  /// Copies all samples of [other] (same size).
  func copy(from other: VideoFrame) {
    for p in 0..<3 {
      let a = plane(p), b = other.plane(p)
      memcpy(a.data, b.data, min(a.stride * a.height, b.stride * b.height))
    }
  }
}

extension VideoFrame {
  /// Fills this frame from [source], decoded at half width and/or half height ([horizontal],
  /// [vertical]) with [lumaWidth]x[lumaHeight] coded luma samples. Each output sample lies a
  /// quarter of a source sample from its nearer source sample: weights 3/4 and 1/4, the source
  /// edges replicated. Rows are resampled first, then columns.
  func upsample(from source: VideoFrame, lumaWidth: Int, lumaHeight: Int, horizontal: Bool, vertical: Bool) {
    for p in 0..<3 {
      let src = source.plane(p), dst = plane(p)
      let sw = min(p == 0 ? lumaWidth : lumaWidth >> 1, src.width)
      let sh = min(p == 0 ? lumaHeight : lumaHeight >> 1, src.height)
      let dw = dst.width, dh = dst.height
      guard sw > 0, sh > 0 else { continue }
      // Horizontal pass into a temporary of sh rows by dw columns.
      let temp = UnsafeMutablePointer<UInt8>.allocate(capacity: dw * sh)
      defer { temp.deallocate() }
      DispatchQueue.concurrentPerform(iterations: sh) { y in
        let s = src.row(y), d = temp + y * dw
        if horizontal {
          for x in 0..<dw {
            let i = min(x >> 1, sw - 1)
            let j = x & 1 == 0 ? max(i - 1, 0) : min(i + 1, sw - 1)
            d[x] = UInt8(truncatingIfNeeded: (3 * Int(s[i]) + Int(s[j]) + 2) >> 2)
          }
        } else {
          for x in 0..<dw { d[x] = s[min(x, sw - 1)] }
        }
      }
      DispatchQueue.concurrentPerform(iterations: dh) { y in
        let d = dst.row(y)
        if vertical {
          let i = min(y >> 1, sh - 1)
          let j = y & 1 == 0 ? max(i - 1, 0) : min(i + 1, sh - 1)
          let a = temp + i * dw, b = temp + j * dw
          for x in 0..<dw { d[x] = UInt8(truncatingIfNeeded: (3 * Int(a[x]) + Int(b[x]) + 2) >> 2) }
        } else {
          memcpy(d, temp + min(y, sh - 1) * dw, dw)
        }
      }
    }
  }
}

/// Recycles frames of one size.
final class VideoFramePool {
  private var free: [VideoFrame] = []
  private(set) var width = 0
  private(set) var height = 0

  func frame(width: Int, height: Int) -> VideoFrame {
    if width != self.width || height != self.height {
      free.removeAll()
      self.width = width
      self.height = height
    }
    return free.popLast() ?? VideoFrame(width: width, height: height)
  }

  func recycle(_ frame: VideoFrame) {
    guard frame.width == width, frame.height == height, free.count < 8 else { return }
    free.append(frame)
  }

  func drain() { free.removeAll() }
}

/// Turns planar frames into 4:2:0 bi-planar (NV12, video range) CVPixelBuffers from a pool of
/// IOSurface-backed buffers, optionally remapping samples through lookup tables on the way.
final class VideoPixelBufferOutput {
  private var pool: CVPixelBufferPool?
  private var poolWidth = 0
  private var poolHeight = 0

  /// Colour matrix attached to every buffer (BT.601 below 720 lines unless the stream says).
  var matrix: CFString?

  /// A buffer showing the top-left [width]×[height] of [frame]. [lumaMap]/[chromaMap] are 256-entry
  /// tables applied to the samples (range expansion), or nil to copy as is.
  func pixelBuffer(_ frame: VideoFrame, width: Int, height: Int,
                   lumaMap: UnsafePointer<UInt8>? = nil,
                   chromaMap: UnsafePointer<UInt8>? = nil) -> CVPixelBuffer? {
    let w = min(width, frame.width) & ~1
    let h = min(height, frame.height) & ~1
    guard w > 0, h > 0, let pool = pool(width: w, height: h) else { return nil }
    var out: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
          let buffer = out else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let yDst = yBase.assumingMemoryBound(to: UInt8.self)
    let cDst = cBase.assumingMemoryBound(to: UInt8.self)
    let chromaRows = h >> 1
    let chunk = 32
    let jobs = (chromaRows + chunk - 1) / chunk
    DispatchQueue.concurrentPerform(iterations: jobs) { job in
      let r0 = job * chunk, r1 = min(chromaRows, r0 + chunk)
      for cy in r0..<r1 {
        for dy in 0..<2 {
          let y = cy * 2 + dy
          let src = frame.luma.row(y), dst = yDst + y * yStride
          if let map = lumaMap {
            for x in 0..<w { dst[x] = map[Int(src[x])] }
          } else {
            memcpy(dst, src, w)
          }
        }
        VideoPixelBufferOutput.interleave(frame.cb.row(cy), frame.cr.row(cy),
                                          into: cDst + cy * cStride, count: w >> 1, map: chromaMap)
      }
    }
    if let matrix { CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate) }
    return buffer
  }

  /// Writes Cb/Cr pairs; 16 samples per step through SIMD widening.
  @inline(__always)
  private static func interleave(_ u: UnsafePointer<UInt8>, _ v: UnsafePointer<UInt8>,
                                 into dst: UnsafeMutablePointer<UInt8>, count: Int,
                                 map: UnsafePointer<UInt8>?) {
    if let map {
      for i in 0..<count {
        dst[2 * i] = map[Int(u[i])]
        dst[2 * i + 1] = map[Int(v[i])]
      }
      return
    }
    var i = 0
    let out = UnsafeMutableRawPointer(dst)
    while i + 16 <= count {
      let a = UnsafeRawPointer(u + i).loadUnaligned(as: SIMD16<UInt8>.self)
      let b = UnsafeRawPointer(v + i).loadUnaligned(as: SIMD16<UInt8>.self)
      // Lane i holds Cb in its low byte and Cr in its high byte: little-endian memory order.
      let lo = SIMD8<UInt16>(truncatingIfNeeded: a.lowHalf) | SIMD8<UInt16>(truncatingIfNeeded: b.lowHalf) &<< 8
      let hi = SIMD8<UInt16>(truncatingIfNeeded: a.highHalf) | SIMD8<UInt16>(truncatingIfNeeded: b.highHalf) &<< 8
      out.storeBytes(of: lo, toByteOffset: 2 * i, as: SIMD8<UInt16>.self)
      out.storeBytes(of: hi, toByteOffset: 2 * i + 16, as: SIMD8<UInt16>.self)
      i += 16
    }
    while i < count {
      dst[2 * i] = u[i]
      dst[2 * i + 1] = v[i]
      i += 1
    }
  }

  private func pool(width: Int, height: Int) -> CVPixelBufferPool? {
    if let pool, width == poolWidth, height == poolHeight { return pool }
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferWidthKey: width,
      kCVPixelBufferHeightKey: height,
      kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    var created: CVPixelBufferPool?
    CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
                            attributes as CFDictionary, &created)
    pool = created
    poolWidth = width
    poolHeight = height
    if matrix == nil {
      matrix = height >= 720 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4
    }
    return created
  }

  func reset() { pool = nil }
}

/// Hands decoded pictures presentation times: the timestamps of the packets received so far,
/// smallest first. Works whether the container stamps packets with presentation or decode times,
/// as long as each packet makes at most one picture.
struct VideoTimestampQueue {
  private var pending: [Int64] = []
  /// The duration of one picture when the stream gives it.
  var frameDurationNs: Int64?

  mutating func push(_ ptsNs: Int64) {
    let at = pending.firstIndex(where: { $0 > ptsNs }) ?? pending.count
    pending.insert(ptsNs, at: at)
  }

  /// The smallest pending time; when none is left, the last one plus a frame.
  mutating func pop() -> Int64 {
    if !pending.isEmpty { last = pending.removeFirst(); return last }
    last += frameDurationNs ?? 40_000_000
    return last
  }

  private var last: Int64 = 0

  /// Forgets the time [ptsNs] of a packet that made no picture (one entry of it).
  mutating func drop(_ ptsNs: Int64) {
    if let i = pending.lastIndex(of: ptsNs) { pending.remove(at: i) }
  }

  mutating func removeAll() { pending.removeAll() }
}
