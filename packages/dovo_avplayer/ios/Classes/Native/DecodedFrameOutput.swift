// OWNER: NAT-09
//
// Shows `DecodedFrame`s (DecodedFrame.swift): the conversion to the display layer's buffers and the
// `NativeVideoDecoder` adapter the player and the AirPlay packager use.

import CoreVideo
import Foundation

// MARK: - Display conversion

extension DecodedFrame {
  /// The picture as the display layer takes it, from [pool].
  func pixelBuffer(_ pool: NativePicturePool) -> CVPixelBuffer? {
    guard width > 0, height > 0 else { return nil }
    switch layout {
    case .yuv(let sx, let sy):
      return yuvBuffer(pool, sx: sx, sy: sy)
    case .gray:
      return yuvBuffer(pool, sx: 1, sy: 1)
    case .gbr, .argb, .rgb15:
      return bgraBuffer(pool)
    }
  }

  /// Y'CbCr at 4:2:0, 4:2:2 or 4:4:4: 4:1:1 and 4:1:0 chroma is repeated up to 4:2:2 / 4:2:0,
  /// deeper samples go out as 10-bit, gray gets neutral chroma.
  private func yuvBuffer(_ pool: NativePicturePool, sx: Int, sy: Int) -> CVPixelBuffer? {
    let gray = layout == .gray
    let outX = min(sx, 1), outY = min(sy, 1)
    let cw = (width + outX) >> outX, ch = (height + outY) >> outY
    // Chroma planes at the output resolution (shared with the source when nothing changes).
    func chroma<T: FixedWidthInteger>(_ plane: [T]?, neutral: T) -> [T] {
      guard let plane, !gray else { return [T](repeating: neutral, count: cw * ch) }
      if sx == outX, sy == outY { return plane }
      let srcW = planeWidth(1), srcH = planeHeight(1)
      var out = [T](repeating: neutral, count: cw * ch)
      for y in 0..<ch {
        let sy2 = min(y >> (sy - outY), srcH - 1)
        for x in 0..<cw { out[y * cw + x] = plane[sy2 * srcW + min(x >> (sx - outX), srcW - 1)] }
      }
      return out
    }
    if depth == 8 {
      let y = planes8[0]
      let cb = chroma(gray ? nil : planes8[1], neutral: 128), cr = chroma(gray ? nil : planes8[2], neutral: 128)
      return y.withUnsafeBufferPointer { yp in
        cb.withUnsafeBufferPointer { bp in
          cr.withUnsafeBufferPointer { rp in
            pool.write(NativePlanarPicture(y: NativePlane(base: yp.baseAddress!, stride: width),
                                           cb: NativePlane(base: bp.baseAddress!, stride: cw),
                                           cr: NativePlane(base: rp.baseAddress!, stride: cw),
                                           chromaShiftX: outX, chromaShiftY: outY), width: width, height: height)
          }
        }
      }
    }
    // Deeper samples: to 10 bits.
    let shift = depth - 10
    func ten(_ p: [UInt16]) -> [UInt16] {
      if shift == 0 { return p }
      return shift > 0 ? p.map { $0 >> UInt16(shift) } : p.map { $0 << UInt16(-shift) }
    }
    let y = ten(planes16[0])
    let neutral = UInt16(512)
    let cb = chroma(gray ? nil : ten(planes16[1]), neutral: neutral), cr = chroma(gray ? nil : ten(planes16[2]), neutral: neutral)
    return y.withUnsafeBufferPointer { yp in
      cb.withUnsafeBufferPointer { bp in
        cr.withUnsafeBufferPointer { rp in
          pool.write(NativePlanarPicture(y: NativePlane(base: yp.baseAddress!, stride: width),
                                         cb: NativePlane(base: bp.baseAddress!, stride: cw),
                                         cr: NativePlane(base: rp.baseAddress!, stride: cw),
                                         chromaShiftX: outX, chromaShiftY: outY), width: width, height: height)
        }
      }
    }
  }

  /// RGB sources as 32-bit BGRA (opaque unless the source has alpha).
  private func bgraBuffer(_ pool: NativePicturePool) -> CVPixelBuffer? {
    guard let buffer = pool.make(width: width, height: height, format: kCVPixelFormatType_32BGRA) else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
    let out = base.assumingMemoryBound(to: UInt32.self)
    switch layout {
    case .argb:
      let opaque: UInt32 = hasAlpha ? 0 : 0xFF00_0000
      packed.withUnsafeBufferPointer { src in
        for y in 0..<height {
          let row = out + y * stride, s = src.baseAddress! + y * width
          // 0xAARRGGBB words are B, G, R, A bytes in little-endian memory: BGRA as is.
          for x in 0..<width { row[x] = s[x] | opaque }
        }
      }
    case .rgb15:
      planes16[0].withUnsafeBufferPointer { src in
        for y in 0..<height {
          let row = out + y * stride, s = src.baseAddress! + y * width
          for x in 0..<width {
            let v = UInt32(s[x])
            let r = v >> 10 & 31, g = v >> 5 & 31, b = v & 31
            row[x] = 0xFF00_0000 | (r << 3 | r >> 2) << 16 | (g << 3 | g >> 2) << 8 | (b << 3 | b >> 2)
          }
        }
      }
    default:
      let down = depth - 8
      for y in 0..<height {
        let row = out + y * stride
        for x in 0..<width {
          let i = y * width + x
          func sample(_ p: Int) -> UInt32 {
            depth == 8 ? UInt32(planes8[p][i]) : UInt32(min(255, Int(planes16[p][i]) >> down))
          }
          let a = hasAlpha ? sample(3) : 255
          row[x] = a << 24 | sample(2) << 16 | sample(0) << 8 | sample(1)
        }
      }
    }
    return buffer
  }
}

/// A `NativeVideoDecoder` over a `FrameCodec`: frames become pool buffers.
final class FrameCodecDecoder: NativeVideoDecoder {
  let codec: FrameCodec
  private(set) var width: Int
  private(set) var height: Int
  private let pool: NativePicturePool
  private let durationNs: Int64?

  init(_ codec: FrameCodec, track: MediaTrack) {
    self.codec = codec
    width = track.width
    height = track.height
    pool = NativePicturePool(track: track)
    durationNs = track.defaultDurationNs
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    pictures(codec.decodeFrames(packet, ptsNs: ptsNs, keyframe: keyframe))
  }

  func flush() -> [NativePicture] { pictures(codec.flushFrames()) }

  func reset() { codec.resetCodec() }

  private func pictures(_ frames: [(DecodedFrame, Int64)]) -> [NativePicture] {
    frames.compactMap { frame, pts in
      if let aspect = frame.pixelAspect { pool.setStreamAspect(h: aspect.0, v: aspect.1) }
      guard let pixels = frame.pixelBuffer(pool) else { return nil }
      width = frame.width
      height = frame.height
      return NativePicture(pixels: pixels, ptsNs: pts, durationNs: durationNs, fieldOrder: frame.fieldOrder)
    }
  }
}

extension ClassicVideoCodecs {
  /// The software decoder of [track] (nil when none of these formats).
  static func make(_ track: MediaTrack) -> NativeVideoDecoder? {
    guard let config = config(track), let codec = factory(config.codec)?(config) else { return nil }
    var t = track
    if t.width == 0 { t.width = config.width }
    if t.height == 0 { t.height = config.height }
    return FrameCodecDecoder(codec, track: t)
  }
}
