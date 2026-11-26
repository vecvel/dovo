// OWNER: NAT-06
//
// Windows Media Image sprite streams (FourCC WMVP: Main profile, WVP2: Advanced profile). Each
// packet either carries a new sprite (an I picture at the sprite size) or reuses the last one or
// two, followed by the transform that places them: per sprite a scale and offset in 16.16 fixed
// point (and an opacity for the second), plus an effect block whose meaning no published document
// defines (read past). The output picture, at the stream's display size, samples the sprites
// bilinearly through their full placement (rotation included) and blends the second over the first.

import Foundation

/// The placement of one sprite: x scale, two rotation terms, x offset, y scale, y offset and
/// opacity, all 16.16 fixed point, in bitstream order.
struct Vc1SpriteTransform {
  var xScale = 1 << 16
  var rotation1 = 0
  var xOffset = 0
  var rotation2 = 0
  var yScale = 1 << 16
  var yOffset = 0
  var alpha = 1 << 16
}

enum Vc1Sprites {
  @inline(__always)
  private static func fixed(_ bits: inout VideoBitReader) -> Int { (bits.read(30) - (1 << 29)) << 1 }

  private static func transform(_ bits: inout VideoBitReader) -> Vc1SpriteTransform {
    var t = Vc1SpriteTransform()
    switch bits.read(2) {
    case 0:
      t.xOffset = fixed(&bits)
    case 1:
      t.xScale = fixed(&bits)
      t.yScale = t.xScale
      t.xOffset = fixed(&bits)
    case 2:
      t.xScale = fixed(&bits)
      t.xOffset = fixed(&bits)
      t.yScale = fixed(&bits)
    default:
      t.xScale = fixed(&bits)
      t.rotation1 = fixed(&bits)
      t.xOffset = fixed(&bits)
      t.rotation2 = fixed(&bits)
      t.yScale = fixed(&bits)
    }
    t.yOffset = fixed(&bits)
    t.alpha = bits.flag() ? fixed(&bits) : 1 << 16
    return t
  }

  /// Parses the sprite data after the picture (or right after the two sprite flags): one or two
  /// transforms and the effect block. nil when it is damaged.
  static func parse(_ bits: inout VideoBitReader, twoSprites: Bool) -> [Vc1SpriteTransform]? {
    var out = [transform(&bits)]
    if twoSprites { out.append(transform(&bits)) }
    bits.skip(2)
    if bits.read(30) != 0 { // effect type
      let count = bits.read(4)
      switch count {
      case 7: _ = transform(&bits)
      case 14: _ = transform(&bits); _ = transform(&bits)
      default: bits.skip(30 * count)
      }
      let count2 = bits.read(16)
      guard count2 <= 10 else { return nil }
      bits.skip(30 * count2)
    }
    bits.skip(1) // effect flag
    guard bits.bitsLeft >= -64 else { return nil }
    return out
  }

  /// Composes [output] (the display size) from [sprites] (the newest first, at the sprite size)
  /// placed by [transforms].
  static func draw(into output: VideoFrame, width: Int, height: Int, sprites: [VideoFrame],
                   spriteWidth: Int, spriteHeight: Int, transforms: [Vc1SpriteTransform]) {
    let count = min(sprites.count, transforms.count)
    guard count > 0, width > 0, height > 0 else { return }
    // A rotated placement samples through its whole affine map; the rest take the line fast path.
    if transforms.prefix(count).contains(where: { $0.rotation1 != 0 || $0.rotation2 != 0 }) {
      drawAffine(into: output, width: width, height: height, sprites: Array(sprites.prefix(count)),
                 spriteWidth: spriteWidth, spriteHeight: spriteHeight, transforms: Array(transforms.prefix(count)))
      return
    }
    var xOff = [Int](repeating: 0, count: 2), xAdv = xOff, yOff = xOff, yAdv = xOff
    for i in 0..<count {
      let t = transforms[i]
      xOff[i] = min(max(t.xOffset, 0), (spriteWidth - 1) << 16)
      xAdv[i] = t.xScale
      if xAdv[i] != 1 << 16 || (spriteWidth << 16) - (width << 16) - xOff[i] != 0 {
        xAdv[i] = min(max(xAdv[i], 0), ((spriteWidth << 16) - xOff[i] - 1) / width)
      }
      yOff[i] = min(max(t.yOffset, 0), (spriteHeight - 1) << 16)
      yAdv[i] = min(max(t.yScale, 0), ((spriteHeight << 16) - yOff[i]) / height)
    }
    let alpha = count > 1 ? min(max(transforms[1].alpha, 0), 0xFFFF) : 0
    let rowA = [UnsafeMutablePointer<UInt8>.allocate(capacity: width + 1),
                UnsafeMutablePointer<UInt8>.allocate(capacity: width + 1)]
    let rowB = [UnsafeMutablePointer<UInt8>.allocate(capacity: width + 1),
                UnsafeMutablePointer<UInt8>.allocate(capacity: width + 1)]
    defer { for p in rowA + rowB { p.deallocate() } }
    for plane in 0..<3 {
      let shift = plane == 0 ? 0 : 1
      let w = width >> shift, h = height >> shift
      let out = output.plane(plane)
      let lastLine = (spriteHeight >> shift) - 1
      let lastColumn = (spriteWidth >> shift) - 1
      for row in 0..<h {
        var top = [UnsafePointer<UInt8>](), bottom = [UnsafePointer<UInt8>](), sub = [Int]()
        for s in 0..<count {
          let src = sprites[s].plane(plane)
          let y = yOff[s] + yAdv[s] * row
          let line = min(y >> 16, lastLine), next = min(line + 1, lastLine)
          sub.append(y & 0xFFFF)
          if xOff[s] & 0xFFFF == 0 && xAdv[s] == 1 << 16 {
            top.append(UnsafePointer(src.row(line) + (xOff[s] >> 16)))
            bottom.append(UnsafePointer(src.row(next) + (xOff[s] >> 16)))
          } else {
            resampleLine(src.row(line), into: rowA[s], offset: xOff[s], advance: xAdv[s], count: w, last: lastColumn)
            resampleLine(src.row(next), into: rowB[s], offset: xOff[s], advance: xAdv[s], count: w, last: lastColumn)
            top.append(UnsafePointer(rowA[s]))
            bottom.append(UnsafePointer(rowB[s]))
          }
        }
        let dst = out.row(row)
        if count == 1 {
          for x in 0..<w { dst[x] = UInt8(truncatingIfNeeded: lerp(top[0][x], bottom[0][x], sub[0])) }
        } else if sub[0] != 0 || sub[1] == 0 {
          // The first sprite carries its own vertical phase; the second blends over it.
          for x in 0..<w {
            let a = lerp(top[0][x], bottom[0][x], sub[0])
            let b = lerp(top[1][x], bottom[1][x], sub[1])
            dst[x] = UInt8(truncatingIfNeeded: a + (((b - a) * alpha) >> 16))
          }
        } else {
          // Only the second sprite is vertically resampled: it is the base, the first one blends
          // over it with the complementary opacity.
          let inverse = (1 << 16) - 1 - alpha
          for x in 0..<w {
            let b = lerp(top[1][x], bottom[1][x], sub[1])
            let a = Int(top[0][x])
            dst[x] = UInt8(truncatingIfNeeded: b + (((a - b) * inverse) >> 16))
          }
        }
      }
      if plane == 0 {
        for s in 0..<count { xOff[s] >>= 1; yOff[s] >>= 1 }
      }
    }
  }

