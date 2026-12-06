// OWNER: NAT-03
//
// Dovo's own DVB subtitle decoder (ETSI EN 300 743), for `S_DVBSUB` tracks of MPEG-TS (one PES per
// packet) and Matroska. A packet's segments update the decoder's page; each display set becomes the
// regions it shows as pictures on the display's canvas, the same shape PGS display sets take
// (PgsDisplaySet), with the page time-out as how long it may stay.
//
// - Segments: page composition (time-out, state, region placement), region composition (size,
//   depth, CLUT, background, object positions), CLUT definition (YCbCr + transparency, 2/4/8-bit
//   entries), object data (pixel-coded top and bottom fields), display definition (canvas size),
//   end of display set.
// - Pixel data: 2-, 4- and 8-bit run-length code strings with the 2→4, 2→8 and 4→8 map tables,
//   drawn straight into the regions that place the object.
// - A mode change or acquisition point starts a new epoch (everything is forgotten).

import CoreGraphics
import Foundation

final class NativeDvbSubtitleDecoder {
  private struct Region {
    var width = 0
    var height = 0
    /// Pixel depth in bits (2, 4 or 8).
    var depth = 4
    var clut = 0
    var background = 0
    var objects: [(id: Int, x: Int, y: Int)] = []
    var pixels: [UInt8] = []
    var version = -1
  }

  private var compositionPage: Int?
  private var ancillaryPage: Int?
  private var canvas = CGSize(width: 720, height: 576)
  private var timeoutNs: Int64 = 10_000_000_000
  private var placements: [(region: Int, x: Int, y: Int)] = []
  private var regions: [Int: Region] = [:]
  /// RGBA (premultiplied, memory order R G B A) palettes by CLUT id, 256 entries for each depth.
  private var cluts: [Int: [UInt32]] = [:]
  private var pageVersion = -1
  private var sawPage = false

  /// [codecPrivate]: Matroska's S_DVBSUB private data (composition page, ancillary page).
  init(codecPrivate: Data? = nil) {
    if let p = codecPrivate, p.count >= 4 {
      compositionPage = Int(p[p.startIndex]) << 8 | Int(p[p.startIndex + 1])
      ancillaryPage = Int(p[p.startIndex + 2]) << 8 | Int(p[p.startIndex + 3])
    }
  }

  /// The display set one packet completes, or nil when it carried no page.
  func decode(_ data: Data) -> PgsDisplaySet? {
    let b = [UInt8](data)
    var i = 0
    // PES_data_field: data_identifier 0x20, subtitle_stream_id 0x00.
    if b.count >= 2, b[0] == 0x20, b[1] == 0x00 { i = 2 }
    sawPage = false
    var ended = false
    while i + 6 <= b.count, b[i] == 0x0F {
      let type = b[i + 1]
      let page = Int(b[i + 2]) << 8 | Int(b[i + 3])
      let length = Int(b[i + 4]) << 8 | Int(b[i + 5])
      let start = i + 6, end = min(start + length, b.count)
      i = start + length
      guard compositionPage == nil || page == compositionPage || page == ancillaryPage else { continue }
      let segment = b[start..<end]
      switch type {
      case 0x10: pageComposition(segment)
      case 0x11: regionComposition(segment)
      case 0x12: clutDefinition(segment)
      case 0x13: objectData(segment)
      case 0x14: displayDefinition(segment)
      case 0x80: ended = true
      default: break
      }
    }
    guard sawPage || ended else { return nil }
    return compose()
  }

  // MARK: - Segments

  private func pageComposition(_ s: ArraySlice<UInt8>) {
    let b = Array(s)
    guard b.count >= 2 else { return }
    let version = Int(b[1] >> 4)
    let state = Int(b[1] >> 2) & 3
    if state == 1 || state == 2 {
      // Acquisition point / mode change: a new epoch.
      regions.removeAll()
      cluts.removeAll()
    }
    sawPage = true
    guard version != pageVersion || state != 0 else { return }
    pageVersion = version
    timeoutNs = Int64(max(Int(b[0]), 1)) * 1_000_000_000
    placements.removeAll()
    var i = 2
    while i + 6 <= b.count {
      placements.append((Int(b[i]), Int(b[i + 2]) << 8 | Int(b[i + 3]), Int(b[i + 4]) << 8 | Int(b[i + 5])))
      i += 6
    }
  }

