// AMR speech in Dovo's native engine (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): the raw
// .amr / .awb file reader, the routing for `A_AMR/NB` and `A_AMR/WB` tracks (raw files and 3GP / MP4
// `samr` / `sawb`), and the frame layer in front of Dovo's own narrowband and wideband decoders
// (AmrNbDecoder.swift, AmrWbDecoder.swift).
//
// Storage format (3GPP TS 26.101 / 26.201, RFC 4867 section 5): a magic line ("#!AMR\n",
// "#!AMR-WB\n", or the multichannel "#!AMR_MC1.0\n" / "#!AMR-WB_MC1.0\n" with a 32-bit channel
// description), then frames back to back. Each frame is a table-of-contents byte (padding bit,
// 4-bit frame type, quality bit, two padding bits) and the frame's bits in the storage order
// (most important first), padded to a whole byte. The frame type fixes the size, so the reader
// indexes the file by walking those bytes; every frame is 20 ms. In a multichannel file one frame
// per channel makes a frame block.
//
// A 3GP / MP4 sample holds one or more such frames back to back (no magic); the decoder walks all
// of them, so both containers hand it the same packets.

import CoreMedia
import Foundation

enum AmrFraming {
  /// What a multichannel storage file's track carries as codec private data (then the channel count).
  static let multichannelTag: [UInt8] = Array("AMR_MC".utf8)
  /// Bytes of a frame (TOC included) by frame type: narrowband modes 4.75 ... 12.2, SID, others.
  static let narrowbandSize: [Int] = [13, 14, 16, 18, 20, 21, 27, 32, 6, 1, 1, 1, 1, 1, 1, 1]
  /// Wideband modes 6.60 ... 23.85, SID, others.
  static let widebandSize: [Int] = [18, 24, 33, 37, 41, 47, 51, 59, 61, 6, 1, 1, 1, 1, 1, 1]
  /// Bits of each narrowband frame type's payload (speech modes, SID).
  static let narrowbandBits: [Int] = [95, 103, 118, 134, 148, 159, 204, 244, 39]
  /// Bits of each wideband frame type's payload (speech modes, SID).
  static let widebandBits: [Int] = [132, 177, 253, 285, 317, 365, 397, 461, 477, 40]

  static func frameSize(_ toc: UInt8, wideband: Bool) -> Int {
    (wideband ? widebandSize : narrowbandSize)[Int(toc >> 3) & 15]
  }

  /// The magic line of a storage file: (wideband, channel count, header bytes).
  static func header(_ b: [UInt8]) -> (wideband: Bool, channels: Int, size: Int)? {
    func starts(_ s: String) -> Bool { b.starts(with: Array(s.utf8)) }
    if starts("#!AMR\n") { return (false, 1, 6) }
    if starts("#!AMR-WB\n") { return (true, 1, 9) }
    for (magic, wide) in [("#!AMR_MC1.0\n", false), ("#!AMR-WB_MC1.0\n", true)] where starts(magic) {
      let at = magic.utf8.count
      guard b.count >= at + 4 else { return nil }
      let channels = Int(b[at + 3] & 0x0F)
      guard channels > 0 else { return nil }
      return (wide, channels, at + 4)
    }
    return nil
  }
}

final class AmrFileDemuxer: RawAudioDemuxer {
  private let indexed: IndexedAudioDemuxer
  var track: MediaTrack { indexed.track }
  var durationNs: Int64 { indexed.durationNs }

  static func matches(_ head: [UInt8]) -> Bool { AmrFraming.header(head) != nil }

  init?(input: RawAudioInput) {
    let source = input.source
    guard let head = source.read(input.start, 16).map({ [UInt8]($0) }),
          let (wideband, channels, headerSize) = AmrFraming.header(head) else { return nil }
    let samplesPerFrame: Int64 = wideband ? 320 : 160
    var entries: [IndexedAudioDemuxer.Entry] = []
    var offset = input.start + Int64(headerSize)
    let end = input.end
    // Walk the TOC bytes in chunks; a frame block is one frame per channel.
    var chunk: [UInt8] = []
    var chunkStart: Int64 = offset
    func byte(at position: Int64) -> UInt8? {
      if position < chunkStart || position >= chunkStart + Int64(chunk.count) {
        let length = Int(min(1 << 16, end - position))
        guard length > 0, let data = source.read(position, length) else { return nil }
        chunk = [UInt8](data)
        chunkStart = position
      }
      return chunk[Int(position - chunkStart)]
    }
    scan: while offset < end {
      var blockSize: Int64 = 0
      for _ in 0..<channels {
        guard let toc = byte(at: offset + blockSize) else { break scan }
        blockSize += Int64(AmrFraming.frameSize(toc, wideband: wideband))
      }
      guard offset + blockSize <= end else { break }
      entries.append(.init(offset: offset, size: Int(blockSize), sample: Int64(entries.count) * samplesPerFrame))
      offset += blockSize
    }
    guard !entries.isEmpty else { return nil }
    var t = MediaTrack()
    t.number = 1
    t.kind = .audio
    t.codecId = wideband ? "A_AMR/WB" : "A_AMR/NB"
    t.sampleRate = wideband ? 16000 : 8000
    t.channels = channels
    // Multichannel storage files say so here; 3GP sample entries always claim two channels.
    if channels > 1 { t.codecPrivate = Data(AmrFraming.multichannelTag + [UInt8(channels)]) }
    t.bitDepth = 16
    t.defaultDurationNs = 20_000_000
    indexed = IndexedAudioDemuxer(track: t, source: source, entries: entries,
                                  totalSamples: Int64(entries.count) * samplesPerFrame)
  }

