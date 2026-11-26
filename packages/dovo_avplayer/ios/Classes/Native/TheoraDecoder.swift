// OWNER: NAT-06
//
// Dovo's own Theora video decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5d), following the
// Theora I specification (the VP3 family) bit for bit: frame header, coded block flags (long- and
// short-run bit strings), macroblock modes, motion vectors, block quantizer indices and the DCT
// tokens are read here; DC prediction, dequantization, the integer IDCT, motion compensation, the
// loop filter and the output picture are in TheoraReconstruction.swift.
//
// VP3.1 (FourCC VP31 in AVI and QuickTime) decodes with the same frame decoder: no header packets,
// VP3's fixed setup (TheoraHeaders.vp3), its own frame header and superblock flag runs.
//
// Matroska ("V_THEORA") stores the three header packets Xiph-laced in CodecPrivate; the Ogg reader
// hands them over already split. Every packet is one frame with no reordering, so a picture leaves
// with each packet; a zero-length packet repeats the previous frame. After a reset, inter frames
// are skipped until an intra frame arrives.
//
// New header packets in the stream (a chained stream, or an encoder that changed its frame size or
// setup mid-stream) start a new frame decoder for them once all three have arrived; pictures then
// leave at the new size (the picture pool follows), with the new colour and pixel aspect. Headers
// that repeat the current ones change nothing.

import CoreVideo
import Foundation

final class TheoraDecoder: NativeVideoDecoder {
  private let pool: NativePicturePool
  private var stream: TheoraFrameDecoder
  /// The header packets [stream] was made from, and new ones being collected.
  private var headers: [Data]
  private var pendingHeaders: [Data] = []
  private var lastPicture: CVPixelBuffer?
  /// A VP3 stream: no header packets, VP3's fixed setup.
  private let vp3: Bool

  var width: Int { stream.info.pictureWidth }
  var height: Int { stream.info.pictureHeight }

  convenience init?(track: MkvTrack) {
    guard track.codecId == "V_THEORA", let config = track.codecPrivate,
          let headers = TheoraHeaders.splitXiphLaced(config) else { return nil }
    self.init(headers: headers, track: track)
  }

  init?(headers: [Data], track: MkvTrack) {
    pool = NativePicturePool(track: track, siting: .center)
    guard let stream = Self.makeStream(headers, pool: pool) else { return nil }
    self.stream = stream
    self.headers = headers
    vp3 = false
  }

  /// A decoder for VP3 frames ([version] as the FourCC says: 1 for VP3.1) of a [width] × [height]
  /// track.
  init?(vp3Version version: Int, width: Int, height: Int, track: MkvTrack) {
    pool = NativePicturePool(track: track, siting: .center)
    guard let (info, setup) = TheoraHeaders.vp3(width: width, height: height) else { return nil }
    stream = TheoraFrameDecoder(info: info, setup: setup, pool: pool, vp3Version: version)
    headers = []
    vp3 = true
  }

  /// A VP3.1 decoder for a track with FourCC VP31 (AVI, QuickTime). VP3.0 (VP30) has no
  /// decoder: its frames are coded in a form no description covers (VP3.1's rules misread them,
  /// key frames included, as the reference decoder does).
  static func vp31(track: MkvTrack, width: Int, height: Int) -> TheoraDecoder? {
    TheoraDecoder(vp3Version: 1, width: width, height: height, track: track)
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    guard let first = packet.first else {
      // A dropped frame: the previous picture again.
      guard let lastPicture else { return [] }
      return [NativePicture(pixels: lastPicture, ptsNs: ptsNs, durationNs: nil)]
    }
    if !vp3, first & 0x80 != 0 {
      takeHeader(packet)
      return []
    }
    guard let picture = stream.decode(packet) else { return [] }
    lastPicture = picture
    return [NativePicture(pixels: picture, ptsNs: ptsNs, durationNs: nil)]
  }

  func flush() -> [NativePicture] { [] }

  func reset() {
    stream.reset()
    pendingHeaders.removeAll()
    lastPicture = nil
  }

