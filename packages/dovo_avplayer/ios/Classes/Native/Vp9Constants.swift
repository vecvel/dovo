// OWNER: NAT-06
//
// Symbolic constants, small lookup tables and decode trees of the VP9 bitstream specification
// (sections 3, 6, 9.3 and 10.2), in the specification's numbering.

enum Vp9 {
  // Block sizes.
  static let block4x4 = 0
  static let block4x8 = 1
  static let block8x4 = 2
  static let block8x8 = 3
  static let block8x16 = 4
  static let block16x8 = 5
  static let block16x16 = 6
  static let block16x32 = 7
  static let block32x16 = 8
  static let block32x32 = 9
  static let block32x64 = 10
  static let block64x32 = 11
  static let block64x64 = 12
  static let blockInvalid = 14

  // Partition types.
  static let partitionNone = 0
  static let partitionHorz = 1
  static let partitionVert = 2
  static let partitionSplit = 3

  // Prediction modes.
  static let dcPred: UInt8 = 0
  static let vPred: UInt8 = 1
  static let hPred: UInt8 = 2
  static let d45Pred: UInt8 = 3
  static let d135Pred: UInt8 = 4
  static let d117Pred: UInt8 = 5
  static let d153Pred: UInt8 = 6
  static let d207Pred: UInt8 = 7
  static let d63Pred: UInt8 = 8
  static let tmPred: UInt8 = 9
  static let nearestMv: UInt8 = 10
  static let nearMv: UInt8 = 11
  static let zeroMv: UInt8 = 12
  static let newMv: UInt8 = 13

  // Reference frames.
  static let none: Int8 = -1
  static let intraFrame: Int8 = 0
  static let lastFrame: Int8 = 1
  static let goldenFrame: Int8 = 2
  static let altrefFrame: Int8 = 3

  // Transform sizes, modes and types.
  static let tx4x4 = 0
  static let tx8x8 = 1
  static let tx16x16 = 2
  static let tx32x32 = 3
  static let txModeSelect = 4
  static let dctDct = 0
  static let adstDct = 1
  static let dctAdst = 2
  static let adstAdst = 3

  // Interpolation filters.
  static let eightTap = 0
  static let eightTapSmooth = 1
  static let eightTapSharp = 2
  static let bilinear = 3
  static let switchable = 4

  // Reference modes.
  static let singleReference = 0
  static let compoundReference = 1
  static let referenceModeSelect = 2

  // Segmentation features.
  static let segLvlAltQ = 0
  static let segLvlAltL = 1
  static let segLvlRefFrame = 2
  static let segLvlSkip = 3

  // MARK: Block size lookups (10.2)

  static let bWidthLog2: [Int] = [0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4]
  static let bHeightLog2: [Int] = [0, 1, 0, 1, 2, 1, 2, 3, 2, 3, 4, 3, 4]
  static let num4x4Wide: [Int] = [1, 1, 2, 2, 2, 4, 4, 4, 8, 8, 8, 16, 16]
  static let num4x4High: [Int] = [1, 2, 1, 2, 4, 2, 4, 8, 4, 8, 16, 8, 16]
  static let miWidthLog2: [Int] = [0, 0, 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3]
  static let num8x8Wide: [Int] = [1, 1, 1, 1, 1, 2, 2, 2, 4, 4, 4, 8, 8]
  static let num8x8High: [Int] = [1, 1, 1, 1, 2, 1, 2, 4, 2, 4, 8, 4, 8]
  static let sizeGroup: [Int] = [0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3]
  static let maxTxSize: [Int] = [0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3]
  static let txModeToBiggestTxSize: [Int] = [0, 1, 2, 3, 3]

