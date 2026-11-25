// OWNER: NAT-05
//
// DTS framing for Dovo's own DTS decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a; ETSI TS
// 102 114): the core frame header (sync 0x7FFE8001). The DTS-HD extension substream that may follow
// it is in DtsSubstream.swift.

import Foundation

/// The core frame header (ETSI TS 102 114 §5.3.1).
struct DtsCoreHeader {
  static let sync: UInt32 = 0x7FFE_8001

  /// 32-sample blocks in the frame (NBLKS + 1).
  let blocks: Int
  /// Bytes in the core frame (FSIZE + 1).
  let frameSize: Int
  /// AMODE: the channel arrangement of the main channels.
  let amode: Int
  let sampleRate: Int
  /// RATE: the transmission bit rate index.
  let rateIndex: Int
  let lfe: Bool
  let crcPresent: Bool
  /// An extension in the core (XCH, X96, XXCH; EXT_AUDIO_ID).
  let extensionId: Int?
  /// TIMEF / AUXF: a time code stamp or auxiliary data follows the audio data.
  let timeStamp: Bool
  let auxiliary: Bool
  /// HFLAG: the ADPCM predictors carry their history over from the previous frame.
  let predictorHistory: Bool
  /// The extended surround (ES) mastering flag (odd PCMR): an XCH channel is folded into the
  /// surrounds.
  let extendedSurround: Bool
  /// PCMR: the source PCM resolution (16, 20 or 24 bits).
  let sourceBits: Int
  /// LFF: 0 no LFE, 1 LFE decimated 128×, 2 decimated 64×.
  let lfeFlag: Int
  /// DYNF: each subframe carries a dynamic range coefficient.
  let dynamicRange: Bool
  /// ASPF: a DSYNC word ends every subsubframe, not only every subframe.
  let syncEverySubsubframe: Bool
  /// FILTS: the perfect-reconstruction QMF.
  let perfectFilter: Bool
  /// SUMF / SUMS: the front or surround pairs are sum/difference coded.
  let frontSumDifference: Bool
  let surroundSumDifference: Bool
  /// Where the primary audio coding header starts, in bits.
  let headerBits: Int

  var samples: Int { blocks * 32 }

  /// Main channels per AMODE (ETSI TS 102 114 table 5-4).
  static let amodeChannels = [1, 2, 2, 2, 2, 3, 3, 4, 4, 5, 6, 6, 6, 7, 8, 8]

  /// The speakers of [amode] (with the LFE last when present), in the core's channel order.
  static func speakers(amode: Int, lfe: Bool) -> [NativeSpeaker]? {
    let main: [NativeSpeaker]
    switch amode {
    case 0: main = [.center]
    case 1, 2, 3, 4: main = [.left, .right]
    case 5: main = [.center, .left, .right]
    case 6: main = [.left, .right, .centerSurround]
    case 7: main = [.center, .left, .right, .centerSurround]
    case 8: main = [.left, .right, .leftSurround, .rightSurround]
    case 9: main = [.center, .left, .right, .leftSurround, .rightSurround]
    default: return nil
    }
    return lfe ? main + [.lfe] : main
  }

  private static let rates = [0, 8000, 16000, 32000, 0, 0, 11025, 22050, 44100, 0, 0, 12000, 24000, 48000, 0, 0]
  private static let resolutions = [16, 16, 20, 20, 0, 24, 24, 0]

  /// The header at the start of [data], or nil when there is no valid core frame there.
  static func parse(_ data: Data) -> DtsCoreHeader? {
    guard data.count >= 16 else { return nil }
    var b = NativeBits(data)
    guard b.read(32) == sync else { return nil }
    b.skip(1) // FTYPE
    b.skip(5) // SHORT
    let cpf = b.bit()
    let nblks = Int(b.read(7))
    let fsize = Int(b.read(14))
    let amode = Int(b.read(6))
    let sfreq = Int(b.read(4))
    let rate = Int(b.read(5))
    b.skip(1) // fixed bit
    let dynf = b.bit()
    let timef = b.bit()
    let auxf = b.bit()
    b.skip(1) // HDCD
    let extId = Int(b.read(3))
    let ext = b.bit()
    let aspf = b.bit()
    let lff = Int(b.read(2))
    let hflag = b.bit()
    if cpf { b.skip(16) } // HCRC
    let filts = b.bit()
    b.skip(4) // VERNUM
    b.skip(2) // CHIST
    let pcmr = Int(b.read(3))
    let sumf = b.bit()
    let sums = b.bit()
    b.skip(4) // DIALNORM
    guard nblks >= 5, fsize >= 95, sfreq < rates.count, rates[sfreq] > 0, amode < amodeChannels.count else { return nil }
    return DtsCoreHeader(blocks: nblks + 1, frameSize: fsize + 1, amode: amode, sampleRate: rates[sfreq],
                         rateIndex: rate, lfe: lff == 1 || lff == 2, crcPresent: cpf,
                         extensionId: ext ? extId : nil, timeStamp: timef, auxiliary: auxf,
                         predictorHistory: hflag, extendedSurround: pcmr & 1 == 1, sourceBits: resolutions[pcmr], lfeFlag: lff == 3 ? 0 : lff,
                         dynamicRange: dynf, syncEverySubsubframe: aspf, perfectFilter: filts,
                         frontSumDifference: sumf, surroundSumDifference: sums, headerBits: b.position)
  }
}

