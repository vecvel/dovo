// Monkey's Audio (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): the .ape file reader. The
// decoder is in ApeDecoder.swift, its entropy layer in ApeEntropy.swift and its filters in
// ApePrediction.swift.
//
// File layouts ("MAC " then a 16-bit version, 3800 = 3.80):
//   - before 3.98: one 32-byte header (compression level, format flags, channels, rate, the sizes of
//     the stored WAVE header and tail, frame count, blocks in the last frame), optionally a peak
//     level and a seek-table length, then the WAVE header, the seek table and, before 3.81, one byte
//     per frame giving the bit (0–31) of its first word the frame starts at;
//   - from 3.98: a descriptor (its own length, the header, seek table, WAVE header and tail lengths,
//     an MD5) and a header that adds blocks per frame and bits per sample.
// The seek table holds one 32-bit file offset per frame. Frames are runs of little-endian 32-bit
// words counted from the first frame, so a frame may start 1–3 bytes into a word: the reader hands
// the decoder whole words and the bit to start at. Older files leave blocks per frame implicit
// (9216, or 73728 from 3.90 and for extra high from 3.80, 294912 from 3.95).
//
// Every frame decodes on its own (the decoder resets all state at each one), so seeking lands on a
// frame without pre-roll.
//
// Packets: block count (LE32), start bit (LE32: where the frame's data begins in the payload),
// then the frame's words. Track configuration (`codecPrivate`, `ApeStreamInfo`): version, level,
// flags, channels, bits (LE16 each), blocks per frame and sample rate (LE32 each).

import Foundation

/// What decoding a Monkey's Audio stream needs, as the reader stores it in `codecPrivate`.
struct ApeStreamInfo {
  static let byteCount = 18

  let version: Int
  /// 1000 (fast) … 5000 (insane).
  let level: Int
  let flags: Int
  let channels: Int
  let bits: Int
  let blocksPerFrame: Int
  let sampleRate: Int

  init(version: Int, level: Int, flags: Int, channels: Int, bits: Int, blocksPerFrame: Int, sampleRate: Int) {
    self.version = version
    self.level = level
    self.flags = flags
    self.channels = channels
    self.bits = bits
    self.blocksPerFrame = blocksPerFrame
    self.sampleRate = sampleRate
  }

  /// From a track: our own layout, or the bare version / level / flags triple other muxers store
  /// (channels, bits and rate then come from the track).
  init?(track t: MediaTrack) {
    guard let c = t.codecPrivate.map({ [UInt8]($0) }), c.count >= 6 else { return nil }
    version = Bytes.u16le(c, 0)
    level = Bytes.u16le(c, 2)
    flags = Bytes.u16le(c, 4)
    if c.count >= Self.byteCount {
      channels = Bytes.u16le(c, 6)
      bits = Bytes.u16le(c, 8)
      blocksPerFrame = Bytes.u32le(c, 10)
      sampleRate = Bytes.u32le(c, 14)
    } else {
      guard t.channels > 0, t.sampleRate > 0 else { return nil }
      channels = t.channels
      bits = t.bitDepth ?? (flags & 1 != 0 ? 8 : (flags & 8 != 0 ? 24 : 16))
      blocksPerFrame = 0
      sampleRate = Int(t.sampleRate)
    }
  }

  var data: Data {
    var d = Data()
    func le(_ v: Int, _ n: Int) { for k in 0..<n { d.append(UInt8(truncatingIfNeeded: v >> (8 * k))) } }
    le(version, 2); le(level, 2); le(flags, 2); le(channels, 2); le(bits, 2); le(blocksPerFrame, 4); le(sampleRate, 4)
    return d
  }

  /// Whether Dovo's decoder handles the stream: versions 3.80–3.99, the five levels (insane from
  /// 3.93), mono or stereo, 8, 16 or 24 bits.
  var isDecodable: Bool {
    (3800...3990).contains(version) && level % 1000 == 0 && (1000...5000).contains(level)
      && (version >= 3930 || level < 5000) && (1...2).contains(channels) && [8, 16, 24].contains(bits)
      && sampleRate > 0
  }
}

