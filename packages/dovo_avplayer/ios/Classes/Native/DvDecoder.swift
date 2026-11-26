// OWNER: NAT-09
//
// DV video (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"), written from
// IEC 61834-2, SMPTE 314M and SMPTE 370M: DV25 (525/60 4:1:1, 625/50 4:2:0 and 4:1:1), DVCPRO50
// (4:2:2) and DVCPRO HD (1080i at 1280 or 1440 samples, 720p at 960).
//
// A frame is a fixed number of 80-byte DIF blocks: per DIF channel and sequence, a header, subcode
// and video auxiliary blocks, then 135 video blocks with an audio block before every 15. Five
// video blocks form a video segment: five macroblocks taken from scattered super blocks so damage
// spreads thinly. Each macroblock's DCT blocks have fixed bit budgets; a block that ends early
// lends its spare bits to the blocks of its macroblock that overflowed, then to the whole segment
// (three passes, with codes allowed to straddle the pools). Blocks are 8×8, or 2-4-8 (two 4×8
// field transforms) in the standard-definition formats; quantization combines a step per class
// and number with a weight per coefficient area.

import Foundation

/// A DV system: the frame layout of one of the formats.
struct DvProfile {
  enum Sampling { case s411, s420, s422 }

  let frameSize: Int
  let sequences: Int
  let channels: Int
  let width: Int
  let height: Int
  let sampling: Sampling
  /// DCT blocks per macroblock (6, or 8 for DVCPRO HD).
  let blocks: Int
  let hd: Bool
  let fiveTwoFive: Bool
  /// Frames per second as a fraction.
  let rate: (Int, Int)
  /// Sample aspect for 4:3 and 16:9 pictures.
  let aspect: [(Int, Int)]

  /// The profile of a frame from its DIF header and video auxiliary pack.
  static func of(_ b: [UInt8], previous: DvProfile? = nil) -> DvProfile? {
    guard b.count >= 80 * 6 else { return nil }
    let dsf = Int(b[3] >> 7)
    let stype = Int(b[80 * 5 + 48 + 3] & 0x1F)
    let pal = b[80 * 5 + 48 + 3] & 0x20 != 0
    let apt = b[4] & 7
    let ntscAspect = [(8, 9), (32, 27)], palAspect = [(16, 15), (64, 45)]
    let ntsc = (1001, 30000), palRate = (1, 25)
    func sd(_ pal625: Bool, _ sampling: Sampling, _ size: Int, channels: Int) -> DvProfile {
      DvProfile(frameSize: size, sequences: pal625 ? 12 : 10, channels: channels, width: 720, height: pal625 ? 576 : 480,
                sampling: sampling, blocks: 6, hd: false, fiveTwoFive: !pal625, rate: pal625 ? palRate : ntsc,
                aspect: pal625 ? palAspect : ntscAspect)
    }
    func hd(_ pal625: Bool, width: Int, height: Int, channels: Int, size: Int, rate: (Int, Int), aspect: (Int, Int)) -> DvProfile {
      DvProfile(frameSize: size, sequences: pal625 ? 12 : 10, channels: channels, width: width, height: height, sampling: .s422,
                blocks: 8, hd: true, fiveTwoFive: !pal625, rate: rate, aspect: [(1, 1), aspect])
    }
    // 625/50 4:1:1 (the 25 Mb/s professional variant) is flagged by the application ID.
    if dsf == 1, stype == 0, apt != 0 { return sd(true, .s411, 144000, channels: 1) }
    if dsf == 0, pal, stype == 0, b.count == 144000 { return sd(true, .s420, 144000, channels: 1) }
    switch (dsf, stype) {
    case (0, 0): return sd(false, .s411, 120000, channels: 1)
    case (1, 0), (1, 1): return sd(true, .s420, 144000, channels: 1)
    case (0, 4): return sd(false, .s422, 240000, channels: 2)
    case (1, 4): return sd(true, .s422, 288000, channels: 2)
    case (0, 0x14): return hd(false, width: 1280, height: 1080, channels: 4, size: 480000, rate: ntsc, aspect: (3, 2))
    case (1, 0x14): return hd(true, width: 1440, height: 1080, channels: 4, size: 576000, rate: palRate, aspect: (4, 3))
    case (0, 0x18): return hd(false, width: 960, height: 720, channels: 2, size: 240000, rate: (1001, 60000), aspect: (4, 3))
    case (1, 0x18): return hd(true, width: 960, height: 720, channels: 2, size: 288000, rate: (1, 50), aspect: (4, 3))
    default: break
    }
    if let previous, b.count == previous.frameSize { return previous }
    // Some early QuickTime files leave the type unset.
    if b[3] & 0x7F == 0x3F, b[80 * 5 + 48 + 3] == 0xFF { return dsf == 1 ? sd(true, .s420, 144000, channels: 1) : sd(false, .s411, 120000, channels: 1) }
    return nil
  }

