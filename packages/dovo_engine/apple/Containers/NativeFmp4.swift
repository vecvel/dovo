// OWNER: NAT-05
//
// Dovo's own fragmented-MP4 writer (ISO/IEC 14496-12) for the HLS packager: one track per stream,
// an init segment (ftyp + moov with an empty sample table and mvex) and media segments
// (moof + mdat) whose decode times come straight from the packager, so any segment can be built on
// its own in any order. Sample entries are written by the caller (video and audio know their own
// configuration boxes).

import Foundation

/// A big-endian box builder.
struct Mp4Bytes {
  private(set) var data = Data()

  init(capacity: Int = 256) { data.reserveCapacity(capacity) }

  mutating func u8(_ v: UInt8) { data.append(v) }
  mutating func u16(_ v: Int) { data.append(UInt8(truncatingIfNeeded: v >> 8)); data.append(UInt8(truncatingIfNeeded: v)) }
  mutating func u24(_ v: Int) { for s in [16, 8, 0] { data.append(UInt8(truncatingIfNeeded: v >> s)) } }
  mutating func u32(_ v: Int) { for s in [24, 16, 8, 0] { data.append(UInt8(truncatingIfNeeded: v >> s)) } }
  mutating func u64(_ v: Int64) { for s in stride(from: 56, through: 0, by: -8) { data.append(UInt8(truncatingIfNeeded: v >> Int64(s))) } }
  mutating func zeros(_ n: Int) { data.append(contentsOf: repeatElement(0, count: n)) }
  mutating func bytes(_ d: Data) { data.append(d) }
  mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
  mutating func fourcc(_ s: String) {
    var b = Array(s.utf8.prefix(4))
    while b.count < 4 { b.append(0x20) }
    data.append(contentsOf: b)
  }

  /// A box of [type] whose body [content] writes.
  mutating func box(_ type: String, _ content: (inout Mp4Bytes) -> Void) {
    let start = data.count
    u32(0)
    fourcc(type)
    content(&self)
    patch32(at: start, data.count - start)
  }

  /// A full box (version and flags) of [type].
  mutating func fullBox(_ type: String, version: UInt8 = 0, flags: Int = 0, _ content: (inout Mp4Bytes) -> Void) {
    box(type) { b in
      b.u8(version)
      b.u24(flags)
      content(&b)
    }
  }

  mutating func patch32(at offset: Int, _ v: Int) {
    for (i, s) in [24, 16, 8, 0].enumerated() { data[data.startIndex + offset + i] = UInt8(truncatingIfNeeded: v >> s) }
  }

  static let unityMatrix: [Int] = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000]
}

/// One sample of a media segment: its bytes and timing in the track's timescale.
struct Fmp4Sample {
  let data: Data
  /// The decode time.
  let dts: Int64
  let duration: Int
  /// Presentation minus decode time.
  let compositionOffset: Int
  let keyframe: Bool
  /// `is_leading` (ISO/IEC 14496-12 §8.8.3.1): 1 for a picture shown before the sync sample it
  /// follows that can't be decoded from it (an open GOP), 0 when unknown.
  var leading = 0

  /// The sample's flags in a `trun`.
  var flags: Int { (keyframe ? NativeFmp4.syncFlags : NativeFmp4.nonSyncFlags) | leading << 26 }
}

enum NativeFmp4 {
  enum Handler {
    case video(width: Int, height: Int)
    case audio

    var type: String {
      switch self {
      case .video: return "vide"
      case .audio: return "soun"
      }
    }
  }

