// OWNER: NAT-06
//
// VP8 macroblock headers (RFC 6386 sections 10, 11, 16 and 17): segment ids, skip flags, intra
// modes with their key-frame contexts, reference frames, motion vector modes with the near/nearest
// search, split motion vectors and motion vector decoding. All of it is in the first partition,
// read sequentially one macroblock row at a time, ahead of that row's reconstruction.

import Foundation

extension Vp8Decoder {
  /// Reads the headers of macroblock row `row`, reporting the count of finished macroblocks.
  func parseModeRow(_ bool: inout VpxBoolDecoder, row: Int, done: (Int) -> Void) {
    guard let info = mbInfo, let modes = bModes, let mvs = subMvs else { return }
    let kfBProbs = Vp8Tables.kfBModeProbs
    let bTree = Vp8Tables.bModeTree
    let defaultB = Vp8Tables.defaultBModeProbs
    kfBProbs.withUnsafeBufferPointer { kfB in
    bTree.withUnsafeBufferPointer { bTreeP in
    defaultB.withUnsafeBufferPointer { defaultBP in
      for col in 0..<mbCols {
        let index = mbIndex(row, col)
        let mb = info + index
        // The first partition ran out: what follows is not the stream. The macroblock is taken
        // from the previous picture instead, moved like the one above it (concealment).
        if bool.overran, references[1] != nil {
          concealMacroblock(mb, above: info + mbIndex(row - 1, col), mvs: mvs + index * 16)
          done(col + 1)
          continue
        }
        if updateSegmentMap {
          mb.pointee.segmentId = UInt8(readSegmentId(&bool))
        } else if keyFrame {
          mb.pointee.segmentId = 0
        }
        mb.pointee.skip = skipEnabled ? bool.read(skipProb) : false
        let blockModes = modes + index * 16
        let blockMvs = mvs + index * 16
        if keyFrame {
          parseKeyFrameModes(&bool, mb, blockModes, index, kfB.baseAddress!, bTreeP.baseAddress!)
          blockMvs.update(repeating: Vp8Mv(), count: 16)
        } else if bool.read(probIntra) {
          parseInterModes(&bool, row: row, col: col, index: index)
        } else {
          parseIntraModes(&bool, mb, blockModes, bTreeP.baseAddress!, defaultBP.baseAddress!)
          blockMvs.update(repeating: Vp8Mv(), count: 16)
        }
        done(col + 1)
      }
    }
    }
    }
  }

  /// A lost macroblock header: an inter macroblock with no residual, predicted from the last
  /// picture with the motion of the macroblock above when that one is inter (row 0 and intra
  /// neighbours: no motion). Keeps its segment, so the loop filter treats it as before.
  private func concealMacroblock(_ mb: UnsafeMutablePointer<Vp8MacroblockInfo>,
                                 above: UnsafePointer<Vp8MacroblockInfo>, mvs: UnsafeMutablePointer<Vp8Mv>) {
    let moved = above.pointee.refFrame != 0
    mb.pointee.refFrame = moved && references[Int(above.pointee.refFrame)] != nil ? above.pointee.refFrame : 1
    mb.pointee.mv = moved ? above.pointee.mv : Vp8Mv()
    mb.pointee.yMode = moved && mb.pointee.mv != Vp8Mv() ? Vp8Mode.newMv : Vp8Mode.zeroMv
    mb.pointee.uvMode = mb.pointee.yMode
    mb.pointee.skip = true
    if keyFrame { mb.pointee.segmentId = 0 }
    mvs.update(repeating: mb.pointee.mv, count: 16)
    damagedMacroblocks += 1
  }

  private func readSegmentId(_ bool: inout VpxBoolDecoder) -> Int {
    bool.read(segmentTreeProbs[0])
      ? 2 + (bool.read(segmentTreeProbs[2]) ? 1 : 0)
      : (bool.read(segmentTreeProbs[1]) ? 1 : 0)
  }

