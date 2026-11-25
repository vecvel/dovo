// OWNER: NAT-07
//
// The stream descriptions of RealMedia (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia): the
// type-specific data of a media properties header, which Dovo keeps as a track's CodecPrivate in
// the same form Matroska stores it for its V_REAL / A_REAL tracks, so the decoders read one layout
// whichever container carried the stream.
//
// - Video: a 26-byte block ("VIDO", the codec FourCC, the picture size, the frame rate in 16.16)
//   followed by the codec's own configuration bytes (sub-version and the extra picture sizes).
// - Audio: the RealAudio header (".ra" 0xFD) in its three layouts: version 3 (14.4 only, no
//   interleaving), version 4 and version 5, with the interleaver, the interleave block geometry
//   and the codec's configuration bytes.

import Foundation

/// The decoder-facing description of a RealVideo stream.
struct RealVideoHeader {
  /// "RV10", "RV20", "RVTR", "RV30", "RV40" (or another FourCC the engine has no decoder for).
  var fourCC = ""
  var width = 0
  var height = 0
  /// Frames per second in 16.16 fixed point (0: unknown).
  var fps = 0
  /// The codec's configuration bytes (after the 26-byte block).
  var config = Data()

  /// The configuration as big-endian 32-bit words (RV10/RV20: word 1 is the stream's sub-version).
  func configWord(_ index: Int) -> UInt32? {
    guard config.count >= (index + 1) * 4 else { return nil }
    return RealMediaText.be(config, index * 4, 4)
  }

  /// Reads the block a media properties header (or a Matroska V_REAL CodecPrivate) holds.
  static func parse(_ d: Data) -> RealVideoHeader? {
    guard d.count >= 26, RealMediaText.be(d, 4, 4) == 0x5649_444F else { return nil } // "VIDO"
    var h = RealVideoHeader()
    h.fourCC = String(bytes: d[(d.startIndex + 8)..<(d.startIndex + 12)], encoding: .ascii) ?? ""
    h.width = Int(RealMediaText.be(d, 12, 2))
    h.height = Int(RealMediaText.be(d, 14, 2))
    h.fps = Int(RealMediaText.be(d, 22, 4))
    // The block's own length bounds the configuration (some muxers pad the header).
    let stated = Int(RealMediaText.be(d, 0, 4))
    let end = stated >= 26 && stated <= d.count ? stated : d.count
    h.config = d.subdata(in: (d.startIndex + 26)..<(d.startIndex + end))
    return h
  }

  /// The Matroska-style codec id for [fourCC].
  var codecId: String {
    switch fourCC {
    case "RVTR": return "V_REAL/RV20"
    default: return "V_REAL/" + fourCC
    }
  }
}

/// The decoder-facing description of a RealAudio stream.
struct RealAudioHeader {
  /// Header layout: 3, 4 or 5.
  var version = 0
  /// "lpcJ" (14.4), "28_8", "cook", "atrc", "sipr", "raac" / "racp" (AAC), "dnet" (byte-swapped
  /// AC-3) or another FourCC.
  var fourCC = ""
  /// The interleaver: "Int0" (none), "Int4" (28.8), "genr" (Cook, ATRAC3), "sipr", "vbrs" / "vbrf"
  /// (AAC access units with a length table).
  var interleaver = "Int0"
  var flavor = 0
  /// Bytes of one coded frame as the interleaver moves it (28.8).
  var codedFrameSize = 0
  /// Rows of one interleave block (sub-packets per block).
  var subPacketHeight = 1
  /// Bytes of one interleave row ("frame size" in the header).
  var frameSize = 0
  /// Bytes one sub-packet carries (Cook, ATRAC3: one codec frame).
  var subPacketSize = 0
  var sampleRate = 0
  var sampleBits = 16
  var channels = 1
  /// The codec's configuration bytes (Cook, ATRAC3 and Sipro parameters; AAC's
  /// AudioSpecificConfig).
  var config = Data()
  /// Title, author, copyright and comment, when the header carries them (stand-alone .ra files).
  var metadata: [String: String] = [:]
  /// Where the header ends (in a stand-alone .ra file, where the audio starts).
  var length = 0