/// DTS speaker positions: bit n of an ETSI TS 102 114 table 6-22 / 7-10 speaker mask.
enum DtsSpeakerMask {
  static let center = 0, left = 1, right = 2, leftSurround = 3, rightSurround = 4, lfe = 5, centerSurround = 6
  static let leftRear = 7, rightRear = 8, leftSide = 9, rightSide = 10, leftHeight = 13, rightHeight = 15
  static let leftRearHeight = 23, rightRearHeight = 24

  /// Speaker positions of the core's main channels by AMODE (0–9), in coding order.
  static let core: [[Int]] = [
    [0], [1, 2], [1, 2], [1, 2], [1, 2], [0, 1, 2], [1, 2, 6], [0, 1, 2, 6], [1, 2, 3, 4], [0, 1, 2, 3, 4],
  ]

  /// The mask of AMODE [amode]'s main channels.
  static func coreMask(amode: Int) -> Int { core[amode].reduce(0) { $0 | 1 << $1 } }

  /// The output speaker of position [bit] (nil for positions the output has no speaker for).
  static func speaker(_ bit: Int) -> NativeSpeaker? {
    switch bit {
    case 0: return .center
    case 1: return .left
    case 2: return .right
    case 3: return .leftSurround
    case 4: return .rightSurround
    case 5: return .lfe
    case 6: return .centerSurround
    case 7: return .rearSurroundLeft
    case 8: return .rearSurroundRight
    case 9: return .leftSurroundDirect
    case 10: return .rightSurroundDirect
    case 11: return .leftCenter
    case 12: return .rightCenter
    case 13: return .verticalHeightLeft
    case 14: return .verticalHeightCenter
    case 15: return .verticalHeightRight
    case 16: return .lfe2
    case 17: return .leftWide
    case 18: return .rightWide
    case 19: return .topCenterSurround
    case 22: return .topBackCenter
    case 23: return .topBackLeft
    case 24: return .topBackRight
    default: return nil
    }
  }

  /// The positions of [mask] that have an output speaker, lowest bit first (the output order).
  static func positions(_ mask: Int) -> [Int] { (0..<32).filter { mask >> $0 & 1 == 1 && speaker($0) != nil } }

  static func speakers(_ mask: Int) -> [NativeSpeaker] { positions(mask).compactMap(speaker) }
}

/// The CRC16 of DTS headers (CCITT polynomial, initial value 0xFFFF).
enum DtsCrc {
  private static let table: [UInt16] = (0..<256).map { i -> UInt16 in
    var c = UInt16(i) << 8
    for _ in 0..<8 { c = c & 0x8000 != 0 ? c << 1 ^ 0x1021 : c << 1 }
    return c
  }

  /// Whether bytes [from, to) of [bytes], which end with their CRC16, check out.
  static func valid(_ bytes: [UInt8], from: Int, to: Int) -> Bool {
    guard from >= 0, from <= to, to <= bytes.count else { return false }
    var crc: UInt16 = 0xFFFF
    for i in from..<to { crc = crc << 8 ^ table[Int(crc >> 8 ^ UInt16(bytes[i]))] }
    return crc == 0
  }

  /// [valid] over a bit range that must sit on byte boundaries.
  static func valid(_ bytes: [UInt8], fromBit: Int, toBit: Int) -> Bool {
    fromBit & 7 == 0 && toBit & 7 == 0 && valid(bytes, from: fromBit >> 3, to: toBit >> 3)
  }
}
