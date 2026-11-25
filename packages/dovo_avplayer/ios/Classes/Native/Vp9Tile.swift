// OWNER: NAT-06
//
// A VP9 tile parser (VP9 bitstream specification, sections 6.4 and 6.5): partition trees, mode
// info of intra and inter frames, segment ids, reference frames, motion vector reading and the
// motion vector prediction (find_mv_refs, find_best_ref_mvs, append_sub8x8_mvs). Each tile column
// has its own parser, which parses one superblock row of its tile at a time; tiles share only the
// frame state, in disjoint columns. Parsed blocks (mode info in the frame state, block and
// transform records and coefficients in the block store) are reconstructed by other threads
// (Vp9Reconstruction.swift). The token reader is in Vp9Residual.swift.

import Foundation

/// Constant tables as raw pointers for the hot paths.
enum Vp9L {
  static let num4x4W = Vp9.num4x4Wide.permanentCopy()
  static let num4x4H = Vp9.num4x4High.permanentCopy()
  static let num8x8W = Vp9.num8x8Wide.permanentCopy()
  static let num8x8H = Vp9.num8x8High.permanentCopy()
  static let bWidthLog2 = Vp9.bWidthLog2.permanentCopy()
  static let bHeightLog2 = Vp9.bHeightLog2.permanentCopy()
  static let miWidthLog2 = Vp9.miWidthLog2.permanentCopy()
  static let sizeGroup = Vp9.sizeGroup.permanentCopy()
  static let maxTxSize = Vp9.maxTxSize.permanentCopy()
  static let subsize = Vp9.subsize.permanentCopy()
  static let ssSize = Vp9.ssSize.permanentCopy()
  static let txModeToBiggest = Vp9.txModeToBiggestTxSize.permanentCopy()
  static let mvRefBlocks = Vp9Tables.mvRefBlocks.permanentCopy()
  static let mode2Counter = Vp9.mode2Counter.permanentCopy()
  static let counterToContext = Vp9.counterToContext.permanentCopy()
  static let idxNColumn = Vp9.idxNColumnToSubblock.permanentCopy()
  static let partitionTree = Vp9.partitionTree.permanentCopy()
  static let intraModeTree = Vp9.intraModeTree.permanentCopy()
  static let segmentTree = Vp9.segmentTree.permanentCopy()
  static let txSize32Tree = Vp9.txSize32Tree.permanentCopy()
  static let txSize16Tree = Vp9.txSize16Tree.permanentCopy()
  static let txSize8Tree = Vp9.txSize8Tree.permanentCopy()
  static let interModeTree = Vp9.interModeTree.permanentCopy()
  static let interpFilterTree = Vp9.interpFilterTree.permanentCopy()
  static let mvJointTree = Vp9.mvJointTree.permanentCopy()
  static let mvClassTree = Vp9.mvClassTree.permanentCopy()
  static let mvFrTree = Vp9.mvFrTree.permanentCopy()
  static let kfPartitionProbs = Vp9Tables.kfPartitionProbs.permanentCopy()
  static let kfYModeProbs = Vp9Tables.kfYModeProbs.permanentCopy()
  static let kfUvModeProbs = Vp9Tables.kfUvModeProbs.permanentCopy()
}

final class Vp9TileParser {
  let f: Vp9FrameState
  private let boolStorage: UnsafeMutablePointer<VpxBoolDecoder>
  /// The tile's boolean decoder, accessed in place (no copies, no exclusivity bookkeeping).
  var bool: VpxBoolDecoder {
    unsafeAddress { UnsafePointer(boolStorage) }
    unsafeMutableAddress { boolStorage }
  }
  let counts: UnsafeMutablePointer<UInt32>
  var countsOn = false
  var p: UnsafeMutablePointer<UInt8>
  /// Set when the tile data turned out to be inconsistent; decoding of the tile stops.
  var corrupt = false

  var miRowStart = 0, miRowEnd = 0, miColStart = 0, miColEnd = 0

  // Left contexts (indexed within the superblock).
  let leftNonzero: UnsafeMutablePointer<UInt8>  // [3][16]
  let leftPartition: UnsafeMutablePointer<UInt8>  // [8]
  let leftSegPred: UnsafeMutablePointer<UInt8>  // [8]

  // The block being decoded.
  var miRow = 0, miCol = 0, miSize = 0
  var availU = false, availL = false
  var segmentId = 0
  var skip = false
  var txSize = 0
  var isInter = false
  var yMode: UInt8 = 0
  var uvMode: UInt8 = 0
  var interpFilter = 0
  let subModes: UnsafeMutablePointer<UInt8>  // [4]
  var refFrame0: Int8 = 0
  var refFrame1: Int8 = -1
  let blockMvs: UnsafeMutablePointer<Vp9Mv>  // [2][4]
  var leftRef0: Int8 = 0, leftRef1: Int8 = -1, aboveRef0: Int8 = 0, aboveRef1: Int8 = -1
  var leftIntra = true, aboveIntra = true, leftSingle = true, aboveSingle = true
  var eobTotal = 0

  // Motion vector prediction state.
  let refListMv: UnsafeMutablePointer<Vp9Mv>  // [2]
  var refMvCount = 0
  let nearestMv: UnsafeMutablePointer<Vp9Mv>  // [2]
  let nearMv: UnsafeMutablePointer<Vp9Mv>  // [2]
  let bestMv: UnsafeMutablePointer<Vp9Mv>  // [2]
  let mv: UnsafeMutablePointer<Vp9Mv>  // [2]
  let modeContext: UnsafeMutablePointer<Int>  // [4]

  let tokenCache: UnsafeMutablePointer<UInt8>  // 32 x 32