/// A Monkey's Audio file header, from either layout.
struct ApeFileHeader {
  var version = 0
  var level = 0
  var flags = 0
  var channels = 0
  var bits = 16
  var sampleRate = 0
  var blocksPerFrame = 0
  var finalBlocks = 0
  var frames = 0
  /// Bytes of the descriptor, the header (with the optional fields), the seek table, the stored WAVE
  /// header and tail.
  var descriptorBytes = 0
  var headerBytes = 0
  var seekTableBytes = 0
  var wavHeaderBytes = 0
  var wavTailBytes = 0

  static let firstVersion = 3800
  static let lastVersion = 3990

  static func isMagic(_ b: [UInt8]) -> Bool {
    b.count >= 6 && b[0] == 0x4D && b[1] == 0x41 && b[2] == 0x43 && b[3] == 0x20
      && (firstVersion...lastVersion).contains(Bytes.u16le(b, 4))
  }

  /// The header [b] starts with ("MAC " at 0).
  init?(_ b: [UInt8]) {
    guard Self.isMagic(b) else { return nil }
    version = Bytes.u16le(b, 4)
    if version >= 3980 {
      guard b.count >= 56 else { return nil }
      descriptorBytes = Bytes.u32le(b, 8)
      headerBytes = Bytes.u32le(b, 12)
      seekTableBytes = Bytes.u32le(b, 16)
      wavHeaderBytes = Bytes.u32le(b, 20)
      wavTailBytes = Bytes.u32le(b, 32)
      let h = descriptorBytes
      guard h >= 52, headerBytes >= 24, h + 24 <= b.count else { return nil }
      level = Bytes.u16le(b, h)
      flags = Bytes.u16le(b, h + 2)
      blocksPerFrame = Bytes.u32le(b, h + 4)
      finalBlocks = Bytes.u32le(b, h + 8)
      frames = Bytes.u32le(b, h + 12)
      bits = Bytes.u16le(b, h + 16)
      channels = Bytes.u16le(b, h + 18)
      sampleRate = Bytes.u32le(b, h + 20)
    } else {
      guard b.count >= 40 else { return nil }
      level = Bytes.u16le(b, 6)
      flags = Bytes.u16le(b, 8)
      channels = Bytes.u16le(b, 10)
      sampleRate = Bytes.u32le(b, 12)
      wavHeaderBytes = Bytes.u32le(b, 16)
      wavTailBytes = Bytes.u32le(b, 20)
      frames = Bytes.u32le(b, 24)
      finalBlocks = Bytes.u32le(b, 28)
      headerBytes = 32
      if flags & 4 != 0 { headerBytes += 4 } // peak level
      if flags & 16 != 0 {
        seekTableBytes = Bytes.u32le(b, headerBytes) * 4
        headerBytes += 4
      } else {
        seekTableBytes = frames * 4
      }
      bits = flags & 1 != 0 ? 8 : (flags & 8 != 0 ? 24 : 16)
      if version >= 3950 {
        blocksPerFrame = 73728 * 4
      } else if version >= 3900 || (version >= 3800 && level >= 4000) {
        blocksPerFrame = 73728
      } else {
        blocksPerFrame = 9216
      }
    }
    guard frames > 0, frames < 1 << 22, seekTableBytes / 4 >= frames, blocksPerFrame > 0,
          blocksPerFrame <= ApeDecoder.maxBlocks,
          finalBlocks <= blocksPerFrame, channels > 0, sampleRate > 0, sampleRate <= 1_000_000 else { return nil }
  }

  /// Where the seek table starts, from the "MAC " tag.
  var seekTableOffset: Int {
    version >= 3980 ? descriptorBytes + headerBytes : headerBytes + (flags & 32 != 0 ? 0 : wavHeaderBytes)
  }

  /// Where the first frame starts, from the "MAC " tag.
  var firstFrameOffset: Int {
    descriptorBytes + headerBytes + seekTableBytes + wavHeaderBytes + (version < 3810 ? frames : 0)
  }
}

final class ApeFileDemuxer: RawAudioDemuxer {
  private let indexed: IndexedAudioDemuxer
  var track: MediaTrack { indexed.track }
  var durationNs: Int64 { indexed.durationNs }

  static func matches(_ head: [UInt8]) -> Bool { ApeFileHeader.isMagic(head) }