  private func regionComposition(_ s: ArraySlice<UInt8>) {
    let b = Array(s)
    guard b.count >= 10 else { return }
    let id = Int(b[0])
    let version = Int(b[1] >> 4)
    let fill = b[1] & 0x08 != 0
    let width = Int(b[2]) << 8 | Int(b[3]), height = Int(b[4]) << 8 | Int(b[5])
    let depthCode = Int(b[6] >> 2) & 7
    let depth = depthCode == 1 ? 2 : (depthCode == 3 ? 8 : 4)
    guard width > 0, height > 0, width <= 4096, height <= 4096 else { return }
    var r = regions[id] ?? Region()
    if r.width != width || r.height != height || r.depth != depth {
      r = Region(width: width, height: height, depth: depth)
      r.pixels = [UInt8](repeating: 0, count: width * height)
    }
    r.clut = Int(b[7])
    r.background = depth == 8 ? Int(b[8]) : (depth == 4 ? Int(b[9] >> 4) : Int(b[9] >> 2) & 3)
    if fill, version != r.version { r.pixels = [UInt8](repeating: UInt8(r.background), count: width * height) }
    r.version = version
    r.objects.removeAll()
    var i = 10
    while i + 6 <= b.count {
      let object = Int(b[i]) << 8 | Int(b[i + 1])
      let type = Int(b[i + 2] >> 6)
      let x = Int(b[i + 2] & 0x0F) << 8 | Int(b[i + 3])
      let y = Int(b[i + 4] & 0x0F) << 8 | Int(b[i + 5])
      r.objects.append((object, x, y))
      i += 6
      if type == 1 || type == 2 { i += 2 }
    }
    regions[id] = r
  }

  private func clutDefinition(_ s: ArraySlice<UInt8>) {
    let b = Array(s)
    guard b.count >= 2 else { return }
    let id = Int(b[0])
    var table = cluts[id] ?? Self.defaultClut
    var i = 2
    while i + 2 <= b.count {
      let entry = Int(b[i])
      let flags = b[i + 1]
      var y = 0, cr = 0, cb = 0, t = 0
      if flags & 1 != 0 {
        guard i + 6 <= b.count else { break }
        (y, cr, cb, t) = (Int(b[i + 2]), Int(b[i + 3]), Int(b[i + 4]), Int(b[i + 5]))
        i += 6
      } else {
        guard i + 4 <= b.count else { break }
        let v = Int(b[i + 2]) << 8 | Int(b[i + 3])
        y = (v >> 10) << 2
        cr = (v >> 6 & 0x0F) << 4
        cb = (v >> 2 & 0x0F) << 4
        t = (v & 3) << 6
        i += 4
      }
      let colour = Self.rgba(y: y, cr: cr, cb: cb, t: t)
      // Entries for each depth live in their own range: 2-bit at 0–3, 4-bit at 0–15, 8-bit all.
      if flags & 0x80 != 0, entry < 4 { table[Self.offset2 + entry] = colour }
      if flags & 0x40 != 0, entry < 16 { table[Self.offset4 + entry] = colour }
      if flags & 0x20 != 0 { table[Self.offset8 + entry] = colour }
    }
    cluts[id] = table
  }

  private func objectData(_ s: ArraySlice<UInt8>) {
    let b = Array(s)
    guard b.count >= 7 else { return }
    let id = Int(b[0]) << 8 | Int(b[1])
    let method = Int(b[2] >> 2) & 3
    guard method == 0 else { return } // character-coded objects carry no pixels
    let topLength = Int(b[3]) << 8 | Int(b[4]), bottomLength = Int(b[5]) << 8 | Int(b[6])
    guard 7 + topLength <= b.count else { return }
    let top = b[7..<(7 + topLength)]
    let bottom = bottomLength > 0 && 7 + topLength + bottomLength <= b.count
      ? b[(7 + topLength)..<(7 + topLength + bottomLength)] : top
    for (regionId, var region) in regions where region.objects.contains(where: { $0.id == id }) {
      for placed in region.objects where placed.id == id {
        draw(top, into: &region, x: placed.x, y: placed.y)
        draw(bottom, into: &region, x: placed.x, y: placed.y + 1)
      }
      regions[regionId] = region
    }
  }

  private func displayDefinition(_ s: ArraySlice<UInt8>) {
    let b = Array(s)
    guard b.count >= 5 else { return }
    let w = (Int(b[1]) << 8 | Int(b[2])) + 1, h = (Int(b[3]) << 8 | Int(b[4])) + 1
    if w > 1, h > 1 { canvas = CGSize(width: w, height: h) }
  }

  // MARK: - Pixel data

