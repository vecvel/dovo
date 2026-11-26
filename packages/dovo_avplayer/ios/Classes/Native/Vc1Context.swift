// OWNER: NAT-06
//
// The state of one VC-1 picture decode: picture header fields, per-block and per-macroblock side
// information (motion vectors, intra flags, DC/AC predictors, coded patterns for the loop filter),
// the bitplanes, and views of the picture being written and the pictures it references. The
// decoding stages live in extensions (Vc1PictureHeader, Vc1Blocks, Vc1Prediction,
// Vc1MotionCompensation, Vc1Macroblocks, Vc1Interlaced, Vc1PostFilter).

import Foundation

enum Vc1PictureType { case i, p, b, bi }

/// FCM: progressive, interlaced frame, interlaced field.
enum Vc1FrameCoding: Int { case progressive = 0, frame = 1, field = 2 }

enum Vc1MvMode { case halfPelBilinear, oneMv, halfPel, mixed, intensity }

/// Transform types in TTMB symbol order.
enum Vc1Tt {
  static let t8x8 = 0, t8x4Bottom = 1, t8x4Top = 2, t8x4 = 3, t4x8Right = 4, t4x8Left = 5, t4x8 = 6, t4x4 = 7
  static let fromTtblk: [[Int]] = [
    [t8x4, t4x8, t8x8, t4x4, t8x4Top, t8x4Bottom, t4x8Right, t4x8Left],
    [t8x8, t4x8Right, t4x8Left, t4x4, t8x4, t4x8, t8x4Bottom, t8x4Top],
    [t8x8, t4x8, t4x4, t8x4Bottom, t4x8Right, t4x8Left, t8x4, t8x4Top],
  ]
  static let fromTtfrm = [t8x8, t8x4, t4x8, t4x4]
}

/// B macroblock prediction types.
enum Vc1BType { case backward, forward, interpolated, direct }

/// A zero-initialised array owned by the context.
final class Vc1Array<T> {
  let pointer: UnsafeMutablePointer<T>
  let count: Int
  private let zero: T

  init(_ count: Int, zero: T) {
    self.count = max(count, 1)
    self.zero = zero
    pointer = .allocate(capacity: self.count)
    pointer.initialize(repeating: zero, count: self.count)
  }

  deinit { pointer.deallocate() }

  func clear() { pointer.update(repeating: zero, count: count) }

  @inline(__always) subscript(i: Int) -> T {
    get { pointer[i] }
    set { pointer[i] = newValue }
  }
}

/// One intensity compensation signalled by a picture header (8.3.8, 10.3.8): LUMSCALE/LUMSHIFT
/// for the field of parity [parity] of a reference.
struct Vc1IntensityOp {
  enum Target { case forward, currentFrame }
  let target: Target
  let parity: Int
  let scale: Int
  let shift: Int
}

/// A destination plane view: the current frame, or one field of it.
struct Vc1PlaneView {
  let base: UnsafeMutablePointer<UInt8>
  let stride: Int
  let width: Int
  let height: Int
}

/// The same for the 16-bit intra reconstruction.
struct Vc1IntraView {
  let base: UnsafeMutablePointer<Int16>
  let stride: Int
}

final class Vc1Context {
  let codes = Vc1Codes.shared
  var seq = Vc1Sequence()

  // MARK: Geometry

  /// The coded picture size.
  private(set) var width = 0
  private(set) var height = 0
  private(set) var mbWidth = 0
  /// Macroblock rows of the frame (even when the stream is interlaced, so fields split evenly).
  private(set) var mbHeightFrame = 0
  /// Macroblock rows of the picture being decoded (a field has half).
  var mbHeight = 0
  /// Block grid: one border column left, one spare right, one border row on top.
  private(set) var b8Stride = 0
  /// Macroblock grid: one border column left, one spare right, one border row on top.
  private(set) var mbStride = 0

  // MARK: Picture header