  /// Collects a header packet; the setup header completes a set, which replaces the stream's
  /// decoder when it differs from the current headers (its references go: the next frame is intra).
  private func takeHeader(_ packet: Data) {
    switch packet.first {
    case 0x80:
      pendingHeaders = [packet]
    case 0x81, 0x82:
      guard !pendingHeaders.isEmpty else { return }
      pendingHeaders.append(packet)
    default:
      return
    }
    guard packet.first == 0x82 else { return }
    let set = pendingHeaders
    pendingHeaders.removeAll()
    guard Self.identity(set) != Self.identity(headers), let next = Self.makeStream(set, pool: pool) else { return }
    stream = next
    headers = set
    lastPicture = nil
  }

  /// The identification and setup headers (the comment header changes nothing decoded).
  private static func identity(_ set: [Data]) -> [Data] {
    set.filter { $0.first != 0x81 }
  }

  /// A frame decoder for [headers], with the pool set to its colour and pixel aspect.
  private static func makeStream(_ headers: [Data], pool: NativePicturePool) -> TheoraFrameDecoder? {
    guard let (info, setup) = TheoraHeaders.parse(headers) else { return nil }
    switch info.colorSpace {
    case 1: pool.setStreamColour(NativePicturePool.Colour(primaries: 6, transfer: nil, matrix: 6))
    case 2: pool.setStreamColour(NativePicturePool.Colour(primaries: 5, transfer: nil, matrix: 5))
    default: pool.setStreamColour(NativePicturePool.Colour())
    }
    pool.setStreamAspect(h: info.aspectNumerator, v: info.aspectDenominator)
    return TheoraFrameDecoder(info: info, setup: setup, pool: pool)
  }
}

/// The frame decoder of one set of headers: its geometry, tables, reference frames and per-frame
/// state, allocated once.
final class TheoraFrameDecoder {
  let info: TheoraInfo
  let setup: TheoraSetup
  let layout: TheoraLayout
  let pool: NativePicturePool

  // Reference frames: three stores; [previous] and [golden] index into them (the same after an
  // intra frame).
  let frames: [TheoraFrame]
  var previous: Int?
  var golden: Int?

  // Per-frame state, allocated once per stream.
  let huffman: TheoraArray<UInt32>
  let dequant: TheoraArray<UInt16>
  let coded: TheoraArray<UInt8>
  let codedList: TheoraArray<Int32>
  var codedCount = 0
  let modes: TheoraArray<UInt8>
  let mvX: TheoraArray<Int8>
  let mvY: TheoraArray<Int8>
  let qii: TheoraArray<UInt8>
  let coefficients: TheoraArray<Int16>
  /// How many coefficients (in zig-zag order) each block's tokens covered.
  let coefficientCount: TheoraArray<UInt8>
  /// The zig-zag order and the loop filter's response for the frame's limit (indexed by R + 128).
  let zigzag: TheoraArray<UInt8>
  let filterResponse = TheoraArray<Int16>(257, 0)
  private let tokenIndex: TheoraArray<UInt8>
  private let active: TheoraArray<Int32>
  private let runBits: TheoraArray<UInt8>
  private let superblockFlags: TheoraArray<UInt8>
  var qis = [0, 0, 0]
  var qiCount = 1
  var intraFrame = true
  /// VP3 streams: the VP3 version (0 for VP3.0, 1 for VP3.1, updated by each intra frame); nil
  /// for Theora.
  private var vp3Version: Int?

  init(info: TheoraInfo, setup: TheoraSetup, pool: NativePicturePool, vp3Version: Int? = nil) {
    self.vp3Version = vp3Version
    self.info = info
    self.setup = setup
    let layout = TheoraLayout(info)
    self.layout = layout
    self.pool = pool
    frames = (0..<3).map { _ in TheoraFrame(layout.planes) }
    zigzag = TheoraArray(64, 0)
    for (i, ci) in TheoraTables.zigzag.enumerated() { zigzag.pointer[i] = UInt8(ci) }
    huffman = TheoraArray(setup.huffman.count, 0)
    for (i, e) in setup.huffman.enumerated() { huffman.pointer[i] = e }
    dequant = TheoraArray(setup.dequant.count, 0)
    for (i, e) in setup.dequant.enumerated() { dequant.pointer[i] = e }
    let blocks = layout.blockCount
    coded = TheoraArray(blocks, 0)
    codedList = TheoraArray(blocks, 0)
    modes = TheoraArray(layout.macroblockCount, 0)
    mvX = TheoraArray(blocks, 0)
    mvY = TheoraArray(blocks, 0)
    qii = TheoraArray(blocks, 0)
    coefficients = TheoraArray(blocks * 64, 0)
    coefficientCount = TheoraArray(blocks, 0)
    tokenIndex = TheoraArray(blocks, 0)
    active = TheoraArray(blocks, 0)
    runBits = TheoraArray(max(blocks, layout.superblockCount), 0)
    superblockFlags = TheoraArray(layout.superblockCount, 0)
  }