  /// Subblock mode a non-B_PRED luma mode implies for its neighbours' contexts.
  @inline(__always)
  private func impliedBMode(_ yMode: Int8) -> Int8 {
    switch yMode {
    case Vp8Mode.v: return Vp8BMode.ve
    case Vp8Mode.h: return Vp8BMode.he
    case Vp8Mode.tm: return Vp8BMode.tm
    default: return Vp8BMode.dc
    }
  }

  private func parseKeyFrameModes(_ bool: inout VpxBoolDecoder, _ mb: UnsafeMutablePointer<Vp8MacroblockInfo>,
                                  _ blockModes: UnsafeMutablePointer<Int8>, _ index: Int,
                                  _ kfB: UnsafePointer<UInt8>, _ bTree: UnsafePointer<Int8>) {
    let yMode = Int8(Vp8Tables.kfYModeTree.withUnsafeBufferPointer { t in
      Vp8Tables.kfYModeProbs.withUnsafeBufferPointer { p in bool.tree(t.baseAddress!, p.baseAddress!) }
    })
    if yMode == Vp8Mode.bPred {
      // Contexts: the subblock modes above and to the left (border macroblocks read as B_DC_PRED).
      let above = bModes! + (index - mbStride) * 16
      let left = bModes! + (index - 1) * 16
      for b in 0..<16 {
        let a = b < 4 ? above[b + 12] : blockModes[b - 4]
        let l = (b & 3) == 0 ? left[b + 3] : blockModes[b - 1]
        let probs = kfB + (Int(a) * 10 + Int(l)) * 9
        blockModes[b] = Int8(bool.tree(bTree, probs))
      }
    } else {
      blockModes.update(repeating: impliedBMode(yMode), count: 16)
    }
    let uvMode = Vp8Tables.uvModeTree.withUnsafeBufferPointer { t in
      Vp8Tables.kfUvModeProbs.withUnsafeBufferPointer { p in bool.tree(t.baseAddress!, p.baseAddress!) }
    }
    mb.pointee.yMode = yMode
    mb.pointee.uvMode = Int8(uvMode)
    mb.pointee.refFrame = 0
    mb.pointee.mv = Vp8Mv()
  }

  private func parseIntraModes(_ bool: inout VpxBoolDecoder, _ mb: UnsafeMutablePointer<Vp8MacroblockInfo>,
                               _ blockModes: UnsafeMutablePointer<Int8>, _ bTree: UnsafePointer<Int8>,
                               _ defaultB: UnsafePointer<UInt8>) {
    let yMode = Int8(Vp8Tables.yModeTree.withUnsafeBufferPointer { t in bool.tree(t.baseAddress!, yModeProbs) })
    if yMode == Vp8Mode.bPred {
      for b in 0..<16 { blockModes[b] = Int8(bool.tree(bTree, defaultB)) }
    } else {
      blockModes.update(repeating: impliedBMode(yMode), count: 16)
    }
    let uvMode = Vp8Tables.uvModeTree.withUnsafeBufferPointer { t in bool.tree(t.baseAddress!, uvModeProbs) }
    mb.pointee.yMode = yMode
    mb.pointee.uvMode = Int8(uvMode)
    mb.pointee.refFrame = 0
    mb.pointee.mv = Vp8Mv()
  }

  // MARK: Inter macroblocks (16.2-16.4)

