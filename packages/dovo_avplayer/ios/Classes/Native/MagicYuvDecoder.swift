// OWNER: NAT-09
//
// MagicYUV (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"): lossless intra frames
// with a self-describing header (format, size, slice height, interlacing), per-plane slice offsets
// and per-plane Huffman code lengths (run-length coded; codes ordered longest first, then by
// ascending symbol). Each slice of each plane names its own predictor (left, gradient or median,
// restarting at the slice's first row) or is stored raw; RGB is coded as G with B − G and R − G.
// Depths of 8 to 14 bits.

import Foundation

final class MagicYuvCodec: FrameCodec {
  init?(_ config: ClassicVideoConfig) {
    guard config.width > 0, config.height > 0 else { return nil }
  }

  func resetCodec() {}

  private struct Format {
    let layout: DecodedFrame.Layout
    let alpha: Bool
    let bits: Int
    let rgb: Bool
  }

  private static func format(_ code: UInt8) -> Format? {
    let yuv444 = DecodedFrame.Layout.yuv(shiftX: 0, shiftY: 0)
    switch code {
    case 0x65: return Format(layout: .gbr, alpha: false, bits: 8, rgb: true)
    case 0x66: return Format(layout: .gbr, alpha: true, bits: 8, rgb: true)
    case 0x67: return Format(layout: yuv444, alpha: false, bits: 8, rgb: false)
    case 0x68: return Format(layout: .yuv(shiftX: 1, shiftY: 0), alpha: false, bits: 8, rgb: false)
    case 0x69: return Format(layout: .yuv(shiftX: 1, shiftY: 1), alpha: false, bits: 8, rgb: false)
    case 0x6A: return Format(layout: yuv444, alpha: true, bits: 8, rgb: false)
    case 0x6B: return Format(layout: .gray, alpha: false, bits: 8, rgb: false)
    case 0x6C: return Format(layout: .yuv(shiftX: 1, shiftY: 0), alpha: false, bits: 10, rgb: false)
    case 0x76: return Format(layout: yuv444, alpha: false, bits: 10, rgb: false)
    case 0x6D: return Format(layout: .gbr, alpha: false, bits: 10, rgb: true)
    case 0x6E: return Format(layout: .gbr, alpha: true, bits: 10, rgb: true)
    case 0x6F: return Format(layout: .gbr, alpha: false, bits: 12, rgb: true)
    case 0x70: return Format(layout: .gbr, alpha: true, bits: 12, rgb: true)
    case 0x71: return Format(layout: .gbr, alpha: false, bits: 14, rgb: true)
    case 0x72: return Format(layout: .gbr, alpha: true, bits: 14, rgb: true)
    case 0x73: return Format(layout: .gray, alpha: false, bits: 10, rgb: false)
    case 0x7B: return Format(layout: .yuv(shiftX: 1, shiftY: 1), alpha: false, bits: 10, rgb: false)
    default: return nil
    }
  }

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet)
    guard b.count >= 36, b[0] == 0x4D, b[1] == 0x41, b[2] == 0x47, b[3] == 0x59 else { return nil }
    let headerSize = Bytes.u32le(b, 4)
    guard headerSize >= 32, headerSize < b.count, b[8] == 7, let format = Self.format(b[9]) else { return nil }
    let interlaced = b[12] & 2 != 0
    let width = Bytes.u32le(b, 16), height = Bytes.u32le(b, 20)
    guard width > 0, height > 0, width <= 16384, height <= 16384, Bytes.u32le(b, 24) == width else { return nil }
    let sliceHeight = Bytes.u32le(b, 28)
    var frame = DecodedFrame.blank(format.layout, width: width, height: height, depth: format.bits, alpha: format.alpha)
    let planeCount = frame.planeCount
    let shiftX: Int, shiftY: Int
    if case .yuv(let sx, let sy) = format.layout { (shiftX, shiftY) = (sx, sy) } else { (shiftX, shiftY) = (0, 0) }
    guard sliceHeight > 0, sliceHeight <= height + 65536, sliceHeight & ((1 << shiftY) - 1) == 0,
          (sliceHeight >> shiftY) > (interlaced ? 1 : 0) else { return nil }
    let sliceCount = (height + sliceHeight - 1) / sliceHeight
    var at = 36
    guard b.count - at > sliceCount * planeCount * 5 else { return nil }
    var slices: [[(start: Int, size: Int)]] = []
    var firstOffset = 0
    for p in 0..<planeCount {
      var list: [(Int, Int)] = []
      var offset = Bytes.u32le(b, at)
      at += 4
      guard offset < b.count - headerSize else { return nil }
      if p == 0 { firstOffset = offset }
      for _ in 0..<(sliceCount - 1) {
        let next = Bytes.u32le(b, at)
        at += 4
        guard next > offset, next < b.count - headerSize, next - offset >= 2 else { return nil }
        list.append((offset + headerSize, next - offset))
        offset = next
      }
      let start = offset + headerSize
      guard b.count - start >= 2 else { return nil }
      list.append((start, b.count - start))
      slices.append(list)
    }
    guard at < b.count, Int(b[at]) == planeCount else { return nil }
    at += 1 + sliceCount * planeCount
    let tableEnd = headerSize + firstOffset
    guard tableEnd - at >= 2, tableEnd <= b.count else { return nil }
    guard let tables = Self.tables(b, at, tableEnd, planes: planeCount, symbols: 1 << format.bits) else { return nil }
    let maxValue = (1 << format.bits) - 1
    var planes = (0..<planeCount).map { [UInt16](repeating: 0, count: frame.planeWidth($0) * frame.planeHeight($0)) }
    for s in 0..<sliceCount {
      for p in 0..<planeCount {
        let sx = p == 1 || p == 2 ? shiftX : 0, sy = p == 1 || p == 2 ? shiftY : 0
        let w = (width + (1 << sx) - 1) >> sx
        let rows = (min(sliceHeight, height - s * sliceHeight) + (1 << sy) - 1) >> sy
        let firstRow = s * ((sliceHeight + (1 << sy) - 1) >> sy)
        let slice = slices[p][s]
        guard slice.start + 2 <= b.count else { return nil }
        let flags = b[slice.start], predictor = b[slice.start + 1]
        planes[p].withUnsafeMutableBufferPointer { plane in
          let base = plane.baseAddress! + firstRow * w
          if flags & 1 != 0 {
            // Raw samples: bytes at 8 bits, MSB-first fields above.
            var r = BitWindow(b, start: slice.start + 2, end: slice.start + slice.size)
            for i in 0..<(rows * w) { base[i] = UInt16(format.bits == 8 ? r.read(8) : r.read(format.bits)) }
          } else {
            var padded = [UInt8](b[(slice.start + 2)..<(slice.start + slice.size)])
            padded += [UInt8](repeating: 0, count: videoBitPadding)
            padded.withUnsafeBufferPointer { buf in
              var r = VideoBitReader(buf.baseAddress!, count: slice.size - 2)
              for i in 0..<(rows * w) where r.bitsLeft > 0 { base[i] = UInt16(truncatingIfNeeded: max(0, r.vlc(tables[p]))) }
            }
          }
          Self.predict(base, w, rows, Int(predictor), interlaced: interlaced, max: maxValue, eight: format.bits == 8)
        }
      }
    }
    if format.rgb {
      // Stored B, G, R(, A): B and R are differences from G; the frame wants G, B, R(, A).
      for i in 0..<planes[0].count {
        let g = planes[1][i]
        planes[0][i] = UInt16((Int(planes[0][i]) + Int(g)) & maxValue)
        planes[2][i] = UInt16((Int(planes[2][i]) + Int(g)) & maxValue)
      }
      planes.swapAt(0, 1)
    }
    if format.bits == 8 { frame.planes8 = planes.map { $0.map { UInt8(truncatingIfNeeded: $0) } } } else { frame.planes16 = planes }
    if interlaced { frame.fieldOrder = .topFirst }
    return frame
  }

  /// Per-plane code lengths: a byte of length (low 7 bits), with its top bit set a count byte
  /// follows (repeat count − 1).
  private static func tables(_ b: [UInt8], _ start: Int, _ end: Int, planes: Int, symbols: Int) -> [VideoVlc]? {
    var out: [VideoVlc] = []
    var lengths = [UInt8](repeating: 0, count: symbols)
    var at = start, j = 0
    while at < end, out.count < planes {
      let more = b[at] & 0x80 != 0, length = b[at] & 0x7F
      at += 1
      var count = 1
      if more {
        guard at < end else { break }
        count += Int(b[at])
        at += 1
      }
      guard j + count <= symbols, length > 0, length <= 32 else { return nil }
      for _ in 0..<count { lengths[j] = length; j += 1 }
      if j == symbols {
        // Longest first, ascending symbols within a length; codes count up from zero.
        let order = (0..<symbols).sorted { lengths[$0] != lengths[$1] ? lengths[$0] > lengths[$1] : $0 < $1 }
        var codes = [UInt32](repeating: 0, count: symbols)
        var next: UInt64 = 0
        for s in order {
          let l = UInt64(lengths[s])
          guard next < 1 << 32 else { return nil }
          codes[s] = UInt32(truncatingIfNeeded: next >> (32 - l))
          next += 1 << (32 - l)
        }
        out.append(VideoVlc(codes: codes, lengths: lengths, rootBits: 12))
        j = 0
      }
    }
    return out.count == planes ? out : nil
  }

  private static func median(_ a: Int, _ b: Int, _ c: Int) -> Int { max(min(a, b), min(max(a, b), c)) }

  /// Undoes one slice's prediction in place. Rows before [first] (one, two when interlaced) are
  /// left predicted from zero; the rest look [step] rows up.
  private static func predict(_ p: UnsafeMutablePointer<UInt16>, _ w: Int, _ h: Int, _ mode: Int, interlaced: Bool,
                              max: Int, eight: Bool) {
    guard mode >= 1, mode <= 3, h > 0 else { return }
    let step = interlaced ? 2 : 1
    func leftRow(_ row: UnsafeMutablePointer<UInt16>, _ start: Int) {
      var acc = start
      for x in 0..<w {
        acc = (acc + Int(row[x])) & max
        row[x] = UInt16(acc)
      }
    }
    for y in 0..<min(step, h) { leftRow(p + y * w, 0) }
    guard h > step else { return }
    switch mode {
    case 1:
      for y in step..<h { leftRow(p + y * w, Int(p[(y - step) * w])) }
    case 2:
      for y in step..<h {
        let row = p + y * w, above = row - step * w
        var left = Int(above[0]) + Int(row[0])
        row[0] = UInt16(left & max)
        for x in 1..<w {
          left += Int(above[x]) - Int(above[x - 1]) + Int(row[x])
          row[x] = UInt16(left & max)
        }
      }
    default:
      var left = Int(p[step * w]), leftTop = left
      for y in step..<h {
        let row = p + y * w, above = row - step * w
        var l = left, lt = leftTop
        for x in 0..<w {
          let t = Int(above[x])
          // 8-bit streams wrap the gradient before the median; deeper ones do not.
          let gradient = eight ? (l + t - lt) & 0xFF : l + t - lt
          l = (median(l, t, gradient) + Int(row[x])) & max
          lt = t
          row[x] = UInt16(l)
        }
        left = Int(row[0])
        leftTop = left
      }
    }
  }
}

/// MSB-first bit fields over a byte range (zeros past the end).
struct BitWindow {
  private let bytes: [UInt8]
  private let end: Int
  private var bit: Int

  init(_ bytes: [UInt8], start: Int, end: Int) {
    self.bytes = bytes
    self.end = min(end, bytes.count)
    bit = start * 8
  }

  mutating func read(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n {
      let byte = bit >> 3
      let b = byte < end ? Int(bytes[byte]) >> (7 - (bit & 7)) & 1 : 0
      v = v << 1 | b
      bit += 1
    }
    return v
  }
}