  // Output of the superblock being parsed (in the block store).
  var sbBlocks: UnsafeMutablePointer<Vp9BlockRecord>
  var sbTransforms: UnsafeMutablePointer<Vp9TxRecord>
  var sbCoefficients: UnsafeMutablePointer<Int32>
  var blockCount = 0
  var txCount = 0
  var coefUsed = 0
  /// The allocations the output pointers start at (freed at deinit).
  private let placeholders: (UnsafeMutablePointer<Vp9BlockRecord>, UnsafeMutablePointer<Vp9TxRecord>,
                             UnsafeMutablePointer<Int32>)

  init(frame: Vp9FrameState) {
    f = frame
    func alloc<T>(_ n: Int, _ v: T) -> UnsafeMutablePointer<T> {
      let p = UnsafeMutablePointer<T>.allocate(capacity: n)
      p.initialize(repeating: v, count: n)
      return p
    }
    boolStorage = alloc(1, VpxBoolDecoder.empty)
    counts = alloc(Vp9C.size, 0)
    p = alloc(Vp9P.size, 0)  // replaced by the frame's probabilities
    leftNonzero = alloc(48, 0)
    leftPartition = alloc(8, 0)
    leftSegPred = alloc(8, 0)
    subModes = alloc(4, 0)
    blockMvs = alloc(8, .zero)
    refListMv = alloc(2, .zero)
    nearestMv = alloc(2, .zero)
    nearMv = alloc(2, .zero)
    bestMv = alloc(2, .zero)
    mv = alloc(2, .zero)
    modeContext = alloc(4, 0)
    tokenCache = alloc(1024, 0)
    let blocks = alloc(1, Vp9BlockRecord()), transforms = alloc(1, Vp9TxRecord()), coefficients = alloc(1, Int32(0))
    placeholders = (blocks, transforms, coefficients)
    sbBlocks = blocks
    sbTransforms = transforms
    sbCoefficients = coefficients
  }

  deinit {
    boolStorage.deinitialize(count: 1)
    boolStorage.deallocate()
    counts.deallocate()
    leftNonzero.deallocate(); leftPartition.deallocate(); leftSegPred.deallocate()
    subModes.deallocate(); blockMvs.deallocate()
    refListMv.deallocate(); nearestMv.deallocate(); nearMv.deallocate(); bestMv.deallocate(); mv.deallocate()
    modeContext.deallocate()
    tokenCache.deallocate()
    placeholders.0.deallocate(); placeholders.1.deallocate(); placeholders.2.deallocate()
  }

  @inline(__always)
  func count(_ index: Int) { if countsOn { counts[index] &+= 1 } }

  // MARK: Tiles and partitions (6.4)

  /// Parses the superblock row starting at mi row `r` across this tile's columns into store slot
  /// `slot`, reporting the count of finished superblocks. Once the tile is corrupt, the remaining
  /// superblocks are left empty.
  func parseSuperblockRow(_ r: Int, slot: Int, store: Vp9BlockStore, done: (Int) -> Void) {
    leftNonzero.update(repeating: 0, count: 48)
    leftPartition.update(repeating: 0, count: 8)
    leftSegPred.update(repeating: 0, count: 8)
    var c = miColStart
    var finished = 0
    while c < miColEnd {
      let sb = slot * store.sbCols + (c >> 3)
      sbBlocks = store.blocks + sb * Vp9BlockStore.blocksPerSuperblock
      sbTransforms = store.transforms + sb * store.txPerSuperblock
      sbCoefficients = store.coefficients + sb * store.coefPerSuperblock
      blockCount = 0
      txCount = 0
      coefUsed = 0
      if !corrupt { decodePartition(r, c, Vp9.block64x64) }
      store.blockCounts[sb] = Int32(blockCount)
      finished += 1
      done(finished)
      c += 8
    }
  }

  private func decodePartition(_ r: Int, _ c: Int, _ bsize: Int) {
    guard r < f.miRows, c < f.miCols, !corrupt else { return }
    let num8x8 = Vp9L.num8x8W[bsize]
    let half = num8x8 >> 1
    let hasRows = (r + half) < f.miRows
    let hasCols = (c + half) < f.miCols
    let bsl = Vp9L.miWidthLog2[bsize]
    let boffset = 3 - bsl
    var above = 0, left = 0
    for i in 0..<num8x8 {
      above |= Int(f.abovePartition[c + i])
      left |= Int(leftPartition[(r + i) & 7])
    }
    let ctx = bsl * 4 + ((left >> boffset) & 1) * 2 + ((above >> boffset) & 1)
    let probs: UnsafePointer<UInt8> = f.frameIsIntra ? Vp9L.kfPartitionProbs + ctx * 3 : UnsafePointer(p + Vp9P.partition + ctx * 3)
    let partition: Int
    if hasRows && hasCols {
      partition = bool.tree(Vp9L.partitionTree, probs)
    } else if hasCols {
      partition = bool.read(probs[1]) ? Vp9.partitionSplit : Vp9.partitionHorz
    } else if hasRows {
      partition = bool.read(probs[2]) ? Vp9.partitionSplit : Vp9.partitionVert
    } else {
      partition = Vp9.partitionSplit
    }
    count(Vp9C.partition + ctx * 4 + partition)
    let subsize = Vp9L.subsize[partition * 13 + bsize]
    guard subsize != Vp9.blockInvalid else { corrupt = true; return }
    if subsize < Vp9.block8x8 || partition == Vp9.partitionNone {
      decodeBlock(r, c, subsize)
    } else if partition == Vp9.partitionHorz {
      decodeBlock(r, c, subsize)
      if hasRows { decodeBlock(r + half, c, subsize) }
    } else if partition == Vp9.partitionVert {
      decodeBlock(r, c, subsize)
      if hasCols { decodeBlock(r, c + half, subsize) }
    } else {
      decodePartition(r, c, subsize)
      decodePartition(r, c + half, subsize)
      decodePartition(r + half, c, subsize)
      decodePartition(r + half, c + half, subsize)
    }
    if bsize == Vp9.block8x8 || partition != Vp9.partitionSplit {
      let a = UInt8(15 >> Vp9L.bWidthLog2[subsize])
      let l = UInt8(15 >> Vp9L.bHeightLog2[subsize])
      for i in 0..<num8x8 {
        f.abovePartition[c + i] = a
        leftPartition[(r + i) & 7] = l
      }
    }
  }

