// OWNER: NAT-07
//
// Plain audio files (docs/v1.2/player/NATIVE_ENGINE.md, raw streams; framework in
// ElementaryStreams.swift):
//
// - WAV (RIFF WAVE), RF64 and BW64 (the ds64 chunk's 64-bit sizes, so files past 4 GB work), and
//   Wave64 (GUID chunks with 64-bit sizes). The fmt chunk is a WAVEFORMATEX / EXTENSIBLE read by
//   RiffFormats; a data chunk whose size is 0 or 0xFFFFFFFF (a recording that never finished), or
//   that a plain RIFF file's 32-bit size can't hold, runs to the end of the file. MP3, AC-3, DTS
//   and ADTS inside a WAV are walked frame by frame like the raw streams; 16-bit stereo PCM that
//   carries IEC 61937 bursts plays as the compressed audio in them (Iec61937Stream.swift).
// - AIFF and AIFF-C: COMM (the 80-bit extended rate, the compression type) and SSND.
// - CAF: desc, kuki (the codec's magic cookie: AAC esds, ALAC config) and pakt (each packet's size
//   and length; priming and remainder frames become the track's priming and the last packet's
//   padding).
//
// PCM goes out in packets of 4096 frames; fixed-size codec packets one by one. Seeking is
// arithmetic, or a search in the packet table. Nothing is logged (rule 30).

import Foundation

enum PcmFiles {
  /// The reader for a WAV / RF64 / BW64 / Wave64 / AIFF / CAF file, or nil.
  static func open(_ source: MediaByteSource, head h: [UInt8]) -> MediaReader? {
    guard h.count >= 12 else { return nil }
    let tag = String(bytes: h[0..<4], encoding: .isoLatin1) ?? ""
    let form = String(bytes: h[8..<12], encoding: .isoLatin1) ?? ""
    if ["RIFF", "RF64", "BW64"].contains(tag), form == "WAVE" { return wave(source, sixtyFour: tag != "RIFF") }
    if tag == "riff", h.count >= 40, Array(h[4..<16]) == w64Tail, String(bytes: h[24..<28], encoding: .isoLatin1) == "wave" {
      return wave64(source)
    }
    if tag == "FORM", form == "AIFF" || form == "AIFC" { return aiff(source, compressed: form == "AIFC") }
    if tag == "caff" { return caf(source) }
    return nil
  }

  /// The 12 bytes after the first four of Wave64's chunk GUIDs ("riff", "fmt ", "data").
  private static let w64Tail: [UInt8] = [0x2E, 0x91, 0xCF, 0x11, 0xA5, 0xD6, 0x28, 0xDB, 0x04, 0xC1, 0x00, 0x00]
  private static let w64ChunkTail: [UInt8] = [0xF3, 0xAC, 0xD3, 0x11, 0x8C, 0xD1, 0x00, 0xC0, 0x4F, 0x8E, 0xDB, 0x8A]

  // MARK: WAV / RF64