  var pictType: Vc1PictureType = .i
  var isBI = false
  var fcm: Vc1FrameCoding = .progressive
  var fieldMode: Bool { fcm == .field }
  var skippedPicture = false
  var fptype = 0
  var secondField = false
  /// 0 top, 1 bottom.
  var curFieldType = 0
  var tff = true
  var rnd: Int32 = 0
  var bfraction = 128
  var refdist = 0
  var frfd = 0
  var brfd = 0
  var pqindex = 1
  var pq = 1
  var halfpq = 0
  /// 1 uniform, 0 non-uniform.
  var pquantizer = 1
  var dquantfrm = false
  var dqprofile = 0
  var dqsbedge = 0
  var dqbilevel = false
  var altpq = 1
  var rangeredfrm = false
  var mvrange = 0
  var dmvrange = 0
  var kx = 9
  var ky = 8
  var rangeX = 256
  var rangeY = 128
  var mvMode: Vc1MvMode = .oneMv
  var mvMode2: Vc1MvMode = .oneMv
  var quarterSample = true
  var mspel = true
  var numref = 0
  var reffield = 0
  var refFieldType = [0, 0]
  var fourMvSwitch = false
  var intcomp = false
  var mbModeVlc: VideoVlc?
  var mvVlc: VideoVlc?
  var cbpVlc: VideoVlc?
  var twoMvVlc: VideoVlc?
  var fourMvVlc: VideoVlc?
  var mvTableIndex = 0
  var ttmbf = true
  var ttfrm = 0
  var ttIndex = 0
  var cAcTable = 0
  var yAcTable = 0
  var dcTable = 0
  /// CONDOVER: 0 none, 1 all, 2 per macroblock.
  var condover = 0
  var codingSet = 0
  var codingSet2 = 0
  /// Escape mode 3 lengths, fixed by the first escape of a picture.
  var esc3LevelLength = 0
  var esc3RunLength = 0
  /// Display repetition (PULLDOWN): RPTFRM extra frames, or RFF one extra field.
  var rptfrm = 0
  var rff = false
  /// The pan-scan windows in force (8.9).
  var panScan: [Vc1PanScanWindow] = []
  /// The picture is X8 intra coded (Simple/Main I and BI pictures with RES_X8).
  var x8Picture = false
  /// RESPIC of the current picture and of the I picture that set the coded size (bit 0
  /// horizontal half, bit 1 vertical half).
  var respic = 0
  var multiresScale = 0

  // MARK: Bitplanes (stride mbWidth)

  var planeMvType: Vc1Array<UInt8>!
  var planeSkip: Vc1Array<UInt8>!
  var planeDirect: Vc1Array<UInt8>!
  var planeAcPred: Vc1Array<UInt8>!
  var planeOverflags: Vc1Array<UInt8>!
  var planeFieldTx: Vc1Array<UInt8>!
  var planeForward: Vc1Array<UInt8>!
  var rawMvType = false, rawSkip = false, rawDirect = false, rawAcPred = false
  var rawOverflags = false, rawFieldTx = false, rawForward = false

  // MARK: Block grid

  var mv: [Vc1Array<SIMD2<Int16>>] = []
  var mvField: [Vc1Array<UInt8>] = []
  var blkIntra: Vc1Array<UInt8>!
  var blkFieldMv: Vc1Array<UInt8>!
  var dcLuma: Vc1Array<Int16>!
  var acLuma: Vc1Array<Int16>!
  var codedBlock: Vc1Array<UInt8>!

  // MARK: Macroblock grid

  var dcCb: Vc1Array<Int16>!
  var dcCr: Vc1Array<Int16>!
  var acCb: Vc1Array<Int16>!
  var acCr: Vc1Array<Int16>!
  var qscale: Vc1Array<UInt8>!
  var mbIntraBits: Vc1Array<UInt8>!
  var cbpBits: Vc1Array<UInt32>!
  var ttBits: Vc1Array<UInt32>!
  var chromaMv: Vc1Array<SIMD2<Int16>>!
  var chromaMvField: Vc1Array<UInt8>!
  var fieldTx: Vc1Array<UInt8>!
  var overlapMb: Vc1Array<UInt8>!
  /// Per macroblock row of the picture (or field): 1 where a slice starts. Deblocking and overlap
  /// smoothing treat slice tops and bottoms as picture edges (7.1.2).
  var sliceTop: Vc1Array<UInt8>!