  private func decodeBlock(_ r: Int, _ c: Int, _ subsize: Int) {
    guard !corrupt else { return }
    miRow = r
    miCol = c
    miSize = subsize
    availU = r > 0
    availL = c > miColStart
    if f.frameIsIntra { intraFrameModeInfo() } else { interFrameModeInfo() }
    guard !corrupt else { return }
    eobTotal = 0
    parseResidual()
    guard !corrupt else { return }
    if isInter && subsize >= Vp9.block8x8 && eobTotal == 0 { skip = true }
    storeModeInfo()
  }

  private func storeModeInfo() {
    let bh = min(Vp9L.num8x8H[miSize], f.miRows - miRow)
    let bw = min(Vp9L.num8x8W[miSize], f.miCols - miCol)
    let cols = f.miCols
    let skipValue: UInt8 = skip ? 1 : 0
    for y in 0..<bh {
      let base = (miRow + y) * cols + miCol
      for x in 0..<bw {
        let i = base + x
        f.skips[i] = skipValue
        f.txSizes[i] = UInt8(txSize)
        f.miSizes[i] = UInt8(miSize)
        f.yModes[i] = yMode
        f.segmentIds[i] = UInt8(segmentId)
        f.refFrames[2 * i] = refFrame0
        f.refFrames[2 * i + 1] = refFrame1
        if isInter {
          f.interpFilters[i] = UInt8(interpFilter)
          (f.subMvs + 8 * i).update(from: blockMvs, count: 8)
        } else {
          (f.subModes + 4 * i).update(from: subModes, count: 4)
        }
      }
    }
  }

  // MARK: Intra frames (6.4.6)

  private func intraFrameModeInfo() {
    // intra_segment_id
    segmentId = f.segmentationEnabled && f.segmentationUpdateMap ? readSegmentIdTree() : 0
    readSkip()
    readTxSize(allowSelect: true)
    refFrame0 = Vp9.intraFrame
    refFrame1 = Vp9.none
    isInter = false
    let cols = f.miCols
    let aboveBase = availU ? ((miRow - 1) * cols + miCol) * 4 : -1
    let leftBase = availL ? (miRow * cols + miCol - 1) * 4 : -1
    if miSize >= Vp9.block8x8 {
      let above = aboveBase >= 0 ? Int(f.subModes[aboveBase + 2]) : 0
      let left = leftBase >= 0 ? Int(f.subModes[leftBase + 1]) : 0
      let mode = UInt8(bool.tree(Vp9L.intraModeTree, Vp9L.kfYModeProbs + (above * 10 + left) * 9))
      yMode = mode
      subModes.update(repeating: mode, count: 4)
    } else {
      let w4 = Vp9L.num4x4W[miSize], h4 = Vp9L.num4x4H[miSize]
      var mode: UInt8 = 0
      var idy = 0
      while idy < 2 {
        var idx = 0
        while idx < 2 {
          let above = idy > 0 ? Int(subModes[idx]) : (aboveBase >= 0 ? Int(f.subModes[aboveBase + 2 + idx]) : 0)
          let left = idx > 0 ? Int(subModes[idy * 2]) : (leftBase >= 0 ? Int(f.subModes[leftBase + 1 + idy * 2]) : 0)
          mode = UInt8(bool.tree(Vp9L.intraModeTree, Vp9L.kfYModeProbs + (above * 10 + left) * 9))
          for y2 in 0..<h4 { for x2 in 0..<w4 { subModes[(idy + y2) * 2 + idx + x2] = mode } }
          idx += w4
        }
        idy += h4
      }
      yMode = mode
    }
    uvMode = UInt8(bool.tree(Vp9L.intraModeTree, Vp9L.kfUvModeProbs + Int(yMode) * 9))
  }

  private func readSegmentIdTree() -> Int {
    f.segmentationTreeProbs.withUnsafeBufferPointer { bool.tree(Vp9L.segmentTree, $0.baseAddress!) }
  }

  private func readSkip() {
    if f.segFeatureActive(segmentId, Vp9.segLvlSkip) {
      skip = true
    } else {
      var ctx = 0
      if availU { ctx += Int(f.skips[(miRow - 1) * f.miCols + miCol]) }
      if availL { ctx += Int(f.skips[miRow * f.miCols + miCol - 1]) }
      skip = bool.read(p[Vp9P.skip + ctx])
      count(Vp9C.skip + ctx * 2 + (skip ? 1 : 0))
    }
  }