  func seek(toNs ns: Int64) { indexed.seek(toNs: ns) }
  func nextPacket() -> MediaPacket? { indexed.nextPacket() }
}

enum AmrRouting {
  /// The decoder for an AMR track, or nil when [t] is not one.
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? {
    let wideband: Bool
    switch t.codecId {
    case "A_AMR/NB": wideband = false
    case "A_AMR/WB": wideband = true
    default: return nil
    }
    var channels = 1
    if let tag = t.codecPrivate.map({ [UInt8]($0) }), tag.count == AmrFraming.multichannelTag.count + 1,
       tag.starts(with: AmrFraming.multichannelTag) {
      channels = max(1, min(Int(tag[tag.count - 1]), 8))
    }
    return NativeAudioFormats.decoded { AmrDecoder(wideband: wideband, channels: channels) }
  }
}

/// AMR-NB or AMR-WB packets (one or more storage frames each) to 16-bit PCM.
final class AmrDecoder: NativeIntegerPcmDecoder {
  let sampleRate: Double
  let channels: Int
  let bitsPerSample = 16
  var outputFormat: CMAudioFormatDescription { output.format }
  private let output: IntegerPcmOutput
  private let wideband: Bool
  private var lanes: [AmrFrameDecoder]

  init?(wideband: Bool, channels: Int) {
    let rate: Double = wideband ? 16000 : 8000
    guard let output = IntegerPcmOutput(sampleRate: rate, speakers: IntegerPcmOutput.speakers(channels), bits: 16) else {
      return nil
    }
    sampleRate = rate
    self.channels = channels
    self.wideband = wideband
    self.output = output
    lanes = (0..<channels).map { _ in AmrFrameDecoder(wideband: wideband) }
  }

  func reset() {
    lanes = (0..<channels).map { _ in AmrFrameDecoder(wideband: wideband) }
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let samples = decodeSamples(packet) else { return nil }
    return output.sample(samples, ptsNs: ptsNs)
  }

  func decodeSamples(_ packet: Data) -> [Int32]? {
    let bytes = [UInt8](packet)
    var perChannel = [[Int16]](repeating: [], count: channels)
    var at = 0
    var lane = 0
    while at < bytes.count {
      let size = AmrFraming.frameSize(bytes[at], wideband: wideband)
      // A frame cut short by the end of the packet is dropped.
      guard at + size <= bytes.count else { break }
      perChannel[lane].append(contentsOf: lanes[lane].decode(toc: bytes[at], payload: bytes[(at + 1)..<(at + size)]))
      at += size
      lane = (lane + 1) % channels
    }
    let frames = perChannel.map(\.count).min() ?? 0
    guard frames > 0 else { return nil }
    var out = [Int32](repeating: 0, count: frames * channels)
    for c in 0..<channels {
      for i in 0..<frames { out[i * channels + c] = Int32(perChannel[c][i]) }
    }
    return out
  }
}

/// One channel's frame layer: frame types, the storage bit order, homing frames, the output mask.
final class AmrFrameDecoder {
  private let wideband: Bool
  private let narrow: AmrNbSpeechDecoder?
  private let wide: AmrWbSpeechDecoder?
  /// The parameter bits of the last frame that carried any (a SID or empty frame leaves the rest
  /// as it was, as the standard's reference decoder does for its homing test).
  private var bits = [UInt8](repeating: 0, count: 477)
  private var lastMode = 0
  /// Whether the last frame was a decoder homing frame (a fresh decoder counts as homed).
  private var homed = true

  init(wideband: Bool) {
    self.wideband = wideband
    narrow = wideband ? nil : AmrNbSpeechDecoder()
    wide = wideband ? AmrWbSpeechDecoder() : nil
  }

  /// One 20 ms frame: 160 (narrowband) or 320 (wideband) samples.
  func decode(toc: UInt8, payload: ArraySlice<UInt8>) -> [Int16] {
    wideband ? decodeWide(toc: toc, payload: payload) : decodeNarrow(toc: toc, payload: payload)
  }

  /// Payload bits in storage order, scattered to parameter order.
  private func unpack(_ payload: ArraySlice<UInt8>, count: Int, order: [Int16]?) {
    let p = Array(payload)
    for k in 0..<count {
      let bit = k >> 3 < p.count ? (p[k >> 3] >> (7 - UInt8(k & 7))) & 1 : 0
      bits[order.map { Int($0[k]) } ?? k] = bit
    }
  }