  private static func wave(_ source: MediaByteSource, sixtyFour: Bool) -> MediaReader? {
    var at: Int64 = 12
    var fmt: Data?
    var dataStart: Int64?
    var dataSize: Int64 = 0
    var ds64Data: Int64?
    while at + 8 <= source.size, let h = source.read(at, 8) {
      let b = [UInt8](h)
      let id = String(bytes: b[0..<4], encoding: .isoLatin1) ?? ""
      var size = Int64(Bytes.u32le(b, 4))
      switch id {
      case "ds64":
        if let body = source.read(at + 8, 24) { ds64Data = Bytes.i64le(body, 8) }
      case "fmt ":
        fmt = source.read(at + 8, Int(min(size, 4096)))
      case "data":
        dataStart = at + 8
        if size == 0xFFFF_FFFF, let ds64Data { size = ds64Data }
        if size == 0 || size == 0xFFFF_FFFF || at + 8 + size > source.size { size = source.size - at - 8 }
        // A plain RIFF file grown past 4 GB: its data runs to the end.
        if !sixtyFour, source.size - (at + 8) > 0xFFFF_FFFF { size = source.size - at - 8 }
        dataSize = size
      default:
        break
      }
      if dataStart != nil, fmt != nil { break }
      if id == "data" { size = dataSize }
      at += 8 + size + (size & 1)
    }
    guard let fmt, let dataStart, dataSize > 0, let (track, framing) = RiffFormats.audio(fmt) else { return nil }
    // 16-bit stereo PCM that holds IEC 61937 bursts (AC-3, DTS, MPEG audio): the compressed audio.
    if track.codecId == "A_PCM/INT/LIT", track.channels == 2, track.bitDepth == 16,
       let spdif = Iec61937Stream.open(source, start: dataStart, size: dataSize, rate: track.sampleRate) {
      return spdif
    }
    let blockAlign = fmt.count >= 14 ? Int(Bytes.u16le(fmt, 12)) : 0
    return reader(source, track: track, framing: framing, start: dataStart, size: dataSize, blockAlign: blockAlign)
  }

  private static func wave64(_ source: MediaByteSource) -> MediaReader? {
    var at: Int64 = 40
    var fmt: Data?
    var dataStart: Int64?
    var dataSize: Int64 = 0
    while at + 24 <= source.size, let h = source.read(at, 24) {
      let b = [UInt8](h)
      let id = String(bytes: b[0..<4], encoding: .isoLatin1) ?? ""
      let size = Bytes.i64le(h, 16)
      guard size >= 24 else { return nil }
      if Array(b[4..<16]) == w64ChunkTail {
        if id == "fmt " { fmt = source.read(at + 24, Int(min(size - 24, 4096))) }
        if id == "data" {
          dataStart = at + 24
          dataSize = min(size - 24, source.size - at - 24)
        }
      }
      if dataStart != nil, fmt != nil { break }
      at += (size + 7) & ~7
    }
    guard let fmt, let dataStart, dataSize > 0, let (track, framing) = RiffFormats.audio(fmt) else { return nil }
    let blockAlign = fmt.count >= 14 ? Int(Bytes.u16le(fmt, 12)) : 0
    return reader(source, track: track, framing: framing, start: dataStart, size: dataSize, blockAlign: blockAlign)
  }

  // MARK: AIFF

  private static func aiff(_ source: MediaByteSource, compressed: Bool) -> MediaReader? {
    var at: Int64 = 12
    var track: MediaTrack?
    var bytesPerFrame = 0
    var dataStart: Int64?
    var dataSize: Int64 = 0
    while at + 8 <= source.size, let h = source.read(at, 8) {
      let b = [UInt8](h)
      let id = String(bytes: b[0..<4], encoding: .isoLatin1) ?? ""
      var size = Int64(Bytes.u32be(b, 4))
      if at + 8 + size > source.size { size = source.size - at - 8 }
      if id == "COMM", size >= 18, let body = source.read(at + 8, Int(min(size, 64))) {
        let c = [UInt8](body)
        var t = MediaTrack()
        t.channels = Bytes.u16be(c, 0)
        let bits = Bytes.u16be(c, 6)
        t.sampleRate = extended80(Array(c[8..<18]))
        var type = "NONE"
        if compressed, c.count >= 22 { type = String(bytes: c[18..<22], encoding: .isoLatin1) ?? "NONE" }
        t.bitDepth = bits
        switch type {
        case "NONE", "twos": t.codecId = "A_PCM/INT/BIG"
        case "sowt": t.codecId = "A_PCM/INT/LIT"
        case "in24": t.codecId = "A_PCM/INT/BIG"; t.bitDepth = 24
        case "in32": t.codecId = "A_PCM/INT/BIG"; t.bitDepth = 32
        case "fl32", "FL32": t.codecId = "A_PCM/FLOAT/IEEE/BE"; t.bitDepth = 32
        case "fl64", "FL64": t.codecId = "A_PCM/FLOAT/IEEE/BE"; t.bitDepth = 64
        default: t.codecId = "A_QUICKTIME/" + type
        }
        // AIFF's 8-bit samples are signed, WAV's aren't: no decoder takes them yet.
        if bits == 8, t.codecId.hasPrefix("A_PCM/INT") { t.codecId = "A_PCM/INT/S8" }
        bytesPerFrame = t.channels * (((t.bitDepth ?? bits) + 7) / 8)
        track = t
      } else if id == "SSND", size >= 8, let body = source.read(at + 8, 8) {
        let offset = Int64(Bytes.u32be([UInt8](body), 0))
        dataStart = at + 16 + offset
        dataSize = size - 8 - offset
      }
      at += 8 + size + (size & 1)
    }
    guard var t = track, let dataStart, dataSize > 0, t.sampleRate > 0, t.channels > 0 else { return nil }
    t.kind = .audio
    return reader(source, track: t, framing: nil, start: dataStart, size: dataSize, blockAlign: bytesPerFrame)
  }