  private func readTxSize(allowSelect: Bool) {
    let maxTx = Vp9L.maxTxSize[miSize]
    if allowSelect && f.txMode == Vp9.txModeSelect && miSize >= Vp9.block8x8 {
      var above = maxTx, left = maxTx
      let cols = f.miCols
      if availU && f.skips[(miRow - 1) * cols + miCol] == 0 { above = Int(f.txSizes[(miRow - 1) * cols + miCol]) }
      if availL && f.skips[miRow * cols + miCol - 1] == 0 { left = Int(f.txSizes[miRow * cols + miCol - 1]) }
      if !availL { left = above }
      if !availU { above = left }
      let ctx = (above + left) > maxTx ? 1 : 0
      switch maxTx {
      case Vp9.tx32x32:
        txSize = bool.tree(Vp9L.txSize32Tree, p + Vp9P.tx32 + ctx * 3)
        count(Vp9C.tx32 + ctx * 4 + txSize)
      case Vp9.tx16x16:
        txSize = bool.tree(Vp9L.txSize16Tree, p + Vp9P.tx16 + ctx * 2)
        count(Vp9C.tx16 + ctx * 3 + txSize)
      default:
        txSize = bool.tree(Vp9L.txSize8Tree, p + Vp9P.tx8 + ctx)
        count(Vp9C.tx8 + ctx * 2 + txSize)
      }
    } else {
      txSize = min(maxTx, Vp9L.txModeToBiggest[f.txMode])
    }
  }

  // MARK: Inter frames (6.4.11)

  private func interFrameModeInfo() {
    let cols = f.miCols
    if availL {
      let i = miRow * cols + miCol - 1
      leftRef0 = f.refFrames[2 * i]; leftRef1 = f.refFrames[2 * i + 1]
    } else {
      leftRef0 = Vp9.intraFrame; leftRef1 = Vp9.none
    }
    if availU {
      let i = (miRow - 1) * cols + miCol
      aboveRef0 = f.refFrames[2 * i]; aboveRef1 = f.refFrames[2 * i + 1]
    } else {
      aboveRef0 = Vp9.intraFrame; aboveRef1 = Vp9.none
    }
    leftIntra = leftRef0 <= Vp9.intraFrame
    aboveIntra = aboveRef0 <= Vp9.intraFrame
    leftSingle = leftRef1 <= Vp9.none
    aboveSingle = aboveRef1 <= Vp9.none
    interSegmentId()
    readSkip()
    readIsInter()
    readTxSize(allowSelect: !skip || !isInter)
    if isInter { interBlockModeInfo() } else { intraBlockModeInfo() }
  }

  private func interSegmentId() {
    guard f.segmentationEnabled else { segmentId = 0; return }
    // get_segment_id: the smallest previous id under the block.
    let bw = Vp9L.num8x8W[miSize], bh = Vp9L.num8x8H[miSize]
    let xmis = min(f.miCols - miCol, bw), ymis = min(f.miRows - miRow, bh)
    var predicted = 7
    for y in 0..<ymis {
      let base = (miRow + y) * f.miCols + miCol
      for x in 0..<xmis { predicted = min(predicted, Int(f.prevSegmentIds[base + x])) }
    }
    if f.segmentationUpdateMap {
      if f.segmentationTemporalUpdate {
        let ctx = Int(leftSegPred[miRow & 7]) + Int(f.aboveSegPred[miCol])
        let isPredicted = bool.read(f.segmentationPredProbs[ctx])
        segmentId = isPredicted ? predicted : readSegmentIdTree()
        let v: UInt8 = isPredicted ? 1 : 0
        for i in 0..<bw { f.aboveSegPred[miCol + i] = v }
        for i in 0..<bh { leftSegPred[(miRow + i) & 7] = v }
      } else {
        segmentId = readSegmentIdTree()
      }
    } else {
      segmentId = predicted
    }
  }

  private func readIsInter() {
    if f.segFeatureActive(segmentId, Vp9.segLvlRefFrame) {
      isInter = f.featureData[segmentId * 4 + Vp9.segLvlRefFrame] != Int(Vp9.intraFrame)
      return
    }
    let ctx: Int
    if availU && availL {
      ctx = (leftIntra && aboveIntra) ? 3 : ((leftIntra || aboveIntra) ? 1 : 0)
    } else if availU || availL {
      ctx = 2 * ((availU ? aboveIntra : leftIntra) ? 1 : 0)
    } else {
      ctx = 0
    }
    isInter = bool.read(p[Vp9P.isInter + ctx])
    count(Vp9C.isInter + ctx * 2 + (isInter ? 1 : 0))
  }

  private func intraBlockModeInfo() {
    refFrame0 = Vp9.intraFrame
    refFrame1 = Vp9.none
    if miSize >= Vp9.block8x8 {
      let ctx = Vp9L.sizeGroup[miSize]
      let mode = bool.tree(Vp9L.intraModeTree, p + Vp9P.yMode + ctx * 9)
      count(Vp9C.yMode + ctx * 10 + mode)
      yMode = UInt8(mode)
      subModes.update(repeating: yMode, count: 4)
    } else {
      let w4 = Vp9L.num4x4W[miSize], h4 = Vp9L.num4x4H[miSize]
      var mode = 0
      var idy = 0
      while idy < 2 {
        var idx = 0
        while idx < 2 {
          mode = bool.tree(Vp9L.intraModeTree, p + Vp9P.yMode)
          count(Vp9C.yMode + mode)
          for y2 in 0..<h4 { for x2 in 0..<w4 { subModes[(idy + y2) * 2 + idx + x2] = UInt8(mode) } }
          idx += w4
        }
        idy += h4
      }
      yMode = UInt8(mode)
    }
    let uv = bool.tree(Vp9L.intraModeTree, p + Vp9P.uvMode + Int(yMode) * 9)
    count(Vp9C.uvMode + Int(yMode) * 10 + uv)
    uvMode = UInt8(uv)
  }

