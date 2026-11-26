// OWNER: NAT-08
//
// AAC in LATM inside LOAS (ISO/IEC 14496-3 §1.7), the framing of MPEG-TS stream type 0x11 used by
// DVB broadcasts (docs/v1.2/player/NATIVE_ENGINE.md, step 5): AudioSyncStream frames (0x2B7 sync,
// 13-bit length) carry AudioMuxElements whose StreamMuxConfig holds the AudioSpecificConfig. The
// framer hands out raw AAC access units with that configuration, as Matroska stores AAC.
//
// Supported: audioMuxVersion 0 and 1 (not 1/1), one programme and one layer, frameLengthType 0
// (byte-counted payloads), any number of subframes; configurations with a program config element.

import Foundation

final class LatmFramer {
  struct Frame {
    let data: Data
    let ptsNs: Int64?
    /// The AudioSpecificConfig in force.
    let config: Data
    let sampleRate: Double
    let channels: Int
    var durationNs: Int64 { sampleRate > 0 ? Int64(1024 / sampleRate * 1_000_000_000) : 0 }
  }

  private var buffer: [UInt8] = []
  private var marks: [(offset: Int, ptsNs: Int64)] = []
  private var consumed = 0
  private var nextPtsNs: Int64?
  private var ready: [Frame] = []
  private var readyHead = 0
  // The stream mux configuration.
  private var config: Data?
  private var sampleRate: Double = 0
  private var channels = 0
  private var muxVersion = 0
  private var subframes = 1
  private var frameLengthType = 0

  func reset() {
    buffer.removeAll(keepingCapacity: true)
    marks.removeAll()
    consumed = 0
    nextPtsNs = nil
    ready.removeAll()
    readyHead = 0
  }

  func push(_ bytes: UnsafeRawBufferPointer, ptsNs: Int64?) {
    if let ptsNs { marks.append((consumed + buffer.count, ptsNs)) }
    buffer.append(contentsOf: bytes)
    split()
  }

  func next() -> Frame? {
    guard readyHead < ready.count else {
      ready.removeAll(keepingCapacity: true)
      readyHead = 0
      return nil
    }
    readyHead += 1
    return ready[readyHead - 1]
  }

  /// Every whole AudioSyncStream frame in the buffer.
  private func split() {
    var i = 0
    while i + 3 <= buffer.count {
      guard buffer[i] == 0x56, buffer[i + 1] & 0xE0 == 0xE0 else {
        i += 1
        continue
      }
      let length = Int(buffer[i + 1] & 0x1F) << 8 | Int(buffer[i + 2])
      guard i + 3 + length <= buffer.count else { break }
      let start = consumed + i
      var pts: Int64?
      while let first = marks.first, first.offset <= start {
        pts = first.ptsNs
        marks.removeFirst()
      }
      if let pts { nextPtsNs = pts }
      element(Array(buffer[(i + 3)..<(i + 3 + length)]))
      i += 3 + length
    }
    if i > 0 {
      buffer.removeFirst(i)
      consumed += i
    }
  }

  /// One AudioMuxElement with muxConfigPresent = 1.
  private func element(_ bytes: [UInt8]) {
    var r = BitCursor(bytes)
    if !r.flag() { guard readStreamMuxConfig(&r) else { config = nil; return } }
    guard let config, muxVersion == 0 || muxVersion == 1, frameLengthType == 0 else { return }
    for _ in 0..<subframes {
      var length = 0
      while true {
        let b = r.read(8)
        length += b
        if b != 255 || r.overrun { break }
      }
      guard length > 0, r.remaining >= length * 8 else { return }
      var payload = [UInt8](repeating: 0, count: length)
      for k in 0..<length { payload[k] = UInt8(r.read(8)) }
      let frame = Frame(data: Data(payload), ptsNs: nextPtsNs, config: config, sampleRate: sampleRate, channels: channels)
      if let pts = nextPtsNs { nextPtsNs = pts + frame.durationNs }
      ready.append(frame)
    }
  }

  private static func latmValue(_ r: inout BitCursor) -> Int {
    let bytes = r.read(2)
    var v = 0
    for _ in 0...bytes { v = v << 8 | r.read(8) }
    return v
  }