  /// An IEEE 754 80-bit extended number (AIFF's sample rate).
  static func extended80(_ b: [UInt8]) -> Double {
    guard b.count >= 10 else { return 0 }
    let exponent = Int(b[0] & 0x7F) << 8 | Int(b[1])
    var mantissa: UInt64 = 0
    for k in 2..<10 { mantissa = mantissa << 8 | UInt64(b[k]) }
    guard exponent != 0 || mantissa != 0, exponent != 0x7FFF else { return 0 }
    let value = Double(mantissa) * pow(2, Double(exponent - 16383 - 63))
    return b[0] & 0x80 != 0 ? -value : value
  }

  // MARK: CAF

  private static func caf(_ source: MediaByteSource) -> MediaReader? {
    var at: Int64 = 8
    var desc: [UInt8]?
    var cookie: Data?
    var packetTable: [UInt8]?
    var dataStart: Int64?
    var dataSize: Int64 = 0
    while at + 12 <= source.size, let h = source.read(at, 12) {
      let b = [UInt8](h)
      let id = String(bytes: b[0..<4], encoding: .isoLatin1) ?? ""
      var size = Int64(Bytes.u32be(b, 4)) << 32 | Int64(Bytes.u32be(b, 8))
      if id == "data", size < 0 || size > source.size - at - 12 { size = source.size - at - 12 }
      guard size >= 0 else { return nil }
      // Capped like every 64-bit size (the walk's sum overflowed with a damaged one).
      size = min(size, 1 << 48)
      switch id {
      case "desc": desc = source.read(at + 12, 32).map { [UInt8]($0) }
      case "kuki": cookie = source.read(at + 12, Int(min(size, 1 << 20)))
      case "pakt": packetTable = size < 64 << 20 ? source.read(at + 12, Int(size)).map { [UInt8]($0) } : nil
      case "data":
        dataStart = at + 16 // the edit count first
        dataSize = size - 4
      default: break
      }
      at += 12 + size
    }
    guard let d = desc, d.count >= 32, let dataStart, dataSize > 0 else { return nil }
    var rateBits: UInt64 = 0
    for k in 0..<8 { rateBits = rateBits << 8 | UInt64(d[k]) }
    let rate = Double(bitPattern: rateBits)
    let format = String(bytes: d[8..<12], encoding: .isoLatin1) ?? ""
    let flags = Bytes.u32be(d, 12)
    let bytesPerPacket = Bytes.u32be(d, 16), framesPerPacket = Bytes.u32be(d, 20)
    let channels = Bytes.u32be(d, 24), bits = Bytes.u32be(d, 28)
    guard rate > 0, channels > 0 else { return nil }
    var t = MediaTrack()
    t.kind = .audio
    t.sampleRate = rate
    t.channels = channels
    t.bitDepth = bits > 0 ? bits : nil
    switch format {
    case "lpcm":
      let float = flags & 1 != 0, little = flags & 2 != 0
      t.codecId = float ? (little ? "A_PCM/FLOAT/IEEE" : "A_PCM/FLOAT/IEEE/BE") : (little ? "A_PCM/INT/LIT" : "A_PCM/INT/BIG")
      return reader(source, track: t, framing: nil, start: dataStart, size: dataSize, blockAlign: bytesPerPacket)
    case "aac ":
      t.codecId = "A_AAC"
      t.codecPrivate = cookie.flatMap(esdsDecoderConfig)
    case "alac":
      t.codecId = "A_ALAC"
      t.codecPrivate = cookie
    case ".mp3": t.codecId = "A_MPEG/L3"
    case ".mp2": t.codecId = "A_MPEG/L2"
    case "ac-3": t.codecId = "A_AC3"
    case "ec-3": t.codecId = "A_EAC3"
    case "opus": t.codecId = "A_OPUS"
    case "flac": t.codecId = "A_FLAC"; t.codecPrivate = cookie
    default: t.codecId = "A_QUICKTIME/" + format
    }
    t.number = 1
    if let table = packetTable, table.count >= 24 {
      let count = Int64(Bytes.u32be(table, 0)) << 32 | Int64(Bytes.u32be(table, 4))
      let priming = Bytes.u32be(table, 16), remainder = Bytes.u32be(table, 20)
      var sizes: [Int] = [], frames: [Int] = []
      var p = 24
      func varint() -> Int? {
        var v = 0
        while p < table.count {
          let byte = table[p]
          p += 1
          v = v << 7 | Int(byte & 0x7F)
          if byte & 0x80 == 0 { return v }
        }
        return nil
      }
      for _ in 0..<min(count, 50_000_000) {
        guard let size = bytesPerPacket > 0 ? bytesPerPacket : varint() else { break }
        guard let length = framesPerPacket > 0 ? framesPerPacket : varint() else { break }
        sizes.append(size)
        frames.append(length)
      }
      t.codecDelayNs = clampedInt64(Double(priming) * 1e9 / rate)
      return tableReader(source, track: t, start: dataStart, sizes: sizes, frames: frames, remainder: remainder)
    }
    guard bytesPerPacket > 0, framesPerPacket > 0 else { return nil }
    let count = Int(dataSize / Int64(bytesPerPacket))
    return tableReader(source, track: t, start: dataStart, sizes: [Int](repeating: bytesPerPacket, count: count),
                       frames: [Int](repeating: framesPerPacket, count: count), remainder: 0)
  }

