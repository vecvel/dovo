// OWNER: NAT-09
//
// Ut Video (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"): lossless intra frames
// of 8-bit 4:2:0 / 4:2:2 / 4:4:4 Y'CbCr or RGB(A) (green-difference planes), 10-bit "pro" streams
// and the "pack" streams with fixed-width bit groups.
//
// Each plane carries its own code lengths (256 or 1024 bytes; 0 marks the one symbol every sample
// equals, 255 an unused symbol) and is cut into horizontal slices of whole rows with byte offsets.
// Codes are ordered longest first and, within a length, by descending symbol; the slice bits are
// little-endian 32-bit words read MSB first. A frame-wide predictor follows: none, left (rows
// continue the previous row's last sample), gradient (left + above − above-left) or median (of
// left, above and their gradient, running on from row to row); interlaced streams predict within
// each field.

import Foundation

final class UtVideoCodec: FrameCodec {
  private enum Kind { case gbr, gbra, yuv420, yuv422, yuv444 }

  private let width: Int
  private let height: Int
  private let kind: Kind
  private let planeCount: Int
  private let pro: Bool
  private let packed: Bool
  private var slices = 1
  private var interlaced = false

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    let tag = config.tag.uppercased()
    pro = tag.hasPrefix("UQ")
    packed = tag.hasPrefix("UM")
    switch tag.dropFirst(2) {
    case "RG": kind = .gbr
    case "RA": kind = .gbra
    case "Y0", "H0": kind = .yuv420
    case "Y2", "H2": kind = .yuv422
    case "Y4", "H4": kind = .yuv444
    default: return nil
    }
    planeCount = kind == .gbra ? 4 : 3
    if kind == .yuv420, width & 1 != 0 || height & 1 != 0 { return nil }
    if kind == .yuv422, width & 1 != 0 { return nil }
    let e = [UInt8](config.extra)
    if packed {
      guard e.count >= 16 else { return nil }
      slices = Int(e[9]) + 1
    } else if !pro {
      guard e.count >= 16 else { return nil }
      let flags = Bytes.u32le(e, 12)
      slices = (flags >> 24) + 1
      interlaced = flags & 0x800 != 0
    } else {
      guard e.count >= 8 else { return nil }
    }
  }

  func resetCodec() {}

  private func planeSize(_ p: Int) -> (Int, Int) {
    guard p == 1 || p == 2 else { return (width, height) }
    switch kind {
    case .yuv420: return (width >> 1, height >> 1)
    case .yuv422: return (width >> 1, height)
    default: return (width, height)
    }
  }

  private var layout: DecodedFrame.Layout {
    switch kind {
    case .gbr, .gbra: return .gbr
    case .yuv420: return .yuv(shiftX: 1, shiftY: 1)
    case .yuv422: return .yuv(shiftX: 1, shiftY: 0)
    case .yuv444: return .yuv(shiftX: 0, shiftY: 0)
    }
  }

  /// Rows of a plane's slices end on multiples of this (4:2:0 luma pairs rows; fields double it).
  private func rowMask(_ p: Int) -> Int {
    let lumaPairs = kind == .yuv420 && p == 0
    if interlaced { return ~(lumaPairs ? 3 : 1) }
    return ~(lumaPairs ? 1 : 0)
  }

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet)
    var planes: [[UInt16]] = (0..<planeCount).map { let (w, h) = planeSize($0); return [UInt16](repeating: 0, count: w * h) }
    let ok: Bool
    if packed {
      ok = decodePacked(b, &planes)
    } else if pro {
      ok = decodePro(b, &planes)
    } else {
      ok = decodeEight(b, &planes)
    }
    guard ok else { return nil }
    var f = DecodedFrame(layout: layout, width: width, height: height, depth: pro ? 10 : 8, hasAlpha: kind == .gbra)
    if kind == .gbr || kind == .gbra {
      // Red and blue are stored as differences from green.
      let mask: UInt16 = pro ? 0x3FF : 0xFF, half: UInt16 = pro ? 0x200 : 0x80
      for i in 0..<(width * height) {
        let g = planes[0][i]
        planes[1][i] = (planes[1][i] &+ g &- half) & mask
        planes[2][i] = (planes[2][i] &+ g &- half) & mask
      }
    }
    if pro { f.planes16 = planes } else { f.planes8 = planes.map { $0.map { UInt8(truncatingIfNeeded: $0) } } }
    return f
  }

  // MARK: Codes

  /// A decoding table from per-symbol lengths, or the fill symbol when one length is 0.
  private static func table(_ lengths: ArraySlice<UInt8>) -> (VideoVlc?, Int?)? {
    var entries: [(length: Int, symbol: Int)] = []
    for (i, l) in lengths.enumerated() {
      if l == 0 { return (nil, i) }
      if l == 255 { continue }
      guard l <= 32 else { return nil }
      entries.append((Int(l), i))
    }
    guard !entries.isEmpty else { return nil }
    entries.sort { $0.length != $1.length ? $0.length > $1.length : $0.symbol > $1.symbol }
    var codes = [UInt32](repeating: 0, count: lengths.count)
    var lens = [UInt8](repeating: 0, count: lengths.count)
    var next: UInt64 = 0
    for e in entries {
      guard next < (1 << 32) else { return nil }
      codes[e.symbol] = UInt32(truncatingIfNeeded: next >> UInt64(32 - e.length))
      lens[e.symbol] = UInt8(e.length)
      next += 1 << UInt64(32 - e.length)
    }
    return (VideoVlc(codes: codes, lengths: lens, rootBits: 11), nil)
  }

  /// Reads one plane's slices: [offsets] points at the slice end offsets, [data] after them.
  private func readPlane(_ b: [UInt8], offsets: Int, data: Int, lengths: ArraySlice<UInt8>, plane p: Int,
                         _ out: inout [UInt16], leftPredicted: Bool, depthMask: UInt16) -> Bool {
    let (w, h) = planeSize(p)
    let mask = rowMask(p)
    let start: UInt16 = depthMask == 0xFF ? 0x80 : 0x200
    guard let (table, fill) = Self.table(lengths) else { return false }
    var end = 0
    for s in 0..<slices {
      let first = end
      end = (h * (s + 1) / slices) & mask
      guard end <= h else { return false }
      if let fill {
        var prev = start
        for y in first..<end {
          for x in 0..<w {
            var v = UInt16(fill)
            if leftPredicted {
              prev = (prev &+ v) & depthMask
              v = prev
            }
            out[y * w + x] = v
          }
        }
        continue
      }
      guard let table else { return false }
      let sliceStart = s == 0 ? 0 : Bytes.u32le(b, offsets + 4 * (s - 1))
      let sliceEnd = Bytes.u32le(b, offsets + 4 * s)
      guard sliceEnd > sliceStart, data + sliceEnd <= b.count else { return false }
      let size = sliceEnd - sliceStart
      var swapped = [UInt8](repeating: 0, count: (size + 3) & ~3 + videoBitPadding)
      for i in 0..<((size + 3) / 4) {
        for k in 0..<4 where data + sliceStart + i * 4 + k < b.count {
          swapped[i * 4 + 3 - k] = b[data + sliceStart + i * 4 + k]
        }
      }
      swapped.withUnsafeBufferPointer { buf in
        var r = VideoBitReader(buf.baseAddress!, count: size)
        var prev = start
        for y in first..<end {
          let row = y * w
          for x in 0..<w {
            let v = r.bitsLeft > 0 ? UInt16(truncatingIfNeeded: max(0, r.vlc(table))) : 0
            if leftPredicted {
              prev = (prev &+ v) & depthMask
              out[row + x] = prev
            } else {
              out[row + x] = v
            }
          }
          prev = out[row + w - 1]
        }
      }
    }
    return true
  }

  private func decodeEight(_ b: [UInt8], _ planes: inout [[UInt16]]) -> Bool {
    var at = 0
    var starts: [Int] = []
    for _ in 0..<planeCount {
      guard at + 256 + 4 * slices <= b.count else { return false }
      starts.append(at)
      let last = Bytes.u32le(b, at + 256 + 4 * (slices - 1))
      at += 256 + 4 * slices + last
      guard at <= b.count else { return false }
    }
    guard at + 4 <= b.count else { return false }
    let predictor = Bytes.u32le(b, at) >> 8 & 3
    for p in 0..<planeCount {
      let s = starts[p]
      guard readPlane(b, offsets: s + 256, data: s + 256 + 4 * slices, lengths: b[s..<(s + 256)], plane: p,
                      &planes[p], leftPredicted: predictor == 1, depthMask: 0xFF) else { return false }
      let (w, h) = planeSize(p)
      let rowsMode = kind == .yuv420 && p == 0
      if predictor == 2 { restoreGradient(&planes[p], w, h, pairs: rowsMode) }
      if predictor == 3 { restoreMedian(&planes[p], w, h, pairs: rowsMode) }
    }
    return true
  }

  private func decodePro(_ b: [UInt8], _ planes: inout [[UInt16]]) -> Bool {
    guard b.count >= 4 else { return false }
    let info = Bytes.u32le(b, 0)
    slices = (info >> 16 & 0xFF) + 1
    let predictor = info >> 8 & 3
    var at = 4
    for p in 0..<planeCount {
      guard at + 4 * slices + 1024 <= b.count else { return false }
      let last = Bytes.u32le(b, at + 4 * (slices - 1))
      let data = at + 4 * slices
      guard data + last + 1024 <= b.count else { return false }
      let lengths = b[(data + last)..<(data + last + 1024)]
      guard readPlane(b, offsets: at, data: data, lengths: lengths, plane: p, &planes[p],
                      leftPredicted: predictor == 1, depthMask: 0x3FF) else { return false }
      at = data + last + 1024
    }
    return true
  }

  // MARK: Packed streams

  /// Groups of eight samples: a 3-bit width per group from the control stream (0: all zero), then
  /// eight values of width + 1 bits from the packed stream, both read LSB first; values are signed
  /// around zero. Gradient prediction follows.
  private func decodePacked(_ b: [UInt8], _ planes: inout [[UInt16]]) -> Bool {
    guard b.count >= 12, b[0] == 1 else { return false }
    let offset = Bytes.u32le(b, 4)
    guard offset + 8 + 4 <= b.count else { return false }
    var at = 8 + offset
    let controls = Bytes.u32le(b, at)
    at += 4
    guard controls <= offset else { return false }
    var packedStart = 8
    var controlStart = 8 + offset - controls
    var sizes: [[(packed: Int, control: Int)]] = Array(repeating: Array(repeating: (0, 0), count: slices), count: planeCount)
    for p in 0..<planeCount { for s in 0..<slices { guard at + 4 <= b.count else { return false }; sizes[p][s].packed = Bytes.u32le(b, at); at += 4 } }
    for p in 0..<planeCount { for s in 0..<slices { guard at + 4 <= b.count else { return false }; sizes[p][s].control = Bytes.u32le(b, at); at += 4 } }
    for p in 0..<planeCount {
      let (w, h) = planeSize(p)
      let mask = rowMask(p)
      var end = 0
      for s in 0..<slices {
        let first = end
        end = (h * (s + 1) / slices) & mask
        var packedBits = LsbBits(b, start: packedStart, count: sizes[p][s].packed)
        var controlBits = LsbBits(b, start: controlStart, count: sizes[p][s].control)
        packedStart += sizes[p][s].packed
        controlStart += sizes[p][s].control
        var i = first * w
        while i < end * w {
          let bits = controlBits.read(3)
          for k in 0..<8 where i + k < end * w {
            if bits == 0 {
              planes[p][i + k] = 0
            } else {
              var v = packedBits.read(bits + 1)
              let sign = 0x80 >> (8 - (bits + 1))
              v = (v - sign + ((~v & sign) << (8 - bits))) & 0xFF
              planes[p][i + k] = UInt16(v)
            }
          }
          if bits != 0, end * w - i < 8 { _ = packedBits.read((bits + 1) * (8 - (end * w - i))) }
          i += 8
        }
      }
      restoreGradient(&planes[p], w, h, pairs: kind == .yuv420 && p == 0)
    }
    return true
  }

  // MARK: Prediction

  private func sliceRows(_ h: Int, _ pairs: Bool) -> [(Int, Int)] {
    let mask = interlaced ? ~(pairs ? 3 : 1) : ~(pairs ? 1 : 0)
    return (0..<slices).map { s in
      let start = (s * h / slices) & mask, stop = ((s + 1) * h / slices) & mask
      return (start, stop - start)
    }
  }

  @inline(__always)
  private static func median(_ a: Int, _ b: Int, _ c: Int) -> Int { max(min(a, b), min(max(a, b), c)) }

  private func restoreMedian(_ plane: inout [UInt16], _ w: Int, _ h: Int, pairs: Bool) {
    let step = interlaced ? 2 : 1
    for (start, rows) in sliceRows(h, pairs) {
      let lines = rows / step
      guard lines > 0 else { continue }
      var a = 0, b = 0
      // First line (of each field): left prediction from 0x80; the second field continues it.
      var acc = 0
      for f in 0..<step {
        let row = (start + f) * w
        if f == 0 { plane[row] = UInt16((Int(plane[row]) + 0x80) & 0xFF) }
        if f == 0 { acc = 0 }
        for x in 0..<w {
          acc = (acc + Int(plane[row + x])) & 0xFF
          plane[row + x] = UInt16(acc)
        }
      }
      guard lines > 1 else { continue }
      func continuous(_ row: Int, _ above: Int) {
        var l = a, lt = b
        for x in 0..<w {
          let t = Int(plane[above + x])
          l = (Self.median(l, t, (l + t - lt) & 0xFF) + Int(plane[row + x])) & 0xFF
          lt = t
          plane[row + x] = UInt16(l)
        }
        a = l
        b = lt
      }
      for line in 1..<lines {
        let row = (start + line * step) * w, above = row - step * w
        if line == 1 {
          // The first sample is predicted from above, the rest by median.
          var c = Int(plane[above])
          plane[row] = UInt16((Int(plane[row]) + c) & 0xFF)
          a = Int(plane[row])
          b = a
          for x in 1..<w {
            b = Int(plane[above + x])
            plane[row + x] = UInt16((Int(plane[row + x]) + Self.median(a, b, (a + b - c) & 0xFF)) & 0xFF)
            c = b
            a = Int(plane[row + x])
          }
        } else {
          continuous(row, above)
        }
        if step == 2 { continuous(row + w, row - w) }
      }
    }
  }

  private func restoreGradient(_ plane: inout [UInt16], _ w: Int, _ h: Int, pairs: Bool) {
    let step = interlaced ? 2 : 1
    for (start, rows) in sliceRows(h, pairs) {
      let lines = rows / step
      guard lines > 0 else { continue }
      var acc = 0
      for f in 0..<step {
        let row = (start + f) * w
        if f == 0 {
          plane[row] = UInt16((Int(plane[row]) + 0x80) & 0xFF)
          acc = 0
        }
        for x in 0..<w {
          acc = (acc + Int(plane[row + x])) & 0xFF
          plane[row + x] = UInt16(acc)
        }
      }
      guard lines > 1 else { continue }
      for line in 1..<lines {
        let row = (start + line * step) * w, above = row - step * w
        plane[row] = UInt16((Int(plane[row]) + Int(plane[above])) & 0xFF)
        for x in 1..<w {
          let v = Int(plane[above + x]) - Int(plane[above + x - 1]) + Int(plane[row + x - 1]) + Int(plane[row + x])
          plane[row + x] = UInt16(v & 0xFF)
        }
        if step == 2 {
          // The second field's row: its first sample's left and top-left neighbours are the ends
          // of the first field's rows (this one and the one above).
          let r2 = row + w, a2 = row - w
          let first = Int(plane[a2]) - Int(plane[row - w - 1]) + Int(plane[row + w - 1]) + Int(plane[r2])
          plane[r2] = UInt16(first & 0xFF)
          for x in 1..<w {
            let v = Int(plane[a2 + x]) - Int(plane[a2 + x - 1]) + Int(plane[r2 + x - 1]) + Int(plane[r2 + x])
            plane[r2 + x] = UInt16(v & 0xFF)
          }
        }
      }
    }
  }
}

/// Reads bit fields LSB first from a byte range (past the end: zeros).
struct LsbBits {
  private let bytes: [UInt8]
  private let start: Int
  private let end: Int
  private var position = 0

  init(_ bytes: [UInt8], start: Int, count: Int) {
    self.bytes = bytes
    self.start = start
    end = min(bytes.count, start + max(0, count))
  }

  mutating func read(_ n: Int) -> Int {
    var v = 0
    for k in 0..<n {
      let byte = start + (position >> 3)
      if byte < end, bytes[byte] >> UInt8(position & 7) & 1 != 0 { v |= 1 << k }
      position += 1
    }
    return v
  }
}