  private func interBlockModeInfo() {
    readRefFrames()
    guard !corrupt else { return }
    for j in 0..<2 {
      let ref = j == 0 ? refFrame0 : refFrame1
      if ref > Vp9.intraFrame {
        findMvRefs(ref, block: -1)
        findBestRefMvs(j)
      }
    }
    let isCompound = refFrame1 > Vp9.intraFrame
    if f.segFeatureActive(segmentId, Vp9.segLvlSkip) {
      yMode = Vp9.zeroMv
    } else if miSize >= Vp9.block8x8 {
      yMode = Vp9.nearestMv + UInt8(readInterMode())
    }
    if f.interpFilter == Vp9.switchable {
      let cols = f.miCols
      let leftInterp = (availL && leftRef0 > Vp9.intraFrame) ? Int(f.interpFilters[miRow * cols + miCol - 1]) : 3
      let aboveInterp = (availU && aboveRef0 > Vp9.intraFrame) ? Int(f.interpFilters[(miRow - 1) * cols + miCol]) : 3
      let ctx: Int
      if leftInterp == aboveInterp { ctx = leftInterp } else if leftInterp == 3 { ctx = aboveInterp } else if aboveInterp == 3 { ctx = leftInterp } else { ctx = 3 }
      interpFilter = bool.tree(Vp9L.interpFilterTree, p + Vp9P.interpFilter + ctx * 2)
      count(Vp9C.interpFilter + ctx * 3 + interpFilter)
    } else {
      interpFilter = f.interpFilter
    }
    if miSize < Vp9.block8x8 {
      let w4 = Vp9L.num4x4W[miSize], h4 = Vp9L.num4x4H[miSize]
      var idy = 0
      while idy < 2 {
        var idx = 0
        while idx < 2 {
          yMode = Vp9.nearestMv + UInt8(readInterMode())
          if yMode == Vp9.nearestMv || yMode == Vp9.nearMv {
            for j in 0..<(isCompound ? 2 : 1) { appendSub8x8Mvs(idy * 2 + idx, j) }
          }
          assignMv(isCompound)
          for y2 in 0..<h4 {
            for x2 in 0..<w4 {
              let block = (idy + y2) * 2 + idx + x2
              blockMvs[block] = mv[0]
              if isCompound { blockMvs[4 + block] = mv[1] }
            }
          }
          idx += w4
        }
        idy += h4
      }
    } else {
      assignMv(isCompound)
      for b in 0..<4 {
        blockMvs[b] = mv[0]
        if isCompound { blockMvs[4 + b] = mv[1] }
      }
    }
  }

  private func readInterMode() -> Int {
    let ctx = min(modeContext[Int(refFrame0)], 6)
    let mode = bool.tree(Vp9L.interModeTree, p + Vp9P.interMode + ctx * 3)
    count(Vp9C.interMode + ctx * 4 + mode)
    return mode
  }

  // MARK: Reference frames (6.4.17, 9.3.2)

  private func readRefFrames() {
    if f.segFeatureActive(segmentId, Vp9.segLvlRefFrame) {
      let ref = f.featureData[segmentId * 4 + Vp9.segLvlRefFrame]
      guard ref >= 1 && ref <= 3, f.referenceAvailable[ref - 1] else { corrupt = true; return }
      refFrame0 = Int8(ref)
      refFrame1 = Vp9.none
      return
    }
    var compMode = f.referenceMode
    if f.referenceMode == Vp9.referenceModeSelect {
      let ctx = compModeContext()
      compMode = bool.read(p[Vp9P.compMode + ctx]) ? 1 : 0
      count(Vp9C.compMode + ctx * 2 + compMode)
    }
    if compMode == Vp9.compoundReference {
      let idx = f.signBias[Int(f.compFixedRef)] ? 1 : 0
      let ctx = compRefContext()
      let compRef = bool.read(p[Vp9P.compRef + ctx]) ? 1 : 0
      count(Vp9C.compRef + ctx * 2 + compRef)
      let variable = compRef == 0 ? f.compVarRef.0 : f.compVarRef.1
      if idx == 0 { refFrame0 = f.compFixedRef; refFrame1 = variable } else { refFrame1 = f.compFixedRef; refFrame0 = variable }
    } else {
      let ctx1 = singleRefP1Context()
      let p1 = bool.read(p[Vp9P.singleRef + ctx1 * 2])
      count(Vp9C.singleRef + ctx1 * 4 + (p1 ? 1 : 0))
      if p1 {
        let ctx2 = singleRefP2Context()
        let p2 = bool.read(p[Vp9P.singleRef + ctx2 * 2 + 1])
        count(Vp9C.singleRef + ctx2 * 4 + 2 + (p2 ? 1 : 0))
        refFrame0 = p2 ? Vp9.altrefFrame : Vp9.goldenFrame
      } else {
        refFrame0 = Vp9.lastFrame
      }
      refFrame1 = Vp9.none
    }
    // A block predicted from a missing reference cannot be reconstructed.
    if !f.referenceAvailable[Int(refFrame0) - 1]
      || (refFrame1 > Vp9.intraFrame && !f.referenceAvailable[Int(refFrame1) - 1]) {
      corrupt = true
    }
  }

  private func compModeContext() -> Int {
    let fixed = f.compFixedRef
    if availU && availL {
      if aboveSingle && leftSingle {
        return ((aboveRef0 == fixed) ? 1 : 0) ^ ((leftRef0 == fixed) ? 1 : 0)
      } else if aboveSingle {
        return 2 + ((aboveRef0 == fixed || aboveIntra) ? 1 : 0)
      } else if leftSingle {
        return 2 + ((leftRef0 == fixed || leftIntra) ? 1 : 0)
      }
      return 4
    } else if availU {
      return aboveSingle ? ((aboveRef0 == fixed) ? 1 : 0) : 3
    } else if availL {
      return leftSingle ? ((leftRef0 == fixed) ? 1 : 0) : 3
    }
    return 1
  }