  /// The DecoderSpecificInfo inside an esds-style cookie (CAF's AAC kuki).
  static func esdsDecoderConfig(_ cookie: Data) -> Data? {
    let b = [UInt8](cookie)
    var i = 0
    // ES_Descriptor (3), DecoderConfigDescriptor (4), DecoderSpecificInfo (5): walk into each.
    func descriptor() -> (tag: UInt8, size: Int)? {
      guard i < b.count else { return nil }
      let tag = b[i]
      i += 1
      var size = 0
      for _ in 0..<4 {
        guard i < b.count else { return nil }
        let byte = b[i]
        i += 1
        size = size << 7 | Int(byte & 0x7F)
        if byte & 0x80 == 0 { break }
      }
      return (tag, size)
    }
    while let d = descriptor() {
      switch d.tag {
      case 3:
        guard i + 3 <= b.count else { return nil }
        let flags = b[i + 2]
        i += 3
        if flags & 0x80 != 0 { i += 2 }
        if flags & 0x40 != 0, i < b.count { i += 1 + Int(b[i]) }
        if flags & 0x20 != 0 { i += 2 }
      case 4: i += 13
      case 5:
        guard i + d.size <= b.count else { return nil }
        return Data(b[i..<(i + d.size)])
      default: i += d.size
      }
    }
    return nil
  }

  // MARK: Readers

