// OWNER: NAT-09
//
// VC-3 (DNxHD and DNxHR; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"), written
// from SMPTE ST 2019-1: intra-only DCT coding of 4:2:2 or 4:4:4 (Y'CbCr or RGB) pictures at 8, 10
// or 12 bits.
//
// Each frame (each field, for interlaced profiles) is a coding unit: a header naming the
// compression ID (which fixes the code tables and weights), size, depth and sampling, a table of
// macroblock row offsets, then rows of 16×16 macroblocks. A macroblock carries its quantizer
// scale and 8 or 12 DCT blocks; DC values are coded as size categories and differences per
// component along the row, AC values as indices into a level/flags table with optional escape
// bits and run codes. Dequantization multiplies by scale × weight with a depth-dependent bias and
// shift.

import Foundation

final class Vc3Codec: FrameCodec {
  private struct Profile {
    let id: Int
    let width: Int
    let height: Int
    let unitSize: Int
    let flags: Int
    let indexBits: Int
    let depth: Int
    let endOfBlock: Int
    let lumaWeights: [UInt8]
    let chromaWeights: [UInt8]
    let dc: VideoVlc
    let ac: VideoVlc
    let acInfo: [UInt8]
    let run: VideoVlc
    let runs: [UInt8]
  }

  private var profile: Profile?
  private var frame = DecodedFrame(layout: .gray, width: 0, height: 0)
  private static let zigzag: [Int] = {
    var order: [Int] = []
    for d in 0..<15 {
      let range = Array(max(0, d - 7)...min(d, 7))
      for i in (d & 1 == 0 ? range.reversed() : range) { order.append(i * 8 + (d - i)) }
    }
    return order
  }()

  init?(_ config: ClassicVideoConfig) {}

  func resetCodec() {}