  /// Decodes one frame packet; the picture to show, or nil when the frame can't be decoded.
  func decode(_ packet: Data) -> CVPixelBuffer? {
    let ok = packet.withUnsafeBytes { raw -> Bool in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
      var r = TheoraBitReader(base, count: raw.count)
      return decodeFrame(&r)
    }
    guard ok, let previous else { return nil }
    return output(frames[previous])
  }

  func reset() {
    previous = nil
    golden = nil
  }


  // MARK: - Frame

  private func decodeFrame(_ r: inout TheoraBitReader) -> Bool {
    if let version = vp3Version {
      // VP3: frame type, a spare bit and one quality index; an intra frame then gives its size
      // codes, VP3.1 its version, and VP3.1 the coding type and two reserved bits.
      intraFrame = r.read(1) == 0
      _ = r.read(1)
      qis[0] = r.read(6)
      qiCount = 1
      if intraFrame {
        _ = r.read(8)
        if version != 0 {
          let coded = r.read(5)
          guard coded < 2 else { return false } // VP4 and later are other formats
          vp3Version = coded
        }
        if vp3Version != 0 { _ = r.read(3) }
      } else if previous == nil || golden == nil || version == 0 {
        // After a key frame that says VP3.0, inter frames are in VP3.0's own form (see vp31).
        return false
      }
    } else {
      guard r.read(1) == 0 else { return false } // a header packet
      intraFrame = r.read(1) == 0
      qis[0] = r.read(6)
      qiCount = 1
      if r.read(1) == 1 {
        qis[1] = r.read(6)
        qiCount = 2
        if r.read(1) == 1 {
          qis[2] = r.read(6)
          qiCount = 3
        }
      }
      if intraFrame {
        _ = r.read(3)
      } else if previous == nil || golden == nil {
        return false
      }
    }
    let blocks = layout.blockCount
    if intraFrame {
      coded.pointer.update(repeating: 1, count: blocks)
      codedList.pointer.update(from: layout.codedOrder.pointer, count: blocks)
      codedCount = blocks
      modes.pointer.update(repeating: UInt8(TheoraTables.intra), count: layout.macroblockCount)
    } else {
      guard readCodedBlocks(&r) else { return false }
      readModes(&r)
      readMotionVectors(&r)
    }
    guard readBlockQi(&r), readTokens(&r) else { return false }
    reconstruct()
    return true
  }

  // MARK: - Run-length bit strings

  /// A long-run bit string of [count] bits into [out]. After a run of the longest length the next
  /// bit is read again, except in VP3's superblock flags ([restart] false), where it flips as after
  /// any other run.
  private func readLongRun(_ r: inout TheoraBitReader, _ out: UnsafeMutablePointer<UInt8>, _ count: Int,
                           restart: Bool = true) -> Bool {
    guard count > 0 else { return true }
    var bit = UInt8(r.read(1))
    var length = 0
    while true {
      var ones = 0
      while ones < 6, r.read(1) == 1 { ones += 1 }
      let run: Int
      switch ones {
      case 0: run = 1
      case 1: run = 2 + r.read(1)
      case 2: run = 4 + r.read(1)
      case 3: run = 6 + r.read(2)
      case 4: run = 10 + r.read(3)
      case 5: run = 18 + r.read(4)
      default: run = 34 + r.read(12)
      }
      guard length + run <= count else { return false }
      (out + length).update(repeating: bit, count: run)
      length += run
      if length == count { return true }
      bit = run == 4129 && restart ? UInt8(r.read(1)) : bit ^ 1
    }
  }

