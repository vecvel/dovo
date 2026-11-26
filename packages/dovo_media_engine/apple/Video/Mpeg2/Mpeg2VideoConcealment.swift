// OWNER: NAT-06
//
// Hiding lost macroblocks of an MPEG-1 / MPEG-2 picture. A damaged slice ends at its first
// syntax error, so its remaining macroblocks (and every macroblock of a slice that never arrived)
// would show whatever the frame store held. After the slices, each lost macroblock is filled
// from a reference picture instead, moved by the motion of its nearest decoded neighbour in the
// same column (above first, then below): the vector that macroblock was coded with, or for an
// intra macroblock the concealment vector the encoder sent for exactly this case. A picture with
// no reference at all repeats the line above the lost macroblock.

import Foundation

enum Mpeg2Concealment {
  /// Fills the lost macroblocks of [p] (see `Mpeg2PictureParams.map`) and returns how many there
  /// were. [previous] is the latest reference picture, used when the picture has none of its own
  /// (an I picture).
  @discardableResult
  static func conceal(_ p: Mpeg2PictureParams, previous: Mpeg2Frame?) -> Int {
    guard let map = p.map else { return 0 }
    let total = p.mbWidth * p.mbRows
    var lost = 0
    for i in 0..<total where map[i * 3] == 0 { lost += 1 }
    guard lost > 0 else { return 0 }
    let cur = p.current
    var reference = p.forward ?? p.backward ?? previous
    if reference === cur { reference = nil }
    let field = p.structure != 3
    let parity = p.structure == 2 ? 1 : 0
    for mby in 0..<p.mbRows {
      for mbx in 0..<p.mbWidth {
        let entry = map + (mby * p.mbWidth + mbx) * 3
        guard entry[0] == 0 else { continue }
        guard let reference else {
          repeatAbove(p, mbx, mby)
          continue
        }
        let v = neighbourVector(map, p, mbx, mby)
        Mpeg2Motion.predict(from: reference, refField: field ? parity : -1, into: cur, dstField: field ? parity : -1,
                            x: mbx * 16, y: mby * 16, w: 16, h: 16, mvx: v.x, mvy: v.y, chroma: p.chroma,
                            average: false)
        // Concealed: its vector serves the lost macroblocks below it as well.
        entry[0] = 3
        entry[1] = Int32(truncatingIfNeeded: v.x)
        entry[2] = Int32(truncatingIfNeeded: v.y)
      }
    }
    return lost
  }

  /// The vector of the nearest macroblock above that has one (decoded or concealed), else of the
  /// nearest decoded one below, else none.
  private static func neighbourVector(_ map: UnsafeMutablePointer<Int32>, _ p: Mpeg2PictureParams,
                                      _ mbx: Int, _ mby: Int) -> (x: Int, y: Int) {
    if mby > 0 {
      let above = map + ((mby - 1) * p.mbWidth + mbx) * 3
      if above[0] >= 2 { return (Int(above[1]), Int(above[2])) }
    }
    var row = mby + 1
    while row < p.mbRows {
      let below = map + (row * p.mbWidth + mbx) * 3
      if below[0] == 2 { return (Int(below[1]), Int(below[2])) }
      if below[0] == 1 { break }
      row += 1
    }
    return (0, 0)
  }

  /// No reference: the macroblock repeats the last line of the one above (left alone in the top row).
  private static func repeatAbove(_ p: Mpeg2PictureParams, _ mbx: Int, _ mby: Int) {
    guard mby > 0 else { return }
    let cur = p.current
    let field = p.structure != 3
    let lineStep = field ? 2 : 1
    let first = field && p.structure == 2 ? 1 : 0
    func fill(_ plane: UnsafeMutablePointer<UInt8>, width: Int, x: Int, w: Int, top: Int, h: Int) {
      let source = plane + (first + (top - 1) * lineStep) * width + x
      for line in 0..<h {
        (plane + (first + (top + line) * lineStep) * width + x).update(from: source, count: w)
      }
    }
    fill(cur.y, width: cur.width, x: mbx * 16, w: 16, top: mby * 16, h: 16)
    let cw = p.chroma == 3 ? 16 : 8, ch = p.chroma == 1 ? 8 : 16
    fill(cur.cb, width: cur.chromaWidth, x: mbx * cw, w: cw, top: mby * ch, h: ch)
    fill(cur.cr, width: cur.chromaWidth, x: mbx * cw, w: cw, top: mby * ch, h: ch)
  }
}
