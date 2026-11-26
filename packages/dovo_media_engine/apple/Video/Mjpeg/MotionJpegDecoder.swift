// OWNER: NAT-08
//
// Motion JPEG (`V_MJPEG`; AVI and MOV `MJPG` / `jpeg` / `AVRn` style tracks) for the software video
// path (docs/v1.2/player/NATIVE_ENGINE.md, step 5). Every frame is a baseline JPEG (ITU-T T.81)
// that Apple's JPEG decoder turns into a 4:2:0 bi-planar picture:
//
// - VideoToolbox's JPEG session (the hardware JPEG decoder where the chip has one), else ImageIO
//   with an Accelerate conversion to 4:2:0.
// - Capture-card frames often leave out their Huffman tables (the stream relies on T.81 Annex K's
//   example tables): a frame with no DHT segment gets those tables inserted before its scan.
// - Interlaced frames store two field pictures in one packet: both are decoded and woven, the first
//   one into the top or bottom lines by the field order.

import Accelerate
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

final class MotionJpegDecoder: NativeVideoDecoder {
  private(set) var width: Int
  private(set) var height: Int
  private let durationNs: Int64?
  /// Interlaced packets carry the bottom field first.
  private let firstFieldBottom: Bool
  /// The picture height when the coded picture is taller (Avid).
  private let cropHeight: Int?
  private var session: VtPictureDecoder?
  private var sessionSize = (0, 0)
  private var pool: BiPlanarPicturePool?

  init(track: MediaTrack) {
    width = track.width
    height = track.height
    durationNs = track.defaultDurationNs
    // Field order: the container's when it gives one; AVI "MJPG" capture files that don't are
    // bottom field first (the capture cards' convention, which the reference decoder follows).
    firstFieldBottom = track.fieldOrder == 6 || track.fieldOrder == 9
      || (track.fieldOrder == 2 && track.fourCC == "MJPG")
    // Avid's codec codes extra lines above the picture: the container's height is the picture.
    cropHeight = ["AVRN", "AVDJ"].contains(track.fourCC ?? "") && track.height > 0 ? track.height : nil
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    let images = Self.split(packet)
    guard let first = images.first else { return [] }
    if images.count >= 2, let first = picture(images[0], ptsNs), let second = picture(images[1], ptsNs),
       let woven = firstFieldBottom ? weave(second, first) : weave(first, second) {
      return [NativePicture(pixels: woven, ptsNs: ptsNs, durationNs: durationNs)]
    }
    guard var pixels = picture(first, ptsNs) else { return [] }
    if let crop = cropHeight, crop < CVPixelBufferGetHeight(pixels), let cut = cropped(pixels, height: crop) {
      pixels = cut
    }
    width = CVPixelBufferGetWidth(pixels)
    height = CVPixelBufferGetHeight(pixels)
    return [NativePicture(pixels: pixels, ptsNs: ptsNs, durationNs: durationNs)]
  }

  /// The bottom [h] lines of [source] in a buffer of that height (Avid pictures carry their extra
  /// lines at the top).
  private func cropped(_ source: CVPixelBuffer, height h: Int) -> CVPixelBuffer? {
    let w = CVPixelBufferGetWidth(source)
    if pool?.width != w || pool?.height != h { pool = BiPlanarPicturePool(width: w, height: h) }
    guard let out = pool?.make() else { return nil }
    CVPixelBufferLockBaseAddress(out, [])
    CVPixelBufferLockBaseAddress(source, .readOnly)
    defer {
      CVPixelBufferUnlockBaseAddress(out, [])
      CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }
    for plane in 0..<2 {
      guard let dst = CVPixelBufferGetBaseAddressOfPlane(out, plane),
            let src = CVPixelBufferGetBaseAddressOfPlane(source, plane) else { return nil }
      let dstStride = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
      let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
      let bytes = min(srcStride, dstStride)
      let skip = CVPixelBufferGetHeightOfPlane(source, plane) - CVPixelBufferGetHeightOfPlane(out, plane)
      for row in 0..<CVPixelBufferGetHeightOfPlane(out, plane) {
        (dst + row * dstStride).copyMemory(from: src + (row + skip) * srcStride, byteCount: bytes)
      }
    }
    return out
  }

  func flush() -> [NativePicture] { [] }

  func reset() {}

  // MARK: - Frames

