// OWNER: NAT-09
//
// FFV1 (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"), written from RFC 9043:
// lossless intra coding of Y'CbCr (any subsampling, optional alpha), gray and RGB (coded as a
// reversible colour transform) at 8 to 16 bits.
//
// - Versions 0 and 1 carry their parameters in every keyframe header; version 2 and 3 in the codec
//   data (with CRC from version 3), where version 2 lists its slices in the frame header and
//   version 3 gives each slice its own header, a trailer with its size and, optionally, a CRC.
// - Residuals are coded with an adaptive binary range coder (default or custom state transitions,
//   optional initial states) or with adaptive Golomb-Rice codes and run mode.
// - The context of a sample is quantized from its causal neighbours (left, top-left, top,
//   top-right, and in five-input tables also the samples two to the left and two above); the
//   prediction is the median of left, top and left + top − top-left.
// - Contexts persist from frame to frame until the next keyframe; a slice whose CRC fails keeps
//   the previous picture's samples.

import Foundation

// MARK: - Range decoder

/// The binary range decoder of RFC 9043 section 3.8 (8-bit states, 16-bit low and range).
struct Ffv1RangeDecoder {
  private let bytes: [UInt8]
  private var position: Int
  private(set) var end: Int
  let start: Int
  private var low = 0
  private var range = 0xFF00
  private(set) var overread = 0
  var one = [UInt8](repeating: 0, count: 256)
  var zero = [UInt8](repeating: 0, count: 256)

  init(_ bytes: [UInt8], start: Int, end: Int) {
    self.bytes = bytes
    self.start = start
    self.end = min(end, bytes.count)
    position = start
    low = (position + 1 < self.end) ? Int(bytes[position]) << 8 | Int(bytes[position + 1]) : 0
    position += 2
    if low >= 0xFF00 {
      low = 0xFF00
      self.end = position
    }
    one = Ffv1RangeDecoder.defaultOne
    setZeroFromOne()
  }

  /// Bytes the coder has consumed (its two-byte lookahead included).
  var consumed: Int { position - start }

  mutating func useStates(_ table: [UInt8]) {
    one = table
    setZeroFromOne()
    setCustomZero()
  }

  private mutating func setZeroFromOne() {
    zero = [UInt8](repeating: 0, count: 256)
    for i in 1..<255 { zero[i] = 0 &- one[256 - i] }
  }

  /// A custom transition table also defines the zero transition of the top state.
  private mutating func setCustomZero() { zero[255] = 0 &- one[1] }

  mutating func setEnd(_ newEnd: Int) { end = min(newEnd, bytes.count) }

  @inline(__always)
  private mutating func refill() {
    range <<= 8
    low <<= 8
    if position < end {
      low += Int(bytes[position])
      position += 1
    } else {
      overread += 1
    }
  }

  @inline(__always)
  mutating func bit(_ state: inout UInt8) -> Bool {
    let split = (range * Int(state)) >> 8
    range -= split
    if low < range {
      state = zero[Int(state)]
      if range < 0x100 { refill() }
      return false
    }
    low -= range
    state = one[Int(state)]
    range = split
    if range < 0x100 { refill() }
    return true
  }

  /// A symbol coded with a 32-entry state set: zero flag, unary exponent, mantissa, sign.
  mutating func symbol(_ states: UnsafeMutablePointer<UInt8>, signed: Bool) -> Int {
    if bit(&states[0]) { return 0 }
    var e = 0
    while bit(&states[1 + min(e, 9)]) {
      e += 1
      if e > 31 { return 0 }
    }
    var a = 1
    var i = e - 1
    while i >= 0 {
      a = a + a + (bit(&states[22 + min(i, 9)]) ? 1 : 0)
      i -= 1
    }
    let negative = signed && bit(&states[11 + min(e, 10)])
    return negative ? -a : a
  }

  mutating func symbol(_ states: inout [UInt8], signed: Bool) -> Int {
    states.withUnsafeMutableBufferPointer { symbol($0.baseAddress!, signed: signed) }
  }

