// AV1 in software for iPhones without hardware AV1 (before the A17 Pro): VideoLAN's dav1d, built
// by tool/build_dav1d_xcframework.sh (BSD-2-Clause, on the Licences screen). Devices with hardware
// AV1 never get here (NativeFormats.av1 takes the hardware path first).
//
// Pictures come out in presentation order; 8-bit ones fill an 8-bit pool buffer, 10- and 12-bit
// ones a 10-bit one (12-bit drops its two lowest bits), at the stream's own chroma resolution.

#if canImport(Dav1d)
import CoreVideo
import Dav1d
import Foundation

final class Dav1dVideoDecoder: NativeVideoDecoder {
  private(set) var width: Int
  private(set) var height: Int
  private var context: OpaquePointer?
  private let pool: NativePicturePool
  private let frameNs: Int64?

  init?(track: MediaTrack) {
    width = track.width
    height = track.height
    frameNs = track.defaultDurationNs
    pool = NativePicturePool(track: track, siting: .left)
    var settings = Dav1dSettings()
    dav1d_default_settings(&settings)
    // Frame threads for throughput, capped so a phone keeps cores for audio and the UI.
    settings.n_threads = Int32(min(ProcessInfo.processInfo.activeProcessorCount, 6))
    settings.max_frame_delay = 0 // automatic
    settings.apply_grain = 1
    guard dav1d_open(&context, &settings) == 0, context != nil else { return nil }
    // The av1C record's config OBUs (the sequence header) prime the decoder.
    if let config = track.codecPrivate, config.count > 4 {
      _ = feed(config.subdata(in: 4..<config.count), ptsNs: 0)
    }
  }

