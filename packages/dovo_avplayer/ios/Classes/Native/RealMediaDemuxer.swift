// OWNER: NAT-07
//
// Dovo's own RealMedia reader (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia): .rm, .rmvb and .ra.
//
// - Headers: the file header, PROP (length, index and data offsets), CONT (title, author,
//   copyright, comment), MDPR per stream (with multi-rate MLTI groups and the logical-fileinfo
//   properties), DATA and INDX chunks. A stand-alone .ra file (versions 3, 4 and 5) is a single
//   RealAudio header followed by the audio.
// - Packets: version 0 and 1 headers with millisecond times and the keyframe flag; a damaged
//   header makes the reader search forward for the next plausible one.
// - Video: frames arrive whole, several to a packet, or as slices spread over packets; each frame
//   leaves as one packet in the layout the RealVideo decoders take (and Matroska stores): a byte
//   with the slice count minus one, eight bytes per slice (1 and the slice's offset, little-endian),
//   then the slices' bytes. The time is the container's (decode order); RV30 / RV40 decoders put
//   their B-frames in place from the time inside each picture.
// - Audio: the three interleavers that spread frames over a block of packets (28.8's, the generic
//   one of Cook and ATRAC3, Sipro's with its nibble swap) are undone a block at a time; AAC
//   packets carry access units behind a length table; byte-swapped AC-3 is put right. Every packet
//   the reader hands out holds whole codec frames, timed from the block's time.
// - Seeking: the INDX chunk's keyframe times and offsets, or, without one, a single walk over the
//   packet headers.
//
// Nothing is logged (rule 30).

import Foundation

final class RealMediaDemuxer: MediaReader {
  let container = MediaContainer.realMedia
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0
  /// Title, author, copyright, comment and the logical-fileinfo properties.
  private(set) var metadata: [String: String] = [:]

  private let cursor: SourceCursor
  /// Where the first packet starts and where the current DATA chunk ends.
  private var dataStart: Int64 = 0
  private var dataEnd: Int64 = 0
  /// A stand-alone .ra file: one audio stream, no packet headers.
  private var standalone: RealAudioHeader?
  private var standaloneRow = 0
  private var streams: [Int: Stream] = [:]
  private var pending: [MediaPacket] = []
  private var indexOffset: Int64 = 0
  /// Keyframes per stream as (time ns, packet offset), in time order.
  private var keyframes: [Int: [(ns: Int64, offset: Int64)]] = [:]
  private var keyframesScanned = false

  private final class Stream {
    let track: MediaTrack
    let audio: RealAudioHeader?
    /// Video: the frame being gathered from slices.
    var frame = Data()
    var frameSize = 0
    var slices: [Int] = []
    var maxSlices = 0
    var pictureNumber = -1
    var frameTimeMs: Int64 = 0
    var frameKey = false
    /// Audio: the interleave block being gathered and its next row.
    var block: [UInt8] = []
    var row = 0
    var blockTimeMs: Int64 = 0

    init(track: MediaTrack, audio: RealAudioHeader?) {
      self.track = track
      self.audio = audio
      if let a = audio, a.isBlockInterleaved { block = [UInt8](repeating: 0, count: a.frameSize * a.subPacketHeight) }
    }

    func reset() {
      frame = Data()
      slices = []
      frameSize = 0
      pictureNumber = -1
      row = 0
    }
  }

  init?(source: MediaByteSource) {
    cursor = SourceCursor(source)
    guard let head = cursor.peek(min(Int(source.size), 4096)), head.count >= 8 else { return nil }
    if Bytes.be(head, 0, 4) == 0x2E72_61FD {
      guard openStandalone(head) else { return nil }
    } else {
      guard Bytes.be(head, 0, 4) == 0x2E52_4D46 || Bytes.be(head, 0, 4) == 0x2E52_4D50, readHeaders() else { return nil }
    }
    guard !tracks.isEmpty else { return nil }
  }

  // MARK: - Headers