  /// The JPEG images of a packet (SOI … EOI each).
  static func split(_ data: Data) -> [Data] {
    let b = [UInt8](data)
    var out: [Data] = []
    var i = 0
    while let soi = find(b, from: i, [0xFF, 0xD8]) {
      var end = b.count
      // Walk the segments to the scan, then look for EOI after it.
      var at = soi + 2
      while at + 4 <= b.count, b[at] == 0xFF {
        let marker = b[at + 1]
        if marker == 0xFF { at += 1; continue }
        let length = Int(b[at + 2]) << 8 | Int(b[at + 3])
        at += 2 + length
        if marker == 0xDA { break }
      }
      if let eoi = find(b, from: min(at, b.count), [0xFF, 0xD9]) { end = eoi + 2 }
      out.append(Data(b[soi..<end]))
      i = end
      if out.count == 2 { break }
    }
    return out
  }

  private static func find(_ b: [UInt8], from: Int, _ pattern: [UInt8]) -> Int? {
    var i = from
    while i + 1 < b.count {
      if b[i] == pattern[0], b[i + 1] == pattern[1] { return i }
      i += 1
    }
    return nil
  }

  /// Whether a field pair's first picture is the bottom field: the AVI1 APP0 segment of capture
  /// cards gives the field polarity (1: the first field holds the odd, lower lines).
  static func firstFieldIsBottom(_ jpeg: [UInt8]) -> Bool {
    var at = 2
    while at + 9 <= jpeg.count, jpeg[at] == 0xFF {
      let marker = jpeg[at + 1]
      let length = Int(jpeg[at + 2]) << 8 | Int(jpeg[at + 3])
      if marker == 0xE0, length >= 7, jpeg[at + 4] == 0x41, jpeg[at + 5] == 0x56, jpeg[at + 6] == 0x49,
         jpeg[at + 7] == 0x31 {
        return jpeg[at + 8] == 1
      }
      if marker == 0xDA { break }
      at += 2 + length
    }
    return false
  }

  /// The frame size from its SOF segment.
  static func size(_ jpeg: [UInt8]) -> (Int, Int)? {
    var at = 2
    while at + 9 <= jpeg.count, jpeg[at] == 0xFF {
      let marker = jpeg[at + 1]
      let length = Int(jpeg[at + 2]) << 8 | Int(jpeg[at + 3])
      if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC {
        return (Int(jpeg[at + 7]) << 8 | Int(jpeg[at + 8]), Int(jpeg[at + 5]) << 8 | Int(jpeg[at + 6]))
      }
      if marker == 0xDA { break }
      at += 2 + length
    }
    return nil
  }

  /// [jpeg] with the Annex K Huffman tables inserted before its scan when it carries none.
  static func withHuffmanTables(_ jpeg: [UInt8]) -> [UInt8] {
    var at = 2
    while at + 4 <= jpeg.count, jpeg[at] == 0xFF {
      let marker = jpeg[at + 1]
      if marker == 0xC4 { return jpeg }
      if marker == 0xDA {
        return Array(jpeg[0..<at]) + annexKSegment + Array(jpeg[at...])
      }
      at += 2 + (Int(jpeg[at + 2]) << 8 | Int(jpeg[at + 3]))
    }
    return jpeg
  }

  private func picture(_ jpegData: Data, _ ptsNs: Int64) -> CVPixelBuffer? {
    let jpeg = Self.withHuffmanTables([UInt8](jpegData))
    // Beyond 64 megapixels a frame size is damage: decoding it would take gigabytes.
    guard let (w, h) = Self.size(jpeg), w > 0, h > 0, w * h <= 8192 * 8192 else { return nil }
    let data = Data(jpeg)
    if session == nil || sessionSize != (w, h) {
      sessionSize = (w, h)
      session = VtPictureDecoder.format(kCMVideoCodecType_JPEG, width: w, height: h).flatMap { VtPictureDecoder(format: $0) }
    }
    if let session, let pixels = session.decode(data, ptsNs: ptsNs) { return pixels }
    return imageIOPicture(data, width: w, height: h)
  }