  /// A short-run bit string of [count] bits into [out].
  private func readShortRun(_ r: inout TheoraBitReader, _ out: UnsafeMutablePointer<UInt8>, _ count: Int) -> Bool {
    guard count > 0 else { return true }
    var bit = UInt8(r.read(1))
    var length = 0
    while true {
      var ones = 0
      while ones < 5, r.read(1) == 1 { ones += 1 }
      let run: Int
      switch ones {
      case 0: run = 1 + r.read(1)
      case 1: run = 3 + r.read(1)
      case 2: run = 5 + r.read(1)
      case 3: run = 7 + r.read(2)
      case 4: run = 11 + r.read(2)
      default: run = 15 + r.read(4)
      }
      guard length + run <= count else { return false }
      (out + length).update(repeating: bit, count: run)
      length += run
      if length == count { return true }
      bit ^= 1
    }
  }

  // MARK: - Coded blocks, modes, motion vectors, quantizer indices

  private func readCodedBlocks(_ r: inout TheoraBitReader) -> Bool {
    let sbs = layout.superblockCount
    let partial = superblockFlags.pointer
    let bits = runBits.pointer
    guard readLongRun(&r, partial, sbs, restart: vp3Version == nil) else { return false }
    // Fully coded flags for the superblocks that are not partially coded (2 = full, 0 = none).
    var others = 0
    for i in 0..<sbs where partial[i] == 0 { others += 1 }
    guard readLongRun(&r, bits, others, restart: vp3Version == nil) else { return false }
    var k = 0
    for i in 0..<sbs where partial[i] == 0 {
      partial[i] = bits[k] == 1 ? 2 : 0
      k += 1
    }
    // Block flags inside the partially coded superblocks.
    let starts = layout.superblockStart.pointer
    var inPartial = 0
    for i in 0..<sbs where partial[i] == 1 { inPartial += Int(starts[i + 1] - starts[i]) }
    guard readShortRun(&r, bits, inPartial) else { return false }
    let order = layout.codedOrder.pointer
    let flags = coded.pointer, list = codedList.pointer
    var n = 0
    k = 0
    for i in 0..<sbs {
      let state = partial[i]
      for j in Int(starts[i])..<Int(starts[i + 1]) {
        let b = Int(order[j])
        let isCoded: UInt8
        switch state {
        case 1: isCoded = bits[k]; k += 1
        case 2: isCoded = 1
        default: isCoded = 0
        }
        flags[b] = isCoded
        if isCoded == 1 {
          list[n] = Int32(b)
          n += 1
        }
      }
    }
    codedCount = n
    return true
  }

  private func readModes(_ r: inout TheoraBitReader) {
    let scheme = r.read(3)
    var alphabet = [Int](repeating: 0, count: 8)
    if scheme == 0 {
      for mode in 0..<8 { alphabet[r.read(3)] = mode }
    } else {
      alphabet = TheoraTables.modeAlphabets[scheme - 1]
    }
    let luma = layout.macroblockLuma.pointer, flags = coded.pointer, out = modes.pointer
    for mbi in 0..<layout.macroblockCount {
      let l = luma + mbi * 4
      guard flags[Int(l[0])] | flags[Int(l[1])] | flags[Int(l[2])] | flags[Int(l[3])] != 0 else {
        out[mbi] = UInt8(TheoraTables.interNoMv)
        continue
      }
      var rank: Int
      if scheme == 7 {
        rank = r.read(3)
      } else {
        rank = 0
        while rank < 7, r.read(1) == 1 { rank += 1 }
      }
      out[mbi] = UInt8(alphabet[rank])
    }
  }

  @inline(__always)
  private func readComponent(_ r: inout TheoraBitReader, fixed: Bool) -> Int {
    if fixed {
      let magnitude = r.read(5)
      return r.read(1) == 1 ? -magnitude : magnitude
    }
    let entry = TheoraTables.motionCode[r.peek(8)]
    r.skip(Int(entry >> 8))
    return Int(entry & 0xFF) - 32
  }