  private func parseInterModes(_ bool: inout VpxBoolDecoder, row: Int, col: Int, index: Int) {
    let info = mbInfo!
    let mb = info + index
    let refFrame: UInt8 = bool.read(probLast) ? (bool.read(probGolden) ? 3 : 2) : 1
    mb.pointee.refFrame = refFrame

    // Near motion vector search over the above, left and above-left macroblocks.
    var near = (Vp8Mv(), Vp8Mv(), Vp8Mv(), Vp8Mv())  // [0] best, [1] nearest, [2] near
    var counts = (0, 0, 0, 0)
    var slot = 0
    func biased(_ n: UnsafeMutablePointer<Vp8MacroblockInfo>) -> Vp8Mv {
      var mv = n.pointee.mv
      if signBias[Int(n.pointee.refFrame)] != signBias[Int(refFrame)] {
        mv.x = 0 &- mv.x
        mv.y = 0 &- mv.y
      }
      return mv
    }
    func nearSlot(_ i: Int) -> Vp8Mv {
      switch i { case 0: return near.0; case 1: return near.1; case 2: return near.2; default: return near.3 }
    }
    func setNear(_ i: Int, _ mv: Vp8Mv) {
      switch i { case 0: near.0 = mv; case 1: near.1 = mv; case 2: near.2 = mv; default: near.3 = mv }
    }
    func addCount(_ i: Int, _ n: Int) {
      switch i { case 0: counts.0 += n; case 1: counts.1 += n; case 2: counts.2 += n; default: counts.3 += n }
    }
    let above = info + (index - mbStride)
    let left = info + (index - 1)
    let aboveLeft = info + (index - mbStride - 1)
    if above.pointee.refFrame != 0 {
      if !above.pointee.mv.isZero {
        slot += 1
        setNear(slot, biased(above))
        addCount(slot, 2)
      } else {
        counts.0 += 2
      }
    }
    if left.pointee.refFrame != 0 {
      if !left.pointee.mv.isZero {
        let mv = biased(left)
        if mv != nearSlot(slot) { slot += 1; setNear(slot, mv) }
        addCount(slot, 2)
      } else {
        counts.0 += 2
      }
    }
    if aboveLeft.pointee.refFrame != 0 {
      if !aboveLeft.pointee.mv.isZero {
        let mv = biased(aboveLeft)
        if mv != nearSlot(slot) { slot += 1; setNear(slot, mv) }
        addCount(slot, 1)
      } else {
        counts.0 += 1
      }
    }
    // Three distinct vectors: merge above-left with nearest when equal.
    if counts.3 > 0 && near.3 == near.1 { counts.1 += 1 }
    counts.3 = (above.pointee.yMode == Vp8Mode.splitMv ? 2 : 0) + (left.pointee.yMode == Vp8Mode.splitMv ? 2 : 0)
      + (aboveLeft.pointee.yMode == Vp8Mode.splitMv ? 1 : 0)
    if counts.2 > counts.1 {
      swap(&counts.1, &counts.2)
      swap(&near.1, &near.2)
    }
    if counts.1 >= counts.0 { near.0 = near.1 }

    let contexts = Vp8Tables.modeContexts
    var probs: (UInt8, UInt8, UInt8, UInt8) = (
      contexts[min(counts.0, 5) * 4], contexts[min(counts.1, 5) * 4 + 1],
      contexts[min(counts.2, 5) * 4 + 2], contexts[min(counts.3, 5) * 4 + 3])
    let yMode = withUnsafePointer(to: &probs) { p in
      p.withMemoryRebound(to: UInt8.self, capacity: 4) { probsP in
        Vp8Tables.mvRefTree.withUnsafeBufferPointer { t in Int8(bool.tree(t.baseAddress!, probsP)) }
      }
    }
    mb.pointee.yMode = yMode
    mb.pointee.uvMode = yMode

    // Clamping bounds: one macroblock beyond the picture, in eighth-pel units.
    let toLeft = -((col + 1) << 7), toRight = (mbCols - col) << 7
    let toTop = -((row + 1) << 7), toBottom = (mbRows - row) << 7
    func clamped(_ mv: Vp8Mv) -> Vp8Mv {
      Vp8Mv(x: Int16(truncatingIfNeeded: min(max(Int(mv.x), toLeft), toRight)),
            y: Int16(truncatingIfNeeded: min(max(Int(mv.y), toTop), toBottom)))
    }
    let blockMvs = subMvs! + index * 16
    switch yMode {
    case Vp8Mode.nearestMv:
      mb.pointee.mv = clamped(near.1)
    case Vp8Mode.nearMv:
      mb.pointee.mv = clamped(near.2)
    case Vp8Mode.zeroMv:
      mb.pointee.mv = Vp8Mv()
    case Vp8Mode.newMv:
      let best = clamped(near.0)
      let d = readMv(&bool)
      mb.pointee.mv = Vp8Mv(x: d.x &+ best.x, y: d.y &+ best.y)
    default:  // SPLITMV
      parseSplitMvs(&bool, index: index, best: clamped(near.0))
      mb.pointee.mv = blockMvs[15]
      return
    }
    blockMvs.update(repeating: mb.pointee.mv, count: 16)
  }

