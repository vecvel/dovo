// OWNER: NAT-09
//
// Two Video for Windows codecs of the early 1990s (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro
// and game video"):
//
// - **RLE** (BI_RLE4 / BI_RLE8, and the same run-length scheme at 16, 24 and 32 bits): bottom-up
//   rows of runs and literal strings with end-of-line, end-of-picture and skip escapes; skipped
//   pixels keep the previous frame.
// - **Video 1** (CRAM): 4×4 blocks, bottom row first, each skipped, one colour, two colours with a
//   16-bit mask, or two colours per 2×2 quadrant; 8-bit palette or 15-bit RGB samples.

import Foundation

final class WindowsRleCodec: FrameCodec {
  private let width: Int
  private let height: Int
  private let depth: Int
  private var picture: IndexedPicture
  /// 16-bit pictures (15-bit RGB) and 24/32-bit pictures (ARGB), top-down.
  private var words: [UInt16]
  private var colours: [UInt32]

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    depth = config.bitCount == 0 ? 8 : config.bitCount
    guard width > 0, height > 0, width <= 16384, height <= 16384, [4, 8, 16, 24, 32].contains(depth) else { return nil }
    picture = IndexedPicture(width: width, height: height, palette: config.palette)
    words = depth == 16 ? [UInt16](repeating: 0, count: width * height) : []
    colours = depth >= 24 ? [UInt32](repeating: 0xFF00_0000, count: width * height) : []
  }

  func resetCodec() {}

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    guard packet.count >= 2 else { return nil }
    let stride = (width * depth + 31) / 32 * 4
    var c = ByteCursor(packet)
    if packet.count == stride * height {
      raw(&c, stride: stride)
    } else if depth == 4 {
      rle4(&c)
    } else {
      rle(&c)
    }
    return output()
  }

  private func output() -> DecodedFrame {
    switch depth {
    case 16:
      var f = DecodedFrame(layout: .rgb15, width: width, height: height)
      f.planes16 = [words]
      return f
    case 24, 32:
      var f = DecodedFrame(layout: .argb, width: width, height: height)
      f.packed = colours
      return f
    default:
      return picture.frame()
    }
  }

  /// An uncompressed bottom-up frame.
  private func raw(_ c: inout ByteCursor, stride: Int) {
    for y in 0..<height {
      let row = (height - 1 - y) * width
      c.position = y * stride
      for x in 0..<width {
        switch depth {
        case 4:
          let b = Int(c.bytes[y * stride + x / 2])
          picture.indices[row + x] = UInt8(x & 1 == 0 ? b >> 4 : b & 15)
        case 8: picture.indices[row + x] = UInt8(c.u8())
        case 16: words[row + x] = UInt16(c.u16le() & 0x7FFF)
        case 24: colours[row + x] = 0xFF00_0000 | UInt32(c.u8() | c.u8() << 8 | c.u8() << 16)
        default: colours[row + x] = 0xFF00_0000 | UInt32(c.u32le() & 0xFF_FFFF)
        }
      }
    }
  }

  private func rle4(_ c: inout ByteCursor) {
    var line = height - 1, x = 0
    while line >= 0, !c.atEnd {
      let code = c.u8()
      if code == 0 {
        let op = c.u8()
        switch op {
        case 0:
          line -= 1
          x = 0
        case 1:
          return
        case 2:
          x += c.u8()
          line -= c.u8()
        default:
          // [op] literal nipples, padded to a 16-bit boundary.
          let bytes = (op + 1) / 2
          guard x + op <= width + 1, c.left >= bytes else { return }
          for k in 0..<op {
            let b = Int(c.bytes[c.position + k / 2])
            if x < width { picture.indices[line * width + x] = UInt8(k & 1 == 0 ? b >> 4 : b & 15) }
            x += 1
          }
          c.skip(bytes + (bytes & 1))
        }
      } else {
        let b = c.u8()
        guard x + code <= width + 1 else { return }
        for k in 0..<code where x < width {
          picture.indices[line * width + x] = UInt8(k & 1 == 0 ? b >> 4 : b & 15)
          x += 1
        }
      }
      if line < 0 { return }
    }
  }

  private func rle(_ c: inout ByteCursor) {
    var line = height - 1, x = 0
    let size = depth / 8
    @inline(__always) func pixel(_ c: inout ByteCursor) -> UInt32 {
      switch size {
      case 1: return UInt32(c.u8())
      case 2: return UInt32(c.u16le())
      case 3: return UInt32(c.u8() | c.u8() << 8 | c.u8() << 16)
      default: return UInt32(c.u32le() & 0xFF_FFFF)
      }
    }
    @inline(__always) func put(_ x: Int, _ v: UInt32) {
      let i = line * width + x
      switch size {
      case 1: picture.indices[i] = UInt8(v)
      case 2: words[i] = UInt16(v & 0x7FFF)
      default: colours[i] = 0xFF00_0000 | v
      }
    }
    while !c.atEnd {
      let code = c.u8()
      if code == 0 {
        let op = c.u8()
        if op == 0 {
          line -= 1
          x = 0
          if line < 0 { return }
          continue
        }
        if op == 1 { return }
        if op == 2 {
          x += c.u8()
          line -= c.u8()
          if line < 0 || x >= width { return }
          continue
        }
        // A literal string; 8-bit strings are padded to 16 bits.
        guard x + op <= width else {
          c.skip(2 * size)
          continue
        }
        guard c.left >= op * size else { return }
        for _ in 0..<op {
          put(x, pixel(&c))
          x += 1
        }
        if size == 1, op & 1 == 1 { c.skip(1) }
      } else {
        guard x + code <= width else { continue }
        let v = pixel(&c)
        for _ in 0..<code {
          put(x, v)
          x += 1
        }
      }
    }
  }
}

