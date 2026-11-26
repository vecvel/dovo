// OWNER: NAT-03
//
// Dovo's own PGS (Blu-ray picture subtitles, `S_HDMV/PGS`) decoder (docs/v1.2/player/NATIVE_ENGINE.md,
// step 2). Each Matroska block is one display set: presentation composition (PCS), window (WDS),
// palette (PDS) and object (ODS, run-length coded, split over segments) segments, ended by END.
// A display set becomes the pictures it shows, placed on the subtitle's own canvas (its video size);
// a set that shows no object clears the screen.

import CoreGraphics
import Foundation

/// One subtitle picture on the PGS canvas.
struct PgsPicture {
  let image: CGImage
  let frame: CGRect
}

/// A decoded display set.
struct PgsDisplaySet {
  let canvas: CGSize
  let pictures: [PgsPicture]
  /// How long it may stay at most (DVB page time-out); nil: until the next set.
  var timeoutNs: Int64? = nil

  /// The set scaled from its canvas onto a picture of [size] pixels (premultiplied RGBA, sRGB):
  /// what the phone draws above the video and what an AirPlay cast burns into it.
  func render(size: CGSize) -> CGImage? {
    guard size.width >= 1, size.height >= 1, canvas.width > 0, canvas.height > 0,
          let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let sx = size.width / canvas.width, sy = size.height / canvas.height
    ctx.interpolationQuality = .high
    for p in pictures {
      // CGContext is bottom-up; PGS is top-down.
      let r = CGRect(x: p.frame.minX * sx, y: size.height - p.frame.maxY * sy, width: p.frame.width * sx,
                     height: p.frame.height * sy)
      ctx.draw(p.image, in: r)
    }
    return ctx.makeImage()
  }
}

final class NativePgsDecoder {
  private struct Composition {
    var object: UInt16
    var x: Int
    var y: Int
    var crop: CGRect?
  }

  private struct Object {
    var width = 0
    var height = 0
    var rle = Data()
  }

  private var canvas = CGSize(width: 1920, height: 1080)
  private var palettes: [UInt8: [UInt32]] = [:]
  private var objects: [UInt16: Object] = [:]
  private var compositions: [Composition] = []
  private var paletteId: UInt8 = 0

  /// The display set in one block, or nil when it carried no END segment.
  func decode(_ data: Data) -> PgsDisplaySet? {
    let b = [UInt8](data)
    var i = 0
    var result: PgsDisplaySet?
    while i + 3 <= b.count {
      let type = b[i]
      let size = Int(b[i + 1]) << 8 | Int(b[i + 2])
      let start = i + 3
      let end = min(start + size, b.count)
      let seg = Array(b[start..<end])
      switch type {
      case 0x16: presentation(seg)
      case 0x14: palette(seg)
      case 0x15: object(seg)
      case 0x80: result = compose()
      default: break
      }
      i = end
    }
    return result
  }

  private func u16(_ s: [UInt8], _ i: Int) -> Int { i + 1 < s.count ? Int(s[i]) << 8 | Int(s[i + 1]) : 0 }

  private func presentation(_ s: [UInt8]) {
    guard s.count >= 11 else { return }
    let w = u16(s, 0), h = u16(s, 2)
    if w > 0, h > 0 { canvas = CGSize(width: w, height: h) }
    let state = s[7]
    if state & 0xC0 != 0 { objects.removeAll() } // epoch start / acquisition point: fresh objects
    paletteId = s[9]
    compositions.removeAll()
    var i = 11
    for _ in 0..<Int(s[10]) {
      guard i + 8 <= s.count else { break }
      let cropped = s[i + 3] & 0x80 != 0
      var c = Composition(object: UInt16(u16(s, i)), x: u16(s, i + 4), y: u16(s, i + 6), crop: nil)
      i += 8
      if cropped, i + 8 <= s.count {
        c.crop = CGRect(x: u16(s, i), y: u16(s, i + 2), width: u16(s, i + 4), height: u16(s, i + 6))
        i += 8
      }
      compositions.append(c)
    }
  }