  var is1080i50: Bool { hd && height == 1080 && !fiveTwoFive }
  var is720p50: Bool { hd && height == 720 && !fiveTwoFive }

  /// Bit budgets of a macroblock's blocks.
  var blockBits: [Int] { hd ? [80, 80, 80, 80, 80, 80, 64, 64] : [112, 112, 112, 112, 80, 80] }
}

final class DvCodec: FrameCodec {
  private struct Segment {
    let block: Int
    /// Five macroblock positions: x, y in 8-sample units.
    var positions: [(x: Int, y: Int)]
  }

  private var profile: DvProfile?
  private var segments: [Segment] = []
  private var factors: [[Int32]] = []
  private var picture = DecodedFrame(layout: .gray, width: 0, height: 0)
  private let vlc = VideoVlc(codes: ClassicVideoTables.dvCodes, lengths: ClassicVideoTables.dvCodeLengths, rootBits: 10)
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

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet)
    guard let p = DvProfile.of(b, previous: profile), b.count >= p.frameSize else { return nil }
    if profile?.frameSize != p.frameSize || profile?.width != p.width || profile?.sampling != p.sampling {
      setUp(p)
    }
    guard let profile else { return nil }
    let bits = profile.blockBits
    lastFrameHeader = b[1]
    b.withUnsafeBufferPointer { buf in
      for segment in segments { decodeSegment(buf.baseAddress!, segment, profile, bits) }
    }
    var f = picture
    // The video control pack: aspect and field order.
    let vsc = 80 * 5 + 48 + 5
    if b[vsc] == 0x61 {
      let apt = b[4] & 7
      let wide = (b[vsc + 2] & 7) == 2 || (apt == 0 && (b[vsc + 2] & 7) == 7)
      f.pixelAspect = profile.aspect[wide ? 1 : 0]
      if profile.height == 720 {
        f.fieldOrder = .progressive
      } else if profile.height == 1080 {
        f.fieldOrder = b[vsc + 3] & 0x40 != 0 ? .topFirst : .bottomFirst
      } else if b[vsc + 3] & 0x10 != 0 {
        f.fieldOrder = b[vsc + 3] & 0x40 == 0 ? .topFirst : .bottomFirst
      }
    } else {
      f.pixelAspect = profile.aspect[0]
    }
    return f
  }

  // MARK: Layout

  private func setUp(_ p: DvProfile) {
    profile = p
    let (sx, sy): (Int, Int) = switch p.sampling {
    case .s411: (2, 0)
    case .s420: (1, 1)
    case .s422: (1, 0)
    }
    picture = DecodedFrame.blank(.yuv(shiftX: sx, shiftY: sy), width: p.width, height: p.height)
    segments = []
    var block = 0
    for channel in 0..<p.channels {
      for sequence in 0..<p.sequences {
        block += 6
        for slot in 0..<27 {
          if slot % 3 == 0 { block += 1 }
          let skip = (p.is1080i50 && channel != 0 && sequence == 11) || (p.is720p50 && sequence > 9)
          if !skip {
            segments.append(Segment(block: block, positions: (0..<5).map { Self.position(p, channel, sequence, slot, $0) }))
          }
          block += 5
        }
      }
    }
    factors = Self.factorTables(p)
  }

  /// Where macroblock [m] of a segment goes (SMPTE 314M section 5.3.2 / SMPTE 370M section 5.3.2):
  /// each of the five comes from a different super block column and a super block row shifted per
  /// column, then [slot] runs through the super block's macroblocks in its zigzag ("serpentine")
  /// order.
  private static func position(_ p: DvProfile, _ chan: Int, _ seq: Int, _ slot: Int, _ m: Int) -> (x: Int, y: Int) {
    let rowShift = [2, 6, 8, 0, 4]
    switch p.width {
    case 1440:
      let columns = [36, 18, 54, 0, 72]
      let n = (chan * 11 + seq) * 27 + slot
      if chan == 0, seq == 11 {
        let x = m * 27 + slot
        return x < 90 ? (2 * x, 0) : (2 * ((x - 90) * 2), 2 * 67)
      }
      let row = (4 * chan + n + rowShift[m]) % 11
      let k = (n / 11) % 27
      let x = columns[m] + (chan & 1) * 9 + k % 9
      let y = (row * 3 + k / 9) * 2 + (chan >> 1) + 1
      return (2 * x, 2 * y)
    case 1280:
      let columns = [36, 18, 54, 0, 72]
      let n = (chan * 10 + seq) * 27 + slot
      let row = (4 * chan + seq / 5 + 2 * n + rowShift[m]) % 10
      let k = (n / 5) % 27
      var x = columns[m] + (chan & 1) * 9 + k % 9
      var y = (row * 3 + k / 9) * 2 + (chan >> 1) + 4
      if x >= 80 {
        // The right edge's columns fold onto the top and bottom rows.
        let (baseX, newY) = edgeFold(y)
        x = baseX + ((x - 80) << (y > 59 ? 1 : 0))
        y = newY
      }
      return (2 * x, 2 * y)
    case 960:
      let columns = [24, 12, 36, 0, 48]
      let starts = [0, 4, 9, 13, 18, 22, 27, 31, 36, 40]
      let n = (chan * 10 + seq) * 27 + slot
      let row = (4 * chan + seq / 5 + 2 * n + rowShift[m]) % 10
      let k = (n / 5) % 27 + (row & 1) * 3
      return (2 * (columns[m] + k % 6 + 6 * (chan & 1)), 2 * (starts[row] + k / 6 + 45 * (chan >> 1)))
    default:
      let columns = [18, 9, 27, 0, 36]
      switch p.sampling {
      case .s422:
        let serpentine = [0, 1, 2, 2, 1, 0]
        let x = columns[m] + slot / 3
        let y = serpentine[slot % 6] + ((((seq + rowShift[m]) % p.sequences) << 1) + chan) * 3
        return (2 * x, y)
      case .s420:
        let serpentine = [0, 1, 2, 2, 1, 0]
        let x = columns[m] + slot / 3
        let y = serpentine[slot % 6] + ((seq + rowShift[m]) % p.sequences) * 3
        return (2 * x, 2 * y)
      case .s411:
        let starts = [9, 4, 13, 0, 18]
        let row = (seq + rowShift[m]) % p.sequences
        let k = slot + (m == 1 || m == 2 ? 3 : 0)
        let x = starts[m] + k / 6
        let serpentine = [0, 1, 2, 3, 4, 5, 5, 4, 3, 2, 1, 0]
        var y = serpentine[k % 12] + row * 6
        if x > 21 { y = y * 2 - row * 6 }
        return (4 * x, y)
      }
    }
  }

  /// 1080i60: macroblock rows of the right edge (columns past 80) placed on spare rows.
  private static func edgeFold(_ y: Int) -> (Int, Int) {
    if y < 4 { return (0, 0) }
    if y < 36 { return (((y - 4) / 4) * 10, (y - 4) % 4) }
    if y < 60 { return (((y - 36) / 3) * 10, 64 + (y - 36) % 3) }
    return ((y - 60) * 20, 67)
  }

  /// Dequantization factors (×2^14) by table: SD [class 3][dct mode][qno + offset][position];
  /// HD [chroma][class][qno][position].
  private static func factorTables(_ p: DvProfile) -> [[Int32]] {
    var out: [[Int32]] = []
    if p.hd {
      let steps = [1, 1, 2, 3, 4, 5, 6, 7, 8, 16, 18, 20, 22, 24, 28, 52]
      let luma = p.height == 720 ? ClassicVideoTables.dvHdWeights720Luma : ClassicVideoTables.dvHdWeights1080Luma
      let chroma = p.height == 720 ? ClassicVideoTables.dvHdWeights720Chroma : ClassicVideoTables.dvHdWeights1080Chroma
      for weights in [luma, chroma] {
        for c in 0..<4 {
          for s in 0..<16 {
            out.append((0..<64).map { Int32((steps[s] << (c + 9)) * Int(weights[$0])) })
          }
        }
      }
    } else {
      let areas = [6, 21, 43, 64]
      for big in 0..<2 {
        for weights in [ClassicVideoTables.dvWeights88, ClassicVideoTables.dvWeights248] {
          for s in 0..<22 {
            var row = [Int32](repeating: 0, count: 64)
            var a = 0
            for i in 0..<64 {
              while i >= areas[a] { a += 1 }
              row[i] = Int32(Int(weights[i]) << (Int(ClassicVideoTables.dvQuantShifts[s * 4 + a]) + 1 + big))
            }
            out.append(row)
          }
        }
      }
    }
    return out
  }

  // MARK: Segments

  /// A block's progress through its coefficients, and the bits of a code cut off at the end of
  /// the pool it was read from.
  private struct BlockState {
    var position = 0
    var factor = 0
    var scan248 = false
    var pending: [UInt8] = []
    var coefficients = [Int32](repeating: 0, count: 64)
    var done: Bool { position >= 64 }
  }

  /// A growable pool of bits.
  private struct BitPool {
    var bytes: [UInt8] = []
    var count = 0

    mutating func append(_ bit: UInt8) {
      if count & 7 == 0 { bytes.append(0) }
      if bit != 0 { bytes[count >> 3] |= 0x80 >> UInt8(count & 7) }
      count += 1
    }
  }

  /// Reads coefficients for [s] from [bits] (the pending prefix first); returns the unread bits.
  private func decodeAc(_ s: inout BlockState, _ bits: [UInt8]) -> [UInt8] {
    var all = s.pending + bits
    s.pending = []
    let total = all.count
    var packed = [UInt8](repeating: 0, count: (total + 7) / 8 + videoBitPadding)
    for (i, bit) in all.enumerated() where bit != 0 { packed[i >> 3] |= 0x80 >> UInt8(i & 7) }
    var used = 0
    packed.withUnsafeBufferPointer { buf in
      var r = VideoBitReader(buf.baseAddress!, count: (total + 7) / 8)
      while true {
        let start = r.position
        let symbol = r.vlc(vlc)
        let length = r.position - start
        if symbol < 0 || r.position > total {
          // A code cut off by the end of this pool waits for the next one.
          used = start
          s.pending = Array(all[start..<total])
          return
        }
        let run = Int(ClassicVideoTables.dvCodeRuns[symbol])
        s.position += run + 1
        if s.position >= 64 {
          used = r.position
          _ = length
          return
        }
        let level = Int32(ClassicVideoTables.dvCodeLevels[symbol])
        let factor = factors[s.factor][s.position]
        let index = s.scan248 ? Int(ClassicVideoTables.dvScan248[s.position]) : Self.zigzag[s.position]
        s.coefficients[index] = Int32((Int64(level) * Int64(factor) + 8192) >> 14)
      }
    }
    if !s.pending.isEmpty { return [] }
    all.removeFirst(min(used, all.count))
    return all
  }

  private func decodeSegment(_ b: UnsafePointer<UInt8>, _ segment: Segment, _ p: DvProfile, _ budgets: [Int]) {
    let perMb = p.blocks
    var states = [BlockState](repeating: BlockState(), count: 5 * perMb)
    var fieldMode = [Bool](repeating: false, count: 5)
    var spare = [[UInt8]](repeating: [], count: 5)
    // Pass 1: each block within its own budget.
    for m in 0..<5 {
      let base = (segment.block + m) * 80
      let quant = Int(b[base + 3] & 0x0F)
      var at = (base + 4) * 8
      for j in 0..<perMb {
        let bits = budgets[j]
        var area = [UInt8](repeating: 0, count: bits)
        for k in 0..<bits { area[k] = (b[(at + k) >> 3] >> UInt8(7 - ((at + k) & 7))) & 1 }
        at += bits
        func field(_ from: Int, _ n: Int) -> Int { var v = 0; for k in 0..<n { v = v << 1 | Int(area[from + k]) }; return v }
        var dc = field(0, 9)
        if dc >= 256 { dc -= 512 }
        let mode = area[9] != 0
        let klass = field(10, 2)
        var s = BlockState()
        if p.hd {
          s.factor = (j >= 4 ? 64 : 0) + klass * 16 + quant
          if j == 0, mode { fieldMode[m] = true }
        } else {
          s.scan248 = mode
          s.factor = (klass == 3 ? 44 : 0) + (mode ? 22 : 0) + min(21, quant + Int(ClassicVideoTables.dvQuantOffsets[klass]))
        }
        s.coefficients[0] = Int32(dc * 4 + 1024)
        let rest = decodeAc(&s, Array(area[12...]))
        if s.done { spare[m] += rest }
        states[m * perMb + j] = s
      }
    }
    // Pass 2: overflowing blocks continue in their macroblock's spare bits.
    var segmentSpare: [UInt8] = []
    for m in 0..<5 {
      var pool = spare[m]
      var finished = true
      for j in 0..<perMb where !states[m * perMb + j].done {
        guard !pool.isEmpty else { finished = false; break }
        pool = decodeAc(&states[m * perMb + j], pool)
        if !states[m * perMb + j].done {
          finished = false
          break
        }
      }
      if finished { segmentSpare += pool }
    }
    // Pass 3: whatever is still open continues in the segment's spare bits.
    for i in 0..<states.count where !states[i].done {
      guard !segmentSpare.isEmpty else { break }
      segmentSpare = decodeAc(&states[i], segmentSpare)
    }
    place(states, fieldMode, segment, p)
  }

  // MARK: Reconstruction

  private func place(_ states: [BlockState], _ fieldMode: [Bool], _ segment: Segment, _ p: DvProfile) {
    let lumaStride = p.width
    let chromaStride = picture.planeWidth(1)
    var pixels = [Int32](repeating: 0, count: 64)
    func transform(_ s: BlockState) {
      s.coefficients.withUnsafeBufferPointer { c in
        pixels.withUnsafeMutableBufferPointer { o in
          if s.scan248 { ClassicIdct.inverse248(c.baseAddress!, o.baseAddress!) } else { ClassicIdct.inverse8x8(c.baseAddress!, o.baseAddress!) }
        }
      }
    }
    /// Writes 8 × [rows] samples of the transformed block (from [fromRow], every [rowStep] row).
    func put(_ plane: Int, _ x: Int, _ y: Int, _ lineStep: Int, rows: Int = 8, fromRow: Int = 0, rowStep: Int = 1,
             columns: Int = 8, fromColumn: Int = 0) {
      let stride = plane == 0 ? lumaStride : chromaStride
      let height = picture.planeHeight(plane)
      for r in 0..<rows {
        let py = y + r * lineStep
        guard py >= 0, py < height else { continue }
        for c in 0..<columns {
          let px = x + c
          guard px >= 0, px < stride else { continue }
          let v = pixels[(fromRow + r * rowStep) * 8 + fromColumn + c]
          picture.planes8[plane][py * stride + px] = UInt8(clamping: v)
        }
      }
    }
    for m in 0..<5 {
      var (mbX, mbY) = segment.positions[m]
      if p.height == 720, !(lastFrameHeader & 0x0C != 0) {
        mbY -= mbY > 17 ? 18 : -72
      }
      let field = fieldMode[m]
      let blocks = Array(states[(m * p.blocks)..<((m + 1) * p.blocks)])
      let px = mbX * 8, py = mbY * 8
      let lastRow = p.height >= 1080 && mbY == 134
      // Luma.
      if lastRow, field {
        // The bottom macroblock row of 1080 lines has half height: each block's halves are the
        // two fields.
        for (k, dx) in [(0, 0), (1, 8), (2, 0), (3, 8)] {
          transform(blocks[k])
          let line = k >= 2 ? 1 : 0
          put(0, px + dx, py + line, 2, rows: 4)
          put(0, px + dx + 16, py + line, 2, rows: 4, fromRow: 4)
        }
      } else {
        let lineStep = field ? 2 : 1
        let second: (Int, Int)
        if p.sampling == .s420 || (p.sampling == .s411 && mbX >= 88) || (p.height >= 720 && mbY != 134) {
          second = (0, field ? 1 : 8)
        } else {
          second = (16, 0)
        }
        if !p.hd && p.sampling == .s422 {
          transform(blocks[0]); put(0, px, py, 1)
          transform(blocks[2]); put(0, px + 8, py, 1)
        } else {
          transform(blocks[0]); put(0, px, py, lineStep)
          transform(blocks[1]); put(0, px + 8, py, lineStep)
          transform(blocks[2]); put(0, px + second.0, py + second.1, lineStep)
          transform(blocks[3]); put(0, px + 8 + second.0, py + second.1, lineStep)
        }
      }
      // Chroma: Cr then Cb.
      let cx = p.sampling == .s411 ? mbX >> 2 : mbX >> 1
      let cy = p.sampling == .s420 ? mbY >> 1 : mbY
      var k = 4
      for plane in [2, 1] {
        let ox = cx * 8, oy = cy * 8
        if p.sampling == .s411, mbX >= 88 {
          // The right edge's 4:1:1 chroma block holds two 4 × 8 halves stacked.
          transform(blocks[k]); k += 1
          put(plane, ox, oy, 1, columns: 4)
          put(plane, ox, oy + 8, 1, columns: 4, fromColumn: 4)
        } else if lastRow, field {
          transform(blocks[k])
          put(plane, ox, oy, 2, rows: 4)
          put(plane, ox + 8, oy, 2, rows: 4, fromRow: 4)
          transform(blocks[k + 1])
          put(plane, ox, oy + 1, 2, rows: 4)
          put(plane, ox + 8, oy + 1, 2, rows: 4, fromRow: 4)
          k += 2
        } else {
          let lineStep = field ? 2 : 1
          transform(blocks[k]); k += 1
          put(plane, ox, oy, lineStep)
          if p.blocks == 8 {
            let below = lastRow ? (8, 0) : (0, field ? 1 : 8)
            transform(blocks[k]); k += 1
            put(plane, ox + below.0, oy + below.1, lineStep)
          }
        }
      }
    }
  }

  /// The second byte of the frame's first DIF block (720p frames come in halves).
  private var lastFrameHeader: UInt8 = 0
}