  /// One field's pixel-data sub-block, drawn into [region] from line [y] every other line.
  private func draw(_ data: ArraySlice<UInt8>, into region: inout Region, x x0: Int, y y0: Int) {
    var bits = DvbBits(Array(data))
    var x = x0, y = y0
    var map2to4: [UInt8] = [0x0, 0x7, 0x8, 0xF]
    var map2to8: [UInt8] = [0x00, 0x77, 0x88, 0xFF]
    var map4to8: [UInt8] = (0..<16).map { UInt8($0 * 0x11) }
    let width = region.width, height = region.height, depth = region.depth
    region.pixels.withUnsafeMutableBufferPointer { pixels in
      func put(_ code: Int, _ count: Int) {
        guard y < height, count > 0 else {
          x += count
          return
        }
        let start = max(x, 0), end = min(x + count, width)
        if start < end {
          let row = y * width
          for k in start..<end { pixels[row + k] = UInt8(truncatingIfNeeded: code) }
        }
        x += count
      }
      func code2(_ c: Int) -> Int { depth == 8 ? Int(map2to8[c]) : (depth == 4 ? Int(map2to4[c]) : c) }
      func code4(_ c: Int) -> Int { depth == 8 ? Int(map4to8[c]) : (depth == 4 ? c : c >> 2) }
      func code8(_ c: Int) -> Int { depth == 8 ? c : (depth == 4 ? c >> 4 : c >> 6) }
      while !bits.atEnd {
        guard let type = bits.read(8) else { return }
        switch type {
        case 0x10:
          string: while true {
            guard let c = bits.read(2) else { return }
            if c != 0 {
              put(code2(c), 1)
            } else if bits.read(1) == 1 {
              let run = (bits.read(3) ?? 0) + 3
              put(code2(bits.read(2) ?? 0), run)
            } else if bits.read(1) == 1 {
              put(code2(0), 1)
            } else {
              switch bits.read(2) ?? 0 {
              case 0: break string
              case 1: put(code2(0), 2)
              case 2:
                let run = (bits.read(4) ?? 0) + 12
                put(code2(bits.read(2) ?? 0), run)
              default:
                let run = (bits.read(8) ?? 0) + 29
                put(code2(bits.read(2) ?? 0), run)
              }
            }
          }
          bits.align()
        case 0x11:
          string: while true {
            guard let c = bits.read(4) else { return }
            if c != 0 {
              put(code4(c), 1)
            } else if bits.read(1) == 0 {
              let next = bits.read(3) ?? 0
              if next == 0 { break string }
              put(code4(0), next + 2)
            } else if bits.read(1) == 0 {
              let run = (bits.read(2) ?? 0) + 4
              put(code4(bits.read(4) ?? 0), run)
            } else {
              switch bits.read(2) ?? 0 {
              case 0: put(code4(0), 1)
              case 1: put(code4(0), 2)
              case 2:
                let run = (bits.read(4) ?? 0) + 9
                put(code4(bits.read(4) ?? 0), run)
              default:
                let run = (bits.read(8) ?? 0) + 25
                put(code4(bits.read(4) ?? 0), run)
              }
            }
          }
          bits.align()
        case 0x12:
          string: while true {
            guard let c = bits.read(8) else { return }
            if c != 0 {
              put(code8(c), 1)
            } else if bits.read(1) == 0 {
              let run = bits.read(7) ?? 0
              if run == 0 { break string }
              put(code8(0), run)
            } else {
              let run = bits.read(7) ?? 0
              put(code8(bits.read(8) ?? 0), run)
            }
          }
          bits.align()
        case 0x20:
          for k in 0..<4 { map2to4[k] = UInt8(bits.read(4) ?? 0) }
        case 0x21:
          for k in 0..<4 { map2to8[k] = UInt8(bits.read(8) ?? 0) }
        case 0x22:
          for k in 0..<16 { map4to8[k] = UInt8(bits.read(8) ?? 0) }
        case 0xF0:
          x = x0
          y += 2
        default:
          return
        }
      }
    }
  }

  // MARK: - Pictures

  private func compose() -> PgsDisplaySet {
    var pictures: [PgsPicture] = []
    for placement in placements {
      guard let r = regions[placement.region], let image = image(r) else { continue }
      pictures.append(PgsPicture(image: image, frame: CGRect(x: placement.x, y: placement.y, width: r.width, height: r.height)))
    }
    var set = PgsDisplaySet(canvas: canvas, pictures: pictures)
    set.timeoutNs = timeoutNs
    return set
  }

