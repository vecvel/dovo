// OWNER: NAT-09
//
// Smacker (`.smk`; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"): the game video
// format of the 1990s and 2000s. The reader (SmackerReader) hands each frame to SmackerCodec as one
// packet laid out by Dovo: a flags byte (bit 1: keyframe), the frame's 256-colour palette (768
// bytes, already updated by the frame's palette chunk), then the video bits.
//
// Video: 4×4 blocks of an 8-bit palette picture, run-coded by block type (two-colour with a
// 16-bit mask, full colour in three layouts for version 4, skip, or a solid colour). Four Huffman
// trees from the file header code the block types, the two-colour pairs, their masks and full
// pixels; each tree yields 16-bit values through two byte trees, and three escape values in each
// name a three-entry cache of recent values. Bits are read LSB first.
//
// Audio (SmackerAudioDecoder): per packet a DPCM stream of 8- or 16-bit mono/stereo samples whose
// byte deltas are Huffman coded with trees sent in the packet; the decoder hands out Float32 PCM.

import CoreMedia
import Foundation

/// LSB-first bits over a byte array (past the end: zeros, and `overrun` set).
struct LsbBitReader {
  private let bytes: [UInt8]
  private let end: Int
  private(set) var position: Int
  private(set) var overrun = false

  init(_ bytes: [UInt8], start: Int = 0, end: Int? = nil) {
    self.bytes = bytes
    self.end = min(end ?? bytes.count, bytes.count) * 8
    position = start * 8
  }

  var bitsLeft: Int { end - position }

  @inline(__always)
  mutating func bit() -> Int {
    guard position < end else {
      overrun = true
      position += 1
      return 0
    }
    let v = Int(bytes[position >> 3] >> UInt8(position & 7)) & 1
    position += 1
    return v
  }

  mutating func read(_ n: Int) -> Int {
    var v = 0
    for k in 0..<n { v |= bit() << k }
    return v
  }
}

/// A byte tree of the format: a pre-order walk where 1 opens a node (left subtree, then right) and
/// 0 is a leaf followed by its 8-bit value. Decoding reads 0 for left, 1 for right.
struct SmackerByteTree {
  /// Nodes: a value (>= 0) or −(index of the right child) for an internal node whose left child
  /// is the next entry.
  private(set) var nodes: [Int] = []

  /// Reads a tree; nil when it is malformed (more than 256 leaves or deeper than 32).
  init?(_ r: inout LsbBitReader) {
    var leaves = 0
    func walk(_ depth: Int) -> Bool {
      guard depth <= 32, !r.overrun else { return false }
      if r.bit() == 0 {
        guard leaves < 256 else { return false }
        leaves += 1
        nodes.append(r.read(8))
        return true
      }
      let me = nodes.count
      nodes.append(0)
      guard walk(depth + 1) else { return false }
      nodes[me] = -nodes.count
      return walk(depth + 1)
    }
    guard walk(0) else { return nil }
  }

  /// A tree that always yields [value].
  init(constant value: Int) { nodes = [value] }

  @inline(__always)
  func decode(_ r: inout LsbBitReader) -> Int {
    var i = 0
    while nodes[i] < 0 {
      if r.bit() == 1 { i = -nodes[i] } else { i += 1 }
      if r.overrun { return 0 }
    }
    return nodes[i]
  }
}

/// A 16-bit value tree of the file header, with its three-entry cache of recent values.
final class SmackerValueTree {
  /// Values, or (high bit set) internal nodes holding the offset of their right subtree.
  private var values: [Int]
  private var recent = [0, 0, 0]
  private static let node = 0x4000_0000

  /// A tree that only ever yields 0 (the file left it out).
  init() {
    values = [0, 0, 0, 0]
    recent = [1, 2, 3]
  }

  init?(_ r: inout LsbBitReader, size: Int) {
    values = []
    var low: SmackerByteTree?, high: SmackerByteTree?
    for half in 0..<2 {
      if r.bit() == 0 {
        if half == 0 { low = SmackerByteTree(constant: 0) } else { high = SmackerByteTree(constant: 0) }
        continue
      }
      guard let tree = SmackerByteTree(&r) else { return nil }
      _ = r.bit()
      if half == 0 { low = tree } else { high = tree }
    }
    guard let low, let high else { return nil }
    let escapes = [r.read(16), r.read(16), r.read(16)]
    var last = [-1, -1, -1]
    let limit = (size + 3) >> 2
    func walk(_ depth: Int) -> Int? {
      guard depth <= 500, values.count < limit, r.bitsLeft > 0 else { return nil }
      if r.bit() == 0 {
        var v = low.decode(&r) | high.decode(&r) << 8
        if let e = escapes.firstIndex(of: v) {
          last[e] = values.count
          v = 0
        }
        values.append(v)
        return 1
      }
      let me = values.count
      values.append(0)
      guard let left = walk(depth + 1) else { return nil }
      values[me] = Self.node | left
      guard let right = walk(depth + 1) else { return nil }
      return left + 1 + right
    }
    guard walk(0) != nil else { return nil }
    _ = r.bit()
    for k in 0..<3 where last[k] < 0 {
      last[k] = values.count
      values.append(0)
    }
    recent = last
  }