  /// The general placement: output sample (x, y) reads the sprite at
  /// (xScale·x + rotation1·y + xOffset, rotation2·x + yScale·y + yOffset), 16.16 fixed point,
  /// bilinearly and clamped to the sprite; a second sprite blends over the first by its opacity.
  /// Chroma uses the same map at half the offsets (its samples are half as many both ways).
  private static func drawAffine(into output: VideoFrame, width: Int, height: Int, sprites: [VideoFrame],
                                 spriteWidth: Int, spriteHeight: Int, transforms: [Vc1SpriteTransform]) {
    let alpha = sprites.count > 1 ? min(max(transforms[1].alpha, 0), 0xFFFF) : 0
    for plane in 0..<3 {
      let shift = plane == 0 ? 0 : 1
      let w = width >> shift, h = height >> shift
      let maxX = (spriteWidth >> shift) - 1, maxY = (spriteHeight >> shift) - 1
      guard maxX >= 0, maxY >= 0 else { continue }
      let out = output.plane(plane)
      for row in 0..<h {
        let dst = out.row(row)
        for x in 0..<w {
          var value = 0
          for (i, t) in transforms.enumerated() {
            let sx = t.xScale * x + t.rotation1 * row + (t.xOffset >> shift)
            let sy = t.rotation2 * x + t.yScale * row + (t.yOffset >> shift)
            let cx = min(max(sx, 0), maxX << 16), cy = min(max(sy, 0), maxY << 16)
            let x0 = cx >> 16, y0 = cy >> 16
            let x1 = min(x0 + 1, maxX), y1 = min(y0 + 1, maxY)
            let fx = cx & 0xFFFF, fy = cy & 0xFFFF
            let src = sprites[i].plane(plane)
            let top = lerp(src.row(y0)[x0], src.row(y0)[x1], fx)
            let bottom = lerp(src.row(y1)[x0], src.row(y1)[x1], fx)
            let sample = top + (((bottom - top) * fy) >> 16)
            value = i == 0 ? sample : value + (((sample - value) * alpha) >> 16)
          }
          dst[x] = UInt8(truncatingIfNeeded: min(max(value, 0), 255))
        }
      }
    }
  }

  @inline(__always)
  private static func lerp(_ a: UInt8, _ b: UInt8, _ phase: Int) -> Int {
    let x = Int(a)
    return phase == 0 ? x : x + (((Int(b) - x) * phase) >> 16)
  }

  /// Samples [count] values along a sprite line from 16.16 [offset] in steps of [advance].
  @inline(__always)
  private static func resampleLine(_ src: UnsafePointer<UInt8>, into dst: UnsafeMutablePointer<UInt8>,
                                   offset: Int, advance: Int, count: Int, last: Int) {
    var o = offset
    for i in 0..<count {
      let k = min(o >> 16, last)
      let a = Int(src[k]), b = Int(src[min(k + 1, last)])
      dst[i] = UInt8(truncatingIfNeeded: a + (((b - a) * (o & 0xFFFF)) >> 16))
      o += advance
    }
  }
}