  private func image(_ r: Region) -> CGImage? {
    let clut = cluts[r.clut] ?? Self.defaultClut
    let offset = r.depth == 2 ? Self.offset2 : (r.depth == 4 ? Self.offset4 : Self.offset8)
    var visible = false
    var rgba = [UInt32](repeating: 0, count: r.width * r.height)
    for k in 0..<rgba.count {
      let c = clut[offset + Int(r.pixels[k])]
      rgba[k] = c
      if c >> 24 != 0 { visible = true }
    }
    guard visible else { return nil }
    let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(width: r.width, height: r.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: r.width * 4,
                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  // MARK: - Colour

  private static let offset2 = 0, offset4 = 4, offset8 = 20

  /// ITU-R BT.601 YCbCr with transparency T (0: opaque) as premultiplied RGBA; Y = 0 is fully
  /// transparent (EN 300 743 §7.2.4).
  private static func rgba(y: Int, cr: Int, cb: Int, t: Int) -> UInt32 {
    guard y > 0 else { return 0 }
    let yy = 1.164 * Double(y - 16)
    let r = yy + 1.596 * Double(cr - 128)
    let g = yy - 0.392 * Double(cb - 128) - 0.813 * Double(cr - 128)
    let b = yy + 2.017 * Double(cb - 128)
    return premultiplied(r, g, b, alpha: 255 - t)
  }

  private static func premultiplied(_ r: Double, _ g: Double, _ b: Double, alpha: Int) -> UInt32 {
    let a = Double(alpha) / 255
    func c(_ v: Double) -> UInt32 { UInt32(max(0, min(255, v * a))) }
    return c(r) | c(g) << 8 | c(b) << 16 | UInt32(alpha) << 24
  }

  /// The default CLUTs (EN 300 743 §10): 2-bit, 4-bit and 8-bit entries side by side.
  private static let defaultClut: [UInt32] = {
    var t = [UInt32](repeating: 0, count: offset8 + 256)
    // 2-bit: transparent, white, black, grey.
    t[offset2 + 1] = premultiplied(255, 255, 255, alpha: 255)
    t[offset2 + 2] = premultiplied(0, 0, 0, alpha: 255)
    t[offset2 + 3] = premultiplied(127, 127, 127, alpha: 255)
    // 4-bit: the eight full colours, then the eight half colours.
    for i in 1..<16 {
      let v: Double = i < 8 ? 255 : 127
      t[offset4 + i] = premultiplied(i & 1 != 0 ? v : 0, i & 2 != 0 ? v : 0, i & 4 != 0 ? v : 0, alpha: 255)
    }
    // 8-bit.
    for i in 1..<256 {
      var r = 0.0, g = 0.0, b = 0.0, a = 255
      func level(_ low: Int, _ high: Int, _ lowValue: Double, _ highValue: Double) -> Double {
        (i & low != 0 ? lowValue : 0) + (i & high != 0 ? highValue : 0)
      }
      if i < 8 {
        r = i & 1 != 0 ? 255 : 0
        g = i & 2 != 0 ? 255 : 0
        b = i & 4 != 0 ? 255 : 0
        a = 63
      } else {
        switch i & 0x88 {
        case 0x00, 0x08:
          r = level(0x01, 0x10, 85, 170)
          g = level(0x02, 0x20, 85, 170)
          b = level(0x04, 0x40, 85, 170)
          a = i & 0x88 == 0 ? 255 : 127
        case 0x80:
          r = 127 + level(0x01, 0x10, 43, 85)
          g = 127 + level(0x02, 0x20, 43, 85)
          b = 127 + level(0x04, 0x40, 43, 85)
        default:
          r = level(0x01, 0x10, 43, 85)
          g = level(0x02, 0x20, 43, 85)
          b = level(0x04, 0x40, 43, 85)
        }
      }
      t[offset8 + i] = premultiplied(r, g, b, alpha: a)
    }
    return t
  }()
}

/// Big-endian bit reads over a pixel-data sub-block.
private struct DvbBits {
  private let bytes: [UInt8]
  private var position = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  var atEnd: Bool { position >= bytes.count * 8 }

  mutating func read(_ n: Int) -> Int? {
    guard position + n <= bytes.count * 8 else {
      position = bytes.count * 8
      return nil
    }
    var v = 0
    for _ in 0..<n {
      v = v << 1 | Int(bytes[position >> 3] >> (7 - UInt8(position & 7)) & 1)
      position += 1
    }
    return v
  }

  mutating func align() { position = (position + 7) & ~7 }
}
