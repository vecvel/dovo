// OWNER: NAT-09
//
// Indeo 3 ('IV31', 'IV32'; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"): 4:1:0
// pictures of 7-bit samples, coded by recursive binary splitting of each plane into cells (with
// vertical strips of 160 or 40 samples). A cell is intra or motion-compensated from the other of
// two frame buffers, then refined by vector quantization: rows of 4×4 blocks (or 4×8 and 8×8 with
// interpolated lines) get two-pixel deltas from one of 24 tables, pairs of them coded jointly
// ("quads"), and run codes repeat or skip lines and blocks. Bit-coded tree decisions and
// byte-coded cell data are interleaved in one stream. Pixels are processed four or eight at a
// time in words masked to 7 bits; output doubles them to 8 bits.

import Foundation

final class Indeo3Codec: FrameCodec {
  private struct Plane {
    var buffers: [UnsafeMutablePointer<UInt8>]
    let pitch: Int
    let width: Int
    let height: Int
    /// Row 0 of buffer [i] (a line of 64s sits above it for intra prediction).
    func pixels(_ i: Int) -> UnsafeMutablePointer<UInt8> { buffers[i] + pitch }
  }

  private struct Cell {
    var x = 0, y = 0, width = 0, height = 0
    var vqTree = false
    var vector: (y: Int, x: Int)?
  }

  private var planes: [Plane] = []
  private var width = 0
  private var height = 0
  private var selected = 0
  private var cbOffset = 0
  private var altQuant: [UInt8] = []

  // Bit and byte stream state of the plane being decoded.
  private var bits = VideoBitReader(UnsafePointer(bitPattern: 1)!, count: 0)
  private var data: UnsafePointer<UInt8> = UnsafePointer(bitPattern: 1)!
  private var dataStart = 0
  private var dataEnd = 0
  private var nextData = 0
  private var pendingSkip = 0
  private var needResync = false
  private var vectors: [(y: Int, x: Int)] = []

  private static let requant: [[UInt8]] = {
    let offsets = [1, 1, 2, -3, -3, 3, 4, 4], deltas = [0, 1, 0, 4, 4, 1, 0, 1]
    var t = [[UInt8]](repeating: [UInt8](repeating: 0, count: 128), count: 8)
    for i in 0..<8 {
      let step = i + 2
      for j in 0..<128 {
        let v: Int = (j + offsets[i]) / step * step + deltas[i]
        t[i][j] = UInt8(truncatingIfNeeded: v)
      }
    }
    t[0][127] = 126
    t[1][119] = 118; t[1][120] = 118
    t[2][126] = 124; t[2][127] = 124
    t[6][124] = 120; t[6][125] = 120; t[6][126] = 120; t[6][127] = 120
    t[1][7] = 10
    t[4][8] = 10
    return t
  }()

  init?(_ config: ClassicVideoConfig) {
    guard allocate(config.width, config.height) else { return nil }
  }

  deinit { release() }

  private func release() {
    for p in planes { for b in p.buffers { b.deallocate() } }
    planes = []
  }

  private func allocate(_ w: Int, _ h: Int) -> Bool {
    let lw = (w + 1) & ~1, lh = (h + 1) & ~1
    guard lw >= 16, lw <= 640, lh >= 16, lh <= 480 else { return false }
    release()
    width = lw
    height = lh
    let cw = ((lw >> 2) + 3) & ~3, ch = ((lh >> 2) + 3) & ~3
    for p in 0..<3 {
      let pw = p == 0 ? lw : cw, ph = p == 0 ? lh : ch
      let pitch = (pw + 15) & ~15
      // Room for the prediction line, and for 8-byte accesses past the last row.
      let size = pitch * (ph + 1) + 64
      let buffers = (0..<2).map { _ -> UnsafeMutablePointer<UInt8> in
        let b = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        b.initialize(repeating: 0, count: size)
        b.update(repeating: 0x40, count: pitch)
        return b
      }
      planes.append(Plane(buffers: buffers, pitch: pitch, width: pw, height: ph))
    }
    return true
  }

  func resetCodec() {}