  // MARK: Pictures

  var cur: Vc1Picture!
  /// The previous anchor (forward reference).
  var fwd: Vc1Picture?
  /// The next anchor (backward reference of B pictures).
  var bwd: Vc1Picture?
  /// The 16-bit intra reconstruction of the current frame (one array per plane).
  var intraPlanes: [Vc1Array<Int16>] = []
  var intraStrides = [0, 0, 0]

  /// Intensity compensation the last parsed header signalled; applied to the reference pictures
  /// when the picture (or field) starts, so a repeated slice header doesn't apply it twice.
  var pendingIntensity: [Vc1IntensityOp] = []
  /// Reference sample maps for the current picture: [source][parity] for luma and chroma, where
  /// source 0 is the forward reference, 1 the backward, 2 the current frame's first field.
  /// Stored as 12 tables of 256 bytes: index (source * 2 + parity) * 2 + (0 luma / 1 chroma).
  let refMaps = UnsafeMutablePointer<UInt8>.allocate(capacity: 12 * 256)
  var refMapInUse = [Bool](repeating: false, count: 12)

  let scratch = Vc1McScratch()
  /// Coefficient blocks of one macroblock (6 × 64), reused.
  let blocks = UnsafeMutablePointer<Int16>.allocate(capacity: 6 * 64)

  var bits: VideoBitReader

  // MARK: Per-macroblock decode state

  var mbX = 0
  var mbY = 0
  var firstSliceLine = true
  var mbIntra = false
  var acPred = false
  /// The MVs being built for the current macroblock: [dir][block].
  var curMv = [[SIMD2<Int32>]](repeating: [SIMD2<Int32>](repeating: .zero, count: 4), count: 2)
  var bmvType: Vc1BType = .backward

  private static let emptyStream: UnsafeMutablePointer<UInt8> = {
    let p = UnsafeMutablePointer<UInt8>.allocate(capacity: videoBitPadding * 2)
    p.initialize(repeating: 0, count: videoBitPadding * 2)
    return p
  }()

  init() {
    bits = VideoBitReader(UnsafePointer(Vc1Context.emptyStream), count: 0)
    blocks.initialize(repeating: 0, count: 6 * 64)
    refMaps.initialize(repeating: 0, count: 12 * 256)
  }

  deinit {
    blocks.deallocate()
    refMaps.deallocate()
  }