  private func compRefContext() -> Int {
    let fixRefIdx = f.signBias[Int(f.compFixedRef)] ? 1 : 0
    let varRefIdx = 1 - fixRefIdx
    let var0 = f.compVarRef.0, var1 = f.compVarRef.1
    func aboveRef(_ i: Int) -> Int8 { i == 0 ? aboveRef0 : aboveRef1 }
    func leftRef(_ i: Int) -> Int8 { i == 0 ? leftRef0 : leftRef1 }
    if availU && availL {
      if aboveIntra && leftIntra { return 2 }
      if leftIntra {
        return aboveSingle ? 1 + 2 * ((aboveRef0 != var1) ? 1 : 0) : 1 + 2 * ((aboveRef(varRefIdx) != var1) ? 1 : 0)
      }
      if aboveIntra {
        return leftSingle ? 1 + 2 * ((leftRef0 != var1) ? 1 : 0) : 1 + 2 * ((leftRef(varRefIdx) != var1) ? 1 : 0)
      }
      let vrfa = aboveSingle ? aboveRef0 : aboveRef(varRefIdx)
      let vrfl = leftSingle ? leftRef0 : leftRef(varRefIdx)
      if vrfa == vrfl && var1 == vrfa { return 0 }
      if leftSingle && aboveSingle {
        if (vrfa == f.compFixedRef && vrfl == var0) || (vrfl == f.compFixedRef && vrfa == var0) { return 4 }
        return vrfa == vrfl ? 3 : 1
      }
      if leftSingle || aboveSingle {
        let vrfc = leftSingle ? vrfa : vrfl
        let rfs = aboveSingle ? vrfa : vrfl
        if vrfc == var1 && rfs != var1 { return 1 }
        if rfs == var1 && vrfc != var1 { return 2 }
        return 4
      }
      return vrfa == vrfl ? 4 : 2
    } else if availU {
      if aboveIntra { return 2 }
      return aboveSingle ? 3 * ((aboveRef0 != var1) ? 1 : 0) : 4 * ((aboveRef(varRefIdx) != var1) ? 1 : 0)
    } else if availL {
      if leftIntra { return 2 }
      return leftSingle ? 3 * ((leftRef0 != var1) ? 1 : 0) : 4 * ((leftRef(varRefIdx) != var1) ? 1 : 0)
    }
    return 2
  }

  private func singleRefP1Context() -> Int {
    let last = Vp9.lastFrame
    func b(_ v: Bool) -> Int { v ? 1 : 0 }
    if availU && availL {
      if aboveIntra && leftIntra { return 2 }
      if leftIntra {
        return aboveSingle ? 4 * b(aboveRef0 == last) : 1 + b(aboveRef0 == last || aboveRef1 == last)
      }
      if aboveIntra {
        return leftSingle ? 4 * b(leftRef0 == last) : 1 + b(leftRef0 == last || leftRef1 == last)
      }
      if aboveSingle && leftSingle {
        return 2 * b(aboveRef0 == last) + 2 * b(leftRef0 == last)
      }
      if !aboveSingle && !leftSingle {
        return 1 + b(aboveRef0 == last || aboveRef1 == last || leftRef0 == last || leftRef1 == last)
      }
      let rfs = aboveSingle ? aboveRef0 : leftRef0
      let crf1 = aboveSingle ? leftRef0 : aboveRef0
      let crf2 = aboveSingle ? leftRef1 : aboveRef1
      return rfs == last ? 3 + b(crf1 == last || crf2 == last) : b(crf1 == last || crf2 == last)
    } else if availU {
      if aboveIntra { return 2 }
      return aboveSingle ? 4 * b(aboveRef0 == last) : 1 + b(aboveRef0 == last || aboveRef1 == last)
    } else if availL {
      if leftIntra { return 2 }
      return leftSingle ? 4 * b(leftRef0 == last) : 1 + b(leftRef0 == last || leftRef1 == last)
    }
    return 2
  }

  private func singleRefP2Context() -> Int {
    let last = Vp9.lastFrame, golden = Vp9.goldenFrame, altref = Vp9.altrefFrame
    func b(_ v: Bool) -> Int { v ? 1 : 0 }
    if availU && availL {
      if aboveIntra && leftIntra { return 2 }
      if leftIntra {
        if aboveSingle {
          return aboveRef0 == last ? 3 : 4 * b(aboveRef0 == golden)
        }
        return 1 + 2 * b(aboveRef0 == golden || aboveRef1 == golden)
      }
      if aboveIntra {
        if leftSingle {
          return leftRef0 == last ? 3 : 4 * b(leftRef0 == golden)
        }
        return 1 + 2 * b(leftRef0 == golden || leftRef1 == golden)
      }
      if aboveSingle && leftSingle {
        if aboveRef0 == last && leftRef0 == last { return 3 }
        if aboveRef0 == last { return 4 * b(leftRef0 == golden) }
        if leftRef0 == last { return 4 * b(aboveRef0 == golden) }
        return 2 * b(aboveRef0 == golden) + 2 * b(leftRef0 == golden)
      }
      if !aboveSingle && !leftSingle {
        if aboveRef0 == leftRef0 && aboveRef1 == leftRef1 {
          return 3 * b(aboveRef0 == golden || aboveRef1 == golden)
        }
        return 2
      }
      let rfs = aboveSingle ? aboveRef0 : leftRef0
      let crf1 = aboveSingle ? leftRef0 : aboveRef0
      let crf2 = aboveSingle ? leftRef1 : aboveRef1
      if rfs == golden { return 3 + b(crf1 == golden || crf2 == golden) }
      if rfs == altref { return b(crf1 == golden || crf2 == golden) }
      return 1 + 2 * b(crf1 == golden || crf2 == golden)
    } else if availU {
      if aboveIntra || (aboveRef0 == last && aboveSingle) { return 2 }
      if aboveSingle { return 4 * b(aboveRef0 == golden) }
      return 3 * b(aboveRef0 == golden || aboveRef1 == golden)
    } else if availL {
      if leftIntra || (leftRef0 == last && leftSingle) { return 2 }
      if leftSingle { return 4 * b(leftRef0 == golden) }
      return 3 * b(leftRef0 == golden || leftRef1 == golden)
    }
    return 2
  }

