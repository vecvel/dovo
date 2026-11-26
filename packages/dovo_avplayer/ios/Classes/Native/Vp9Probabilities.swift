// OWNER: NAT-06
//
// VP9 probability tables and symbol counts (VP9 bitstream specification, sections 7.2, 8.3 and
// 8.4). A frame context is one flat byte array with every table at a fixed offset, so saving,
// loading and resetting contexts are plain copies and the decoder reads probabilities through a
// single base pointer. Counts are a flat array laid out the same way; each tile counts into its
// own copy and the copies are summed before backward adaptation.

import Foundation

/// Offsets of the probability tables in a frame context.
enum Vp9P {
  static let tx8 = 0  // [2][1]
  static let tx16 = 2  // [2][2]
  static let tx32 = 6  // [2][3]
  static let coef = 12  // [4][2][2][6][6][3]
  static let skip = 1740  // [3]
  static let interMode = 1743  // [7][3]
  static let interpFilter = 1764  // [4][2]
  static let isInter = 1772  // [4]
  static let compMode = 1776  // [5]
  static let singleRef = 1781  // [5][2]
  static let compRef = 1791  // [5]
  static let yMode = 1796  // [4][9]
  static let uvMode = 1832  // [10][9]
  static let partition = 1922  // [16][3]
  static let mvJoint = 1970  // [3]
  static let mvSign = 1973  // [2]
  static let mvClass = 1975  // [2][10]
  static let mvClass0Bit = 1995  // [2]
  static let mvBits = 1997  // [2][10]
  static let mvClass0Fr = 2017  // [2][2][3]
  static let mvFr = 2029  // [2][3]
  static let mvClass0Hp = 2035  // [2]
  static let mvHp = 2037  // [2]
  static let size = 2039

  /// The default probabilities (10.5).
  static let defaults: [UInt8] = {
    var p = [UInt8](repeating: 0, count: size)
    func put(_ offset: Int, _ values: [UInt8]) {
      for (i, v) in values.enumerated() { p[offset + i] = v }
    }
    let tx = Vp9Tables.defaultTxProbs  // [4][2][3]
    for ctx in 0..<2 {
      p[tx8 + ctx] = tx[(1 * 2 + ctx) * 3]
      for j in 0..<2 { p[tx16 + ctx * 2 + j] = tx[(2 * 2 + ctx) * 3 + j] }
      for j in 0..<3 { p[tx32 + ctx * 3 + j] = tx[(3 * 2 + ctx) * 3 + j] }
    }
    put(coef, Vp9Tables.defaultCoefProbs)
    put(skip, Vp9Tables.defaultSkipProb)
    put(interMode, Vp9Tables.defaultInterModeProbs)
    put(interpFilter, Vp9Tables.defaultInterpFilterProbs)
    put(isInter, Vp9Tables.defaultIsInterProb)
    put(compMode, Vp9Tables.defaultCompModeProb)
    put(singleRef, Vp9Tables.defaultSingleRefProb)
    put(compRef, Vp9Tables.defaultCompRefProb)
    put(yMode, Vp9Tables.defaultYModeProbs)
    put(uvMode, Vp9Tables.defaultUvModeProbs)
    put(partition, Vp9Tables.defaultPartitionProbs)
    put(mvJoint, Vp9Tables.defaultMvJointProbs)
    put(mvSign, Vp9Tables.defaultMvSignProb)
    put(mvClass, Vp9Tables.defaultMvClassProbs)
    put(mvClass0Bit, Vp9Tables.defaultMvClass0BitProb)
    put(mvBits, Vp9Tables.defaultMvBitsProb)
    put(mvClass0Fr, Vp9Tables.defaultMvClass0FrProbs)
    put(mvFr, Vp9Tables.defaultMvFrProbs)
    put(mvClass0Hp, Vp9Tables.defaultMvClass0HpProb)
    put(mvHp, Vp9Tables.defaultMvHpProb)
    return p
  }()