  private static func makeProfile(_ id: Int) -> Profile? {
    guard let row = ClassicVideoTables.vc3Profiles.first(where: { $0.0 == id }) else { return nil }
    let dcCodes = ClassicVideoTables.vc3DcCodes(row.10), dcBits = ClassicVideoTables.vc3DcBits(row.10)
    let acCodes = ClassicVideoTables.vc3AcCodes(row.11), acBits = ClassicVideoTables.vc3AcBits(row.11)
    let runCodes = ClassicVideoTables.vc3RunCodes(row.12), runBits = ClassicVideoTables.vc3RunBits(row.12)
    return Profile(
      id: id, width: row.1, height: row.2, unitSize: row.3, flags: row.4, indexBits: row.5, depth: row.6,
      endOfBlock: row.7, lumaWeights: ClassicVideoTables.vc3LumaWeight(row.8),
      chromaWeights: row.9 < 0 ? ClassicVideoTables.vc3LumaWeight(-row.9) : ClassicVideoTables.vc3ChromaWeight(row.9),
      dc: VideoVlc(codes: dcCodes.map { UInt32($0) }, lengths: dcBits, rootBits: 7),
      ac: VideoVlc(codes: acCodes.map { UInt32($0) }, lengths: acBits, rootBits: 9),
      acInfo: ClassicVideoTables.vc3AcInfo(row.11),
      run: VideoVlc(codes: runCodes.map { UInt32($0) }, lengths: runBits, rootBits: 9),
      runs: ClassicVideoTables.vc3Run(row.13))
  }

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet)
    guard let first = header(b, 0) else { return nil }
    var out = DecodedFrame.blank(first.layout, width: first.width, height: first.height, depth: first.depth)
    guard decodeUnit(b, 0, first, &out) else { return nil }
    if first.interlaced, let p = profile {
      // The second field follows in its own coding unit.
      let next = p.unitSize > 0 ? p.unitSize : b.count / 2
      if next < b.count, let second = header(b, next), second.depth == first.depth {
        _ = decodeUnit(b, next, second, &out)
      }
      out.fieldOrder = first.field == 0 ? .topFirst : .bottomFirst
    }
    if first.aspect.0 != first.aspect.1 { out.pixelAspect = first.aspect }
    return out
  }

  private struct Header {
    let width: Int
    let height: Int
    let depth: Int
    let layout: DecodedFrame.Layout
    let interlaced: Bool
    let field: Int
    let adaptiveInterlace: Bool
    let mbRows: Int
    let rowOffsets: [Int]
    let dataStart: Int
    let aspect: (Int, Int)
    let fourFourFour: Bool
  }

  private func header(_ b: [UInt8], _ at: Int) -> Header? {
    guard b.count - at >= 0x280 else { return nil }
    func u16(_ o: Int) -> Int { Int(b[at + o]) << 8 | Int(b[at + o + 1]) }
    func u32(_ o: Int) -> Int { u16(o) << 16 | u16(o + 2) }
    // The prefix: 00 00 02 80 01 (4:2:2) or 02 (4:4:4), or the newer form with a variable header size.
    var dataStart = 0x280
    let p0 = b[at], p1 = b[at + 1], p4 = b[at + 4]
    if p0 == 0, p1 == 0, b[at + 2] == 2, b[at + 3] == 0x80, p4 == 1 || p4 == 2 {
      dataStart = 0x280
    } else if p0 == 0, p1 == 0, p4 == 3 {
      dataStart = u16(2)
      guard dataStart >= 0x280, dataStart <= 0x2170, dataStart & 3 == 0 else { return nil }
    } else {
      return nil
    }
    let interlaced = b[at + 5] & 2 != 0
    let field = Int(b[at + 5] & 1)
    let adaptive = (b[at + 6] >> 5) & 1 != 0
    var height = u16(0x18)
    var width = u16(0x1A)
    let depth: Int
    switch b[at + 0x21] >> 5 {
    case 1: depth = 8
    case 2: depth = 10
    case 3: depth = 12
    default: return nil
    }
    let id = u32(0x28)
    if profile?.id != id { profile = Self.makeProfile(id) }
    guard let p = profile, p.depth == 0 || p.depth == depth else { return nil }
    let act = b[at + 0x2C] & 1 != 0
    let fourFourFour = (b[at + 0x2C] >> 6) & 1 != 0
    guard !(fourFourFour && depth == 8) else { return nil }
    var aspect = (1, 1)
    if p.width != 0, width != p.width {
      // Horizontally subsampled profiles (1440 of 1920, 960 of 1280) are shown full width.
      aspect = (p.width, width)
      width = p.width
    }
    let mbRows = u16(0x16C)
    if interlaced, (height + 15) >> 4 == mbRows { height <<= 1 }
    guard width > 0, height > 0, width <= 8192, height <= 8192, mbRows > 0,
          dataStart > 0x280 || mbRows <= 68, (mbRows << (interlaced ? 1 : 0)) <= (height + 15) >> 4 else { return nil }
    guard b.count - at >= dataStart else { return nil }
    var offsets: [Int] = []
    for i in 0..<mbRows {
      let o = u32(0x170 + 4 * i)
      guard o <= b.count - at - dataStart else { return nil }
      offsets.append(o)
    }
    let layout: DecodedFrame.Layout = fourFourFour ? (act ? .yuv(shiftX: 0, shiftY: 0) : .gbr) : .yuv(shiftX: 1, shiftY: 0)
    return Header(width: width, height: height, depth: depth, layout: layout, interlaced: interlaced, field: field,
                  adaptiveInterlace: adaptive, mbRows: mbRows, rowOffsets: offsets, dataStart: at + dataStart,
                  aspect: aspect, fourFourFour: fourFourFour)
  }

  /// Decodes one coding unit's rows into [out] (a field writes every other line).
  private func decodeUnit(_ b: [UInt8], _ at: Int, _ h: Header, _ out: inout DecodedFrame) -> Bool {
    guard let p = profile else { return false }
    let blocks = h.fourFourFour ? 12 : 8
    // Escape index bits, bias and shift of the dequantization, DC shift.
    // 4:4:4 profiles, and the 10-bit 4:2:2 HQX profile, use the wide-range dequantization.
    let wide = h.fourFourFour || (p.id == 1271 && h.depth == 10)
    let (indexBits, bias, shift, dcShift): (Int, Int, Int, Int) = switch (h.depth, wide) {
    case (8, _): (4, 32, 6, 0)
    case (10, false): (6, 8, 4, 0)
    case (10, true): (6, 32, 6, 0)
    case (12, false): (6, 8, 4, 2)
    default: (6, 32, 4, 2)
    }
    let maxValue = Int32((1 << h.depth) - 1)
    let mbColumns = (h.width + 15) >> 4
    var padded = b + [UInt8](repeating: 0, count: videoBitPadding)
    _ = padded.count
    var ok = true
    padded.withUnsafeMutableBufferPointer { buf in
      var coefficients = [Int32](repeating: 0, count: blocks * 64)
      var pixels = [Int32](repeating: 0, count: 64)
      var lumaScale = [Int](repeating: 0, count: 64), chromaScale = [Int](repeating: 0, count: 64)
      for row in 0..<h.mbRows {
        let start = h.dataStart + h.rowOffsets[row]
        guard start <= b.count else { ok = false; return }
        var r = VideoBitReader(buf.baseAddress! + start, count: b.count - start)
        var lastDc = [Int](repeating: 1 << (h.depth + 2), count: 3)
        var lastScale = -1
        for column in 0..<mbColumns {
          var macroblockInterlaced = false
          let scale: Int
          if h.adaptiveInterlace {
            macroblockInterlaced = r.bit() == 1
            scale = r.read(10)
          } else {
            scale = r.read(11)
          }
          _ = r.bit() // adaptive colour transform flag
          if scale != lastScale {
            for i in 0..<64 {
              lumaScale[i] = scale * Int(p.lumaWeights[i])
              chromaScale[i] = scale * Int(p.chromaWeights[i])
            }
            lastScale = scale
          }
          for i in 0..<coefficients.count { coefficients[i] = 0 }
          for n in 0..<blocks {
            let component = h.fourFourFour ? (n >> 1) % 3 : (n & 2 != 0 ? 1 + (n & 1) : 0)
            let scales = component == 0 ? lumaScale : chromaScale
            let weights = component == 0 ? p.lumaWeights : p.chromaWeights
            let size = r.vlc(p.dc)
            guard size >= 0 else { ok = false; return }
            if size > 0 {
              var v = r.read(size)
              if v < 1 << (size - 1) { v -= (1 << size) - 1 }
              lastDc[component] += v << dcShift
            }
            coefficients[n * 64] = Int32(truncatingIfNeeded: lastDc[component])
            var i = 0
            while true {
              let index = r.vlc(p.ac)
              guard index >= 0 else { ok = false; return }
              if index == p.endOfBlock { break }
              var level = Int(p.acInfo[2 * index])
              let flags = p.acInfo[2 * index + 1]
              let negative = r.bit() == 1
              if flags & 1 != 0 { level += r.read(indexBits) << 7 }
              if flags & 2 != 0 {
                let runIndex = r.vlc(p.run)
                guard runIndex >= 0 else { ok = false; return }
                i += Int(p.runs[runIndex])
              }
              i += 1
              guard i <= 63, r.bitsLeft >= 0 else { ok = false; return }
              level = level * scales[i] + (scales[i] >> 1)
              if bias < 32 || Int(weights[i]) != bias { level += bias }
              level >>= shift
              coefficients[n * 64 + Self.zigzag[i]] = Int32(negative ? -level : level)
            }
          }
          // Placement: 16×16 luma, chroma 8×16 (4:2:2) or 16×16 (4:4:4).
          let fieldStep = h.interlaced ? 2 : 1
          let fieldOffset = h.interlaced ? h.field : 0
          let lineStep = fieldStep * (macroblockInterlaced ? 2 : 1)
          let lowerOffset = macroblockInterlaced ? fieldStep : 8 * fieldStep
          let topLine = row * 16 * fieldStep + fieldOffset
          func place(_ n: Int, plane: Int, x: Int, lower: Bool) {
            coefficients.withUnsafeBufferPointer { c in
              pixels.withUnsafeMutableBufferPointer { o in ClassicIdct.inverse8x8(c.baseAddress! + n * 64, o.baseAddress!) }
            }
            let w = out.planeWidth(plane), height = out.planeHeight(plane)
            let y0 = topLine + (lower ? lowerOffset : 0)
            for yy in 0..<8 {
              let y = y0 + yy * lineStep
              guard y < height else { break }
              for xx in 0..<8 where x + xx < w {
                let v = min(max(pixels[yy * 8 + xx], 0), maxValue)
                if h.depth > 8 { out.planes16[plane][y * w + x + xx] = UInt16(v) } else { out.planes8[plane][y * w + x + xx] = UInt8(v) }
              }
            }
          }
          let lx = column * 16
          if h.fourFourFour {
            place(0, plane: 0, x: lx, lower: false); place(1, plane: 0, x: lx + 8, lower: false)
            place(6, plane: 0, x: lx, lower: true); place(7, plane: 0, x: lx + 8, lower: true)
            place(2, plane: 1, x: lx, lower: false); place(3, plane: 1, x: lx + 8, lower: false)
            place(8, plane: 1, x: lx, lower: true); place(9, plane: 1, x: lx + 8, lower: true)
            place(4, plane: 2, x: lx, lower: false); place(5, plane: 2, x: lx + 8, lower: false)
            place(10, plane: 2, x: lx, lower: true); place(11, plane: 2, x: lx + 8, lower: true)
          } else {
            place(0, plane: 0, x: lx, lower: false); place(1, plane: 0, x: lx + 8, lower: false)
            place(4, plane: 0, x: lx, lower: true); place(5, plane: 0, x: lx + 8, lower: true)
            let cx = column * 8
            place(2, plane: 1, x: cx, lower: false); place(6, plane: 1, x: cx, lower: true)
            place(3, plane: 2, x: cx, lower: false); place(7, plane: 2, x: cx, lower: true)
          }
        }
      }
    }
    return ok
  }
}