  private func palette(_ s: [UInt8]) {
    guard s.count >= 2 else { return }
    var entries = palettes[s[0]] ?? [UInt32](repeating: 0, count: 256)
    var i = 2
    while i + 5 <= s.count {
      entries[Int(s[i])] = Self.rgba(y: s[i + 1], cr: s[i + 2], cb: s[i + 3], a: s[i + 4])
      i += 5
    }
    palettes[s[0]] = entries
  }

  private func object(_ s: [UInt8]) {
    guard s.count >= 4 else { return }
    let id = UInt16(u16(s, 0))
    let sequence = s[3]
    if sequence & 0x80 != 0 {
      // First fragment: data length (3 bytes, includes width and height), width, height, data.
      guard s.count >= 11 else { return }
      var o = Object()
      o.width = u16(s, 7)
      o.height = u16(s, 9)
      o.rle = Data(s[11...])
      objects[id] = o
    } else if var o = objects[id] {
      o.rle.append(contentsOf: s[4...])
      objects[id] = o
    }
  }

  private func compose() -> PgsDisplaySet {
    guard let palette = palettes[paletteId] else { return PgsDisplaySet(canvas: canvas, pictures: []) }
    var pictures: [PgsPicture] = []
    for c in compositions {
      guard let o = objects[c.object], o.width > 0, o.height > 0, let image = Self.image(o, palette: palette) else { continue }
      var frame = CGRect(x: c.x, y: c.y, width: o.width, height: o.height)
      var shown = image
      if let crop = c.crop, let cropped = image.cropping(to: crop) {
        shown = cropped
        frame.size = crop.size
      }
      pictures.append(PgsPicture(image: shown, frame: frame))
    }
    return PgsDisplaySet(canvas: canvas, pictures: pictures)
  }

  /// BT.709 limited-range YCbCr with alpha as premultiplied RGBA (memory order R, G, B, A).
  private static func rgba(y: UInt8, cr: UInt8, cb: UInt8, a: UInt8) -> UInt32 {
    let yy = 1.164 * (Double(y) - 16)
    let r = yy + 1.793 * (Double(cr) - 128)
    let g = yy - 0.213 * (Double(cb) - 128) - 0.533 * (Double(cr) - 128)
    let bl = yy + 2.112 * (Double(cb) - 128)
    let alpha = Double(a) / 255
    func c(_ v: Double) -> UInt32 { UInt32(max(0, min(255, v * alpha))) }
    return c(r) | c(g) << 8 | c(bl) << 16 | UInt32(a) << 24
  }

  /// The run-length coded bitmap of [o] through [palette].
  private static func image(_ o: Object, palette: [UInt32]) -> CGImage? {
    // Objects cover at most a UHD frame (3840 × 2160); larger sizes are damage, and would ask
    // for hundreds of megabytes.
    guard o.width > 0, o.height > 0, o.width <= 4096, o.height <= 4096, o.width * o.height <= 3840 * 2160 else { return nil }
    var pixels = [UInt32](repeating: 0, count: o.width * o.height)
    let rle = [UInt8](o.rle)
    var i = 0, x = 0, y = 0
    func put(_ color: UInt32, _ count: Int) {
      guard y < o.height else { return }
      let n = min(count, o.width - x)
      if n > 0 {
        let start = y * o.width + x
        for k in 0..<n { pixels[start + k] = color }
        x += n
      }
    }
    while i < rle.count, y < o.height {
      let b = rle[i]
      i += 1
      if b != 0 {
        put(palette[Int(b)], 1)
        continue
      }
      guard i < rle.count else { break }
      let flag = rle[i]
      i += 1
      if flag == 0 {
        x = 0
        y += 1
        continue
      }
      var count = Int(flag & 0x3F)
      if flag & 0x40 != 0, i < rle.count {
        count = count << 8 | Int(rle[i])
        i += 1
      }
      var color = palette[0]
      if flag & 0x80 != 0, i < rle.count {
        color = palette[Int(rle[i])]
        i += 1
      }
      put(color, count)
    }
    let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(width: o.width, height: o.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: o.width * 4,
                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}