  /// PCM in packets of 4096 frames, fixed-size codec blocks, or header-framed codecs.
  private static func reader(_ source: MediaByteSource, track: MediaTrack, framing: AudioFrameKind?, start: Int64,
                             size: Int64, blockAlign: Int) -> MediaReader? {
    var t = track
    t.number = 1
    t.kind = .audio
    if let framing {
      let framer = HeaderAudioFramer(source: source, kind: framing, start: start, end: start + size)
      guard let first = framer.next() else { return nil }
      let packetizer = ElementaryPacketizer(source: source, track: t)
      if let header = source.read(first.offset, min(first.size, 64 * 1024)), case .frame(let h)? = header.withUnsafeBytes({
        Optional(AudioFrameParser.header(framing, $0, 0))
      }) {
        t.sampleRate = h.sampleRate
        t.channels = h.channels
        t.codecId = h.codecId
        if framing == .adts { t.codecPrivate = h.config }
      }
      framer.restart(at: ElementarySeekPoint(offset: -1, ns: 0))
      let index = ElementarySeekIndex()
      let duration = index.buildNow(with: HeaderAudioFramer(source: source, kind: framing, start: start, end: start + size))
      return ElementaryStreamReader(container: .audioFile, track: t, durationNs: duration, framer: framer, index: index,
                                    packetizer: packetizer)
    }
    guard blockAlign > 0, t.sampleRate > 0 else { return nil }
    let pcm = t.codecId.hasPrefix("A_PCM")
    // PCM: a block is one frame of every channel; other fixed-size codecs: one coded block.
    let framesPerBlock = pcm ? 1 : max(1, Int(Double(blockAlign) * 8 / Double(max(t.channels * (t.bitDepth ?? 4), 1))))
    let blocksPerPacket = pcm ? 4096 : 1
    let framer = BlockFramer(start: start, size: size, blockBytes: blockAlign, framesPerBlock: framesPerBlock,
                             blocksPerPacket: blocksPerPacket, rate: t.sampleRate)
    let total = size / Int64(blockAlign) * Int64(framesPerBlock)
    let duration = clampedInt64(Double(total) * 1e9 / t.sampleRate)
    return ElementaryStreamReader(container: .audioFile, track: t, durationNs: duration, framer: framer, index: nil,
                                  directSeek: { framer.point(atNs: $0) },
                                  packetizer: ElementaryPacketizer(source: source, track: t))
  }

  private static func tableReader(_ source: MediaByteSource, track: MediaTrack, start: Int64, sizes: [Int], frames: [Int],
                                  remainder: Int) -> MediaReader? {
    guard !sizes.isEmpty, track.sampleRate > 0 else { return nil }
    let framer = TableFramer(start: start, sizes: sizes, frames: frames, rate: track.sampleRate, remainder: remainder)
    let duration = clampedInt64(Double(framer.totalFrames) * 1e9 / track.sampleRate)
    return ElementaryStreamReader(container: .audioFile, track: track, durationNs: duration, framer: framer, index: nil,
                                  directSeek: { framer.point(atNs: $0) },
                                  packetizer: TrimmedTablePacketizer(source: source, track: track, framer: framer))
  }
}

/// Fixed-size blocks, several to a packet.
final class BlockFramer: ElementaryFramer {
  private let start: Int64
  private let size: Int64
  private let blockBytes: Int
  private let framesPerBlock: Int
  private let blocksPerPacket: Int
  private let rate: Double
  private var block: Int64 = 0

  init(start: Int64, size: Int64, blockBytes: Int, framesPerBlock: Int, blocksPerPacket: Int, rate: Double) {
    self.start = start
    self.size = size
    self.blockBytes = blockBytes
    self.framesPerBlock = framesPerBlock
    self.blocksPerPacket = blocksPerPacket
    self.rate = rate
  }

  private var blocks: Int64 { size / Int64(blockBytes) }

  func point(atNs ns: Int64) -> ElementarySeekPoint {
    let frame = clampedInt64(Double(ns) * rate / 1e9)
    let b = min(frame / Int64(framesPerBlock), max(blocks - 1, 0))
    return ElementarySeekPoint(offset: start + b * Int64(blockBytes), ns: clampedInt64(Double(b * Int64(framesPerBlock)) * 1e9 / rate), index: b)
  }