  /// Clears the cache entries (at the start of every frame).
  func resetCache() { for k in recent { values[k] = 0 } }

  @inline(__always)
  func decode(_ r: inout LsbBitReader) -> Int {
    var i = 0
    while values[i] & Self.node != 0 {
      if r.bit() == 1 { i += values[i] & ~Self.node }
      i += 1
      if r.overrun || i >= values.count { return 0 }
    }
    let v = values[i]
    if v != values[recent[0]] {
      values[recent[2]] = values[recent[1]]
      values[recent[1]] = values[recent[0]]
      values[recent[0]] = v
    }
    return v
  }
}

final class SmackerCodec: FrameCodec {
  private let width: Int
  private let height: Int
  private let version4: Bool
  private var picture: [UInt8]
  private let maps: SmackerValueTree
  private let pairs: SmackerValueTree
  private let full: SmackerValueTree
  private let types: SmackerValueTree

  /// The block run lengths of the type codes.
  private static let runs: [Int] = (0..<64).map { $0 < 59 ? $0 + 1 : 128 << ($0 - 59) }

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    let e = [UInt8](config.extra)
    // The reader's codec data: the file signature, the four tree sizes, the tree bits.
    guard width > 0, height > 0, width <= 8192, height <= 8192, e.count > 20 else { return nil }
    version4 = e[3] == 0x34
    picture = [UInt8](repeating: 0, count: width * height)
    let sizes = (0..<4).map { Bytes.u32le(e, 4 + 4 * $0) }
    var r = LsbBitReader(e, start: 20)
    var trees: [SmackerValueTree] = []
    for size in sizes {
      if r.bit() == 0 {
        trees.append(SmackerValueTree())
      } else {
        guard let tree = SmackerValueTree(&r, size: size) else { return nil }
        trees.append(tree)
      }
    }
    maps = trees[0]
    pairs = trees[1]
    full = trees[2]
    types = trees[3]
  }

  func resetCodec() {}

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    let b = [UInt8](packet)
    guard b.count > 769 else { return nil }
    var palette = [UInt32](repeating: 0, count: 256)
    for i in 0..<256 {
      palette[i] = 0xFF00_0000 | UInt32(b[1 + 3 * i]) << 16 | UInt32(b[2 + 3 * i]) << 8 | UInt32(b[3 + 3 * i])
    }
    for tree in [maps, pairs, full, types] { tree.resetCache() }
    var r = LsbBitReader(b, start: 769)
    let columns = width >> 2, blocks = columns * (height >> 2)
    var block = 0
    @inline(__always) func origin(_ n: Int) -> Int { (n / columns) * 4 * width + (n % columns) * 4 }
    while block < blocks, !r.overrun {
      let type = types.decode(&r)
      var run = Self.runs[(type >> 2) & 0x3F]
      switch type & 3 {
      case 0:
        // Two colours and a mask, low bits first, rows top to bottom.
        while run > 0, block < blocks {
          let colours = pairs.decode(&r)
          var mask = maps.decode(&r)
          let hi = UInt8(colours >> 8), lo = UInt8(colours & 0xFF)
          let o = origin(block)
          for y in 0..<4 {
            for x in 0..<4 { picture[o + y * width + x] = mask & (1 << x) != 0 ? hi : lo }
            mask >>= 4
          }
          block += 1
          run -= 1
        }
      case 1:
        var mode = 0
        if version4 {
          if r.bit() == 1 { mode = 1 } else if r.bit() == 1 { mode = 2 }
        }
        while run > 0, block < blocks {
          let o = origin(block)
          switch mode {
          case 0:
            for y in 0..<4 {
              let right = full.decode(&r), left = full.decode(&r)
              let row = o + y * width
              picture[row] = UInt8(left & 0xFF); picture[row + 1] = UInt8(left >> 8)
              picture[row + 2] = UInt8(right & 0xFF); picture[row + 3] = UInt8(right >> 8)
            }
          case 1:
            // Two values, each covering a 4×2 band as two 2×2 halves.
            for band in 0..<2 {
              let v = full.decode(&r)
              for y in 0..<2 {
                let row = o + (band * 2 + y) * width
                picture[row] = UInt8(v & 0xFF); picture[row + 1] = UInt8(v & 0xFF)
                picture[row + 2] = UInt8(v >> 8); picture[row + 3] = UInt8(v >> 8)
              }
            }
          default:
            // Two pixel pairs per two-row band.
            for band in 0..<2 {
              let right = full.decode(&r), left = full.decode(&r)
              for y in 0..<2 {
                let row = o + (band * 2 + y) * width
                picture[row] = UInt8(left & 0xFF); picture[row + 1] = UInt8(left >> 8)
                picture[row + 2] = UInt8(right & 0xFF); picture[row + 3] = UInt8(right >> 8)
              }
            }
          }
          block += 1
          run -= 1
        }
      case 2:
        block += min(run, blocks - block)
      default:
        let v = UInt8(type >> 8)
        while run > 0, block < blocks {
          let o = origin(block)
          for y in 0..<4 { for x in 0..<4 { picture[o + y * width + x] = v } }
          block += 1
          run -= 1
        }
      }
    }
    var f = DecodedFrame(layout: .argb, width: width, height: height)
    f.packed = picture.map { palette[Int($0)] }
    return f
  }
}

