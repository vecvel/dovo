// OWNER: NAT-06
//
// The VC-1 variable length code readers, built once from `Vc1Tables` and shared by every decoder
// instance, plus the run/level layout of the AC coding sets.

import Foundation

/// One AC coding set: its code table and how each symbol maps to (run, level, last).
struct Vc1AcSet {
  let vlc: VideoVlc
  /// The ESCAPE symbol (the last one).
  let escape: Int
  /// Symbols at or after this index code the last coefficient of a block.
  let firstLast: Int
  let run: [UInt8]
  let level: [UInt8]
  /// Escape mode 1 adds these to the level, by run (not last / last).
  let deltaLevel: [Int]
  let lastDeltaLevel: [Int]
  /// Escape mode 2 adds these plus one to the run, by level (not last / last).
  let deltaRun: [Int]
  let lastDeltaRun: [Int]

  init(codes: [(UInt32, UInt8)], maxLevel: [Int], maxLastLevel: [Int]) {
    vlc = VideoVlc(pairs: codes, rootBits: 9)
    escape = codes.count - 1
    var run: [UInt8] = [], level: [UInt8] = []
    for (r, n) in maxLevel.enumerated() { for l in 1...n { run.append(UInt8(r)); level.append(UInt8(l)) } }
    firstLast = run.count
    for (r, n) in maxLastLevel.enumerated() { for l in 1...n { run.append(UInt8(r)); level.append(UInt8(l)) } }
    self.run = run
    self.level = level
    deltaLevel = maxLevel + [Int](repeating: 0, count: 64)
    lastDeltaLevel = maxLastLevel + [Int](repeating: 0, count: 64)
    // The largest run that codes each level directly (0 where none does).
    func runs(_ levels: [Int]) -> [Int] {
      var out = [Int](repeating: 0, count: 128)
      for l in 1..<out.count {
        var best = -1
        for (r, n) in levels.enumerated() where n >= l { best = r }
        out[l] = max(best, 0)
      }
      return out
    }
    deltaRun = runs(maxLevel)
    lastDeltaRun = runs(maxLastLevel)
  }
}

/// All VC-1 code readers.
final class Vc1Codes {
  static let shared = Vc1Codes()

  let imode = VideoVlc(codes: Vc1Tables.imodeCodes, lengths: Vc1Tables.imodeBits, rootBits: 4)
  let norm2 = VideoVlc(codes: Vc1Tables.norm2Codes, lengths: Vc1Tables.norm2Bits, rootBits: 3)
  let norm6 = VideoVlc(codes: Vc1Tables.norm6Codes, lengths: Vc1Tables.norm6Bits, rootBits: 9)
  let bfraction = VideoVlc(codes: Vc1Tables.bfractionCodes, lengths: Vc1Tables.bfractionBits, rootBits: 7)
  let intraCbp = VideoVlc(pairs: Vc1Tables.intraCbp, rootBits: 9)
  let pCbp: [VideoVlc]
  /// Symbol + 1 is the CBPCY.
  let interlacedCbp: [VideoVlc]
  let ttmb: [VideoVlc]
  let ttblk: [VideoVlc]
  let subblock: [VideoVlc]
  let mvDiff: [VideoVlc]
  let fourMvPattern: [VideoVlc]
  let twoMvPattern: [VideoVlc]
  let frame4MvMode: [VideoVlc]
  let frameMvMode: [VideoVlc]
  let fieldMixedMode: [VideoVlc]
  let field1MvMode: [VideoVlc]
  let oneRefMv: [VideoVlc]
  let twoRefMv: [VideoVlc]
  let ac: [Vc1AcSet]
  /// [table][0 luma / 1 chroma].
  let dc: [[VideoVlc]]

  private init() {
    func set(_ codes: [[UInt32]], _ bits: [[UInt8]], root: Int) -> [VideoVlc] {
      zip(codes, bits).map { VideoVlc(codes: $0.0, lengths: $0.1, rootBits: root) }
    }
    pCbp = set(Vc1Tables.pCbpCodes, Vc1Tables.pCbpBits, root: 9)
    interlacedCbp = set(Vc1Tables.interlacedCbpCodes, Vc1Tables.interlacedCbpBits, root: 9)
    ttmb = set(Vc1Tables.ttmbCodes, Vc1Tables.ttmbBits, root: 9)
    ttblk = set(Vc1Tables.ttblkCodes, Vc1Tables.ttblkBits, root: 5)
    subblock = set(Vc1Tables.subblockCodes, Vc1Tables.subblockBits, root: 6)
    mvDiff = set(Vc1Tables.mvDiffCodes, Vc1Tables.mvDiffBits, root: 9)
    fourMvPattern = set(Vc1Tables.fourMvPatternCodes, Vc1Tables.fourMvPatternBits, root: 6)
    twoMvPattern = set(Vc1Tables.twoMvPatternCodes, Vc1Tables.twoMvPatternBits, root: 3)
    frame4MvMode = set(Vc1Tables.frame4MvModeCodes, Vc1Tables.frame4MvModeBits, root: 9)
    frameMvMode = set(Vc1Tables.frameMvModeCodes, Vc1Tables.frameMvModeBits, root: 8)
    fieldMixedMode = set(Vc1Tables.fieldMixedModeCodes, Vc1Tables.fieldMixedModeBits, root: 6)
    field1MvMode = set(Vc1Tables.field1MvModeCodes, Vc1Tables.field1MvModeBits, root: 5)
    oneRefMv = set(Vc1Tables.oneRefMvCodes, Vc1Tables.oneRefMvBits, root: 9)
    twoRefMv = set(Vc1Tables.twoRefMvCodes, Vc1Tables.twoRefMvBits, root: 9)
    ac = (0..<8).map {
      Vc1AcSet(codes: Vc1Tables.acCodes[$0], maxLevel: Vc1Tables.acMaxLevel[$0],
               maxLastLevel: Vc1Tables.acMaxLastLevel[$0])
    }
    dc = Vc1Tables.dcCodes.map { pair in pair.map { VideoVlc(pairs: $0, rootBits: 9) } }
  }
}