  deinit { dav1d_close(&context) }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    feed(packet, ptsNs: ptsNs)
  }

  func flush() -> [NativePicture] {
    var out: [NativePicture] = []
    while let picture = nextPicture() { out.append(picture) }
    return out
  }

  func reset() { if let context { dav1d_flush(context) } }

  // MARK: Private

  private func feed(_ packet: Data, ptsNs: Int64) -> [NativePicture] {
    guard let context, !packet.isEmpty else { return [] }
    var data = Dav1dData()
    guard let buffer = dav1d_data_create(&data, packet.count) else { return [] }
    packet.copyBytes(to: buffer, count: packet.count)
    data.m.timestamp = ptsNs
    var out: [NativePicture] = []
    while data.sz > 0 {
      let sent = dav1d_send_data(context, &data)
      if sent != 0 && sent != -EAGAIN {
        dav1d_data_unref(&data)
        break
      }
      // EAGAIN: output is waiting; drain it, then send the rest.
      while let picture = nextPicture() { out.append(picture) }
      if sent == 0 { break }
    }
    while let picture = nextPicture() { out.append(picture) }
    return out
  }

  private func nextPicture() -> NativePicture? {
    guard let context else { return nil }
    var picture = Dav1dPicture()
    guard dav1d_get_picture(context, &picture) == 0 else { return nil }
    defer { dav1d_picture_unref(&picture) }
    width = Int(picture.p.w)
    height = Int(picture.p.h)
    guard let pixels = write(picture) else { return nil }
    return NativePicture(pixels: pixels, ptsNs: picture.m.timestamp, durationNs: frameNs)
  }

  private func write(_ picture: Dav1dPicture) -> CVPixelBuffer? {
    let w = Int(picture.p.w), h = Int(picture.p.h)
    let (sx, sy): (Int, Int)
    switch picture.p.layout {
    case DAV1D_PIXEL_LAYOUT_I444: (sx, sy) = (0, 0)
    case DAV1D_PIXEL_LAYOUT_I422: (sx, sy) = (1, 0)
    default: (sx, sy) = (1, 1)
    }
    guard let y = picture.data.0 else { return nil }
    let yStride = Int(picture.stride.0), cStride = Int(picture.stride.1)
    if picture.p.layout == DAV1D_PIXEL_LAYOUT_I400 {
      return monochrome(y, stride: yStride, width: w, height: h, highBit: picture.p.bpc > 8, bpc: Int(picture.p.bpc))
    }
    guard let u = picture.data.1, let v = picture.data.2 else { return nil }
    if picture.p.bpc == 8 {
      let p = NativePlanarPicture<UInt8>(
        y: NativePlane(base: UnsafePointer(y.assumingMemoryBound(to: UInt8.self)), stride: yStride),
        cb: NativePlane(base: UnsafePointer(u.assumingMemoryBound(to: UInt8.self)), stride: cStride),
        cr: NativePlane(base: UnsafePointer(v.assumingMemoryBound(to: UInt8.self)), stride: cStride),
        chromaShiftX: sx, chromaShiftY: sy)
      return pool.write(p, width: w, height: h)
    }
    // 10 / 12-bit: 16-bit samples (strides in bytes); 12-bit is reduced to the pool's 10 bits.
    let shift = Int(picture.p.bpc) - 10
    if shift > 0 {
      // 12-bit: shifted copies at 10 bits.
      func reduced(_ raw: UnsafeMutableRawPointer, _ stride: Int, rows: Int, cols: Int) -> [UInt16] {
        var copy = [UInt16](repeating: 0, count: rows * cols)
        for r in 0..<rows {
          let row = (raw + r * stride).assumingMemoryBound(to: UInt16.self)
          for c in 0..<cols { copy[r * cols + c] = row[c] >> UInt16(shift) }
        }
        return copy
      }
      let cw = (w + sx) >> sx, ch = (h + sy) >> sy
      let yy = reduced(y, yStride, rows: h, cols: w), uu = reduced(u, cStride, rows: ch, cols: cw)
      let vv = reduced(v, cStride, rows: ch, cols: cw)
      return yy.withUnsafeBufferPointer { yb in
        uu.withUnsafeBufferPointer { ub in
          vv.withUnsafeBufferPointer { vb in
            pool.write(NativePlanarPicture<UInt16>(
              y: NativePlane(base: yb.baseAddress!, stride: w), cb: NativePlane(base: ub.baseAddress!, stride: cw),
              cr: NativePlane(base: vb.baseAddress!, stride: cw), chromaShiftX: sx, chromaShiftY: sy), width: w, height: h)
          }
        }
      }
    }
    let p = NativePlanarPicture<UInt16>(
      y: NativePlane(base: UnsafePointer(y.assumingMemoryBound(to: UInt16.self)), stride: yStride / 2),
      cb: NativePlane(base: UnsafePointer(u.assumingMemoryBound(to: UInt16.self)), stride: cStride / 2),
      cr: NativePlane(base: UnsafePointer(v.assumingMemoryBound(to: UInt16.self)), stride: cStride / 2),
      chromaShiftX: sx, chromaShiftY: sy)
    return pool.write(p, width: w, height: h)
  }

  /// Monochrome (4:0:0): neutral chroma under the luma.
  private func monochrome(_ y: UnsafeMutableRawPointer, stride: Int, width w: Int, height h: Int, highBit: Bool,
                          bpc: Int) -> CVPixelBuffer? {
    let cw = (w + 1) >> 1, ch = (h + 1) >> 1
    if !highBit {
      let grey = [UInt8](repeating: 128, count: cw * ch)
      return grey.withUnsafeBufferPointer { g in
        pool.write(NativePlanarPicture<UInt8>(
          y: NativePlane(base: UnsafePointer(y.assumingMemoryBound(to: UInt8.self)), stride: stride),
          cb: NativePlane(base: g.baseAddress!, stride: cw), cr: NativePlane(base: g.baseAddress!, stride: cw),
          chromaShiftX: 1, chromaShiftY: 1), width: w, height: h)
      }
    }
    let shift = UInt16(max(bpc - 10, 0))
    var luma = [UInt16](repeating: 0, count: w * h)
    for r in 0..<h {
      let row = (y + r * stride).assumingMemoryBound(to: UInt16.self)
      for c in 0..<w { luma[r * w + c] = row[c] >> shift }
    }
    let grey = [UInt16](repeating: 512, count: cw * ch)
    return luma.withUnsafeBufferPointer { l in
      grey.withUnsafeBufferPointer { g in
        pool.write(NativePlanarPicture<UInt16>(
          y: NativePlane(base: l.baseAddress!, stride: w), cb: NativePlane(base: g.baseAddress!, stride: cw),
          cr: NativePlane(base: g.baseAddress!, stride: cw), chromaShiftX: 1, chromaShiftY: 1), width: w, height: h)
      }
    }
  }
}
#endif