  init?(input: RawAudioInput) {
    let source = input.source
    let start = input.start
    guard let head = source.read(start, Int(min(4096, source.size - start))).map({ [UInt8]($0) }),
          let header = ApeFileHeader(head) else { return nil }
    let n = header.frames
    let tableStart = start + Int64(header.seekTableOffset)
    guard let table = source.read(tableStart, n * 4).map({ [UInt8]($0) }) else { return nil }
    // Before 3.81 every frame also has the bit of its first word it starts at, after the seek table.
    var startBits: [UInt8] = []
    if header.version < 3810 {
      guard let raw = source.read(tableStart + Int64(header.seekTableBytes), n) else { return nil }
      startBits = [UInt8](raw)
    }

    // Absolute frame offsets; the table is 32-bit, so a wrap means the file passed 4 GiB.
    var positions = [Int64](repeating: 0, count: n)
    positions[0] = start + Int64(header.firstFrameOffset)
    var carry: Int64 = 0
    for i in 1..<max(1, n) {
      let raw = Int64(Bytes.u32le(table, i * 4))
      if raw < Int64(Bytes.u32le(table, (i - 1) * 4)) { carry += 1 << 32 }
      positions[i] = start + raw + carry
    }

    // Each packet starts at the word holding the frame's first byte and runs to the next frame
    // (the last one to the end of the file, before the stored WAVE tail), in whole words.
    var offsets = [Int64](repeating: 0, count: n)
    var sizes = [Int64](repeating: 0, count: n)
    var firstBits = [Int](repeating: 0, count: n)
    for i in 0..<n {
      let skip = (positions[i] - positions[0]) & 3
      offsets[i] = positions[i] - skip
      var length: Int64
      if i + 1 < n {
        length = positions[i + 1] - positions[i]
      } else {
        length = source.size - Int64(header.wavTailBytes) - positions[i]
        length -= length & 3
        if length <= 0 { length = Int64(header.finalBlocks) * 8 }
      }
      sizes[i] = (length + skip + 3) & ~3
      firstBits[i] = Int(skip) * 8
      if !startBits.isEmpty {
        firstBits[i] += Int(startBits[i])
        // A frame that starts inside a word ends inside one too: the previous frame needs that word.
        if i > 0, startBits[i] != 0 { sizes[i - 1] += 4 }
      }
    }

    var entries: [IndexedAudioDemuxer.Entry] = []
    var blocks: [Int] = []
    var bitStarts: [Int] = []
    entries.reserveCapacity(n)
    for i in 0..<n {
      let count = i == n - 1 ? header.finalBlocks : header.blocksPerFrame
      // Frames past the end of a cut file are left out; the one the cut runs through is kept short.
      guard count > 0, offsets[i] >= 0, offsets[i] < source.size, sizes[i] > 0, sizes[i] < 1 << 28 else { continue }
      let size = Int(min(sizes[i], source.size - offsets[i]))
      entries.append(.init(offset: offsets[i], size: size, sample: Int64(i) * Int64(header.blocksPerFrame)))
      blocks.append(count)
      bitStarts.append(firstBits[i])
    }
    guard let last = entries.last else { return nil }

    let info = ApeStreamInfo(version: header.version, level: header.level, flags: header.flags,
                             channels: header.channels, bits: header.bits, blocksPerFrame: header.blocksPerFrame,
                             sampleRate: header.sampleRate)
    var t = MediaTrack()
    t.number = 1
    t.kind = .audio
    t.codecId = "A_APE"
    t.codecPrivate = info.data
    t.sampleRate = Double(header.sampleRate)
    t.channels = header.channels
    t.bitDepth = header.bits
    let total = last.sample + Int64(blocks[blocks.count - 1])
    indexed = IndexedAudioDemuxer(track: t, source: source, entries: entries, totalSamples: total) { index, raw in
      var packet = Data(capacity: raw.count + 8)
      for v in [blocks[index], bitStarts[index]] {
        for k in 0..<4 { packet.append(UInt8(truncatingIfNeeded: v >> (8 * k))) }
      }
      packet.append(raw)
      return packet
    }
  }

  func seek(toNs ns: Int64) { indexed.seek(toNs: ns) }
  func nextPacket() -> MediaPacket? { indexed.nextPacket() }
}

enum ApeRouting {
  /// The decoder for a Monkey's Audio track, or nil when [t] is not one Dovo decodes.
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? {
    guard t.codecId == "A_APE", let info = ApeStreamInfo(track: t), info.isDecodable else { return nil }
    return NativeAudioFormats.decoded { ApeDecoder(info) }
  }
}