final class VideoOneCodec: FrameCodec {
  private let width: Int
  private let height: Int
  private let paletted: Bool
  private var picture: IndexedPicture
  private var words: [UInt16]

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    paletted = config.bitCount == 8
    picture = IndexedPicture(width: paletted ? width : 0, height: paletted ? height : 0, palette: config.palette)
    words = paletted ? [] : [UInt16](repeating: 0, count: width * height)
  }

  func resetCodec() {}

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let blocksWide = width / 4, blocksHigh = height / 4
    guard packet.count >= blocksWide * blocksHigh / 512 else { return nil }
    var c = ByteCursor(packet)
    var skip = 0, remaining = blocksWide * blocksHigh
    var colours = [UInt16](repeating: 0, count: 8)
    blocks: for by in stride(from: blocksHigh - 1, through: 0, by: -1) {
      for bx in 0..<blocksWide {
        if skip > 0 {
          skip -= 1
          remaining -= 1
          continue
        }
        guard c.left >= 2 else { break blocks }
        let a = c.u8(), b = c.u8()
        if a == 0, b == 0, remaining == 0 { break blocks }
        if b & 0xFC == 0x84 {
          // Skips this block and the next ones.
          skip = (b - 0x84) << 8 + a - 1
          remaining -= 1
          continue
        }
        var mask = b << 8 | a
        var quadrants = false
        var fill: UInt16?
        if b < 0x80 {
          if paletted {
            guard c.left >= 2 else { break blocks }
            colours[0] = UInt16(c.u8())
            colours[1] = UInt16(c.u8())
          } else {
            guard c.left >= 4 else { break blocks }
            colours[0] = UInt16(c.u16le())
            colours[1] = UInt16(c.u16le())
            if colours[0] & 0x8000 != 0 {
              guard c.left >= 12 else { break blocks }
              for k in 2..<8 { colours[k] = UInt16(c.u16le()) }
              quadrants = true
            }
          }
        } else if paletted, b >= 0x90 {
          guard c.left >= 8 else { break blocks }
          for k in 0..<8 { colours[k] = UInt16(c.u8()) }
          quadrants = true
        } else {
          fill = paletted ? UInt16(a) : UInt16(b << 8 | a)
        }
        // Rows from the block's bottom line up; a set mask bit picks the first colour.
        for py in 0..<4 {
          let y = by * 4 + 3 - py
          for px in 0..<4 {
            let v: UInt16
            if let fill {
              v = fill
            } else {
              let base = quadrants ? (py & 2) << 1 + (px & 2) : 0
              v = colours[base + ((mask & 1) ^ 1)]
              mask >>= 1
            }
            let i = y * width + bx * 4 + px
            if paletted { picture.indices[i] = UInt8(truncatingIfNeeded: v) } else { words[i] = v & 0x7FFF }
          }
        }
        remaining -= 1
      }
    }
    if paletted { return picture.frame() }
    var f = DecodedFrame(layout: .rgb15, width: width, height: height)
    f.planes16 = [words]
    return f
  }
}