  private func readMotionVectors(_ r: inout TheoraBitReader) {
    let fixed = r.read(1) == 1
    var last1 = (0, 0), last2 = (0, 0)
    let luma = layout.macroblockLuma.pointer, chroma = layout.macroblockChroma.pointer
    let per = layout.chromaPerMacroblock
    let flags = coded.pointer, xs = mvX.pointer, ys = mvY.pointer
    let sx = info.chromaShiftX, sy = info.chromaShiftY
    for mbi in 0..<layout.macroblockCount {
      let mode = Int(modes.pointer[mbi])
      let l = luma + mbi * 4
      let c = chroma + mbi * 2 * per
      if mode == TheoraTables.interMvFour {
        var bx = SIMD4<Int>(), by = SIMD4<Int>()
        var lastCoded = -1
        for i in 0..<4 where flags[Int(l[i])] == 1 {
          bx[i] = readComponent(&r, fixed: fixed)
          by[i] = readComponent(&r, fixed: fixed)
          lastCoded = i
        }
        if lastCoded >= 0 {
          last2 = last1
          last1 = (bx[lastCoded], by[lastCoded])
        }
        for i in 0..<4 {
          xs[Int(l[i])] = Int8(bx[i])
          ys[Int(l[i])] = Int8(by[i])
        }
        // Chroma vectors from the luma ones (rounded away from zero).
        for i in 0..<per {
          let cx: Int, cy: Int
          switch (sx, sy) {
          case (1, 1):
            cx = Self.roundedShift(bx[0] + bx[1] + bx[2] + bx[3], 2)
            cy = Self.roundedShift(by[0] + by[1] + by[2] + by[3], 2)
          case (1, 0):
            let a = i * 2
            cx = Self.roundedShift(bx[a] + bx[a + 1], 1)
            cy = Self.roundedShift(by[a] + by[a + 1], 1)
          default:
            cx = bx[i]
            cy = by[i]
          }
          for plane in 0..<2 {
            let b = Int(c[plane * per + i])
            xs[b] = Int8(cx)
            ys[b] = Int8(cy)
          }
        }
        continue
      }
      var v = (0, 0)
      switch mode {
      case TheoraTables.interMv:
        v = (readComponent(&r, fixed: fixed), readComponent(&r, fixed: fixed))
        last2 = last1
        last1 = v
      case TheoraTables.interMvLast:
        v = last1
      case TheoraTables.interMvLast2:
        v = last2
        last2 = last1
        last1 = v
      case TheoraTables.goldenMv:
        v = (readComponent(&r, fixed: fixed), readComponent(&r, fixed: fixed))
      default:
        break
      }
      let vx = Int8(v.0), vy = Int8(v.1)
      for i in 0..<4 {
        xs[Int(l[i])] = vx
        ys[Int(l[i])] = vy
      }
      for i in 0..<(2 * per) {
        xs[Int(c[i])] = vx
        ys[Int(c[i])] = vy
      }
    }
  }

  @inline(__always)
  private static func roundedShift(_ v: Int, _ shift: Int) -> Int {
    (v + (v < 0 ? -1 : 0) + (1 << (shift - 1))) >> shift
  }

  private func readBlockQi(_ r: inout TheoraBitReader) -> Bool {
    let list = codedList.pointer, q = qii.pointer, bits = runBits.pointer
    for i in 0..<codedCount { q[Int(list[i])] = 0 }
    guard qiCount > 1 else { return true }
    for level in 0..<(qiCount - 1) {
      var count = 0
      for i in 0..<codedCount where Int(q[Int(list[i])]) == level { count += 1 }
      guard readLongRun(&r, bits, count) else { return false }
      var k = 0
      for i in 0..<codedCount {
        let b = Int(list[i])
        guard Int(q[b]) == level else { continue }
        q[b] += bits[k]
        k += 1
      }
    }
    return true
  }

  // MARK: - DCT tokens

  @inline(__always)
  private func token(_ r: inout TheoraBitReader, _ table: Int) -> Int {
    let entries = huffman.pointer
    var offset = setup.huffmanRoot[table], bits = setup.huffmanRootBits[table]
    while true {
      let e = entries[offset + r.peek(bits)]
      if e & 0x8000_0000 == 0 {
        r.skip(Int((e >> 8) & 0xFF))
        return Int(e & 0xFF)
      }
      r.skip(bits)
      offset = Int((e & 0x7FFF_FFFF) >> 4)
      bits = Int(e & 0xF)
    }
  }

