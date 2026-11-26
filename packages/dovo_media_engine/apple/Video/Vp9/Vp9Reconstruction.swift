// OWNER: NAT-06
//
// VP9 reconstruction (VP9 bitstream specification, 8.5-8.6): the half of residual() that turns
// parsed blocks into pixels. A reconstructor walks a superblock's block records in decode order
// and, per plane, makes the inter prediction, then visits the transform blocks in raster order
// with intra prediction and the inverse transform of each block whose tokens were read, consuming
// the transform records in the order the parser wrote them. Each pipeline thread owns one
// reconstructor (its scratch is private); pictures hold 8-bit samples for 8-bit video and 16-bit
// samples otherwise, and the reconstructor is specialised for each.

import Foundation

final class Vp9Reconstructor<P: VpxSample> {
  let f: Vp9FrameState
  /// The picture being decoded and the frame's references (LAST, GOLDEN, ALTREF), set per frame.
  var picture: VpxPicture<P>!
  var references: [Vp9Reference<P>?] = [nil, nil, nil]

  // Scratch.
  let interTemp: UnsafeMutablePointer<P>  // filter intermediate, up to 336 rows of 64
  let predTemp: UnsafeMutablePointer<P>  // 2 x 64 x 64 compound predictions
  let fetchTemp: UnsafeMutablePointer<P>  // 160 x 160 edge-emulated reference block
  let rowTemp: UnsafeMutablePointer<P>  // one edge-emulated reference row of a scaled block
  let edges: UnsafeMutablePointer<P>  // intra edges and filtered edge lines
  let transformTemp: UnsafeMutableRawPointer  // 32 x 32 x 8 bytes

  // The block being reconstructed.
  var miRow = 0, miCol = 0, miSize = 0, txSize = 0
  var yMode: UInt8 = 0, uvMode: UInt8 = 0
  var interpFilter = 0
  var refFrame0: Int8 = 0, refFrame1: Int8 = -1
  var isInter = false, hasTokens = false, availL = false, availU = false
  /// The block's sub-block modes and motion vectors in the frame's mode info.
  var subModes: UnsafeMutablePointer<UInt8>
  var blockMvs: UnsafeMutablePointer<Vp9Mv>
  private let placeholders: (UnsafeMutablePointer<UInt8>, UnsafeMutablePointer<Vp9Mv>)

  init(frame: Vp9FrameState) {
    f = frame
    func alloc(_ n: Int) -> UnsafeMutablePointer<P> {
      let p = UnsafeMutablePointer<P>.allocate(capacity: n)
      p.initialize(repeating: 0, count: n)
      return p
    }
    interTemp = alloc(336 * 64 + 16)
    predTemp = alloc(2 * 64 * 64)
    fetchTemp = alloc(160 * 160)
    rowTemp = alloc(512)
    edges = alloc(512)
    transformTemp = UnsafeMutableRawPointer.allocate(byteCount: 1024 * 8, alignment: 64)
    let modes = UnsafeMutablePointer<UInt8>.allocate(capacity: 4)
    modes.initialize(repeating: 0, count: 4)
    let mvs = UnsafeMutablePointer<Vp9Mv>.allocate(capacity: 8)
    mvs.initialize(repeating: .zero, count: 8)
    placeholders = (modes, mvs)
    subModes = modes
    blockMvs = mvs
  }

  deinit {
    interTemp.deallocate(); predTemp.deallocate(); fetchTemp.deallocate(); rowTemp.deallocate()
    edges.deallocate(); transformTemp.deallocate()
    placeholders.0.deallocate(); placeholders.1.deallocate()
  }

  /// Reconstructs the superblock in column `sbCol` of store slot `slot`.
  func superblock(slot: Int, sbCol: Int) {
    let store = f.store
    let sb = slot * store.sbCols + sbCol
    let count = Int(store.blockCounts[sb])
    guard count > 0 else { return }
    let blocks = store.blocks + sb * Vp9BlockStore.blocksPerSuperblock
    var transforms = store.transforms + sb * store.txPerSuperblock
    let coefficients = store.coefficients + sb * store.coefPerSuperblock
    let cols = f.miCols
    let miSizes = f.miSizes!, txSizes = f.txSizes!, yModes = f.yModes!, refFrames = f.refFrames!
    let interpFilters = f.interpFilters!, allSubModes = f.subModes!, subMvs = f.subMvs!
    for b in 0..<count {
      let record = blocks[b]
      miRow = Int(record.miRow)
      miCol = Int(record.miCol)
      let pos = miRow * cols + miCol
      miSize = Int(miSizes[pos])
      txSize = Int(txSizes[pos])
      yMode = yModes[pos]
      uvMode = record.uvMode
      refFrame0 = refFrames[2 * pos]
      refFrame1 = refFrames[2 * pos + 1]
      interpFilter = Int(interpFilters[pos])
      subModes = allSubModes + 4 * pos
      blockMvs = subMvs + 8 * pos
      isInter = record.flags & Vp9BlockRecord.inter != 0
      hasTokens = record.flags & Vp9BlockRecord.tokens != 0
      availL = record.flags & Vp9BlockRecord.left != 0
      availU = record.flags & Vp9BlockRecord.above != 0
      block(&transforms, coefficients)
    }
  }