  // MARK: Motion vectors (6.4.18-6.4.20)

  private func assignMv(_ isCompound: Bool) {
    mv[1] = .zero
    for i in 0..<(isCompound ? 2 : 1) {
      switch yMode {
      case Vp9.newMv: readMv(i)
      case Vp9.nearestMv: mv[i] = nearestMv[i]
      case Vp9.nearMv: mv[i] = nearMv[i]
      default: mv[i] = .zero
      }
    }
  }

  @inline(__always)
  private func useMvHp(_ m: Vp9Mv) -> Bool {
    (abs(Int(m.row)) >> 3) < 8 && (abs(Int(m.col)) >> 3) < 8
  }

  private func readMv(_ ref: Int) {
    let useHp = f.allowHighPrecisionMv && useMvHp(bestMv[ref])
    let joint = bool.tree(Vp9L.mvJointTree, p + Vp9P.mvJoint)
    count(Vp9C.mvJoint + joint)
    var diffRow = 0, diffCol = 0
    if joint == 2 || joint == 3 { diffRow = readMvComponent(0, useHp) }
    if joint == 1 || joint == 3 { diffCol = readMvComponent(1, useHp) }
    mv[ref] = Vp9Mv(row: Int16(truncatingIfNeeded: Int(bestMv[ref].row) + diffRow),
                    col: Int16(truncatingIfNeeded: Int(bestMv[ref].col) + diffCol))
  }

  private func readMvComponent(_ comp: Int, _ useHp: Bool) -> Int {
    let sign = bool.read(p[Vp9P.mvSign + comp])
    count(Vp9C.mvSign + comp * 2 + (sign ? 1 : 0))
    let mvClass = bool.tree(Vp9L.mvClassTree, p + Vp9P.mvClass + comp * 10)
    count(Vp9C.mvClass + comp * 11 + mvClass)
    let mag: Int
    if mvClass == 0 {
      let bit = bool.read(p[Vp9P.mvClass0Bit + comp]) ? 1 : 0
      count(Vp9C.mvClass0Bit + comp * 2 + bit)
      let fr = bool.tree(Vp9L.mvFrTree, p + Vp9P.mvClass0Fr + (comp * 2 + bit) * 3)
      count(Vp9C.mvClass0Fr + (comp * 2 + bit) * 4 + fr)
      let hp = useHp ? (bool.read(p[Vp9P.mvClass0Hp + comp]) ? 1 : 0) : 1
      count(Vp9C.mvClass0Hp + comp * 2 + hp)
      mag = ((bit << 3) | (fr << 1) | hp) + 1
    } else {
      var d = 0
      for i in 0..<mvClass {
        let bit = bool.read(p[Vp9P.mvBits + comp * 10 + i]) ? 1 : 0
        count(Vp9C.mvBits + (comp * 10 + i) * 2 + bit)
        d |= bit << i
      }
      let fr = bool.tree(Vp9L.mvFrTree, p + Vp9P.mvFr + comp * 3)
      count(Vp9C.mvFr + comp * 4 + fr)
      let hp = useHp ? (bool.read(p[Vp9P.mvHp + comp]) ? 1 : 0) : 1
      count(Vp9C.mvHp + comp * 2 + hp)
      mag = (2 << (mvClass + 2)) + ((d << 3) | (fr << 1) | hp) + 1
    }
    return sign ? -mag : mag
  }

  // MARK: Motion vector prediction (6.5)

  @inline(__always)
  private func isInside(_ r: Int, _ c: Int) -> Bool {
    r >= 0 && r < f.miRows && c >= miColStart && c < miColEnd
  }

  @inline(__always)
  private func addMvRefList(_ candidate: Vp9Mv) {
    if refMvCount >= 2 { return }
    if refMvCount > 0 && candidate == refListMv[0] { return }
    refListMv[refMvCount] = candidate
    refMvCount += 1
  }

  @inline(__always)
  private func scaled(_ m: Vp9Mv, from candidateFrame: Int8, to refFrame: Int8) -> Vp9Mv {
    if f.signBias[Int(candidateFrame)] != f.signBias[Int(refFrame)] {
      return Vp9Mv(row: 0 &- m.row, col: 0 &- m.col)
    }
    return m
  }

  /// if_same_ref_frame_add_mv and if_diff_ref_frame_add_mv for one candidate position.
  @inline(__always)
  private func addSame(_ frames: UnsafeMutablePointer<Int8>, _ mvs0: Vp9Mv, _ mvs1: Vp9Mv, _ refFrame: Int8) {
    if frames[0] == refFrame { addMvRefList(mvs0) } else if frames[1] == refFrame { addMvRefList(mvs1) }
  }