  /// Takes the state a picture header parse on [o] left (headers, tables, bitplanes), for a
  /// B-picture decoded on this context on a worker thread. Sizes [o]'s pictures first.
  func adoptPictureState(from o: Vc1Context) {
    configure(width: o.width, height: o.height)
    seq = o.seq
    mbHeight = o.mbHeight
    pictType = o.pictType; isBI = o.isBI; fcm = o.fcm; skippedPicture = o.skippedPicture
    fptype = o.fptype; secondField = o.secondField; curFieldType = o.curFieldType; tff = o.tff
    rnd = o.rnd; bfraction = o.bfraction; refdist = o.refdist; frfd = o.frfd; brfd = o.brfd
    pqindex = o.pqindex; pq = o.pq; halfpq = o.halfpq; pquantizer = o.pquantizer
    dquantfrm = o.dquantfrm; dqprofile = o.dqprofile; dqsbedge = o.dqsbedge; dqbilevel = o.dqbilevel
    altpq = o.altpq; rangeredfrm = o.rangeredfrm; mvrange = o.mvrange; dmvrange = o.dmvrange
    kx = o.kx; ky = o.ky; rangeX = o.rangeX; rangeY = o.rangeY
    mvMode = o.mvMode; mvMode2 = o.mvMode2; quarterSample = o.quarterSample; mspel = o.mspel
    numref = o.numref; reffield = o.reffield; refFieldType = o.refFieldType
    fourMvSwitch = o.fourMvSwitch; intcomp = o.intcomp
    mbModeVlc = o.mbModeVlc; mvVlc = o.mvVlc; cbpVlc = o.cbpVlc; twoMvVlc = o.twoMvVlc; fourMvVlc = o.fourMvVlc
    mvTableIndex = o.mvTableIndex; ttmbf = o.ttmbf; ttfrm = o.ttfrm; ttIndex = o.ttIndex
    cAcTable = o.cAcTable; yAcTable = o.yAcTable; dcTable = o.dcTable
    condover = o.condover; codingSet = o.codingSet; codingSet2 = o.codingSet2
    esc3LevelLength = o.esc3LevelLength; esc3RunLength = o.esc3RunLength
    rptfrm = o.rptfrm; rff = o.rff; panScan = o.panScan; x8Picture = o.x8Picture
    respic = o.respic; multiresScale = o.multiresScale
    rawMvType = o.rawMvType; rawSkip = o.rawSkip; rawDirect = o.rawDirect; rawAcPred = o.rawAcPred
    rawOverflags = o.rawOverflags; rawFieldTx = o.rawFieldTx; rawForward = o.rawForward
    for (mine, theirs) in [(planeMvType!, o.planeMvType!), (planeSkip!, o.planeSkip!), (planeDirect!, o.planeDirect!),
                           (planeAcPred!, o.planeAcPred!), (planeOverflags!, o.planeOverflags!),
                           (planeFieldTx!, o.planeFieldTx!), (planeForward!, o.planeForward!)] {
      mine.pointer.update(from: theirs.pointer, count: min(mine.count, theirs.count))
    }
    pendingIntensity = []
  }

  /// Sizes everything for a [w]x[h] coded picture.
  func configure(width w: Int, height h: Int) {
    guard w != width || h != height else { return }
    width = w
    height = h
    mbWidth = (w + 15) >> 4
    // Interlaced streams need an even number of rows so the two fields split evenly.
    mbHeightFrame = (((h + 15) >> 4) + 1) & ~1
    mbHeight = mbHeightFrame
    b8Stride = 2 * mbWidth + 2
    mbStride = mbWidth + 2
    let blocksCount = b8Stride * (2 * mbHeightFrame + 2)
    let mbCount = mbStride * (mbHeightFrame + 2)
    let planeCount = mbWidth * mbHeightFrame
    planeMvType = Vc1Array(planeCount, zero: 0)
    planeSkip = Vc1Array(planeCount, zero: 0)
    planeDirect = Vc1Array(planeCount, zero: 0)
    planeAcPred = Vc1Array(planeCount, zero: 0)
    planeOverflags = Vc1Array(planeCount, zero: 0)
    planeFieldTx = Vc1Array(planeCount, zero: 0)
    planeForward = Vc1Array(planeCount, zero: 0)
    mv = [Vc1Array(blocksCount, zero: .zero), Vc1Array(blocksCount, zero: .zero)]
    mvField = [Vc1Array(blocksCount, zero: 0), Vc1Array(blocksCount, zero: 0)]
    blkIntra = Vc1Array(blocksCount, zero: 0)
    blkFieldMv = Vc1Array(blocksCount, zero: 0)
    dcLuma = Vc1Array(blocksCount, zero: 0)
    acLuma = Vc1Array(blocksCount * 16, zero: 0)
    codedBlock = Vc1Array(blocksCount, zero: 0)
    dcCb = Vc1Array(mbCount, zero: 0)
    dcCr = Vc1Array(mbCount, zero: 0)
    acCb = Vc1Array(mbCount * 16, zero: 0)
    acCr = Vc1Array(mbCount * 16, zero: 0)
    qscale = Vc1Array(mbCount, zero: 0)
    mbIntraBits = Vc1Array(mbCount, zero: 0)
    cbpBits = Vc1Array(mbCount, zero: 0)
    ttBits = Vc1Array(mbCount, zero: 0)
    chromaMv = Vc1Array(mbCount, zero: .zero)
    chromaMvField = Vc1Array(mbCount, zero: 0)
    fieldTx = Vc1Array(mbCount, zero: 0)
    overlapMb = Vc1Array(mbCount, zero: 0)
    sliceTop = Vc1Array(mbHeightFrame + 1, zero: 0)
    let lw = mbWidth * 16, lh = mbHeightFrame * 16
    intraStrides = [lw, lw >> 1, lw >> 1]
    intraPlanes = [Vc1Array(lw * lh, zero: 0), Vc1Array((lw >> 1) * (lh >> 1), zero: 0),
                   Vc1Array((lw >> 1) * (lh >> 1), zero: 0)]
  }

