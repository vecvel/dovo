// OWNER: NAT-06
//
// Dolby TrueHD (MLP) framing for Dovo's own TrueHD decoder (docs/v1.2/player/NATIVE_ENGINE.md,
// step 3b): each access unit starts with a check nibble, its length in 16-bit words and the input
// timing; a major sync (0xF8726FBA) every so often carries the sample rate, the channel
// arrangements of the 2-, 6- and 8-channel presentations, and the substream count. The substream
// directory follows each access unit header. Atmos streams carry an extra substream with object
// data; the 7.1 (or 5.1) bed is decoded from the substreams before it.

import Foundation

/// The major sync of a TrueHD stream (or of an MLP one, its DVD-Audio predecessor: 0xF8726FBB, the
/// rate and one channel assignment in place of TrueHD's presentations; the rest is shared).
struct TrueHdMajorSync {
  static let sync: UInt32 = 0xF872_6FBA
  static let mlpSync: UInt32 = 0xF872_6FBB

  /// MLP's channel assignments (5 bits) in decoded channel order.
  private static let mlpAssignments: [[NativeSpeaker]] = [
    [.center], [.left, .right], [.left, .right, .centerSurround], [.left, .right, .leftSurround, .rightSurround],
    [.left, .right, .lfe], [.left, .right, .lfe, .centerSurround], [.left, .right, .lfe, .leftSurround, .rightSurround],
    [.left, .right, .center], [.left, .right, .center, .centerSurround],
    [.left, .right, .center, .leftSurround, .rightSurround], [.left, .right, .center, .lfe],
    [.left, .right, .center, .lfe, .centerSurround], [.left, .right, .center, .lfe, .leftSurround, .rightSurround],
    [.left, .right, .center, .centerSurround], [.left, .right, .center, .leftSurround, .rightSurround],
    [.left, .right, .center, .lfe], [.left, .right, .center, .lfe, .centerSurround],
    [.left, .right, .center, .lfe, .leftSurround, .rightSurround], [.left, .right, .leftSurround, .rightSurround, .lfe],
    [.left, .right, .leftSurround, .rightSurround, .center], [.left, .right, .leftSurround, .rightSurround, .center, .lfe],
  ]

  let sampleRate: Int
  /// The 4-bit rate code (0–2: 48 kHz × 2^n, 8–10: 44.1 kHz × 2^n).
  var rateCode = 0
  /// Channels of the 6-channel presentation (5.1 or fewer) and its speakers.
  let speakers6: [NativeSpeaker]
  /// Channels of the 8-channel presentation (7.1 bed), when the stream has one.
  let speakers8: [NativeSpeaker]
  let substreams: Int
  /// The substream info byte: which substreams carry the 6- and 8-channel presentations (bit 7: a
  /// 16-channel spatial presentation, Atmos, in the fourth substream).
  var substreamInfo = 0
  /// Bytes the major sync occupies after the access unit header (28, or more with extension
  /// blocks, which Atmos streams carry).
  let length: Int

  /// The fullest presentation: the 8-channel one when present, else the 6-channel one.
  var bestSpeakers: [NativeSpeaker] { speakers8.isEmpty ? speakers6 : speakers8 }

  /// 6-channel channel_arrangement bits, low bit first: L R / C / LFE / Ls Rs / Lvh Rvh / Lc Rc /
  /// Lrs Rrs / Cs / Ts / Lsd Rsd / Lw Rw / Cvh / LFE2.
  private static let groups: [[NativeSpeaker]] = [
    [.left, .right], [.center], [.lfe], [.leftSurround, .rightSurround],
    [.verticalHeightLeft, .verticalHeightRight], [.leftCenter, .rightCenter],
    [.rearSurroundLeft, .rearSurroundRight], [.centerSurround], [.topCenterSurround],
    [.leftSurroundDirect, .rightSurroundDirect], [.leftWide, .rightWide], [.verticalHeightCenter], [.lfe2],
  ]

  static func speakers(arrangement: Int, bits: Int) -> [NativeSpeaker] {
    var out: [NativeSpeaker] = []
    for i in 0..<bits where arrangement & (1 << i) != 0 { out += groups[i] }
    return out
  }

  private static func rate(_ bits: Int) -> Int {
    switch bits {
    case 0...2: return 48000 << bits
    case 8...10: return 44100 << (bits - 8)
    default: return 0
    }
  }

