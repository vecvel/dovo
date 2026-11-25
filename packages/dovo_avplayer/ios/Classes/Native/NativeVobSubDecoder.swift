// OWNER: NAT-08
//
// DVD subpictures (`S_VOBSUB`: DVD program streams' private stream 1 sub-streams 0x20…0x3F, and
// Matroska VobSub tracks) for the native engine (docs/v1.2/player/NATIVE_ENGINE.md, step 5). One
// packet is one subpicture unit: a 2-bit run-length coded bitmap in two interlaced fields, and a
// control sequence table that sets the palette entries, contrast, display area, and when the
// picture starts and stops showing. Each unit becomes display sets like PGS ones (a picture at its
// start, an empty set at its stop), so the subtitle surface draws both the same way.
//
// The 16-colour palette comes from the track's `.idx`-style private data ("palette:" and "size:"
// lines, as Matroska stores it); a DVD program stream doesn't carry it (it lives in the disc's IFO
// files), so those tracks fall back to a fixed light-text-dark-outline palette.

import CoreGraphics
import Foundation

final class NativeVobSubDecoder {
  private var palette: [UInt32] // RGBA (premultiplied later), memory order R, G, B, A
  private var canvas: CGSize

  init(config: Data?) {
    palette = Self.defaultPalette
    canvas = CGSize(width: 720, height: 576)
    guard let config, let text = String(data: config, encoding: .utf8) ?? String(data: config, encoding: .isoLatin1) else {
      return
    }
    for line in text.split(whereSeparator: \.isNewline) {
      let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      guard parts.count == 2 else { continue }
      switch parts[0].lowercased() {
      case "size":
        let dims = parts[1].lowercased().split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if dims.count == 2, dims[0] > 0, dims[1] > 0 { canvas = CGSize(width: dims[0], height: dims[1]) }
      case "palette":
        let colours = parts[1].split(separator: ",").compactMap { UInt32($0.trimmingCharacters(in: .whitespaces), radix: 16) }
        if colours.count == 16 {
          palette = colours.map { rgb in (rgb >> 16 & 0xFF) | (rgb & 0xFF00) | (rgb & 0xFF) << 16 | 0xFF00_0000 }
        }
      default: break
      }
    }
  }

  /// Without a palette: entries 0…15 cycle through transparent-black, light text, dark outline and
  /// grey so the common index choices still read.
  private static let defaultPalette: [UInt32] = (0..<16).map { i in
    switch i % 4 {
    case 0: return 0xFF10_1010
    case 1: return 0xFFF0_F0F0
    case 2: return 0xFF20_2020
    default: return 0xFF80_8080
    }
  }