  private func parseSplitMvs(_ bool: inout VpxBoolDecoder, index: Int, best: Vp8Mv) {
    let partitioning = Vp8Tables.splitMvTree.withUnsafeBufferPointer { t in
      Vp8Tables.splitMvProbs.withUnsafeBufferPointer { p in bool.tree(t.baseAddress!, p.baseAddress!) }
    }
    let blockMvs = subMvs! + index * 16
    let aboveMvs = subMvs! + (index - mbStride) * 16
    let leftMvs = subMvs! + (index - 1) * 16
    Vp8Tables.mvPartitions.withUnsafeBufferPointer { partsBuffer in
    Vp8Tables.subMvRefTree.withUnsafeBufferPointer { treeBuffer in
    Vp8Tables.subMvRefProbs.withUnsafeBufferPointer { probsBuffer in
      let parts = partsBuffer.baseAddress! + partitioning * 16
      for part in 0..<Vp8Tables.mvPartitionCounts[partitioning] {
        // The first subblock of this part decides the contexts.
        var first = 0
        while Int(parts[first]) != part { first += 1 }
        let leftMv = (first & 3) == 0 ? leftMvs[first + 3] : blockMvs[first - 1]
        let aboveMv = first < 4 ? aboveMvs[first + 12] : blockMvs[first - 4]
        let leftZero = leftMv.isZero, aboveZero = aboveMv.isZero, same = leftMv == aboveMv
        let context: Int
        if same && leftZero { context = 4 } else if same { context = 3 } else if aboveZero { context = 2 } else if leftZero { context = 1 } else { context = 0 }
        let mode = Int8(bool.tree(treeBuffer.baseAddress!, probsBuffer.baseAddress! + context * 3))
        var mv = Vp8Mv()
        switch mode {
        case Vp8BMode.left4x4: mv = leftMv
        case Vp8BMode.above4x4: mv = aboveMv
        case Vp8BMode.zero4x4: mv = Vp8Mv()
        default:
          let d = readMv(&bool)
          mv = Vp8Mv(x: d.x &+ best.x, y: d.y &+ best.y)
        }
        for k in first..<16 where Int(parts[k]) == part { blockMvs[k] = mv }
      }
    }
    }
    }
  }

  // MARK: Motion vectors (17)

  private func readMv(_ bool: inout VpxBoolDecoder) -> Vp8Mv {
    let y = readMvComponent(&bool, mvProbs)
    let x = readMvComponent(&bool, mvProbs + 19)
    return Vp8Mv(x: Int16(truncatingIfNeeded: x), y: Int16(truncatingIfNeeded: y))
  }

  private func readMvComponent(_ bool: inout VpxBoolDecoder, _ p: UnsafeMutablePointer<UInt8>) -> Int {
    var x = 0
    if bool.read(p[0]) {
      // Long form: bits 0-2, then 9 down to 4, then bit 3 (implicit when no higher bit is set).
      for i in 0..<3 where bool.read(p[9 + i]) { x += 1 << i }
      var i = 9
      while i > 3 {
        if bool.read(p[9 + i]) { x += 1 << i }
        i -= 1
      }
      if (x & 0xFFF0) == 0 || bool.read(p[9 + 3]) { x += 8 }
    } else {
      x = Vp8Tables.smallMvTree.withUnsafeBufferPointer { t in bool.tree(t.baseAddress!, UnsafePointer(p + 2)) }
    }
    if x != 0 && bool.read(p[1]) { x = -x }
    return x << 1
  }
}