  // MARK: Frames

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet) + [UInt8](repeating: 0, count: 16)
    let size = packet.count
    guard size >= 48 else { return nil }
    let frameNumber = UInt32(Bytes.u32le(b, 0)), word2 = UInt32(Bytes.u32le(b, 4))
    let checksum = UInt32(Bytes.u32le(b, 8)), dataSize = UInt32(Bytes.u32le(b, 12))
    guard frameNumber ^ word2 ^ dataSize ^ 0x4652_4D48 == checksum else { return nil }
    let header = 16
    guard Bytes.u16le(b, header) == 32 else { return nil }
    let flags = Bytes.u16le(b, header + 2)
    var payload = (Bytes.u32le(b, header + 4) + 7) >> 3
    cbOffset = Int(b[header + 8])
    // Sync frames carry nothing.
    if payload == 16 { return nil }
    payload = min(payload, size - 16)
    let h = Bytes.u16le(b, header + 12), w = Bytes.u16le(b, header + 14)
    if w != width || h != height {
      guard w & 3 == 0, h & 3 == 0, allocate(w, h) else { return nil }
    }
    let offsets = [Bytes.u32le(b, header + 16), Bytes.u32le(b, header + 20), Bytes.u32le(b, header + 24)] // Y, V, U
    var ends = [payload, payload, payload]
    for j in 0..<3 {
      for i in stride(from: 2, through: 0, by: -1) where offsets[i] < ends[j] && offsets[i] > offsets[j] { ends[j] = offsets[i] }
    }
    let sizes = (0..<3).map { ends[$0] - offsets[$0] }
    guard offsets.max()! < payload - 16, offsets.min()! >= 32 + 16, sizes.min()! > 0 else { return nil }
    altQuant = Array(b[(header + 32)..<(header + 48)])
    // 8-bit samples and half-pel vectors are not part of the streams in use.
    guard flags & 2 == 0, flags & 0x30 == 0 else { return nil }
    selected = (flags >> 9) & 1
    let ok: Bool = b.withUnsafeBufferPointer { buf in
      let base = buf.baseAddress! + header
      return decodePlane(0, base + offsets[0], sizes[0], strip: 40)
        && decodePlane(1, base + offsets[2], sizes[2], strip: 10)
        && decodePlane(2, base + offsets[1], sizes[1], strip: 10)
    }
    guard ok else { return nil }
    var f = DecodedFrame.blank(.yuv(shiftX: 2, shiftY: 2), width: width, height: height)
    for p in 0..<3 {
      let plane = planes[p], src = plane.pixels(selected)
      let w = min(f.planeWidth(p), plane.width), rows = min(f.planeHeight(p), plane.height)
      let outW = f.planeWidth(p)
      for y in 0..<rows { for x in 0..<w { f.planes8[p][y * outW + x] = (src[y * plane.pitch + x] & 0x7F) << 1 } }
    }
    return f
  }

  // MARK: Cell tree

  private func decodePlane(_ p: Int, _ start: UnsafePointer<UInt8>, _ size: Int, strip: Int) -> Bool {
    guard size >= 4 else { return false }
    let count = Int(start[0]) | Int(start[1]) << 8 | Int(start[2]) << 16 | Int(start[3]) << 24
    guard count <= 256, count * 2 <= size - 4 else { return false }
    vectors = (0..<count).map { (Int(Int8(bitPattern: start[4 + 2 * $0])), Int(Int8(bitPattern: start[5 + 2 * $0]))) }
    let treeStart = 4 + count * 2
    data = start
    dataEnd = size
    bits = VideoBitReader(start + treeStart, count: size - treeStart)
    dataStart = treeStart
    pendingSkip = 0
    needResync = false
    var cell = Cell()
    cell.width = planes[p].width >> 2
    cell.height = planes[p].height >> 2
    return parse(p, 2, &cell, depth: 20, strip: strip)
  }

  private func resync() {
    if needResync, bits.position & 7 == 0 {
      bits.skip(pendingSkip)
      pendingSkip = 0
      needResync = false
    }
  }

  private func advance(_ n: Int) {
    pendingSkip += n
    needResync = true
  }

  /// The byte position where cell data continues.
  private func syncData() {
    if !needResync { nextData = dataStart + ((bits.position + 7) >> 3) }
  }

  private static func half(_ size: Int) -> Int { size > 2 ? ((size + 2) >> 2) << 1 : 1 }

  private func parse(_ p: Int, _ code: Int, _ parent: inout Cell, depth: Int, strip: Int) -> Bool {
    guard depth > 0 else { return false }
    var cell = parent
    if code == 0 {
      cell.height = Self.half(parent.height)
      parent.y += cell.height
      parent.height -= cell.height
      guard parent.height > 0, cell.height > 0 else { return false }
    } else if code == 1 {
      if cell.width > strip {
        cell.width = (cell.width <= strip << 1 ? 1 : 2) * strip
      } else {
        cell.width = Self.half(parent.width)
      }
      parent.x += cell.width
      parent.width -= cell.width
      guard parent.width > 0, cell.width > 0 else { return false }
    }
    let plane = planes[p]
    func cellFits() -> Bool { cell.x + cell.width <= plane.width >> 2 && cell.y + cell.height <= plane.height >> 2 }
    while bits.bitsLeft >= 2 {
      resync()
      let next = bits.read(2)
      switch next {
      case 0, 1:
        guard parse(p, next, &cell, depth: depth - 1, strip: strip) else { return false }
      case 2:
        if !cell.vqTree {
          cell.vector = nil
          cell.vqTree = true
        } else {
          resync()
          let null = bits.read(2)
          guard null < 2, cellFits(), cell.vector != nil else { return false }
          return copyCell(p, cell)
        }
      default:
        if !cell.vqTree {
          syncData()
          guard nextData < dataEnd else { return false }
          let index = Int(data[nextData])
          nextData += 1
          guard index < vectors.count else { return false }
          cell.vector = vectors[index]
          cell.vqTree = true
          advance(8)
        } else {
          syncData()
          guard cellFits(), let used = decodeCell(p, cell) else { return false }
          advance(used << 3)
          nextData += used
          return true
        }
      }
    }
    return false
  }

  // MARK: Pixels

  private func copyCell(_ p: Int, _ cell: Cell) -> Bool {
    let plane = planes[p]
    let v = cell.vector ?? (0, 0)
    guard (cell.y << 2) + v.y >= -1, (cell.x << 2) + v.x >= 0,
          ((cell.y + cell.height) << 2) + v.y <= plane.height, ((cell.x + cell.width) << 2) + v.x <= plane.width else { return false }
    let dst = plane.pixels(selected) + (cell.y << 2) * plane.pitch + (cell.x << 2)
    let src = plane.pixels(selected ^ 1) + ((cell.y << 2) + v.y) * plane.pitch + (cell.x << 2) + v.x
    for row in 0..<(cell.height << 2) { (dst + row * plane.pitch).update(from: src + row * plane.pitch, count: cell.width << 2) }
    return true
  }

  @inline(__always) private static func load16(_ p: UnsafeMutablePointer<UInt8>) -> UInt16 { UInt16(p[0]) | UInt16(p[1]) << 8 }
  @inline(__always) private static func store16(_ p: UnsafeMutablePointer<UInt8>, _ v: UInt16) {
    p[0] = UInt8(truncatingIfNeeded: v); p[1] = UInt8(truncatingIfNeeded: v >> 8)
  }
  @inline(__always) private static func load32(_ p: UnsafeMutablePointer<UInt8>) -> UInt32 {
    UInt32(load16(p)) | UInt32(load16(p + 2)) << 16
  }
  @inline(__always) private static func store32(_ p: UnsafeMutablePointer<UInt8>, _ v: UInt32) {
    store16(p, UInt16(truncatingIfNeeded: v)); store16(p + 2, UInt16(truncatingIfNeeded: v >> 16))
  }
  @inline(__always) private static func load64(_ p: UnsafeMutablePointer<UInt8>) -> UInt64 {
    UInt64(load32(p)) | UInt64(load32(p + 4)) << 32
  }
  @inline(__always) private static func store64(_ p: UnsafeMutablePointer<UInt8>, _ v: UInt64) {
    store32(p, UInt32(truncatingIfNeeded: v)); store32(p + 4, UInt32(truncatingIfNeeded: v >> 32))
  }
  /// Even samples doubled: ABCD → AACC.
  @inline(__always) private static func doubled32(_ a: UInt32) -> UInt32 { let x = a & 0x00FF_00FF; return x | x << 8 }
  @inline(__always) private static func doubled64(_ a: UInt64) -> UInt64 { let x = a & 0x00FF_00FF_00FF_00FF; return x | x << 8 }
  @inline(__always) private static func average32(_ a: UInt32, _ b: UInt32) -> UInt32 { ((a &+ b) >> 1) & 0x7F7F_7F7F }
  @inline(__always) private static func average64(_ a: UInt64, _ b: UInt64) -> UInt64 { ((a &+ b) >> 1) & 0x7F7F_7F7F_7F7F_7F7F }

  /// Decodes one VQ cell from the byte data; the bytes used, or nil.
  private func decodeCell(_ p: Int, _ cell: Cell) -> Int? {
    let plane = planes[p]
    guard nextData < dataEnd else { return nil }
    var at = nextData
    let code = Int(data[at])
    at += 1
    let mode = code >> 4
    var vq = code & 0xF
    let offset = (cell.y << 2) * plane.pitch + (cell.x << 2)
    let block = plane.pixels(selected) + offset
    var ref: UnsafeMutablePointer<UInt8>?
    if cell.vector == nil {
      ref = block - plane.pitch
    } else if mode >= 10 {
      guard copyCell(p, cell) else { return nil }
    } else {
      let v = cell.vector!
      guard (cell.y << 2) + v.y >= -1, (cell.x << 2) + v.x >= 0,
            ((cell.y + cell.height) << 2) + v.y <= plane.height, ((cell.x + cell.width) << 2) + v.x <= plane.width else { return nil }
      ref = plane.pixels(selected ^ 1) + offset + v.y * plane.pitch + v.x
    }
    let primary: Int, secondary: Int
    if mode == 1 || mode == 4 {
      let q = Int(altQuant[vq])
      primary = (q >> 4) + cbOffset
      secondary = (q & 0xF) + cbOffset
    } else {
      vq += cbOffset
      primary = vq
      secondary = vq
    }
    guard primary < 24, secondary < 24 else { return nil }
    if vq >= 8, let ref {
      // Requantize the prediction row so deltas cannot overflow.
      let table = Self.requant[vq & 7]
      for x in 0..<(cell.width << 2) { ref[x] = table[Int(ref[x] & 127)] }
    }
    let tables = [secondary, primary]
    let swaps = [secondary >= 16, primary >= 16]
    var ok = true
    switch mode {
    case 0, 1, 3, 4:
      guard !(mode >= 3 && cell.vector != nil), let ref else { return nil }
      ok = cellData(cell, block, ref, plane.pitch, hZoom: 0, vZoom: mode >= 3 ? 1 : 0, mode: mode, tables, swaps, &at)
    case 10, 11:
      if mode == 10, cell.vector == nil, let ref {
        ok = cellData(cell, block, ref, plane.pitch, hZoom: 1, vZoom: 1, mode: mode, tables, swaps, &at)
      } else {
        guard !(mode == 11 && cell.vector == nil) else { return nil }
        ok = cellData(cell, block, block, plane.pitch, hZoom: mode == 10 ? 1 : 0, vZoom: 1, mode: mode, tables, swaps, &at)
      }
    default:
      return nil
    }
    return ok ? at - nextData : nil
  }

  private func cellData(_ cell: Cell, _ start: UnsafeMutablePointer<UInt8>, _ refStart: UnsafeMutablePointer<UInt8>, _ row: Int,
                        hZoom: Int, vZoom: Int, mode: Int, _ tables: [Int], _ swaps: [Bool], _ at: inout Int) -> Bool {
    guard cell.height & vZoom == 0, cell.width & hZoom == 0 else { return false }
    let blockRow = (row << (2 + vZoom)) - (cell.width << 2)
    let lineOffset = vZoom == 1 ? row : 0
    let inter = cell.vector != nil
    let intra8 = mode == 10 && !inter
    var block = start, refBlock = refStart
    var runBlocks = 0
    var skip = false
    var firstRow = true
    var y = 0
    while y < cell.height {
      var x = 0
      while x < cell.width {
        var ref = refBlock, dst = block
        if runBlocks > 0 {
          if mode <= 4 {
            if inter || !skip { for l in 0..<(4 << vZoom) { (dst + l * row).update(from: ref + l * row, count: 4) } }
          } else if intra8 {
            var v = Self.load64(ref)
            if firstRow {
              v = Self.doubled64(v)
              for l in 1..<8 { Self.store64(dst + l * row, v) }
              Self.store64(dst, Self.average64(Self.load64(ref), Self.load64(dst + row)))
            } else {
              for l in 0..<8 { Self.store64(dst + l * row, v) }
            }
          }
          runBlocks -= 1
        } else {
          var line = 0
          while line < 4 {
            var lines = 1
            let top = firstRow && line == 0
            let t = mode <= 4 ? tables[line & 1] : tables[1]
            let dyads = ClassicVideoTables.indeo3TableSizes[t], base = ClassicVideoTables.indeo3TableStarts[t]
            guard at < dataEnd else { return false }
            var code = Int(data[at])
            at += 1
            if code < 248 {
              var d1: Int, d2: Int
              if code < dyads {
                guard at < dataEnd else { return false }
                d1 = Int(data[at])
                at += 1
                d2 = code
                guard d1 < dyads, d1 < 248 else { return false }
              } else {
                code -= dyads
                let quad = ClassicVideoTables.indeo3QuadBases[t]
                d1 = code / quad
                d2 = code % quad
                if swaps[line & 1] { swap(&d1, &d2) }
              }
              guard d1 < dyads, d2 < dyads else { return false }
              let deltas = ClassicVideoTables.indeo3Deltas, doubled = ClassicVideoTables.indeo3DoubledDeltas
              if mode <= 4 {
                Self.store16(dst + lineOffset, (Self.load16(ref) &+ deltas[base + d1]) & 0x7F7F)
                Self.store16(dst + lineOffset + 2, (Self.load16(ref + 2) &+ deltas[base + d2]) & 0x7F7F)
                if mode >= 3 {
                  if top && cell.y == 0 {
                    Self.store32(dst, Self.load32(dst + row))
                  } else {
                    Self.store32(dst, Self.average32(Self.load32(ref), Self.load32(dst + row)))
                  }
                }
              } else if intra8 {
                let a = top ? Self.doubled32(Self.load32(ref)) : Self.load32(ref)
                let b = top ? Self.doubled32(Self.load32(ref + 4)) : Self.load32(ref + 4)
                Self.store32(dst + row, (a &+ doubled[base + d1]) & 0x7F7F_7F7F)
                Self.store32(dst + row + 4, (b &+ doubled[base + d2]) & 0x7F7F_7F7F)
                if top && cell.y == 0 {
                  Self.store64(dst, Self.load64(dst + row))
                } else {
                  Self.store64(dst, Self.average64(Self.load64(ref), Self.load64(dst + row)))
                }
              } else if mode == 10 {
                for o in [0, row] {
                  Self.store32(dst + o, (Self.load32(dst + o) &+ doubled[base + d1]) & 0x7F7F_7F7F)
                  Self.store32(dst + o + 4, (Self.load32(dst + o + 4) &+ doubled[base + d2]) & 0x7F7F_7F7F)
                }
              } else {
                for o in [0, row] {
                  Self.store16(dst + o, (Self.load16(dst + o) &+ deltas[base + d1]) & 0x7F7F)
                  Self.store16(dst + o + 2, (Self.load16(dst + o + 2) &+ deltas[base + d2]) & 0x7F7F)
                }
              }
            } else {
              func copyLines(_ n: Int) {
                if mode <= 4 {
                  for l in 0..<(n << vZoom) { (dst + l * row).update(from: ref + l * row, count: 4) }
                } else if intra8 {
                  var v = Self.load64(ref)
                  if top {
                    v = Self.doubled64(v)
                    for l in 1..<(n << 1) { Self.store64(dst + l * row, v) }
                    Self.store64(dst, Self.average64(Self.load64(ref), Self.load64(dst + row)))
                  } else {
                    for l in 0..<(n << 1) { Self.store64(dst + l * row, v) }
                  }
                }
              }
              switch code {
              case 252, 253, 254, 255:
                if code == 252 {
                  skip = false
                  runBlocks = 1
                  code = 253
                }
                lines = 257 - code - line
                guard lines > 0 else { return false }
                copyLines(lines)
              case 251:
                guard at < dataEnd else { return false }
                let c = Int(data[at])
                at += 1
                runBlocks = (c & 0x1F) - 1
                guard c < 64, runBlocks >= 0 else { return false }
                skip = c & 0x20 != 0
                lines = 4 - line
                if mode >= 10 || inter || !skip { copyLines(lines) }
              case 249, 250:
                if code == 249 {
                  skip = true
                  runBlocks = 1
                }
                guard line == 0 else { return false }
                lines = 4
                if inter { copyLines(lines) }
              default:
                return false
              }
            }
            line += lines
            ref += row * (lines << vZoom)
            dst += row * (lines << vZoom)
          }
        }
        block += 4 << hZoom
        refBlock += 4 << hZoom
        x += 1 + hZoom
      }
      refBlock += blockRow
      block += blockRow
      firstRow = false
      y += 1 + vZoom
    }
    return true
  }
}
