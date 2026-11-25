// OWNER: NAT-09
//
// Cinepak (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"): a vector quantizer.
// A frame is cut into horizontal strips; each strip keeps two codebooks of 256 entries (a 2×2 block
// of luma with one chroma pair, or four palette indices / gray samples), updated in whole or by
// mask each frame, and paints its 4×4 blocks either from one entry scaled up (V1) or from four
// entries (V4), or leaves them as they were. Colour entries turn into RGB with the codec's own
// integer rule (R = Y + 2V, G = Y − U/2 − V, B = Y + 2U).

import Foundation

final class CinepakCodec: FrameCodec {
  private let width: Int
  private let height: Int
  /// The picture rounded up to whole 4×4 blocks.
  private let paddedWidth: Int
  private let paddedHeight: Int
  private let paletted: Bool
  private var picture: [UInt32]
  private let palette: [UInt32]
  /// Per strip: the V4 and V1 codebooks, four pixels per entry (ARGB, or palette indices).
  private var books: [(v4: [UInt32], v1: [UInt32])]
  /// Bytes some files (game cut-scenes) insert after the frame header; found on the first frame.
  private var extraHeader: Int?

  private static let maxStrips = 32

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    paddedWidth = (width + 3) & ~3
    paddedHeight = (height + 3) & ~3
    paletted = config.bitCount == 8
    picture = [UInt32](repeating: 0, count: paddedWidth * paddedHeight)
    var table = config.palette ?? []
    if table.count < 256 { table += [UInt32](repeating: 0xFF00_0000, count: 256 - table.count) }
    palette = table
    books = Array(repeating: ([UInt32](repeating: 0, count: 1024), [UInt32](repeating: 0, count: 1024)), count: Self.maxStrips)
  }

  func resetCodec() {}

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet)
    guard b.count >= 10 else { return nil }
    let flags = Int(b[0])
    let declared = Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
    let stripCount = Int(b[8]) << 8 | Int(b[9])
    guard stripCount > 0 else { return nil }
    if extraHeader == nil {
      guard declared > 0 else { return nil }
      if declared != b.count && b.count % declared != 0 {
        extraHeader = b.count >= 16 && b[10] == 0xFE && b[11] == 0 && b[12] == 0 && b[13] == 6 && b[14] == 0 && b[15] == 0 ? 6 : 2
      } else {
        extraHeader = 0
      }
    }
    var at = 10 + (extraHeader ?? 0)
    guard b.count >= at + stripCount * 12 else { return nil }
    var top = 0
    for i in 0..<min(stripCount, Self.maxStrips) {
      guard at + 12 <= b.count else { break }
      var y1 = Int(b[at + 4]) << 8 | Int(b[at + 5])
      var y2 = Int(b[at + 8]) << 8 | Int(b[at + 9])
      if y1 == 0 {
        // Zero means "below the previous strip"; the bottom field is then a height.
        y1 = top
        y2 = top + y2
      }
      let x1 = Int(b[at + 6]) << 8 | Int(b[at + 7]), x2 = Int(b[at + 10]) << 8 | Int(b[at + 11])
      let size = Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3])
      guard size >= 12 else { break }
      at += 12
      let end = min(b.count, at + size - 12)
      if i > 0, flags & 1 == 0 { books[i] = books[i - 1] }
      guard x2 <= paddedWidth, y2 <= paddedHeight, x1 < x2, y1 < y2 else { break }
      decodeStrip(b, at, end, strip: i, x1: x1, x2: x2, y1: y1, y2: y2)
      at = end
      top = y2
    }
    var f = DecodedFrame(layout: .argb, width: width, height: height)
    f.packed = [UInt32](repeating: 0, count: width * height)
    for y in 0..<height {
      for x in 0..<width {
        let v = picture[y * paddedWidth + x]
        f.packed[y * width + x] = paletted ? palette[Int(v & 255)] : v
      }
    }
    return f
  }

  private func decodeStrip(_ b: [UInt8], _ start: Int, _ end: Int, strip: Int, x1: Int, x2: Int, y1: Int, y2: Int) {
    var at = start
    while at + 4 <= end {
      let id = Int(b[at])
      let size = (Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3])) - 4
      guard size >= 0 else { return }
      at += 4
      let chunkEnd = min(end, at + size)
      switch id {
      case 0x20, 0x21, 0x24, 0x25: codebook(&books[strip].v4, id, b, at, chunkEnd)
      case 0x22, 0x23, 0x26, 0x27: codebook(&books[strip].v1, id, b, at, chunkEnd)
      case 0x30, 0x31, 0x32:
        vectors(id, b, at, chunkEnd, strip: strip, x1: x1, x2: x2, y1: y1, y2: y2)
        return
      default: break
      }
      at = chunkEnd
    }
  }

  /// Fills [book] from a codebook chunk: bit 0 of [id] means a mask selects the entries that
  /// change, bit 2 means entries without chroma (gray, or palette indices).
  private func codebook(_ book: inout [UInt32], _ id: Int, _ b: [UInt8], _ start: Int, _ end: Int) {
    let entryBytes = id & 4 != 0 ? 4 : 6
    var at = start
    var mask: UInt32 = 0, bits: UInt32 = 0
    for i in 0..<256 {
      if id & 1 != 0 {
        mask >>= 1
        if mask == 0 {
          guard at + 4 <= end else { return }
          bits = UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
          at += 4
          mask = 0x8000_0000
        }
        if bits & mask == 0 { continue }
      }
      guard at + entryBytes <= end else { return }
      if paletted {
        for k in 0..<4 { book[i * 4 + k] = UInt32(b[at + k]) }
      } else if entryBytes == 4 {
        for k in 0..<4 { let y = UInt32(b[at + k]); book[i * 4 + k] = 0xFF00_0000 | y << 16 | y << 8 | y }
      } else {
        let u = Int(Int8(bitPattern: b[at + 4])), v = Int(Int8(bitPattern: b[at + 5]))
        for k in 0..<4 {
          let y = Int(b[at + k])
          let r = UInt32(min(255, max(0, y + 2 * v)))
          let g = UInt32(min(255, max(0, y - (u >> 1) - v)))
          let bl = UInt32(min(255, max(0, y + 2 * u)))
          book[i * 4 + k] = 0xFF00_0000 | r << 16 | g << 8 | bl
        }
      }
      at += entryBytes
    }
  }

  /// Paints the strip's blocks: chunk 0x32 is all V1, 0x31 skips by mask, 0x30 picks V1 or V4.
  private func vectors(_ id: Int, _ b: [UInt8], _ start: Int, _ end: Int, strip: Int, x1: Int, x2: Int, y1: Int, y2: Int) {
    var at = start
    var mask: UInt32 = 0, bits: UInt32 = 0
    let v1 = books[strip].v1, v4 = books[strip].v4
    func nextBit() -> Bool? {
      mask >>= 1
      if mask == 0 {
        guard at + 4 <= end else { return nil }
        bits = UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
        at += 4
        mask = 0x8000_0000
      }
      return bits & mask != 0
    }
    var y = y1
    while y < y2 {
      var x = x1
      while x < x2 {
        defer { x += 4 }
        if id & 1 != 0 {
          guard let coded = nextBit() else { return }
          if !coded { continue }
        }
        var useV1 = true
        if id & 2 == 0 {
          guard let four = nextBit() else { return }
          useV1 = !four
        }
        let o = y * paddedWidth + x
        if useV1 {
          guard at < end else { return }
          let e = Int(b[at]) * 4
          at += 1
          // Each of the entry's four samples covers 2×2 pixels.
          for k in 0..<4 {
            let v = v1[e + k], ox = (k & 1) * 2, oy = (k >> 1) * 2
            picture[o + oy * paddedWidth + ox] = v
            picture[o + oy * paddedWidth + ox + 1] = v
            picture[o + (oy + 1) * paddedWidth + ox] = v
            picture[o + (oy + 1) * paddedWidth + ox + 1] = v
          }
        } else {
          guard at + 4 <= end else { return }
          for q in 0..<4 {
            let e = Int(b[at + q]) * 4, ox = (q & 1) * 2, oy = (q >> 1) * 2
            picture[o + oy * paddedWidth + ox] = v4[e]
            picture[o + oy * paddedWidth + ox + 1] = v4[e + 1]
            picture[o + (oy + 1) * paddedWidth + ox] = v4[e + 2]
            picture[o + (oy + 1) * paddedWidth + ox + 1] = v4[e + 3]
          }
          at += 4
        }
      }
      y += 4
    }
  }
}