  /// Ranges `load_probs` copies (everything except tx and skip) and `load_probs2` copies.
  static let loadRanges: [Range<Int>] = [coef..<skip, interMode..<size]
  static let load2Ranges: [Range<Int>] = [tx8..<coef, skip..<interMode]
}

/// Offsets of the symbol counts (8.3).
enum Vp9C {
  static let partition = 0  // [16][4]
  static let yMode = 64  // [4][10]
  static let uvMode = 104  // [10][10]
  static let interpFilter = 204  // [4][3]
  static let interMode = 216  // [7][4]
  static let tx8 = 244  // [2][2]
  static let tx16 = 248  // [2][3]
  static let tx32 = 254  // [2][4]
  static let isInter = 262  // [4][2]
  static let compMode = 270  // [5][2]
  static let singleRef = 280  // [5][2][2]
  static let compRef = 300  // [5][2]
  static let skip = 310  // [3][2]
  static let mvJoint = 316  // [4]
  static let mvSign = 320  // [2][2]
  static let mvClass = 324  // [2][11]
  static let mvClass0Bit = 346  // [2][2]
  static let mvClass0Fr = 350  // [2][2][4]
  static let mvClass0Hp = 366  // [2][2]
  static let mvBits = 370  // [2][10][2]
  static let mvFr = 410  // [2][4]
  static let mvHp = 418  // [2][2]
  static let token = 422  // [4][2][2][6][6][3]
  static let moreCoefs = 2150  // [4][2][2][6][6][2]
  static let size = 3302
}

enum Vp9Adaptation {
  private static let countSat = 20
  private static let maxUpdateFactor = 128

  @inline(__always)
  static func mergeProb(_ pre: UInt8, _ ct0: UInt32, _ ct1: UInt32, countSat: Int, maxUpdateFactor: Int) -> UInt8 {
    let den = Int(ct0) + Int(ct1)
    let prob = den == 0 ? 128 : min(max((Int(ct0) * 256 + (den >> 1)) / den, 1), 255)
    let count = min(den, countSat)
    let factor = maxUpdateFactor * count / countSat
    return UInt8(truncatingIfNeeded: (Int(pre) * (256 - factor) + prob * factor + 128) >> 8)
  }

  /// merge_probs over a tree; returns the total count below node `i`.
  @discardableResult
  static func mergeProbs(_ tree: [Int8], _ i: Int, _ probs: UnsafeMutablePointer<UInt8>, _ counts: UnsafePointer<UInt32>,
                         countSat: Int, maxUpdateFactor: Int) -> UInt32 {
    let s = Int(tree[i])
    let left = s <= 0 ? counts[-s] : mergeProbs(tree, s, probs, counts, countSat: countSat, maxUpdateFactor: maxUpdateFactor)
    let r = Int(tree[i + 1])
    let right = r <= 0 ? counts[-r] : mergeProbs(tree, r, probs, counts, countSat: countSat, maxUpdateFactor: maxUpdateFactor)
    probs[i >> 1] = mergeProb(probs[i >> 1], left, right, countSat: countSat, maxUpdateFactor: maxUpdateFactor)
    return left &+ right
  }

  /// adapt_coef_probs (8.4.3).
  static func adaptCoefficients(_ probs: UnsafeMutablePointer<UInt8>, _ counts: UnsafePointer<UInt32>, updateFactor: Int) {
    for t in 0..<4 {
      for i in 0..<2 {
        for j in 0..<2 {
          for k in 0..<6 {
            for l in 0..<(k == 0 ? 3 : 6) {
              let n = (((t * 2 + i) * 2 + j) * 6 + k) * 6 + l
              let p = probs + Vp9P.coef + n * 3
              mergeProbs(Vp9.smallTokenTree, 2, p, counts + Vp9C.token + n * 3, countSat: 24, maxUpdateFactor: updateFactor)
              mergeProbs(Vp9.binaryTree, 0, p, counts + Vp9C.moreCoefs + n * 2, countSat: 24, maxUpdateFactor: updateFactor)
            }
          }
        }
      }
    }
  }