  /// The default state transitions (RFC 9043 section 3.8.2.4), built from a probability model.
  static let defaultOne: [UInt8] = {
    var one = [Int](repeating: 0, count: 256)
    let unit: Int64 = 1 << 32
    let factor = Int64(0.05 * Double(unit))
    let maxP = 256 - 8
    var last = 0
    var p = unit / 2
    for _ in 0..<128 {
      var p8 = Int((256 * p + unit / 2) >> 32)
      if p8 <= last { p8 = last + 1 }
      if last > 0, last < 256, p8 <= maxP { one[last] = p8 }
      p += ((unit - p) * factor + unit / 2) >> 32
      last = p8
    }
    for i in (256 - maxP)...maxP where one[i] == 0 {
      var q = (Int64(i) * unit + 128) >> 8
      q += ((unit - q) * factor + unit / 2) >> 32
      var p8 = Int((256 * q + unit / 2) >> 32)
      if p8 <= i { p8 = i + 1 }
      if p8 > maxP { p8 = maxP }
      one[i] = p8
    }
    return one.map { UInt8(truncatingIfNeeded: $0) }
  }()
}

// MARK: - Decoder

final class Ffv1Codec: FrameCodec {
  private struct VlcState {
    var errorSum = 4
    var drift = 0
    var bias = 0
    var count = 1
  }

  private final class PlaneState {
    var table = 0
    var contexts = 0
    var states: [UInt8] = []
    var vlc: [VlcState] = []
  }

  private struct Slice {
    var x = 0, y = 0, w = 0, h = 0
    var planes: [PlaneState] = []
  }

  private let width: Int
  private let height: Int
  private var version = 0
  private var micro = 0
  private var coder = 0
  private var transitions = Ffv1RangeDecoder.defaultOne
  private var colourspace = 0
  private var bits = 8
  private var chroma = true
  private var shiftX = 1
  private var shiftY = 1
  private var alpha = false
  private var planeCount = 2
  private var hSlices = 1
  private var vSlices = 1
  private var quantTables: [[Int32]] = []
  private var contextCounts: [Int] = []
  private var initialStates: [[UInt8]?] = []
  private var errorCheck = 0
  private var crcReference: UInt32 = 0
  private var headerRead = false
  private var slices: [Slice] = []
  private var planes: [[UInt16]] = []
  private let containerBits: Int