  /// The bit after [count] payload bits.
  private func bit(_ payload: ArraySlice<UInt8>, _ k: Int) -> UInt8 {
    let p = Array(payload)
    return k >> 3 < p.count ? (p[k >> 3] >> (7 - UInt8(k & 7))) & 1 : 0
  }

  /// Fields of [widths] bits read MSB first from the parameter bits.
  private func fields(_ widths: [Int16]) -> [Int16] {
    var at = 0
    return widths.map { w in
      var v: Int16 = 0
      for _ in 0..<Int(w) {
        v = (v << 1) | Int16(bits[at])
        at += 1
      }
      return v
    }
  }

  /// Whether the parameter bits are the decoder homing frame of [mode] ([firstSubframe]: up to the
  /// end of the first subframe only).
  private func isHoming(_ pattern: [UInt8], bitCount: Int, skip: Set<Int> = []) -> Bool {
    for k in 0..<bitCount where !skip.contains(k) {
      if bits[k] != (pattern[k >> 3] >> (7 - UInt8(k & 7))) & 1 { return false }
    }
    return true
  }

  private func decodeNarrow(toc: UInt8, payload: ArraySlice<UInt8>) -> [Int16] {
    guard let narrow else { return [] }
    let type = Int(toc >> 3) & 15
    let good = (toc >> 2) & 1 == 1
    var kind: AmrFrameKind
    var mode: Int
    if type < 8 {
      unpack(payload, count: AmrFraming.narrowbandBits[type], order: AmrNbTables.storageOrder[type])
      kind = good ? .speech : .speechBad
      mode = type
    } else if type == 8 {
      unpack(payload, count: 35, order: nil)
      let update = bit(payload, 35) == 1
      // The 3-bit mode indication is sent least significant bit first.
      mode = Int(bit(payload, 36)) | Int(bit(payload, 37)) << 1 | Int(bit(payload, 38)) << 2
      kind = good ? (update ? .sidUpdate : .sidFirst) : .sidBad
    } else {
      kind = .noData
      mode = lastMode
    }
    if kind != .noData { lastMode = mode }
    let homingBits = AmrNbTables.homingFrames[mode]
    var homing = false
    if homed {
      homing = isHoming(homingBits, bitCount: AmrNbTables.homingFirstSubframeBits[mode])
    }
    var out: [Int16]
    if homing, homed {
      out = [Int16](repeating: 8, count: AmrNbSpeechDecoder.frameLength)
    } else {
      let layout = kind == .sidUpdate || kind == .sidBad ? AmrNbTables.fieldBits[8] : AmrNbTables.fieldBits[mode]
      out = narrow.decode(mode: mode, kind: kind, params: fields(layout))
    }
    if !homed {
      homing = isHoming(homingBits, bitCount: AmrNbTables.fieldBits[mode].reduce(0) { $0 + Int($1) })
    }
    if homing { narrow.reset() }
    homed = homing
    return out
  }

  /// The 23.85 kbit/s high-band gain bits the homing test ignores (4 per subframe).
  private static let highBandGainBits: Set<Int> = {
    var s = Set<Int>()
    var at = 1 + 46
    for sub in 0..<4 {
      at += (sub % 2 == 0 ? 9 : 6) + 1 + 88 + 7
      for k in 0..<4 { s.insert(at + k) }
      at += 4
    }
    return s
  }()

  private func decodeWide(toc: UInt8, payload: ArraySlice<UInt8>) -> [Int16] {
    guard let wide else { return [] }
    let type = Int(toc >> 3) & 15
    let good = (toc >> 2) & 1 == 1
    var kind: AmrFrameKind
    var mode = lastMode
    if type < 9 {
      unpack(payload, count: AmrFraming.widebandBits[type], order: AmrWbTables.storageOrder[type])
      kind = good ? .speech : .speechBad
      mode = type
    } else if type == 9 {
      unpack(payload, count: 35, order: AmrWbTables.storageOrder[9])
      kind = good ? (bit(payload, 35) == 1 ? .sidUpdate : .sidFirst) : .sidBad
    } else if type == 14 {
      kind = .speechLost
    } else {
      kind = .noData
    }
    lastMode = mode
    let homingBits = AmrWbTables.homingFrames[mode]
    var homing = false
    let empty = kind == .noData || kind == .speechLost
    if !empty, homed {
      homing = mode == 8
        ? isHoming(homingBits, bitCount: 473, skip: Self.highBandGainBits)
        : isHoming(homingBits, bitCount: AmrWbTables.homingFirstSubframeBits[mode])
    }
    var out: [Int16]
    if homing, homed {
      out = [Int16](repeating: 8, count: AmrWbSpeechDecoder.frameLength)
    } else {
      out = wide.decode(mode: mode, kind: kind, bits: bits)
    }
    for i in 0..<out.count { out[i] &= ~3 }
    if !homed {
      homing = mode == 8
        ? isHoming(homingBits, bitCount: 473, skip: Self.highBandGainBits)
        : isHoming(homingBits, bitCount: AmrFraming.widebandBits[mode])
    }
    if homing { wide.reset() }
    homed = homing
    return out
  }
}