  private func openStandalone(_ head: Data) -> Bool {
    guard var header = RealAudioHeader.parse(head, standalone: true) else { return false }
    // A version 4 / 5 file's interleaved rows each take one row of the block.
    if header.version == 3 { header.interleaver = "Int0" }
    standalone = header
    metadata = header.metadata
    var t = MediaTrack()
    t.number = 0
    t.kind = .audio
    t.codecId = header.codecId
    t.codecPrivate = head.prefix(header.length)
    t.sampleRate = Double(header.sampleRate)
    t.channels = header.channels
    t.bitDepth = header.sampleBits
    tracks = [t]
    streams[0] = Stream(track: t, audio: header)
    dataStart = Int64(header.length)
    dataEnd = cursor.size
    cursor.seek(dataStart)
    // Length from the byte count: every codec here has a constant bit rate.
    let frameBytes = header.codecFrameSize, frameNs = header.frameDurationNs
    if frameBytes > 0, frameNs > 0 { durationNs = (dataEnd - dataStart) / Int64(frameBytes) * frameNs }
    return true
  }

  private func readHeaders() -> Bool {
    guard let fileHeader = cursor.read(8) else { return false }
    let headerSize = Int64(Bytes.be(fileHeader, 4, 4))
    cursor.seek(max(8, headerSize))
    var durationMs: Int64 = 0
    var dataOffset: Int64 = 0
    var chunks = 0
    while chunks < 4096, let h = cursor.read(10) {
      chunks += 1
      let tag = Bytes.be(h, 0, 4), size = Int64(Bytes.be(h, 4, 4)), version = Int(Bytes.be(h, 8, 2))
      let start = cursor.position - 10
      if tag == 0x4441_5441 { // "DATA"
        dataOffset = start
        break
      }
      guard size >= 10, start + size <= cursor.size else { return false }
      let body = cursor.read(Int(size - 10)) ?? Data()
      switch tag {
      case 0x5052_4F50: // "PROP"
        guard body.count >= 40 else { break }
        durationMs = Int64(Bytes.be(body, 20, 4))
        indexOffset = version == 2 && body.count >= 44 ? Int64(Bytes.be(body, 28, 4)) << 32 | Int64(Bytes.be(body, 32, 4))
          : Int64(Bytes.be(body, 28, 4))
      case 0x434F_4E54: // "CONT"
        readContent(body)
      case 0x4D44_5052: // "MDPR"
        readStreamProperties(body)
      default: break
      }
      cursor.seek(start + size)
    }
    guard dataOffset > 0 else { return false }
    // DATA: tag, size, version, packet count, next DATA header (and 12 more bytes in version 2).
    cursor.seek(dataOffset)
    guard let dataHeader = cursor.read(18) else { return false }
    let dataSize = Int64(Bytes.be(dataHeader, 4, 4))
    let dataVersion = Bytes.be(dataHeader, 8, 2)
    dataStart = dataOffset + (dataVersion == 2 ? 30 : 18)
    dataEnd = dataSize >= 18 ? min(cursor.size, dataOffset + dataSize) : cursor.size
    if dataEnd <= dataStart { dataEnd = cursor.size }
    durationNs = durationMs * 1_000_000
    if indexOffset > 0, indexOffset < cursor.size { readIndex() }
    cursor.seek(dataStart)
    return true
  }