  /// The value categories of tokens 17…22: smallest magnitude and extra magnitude bits.
  private static let categoryBase: ContiguousArray<Int> = [7, 9, 13, 21, 37, 69]
  private static let categoryBits: ContiguousArray<Int> = [1, 2, 3, 4, 5, 9]

  private func readTokens(_ r: inout TheoraBitReader) -> Bool {
    let list = codedList.pointer, act = active.pointer, tis = tokenIndex.pointer, ncoeffs = coefficientCount.pointer
    let coeffs = coefficients.pointer
    let lumaBlocks = layout.planes[1].firstBlock
    var activeCount = codedCount
    for i in 0..<codedCount {
      let b = Int(list[i])
      act[i] = list[i]
      tis[b] = 0
      ncoeffs[b] = 0
      (coeffs + b * 64).update(repeating: 0, count: 64)
    }
    var eobs = 0
    var lumaTable = 0, chromaTable = 0
    for ti in 0..<64 {
      if ti <= 1 {
        lumaTable = r.read(4)
        chromaTable = r.read(4)
      }
      guard activeCount > 0 else { continue }
      let group = ti == 0 ? 0 : ti <= 5 ? 1 : ti <= 14 ? 2 : ti <= 27 ? 3 : 4
      let lumaHti = lumaTable + 16 * group, chromaHti = chromaTable + 16 * group
      var kept = 0
      for i in 0..<activeCount {
        let b32 = act[i]
        let b = Int(b32)
        if Int(tis[b]) != ti {
          act[kept] = b32
          kept += 1
          continue
        }
        ncoeffs[b] = UInt8(ti)
        if eobs > 0 {
          eobs -= 1
          tis[b] = 64
          continue
        }
        let block = coeffs + b * 64
        var next = ti
        let tok = token(&r, b < lumaBlocks ? lumaHti : chromaHti)
        switch tok {
        case 0, 1, 2: eobs = tok + 1
        case 3: eobs = r.read(2) + 4
        case 4: eobs = r.read(3) + 8
        case 5: eobs = r.read(4) + 16
        case 6:
          eobs = r.read(12)
          if eobs == 0 { eobs = Int.max }
        case 7: next = ti + r.read(3) + 1
        case 8: next = ti + r.read(6) + 1
        case 9...12:
          let magnitude = Int16((tok - 7) >> 1)
          block[ti] = (tok - 9) & 1 == 1 ? -magnitude : magnitude
          next = ti + 1
        case 13...16:
          let magnitude = tok - 10
          block[ti] = Int16(r.read(1) == 1 ? -magnitude : magnitude)
          next = ti + 1
        case 17...22:
          let sign = r.read(1)
          let category = tok - 17
          let magnitude = Self.categoryBase[category] + r.read(Self.categoryBits[category])
          block[ti] = Int16(sign == 1 ? -magnitude : magnitude)
          next = ti + 1
        default:
          // Zero runs followed by a value; the sign comes first (token 31: sign, magnitude, run).
          let sign = r.read(1)
          var run: Int, magnitude = 1
          switch tok {
          case 23...27: run = tok - 22
          case 28: run = r.read(2) + 6
          case 29: run = r.read(3) + 10
          case 30: run = 1; magnitude = r.read(1) + 2
          default: magnitude = r.read(1) + 2; run = r.read(1) + 2
          }
          let at = ti + run
          if at < 64 { block[at] = Int16(sign == 1 ? -magnitude : magnitude) }
          next = at + 1
        }
        if tok <= 6 {
          // An end-of-block run starts with this block.
          eobs -= 1
          tis[b] = 64
          continue
        }
        if next >= 64 {
          tis[b] = 64
          ncoeffs[b] = 64
          continue
        }
        tis[b] = UInt8(next)
        ncoeffs[b] = UInt8(next)
        act[kept] = b32
        kept += 1
      }
      activeCount = kept
    }
    // Blocks never ended by a token keep the coefficients they have.
    return true
  }
}