  /// The display sets of one subpicture unit at [ptsNs]: when each starts and what it shows.
  func decode(_ data: Data, ptsNs: Int64) -> [(startNs: Int64, set: PgsDisplaySet)] {
    let b = [UInt8](data)
    guard b.count >= 4 else { return [] }
    let size = min(Int(b[0]) << 8 | Int(b[1]), b.count)
    let tableOffset = Int(b[2]) << 8 | Int(b[3])
    guard tableOffset + 4 <= size else { return [] }
    var colours: [Int] = [0, 1, 2, 3]
    var alphas: [Int] = [0, 15, 15, 15]
    var area = (x1: 0, y1: 0, x2: -1, y2: -1)
    var fields = (top: 0, bottom: 0)
    var start: Int64?
    var stop: Int64?
    var at = tableOffset
    var seen = Set<Int>()
    while at + 4 <= size, !seen.contains(at) {
      seen.insert(at)
      let delay = Int64(Int(b[at]) << 8 | Int(b[at + 1])) * 1024 * 1_000_000_000 / 90000
      let next = Int(b[at + 2]) << 8 | Int(b[at + 3])
      var i = at + 4
      commands: while i < size {
        let command = b[i]
        i += 1
        switch command {
        case 0x00, 0x01: start = ptsNs + delay
        case 0x02: stop = ptsNs + delay
        case 0x03:
          guard i + 2 <= size else { break commands }
          colours = [Int(b[i + 1] & 0x0F), Int(b[i + 1] >> 4), Int(b[i] & 0x0F), Int(b[i] >> 4)]
          i += 2
        case 0x04:
          guard i + 2 <= size else { break commands }
          alphas = [Int(b[i + 1] & 0x0F), Int(b[i + 1] >> 4), Int(b[i] & 0x0F), Int(b[i] >> 4)]
          i += 2
        case 0x05:
          guard i + 6 <= size else { break commands }
          area = (Int(b[i]) << 4 | Int(b[i + 1] >> 4), Int(b[i + 3]) << 4 | Int(b[i + 4] >> 4),
                  Int(b[i + 1] & 0x0F) << 8 | Int(b[i + 2]), Int(b[i + 4] & 0x0F) << 8 | Int(b[i + 5]))
          i += 6
        case 0x06:
          guard i + 4 <= size else { break commands }
          fields = (Int(b[i]) << 8 | Int(b[i + 1]), Int(b[i + 2]) << 8 | Int(b[i + 3]))
          i += 4
        case 0x07:
          guard i + 2 <= size else { break commands }
          i += Int(b[i]) << 8 | Int(b[i + 1])
        default:
          break commands
        }
      }
      if next == at { break }
      at = next
    }
    let width = area.x2 - area.x1 + 1, height = area.y2 - area.y1 + 1
    guard width > 0, height > 0, width <= 4096, height <= 4096 else { return [] }
    var out: [(Int64, PgsDisplaySet)] = []
    let shown = start ?? ptsNs
    if let image = bitmap(b, size: size, fields: fields, width: width, height: height, colours: colours, alphas: alphas) {
      var canvas = self.canvas
      if CGFloat(area.y2) >= canvas.height { canvas.height = CGFloat(area.y2 + 1) }
      if CGFloat(area.x2) >= canvas.width { canvas.width = CGFloat(area.x2 + 1) }
      let picture = PgsPicture(image: image, frame: CGRect(x: area.x1, y: area.y1, width: width, height: height))
      out.append((shown, PgsDisplaySet(canvas: canvas, pictures: [picture])))
    }
    if let stop, stop > shown { out.append((stop, PgsDisplaySet(canvas: canvas, pictures: []))) }
    return out
  }

  /// The two run-length coded fields as one premultiplied RGBA image.
  private func bitmap(_ b: [UInt8], size: Int, fields: (top: Int, bottom: Int), width: Int, height: Int,
                      colours: [Int], alphas: [Int]) -> CGImage? {
    var lut = [UInt32](repeating: 0, count: 4)
    for v in 0..<4 {
      let rgba = palette[colours[v] & 15]
      let a = UInt32(alphas[v] * 17)
      func channel(_ shift: UInt32) -> UInt32 { ((rgba >> shift) & 0xFF) * a / 255 }
      lut[v] = channel(0) | channel(8) << 8 | channel(16) << 16 | a << 24
    }
    var pixels = [UInt32](repeating: 0, count: width * height)
    for field in 0..<2 {
      var nibble = (field == 0 ? fields.top : fields.bottom) * 2
      let end = size * 2
      func next() -> Int {
        guard nibble < end else { return 0 }
        let byte = b[nibble >> 1]
        let v = nibble & 1 == 0 ? Int(byte >> 4) : Int(byte & 0x0F)
        nibble += 1
        return v
      }
      var y = field
      while y < height, nibble < end {
        var x = 0
        while x < width, nibble < end {
          var code = next()
          if code < 0x4 {
            code = code << 4 | next()
            if code < 0x10 {
              code = code << 4 | next()
              if code < 0x40 { code = code << 4 | next() }
            }
          }
          let value = code & 3
          var run = code >> 2
          if run == 0 { run = width - x }
          let n = min(run, width - x)
          let colour = lut[value]
          if colour != 0 {
            let row = y * width + x
            for k in 0..<n { pixels[row + k] = colour }
          }
          x += n
        }
        if nibble & 1 == 1 { nibble += 1 }
        y += 2
      }
    }
    let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}