  /// The init segment of a single-track stream: [entry] writes its sample entry box.
  static func initSegment(handler: Handler, timescale: Int, language: String?,
                          entry: (inout Mp4Bytes) -> Void) -> Data {
    var b = Mp4Bytes(capacity: 1024)
    b.box("ftyp") { b in
      b.fourcc("iso6")
      b.u32(1)
      for brand in ["iso6", "cmfc", "mp41", "dash"] { b.fourcc(brand) }
    }
    b.box("moov") { b in
      b.fullBox("mvhd") { b in
        b.u32(0); b.u32(0) // creation, modification
        b.u32(1000); b.u32(0) // timescale, duration
        b.u32(0x10000); b.u16(0x100); b.zeros(10)
        for m in Mp4Bytes.unityMatrix { b.u32(m) }
        b.zeros(24)
        b.u32(2) // next track id
      }
      b.box("trak") { b in
        b.fullBox("tkhd", flags: 3) { b in
          b.u32(0); b.u32(0)
          b.u32(1); b.u32(0) // track id, reserved
          b.u32(0); b.zeros(8) // duration, reserved
          b.u16(0); b.u16(0) // layer, alternate group
          if case .audio = handler { b.u16(0x100) } else { b.u16(0) }
          b.u16(0)
          for m in Mp4Bytes.unityMatrix { b.u32(m) }
          if case let .video(width, height) = handler {
            b.u32(width << 16); b.u32(height << 16)
          } else {
            b.u32(0); b.u32(0)
          }
        }
        b.box("mdia") { b in
          b.fullBox("mdhd") { b in
            b.u32(0); b.u32(0)
            b.u32(timescale); b.u32(0)
            b.u16(packedLanguage(language))
            b.u16(0)
          }
          b.fullBox("hdlr") { b in
            b.u32(0)
            b.fourcc(handler.type)
            b.zeros(12)
            b.bytes(Array((handler.type == "vide" ? "Video" : "Audio").utf8) + [0])
          }
          b.box("minf") { b in
            if case .video = handler {
              b.fullBox("vmhd", flags: 1) { b in b.zeros(8) }
            } else {
              b.fullBox("smhd") { b in b.zeros(4) }
            }
            b.box("dinf") { b in
              b.fullBox("dref") { b in
                b.u32(1)
                b.fullBox("url ", flags: 1) { _ in }
              }
            }
            b.box("stbl") { b in
              b.fullBox("stsd") { b in
                b.u32(1)
                entry(&b)
              }
              b.fullBox("stts") { b in b.u32(0) }
              b.fullBox("stsc") { b in b.u32(0) }
              b.fullBox("stsz") { b in b.u32(0); b.u32(0) }
              b.fullBox("stco") { b in b.u32(0) }
            }
          }
        }
      }
      b.box("mvex") { b in
        b.fullBox("trex") { b in
          b.u32(1); b.u32(1) // track id, sample description index
          b.u32(0); b.u32(0); b.u32(0) // default duration, size, flags
        }
      }
    }
    return b.data
  }

  /// One media segment (moof + mdat) of [samples], numbered [sequence] (from 1).
  static func mediaSegment(sequence: Int, samples: [Fmp4Sample]) -> Data {
    guard let first = samples.first else { return Data() }
    let hasOffsets = samples.contains { $0.compositionOffset != 0 }
    let signed = samples.contains { $0.compositionOffset < 0 }
    let hasFlags = samples.contains { !$0.keyframe || $0.leading != 0 }
    var flags = 0x1 | 0x100 | 0x200 // data offset, duration, size
    if hasFlags { flags |= 0x400 }
    if hasOffsets { flags |= 0x800 }
    let payload = samples.reduce(0) { $0 + $1.data.count }
    var b = Mp4Bytes(capacity: 128 + samples.count * 16)
    var dataOffsetAt = 0
    b.box("moof") { b in
      b.fullBox("mfhd") { b in b.u32(sequence) }
      b.box("traf") { b in
        // Default base is the moof; keyframe flags by default (audio needs no per-sample flags).
        b.fullBox("tfhd", flags: 0x020000 | 0x20) { b in
          b.u32(1)
          b.u32(syncFlags)
        }
        b.fullBox("tfdt", version: 1) { b in b.u64(max(0, first.dts)) }
        b.fullBox("trun", version: signed ? 1 : 0, flags: flags) { b in
          b.u32(samples.count)
          dataOffsetAt = b.data.count
          b.u32(0)
          for s in samples {
            b.u32(s.duration)
            b.u32(s.data.count)
            if hasFlags { b.u32(s.flags) }
            if hasOffsets { b.u32(s.compositionOffset) }
          }
        }
      }
    }
    // The data offset counts from the moof's first byte to the first sample in the mdat.
    b.patch32(at: dataOffsetAt, b.data.count + 8)
    var out = b.data
    out.reserveCapacity(out.count + 8 + payload)
    var header = Mp4Bytes(capacity: 8)
    header.u32(payload + 8)
    header.fourcc("mdat")
    out.append(header.data)
    for s in samples { out.append(s.data) }
    return out
  }

  /// sample_depends_on = 2 (an I picture).
  static let syncFlags = 0x0200_0000
  /// sample_depends_on = 1, sample_is_non_sync_sample.
  static let nonSyncFlags = 0x0101_0000

  /// ISO 639-2/T packed into 15 bits ('und' when unknown).
  static func packedLanguage(_ language: String?) -> Int {
    var code = Array((language ?? "und").lowercased().utf8)
    if code.count != 3 || !code.allSatisfy({ $0 >= 0x61 && $0 <= 0x7A }) { code = Array("und".utf8) }
    return code.reduce(0) { $0 << 5 | Int($1 - 0x60) }
  }
}