  private static let log2Run: [Int] = (0..<41).map { i in i < 16 ? i >> 2 : (i < 24 ? 4 + ((i - 16) >> 1) : i - 16) }

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    guard width > 0, height > 0, width <= 32768, height <= 32768 else { return nil }
    containerBits = config.track.bitDepth ?? 8
    if !config.extra.isEmpty {
      guard readExtra([UInt8](config.extra)) else { return nil }
    }
  }

  func resetCodec() {}

  // MARK: Headers

  private func readQuantTables(_ c: inout Ffv1RangeDecoder) -> ([Int32], Int)? {
    var table = [Int32](repeating: 0, count: 5 * 256)
    var product = 1
    for t in 0..<5 {
      var states = [UInt8](repeating: 128, count: 32)
      var i = 0, v = 0
      while i < 128 {
        let length = c.symbol(&states, signed: false) + 1
        guard length >= 1, length <= 128 - i else { return nil }
        for _ in 0..<length {
          table[t * 256 + i] = Int32(product * v)
          i += 1
        }
        v += 1
      }
      for k in 1..<128 { table[t * 256 + 256 - k] = -table[t * 256 + k] }
      table[t * 256 + 128] = -table[t * 256 + 127]
      product *= 2 * v - 1
      guard product <= 32768 else { return nil }
    }
    return (table, (product + 1) / 2)
  }

  private func readExtra(_ b: [UInt8]) -> Bool {
    var c = Ffv1RangeDecoder(b, start: 0, end: b.count)
    var s = [UInt8](repeating: 128, count: 32)
    version = c.symbol(&s, signed: false)
    guard version >= 2, version <= 3 else { return false }
    if version > 2 {
      c.setEnd(b.count - 4)
      micro = c.symbol(&s, signed: false)
    }
    coder = c.symbol(&s, signed: false)
    if coder == 2 {
      for i in 1..<256 { transitions[i] = UInt8(truncatingIfNeeded: c.symbol(&s, signed: true) + Int(c.one[i])) }
    }
    colourspace = c.symbol(&s, signed: false)
    bits = c.symbol(&s, signed: false)
    chroma = c.bit(&s[0])
    shiftX = c.symbol(&s, signed: false)
    shiftY = c.symbol(&s, signed: false)
    alpha = c.bit(&s[0])
    planeCount = 1 + 1 + (alpha ? 1 : 0)
    hSlices = 1 + c.symbol(&s, signed: false)
    vSlices = 1 + c.symbol(&s, signed: false)
    guard shiftX <= 4, shiftY <= 4, hSlices <= width, vSlices <= height, hSlices * vSlices <= 1024 else { return false }
    let count = c.symbol(&s, signed: false)
    guard count >= 1, count <= 8 else { return false }
    for _ in 0..<count {
      guard let (table, contexts) = readQuantTables(&c) else { return false }
      quantTables.append(table)
      contextCounts.append(contexts)
    }
    var deltaStates = [[UInt8]](repeating: [UInt8](repeating: 128, count: 32), count: 32)
    for i in 0..<count {
      if c.bit(&s[0]) {
        var states = [UInt8](repeating: 0, count: contextCounts[i] * 32)
        for j in 0..<contextCounts[i] {
          for k in 0..<32 {
            let previous = j > 0 ? Int(states[(j - 1) * 32 + k]) : 128
            states[j * 32 + k] = UInt8((previous + c.symbol(&deltaStates[k], signed: true)) & 0xFF)
          }
        }
        initialStates.append(states)
      } else {
        initialStates.append(nil)
      }
    }
    if version > 2 {
      errorCheck = c.symbol(&s, signed: false)
      if errorCheck >= 2 { crcReference = 0x7A8C_4079 }
      if micro >= 3 { _ = c.symbol(&s, signed: false) }
      guard b.count >= 4, Self.crc(b, 0, b.count, initial: crcReference) == crcReference else { return false }
    }
    headerRead = true
    return true
  }

  /// The keyframe header of versions 0 and 1 (parameters and the one quant table set).
  private func readFrameHeader(_ c: inout Ffv1RangeDecoder, _ s: inout [UInt8]) -> Bool {
    if version < 2 {
      let v = c.symbol(&s, signed: false)
      guard v < 2 else { return false }
      version = v
      coder = c.symbol(&s, signed: false)
      if coder == 2 {
        for i in 1..<256 {
          let t = c.symbol(&s, signed: true) + Int(c.one[i])
          guard t >= 1, t <= 255 else { return false }
          transitions[i] = UInt8(t)
        }
      } else {
        transitions = Ffv1RangeDecoder.defaultOne
      }
      colourspace = c.symbol(&s, signed: false)
      bits = version > 0 ? c.symbol(&s, signed: false) : containerBits
      chroma = c.bit(&s[0])
      shiftX = c.symbol(&s, signed: false)
      shiftY = c.symbol(&s, signed: false)
      alpha = c.bit(&s[0])
      planeCount = 2 + (alpha ? 1 : 0)
      guard shiftX <= 4, shiftY <= 4 else { return false }
      guard let (table, contexts) = readQuantTables(&c) else { return false }
      quantTables = [table]
      contextCounts = [contexts]
      initialStates = [nil]
      if slices.count != 1 || slices[0].planes.count != planeCount {
        slices = [Slice(x: 0, y: 0, w: width, h: height, planes: (0..<planeCount).map { _ in PlaneState() })]
      }
      for p in slices[0].planes { p.table = 0; p.contexts = contexts }
      headerRead = true
    } else if version == 2 {
      let count = c.symbol(&s, signed: false)
      guard count >= 1, count <= hSlices * vSlices else { return false }
      var made: [Slice] = []
      for i in 0..<count {
        let sx = c.symbol(&s, signed: false), sy = c.symbol(&s, signed: false)
        let sw = c.symbol(&s, signed: false) + 1, sh = c.symbol(&s, signed: false) + 1
        guard sx + sw <= hSlices, sy + sh <= vSlices else { return false }
        var slice = Slice()
        slice.x = sx * width / hSlices
        slice.y = sy * height / vSlices
        slice.w = (sx + sw) * width / hSlices - slice.x
        slice.h = (sy + sh) * height / vSlices - slice.y
        slice.planes = i < slices.count && slices[i].planes.count == planeCount ? slices[i].planes : (0..<planeCount).map { _ in PlaneState() }
        for p in slice.planes {
          let idx = c.symbol(&s, signed: false)
          guard idx < quantTables.count else { return false }
          p.table = idx
          p.contexts = contextCounts[idx]
        }
        made.append(slice)
      }
      slices = made
    }
    return true
  }

  // MARK: Frames

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet)
    guard b.count >= 2 else { return nil }
    var c = Ffv1RangeDecoder(b, start: 0, end: b.count)
    var keyState: UInt8 = 128
    let key = c.bit(&keyState)
    var s = [UInt8](repeating: 128, count: 32)
    if key {
      guard readFrameHeader(&c, &s) else {
        headerRead = false
        return nil
      }
    } else if !headerRead || slices.isEmpty && version < 3 {
      return nil
    }
    guard layoutSupported else { return nil }
    allocatePlanes()
    // Slice positions: version 3 slices end with a 24-bit size (and a CRC trailer), found from
    // the end of the packet; earlier versions have one slice, or the header's list.
    let trailer = 3 + (errorCheck != 0 ? 5 : 0)
    var ranges: [(start: Int, end: Int)] = []
    if version > 2 {
      var end = b.count
      while ranges.count < 1024, end - trailer > 0 {
        let size = Int(b[end - trailer]) << 16 | Int(b[end - trailer + 1]) << 8 | Int(b[end - trailer + 2])
        guard size + trailer <= end else { break }
        ranges.insert((end - size - trailer, end), at: 0)
        end -= size + trailer
      }
      guard !ranges.isEmpty else { return nil }
      // The first slice starts at the packet's start (after the frame header it shares).
      ranges[0].start = 0
      if slices.count != ranges.count {
        slices = (0..<ranges.count).map { _ in Slice(planes: (0..<planeCount).map { _ in PlaneState() }) }
      }
    } else {
      var end = b.count
      var list: [(Int, Int)] = []
      for i in stride(from: slices.count - 1, through: 0, by: -1) {
        if i == 0 {
          list.insert((0, end), at: 0)
        } else {
          guard end >= trailer else { return nil }
          let size = Int(b[end - trailer]) << 16 | Int(b[end - trailer + 1]) << 8 | Int(b[end - trailer + 2])
          guard size + trailer <= end else { return nil }
          list.insert((end - size - trailer, end), at: 0)
          end -= size + trailer
        }
      }
      ranges = list
    }
    for i in 0..<slices.count {
      let r = ranges[i]
      var damaged = false
      if errorCheck != 0, Self.crc(b, r.start, r.end, initial: crcReference) != crcReference { damaged = true }
      var coderOfSlice: Ffv1RangeDecoder
      if i == 0 {
        coderOfSlice = c
        coderOfSlice.setEnd(r.end)
      } else {
        coderOfSlice = Ffv1RangeDecoder(b, start: r.start, end: r.end)
      }
      if damaged { continue }
      decodeSlice(i, &coderOfSlice, b, key: key)
    }
    return output()
  }

  private var layoutSupported: Bool {
    guard bits >= 8 || bits == 0, bits <= 16 else { return false }
    if colourspace == 1 { return shiftX == 0 && shiftY == 0 }
    return colourspace == 0
  }

  private var sampleBits: Int { bits == 0 ? 8 : bits }

  private func planeSize(_ p: Int) -> (Int, Int) {
    if colourspace == 0, chroma, p == 1 || p == 2 {
      return ((width + (1 << shiftX) - 1) >> shiftX, (height + (1 << shiftY) - 1) >> shiftY)
    }
    return (width, height)
  }

  private var outputPlanes: Int {
    if colourspace == 1 { return 3 + (alpha ? 1 : 0) }
    return 1 + (chroma ? 2 : 0) + (alpha ? 1 : 0)
  }

  private func allocatePlanes() {
    guard planes.count != outputPlanes else { return }
    planes = (0..<outputPlanes).map { let (w, h) = planeSize($0); return [UInt16](repeating: 0, count: w * h) }
  }

  private func output() -> DecodedFrame {
    let layout: DecodedFrame.Layout = colourspace == 1 ? .gbr : (chroma ? .yuv(shiftX: shiftX, shiftY: shiftY) : .gray)
    var f = DecodedFrame(layout: layout, width: width, height: height, depth: sampleBits, hasAlpha: alpha)
    if sampleBits > 8 { f.planes16 = planes } else { f.planes8 = planes.map { $0.map { UInt8(truncatingIfNeeded: $0) } } }
    return f
  }

  // MARK: Slices

  private func decodeSlice(_ index: Int, _ c: inout Ffv1RangeDecoder, _ b: [UInt8], key: Bool) {
    var slice = slices[index]
    // Custom transitions apply from the slice header on.
    if coder == 2 { c.useStates(transitions) }
    if version > 2 {
      var s = [UInt8](repeating: 128, count: 32)
      let sx = c.symbol(&s, signed: false), sy = c.symbol(&s, signed: false)
      let sw = c.symbol(&s, signed: false) + 1, sh = c.symbol(&s, signed: false) + 1
      guard sx + sw <= hSlices, sy + sh <= vSlices else { return }
      slice.x = sx * width / hSlices
      slice.y = sy * height / vSlices
      slice.w = (sx + sw) * width / hSlices - slice.x
      slice.h = (sy + sh) * height / vSlices - slice.y
      for p in slice.planes {
        let idx = c.symbol(&s, signed: false)
        guard idx < quantTables.count else { return }
        if p.contexts < contextCounts[idx] { p.states = []; p.vlc = [] }
        p.table = idx
        p.contexts = contextCounts[idx]
      }
      _ = c.symbol(&s, signed: false) // picture structure (field order)
      _ = c.symbol(&s, signed: false) // sample aspect ratio
      _ = c.symbol(&s, signed: false)
      slices[index] = slice
    }
    guard slice.w > 0, slice.h > 0 else { return }
    for p in slice.planes {
      if coder != 0 {
        if p.states.count != p.contexts * 32 || key {
          if let initial = initialStates[p.table], initial.count == p.contexts * 32 {
            p.states = initial
          } else {
            p.states = [UInt8](repeating: 128, count: p.contexts * 32)
          }
        }
      } else if p.vlc.count != p.contexts || key {
        p.vlc = [VlcState](repeating: VlcState(), count: p.contexts)
      }
    }
    // Golomb-Rice slices: the bits start where the range-coded slice header ends (one byte of the
    // coder's lookahead is given back).
    var padded = [UInt8](repeating: 0, count: videoBitPadding)
    if coder == 0 {
      if version == 3, micro >= 2 {
        var st: UInt8 = 129
        _ = c.bit(&st)
      }
      let skip = version > 2 || (slice.x == 0 && slice.y == 0) ? c.consumed - 1 : 0
      let start = min(c.start + skip, c.end)
      padded = Array(b[start..<c.end]) + padded
    }
    padded.withUnsafeBufferPointer { buf in
      var g = VideoBitReader(buf.baseAddress!, count: buf.count - videoBitPadding)
      if colourspace == 0 {
        let cw = (slice.w + (1 << shiftX) - 1) >> shiftX, ch = (slice.h + (1 << shiftY) - 1) >> shiftY
        let cx = slice.x >> shiftX, cy = slice.y >> shiftY
        var out = 0
        plane(&c, &g, 0, slice.planes[0], x: slice.x, y: slice.y, w: slice.w, h: slice.h)
        out += 1
        if chroma {
          plane(&c, &g, 1, slice.planes[1], x: cx, y: cy, w: cw, h: ch)
          plane(&c, &g, 2, slice.planes[1], x: cx, y: cy, w: cw, h: ch)
          out = 3
        }
        if alpha {
          let context = chroma ? 2 : 1
          plane(&c, &g, out, slice.planes[min(context, slice.planes.count - 1)], x: slice.x, y: slice.y, w: slice.w, h: slice.h)
        }
      } else {
        rgb(&c, &g, slice)
      }
    }
  }

  /// Two line buffers per plane (width + 6, the samples at offset 3) swapped every row: the
  /// buffer a row decodes into still holds the row two above, which five-input contexts read.
  private func plane(_ c: inout Ffv1RangeDecoder, _ g: inout VideoBitReader, _ index: Int, _ state: PlaneState,
                     x: Int, y: Int, w: Int, h: Int) {
    let (pw, _) = planeSize(index)
    var buffer = [Int32](repeating: 0, count: 2 * (w + 6))
    var runIndex = 0
    buffer.withUnsafeMutableBufferPointer { buf in
      var previous = buf.baseAddress! + 3, current = buf.baseAddress! + w + 9
      for row in 0..<h {
        swap(&previous, &current)
        current[-1] = previous[0]
        previous[w] = previous[w - 1]
        line(&c, &g, current, previous, w, state, bits: sampleBits, runIndex: &runIndex)
        let base = (y + row) * pw + x
        planes[index].withUnsafeMutableBufferPointer { out in
          for k in 0..<w { out[base + k] = UInt16(truncatingIfNeeded: current[k]) }
        }
      }
    }
  }

  /// RGB: G, B, R (, A) lines interleaved per row, coded as G' = G + (B' + R') / 4 with
  /// B' = B − G, R' = R − G offset by 2^bits, at one bit more than the samples.
  private func rgb(_ c: inout Ffv1RangeDecoder, _ g: inout VideoBitReader, _ slice: Slice) {
    let w = slice.w
    let count = 3 + (alpha ? 1 : 0)
    let offset = Int32(1 << sampleBits)
    var buffers = [Int32](repeating: 0, count: count * 2 * (w + 6))
    var runIndex = 0
    buffers.withUnsafeMutableBufferPointer { buf in
      var pointers: [(UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>)] = (0..<count).map { p in
        (buf.baseAddress! + p * 2 * (w + 6) + 3, buf.baseAddress! + (p * 2 + 1) * (w + 6) + 3)
      }
      for row in 0..<slice.h {
        for p in 0..<count {
          var (previous, current) = pointers[p]
          swap(&previous, &current)
          pointers[p] = (previous, current)
          current[-1] = previous[0]
          previous[w] = previous[w - 1]
          line(&c, &g, current, previous, w, slice.planes[(p + 1) / 2], bits: sampleBits + 1, runIndex: &runIndex)
        }
        let base = (slice.y + row) * width + slice.x
        let gp = pointers[0].1, bp = pointers[1].1, rp = pointers[2].1
        for k in 0..<w {
          var bb = bp[k] - offset, rr = rp[k] - offset
          let gg = gp[k] - ((bb + rr) >> 2)
          bb += gg
          rr += gg
          // Between 9 and 15 bits without alpha the first two planes come out swapped.
          let swapped = sampleBits > 8 && sampleBits < 16 && !alpha
          planes[swapped ? 1 : 0][base + k] = UInt16(truncatingIfNeeded: gg)
          planes[swapped ? 0 : 1][base + k] = UInt16(truncatingIfNeeded: bb)
          planes[2][base + k] = UInt16(truncatingIfNeeded: rr)
          if alpha { planes[3][base + k] = UInt16(truncatingIfNeeded: pointers[3].1[k]) }
        }
      }
    }
  }

  @inline(__always)
  private static func median(_ a: Int32, _ b: Int32, _ c: Int32) -> Int32 { max(min(a, b), min(max(a, b), c)) }

  private func line(_ c: inout Ffv1RangeDecoder, _ g: inout VideoBitReader, _ cur: UnsafeMutablePointer<Int32>,
                    _ last: UnsafeMutablePointer<Int32>, _ w: Int, _ state: PlaneState, bits: Int, runIndex: inout Int) {
    let mask = Int32((1 << bits) - 1)
    quantTables[state.table].withUnsafeBufferPointer { q in
      let fiveInputs = q[3 * 256 + 127] != 0 || q[4 * 256 + 127] != 0
      @inline(__always) func context(_ x: Int) -> Int32 {
        let l = cur[x - 1], lt = last[x - 1], t = last[x], rt = last[x + 1]
        var v = q[Int((l - lt) & 255)] + q[256 + Int((lt - t) & 255)] + q[512 + Int((t - rt) & 255)]
        if fiveInputs {
          // The current buffer still holds the row two above at [x].
          v += q[768 + Int((cur[x - 2] - l) & 255)] + q[1024 + Int((cur[x] - t) & 255)]
        }
        return v
      }
      @inline(__always) func predict(_ x: Int) -> Int32 {
        let l = cur[x - 1], t = last[x]
        return Self.median(l, l &+ t &- last[x - 1], t)
      }
      // 16-bit planar samples live in signed 16-bit line buffers, so predictions see them wrapped.
      let wrap = bits == 16
      @inline(__always) func store(_ v: Int32) -> Int32 { wrap ? Int32(Int16(truncatingIfNeeded: v)) : v }
      if coder != 0 {
        state.states.withUnsafeMutableBufferPointer { states in
          for x in 0..<w {
            var ctx = context(x)
            let negative = ctx < 0
            if negative { ctx = -ctx }
            var diff = Int32(truncatingIfNeeded: c.symbol(states.baseAddress! + Int(ctx) * 32, signed: true))
            if negative { diff = 0 &- diff }
            cur[x] = store((predict(x) &+ diff) & mask)
          }
        }
        return
      }
      var runMode = 0, runCount = 0
      var x = 0
      while x < w {
        var ctx = context(x)
        let negative = ctx < 0
        if negative { ctx = -ctx }
        var diff: Int32
        if ctx == 0, runMode == 0 { runMode = 1 }
        if runMode != 0 {
          if runCount == 0, runMode == 1 {
            if g.bit() == 1 {
              runCount = 1 << Self.log2Run[runIndex]
              if x + runCount <= w { runIndex = min(runIndex + 1, 40) }
            } else {
              runCount = Self.log2Run[runIndex] > 0 ? g.read(Self.log2Run[runIndex]) : 0
              if runIndex > 0 { runIndex -= 1 }
              runMode = 2
            }
          }
          if cur[x - 1] == last[x - 1] {
            while runCount > 1, w - x > 1 {
              cur[x] = last[x]
              x += 1
              runCount -= 1
            }
          } else {
            while runCount > 1, w - x > 1 {
              cur[x] = predict(x)
              x += 1
              runCount -= 1
            }
          }
          runCount -= 1
          if runCount < 0 {
            runMode = 0
            runCount = 0
            diff = vlcSymbol(&g, &state.vlc[Int(ctx)], bits: bits)
            if diff >= 0 { diff += 1 }
          } else {
            diff = 0
          }
        } else {
          diff = vlcSymbol(&g, &state.vlc[Int(ctx)], bits: bits)
        }
        if negative { diff = 0 &- diff }
        cur[x] = store((predict(x) &+ diff) & mask)
        x += 1
      }
    }
  }

  /// One adaptive Golomb-Rice residual (RFC 9043 section 3.8.1).
  private func vlcSymbol(_ g: inout VideoBitReader, _ s: inout VlcState, bits: Int) -> Int32 {
    var k = 0, i = s.count
    while i < s.errorSum {
      k += 1
      i += i
    }
    k = min(k, 20)
    // Unsigned Golomb-Rice with a 12-zero escape to a raw [bits]-bit value.
    var zeros = 0
    while zeros < 12, g.bitsLeft > 0, g.bit() == 0 { zeros += 1 }
    var u: Int
    if zeros < 12 {
      u = zeros << k | (k > 0 ? g.read(k) : 0)
    } else {
      u = g.read(bits) + 11
    }
    var v = (u >> 1) ^ -(u & 1)
    if (2 * s.drift + s.count) < 0 { v = ~v }
    var r = v + s.bias
    // Sign-extend to [bits].
    r = (r << (64 - bits)) >> (64 - bits)
    // Adapt.
    s.errorSum += abs(v)
    var drift = s.drift + v
    var count = s.count
    if count == 128 {
      count >>= 1
      drift >>= 1
      s.errorSum >>= 1
    }
    count += 1
    if drift <= -count {
      s.bias = max(s.bias - 1, -128)
      drift = max(drift + count, -count + 1)
    } else if drift > 0 {
      s.bias = min(s.bias + 1, 127)
      drift = min(drift - count, 0)
    }
    s.drift = drift
    s.count = count
    return Int32(truncatingIfNeeded: r)
  }

  // MARK: CRC

  /// CRC-32 (IEEE polynomial, MSB-first, no final inversion) as the format uses it.
  private static let crcTable: [UInt32] = (0..<256).map { n in
    var c = UInt32(n) << 24
    for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
    return c
  }

  static func crc(_ b: [UInt8], _ start: Int, _ end: Int, initial: UInt32) -> UInt32 {
    var c = initial
    for i in start..<end { c = (c << 8) ^ crcTable[Int((c >> 24) ^ UInt32(b[i]))] }
    return c
  }
}