  /// The reconstruction half of residual() (6.4.21) for the current block.
  private func block(_ transforms: inout UnsafeMutablePointer<Vp9TxRecord>, _ coefficients: UnsafeMutablePointer<Int32>) {
    let bsize = miSize < Vp9.block8x8 ? Vp9.block8x8 : miSize
    let f = self.f
    for plane in 0..<3 {
      let subX = plane > 0 ? f.subsamplingX : 0
      let subY = plane > 0 ? f.subsamplingY : 0
      let txSz = plane > 0 ? uvTxSize() : txSize
      let step = 1 << txSz
      let planeSz = Vp9L.ssSize[bsize * 4 + subX * 2 + subY]
      guard planeSz != Vp9.blockInvalid else { return }
      let num4x4w = Vp9L.num4x4W[planeSz], num4x4h = Vp9L.num4x4H[planeSz]
      let baseX = (miCol * 8) >> subX
      let baseY = (miRow * 8) >> subY
      if isInter {
        if miSize < Vp9.block8x8 {
          for y in 0..<num4x4h {
            for x in 0..<num4x4w {
              predictInter(plane: plane, x: baseX + 4 * x, y: baseY + 4 * y, w: 4, h: 4, blockIdx: y * num4x4w + x)
            }
          }
        } else {
          predictInter(plane: plane, x: baseX, y: baseY, w: num4x4w * 4, h: num4x4h * 4, blockIdx: 0)
        }
        if !hasTokens { continue }
      }
      let maxX = (f.miCols * 8) >> subX
      let maxY = (f.miRows * 8) >> subY
      var blockIdx = 0
      var y = 0
      while y < num4x4h {
        var x = 0
        while x < num4x4w {
          let startX = baseX + 4 * x, startY = baseY + 4 * y
          if startX < maxX && startY < maxY {
            if !isInter {
              predictIntra(plane: plane, x: startX, y: startY, haveLeft: availL || x > 0, haveAbove: availU || y > 0,
                           notOnRight: x + step < num4x4w, txSz: txSz, blockIdx: blockIdx)
            }
            if hasTokens {
              let record = transforms.pointee
              transforms += 1
              if record.eob > 0 {
                reconstruct(plane: plane, x: startX, y: startY, txSz: txSz, record,
                            coefficients + Int(record.coefOffset))
              }
            }
          }
          blockIdx += 1
          x += step
        }
        y += step
      }
    }
  }

  /// get_uv_tx_size (6.4.22).
  @inline(__always)
  private func uvTxSize() -> Int {
    if miSize < Vp9.block8x8 { return Vp9.tx4x4 }
    let uvSize = Vp9L.ssSize[miSize * 4 + f.subsamplingX * 2 + f.subsamplingY]
    guard uvSize != Vp9.blockInvalid else { return Vp9.tx4x4 }
    return min(txSize, Vp9L.maxTxSize[uvSize])
  }

  /// reconstruct() (8.6.2): inverse transform added to the prediction; the coefficients are left
  /// zeroed for the store's next use.
  private func reconstruct(plane: Int, x: Int, y: Int, txSz: Int, _ record: Vp9TxRecord,
                           _ coefficients: UnsafeMutablePointer<Int32>) {
    let pl = picture.plane(plane)
    let txType = Int(record.txType), eob = Int(record.eob)
    Vp9InverseTransform.add(coefficients, txSize: txSz, txType: txType, eob: eob, maxRow: Int(record.maxRow),
                            lossless: f.lossless, bitDepth: f.bitDepth, dst: pl.pointer(x, y), stride: pl.stride,
                            temp: transformTemp)
    let area = 16 << (txSz << 1)
    if eob * 4 >= area {
      coefficients.update(repeating: 0, count: area)
    } else {
      let scanIndex = txSz == Vp9.tx32x32 ? 9
        : txSz * 3 + (txType == Vp9.dctAdst ? 1 : (txType == Vp9.adstDct ? 2 : 0))
      let transposed = Vp9ScanSet.all[scanIndex].transposed
      for c in 0..<eob { coefficients[Int(transposed[c])] = 0 }
    }
  }
}