  private func readContent(_ d: Data) {
    var i = 0
    for name in RealAudioHeader.metadataNames {
      guard i + 2 <= d.count else { return }
      let n = Int(Bytes.be(d, i, 2))
      i += 2
      guard i + n <= d.count else { return }
      let text = RealMediaText.decode(d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + n)))
      if !text.isEmpty { metadata[name] = text }
      i += n
    }
  }

  private func readStreamProperties(_ d: Data) {
    guard d.count >= 32 else { return }
    let id = Int(Bytes.be(d, 0, 2))
    var i = 30
    func string8() -> String? {
      guard i < d.count else { return nil }
      let n = Int(d[d.startIndex + i])
      guard i + 1 + n <= d.count else { return nil }
      defer { i += 1 + n }
      return RealMediaText.decode(d.subdata(in: (d.startIndex + i + 1)..<(d.startIndex + i + 1 + n)))
    }
    _ = string8() // description
    let mime = string8() ?? ""
    guard i + 4 <= d.count else { return }
    let size = Int(Bytes.be(d, i, 4))
    i += 4
    guard size >= 0, i + size <= d.count else { return }
    let typeData = d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + size))
    if mime == "logical-fileinfo" {
      readFileInfo(typeData)
      return
    }
    if typeData.count >= 4, Bytes.be(typeData, 0, 4) == 0x4D4C_5449 { // "MLTI"
      // Multi-rate: one stream number, several encodings told apart by the packet group.
      var j = 4
      guard j + 2 <= typeData.count else { return }
      let rules = Int(Bytes.be(typeData, j, 2))
      j += 2 + 2 * rules
      guard j + 2 <= typeData.count else { return }
      let count = Int(Bytes.be(typeData, j, 2))
      j += 2
      for k in 0..<count {
        guard j + 4 <= typeData.count else { return }
        let n = Int(Bytes.be(typeData, j, 4))
        j += 4
        guard n >= 0, j + n <= typeData.count else { return }
        addStream(id: id + (k << 16), typeData.subdata(in: (typeData.startIndex + j)..<(typeData.startIndex + j + n)),
                  isDefault: k == 0)
        j += n
      }
      return
    }
    addStream(id: id, typeData, isDefault: true)
  }

  private func addStream(id: Int, _ typeData: Data, isDefault: Bool) {
    var t = MediaTrack()
    t.number = id
    t.isDefault = isDefault
    var audio: RealAudioHeader?
    if let video = RealVideoHeader.parse(typeData) {
      t.kind = .video
      t.codecId = video.codecId
      t.codecPrivate = typeData
      t.width = video.width
      t.height = video.height
      if video.fps > 0 { t.defaultDurationNs = Int64(65536) * 1_000_000_000 / Int64(video.fps) }
    } else if let header = RealAudioHeader.parse(typeData) {
      audio = header
      t.kind = .audio
      t.codecId = header.codecId
      t.sampleRate = Double(header.sampleRate)
      t.channels = header.channels
      t.bitDepth = header.sampleBits
      switch t.codecId {
      case "A_AAC": t.codecPrivate = header.config.isEmpty ? nil : header.config
      case "A_AC3": t.codecPrivate = nil
      default: t.codecPrivate = typeData
      }
    } else if typeData.count >= 4, Bytes.be(typeData, 0, 4) == 0x4C53_443A { // "LSD:": RealAudio Lossless
      t.kind = .audio
      t.codecId = "A_REAL/RALF"
      t.codecPrivate = typeData
    } else {
      return
    }
    tracks.append(t)
    streams[id] = Stream(track: t, audio: audio)
  }

  /// The logical-fileinfo stream: name / value properties, of which the text ones are kept.
  private func readFileInfo(_ d: Data) {
    var i = 0
    func u16() -> Int? {
      guard i + 2 <= d.count else { return nil }
      defer { i += 2 }
      return Int(Bytes.be(d, i, 2))
    }
    func u32() -> Int? {
      guard i + 4 <= d.count else { return nil }
      defer { i += 4 }
      return Int(Bytes.be(d, i, 4))
    }
    // A leading length word, then the version.
    _ = u32()
    guard u16() == 0, let streamsCount = u16() else { return }
    i += 6 * streamsCount
    guard let rules = u16() else { return }
    i += 2 * rules
    guard let properties = u16() else { return }
    for _ in 0..<properties {
      guard let size = u32(), size >= 4 else { return }
      let start = i - 4
      defer { i = start + size }
      guard u16() == 0, i < d.count else { continue }
      let n = Int(d[d.startIndex + i])
      i += 1
      guard i + n <= d.count else { return }
      let name = RealMediaText.decode(d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + n)))
      i += n
      guard let type = u32(), let length = u16(), i + length <= d.count else { return }
      if type == 2, !name.isEmpty {
        metadata[name] = RealMediaText.decode(d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + length)))
      }
    }
  }

  private func readIndex() {
    var offset = indexOffset
    var chunks = 0
    while offset > 0, offset + 20 <= cursor.size, chunks < 256 {
      chunks += 1
      cursor.seek(offset)
      guard let h = cursor.read(20), Bytes.be(h, 0, 4) == 0x494E_4458 else { return } // "INDX"
      let version = Bytes.be(h, 8, 2)
      guard version == 0 || version == 2 else { return }
      let count = Int(Bytes.be(h, 10, 4)), stream = Int(Bytes.be(h, 14, 2))
      let next = Int64(Bytes.be(h, 16, 4))
      if version == 2 { cursor.skip(4) }
      let entrySize = version == 0 ? 14 : 18
      if streams[stream] != nil, count > 0, Int64(count * entrySize) <= cursor.remaining,
         let body = cursor.read(count * entrySize) {
        var list: [(ns: Int64, offset: Int64)] = []
        list.reserveCapacity(count)
        for k in 0..<count {
          let e = k * entrySize
          let ms = Int64(Bytes.be(body, e + 2, 4))
          let at = version == 0 ? Int64(Bytes.be(body, e + 6, 4))
            : Int64(Bytes.be(body, e + 6, 4)) << 32 | Int64(Bytes.be(body, e + 10, 4))
          guard at >= dataStart - 30, at < cursor.size else { continue }
          if let last = list.last, last.ns > ms * 1_000_000 { continue }
          list.append((ms * 1_000_000, at))
        }
        if !list.isEmpty { keyframes[stream] = list }
      }
      guard next > offset else { return }
      offset = next
    }
  }

  // MARK: - Packets

  private struct PacketHeader {
    let offset: Int64
    let length: Int
    let headerLength: Int
    let stream: Int
    let timeMs: Int64
    let keyframe: Bool
  }

  /// The packet header at the cursor, or nil when the bytes there aren't one.
  private func packetHeader() -> PacketHeader? {
    let at = cursor.position
    guard let h = cursor.peek(13) ?? cursor.peek(12) else { return nil }
    let version = Bytes.be(h, 0, 2), length = Int(Bytes.be(h, 2, 2))
    guard version <= 1 else { return nil }
    let headerLength = version == 0 ? 12 : 13
    guard h.count >= headerLength, length >= headerLength, at + Int64(length) <= cursor.size else { return nil }
    var stream = Int(Bytes.be(h, 4, 2))
    let time = Int64(Bytes.be(h, 6, 4))
    let flags: UInt8
    if version == 0 {
      // The packet group picks the encoding of a multi-rate stream.
      let group = max(0, Int(h[h.startIndex + 10] >> 1) - 1)
      stream += group << 16
      flags = h[h.startIndex + 11]
    } else {
      flags = h[h.startIndex + 12]
    }
    guard streams[stream] != nil || streams[stream & 0xFFFF] != nil else { return nil }
    if streams[stream] == nil { stream &= 0xFFFF }
    return PacketHeader(offset: at, length: length, headerLength: headerLength, stream: stream, timeMs: time,
                        keyframe: flags & 2 != 0)
  }

  /// The next packet header from the cursor on: past an INDX chunk, into a following DATA chunk,
  /// or (after damage) at the next offset that reads as a packet of a known stream.
  private func nextHeader() -> PacketHeader? {
    var searched: Int64 = 0
    while cursor.position + 12 <= cursor.size {
      if let tag = cursor.peek(10) {
        switch Bytes.be(tag, 0, 4) {
        case 0x494E_4458: // "INDX": the end of the data
          return nil
        case 0x4441_5441: // "DATA": a further data chunk
          let version = Bytes.be(tag, 8, 2)
          cursor.skip(version == 2 ? 30 : 18)
          continue
        default: break
        }
      }
      if let h = packetHeader() { return h }
      // Damaged: look a byte further, a bounded distance.
      searched += 1
      guard searched < 4 * 1024 * 1024 else { return nil }
      cursor.skip(1)
    }
    return nil
  }

  func nextPacket() -> MediaPacket? {
    while true {
      if !pending.isEmpty { return pending.removeFirst() }
      if let header = standalone {
        guard readStandalone(header) else { return nil }
        continue
      }
      guard let h = nextHeader(), let data = cursor.read(h.length) else { return nil }
      guard let stream = streams[h.stream] else { continue }
      let payload = data.subdata(in: (data.startIndex + h.headerLength)..<data.endIndex)
      if stream.track.kind == .video {
        video(payload, h, stream)
      } else if let audio = stream.audio {
        self.audio(payload, timeMs: h.timeMs, keyframe: h.keyframe, stream, audio)
      } else {
        pending.append(MediaPacket(track: stream.track.number, ptsNs: h.timeMs * 1_000_000, durationNs: nil,
                                   keyframe: true, data: payload))
      }
    }
  }

  // MARK: - Video

  private func video(_ d: Data, _ h: PacketHeader, _ s: Stream) {
    let b = [UInt8](d)
    var i = 0
    // A packet holds one or more segments: whole frames, or slices of one.
    while i < b.count {
      let first = b[i]
      i += 1
      let type = first >> 6
      var sequence = 0
      if type != 3 {
        guard i < b.count else { return }
        sequence = Int(b[i])
        i += 1
      }
      var total = 0, position = 0, picture = 0
      if type != 1 {
        guard let t = Self.number(b, &i), let p = Self.number(b, &i), i < b.count else { return }
        total = t
        position = p
        picture = Int(b[i])
        i += 1
      }
      switch type {
      case 1:
        // The packet's only frame.
        emitFrame(slices: [0], Data(b[i...]), timeMs: h.timeMs, keyframe: h.keyframe, s)
        return
      case 3:
        // One of several whole frames; its time is in the segment.
        let n = min(total, b.count - i)
        guard n > 0 else { return }
        emitFrame(slices: [0], Data(b[i..<(i + n)]), timeMs: Int64(position), keyframe: h.keyframe, s)
        i += n
      default:
        // A slice (type 0), or the frame's last slice (type 2, [position] is then its length).
        if sequence & 0x7F == 1 || s.pictureNumber != picture || s.frameSize == 0 {
          s.frame = Data()
          s.frame.reserveCapacity(total)
          s.slices = []
          s.frameSize = total
          s.maxSlices = (Int(first & 0x3F) << 1) + 1
          s.pictureNumber = picture
          s.frameTimeMs = h.timeMs
          s.frameKey = h.keyframe
        }
        let n = type == 2 ? min(position, b.count - i) : b.count - i
        guard n >= 0, s.slices.count < s.maxSlices, s.frame.count + n <= s.frameSize else {
          s.reset()
          return
        }
        s.slices.append(s.frame.count)
        s.frame.append(contentsOf: b[i..<(i + n)])
        i += n
        if type == 2 || s.frame.count == s.frameSize {
          emitFrame(slices: s.slices, s.frame, timeMs: s.frameTimeMs, keyframe: s.frameKey, s)
          s.frame = Data()
          s.slices = []
          s.frameSize = 0
        }
      }
    }
  }

  /// A 14- or 30-bit number of a video segment header.
  private static func number(_ b: [UInt8], _ i: inout Int) -> Int? {
    guard i + 2 <= b.count else { return nil }
    let high = Int(b[i]) << 8 | Int(b[i + 1])
    i += 2
    let v = high & 0x7FFF
    if v >= 0x4000 { return v - 0x4000 }
    guard i + 2 <= b.count else { return nil }
    let low = Int(b[i]) << 8 | Int(b[i + 1])
    i += 2
    return v << 16 | low
  }

  private func emitFrame(slices: [Int], _ payload: Data, timeMs: Int64, keyframe: Bool, _ s: Stream) {
    guard !payload.isEmpty, !slices.isEmpty else { return }
    var out = Data(capacity: 1 + 8 * slices.count + payload.count)
    out.append(UInt8(slices.count - 1))
    for offset in slices {
      for v in [UInt32(1), UInt32(offset)] {
        withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) }
      }
    }
    out.append(payload)
    let ns = timeMs * 1_000_000
    pending.append(MediaPacket(track: s.track.number, ptsNs: ns, durationNs: s.track.defaultDurationNs,
                               keyframe: keyframe, data: out, dtsNs: ns))
  }

  // MARK: - Audio

  private func audio(_ d: Data, timeMs: Int64, keyframe: Bool, _ s: Stream, _ a: RealAudioHeader) {
    if a.isBlockInterleaved {
      if keyframe { s.row = 0 }
      if s.row == 0 { s.blockTimeMs = timeMs }
      deinterleaveRow([UInt8](d), s, a)
      s.row += 1
      guard s.row >= a.subPacketHeight else { return }
      s.row = 0
      if a.interleaver == "sipr" { Self.unswapSipro(&s.block, rows: a.subPacketHeight, rowBytes: a.frameSize) }
      emitFrames(Data(s.block), timeMs: s.blockTimeMs, s, a)
      return
    }
    if a.isLengthPrefixed {
      // A length table of access units, then the units.
      let b = [UInt8](d)
      guard b.count >= 2 else { return }
      let count = (Int(b[0]) << 8 | Int(b[1])) >> 4 & 0xF
      var i = 2 + 2 * count, ns = timeMs * 1_000_000
      guard i <= b.count else { return }
      for k in 0..<count {
        let n = Int(b[2 + 2 * k]) << 8 | Int(b[3 + 2 * k])
        guard n > 0, i + n <= b.count else { return }
        pending.append(MediaPacket(track: s.track.number, ptsNs: ns, durationNs: nil, keyframe: true,
                                   data: Data(b[i..<(i + n)])))
        i += n
        ns += a.frameDurationNs
      }
      return
    }
    if a.fourCC == "dnet" {
      // AC-3 stored as 16-bit words in the other byte order.
      var b = [UInt8](d)
      var k = 0
      while k + 1 < b.count {
        b.swapAt(k, k + 1)
        k += 2
      }
      pending.append(MediaPacket(track: s.track.number, ptsNs: timeMs * 1_000_000, durationNs: nil, keyframe: true,
                                 data: Data(b)))
      return
    }
    emitFrames(d, timeMs: timeMs, s, a)
  }

  /// Puts one received row of an interleave block where it belongs.
  private func deinterleaveRow(_ row: [UInt8], _ s: Stream, _ a: RealAudioHeader) {
    let y = s.row, h = a.subPacketHeight, w = a.frameSize
    func put(_ from: Int, _ to: Int, _ n: Int) {
      guard to >= 0, to + n <= s.block.count else { return }
      for k in 0..<n { s.block[to + k] = from + k < row.count ? row[from + k] : 0 }
    }
    switch a.interleaver {
    case "Int4":
      // Coded frames go down the columns: row y fills slot y of each two-row column.
      let size = a.codedFrameSize
      for x in 0..<(h / 2) { put(x * size, x * 2 * w + y * size, size) }
    case "genr":
      // Sub-packet x of row y lands at column x, even rows first.
      let size = a.subPacketSize
      for x in 0..<(w / size) { put(x * size, size * (h * x + ((h + 1) / 2) * (y & 1) + (y >> 1)), size) }
    default:
      put(0, y * w, w)
    }
  }

  /// Sipro's 38 nibble-block exchanges, applied to a whole gathered block.
  private static let siproSwaps: [(UInt8, UInt8)] = [
    (0, 63), (1, 22), (2, 44), (3, 90), (5, 81), (7, 31), (8, 86), (9, 58), (10, 36), (12, 68), (13, 39),
    (14, 73), (15, 53), (16, 69), (17, 57), (19, 88), (20, 34), (21, 71), (24, 46), (25, 94), (26, 54),
    (28, 75), (29, 50), (32, 70), (33, 92), (35, 74), (38, 85), (40, 56), (42, 87), (43, 65), (45, 59),
    (48, 79), (49, 93), (51, 89), (55, 95), (61, 76), (67, 83), (77, 80),
  ]

  /// The block is 96 runs of nibbles; the listed run pairs trade places.
  static func unswapSipro(_ b: inout [UInt8], rows: Int, rowBytes: Int) {
    let run = rows * rowBytes * 2 / 96
    guard run > 0, run * 96 <= b.count * 2 else { return }
    func nibble(_ n: Int) -> UInt8 { (b[n >> 1] >> UInt8(4 * (n & 1))) & 0xF }
    func set(_ n: Int, _ v: UInt8) {
      let shift = UInt8(4 * (n & 1))
      b[n >> 1] = (b[n >> 1] & ~(0xF << shift)) | (v << shift)
    }
    for (p, q) in siproSwaps {
      let a = Int(p) * run, c = Int(q) * run
      for k in 0..<run {
        let x = nibble(a + k), y = nibble(c + k)
        set(a + k, y)
        set(c + k, x)
      }
    }
  }

  /// Splits [d] into the codec's frames, each timed from the first.
  private func emitFrames(_ d: Data, timeMs: Int64, _ s: Stream, _ a: RealAudioHeader) {
    let size = a.codecFrameSize, frameNs = a.frameDurationNs
    var ns = timeMs * 1_000_000
    guard size > 0, d.count >= size else {
      pending.append(MediaPacket(track: s.track.number, ptsNs: ns, durationNs: nil, keyframe: true, data: d))
      return
    }
    var i = 0
    while i + size <= d.count {
      pending.append(MediaPacket(track: s.track.number, ptsNs: ns, durationNs: frameNs > 0 ? frameNs : nil, keyframe: true,
                                 data: d.subdata(in: (d.startIndex + i)..<(d.startIndex + i + size))))
      i += size
      ns += frameNs
    }
  }

  // MARK: - Stand-alone .ra

  /// Reads the next row (an interleaved stream) or run of frames of a .ra file.
  private func readStandalone(_ a: RealAudioHeader) -> Bool {
    guard let s = streams[0] else { return false }
    let position = cursor.position - dataStart
    if a.isBlockInterleaved {
      let rowBytes = a.frameSize
      guard let row = cursor.read(rowBytes) else { return false }
      let rowIndex = Int(position) / rowBytes
      // Rows are numbered from the start of the audio; a block's time follows from its index.
      let block = rowIndex / max(1, a.subPacketHeight)
      let framesPerBlock = a.codecFrameSize > 0 ? a.frameSize * a.subPacketHeight / a.codecFrameSize : 0
      s.row = rowIndex % max(1, a.subPacketHeight)
      audio(row, timeMs: Int64(block * framesPerBlock) * a.frameDurationNs / 1_000_000, keyframe: s.row == 0, s, a)
      return true
    }
    let size = max(1, a.codecFrameSize)
    let run = size * max(1, 1000 / size)
    let n = Int(min(Int64(run), cursor.remaining)) / size * size
    guard n > 0, let d = cursor.read(n) else { return false }
    emitFrames(d, timeMs: (Int64(position) / Int64(size)) * a.frameDurationNs / 1_000_000, s, a)
    return true
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    pending.removeAll()
    for s in streams.values { s.reset() }
    if let a = standalone {
      // Constant bit rate: straight to the block (or frame) holding [ns].
      let frameNs = max(1, a.frameDurationNs)
      if a.isBlockInterleaved {
        let framesPerBlock = max(1, a.codecFrameSize > 0 ? a.frameSize * a.subPacketHeight / a.codecFrameSize : 1)
        let block = max(0, ns) / (frameNs * Int64(framesPerBlock))
        cursor.seek(min(dataEnd, dataStart + block * Int64(a.frameSize * a.subPacketHeight)))
      } else {
        cursor.seek(min(dataEnd, dataStart + max(0, ns) / frameNs * Int64(max(1, a.codecFrameSize))))
      }
      return
    }
    let stream = videoTrack ?? tracks.first(where: { $0.kind == .video })?.number ?? tracks.first?.number ?? 0
    if keyframes[stream] == nil && !keyframesScanned { scanKeyframes() }
    let list = keyframes[stream] ?? keyframes.values.first ?? []
    let target = list.last { $0.ns <= ns }
    cursor.seek(target?.offset ?? dataStart)
  }

  /// Walks every packet header once, keeping where each stream's keyframes start.
  private func scanKeyframes() {
    keyframesScanned = true
    cursor.seek(dataStart)
    var found: [Int: [(ns: Int64, offset: Int64)]] = [:]
    while let h = nextHeader() {
      if h.keyframe, let s = streams[h.stream] {
        var starts = true
        if s.track.kind == .video, let b = cursor.peek(h.headerLength + 2) {
          // A frame's first slice (or a whole frame).
          let first = b[b.startIndex + h.headerLength]
          if first & 0x40 == 0 { starts = b[b.startIndex + h.headerLength + 1] & 0x7F == 1 }
        }
        if starts {
          let ns = h.timeMs * 1_000_000
          if found[h.stream]?.last.map({ $0.ns <= ns }) ?? true { found[h.stream, default: []].append((ns, h.offset)) }
        }
      }
      cursor.seek(h.offset + Int64(h.length))
    }
    for (stream, list) in found where keyframes[stream] == nil { keyframes[stream] = list }
  }
}