  /// adapt_noncoef_probs (8.4.4).
  static func adaptNonCoefficients(_ probs: UnsafeMutablePointer<UInt8>, _ counts: UnsafePointer<UInt32>,
                                   interpSwitchable: Bool, txModeSelect: Bool, allowHighPrecisionMv: Bool) {
    func prob(_ p: Int, _ c: Int) {
      probs[p] = mergeProb(probs[p], counts[c], counts[c + 1], countSat: countSat, maxUpdateFactor: maxUpdateFactor)
    }
    func tree(_ t: [Int8], _ p: Int, _ c: Int) {
      mergeProbs(t, 0, probs + p, counts + c, countSat: countSat, maxUpdateFactor: maxUpdateFactor)
    }
    for i in 0..<4 { prob(Vp9P.isInter + i, Vp9C.isInter + i * 2) }
    for i in 0..<5 { prob(Vp9P.compMode + i, Vp9C.compMode + i * 2) }
    for i in 0..<5 { prob(Vp9P.compRef + i, Vp9C.compRef + i * 2) }
    for i in 0..<5 {
      for j in 0..<2 { prob(Vp9P.singleRef + i * 2 + j, Vp9C.singleRef + (i * 2 + j) * 2) }
    }
    for i in 0..<7 { tree(Vp9.interModeTree, Vp9P.interMode + i * 3, Vp9C.interMode + i * 4) }
    for i in 0..<4 { tree(Vp9.intraModeTree, Vp9P.yMode + i * 9, Vp9C.yMode + i * 10) }
    for i in 0..<10 { tree(Vp9.intraModeTree, Vp9P.uvMode + i * 9, Vp9C.uvMode + i * 10) }
    for i in 0..<16 { tree(Vp9.partitionTree, Vp9P.partition + i * 3, Vp9C.partition + i * 4) }
    for i in 0..<3 { prob(Vp9P.skip + i, Vp9C.skip + i * 2) }
    if interpSwitchable {
      for i in 0..<4 { tree(Vp9.interpFilterTree, Vp9P.interpFilter + i * 2, Vp9C.interpFilter + i * 3) }
    }
    if txModeSelect {
      for i in 0..<2 {
        tree(Vp9.txSize8Tree, Vp9P.tx8 + i, Vp9C.tx8 + i * 2)
        tree(Vp9.txSize16Tree, Vp9P.tx16 + i * 2, Vp9C.tx16 + i * 3)
        tree(Vp9.txSize32Tree, Vp9P.tx32 + i * 3, Vp9C.tx32 + i * 4)
      }
    }
    tree(Vp9.mvJointTree, Vp9P.mvJoint, Vp9C.mvJoint)
    for i in 0..<2 {
      prob(Vp9P.mvSign + i, Vp9C.mvSign + i * 2)
      tree(Vp9.mvClassTree, Vp9P.mvClass + i * 10, Vp9C.mvClass + i * 11)
      prob(Vp9P.mvClass0Bit + i, Vp9C.mvClass0Bit + i * 2)
      for j in 0..<10 { prob(Vp9P.mvBits + i * 10 + j, Vp9C.mvBits + (i * 10 + j) * 2) }
      for j in 0..<2 { tree(Vp9.mvFrTree, Vp9P.mvClass0Fr + (i * 2 + j) * 3, Vp9C.mvClass0Fr + (i * 2 + j) * 4) }
      tree(Vp9.mvFrTree, Vp9P.mvFr + i * 3, Vp9C.mvFr + i * 4)
      if allowHighPrecisionMv {
        prob(Vp9P.mvClass0Hp + i, Vp9C.mvClass0Hp + i * 2)
        prob(Vp9P.mvHp + i, Vp9C.mvHp + i * 2)
      }
    }
  }
}