  /// subsize_lookup[partition][block size].
  static let subsize: [Int] = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
    14, 14, 14, 2, 14, 14, 5, 14, 14, 8, 14, 14, 11,
    14, 14, 14, 1, 14, 14, 4, 14, 14, 7, 14, 14, 10,
    14, 14, 14, 0, 14, 14, 3, 14, 14, 6, 14, 14, 9,
  ]

  /// ss_size_lookup[block size][subsampling x][subsampling y].
  static let ssSize: [Int] = [
    0, 14, 14, 14,
    1, 0, 14, 14,
    2, 14, 0, 14,
    3, 2, 1, 0,
    4, 3, 14, 1,
    5, 14, 3, 2,
    6, 5, 4, 3,
    7, 6, 14, 4,
    8, 14, 6, 5,
    9, 8, 7, 6,
    10, 9, 14, 7,
    11, 14, 9, 8,
    12, 11, 10, 9,
  ]

  /// Transform type implied by each prediction mode (mode2txfm_map).
  static let modeToTxType: [Int] = [0, 1, 2, 0, 3, 1, 2, 2, 1, 3, 0, 0, 0, 0]
  static let coefband4x4: [UInt8] = [0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 5, 5, 5]
  static let energyClass: [UInt8] = [0, 1, 2, 3, 3, 4, 4, 5, 5, 5, 5, 5]

  /// Token extra bits: (category, bit count, base value) for tokens 0...10.
  static let extraBits: [(Int, Int, Int)] = [
    (0, 0, 0), (0, 0, 1), (0, 0, 2), (0, 0, 3), (0, 0, 4), (1, 1, 5), (2, 2, 7), (3, 3, 11),
    (4, 4, 19), (5, 5, 35), (6, 14, 67),
  ]
  static let catProbs: [[UInt8]] = [
    [],
    [159],
    [165, 145],
    [173, 148, 140],
    [176, 155, 140, 135],
    [180, 157, 141, 134, 130],
    [254, 254, 254, 252, 249, 243, 230, 196, 177, 153, 140, 133, 130, 129],
  ]

  static let segmentationFeatureBits: [Int] = [8, 6, 2, 0]
  static let segmentationFeatureSigned: [Bool] = [true, true, false, false]
  static let literalToType: [Int] = [eightTapSmooth, eightTap, eightTapSharp, bilinear]

  /// mode_2_counter by y mode, and counter_to_context.
  static let mode2Counter: [Int] = [9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 0, 0, 3, 1]
  static let counterToContext: [Int] = [2, 3, 4, 1, 3, 9, 0, 9, 9, 5, 5, 9, 5, 9, 9, 9, 9, 9, 6]
  /// idx_n_column_to_subblock[block][column offset == 0].
  static let idxNColumnToSubblock: [Int] = [1, 2, 1, 3, 3, 2, 3, 3]

  // MARK: Trees (9.3.1)

  static let partitionTree: [Int8] = [-0, 2, -1, 4, -2, -3]
  static let colsPartitionTree: [Int8] = [-1, -3]
  static let rowsPartitionTree: [Int8] = [-2, -3]
  static let intraModeTree: [Int8] = [
    -Int8(dcPred), 2, -Int8(tmPred), 4, -Int8(vPred), 6, 8, 12, -Int8(hPred), 10,
    -Int8(d135Pred), -Int8(d117Pred), -Int8(d45Pred), 14, -Int8(d63Pred), 16, -Int8(d153Pred), -Int8(d207Pred),
  ]
  static let segmentTree: [Int8] = [2, 4, 6, 8, 10, 12, 0, -1, -2, -3, -4, -5, -6, -7]
  static let txSize32Tree: [Int8] = [0, 2, -1, 4, -2, -3]
  static let txSize16Tree: [Int8] = [0, 2, -1, -2]
  static let txSize8Tree: [Int8] = [0, -1]
  /// Inter modes relative to NEARESTMV: ZERO (2), NEAREST (0), NEAR (1), NEW (3).
  static let interModeTree: [Int8] = [-2, 2, 0, 4, -1, -3]
  static let interpFilterTree: [Int8] = [0, 2, -1, -2]
  static let mvJointTree: [Int8] = [0, 2, -1, 4, -2, -3]
  static let mvClassTree: [Int8] = [0, 2, -1, 4, 6, 8, -2, -3, 10, 12, -4, -5, -6, 14, 16, 18, -7, -8, -9, -10]
  static let mvFrTree: [Int8] = [0, 2, -1, 4, -2, -3]
  static let binaryTree: [Int8] = [0, -1]
  /// small_token_tree (probability adaptation of the coefficient token nodes 1 and 2).
  static let smallTokenTree: [Int8] = [0, 0, 0, 4, -1, -2]
}
