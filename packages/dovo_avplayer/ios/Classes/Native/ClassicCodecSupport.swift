// OWNER: NAT-09
//
// Small helpers the classic video decoders share (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro
// and game video"): a bounds-checked byte reader (reads past the end give zeros and set `overrun`,
// so a truncated packet can never read outside its buffer) and the palette store of the 1–8 bit
// formats.

import Foundation

/// Reads bytes from a packet; past the end every read is zero and `overrun` is set.
struct ByteCursor {
  let bytes: [UInt8]
  var position = 0
  private(set) var overrun = false

  init(_ data: Data, from offset: Int = 0) {
    bytes = [UInt8](data)
    position = offset
  }

  init(bytes: [UInt8], from offset: Int = 0) {
    self.bytes = bytes
    position = offset
  }

  var count: Int { bytes.count }
  var left: Int { max(0, bytes.count - position) }
  var atEnd: Bool { position >= bytes.count }

  @inline(__always)
  mutating func u8() -> Int {
    guard position < bytes.count, position >= 0 else {
      overrun = true
      return 0
    }
    let v = Int(bytes[position])
    position += 1
    return v
  }

  @inline(__always)
  mutating func u16be() -> Int { let a = u8(); return a << 8 | u8() }

  @inline(__always)
  mutating func u16le() -> Int { let a = u8(); return a | u8() << 8 }

  mutating func u24be() -> Int { let a = u16be(); return a << 8 | u8() }

  mutating func u32be() -> Int { let a = u16be(); return a << 16 | u16be() }

  mutating func u32le() -> Int { let a = u16le(); return a | u16le() << 16 }

  mutating func skip(_ n: Int) {
    position += max(0, n)
    if position > bytes.count {
      overrun = true
      position = bytes.count
    }
  }
}

/// The 256-entry colour table of a palette codec (0xAARRGGBB), and the picture of indices it colours.
struct IndexedPicture {
  var width: Int
  var height: Int
  var indices: [UInt8]
  var palette: [UInt32]

  init(width: Int, height: Int, palette: [UInt32]?) {
    self.width = width
    self.height = height
    indices = [UInt8](repeating: 0, count: max(0, width * height))
    var table = palette ?? []
    if table.count < 256 { table += [UInt32](repeating: 0xFF00_0000, count: 256 - table.count) }
    self.palette = table
  }

  /// The picture as packed ARGB.
  func frame() -> DecodedFrame {
    var f = DecodedFrame(layout: .argb, width: width, height: height)
    f.packed = palette.withUnsafeBufferPointer { pal in indices.map { pal[Int($0)] } }
    return f
  }
}