  // MARK: Indexing

  /// The block-grid index of luma block [n] (0–3) of macroblock ([x], [y]) of the current picture.
  @inline(__always)
  func blockIndex(_ x: Int, _ y: Int, _ n: Int) -> Int {
    (2 * y + (n >> 1) + 1) * b8Stride + 2 * x + (n & 1) + 1
  }

  @inline(__always)
  func mbIndex(_ x: Int, _ y: Int) -> Int { (y + 1) * mbStride + x + 1 }

  /// The bitplane index of macroblock ([x], [y]).
  @inline(__always)
  func planeIndex(_ x: Int, _ y: Int) -> Int { y * mbWidth + x }

  /// Clears the side information before a picture (or field).
  func resetPictureState() {
    for d in 0..<2 { mv[d].clear(); mvField[d].clear() }
    blkIntra.clear()
    blkFieldMv.clear()
    dcLuma.clear()
    acLuma.clear()
    codedBlock.clear()
    dcCb.clear(); dcCr.clear(); acCb.clear(); acCr.clear()
    qscale.clear()
    mbIntraBits.clear()
    cbpBits.clear()
    ttBits.clear()
    chromaMv.clear()
    chromaMvField.clear()
    fieldTx.clear()
    overlapMb.clear()
    sliceTop.clear()
    sliceTop[0] = 1
    esc3LevelLength = 0
    esc3RunLength = 0
  }

  // MARK: Views

  /// Plane [p] of the picture being decoded (the current field in field mode).
  func destination(_ p: Int) -> Vc1PlaneView {
    let plane = cur.frame.plane(p)
    let field = fieldMode ? 1 : 0
    let base = plane.data + (fieldMode && curFieldType == 1 ? plane.stride : 0)
    let lines = (p == 0 ? mbHeight * 16 : mbHeight * 8)
    return Vc1PlaneView(base: base, stride: plane.stride << field, width: plane.width, height: lines)
  }

  /// The 16-bit intra plane [p], laid out like `destination(p)`.
  func intraDestination(_ p: Int) -> Vc1IntraView {
    let s = intraStrides[p]
    let base = intraPlanes[p].pointer + (fieldMode && curFieldType == 1 ? s : 0)
    return Vc1IntraView(base: base, stride: s << (fieldMode ? 1 : 0))
  }

  /// Whether macroblock row [row] is the first of its slice (or of the picture).
  @inline(__always)
  func isSliceTop(_ row: Int) -> Bool { row <= 0 || sliceTop[row] != 0 }

  /// Whether macroblock row [row] is the last of its slice (or of the picture).
  @inline(__always)
  func isSliceBottom(_ row: Int) -> Bool { row >= mbHeight - 1 || sliceTop[row + 1] != 0 }

  /// The visible picture size in samples of plane [p] for the current picture (edge positions).
  func edgeSize(_ p: Int) -> (Int, Int) {
    let w = p == 0 ? width : (width + 1) >> 1
    var h = p == 0 ? height : (height + 1) >> 1
    if fieldMode { h = (h + 1) >> 1 }
    return (w, h)
  }
}