  /// The Matroska-style codec id.
  var codecId: String {
    switch fourCC {
    case "lpcJ": return "A_REAL/14_4"
    case "28_8": return "A_REAL/28_8"
    case "cook": return "A_REAL/COOK"
    case "atrc": return "A_REAL/ATRC"
    case "sipr": return "A_REAL/SIPR"
    case "raac", "racp": return "A_AAC"
    case "dnet": return "A_AC3"
    default: return "A_REAL/" + fourCC
    }
  }

  /// Sipro's bytes per coded frame for each flavor (the flavor picks the bit rate).
  static let siproFrameBytes = [29, 19, 37, 20]

  /// Bytes of one codec frame as the decoder takes it (a packet carries whole frames).
  var codecFrameSize: Int {
    switch fourCC {
    case "lpcJ": return 20
    case "28_8": return codedFrameSize
    case "sipr": return flavor < Self.siproFrameBytes.count ? Self.siproFrameBytes[flavor] : 0
    case "cook", "atrc": return subPacketSize
    default: return 0
    }
  }

  /// Samples per channel one codec frame decodes to (0: unknown).
  var samplesPerFrame: Int {
    switch fourCC {
    case "lpcJ", "28_8": return 160
    case "atrc": return 1024
    case "cook":
      // The configuration's second word: samples per frame over all the frame's channels.
      guard config.count >= 8, channels > 0 else { return 0 }
      let total = Int(RealMediaText.be(config, 4, 2))
      return Self.cookSamples(total: total, config: config, channels: channels)
    case "sipr":
      switch codecFrameSize {
      case 20: return 160 // 16 kbit/s at 16 kHz
      case 19: return 144 // 8.5 kbit/s
      case 29: return 288 // 6.5 kbit/s, two frames
      case 37: return 480 // 5 kbit/s, two frames
      default: return 0
      }
    case "raac", "racp": return 1024
    default: return 0
    }
  }

  /// Cook states samples per frame over the first channel group: the whole stream for the version 1
  /// (mono, stereo, joint stereo); for multichannel (version word 0x02000000) one channel or a pair,
  /// which the group's channel mask (the word after the first 16 bytes) tells.
  private static func cookSamples(total: Int, config: Data, channels: Int) -> Int {
    let version = RealMediaText.be(config, 0, 4) >> 24
    guard version == 2 else { return total / channels }
    guard config.count >= 20 else { return total }
    return RealMediaText.be(config, 16, 4).nonzeroBitCount > 1 ? total / 2 : total
  }

  /// One frame's length in nanoseconds (0: unknown).
  var frameDurationNs: Int64 {
    let samples = samplesPerFrame
    guard samples > 0, sampleRate > 0 else { return 0 }
    return Int64(samples) * 1_000_000_000 / Int64(sampleRate)
  }

  /// Whether the stream's frames are spread over an interleave block that has to be gathered whole.
  var isBlockInterleaved: Bool { ["Int4", "genr", "sipr"].contains(interleaver) && subPacketHeight > 0 && frameSize > 0 }

  /// Whether each packet carries AAC access units behind a length table.
  var isLengthPrefixed: Bool { interleaver == "vbrs" || interleaver == "vbrf" }