  /// ImageIO's decode, converted to 4:2:0 with Accelerate (BT.601 video range).
  private func imageIOPicture(_ data: Data, width w: Int, height h: Int) -> CVPixelBuffer? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    if pool?.width != w || pool?.height != h { pool = BiPlanarPicturePool(width: w, height: h) }
    guard let out = pool?.make() else { return nil }
    var argb = [UInt8](repeating: 0, count: w * h * 4)
    let drawn: Bool = argb.withUnsafeMutableBytes { raw in
      guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }
    var info = vImage_ARGBToYpCbCr()
    var pixelRange = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240,
                                             YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
    guard vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_601_4, &pixelRange, &info,
                                                         kvImageARGB8888, kvImage420Yp8_CbCr8, vImage_Flags(kvImageNoFlags))
      == kvImageNoError else { return nil }
    CVPixelBufferLockBaseAddress(out, [])
    defer { CVPixelBufferUnlockBaseAddress(out, []) }
    let status: vImage_Error = argb.withUnsafeMutableBytes { raw in
      var src = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
      var yp = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(out, 0), height: vImagePixelCount(h),
                             width: vImagePixelCount(w), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(out, 0))
      var cbcr = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(out, 1), height: vImagePixelCount((h + 1) / 2),
                               width: vImagePixelCount((w + 1) / 2), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(out, 1))
      return vImageConvert_ARGB8888To420Yp8_CbCr8(&src, &yp, &cbcr, &info, nil, vImage_Flags(kvImageNoFlags))
    }
    return status == kvImageNoError ? out : nil
  }

  /// Two field pictures interleaved line by line into one frame.
  private func weave(_ top: CVPixelBuffer, _ bottom: CVPixelBuffer) -> CVPixelBuffer? {
    let w = CVPixelBufferGetWidth(top), fh = CVPixelBufferGetHeight(top)
    guard CVPixelBufferGetWidth(bottom) == w, CVPixelBufferGetHeight(bottom) == fh else { return nil }
    let h = fh * 2
    if pool?.width != w || pool?.height != h { pool = BiPlanarPicturePool(width: w, height: h) }
    guard let out = pool?.make() else { return nil }
    width = w
    height = h
    CVPixelBufferLockBaseAddress(out, [])
    CVPixelBufferLockBaseAddress(top, .readOnly)
    CVPixelBufferLockBaseAddress(bottom, .readOnly)
    defer {
      CVPixelBufferUnlockBaseAddress(out, [])
      CVPixelBufferUnlockBaseAddress(top, .readOnly)
      CVPixelBufferUnlockBaseAddress(bottom, .readOnly)
    }
    for plane in 0..<2 {
      guard let dst = CVPixelBufferGetBaseAddressOfPlane(out, plane) else { return nil }
      let dstStride = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
      let rows = CVPixelBufferGetHeightOfPlane(top, plane)
      let bytes = min(CVPixelBufferGetBytesPerRowOfPlane(top, plane), dstStride)
      for (field, buffer) in [top, bottom].enumerated() {
        guard let src = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for row in 0..<rows where row * 2 + field < CVPixelBufferGetHeightOfPlane(out, plane) {
          (dst + (row * 2 + field) * dstStride).copyMemory(from: src + row * srcStride, byteCount: bytes)
        }
      }
    }
    return out
  }

  // MARK: - T.81 Annex K tables

  /// One DHT segment with the four example tables (luminance and chrominance, DC and AC).
  static let annexKSegment: [UInt8] = {
    let tables: [(UInt8, [UInt8], [UInt8])] = [
      (0x00, [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], Array(0...11)),
      (0x01, [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0], Array(0...11)),
      (0x10, [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D], acLuminance),
      (0x11, [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77], acChrominance),
    ]
    var body: [UInt8] = []
    for (id, counts, values) in tables { body += [id] + counts + values }
    let length = body.count + 2
    return [0xFF, 0xC4, UInt8(length >> 8), UInt8(length & 0xFF)] + body
  }()

  /// Annex K Table K.5 values: the first ones in the table's order, then every remaining
  /// run/size pair in order.
  private static let acLuminance: [UInt8] = annexKValues([
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71, 0x14,
    0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0, 0x24, 0x33, 0x62, 0x72, 0x82, 0x09,
    0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A,
  ])

  /// Annex K Table K.6 values, the same way.
  private static let acChrominance: [UInt8] = annexKValues([
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71, 0x13, 0x22, 0x32,
    0x81, 0x08, 0x14, 0x42, 0x91, 0xA1, 0xB1, 0xC1, 0x09, 0x23, 0x33, 0x52, 0xF0, 0x15, 0x62, 0x72, 0xD1, 0x0A, 0x16,
    0x24, 0x34, 0xE1, 0x25, 0xF1, 0x17, 0x18, 0x19, 0x1A, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x35, 0x36, 0x37, 0x38, 0x39,
    0x3A,
  ])

  /// [head] followed by every AC symbol (EOB, ZRL and run/size 1…10 for runs 0…15) not in it, in
  /// increasing order: the order both tables list their long codes in.
  private static func annexKValues(_ head: [UInt8]) -> [UInt8] {
    var all: [UInt8] = [0x00, 0xF0]
    for run in 0..<16 { for size in 1...10 { all.append(UInt8(run << 4 | size)) } }
    let seen = Set(head)
    return head + all.filter { !seen.contains($0) }.sorted()
  }
}