  @inline(__always)
  private func addDifferent(_ frames: UnsafeMutablePointer<Int8>, _ mvs0: Vp9Mv, _ mvs1: Vp9Mv, _ refFrame: Int8) {
    let same = mvs0 == mvs1
    if frames[0] > Vp9.intraFrame && frames[0] != refFrame {
      addMvRefList(scaled(mvs0, from: frames[0], to: refFrame))
    }
    if frames[1] > Vp9.intraFrame && frames[1] != refFrame && !same {
      addMvRefList(scaled(mvs1, from: frames[1], to: refFrame))
    }
  }

  private func findMvRefs(_ refFrame: Int8, block: Int) {
    refMvCount = 0
    refListMv[0] = .zero
    refListMv[1] = .zero
    var differentRefFound = false
    var contextCounter = 0
    let search = Vp9L.mvRefBlocks + miSize * 16
    let cols = f.miCols
    for i in 0..<2 {
      let cr = miRow + Int(search[2 * i]), cc = miCol + Int(search[2 * i + 1])
      if isInside(cr, cc) {
        let pos = cr * cols + cc
        differentRefFound = true
        contextCounter += Vp9L.mode2Counter[Int(f.yModes[pos])]
        for j in 0..<2 where f.refFrames[2 * pos + j] == refFrame {
          // get_sub_block_mv
          let idx = block >= 0 ? Vp9L.idxNColumn[block * 2 + (search[2 * i + 1] == 0 ? 1 : 0)] : 3
          addMvRefList(f.subMvs[8 * pos + 4 * j + idx])
          break
        }
      }
    }
    for i in 2..<8 {
      let cr = miRow + Int(search[2 * i]), cc = miCol + Int(search[2 * i + 1])
      if isInside(cr, cc) {
        let pos = cr * cols + cc
        differentRefFound = true
        addSame(f.refFrames + 2 * pos, f.subMvs[8 * pos + 3], f.subMvs[8 * pos + 7], refFrame)
      }
    }
    let here = miRow * cols + miCol
    if f.usePrevFrameMvs {
      addSame(f.prevRefFrames + 2 * here, f.prevMvs[2 * here], f.prevMvs[2 * here + 1], refFrame)
    }
    if differentRefFound {
      for i in 0..<8 {
        let cr = miRow + Int(search[2 * i]), cc = miCol + Int(search[2 * i + 1])
        if isInside(cr, cc) {
          let pos = cr * cols + cc
          addDifferent(f.refFrames + 2 * pos, f.subMvs[8 * pos + 3], f.subMvs[8 * pos + 7], refFrame)
        }
      }
    }
    if f.usePrevFrameMvs {
      addDifferent(f.prevRefFrames + 2 * here, f.prevMvs[2 * here], f.prevMvs[2 * here + 1], refFrame)
    }
    modeContext[Int(refFrame)] = Vp9L.counterToContext[min(contextCounter, 18)]
    for i in 0..<2 {
      refListMv[i] = Vp9Mv(row: Int16(truncatingIfNeeded: clampMvRow(Int(refListMv[i].row), 128)),
                           col: Int16(truncatingIfNeeded: clampMvCol(Int(refListMv[i].col), 128)))
    }
  }

  @inline(__always)
  private func clampMvRow(_ v: Int, _ border: Int) -> Int {
    let bh = Vp9L.num8x8H[miSize]
    let toTop = -((miRow * 8) * 8)
    let toBottom = ((f.miRows - bh - miRow) * 8) * 8
    return min(max(v, toTop - border), toBottom + border)
  }

  @inline(__always)
  private func clampMvCol(_ v: Int, _ border: Int) -> Int {
    let bw = Vp9L.num8x8W[miSize]
    let toLeft = -((miCol * 8) * 8)
    let toRight = ((f.miCols - bw - miCol) * 8) * 8
    return min(max(v, toLeft - border), toRight + border)
  }

  private func findBestRefMvs(_ refList: Int) {
    let border = (160 - 4) << 3
    for i in 0..<2 {
      var dr = Int(refListMv[i].row), dc = Int(refListMv[i].col)
      if !f.allowHighPrecisionMv || !useMvHp(refListMv[i]) {
        if dr & 1 != 0 { dr += dr > 0 ? -1 : 1 }
        if dc & 1 != 0 { dc += dc > 0 ? -1 : 1 }
      }
      refListMv[i] = Vp9Mv(row: Int16(truncatingIfNeeded: clampMvRow(dr, border)),
                           col: Int16(truncatingIfNeeded: clampMvCol(dc, border)))
    }
    nearestMv[refList] = refListMv[0]
    nearMv[refList] = refListMv[1]
    bestMv[refList] = refListMv[0]
  }

  private func appendSub8x8Mvs(_ block: Int, _ refList: Int) {
    let ref = refList == 0 ? refFrame0 : refFrame1
    findMvRefs(ref, block: block)
    var list = (Vp9Mv.zero, Vp9Mv.zero)
    var dst = 0
    func push(_ m: Vp9Mv) {
      if dst == 0 { list.0 = m } else { list.1 = m }
      dst += 1
    }
    let mvs = blockMvs + 4 * refList
    if block == 0 {
      push(refListMv[0])
      push(refListMv[1])
    } else if block <= 2 {
      push(mvs[0])
    } else {
      push(mvs[2])
      var idx = 1
      while idx >= 0 && dst < 2 {
        if mvs[idx] != list.0 { push(mvs[idx]) }
        idx -= 1
      }
    }
    var n = 0
    while n < 2 && dst < 2 {
      if refListMv[n] != list.0 { push(refListMv[n]) }
      n += 1
    }
    if dst < 2 { push(.zero) }
    nearestMv[refList] = list.0
    nearMv[refList] = list.1
  }
}