  /// Reads a RealAudio header starting at its ".ra" 0xFD signature. [standalone]: the header of a
  /// .ra file, which carries metadata strings after the FourCC and no configuration bytes.
  static func parse(_ d: Data, standalone: Bool = false) -> RealAudioHeader? {
    var r = Reader(d)
    guard r.u32() == 0x2E72_61FD, let version = r.u16() else { return nil }
    var h = RealAudioHeader()
    h.version = version
    if version == 3 {
      guard let headerSize = r.u16() else { return nil }
      let start = r.offset
      r.skip(8)
      _ = r.u16() // bytes per minute
      r.skip(4)
      for name in metadataNames {
        if let text = r.string8(), !text.isEmpty { h.metadata[name] = text }
      }
      h.fourCC = "lpcJ"
      h.sampleRate = 8000
      h.channels = 1
      h.interleaver = "Int0"
      h.length = max(r.offset, start + headerSize)
      return r.failed || h.length > d.count ? nil : h
    }
    guard version == 4 || version == 5 else { return nil }
    r.skip(2)
    _ = r.u32() // ".ra4" / ".ra5"
    _ = r.u32() // data size
    _ = r.u16() // version again
    _ = r.u32() // header size
    h.flavor = r.u16() ?? 0
    h.codedFrameSize = Int(r.u32() ?? 0)
    r.skip(12)
    h.subPacketHeight = r.u16() ?? 0
    h.frameSize = r.u16() ?? 0
    h.subPacketSize = r.u16() ?? 0
    r.skip(2)
    if version == 5 { r.skip(6) }
    h.sampleRate = r.u16() ?? 0
    r.skip(2)
    h.sampleBits = r.u16() ?? 16
    h.channels = r.u16() ?? 0
    if version == 5 {
      h.interleaver = r.fourCC() ?? ""
      h.fourCC = r.fourCC() ?? ""
    } else {
      h.interleaver = r.string8() ?? ""
      h.fourCC = r.string8() ?? ""
    }
    guard !r.failed else { return nil }
    if standalone {
      // Three flag bytes, then title, author, copyright and comment.
      r.skip(3)
      for name in metadataNames {
        if let text = r.string8(), !text.isEmpty { h.metadata[name] = text }
      }
    } else if ["cook", "atrc", "sipr", "raac", "racp"].contains(h.fourCC) {
      r.skip(version == 5 ? 4 : 3)
      if let length = r.u32(), length > 0, length < 1 << 20, let bytes = r.bytes(Int(length)) {
        // AAC's configuration starts after one byte (the configuration's type).
        h.config = h.fourCC.hasPrefix("ra") ? bytes.dropFirst() : bytes
        h.config = Data(h.config)
      }
    }
    h.length = min(r.offset, d.count)
    guard h.channels > 0, h.sampleRate > 0, h.isValid else { return nil }
    return h
  }

  /// The interleaver geometry the stream states is one Dovo can undo safely.
  private var isValid: Bool {
    switch interleaver {
    case "Int4":
      // Rows of half a block of coded frames: every pair of rows holds one column of frames.
      return codedFrameSize > 0 && subPacketHeight > 1 && codedFrameSize <= frameSize
        && codedFrameSize * subPacketHeight == 2 * frameSize
    case "genr":
      return subPacketSize > 0 && subPacketSize <= frameSize && frameSize % subPacketSize == 0 && subPacketHeight > 0
    case "sipr":
      return codecFrameSize > 0 && frameSize > 0 && subPacketHeight > 0
    case "Int0", "vbrs", "vbrf": return true
    default: return false
    }
  }

  static let metadataNames = ["title", "author", "copyright", "comment"]

  /// A forgiving big-endian reader: a short read sets [failed] and yields nil.
  private struct Reader {
    let d: Data
    var offset = 0
    var failed = false

    init(_ d: Data) { self.d = d }

    mutating func take(_ n: Int) -> Bool {
      guard n >= 0, offset + n <= d.count else {
        failed = true
        return false
      }
      offset += n
      return true
    }

    mutating func skip(_ n: Int) { _ = take(n) }

    mutating func u16() -> Int? { take(2) ? Int(RealMediaText.be(d, offset - 2, 2)) : nil }

    mutating func u32() -> UInt32? { take(4) ? RealMediaText.be(d, offset - 4, 4) : nil }

    mutating func bytes(_ n: Int) -> Data? {
      take(n) ? d.subdata(in: (d.startIndex + offset - n)..<(d.startIndex + offset)) : nil
    }

    mutating func fourCC() -> String? { bytes(4).map { String(decoding: $0, as: UTF8.self) } }

    mutating func string8() -> String? {
      guard take(1) else { return nil }
      let n = Int(d[d.startIndex + offset - 1])
      return bytes(n).map { RealMediaText.decode($0) }
    }
  }
}

/// Text and numbers in RealMedia headers (the headers carry their own reader, so the decoders
/// build without the container layer).
enum RealMediaText {
  /// UTF-8 when it is valid, else Latin-1, without trailing NULs.
  static func decode(_ d: Data) -> String {
    let trimmed = d.prefix { $0 != 0 }
    return String(data: trimmed, encoding: .utf8) ?? String(data: trimmed, encoding: .isoLatin1) ?? ""
  }

  /// [count] bytes at [offset] of [d] (relative to its start) as a big-endian number.
  static func be(_ d: Data, _ offset: Int, _ count: Int) -> UInt32 {
    var v: UInt32 = 0
    let base = d.startIndex + offset
    for i in 0..<count { v = v << 8 | UInt32(d[base + i]) }
    return v
  }
}
