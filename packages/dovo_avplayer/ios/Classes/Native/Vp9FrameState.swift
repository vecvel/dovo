// OWNER: NAT-06
//
// Everything the VP9 tile workers share while decoding one frame: the frame header's decoding
// parameters, the per-8x8 mode info of the current and previous frames (structure of arrays, so
// the mode info syntax, motion vector prediction and the loop filter read compact rows), the
// above-row contexts, the segmentation and quantizer tables, the probabilities and the pictures.

import Foundation

struct Vp9Mv: Equatable {
  var row: Int16 = 0
  var col: Int16 = 0
  static let zero = Vp9Mv()
}

/// One reference used by the current frame: its picture and the scale to the current size.
struct Vp9Reference {
  let picture: VpxPicture<UInt16>
  let width: Int
  let height: Int
  /// (RefFrameWidth << 14) / FrameWidth and the same for heights (8.5.2.3).
  let xScale: Int
  let yScale: Int
  var unscaled: Bool { xScale == 1 << 14 && yScale == 1 << 14 }
}

final class Vp9FrameState {
  // MARK: Frame parameters

  var width = 0
  var height = 0
  var miCols = 0
  var miRows = 0
  var sb64Cols = 0
  var sb64Rows = 0
  var subsamplingX = 1
  var subsamplingY = 1
  var bitDepth = 8
  var frameIsIntra = true
  var lossless = false
  var txMode = 0
  var interpFilter = 0
  var allowHighPrecisionMv = false
  var referenceMode = 0
  var compFixedRef: Int8 = 3
  var compVarRef: (Int8, Int8) = (1, 2)
  var signBias: [Bool] = [false, false, false, false]
  var usePrevFrameMvs = false
  var countsEnabled = false

  // Segmentation.
  var segmentationEnabled = false
  var segmentationUpdateMap = false
  var segmentationTemporalUpdate = false
  var segmentationTreeProbs = [UInt8](repeating: 255, count: 7)
  var segmentationPredProbs = [UInt8](repeating: 255, count: 3)
  /// FeatureEnabled / FeatureData [8 segments][4 features].
  var featureEnabled = [Bool](repeating: false, count: 32)
  var featureData = [Int](repeating: 0, count: 32)

  /// Dequantizers by segment: y dc, y ac, uv dc, uv ac.
  var dequant = [Int32](repeating: 0, count: 32)

  /// The probabilities in use (owned by the decoder).
  var probs: UnsafeMutablePointer<UInt8>!

  // MARK: Pictures

  var current: VpxPicture<UInt16>!
  /// References for LAST, GOLDEN and ALTREF (index ref_frame - 1).
  var references: [Vp9Reference?] = [nil, nil, nil]

  // MARK: Mode info, structure of arrays over miRows x miCols

  private(set) var capacity = 0
  var miSizes: UnsafeMutablePointer<UInt8>!
  var txSizes: UnsafeMutablePointer<UInt8>!
  var skips: UnsafeMutablePointer<UInt8>!
  var yModes: UnsafeMutablePointer<UInt8>!
  var segmentIds: UnsafeMutablePointer<UInt8>!
  var prevSegmentIds: UnsafeMutablePointer<UInt8>!
  var interpFilters: UnsafeMutablePointer<UInt8>!
  /// [2] per position.
  var refFrames: UnsafeMutablePointer<Int8>!
  /// [4] per position.
  var subModes: UnsafeMutablePointer<UInt8>!
  /// [2 lists][4 blocks] per position; block 3 is the block's motion vector.
  var subMvs: UnsafeMutablePointer<Vp9Mv>!
  var prevRefFrames: UnsafeMutablePointer<Int8>!
  var prevMvs: UnsafeMutablePointer<Vp9Mv>!

  // Above contexts.
  var aboveNonzero: [UnsafeMutablePointer<UInt8>] = []
  var abovePartition: UnsafeMutablePointer<UInt8>!
  var aboveSegPred: UnsafeMutablePointer<UInt8>!
  private var aboveCapacity = 0

  deinit {
    free()
    aboveNonzero.forEach { $0.deallocate() }
    abovePartition?.deallocate()
    aboveSegPred?.deallocate()
  }

  /// (Re)allocates the mode info and contexts for the current miRows x miCols.
  func allocate() {
    let count = miRows * miCols
    if count > capacity {
      free()
      capacity = count
      func alloc<T>(_ n: Int, _ v: T) -> UnsafeMutablePointer<T> {
        let p = UnsafeMutablePointer<T>.allocate(capacity: n)
        p.initialize(repeating: v, count: n)
        return p
      }
      miSizes = alloc(count, 0)
      txSizes = alloc(count, 0)
      skips = alloc(count, 0)
      yModes = alloc(count, 0)
      segmentIds = alloc(count, 0)
      prevSegmentIds = alloc(count, 0)
      interpFilters = alloc(count, 0)
      refFrames = alloc(count * 2, 0)
      subModes = alloc(count * 4, 0)
      subMvs = alloc(count * 8, .zero)
      prevRefFrames = alloc(count * 2, 0)
      prevMvs = alloc(count * 2, .zero)
    }
    let above = sb64Cols * 16 + 32
    if above > aboveCapacity {
      aboveNonzero.forEach { $0.deallocate() }
      abovePartition?.deallocate()
      aboveSegPred?.deallocate()
      aboveCapacity = above
      aboveNonzero = (0..<3).map { _ in
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: above)
        p.initialize(repeating: 0, count: above)
        return p
      }
      abovePartition = .allocate(capacity: above)
      abovePartition.initialize(repeating: 0, count: above)
      aboveSegPred = .allocate(capacity: above)
      aboveSegPred.initialize(repeating: 0, count: above)
    }
  }

  /// clear_above_context.
  func clearAboveContext() {
    for p in aboveNonzero { p.update(repeating: 0, count: aboveCapacity) }
    abovePartition.update(repeating: 0, count: aboveCapacity)
    aboveSegPred.update(repeating: 0, count: aboveCapacity)
  }

  /// Clears the segmentation maps (frame size changes, setup_past_independence).
  func clearSegmentation(previousOnly: Bool) {
    guard capacity > 0 else { return }
    prevSegmentIds.update(repeating: 0, count: capacity)
    if !previousOnly { segmentIds.update(repeating: 0, count: capacity) }
  }

  /// Keeps this frame's motion vectors and references for the next frame's prediction (8.10).
  func saveMotionVectors() {
    let count = miRows * miCols
    prevRefFrames.update(from: refFrames, count: count * 2)
    for i in 0..<count {
      prevMvs[2 * i] = subMvs[8 * i + 3]
      prevMvs[2 * i + 1] = subMvs[8 * i + 7]
    }
  }

  /// PrevSegmentIds = SegmentIds (step 3 of 8.1).
  func saveSegmentation() {
    prevSegmentIds.update(from: segmentIds, count: miRows * miCols)
  }

  @inline(__always)
  func segFeatureActive(_ segment: Int, _ feature: Int) -> Bool {
    segmentationEnabled && featureEnabled[segment * 4 + feature]
  }

  private func free() {
    guard capacity > 0 else { return }
    miSizes.deallocate()
    txSizes.deallocate()
    skips.deallocate()
    yModes.deallocate()
    segmentIds.deallocate()
    prevSegmentIds.deallocate()
    interpFilters.deallocate()
    refFrames.deallocate()
    subModes.deallocate()
    subMvs.deallocate()
    prevRefFrames.deallocate()
    prevMvs.deallocate()
    capacity = 0
  }
}
