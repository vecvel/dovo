// OWNER: NAT-06
//
// SMPTE 421M interlaced tables: field motion vector predictor scaling and the interlaced frame
// macroblock mode layout.

import Foundation

extension Vc1Tables {
  /// P field predictor scaling (Table 114), [first 0 / second 1 field][row][refdist 0…3]: rows are
  /// SCALEOPP, SCALESAME1, SCALESAME2, SCALEZONE1_X, SCALEZONE1_Y, ZONE1OFFSET_X, ZONE1OFFSET_Y.
  static let fieldMvScales: [[[Int]]] = [
    [[128, 192, 213, 224], [512, 341, 307, 293], [219, 236, 242, 245], [32, 48, 53, 56],
     [8, 12, 13, 14], [37, 20, 14, 11], [10, 5, 4, 3]],
    [[128, 64, 43, 32], [512, 1024, 1536, 2048], [219, 204, 200, 198], [32, 16, 11, 8],
     [8, 4, 3, 2], [37, 52, 56, 58], [10, 13, 14, 15]],
  ]

  /// B field backward predictor scaling for the first field (Table 115), [row][BRFD 0…3]: rows are
  /// SCALESAME, SCALEOPP1, SCALEOPP2, SCALEZONE1_X, SCALEZONE1_Y, ZONE1OFFSET_X, ZONE1OFFSET_Y.
  static let bFieldMvScales: [[Int]] = [
    [171, 205, 219, 228], [384, 320, 299, 288], [230, 239, 244, 246], [43, 51, 55, 57],
    [11, 13, 14, 14], [26, 17, 12, 10], [7, 4, 3, 3],
  ]

  /// Interlaced frame macroblock types.
  enum FrameMbType { case oneMv, twoMvField, fourMv, fourMvField, intra }

  /// Interlaced frame P/B macroblock modes (Tables 160–167): [4MV switch][symbol] = (type,
  /// FIELDTX, MV present, coefficients present).
  static let frameMbModes: [[(type: FrameMbType, fieldTx: Bool, mv: Bool, cbp: Bool)]] = [
    [(.oneMv, false, true, true), (.oneMv, true, true, true), (.oneMv, false, true, false),
     (.oneMv, false, false, true), (.oneMv, true, false, true), (.twoMvField, false, false, true),
     (.twoMvField, true, false, true), (.twoMvField, true, false, false), (.intra, false, false, false)],
    [(.oneMv, false, true, true), (.oneMv, true, true, true), (.oneMv, false, true, false),
     (.oneMv, false, false, true), (.oneMv, true, false, true), (.twoMvField, false, false, true),
     (.twoMvField, true, false, true), (.twoMvField, true, false, false), (.fourMv, false, false, true),
     (.fourMv, true, false, true), (.fourMv, false, false, false), (.fourMvField, false, false, true),
     (.fourMvField, true, false, true), (.fourMvField, true, false, false), (.intra, false, false, false)],
  ]
}