  func restart(at point: ElementarySeekPoint) { block = point.offset < 0 ? 0 : point.index }

  func next() -> ElementaryFrame? {
    guard block < blocks else { return nil }
    let count = min(Int64(blocksPerPacket), blocks - block)
    let frames = block * Int64(framesPerBlock)
    let ns = clampedInt64(Double(frames) * 1e9 / rate)
    let point = ElementarySeekPoint(offset: start + block * Int64(blockBytes), ns: ns, index: block)
    let f = ElementaryFrame(offset: point.offset, size: Int(count) * blockBytes, ns: ns,
                            durationNs: clampedInt64(Double(count * Int64(framesPerBlock)) * 1e9 / rate), key: true, point: point)
    block += count
    return f
  }
}

/// Packets listed in a table (CAF pakt).
final class TableFramer: ElementaryFramer {
  private let offsets: [Int64]
  private let sizes: [Int]
  private let firstFrames: [Int64]
  private let frames: [Int]
  private let rate: Double
  let remainder: Int
  private var packet = 0

  init(start: Int64, sizes: [Int], frames: [Int], rate: Double, remainder: Int) {
    var offsets: [Int64] = [], firsts: [Int64] = []
    offsets.reserveCapacity(sizes.count)
    firsts.reserveCapacity(sizes.count)
    var at = start, t: Int64 = 0
    for (s, f) in zip(sizes, frames) {
      offsets.append(at)
      firsts.append(t)
      at += Int64(s)
      t += Int64(f)
    }
    self.offsets = offsets
    self.sizes = sizes
    firstFrames = firsts
    self.frames = frames
    self.rate = rate
    self.remainder = remainder
  }

  var totalFrames: Int64 { (firstFrames.last ?? 0) + Int64(frames.last ?? 0) - Int64(remainder) }
  var count: Int { offsets.count }

  func point(atNs ns: Int64) -> ElementarySeekPoint {
    let frame = clampedInt64(Double(ns) * rate / 1e9)
    var lo = 0, hi = firstFrames.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if firstFrames[mid] <= frame { lo = mid + 1 } else { hi = mid }
    }
    // One packet of pre-roll for codecs with overlapping transforms.
    let k = max(0, lo - 2)
    return ElementarySeekPoint(offset: offsets[k], ns: clampedInt64(Double(firstFrames[k]) * 1e9 / rate), index: Int64(k))
  }

  func restart(at point: ElementarySeekPoint) { packet = point.offset < 0 ? 0 : Int(point.index) }

  func next() -> ElementaryFrame? {
    guard packet < offsets.count else { return nil }
    let k = packet
    packet += 1
    let ns = clampedInt64(Double(firstFrames[k]) * 1e9 / rate)
    let point = ElementarySeekPoint(offset: offsets[k], ns: ns, index: Int64(k))
    return ElementaryFrame(offset: offsets[k], size: sizes[k], ns: ns, durationNs: clampedInt64(Double(frames[k]) * 1e9 / rate),
                           key: true, point: point)
  }
}

/// CAF packets, with the pakt remainder cut from the last one.
final class TrimmedTablePacketizer: ElementaryPacketizer {
  private let framer: TableFramer

  init(source: MediaByteSource, track: MediaTrack, framer: TableFramer) {
    self.framer = framer
    super.init(source: source, track: track)
  }

  override func packets(_ frame: ElementaryFrame, track number: Int) -> [MediaPacket] {
    var out = super.packets(frame, track: number)
    if framer.remainder > 0, Int(frame.point.index) == framer.count - 1, var p = out.first, track.sampleRate > 0 {
      p.discardPaddingNs = clampedInt64(Double(framer.remainder) * 1e9 / track.sampleRate)
      out[0] = p
    }
    return out
  }
}