  private func readStreamMuxConfig(_ r: inout BitCursor) -> Bool {
    muxVersion = r.read(1)
    if muxVersion == 1 {
      guard r.read(1) == 0 else { return false } // audioMuxVersionA
      _ = Self.latmValue(&r) // taraBufferFullness
    }
    r.skip(1) // allStreamsSameTimeFraming
    subframes = r.read(6) + 1
    guard r.read(4) == 0, r.read(3) == 0 else { return false } // one programme, one layer
    let ascStart: Int
    var ascEnd: Int
    if muxVersion == 0 {
      ascStart = r.position
      guard let info = Self.parseAsc(&r) else { return false }
      ascEnd = r.position
      sampleRate = info.rate
      channels = info.channels
    } else {
      let length = Self.latmValue(&r)
      ascStart = r.position
      var probe = r
      guard let info = Self.parseAsc(&probe) else { return false }
      ascEnd = probe.position
      sampleRate = info.rate
      channels = info.channels
      r.skip(length)
      ascEnd = min(ascEnd, ascStart + length)
    }
    config = r.bits(from: ascStart, to: ascEnd)
    frameLengthType = r.read(3)
    switch frameLengthType {
    case 0: r.skip(8)
    case 1: r.skip(9)
    default: return false
    }
    if r.flag() { // otherDataPresent
      if muxVersion == 1 {
        _ = Self.latmValue(&r)
      } else {
        var more = true
        while more, !r.overrun {
          more = r.flag()
          r.skip(8)
        }
      }
    }
    if r.flag() { r.skip(8) } // CRC
    return !r.overrun
  }

  private static let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025,
                                        8000, 7350]

  /// An AudioSpecificConfig: the core rate and the channel count (the reader ends past it).
  static func parseAsc(_ r: inout BitCursor) -> (rate: Double, channels: Int)? {
    let start = r.position
    func objectType() -> Int {
      let t = r.read(5)
      return t == 31 ? 32 + r.read(6) : t
    }
    func rate() -> Double? {
      let index = r.read(4)
      if index == 15 { return Double(r.read(24)) }
      return index < rates.count ? rates[index] : nil
    }
    var aot = objectType()
    guard let core = rate() else { return nil }
    var channelConfig = r.read(4)
    if aot == 5 || aot == 29 {
      _ = rate()
      aot = objectType()
      if aot == 22 { channelConfig = r.read(4) }
    }
    var channels = channelConfig == 7 ? 8 : channelConfig
    switch aot {
    case 1, 2, 3, 4, 6, 7, 17, 19, 20, 21, 22, 23:
      r.skip(1) // frameLengthFlag
      if r.flag() { r.skip(14) } // coreCoderDelay
      let extensionFlag = r.flag()
      if channelConfig == 0 { channels = programConfig(&r, ascStart: start) }
      if aot == 6 || aot == 20 { r.skip(3) }
      if extensionFlag {
        if aot == 22 { r.skip(5 + 11) }
        if [17, 19, 20, 23].contains(aot) { r.skip(3) }
        r.skip(1)
      }
    default:
      return nil
    }
    if [17, 19, 20, 21, 22, 23, 24, 25, 26, 27, 39].contains(aot) {
      guard r.read(2) < 2 else { return nil }
    }
    guard !r.overrun, channels > 0 else { return nil }
    return (core, channels)
  }

  /// program_config_element(): its channel count.
  private static func programConfig(_ r: inout BitCursor, ascStart: Int) -> Int {
    r.skip(4 + 2 + 4)
    let front = r.read(4), side = r.read(4), back = r.read(4), lfe = r.read(2), assoc = r.read(3), cc = r.read(4)
    if r.flag() { r.skip(4) }
    if r.flag() { r.skip(4) }
    if r.flag() { r.skip(3) }
    var channels = 0
    for _ in 0..<(front + side + back) {
      channels += r.flag() ? 2 : 1
      r.skip(4)
    }
    channels += lfe
    r.skip(lfe * 4 + assoc * 4 + cc * 5)
    let offset = (r.position - ascStart) & 7
    if offset != 0 { r.skip(8 - offset) }
    r.skip(r.read(8) * 8)
    return channels
  }
}

/// Big-endian bit reads over bytes (zeros past the end).
struct BitCursor {
  private let bytes: [UInt8]
  private(set) var position = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  var remaining: Int { bytes.count * 8 - position }
  var overrun: Bool { position > bytes.count * 8 }

  mutating func skip(_ n: Int) { position += n }

  mutating func flag() -> Bool { read(1) == 1 }

  mutating func read(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n {
      let byte = position >> 3
      let bit = byte < bytes.count ? Int(bytes[byte] >> (7 - UInt8(position & 7))) & 1 : 0
      v = v << 1 | bit
      position += 1
    }
    return v
  }

  /// The bits [from, to) packed into bytes (the last one zero-padded).
  func bits(from: Int, to: Int) -> Data {
    var copy = self
    copy.position = from
    var out = Data()
    var left = max(0, to - from)
    while left > 0 {
      let n = min(8, left)
      out.append(UInt8(copy.read(n) << (8 - n)))
      left -= n
    }
    return out
  }
}