  /// The major sync at [offset] in [data] (just after an access unit header), or nil.
  static func parse(_ data: Data, at offset: Int) -> TrueHdMajorSync? {
    guard offset >= 0, offset + 28 <= data.count else { return nil }
    var b = NativeBits(data, offset: offset)
    let word = b.read(32)
    guard word == sync || word == mlpSync else { return nil }
    let rateCode: Int
    var speakers6: [NativeSpeaker], speakers8: [NativeSpeaker] = []
    if word == sync {
      rateCode = Int(b.read(4))
      b.skip(4)  // reserved
      b.skip(2)  // 2-ch presentation modifier
      b.skip(2)  // 6-ch modifier
      speakers6 = speakers(arrangement: Int(b.read(5)), bits: 5)
      b.skip(2)  // 8-ch modifier
      speakers8 = speakers(arrangement: Int(b.read(13)), bits: 13)
    } else {
      b.skip(8)  // the two channel groups' sample sizes
      rateCode = Int(b.read(4))
      // A second group at another rate isn't decoded.
      let rate2 = Int(b.read(4))
      guard rate2 == rateCode || rate2 == 15 else { return nil }
      b.skip(11) // reserved
      let assignment = Int(b.read(5))
      guard assignment < mlpAssignments.count else { return nil }
      speakers6 = mlpAssignments[assignment]
    }
    let rate = rate(rateCode)
    guard b.read(16) == 0xB752, rate > 0 else { return nil } // signature
    b.skip(16) // flags
    b.skip(16) // reserved
    b.skip(1)  // variable rate
    b.skip(15) // peak data rate
    let substreams = Int(b.read(4))
    b.skip(2)  // reserved
    b.skip(2)  // extended substream info
    let substreamInfo = Int(b.read(8))
    // Byte 25 flags extension blocks; byte 26 counts them (two bytes each, after a two-byte header).
    b.seek(toBit: (offset + 25) * 8)
    let hasExtension = b.read(8) & 1 == 1
    let extensions = Int(b.read(8) >> 4)
    // MLP has no extension blocks (its byte 25 is part of other fields).
    let length = 28 + (word == sync && hasExtension ? 2 + extensions * 2 : 0)
    guard offset + length <= data.count else { return nil }
    var major = TrueHdMajorSync(sampleRate: rate, speakers6: speakers6, speakers8: speakers8, substreams: max(substreams, 1),
                                length: length)
    major.rateCode = rateCode
    major.substreamInfo = substreamInfo
    return major
  }
}

/// One access unit: its header and substream directory.
struct TrueHdAccessUnit {
  /// The unit's length in bytes.
  let length: Int
  /// The major sync, when this unit starts with one.
  let major: TrueHdMajorSync?
  /// Where each substream's data ends, as byte offsets from the end of the directory.
  let substreamEnds: [Int]
  /// Where the substream data starts, in bytes from the start of the unit.
  let dataOffset: Int

  /// The access unit at [offset] in [data]; [substreams] comes from the last major sync.
  static func parse(_ data: Data, at offset: Int, substreams known: Int) -> TrueHdAccessUnit? {
    guard offset + 4 <= data.count else { return nil }
    var b = NativeBits(data, offset: offset)
    b.skip(4) // check nibble
    let length = Int(b.read(12)) * 2
    b.skip(16) // input timing
    guard length >= 4, offset + length <= data.count else { return nil }
    let major = TrueHdMajorSync.parse(data, at: offset + 4)
    let count = major?.substreams ?? known
    guard count > 0 else { return nil }
    if let major { b.skip(major.length * 8) }
    var ends: [Int] = []
    for _ in 0..<count {
      let extra = b.bit()
      b.skip(1) // restart nonexistent
      b.skip(1) // crc present
      b.skip(1) // reserved
      ends.append(Int(b.read(12)) * 2)
      if extra { b.skip(16) }
    }
    // Relative to the unit. A damaged directory can point past the unit: such a unit is skipped whole.
    let dataOffset = b.position / 8 - offset
    guard dataOffset <= length else { return nil }
    return TrueHdAccessUnit(length: length, major: major, substreamEnds: ends, dataOffset: dataOffset)
  }
}