/// Smacker's packed audio: Float32 PCM out.
final class SmackerAudioDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  private let sixteenBit: Bool

  init?(sampleRate: Double, channels: Int, bits: Int) {
    guard sampleRate > 0, channels == 1 || channels == 2,
          let format = NativePcm.format(rate: sampleRate, speakers: LinearPcmDecoder.speakers(channels)) else { return nil }
    self.sampleRate = sampleRate
    self.channels = channels
    sixteenBit = bits == 16
    outputFormat = format
  }

  func reset() {}

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let pcm = Self.unpack([UInt8](packet), channels: channels, sixteenBit: sixteenBit), !pcm.isEmpty else { return nil }
    let frames = pcm.count / channels
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  /// The packet's samples, interleaved, scaled to ±1.
  static func unpack(_ b: [UInt8], channels: Int, sixteenBit: Bool) -> [Float]? {
    guard b.count > 4 else { return nil }
    let size = Bytes.u32le(b, 0)
    guard size <= 1 << 24 else { return nil }
    var r = LsbBitReader(b, start: 4)
    guard r.bit() == 1 else { return [] }
    let stereo = r.bit(), wide = r.bit()
    guard stereo == (channels == 2 ? 1 : 0), wide == (sixteenBit ? 1 : 0) else { return nil }
    let bytesPerSample = wide + 1, perFrame = channels * bytesPerSample
    guard size % perFrame == 0 else { return nil }
    var trees: [SmackerByteTree] = []
    for _ in 0..<(1 << (wide + stereo)) {
      _ = r.bit()
      guard let tree = SmackerByteTree(&r) else { return nil }
      _ = r.bit()
      trees.append(tree)
    }
    var out = [Float](repeating: 0, count: size / bytesPerSample)
    if wide == 1 {
      // Initial values high byte first (stored byte-swapped), last channel first.
      var predictor = [Int](repeating: 0, count: 2)
      for c in stride(from: stereo, through: 0, by: -1) {
        let v = r.read(16)
        predictor[c] = Int(Int16(bitPattern: UInt16(truncatingIfNeeded: (v & 0xFF) << 8 | v >> 8)))
      }
      for c in 0...stereo { out[c] = Float(predictor[c]) / 32768 }
      var i = stereo + 1
      while i < out.count {
        let c = i & stereo
        let delta = trees[2 * c].decode(&r) | trees[2 * c + 1].decode(&r) << 8
        predictor[c] = Int(Int16(truncatingIfNeeded: predictor[c] + delta))
        out[i] = Float(predictor[c]) / 32768
        i += 1
      }
    } else {
      var predictor = [Int](repeating: 0, count: 2)
      for c in stride(from: stereo, through: 0, by: -1) { predictor[c] = r.read(8) }
      for c in 0...stereo { out[c] = (Float(predictor[c]) - 128) / 128 }
      var i = stereo + 1
      while i < out.count {
        let c = i & stereo
        predictor[c] = (predictor[c] + trees[c].decode(&r)) & 0xFF
        out[i] = (Float(predictor[c]) - 128) / 128
        i += 1
      }
    }
    return out
  }
}
